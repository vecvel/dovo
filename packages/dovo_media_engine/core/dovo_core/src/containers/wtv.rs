//! Windows Recorded TV (`.wtv`) reader: 4 KB sector file system, timeline chunks with
//! DirectShow stream descriptors, timestamps, index tables, and elementary stream assemblers.

use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;

use crate::codec::audio_frames::FrameSplitter;
use crate::codec::directshow::{self, DirectShowStream, guid};
use crate::codec::nal::{self, ParameterSets};
use crate::codec::riff::NalFraming;
use crate::codec::sniff;
use crate::containers::mpeg_ps::{AccessUnit, AssemblerCodec, PsVideoAssembler};
use crate::io::{self, ByteSource, Cursor, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

const SIGNATURE: [u8; 16] = guid("2000D8B7-4937-11DA-A64E-0007E95EAD8D");
const DIRECTORY_ENTRY: [u8; 16] = guid("9174B792-7059-4470-88DF-063B82CC213D");
const TIMESTAMP_CHUNK: [u8; 16] = guid("1BE6055B-A997-4349-8817-1A655A298A97");
const DATA_CHUNK: [u8; 16] = guid("C2D2C395-9A7E-11DA-8BF7-0007E95EAD8D");
const DESCRIPTOR_CHUNK: [u8; 16] = guid("2313A4ED-BF2D-454F-AD8A-D95BA7F91FEE");
const STREAM_CHUNK: [u8; 16] = guid("C2D2C3A2-9A7E-11DA-8BF7-0007E95EAD8D");
const LANGUAGE_CHUNK: [u8; 16] = guid("E292666D-9C02-448D-AA8D-781A93FDC395");

/// One file of a WTV file system, as bytes.
struct WtvFileSource {
    parent: Source,
    sectors: Vec<i64>,
    sector_size: i64,
    size: i64,
}

impl WtvFileSource {
    fn new(parent: Source, first_sector: i64, length: u64, depth: u32) -> Option<WtvFileSource> {
        let sector_size = if length & (1 << 63) != 0 { 4096 } else { 262_144 };
        let read_table = |sector: i64| -> Vec<i64> {
            let Some(d) = parent.read(io::mul(sector, 4096), 4096) else { return Vec::new() };
            (0..4096).step_by(4).map(|o| io::u32_le(&d, o) as i64).filter(|&v| v != 0).collect()
        };
        let sectors = match depth {
            0 => vec![first_sector],
            1 => read_table(first_sector),
            2 => read_table(first_sector).into_iter().take(1024).flat_map(read_table).collect(),
            _ => return None,
        };
        if sectors.is_empty() {
            return None;
        }
        let mut seen = HashSet::with_capacity(sectors.len());
        if !sectors.iter().all(|&s| seen.insert(s)) {
            return None;
        }
        let wanted = (length & 0xFFFF_FFFF_FFFF) as i64;
        let size = wanted.min(io::mul(sectors.len() as i64, sector_size));
        Some(WtvFileSource { parent, sectors, sector_size, size })
    }

    fn open_named(name: &str, root: &[u8], parent: &Source) -> Option<Arc<dyn ByteSource>> {
        let wanted: Vec<u16> = name.encode_utf16().collect();
        let mut i = 0usize;
        while i + 48 <= root.len() {
            if root[i..i + 16] != DIRECTORY_ENTRY {
                return None;
            }
            let entry_len = io::u16_le(root, i + 16) as usize;
            let length = io::u64_le(root, i + 24);
            let chars = io::u32_le(root, i + 32) as usize;
            if entry_len == 0 || chars > (root.len() - (i + 48)) / 2 {
                return None;
            }
            let mut utf16 = Vec::with_capacity(chars);
            for k in 0..chars {
                let c = io::u16_le(root, i + 40 + 2 * k);
                if c == 0 {
                    break;
                }
                utf16.push(c);
            }
            if utf16 == wanted {
                let first = io::u32_le(root, i + 40 + 2 * chars) as i64;
                let depth = io::u32_le(root, i + 44 + 2 * chars);
                return Self::new(parent.clone(), first, length, depth).map(|s| Arc::new(s) as Arc<dyn ByteSource>);
            }
            i += entry_len;
        }
        None
    }
}

impl ByteSource for WtvFileSource {
    fn size(&self) -> i64 {
        self.size
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !io::in_bounds(self.size, offset, count) {
            return None;
        }
        let mut out = Vec::with_capacity(count);
        let mut at = offset;
        let end = offset + count as i64;
        while at < end {
            let k = (at / self.sector_size) as usize;
            let within = at % self.sector_size;
            let take = (self.sector_size - within).min(end - at) as usize;
            if k >= self.sectors.len() {
                return None;
            }
            let part = self.parent.read(io::add(io::mul(self.sectors[k], 4096), within), take)?;
            out.extend_from_slice(&part);
            at += take as i64;
        }
        Some(out)
    }
}

struct Stream {
    track: Track,
    video: Option<PsVideoAssembler>,
    framing: Option<NalFraming>,
    splitter: Option<FrameSplitter>,
    await_keyframe: bool,
    sent_format: bool,
    last_pts_ns: Option<i64>,
}

impl Stream {
    fn new(track: Track) -> Stream {
        Stream { track, video: None, framing: None, splitter: None, await_keyframe: false, sent_format: false, last_pts_ns: None }
    }
}

struct Chunk {
    guid: [u8; 16],
    stream: i64,
    offset: i64,
    length: usize,
}

impl Chunk {
    fn payload(&self) -> i64 {
        self.offset + 32
    }

    fn next(&self) -> i64 {
        io::add(self.offset, ((self.length + 7) & !7) as i64)
    }
}

pub struct WtvReader {
    timeline: Source,
    cursor: Cursor,
    streams: BTreeMap<i64, Stream>,
    tracks: Vec<Track>,
    duration_ns: i64,
    epoch: Option<i64>,
    stamps: BTreeMap<i64, Option<i64>>,
    pending: Vec<Packet>,
    pending_head: usize,
    flushed: bool,
    index: Vec<(i64, i64)>,
}

impl WtvReader {
    pub fn open(source: Source) -> Option<WtvReader> {
        let head = source.read(0, 0x40)?;
        if head[0..16] != SIGNATURE {
            return None;
        }
        let root_size = io::u32_le(&head, 0x30) as usize;
        let root_sector = io::u32_le(&head, 0x38) as i64;
        if root_size == 0 || root_size > 4096 {
            return None;
        }
        let root = source.read(io::mul(root_sector, 4096), root_size)?;
        let timeline = WtvFileSource::open_named("timeline", &root, &source)?;
        let cursor = Cursor::with_chunk(timeline.clone(), 256 * 1024);
        let mut r = WtvReader {
            timeline,
            cursor,
            streams: BTreeMap::new(),
            tracks: Vec::new(),
            duration_ns: 0,
            epoch: None,
            stamps: BTreeMap::new(),
            pending: Vec::new(),
            pending_head: 0,
            flushed: false,
            index: Vec::new(),
        };
        r.describe_streams();
        if r.streams.is_empty() {
            return None;
        }
        r.tracks = r.streams.values().map(|s| s.track.clone()).collect();
        r.read_index(&root, &source);
        r.duration_ns = r.estimate_duration();
        r.seek(0, None);
        Some(r)
    }

    fn chunk_at(&self, at: i64) -> Option<Chunk> {
        let b = self.timeline.read(at, 24)?;
        let length = io::u32_le(&b, 16) as usize;
        if !(32..64 << 20).contains(&length) {
            return None;
        }
        Some(Chunk {
            guid: b[0..16].try_into().unwrap(),
            stream: (io::u32_le(&b, 20) & 0x7FFF) as i64,
            offset: at,
            length,
        })
    }

    fn chunk_from(&self, at: i64) -> Option<Chunk> {
        if let Some(c) = self.chunk_at(at) {
            return Some(c);
        }
        let mut probe = (at + 7) & !7;
        let limit = self.timeline.size().min(io::add(at, 8 << 20));
        while probe + 32 <= limit {
            if let Some(c) = self.chunk_at(probe) {
                if c.guid == DATA_CHUNK || c.guid == TIMESTAMP_CHUNK || c.guid == STREAM_CHUNK {
                    return Some(c);
                }
            }
            probe += 8;
        }
        None
    }

    fn describe_streams(&mut self) {
        let mut at = 0i64;
        let mut hops = 0usize;
        let size = self.timeline.size();
        while at + 32 <= size && hops < 200_000 {
            let Some(c) = self.chunk_from(at) else { break };
            hops += 1;
            if c.guid == DESCRIPTOR_CHUNK || c.guid == STREAM_CHUNK {
                self.describe(&c);
            } else if c.guid == LANGUAGE_CHUNK {
                if let Some(s) = self.streams.get_mut(&c.stream) {
                    if let Some(l) = self.timeline.read(c.payload() + 12, 3) {
                        if l.len() == 3 && l.iter().all(|b| b.is_ascii_alphabetic()) {
                            s.track.language = Some(String::from_utf8_lossy(&l).to_ascii_lowercase());
                        }
                    }
                }
            } else if c.guid == TIMESTAMP_CHUNK && self.epoch.is_none() && self.streams.contains_key(&c.stream) {
                if let Some(t) = self.timeline.read(c.payload() + 8, 8) {
                    let v = io::u64_le(&t, 0) as i64;
                    if v != -1 {
                        self.epoch = Some(v);
                    }
                }
            } else if c.guid == DATA_CHUNK && self.streams.contains_key(&c.stream) {
                if let Some(s) = self.streams.get_mut(&c.stream) {
                    if let Some(codec) = s.framing.and_then(|f| f.codec()) {
                        if s.track.codec_private.is_none() {
                            if let Some(data) = self.timeline.read(c.payload(), c.length - 32) {
                                let mut sets = ParameterSets::new(codec);
                                sets.collect(&data, &nal::annexb_units(&data));
                                if let (Some(record), Some(info)) = (sets.record(), sets.info()) {
                                    s.track.codec_private = Some(record);
                                    let rate = s.track.default_duration_ns;
                                    info.apply(&mut s.track);
                                    s.track.default_duration_ns = rate.or(s.track.default_duration_ns);
                                }
                            }
                        }
                    }
                    if s.track.codec_id.starts_with("V_MPEG") && s.track.codec_private.is_none() {
                        if let Some(data) = self.timeline.read(c.payload(), c.length - 32) {
                            if let Some(seq) = sniff::mpeg_sequence(&data) {
                                s.track.codec_private = Some(seq.header);
                                s.track.width = seq.width;
                                s.track.height = seq.height;
                                if !seq.mpeg2 {
                                    s.track.codec_id = "V_MPEG1".to_string();
                                }
                                if let Some(dw) = seq.display_width {
                                    s.track.display_width = Some(dw);
                                    s.track.display_height = Some(seq.height);
                                }
                            }
                        }
                    }
                }
                let mut has_video = false;
                let mut all_videos_ready = true;
                for s in self.streams.values() {
                    if s.track.kind == TrackKind::Video {
                        has_video = true;
                        if s.track.codec_private.is_none() {
                            all_videos_ready = false;
                        }
                    }
                }
                if hops > 20_000 || at > (16 << 20) || (has_video && all_videos_ready && hops > 64) {
                    break;
                }
            }
            at = c.next();
        }
    }

    fn describe(&mut self, c: &Chunk) {
        if self.streams.contains_key(&c.stream) {
            return;
        }
        let read_len = (c.length - 32).min(1 << 20);
        let Some(b) = self.timeline.read(c.payload(), read_len) else { return };
        let at = if c.guid == DESCRIPTOR_CHUNK { 28usize } else { 12usize };
        if at + 64 > b.len() {
            return;
        }
        let size = io::u32_le(&b, at + 60) as usize;
        if size > b.len() - (at + 64) {
            return;
        }
        let Some(parsed) = directshow::stream(&b[at..at + 16], &b[at + 16..at + 32], &b[at + 44..at + 60], &b[at + 64..at + 64 + size])
        else {
            return;
        };
        let mut s = match parsed {
            DirectShowStream::Video(v) => {
                let mut st = Stream::new(v.track.clone());
                match v.track.codec_id.as_str() {
                    "V_MPEG2" | "V_MPEG1" => st.video = Some(PsVideoAssembler::new(AssemblerCodec::Mpeg12)),
                    nal::H264_ID => {
                        st.video = Some(PsVideoAssembler::new(AssemblerCodec::H264));
                        st.framing = Some(NalFraming::AnnexB(nal::NalCodec::H264));
                    }
                    nal::HEVC_ID => {
                        st.video = Some(PsVideoAssembler::new(AssemblerCodec::Hevc));
                        st.framing = Some(NalFraming::AnnexB(nal::NalCodec::Hevc));
                    }
                    "V_MPEG4/ISO/ASP" => st.video = Some(PsVideoAssembler::new(AssemblerCodec::Mpeg4)),
                    _ => {}
                }
                st
            }
            DirectShowStream::Audio(t, framing) => {
                let mut st = Stream::new(t);
                st.splitter = framing.map(FrameSplitter::new);
                st
            }
            DirectShowStream::Subtitle(t) => Stream::new(t),
        };
        s.track.number = c.stream;
        s.track.is_default = !self.streams.values().any(|o| o.track.kind == s.track.kind);
        self.streams.insert(c.stream, s);
    }

    fn read_index(&mut self, root: &[u8], source: &Source) {
        let Some(times) = WtvFileSource::open_named("table.0.entries.time", root, source) else { return };
        let Some(events) = WtvFileSource::open_named("timeline.table.0.entries.Events", root, source) else { return };
        if times.size() < 16 || times.size() >= (64 << 20) || events.size() >= (64 << 20) {
            return;
        }
        let Some(tb) = times.read(0, times.size() as usize) else { return };
        let Some(eb) = events.read(0, events.size() as usize) else { return };
        let read_i64 = |b: &[u8], i: usize| -> i64 { io::u64_le(b, i) as i64 };
        let mut frames_to_pos = Vec::with_capacity(eb.len() / 16);
        let mut k = 0usize;
        while k + 15 < eb.len() {
            frames_to_pos.push((read_i64(&eb, k), read_i64(&eb, k + 8)));
            k += 16;
        }
        if frames_to_pos.is_empty() {
            return;
        }
        let mut j = 0usize;
        let mut last = 0i64;
        let mut tk = 0usize;
        while tk + 15 < tb.len() {
            let time = read_i64(&tb, tk);
            let frame = read_i64(&tb, tk + 8);
            while j < frames_to_pos.len() && frames_to_pos[j].0 <= frame {
                last = frames_to_pos[j].1;
                j += 1;
            }
            self.index.push((time, last));
            tk += 16;
        }
    }

    fn estimate_duration(&self) -> i64 {
        if let Some(&(time, _)) = self.index.last() {
            if time > 0 {
                return time.wrapping_mul(100);
            }
        }
        let size = self.timeline.size();
        let mut at = (size - (4 << 20)).max(0) & !7;
        let mut latest: Option<i64> = None;
        while at + 32 <= size {
            let Some(c) = self.chunk_from(at) else { break };
            if c.guid == TIMESTAMP_CHUNK {
                if let Some(t) = self.timeline.read(c.payload() + 8, 8) {
                    let v = io::u64_le(&t, 0) as i64;
                    if v != -1 {
                        if let Some(epoch) = self.epoch {
                            let delta = v.wrapping_sub(epoch);
                            latest = Some(latest.map_or(delta, |m| m.max(delta)));
                        }
                    }
                }
            }
            at = c.next();
        }
        latest.unwrap_or(0).wrapping_mul(100)
    }

    fn flush(&mut self) -> bool {
        if self.flushed {
            return false;
        }
        self.flushed = true;
        for s in self.streams.values_mut() {
            if let Some(unit) = s.video.as_mut().and_then(|v| v.flush()) {
                Self::emit_video(s, unit, &mut self.pending);
            }
            if s.splitter.is_some() {
                Self::drain_audio(s, true, &mut self.pending);
            }
        }
        !self.pending.is_empty()
    }

    fn deliver(&mut self, stream: i64, data: &[u8], pts_ns: Option<i64>) {
        let Some(s) = self.streams.get_mut(&stream) else { return };
        if let Some(assembler) = &mut s.video {
            let units = assembler.push(data, pts_ns, None);
            for unit in units {
                Self::emit_video(s, unit, &mut self.pending);
            }
        } else if let Some(splitter) = &mut s.splitter {
            splitter.push(data, pts_ns);
            Self::drain_audio(s, false, &mut self.pending);
        } else if let Some(time) = pts_ns.or(s.last_pts_ns) {
            s.last_pts_ns = Some(time);
            self.pending.push(Packet { track: s.track.number, pts_ns: time, duration_ns: None, keyframe: true, data: data.to_vec(), ..Default::default() });
        }
    }

    fn emit_video(s: &mut Stream, unit: AccessUnit, pending: &mut Vec<Packet>) {
        let (out, key) = if let Some(framing) = s.framing {
            framing.frame(unit.bytes, false)
        } else {
            let kf = is_mpeg_keyframe(&unit.bytes);
            (unit.bytes, kf)
        };
        if s.await_keyframe {
            if !key {
                return;
            }
            s.await_keyframe = false;
        }
        let Some(pts) = unit.pts else { return };
        if out.is_empty() {
            return;
        }
        pending.push(Packet {
            track: s.track.number,
            pts_ns: pts,
            duration_ns: s.track.default_duration_ns,
            keyframe: key,
            data: out,
            dts_ns: unit.dts,
            ..Default::default()
        });
    }

    fn drain_audio(s: &mut Stream, final_drain: bool, pending: &mut Vec<Packet>) {
        let Some(splitter) = &mut s.splitter else { return };
        while let Some(frame) = splitter.next(final_drain) {
            let Some(pts) = frame.pts_ns else { continue };
            if !s.sent_format {
                s.sent_format = true;
                s.track.sample_rate = frame.header.sample_rate;
                s.track.channels = frame.header.channels;
                if s.track.codec_id == "A_AAC" {
                    s.track.codec_private = frame.header.config.clone();
                }
            }
            pending.push(Packet {
                track: s.track.number,
                pts_ns: pts,
                duration_ns: Some(frame.header.duration_ns()),
                keyframe: true,
                data: frame.data,
                ..Default::default()
            });
        }
    }

    fn first_timestamp(&self, at: i64) -> Option<i64> {
        let mut p = at;
        for _ in 0..4096 {
            let c = self.chunk_from(p)?;
            if c.guid == TIMESTAMP_CHUNK {
                if let Some(t) = self.timeline.read(c.payload() + 8, 8) {
                    let v = io::u64_le(&t, 0) as i64;
                    if v != -1 {
                        return Some(v.wrapping_sub(self.epoch.unwrap_or(v)));
                    }
                }
            }
            p = c.next();
        }
        None
    }
}

fn is_mpeg_keyframe(b: &[u8]) -> bool {
    let mut i = 0usize;
    while i + 5 < b.len() {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            if b[i + 3] == 0x00 {
                return ((b[i + 5] >> 3) & 7) == 1;
            }
            if b[i + 3] == 0xB6 {
                return (b[i + 4] >> 6) == 0;
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    false
}

impl Reader for WtvReader {
    fn container(&self) -> Container {
        Container::Wtv
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        self.pending.clear();
        self.pending_head = 0;
        self.flushed = false;
        self.stamps.clear();
        for s in self.streams.values_mut() {
            if let Some(v) = &mut s.video {
                v.reset();
            }
            if let Some(sp) = &mut s.splitter {
                sp.reset();
            }
            s.await_keyframe = s.track.kind == TrackKind::Video;
            s.last_pts_ns = None;
        }
        if ns <= 0 {
            self.cursor.seek(0);
            for s in self.streams.values_mut() {
                s.await_keyframe = false;
            }
            return;
        }
        let target = ns / 100;
        let early = (target - 20_000_000).max(0);
        if let Some(&(_, pos)) = self.index.iter().rev().find(|&&(t, _)| t <= early) {
            self.cursor.seek(pos);
            return;
        }
        let (mut lo, mut hi) = (0i64, self.timeline.size());
        for _ in 0..40 {
            if hi - lo <= (1 << 20) {
                break;
            }
            let mid = ((lo + hi) / 2) & !7;
            match self.first_timestamp(mid) {
                None => hi = mid,
                Some(t) if t < early => lo = mid,
                Some(_) => hi = mid,
            }
        }
        self.cursor.seek(lo);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        let size = self.timeline.size();
        while self.pending_head >= self.pending.len() {
            self.pending.clear();
            self.pending_head = 0;
            let pos = self.cursor.position();
            let c = if pos + 32 <= size { self.chunk_from(pos) } else { None };
            let Some(c) = c else {
                if !self.flush() {
                    return None;
                }
                continue;
            };
            self.cursor.seek(c.next());
            if c.guid == TIMESTAMP_CHUNK {
                if let Some(t) = self.timeline.read(c.payload() + 8, 8) {
                    let v = io::u64_le(&t, 0) as i64;
                    if v != -1 && self.epoch.is_none() {
                        self.epoch = Some(v);
                    }
                    self.stamps.insert(c.stream, if v == -1 { None } else { Some(v.wrapping_sub(self.epoch.unwrap_or(v))) });
                }
            } else if c.guid == DATA_CHUNK && c.length > 32 && self.streams.contains_key(&c.stream) {
                if let Some(data) = self.timeline.read(c.payload(), c.length - 32) {
                    let pts = self.stamps.remove(&c.stream).flatten().map(|t| t.wrapping_mul(100));
                    self.deliver(c.stream, &data, pts);
                }
            }
        }
        let p = std::mem::take(&mut self.pending[self.pending_head]);
        self.pending_head += 1;
        Some(p)
    }
}
