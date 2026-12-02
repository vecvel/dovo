//! Musepack SV7 (`MP+`) and SV8 (`MPCK`) container reader (`.mpc`).
//!
//! Supports optional leading ID3v2 tags, trailing ID3v1/APEv2 tags, SV7 bit-offset frame
//! indexing, and SV8 packetized chunks (`SH`, `RG`, `EI`, `SO`, `ST`, `CT`, `AP`, `SE`) with
//! Golomb-Rice seek-table decoding.

use crate::decoders::audio::musepack::sv7::Sv7Header;
use crate::decoders::audio::musepack::sv8::{Sv8Header, read_varint};
use crate::decoders::audio::musepack::synth::{FRAME_SAMPLES, SYNTH_DELAY};
use crate::decoders::audio::bits::MsbBits;
use crate::io::{self, Cursor, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

/// Maximum seek table entries accepted from an SV8 `ST` packet.
const MAX_SEEK_ENTRIES: usize = 65_536;

/// Maximum header/metadata chunk size read directly in SV8.
const MAX_META_CHUNK: usize = 1 << 20;

/// Maximum single `AP` payload size read from an SV8 file.
const MAX_AP_CHUNK: usize = 64 << 20;

/// One indexed SV7 frame in the 32-bit little-endian word stream.
#[derive(Clone, Copy, Debug)]
struct Sv7Frame {
    /// Bit offset from `data_start` (`header_pos + 4`) to the frame's first payload bit.
    bit_start: u64,
    /// Frame payload bit length (plus trailing 11-bit `last_frame_samples` on the final header frame).
    bit_len: u32,
    /// True for the `frames - 1` frame (carries the trailing 11-bit field in gapless mode).
    is_last_header: bool,
}

enum Mode {
    Sv7 {
        data_start: i64,
        data_end: i64,
        total_samples: u64,
        frames: Vec<Sv7Frame>,
        next: usize,
    },
    Sv8 {
        header: Sv8Header,
        first_ap_offset: i64,
        /// Byte offsets of `AP` packets from `ST` (spaced by `seek_stride_blocks` packets).
        seek_table: Vec<i64>,
        seek_stride_blocks: usize,
        cur_offset: i64,
        cur_block: usize,
    },
}

/// Container reader for standalone Musepack SV7 and SV8 (`.mpc`) files.
pub struct MusepackReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    rate: f64,
    mode: Mode,
}

impl MusepackReader {
    /// Opens a `.mpc` source if it begins (after optional ID3v2 tags) with a valid SV7 (`MP+`)
    /// or SV8 (`MPCK`) header.
    pub fn open(source: Source) -> Option<Self> {
        let total = source.size();
        if total < 16 {
            return None;
        }
        let start = skip_id3v2(&source);
        let magic = source.read(start, 4)?;
        if magic.len() < 4 {
            return None;
        }
        if &magic[0..3] == b"MP+" && (magic[3] & 0x0F) == 7 {
            Self::open_sv7(source, start)
        } else if &magic[0..4] == b"MPCK" {
            Self::open_sv8(source, start)
        } else {
            None
        }
    }

    fn open_sv7(source: Source, start: i64) -> Option<Self> {
        let raw_hdr = source.read(start, 28)?;
        if raw_hdr.len() < 28 {
            return None;
        }
        let header = Sv7Header::parse(&raw_hdr)?;
        let data_start = start + 4;
        let data_end = strip_trailing_tags(&source, data_start);
        if data_end <= data_start + 20 {
            return None;
        }

        // Keep only the encoder version byte in word 5 of `codec_private` (mask out frame-0 bits).
        let mut codec_private = raw_hdr;
        let w5_clean = io::u32_le(&codec_private, 24) & 0xFF00_0000;
        codec_private[24..28].copy_from_slice(&w5_clean.to_le_bytes());

        let frames = scan_sv7_frames(&source, data_start, data_end, &header)?;
        if frames.is_empty() {
            return None;
        }

        let total_samples = if header.frames > 0 {
            header.total_samples()
        } else {
            ((frames.len() as u64) * (FRAME_SAMPLES as u64)).saturating_sub(SYNTH_DELAY as u64)
        };
        let rate = header.sample_rate as f64;
        let duration_ns = sample_to_ns(total_samples, rate);

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_MPC".to_string(),
            codec_private: Some(codec_private),
            sample_rate: rate,
            channels: header.channels as i64,
            ..Track::default()
        };

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            rate,
            mode: Mode::Sv7 {
                data_start,
                data_end,
                total_samples,
                frames,
                next: 0,
            },
        })
    }

    fn open_sv8(source: Source, start: i64) -> Option<Self> {
        let file_size = source.size();
        let mut pos = start + 4;
        let mut sh_header: Option<Sv8Header> = None;
        let mut sh_private: Option<Vec<u8>> = None;
        let mut seek_table: Vec<i64> = Vec::new();
        let mut seek_stride_blocks = 1usize;
        let mut first_ap_offset: Option<i64> = None;

        // Scan header chunks until the first `AP` audio packet or `SE` stream end.
        for _ in 0..1024 {
            let Some((key, total_size, hdr_size)) = read_sv8_chunk_header(&source, pos) else {
                break;
            };
            let payload_pos = pos + hdr_size as i64;
            let payload_len = total_size - hdr_size;
            let next_pos = pos.checked_add(total_size as i64)?;
            if next_pos > file_size {
                break;
            }

            if key == *b"AP" {
                first_ap_offset = Some(pos);
                break;
            }
            if key == *b"SE" {
                first_ap_offset = Some(pos);
                break;
            }

            if payload_len <= MAX_META_CHUNK {
                match &key {
                    b"SH" => {
                        let body = source.read(payload_pos, payload_len)?;
                        let parsed = Sv8Header::parse(&body)?;
                        sh_header = Some(parsed);
                        sh_private = Some(body);
                    }
                    b"SO" => {
                        if seek_table.is_empty()
                            && let Some(sh) = sh_header
                            && let Some(body) = source.read(payload_pos, payload_len)
                            && let Some((rel, _)) = read_varint(&body)
                            && let Some(st_pos) = pos.checked_add(rel as i64)
                            && let Some((st_key, st_total, st_hdr)) =
                                read_sv8_chunk_header(&source, st_pos)
                            && st_key == *b"ST"
                        {
                            let st_len = st_total - st_hdr;
                            if st_len <= MAX_META_CHUNK
                                && let Some(st_body) =
                                    source.read(st_pos + st_hdr as i64, st_len)
                                && let Some((tbl, stride)) =
                                    parse_sv8_seek_table(&st_body, start, sh.block_pwr)
                            {
                                seek_table = tbl;
                                seek_stride_blocks = stride;
                            }
                        }
                    }
                    b"ST" => {
                        if seek_table.is_empty()
                            && let Some(sh) = sh_header
                            && let Some(body) = source.read(payload_pos, payload_len)
                            && let Some((tbl, stride)) =
                                parse_sv8_seek_table(&body, start, sh.block_pwr)
                        {
                            seek_table = tbl;
                            seek_stride_blocks = stride;
                        }
                    }
                    _ => {}
                }
            }
            pos = next_pos;
        }

        let header = sh_header?;
        let codec_private = sh_private?;
        let first_ap = first_ap_offset.unwrap_or(pos);
        let rate = header.sample_rate as f64;
        let duration_ns = sample_to_ns(header.net_samples(), rate);

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_MPC8".to_string(),
            codec_private: Some(codec_private),
            sample_rate: rate,
            channels: header.channels as i64,
            ..Track::default()
        };

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            rate,
            mode: Mode::Sv8 {
                header,
                first_ap_offset: first_ap,
                seek_table,
                seek_stride_blocks,
                cur_offset: first_ap,
                cur_block: 0,
            },
        })
    }
}

impl Reader for MusepackReader {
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
        if self.rate <= 0.0 {
            return;
        }
        let target_out = if ns <= 0 {
            0u64
        } else {
            ((ns as f64) / 1e9 * self.rate).floor().max(0.0) as u64
        };

        match &mut self.mode {
            Mode::Sv7 { frames, next, .. } => {
                if frames.is_empty() {
                    *next = 0;
                    return;
                }
                let target_raw = target_out.saturating_add(SYNTH_DELAY as u64);
                let frame_idx = (target_raw / FRAME_SAMPLES as u64) as usize;
                *next = frame_idx.min(frames.len() - 1);
            }
            Mode::Sv8 {
                header,
                first_ap_offset,
                seek_table,
                seek_stride_blocks,
                cur_offset,
                cur_block,
            } => {
                let block_samples =
                    (header.frames_per_packet() as u64) * (FRAME_SAMPLES as u64);
                if block_samples == 0 {
                    *cur_offset = *first_ap_offset;
                    *cur_block = 0;
                    return;
                }
                let lead = SYNTH_DELAY as u64 + header.beg_silence;
                let target_block = (target_out.saturating_add(lead) / block_samples) as usize;

                // Jump to nearest ST seek point at or before `target_block`.
                if !seek_table.is_empty() && *seek_stride_blocks > 0 {
                    let st_idx = (target_block / *seek_stride_blocks).min(seek_table.len() - 1);
                    *cur_offset = seek_table[st_idx];
                    *cur_block = st_idx * *seek_stride_blocks;
                } else {
                    *cur_offset = *first_ap_offset;
                    *cur_block = 0;
                }

                // Walk AP headers forward to reach `target_block` cleanly.
                let file_size = self.source.size();
                while *cur_block < target_block && *cur_offset < file_size {
                    let Some((key, total_size, _)) =
                        read_sv8_chunk_header(&self.source, *cur_offset)
                    else {
                        break;
                    };
                    if key == *b"SE" {
                        break;
                    }
                    let Some(next_pos) = cur_offset.checked_add(total_size as i64) else {
                        break;
                    };
                    if next_pos > file_size {
                        break;
                    }
                    if key == *b"AP" {
                        *cur_block += 1;
                    }
                    *cur_offset = next_pos;
                }
            }
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        let track_num = self.tracks[0].number;
        let rate = self.rate;

        match &mut self.mode {
            Mode::Sv7 { data_start, data_end, total_samples, frames, next } => {
                if *next >= frames.len() {
                    return None;
                }
                let idx = *next;
                let entry = frames[idx];
                *next += 1;

                let word_start = entry.bit_start / 32;
                let bit_offset = (entry.bit_start % 32) as u8;
                let word_end = (entry.bit_start + entry.bit_len as u64).div_ceil(32);
                let byte_offset = *data_start + (word_start as i64) * 4;
                let word_bytes = ((word_end - word_start) * 4) as usize;
                let avail = (*data_end - byte_offset).max(0) as usize;
                let to_read = word_bytes.min(avail);
                let raw = self.source.read(byte_offset, to_read)?;

                let mut data = Vec::with_capacity(4 + word_bytes);
                data.push(bit_offset);
                data.push(u8::from(entry.is_last_header));
                data.push(0);
                data.push(0);
                data.extend_from_slice(&raw);
                if raw.len() < word_bytes {
                    data.resize(4 + word_bytes, 0);
                }

                let raw_start = (idx as u64) * (FRAME_SAMPLES as u64);
                let raw_end = raw_start + FRAME_SAMPLES as u64;
                let cap_raw = if *total_samples > 0 {
                    *total_samples + SYNTH_DELAY as u64
                } else {
                    raw_end
                };
                let out_start = raw_start.saturating_sub(SYNTH_DELAY as u64);
                let out_end = raw_end.min(cap_raw).saturating_sub(SYNTH_DELAY as u64);
                let pts_ns = sample_to_ns(out_start, rate);
                let end_ns = sample_to_ns(out_end, rate);

                Some(Packet {
                    track: track_num,
                    pts_ns,
                    duration_ns: Some((end_ns - pts_ns).max(0)),
                    keyframe: idx == 0,
                    data,
                    ..Packet::default()
                })
            }
            Mode::Sv8 { header, cur_offset, cur_block, .. } => {
                let file_size = self.source.size();
                let block_samples =
                    (header.frames_per_packet() as u64) * (FRAME_SAMPLES as u64);
                let lead = SYNTH_DELAY as u64 + header.beg_silence;

                while *cur_offset < file_size {
                    let (key, total_size, hdr_size) =
                        read_sv8_chunk_header(&self.source, *cur_offset)?;
                    let payload_pos = *cur_offset + hdr_size as i64;
                    let payload_len = total_size - hdr_size;
                    let next_pos = cur_offset.checked_add(total_size as i64)?;
                    if next_pos > file_size {
                        return None;
                    }
                    *cur_offset = next_pos;

                    if key == *b"SE" {
                        *cur_offset = file_size;
                        return None;
                    }
                    if key != *b"AP" {
                        continue;
                    }
                    if payload_len == 0 || payload_len > MAX_AP_CHUNK {
                        return None;
                    }
                    let data = self.source.read(payload_pos, payload_len)?;

                    let b = *cur_block as u64;
                    *cur_block += 1;
                    let raw_start = b * block_samples;
                    let raw_end = raw_start + block_samples;
                    let cap_raw = if header.samples > 0 {
                        header.samples + SYNTH_DELAY as u64
                    } else {
                        raw_end
                    };
                    let out_start = raw_start.saturating_sub(lead);
                    let out_end = raw_end.min(cap_raw).saturating_sub(lead);
                    let pts_ns = sample_to_ns(out_start, rate);
                    let end_ns = sample_to_ns(out_end, rate);

                    return Some(Packet {
                        track: track_num,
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
    }
}

#[inline]
fn sample_to_ns(samples: u64, rate: f64) -> i64 {
    if rate <= 0.0 {
        return 0;
    }
    io::ns(((samples as f64) / rate * 1e9).round())
}

/// Skips one or more leading ID3v2 tags.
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

/// Strips optional trailing ID3v1 and APEv2 tags from the end of an SV7 file.
fn strip_trailing_tags(source: &Source, start: i64) -> i64 {
    let mut end = source.size();
    // Optional 128-byte ID3v1 tag at EOF.
    if end - start >= 128
        && let Some(id3) = source.read(end - 128, 3)
        && id3 == b"TAG"
    {
        end -= 128;
    }
    // Optional APEv2 footer (32 bytes) before ID3v1 or at EOF.
    if end - start >= 32
        && let Some(foot) = source.read(end - 32, 32)
        && &foot[0..8] == b"APETAGEX"
    {
        let version = io::u32_le(&foot, 8);
        let tag_size = io::u32_le(&foot, 12) as i64;
        let flags = io::u32_le(&foot, 20);
        let has_header = (flags & (1 << 31)) != 0;
        let total_ape = tag_size + if has_header { 32 } else { 0 };
        if (version == 1000 || version == 2000)
            && tag_size >= 32
            && total_ape <= end - start
        {
            end -= total_ape;
        }
    }
    end
}

/// Validates a 2-byte SV8 chunk key (two ASCII uppercase letters `'A'..='Z'`).
#[inline]
fn valid_sv8_key(key: [u8; 2]) -> bool {
    key[0].is_ascii_uppercase() && key[1].is_ascii_uppercase()
}

/// Reads an SV8 chunk header `(key, total_chunk_size, header_size)` at byte offset `pos`.
fn read_sv8_chunk_header(source: &Source, pos: i64) -> Option<([u8; 2], usize, usize)> {
    let remaining = (source.size() - pos).max(0) as usize;
    if remaining < 3 {
        return None;
    }
    let head = source.read(pos, remaining.min(12))?;
    let key = [head[0], head[1]];
    if !valid_sv8_key(key) {
        return None;
    }
    let (total_u64, var_len) = read_varint(&head[2..])?;
    let hdr_size = 2 + var_len;
    let total_size = usize::try_from(total_u64).ok()?;
    if total_size < hdr_size {
        return None;
    }
    Some((key, total_size, hdr_size))
}

/// Parses an SV8 `ST` seek table payload into `(file_offsets, ap_blocks_per_entry)`.
fn parse_sv8_seek_table(
    body: &[u8],
    header_pos: i64,
    _block_pwr: usize,
) -> Option<(Vec<i64>, usize)> {
    let (count_u64, pos) = read_varint(body)?;
    if count_u64 == 0 {
        return None;
    }
    let count = (count_u64 as usize).min(MAX_SEEK_ENTRIES);
    if pos >= body.len() {
        return None;
    }

    // A 4-bit stride exponent, then two varints of 8-bit groups and Golomb-coded offset deltas,
    // all packed without byte alignment.
    let mut bits = MsbBits::with_bounds(body, None, pos * 8);
    let seek_pwr_delta = bits.read(4) as usize;
    if seek_pwr_delta > 15 {
        return None;
    }
    let stride_blocks = 1usize << seek_pwr_delta;

    let read_bit_varint = |r: &mut MsbBits<'_>| -> Option<u64> {
        let mut val = 0u64;
        for i in 0..10 {
            if r.bits_left() < 8 {
                return None;
            }
            if i == 9 && (val >> 57) != 0 {
                return None;
            }
            let b = r.read(8) as u8;
            val = (val << 7) | (b & 0x7F) as u64;
            if (b & 0x80) == 0 {
                return Some(val);
            }
        }
        None
    };

    let mut table = Vec::with_capacity(count);
    let off0 = header_pos.checked_add(i64::try_from(read_bit_varint(&mut bits)?).ok()?)?;
    table.push(off0);
    if count == 1 {
        return Some((table, stride_blocks));
    }

    let off1 = header_pos.checked_add(i64::try_from(read_bit_varint(&mut bits)?).ok()?)?;
    table.push(off1);

    let mut prev2 = off0;
    let mut prev1 = off1;
    for _ in 2..count {
        let code = read_golomb(&mut bits, 12)?;
        let mag = (code >> 1) as i64;
        let diff = if (code & 1) != 0 { -mag } else { mag };
        let next_off = prev1.checked_mul(2)?.checked_sub(prev2)?.checked_add(diff)?;
        if next_off < header_pos {
            return None;
        }
        table.push(next_off);
        prev2 = prev1;
        prev1 = next_off;
    }
    Some((table, stride_blocks))
}

/// Reads a Golomb-Rice value with parameter `k` (`0..=24`): unary zeros ended by a 1, then `k` raw bits.
fn read_golomb(bits: &mut MsbBits<'_>, k: usize) -> Option<u32> {
    let mut q = 0u32;
    while bits.bits_left() > 0 {
        if bits.bit() {
            let rem = if k > 0 { bits.read(k) } else { 0 };
            return q.checked_shl(k as u32).map(|hi| hi | rem);
        }
        q = q.checked_add(1)?;
        if q > 65_536 {
            return None;
        }
    }
    None
}

/// Scans an SV7 32-bit little-endian word stream to index all frame bit offsets.
fn scan_sv7_frames(
    source: &Source,
    data_start: i64,
    data_end: i64,
    header: &Sv7Header,
) -> Option<Vec<Sv7Frame>> {
    let target_frames = header.encoded_frame_count();
    if target_frames == 0 || target_frames > 10_000_000 {
        return None;
    }

    let total_bytes = (data_end - data_start).max(0) as u64;
    // Allow up to 3 bytes of trailing partial word padding.
    let max_bits = ((total_bytes + 3) & !3) * 8;
    let mut cursor = Cursor::new(source.clone());

    let mut read_bits_at = |bit_pos: u64, n: usize| -> Option<u32> {
        if bit_pos + n as u64 > max_bits {
            return None;
        }
        let word_idx = bit_pos / 32;
        let bit_in_word = (bit_pos % 32) as usize;
        let byte_off = data_start + (word_idx as i64) * 4;
        let words_needed = if bit_in_word + n <= 32 { 1 } else { 2 };
        let mut combined = 0u64;
        for w in 0..words_needed {
            let off = byte_off + (w as i64) * 4;
            let avail = (data_end - off).clamp(0, 4) as usize;
            let mut buf = [0u8; 4];
            if avail > 0 {
                cursor.seek(off);
                let chunk = cursor.read(avail)?;
                buf[..avail].copy_from_slice(&chunk);
            }
            let word = u32::from_le_bytes(buf);
            combined = (combined << 32) | word as u64;
        }
        let total_loaded = words_needed * 32;
        let shift = total_loaded - bit_in_word - n;
        let mask = if n >= 32 { u64::MAX } else { (1u64 << n) - 1 };
        Some(((combined >> shift) & mask) as u32)
    };

    // SV7 bitstream begins after 5 full header words (160 bits) + 8-bit encoder version = 168 bits.
    let mut bit_pos: u64 = 168;
    let mut out = Vec::with_capacity(target_frames.min(4096));

    for idx in 0..target_frames {
        let Some(frame_bits) = read_bits_at(bit_pos, 20) else {
            break;
        };
        bit_pos += 20;
        let is_last_header = idx + 1 == header.frames as usize;
        // Frame `header.frames - 1` carries an 11-bit `last_frame_samples` suffix in gapless SV7.
        let extra = if is_last_header && (bit_pos + frame_bits as u64 + 11 <= max_bits) {
            11u32
        } else {
            0u32
        };
        let total_len = frame_bits.saturating_add(extra);
        if bit_pos + total_len as u64 > max_bits {
            break;
        }
        out.push(Sv7Frame { bit_start: bit_pos, bit_len: total_len, is_last_header });
        bit_pos += total_len as u64;
    }

    Some(out)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::decoders::audio::musepack::sv8::crc32_ieee;
    use crate::io::MemorySource;

    fn encode_varint(mut v: u64) -> Vec<u8> {
        let mut tmp = [0u8; 10];
        let mut n = 0usize;
        loop {
            tmp[n] = (v & 0x7F) as u8;
            n += 1;
            v >>= 7;
            if v == 0 {
                break;
            }
        }
        let mut out = Vec::with_capacity(n);
        for i in (0..n).rev() {
            out.push(tmp[i] | if i > 0 { 0x80 } else { 0 });
        }
        out
    }

    fn make_sv8_chunk(key: &[u8; 2], payload: &[u8]) -> Vec<u8> {
        // Compute total size iteratively because varint width depends on total size.
        let mut var_len = 1usize;
        loop {
            let total = 2 + var_len + payload.len();
            let enc = encode_varint(total as u64);
            if enc.len() == var_len {
                let mut out = Vec::with_capacity(total);
                out.extend_from_slice(key);
                out.extend_from_slice(&enc);
                out.extend_from_slice(payload);
                return out;
            }
            var_len = enc.len();
        }
    }

    fn make_sv8_sh_payload(samples: u64, beg_silence: u64, sr_idx: u8, channels: u8, bpwr_half: u8) -> Vec<u8> {
        let mut body = vec![8u8];
        body.extend_from_slice(&encode_varint(samples));
        body.extend_from_slice(&encode_varint(beg_silence));
        body.push((sr_idx << 5) | 27); // max_band = 28
        body.push(((channels - 1) << 4) | (1 << 3) | (bpwr_half & 7));
        let crc = crc32_ieee(&body);
        let mut out = Vec::with_capacity(4 + body.len());
        out.extend_from_slice(&crc.to_be_bytes());
        out.extend_from_slice(&body);
        out
    }

    /// Minimal MSB-first bit writer for constructing SV8 `ST` Golomb-Rice seek tables in tests.
    struct MsbWriter {
        bytes: Vec<u8>,
        cur: u8,
        used: usize,
    }

    impl MsbWriter {
        fn new() -> Self {
            Self { bytes: Vec::new(), cur: 0, used: 0 }
        }

        fn write(&mut self, val: u32, bits: usize) {
            for i in (0..bits).rev() {
                let b = ((val >> i) & 1) as u8;
                self.cur = (self.cur << 1) | b;
                self.used += 1;
                if self.used == 8 {
                    self.bytes.push(self.cur);
                    self.cur = 0;
                    self.used = 0;
                }
            }
        }

        fn write_golomb(&mut self, val: u32, k: usize) {
            let q = val >> k;
            for _ in 0..q {
                self.write(0, 1);
            }
            self.write(1, 1);
            if k > 0 {
                self.write(val & ((1u32 << k) - 1), k);
            }
        }

        fn finish(mut self) -> Vec<u8> {
            if self.used > 0 {
                self.bytes.push(self.cur << (8 - self.used));
            }
            self.bytes
        }
    }

    #[test]
    fn sv7_reader_handles_id3v2_prefix_apev2_id3v1_footers_and_seeking() {
        // Build a synthetic 3-frame SV7 file (true_gapless=1, lfs=200, 44.1 kHz).
        // Header: "MP+\x07", w0=frames(3), w1=MS|max_band(27)|sr(0), w2=0, w3=0, w4=tg|lfs(200), w5=enc(116)<<24|...
        let mut words_bits = MsbWriter::new();
        words_bits.write(3, 32); // w0: 3 frames
        words_bits.write((1 << 30) | (27 << 24), 32); // w1: MS=1, max_band=27, 44.1 kHz
        words_bits.write(0, 32); // w2
        words_bits.write(0, 32); // w3
        words_bits.write((1 << 31) | (200 << 20), 32); // w4: true_gapless=1, lfs=200
        words_bits.write(116, 8); // w5 top byte: encoder version

        // Frame 0: 32 bits, Frame 1: 40 bits, Frame 2: 28 bits + 11-bit lfs(200)
        words_bits.write(32, 20);
        words_bits.write(0xDEAD_BEEF, 32);
        words_bits.write(40, 20);
        words_bits.write(0x1234_5678, 32);
        words_bits.write(0xAB, 8);
        words_bits.write(28, 20);
        words_bits.write(0x00F0_FF0F, 28);
        words_bits.write(200, 11);

        let be_bytes = words_bits.finish();
        let mut sv7_body = Vec::new();
        sv7_body.extend_from_slice(b"MP+\x07");
        // Convert MSB-first bytes into 32-bit LE words.
        for chunk in be_bytes.chunks(4) {
            let mut b = [0u8; 4];
            b[..chunk.len()].copy_from_slice(chunk);
            let w = u32::from_be_bytes(b);
            sv7_body.extend_from_slice(&w.to_le_bytes());
        }

        // Prefix with 14-byte ID3v2.3 tag; append 32-byte APEv2 footer + 128-byte ID3v1 tag.
        let mut file = vec![b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0];
        file.extend_from_slice(&sv7_body);
        let mut ape_footer = vec![0u8; 32];
        ape_footer[0..8].copy_from_slice(b"APETAGEX");
        ape_footer[8..12].copy_from_slice(&2000u32.to_le_bytes());
        ape_footer[12..16].copy_from_slice(&32u32.to_le_bytes());
        file.extend_from_slice(&ape_footer);
        let mut id3v1 = vec![0u8; 128];
        id3v1[0..3].copy_from_slice(b"TAG");
        file.extend_from_slice(&id3v1);

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = MusepackReader::open(src).expect("tagged SV7 should open");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "A_MPC");
        assert_eq!(reader.tracks()[0].sample_rate, 44_100.0);
        assert_eq!(reader.tracks()[0].channels, 2);
        // Expected total samples: 3 * 1152 - (1152 - 200) = 2504 samples.
        let expected_ns = sample_to_ns(2504, 44_100.0);
        assert_eq!(reader.duration_ns(), expected_ns);

        let p0 = reader.next_packet().unwrap();
        let p1 = reader.next_packet().unwrap();
        let p2 = reader.next_packet().unwrap();
        assert!(reader.next_packet().is_none());
        assert_eq!(p0.pts_ns, 0);
        assert!(p1.pts_ns > p0.pts_ns);
        assert!(p2.pts_ns > p1.pts_ns);
        assert_eq!(p2.data[1], 1); // last-header-frame flag

        // Seek to frame 1 and back to frame 0.
        reader.seek(p1.pts_ns + 1_000_000, None);
        assert_eq!(reader.next_packet().unwrap().data, p1.data);
        reader.seek(0, None);
        assert_eq!(reader.next_packet().unwrap().data, p0.data);
    }

    #[test]
    fn sv8_reader_parses_so_st_golomb_seek_table_and_seeks_accurately() {
        // Build an SV8 stream with 4 AP packets (block_pwr = 0 -> 1 frame/AP = 1152 samples/AP),
        // an SO pointer near the start, and an ST seek table with Golomb-Rice deltas at the end.
        let sh_chunk = make_sv8_chunk(b"SH", &make_sv8_sh_payload(4 * 1152 - 481, 0, 0, 2, 0));
        let rg_chunk = make_sv8_chunk(b"RG", &[1, 0, 0, 0, 0, 0, 0, 0, 0]);
        let ei_chunk = make_sv8_chunk(b"EI", &[40, 1, 30, 0]);

        let ap_payloads = [
            vec![0xAA; 20],
            vec![0xBB; 35],
            vec![0xCC; 14],
            vec![0xDD; 50],
        ];
        let ap_chunks: Vec<Vec<u8>> = ap_payloads.iter().map(|p| make_sv8_chunk(b"AP", p)).collect();

        // Prefix with a 10-byte empty ID3v2.3 tag so `header_pos != 0` is exercised too.
        let id3 = vec![b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 0];
        let header_pos = id3.len();

        // Placeholder SO (we'll use a fixed 2-byte varint payload for rel_offset, so total SO = 5 bytes).
        let so_pos = header_pos + 4 + sh_chunk.len() + rg_chunk.len() + ei_chunk.len();
        let so_total_len = 5usize; // "SO" + 1-byte size(5) + 2-byte varint
        let first_ap_pos = so_pos + so_total_len;

        let mut ap_offsets = Vec::new();
        let mut cursor = first_ap_pos;
        for c in &ap_chunks {
            ap_offsets.push(cursor - header_pos);
            cursor += c.len();
        }
        let st_pos = cursor;
        let rel_so_to_st = (st_pos - so_pos) as u64;
        // Encode rel_so_to_st in 2 varint bytes (padded leading continuation 0x80 if < 128).
        let so_payload = [0x80 | ((rel_so_to_st >> 7) as u8), (rel_so_to_st & 0x7F) as u8];
        let so_chunk = make_sv8_chunk(b"SO", &so_payload);
        assert_eq!(so_chunk.len(), so_total_len);

        // Build ST payload: count=4, seek_pwr_delta=0 (4 bits), off[0], off[1], Golomb(k=12) deltas for i=2,3.
        let mut st_body = encode_varint(ap_offsets.len() as u64);
        let mut bw = MsbWriter::new();
        bw.write(0, 4); // seek_pwr_delta = 0 -> 1 AP block per entry
        for &off in &ap_offsets[..2] {
            for b in encode_varint(off as u64) {
                bw.write(b as u32, 8);
            }
        }
        for i in 2..ap_offsets.len() {
            let diff = ap_offsets[i] as i64 - 2 * ap_offsets[i - 1] as i64 + ap_offsets[i - 2] as i64;
            let code = if diff >= 0 { (diff as u32) << 1 } else { (((-diff) as u32) << 1) | 1 };
            bw.write_golomb(code, 12);
        }
        st_body.extend_from_slice(&bw.finish());
        let st_chunk = make_sv8_chunk(b"ST", &st_body);
        let se_chunk = make_sv8_chunk(b"SE", &[]);

        let mut file = Vec::new();
        file.extend_from_slice(&id3);
        file.extend_from_slice(b"MPCK");
        file.extend_from_slice(&sh_chunk);
        file.extend_from_slice(&rg_chunk);
        file.extend_from_slice(&ei_chunk);
        file.extend_from_slice(&so_chunk);
        for c in &ap_chunks {
            file.extend_from_slice(c);
        }
        file.extend_from_slice(&st_chunk);
        file.extend_from_slice(&se_chunk);

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = MusepackReader::open(src).expect("SV8 file should open");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks()[0].codec_id, "A_MPC8");
        assert_eq!(reader.tracks()[0].sample_rate, 44_100.0);
        assert_eq!(reader.tracks()[0].channels, 2);

        let mut pkts = Vec::new();
        while let Some(p) = reader.next_packet() {
            assert!(p.keyframe);
            pkts.push(p);
        }
        assert_eq!(pkts.len(), 4);
        for (i, expected) in ap_payloads.iter().enumerate() {
            assert_eq!(&pkts[i].data, expected);
        }

        // Verify ST-backed seek lands accurately on every AP block.
        for (i, p) in pkts.iter().enumerate() {
            reader.seek(p.pts_ns + 5_000_000, None);
            let got = reader.next_packet().expect("seek packet");
            assert_eq!(got.pts_ns, p.pts_ns, "block {i} pts mismatch");
            assert_eq!(got.data, p.data, "block {i} payload mismatch");
        }
    }

    #[test]
    fn rejects_invalid_or_corrupt_streams() {
        for bad in [
            vec![],
            b"RIFF\x00\x00\x00\x00WAVEfmt ".to_vec(),
            b"MP+\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00".to_vec(),
            b"MPCKSH\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00".to_vec(),
        ] {
            let src: Source = Arc::new(MemorySource(bad.into()));
            assert!(MusepackReader::open(src).is_none());
        }
    }
}
