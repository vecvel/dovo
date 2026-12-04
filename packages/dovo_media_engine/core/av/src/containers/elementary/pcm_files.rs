//! Plain audio file formats: WAV (RIFF WAVE), RF64, BW64, Wave64, AIFF/AIFC, and CAF.

use std::sync::Arc;

use dovo_base::io::{self, Source};
use crate::codec::audio_frames::{self, FrameKind, Parse};
use crate::codec::riff;
use crate::types::{Container, Packet, Reader, Track, TrackKind};

use super::audio::HeaderAudioFramer;
use super::{ElementaryStreamReader, Frame, Framer, Packetizer, RawPacketizer, SeekIndex, SeekPoint, clamped_i64, iec61937};

const W64_TAIL: [u8; 12] = [0x2E, 0x91, 0xCF, 0x11, 0xA5, 0xD6, 0x28, 0xDB, 0x04, 0xC1, 0x00, 0x00];
const W64_CHUNK_TAIL: [u8; 12] = [0xF3, 0xAC, 0xD3, 0x11, 0x8C, 0xD1, 0x00, 0xC0, 0x4F, 0x8E, 0xDB, 0x8A];

pub fn open(source: Source, h: &[u8]) -> Option<Box<dyn Reader>> {
    if h.len() < 12 {
        return None;
    }
    let tag = &h[0..4];
    let form = &h[8..12];
    if matches!(tag, b"RIFF" | b"RF64" | b"BW64") && form == b"WAVE" {
        return wave(source, tag != b"RIFF");
    }
    if tag == b"riff" && h.len() >= 40 && h[4..16] == W64_TAIL && &h[24..28] == b"wave" {
        return wave64(source);
    }
    if tag == b"FORM" && (form == b"AIFF" || form == b"AIFC") {
        return aiff(source, form == b"AIFC");
    }
    if tag == b"caff" {
        return caf(source);
    }
    None
}

fn wave(source: Source, sixty_four: bool) -> Option<Box<dyn Reader>> {
    let mut at = 12i64;
    let mut fmt: Option<Vec<u8>> = None;
    let mut data_start: Option<i64> = None;
    let mut data_size = 0i64;
    let mut ds64_data: Option<i64> = None;
    let file_size = source.size();
    while at + 8 <= file_size {
        let b = source.read(at, 8)?;
        let id = &b[0..4];
        let mut size = io::u32_le(&b, 4) as i64;
        if id == b"ds64" {
            if let Some(body) = source.read(at + 8, 24) {
                ds64_data = Some(io::i64_le(&body, 8));
            }
        } else if id == b"fmt " {
            fmt = source.read(at + 8, size.clamp(0, 4096) as usize);
        } else if id == b"data" {
            data_start = Some(at + 8);
            if size == 0xFFFF_FFFF
                && let Some(d64) = ds64_data {
                    size = d64;
                }
            if size == 0 || size == 0xFFFF_FFFF || size > file_size - at - 8 {
                size = file_size - at - 8;
            }
            if !sixty_four && file_size - (at + 8) > 0xFFFF_FFFF {
                size = file_size - at - 8;
            }
            data_size = size;
        }
        if data_start.is_some() && fmt.is_some() {
            break;
        }
        if id == b"data" {
            size = data_size;
        }
        at = io::add(at, 8 + size + (size & 1));
    }
    let fmt = fmt?;
    let data_start = data_start?;
    if data_size <= 0 {
        return None;
    }
    let (track, framing) = riff::riff_audio(&fmt)?;
    if track.codec_id == "A_PCM/INT/LIT" && track.channels == 2 && track.bit_depth == Some(16)
        && let Some(spdif) = iec61937::open(source.clone(), data_start, data_size, track.sample_rate) {
            return Some(spdif);
        }
    let block_align = if fmt.len() >= 14 { io::u16_le(&fmt, 12) as i64 } else { 0 };
    build_reader(source, track, framing, data_start, data_size, block_align)
}

fn wave64(source: Source) -> Option<Box<dyn Reader>> {
    let mut at = 40i64;
    let mut fmt: Option<Vec<u8>> = None;
    let mut data_start: Option<i64> = None;
    let mut data_size = 0i64;
    let file_size = source.size();
    while at + 24 <= file_size {
        let h = source.read(at, 24)?;
        let id = &h[0..4];
        let size = io::i64_le(&h, 16);
        if size < 24 {
            return None;
        }
        if h[4..16] == W64_CHUNK_TAIL {
            if id == b"fmt " {
                fmt = source.read(at + 24, (size - 24).min(4096) as usize);
            } else if id == b"data" {
                data_start = Some(at + 24);
                data_size = (size - 24).min(file_size - at - 24);
            }
        }
        if data_start.is_some() && fmt.is_some() {
            break;
        }
        at = io::add(at, (size + 7) & !7);
    }
    let fmt = fmt?;
    let data_start = data_start?;
    if data_size <= 0 {
        return None;
    }
    let (track, framing) = riff::riff_audio(&fmt)?;
    let block_align = if fmt.len() >= 14 { io::u16_le(&fmt, 12) as i64 } else { 0 };
    build_reader(source, track, framing, data_start, data_size, block_align)
}

fn aiff(source: Source, compressed: bool) -> Option<Box<dyn Reader>> {
    let mut at = 12i64;
    let mut track: Option<Track> = None;
    let mut bytes_per_frame = 0i64;
    let mut data_start: Option<i64> = None;
    let mut data_size = 0i64;
    let file_size = source.size();
    while at + 8 <= file_size {
        let b = source.read(at, 8)?;
        let id = &b[0..4];
        let mut size = io::u32_be(&b, 4) as i64;
        if size > file_size - at - 8 {
            size = file_size - at - 8;
        }
        if id == b"COMM" && size >= 18 {
            if let Some(c) = source.read(at + 8, size.min(64) as usize) {
                let mut t = Track {
                    channels: io::u16_be(&c, 0) as i64,
                    sample_rate: extended80(&c[8..18]),
                    ..Default::default()
                };
                let bits = io::u16_be(&c, 6) as i64;
                let mut kind = *b"NONE";
                if compressed && c.len() >= 22 {
                    kind.copy_from_slice(&c[18..22]);
                }
                t.bit_depth = Some(bits);
                match &kind {
                    b"NONE" | b"twos" => t.codec_id = "A_PCM/INT/BIG".to_string(),
                    b"sowt" => t.codec_id = "A_PCM/INT/LIT".to_string(),
                    b"in24" => {
                        t.codec_id = "A_PCM/INT/BIG".to_string();
                        t.bit_depth = Some(24);
                    }
                    b"in32" => {
                        t.codec_id = "A_PCM/INT/BIG".to_string();
                        t.bit_depth = Some(32);
                    }
                    b"fl32" | b"FL32" => {
                        t.codec_id = "A_PCM/FLOAT/IEEE/BE".to_string();
                        t.bit_depth = Some(32);
                    }
                    b"fl64" | b"FL64" => {
                        t.codec_id = "A_PCM/FLOAT/IEEE/BE".to_string();
                        t.bit_depth = Some(64);
                    }
                    other => {
                        let s: String = other.iter().map(|&x| x as char).collect();
                        t.codec_id = format!("A_QUICKTIME/{s}");
                    }
                }
                if bits == 8 && t.codec_id.starts_with("A_PCM/INT") {
                    t.codec_id = "A_PCM/INT/S8".to_string();
                }
                bytes_per_frame = io::mul(t.channels, (t.bit_depth.unwrap_or(bits) + 7) / 8);
                track = Some(t);
            }
        } else if id == b"SSND" && size >= 8
            && let Some(body) = source.read(at + 8, 8) {
                let offset = io::u32_be(&body, 0) as i64;
                data_start = Some(io::add(at + 16, offset));
                data_size = size - 8 - offset;
            }
        at = io::add(at, 8 + size + (size & 1));
    }
    let mut t = track?;
    let data_start = data_start?;
    if data_size <= 0 || !valid_rate(t.sample_rate) || t.channels <= 0 {
        return None;
    }
    t.kind = TrackKind::Audio;
    build_reader(source, t, None, data_start, data_size, bytes_per_frame)
}

/// A stored sample rate the timing maths can use: positive and finite (an 80-bit or 64-bit float
/// field can hold infinity or NaN).
fn valid_rate(rate: f64) -> bool {
    rate > 0.0 && rate.is_finite()
}

pub fn extended80(b: &[u8]) -> f64 {
    if b.len() < 10 {
        return 0.0;
    }
    let exponent = (((b[0] & 0x7F) as i32) << 8) | (b[1] as i32);
    let mut mantissa = 0u64;
    for &byte in &b[2..10] {
        mantissa = (mantissa << 8) | byte as u64;
    }
    if (exponent == 0 && mantissa == 0) || exponent == 0x7FFF {
        return 0.0;
    }
    let value = (mantissa as f64) * (exponent - 16383 - 63).exp2_f64();
    if b[0] & 0x80 != 0 { -value } else { value }
}

trait Exp2 {
    fn exp2_f64(self) -> f64;
}

impl Exp2 for i32 {
    fn exp2_f64(self) -> f64 {
        (self as f64).exp2()
    }
}

fn caf(source: Source) -> Option<Box<dyn Reader>> {
    let mut at = 8i64;
    let mut desc: Option<Vec<u8>> = None;
    let mut cookie: Option<Vec<u8>> = None;
    let mut packet_table: Option<Vec<u8>> = None;
    let mut data_start: Option<i64> = None;
    let mut data_size = 0i64;
    let file_size = source.size();
    while at + 12 <= file_size {
        let b = source.read(at, 12)?;
        let id = &b[0..4];
        let mut size = io::u64_be(&b, 4) as i64;
        if id == b"data" && (size < 0 || size > file_size - at - 12) {
            size = file_size - at - 12;
        }
        if size < 0 {
            return None;
        }
        size = size.min(1 << 48);
        match id {
            b"desc" => desc = source.read(at + 12, 32),
            b"kuki" => cookie = source.read(at + 12, size.min(1 << 20) as usize),
            b"pakt" => packet_table = if size < (64 << 20) { source.read(at + 12, size as usize) } else { None },
            b"data" => {
                data_start = Some(at + 16);
                data_size = size - 4;
            }
            _ => {}
        }
        at = io::add(at, 12 + size);
    }
    let d = desc?;
    let data_start = data_start?;
    if d.len() < 32 || data_size <= 0 {
        return None;
    }
    let rate = f64::from_bits(io::u64_be(&d, 0));
    let format = &d[8..12];
    let flags = io::u32_be(&d, 12);
    let bytes_per_packet = io::u32_be(&d, 16) as usize;
    let frames_per_packet = io::u32_be(&d, 20) as usize;
    let channels = io::u32_be(&d, 24) as i64;
    let bits = io::u32_be(&d, 28) as i64;
    if !valid_rate(rate) || channels <= 0 {
        return None;
    }
    let mut t = Track {
        number: 1,
        kind: TrackKind::Audio,
        sample_rate: rate,
        channels,
        bit_depth: (bits > 0).then_some(bits),
        ..Default::default()
    };
    match format {
        b"lpcm" => {
            let float = flags & 1 != 0;
            let little = flags & 2 != 0;
            t.codec_id = match (float, little) {
                (true, true) => "A_PCM/FLOAT/IEEE",
                (true, false) => "A_PCM/FLOAT/IEEE/BE",
                (false, true) => "A_PCM/INT/LIT",
                (false, false) => "A_PCM/INT/BIG",
            }
            .to_string();
            return build_reader(source, t, None, data_start, data_size, bytes_per_packet as i64);
        }
        b"aac " => {
            t.codec_id = "A_AAC".to_string();
            t.codec_private = cookie.as_deref().and_then(esds_decoder_config);
        }
        b"alac" => {
            t.codec_id = "A_ALAC".to_string();
            t.codec_private = cookie;
        }
        b".mp3" => t.codec_id = "A_MPEG/L3".to_string(),
        b".mp2" => t.codec_id = "A_MPEG/L2".to_string(),
        b"ac-3" => t.codec_id = "A_AC3".to_string(),
        b"ec-3" => t.codec_id = "A_EAC3".to_string(),
        b"opus" => t.codec_id = "A_OPUS".to_string(),
        b"flac" => {
            t.codec_id = "A_FLAC".to_string();
            t.codec_private = cookie;
        }
        other => {
            let s: String = other.iter().map(|&x| x as char).collect();
            t.codec_id = format!("A_QUICKTIME/{s}");
        }
    }
    if let Some(table) = packet_table.filter(|p| p.len() >= 24) {
        let mut count = (io::u64_be(&table, 0) as i64).clamp(0, 50_000_000) as usize;
        if bytes_per_packet > 0 {
            // Constant-size packets have no table entries: the data chunk bounds the count.
            count = count.min((data_size / bytes_per_packet as i64) as usize);
        }
        let priming = io::u32_be(&table, 16) as i64;
        let remainder = io::u32_be(&table, 20) as i64;
        let mut sizes = Vec::new();
        let mut frames = Vec::new();
        let mut p = 24usize;
        let varint = |p: &mut usize| -> Option<usize> {
            let mut v = 0usize;
            while *p < table.len() {
                let byte = table[*p];
                *p += 1;
                v = (v << 7) | (byte & 0x7F) as usize;
                if byte & 0x80 == 0 {
                    return Some(v);
                }
            }
            None
        };
        for _ in 0..count {
            let Some(sz) = (if bytes_per_packet > 0 { Some(bytes_per_packet) } else { varint(&mut p) }) else { break };
            let Some(len) = (if frames_per_packet > 0 { Some(frames_per_packet) } else { varint(&mut p) }) else { break };
            sizes.push(sz);
            frames.push(len);
        }
        t.codec_delay_ns = clamped_i64(priming as f64 * 1e9 / rate);
        return table_reader(source, t, data_start, sizes, frames, remainder);
    }
    if bytes_per_packet == 0 || frames_per_packet == 0 {
        return None;
    }
    let count = (data_size / bytes_per_packet as i64).clamp(0, 50_000_000) as usize;
    table_reader(source, t, data_start, vec![bytes_per_packet; count], vec![frames_per_packet; count], 0)
}

pub fn esds_decoder_config(b: &[u8]) -> Option<Vec<u8>> {
    let mut i = 0usize;
    let descriptor = |i: &mut usize| -> Option<(u8, usize)> {
        if *i >= b.len() {
            return None;
        }
        let tag = b[*i];
        *i += 1;
        let mut size = 0usize;
        for _ in 0..4 {
            if *i >= b.len() {
                return None;
            }
            let byte = b[*i];
            *i += 1;
            size = (size << 7) | (byte & 0x7F) as usize;
            if byte & 0x80 == 0 {
                break;
            }
        }
        Some((tag, size))
    };
    while let Some((tag, size)) = descriptor(&mut i) {
        match tag {
            3 => {
                if i + 3 > b.len() {
                    return None;
                }
                let flags = b[i + 2];
                i += 3;
                if flags & 0x80 != 0 {
                    i += 2;
                }
                if flags & 0x40 != 0 && i < b.len() {
                    i += 1 + b[i] as usize;
                }
                if flags & 0x20 != 0 {
                    i += 2;
                }
            }
            4 => i += 13,
            5 => {
                if size > b.len().saturating_sub(i) {
                    return None;
                }
                return Some(b[i..i + size].to_vec());
            }
            _ => i = i.saturating_add(size),
        }
    }
    None
}

/// A reader of `size` bytes from `start`: whole frames for `framing`, else `block_align` blocks
/// (PCM: one sample each; ATRAC3: its frames per block of 1024 samples; else from the bit depth).
pub(super) fn build_reader(
    source: Source,
    mut t: Track,
    framing: Option<FrameKind>,
    start: i64,
    size: i64,
    block_align: i64,
) -> Option<Box<dyn Reader>> {
    t.number = 1;
    t.kind = TrackKind::Audio;
    if let Some(kind) = framing {
        let mut framer = HeaderAudioFramer::new(source.clone(), kind, start, io::add(start, size));
        let first = framer.next_frame()?;
        if let Some(header) = source.read(first.offset, first.size.min(64 * 1024))
            && let Parse::Frame(h) = audio_frames::header(kind, &header, 0) {
                t.sample_rate = h.sample_rate;
                t.channels = h.channels;
                t.codec_id = h.codec_id;
                if kind == FrameKind::Adts {
                    t.codec_private = h.config;
                }
            }
        framer.restart(SeekPoint::start());
        let index = Arc::new(SeekIndex::new(400_000_000));
        let duration = index.build_now(Box::new(HeaderAudioFramer::new(source.clone(), kind, start, io::add(start, size))));
        return Some(Box::new(ElementaryStreamReader::new(
            Container::AudioFile,
            t,
            duration,
            Box::new(framer),
            Some(index),
            None,
            Box::new(RawPacketizer { source }),
        )));
    }
    if block_align <= 0 || !valid_rate(t.sample_rate) {
        return None;
    }
    let pcm = t.codec_id.starts_with("A_PCM");
    let frames_per_block = if pcm {
        1
    } else if let Some(atrac3) = t.codec_private.as_deref().and_then(riff::atrac3_wave) {
        (riff::Atrac3Wave::SAMPLES_PER_FRAME * atrac3.frames_per_block) as i64
    } else {
        1.max((block_align as f64 * 8.0 / (t.channels * t.bit_depth.unwrap_or(4)).max(1) as f64) as i64)
    };
    let blocks_per_packet = if pcm { 4096 } else { 1 };
    let total = io::mul(size / block_align, frames_per_block);
    let duration = clamped_i64(total as f64 * 1e9 / t.sample_rate);
    let rate = t.sample_rate;
    let direct = Box::new(move |ns: i64| -> SeekPoint {
        let frame = clamped_i64(ns.max(0) as f64 * rate / 1e9);
        let blocks = size / block_align;
        let b = (frame / frames_per_block).min((blocks - 1).max(0));
        SeekPoint {
            offset: io::add(start, io::mul(b, block_align)),
            ns: clamped_i64(io::mul(b, frames_per_block) as f64 * 1e9 / rate),
            index: b,
            aux: 0,
        }
    });
    let framer = BlockFramer { start, size, block_bytes: block_align, frames_per_block, blocks_per_packet, rate, block: 0 };
    Some(Box::new(ElementaryStreamReader::new(
        Container::AudioFile,
        t,
        duration,
        Box::new(framer),
        None,
        Some(direct),
        Box::new(RawPacketizer { source }),
    )))
}

fn table_reader(source: Source, mut t: Track, start: i64, sizes: Vec<usize>, frames: Vec<usize>, remainder: i64) -> Option<Box<dyn Reader>> {
    if sizes.is_empty() || !valid_rate(t.sample_rate) {
        return None;
    }
    t.number = 1;
    let table = TableFramer::new(start, sizes, frames, t.sample_rate, remainder);
    let duration = clamped_i64(table.total_frames() as f64 * 1e9 / t.sample_rate);
    let rate = t.sample_rate;
    let offsets = table.offsets.clone();
    let first_frames = table.first_frames.clone();
    let count = table.offsets.len();
    let direct = Box::new(move |ns: i64| -> SeekPoint {
        let frame = clamped_i64(ns as f64 * rate / 1e9);
        let (mut lo, mut hi) = (0usize, first_frames.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            if first_frames[mid] <= frame {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        let k = lo.saturating_sub(2);
        SeekPoint { offset: offsets[k], ns: clamped_i64(first_frames[k] as f64 * 1e9 / rate), index: k as i64, aux: 0 }
    });
    let trim_ns = if remainder > 0 && t.sample_rate > 0.0 { clamped_i64(remainder as f64 * 1e9 / t.sample_rate) } else { 0 };
    let packetizer = TrimmedTablePacketizer { source, last_index: count - 1, trim_ns };
    Some(Box::new(ElementaryStreamReader::new(
        Container::AudioFile,
        t,
        duration,
        Box::new(table),
        None,
        Some(direct),
        Box::new(packetizer),
    )))
}

struct BlockFramer {
    start: i64,
    size: i64,
    block_bytes: i64,
    frames_per_block: i64,
    blocks_per_packet: i64,
    rate: f64,
    block: i64,
}

impl Framer for BlockFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.block = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let blocks = self.size / self.block_bytes;
        if self.block >= blocks {
            return None;
        }
        let count = self.blocks_per_packet.min(blocks - self.block);
        let frames = self.block * self.frames_per_block;
        let ns = clamped_i64(frames as f64 * 1e9 / self.rate);
        let off = io::add(self.start, io::mul(self.block, self.block_bytes));
        let point = SeekPoint { offset: off, ns, index: self.block, aux: 0 };
        self.block += count;
        Some(Frame {
            offset: off,
            size: (count * self.block_bytes) as usize,
            ns,
            duration_ns: clamped_i64(io::mul(count, self.frames_per_block) as f64 * 1e9 / self.rate),
            key: true,
            point,
            strip: 0,
        })
    }
}

struct TableFramer {
    offsets: Vec<i64>,
    sizes: Vec<usize>,
    first_frames: Vec<i64>,
    frames: Vec<usize>,
    rate: f64,
    remainder: i64,
    packet: usize,
}

impl TableFramer {
    fn new(start: i64, sizes: Vec<usize>, frames: Vec<usize>, rate: f64, remainder: i64) -> TableFramer {
        let mut offsets = Vec::with_capacity(sizes.len());
        let mut first_frames = Vec::with_capacity(sizes.len());
        let mut at = start;
        let mut t = 0i64;
        for (&s, &f) in sizes.iter().zip(&frames) {
            offsets.push(at);
            first_frames.push(t);
            at = io::add(at, s as i64);
            t = io::add(t, f as i64);
        }
        TableFramer { offsets, sizes, first_frames, frames, rate, remainder, packet: 0 }
    }

    fn total_frames(&self) -> i64 {
        io::add(self.first_frames.last().copied().unwrap_or(0), self.frames.last().copied().unwrap_or(0) as i64) - self.remainder
    }
}

impl Framer for TableFramer {
    fn restart(&mut self, point: SeekPoint) {
        self.packet = if point.offset < 0 { 0 } else { point.index as usize };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        if self.packet >= self.offsets.len() {
            return None;
        }
        let k = self.packet;
        self.packet += 1;
        let ns = clamped_i64(self.first_frames[k] as f64 * 1e9 / self.rate);
        let point = SeekPoint { offset: self.offsets[k], ns, index: k as i64, aux: 0 };
        Some(Frame {
            offset: self.offsets[k],
            size: self.sizes[k],
            ns,
            duration_ns: clamped_i64(self.frames[k] as f64 * 1e9 / self.rate),
            key: true,
            point,
            strip: 0,
        })
    }
}

struct TrimmedTablePacketizer {
    source: Source,
    last_index: usize,
    trim_ns: i64,
}

impl Packetizer for TrimmedTablePacketizer {
    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet> {
        let size = frame.size.saturating_sub(frame.strip);
        if size == 0 || size >= (256 << 20) {
            return Vec::new();
        }
        let Some(data) = self.source.read(io::add(frame.offset, frame.strip as i64), size) else {
            return Vec::new();
        };
        let mut p = Packet { track, pts_ns: frame.ns, duration_ns: Some(frame.duration_ns), keyframe: true, data, ..Default::default() };
        if self.trim_ns > 0 && frame.point.index as usize == self.last_index {
            p.discard_padding_ns = self.trim_ns;
        }
        vec![p]
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::{MemorySource, Source};

    /// An AIFF rate whose 80-bit exponent overflows f64 (infinity) is not a usable file (fuzz
    /// regression: the track used to carry an infinite sample rate).
    #[test]
    fn aiff_with_an_infinite_sample_rate_is_rejected() {
        let file: [u8; 55] = [
            0x46, 0x4f, 0x52, 0x4d, 0x00, 0x01, 0x9d, 0x9e, 0x41, 0x49, 0x46, 0x46, 0x43, 0x4f, 0x4d, 0x4d,
            0x00, 0x00, 0x00, 0x12, 0x00, 0x01, 0x00, 0x00, 0xce, 0x52, 0x53, 0x4e, 0x44, 0x0e, 0xac, 0x44,
            0xff, 0xff, 0x00, 0xff, 0xff, 0x00, 0x53, 0x53, 0x4e, 0x44, 0x00, 0x01, 0x9d, 0x78, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x02, 0x04, 0xff,
        ];
        assert!(super::extended80(&file[28..38]).is_infinite());
        let source: Source = Arc::new(MemorySource(file.to_vec().into()));
        assert!(super::open(source, &file).is_none());
    }

    /// A CAF packet table claiming 50 million constant-size packets (4 GB each) over 16 bytes of
    /// data: the data chunk bounds the count, so the file is rejected at once instead of building
    /// and walking a table of empty packets (fuzz regression: a timeout).
    #[test]
    fn caf_packet_count_is_bounded_by_the_data() {
        let file: [u8; 120] = [
            0x63, 0x61, 0x66, 0x66, 0x00, 0x01, 0x00, 0x00, // caff, version 1
            0x64, 0x65, 0x73, 0x63, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, // desc, 32
            0x40, 0xe7, 0x70, 0x00, 0x00, 0x00, 0x00, 0x00, 0x61, 0x61, 0x63, 0x20, // 48 kHz, aac
            0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x04, 0x00, // 4 GB packets
            0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, // 2 channels
            0x70, 0x61, 0x6b, 0x74, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, // pakt, 24
            0x00, 0x00, 0x00, 0x00, 0x02, 0xfa, 0xf0, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // 50,000,000 packets
            0x64, 0x61, 0x74, 0x61, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14, // data, 20
            0x00, 0x00, 0x00, 0x00, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
            0x11, 0x11, 0x11, 0x11,
        ];
        let source: Source = Arc::new(MemorySource(file.to_vec().into()));
        assert!(super::open(source, &file).is_none());
    }

    /// An ATRAC3 block holds 1024 samples per frame, whatever its byte count (the track used to
    /// have no decoder, and blocks were timed as 4-bit ADPCM).
    #[test]
    fn atrac3_blocks_are_1024_samples_per_frame() {
        let setup = crate::codec::riff::Atrac3Wave {
            channels: 2,
            sample_rate: 44100,
            frame_bytes: 192,
            frames_per_block: 2,
            joint: false,
        };
        let format = setup.format();
        let mut file = b"RIFF\0\0\0\0WAVEfmt ".to_vec();
        file.extend_from_slice(&(format.len() as u32).to_le_bytes());
        file.extend_from_slice(&format);
        file.extend_from_slice(b"data");
        file.extend_from_slice(&(3 * 384u32).to_le_bytes());
        file.extend_from_slice(&[0u8; 3 * 384]);
        let source: Source = Arc::new(MemorySource(file.clone().into()));
        let mut reader = super::open(source, &file).expect("RIFF reader");
        assert_eq!(reader.tracks()[0].codec_id, "A_MS/ACM");
        assert_eq!(reader.duration_ns(), 3 * 2048 * 1_000_000_000 / 44100);
        let times: Vec<i64> = std::iter::from_fn(|| reader.next_packet()).map(|p| p.pts_ns).collect();
        assert_eq!(times, [0, 2048, 4096].map(|n| n * 1_000_000_000 / 44100));
    }
}
