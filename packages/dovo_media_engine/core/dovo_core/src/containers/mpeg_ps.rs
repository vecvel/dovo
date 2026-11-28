//! MPEG program stream reader: `.mpg` / `.mpeg` files (ISO/IEC 11172-1 system streams and
//! ISO/IEC 13818-1 program streams) and DVD `.vob` files.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::Path;

use crate::codec::audio_frames::{FrameKind, FrameSplitter};
use crate::codec::latm::LatmFramer;
use crate::codec::{m4v, nal, sniff};
use crate::io::{self, Cursor, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum VideoCodec {
    Mpeg12,
    Mpeg4,
    H264,
    Hevc,
}

impl VideoCodec {
    fn as_assembler(self) -> AssemblerCodec {
        match self {
            VideoCodec::Mpeg12 => AssemblerCodec::Mpeg12,
            VideoCodec::Mpeg4 => AssemblerCodec::Mpeg4,
            VideoCodec::H264 => AssemblerCodec::H264,
            VideoCodec::Hevc => AssemblerCodec::Hevc,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum StreamKind {
    Video(VideoCodec),
    Framed(FrameKind),
    Latm,
    Lpcm,
    Subpicture,
}

struct Stream {
    key: i64,
    kind: StreamKind,
    track: Track,
    splitter: Option<FrameSplitter>,
    latm: Option<LatmFramer>,
    assembler: Option<PsVideoAssembler>,
    params: Option<nal::ParameterSets>,
    seen: bool,
    probe_times: Vec<i64>,
    last_dts_ns: Option<i64>,
    saw_b: bool,
    carry: Vec<u8>,
    lpcm_bits: i64,
    spu: Vec<u8>,
    spu_pts: Option<i64>,
}

impl Stream {
    fn new(key: i64, kind: StreamKind) -> Stream {
        let mut track = Track { number: key, ..Default::default() };
        let mut splitter = None;
        let mut latm = None;
        let mut assembler = None;
        let mut params = None;
        match kind {
            StreamKind::Video(codec) => {
                track.kind = TrackKind::Video;
                assembler = Some(PsVideoAssembler::new(codec.as_assembler()));
                match codec {
                    VideoCodec::H264 => params = Some(nal::ParameterSets::new(nal::NalCodec::H264)),
                    VideoCodec::Hevc => params = Some(nal::ParameterSets::new(nal::NalCodec::Hevc)),
                    _ => {}
                }
            }
            StreamKind::Framed(k) => {
                track.kind = TrackKind::Audio;
                splitter = Some(FrameSplitter::new(k));
            }
            StreamKind::Latm => {
                track.kind = TrackKind::Audio;
                latm = Some(LatmFramer::new());
            }
            StreamKind::Lpcm => {
                track.kind = TrackKind::Audio;
                track.codec_id = "A_PCM/INT/BIG".to_string();
            }
            StreamKind::Subpicture => {
                track.kind = TrackKind::Subtitle;
                track.codec_id = "S_VOBSUB".to_string();
                track.is_default = false;
            }
        }
        Stream {
            key,
            kind,
            track,
            splitter,
            latm,
            assembler,
            params,
            seen: false,
            probe_times: Vec::new(),
            last_dts_ns: None,
            saw_b: false,
            carry: Vec::new(),
            lpcm_bits: 16,
            spu: Vec::new(),
            spu_pts: None,
        }
    }

    fn reset(&mut self) {
        if let Some(s) = &mut self.splitter {
            s.reset();
        }
        if let Some(l) = &mut self.latm {
            l.reset();
        }
        if let Some(a) = &mut self.assembler {
            a.reset();
        }
        self.last_dts_ns = None;
        self.carry.clear();
        self.spu.clear();
        self.spu_pts = None;
    }

    fn ready(&self) -> bool {
        match self.kind {
            StreamKind::Video(_) => self.track.width > 0 && self.probe_times.len() >= 2,
            _ => self.seen,
        }
    }
}

enum Unit {
    Pack(i64),
    Pes { id: i64, bytes: Vec<u8> },
}

pub struct MpegPsReader {
    tracks: Vec<Track>,
    duration_ns: i64,
    cursor: Cursor,
    start: i64,
    streams: BTreeMap<i64, Stream>,
    map_types: BTreeMap<i64, i64>,
    base: i64,
    probing: bool,
    pending: VecDeque<Packet>,
    flushed: bool,
    last_pack_clock: i64,
    previous_pack_clock: Option<i64>,
    clock_offset: i64,
}

const PTS_MASK: i64 = (1i64 << 33) - 1;

impl MpegPsReader {
    pub fn open(source: Source) -> Option<MpegPsReader> {
        let head_len = source.size().min(64 * 1024) as usize;
        let head = source.read(0, head_len)?;
        if head.len() < 5 {
            return None;
        }
        let first = (0..head.len() - 4).find(|&i| head[i] == 0 && head[i + 1] == 0 && head[i + 2] == 1 && head[i + 3] == 0xBA)?;
        let start = first as i64;
        let mut cursor = Cursor::new(source.clone());
        cursor.seek(start);
        let mut r = MpegPsReader {
            tracks: Vec::new(),
            duration_ns: 0,
            cursor,
            start,
            streams: BTreeMap::new(),
            map_types: BTreeMap::new(),
            base: 0,
            probing: true,
            pending: VecDeque::new(),
            flushed: false,
            last_pack_clock: 0,
            previous_pack_clock: None,
            clock_offset: 0,
        };
        r.probe();
        if r.tracks.is_empty() {
            return None;
        }
        r.probing = false;
        r.read_duration();
        r.rewind(start);
        if let Some(path) = source.file_path() {
            if let Some(palette) = Self::disc_palette_for_vob(path) {
                r.use_disc_palette(&palette);
            }
        }
        Some(r)
    }

    fn next_unit(&mut self) -> Option<Unit> {
        loop {
            let head = self.cursor.peek(6)?;
            if head[0] != 0 || head[1] != 0 || head[2] != 1 {
                if !self.resync() {
                    return None;
                }
                continue;
            }
            let id = head[3] as i64;
            match id {
                0xBA => {
                    let offset = self.cursor.position();
                    let h = self.cursor.peek(14)?;
                    if h[4] & 0xC0 == 0x40 {
                        self.cursor.skip(14 + (h[13] & 7) as i64);
                        self.last_pack_clock = ((h[4] & 0x38) as i64) << 27
                            | ((h[4] & 0x03) as i64) << 28
                            | (h[5] as i64) << 20
                            | ((h[6] & 0xF8) as i64) << 12
                            | ((h[6] & 0x03) as i64) << 13
                            | (h[7] as i64) << 5
                            | (h[8] >> 3) as i64;
                    } else if h[4] & 0xF0 == 0x20 {
                        self.cursor.skip(12);
                        self.last_pack_clock = Self::timestamp(&h, 4);
                    } else {
                        self.cursor.skip(4);
                        continue;
                    }
                    return Some(Unit::Pack(offset));
                }
                0xB9 => {
                    self.cursor.skip(4);
                }
                0xBD | 0xC0..=0xEF => {
                    let length = ((head[4] as usize) << 8) | head[5] as usize;
                    if length == 0 {
                        self.cursor.skip(6);
                        continue;
                    }
                    let Some(data) = self.cursor.read(6 + length) else {
                        self.cursor.skip(6);
                        continue;
                    };
                    return Some(Unit::Pes { id, bytes: data });
                }
                0xBB..=0xFF => {
                    let length = ((head[4] as usize) << 8) | head[5] as usize;
                    if id == 0xBC {
                        if let Some(map) = self.cursor.peek(6 + length) {
                            self.read_stream_map(&map);
                        }
                    }
                    self.cursor.skip(6 + length as i64);
                }
                _ => {
                    self.cursor.skip(3);
                }
            }
        }
    }

    fn resync(&mut self) -> bool {
        let mut from = self.cursor.position() + 1;
        let size = self.cursor.size();
        while from + 4 < size {
            let count = (256 * 1024i64).min(size - from) as usize;
            if count <= 4 {
                return false;
            }
            let Some(data) = self.cursor.source.read(from, count) else { return false };
            if let Some(found) = (0..count - 3).find(|&i| data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 && data[i + 3] >= 0xB9) {
                self.cursor.seek(from + found as i64);
                return true;
            }
            from += (count - 3) as i64;
        }
        false
    }

    fn read_stream_map(&mut self, b: &[u8]) {
        if b.len() < 16 {
            return;
        }
        let info_length = ((b[8] as usize) << 8) | b[9] as usize;
        let mut i = 10 + info_length;
        if i + 2 > b.len() {
            return;
        }
        let map_length = ((b[i] as usize) << 8) | b[i + 1] as usize;
        i += 2;
        let end = (i + map_length).min(b.len());
        while i + 4 <= end {
            let ty = b[i] as i64;
            let id = b[i + 1] as i64;
            let length = ((b[i + 2] as usize) << 8) | b[i + 3] as usize;
            self.map_types.insert(id, ty);
            i += 4 + length;
        }
    }

    fn pes_header(d: &[u8]) -> Option<(usize, Option<i64>, Option<i64>)> {
        if d.len() < 9 {
            return None;
        }
        if d[6] & 0xC0 == 0x80 {
            let start = 9 + d[8] as usize;
            if start > d.len() {
                return None;
            }
            let flags = d[7];
            let pts = if flags & 0x80 != 0 && d.len() >= 14 { Some(Self::timestamp(d, 9)) } else { None };
            let dts = if flags & 0x40 != 0 && d.len() >= 19 { Some(Self::timestamp(d, 14)) } else { None };
            return Some((start, pts, dts));
        }
        let mut i = 6;
        while i < d.len() && d[i] == 0xFF && i < 6 + 16 {
            i += 1;
        }
        if i >= d.len() {
            return None;
        }
        if d[i] & 0xC0 == 0x40 {
            i += 2;
        }
        if i >= d.len() {
            return None;
        }
        let mut pts = None;
        let mut dts = None;
        if d[i] & 0xF0 == 0x20 && i + 5 <= d.len() {
            pts = Some(Self::timestamp(d, i));
            i += 5;
        } else if d[i] & 0xF0 == 0x30 && i + 10 <= d.len() {
            pts = Some(Self::timestamp(d, i));
            dts = Some(Self::timestamp(d, i + 5));
            i += 10;
        } else if d[i] == 0x0F {
            i += 1;
        }
        Some((i, pts, dts))
    }

    fn timestamp(b: &[u8], i: usize) -> i64 {
        (((b[i] >> 1) & 7) as i64) << 30
            | (b[i + 1] as i64) << 22
            | ((b[i + 2] >> 1) as i64) << 15
            | (b[i + 3] as i64) << 7
            | (b[i + 4] >> 1) as i64
    }

    fn signed_delta(raw: i64, reference: i64) -> i64 {
        let d = (raw - reference) & PTS_MASK;
        if d >= (1i64 << 32) { d - (1i64 << 33) } else { d }
    }

    fn ns(&self, raw: i64) -> i64 {
        Self::signed_delta(raw + self.clock_offset, self.base) * 100_000 / 9
    }

    fn follow_pack_clock(&mut self) {
        if let Some(previous) = self.previous_pack_clock {
            let step = Self::signed_delta(self.last_pack_clock, previous);
            if step < -9000 || step > 180_000 {
                self.clock_offset += previous + 3600 - self.last_pack_clock;
            }
        }
        self.previous_pack_clock = Some(self.last_pack_clock);
    }

    fn key(id: i64, payload: &[u8]) -> Option<(i64, usize)> {
        if id != 0xBD {
            return Some((id, 0));
        }
        let sub = *payload.first()? as i64;
        match sub {
            0x20..=0x3F => Some((0xBD00 | sub, 1)),
            0x80..=0x8F | 0x98..=0x9F | 0xC0..=0xCF => Some((0xBD00 | sub, 4)),
            0xA0..=0xA7 => Some((0xBD00 | sub, 7)),
            _ => None,
        }
    }

    fn make_stream(&self, id: i64, key: i64, payload: &[u8]) -> Option<Stream> {
        let ty = self.map_types.get(&id).copied();
        match id {
            0xE0..=0xEF => {
                let codec = match ty {
                    Some(0x01) | Some(0x02) => VideoCodec::Mpeg12,
                    Some(0x10) => VideoCodec::Mpeg4,
                    Some(0x1B) => VideoCodec::H264,
                    Some(0x24) => VideoCodec::Hevc,
                    _ => match sniff::detect(payload) {
                        Some(sniff::Sniffed::Mpeg4 { .. }) => VideoCodec::Mpeg4,
                        Some(sniff::Sniffed::H264) => VideoCodec::H264,
                        Some(sniff::Sniffed::Hevc) => VideoCodec::Hevc,
                        _ => VideoCodec::Mpeg12,
                    },
                };
                Some(Stream::new(key, StreamKind::Video(codec)))
            }
            0xC0..=0xDF => match ty {
                Some(0x0F) => Some(Stream::new(key, StreamKind::Framed(FrameKind::Adts))),
                Some(0x11) => Some(Stream::new(key, StreamKind::Latm)),
                _ => Some(Stream::new(key, StreamKind::Framed(FrameKind::Mpeg))),
            },
            _ => {
                let sub = key & 0xFF;
                match sub {
                    0x20..=0x3F => Some(Stream::new(key, StreamKind::Subpicture)),
                    0x80..=0x87 | 0xC0..=0xCF => Some(Stream::new(key, StreamKind::Framed(FrameKind::Ac3))),
                    0x88..=0x8F | 0x98..=0x9F => Some(Stream::new(key, StreamKind::Framed(FrameKind::Dts))),
                    _ => Some(Stream::new(key, StreamKind::Lpcm)),
                }
            }
        }
    }

    fn probe(&mut self) {
        let limit = self.start + 16 * 1024 * 1024;
        let mut units = 0usize;
        while self.cursor.position() < limit.min(self.cursor.size()) {
            if !self.step() {
                break;
            }
            units += 1;
            self.pending.clear();
            if units > 64 && !self.streams.is_empty() && self.streams.values().all(|s| s.ready()) {
                break;
            }
        }
        let keys: Vec<i64> = self.streams.keys().copied().collect();
        for k in keys {
            let needs = {
                let s = &self.streams[&k];
                if s.track.width != 0 {
                    None
                } else if let StreamKind::Video(codec) = s.kind {
                    s.assembler.as_ref().and_then(|a| a.gathered()).filter(|g| !g.is_empty()).map(|g| (codec, g))
                } else {
                    None
                }
            };
            if let Some((codec, gathered)) = needs {
                if let Some(mut s) = self.streams.remove(&k) {
                    self.describe(&mut s, codec, &gathered);
                    if s.track.width > 0 {
                        s.seen = true;
                    }
                    self.streams.insert(k, s);
                }
            }
        }
        let firsts: Vec<i64> = self.streams.values().filter_map(|s| s.probe_times.first().copied()).collect();
        if let Some(&reference) = firsts.first() {
            self.base = firsts.iter().map(|&t| reference + Self::signed_delta(t, reference)).min().unwrap_or(reference);
        }
        let video_dims = self.streams.values().find_map(|s| match s.kind {
            StreamKind::Video(_) if s.track.width > 0 => Some((s.track.width, s.track.height)),
            _ => None,
        });
        let (vw, vh) = video_dims.unwrap_or((720, 576));
        let mut list = Vec::new();
        for s in self.streams.values_mut() {
            if matches!(s.kind, StreamKind::Video(_)) && s.track.width == 0 {
                continue;
            }
            if matches!(s.kind, StreamKind::Subpicture) {
                s.track.codec_private = Some(format!("size: {vw}x{vh}\n").into_bytes());
            } else if !s.seen {
                continue;
            }
            list.push(s.track.clone());
        }
        let mut audio_seen = false;
        let mut video_seen = false;
        for t in &mut list {
            match t.kind {
                TrackKind::Audio => {
                    t.is_default = !audio_seen;
                    audio_seen = true;
                }
                TrackKind::Video => {
                    t.is_default = !video_seen;
                    video_seen = true;
                }
                _ => t.is_default = false,
            }
        }
        let order = |k: TrackKind| match k {
            TrackKind::Video => 0,
            TrackKind::Audio => 1,
            _ => 2,
        };
        list.sort_by_key(|t| (order(t.kind), t.number));
        let known: BTreeSet<i64> = list.iter().map(|t| t.number).collect();
        self.streams.retain(|k, _| known.contains(k));
        self.tracks = list;
    }

    fn read_duration(&mut self) {
        let window = 4 * 1024 * 1024;
        self.cursor.seek(self.start.max(self.cursor.size() - window));
        let mut last: Option<i64> = None;
        while let Some(unit) = self.next_unit() {
            let Unit::Pes { id, bytes } = unit else { continue };
            let Some((start, Some(pts), _)) = Self::pes_header(&bytes) else { continue };
            let body = &bytes[start.min(bytes.len())..];
            let Some((key, _)) = Self::key(id, body) else { continue };
            if !self.streams.contains_key(&key) {
                continue;
            }
            let t = self.ns(pts);
            last = Some(last.map_or(t, |m| m.max(t)));
        }
        if let Some(last) = last.filter(|&v| v > 0) {
            let frame = self.tracks.iter().find(|t| t.kind == TrackKind::Video).and_then(|t| t.default_duration_ns).unwrap_or(0);
            self.duration_ns = last + frame;
        }
    }

    fn step(&mut self) -> bool {
        let Some(unit) = self.next_unit() else { return false };
        if matches!(unit, Unit::Pack(_)) && !self.probing {
            self.follow_pack_clock();
        }
        let Unit::Pes { id, bytes } = unit else { return true };
        let Some((header_start, pts, dts)) = Self::pes_header(&bytes) else { return true };
        if header_start >= bytes.len() {
            return true;
        }
        let body = &bytes[header_start..];
        let Some((key, skip)) = Self::key(id, body) else { return true };
        if skip >= body.len() {
            return true;
        }
        let payload = &body[skip..];
        if !self.streams.contains_key(&key) {
            if self.probing {
                if let Some(made) = self.make_stream(id, key, payload) {
                    self.streams.insert(key, made);
                } else {
                    return true;
                }
            } else {
                return true;
            }
        }
        let mut s = self.streams.remove(&key).unwrap();
        if self.probing {
            if let Some(pts) = pts {
                if s.probe_times.len() < 24 {
                    s.probe_times.push(pts);
                }
            }
        }
        match s.kind {
            StreamKind::Video(_) => {
                let aus = s.assembler.as_mut().map(|a| a.push(payload, pts, dts)).unwrap_or_default();
                for au in aus {
                    self.video(&mut s, au);
                }
            }
            StreamKind::Framed(_) => {
                let pts_ns = pts.map(|p| self.ns(p));
                if let Some(sp) = &mut s.splitter {
                    sp.push(payload, pts_ns);
                }
                self.drain_audio(&mut s, false);
            }
            StreamKind::Latm => {
                let pts_ns = pts.map(|p| self.ns(p));
                if let Some(l) = &mut s.latm {
                    l.push(payload, pts_ns);
                }
                self.drain_latm(&mut s);
            }
            StreamKind::Lpcm => {
                self.lpcm(&mut s, body, pts);
            }
            StreamKind::Subpicture => {
                self.subpicture(&mut s, payload, pts);
            }
        }
        self.streams.insert(key, s);
        true
    }

    fn emit(&mut self, packet: Packet) {
        if !self.probing {
            self.pending.push_back(packet);
        }
    }

    fn video(&mut self, s: &mut Stream, au: AccessUnit) {
        let StreamKind::Video(codec) = s.kind else { return };
        let bytes = au.bytes;
        if s.track.codec_id.is_empty() || s.track.width == 0 {
            self.describe(s, codec, &bytes);
        }
        if s.track.width > 0 {
            s.seen = true;
        }
        if self.probing || s.track.width <= 0 {
            return;
        }
        let frame = s.track.default_duration_ns.unwrap_or(40_000_000);
        let mut keyframe = false;
        let mut is_b = false;
        let data;
        match codec {
            VideoCodec::Mpeg12 => {
                for c in Self::codes(&bytes) {
                    if bytes[c] == 0xB3 {
                        keyframe = true;
                    }
                    if bytes[c] == 0x00 && c + 2 < bytes.len() {
                        let ty = (bytes[c + 2] >> 3) & 7;
                        if ty == 1 {
                            keyframe = true;
                        }
                        is_b = ty == 3;
                        break;
                    }
                }
                data = bytes;
            }
            VideoCodec::Mpeg4 => {
                for c in Self::codes(&bytes) {
                    if bytes[c] == 0xB6 && c + 1 < bytes.len() {
                        let ty = bytes[c + 1] >> 6;
                        keyframe = ty == 0;
                        is_b = ty == 2;
                        break;
                    }
                }
                data = bytes;
            }
            VideoCodec::H264 | VideoCodec::Hevc => {
                let nal = if codec == VideoCodec::H264 { nal::NalCodec::H264 } else { nal::NalCodec::Hevc };
                let units = nal::annexb_units(&bytes);
                if units.is_empty() {
                    return;
                }
                data = nal::length_prefixed(&bytes, &units, nal);
                keyframe = nal::is_keyframe(&bytes, &units, nal);
            }
        }
        if is_b {
            s.saw_b = true;
        }
        let mut pts = au.pts.map(|p| self.ns(p));
        let mut dts = au.dts.map(|d| self.ns(d));
        if dts.is_none() {
            if let Some(p) = pts {
                if is_b || !s.saw_b {
                    dts = Some(p);
                } else {
                    dts = Some(s.last_dts_ns.map_or(p, |l| l + frame));
                }
            } else {
                dts = Some(s.last_dts_ns.map_or(0, |l| l + frame));
            }
        }
        if pts.is_none() {
            pts = if is_b || !s.saw_b { dts } else { dts.map(|d| d + frame) };
        }
        s.last_dts_ns = dts;
        self.emit(Packet {
            track: s.key,
            pts_ns: pts.unwrap_or(0),
            duration_ns: s.track.default_duration_ns,
            keyframe,
            data,
            dts_ns: dts,
            ..Default::default()
        });
    }

    fn codes(b: &[u8]) -> Vec<usize> {
        let mut out = Vec::new();
        let mut i = 0;
        while i + 3 < b.len() {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                out.push(i + 3);
                i += 3;
            } else {
                i += 1;
            }
        }
        out
    }

    fn describe(&self, s: &mut Stream, codec: VideoCodec, bytes: &[u8]) {
        match codec {
            VideoCodec::Mpeg12 => {
                let codes = Self::codes(bytes);
                let Some(&seq) = codes.iter().find(|&&c| bytes[c] == 0xB3) else { return };
                if seq + 8 > bytes.len() {
                    return;
                }
                let w = ((bytes[seq + 1] as i64) << 4) | (bytes[seq + 2] >> 4) as i64;
                let h = (((bytes[seq + 2] & 0x0F) as i64) << 8) | bytes[seq + 3] as i64;
                let aspect = (bytes[seq + 4] >> 4) as usize;
                let rate_code = (bytes[seq + 4] & 0x0F) as usize;
                let mpeg2 = codes.iter().any(|&c| bytes[c] == 0xB5 && c + 1 < bytes.len() && (bytes[c + 1] >> 4) == 1);
                s.track.codec_id = if mpeg2 { "V_MPEG2" } else { "V_MPEG1" }.to_string();
                s.track.width = w;
                s.track.height = h;
                const RATES: [f64; 9] = [0.0, 24000.0 / 1001.0, 24.0, 25.0, 30000.0 / 1001.0, 30.0, 50.0, 60000.0 / 1001.0, 60.0];
                if rate_code > 0 && rate_code < RATES.len() {
                    s.track.default_duration_ns = Some((1_000_000_000.0 / RATES[rate_code]) as i64);
                }
                if mpeg2 && h > 0 {
                    let ratio = match aspect {
                        2 => Some(4.0 / 3.0),
                        3 => Some(16.0 / 9.0),
                        4 => Some(2.21),
                        _ => None,
                    };
                    if let Some(ratio) = ratio {
                        s.track.display_width = Some(io::int((h as f64 * ratio).round()));
                        s.track.display_height = Some(h);
                    }
                }
                let end = codes.iter().copied().find(|&c| c > seq && (bytes[c] == 0xB8 || bytes[c] == 0x00)).unwrap_or(bytes.len());
                let to = (end.saturating_sub(3)).min(bytes.len()).max(seq - 3);
                s.track.codec_private = Some(bytes[seq - 3..to].to_vec());
            }
            VideoCodec::Mpeg4 => {
                let Some(sniff::Sniffed::Mpeg4 { config: Some(config) }) = sniff::detect(bytes) else { return };
                let Some(vol) = m4v::Vol::first_in(&config) else { return };
                s.track.codec_id = "V_MPEG4/ISO/ASP".to_string();
                s.track.codec_private = Some(config);
                s.track.width = vol.width;
                s.track.height = vol.height;
                if vol.fixed_rate && vol.fixed_increment > 0 && vol.time_resolution > 0 {
                    s.track.default_duration_ns = Some(vol.fixed_increment * 1_000_000_000 / vol.time_resolution);
                }
            }
            VideoCodec::H264 | VideoCodec::Hevc => {
                let nal = if codec == VideoCodec::H264 { nal::NalCodec::H264 } else { nal::NalCodec::Hevc };
                let units = nal::annexb_units(bytes);
                if let Some(params) = &mut s.params {
                    if !params.collect(bytes, &units) {
                        return;
                    }
                    let Some(record) = params.record() else { return };
                    s.track.codec_id = nal.codec_id().to_string();
                    s.track.codec_private = Some(record);
                    if let Some(info) = params.info() {
                        info.apply(&mut s.track);
                    }
                }
            }
        }
        if s.track.default_duration_ns.is_none() && s.track.width > 0 {
            let mut sorted = s.probe_times.clone();
            sorted.sort_unstable();
            if let Some(step) = sorted.windows(2).map(|w| w[1] - w[0]).filter(|&d| d > 0).min() {
                s.track.default_duration_ns = Some(step * 100_000 / 9);
            }
        }
    }

    fn drain_audio(&mut self, s: &mut Stream, final_frame: bool) {
        let mut out = Vec::new();
        if let Some(sp) = &mut s.splitter {
            while let Some(frame) = sp.next(final_frame) {
                if !s.seen {
                    s.seen = true;
                    let h = &frame.header;
                    s.track.codec_id = h.codec_id.clone();
                    s.track.sample_rate = h.sample_rate;
                    s.track.channels = h.channels;
                    s.track.codec_private = h.config.clone();
                }
                if let Some(pts) = frame.pts_ns {
                    out.push(Packet {
                        track: s.key,
                        pts_ns: pts,
                        duration_ns: Some(frame.header.duration_ns()),
                        keyframe: true,
                        data: frame.data,
                        ..Default::default()
                    });
                }
            }
        }
        for p in out {
            self.emit(p);
        }
    }

    fn drain_latm(&mut self, s: &mut Stream) {
        let mut out = Vec::new();
        if let Some(latm) = &mut s.latm {
            while let Some(frame) = latm.next() {
                if !s.seen {
                    s.seen = true;
                    s.track.codec_id = "A_AAC".to_string();
                    s.track.sample_rate = frame.sample_rate;
                    s.track.channels = frame.channels;
                    s.track.codec_private = Some(frame.config.clone());
                }
                if let Some(pts) = frame.pts_ns {
                    let dur = frame.duration_ns();
                    out.push(Packet {
                        track: s.key,
                        pts_ns: pts,
                        duration_ns: Some(dur),
                        keyframe: true,
                        data: frame.data,
                        ..Default::default()
                    });
                }
            }
        }
        for p in out {
            self.emit(p);
        }
    }

    fn lpcm(&mut self, s: &mut Stream, body: &[u8], pts: Option<i64>) {
        if body.len() <= 7 {
            return;
        }
        let bits = [16, 20, 24, 0][(body[5] >> 6) as usize];
        let rate = if body[5] & 0x30 == 0x10 { 96000.0 } else { 48000.0 };
        let channels = (body[5] & 7) as i64 + 1;
        if bits <= 0 {
            return;
        }
        if !s.seen {
            s.seen = true;
            s.track.sample_rate = rate;
            s.track.channels = channels;
            s.track.bit_depth = Some(if bits == 16 { 16 } else { 24 });
            s.lpcm_bits = bits;
        }
        let ch = channels as usize;
        let group = if bits == 16 { 2 * ch } else if bits == 20 { 5 * ch } else { 6 * ch };
        let carried = s.carry.len();
        let mut data = Vec::with_capacity(carried + body.len() - 7);
        data.extend_from_slice(&s.carry);
        data.extend_from_slice(&body[7..]);
        let whole = data.len() / group * group;
        s.carry = data[whole..].to_vec();
        let Some(pts) = pts else { return };
        if whole == 0 {
            return;
        }
        let out = if bits == 16 {
            data[..whole].to_vec()
        } else {
            let mut unpacked = Vec::with_capacity(whole / group * 2 * ch * 3);
            let mut g = 0;
            while g < whole {
                for k in 0..(2 * ch) {
                    let hi = data[g + 2 * k];
                    let mid = data[g + 2 * k + 1];
                    let low = if bits == 24 {
                        data[g + 4 * ch + k]
                    } else {
                        let nibbles = data[g + 4 * ch + k / 2];
                        (if k & 1 == 0 { nibbles >> 4 } else { nibbles & 0x0F }) << 4
                    };
                    unpacked.extend_from_slice(&[hi, mid, low]);
                }
                g += group;
            }
            unpacked
        };
        let bytes_per_frame = ch * if bits == 16 { 2 } else { 3 };
        let frames = out.len() / bytes_per_frame;
        let carried_ns = io::ns((carried / group.max(1) * 2) as f64 / rate * 1_000_000_000.0);
        let duration = io::ns(frames as f64 / rate * 1_000_000_000.0);
        let p = self.ns(pts) - carried_ns;
        self.emit(Packet { track: s.key, pts_ns: p, duration_ns: Some(duration), keyframe: true, data: out, ..Default::default() });
    }

    fn subpicture(&mut self, s: &mut Stream, payload: &[u8], pts: Option<i64>) {
        if s.spu.is_empty() {
            let Some(pts) = pts else { return };
            s.spu_pts = Some(pts);
        }
        s.spu.extend_from_slice(payload);
        s.seen = true;
        if s.spu.len() < 2 {
            return;
        }
        let size = ((s.spu[0] as usize) << 8) | s.spu[1] as usize;
        if size <= 4 {
            s.spu.clear();
            return;
        }
        if s.spu.len() < size {
            return;
        }
        if let Some(start) = s.spu_pts {
            let p = self.ns(start);
            let data = s.spu[..size].to_vec();
            self.emit(Packet { track: s.key, pts_ns: p, duration_ns: None, keyframe: true, data, ..Default::default() });
        }
        s.spu.clear();
        s.spu_pts = None;
    }

    fn flush_all(&mut self) {
        let keys: Vec<i64> = self.streams.keys().copied().collect();
        for k in keys {
            if let Some(mut s) = self.streams.remove(&k) {
                let last = s.assembler.as_mut().and_then(|a| a.flush());
                if let Some(au) = last {
                    self.video(&mut s, au);
                }
                self.drain_audio(&mut s, true);
                self.streams.insert(k, s);
            }
        }
    }

    pub fn use_disc_palette(&mut self, rgb: &[u32]) {
        if rgb.len() != 16 {
            return;
        }
        let items: Vec<String> = rgb.iter().map(|c| format!("{:06x}", c & 0xFF_FFFF)).collect();
        let line = format!("palette: {}\n", items.join(", "));
        for t in &mut self.tracks {
            if t.codec_id == "S_VOBSUB" {
                let size = t.codec_private.as_deref().and_then(|b| std::str::from_utf8(b).ok()).unwrap_or("");
                t.codec_private = Some(format!("{size}{line}").into_bytes());
            }
        }
    }

    pub fn disc_palette_for_vob(path: &Path) -> Option<[u32; 16]> {
        let stem_full = path.file_stem()?.to_str()?;
        let underscore = stem_full.rfind('_')?;
        let stem = format!("{}_0", &stem_full[..underscore]);
        let folder = path.parent()?;
        for ext in ["IFO", "ifo", "BUP", "bup"] {
            let cand = folder.join(format!("{stem}.{ext}"));
            if let Ok(bytes) = std::fs::read(&cand) {
                if let Some(palette) = Self::disc_palette_ifo(&bytes) {
                    return Some(palette);
                }
            }
        }
        None
    }

    pub fn disc_palette_ifo(ifo: &[u8]) -> Option<[u32; 16]> {
        if ifo.len() <= 0x100 || !ifo.starts_with(b"DVDVIDEO-VTS") {
            return None;
        }
        let table = io::u32_be(ifo, 0xCC) as usize * 2048;
        if table == 0 || table + 16 > ifo.len() {
            return None;
        }
        let chain = table + io::u32_be(ifo, table + 12) as usize;
        let colours = chain + 0xA4;
        if chain <= table || colours + 64 > ifo.len() {
            return None;
        }
        let mut out = [0u32; 16];
        for i in 0..16 {
            let y = ifo[colours + i * 4 + 1] as f64;
            let cr = ifo[colours + i * 4 + 2] as f64 - 128.0;
            let cb = ifo[colours + i * 4 + 3] as f64 - 128.0;
            let c = |v: f64| -> u32 { v.round().clamp(0.0, 255.0) as u32 };
            out[i] = c(y + 1.402 * cr) << 16 | c(y - 0.344 * cb - 0.714 * cr) << 8 | c(y + 1.772 * cb);
        }
        Some(out)
    }

    fn rewind(&mut self, offset: i64) {
        self.cursor.seek(offset);
        self.previous_pack_clock = None;
        self.clock_offset = 0;
        self.pending.clear();
        self.flushed = false;
        for s in self.streams.values_mut() {
            s.reset();
        }
    }

    fn first_time(&mut self, offset: i64, key: i64) -> Option<(i64, i64)> {
        self.cursor.seek(self.start.max(offset));
        if !self.resync_to_pack() {
            return None;
        }
        let limit = self.cursor.position() + 2 * 1024 * 1024;
        let mut pack = self.cursor.position();
        while self.cursor.position() < limit {
            let unit = self.next_unit()?;
            match unit {
                Unit::Pack(at) => pack = at,
                Unit::Pes { id, bytes } => {
                    let Some((start, Some(pts), _)) = Self::pes_header(&bytes) else { continue };
                    if start >= bytes.len() {
                        continue;
                    }
                    if Self::key(id, &bytes[start..]).map(|k| k.0) != Some(key) {
                        continue;
                    }
                    return Some((self.ns(pts), pack));
                }
            }
        }
        None
    }

    fn resync_to_pack(&mut self) -> bool {
        let mut from = self.cursor.position();
        let size = self.cursor.size();
        while from + 4 < size {
            let count = (256 * 1024i64).min(size - from) as usize;
            if count <= 4 {
                return false;
            }
            let Some(data) = self.cursor.source.read(from, count) else { return false };
            if let Some(found) = (0..count - 3).find(|&i| data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 && data[i + 3] == 0xBA) {
                self.cursor.seek(from + found as i64);
                return true;
            }
            from += (count - 3) as i64;
        }
        false
    }

    fn last_keyframe(&mut self, from: i64, target: i64, key: i64, codec: VideoCodec) -> Option<i64> {
        self.cursor.seek(from);
        if !self.resync_to_pack() {
            return None;
        }
        let mut pack = self.cursor.position();
        let mut best: Option<i64> = None;
        let limit = from + 64 * 1024 * 1024;
        while self.cursor.position() < limit {
            let Some(unit) = self.next_unit() else { break };
            match unit {
                Unit::Pack(at) => pack = at,
                Unit::Pes { id, bytes } => {
                    let Some((start, Some(pts), _)) = Self::pes_header(&bytes) else { continue };
                    if start >= bytes.len() {
                        continue;
                    }
                    if Self::key(id, &bytes[start..]).map(|k| k.0) != Some(key) {
                        continue;
                    }
                    if self.ns(pts) > target {
                        return best;
                    }
                    if Self::starts_keyframe(&bytes[start..], codec) {
                        best = Some(pack);
                    }
                }
            }
        }
        best
    }

    fn starts_keyframe(b: &[u8], codec: VideoCodec) -> bool {
        for c in Self::codes(b) {
            if c >= b.len() {
                continue;
            }
            let v = b[c];
            match codec {
                VideoCodec::Mpeg12 => {
                    if v == 0xB3 || v == 0xB8 {
                        return true;
                    }
                }
                VideoCodec::Mpeg4 => {
                    if v == 0xB3 || (0x20..=0x2F).contains(&v) {
                        return true;
                    }
                    if v == 0xB6 && c + 1 < b.len() {
                        return b[c + 1] >> 6 == 0;
                    }
                }
                VideoCodec::H264 => {
                    if v & 0x80 == 0 && matches!(v & 0x1F, 5 | 7) {
                        return true;
                    }
                }
                VideoCodec::Hevc => {
                    let t = (v >> 1) & 0x3F;
                    if (16..=21).contains(&t) || (32..=34).contains(&t) {
                        return true;
                    }
                }
            }
        }
        false
    }
}

impl Reader for MpegPsReader {
    fn container(&self) -> Container {
        Container::MpegPs
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending.is_empty() {
            if !self.step() {
                if self.flushed {
                    return None;
                }
                self.flushed = true;
                self.flush_all();
                if self.pending.is_empty() {
                    return None;
                }
            }
        }
        self.pending.pop_front()
    }

    fn seek(&mut self, target_ns: i64, video_track: Option<i64>) {
        self.clock_offset = 0;
        self.previous_pack_clock = None;
        let key = video_track
            .or_else(|| self.tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number))
            .or_else(|| self.tracks.first().map(|t| t.number));
        let Some(key) = key.filter(|_| target_ns > 0 && self.duration_ns > 0) else {
            self.rewind(self.start);
            return;
        };
        let size = self.cursor.size();
        let span = size - self.start;
        let mut lo = self.start;
        let mut hi = size;
        let guess = self.start + io::ns(span as f64 * target_ns as f64 / self.duration_ns as f64);
        if let Some(t) = self.first_time(guess, key) {
            if t.0 <= target_ns {
                lo = t.1;
            } else {
                hi = guess;
            }
        }
        let mut steps = 0;
        while hi - lo > 256 * 1024 && steps < 40 {
            steps += 1;
            let mid = lo + (hi - lo) / 2;
            match self.first_time(mid, key) {
                Some(t) if t.1 < hi => {
                    if t.0 <= target_ns {
                        lo = t.1;
                    } else {
                        hi = mid;
                    }
                }
                _ => hi = mid,
            }
        }
        let video_codec = self.streams.get(&key).and_then(|s| match s.kind {
            StreamKind::Video(c) => Some(c),
            _ => None,
        });
        let Some(codec) = video_codec else {
            self.rewind(lo);
            return;
        };
        let bytes_per_second = span as f64 / (self.duration_ns as f64 / 1_000_000_000.0);
        let mut back = (bytes_per_second * 3.0).max(1_048_576.0) as i64;
        for _ in 0..5 {
            let from = self.start.max(lo - back);
            if let Some(kpos) = self.last_keyframe(from, target_ns, key, codec) {
                self.rewind(kpos);
                return;
            }
            if from == self.start {
                break;
            }
            back *= 2;
        }
        self.rewind(lo);
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum AssemblerCodec {
    Mpeg12,
    Mpeg4,
    H264,
    Hevc,
}

pub(crate) struct AccessUnit {
    pub(crate) bytes: Vec<u8>,
    pub(crate) pts: Option<i64>,
    pub(crate) dts: Option<i64>,
}

pub(crate) struct PsVideoAssembler {
    codec: AssemblerCodec,
    buffer: Vec<u8>,
    marks: VecDeque<(usize, i64, Option<i64>)>,
    au_start: Option<usize>,
    au_pts: Option<i64>,
    au_dts: Option<i64>,
    has_picture: bool,
    scan_from: usize,
}

impl PsVideoAssembler {
    pub(crate) fn new(codec: AssemblerCodec) -> PsVideoAssembler {
        PsVideoAssembler {
            codec,
            buffer: Vec::new(),
            marks: VecDeque::new(),
            au_start: None,
            au_pts: None,
            au_dts: None,
            has_picture: false,
            scan_from: 0,
        }
    }

    pub(crate) fn reset(&mut self) {
        self.buffer.clear();
        self.marks.clear();
        self.au_start = None;
        self.au_pts = None;
        self.au_dts = None;
        self.has_picture = false;
        self.scan_from = 0;
    }

    pub(crate) fn push(&mut self, bytes: &[u8], pts: Option<i64>, dts: Option<i64>) -> Vec<AccessUnit> {
        if let Some(pts) = pts {
            self.marks.push_back((self.buffer.len(), pts, dts));
        }
        self.buffer.extend_from_slice(bytes);
        let mut out = Vec::new();
        let mut i = self.scan_from;
        while i + 5 < self.buffer.len() {
            if self.buffer[i] != 0 || self.buffer[i + 1] != 0 || self.buffer[i + 2] != 1 {
                i += 1;
                continue;
            }
            let code = self.buffer[i + 3];
            let mut boundary = false;
            let mut picture = false;
            match self.codec {
                AssemblerCodec::Mpeg12 => {
                    boundary = matches!(code, 0xB3 | 0xB8 | 0x00);
                    picture = code == 0x00;
                }
                AssemblerCodec::Mpeg4 => {
                    boundary = matches!(code, 0xB0 | 0xB5 | 0xB3 | 0xB6) || code <= 0x2F;
                    picture = code == 0xB6;
                }
                AssemblerCodec::H264 => {
                    let ty = code & 0x1F;
                    if matches!(ty, 6 | 7 | 8 | 9) {
                        boundary = true;
                    }
                    if matches!(ty, 1 | 2 | 5) {
                        picture = true;
                        boundary = self.buffer[i + 4] & 0x80 != 0;
                    }
                }
                AssemblerCodec::Hevc => {
                    let layer = ((code & 1) << 5) | (self.buffer[i + 4] >> 3);
                    if layer == 0 {
                        let ty = (code >> 1) & 0x3F;
                        if (32..=35).contains(&ty) || ty == 39 {
                            boundary = true;
                        }
                        if ty <= 31 {
                            picture = true;
                            boundary = self.buffer[i + 5] & 0x80 != 0;
                        }
                    }
                }
            }
            if boundary && self.has_picture {
                if let Some(s) = self.au_start {
                    let cut = if matches!(self.codec, AssemblerCodec::H264 | AssemblerCodec::Hevc) && i > s && self.buffer[i - 1] == 0 {
                        i - 1
                    } else {
                        i
                    };
                    out.push(AccessUnit { bytes: self.buffer[s..cut].to_vec(), pts: self.au_pts, dts: self.au_dts });
                    self.start_unit(cut);
                }
            } else if self.au_start.is_none() {
                self.start_unit(i);
            }
            if picture {
                self.has_picture = true;
            }
            i += 3;
        }
        self.scan_from = i;
        if let Some(s) = self.au_start {
            if s > (1 << 16) {
                self.buffer.drain(..s);
                self.scan_from -= s;
                for m in &mut self.marks {
                    m.0 = m.0.saturating_sub(s);
                }
                self.au_start = Some(0);
            }
        }
        out
    }

    fn start_unit(&mut self, offset: usize) {
        self.au_start = Some(offset);
        self.has_picture = false;
        self.au_pts = None;
        self.au_dts = None;
        while let Some(&(off, p, d)) = self.marks.front() {
            if off <= offset + 3 {
                self.au_pts = Some(p);
                self.au_dts = d;
                self.marks.pop_front();
            } else {
                break;
            }
        }
    }

    fn gathered(&self) -> Option<Vec<u8>> {
        self.au_start.map(|s| self.buffer[s..].to_vec())
    }

    pub(crate) fn flush(&mut self) -> Option<AccessUnit> {
        let s = self.au_start?;
        if !self.has_picture || s >= self.buffer.len() {
            return None;
        }
        let unit = AccessUnit { bytes: self.buffer[s..].to_vec(), pts: self.au_pts, dts: self.au_dts };
        self.reset();
        Some(unit)
    }
}
