//! DSD audio readers (`.dsf`, `.dff` / DSDIFF), DST lossless frame decoder, and portable
//! two-stage Kaiser-windowed FIR DSD-to-PCM decimator.
//!
//! Supported codec IDs:
//! - `"A_DSD/LSBF"`: planar DSD bytes, least-significant bit first (DSF).
//! - `"A_DSD/MSBF"`: planar DSD bytes, most-significant bit first (DSF).
//! - `"A_DSD/MSBF/INTERLEAVED"`: byte-interleaved DSD, most-significant bit first (DSDIFF).
//! - `"A_DST"`: Direct Stream Transfer frames (compressed DSDIFF).
//!
//! Decimation converts 1-bit DSD (64x..512x 44.1/48 kHz) into 32-bit float PCM at 88.2/96 kHz
//! (or 176.4/192 kHz for DSD256 and above) in two stages:
//! 1. Kaiser-windowed low-pass FIR over the bit stream, evaluated 8 bits at a time via per-byte
//!    lookup tables, decimating down to 352.8 kHz (or 384 kHz).
//! 2. 256-tap Kaiser-windowed low-pass FIR decimating by 4 (or 2), removing ultrasonic shaped noise
//!    before it can alias into the audio band.

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::speakers::{self, speaker::*};
use crate::decoders::audio::AudioDecoder;
use crate::io::{self, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

/// Bit-reversal lookup table for 8-bit values (MSB <-> LSB order and DST first-bit probability).
pub static BIT_REVERSED: [u8; 256] = {
    let mut table = [0u8; 256];
    let mut v = 0usize;
    while v < 256 {
        let mut r = 0u8;
        let mut k = 0;
        while k < 8 {
            if (v & (1 << k)) != 0 {
                r |= 0x80 >> k;
            }
            k += 1;
        }
        table[v] = r;
        v += 1;
    }
    table
};

/// Skips one or more leading ID3v2 tags before the format header.
fn skip_id3v2(source: &Source) -> i64 {
    let mut start = 0i64;
    let total = source.size();
    for _ in 0..8 {
        let Some(head) = source.read(start, 10) else {
            break;
        };
        if head.len() < 10
            || &head[0..3] != b"ID3"
            || head[3] < 2
            || head[3] >= 5
            || (head[6] | head[7] | head[8] | head[9]) & 0x80 != 0
        {
            break;
        }
        let body = ((head[6] as i64) << 21)
            | ((head[7] as i64) << 14)
            | ((head[8] as i64) << 7)
            | (head[9] as i64);
        let size = 10 + body + if (head[5] & 0x10) != 0 { 10 } else { 0 };
        if size <= 0 || start + size > total {
            break;
        }
        start += size;
    }
    start
}

// MARK: - DSF Reader

/// Reader for DSF (`.dsf`) files.
pub struct DsfReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    data_start: i64,
    block_size: usize,
    channels: usize,
    blocks: usize,
    /// Bytes per channel containing audio (the final block may be zero/silence padded).
    audio_bytes: i64,
    next: usize,
}

impl DsfReader {
    fn open(source: Source, start: i64) -> Option<Self> {
        let h = source.read(start, 92)?;
        if &h[0..4] != b"DSD " || io::u64_le(&h, 4) != 28 {
            return None;
        }
        if &h[28..32] != b"fmt " || io::u32_le(&h, 40) != 1 {
            return None;
        }
        let fmt_size = io::u64_le(&h, 32);
        if !(52..=(1 << 20)).contains(&fmt_size) {
            return None;
        }
        let channel_type = io::u32_le(&h, 48);
        let channels = io::u32_le(&h, 52) as usize;
        let rate = io::u32_le(&h, 56);
        let bits_per_sample = io::u32_le(&h, 60);
        let samples = io::i64_le(&h, 64);
        let block_size = io::u32_le(&h, 72) as usize;

        if channels == 0
            || channels > 8
            || rate < 2_822_400
            || (!rate.is_multiple_of(44_100) && !rate.is_multiple_of(48_000))
            || (bits_per_sample != 1 && bits_per_sample != 8)
            || block_size == 0
            || block_size > (1 << 20)
        {
            return None;
        }

        let data_at = io::add(start, 28 + fmt_size as i64);
        let d = source.read(data_at, 12)?;
        if &d[0..4] != b"data" {
            return None;
        }
        let data_size = io::i64_le(&d, 4);
        if data_size < 12 {
            return None;
        }
        let data_start = data_at + 12;
        let available = (data_size - 12).min(source.size() - data_start).max(0);
        let group_bytes = (block_size as i64) * (channels as i64);
        let blocks = (available / group_bytes) as usize;
        if blocks == 0 {
            return None;
        }

        let audio_bytes = samples
            .max(0)
            .saturating_add(7)
            .div_euclid(8)
            .min((blocks as i64) * (block_size as i64));
        let lsb_first = bits_per_sample == 1;

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: if lsb_first { "A_DSD/LSBF" } else { "A_DSD/MSBF" }.to_string(),
            codec_private: Some(vec![channel_type as u8]),
            sample_rate: rate as f64,
            channels: channels as i64,
            bit_depth: Some(1),
            ..Track::default()
        };
        let duration_ns = io::ns(samples.max(0) as f64 / rate as f64 * 1e9);

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            data_start,
            block_size,
            channels,
            blocks,
            audio_bytes,
            next: 0,
        })
    }
}

impl Reader for DsfReader {
    fn container(&self) -> Container {
        Container::AudioFile
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        let bytes = (ns.max(0) as f64) / 1e9 * self.tracks[0].sample_rate / 8.0;
        let idx = if bytes.is_finite() && bytes >= 0.0 {
            ((bytes as u64) / (self.block_size as u64)) as usize
        } else {
            0
        };
        self.next = idx.min(self.blocks);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        if self.next >= self.blocks {
            return None;
        }
        let k = self.next;
        self.next += 1;
        let start_byte = (k as i64) * (self.block_size as i64);
        let used_i64 = (self.audio_bytes - start_byte).min(self.block_size as i64);
        if used_i64 <= 0 {
            return None;
        }
        let used = used_i64 as usize;
        let group_size = self.block_size * self.channels;
        let raw = self.source.read(self.data_start + (k as i64) * (group_size as i64), group_size)?;

        // Planar layout: each channel's `used` bytes back to back.
        let mut data = Vec::with_capacity(used * self.channels);
        for c in 0..self.channels {
            let base = c * self.block_size;
            data.extend_from_slice(&raw[base..base + used]);
        }
        let rate = self.tracks[0].sample_rate;
        let pts_ns = io::ns((start_byte * 8) as f64 / rate * 1e9);
        let duration_ns = io::ns((used * 8) as f64 / rate * 1e9);
        Some(Packet {
            track: 1,
            pts_ns,
            duration_ns: Some(duration_ns),
            keyframe: true,
            data,
            ..Packet::default()
        })
    }
}

// MARK: - DSDIFF Reader

/// Bytes per channel emitted per packet for uncompressed DSDIFF.
const DFF_RAW_BYTES_PER_CHANNEL: usize = 4096;

/// Reader for DSDIFF (`.dff`) files, supporting both uncompressed DSD and compressed DST.
pub struct DffReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    channels: usize,
    /// Uncompressed: sound data bounds. DST: `DST ` chunk body bounds.
    body_start: i64,
    body_end: i64,
    is_dst: bool,
    dst_frames: usize,
    /// File offsets of `DSTF` chunk headers from the `DSTI` index when present.
    dst_index: Vec<i64>,
    position: i64,
    frame: usize,
}

impl DffReader {
    fn open(source: Source, start: i64) -> Option<Self> {
        let h = source.read(start, 16)?;
        if &h[0..4] != b"FRM8" || &h[12..16] != b"DSD " {
            return None;
        }
        let form_size = io::u64_be(&h, 4).min(1 << 48) as i64;
        let file_size = source.size();
        let form_end = file_size.min(io::add(start, 12 + form_size));

        let mut at = start + 16;
        let mut rate = 0u32;
        let mut channels = 0usize;
        let mut compression = [0u8; 4];
        let mut speaker_bytes = Vec::new();
        let mut body: Option<(i64, i64, bool)> = None;
        let mut dst_frames = 0usize;
        let mut dst_index = Vec::new();

        while at + 12 <= form_end {
            let Some(c) = source.read(at, 12) else {
                break;
            };
            let id = [c[0], c[1], c[2], c[3]];
            let size_u64 = io::u64_be(&c, 4);
            if size_u64 > (1 << 48) {
                break;
            }
            let size = size_u64 as i64;
            let chunk_start = at + 12;
            if chunk_start + size > file_size + 1 {
                break;
            }

            match &id {
                b"PROP" => {
                    if (4..(1 << 20)).contains(&size)
                        && let Some(p) = source.read(chunk_start, size as usize)
                        && &p[0..4] == b"SND "
                    {
                        let mut i = 4usize;
                        while i + 12 <= p.len() {
                            let sub = &p[i..i + 4];
                            let n_u64 = io::u64_be(&p, i + 4);
                            let b = i + 12;
                            if n_u64 > (p.len() - b) as u64 {
                                break;
                            }
                            let n = n_u64 as usize;
                            match sub {
                                b"FS  " if n >= 4 => rate = io::u32_be(&p, b),
                                b"CHNL" if n >= 2 => {
                                    channels = io::u16_be(&p, b) as usize;
                                    speaker_bytes.clear();
                                    let mut k = b + 2;
                                    while k + 4 <= b + n {
                                        speaker_bytes.extend_from_slice(&p[k..k + 4]);
                                        k += 4;
                                    }
                                }
                                b"CMPR" if n >= 4 => {
                                    compression.copy_from_slice(&p[b..b + 4]);
                                }
                                _ => {}
                            }
                            i = b + n + (n & 1);
                        }
                    }
                }
                b"DSD " => {
                    body = Some((chunk_start, file_size.min(chunk_start + size), false));
                }
                b"DST " => {
                    body = Some((chunk_start, file_size.min(chunk_start + size), true));
                    if let Some(f) = source.read(chunk_start, 24)
                        && &f[0..4] == b"FRTE"
                    {
                        dst_frames = io::u32_be(&f, 12) as usize;
                    }
                }
                b"DSTI" => {
                    // Each entry: 8-byte offset + 4-byte length of a DSTF chunk.
                    if (12..(64 << 20)).contains(&size)
                        && let Some(d) = source.read(chunk_start, size as usize)
                    {
                        let mut i = 0usize;
                        while i + 12 <= d.len() {
                            dst_index.push(io::u64_be(&d, i).min(1 << 48) as i64);
                            i += 12;
                        }
                    }
                }
                _ => {}
            }

            at = chunk_start + size + (size & 1);
        }

        let (body_start, body_end, is_dst) = body?;
        if rate < 2_822_400
            || channels == 0
            || channels > 6
            || !((&compression == b"DSD " && !is_dst) || (&compression == b"DST " && is_dst))
        {
            return None;
        }

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: if is_dst { "A_DST" } else { "A_DSD/MSBF/INTERLEAVED" }.to_string(),
            codec_private: Some(speaker_bytes),
            sample_rate: rate as f64,
            channels: channels as i64,
            bit_depth: Some(1),
            ..Track::default()
        };
        let duration_ns = if is_dst {
            (dst_frames as i64).saturating_mul(1_000_000_000) / 75
        } else {
            let per_ch_bytes = (body_end - body_start).max(0) / channels as i64;
            io::ns((per_ch_bytes * 8) as f64 / rate as f64 * 1e9)
        };

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            channels,
            body_start,
            body_end,
            is_dst,
            dst_frames,
            dst_index,
            position: body_start,
            frame: 0,
        })
    }

    /// Scans forward from `from` for the next `"DSTF"` chunk header within the DST body.
    fn resync_dstf(&self, from: i64) -> Option<i64> {
        let mut at = from;
        while at < self.body_end {
            let len = (self.body_end - at).min(65_536) as usize;
            let window = self.source.read(at, len)?;
            if window.len() < 4 {
                return None;
            }
            for i in 0..=window.len() - 4 {
                if &window[i..i + 4] == b"DSTF" {
                    return Some(at + i as i64);
                }
            }
            if window.len() <= 3 {
                return None;
            }
            at += (window.len() - 3) as i64;
        }
        None
    }
}

impl Reader for DffReader {
    fn container(&self) -> Container {
        Container::AudioFile
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        let seconds = (ns.max(0) as f64) / 1e9;
        if self.is_dst {
            let target = if seconds.is_finite() {
                ((seconds * 75.0) as usize).min(self.dst_frames.saturating_sub(1))
            } else {
                0
            };
            if target < self.dst_index.len() {
                let off = self.dst_index[target];
                if off >= self.body_start && off <= self.body_end {
                    self.position = off;
                    self.frame = target;
                    return;
                }
            }
            // No usable index: land proportionally and resync to the next DSTF header.
            let span = (self.body_end - self.body_start).max(0) as f64;
            let est = self.body_start
                + (span * target as f64 / self.dst_frames.max(1) as f64) as i64;
            let at = self.body_start.max(est & !1);
            self.position = self.resync_dstf(at).unwrap_or(self.body_end);
            self.frame = (((self.position - self.body_start).max(0) as f64 / span.max(1.0))
                * self.dst_frames as f64) as usize;
        } else {
            let per_ch_raw = (seconds * self.tracks[0].sample_rate / 8.0) as i64;
            let aligned = (per_ch_raw / DFF_RAW_BYTES_PER_CHANNEL as i64)
                * DFF_RAW_BYTES_PER_CHANNEL as i64;
            self.position = self
                .body_end
                .min(io::add(self.body_start, aligned.max(0) * self.channels as i64));
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        if !self.is_dst {
            if self.position >= self.body_end {
                return None;
            }
            let max_chunk = (DFF_RAW_BYTES_PER_CHANNEL * self.channels) as i64;
            let avail = (self.body_end - self.position).min(max_chunk) as usize;
            let count = (avail / self.channels) * self.channels;
            if count == 0 {
                return None;
            }
            let data = self.source.read(self.position, count)?;
            let rate = self.tracks[0].sample_rate;
            let pts_ns = io::ns(
                (((self.position - self.body_start) / self.channels as i64) * 8) as f64 / rate * 1e9,
            );
            let duration_ns = io::ns(((count / self.channels) * 8) as f64 / rate * 1e9);
            self.position += count as i64;
            return Some(Packet {
                track: 1,
                pts_ns,
                duration_ns: Some(duration_ns),
                keyframe: true,
                data,
                ..Packet::default()
            });
        }

        while self.position + 12 <= self.body_end {
            let c = self.source.read(self.position, 12)?;
            let id = &c[0..4];
            let size_u64 = io::u64_be(&c, 4);
            let start = self.position + 12;
            if size_u64 > (self.body_end - start).max(0) as u64 {
                self.position = self.body_end;
                return None;
            }
            let size = size_u64 as i64;
            self.position = start + size + (size & 1);
            if id != b"DSTF" || size == 0 || size >= (1 << 22) {
                continue;
            }
            let Some(data) = self.source.read(start, size as usize) else {
                continue;
            };
            let pts_ns = (self.frame as i64) * 1_000_000_000 / 75;
            self.frame += 1;
            return Some(Packet {
                track: 1,
                pts_ns,
                duration_ns: Some(1_000_000_000 / 75),
                keyframe: true,
                data,
                ..Packet::default()
            });
        }
        None
    }
}

/// Opens a DSF (`.dsf`) or DSDIFF (`.dff`) reader based on header magic (after optional ID3v2).
pub fn open_reader(source: Source, _ext: &str) -> Option<Box<dyn Reader>> {
    let start = skip_id3v2(&source);
    let head_len = (source.size() - start).clamp(0, 28) as usize;
    let head = source.read(start, head_len)?;
    if head.len() >= 28 && &head[0..4] == b"DSD " && io::u64_le(&head, 4) == 28 {
        return DsfReader::open(source, start).map(|r| Box::new(r) as Box<dyn Reader>);
    }
    if head.len() >= 16 && &head[0..4] == b"FRM8" && &head[12..16] == b"DSD " {
        return DffReader::open(source, start).map(|r| Box::new(r) as Box<dyn Reader>);
    }
    None
}

// MARK: - DSD Decoder & Two-Stage Kaiser FIR Decimator

#[derive(Clone, Copy, PartialEq, Eq)]
enum DsdLayout {
    /// Planar bytes per channel (DSF).
    Planar { lsb_first: bool },
    /// Byte-interleaved MSB-first (DSDIFF uncompressed).
    Interleaved,
    /// Direct Stream Transfer frames (DSDIFF compressed).
    Dst,
}

/// Resolves CoreAudio speaker labels from a DSF channel type byte or DSDIFF 4-char channel IDs.
fn speakers_for_track(track: &Track) -> Option<Vec<u32>> {
    let n = usize::try_from(track.channels).ok()?;
    if n == 0 || n > 8 {
        return None;
    }
    if (track.codec_id == "A_DSD/LSBF" || track.codec_id == "A_DSD/MSBF")
        && let Some(&ch_type) = track.codec_private.as_deref().and_then(|b| b.first())
    {
        let layout: Option<&[u32]> = match ch_type {
            1 => Some(&[CENTER]),
            2 => Some(&[LEFT, RIGHT]),
            3 => Some(&[LEFT, RIGHT, CENTER]),
            4 => Some(&[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND]),
            5 => Some(&[LEFT, RIGHT, CENTER, LFE]),
            6 => Some(&[LEFT, RIGHT, CENTER, LEFT_SURROUND, RIGHT_SURROUND]),
            7 => Some(&[LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND]),
            _ => None,
        };
        if let Some(l) = layout
            && l.len() == n
        {
            return Some(l.to_vec());
        }
    }
    if track.codec_id != "A_DSD/LSBF"
        && let Some(priv_bytes) = track.codec_private.as_deref()
        && priv_bytes.len() == 4 * n
    {
        let mut list = Vec::with_capacity(n);
        for chunk in priv_bytes.as_chunks::<4>().0 {
            let sp = match chunk {
                b"SLFT" | b"MLFT" => LEFT,
                b"SRGT" | b"MRGT" => RIGHT,
                b"C   " => CENTER,
                b"LFE " => LFE,
                b"LS  " => LEFT_SURROUND,
                b"RS  " => RIGHT_SURROUND,
                _ => {
                    list.clear();
                    break;
                }
            };
            if list.contains(&sp) {
                list.clear();
                break;
            }
            list.push(sp);
        }
        if list.len() == n {
            return Some(list);
        }
    }
    speakers::wave_default(n)
}

/// DSD / DST software audio decoder outputting interleaved `f32` PCM.
pub struct DsdDecoder {
    channels: usize,
    speakers: Vec<u32>,
    layout: DsdLayout,
    decimator: DsdDecimator,
    dst: Option<DstFrameDecoder>,
    planes: Vec<Vec<u8>>,
}

impl DsdDecoder {
    fn new(dsd_rate: f64, channels: usize, layout: DsdLayout, speakers: Vec<u32>) -> Option<Self> {
        if channels == 0 || channels > 8 || speakers.len() != channels {
            return None;
        }
        let decimator = DsdDecimator::new(dsd_rate, channels)?;
        let dst = if layout == DsdLayout::Dst {
            Some(DstFrameDecoder::new(dsd_rate, channels)?)
        } else {
            None
        };
        Some(Self {
            channels,
            speakers,
            layout,
            decimator,
            dst,
            planes: vec![Vec::new(); channels],
        })
    }

    fn extract_planes(&mut self, packet: &[u8]) -> Option<usize> {
        match self.layout {
            DsdLayout::Planar { lsb_first } => {
                let per = packet.len() / self.channels;
                if per == 0 {
                    return None;
                }
                for c in 0..self.channels {
                    let src = &packet[c * per..(c + 1) * per];
                    let dst = &mut self.planes[c];
                    dst.clear();
                    dst.reserve(per);
                    if lsb_first {
                        dst.extend(src.iter().map(|&b| BIT_REVERSED[b as usize]));
                    } else {
                        dst.extend_from_slice(src);
                    }
                }
                Some(per)
            }
            DsdLayout::Interleaved => {
                let per = packet.len() / self.channels;
                if per == 0 {
                    return None;
                }
                for c in 0..self.channels {
                    let dst = &mut self.planes[c];
                    dst.clear();
                    dst.reserve(per);
                    for i in 0..per {
                        dst.push(packet[i * self.channels + c]);
                    }
                }
                Some(per)
            }
            DsdLayout::Dst => {
                let dst_dec = self.dst.as_mut()?;
                let interleaved = dst_dec.decode(packet)?;
                let per = interleaved.len() / self.channels;
                if per == 0 {
                    return None;
                }
                for c in 0..self.channels {
                    let dst = &mut self.planes[c];
                    dst.clear();
                    dst.reserve(per);
                    for i in 0..per {
                        dst.push(interleaved[i * self.channels + c]);
                    }
                }
                Some(per)
            }
        }
    }
}

impl AudioDecoder for DsdDecoder {
    fn sample_rate(&self) -> f64 {
        self.decimator.output_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    /// Stage-one history covers ~0.1 ms; 2 ms of pre-roll settles both FIR stages after a seek.
    fn pre_roll_ns(&self) -> i64 {
        2_000_000
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let per = self.extract_planes(packet)?;
        if per == 0 {
            return None;
        }
        let samples = self.decimator.process(&self.planes);
        if samples.is_empty() {
            None
        } else {
            Some(samples)
        }
    }

    fn reset(&mut self) {
        self.decimator.reset();
    }
}

/// Opens a DSD or DST decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.unsupported_encoding {
        return None;
    }
    let layout = match track.codec_id.as_str() {
        "A_DSD/LSBF" => DsdLayout::Planar { lsb_first: true },
        "A_DSD/MSBF" => DsdLayout::Planar { lsb_first: false },
        "A_DSD/MSBF/INTERLEAVED" => DsdLayout::Interleaved,
        "A_DST" => DsdLayout::Dst,
        _ => return None,
    };
    let channels = usize::try_from(track.channels).ok()?;
    let sp = speakers_for_track(track)?;
    DsdDecoder::new(track.sample_rate, channels, layout, sp)
        .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

const STAGE2_TAPS: usize = 256;

/// Two-stage Kaiser-windowed FIR DSD-to-PCM decimator.
struct DsdDecimator {
    output_rate: f64,
    channels: usize,
    /// Input bytes per stage-one output sample (8 DSD bits per byte).
    stride: usize,
    /// Stage one: per window byte position, partial FIR sum for every byte value `0..256`.
    tables: Vec<[f32; 256]>,
    window_bytes: usize,
    /// Stage two: 256-tap linear-phase low-pass FIR kernel.
    stage2: [f32; STAGE2_TAPS],
    factor2: usize,
    /// Per-channel carried-over stage-one input bytes and stage-two intermediate samples.
    history: Vec<Vec<u8>>,
    middle: Vec<Vec<f32>>,
    /// Reusable scratch buffers to avoid per-packet allocations.
    scratch_in: Vec<u8>,
    channel_out: Vec<Vec<f32>>,
    out: Vec<f32>,
}

impl DsdDecimator {
    fn new(dsd_rate: f64, channels: usize) -> Option<Self> {
        if !dsd_rate.is_finite() || dsd_rate <= 0.0 || channels == 0 {
            return None;
        }
        // Check 44.1 kHz family (352.8 kHz intermediate) first, then 48 kHz family (384 kHz).
        let (mid_rate, ratio) = Self::match_ratio(dsd_rate, 352_800.0)
            .or_else(|| Self::match_ratio(dsd_rate, 384_000.0))?;

        let stride = ratio / 8;
        let taps1 = 96 * stride;
        let h1 = kaiser_low_pass(taps1, 175_000.0 / dsd_rate, 12.0);
        let window_bytes = taps1 / 8;

        let mut tables = Vec::with_capacity(window_bytes);
        for j in 0..window_bytes {
            let mut t = [0.0f32; 256];
            for (v, slot) in t.iter_mut().enumerate() {
                let mut sum = 0.0f64;
                for k in 0..8 {
                    let bit = if ((v >> (7 - k)) & 1) == 1 { 1.0 } else { -1.0 };
                    sum += bit * h1[8 * j + k];
                }
                *slot = sum as f32;
            }
            tables.push(t);
        }

        let factor2 = if dsd_rate >= 11_289_600.0 { 2 } else { 4 };
        let output_rate = mid_rate / factor2 as f64;
        let cutoff2 = if factor2 == 4 { 37_000.0 } else { 60_000.0 };
        let h2 = kaiser_low_pass(STAGE2_TAPS, cutoff2 / mid_rate, 13.0);
        let mut stage2 = [0.0f32; STAGE2_TAPS];
        for (i, &v) in h2.iter().rev().enumerate() {
            stage2[i] = v as f32;
        }

        Some(Self {
            output_rate,
            channels,
            stride,
            tables,
            window_bytes,
            stage2,
            factor2,
            history: vec![vec![0x69u8; window_bytes]; channels],
            middle: vec![vec![0.0f32; STAGE2_TAPS - 1]; channels],
            scratch_in: Vec::new(),
            channel_out: vec![Vec::new(); channels],
            out: Vec::new(),
        })
    }

    fn match_ratio(dsd_rate: f64, mid_rate: f64) -> Option<(f64, usize)> {
        let ratio = dsd_rate / mid_rate;
        if !(8.0..=64.0).contains(&ratio) || ratio != ratio.round() {
            return None;
        }
        let r = ratio as usize;
        if r.is_power_of_two() {
            Some((mid_rate, r))
        } else {
            None
        }
    }

    fn reset(&mut self) {
        for h in &mut self.history {
            h.clear();
            h.resize(self.window_bytes, 0x69);
        }
        for m in &mut self.middle {
            m.clear();
            m.resize(STAGE2_TAPS - 1, 0.0);
        }
    }

    /// Decimates one packet of MSB-first DSD byte planes into interleaved `f32` PCM.
    fn process(&mut self, planes: &[Vec<u8>]) -> &[f32] {
        let mut produced = 0usize;
        let stride = self.stride;
        let window_bytes = self.window_bytes;
        let factor2 = self.factor2;
        let stage2 = &self.stage2;

        for (c, plane) in planes.iter().enumerate().take(self.channels) {
            self.scratch_in.clear();
            self.scratch_in.extend_from_slice(&self.history[c]);
            self.scratch_in.extend_from_slice(plane);

            let input = &self.scratch_in;
            let count1 = input.len().saturating_sub(window_bytes) / stride;
            let mid = &mut self.middle[c];
            mid.reserve(count1);

            for i in 0..count1 {
                let base = (i + 1) * stride;
                let window = &input[base..base + window_bytes];
                let mut sum = 0.0f32;
                for (table, &byte) in self.tables.iter().zip(window) {
                    sum += table[byte as usize];
                }
                mid.push(sum);
            }

            // Retain the tail starting one stride after the last consumed window.
            let tail_start = count1 * stride;
            self.history[c].clear();
            self.history[c].extend_from_slice(&input[tail_start..]);

            // Stage two: portable 256-tap FIR decimation.
            let count2 = if mid.len() >= STAGE2_TAPS {
                (mid.len() - STAGE2_TAPS) / factor2 + 1
            } else {
                0
            };
            let y = &mut self.channel_out[c];
            y.clear();
            y.reserve(count2);

            for i in 0..count2 {
                let slice = &mid[i * factor2..i * factor2 + STAGE2_TAPS];
                let mut acc0 = 0.0f32;
                let mut acc1 = 0.0f32;
                let mut acc2 = 0.0f32;
                let mut acc3 = 0.0f32;
                let mut k = 0usize;
                while k < STAGE2_TAPS {
                    acc0 += slice[k] * stage2[k];
                    acc1 += slice[k + 1] * stage2[k + 1];
                    acc2 += slice[k + 2] * stage2[k + 2];
                    acc3 += slice[k + 3] * stage2[k + 3];
                    k += 4;
                }
                y.push((acc0 + acc1) + (acc2 + acc3));
            }

            if count2 > 0 {
                mid.drain(..count2 * factor2);
            }
            produced = if c == 0 { count2 } else { produced.min(count2) };
        }

        let total = produced * self.channels;
        self.out.resize(total, 0.0);
        for c in 0..self.channels {
            let y = &self.channel_out[c];
            for (i, &sample) in y[..produced].iter().enumerate() {
                self.out[i * self.channels + c] = sample;
            }
        }
        &self.out[..total]
    }
}

/// Modified Bessel function of the first kind, order zero (`I_0(x)`).
fn bessel0(x: f64) -> f64 {
    let mut sum = 1.0;
    let mut term = 1.0;
    let mut k = 1.0;
    while term > 1e-12 * sum {
        let half = x / (2.0 * k);
        term *= half * half;
        sum += term;
        k += 1.0;
    }
    sum
}

/// Kaiser-windowed sinc low-pass FIR of `taps` taps with `cutoff` as a fraction of the input rate
/// and unity DC gain.
fn kaiser_low_pass(taps: usize, cutoff: f64, beta: f64) -> Vec<f64> {
    let m = (taps - 1) as f64 / 2.0;
    let denom = bessel0(beta);
    let mut h = Vec::with_capacity(taps);
    for n in 0..taps {
        let x = n as f64 - m;
        let sinc = if x == 0.0 {
            2.0 * cutoff
        } else {
            (2.0 * std::f64::consts::PI * cutoff * x).sin() / (std::f64::consts::PI * x)
        };
        let r = x / m;
        let arg = (1.0 - r * r).max(0.0).sqrt();
        h.push(sinc * bessel0(beta * arg) / denom);
    }
    let sum: f64 = h.iter().sum();
    for v in &mut h {
        *v /= sum;
    }
    h
}

// MARK: - DST Frame Decoder

const DST_MAX_ELEMENTS: usize = 12;
const DST_MAX_TAPS: usize = 128;

/// Prediction filter or probability table decoded from a DST frame header.
struct DstTable {
    elements: usize,
    lengths: [usize; DST_MAX_ELEMENTS],
    coefficients: [[i32; DST_MAX_TAPS]; DST_MAX_ELEMENTS],
}

impl DstTable {
    fn new() -> Self {
        Self {
            elements: 1,
            lengths: [0; DST_MAX_ELEMENTS],
            coefficients: [[0; DST_MAX_TAPS]; DST_MAX_ELEMENTS],
        }
    }
}

/// 12-bit binary arithmetic decoder used by DST.
struct DstArithmetic {
    a: u32,
    c: u32,
}

impl DstArithmetic {
    fn new(bits: &mut MsbBits<'_>) -> Self {
        Self { a: 4095, c: bits.read(12) }
    }

    /// Decodes one binary decision with probability `p / 256` of being `0` (`false`).
    #[inline(always)]
    fn decode(&mut self, bits: &mut MsbBits<'_>, p: i32) -> bool {
        let k = (self.a >> 8) | ((self.a >> 7) & 1);
        let q = k.wrapping_mul(p as u32);
        let rest = self.a.wrapping_sub(q);
        let bit = if self.c < rest {
            self.a = rest;
            true
        } else {
            self.a = q;
            self.c = self.c.wrapping_sub(rest);
            false
        };
        if self.a < 2048 {
            let n = if self.a == 0 {
                11
            } else {
                (self.a.leading_zeros() - 20) as usize
            };
            self.a <<= n;
            self.c = (self.c << n) | bits.read(n);
        }
        bit
    }
}

/// Direct Stream Transfer (DST) frame decoder producing MSB-first interleaved DSD bytes.
struct DstFrameDecoder {
    channels: usize,
    /// DSD bits per channel in one 1/75 s frame (`dsd_rate / 75`).
    bits_per_frame: usize,
    lookup: Vec<i16>,
    out: Vec<u8>,
}

impl DstFrameDecoder {
    fn new(dsd_rate: f64, channels: usize) -> Option<Self> {
        if channels == 0
            || channels > 6
            || !dsd_rate.is_finite()
            || dsd_rate <= 0.0
            || dsd_rate > 512.0 * 44_100.0
        {
            return None;
        }
        let bits_per_frame = (dsd_rate as usize) / 75;
        if bits_per_frame == 0 || !bits_per_frame.is_multiple_of(8) {
            return None;
        }
        let total = (bits_per_frame / 8) * channels;
        Some(Self {
            channels,
            bits_per_frame,
            lookup: Vec::new(),
            out: vec![0u8; total],
        })
    }

    fn decode(&mut self, frame: &[u8]) -> Option<&[u8]> {
        if frame.len() <= 1 {
            return None;
        }
        let total = (self.bits_per_frame / 8) * self.channels;
        let mut bits = MsbBits::new(frame);
        if !bits.bit() {
            // Plain uncompressed DSD payload; pad short frames with DSD silence (0x69).
            let _ = bits.bit();
            if bits.read(6) != 0 {
                return None;
            }
            let copy_len = (frame.len() - 1).min(total);
            self.out.resize(total, 0x69);
            self.out[..copy_len].copy_from_slice(&frame[1..1 + copy_len]);
            self.out[copy_len..total].fill(0x69);
            return Some(&self.out[..total]);
        }

        // Single segment per channel, same segmentation across channels, ending with the channel.
        if !bits.bit() || !bits.bit() || !bits.bit() {
            return None;
        }
        let same_map = bits.bit();
        let mut filters = DstTable::new();
        let mut probabilities = DstTable::new();
        let mut filter_of = [0usize; 6];
        let mut table_of = [0usize; 6];

        if !Self::read_map(&mut bits, &mut filters, &mut filter_of[..self.channels]) {
            return None;
        }
        if same_map {
            probabilities.elements = filters.elements;
            table_of[..self.channels].copy_from_slice(&filter_of[..self.channels]);
        } else if !Self::read_map(&mut bits, &mut probabilities, &mut table_of[..self.channels]) {
            return None;
        }

        let mut half_probability = [false; 6];
        for slot in &mut half_probability[..self.channels] {
            *slot = bits.bit();
        }

        const FILTER_PRED: &[&[i32]] = &[&[-8], &[-16, 8], &[-9, -5, 6]];
        const PROB_PRED: &[&[i32]] = &[&[-8], &[-16, 8], &[-24, 24, -8]];
        if !Self::read_table(&mut bits, &mut filters, FILTER_PRED, 7, 9, true, 0)
            || !Self::read_table(&mut bits, &mut probabilities, PROB_PRED, 6, 7, false, 1)
            || bits.bit()
        {
            return None;
        }

        // Precompute per-byte filter sums for each filter element (16 history bytes x 256 values).
        let lookup_len = filters.elements * 16 * 256;
        if self.lookup.len() < lookup_len {
            self.lookup.resize(lookup_len, 0);
        }
        for e in 0..filters.elements {
            let length = filters.lengths[e];
            for j in 0..16 {
                let taps = length.saturating_sub(j * 8).min(8);
                let base = (e * 16 + j) * 256;
                for v in 0..256usize {
                    let mut sum = 0i32;
                    for l in 0..taps {
                        let sign: i32 = if ((v >> l) & 1) == 1 { 1 } else { -1 };
                        sum = sum.saturating_add(sign.saturating_mul(filters.coefficients[e][j * 8 + l]));
                    }
                    if sum < i16::MIN as i32 || sum > i16::MAX as i32 {
                        return None;
                    }
                    self.lookup[base + v] = sum as i16;
                }
            }
        }

        let mut coder = DstArithmetic::new(&mut bits);
        self.out.resize(total, 0);
        self.out[..total].fill(0);

        // Last 128 bits per channel (newest bit in bit 0 of `low`), initialized to 0xAA...AA.
        let mut low = [0xAAAA_AAAA_AAAA_AAAAu64; 6];
        let mut high = [0xAAAA_AAAA_AAAA_AAAAu64; 6];

        // First arithmetic decision is a defined flag bit unused by decoders.
        let first = filters.coefficients[0][0];
        let p0 = (BIT_REVERSED[(first as usize) & 127] >> 1) as i32 + 1;
        let _ = coder.decode(&mut bits, p0);

        let lookup = &self.lookup[..lookup_len];
        let channels = self.channels;
        for i in 0..self.bits_per_frame {
            let byte_row = (i >> 3) * channels;
            let bit_shift = 7 - (i & 7);
            for c in 0..channels {
                let e = filter_of[c];
                let base = e * 16 * 256;
                let l = low[c];
                let h = high[c];
                let mut predict = 0i32;
                for j in 0..8 {
                    let b = ((l >> (8 * j)) & 0xFF) as usize;
                    predict += lookup[base + j * 256 + b] as i32;
                }
                for j in 0..8 {
                    let b = ((h >> (8 * j)) & 0xFF) as usize;
                    predict += lookup[base + (8 + j) * 256 + b] as i32;
                }
                let p16 = predict as i16;
                let probability = if !half_probability[c] || i >= filters.lengths[e] {
                    let t = table_of[c];
                    let idx = (p16.unsigned_abs() as usize) >> 3;
                    let clamped = idx.min(probabilities.lengths[t] - 1);
                    probabilities.coefficients[t][clamped]
                } else {
                    128
                };
                let residual = coder.decode(&mut bits, probability);
                let v = (((p16 >> 15) as i32) ^ i32::from(residual)) & 1;
                self.out[byte_row + c] |= (v as u8) << bit_shift;
                high[c] = (h << 1) | (l >> 63);
                low[c] = (l << 1) | (v as u64);
            }
        }

        Some(&self.out[..total])
    }

    fn read_map(bits: &mut MsbBits<'_>, t: &mut DstTable, map: &mut [usize]) -> bool {
        t.elements = 1;
        map.fill(0);
        if bits.bit() {
            return true;
        }
        for slot in map.iter_mut().skip(1) {
            let width = (usize::BITS - t.elements.leading_zeros()) as usize;
            let v = bits.read(width) as usize;
            if v == t.elements {
                t.elements += 1;
                if t.elements >= DST_MAX_ELEMENTS {
                    return false;
                }
            } else if v > t.elements {
                return false;
            }
            *slot = v;
        }
        true
    }

    /// Rice code with a zero-run unary prefix and a trailing sign bit for non-zero values.
    fn signed_rice(bits: &mut MsbBits<'_>, k: usize) -> Option<i64> {
        let mut zeros = 0i64;
        while !bits.bit() {
            zeros += 1;
            if zeros > 32 || bits.bits_left() < 0 {
                return None;
            }
        }
        let mut v = (zeros << k) | (bits.read(k) as i64);
        if v != 0 && bits.bit() {
            v = -v;
        }
        Some(v)
    }

    fn read_table(
        bits: &mut MsbBits<'_>,
        t: &mut DstTable,
        predictors: &[&[i32]],
        length_bits: usize,
        coeff_bits: usize,
        signed: bool,
        offset: i32,
    ) -> bool {
        let read_plain = |b: &mut MsbBits<'_>| -> i32 {
            let v = if signed {
                b.read_signed(coeff_bits)
            } else {
                b.read(coeff_bits) as i32
            };
            v + offset
        };

        for e in 0..t.elements {
            let length = bits.read(length_bits) as usize + 1;
            if length > DST_MAX_TAPS {
                return false;
            }
            t.lengths[e] = length;
            if !bits.bit() {
                for j in 0..length {
                    t.coefficients[e][j] = read_plain(bits);
                }
                continue;
            }
            let method = bits.read(2) as usize;
            if method >= predictors.len() {
                return false;
            }
            for j in 0..=method {
                t.coefficients[e][j] = read_plain(bits);
            }
            let k = bits.read(3) as usize;
            for j in (method + 1)..length {
                let mut x = 0i64;
                for (m, &coef) in predictors[method].iter().enumerate() {
                    let Some(term) = (coef as i64).checked_mul(t.coefficients[e][j - m - 1] as i64)
                    else {
                        return false;
                    };
                    let Some(next_x) = x.checked_add(term) else {
                        return false;
                    };
                    x = next_x;
                }
                let Some(mut c) = Self::signed_rice(bits, k) else {
                    return false;
                };
                if x >= 0 {
                    c = match x.checked_add(4).and_then(|s| c.checked_sub(s / 8)) {
                        Some(v) => v,
                        None => return false,
                    };
                } else {
                    c = match (-x).checked_add(3).and_then(|s| c.checked_add(s / 8)) {
                        Some(v) => v,
                        None => return false,
                    };
                }
                if !signed {
                    let lo = offset as i64;
                    let hi = lo + (1i64 << coeff_bits);
                    if c < lo || c >= hi {
                        return false;
                    }
                } else if c < i32::MIN as i64 || c > i32::MAX as i64 {
                    return false;
                }
                t.coefficients[e][j] = c as i32;
            }
        }
        bits.bits_left() >= 0
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::io::MemorySource;

    fn build_dsf(channels: u32, rate: u32, bits_per_sample: u32, samples: u64, block_size: u32, data_blocks: &[u8]) -> Vec<u8> {
        let mut buf = Vec::new();
        // "DSD " chunk (28 bytes)
        buf.extend_from_slice(b"DSD ");
        buf.extend_from_slice(&28u64.to_le_bytes());
        buf.extend_from_slice(&0u64.to_le_bytes()); // total file size placeholder
        buf.extend_from_slice(&0u64.to_le_bytes()); // metadata offset
        // "fmt " chunk (52 bytes)
        buf.extend_from_slice(b"fmt ");
        buf.extend_from_slice(&52u64.to_le_bytes());
        buf.extend_from_slice(&1u32.to_le_bytes()); // format version
        buf.extend_from_slice(&0u32.to_le_bytes()); // format id (DSD raw)
        buf.extend_from_slice(&2u32.to_le_bytes()); // channel type (stereo)
        buf.extend_from_slice(&channels.to_le_bytes());
        buf.extend_from_slice(&rate.to_le_bytes());
        buf.extend_from_slice(&bits_per_sample.to_le_bytes());
        buf.extend_from_slice(&samples.to_le_bytes());
        buf.extend_from_slice(&block_size.to_le_bytes());
        buf.extend_from_slice(&0u32.to_le_bytes()); // reserved
        // "data" chunk
        buf.extend_from_slice(b"data");
        buf.extend_from_slice(&(12 + data_blocks.len() as u64).to_le_bytes());
        buf.extend_from_slice(data_blocks);
        let total_len = buf.len() as u64;
        buf[12..20].copy_from_slice(&total_len.to_le_bytes());
        buf
    }

    fn dff_chunk(id: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(12 + body.len() + (body.len() & 1));
        out.extend_from_slice(id);
        out.extend_from_slice(&(body.len() as u64).to_be_bytes());
        out.extend_from_slice(body);
        if (body.len() & 1) == 1 {
            out.push(0);
        }
        out
    }

    fn build_dff(rate: u32, speaker_ids: &[&[u8; 4]], compression: &[u8; 4], sound_chunk: Vec<u8>, extra_chunks: &[Vec<u8>]) -> Vec<u8> {
        let mut prop_body = Vec::new();
        prop_body.extend_from_slice(b"SND ");
        prop_body.extend_from_slice(&dff_chunk(b"FS  ", &rate.to_be_bytes()));
        let mut chnl = Vec::new();
        chnl.extend_from_slice(&(speaker_ids.len() as u16).to_be_bytes());
        for s in speaker_ids {
            chnl.extend_from_slice(*s);
        }
        prop_body.extend_from_slice(&dff_chunk(b"CHNL", &chnl));
        prop_body.extend_from_slice(&dff_chunk(b"CMPR", compression));

        let mut form_body = Vec::new();
        form_body.extend_from_slice(b"DSD ");
        form_body.extend_from_slice(&dff_chunk(b"PROP", &prop_body));
        form_body.extend_from_slice(&sound_chunk);
        for chunk in extra_chunks {
            form_body.extend_from_slice(chunk);
        }
        dff_chunk(b"FRM8", &form_body)
    }

    #[test]
    fn dsf_reader_opens_regroups_and_seeks() {
        let block_size = 64u32;
        let channels = 2u32;
        // 2 blocks of 64 bytes/ch, but only 100 bytes/ch of real audio (800 samples).
        let mut data = Vec::new();
        // Block 0: ch0 = 0x11, ch1 = 0x22
        data.extend_from_slice(&[0x11u8; 64]);
        data.extend_from_slice(&[0x22u8; 64]);
        // Block 1: ch0 = 0x33 (first 36 used), ch1 = 0x44 (first 36 used)
        data.extend_from_slice(&[0x33u8; 64]);
        data.extend_from_slice(&[0x44u8; 64]);

        let bytes = build_dsf(channels, 2_822_400, 1, 800, block_size, &data);
        let src: Source = Arc::new(MemorySource(bytes.into()));
        let mut reader = open_reader(src, "dsf").expect("DSF should open");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks()[0].codec_id, "A_DSD/LSBF");
        assert_eq!(reader.tracks()[0].channels, 2);

        let p0 = reader.next_packet().unwrap();
        assert_eq!(p0.data.len(), 64 * 2);
        assert!(p0.data[..64].iter().all(|&b| b == 0x11));
        assert!(p0.data[64..].iter().all(|&b| b == 0x22));

        let p1 = reader.next_packet().unwrap();
        assert_eq!(p1.data.len(), 36 * 2);
        assert!(p1.data[..36].iter().all(|&b| b == 0x33));
        assert!(p1.data[36..].iter().all(|&b| b == 0x44));
        assert!(reader.next_packet().is_none());

        // Seek back to block 1 (add 1 us past truncated integer-ns boundary) and back to 0.
        reader.seek(p1.pts_ns + 1_000, None);
        let p1_again = reader.next_packet().unwrap();
        assert_eq!(p1_again.data, p1.data);
        reader.seek(0, None);
        assert_eq!(reader.next_packet().unwrap().data, p0.data);
    }

    #[test]
    fn dff_reader_uncompressed_and_dst_seeking() {
        // 1) Uncompressed DSDIFF
        let raw_dsd = vec![0x69u8; DFF_RAW_BYTES_PER_CHANNEL * 2 * 2];
        let dff_raw = build_dff(
            2_822_400,
            &[b"SLFT", b"SRGT"],
            b"DSD ",
            dff_chunk(b"DSD ", &raw_dsd),
            &[],
        );
        let mut r = open_reader(Arc::new(MemorySource(dff_raw.into())), "dff").expect("raw DFF should open");
        assert_eq!(r.container(), Container::AudioFile);
        assert_eq!(r.tracks()[0].codec_id, "A_DSD/MSBF/INTERLEAVED");
        let p0 = r.next_packet().unwrap();
        let p1 = r.next_packet().unwrap();
        assert!(r.next_packet().is_none());
        assert_eq!(p0.data.len(), DFF_RAW_BYTES_PER_CHANNEL * 2);
        assert_eq!(p1.data.len(), DFF_RAW_BYTES_PER_CHANNEL * 2);
        r.seek(p1.pts_ns + 1_000, None);
        assert_eq!(r.next_packet().unwrap().pts_ns, p1.pts_ns);
        r.seek(0, None);
        assert_eq!(r.next_packet().unwrap().pts_ns, 0);

        // 2) DST DSDIFF with DSTI index and without DSTI index (proportional seek)
        let mut frte = Vec::new();
        frte.extend_from_slice(&3u32.to_be_bytes()); // 3 frames
        frte.extend_from_slice(&75u16.to_be_bytes());
        let frte_chunk = dff_chunk(b"FRTE", &frte);
        let f0 = dff_chunk(b"DSTF", &[0x00, 0x69, 0x69, 0x69]);
        let f1 = dff_chunk(b"DSTF", &[0x00, 0xAA, 0xAA, 0xAA]);
        let f2 = dff_chunk(b"DSTF", &[0x00, 0x55, 0x55, 0x55]);
        let mut dst_body = Vec::new();
        dst_body.extend_from_slice(&frte_chunk);
        let rel_f0 = dst_body.len() as u64;
        dst_body.extend_from_slice(&f0);
        let rel_f1 = dst_body.len() as u64;
        dst_body.extend_from_slice(&f1);
        let rel_f2 = dst_body.len() as u64;
        dst_body.extend_from_slice(&f2);

        // Build once without DSTI to test proportional seek + resync.
        let dff_no_idx = build_dff(
            2_822_400,
            &[b"SLFT", b"SRGT"],
            b"DST ",
            dff_chunk(b"DST ", &dst_body),
            &[],
        );
        let dst_body_abs = dff_no_idx.windows(4).position(|w| w == b"FRTE").unwrap() as u64;

        let mut r_no_idx = open_reader(Arc::new(MemorySource(dff_no_idx.into())), "dff").expect("DST DFF should open");
        assert_eq!(r_no_idx.tracks()[0].codec_id, "A_DST");
        assert_eq!(r_no_idx.next_packet().unwrap().data, vec![0x00, 0x69, 0x69, 0x69]);
        r_no_idx.seek(0, None);
        assert_eq!(r_no_idx.next_packet().unwrap().data, vec![0x00, 0x69, 0x69, 0x69]);

        // Build with DSTI index for exact frame seeking.
        let mut dsti = Vec::new();
        for (rel, chunk) in [(rel_f0, &f0), (rel_f1, &f1), (rel_f2, &f2)] {
            dsti.extend_from_slice(&(dst_body_abs + rel).to_be_bytes());
            dsti.extend_from_slice(&(chunk.len() as u32).to_be_bytes());
        }
        let dff_idx = build_dff(
            2_822_400,
            &[b"SLFT", b"SRGT"],
            b"DST ",
            dff_chunk(b"DST ", &dst_body),
            &[dff_chunk(b"DSTI", &dsti)],
        );
        let mut r_idx = open_reader(Arc::new(MemorySource(dff_idx.into())), "dff").expect("indexed DST DFF should open");
        // Frame 2 starts at 2/75 s = 26_666_666 ns.
        r_idx.seek(27_000_000, None);
        let p2 = r_idx.next_packet().unwrap();
        assert_eq!(p2.data, vec![0x00, 0x55, 0x55, 0x55]);
    }

    #[test]
    fn kaiser_decimation_filter_sanity() {
        // 1) Filter kernel symmetry, unity DC gain, and deep Nyquist stopband attenuation.
        let h = kaiser_low_pass(256, 37_000.0 / 352_800.0, 13.0);
        let dc: f64 = h.iter().sum();
        assert!((dc - 1.0).abs() < 1e-12);
        for i in 0..128 {
            assert!((h[i] - h[255 - i]).abs() < 1e-15);
        }
        let nyquist: f64 = h.iter().enumerate().map(|(i, &v)| if i % 2 == 0 { v } else { -v }).sum();
        assert!(nyquist.abs() < 1e-5, "Nyquist attenuation too weak: {nyquist}");

        // 2) Full-scale +1, -1, and DSD silence (0x69) through the two-stage decimator.
        let mut dec = DsdDecimator::new(2_822_400.0, 2).expect("DSD64 stereo decimator");
        assert_eq!(dec.output_rate, 88_200.0);

        let silence = vec![vec![0x69u8; 4096]; 2];
        let out_sil = dec.process(&silence);
        assert!(!out_sil.is_empty());
        assert!(out_sil.iter().all(|s| s.is_finite() && s.abs() < 1e-3));

        // Feed enough +1 (0xFF) bytes for both FIR stages to settle completely.
        let ones = vec![vec![0xFFu8; 4096]; 2];
        let _ = dec.process(&ones);
        let out_pos = dec.process(&ones);
        let tail_pos = &out_pos[out_pos.len() - 16..];
        assert!(tail_pos.iter().all(|&s| (s - 1.0).abs() < 1e-4), "expected +1.0, got {tail_pos:?}");

        // Reset restores silence state, then feed -1 (0x00).
        dec.reset();
        let zeros = vec![vec![0x00u8; 4096]; 2];
        let _ = dec.process(&zeros);
        let out_neg = dec.process(&zeros);
        let tail_neg = &out_neg[out_neg.len() - 16..];
        assert!(tail_neg.iter().all(|&s| (s + 1.0).abs() < 1e-4), "expected -1.0, got {tail_neg:?}");
    }

    #[test]
    fn dsd_and_dst_open_layouts_and_damaged_packet_safety() {
        // DSD256 opens at 176.4 kHz and parses 5.1 DSF speaker layout.
        let dsd256 = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_DSD/LSBF".to_string(),
            codec_private: Some(vec![7]),
            sample_rate: 11_289_600.0,
            channels: 6,
            bit_depth: Some(1),
            ..Track::default()
        };
        let dec256 = open(&dsd256).expect("DSD256 5.1 should open");
        assert_eq!(dec256.sample_rate(), 176_400.0);
        assert_eq!(dec256.pre_roll_ns(), 2_000_000);
        assert_eq!(dec256.speakers(), &[LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND]);

        // Compare LSBF vs MSBF bit-reversed equivalence.
        let t_lsbf = Track {
            codec_id: "A_DSD/LSBF".to_string(),
            sample_rate: 2_822_400.0,
            channels: 1,
            ..Track::default()
        };
        let t_msbf = Track {
            codec_id: "A_DSD/MSBF".to_string(),
            sample_rate: 2_822_400.0,
            channels: 1,
            ..Track::default()
        };
        let mut d_lsbf = open(&t_lsbf).unwrap();
        let mut d_msbf = open(&t_msbf).unwrap();
        let pkt_msbf = vec![0xB4u8; 1024];
        let pkt_lsbf: Vec<u8> = pkt_msbf.iter().map(|&b| BIT_REVERSED[b as usize]).collect();
        assert_eq!(d_lsbf.decode(&pkt_lsbf).unwrap(), d_msbf.decode(&pkt_msbf).unwrap());

        // DST decoder: plain DSD frame + short/damaged packet safety.
        let t_dst = Track {
            codec_id: "A_DST".to_string(),
            codec_private: Some(b"SLFTSRGT".to_vec()),
            sample_rate: 2_822_400.0,
            channels: 2,
            ..Track::default()
        };
        let mut d_dst = open(&t_dst).expect("DST stereo should open");
        assert_eq!(d_dst.sample_rate(), 88_200.0);
        assert_eq!(d_dst.speakers(), &[LEFT, RIGHT]);

        // Plain DSD frame (first byte 0x00, short body padded with 0x69).
        let plain_dst = vec![0x00u8, 0x69, 0x69, 0x69, 0x69];
        let pcm = d_dst.decode(&plain_dst).expect("plain DST frame should decode");
        assert!(!pcm.is_empty());
        assert!(pcm.iter().all(|s| s.is_finite() && s.abs() < 1e-3));

        // Short and damaged packets across DST must never panic.
        assert!(d_dst.decode(&[]).is_none());
        assert!(d_dst.decode(&[0x00]).is_none());
        assert!(d_dst.decode(&[0x7F, 0x00, 0x00]).is_none()); // invalid plain header bits
        assert!(d_dst.decode(&[0xFF; 64]).is_none());
        let mut fuzz = [0u8; 48];
        for (i, b) in fuzz.iter_mut().enumerate() {
            *b = (i as u8).wrapping_mul(53).wrapping_add(0x81);
        }
        if let Some(out) = d_dst.decode(&fuzz) {
            assert!(out.iter().all(|s| s.is_finite()));
        }

        // Unsupported codec ID or invalid rate rejected.
        let bad_rate = Track {
            codec_id: "A_DSD/MSBF".to_string(),
            sample_rate: 44_100.0,
            channels: 2,
            ..Track::default()
        };
        assert!(open(&bad_rate).is_none());
    }

    #[test]
    fn dst_coded_frame_arithmetic_and_decimation() {
        // Pack a minimal coded DST stereo frame header (MSB-first):
        // [1] coded, [1,1,1] single shared segment, [1] same_map, [1] single filter element,
        // [0,0] half_probability = false,
        // filter table: length_bits(7)=0 (len=1), plain(0), coeff(9)=0,
        // prob table: length_bits(6)=0 (len=1), plain(0), coeff(7)=127 (p=128),
        // reserved(0), followed by all-zero arithmetic stream (always chooses residual=1 -> 0xFF).
        let mut frame = Vec::new();
        let mut cur = 0u8;
        let mut used = 0u8;
        let mut push_bits = |val: u32, n: usize| {
            for shift in (0..n).rev() {
                cur = (cur << 1) | (((val >> shift) & 1) as u8);
                used += 1;
                if used == 8 {
                    frame.push(cur);
                    cur = 0;
                    used = 0;
                }
            }
        };
        push_bits(0b111111, 6); // coded + 1 segment + same_map + shared map
        push_bits(0b00, 2); // half_probability[0..2] = false
        push_bits(0, 7); // filter length - 1 = 0 (1 tap)
        push_bits(0, 1); // filter plain
        push_bits(0, 9); // filter coeff[0] = 0
        push_bits(0, 6); // prob length - 1 = 0 (1 entry)
        push_bits(0, 1); // prob plain
        push_bits(127, 7); // prob coeff[0] = 127 + 1 = 128
        push_bits(0, 1); // reserved bit = 0
        if used > 0 {
            frame.push(cur << (8 - used));
        }
        frame.resize(frame.len() + 64, 0);

        let mut dst = DstFrameDecoder::new(2_822_400.0, 2).unwrap();
        let decoded = dst.decode(&frame).expect("coded DST frame should decode");
        assert_eq!(decoded.len(), (2_822_400 / 75 / 8) * 2);
        assert!(decoded.iter().all(|&b| b == 0xFF));

        let track = Track {
            codec_id: "A_DST".to_string(),
            sample_rate: 2_822_400.0,
            channels: 2,
            ..Track::default()
        };
        let mut dec = open(&track).unwrap();
        let pcm = dec.decode(&frame).expect("coded DST should decimate to PCM");
        let tail = &pcm[pcm.len() - 16..];
        assert!(tail.iter().all(|&s| (s - 1.0).abs() < 1e-4), "expected +1.0, got {tail:?}");
    }
}
