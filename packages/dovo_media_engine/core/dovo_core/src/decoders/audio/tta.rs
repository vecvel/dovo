//! TTA (True Audio) lossless audio file reader (`.tta`) and decoder (`A_TTA1`).
//!
//! File layout: `"TTA1"`, format (1 plain, 2 password-protected), channels, bits per sample,
//! sample rate, total samples per channel, and header CRC32 (22 bytes total), followed by the
//! 32-bit-per-frame seek table + CRC32, then independently decodable frames (each holding
//! `sample_rate * 256 / 245` samples per channel, with the last frame carrying the remainder,
//! followed by a 4-byte frame CRC32).
//!
//! Per-sample decoding: two-level adaptive Rice code, zigzag sign fold, 8-tap sign-sign adaptive
//! filter, fixed first-order predictor, and backward inter-channel decorrelation. Every frame
//! resets all lane state, so seeking requires no pre-roll.

use crate::decoders::audio::bits::LsbBits;
use crate::decoders::audio::speakers;
use crate::decoders::audio::AudioDecoder;
use crate::io::{self, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

/// Parsed TTA1 stream header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct TtaHeader {
    format: u16,
    channels: usize,
    bits: usize,
    sample_rate: u32,
    /// Total samples per channel in the stream (0 when unknown).
    samples: u32,
}

impl TtaHeader {
    fn parse(b: &[u8]) -> Option<Self> {
        if b.len() < 18 || &b[0..4] != b"TTA1" {
            return None;
        }
        let format = io::u16_le(b, 4);
        let channels = io::u16_le(b, 6) as usize;
        let bits = io::u16_le(b, 8) as usize;
        let sample_rate = io::u32_le(b, 10);
        let samples = io::u32_le(b, 14);
        if (format != 1 && format != 2)
            || channels == 0
            || channels > 16
            || !(8..=32).contains(&bits)
            || sample_rate == 0
            || sample_rate > 1_000_000
        {
            return None;
        }
        Some(Self { format, channels, bits, sample_rate, samples })
    }

    fn from_params(channels: usize, bits: usize, sample_rate: u32, samples: u32) -> Option<Self> {
        if channels == 0
            || channels > 16
            || !(8..=32).contains(&bits)
            || sample_rate == 0
            || sample_rate > 1_000_000
        {
            return None;
        }
        Some(Self { format: 1, channels, bits, sample_rate, samples })
    }

    /// Samples per channel in one full TTA frame.
    fn frame_length(&self) -> usize {
        ((self.sample_rate as u64) * 256 / 245) as usize
    }
}

/// Skips one or more leading ID3v2 tags before the stream header.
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

#[derive(Clone, Copy, Debug)]
struct SeekEntry {
    offset: i64,
    size: usize,
    sample: i64,
}

/// Standalone `.tta` container reader backed by the file's frame-size seek table.
pub struct TtaFileReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    entries: Vec<SeekEntry>,
    total_samples: i64,
    rate: f64,
    next: usize,
}

impl TtaFileReader {
    fn open(source: Source) -> Option<Self> {
        let start = skip_id3v2(&source);
        let raw = source.read(start, 22)?;
        let header = TtaHeader::parse(&raw)?;
        if header.samples == 0 {
            return None;
        }
        let frame_length = header.frame_length();
        if frame_length == 0 {
            return None;
        }
        let frames_u64 = (header.samples as u64).div_ceil(frame_length as u64);
        if frames_u64 == 0 || frames_u64 >= (1 << 24) {
            return None;
        }
        let frames = frames_u64 as usize;
        let table_start = start + 22;
        let table_bytes = frames.checked_mul(4)?;
        let table = source.read(table_start, table_bytes)?;

        let mut entries = Vec::with_capacity(frames);
        let mut offset = table_start + table_bytes as i64 + 4; // +4 for seek-table CRC32
        let file_size = source.size();
        for k in 0..frames {
            let size = io::u32_le(&table, k * 4) as usize;
            if size == 0 || offset + size as i64 > file_size {
                break;
            }
            entries.push(SeekEntry {
                offset,
                size,
                sample: (k as i64) * (frame_length as i64),
            });
            offset += size as i64;
        }
        if entries.is_empty() {
            return None;
        }

        let rate = header.sample_rate as f64;
        let total_samples = (header.samples as i64).min((entries.len() as i64) * (frame_length as i64));
        let duration_ns = io::ns(total_samples as f64 / rate * 1e9);

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_TTA1".to_string(),
            codec_private: Some(raw),
            sample_rate: rate,
            channels: header.channels as i64,
            bit_depth: Some(header.bits as i64),
            ..Track::default()
        };

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            entries,
            total_samples,
            rate,
            next: 0,
        })
    }

    #[inline]
    fn sample_to_ns(&self, sample: i64) -> i64 {
        io::ns((sample as f64 / self.rate * 1e9).round())
    }
}

impl Reader for TtaFileReader {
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
        if self.entries.is_empty() || self.rate <= 0.0 {
            return;
        }
        let target = io::ns((ns.max(0) as f64) / 1e9 * self.rate);
        let idx = self.entries.partition_point(|e| e.sample <= target).saturating_sub(1);
        self.next = idx;
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.next < self.entries.len() {
            let index = self.next;
            let entry = self.entries[index];
            self.next += 1;
            if entry.size == 0 {
                continue;
            }
            let Some(data) = self.source.read(entry.offset, entry.size) else {
                continue;
            };
            let end_sample = if index + 1 < self.entries.len() {
                self.entries[index + 1].sample
            } else {
                self.total_samples
            };
            let pts_ns = self.sample_to_ns(entry.sample);
            let end_ns = self.sample_to_ns(end_sample);
            return Some(Packet {
                track: self.tracks[0].number,
                pts_ns,
                duration_ns: Some((end_ns - pts_ns).max(0)),
                keyframe: true,
                data,
                ..Packet::default()
            });
        }
        None
    }
}

/// Opens a `.tta` reader if `source` starts with a valid `TTA1` header (after optional ID3v2).
pub fn open_reader(source: Source, _ext: &str) -> Option<Box<dyn Reader>> {
    TtaFileReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>)
}

/// One channel's adaptive state, reset at the start of every frame.
#[derive(Clone, Copy)]
struct Lane {
    previous: i32,
    weights: [i32; 8],
    steps: [i32; 8],
    history: [i32; 8],
    last_input: i32,
    k0: usize,
    k1: usize,
    sum0: u32,
    sum1: u32,
}

impl Lane {
    fn reset_state() -> Self {
        Self {
            previous: 0,
            weights: [0; 8],
            steps: [0; 8],
            history: [0; 8],
            last_input: 0,
            k0: 10,
            k1: 10,
            sum0: power(14),
            sum1: power(14),
        }
    }
}

/// Saturating `2^n` table matching TTA1 Rice adaptation (`n >= 32` clamps to `2^31`, `n >= 40` to `u32::MAX`).
pub static TTA_SHIFT_POWERS: [u32; 40] = {
    let mut t = [0u32; 40];
    let mut i = 0;
    while i < 32 {
        t[i] = 1u32 << i;
        i += 1;
    }
    while i < 40 {
        t[i] = 0x8000_0000;
        i += 1;
    }
    t
};

#[inline]
fn power(n: usize) -> u32 {
    if n < TTA_SHIFT_POWERS.len() {
        TTA_SHIFT_POWERS[n]
    } else {
        u32::MAX
    }
}

/// TTA1 software audio decoder producing interleaved `f32` PCM.
pub struct TtaDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    bytes_per_sample: usize,
    frame_length: usize,
    /// Samples per channel in the stream's last frame (0 when whole or unknown).
    last_length: usize,
    bits: u32,
    scale: f32,
    lanes: Vec<Lane>,
    samples: Vec<i32>,
    pcm: Vec<f32>,
}

impl TtaDecoder {
    fn from_header(header: TtaHeader) -> Option<Self> {
        if header.format != 1 || header.channels == 0 || header.channels > 8 {
            return None;
        }
        if !(8..=24).contains(&header.bits) && header.bits != 32 {
            return None;
        }
        let frame_length = header.frame_length();
        if frame_length == 0 {
            return None;
        }
        let sp = speakers::wave_default(header.channels)?;
        let bytes_per_sample = header.bits.div_ceil(8);
        let last_length = if header.samples > 0 {
            (header.samples as usize) % frame_length
        } else {
            0
        };
        let scale = 1.0f32 / (1u64 << (header.bits - 1)) as f32;
        let max_samples = frame_length.checked_mul(header.channels)?;
        Some(Self {
            sample_rate: header.sample_rate as f64,
            channels: header.channels,
            speakers: sp,
            bytes_per_sample,
            frame_length,
            last_length,
            bits: header.bits as u32,
            scale,
            lanes: vec![Lane::reset_state(); header.channels],
            samples: vec![0i32; max_samples],
            pcm: vec![0.0f32; max_samples],
        })
    }

    /// Decodes one TTA frame into right-justified interleaved `i32` samples.
    fn decode_samples(&mut self, packet: &[u8]) -> Option<usize> {
        if packet.len() <= 4 {
            return None;
        }
        const FILTER_SHIFTS: [u32; 4] = [10, 9, 10, 12];
        let shift = FILTER_SHIFTS[self.bytes_per_sample - 1];
        let round = power((shift - 1) as usize) as i32;
        let predictor_shift: i64 = if self.bytes_per_sample == 1 { 4 } else { 5 };
        let n = self.channels;

        for lane in &mut self.lanes {
            *lane = Lane::reset_state();
        }

        // The frame's CRC32 occupies the last 4 bytes; coded bits stop before it.
        let payload = &packet[..packet.len() - 4];
        let code_bits = payload.len() * 8;
        let mut bits = LsbBits::new(payload);
        let mut rows = 0usize;

        'row_loop: while rows < self.frame_length {
            let row = rows * n;
            for c in 0..n {
                // Unary prefix: count of 1 bits terminated by a 0 bit.
                let mut unary = 0usize;
                while bits.read(1) == 1 {
                    unary += 1;
                    if bits.position >= code_bits {
                        break 'row_loop;
                    }
                }
                if bits.position > code_bits {
                    break 'row_loop;
                }
                let second = unary > 0;
                if second {
                    unary -= 1;
                }
                let k = if second { self.lanes[c].k1 } else { self.lanes[c].k0 };
                if k > 31 || bits.position + k > code_bits || unary > (i32::MAX as usize) >> k {
                    return None;
                }
                let mut value = ((unary as u32) << k) | if k > 0 { bits.read(k) } else { 0 };
                let lane = &mut self.lanes[c];
                if second {
                    lane.sum1 = lane.sum1.wrapping_add(value).wrapping_sub(lane.sum1 >> 4);
                    if lane.k1 > 0 && lane.sum1 < power(lane.k1 + 4) {
                        lane.k1 -= 1;
                    } else if lane.sum1 > power(lane.k1 + 5) {
                        lane.k1 += 1;
                    }
                    value = value.wrapping_add(power(lane.k0));
                }
                lane.sum0 = lane.sum0.wrapping_add(value).wrapping_sub(lane.sum0 >> 4);
                if lane.k0 > 0 && lane.sum0 < power(lane.k0 + 4) {
                    lane.k0 -= 1;
                } else if lane.sum0 > power(lane.k0 + 5) {
                    lane.k0 += 1;
                }
                // Zigzag fold: odd codes are positive, even codes are negative.
                let v = value as i32;
                let mut x = ((v >> 1) ^ (v & 1).wrapping_sub(1)).wrapping_add(1);
                x = Self::filter(lane, x, shift, round);
                // First-order fixed prediction (32-bit samples add the previous sample whole).
                let p = lane.previous;
                if self.bytes_per_sample == 4 {
                    x = x.wrapping_add(p);
                } else {
                    let pred = ((p as i64 * ((1i64 << predictor_shift) - 1)) >> predictor_shift) as i32;
                    x = x.wrapping_add(pred);
                }
                lane.previous = x;
                self.samples[row + c] = x;
            }
            if n > 1 {
                // Undo inter-channel differences: the last channel carries the mean.
                let half = self.samples[row + n - 2] / 2;
                self.samples[row + n - 1] = self.samples[row + n - 1].wrapping_add(half);
                for i in (0..n - 1).rev() {
                    self.samples[row + i] = self.samples[row + i + 1].wrapping_sub(self.samples[row + i]);
                }
            }
            rows += 1;
            if self.last_length > 0
                && rows == self.last_length
                && code_bits.saturating_sub(bits.position) / 8 == 0
            {
                break;
            }
        }

        if rows == 0 {
            return None;
        }
        // A damaged frame can drive the filters past the stream's range; keep samples in it.
        if self.bits < 32 {
            let (low, high) = (-(1i32 << (self.bits - 1)), (1i32 << (self.bits - 1)) - 1);
            for sample in &mut self.samples[..rows * self.channels] {
                *sample = (*sample).clamp(low, high);
            }
        }
        Some(rows)
    }

    /// 8-tap sign-sign adaptive filter over a lane's recent outputs.
    #[inline]
    fn filter(lane: &mut Lane, input: i32, shift: u32, round: i32) -> i32 {
        let mut sum = round;
        let w = &mut lane.weights;
        let d = &mut lane.steps;
        let h = &mut lane.history;
        if lane.last_input < 0 {
            for i in 0..8 {
                w[i] = w[i].wrapping_sub(d[i]);
            }
        } else if lane.last_input > 0 {
            for i in 0..8 {
                w[i] = w[i].wrapping_add(d[i]);
            }
        }
        for i in 0..8 {
            sum = sum.wrapping_add(h[i].wrapping_mul(w[i]));
        }
        for i in 0..4 {
            d[i] = d[i + 1];
            h[i] = h[i + 1];
        }
        d[4] = (h[4] >> 30) | 1;
        d[5] = ((h[5] >> 30) | 2) & !1;
        d[6] = ((h[6] >> 30) | 2) & !1;
        d[7] = ((h[7] >> 30) | 4) & !3;
        lane.last_input = input;
        let out = input.wrapping_add(sum >> shift);
        h[4] = 0i32.wrapping_sub(h[5]);
        h[5] = 0i32.wrapping_sub(h[6]);
        h[6] = out.wrapping_sub(h[7]);
        h[7] = out;
        h[5] = h[5].wrapping_add(h[6]);
        h[4] = h[4].wrapping_add(h[5]);
        out
    }
}

impl AudioDecoder for TtaDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let rows = self.decode_samples(packet)?;
        let count = rows * self.channels;
        let scale = self.scale;
        for (dst, &src) in self.pcm[..count].iter_mut().zip(&self.samples[..count]) {
            *dst = src as f32 * scale;
        }
        Some(&self.pcm[..count])
    }

    fn integer_bits(&self) -> Option<u32> {
        Some(self.bits)
    }

    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        let rows = self.decode_samples(packet)?;
        Some(&self.samples[..rows * self.channels])
    }

    fn reset(&mut self) {}
}

/// Opens a TTA1 decoder for `track` (`"A_TTA1"`).
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.unsupported_encoding || track.codec_id != "A_TTA1" {
        return None;
    }
    let header = if let Some(parsed) = track.codec_private.as_deref().and_then(TtaHeader::parse) {
        parsed
    } else {
        if !track.sample_rate.is_finite()
            || track.sample_rate <= 0.0
            || track.sample_rate > 1_000_000.0
        {
            return None;
        }
        let channels = usize::try_from(track.channels).ok()?;
        let bits = usize::try_from(track.bit_depth?).ok()?;
        TtaHeader::from_params(channels, bits, track.sample_rate as u32, 0)?
    };
    TtaDecoder::from_header(header).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::io::MemorySource;

    fn make_tta_header(format: u16, channels: u16, bits: u16, sample_rate: u32, samples: u32) -> Vec<u8> {
        let mut h = Vec::with_capacity(22);
        h.extend_from_slice(b"TTA1");
        h.extend_from_slice(&format.to_le_bytes());
        h.extend_from_slice(&channels.to_le_bytes());
        h.extend_from_slice(&bits.to_le_bytes());
        h.extend_from_slice(&sample_rate.to_le_bytes());
        h.extend_from_slice(&samples.to_le_bytes());
        h.extend_from_slice(&0u32.to_le_bytes()); // CRC placeholder
        h
    }

    /// Minimal LSB bit writer for encoding synthetic TTA test frames.
    struct LsbWriter {
        bytes: Vec<u8>,
        cur: u8,
        bits: u32,
    }

    impl LsbWriter {
        fn new() -> Self {
            Self { bytes: Vec::new(), cur: 0, bits: 0 }
        }

        fn write(&mut self, mut value: u32, mut count: usize) {
            while count > 0 {
                let take = count.min(8 - self.bits as usize);
                let mask = ((1u32 << take) - 1) as u8;
                self.cur |= ((value as u8) & mask) << self.bits;
                self.bits += take as u32;
                value >>= take;
                count -= take;
                if self.bits == 8 {
                    self.bytes.push(self.cur);
                    self.cur = 0;
                    self.bits = 0;
                }
            }
        }

        fn finish_with_crc(mut self) -> Vec<u8> {
            if self.bits > 0 {
                self.bytes.push(self.cur);
            }
            self.bytes.extend_from_slice(&0u32.to_le_bytes());
            self.bytes
        }
    }

    /// Encodes `pcm` (interleaved `i32`, `channels` wide) into one TTA1 frame.
    fn encode_tta_frame(pcm: &[i32], channels: usize, bits: usize) -> Vec<u8> {
        const FILTER_SHIFTS: [u32; 4] = [10, 9, 10, 12];
        let bytes_per_sample = bits.div_ceil(8);
        let shift = FILTER_SHIFTS[bytes_per_sample - 1];
        let round = power((shift - 1) as usize) as i32;
        let predictor_shift: i64 = if bytes_per_sample == 1 { 4 } else { 5 };
        let rows = pcm.len() / channels;
        let mut lanes = vec![Lane::reset_state(); channels];
        let mut writer = LsbWriter::new();

        for r in 0..rows {
            let mut row = pcm[r * channels..(r + 1) * channels].to_vec();
            if channels > 1 {
                for i in 0..channels - 1 {
                    row[i] = row[i + 1].wrapping_sub(row[i]);
                }
                row[channels - 1] = row[channels - 1].wrapping_sub(row[channels - 2] / 2);
            }
            for c in 0..channels {
                let lane = &mut lanes[c];
                let sample = row[c];
                let p = lane.previous;
                let pred = if bytes_per_sample == 4 {
                    p
                } else {
                    ((p as i64 * ((1i64 << predictor_shift) - 1)) >> predictor_shift) as i32
                };
                let filtered = sample.wrapping_sub(pred);
                lane.previous = sample;

                // Inverse of 8-tap adaptive filter.
                let mut sum = round;
                let w = &mut lane.weights;
                let d = &mut lane.steps;
                let h = &mut lane.history;
                if lane.last_input < 0 {
                    for i in 0..8 {
                        w[i] = w[i].wrapping_sub(d[i]);
                    }
                } else if lane.last_input > 0 {
                    for i in 0..8 {
                        w[i] = w[i].wrapping_add(d[i]);
                    }
                }
                for i in 0..8 {
                    sum = sum.wrapping_add(h[i].wrapping_mul(w[i]));
                }
                for i in 0..4 {
                    d[i] = d[i + 1];
                    h[i] = h[i + 1];
                }
                d[4] = (h[4] >> 30) | 1;
                d[5] = ((h[5] >> 30) | 2) & !1;
                d[6] = ((h[6] >> 30) | 2) & !1;
                d[7] = ((h[7] >> 30) | 4) & !3;
                let residual = filtered.wrapping_sub(sum >> shift);
                lane.last_input = residual;
                h[4] = 0i32.wrapping_sub(h[5]);
                h[5] = 0i32.wrapping_sub(h[6]);
                h[6] = filtered.wrapping_sub(h[7]);
                h[7] = filtered;
                h[5] = h[5].wrapping_add(h[6]);
                h[4] = h[4].wrapping_add(h[5]);

                // Inverse zigzag fold.
                let code: u32 = if residual > 0 {
                    ((residual as u32) << 1) - 1
                } else {
                    ((-residual) as u32) << 1
                };

                // Adaptive Rice encoding.
                let k0 = lane.k0;
                let limit0 = power(k0);
                let (unary, k, val_for_rice) = if code < limit0 {
                    (0usize, k0, code)
                } else {
                    let v1 = code - limit0;
                    let k1 = lane.k1;
                    let u = 1 + (v1 >> k1) as usize;
                    lane.sum1 = lane.sum1.wrapping_add(v1).wrapping_sub(lane.sum1 >> 4);
                    if lane.k1 > 0 && lane.sum1 < power(lane.k1 + 4) {
                        lane.k1 -= 1;
                    } else if lane.sum1 > power(lane.k1 + 5) {
                        lane.k1 += 1;
                    }
                    (u, k1, v1)
                };
                lane.sum0 = lane.sum0.wrapping_add(code).wrapping_sub(lane.sum0 >> 4);
                if lane.k0 > 0 && lane.sum0 < power(lane.k0 + 4) {
                    lane.k0 -= 1;
                } else if lane.sum0 > power(lane.k0 + 5) {
                    lane.k0 += 1;
                }
                for _ in 0..unary {
                    writer.write(1, 1);
                }
                writer.write(0, 1);
                if k > 0 {
                    let mask = if k >= 32 { u32::MAX } else { (1u32 << k) - 1 };
                    writer.write(val_for_rice & mask, k);
                }
            }
        }
        writer.finish_with_crc()
    }

    #[test]
    fn open_accepts_valid_and_rejects_invalid_tracks() {
        let mut track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_TTA1".to_string(),
            codec_private: Some(make_tta_header(1, 2, 16, 44_100, 44_100)),
            sample_rate: 44_100.0,
            channels: 2,
            bit_depth: Some(16),
            ..Track::default()
        };
        let dec = open(&track).expect("valid TTA1 track should open");
        assert_eq!(dec.sample_rate(), 44_100.0);
        assert_eq!(dec.channels(), 2);

        // Matroska-style track without codec_private.
        track.codec_private = None;
        assert!(open(&track).is_some());

        // Password-protected format 2 must be rejected.
        track.codec_private = Some(make_tta_header(2, 2, 16, 44_100, 44_100));
        assert!(open(&track).is_none());

        // Wrong codec id.
        track.codec_id = "A_FLAC".to_string();
        track.codec_private = Some(make_tta_header(1, 2, 16, 44_100, 44_100));
        assert!(open(&track).is_none());
    }

    #[test]
    fn tta_encode_decode_roundtrip_stereo_16bit() {
        // Use sample_rate = 245 so frame_length = 256 samples.
        let sample_rate = 245u32;
        let total_samples = 128u32;
        let channels = 2usize;
        let mut input = Vec::with_capacity(total_samples as usize * channels);
        for i in 0..total_samples as i32 {
            let l = ((i * 211) % 2000) - 1000;
            let r = ((i * 137 + 300) % 2000) - 1000;
            input.push(l);
            input.push(r);
        }
        let packet = encode_tta_frame(&input, channels, 16);
        let header = TtaHeader::from_params(channels, 16, sample_rate, total_samples).unwrap();
        let mut dec = TtaDecoder::from_header(header).unwrap();
        let rows = dec.decode_samples(&packet).expect("frame should decode");
        assert_eq!(rows, total_samples as usize);
        assert_eq!(&dec.samples[..rows * channels], &input[..]);

        let floats = dec.decode(&packet).expect("float decode should succeed");
        assert_eq!(floats.len(), input.len());
        for (&f, &s) in floats.iter().zip(&input) {
            assert!((f - s as f32 / 32768.0).abs() < 1e-6);
        }

        assert_eq!(dec.integer_bits(), Some(16));
        assert_eq!(dec.decode_i32(&packet), Some(&input[..]), "integer output is the encoded PCM");
    }

    #[test]
    fn tta_reader_reads_seek_table_and_seeks_with_id3v2() {
        // sample_rate = 245 -> frame_length = 256. 600 samples -> 3 frames (256, 256, 88).
        let sample_rate = 245u32;
        let total_samples = 600u32;
        let f0 = vec![0x11u8; 20];
        let f1 = vec![0x22u8; 24];
        let f2 = vec![0x33u8; 16];

        // Prefix with a minimal 14-byte ID3v2.3 tag (10 header + 4 body).
        let mut file = vec![b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0];
        file.extend_from_slice(&make_tta_header(1, 2, 16, sample_rate, total_samples));
        file.extend_from_slice(&(f0.len() as u32).to_le_bytes());
        file.extend_from_slice(&(f1.len() as u32).to_le_bytes());
        file.extend_from_slice(&(f2.len() as u32).to_le_bytes());
        file.extend_from_slice(&0u32.to_le_bytes()); // seek table CRC
        file.extend_from_slice(&f0);
        file.extend_from_slice(&f1);
        file.extend_from_slice(&f2);

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = open_reader(src, "tta").expect("TTA file should open");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "A_TTA1");
        assert!(reader.duration_ns() > 0);

        let p0 = reader.next_packet().unwrap();
        let p1 = reader.next_packet().unwrap();
        let p2 = reader.next_packet().unwrap();
        assert!(reader.next_packet().is_none());
        assert_eq!(p0.data, f0);
        assert_eq!(p1.data, f1);
        assert_eq!(p2.data, f2);
        assert_eq!(p0.pts_ns, 0);
        assert!(p1.pts_ns > p0.pts_ns);
        assert!(p2.pts_ns > p1.pts_ns);

        // Seek to middle frame and verify we resume at frame 1.
        reader.seek(p1.pts_ns + 10_000, None);
        let after_seek = reader.next_packet().unwrap();
        assert_eq!(after_seek.data, f1);

        // Seek back to 0.
        reader.seek(0, None);
        assert_eq!(reader.next_packet().unwrap().data, f0);
    }

    #[test]
    fn tta_short_and_damaged_packets_do_not_panic() {
        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_TTA1".to_string(),
            codec_private: Some(make_tta_header(1, 2, 16, 44_100, 0)),
            sample_rate: 44_100.0,
            channels: 2,
            bit_depth: Some(16),
            ..Track::default()
        };
        let mut dec = open(&track).unwrap();

        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[0; 4]).is_none());
        assert!(dec.decode(&[0xFF; 32]).is_none());
        let mut garbage = [0u8; 64];
        for (i, b) in garbage.iter_mut().enumerate() {
            *b = (i as u8).wrapping_mul(73).wrapping_add(19);
        }
        if let Some(out) = dec.decode(&garbage) {
            assert!(out.iter().all(|s| s.is_finite()));
        }

        // Invalid files must not open.
        let bad: Source = Arc::new(MemorySource(vec![b'T', b'T', b'A', b'1', 0, 0].into()));
        assert!(open_reader(bad, "tta").is_none());
    }
}
