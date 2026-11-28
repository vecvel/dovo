//! Raw video elementary streams: H.264, HEVC, VVC, MPEG-1/2, MPEG-4 Part 2, IVF (VP8/VP9/AV1),
//! AV1 OBU streams, YUV4MPEG2, VC-1, RCV, and H.263.

use std::sync::Arc;

use crate::codec::bits::BitReader;
use crate::codec::m4v::{M4vBits, Vol};
use crate::codec::nal::{self, Field, H264Fields, NalCodec, ParameterSets};
use crate::codec::order::{PictureOrderCounter, PresentationReorder};
use crate::codec::sniff;
use crate::io::{self, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

use super::vc1_h263::{h263_first_picture, h263_open, rcv_header, rcv_open, vc1_looks_like, vc1_open};
use super::{
    ElementaryStreamReader, ForwardBytes, Frame, Framer, Packetizer, RawPacketizer, SeekIndex, SeekPoint, clamped_i64, frame_ns,
    shared_sources,
};

pub fn open(source: Source, h: &[u8], ext: &str) -> Option<Box<dyn Reader>> {
    if h.len() >= 32 && h.starts_with(b"DKIF") {
        return ivf_open(source, h);
    }
    if h.starts_with(b"YUV4MPEG2 ") {
        return y4m_open(source, h);
    }
    if ext == "obu" || Av1Obus::looks_like_stream(h) {
        if let Some(reader) = av1_obu_open(source.clone()) {
            return Some(reader);
        }
    }
    if let Some(rcv) = rcv_header(h) {
        if ext == "rcv" || rcv.timed {
            return rcv_open(source, &rcv);
        }
    }
    if ext == "vc1" || vc1_looks_like(h) {
        if let Some(reader) = vc1_open(source.clone()) {
            return Some(reader);
        }
    }
    if let Some(codec) = detect_start_code(h, ext) {
        return start_code_open(source, codec);
    }
    if matches!(ext, "h263" | "263" | "h263p") || h263_first_picture(h) == Some(0) {
        return h263_open(source, h);
    }
    None
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum StartCodeCodec {
    H264,
    Hevc,
    Vvc,
    Mpeg12,
    Mpeg4,
}

#[derive(Clone, Copy)]
struct StartCodeTiming {
    frame_ns: i64,
    time_resolution: i64,
    increment_bits: i64,
}

enum Role {
    Header,
    Picture,
    Inside,
}

struct StartCodeFramer {
    bytes: ForwardBytes,
    codec: StartCodeCodec,
    timing: StartCodeTiming,
    offset: i64,
    frame_index: i64,
    gop_base: i64,
    saw_gop: bool,
    time_base: i64,
    last_time_base: i64,
    last_first_mb: i64,
    fields: H264Fields,
}

impl StartCodeFramer {
    fn new(source: Source, codec: StartCodeCodec, timing: StartCodeTiming, record: Option<&[u8]>) -> StartCodeFramer {
        StartCodeFramer {
            bytes: ForwardBytes::new(source),
            codec,
            timing,
            offset: 0,
            frame_index: 0,
            gop_base: 0,
            saw_gop: false,
            time_base: 0,
            last_time_base: 0,
            last_first_mb: -1,
            fields: H264Fields::new(if codec == StartCodeCodec::H264 { record } else { None }),
        }
    }

    fn picture_structure(&mut self, after: i64) -> u8 {
        let mut at = after;
        for _ in 0..4 {
            let Some(n) = self.bytes.next_start_code(at + 3) else { return 3 };
            let b = self.bytes.bytes(n + 3, 4);
            if b.len() < 4 {
                return 3;
            }
            if b[0] == 0xB5 && (b[1] >> 4) == 8 {
                return b[3] & 3;
            }
            if b[0] <= 0xAF || b[0] == 0xB3 || b[0] == 0xB8 {
                return 3;
            }
            at = n;
        }
        3
    }

    fn upcoming_slice(&mut self, after: i64) -> Option<(i64, Vec<u8>)> {
        let mut at = after;
        for _ in 0..32 {
            let n = self.bytes.next_start_code(at + 3)?;
            let b = self.bytes.bytes(n + 3, 40).to_vec();
            let first = *b.first()?;
            let ty = first & 0x1F;
            if ty == 1 || ty == 2 || ty == 5 {
                return (b.len() > 1 && b[1] & 0x80 != 0).then_some((n, b));
            }
            at = n;
        }
        None
    }

    fn role(&mut self, b: &[u8]) -> Role {
        let Some(&first) = b.first() else { return Role::Inside };
        match self.codec {
            StartCodeCodec::H264 => {
                let ty = first & 0x1F;
                match ty {
                    1 | 2 | 5 => {
                        let data = nal::rbsp(&b[1..b.len().min(9)]);
                        let mut r = BitReader::new(&data);
                        let Some(first_mb) = r.ue() else { return Role::Inside };
                        let res = if self.last_first_mb < 0 || first_mb <= self.last_first_mb { Role::Picture } else { Role::Inside };
                        self.last_first_mb = first_mb;
                        res
                    }
                    6..=9 => {
                        self.last_first_mb = -1;
                        Role::Header
                    }
                    _ => Role::Inside,
                }
            }
            StartCodeCodec::Hevc => {
                let ty = (first >> 1) & 0x3F;
                if b.len() > 1 && (((first & 1) << 5) | (b[1] >> 3)) != 0 {
                    return Role::Inside;
                }
                if ty <= 31 {
                    return if b.len() > 2 && b[2] & 0x80 != 0 { Role::Picture } else { Role::Inside };
                }
                if (32..=35).contains(&ty) || ty == 39 || (41..=44).contains(&ty) || (48..=55).contains(&ty) {
                    Role::Header
                } else {
                    Role::Inside
                }
            }
            StartCodeCodec::Vvc => {
                if b.len() <= 1 || first & 0x3F != 0 {
                    return Role::Inside;
                }
                let ty = b[1] >> 3;
                if ty <= 11 {
                    return if b.len() > 2 && b[2] & 0x80 != 0 { Role::Picture } else { Role::Inside };
                }
                if ty == 19 {
                    return Role::Picture;
                }
                if matches!(ty, 12..=17 | 20 | 23) { Role::Header } else { Role::Inside }
            }
            StartCodeCodec::Mpeg12 => {
                if first == 0x00 {
                    Role::Picture
                } else if first == 0xB3 || first == 0xB8 {
                    Role::Header
                } else {
                    Role::Inside
                }
            }
            StartCodeCodec::Mpeg4 => {
                if first == 0xB6 {
                    Role::Picture
                } else if matches!(first, 0xB0 | 0xB5 | 0xB3) || first <= 0x2F {
                    Role::Header
                } else {
                    Role::Inside
                }
            }
        }
    }

    fn is_key(&self, b: &[u8]) -> bool {
        let Some(&first) = b.first() else { return false };
        match self.codec {
            StartCodeCodec::H264 => {
                let ty = first & 0x1F;
                if ty == 5 {
                    return true;
                }
                if (ty == 1 || ty == 2) && b.len() > 2 {
                    let data = nal::rbsp(&b[1..]);
                    let mut r = BitReader::new(&data);
                    let _ = r.ue();
                    if let Some(st) = r.ue() {
                        return st % 5 == 2;
                    }
                }
                false
            }
            StartCodeCodec::Hevc => (16..=23).contains(&((first >> 1) & 0x3F)),
            StartCodeCodec::Vvc => b.len() > 1 && (7..=10).contains(&(b[1] >> 3)),
            StartCodeCodec::Mpeg12 => first == 0 && b.len() > 2 && ((b[2] >> 3) & 7) == 1,
            StartCodeCodec::Mpeg4 => first == 0xB6 && b.len() > 1 && (b[1] >> 6) == 0,
        }
    }

    fn header(&mut self, b: &[u8]) {
        let Some(&first) = b.first() else { return };
        match self.codec {
            StartCodeCodec::H264 if first & 0x1F == 7 => self.fields.add_sps(b),
            StartCodeCodec::Mpeg12 if first == 0xB8 => {
                self.gop_base = self.frame_index;
                self.saw_gop = true;
            }
            StartCodeCodec::Mpeg4 if first == 0xB3 && b.len() >= 4 => {
                let v = ((b[1] as i64) << 16) | ((b[2] as i64) << 8) | (b[3] as i64);
                let hours = (v >> 19) & 31;
                let minutes = (v >> 13) & 63;
                let seconds = (v >> 6) & 63;
                self.time_base = hours * 3600 + minutes * 60 + seconds;
                self.last_time_base = self.time_base;
            }
            _ => {}
        }
    }

    fn time(&mut self, b: &[u8]) -> Option<i64> {
        match self.codec {
            StartCodeCodec::Mpeg12 => {
                if b.len() < 3 || !self.saw_gop {
                    return None;
                }
                let tr = ((b[1] as i64) << 2) | ((b[2] >> 6) as i64);
                Some(io::mul(io::add(self.gop_base, tr), self.timing.frame_ns))
            }
            StartCodeCodec::Mpeg4 => {
                if self.timing.time_resolution <= 0 || b.len() < 6 {
                    return None;
                }
                let mut r = BitReader::new(&b[1..]);
                let ty = r.read(2)?;
                let mut modulo = 0i64;
                while r.flag() {
                    modulo += 1;
                }
                r.skip(1);
                let inc = r.read(self.timing.increment_bits)?;
                let seconds = if ty == 2 {
                    io::add(self.last_time_base, modulo)
                } else {
                    self.last_time_base = self.time_base;
                    self.time_base = io::add(self.time_base, modulo);
                    self.time_base
                };
                Some(io::add(io::mul(seconds, 1_000_000_000), io::mul(inc, 1_000_000_000) / self.timing.time_resolution))
            }
            _ => None,
        }
    }
}

impl Framer for StartCodeFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.last_first_mb = -1;
        if point.offset < 0 {
            self.offset = 0;
            self.frame_index = 0;
            self.gop_base = 0;
            self.saw_gop = false;
            self.time_base = 0;
            self.last_time_base = 0;
        } else {
            self.offset = point.offset;
            self.frame_index = point.index;
            self.gop_base = point.aux;
            self.time_base = point.aux >> 32;
            self.last_time_base = (point.aux as u64 & 0xFFFF_FFFF) as i64;
            if self.codec == StartCodeCodec::Mpeg4 {
                self.gop_base = 0;
            }
        }
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let size = self.bytes.size();
        if self.offset >= size {
            return None;
        }
        let start = self.bytes.next_start_code(self.offset)?;
        let aux = if self.codec == StartCodeCodec::Mpeg4 {
            (self.time_base << 32) | ((self.last_time_base as u64 & 0xFFFF_FFFF) as i64)
        } else {
            self.gop_base
        };
        let mut at = SeekPoint { offset: start, ns: 0, index: self.frame_index, aux };
        let mut p = start;
        let mut saw_picture = false;
        let mut key = false;
        let mut end = size;
        let mut picture_ns: Option<i64> = None;
        let mut first_field: Option<Field> = None;
        let mut second_field: Option<i64> = None;
        let mut first_structure = 3u8;
        let mut fields_paired = false;
        loop {
            let info = self.bytes.bytes(p + 3, if self.codec == StartCodeCodec::H264 { 64 } else { 24 }).to_vec();
            let mut r = self.role(&info);
            if self.codec == StartCodeCodec::Mpeg12 && matches!(r, Role::Picture) {
                let structure = self.picture_structure(p);
                if saw_picture && !fields_paired && first_structure != 3 && structure != 3 && structure != first_structure {
                    r = Role::Inside;
                    fields_paired = true;
                } else if !saw_picture {
                    first_structure = structure;
                }
            }
            if let Some(sec) = second_field {
                if p <= sec {
                    r = Role::Inside;
                }
            }
            if saw_picture && !matches!(r, Role::Inside) {
                let next = if matches!(r, Role::Picture) { Some((p, info.clone())) } else { self.upcoming_slice(p) };
                if let (Some(first), None, Some(next_slice)) = (first_field, second_field, next) {
                    if let Some(field) = self.fields.field(&next_slice.1) {
                        if field.pairs(&first) {
                            second_field = Some(next_slice.0);
                            if matches!(r, Role::Picture) {
                                r = Role::Inside;
                            }
                        } else {
                            end = p;
                            break;
                        }
                    } else {
                        end = p;
                        break;
                    }
                } else {
                    end = p;
                    break;
                }
            }
            if matches!(r, Role::Picture) {
                saw_picture = true;
                key = self.is_key(&info);
                picture_ns = self.time(&info);
                if self.codec == StartCodeCodec::H264 {
                    first_field = self.fields.field(&info);
                }
            }
            self.header(&info);
            let Some(n) = self.bytes.next_start_code(p + 3) else { break };
            p = n;
        }
        if !saw_picture && end <= start {
            return None;
        }
        self.offset = end;
        let ns = picture_ns.unwrap_or_else(|| io::mul(self.frame_index, self.timing.frame_ns));
        at.ns = ns;
        self.frame_index += 1;
        Some(Frame {
            offset: start,
            size: (end - start) as usize,
            ns,
            duration_ns: self.timing.frame_ns,
            key: key && saw_picture,
            point: at,
            strip: 0,
        })
    }
}

struct NalVideoPacketizer {
    source: Source,
    codec: NalCodec,
    frame_ns: i64,
    current: Track,
    counter: PictureOrderCounter,
    reorder: PresentationReorder,
    held: Vec<(Vec<u8>, bool, Option<Box<Track>>)>,
}

impl NalVideoPacketizer {
    fn new(source: Source, track: Track, codec: NalCodec, frame_ns: i64) -> NalVideoPacketizer {
        let counter = PictureOrderCounter::with_record(codec, track.codec_private.as_deref());
        NalVideoPacketizer {
            source,
            codec,
            frame_ns,
            current: track,
            counter,
            reorder: PresentationReorder::new(codec),
            held: Vec::new(),
        }
    }

    fn release(&mut self, indexes: &[i64], track: i64) -> Vec<Packet> {
        let take = indexes.len().min(self.held.len());
        let mut out = Vec::with_capacity(take);
        for (i, &display) in indexes.iter().take(take).enumerate() {
            let (data, key, format) = std::mem::take(&mut self.held[i]);
            out.push(Packet {
                track,
                pts_ns: io::mul(display, self.frame_ns),
                duration_ns: Some(self.frame_ns),
                keyframe: key,
                data,
                format,
                ..Default::default()
            });
        }
        self.held.drain(..take);
        out
    }
}

impl Packetizer for NalVideoPacketizer {
    fn reset(&mut self) {
        self.counter.forget();
        self.reorder.reset();
        self.held.clear();
    }

    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet> {
        if frame.size == 0 || frame.size >= (256 << 20) {
            return Vec::new();
        }
        let Some(data) = self.source.read(frame.offset, frame.size) else {
            return Vec::new();
        };
        let units = nal::annexb_units(&data);
        let mut change = None;
        if let Some((record, info)) = ParameterSets::change(&data, &units, self.codec, self.current.codec_private.as_deref()) {
            let mut next = self.current.reconfigured(record, &info);
            if next.default_duration_ns.is_none() {
                next.default_duration_ns = Some(self.frame_ns);
            }
            self.current = next.clone();
            change = Some(Box::new(next));
        }
        let picture = self.counter.picture(&data, &units);
        let out = nal::length_prefixed(&data, &units, self.codec);
        let key = nal::is_keyframe(&data, &units, self.codec);
        if out.is_empty() {
            return Vec::new();
        }
        self.held.push((out, key, change));
        let indexes = self.reorder.push(picture, frame.point.index);
        self.release(&indexes, track)
    }

    fn flush(&mut self) -> Vec<Packet> {
        let indexes = self.reorder.flush();
        self.release(&indexes, self.current.number)
    }
}

fn detect_start_code(h: &[u8], ext: &str) -> Option<StartCodeCodec> {
    let mut first_code: Option<usize> = None;
    let mut i = 0usize;
    while i + 4 < h.len() {
        if h[i] == 0 && h[i + 1] == 0 && h[i + 2] == 1 {
            first_code = Some(i + 3);
            break;
        }
        i += 1;
    }
    let first = first_code?;
    if !h[..first - 3].iter().all(|&b| b == 0) {
        return None;
    }
    let c = h[first];
    match ext {
        "h264" | "264" | "avc" | "jsv" | "26l" | "jvt" => return Some(StartCodeCodec::H264),
        "hevc" | "h265" | "265" => return Some(StartCodeCodec::Hevc),
        "vvc" | "266" => return Some(StartCodeCodec::Vvc),
        "m2v" | "mpv" | "m1v" => return Some(StartCodeCodec::Mpeg12),
        "m4v" | "cmp" => {
            return (matches!(c, 0xB0 | 0xB5 | 0xB3 | 0xB6) || c <= 0x2F).then_some(StartCodeCodec::Mpeg4);
        }
        _ => {}
    }
    if c == 0xB3 {
        return Some(StartCodeCodec::Mpeg12);
    }
    if c == 0xB0 || c == 0xB5 || (0x20..=0x2F).contains(&c) {
        return Some(StartCodeCodec::Mpeg4);
    }
    if c & 0x80 == 0 {
        if matches!(c & 0x1F, 7 | 9) && ((c & 0x60) != 0 || (c & 0x1F) == 9) {
            return Some(StartCodeCodec::H264);
        }
        if matches!((c >> 1) & 0x3F, 32 | 35) && first + 1 < h.len() && h[first + 1] == 1 {
            return Some(StartCodeCodec::Hevc);
        }
    }
    None
}

fn find_start_code(b: &[u8], test: impl Fn(u8) -> bool) -> Option<usize> {
    let mut i = 0usize;
    while i + 3 < b.len() {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            if test(b[i + 3]) {
                return Some(i + 3);
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    None
}

fn start_code_open(source: Source, codec: StartCodeCodec) -> Option<Box<dyn Reader>> {
    let head = source.read(0, source.size().min(4 << 20) as usize)?;
    let mut track = Track { number: 1, kind: TrackKind::Video, ..Default::default() };
    let mut timing = StartCodeTiming { frame_ns: 40_000_000, time_resolution: 0, increment_bits: 1 };
    let mut nal_codec = None;
    match codec {
        StartCodeCodec::H264 | StartCodeCodec::Hevc => {
            let c = if codec == StartCodeCodec::H264 { NalCodec::H264 } else { NalCodec::Hevc };
            nal_codec = Some(c);
            let mut sets = ParameterSets::new(c);
            sets.collect(&head, &nal::annexb_units(&head));
            let record = sets.record()?;
            let info = sets.info()?;
            track.codec_id = c.codec_id().to_string();
            track.codec_private = Some(record);
            info.apply(&mut track);
            timing.frame_ns = track.default_duration_ns.unwrap_or_else(|| frame_ns(None, track.width, track.height));
        }
        StartCodeCodec::Vvc => {
            track.codec_id = "V_VVC".to_string();
            timing.frame_ns = frame_ns(None, 0, 0);
        }
        StartCodeCodec::Mpeg12 => {
            let seq = sniff::mpeg_sequence(&head)?;
            track.codec_id = if seq.mpeg2 { "V_MPEG2" } else { "V_MPEG1" }.to_string();
            track.width = seq.width;
            track.height = seq.height;
            track.codec_private = Some(seq.header);
            if let Some(dw) = seq.display_width {
                track.display_width = Some(dw);
                track.display_height = Some(seq.height);
            }
            timing.frame_ns = frame_ns(seq.rate, seq.width, seq.height);
        }
        StartCodeCodec::Mpeg4 => {
            let vol_at = find_start_code(&head, |c| (0x20..=0x2F).contains(&c))?;
            let slice = &head[vol_at + 1..head.len().min(vol_at + 257)];
            let mut r = M4vBits::new(slice, 0);
            let vol = Vol::parse(&mut r, 1)?;
            track.codec_id = "V_MPEG4/ISO/ASP".to_string();
            track.width = vol.width;
            track.height = vol.height;
            if vol.par_width != vol.par_height && vol.width > 0 {
                track.display_width = Some(vol.width * vol.par_width / vol.par_height.max(1));
                track.display_height = Some(vol.height);
            }
            let first_vop = find_start_code(&head, |c| c == 0xB6).map_or(head.len(), |i| i - 3);
            track.codec_private = Some(head[..first_vop].to_vec());
            timing.time_resolution = vol.time_resolution;
            timing.increment_bits = vol.time_increment_bits;
            let rate = if vol.fixed_rate && vol.fixed_increment > 0 {
                Some(vol.time_resolution as f64 / vol.fixed_increment as f64)
            } else {
                None
            };
            timing.frame_ns = frame_ns(rate, vol.width, vol.height);
        }
    }
    track.default_duration_ns = Some(timing.frame_ns);
    let (read_source, pass_source) = shared_sources(source.clone());
    let framer = Box::new(StartCodeFramer::new(read_source.clone(), codec, timing, track.codec_private.as_deref()));
    let index = Arc::new(SeekIndex::new(400_000_000));
    let pass = Box::new(StartCodeFramer::new(pass_source, codec, timing, track.codec_private.as_deref()));
    let duration = if source.size() <= super::SMALL_FILE {
        index.build_now(pass)
    } else {
        index.build_background(pass);
        let mut probe = StartCodeFramer::new(read_source.clone(), codec, timing, track.codec_private.as_deref());
        let mut frames = 0i64;
        let mut bytes = 0i64;
        while frames < 120 {
            let Some(f) = probe.next_frame() else { break };
            frames += 1;
            bytes = f.offset + f.size as i64;
        }
        if frames > 0 { clamped_i64(source.size() as f64 / bytes.max(1) as f64 * frames as f64 * timing.frame_ns as f64) } else { 0 }
    };
    let packetizer: Box<dyn Packetizer> = match nal_codec {
        Some(c) => Box::new(NalVideoPacketizer::new(read_source, track.clone(), c, timing.frame_ns)),
        None => Box::new(RawPacketizer { source: read_source }),
    };
    Some(Box::new(ElementaryStreamReader::new(Container::Elementary, track, duration, framer, Some(index), None, packetizer)))
}

struct IvfFramer {
    bytes: ForwardBytes,
    header_size: i64,
    scale_ns: f64,
    key_test: fn(&[u8]) -> bool,
    offset: i64,
    index: i64,
}

impl Framer for IvfFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.header_size } else { point.offset };
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let size = self.bytes.size();
        if self.offset + 12 > size {
            return None;
        }
        let at = self.offset;
        let frame_size = self.bytes.u32le(at)? as usize;
        if frame_size == 0 || io::add(at + 12, frame_size as i64) > size {
            return None;
        }
        let head = self.bytes.bytes(at + 4, 8);
        if head.len() != 8 {
            return None;
        }
        let pts = io::u64_le(head, 0) as i64;
        let ns = clamped_i64(pts as f64 * self.scale_ns);
        let mut duration = clamped_i64(self.scale_ns);
        let after = at + 12 + frame_size as i64;
        if after + 12 <= size {
            let n = self.bytes.bytes(after + 4, 8);
            if n.len() == 8 {
                let next_pts = io::u64_le(n, 0) as i64;
                if next_pts > pts {
                    duration = clamped_i64(next_pts as f64 * self.scale_ns - pts as f64 * self.scale_ns);
                }
            }
        }
        let payload = self.bytes.bytes(at + 12, frame_size.min(256)).to_vec();
        let key = (self.key_test)(&payload);
        let point = SeekPoint { offset: at, ns, index: self.index, aux: 0 };
        self.offset = after;
        self.index += 1;
        Some(Frame { offset: at, size: 12 + frame_size, ns, duration_ns: duration, key, point, strip: 12 })
    }
}

fn vp8_key(b: &[u8]) -> bool {
    b.first().is_some_and(|&v| v & 1 == 0)
}

fn vp9_key(b: &[u8]) -> bool {
    let mut r = BitReader::new(b);
    if r.read(2) != Some(2) {
        return false;
    }
    let (Some(low), Some(high)) = (r.read(1), r.read(1)) else { return false };
    if low == 1 && high == 1 {
        r.skip(1);
    }
    if r.read(1) != Some(0) {
        return false;
    }
    r.read(1) == Some(0)
}

fn any_key(_: &[u8]) -> bool {
    true
}

fn ivf_open(source: Source, h: &[u8]) -> Option<Box<dyn Reader>> {
    let header_size = io::u16_le(h, 6) as i64;
    let four_cc: String = h[8..12].iter().map(|&b| b as char).collect();
    let rate = io::u32_le(h, 16) as f64;
    let scale = io::u32_le(h, 20) as f64;
    if header_size < 32 || rate <= 0.0 || scale <= 0.0 {
        return None;
    }
    let mut track = Track {
        number: 1,
        kind: TrackKind::Video,
        width: io::u16_le(h, 12) as i64,
        height: io::u16_le(h, 14) as i64,
        ..Default::default()
    };
    let scale_ns = scale / rate * 1e9;
    let key_test: fn(&[u8]) -> bool = match four_cc.to_ascii_uppercase().as_str() {
        "VP80" => {
            track.codec_id = "V_VP8".to_string();
            vp8_key
        }
        "VP90" => {
            track.codec_id = "V_VP9".to_string();
            vp9_key
        }
        "AV01" => {
            track.codec_id = "V_AV1".to_string();
            Av1Obus::is_key_temporal_unit
        }
        _ => {
            track.codec_id = format!("V_MS/VFW/{four_cc}");
            any_key
        }
    };
    track.default_duration_ns = Some(clamped_i64(scale_ns));
    if track.codec_id == "V_AV1" && header_size + 12 <= source.size() {
        if let Some(sz_bytes) = source.read(header_size, 4) {
            let sz = io::u32_le(&sz_bytes, 0) as i64;
            if sz > 0 {
                if let Some(first) = source.read(header_size + 12, sz.min(source.size() - header_size - 12) as usize) {
                    if let Some(seq) = Av1Obus::sequence_header(&first) {
                        track.codec_private = Some(seq.av1c);
                        if track.width == 0 {
                            track.width = seq.width;
                            track.height = seq.height;
                        }
                    }
                }
            }
        }
    }
    let (read_source, pass_source) = shared_sources(source.clone());
    let framer = Box::new(IvfFramer { bytes: ForwardBytes::new(read_source.clone()), header_size, scale_ns, key_test, offset: header_size, index: 0 });
    let index = Arc::new(SeekIndex::new(400_000_000));
    let pass = Box::new(IvfFramer { bytes: ForwardBytes::new(pass_source), header_size, scale_ns, key_test, offset: header_size, index: 0 });
    let duration = if source.size() <= super::SMALL_FILE {
        index.build_now(pass)
    } else {
        index.build_background(pass);
        (io::u32_le(h, 24) as i64).wrapping_mul(clamped_i64(scale_ns))
    };
    Some(Box::new(ElementaryStreamReader::new(
        Container::Elementary,
        track,
        duration,
        framer,
        Some(index),
        None,
        Box::new(RawPacketizer { source: read_source }),
    )))
}

struct Obu {
    kind: u8,
    start: usize,
    payload: std::ops::Range<usize>,
}

struct Av1SequenceHeader {
    av1c: Vec<u8>,
    width: i64,
    height: i64,
    frame_rate: Option<f64>,
}

struct Av1Obus;

impl Av1Obus {
    fn parse(b: &[u8]) -> Vec<Obu> {
        let mut out = Vec::new();
        let mut i = 0usize;
        while i < b.len() {
            let h = b[i];
            if h & 0x80 != 0 {
                break;
            }
            let kind = (h >> 3) & 0x0F;
            let extended = h & 0x04 != 0;
            let has_size = h & 0x02 != 0;
            let mut at = i + 1 + if extended { 1 } else { 0 };
            if !has_size {
                break;
            }
            let Some((size, used)) = Self::leb128(b, at) else { break };
            at += used;
            if at > b.len() {
                break;
            }
            let end = at.saturating_add(size).min(b.len());
            out.push(Obu { kind, start: i, payload: at..end });
            if size > b.len() - at {
                break;
            }
            i = at + size;
        }
        out
    }

    fn leb128(b: &[u8], at: usize) -> Option<(usize, usize)> {
        let mut value = 0usize;
        for k in 0..8 {
            if at + k >= b.len() {
                return None;
            }
            value |= ((b[at + k] & 0x7F) as usize) << (7 * k);
            if b[at + k] & 0x80 == 0 {
                return Some((value, k + 1));
            }
        }
        None
    }

    fn looks_like_stream(h: &[u8]) -> bool {
        h.len() >= 2 && h[0] == 0x12 && h[1] == 0x00
    }

    fn is_key_temporal_unit(b: &[u8]) -> bool {
        let obus = Self::parse(b);
        let Some(seq) = obus.iter().find(|o| o.kind == 1) else { return false };
        let reduced = b[seq.payload.clone()].first().is_some_and(|&v| v & 0x08 != 0);
        for o in &obus {
            if o.kind == 3 || o.kind == 6 {
                if reduced {
                    return true;
                }
                let Some(&first) = b[o.payload.clone()].first() else { return false };
                return first & 0x80 == 0 && ((first >> 5) & 3) == 0;
            }
        }
        false
    }

    fn sequence_header(b: &[u8]) -> Option<Av1SequenceHeader> {
        let obu = Self::parse(b).into_iter().find(|o| o.kind == 1)?;
        let payload = &b[obu.payload.clone()];
        let mut r = BitReader::new(payload);
        let profile = r.read(3).unwrap_or(0);
        r.skip(1);
        let reduced = r.read(1).unwrap_or(0) == 1;
        let (mut level, mut tier) = (0i64, 0i64);
        let mut rate = None;
        if reduced {
            level = r.read(5).unwrap_or(0);
        } else {
            let timing = r.read(1).unwrap_or(0) == 1;
            let mut decoder_model = false;
            let mut buffer_delay_length = 0i64;
            if timing {
                let units = r.read(32).unwrap_or(0);
                let scale = r.read(32).unwrap_or(0);
                if r.read(1).unwrap_or(0) == 1 {
                    let _ = Self::uvlc(&mut r);
                }
                if units > 0 && scale > 0 {
                    rate = Some(scale as f64 / units as f64);
                }
                decoder_model = r.read(1).unwrap_or(0) == 1;
                if decoder_model {
                    buffer_delay_length = r.read(5).unwrap_or(0) + 1;
                    r.skip(42);
                }
            }
            let display_delay = r.read(1).unwrap_or(0) == 1;
            let points = r.read(5).unwrap_or(0) + 1;
            for k in 0..points {
                r.skip(12);
                let l = r.read(5).unwrap_or(0);
                let t = if l > 7 { r.read(1).unwrap_or(0) } else { 0 };
                if k == 0 {
                    level = l;
                    tier = t;
                }
                if decoder_model && r.read(1).unwrap_or(0) == 1 {
                    r.skip(buffer_delay_length * 2 + 1);
                }
                if display_delay && r.read(1).unwrap_or(0) == 1 {
                    r.skip(4);
                }
            }
        }
        let width_bits = r.read(4).unwrap_or(0) + 1;
        let height_bits = r.read(4).unwrap_or(0) + 1;
        let width = r.read(width_bits).unwrap_or(0) + 1;
        let height = r.read(height_bits).unwrap_or(0) + 1;
        if !reduced && r.read(1).unwrap_or(0) == 1 {
            r.skip(7);
        }
        r.skip(3);
        if !reduced {
            r.skip(4);
            let order_hint = r.read(1).unwrap_or(0) == 1;
            if order_hint {
                r.skip(2);
            }
            let screen = if r.read(1).unwrap_or(0) == 0 { r.read(1).unwrap_or(0) } else { 2 };
            if screen > 0 && r.read(1).unwrap_or(0) == 0 {
                r.skip(1);
            }
            if order_hint {
                r.skip(3);
            }
        }
        r.skip(3);
        let high = r.read(1).unwrap_or(0) == 1;
        let mut twelve = false;
        if profile == 2 && high {
            twelve = r.read(1).unwrap_or(0) == 1;
        }
        let mono = if profile == 1 { false } else { r.read(1).unwrap_or(0) == 1 };
        let (mut primaries, mut transfer, mut matrix) = (2, 2, 2);
        if r.read(1).unwrap_or(0) == 1 {
            primaries = r.read(8).unwrap_or(0);
            transfer = r.read(8).unwrap_or(0);
            matrix = r.read(8).unwrap_or(0);
        }
        let (sub_x, sub_y, mut position) = if mono {
            r.skip(1);
            (1, 1, 0)
        } else if primaries == 1 && transfer == 13 && matrix == 0 {
            (0, 0, 0)
        } else {
            r.skip(1);
            let (sx, sy) = match profile {
                0 => (1, 1),
                1 => (0, 0),
                _ => {
                    if twelve {
                        let sx = r.read(1).unwrap_or(0);
                        let sy = if sx == 1 { r.read(1).unwrap_or(0) } else { 0 };
                        (sx, sy)
                    } else {
                        (1, 0)
                    }
                }
            };
            let pos = if sx == 1 && sy == 1 { r.read(2).unwrap_or(0) } else { 0 };
            (sx, sy, pos)
        };
        let _ = &mut position;
        let mut record = vec![
            0x81,
            ((profile << 5) | (level & 0x1F)) as u8,
            ((tier << 7)
                | (if high { 1 } else { 0 } << 6)
                | (if twelve { 1 } else { 0 } << 5)
                | (if mono { 1 } else { 0 } << 4)
                | (sub_x << 3)
                | (sub_y << 2)
                | position) as u8,
            0,
        ];
        record.extend_from_slice(&b[obu.start..obu.payload.end]);
        Some(Av1SequenceHeader { av1c: record, width, height, frame_rate: rate })
    }

    fn uvlc(r: &mut BitReader) -> i64 {
        let mut zeros = 0i64;
        while r.read(1) == Some(0) && zeros < 32 {
            zeros += 1;
        }
        if zeros >= 32 { 0 } else { (1 << zeros) - 1 + r.read(zeros).unwrap_or(0) }
    }
}

struct Av1ObuFramer {
    bytes: ForwardBytes,
    frame_ns: i64,
    offset: i64,
    index: i64,
}

impl Av1ObuFramer {
    fn obu(&mut self, at: i64) -> Option<(u8, i64)> {
        let h = self.bytes.bytes(at, 10);
        let first = *h.first()?;
        if first & 0x80 != 0 || first & 0x02 == 0 {
            return None;
        }
        let header = if first & 0x04 != 0 { 2usize } else { 1usize };
        let (size, used) = Av1Obus::leb128(h, header)?;
        Some(((first >> 3) & 0x0F, (header + used + size) as i64))
    }
}

impl Framer for Av1ObuFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = point.offset.max(0);
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let size = self.bytes.size();
        let start = self.offset;
        if start >= size {
            return None;
        }
        let mut at = start;
        let mut first = true;
        while at < size {
            let Some((ty, len)) = self.obu(at) else { break };
            if ty == 2 && !first {
                break;
            }
            first = false;
            at = io::add(at, len);
        }
        if at <= start {
            return None;
        }
        self.offset = at.min(size);
        let fsize = (self.offset - start) as usize;
        let payload = self.bytes.bytes(start, fsize.min(4096)).to_vec();
        let key = Av1Obus::is_key_temporal_unit(&payload);
        let ns = io::mul(self.index, self.frame_ns);
        let point = SeekPoint { offset: start, ns, index: self.index, aux: 0 };
        self.index += 1;
        Some(Frame { offset: start, size: fsize, ns, duration_ns: self.frame_ns, key, point, strip: 0 })
    }
}

fn av1_obu_open(source: Source) -> Option<Box<dyn Reader>> {
    let head = source.read(0, source.size().min(1 << 20) as usize)?;
    let seq = Av1Obus::sequence_header(&head)?;
    let fns = frame_ns(seq.frame_rate, seq.width, seq.height);
    let track = Track {
        number: 1,
        kind: TrackKind::Video,
        codec_id: "V_AV1".to_string(),
        codec_private: Some(seq.av1c),
        width: seq.width,
        height: seq.height,
        default_duration_ns: Some(fns),
        ..Default::default()
    };
    let (read_source, pass_source) = shared_sources(source.clone());
    let index = Arc::new(SeekIndex::new(400_000_000));
    let pass = Box::new(Av1ObuFramer { bytes: ForwardBytes::new(pass_source), frame_ns: fns, offset: 0, index: 0 });
    let duration = if source.size() <= super::SMALL_FILE {
        index.build_now(pass)
    } else {
        index.build_background(pass);
        0
    };
    let framer = Box::new(Av1ObuFramer { bytes: ForwardBytes::new(read_source.clone()), frame_ns: fns, offset: 0, index: 0 });
    Some(Box::new(ElementaryStreamReader::new(
        Container::Elementary,
        track,
        duration,
        framer,
        Some(index),
        None,
        Box::new(RawPacketizer { source: read_source }),
    )))
}

struct Y4mFramer {
    bytes: ForwardBytes,
    start: i64,
    frame_bytes: usize,
    frame_ns: i64,
    offset: i64,
    index: i64,
}

impl Framer for Y4mFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let size = self.bytes.size();
        let line = self.bytes.bytes(self.offset, 256);
        if !line.starts_with(b"FRAME") {
            return None;
        }
        let newline = line.iter().position(|&b| b == 0x0A)?;
        let data = self.offset + newline as i64 + 1;
        if io::add(data, self.frame_bytes as i64) > size {
            return None;
        }
        let ns = io::mul(self.index, self.frame_ns);
        let point = SeekPoint { offset: self.offset, ns, index: self.index, aux: 0 };
        let f = Frame { offset: self.offset, size: newline + 1 + self.frame_bytes, ns, duration_ns: self.frame_ns, key: true, point, strip: newline + 1 };
        self.offset = data + self.frame_bytes as i64;
        self.index += 1;
        Some(f)
    }
}

fn y4m_open(source: Source, h: &[u8]) -> Option<Box<dyn Reader>> {
    let newline = h.iter().position(|&b| b == 0x0A)?;
    let header_str = String::from_utf8_lossy(&h[10..newline]);
    let mut width = 0i64;
    let mut height = 0i64;
    let mut rate = None;
    let mut colour = "420jpeg".to_string();
    let mut aspect: Option<(i64, i64)> = None;
    let mut interlace = "p".to_string();
    for f in header_str.split(' ') {
        let mut chars = f.chars();
        let Some(tag) = chars.next() else { continue };
        let value = chars.as_str();
        match tag {
            'W' => width = value.parse().unwrap_or(0),
            'H' => height = value.parse().unwrap_or(0),
            'F' => {
                if let Some((a, b)) = value.split_once(':') {
                    if let (Ok(num), Ok(den)) = (a.parse::<f64>(), b.parse::<f64>()) {
                        if den > 0.0 {
                            rate = Some(num / den);
                        }
                    }
                }
            }
            'C' => colour = value.to_string(),
            'A' => {
                if let Some((a, b)) = value.split_once(':') {
                    if let (Ok(num), Ok(den)) = (a.parse::<i64>(), b.parse::<i64>()) {
                        if num > 0 && den > 0 {
                            aspect = Some((num, den));
                        }
                    }
                }
            }
            'I' => interlace = value.to_string(),
            _ => {}
        }
    }
    if width <= 0 || height <= 0 || width > 65536 || height > 65536 {
        return None;
    }
    let wide = colour.contains('p') && !colour.starts_with("420jpeg") && !colour.starts_with("420mpeg2") && !colour.starts_with("420paldv");
    let sample = if wide { 2i64 } else { 1i64 };
    let luma = width * height;
    let chroma = if colour.starts_with("444") {
        2 * luma
    } else if colour.starts_with("422") {
        2 * ((width + 1) / 2) * height
    } else if colour.starts_with("mono") {
        0
    } else if colour.starts_with("411") {
        2 * ((width + 3) / 4) * height
    } else {
        2 * ((width + 1) / 2) * ((height + 1) / 2)
    };
    let frame_bytes = (luma + chroma) * sample;
    if frame_bytes <= 0 || frame_bytes >= (256 << 20) {
        return None;
    }
    let fns = frame_ns(rate, width, height);
    let mut track = Track {
        number: 1,
        kind: TrackKind::Video,
        codec_id: "V_UNCOMPRESSED/Y4M".to_string(),
        codec_private: Some(colour.into_bytes()),
        width,
        height,
        interlaced: if interlace == "p" { 2 } else if interlace == "t" || interlace == "b" { 1 } else { 0 },
        field_order: if interlace == "t" { 1 } else if interlace == "b" { 6 } else { 0 },
        default_duration_ns: Some(fns),
        ..Default::default()
    };
    if let Some((n, d)) = aspect {
        if n != d {
            track.display_width = Some(width * n / d);
            track.display_height = Some(height);
        }
    }
    let start = newline as i64 + 1;
    let line_len = 6i64;
    let stride = frame_bytes + line_len;
    let frames = (source.size() - start).max(0) / stride;
    let framer = Box::new(Y4mFramer {
        bytes: ForwardBytes::with_chunk(source.clone(), (1 << 20).max(frame_bytes as usize + 256)),
        start,
        frame_bytes: frame_bytes as usize,
        frame_ns: fns,
        offset: start,
        index: 0,
    });
    let direct = Box::new(move |ns: i64| -> SeekPoint {
        let k = (ns / fns.max(1)).max(0);
        SeekPoint { offset: io::add(start, io::mul(k, stride)), ns: io::mul(k, fns), index: k, aux: 0 }
    });
    Some(Box::new(ElementaryStreamReader::new(
        Container::Elementary,
        track,
        io::mul(frames, fns),
        framer,
        None,
        Some(direct),
        Box::new(RawPacketizer { source }),
    )))
}
