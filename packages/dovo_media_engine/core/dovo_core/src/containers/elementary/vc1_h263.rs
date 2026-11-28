//! Raw VC-1 (Advanced profile Annex E), VC-1 RCV (Simple/Main), and H.263 elementary streams.

use crate::codec::bits::BitReader;
use crate::codec::nal;
use crate::codec::riff::{self, VFW_CODEC_ID};
use crate::io::{self, Source};
use crate::media::{Reader, Track, TrackKind};

use super::{ElementaryStreamReader, ForwardBytes, Frame, Framer, SeekPoint, clamped_i64, frame_ns};

struct Vc1SequenceHeader {
    width: i64,
    height: i64,
    rate: Option<f64>,
    display_width: Option<i64>,
    display_height: Option<i64>,
}

impl Vc1SequenceHeader {
    fn parse(b: &[u8]) -> Option<Vc1SequenceHeader> {
        let data = nal::rbsp(&b[..b.len().min(32)]);
        let mut r = BitReader::new(&data);
        if r.read(2)? != 3 {
            return None;
        }
        r.skip(3);
        r.skip(2);
        r.skip(3);
        r.skip(5);
        r.skip(1);
        let w = r.read(12)?;
        let h = r.read(12)?;
        r.skip(6);
        let mut rate = None;
        let mut display_width = None;
        let mut display_height = None;
        if r.flag() {
            let dw = r.read(14)?;
            let dh = r.read(14)?;
            display_width = Some(dw + 1);
            display_height = Some(dh + 1);
            if r.flag() && r.read(4) == Some(15) {
                r.skip(16);
            }
            if r.flag() {
                if !r.flag() {
                    if let (Some(nr), Some(dr)) = (r.read(8), r.read(4)) {
                        if (1..=7).contains(&nr) && (1..=2).contains(&dr) {
                            const NUMERATORS: [f64; 7] = [24.0, 25.0, 30.0, 50.0, 60.0, 48.0, 72.0];
                            rate = Some(NUMERATORS[(nr - 1) as usize] * 1000.0 / if dr == 1 { 1000.0 } else { 1001.0 });
                        }
                    }
                } else if let Some(exp) = r.read(16) {
                    rate = Some((exp + 1) as f64 / 32.0);
                }
            }
        }
        Some(Vc1SequenceHeader { width: (w + 1) * 2, height: (h + 1) * 2, rate, display_width, display_height })
    }
}

struct Vc1Framer {
    bytes: ForwardBytes,
    frame_ns: i64,
    offset: i64,
    index: i64,
}

impl Framer for Vc1Framer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = point.offset.max(0);
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let size = self.bytes.size();
        if self.offset >= size {
            return None;
        }
        let start = self.bytes.next_start_code(self.offset)?;
        let mut p = start;
        let mut saw_frame = false;
        let mut key = false;
        let mut end = size;
        loop {
            let Some(code) = self.bytes.u8(p + 3) else { break };
            match code {
                0x0D => {
                    if saw_frame {
                        end = p;
                        break;
                    }
                    saw_frame = true;
                }
                0x0E | 0x0F | 0x1D | 0x1E | 0x1F => {
                    if saw_frame {
                        end = p;
                        break;
                    }
                    if code == 0x0E {
                        key = true;
                    }
                }
                _ => {}
            }
            let Some(n) = self.bytes.next_start_code(p + 3) else { break };
            p = n;
        }
        if !saw_frame && end <= start {
            return None;
        }
        self.offset = end;
        let ns = io::mul(self.index, self.frame_ns);
        let point = SeekPoint { offset: start, ns, index: self.index, aux: 0 };
        self.index += 1;
        Some(Frame {
            offset: start,
            size: (end - start) as usize,
            ns,
            duration_ns: self.frame_ns,
            key: key && saw_frame,
            point,
            strip: 0,
        })
    }
}

pub fn vc1_looks_like(h: &[u8]) -> bool {
    let mut i = 0usize;
    while i < h.len() && h[i] == 0 && i < 64 {
        i += 1;
    }
    i >= 2 && i + 1 < h.len() && h[i] == 1 && h[i + 1] == 0x0F
}

pub fn vc1_open(source: Source) -> Option<Box<dyn Reader>> {
    let b = source.read(0, source.size().min(1 << 20) as usize)?;
    let mut codes = Vec::new();
    let mut i = 0usize;
    while i + 3 < b.len() && codes.len() < 64 {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            codes.push(i);
            i += 3;
        } else {
            i += 1;
        }
    }
    let &seq_at = codes.iter().find(|&&c| b[c + 3] == 0x0F)?;
    let seq = Vc1SequenceHeader::parse(&b[seq_at + 4..])?;
    let config_end = codes.iter().copied().find(|&c| c > seq_at && b[c + 3] == 0x0D).unwrap_or(b.len());
    let mut track = Track {
        number: 1,
        kind: TrackKind::Video,
        codec_id: "V_VC1".to_string(),
        width: seq.width,
        height: seq.height,
        codec_private: Some(b[seq_at..config_end].to_vec()),
        ..Default::default()
    };
    if let (Some(dw), Some(dh)) = (seq.display_width, seq.display_height) {
        if (dw != seq.width || dh != seq.height) && dh > 0 {
            track.display_width = Some((dw as f64 * seq.height as f64 / dh as f64).round() as i64);
            track.display_height = Some(seq.height);
        }
    }
    let fns = frame_ns(seq.rate, seq.width, seq.height);
    track.default_duration_ns = Some(fns);
    ElementaryStreamReader::from_framer(source, track, move |s| {
        Box::new(Vc1Framer { bytes: ForwardBytes::new(s), frame_ns: fns, offset: 0, index: 0 })
    })
}

pub struct RcvHeader {
    pub extra_data: Vec<u8>,
    pub width: i64,
    pub height: i64,
    pub rate: i64,
    pub first_frame: i64,
    pub timed: bool,
}

pub fn rcv_header(h: &[u8]) -> Option<RcvHeader> {
    if h.len() < 20 || (h[3] != 0xC5 && h[3] != 0x85) {
        return None;
    }
    let extra = io::u32_le(h, 4) as usize;
    if !(4..=64).contains(&extra) || 16 + extra > h.len() {
        return None;
    }
    let height = io::u32_le(h, 8 + extra) as i64;
    let width = io::u32_le(h, 12 + extra) as i64;
    if width <= 0 || height <= 0 || width > 4096 || height > 4096 {
        return None;
    }
    let mut at = 16 + extra;
    let mut rate = 0i64;
    let v2 = h[3] & 0x40 != 0;
    if v2 {
        if at + 16 > h.len() || io::u32_le(h, at) != 12 {
            return None;
        }
        rate = io::u32_le(h, at + 12) as i64;
        at += 16;
    }
    Some(RcvHeader { extra_data: h[8..8 + extra].to_vec(), width, height, rate, first_frame: at as i64, timed: v2 })
}

struct RcvFramer {
    bytes: ForwardBytes,
    start: i64,
    timed: bool,
    frame_ns: Option<i64>,
    offset: i64,
    index: i64,
}

impl Framer for RcvFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let header = if self.timed { 8i64 } else { 4i64 };
        let at = self.offset;
        if at + header > self.bytes.size() {
            return None;
        }
        let word = self.bytes.u32le(at)?;
        let size = (word & 0x00FF_FFFF) as usize;
        if io::add(at + header, size as i64) > self.bytes.size() {
            return None;
        }
        let mut ns = io::mul(self.index, self.frame_ns.unwrap_or(40_000_000));
        if self.frame_ns.is_none() && self.timed {
            if let Some(ms) = self.bytes.u32le(at + 4) {
                ns = io::mul(ms as i64, 1_000_000);
            }
        }
        let point = SeekPoint { offset: at, ns, index: self.index, aux: 0 };
        self.offset += header + size as i64;
        self.index += 1;
        Some(Frame {
            offset: at,
            size: header as usize + size,
            ns,
            duration_ns: self.frame_ns.unwrap_or(0),
            key: word & 0x8000_0000 != 0,
            point,
            strip: header as usize,
        })
    }
}

pub fn rcv_open(source: Source, header: &RcvHeader) -> Option<Box<dyn Reader>> {
    let mut track = Track {
        number: 1,
        kind: TrackKind::Video,
        codec_id: VFW_CODEC_ID.to_string(),
        four_cc: Some("WMV3".to_string()),
        width: header.width,
        height: header.height,
        codec_private: Some(riff::vfw_header(b"WMV3", header.width, header.height, &header.extra_data)),
        ..Default::default()
    };
    let fns = if header.rate > 0 && header.rate < 1000 {
        Some(frame_ns(Some(header.rate as f64), header.width, header.height))
    } else if !header.timed || !rcv_frames_are_timed(&source, header) {
        Some(frame_ns(None, header.width, header.height))
    } else {
        None
    };
    track.default_duration_ns = fns;
    let first_frame = header.first_frame;
    let timed = header.timed;
    ElementaryStreamReader::from_framer(source, track, move |s| {
        Box::new(RcvFramer { bytes: ForwardBytes::new(s), start: first_frame, timed, frame_ns: fns, offset: first_frame, index: 0 })
    })
}

fn rcv_frames_are_timed(source: &Source, header: &RcvHeader) -> bool {
    let mut framer = RcvFramer {
        bytes: ForwardBytes::new(source.clone()),
        start: header.first_frame,
        timed: true,
        frame_ns: None,
        offset: header.first_frame,
        index: 0,
    };
    let mut last = -1i64;
    for _ in 0..8 {
        let Some(f) = framer.next_frame() else { break };
        if f.ns <= last {
            return false;
        }
        last = f.ns;
    }
    last > 0
}

struct H263PictureHeader {
    temporal_reference: i64,
    intra: bool,
    width: Option<i64>,
    height: Option<i64>,
    clock: Option<f64>,
}

impl H263PictureHeader {
    fn parse(b: &[u8]) -> Option<H263PictureHeader> {
        let mut r = BitReader::new(&b[..b.len().min(24)]);
        if r.read(22)? != 0x20 {
            return None;
        }
        let tr = r.read(8)?;
        if r.read(1)? != 1 || r.read(1)? != 0 {
            return None;
        }
        r.skip(3);
        let format = r.read(3)?;
        if format == 0 {
            return None;
        }
        let size = |f: i64| -> Option<(i64, i64)> {
            Some(match f {
                1 => (128, 96),
                2 => (176, 144),
                3 => (352, 288),
                4 => (704, 576),
                5 => (1408, 1152),
                _ => return None,
            })
        };
        if format != 7 {
            let ty = r.read(1)?;
            let sz = size(format);
            return Some(H263PictureHeader {
                temporal_reference: tr,
                intra: ty == 0,
                width: sz.map(|s| s.0),
                height: sz.map(|s| s.1),
                clock: None,
            });
        }
        let ufep = r.read(3)?;
        let mut source_format = 0i64;
        let mut custom_clock = false;
        if ufep == 1 {
            source_format = r.read(3)?;
            custom_clock = r.read(1)? == 1;
            r.skip(14);
        }
        let ty = r.read(3)?;
        r.skip(6);
        let (mut width, mut height) = (None, None);
        if ufep == 1 {
            if let Some(sz) = size(source_format) {
                width = Some(sz.0);
                height = Some(sz.1);
            }
        }
        if r.read(1) == Some(1) {
            r.skip(2);
        }
        if ufep == 1 && source_format == 6 {
            let par = r.read(4)?;
            let w = r.read(9)?;
            if r.read(1)? != 1 {
                return None;
            }
            let h = r.read(9)?;
            width = Some((w + 1) * 4);
            height = Some(h * 4);
            if par == 15 {
                r.skip(16);
            }
        }
        let mut clock = None;
        if custom_clock {
            if let (Some(conv), Some(div)) = (r.read(1), r.read(7)) {
                if div > 0 {
                    clock = Some(1_800_000.0 / (div as f64 * if conv == 1 { 1001.0 } else { 1000.0 }));
                }
            }
        }
        Some(H263PictureHeader { temporal_reference: tr, intra: ty == 0, width, height, clock })
    }
}

struct H263Framer {
    bytes: ForwardBytes,
    clock: f64,
    offset: i64,
    index: i64,
    ticks: i64,
    last_reference: i64,
}

impl H263Framer {
    fn next_picture(&mut self, from: i64) -> Option<i64> {
        let mut i = from;
        let size = self.bytes.size();
        while i + 3 <= size {
            let win_len = (size - i).min(1 << 16) as usize;
            let (found, wlen) = {
                let w = self.bytes.bytes(i, win_len);
                if w.len() < 3 {
                    return None;
                }
                let mut f = None;
                for k in 0..w.len() - 2 {
                    if w[k] == 0 && w[k + 1] == 0 && w[k + 2] & 0xFC == 0x80 {
                        f = Some(k);
                        break;
                    }
                }
                (f, w.len())
            };
            if let Some(k) = found {
                return Some(i + k as i64);
            }
            if i + wlen as i64 >= size {
                return None;
            }
            i += (wlen - 2) as i64;
        }
        None
    }
}

impl Framer for H263Framer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = point.offset.max(0);
        self.index = if point.offset < 0 { 0 } else { point.index };
        self.ticks = if point.offset < 0 { 0 } else { point.aux };
        self.last_reference = -1;
    }

    fn next_frame(&mut self) -> Option<Frame> {
        if self.offset >= self.bytes.size() {
            return None;
        }
        let start = self.next_picture(self.offset)?;
        let end = self.next_picture(start + 3).unwrap_or_else(|| self.bytes.size());
        self.offset = end;
        let header = H263PictureHeader::parse(self.bytes.bytes(start, 24));
        if let Some(ref h) = header {
            if let Some(c) = h.clock {
                self.clock = c;
            }
            if self.last_reference >= 0 {
                self.ticks += (h.temporal_reference - self.last_reference + 256) % 256;
            }
            self.last_reference = h.temporal_reference;
        }
        let ns = clamped_i64(self.ticks as f64 * 1e9 / self.clock);
        let point = SeekPoint { offset: start, ns, index: self.index, aux: self.ticks };
        self.index += 1;
        Some(Frame {
            offset: start,
            size: (end - start) as usize,
            ns,
            duration_ns: clamped_i64(1e9 / self.clock),
            key: header.is_some_and(|h| h.intra),
            point,
            strip: 0,
        })
    }
}

pub fn h263_first_picture(h: &[u8]) -> Option<usize> {
    let limit = h.len().min(64);
    for i in 0..limit.saturating_sub(2) {
        if h[i] == 0 && h[i + 1] == 0 && h[i + 2] & 0xFC == 0x80 && H263PictureHeader::parse(&h[i..]).is_some() {
            return Some(i);
        }
    }
    None
}

pub fn h263_open(source: Source, h: &[u8]) -> Option<Box<dyn Reader>> {
    let at = h263_first_picture(h)?;
    let first = H263PictureHeader::parse(&h[at..])?;
    let (width, height) = (first.width?, first.height?);
    let clock = first.clock.unwrap_or(30000.0 / 1001.0);
    let track = Track {
        number: 1,
        kind: TrackKind::Video,
        codec_id: "V_H263".to_string(),
        width,
        height,
        default_duration_ns: Some(clamped_i64(1e9 / clock)),
        ..Default::default()
    };
    ElementaryStreamReader::from_framer(source, track, move |s| {
        Box::new(H263Framer { bytes: ForwardBytes::new(s), clock, offset: 0, index: 0, ticks: 0, last_reference: -1 })
    })
}
