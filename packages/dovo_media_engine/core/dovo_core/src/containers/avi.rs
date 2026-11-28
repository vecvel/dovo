//! AVI reader: RIFF AVI with the OpenDML extensions for files past 1 GB.

use crate::codec::audio_frames::FrameSplitter;
use crate::codec::nal::{self, NalCodec};
use crate::codec::order::{PictureOrderCounter, PresentationReorder};
use crate::codec::riff::{self, NalFraming, RiffVideo};
use crate::codec::signals::StreamSignals;
use crate::io::{self, Cursor, Source};
use crate::media::{CAP_KEYFRAME_INDEX, Container, Packet, Reader, Track, TrackKind};

struct Stream {
    index: i64,
    track: Track,
    is_video: bool,
    scale: i64,
    rate: i64,
    start: i64,
    sample_size: i64,
    length: i64,
    video: Option<RiffVideo>,
    counter: Option<PictureOrderCounter>,
    reorder: Option<PresentationReorder>,
    /// Frames waiting for their display index, in decode order.
    held: Vec<(Vec<u8>, bool)>,
    signals: Option<StreamSignals>,
    splitter: Option<FrameSplitter>,
    super_index: Vec<i64>,
    // The clock: chunks and bytes read so far.
    chunks: i64,
    bytes: i64,
    // The seek index: chunk header offsets and sizes (top bit: not a keyframe).
    offsets: Vec<i64>,
    sizes: Vec<u32>,
}

impl Stream {
    fn new(index: i64) -> Stream {
        Stream {
            index,
            track: Track { number: index, ..Default::default() },
            is_video: false,
            scale: 1,
            rate: 1,
            start: 0,
            sample_size: 0,
            length: 0,
            video: None,
            counter: None,
            reorder: None,
            held: Vec::new(),
            signals: None,
            splitter: None,
            super_index: Vec::new(),
            chunks: 0,
            bytes: 0,
            offsets: Vec::new(),
            sizes: Vec::new(),
        }
    }

    fn ns(&self, units: i64) -> i64 {
        if self.rate > 0 {
            io::ns(((self.start + units) as f64 * self.scale as f64 / self.rate as f64 * 1_000_000_000.0).round())
        } else {
            0
        }
    }

    fn reset(&mut self) {
        if let Some(c) = &mut self.counter {
            c.forget();
        }
        if let Some(r) = &mut self.reorder {
            r.reset();
        }
        self.held.clear();
        if let Some(s) = &mut self.splitter {
            s.reset();
        }
    }
}

struct Chunk {
    stream_index: usize,
    header_offset: i64,
    data_offset: i64,
    size: usize,
    resynced: bool,
}

pub struct AviReader {
    cursor: Cursor,
    streams: Vec<Stream>,
    tracks: Vec<Track>,
    duration_ns: i64,
    /// Where the first `movi` list's data starts (its "movi" fourcc) and ends.
    movi_start: i64,
    movi_end: i64,
    idx1: Option<(i64, i64)>,
    index_loaded: bool,
    pending: Vec<Packet>,
    pending_head: usize,
    flushed: bool,
}

impl AviReader {
    pub fn open(source: Source) -> Option<AviReader> {
        let mut r = AviReader {
            cursor: Cursor::new(source),
            streams: Vec::new(),
            tracks: Vec::new(),
            duration_ns: 0,
            movi_start: 0,
            movi_end: 0,
            idx1: None,
            index_loaded: false,
            pending: Vec::new(),
            pending_head: 0,
            flushed: false,
        };
        let riff = r.cursor.read(12)?;
        if !riff.starts_with(b"RIFF") || &riff[8..12] != b"AVI " {
            return None;
        }
        let riff_end = io::add(io::u32_le(&riff, 4) as i64, 8).min(r.cursor.size());
        let mut total_frames = 0i64;
        let mut micros_per_frame = 0i64;
        while r.cursor.position() + 8 <= riff_end {
            let Some((id, size)) = r.chunk_header() else { break };
            let data_start = r.cursor.position();
            if &id == b"LIST" {
                if let Some(kind) = r.cursor.read(4) {
                    if &kind == b"hdrl" {
                        r.read_header_list(io::add(data_start, size), &mut total_frames, &mut micros_per_frame);
                    } else if &kind == b"movi" {
                        r.movi_start = data_start;
                        r.movi_end = io::add(data_start, size);
                    }
                }
            } else if &id == b"idx1" {
                r.idx1 = Some((data_start, size));
            }
            r.cursor.seek(io::add(io::add(data_start, size), size & 1));
        }
        if r.movi_start <= 0 {
            return None;
        }
        r.find_parameter_sets();
        r.tracks = r.streams.iter().filter(|s| s.track.kind != TrackKind::Other).map(|s| s.track.clone()).collect();
        if r.tracks.is_empty() {
            return None;
        }
        for s in &r.streams {
            if s.track.kind != TrackKind::Other {
                r.duration_ns = r.duration_ns.max(s.ns(s.length) - s.ns(0));
            }
        }
        if let Some(video) = r.streams.iter().find(|s| s.is_video) {
            if total_frames > video.length {
                r.duration_ns = r.duration_ns.max(video.ns(total_frames) - video.ns(0));
            }
        }
        if r.duration_ns == 0 && micros_per_frame > 0 {
            r.duration_ns = io::mul(io::mul(total_frames, micros_per_frame), 1000);
        }
        r.cursor.seek(r.movi_start + 4);
        Some(r)
    }

    fn chunk_header(&mut self) -> Option<([u8; 4], i64)> {
        let h = self.cursor.read(8)?;
        let id = [h[0], h[1], h[2], h[3]];
        Some((id, io::u32_le(&h, 4) as i64))
    }

    fn read_header_list(&mut self, end: i64, total_frames: &mut i64, micros_per_frame: &mut i64) {
        let end = end.min(self.cursor.size());
        while self.cursor.position() + 8 <= end {
            let Some((id, size)) = self.chunk_header() else { break };
            let data_start = self.cursor.position();
            if &id == b"avih" {
                let take = size.clamp(0, 56) as usize;
                if let Some(d) = self.cursor.read(take) {
                    if d.len() >= 20 {
                        *micros_per_frame = io::u32_le(&d, 0) as i64;
                        *total_frames = io::u32_le(&d, 16) as i64;
                    }
                }
            } else if &id == b"LIST" {
                if let Some(kind) = self.cursor.read(4) {
                    if &kind == b"strl" {
                        self.read_stream_list(io::add(data_start, size));
                    } else if &kind == b"odml" {
                        if let Some((dmlh, _)) = self.chunk_header() {
                            if &dmlh == b"dmlh" {
                                if let Some(total) = self.cursor.u32le() {
                                    *total_frames = (*total_frames).max(total as i64);
                                }
                            }
                        }
                    }
                }
            }
            self.cursor.seek(io::add(io::add(data_start, size), size & 1));
        }
    }

    fn read_stream_list(&mut self, end: i64) {
        let end = end.min(self.cursor.size());
        let index = self.streams.len();
        let mut s = Stream::new(index as i64);
        let mut kind = [0u8; 4];
        while self.cursor.position() + 8 <= end {
            let Some((id, size)) = self.chunk_header() else { break };
            let data_start = self.cursor.position();
            let take = size.clamp(0, 1 << 20) as usize;
            let Some(d) = self.cursor.read(take) else { break };
            match &id {
                b"strh" if d.len() >= 48 => {
                    kind.copy_from_slice(&d[0..4]);
                    s.scale = (io::u32_le(&d, 20) as i64).max(1);
                    s.rate = io::u32_le(&d, 24) as i64;
                    s.start = io::u32_le(&d, 28) as i64;
                    s.length = io::u32_le(&d, 32) as i64;
                    s.sample_size = io::u32_le(&d, 44) as i64;
                }
                b"strf" if &kind == b"vids" => {
                    if let Some(mut video) = riff::riff_video(&d) {
                        if s.rate > 0 {
                            video.track.default_duration_ns = Some(io::ns(s.scale as f64 / s.rate as f64 * 1_000_000_000.0));
                        }
                        s.is_video = true;
                        s.track = video.track.clone();
                        s.video = Some(video);
                    }
                }
                b"strf" if &kind == b"auds" => {
                    if let Some((track, framing)) = riff::riff_audio(&d) {
                        s.track = track;
                        s.splitter = framing.map(FrameSplitter::new);
                        if s.sample_size > 0 && s.rate > 0 {
                            if let Some(sp) = &mut s.splitter {
                                sp.byte_rate = s.sample_size as f64 * s.rate as f64 / s.scale as f64;
                            }
                        }
                    }
                }
                b"strn" => {
                    let prefix = &d[..d.iter().position(|&b| b == 0).unwrap_or(d.len())];
                    let name = String::from_utf8_lossy(prefix).into_owned();
                    if !name.is_empty() {
                        s.track.name = Some(name);
                    }
                }
                b"indx" if d.len() >= 24 && d[3] == 0 => {
                    let entries = (io::u32_le(&d, 4) as usize).min((d.len() - 24) / 16);
                    for e in 0..entries {
                        s.super_index.push(io::i64_le(&d, 24 + e * 16));
                    }
                }
                _ => {}
            }
            self.cursor.seek(io::add(io::add(data_start, size), size & 1));
        }
        s.track.number = s.index;
        if s.track.kind == TrackKind::Video && self.streams.iter().any(|o| o.is_video) {
            s.track.is_default = false;
        }
        if s.track.kind == TrackKind::Audio && self.streams.iter().any(|o| o.track.kind == TrackKind::Audio) {
            s.track.is_default = false;
        }
        self.streams.push(s);
    }

    fn find_parameter_sets(&mut self) {
        for s in &mut self.streams {
            if s.video.as_ref().and_then(|v| v.framing.codec()).is_some() {
                s.signals = Some(StreamSignals::default());
            }
        }
        fn waiting(s: &Stream) -> bool {
            let Some(v) = &s.video else { return false };
            if v.needs_sniff() {
                return true;
            }
            match v.framing {
                NalFraming::AnnexB(_) => !v.params.as_ref().is_none_or(|p| p.is_complete()),
                _ => false,
            }
        }
        fn scanning(s: &Stream) -> bool {
            s.signals.as_ref().is_some_and(|sig| !sig.saw_keyframe)
        }
        let mut chunks = 0usize;
        self.cursor.seek(self.movi_start + 4);
        while self.streams.iter().any(|s| waiting(s) || scanning(s)) && chunks < 400 {
            let Some(chunk) = self.next_chunk() else { break };
            chunks += 1;
            let s = &mut self.streams[chunk.stream_index];
            if !(waiting(s) || scanning(s)) || chunk.size == 0 {
                continue;
            }
            let Some(data) = self.cursor.source.read(chunk.data_offset, chunk.size) else { continue };
            if s.video.as_ref().is_some_and(|v| v.needs_sniff()) {
                if let Some(v) = &s.video {
                    s.video = Some(v.redetected(&data));
                }
                if s.signals.is_none() && s.video.as_ref().and_then(|v| v.framing.codec()).is_some() {
                    s.signals = Some(StreamSignals::default());
                }
            }
            let need_collect = waiting(s);
            let Some(v) = &mut s.video else { continue };
            let Some((codec, units)) = v.framing.units(&data) else { continue };
            if need_collect {
                if let Some(params) = &mut v.params {
                    params.collect(&data, &units);
                }
            }
            if let Some(sig) = &mut s.signals {
                sig.scan(&data, &units, codec, nal::is_keyframe(&data, &units, codec));
            }
        }
        for s in &mut self.streams {
            let Some(mut video) = s.video.take() else { continue };
            video.finish();
            video.track.number = s.index;
            video.track.is_default = s.track.is_default;
            video.track.name = s.track.name.clone();
            if let Some(sig) = s.signals.take() {
                sig.apply(&mut video.track);
            }
            s.track = video.track.clone();
            if let Some(codec) = video.framing.codec() {
                s.counter = Some(PictureOrderCounter::with_record(codec, video.track.codec_private.as_deref()));
                s.reorder = Some(PresentationReorder::new(codec));
            }
            s.video = Some(video);
        }
    }

    fn plausible(id: &[u8]) -> bool {
        if id.len() != 4 {
            return false;
        }
        if digit(id[0]).is_some() && digit(id[1]).is_some() && id[2] == 0 && id[3] == 0 {
            return true;
        }
        id.iter().all(|&b| (0x20..0x7F).contains(&b))
    }

    fn resync(&self, from: i64) -> Option<i64> {
        let block = 1i64 << 16;
        let file_size = self.cursor.size();
        let mut at = from;
        while at + 8 <= file_size {
            let count = (block + 7).min(file_size - at) as usize;
            let b = self.cursor.source.read(at, count)?;
            let mut i = 0usize;
            while i + 8 <= b.len() {
                if let (Some(tens), Some(ones)) = (digit(b[i]), digit(b[i + 1])) {
                    let idx = tens * 10 + ones;
                    let valid_tail = ((0x61..=0x7A).contains(&b[i + 2]) && (0x61..=0x7A).contains(&b[i + 3]))
                        || (b[i + 2] == 0 && b[i + 3] == 0);
                    if idx < self.streams.len() && valid_tail {
                        let size = io::u32_le(&b, i + 4) as i64;
                        let start = at + i as i64;
                        let next = io::add(io::add(start, 8), size + (size & 1));
                        if size < (64 << 20) && next <= file_size {
                            if next + 8 > file_size {
                                return Some(start);
                            }
                            if let Some(h) = self.cursor.source.read(next, 4) {
                                if Self::plausible(&h) {
                                    return Some(start);
                                }
                            }
                        }
                    }
                }
                i += 1;
            }
            at += block;
        }
        None
    }

    fn next_chunk(&mut self) -> Option<Chunk> {
        let mut resynced = false;
        let file_size = self.cursor.size();
        while self.cursor.position() + 8 <= file_size {
            let header = self.cursor.position();
            let (id, size) = self.chunk_header()?;
            let data_start = self.cursor.position();
            if !Self::plausible(&id) || (io::add(data_start, size) > file_size && &id != b"LIST" && &id != b"RIFF") {
                let next = self.resync(header + 1)?;
                self.cursor.seek(next);
                resynced = true;
                continue;
            }
            if &id == b"LIST" || &id == b"RIFF" {
                let kind = self.cursor.read(4).unwrap_or_default();
                if matches!(kind.as_slice(), b"movi" | b"rec " | b"AVIX") {
                    continue;
                }
                self.cursor.seek(io::add(io::add(data_start, size), size & 1));
                continue;
            }
            self.cursor.seek(io::add(io::add(data_start, size), size & 1));
            if size >= (64 << 20) {
                continue;
            }
            let (Some(tens), Some(ones)) = (digit(id[0]), digit(id[1])) else { continue };
            let index = tens * 10 + ones;
            if index >= self.streams.len() || &id[0..2] == b"ix" {
                continue;
            }
            return Some(Chunk { stream_index: index, header_offset: header, data_offset: data_start, size: size as usize, resynced });
        }
        None
    }

    fn process_video(&mut self, stream_index: usize, data: Vec<u8>, decode_index: i64) {
        let s = &mut self.streams[stream_index];
        let Some(video) = &s.video else { return };
        let framing = video.framing;
        let index_kf = if self.index_loaded && (decode_index as usize) < s.sizes.len() {
            Some(s.sizes[decode_index as usize] & 0x8000_0000 == 0)
        } else {
            None
        };
        let (out, keyframe) = framing.frame(data, index_kf.unwrap_or(decode_index == 0));
        if out.is_empty() {
            return;
        }
        if s.reorder.is_none() {
            self.pending.push(Packet {
                track: s.index,
                pts_ns: s.ns(decode_index) - s.ns(0),
                duration_ns: s.track.default_duration_ns,
                keyframe,
                data: out,
                ..Default::default()
            });
            return;
        }
        let units = nal::length_prefixed_units(&out, framing.length_size());
        let picture = s.counter.as_mut().and_then(|c| c.picture(&out, &units));
        s.held.push((out, keyframe));
        let indexes = s.reorder.as_mut().map(|r| r.push(picture, decode_index)).unwrap_or_default();
        Self::release_stream(s, &indexes, &mut self.pending);
    }

    fn release_stream(s: &mut Stream, indexes: &[i64], pending: &mut Vec<Packet>) {
        if indexes.is_empty() {
            return;
        }
        let take = indexes.len().min(s.held.len());
        let zero_ns = s.ns(0);
        for (i, &display) in indexes.iter().take(take).enumerate() {
            let (data, keyframe) = std::mem::take(&mut s.held[i]);
            pending.push(Packet {
                track: s.index,
                pts_ns: s.ns(display) - zero_ns,
                duration_ns: s.track.default_duration_ns,
                keyframe,
                data,
                ..Default::default()
            });
        }
        s.held.drain(..take);
    }

    fn process_audio(&mut self, stream_index: usize, data: Vec<u8>, pts_ns: i64) {
        let s = &mut self.streams[stream_index];
        if s.splitter.is_none() {
            self.pending.push(Packet { track: s.index, pts_ns, duration_ns: None, keyframe: true, data, ..Default::default() });
            return;
        }
        if let Some(splitter) = &mut s.splitter {
            splitter.push(&data, Some(pts_ns));
        }
        Self::drain_stream(s, false, &mut self.pending);
    }

    fn drain_stream(s: &mut Stream, final_drain: bool, pending: &mut Vec<Packet>) {
        let Some(splitter) = &mut s.splitter else { return };
        while let Some(frame) = splitter.next(final_drain) {
            let Some(pts_ns) = frame.pts_ns else { continue };
            pending.push(Packet {
                track: s.index,
                pts_ns,
                duration_ns: Some(frame.header.duration_ns()),
                keyframe: true,
                data: frame.data,
                ..Default::default()
            });
        }
    }

    fn recount(&mut self, offset: i64) {
        if !self.index_loaded {
            let saved = self.cursor.position();
            self.load_index();
            self.cursor.seek(saved);
        }
        for s in &mut self.streams {
            if s.offsets.is_empty() {
                continue;
            }
            let count = count_before(offset, &s.offsets);
            if count == 0 && offset > s.offsets[0] {
                continue;
            }
            s.chunks = count as i64;
            s.bytes = s.sizes[..count].iter().map(|&sz| (sz & 0x7FFF_FFFF) as i64).sum();
        }
    }

    fn prime_order(&mut self, stream_index: usize, target: usize) {
        let (framing, codec, start) = {
            let s = &self.streams[stream_index];
            let Some(framing) = s.video.as_ref().map(|v| v.framing) else { return };
            let Some(codec) = framing.codec() else { return };
            let mut found = None;
            let lo = target.saturating_sub(3000);
            for k in (lo..=target).rev() {
                if s.sizes[k] & 0x8000_0000 == 0 && (k == 0 || self.is_restart(s, k, framing, codec)) {
                    found = Some(k);
                    break;
                }
            }
            (framing, codec, found)
        };
        let _ = codec;
        let Some(start) = start else { return };
        if start >= target {
            return;
        }
        for k in start..target {
            let (offset, size) = {
                let s = &self.streams[stream_index];
                (s.offsets[k], (s.sizes[k] & 0x7FFF_FFFF) as usize)
            };
            if size == 0 {
                continue;
            }
            let mut picture = None;
            for limit in [4096usize, 1 << 20] {
                let Some(head) = self.cursor.source.read(io::add(offset, 8), size.min(limit)) else { break };
                let s = &mut self.streams[stream_index];
                picture = framing.units(&head).and_then(|(_, units)| s.counter.as_mut()?.picture(&head, &units));
                if picture.is_some() || size <= limit {
                    break;
                }
            }
            let s = &mut self.streams[stream_index];
            if let Some(reorder) = &mut s.reorder {
                reorder.prime(picture, k as i64);
            }
        }
    }

    fn is_restart(&self, s: &Stream, k: usize, framing: NalFraming, codec: NalCodec) -> bool {
        let size = (s.sizes[k] & 0x7FFF_FFFF) as usize;
        if size == 0 {
            return false;
        }
        let Some(head) = self.cursor.source.read(io::add(s.offsets[k], 8), size.min(4096)) else { return false };
        let Some((_, units)) = framing.units(&head) else { return false };
        for u in &units {
            let t = codec.unit_type(head[u.start]);
            match codec {
                NalCodec::H264 => {
                    if t == 5 {
                        return true;
                    }
                    if t == 1 {
                        return false;
                    }
                }
                NalCodec::Hevc => {
                    if (16..=20).contains(&t) {
                        return true;
                    }
                    if t < 32 {
                        return false;
                    }
                }
            }
        }
        false
    }

    fn restart(&mut self) {
        for s in &mut self.streams {
            s.chunks = 0;
            s.bytes = 0;
        }
        self.cursor.seek(self.movi_start + 4);
    }

    fn load_index(&mut self) {
        self.index_loaded = true;
        if self.streams.iter().any(|s| !s.super_index.is_empty()) {
            for i in 0..self.streams.len() {
                self.read_standard_indexes(i);
            }
        } else if let Some(idx1) = self.idx1 {
            self.read_idx1(idx1);
        }
        if self.streams.iter().all(|s| s.offsets.is_empty()) {
            self.scan_chunks();
        }
    }

    fn read_standard_indexes(&mut self, stream_index: usize) {
        let super_index = self.streams[stream_index].super_index.clone();
        let file_size = self.cursor.size();
        for at in super_index {
            let Some(head) = self.cursor.source.read(at, 32) else { continue };
            if head.len() != 32 || &head[0..2] != b"ix" {
                continue;
            }
            let longs = io::u16_le(&head, 8);
            let entries = io::u32_le(&head, 12) as usize;
            let base = io::i64_le(&head, 20);
            if longs != 2 || entries == 0 || (entries as i64) * 8 > file_size - io::add(at, 32) {
                continue;
            }
            let Some(body) = self.cursor.source.read(at + 32, entries * 8) else { continue };
            let s = &mut self.streams[stream_index];
            s.offsets.reserve(entries);
            s.sizes.reserve(entries);
            for e in 0..entries {
                s.offsets.push(io::add(base, io::u32_le(&body, e * 8) as i64) - 8);
                s.sizes.push(io::u32_le(&body, e * 8 + 4));
            }
        }
    }

    fn read_idx1(&mut self, idx1: (i64, i64)) {
        let file_size = self.cursor.size();
        let max_count = ((file_size - idx1.0).max(0) / 16) as usize;
        let count = (idx1.1.max(0) as usize / 16).min(max_count);
        if count == 0 {
            return;
        }
        let Some(body) = self.cursor.source.read(idx1.0, count * 16) else { return };
        let first_offset = io::u32_le(&body, 8) as i64;
        let first_id = &body[0..4];
        let relative = self.cursor.source.read(io::add(self.movi_start, first_offset), 4).as_deref() == Some(first_id);
        let base = if relative { self.movi_start } else { 0 };
        for e in 0..count {
            let entry = e * 16;
            let (Some(tens), Some(ones)) = (digit(body[entry]), digit(body[entry + 1])) else { continue };
            let idx = tens * 10 + ones;
            if idx >= self.streams.len() {
                continue;
            }
            let s = &mut self.streams[idx];
            let key = io::u32_le(&body, entry + 4) & 0x10 != 0;
            s.offsets.push(io::add(base, io::u32_le(&body, entry + 8) as i64));
            s.sizes.push((io::u32_le(&body, entry + 12) & 0x7FFF_FFFF) | if key { 0 } else { 0x8000_0000 });
        }
    }

    fn scan_chunks(&mut self) {
        let saved = self.cursor.position();
        self.cursor.seek(self.movi_start + 4);
        while let Some(chunk) = self.next_chunk() {
            let key = {
                let s = &self.streams[chunk.stream_index];
                if s.is_video {
                    if let Some(head) = self.cursor.source.read(chunk.data_offset, chunk.size.min(4096)) {
                        s.video.as_ref().and_then(|v| v.framing.is_keyframe(&head)).unwrap_or_else(|| s.offsets.is_empty())
                    } else {
                        true
                    }
                } else {
                    true
                }
            };
            let s = &mut self.streams[chunk.stream_index];
            s.offsets.push(chunk.header_offset);
            s.sizes.push(((chunk.size as u32) & 0x7FFF_FFFF) | if key { 0 } else { 0x8000_0000 });
        }
        self.cursor.seek(saved);
    }
}

impl Reader for AviReader {
    fn container(&self) -> Container {
        Container::Avi
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn capabilities(&self) -> u32 {
        CAP_KEYFRAME_INDEX
    }

    fn keyframe_times_ns(&mut self, track: i64) -> Option<Vec<i64>> {
        if !self.index_loaded {
            self.load_index();
        }
        let Some(s) = self.streams.iter().find(|s| s.index == track && s.is_video) else {
            return Some(Vec::new());
        };
        if s.reorder.is_some() || s.sizes.is_empty() {
            return Some(Vec::new());
        }
        let zero_ns = s.ns(0);
        let mut out = Vec::new();
        for (k, &sz) in s.sizes.iter().enumerate() {
            if sz & 0x8000_0000 == 0 {
                out.push(s.ns(k as i64) - zero_ns);
            }
        }
        Some(out)
    }

    fn seek(&mut self, ns: i64, video_track: Option<i64>) {
        self.pending.clear();
        self.pending_head = 0;
        self.flushed = false;
        for s in &mut self.streams {
            s.reset();
        }
        if !self.index_loaded {
            self.load_index();
        }
        let anchor_idx = video_track
            .and_then(|vt| self.streams.iter().position(|s| s.index == vt))
            .or_else(|| self.streams.iter().position(|s| s.is_video))
            .or_else(|| self.streams.iter().position(|s| s.track.kind == TrackKind::Audio));
        let Some(anchor_idx) = anchor_idx else {
            self.restart();
            return;
        };
        if ns <= 0 || self.streams[anchor_idx].offsets.is_empty() {
            self.restart();
            return;
        }
        let (chosen, bytes_at_chosen, offset, need_prime) = {
            let anchor = &self.streams[anchor_idx];
            let mut chosen = 0usize;
            let mut bytes = 0i64;
            let mut bytes_at_chosen = 0i64;
            let zero_ns = anchor.ns(0);
            for k in 0..anchor.offsets.len() {
                let units = if anchor.is_video || anchor.sample_size == 0 { k as i64 } else { bytes / anchor.sample_size };
                if anchor.ns(units) - zero_ns > ns {
                    break;
                }
                if anchor.sizes[k] & 0x8000_0000 == 0 {
                    chosen = k;
                    bytes_at_chosen = bytes;
                }
                bytes += (anchor.sizes[k] & 0x7FFF_FFFF) as i64;
            }
            (chosen, bytes_at_chosen, anchor.offsets[chosen], anchor.reorder.is_some())
        };
        if need_prime {
            self.prime_order(anchor_idx, chosen);
        }
        for i in 0..self.streams.len() {
            if i == anchor_idx {
                self.streams[i].chunks = chosen as i64;
                self.streams[i].bytes = bytes_at_chosen;
                continue;
            }
            let s = &mut self.streams[i];
            let count = count_before(offset, &s.offsets);
            s.chunks = count as i64;
            s.bytes = s.sizes[..count].iter().map(|&sz| (sz & 0x7FFF_FFFF) as i64).sum();
        }
        self.cursor.seek(offset);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending_head >= self.pending.len() {
            self.pending.clear();
            self.pending_head = 0;
            let Some(chunk) = self.next_chunk() else {
                if self.flushed {
                    return None;
                }
                self.flushed = true;
                for i in 0..self.streams.len() {
                    Self::drain_stream(&mut self.streams[i], true, &mut self.pending);
                    let indexes = self.streams[i].reorder.as_mut().map(|r| r.flush()).unwrap_or_default();
                    Self::release_stream(&mut self.streams[i], &indexes, &mut self.pending);
                }
                if self.pending.is_empty() {
                    return None;
                }
                break;
            };
            if self.streams[chunk.stream_index].track.kind == TrackKind::Other {
                continue;
            }
            if chunk.resynced {
                self.recount(chunk.header_offset);
            }
            let (is_video, units, pts_ns) = {
                let s = &mut self.streams[chunk.stream_index];
                let units = if s.is_video {
                    s.chunks
                } else if s.sample_size > 0 {
                    s.bytes / s.sample_size
                } else {
                    s.chunks
                };
                s.chunks += 1;
                s.bytes += chunk.size as i64;
                (s.is_video, units, s.ns(units) - s.ns(0))
            };
            if chunk.size == 0 {
                continue;
            }
            let Some(data) = self.cursor.source.read(chunk.data_offset, chunk.size) else { continue };
            if is_video {
                self.process_video(chunk.stream_index, data, units);
            } else {
                self.process_audio(chunk.stream_index, data, pts_ns);
            }
        }
        let p = std::mem::take(&mut self.pending[self.pending_head]);
        self.pending_head += 1;
        Some(p)
    }
}

#[inline]
fn digit(c: u8) -> Option<usize> {
    if (48..=57).contains(&c) { Some((c - 48) as usize) } else { None }
}

fn count_before(offset: i64, offsets: &[i64]) -> usize {
    let (mut lo, mut hi) = (0usize, offsets.len());
    while lo < hi {
        let mid = (lo + hi) / 2;
        if offsets[mid] < offset {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    lo
}
