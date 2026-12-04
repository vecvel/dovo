//! Raw audio streams: ADTS AAC, AC-3 / E-AC-3, DTS / DTS-HD, MPEG audio (MP3 with Xing/VBRI),
//! MLP / TrueHD, and FLAC.

use std::sync::Arc;

use dovo_base::io::{self, Source};
use crate::codec::audio_frames::{self, FrameHeader, FrameKind, Parse};
use crate::codec::truehd::TrueHdMajorSync;
use crate::types::{Container, Packet, Reader, Track, TrackKind};

use super::{
    DirectSeek, ElementaryStreamReader, ForwardBytes, Frame, Framer, Packetizer, RawPacketizer, SeekIndex, SeekPoint, clamped_i64,
    shared_sources,
};

pub fn open(source: Source, _head: &[u8], ext: &str) -> Option<Box<dyn Reader>> {
    let mut start = id3_end(&source);
    if let Some(flac) = flac_open(source.clone(), start) {
        return Some(flac);
    }
    let mut end = tag_start(&source, start);
    if let Some(dtshd) = DtsHdFile::parse(&source, start) {
        start = dtshd.stream_start;
        end = dtshd.stream_end;
        if let Some(format) = dtshd.substream_only
            && let Some(probe) = source.read(start, 16)
                && probe.starts_with(&[0x64, 0x58, 0x20, 0x25]) {
                    return header_audio_open(source, format, start, end);
                }
    }
    let probe_len = (end - start).clamp(0, 256 * 1024) as usize;
    let bytes = source.read(start, probe_len)?;
    if let Some(thd) = truehd_open(source.clone(), &bytes, start, end) {
        return Some(thd);
    }
    let kinds = match ext {
        "mp3" | "mp2" | "mpa" => [FrameKind::Mpeg, FrameKind::Ac3, FrameKind::Dts, FrameKind::Adts],
        "aac" | "adts" => [FrameKind::Adts, FrameKind::Mpeg, FrameKind::Ac3, FrameKind::Dts],
        _ => [FrameKind::Ac3, FrameKind::Dts, FrameKind::Adts, FrameKind::Mpeg],
    };
    let mut best: Option<(FrameKind, usize)> = None;
    for kind in kinds {
        let Some(first) = first_frame(kind, &bytes, 3) else { continue };
        if first < best.map_or(usize::MAX, |b| b.1) {
            best = Some((kind, first));
        }
    }
    let (kind, at) = best?;
    header_audio_open(source, kind, io::add(start, at as i64), end)
}

fn first_frame(kind: FrameKind, b: &[u8], wanted: usize) -> Option<usize> {
    let limit = b.len().min(65536);
    for i in 0..limit {
        if matches!(audio_frames::header(kind, b, i), Parse::Frame(_)) && run(kind, b, i, wanted)
            && (kind != FrameKind::Mpeg || (b[i + 2] >> 4) != 0 || run(kind, b, i, 4 * wanted)) {
                return Some(i);
            }
    }
    None
}

fn run(kind: FrameKind, raw: &[u8], start: usize, count: usize) -> bool {
    let mut i = start;
    let mut first: Option<FrameHeader> = None;
    for k in 0..count {
        match audio_frames::header(kind, raw, i) {
            Parse::Frame(h) => {
                if let Some(ref f) = first {
                    if f.sample_rate != h.sample_rate || (kind == FrameKind::Mpeg && f.codec_id != h.codec_id) {
                        return false;
                    }
                } else {
                    first = Some(h.clone());
                }
                i += h.length;
            }
            Parse::NeedMore => return k > 0 && i >= raw.len(),
            Parse::Invalid => return false,
        }
    }
    true
}

fn id3_end(source: &Source) -> i64 {
    let mut at = 0i64;
    for _ in 0..4 {
        let Some(h) = source.read(at, 10) else { break };
        if h.len() != 10 || !h.starts_with(b"ID3") {
            break;
        }
        let size = (((h[6] & 0x7F) as i64) << 21)
            | (((h[7] & 0x7F) as i64) << 14)
            | (((h[8] & 0x7F) as i64) << 7)
            | ((h[9] & 0x7F) as i64);
        at += 10 + size + if h[5] & 0x10 != 0 { 10 } else { 0 };
    }
    at.min(source.size())
}

fn tag_start(source: &Source, after: i64) -> i64 {
    let mut end = source.size();
    if end - after > 128
        && let Some(t) = source.read(end - 128, 3)
            && t == b"TAG" {
                end -= 128;
            }
    if end - after > 32
        && let Some(f) = source.read(end - 32, 32)
            && f.starts_with(b"APETAGEX") {
                let size = io::u32_le(&f, 12) as i64;
                let header = if io::u32_le(&f, 20) & 0x8000_0000 != 0 { 32 } else { 0 };
                if io::add(size, header) <= end - after {
                    end -= size + header;
                }
            }
    end
}

struct DtsHdFile {
    stream_start: i64,
    stream_end: i64,
    substream_only: Option<FrameKind>,
}

impl DtsHdFile {
    fn parse(source: &Source, offset: i64) -> Option<DtsHdFile> {
        let magic = source.read(offset, 8)?;
        if magic != b"DTSHDHDR" {
            return None;
        }
        let mut at = offset;
        let mut stream: Option<(i64, i64)> = None;
        let mut format: Option<FrameKind> = None;
        let file_size = source.size();
        for _ in 0..64 {
            let Some(b) = source.read(at, 16) else { break };
            if b.len() != 16 {
                break;
            }
            let size = io::u64_be(&b, 8) as i64;
            if size < 0 || size > file_size - at - 16 {
                break;
            }
            let payload = at + 16;
            match &b[0..8] {
                b"STRMDATA" => stream = Some((payload, payload + size)),
                b"AUPR-HDR" => {
                    if size >= 19
                        && let Some(a) = source.read(payload, 19) {
                            let rate = ((a[3] as usize) << 16) | ((a[4] as usize) << 8) | (a[5] as usize);
                            let samples = ((a[10] as i64) << 8) | (a[11] as i64);
                            let mask = ((a[17] as u32) << 8) | (a[18] as u32);
                            let channels = Self::channel_count(mask);
                            if rate > 0 && samples > 0 && channels > 0 {
                                format = Some(FrameKind::DtsSubstream { sample_rate: rate as f64, channels, samples });
                            }
                        }
                }
                _ => {}
            }
            at = payload + size;
            if at >= file_size {
                break;
            }
        }
        let (s, e) = stream?;
        (e > s).then_some(DtsHdFile { stream_start: s, stream_end: e, substream_only: format })
    }

    fn channel_count(mask: u32) -> i64 {
        let pairs = 0x2 | 0x4 | 0x20 | 0x40 | 0x200 | 0x400 | 0x800 | 0x2000 | 0x8000;
        ((mask & 0xFFFF).count_ones() + (mask & pairs).count_ones()) as i64
    }
}

pub struct HeaderAudioFramer {
    bytes: ForwardBytes,
    kind: FrameKind,
    start: i64,
    end: i64,
    offset: i64,
    samples: i64,
    resync: bool,
    /// The bytes from `tail_start` to `end` plus zero padding, so a short final header parses.
    tail: Vec<u8>,
    tail_start: i64,
}

/// Bytes a header (and an AC-3 frame's dependent frames) is parsed from.
const HEADER_WINDOW: i64 = 32 * 1024;

impl HeaderAudioFramer {
    pub fn new(source: Source, kind: FrameKind, start: i64, end: i64) -> HeaderAudioFramer {
        HeaderAudioFramer {
            bytes: ForwardBytes::with_chunk(source, 256 * 1024),
            kind,
            start,
            end,
            offset: start,
            samples: 0,
            resync: false,
            tail: Vec::new(),
            tail_start: end,
        }
    }

    fn frame_at(&mut self, at: i64) -> Option<(FrameHeader, usize)> {
        let (kind, end) = (self.kind, self.end);
        let window: &[u8] = if io::add(at, HEADER_WINDOW) >= end {
            // The last window is copied and padded once, not per offset: resync steps through
            // damaged data one byte at a time.
            if at < self.tail_start {
                self.tail = self.bytes.bytes(at, (end - at).max(0) as usize).to_vec();
                self.tail.resize(self.tail.len() + 32, 0);
                self.tail_start = at;
            }
            self.tail.get((at - self.tail_start) as usize..).unwrap_or(&[])
        } else {
            self.bytes.bytes(at, HEADER_WINDOW as usize)
        };
        let h = match audio_frames::header(kind, window, 0) {
            Parse::Frame(h) if io::add(at, h.length as i64) <= end => h,
            _ => return None,
        };
        let mut length = h.length;
        if kind == FrameKind::Ac3 && h.independent {
            while let Parse::Frame(d) = audio_frames::header(kind, window, length) {
                if d.independent || io::add(at, (length + d.length) as i64) > end {
                    break;
                }
                length += d.length;
            }
        }
        Some((h, length))
    }
}

impl Framer for HeaderAudioFramer {
    fn restart(&mut self, point: SeekPoint) {
        if point.offset < 0 {
            self.offset = self.start;
            self.samples = 0;
            self.resync = false;
        } else {
            self.offset = point.offset.max(self.start);
            self.samples = point.index;
            self.resync = point.aux != 0;
        }
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let mut skipped = 0i64;
        while self.offset < self.end {
            let at = self.offset;
            if let Some((h, length)) = self.frame_at(at)
                && (!self.resync || at + length as i64 >= self.end || self.frame_at(at + length as i64).is_some()) {
                    self.resync = false;
                    if !h.independent {
                        self.offset += length as i64;
                        continue;
                    }
                    let ns = if h.sample_rate > 0.0 { clamped_i64(self.samples as f64 * 1e9 / h.sample_rate) } else { 0 };
                    let point = SeekPoint { offset: at, ns, index: self.samples, aux: 0 };
                    let duration_ns = h.duration_ns();
                    self.offset += length as i64;
                    self.samples += h.samples;
                    return Some(Frame { offset: at, size: length, ns, duration_ns, key: true, point, strip: h.strip });
                }
            self.resync = true;
            self.offset += 1;
            skipped += 1;
            if skipped > (4 << 20) {
                return None;
            }
        }
        None
    }
}

fn header_audio_open(source: Source, kind: FrameKind, start: i64, end: i64) -> Option<Box<dyn Reader>> {
    let head = source.read(start, (end - start).clamp(0, 64 * 1024) as usize)?;
    let h = match audio_frames::header(kind, &head, 0) {
        Parse::Frame(h) => h,
        _ => return None,
    };
    let mut track = Track {
        number: 1,
        kind: TrackKind::Audio,
        codec_id: h.codec_id.clone(),
        sample_rate: h.sample_rate,
        channels: h.channels,
        ..Default::default()
    };
    if kind == FrameKind::Adts {
        track.codec_private = h.config.clone();
    }
    if kind == FrameKind::Ac3 && h.independent {
        let mut at = h.length;
        while let Parse::Frame(d) = audio_frames::header(kind, &head, at) {
            if d.independent {
                break;
            }
            track.channels += (d.channels - 2).max(0);
            track.codec_id = "A_EAC3".to_string();
            at += d.length;
        }
    }
    let mut data_start = start;
    let mut frames: Option<i64> = None;
    let mut toc: Option<Vec<u8>> = None;
    let mut padding_samples = 0i64;
    if kind == FrameKind::Mpeg
        && let Some(vbr) = Mp3InfoFrame::parse(&head, &h) {
            data_start = start + h.length as i64;
            frames = vbr.frames;
            toc = vbr.toc;
            if let Some(delay) = vbr.delay {
                track.codec_delay_ns = clamped_i64((delay + 529) as f64 * 1e9 / h.sample_rate);
                padding_samples = (vbr.padding.unwrap_or(0) - 529).max(0);
            }
        }
    let (read_source, pass_source) = shared_sources(source.clone());
    let framer = Box::new(HeaderAudioFramer::new(read_source.clone(), kind, data_start, end));
    let frame_ns = h.duration_ns();
    let mut duration = 0i64;
    let mut index: Option<Arc<SeekIndex>> = None;
    let mut direct: Option<DirectSeek> = None;
    let samples_per_frame = h.samples;
    if let Some(f_count) = frames.filter(|&n| n > 0) {
        duration = io::mul(f_count, frame_ns);
        if let Some(toc) = toc {
            let bytes_total = end - data_start;
            direct = Some(Box::new(move |ns: i64| -> SeekPoint {
                let fraction = (ns as f64 / duration.max(1) as f64).clamp(0.0, 0.999);
                let slot = ((fraction * 100.0) as usize).min(99);
                let lo = toc[slot] as f64;
                let hi = if slot < 99 { toc[slot + 1] as f64 } else { 256.0 };
                let position = (lo + (hi - lo) * (fraction * 100.0 - slot as f64)) / 256.0;
                let frame = clamped_i64(fraction * f_count as f64);
                SeekPoint {
                    offset: io::add(data_start, clamped_i64(position * bytes_total as f64)),
                    ns: io::mul(frame, frame_ns),
                    index: io::mul(frame, samples_per_frame),
                    aux: 1,
                }
            }));
        }
    }
    if direct.is_none() && constant_frames(&source, kind, data_start, end, &h) {
        let frame_bytes = h.length as f64;
        let count = clamped_i64((end - data_start) as f64 / frame_bytes);
        if duration <= 0 {
            duration = io::mul(count, frame_ns);
        }
        direct = Some(Box::new(move |ns: i64| -> SeekPoint {
            let frame = (ns.max(0) / frame_ns.max(1)).min((count - 1).max(0));
            SeekPoint {
                offset: io::add(data_start, clamped_i64(frame as f64 * frame_bytes)),
                ns: io::mul(frame, frame_ns),
                index: io::mul(frame, samples_per_frame),
                aux: 1,
            }
        }));
    }
    if direct.is_none() {
        let built = Arc::new(SeekIndex::new(400_000_000));
        let pass = Box::new(HeaderAudioFramer::new(pass_source, kind, data_start, end));
        if end - start <= super::SMALL_FILE {
            duration = built.build_now(pass);
        } else {
            built.build_background(pass);
            duration = clamped_i64((end - data_start) as f64 / h.length.max(1) as f64 * frame_ns as f64);
        }
        index = Some(built);
    }
    let packetizer = Box::new(PaddedAudioPacketizer {
        source: read_source,
        sample_rate: track.sample_rate,
        padding_samples,
        total_samples: frames.map(|f| io::mul(f, samples_per_frame)),
    });
    Some(Box::new(ElementaryStreamReader::new(Container::Elementary, track, duration, framer, index, direct, packetizer)))
}

fn constant_frames(source: &Source, kind: FrameKind, start: i64, end: i64, first: &FrameHeader) -> bool {
    if kind == FrameKind::Adts {
        return false;
    }
    let Some(raw) = source.read(start, (end - start).clamp(0, 256 * 1024) as usize) else {
        return false;
    };
    let mut at = 0usize;
    let mut count = 0usize;
    while let Parse::Frame(h) = audio_frames::header(kind, &raw, at) {
        let diff = h.length.abs_diff(first.length);
        if diff > if kind == FrameKind::Mpeg { 1 } else { 0 } || (!h.independent && kind != FrameKind::Ac3) {
            return false;
        }
        if kind == FrameKind::Ac3 && !h.independent {
            return false;
        }
        at += h.length;
        count += 1;
    }
    count >= 8
}

struct PaddedAudioPacketizer {
    source: Source,
    sample_rate: f64,
    padding_samples: i64,
    total_samples: Option<i64>,
}

impl Packetizer for PaddedAudioPacketizer {
    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet> {
        let size = frame.size.saturating_sub(frame.strip);
        if size == 0 || size >= (256 << 20) {
            return Vec::new();
        }
        let Some(data) = self.source.read(io::add(frame.offset, frame.strip as i64), size) else {
            return Vec::new();
        };
        let mut p = Packet { track, pts_ns: frame.ns, duration_ns: Some(frame.duration_ns), keyframe: true, data, ..Default::default() };
        if self.padding_samples > 0
            && let Some(total) = self.total_samples
                && self.sample_rate > 0.0 {
                    let samples_here = clamped_i64((frame.duration_ns as f64 * self.sample_rate / 1e9).round());
                    if io::add(frame.point.index, samples_here) >= total {
                        p.discard_padding_ns = clamped_i64(self.padding_samples as f64 * 1e9 / self.sample_rate);
                    }
                }
        vec![p]
    }
}

struct Mp3InfoFrame {
    frames: Option<i64>,
    toc: Option<Vec<u8>>,
    delay: Option<i64>,
    padding: Option<i64>,
}

impl Mp3InfoFrame {
    fn parse(b: &[u8], h: &FrameHeader) -> Option<Mp3InfoFrame> {
        if b.len() < h.length.min(200) || b.len() <= 4 {
            return None;
        }
        let v1 = h.samples == 1152;
        let mono = (b[3] >> 6) == 3;
        let side_info = if v1 { if mono { 17 } else { 32 } } else if mono { 9 } else { 17 };
        let mut info = Mp3InfoFrame { frames: None, toc: None, delay: None, padding: None };
        let mut at = 4 + side_info;
        if at + 8 <= b.len() && (&b[at..at + 4] == b"Xing" || &b[at..at + 4] == b"Info") {
            let flags = io::u32_be(b, at + 4);
            at += 8;
            if flags & 1 != 0 && at + 4 <= b.len() {
                info.frames = Some(io::u32_be(b, at) as i64);
                at += 4;
            }
            if flags & 2 != 0 {
                at += 4;
            }
            if flags & 4 != 0 && at + 100 <= b.len() {
                info.toc = Some(b[at..at + 100].to_vec());
                at += 100;
            }
            if flags & 8 != 0 {
                at += 4;
            }
            if at + 24 <= b.len() && b[at..at + 4].iter().all(|c| c.is_ascii_alphabetic()) {
                let d = at + 21;
                info.delay = Some(((b[d] as i64) << 4) | ((b[d + 1] >> 4) as i64));
                info.padding = Some((((b[d + 1] & 0x0F) as i64) << 8) | (b[d + 2] as i64));
            }
            return Some(info);
        }
        at = 4 + 32;
        if at + 26 <= b.len() && &b[at..at + 4] == b"VBRI" {
            info.frames = Some(io::u32_be(b, at + 14) as i64);
            let entries = io::u16_be(b, at + 18) as usize;
            let scale = io::u16_be(b, at + 20) as i64;
            let size = io::u16_be(b, at + 22) as usize;
            let mut table = vec![0i64];
            let mut p = at + 26;
            if (1..=4).contains(&size) {
                for _ in 0..entries {
                    if p + size > b.len() {
                        break;
                    }
                    let v = io::be(b, p, size) as i64;
                    let next = io::add(*table.last().unwrap(), io::mul(v, scale));
                    table.push(next);
                    p += size;
                }
            }
            if table.len() > 2
                && let Some(&total) = table.last()
                    && total > 0 {
                        info.toc = Some(
                            (0..100)
                                .map(|slot| {
                                    let x = slot as f64 / 100.0 * (table.len() - 1) as f64;
                                    let k = (x as usize).min(table.len() - 2);
                                    let v = table[k] as f64 + (table[k + 1] - table[k]) as f64 * (x - k as f64);
                                    (v / total as f64 * 256.0).clamp(0.0, 255.0) as u8
                                })
                                .collect(),
                        );
                    }
            return Some(info);
        }
        None
    }
}

struct TrueHdFramer {
    bytes: ForwardBytes,
    start: i64,
    end: i64,
    offset: i64,
    samples: i64,
    rate: f64,
    unit_samples: i64,
    seeking: bool,
}

impl Framer for TrueHdFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
        self.samples = if point.offset < 0 { 0 } else { point.index };
        self.seeking = point.offset >= 0;
    }

    fn next_frame(&mut self) -> Option<Frame> {
        while self.offset + 4 <= self.end {
            let at = self.offset;
            let h = self.bytes.bytes(at, 64);
            if h.len() < 4 {
                return None;
            }
            let length = ((((h[0] & 0x0F) as usize) << 8) | (h[1] as usize)) * 2;
            if length < 4 || io::add(at, length as i64) > self.end {
                return None;
            }
            let major = h.len() >= 8 && h[4] == 0xF8 && h[5] == 0x72 && h[6] == 0x6F && (h[7] == 0xBA || h[7] == 0xBB);
            if self.seeking && !major {
                self.offset += length as i64;
                continue;
            }
            self.seeking = false;
            let ns = clamped_i64(self.samples as f64 * 1e9 / self.rate);
            let point = SeekPoint { offset: at, ns, index: self.samples, aux: 0 };
            self.offset += length as i64;
            self.samples += self.unit_samples;
            return Some(Frame {
                offset: at,
                size: length,
                ns,
                duration_ns: clamped_i64(self.unit_samples as f64 * 1e9 / self.rate),
                key: major,
                point,
                strip: 0,
            });
        }
        None
    }
}

fn truehd_open(source: Source, b: &[u8], start: i64, end: i64) -> Option<Box<dyn Reader>> {
    if b.len() < 32 || b[4] != 0xF8 || b[5] != 0x72 || b[6] != 0x6F || (b[7] != 0xBA && b[7] != 0xBB) {
        return None;
    }
    let truehd = b[7] == 0xBA;
    let rate_code = if truehd { b[8] >> 4 } else { b[9] >> 4 };
    let rate = match rate_code {
        0..=2 => 48000i64 << rate_code,
        8..=10 => 44100i64 << (rate_code - 8),
        _ => return None,
    };
    let channels = TrueHdMajorSync::parse(b, 4).map_or(2, |m| m.best_channels().min(8));
    let track = Track {
        number: 1,
        kind: TrackKind::Audio,
        codec_id: if truehd { "A_TRUEHD" } else { "A_MLP" }.to_string(),
        sample_rate: rate as f64,
        channels,
        ..Default::default()
    };
    let unit = 40i64 << (rate_code & 7);
    let (read_source, pass_source) = shared_sources(source);
    let framer = Box::new(TrueHdFramer {
        bytes: ForwardBytes::new(read_source.clone()),
        start,
        end,
        offset: start,
        samples: 0,
        rate: rate as f64,
        unit_samples: unit,
        seeking: false,
    });
    let index = Arc::new(SeekIndex::new(400_000_000));
    let pass = Box::new(TrueHdFramer {
        bytes: ForwardBytes::new(pass_source),
        start,
        end,
        offset: start,
        samples: 0,
        rate: rate as f64,
        unit_samples: unit,
        seeking: false,
    });
    let duration = if end - start <= super::SMALL_FILE {
        index.build_now(pass)
    } else {
        index.build_background(pass);
        let average = ((((b[0] & 0x0F) as usize) << 8 | b[1] as usize) * 2).max(64) as f64;
        clamped_i64((end - start) as f64 / average * unit as f64 * 1e9 / rate as f64)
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

struct FlacFramer {
    bytes: ForwardBytes,
    start: i64,
    rate: f64,
    fixed_block: i64,
    channels: i64,
    offset: i64,
}

impl FlacFramer {
    fn header_at(&mut self, at: i64) -> Option<(i64, i64)> {
        let h = self.bytes.bytes(at, 16);
        if h.len() < 6 || h[0] != 0xFF || h[1] & 0xFE != 0xF8 {
            return None;
        }
        let variable = h[1] & 1 == 1;
        let block_code = h[2] >> 4;
        let rate_code = h[2] & 0x0F;
        let channel_code = (h[3] >> 4) as i64;
        let bits_code = (h[3] >> 1) & 7;
        if block_code == 0 || rate_code == 15 || channel_code >= 11 || bits_code == 3 || h[3] & 1 != 0 {
            return None;
        }
        let mut i = 4usize;
        let lead = h[i];
        let mut value: i64;
        let mut extra = 0usize;
        if lead & 0x80 == 0 {
            value = lead as i64;
        } else {
            let mut mask = 0x40u8;
            extra = 1;
            while lead & mask != 0 && extra < 7 {
                mask >>= 1;
                extra += 1;
            }
            if (extra >= 7 && !variable) || (lead & 0xC0 != 0xC0 && extra != 7) {
                return None;
            }
            value = (lead & mask.wrapping_sub(1)) as i64;
            for k in 1..=extra {
                if i + k >= h.len() || h[i + k] & 0xC0 != 0x80 {
                    return None;
                }
                value = (value << 6) | (h[i + k] & 0x3F) as i64;
            }
        }
        i += 1 + extra;
        let block = match block_code {
            1 => 192i64,
            2..=5 => 576i64 << (block_code - 2),
            6 => {
                if i >= h.len() {
                    return None;
                }
                let v = h[i] as i64 + 1;
                i += 1;
                v
            }
            7 => {
                if i + 1 >= h.len() {
                    return None;
                }
                let v = (((h[i] as i64) << 8) | h[i + 1] as i64) + 1;
                i += 2;
                v
            }
            _ => 256i64 << (block_code - 8),
        };
        if rate_code == 12 {
            i += 1;
        } else if rate_code == 13 || rate_code == 14 {
            i += 2;
        }
        if i >= h.len() || Self::crc8(&h[..i]) != h[i] {
            return None;
        }
        let frame_channels = if channel_code < 8 { channel_code + 1 } else { 2 };
        if frame_channels != self.channels {
            return None;
        }
        let sample = if variable { value } else { io::mul(value, self.fixed_block) };
        Some((sample, block))
    }

    fn crc8(b: &[u8]) -> u8 {
        let mut crc = 0u8;
        for &byte in b {
            crc ^= byte;
            for _ in 0..8 {
                crc = if crc & 0x80 != 0 { (crc << 1) ^ 0x07 } else { crc << 1 };
            }
        }
        crc
    }

    fn next_header(&mut self, from: i64) -> Option<(i64, i64, i64)> {
        let mut at = from;
        let size = self.bytes.size();
        while at + 6 <= size {
            let win_len = (size - at).min(1 << 20) as usize;
            let (cand_off, wlen) = {
                let b = self.bytes.bytes(at, win_len);
                if b.len() < 6 {
                    return None;
                }
                let mut candidates = Vec::new();
                for i in 0..b.len() - 1 {
                    if b[i] == 0xFF && b[i + 1] & 0xFE == 0xF8 {
                        candidates.push(at + i as i64);
                    }
                }
                (candidates, b.len())
            };
            for cand in cand_off {
                if let Some((sample, block)) = self.header_at(cand) {
                    return Some((cand, sample, block));
                }
            }
            if at + wlen as i64 >= size {
                return None;
            }
            at += (wlen - 1) as i64;
        }
        None
    }
}

impl Framer for FlacFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let (off, sample, block) = self.next_header(self.offset)?;
        let mut after = off + 2;
        let mut end = self.bytes.size();
        let target_sample = io::add(sample, block);
        while let Some((n_off, n_sample, _)) = self.next_header(after) {
            if n_sample >= target_sample {
                end = n_off;
                break;
            }
            after = n_off + 2;
        }
        self.offset = end;
        let ns = clamped_i64(sample as f64 * 1e9 / self.rate);
        let point = SeekPoint { offset: off, ns, index: sample, aux: 0 };
        Some(Frame {
            offset: off,
            size: (end - off) as usize,
            ns,
            duration_ns: clamped_i64(block as f64 * 1e9 / self.rate),
            key: true,
            point,
            strip: 0,
        })
    }
}

fn flac_open(source: Source, start: i64) -> Option<Box<dyn Reader>> {
    let magic = source.read(start, 4)?;
    if magic != b"fLaC" {
        return None;
    }
    let mut at = start + 4;
    let mut config = b"fLaC".to_vec();
    let mut info: Option<Vec<u8>> = None;
    let mut seek_table: Vec<(i64, i64)> = Vec::new();
    let file_size = source.size();
    while at + 4 <= file_size {
        let b = source.read(at, 4)?;
        let kind = b[0] & 0x7F;
        let last = b[0] & 0x80 != 0;
        let length = (((b[1] as usize) << 16) | ((b[2] as usize) << 8) | (b[3] as usize)) as i64;
        if length > file_size - at - 4 {
            return None;
        }
        if (kind == 0 || kind == 3)
            && let Some(s) = source.read(at + 4, length as usize) {
                if kind == 0 {
                    info = Some(s);
                } else {
                    let mut k = 0usize;
                    while k + 18 <= s.len() {
                        let sample = io::u64_be(&s, k) as i64;
                        let offset = io::u64_be(&s, k + 8) as i64;
                        if sample != -1 {
                            seek_table.push((sample, offset));
                        }
                        k += 18;
                    }
                }
            }
        if kind != 1 && kind != 6 && length < (1 << 20)
            && let Some(mut block) = source.read(at, 4 + length as usize) {
                block[0] &= 0x7F;
                config.extend_from_slice(&block);
            }
        at += 4 + length;
        if last {
            break;
        }
    }
    let s = info?;
    if s.len() < 18 {
        return None;
    }
    let max_block = (((s[2] as i64) << 8) | s[3] as i64).max(1);
    let rate = ((s[10] as i64) << 12) | ((s[11] as i64) << 4) | ((s[12] >> 4) as i64);
    let channels = (((s[12] >> 1) & 7) + 1) as i64;
    let bits = ((((s[12] & 1) << 4) | (s[13] >> 4)) + 1) as i64;
    let total = (((s[13] & 0x0F) as i64) << 32) | io::u32_be(&s, 14) as i64;
    if rate <= 0 {
        return None;
    }
    if let Some(last_hdr) = last_block_header(&config) {
        config[last_hdr] |= 0x80;
    }
    let track = Track {
        number: 1,
        kind: TrackKind::Audio,
        codec_id: "A_FLAC".to_string(),
        codec_private: Some(config),
        sample_rate: rate as f64,
        channels,
        bit_depth: Some(bits),
        ..Default::default()
    };
    let (read_source, pass_source) = shared_sources(source.clone());
    let framer = Box::new(FlacFramer {
        bytes: ForwardBytes::new(read_source.clone()),
        start: at,
        rate: rate as f64,
        fixed_block: max_block,
        channels,
        offset: at,
    });
    let index = Arc::new(SeekIndex::new(0));
    let mut duration = if total > 0 { clamped_i64(total as f64 * 1e9 / rate as f64) } else { 0 };
    if seek_table.len() >= 2 {
        for (sample, off) in seek_table {
            index.add(SeekPoint { offset: io::add(at, off), ns: clamped_i64(sample as f64 * 1e9 / rate as f64), index: sample, aux: 0 });
        }
        index.finish(duration);
    } else {
        let pass = Box::new(FlacFramer {
            bytes: ForwardBytes::new(pass_source),
            start: at,
            rate: rate as f64,
            fixed_block: max_block,
            channels,
            offset: at,
        });
        if file_size - at <= super::SMALL_FILE {
            duration = duration.max(index.build_now(pass));
        } else {
            index.build_background(pass);
        }
    }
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

fn last_block_header(b: &[u8]) -> Option<usize> {
    let mut at = 4usize;
    let mut last = None;
    while at + 4 <= b.len() {
        last = Some(at);
        at += 4 + (((b[at + 1] as usize) << 16) | ((b[at + 2] as usize) << 8) | (b[at + 3] as usize));
    }
    last
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::{MemorySource, Source};
    use super::HeaderAudioFramer;
    use crate::codec::audio_frames::FrameKind;
    use crate::containers::elementary::Framer;

    /// Damage between frames is stepped over a byte at a time and the frames after it, in the
    /// file's last window, are found (fuzz regression: every step copied a 32 KB window, so a few
    /// hundred KB of damage took seconds).
    #[test]
    fn resync_across_damage_finds_the_frames_after_it() {
        // MPEG-1 Layer III, 128 kbit/s, 44.1 kHz: 417-byte frames.
        let frame = |f: &mut Vec<u8>| {
            f.extend_from_slice(&[0xff, 0xfb, 0x90, 0x00]);
            f.resize(f.len() + 413, 0x11);
        };
        let mut file = Vec::new();
        (0..3).for_each(|_| frame(&mut file));
        file.resize(file.len() + 300_000, 0x5a);
        let after = file.len() as i64;
        (0..2).for_each(|_| frame(&mut file));
        let end = file.len() as i64;
        let source: Source = Arc::new(MemorySource(file.into()));
        let mut framer = HeaderAudioFramer::new(source, FrameKind::Mpeg, 0, end);
        let offsets: Vec<i64> = std::iter::from_fn(|| framer.next_frame()).map(|f| f.offset).collect();
        assert_eq!(offsets, [0, 417, 834, after, after + 417]);
    }
}
