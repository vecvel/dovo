//! WavPack (`.wv`) container reader.
//!
//! Parses WavPack v4 and v5 streams (skipping optional leading ID3v2 and trailing APEv2/ID3v1
//! tags), groups multichannel `INITIAL_BLOCK`..`FINAL_BLOCK` block sequences into single audio
//! packets, exposes `"A_WAVPACK4"` tracks, and provides sample-accurate seeking.

use dovo_base::io::{self, Source};
use crate::decoders::audio::wavpack::{
    BlockHeader, DSD_FLAG, FINAL_BLOCK, ID_CHANNEL_INFO, ID_DSD_BLOCK, ID_SAMPLE_RATE,
    FLOAT_DATA, INITIAL_BLOCK, MAX_BLOCK_SAMPLES, SubBlockIter, encode_codec_private, parse_channel_info,
    parse_custom_sample_rate,
};
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Files up to this size (or local files) are indexed upfront for O(log N) exact seeking.
const FULL_INDEX_LIMIT: i64 = 64 << 20;
/// Maximum bytes scanned when synchronizing to a `wvpk` header.
const SYNC_SCAN_LIMIT: i64 = 2 << 20;

/// One grouped WavPack frame (one block for mono/stereo, or consecutive initial..final blocks for
/// multichannel) within the `.wv` stream.
#[derive(Clone, Copy, Debug)]
struct FrameEntry {
    offset: i64,
    size: usize,
    /// Relative sample index from stream start (in PCM samples, or DSD bytes for DSD streams).
    sample_index: u64,
    block_samples: u32,
}

/// Container reader for standalone `.wv` WavPack files.
pub struct WavPackReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    /// Sample rate matching `sample_index` / `block_samples` units (PCM Hz, or DSD byte rate).
    tick_rate: f64,
    /// Start of audio blocks (after optional ID3v2).
    audio_start: i64,
    /// End of audio blocks (before optional trailing APEv2 / ID3v1 tags).
    audio_end: i64,
    /// First audio block's `block_index` (normally 0; non-zero for cut streams).
    initial_index: u64,
    /// Total samples in `tick_rate` units (0 when unknown).
    total_samples: u64,
    /// Full frame index when scanned upfront; empty for huge non-local streams.
    entries: Vec<FrameEntry>,
    /// Next entry index (when `entries` is populated).
    next_entry: usize,
    /// Byte cursor (when streaming unindexed huge remote files).
    position: i64,
    /// Fallback running sample count when `block_index` is zeroed in streamed mode.
    fallback_sample: u64,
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

/// Trims optional trailing ID3v1 (128 bytes) and APEv2 tags from the end of `source`.
fn trim_trailing_tags(source: &Source, audio_start: i64) -> i64 {
    let mut end = source.size();
    if end - audio_start >= 128
        && let Some(id3) = source.read(end - 128, 3)
        && &id3[..3] == b"TAG"
    {
        end -= 128;
    }
    if end - audio_start >= 32
        && let Some(footer) = source.read(end - 32, 32)
        && &footer[0..8] == b"APETAGEX"
    {
        let version = io::u32_le(&footer, 8);
        let tag_size = io::u32_le(&footer, 12) as i64;
        let flags = io::u32_le(&footer, 20);
        if (version == 1000 || version == 2000) && tag_size >= 32 {
            let header_extra = if (flags & 0x8000_0000) != 0 { 32 } else { 0 };
            let total_tag = tag_size.saturating_add(header_extra);
            if total_tag > 0 && end - total_tag >= audio_start {
                end -= total_tag;
            }
        }
    }
    end
}

/// Scans forward from `from` (up to `limit` bytes) for the next valid `wvpk` block header.
fn find_next_block(source: &Source, from: i64, end: i64, limit: i64) -> Option<(i64, BlockHeader)> {
    let mut at = from.max(0);
    let stop = end.min(io::add(from, limit));
    while at + 32 <= stop {
        let chunk_len = (stop - at).min(65_536) as usize;
        let buf = source.read(at, chunk_len)?;
        if buf.len() < 32 {
            return None;
        }
        for i in 0..=buf.len() - 32 {
            if &buf[i..i + 4] == b"wvpk"
                && let Some(hdr) = BlockHeader::parse(&buf[i..i + 32])
            {
                let blk_off = at + i as i64;
                if blk_off + hdr.total_bytes() as i64 <= end {
                    return Some((blk_off, hdr));
                }
            }
        }
        if buf.len() <= 31 {
            return None;
        }
        at += (buf.len() - 31) as i64;
    }
    None
}

/// Reads one grouped multichannel frame starting at `start_off` (whose header is `first_hdr`).
/// Returns `(entry, next_offset)` on success.
fn group_frame_at(
    source: &Source,
    start_off: i64,
    first_hdr: BlockHeader,
    audio_end: i64,
    initial_index: u64,
) -> Option<(FrameEntry, i64)> {
    let mut cur_off = start_off + first_hdr.total_bytes() as i64;
    let mut last_hdr = first_hdr;
    let mut sub_blocks = 1usize;

    while (last_hdr.flags & FINAL_BLOCK) == 0 {
        if sub_blocks >= 256 || cur_off + 32 > audio_end {
            return None;
        }
        let raw = source.read(cur_off, 32)?;
        let hdr = BlockHeader::parse(&raw)?;
        let next_off = cur_off + hdr.total_bytes() as i64;
        if next_off > audio_end || hdr.block_samples != first_hdr.block_samples {
            return None;
        }
        cur_off = next_off;
        last_hdr = hdr;
        sub_blocks += 1;
    }

    let size = usize::try_from(cur_off - start_off).ok()?;
    let rel_sample = first_hdr.block_index.saturating_sub(initial_index);
    Some((
        FrameEntry {
            offset: start_off,
            size,
            sample_index: rel_sample,
            block_samples: first_hdr.block_samples,
        },
        cur_off,
    ))
}

impl WavPackReader {
    /// Opens a standalone `.wv` stream, returning `None` if `source` is not valid WavPack v4/v5.
    pub fn open(source: Source) -> Option<Self> {
        let file_size = source.size();
        if file_size < 32 {
            return None;
        }

        let audio_start = skip_id3v2(&source);
        let audio_end = trim_trailing_tags(&source, audio_start);
        if audio_end - audio_start < 32 {
            return None;
        }

        // Locate the first audio block (skipping any leading metadata-only blocks with
        // `block_samples == 0`, while capturing stream-wide metadata from them).
        let mut scan_pos = audio_start;
        let mut first_audio: Option<(i64, BlockHeader)> = None;
        let mut meta_channels: Option<(usize, u32)> = None;
        let mut meta_sample_rate: Option<u32> = None;
        let mut meta_total_samples: Option<u64> = None;
        let mut dsd_shifter: u8 = 0;

        for _ in 0..32 {
            let Some((blk_off, hdr)) =
                find_next_block(&source, scan_pos, audio_end, if scan_pos == audio_start { 65_536 } else { SYNC_SCAN_LIMIT })
            else {
                break;
            };
            let body_len = hdr.total_bytes().saturating_sub(32);
            if body_len > 0 && body_len <= (16 << 20)
                && let Some(body) = source.read(blk_off + 32, body_len)
            {
                for (id, payload) in SubBlockIter::new(&body) {
                    match id {
                        ID_CHANNEL_INFO if meta_channels.is_none() => {
                            meta_channels = parse_channel_info(payload);
                        }
                        ID_SAMPLE_RATE if meta_sample_rate.is_none() => {
                            meta_sample_rate = parse_custom_sample_rate(payload);
                        }
                        ID_DSD_BLOCK if payload.len() >= 2 && payload[0] <= 31 => {
                            dsd_shifter = payload[0];
                        }
                        _ => {}
                    }
                }
            }
            if meta_total_samples.is_none() && hdr.block_index == 0 {
                meta_total_samples = hdr.total_samples;
            }
            if hdr.block_samples > 0 && (hdr.flags & INITIAL_BLOCK) != 0 {
                if hdr.block_samples > MAX_BLOCK_SAMPLES {
                    return None;
                }
                first_audio = Some((blk_off, hdr));
                break;
            }
            scan_pos = blk_off + hdr.total_bytes() as i64;
        }

        let (first_off, first_hdr) = first_audio?;
        let is_dsd = (first_hdr.flags & DSD_FLAG) != 0;
        let header_rate = meta_sample_rate
            .or_else(|| first_hdr.header_sample_rate())
            .unwrap_or(44_100);
        if header_rate == 0 {
            return None;
        }

        let (channels, channel_mask) = if let Some((ch, mask)) = meta_channels {
            (ch, mask)
        } else {
            let ch = first_hdr.block_channels();
            (ch, 5u32.saturating_sub(ch as u32))
        };
        if channels == 0 || channels > 256 {
            return None;
        }

        let initial_index = first_hdr.block_index;
        let mut total_samples = if initial_index == 0 {
            first_hdr.total_samples.or(meta_total_samples).unwrap_or(0)
        } else {
            0
        };

        // Build full upfront frame index for local or reasonably sized files.
        let mut entries = Vec::new();
        let should_index = source.is_local_file() || (audio_end - audio_start) <= FULL_INDEX_LIMIT;
        if should_index {
            let mut pos = first_off;
            let mut running_sample = 0u64;
            while pos + 32 <= audio_end {
                let raw = match source.read(pos, 32) {
                    Some(b) if b.len() == 32 => b,
                    _ => break,
                };
                let hdr = match BlockHeader::parse(&raw) {
                    Some(h) if pos + h.total_bytes() as i64 <= audio_end => h,
                    _ => {
                        let Some((found_off, found_hdr)) =
                            find_next_block(&source, pos + 1, audio_end, 65_536)
                        else {
                            break;
                        };
                        pos = found_off;
                        found_hdr
                    }
                };
                if hdr.block_samples == 0 || (hdr.flags & INITIAL_BLOCK) == 0 {
                    pos += hdr.total_bytes() as i64;
                    continue;
                }
                let Some((mut entry, next_pos)) =
                    group_frame_at(&source, pos, hdr, audio_end, initial_index)
                else {
                    break;
                };
                if entries.is_empty() || entry.sample_index > 0 {
                    running_sample = entry.sample_index;
                } else {
                    entry.sample_index = running_sample;
                }
                running_sample = running_sample.saturating_add(entry.block_samples as u64);
                entries.push(entry);
                pos = next_pos;
            }
            if entries.is_empty() {
                return None;
            }
            if total_samples == 0 {
                total_samples = running_sample;
            }
        } else if total_samples == 0 {
            // Huge non-local stream with unknown total_samples: scan tail window for last block.
            let tail_start = (audio_end - (1 << 20)).max(first_off);
            let mut pos = tail_start;
            let mut last_end = 0u64;
            while let Some((off, hdr)) = find_next_block(&source, pos, audio_end, audio_end - pos) {
                if hdr.block_samples > 0 {
                    last_end = hdr
                        .block_index
                        .saturating_sub(initial_index)
                        .saturating_add(hdr.block_samples as u64);
                }
                pos = off + hdr.total_bytes() as i64;
            }
            total_samples = last_end;
        }

        let (tick_rate, track_sample_rate, bit_depth) = if is_dsd {
            let byte_rate = (header_rate as f64) * (1u64 << dsd_shifter) as f64;
            (byte_rate, byte_rate * 8.0, 1i64)
        } else {
            (header_rate as f64, header_rate as f64, first_hdr.bits_per_sample() as i64)
        };

        let duration_ns = if total_samples > 0 {
            io::ns((total_samples as f64 / tick_rate * 1e9).round())
        } else {
            0
        };

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_WAVPACK4".to_string(),
            codec_private: Some(encode_codec_private(
                first_hdr.version,
                is_dsd,
                (first_hdr.flags & FLOAT_DATA) != 0,
                dsd_shifter,
                channel_mask,
            )),
            sample_rate: track_sample_rate,
            channels: channels as i64,
            bit_depth: Some(bit_depth),
            ..Track::default()
        };

        Some(Self {
            source,
            tracks: vec![track],
            duration_ns,
            tick_rate,
            audio_start: first_off,
            audio_end,
            initial_index,
            total_samples,
            entries,
            next_entry: 0,
            position: first_off,
            fallback_sample: 0,
        })
    }

    #[inline]
    fn sample_to_ns(&self, sample: u64) -> i64 {
        io::ns((sample as f64 / self.tick_rate * 1e9).round())
    }

    /// Binary-searches the byte range `[audio_start, audio_end)` for an unindexed huge stream.
    fn seek_unindexed(&mut self, target_sample: u64) {
        if target_sample == 0 || self.total_samples == 0 {
            self.position = self.audio_start;
            self.fallback_sample = 0;
            return;
        }
        let mut lo = self.audio_start;
        let mut hi = self.audio_end;
        let mut best_off = self.audio_start;
        let mut best_sample = 0u64;

        for _ in 0..24 {
            if hi - lo <= 65_536 {
                break;
            }
            let mid = lo + (hi - lo) / 2;
            let Some((off, hdr)) = self.find_initial_audio_block(mid, hi) else {
                hi = mid;
                continue;
            };
            let rel = hdr.block_index.saturating_sub(self.initial_index);
            if rel <= target_sample {
                best_off = off;
                best_sample = rel;
                lo = off + hdr.total_bytes() as i64;
            } else {
                hi = mid;
            }
        }

        // Linear refine from `best_off` to the last block starting at or before `target_sample`.
        let mut pos = best_off;
        while let Some((off, hdr)) = self.find_initial_audio_block(pos, self.audio_end) {
            let rel = hdr.block_index.saturating_sub(self.initial_index);
            if rel > target_sample {
                break;
            }
            best_off = off;
            best_sample = rel;
            if rel.saturating_add(hdr.block_samples as u64) > target_sample {
                break;
            }
            let Some((_, next_pos)) = group_frame_at(&self.source, off, hdr, self.audio_end, self.initial_index) else {
                break;
            };
            pos = next_pos;
        }

        self.position = best_off;
        self.fallback_sample = best_sample;
    }

    fn find_initial_audio_block(&self, from: i64, end: i64) -> Option<(i64, BlockHeader)> {
        let mut at = from;
        while at + 32 <= end {
            let (off, hdr) = find_next_block(&self.source, at, end, SYNC_SCAN_LIMIT)?;
            if hdr.block_samples > 0 && (hdr.flags & INITIAL_BLOCK) != 0 {
                return Some((off, hdr));
            }
            at = off + hdr.total_bytes() as i64;
        }
        None
    }
}

impl Reader for WavPackReader {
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
        if self.tick_rate <= 0.0 {
            return;
        }
        let target = ((ns.max(0) as f64 / 1e9) * self.tick_rate).floor().max(0.0) as u64;
        if !self.entries.is_empty() {
            let idx = self
                .entries
                .partition_point(|e| e.sample_index <= target)
                .saturating_sub(1);
            self.next_entry = idx;
        } else {
            self.seek_unindexed(target);
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        if !self.entries.is_empty() {
            while self.next_entry < self.entries.len() {
                let entry = self.entries[self.next_entry];
                self.next_entry += 1;
                let Some(data) = self.source.read(entry.offset, entry.size) else {
                    continue;
                };
                let pts_ns = self.sample_to_ns(entry.sample_index);
                let end_ns =
                    self.sample_to_ns(entry.sample_index.saturating_add(entry.block_samples as u64));
                return Some(Packet {
                    track: self.tracks[0].number,
                    pts_ns,
                    duration_ns: Some((end_ns - pts_ns).max(0)),
                    keyframe: true,
                    data,
                    ..Packet::default()
                });
            }
            return None;
        }

        if self.position + 32 <= self.audio_end {
            let (off, hdr) = self.find_initial_audio_block(self.position, self.audio_end)?;
            let Some((entry, next_pos)) =
                group_frame_at(&self.source, off, hdr, self.audio_end, self.initial_index)
            else {
                self.position = self.audio_end;
                return None;
            };
            self.position = next_pos;
            let sample_idx = if entry.sample_index > 0 || self.fallback_sample == 0 {
                entry.sample_index
            } else {
                self.fallback_sample
            };
            self.fallback_sample = sample_idx.saturating_add(entry.block_samples as u64);
            let data = self.source.read(entry.offset, entry.size)?;
            let pts_ns = self.sample_to_ns(sample_idx);
            let end_ns = self.sample_to_ns(sample_idx.saturating_add(entry.block_samples as u64));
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

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::MemorySource;
    use dovo_base::samples::speakers::speaker;
    use super::*;
    use crate::decoders::audio::wavpack as wv_dec;

    /// Builds a minimal valid `wvpk` block header + sub-blocks.
    fn make_wv_block(
        total_samples: u32,
        block_index: u32,
        block_samples: u32,
        flags: u32,
        crc: u32,
        subblocks: &[u8],
    ) -> Vec<u8> {
        let mut out = Vec::with_capacity(32 + subblocks.len());
        out.extend_from_slice(b"wvpk");
        out.extend_from_slice(&((24 + subblocks.len()) as u32).to_le_bytes());
        out.extend_from_slice(&0x0410u16.to_le_bytes());
        out.push(0); // block_index_u8
        out.push(0); // total_samples_u8
        out.extend_from_slice(&total_samples.to_le_bytes());
        out.extend_from_slice(&block_index.to_le_bytes());
        out.extend_from_slice(&block_samples.to_le_bytes());
        out.extend_from_slice(&flags.to_le_bytes());
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(subblocks);
        out
    }

    fn make_apev2_tag() -> Vec<u8> {
        // 32-byte header + 32-byte footer (0 items, flags = contains header).
        let mut tag = Vec::with_capacity(64);
        // Header
        tag.extend_from_slice(b"APETAGEX");
        tag.extend_from_slice(&2000u32.to_le_bytes());
        tag.extend_from_slice(&32u32.to_le_bytes());
        tag.extend_from_slice(&0u32.to_le_bytes());
        tag.extend_from_slice(&0xA000_0000u32.to_le_bytes());
        tag.extend_from_slice(&[0u8; 8]);
        // Footer
        tag.extend_from_slice(b"APETAGEX");
        tag.extend_from_slice(&2000u32.to_le_bytes());
        tag.extend_from_slice(&32u32.to_le_bytes());
        tag.extend_from_slice(&0u32.to_le_bytes());
        tag.extend_from_slice(&0x8000_0000u32.to_le_bytes());
        tag.extend_from_slice(&[0u8; 8]);
        tag
    }

    #[test]
    fn reads_multiframe_wv_with_id3v2_apev2_id3v1_and_seeks() {
        // 3 stereo 16-bit 48 kHz blocks (12000 samples each = 0.25 s each, 0.75 s total).
        let flags = 1 | INITIAL_BLOCK | FINAL_BLOCK | (10 << 23); // 2 bytes/sample, stereo, 48 kHz
        let dummy = [0x00u8, 0x02, 0x11, 0x22, 0x33, 0x44]; // ID_DUMMY (4 bytes)
        let b0 = make_wv_block(36_000, 0, 12_000, flags, 0x1111_1111, &dummy);
        let b1 = make_wv_block(36_000, 12_000, 12_000, flags, 0x2222_2222, &dummy);
        let b2 = make_wv_block(36_000, 24_000, 12_000, flags, 0x3333_3333, &dummy);

        let mut file = Vec::new();
        // Leading 14-byte ID3v2.3 tag
        file.extend_from_slice(&[b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0]);
        file.extend_from_slice(&b0);
        file.extend_from_slice(&b1);
        file.extend_from_slice(&b2);
        // Trailing APEv2 + ID3v1 (128 bytes)
        file.extend_from_slice(&make_apev2_tag());
        let mut id3v1 = vec![0u8; 128];
        id3v1[0..3].copy_from_slice(b"TAG");
        file.extend_from_slice(&id3v1);

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = WavPackReader::open(src).expect("should open tagged .wv");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks().len(), 1);
        let track = &reader.tracks()[0];
        assert_eq!(track.codec_id, "A_WAVPACK4");
        assert_eq!(track.sample_rate, 48_000.0);
        assert_eq!(track.channels, 2);
        assert_eq!(track.bit_depth, Some(16));
        assert_eq!(reader.duration_ns(), 750_000_000);

        let p0 = reader.next_packet().unwrap();
        let p1 = reader.next_packet().unwrap();
        let p2 = reader.next_packet().unwrap();
        assert!(reader.next_packet().is_none());
        assert_eq!(p0.pts_ns, 0);
        assert_eq!(p0.duration_ns, Some(250_000_000));
        assert_eq!(p0.data, b0);
        assert_eq!(p1.pts_ns, 250_000_000);
        assert_eq!(p1.data, b1);
        assert_eq!(p2.pts_ns, 500_000_000);
        assert_eq!(p2.data, b2);

        // Seek into middle of frame 1 (300 ms) -> resumes at frame 1.
        reader.seek(300_000_000, None);
        assert_eq!(reader.next_packet().unwrap().data, b1);
        assert_eq!(reader.next_packet().unwrap().data, b2);
        assert!(reader.next_packet().is_none());

        // Seek back to 0 -> resumes at frame 0.
        reader.seek(0, None);
        assert_eq!(reader.next_packet().unwrap().data, b0);

        // Also exercise the unindexed binary-search seek path directly.
        reader.entries.clear();
        reader.seek(550_000_000, None);
        assert_eq!(reader.next_packet().unwrap().data, b2);
        assert!(reader.next_packet().is_none());
    }

    #[test]
    fn groups_multichannel_51_blocks_and_preserves_channel_mask() {
        // ID_CHANNEL_INFO (0x0d) with 6 channels and 0x3F (5.1) mask -> odd size (3 bytes -> 4 padded).
        let ch_info = [ID_CHANNEL_INFO | 0x40, 2, 6, 0x3f, 0x00, 0x00];
        let dummy = [0x00u8, 0x01, 0xaa, 0xbb];
        let base_stereo = 1 | (10 << 23); // 16-bit, stereo, 48 kHz
        let base_mono = 1 | 4 | (10 << 23); // 16-bit, mono, 48 kHz

        let mut file = Vec::new();
        for frame_idx in 0..2u32 {
            let sample_idx = frame_idx * 4800;
            file.extend_from_slice(&make_wv_block(
                9600,
                sample_idx,
                4800,
                base_stereo | INITIAL_BLOCK,
                1,
                &ch_info,
            ));
            file.extend_from_slice(&make_wv_block(9600, sample_idx, 4800, base_mono, 2, &dummy));
            file.extend_from_slice(&make_wv_block(9600, sample_idx, 4800, base_mono, 3, &dummy));
            file.extend_from_slice(&make_wv_block(
                9600,
                sample_idx,
                4800,
                base_stereo | FINAL_BLOCK,
                4,
                &dummy,
            ));
        }

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = WavPackReader::open(src).expect("5.1 .wv should open");
        let track = reader.tracks()[0].clone();
        assert_eq!(track.channels, 6);
        assert_eq!(track.sample_rate, 48_000.0);
        assert_eq!(reader.duration_ns(), 200_000_000);

        let dec = wv_dec::open(&track).expect("decoder should open with 5.1 layout");
        assert_eq!(
            dec.speakers(),
            &[
                speaker::LEFT,
                speaker::RIGHT,
                speaker::CENTER,
                speaker::LFE,
                speaker::LEFT_SURROUND,
                speaker::RIGHT_SURROUND,
            ]
        );

        let p0 = reader.next_packet().unwrap();
        let p1 = reader.next_packet().unwrap();
        assert!(reader.next_packet().is_none());
        assert_eq!(p0.pts_ns, 0);
        assert_eq!(p0.duration_ns, Some(100_000_000));
        assert_eq!(p1.pts_ns, 100_000_000);
        // Each grouped packet holds 4 concatenated `wvpk` blocks.
        assert_eq!(&p0.data[0..4], b"wvpk");
        assert!(p0.data.len() > 128);
    }

    #[test]
    fn handles_unknown_length_cut_streams_and_rejects_invalid() {
        // Unknown total_samples (u32::MAX) + non-zero initial block_index (cut stream) + custom rate.
        let custom_rate_sub = [ID_SAMPLE_RATE | 0x40, 2, 0x88, 0x90, 0x00, 0x00]; // 37000 Hz (0x009088)
        let flags = 1 | 4 | INITIAL_BLOCK | FINAL_BLOCK | (15 << 23); // mono, custom rate
        let mut file = Vec::new();
        file.extend_from_slice(&make_wv_block(u32::MAX, 10_000, 3_700, flags, 0, &custom_rate_sub));
        file.extend_from_slice(&make_wv_block(u32::MAX, 13_700, 3_700, flags, 0, &[]));

        let src: Source = Arc::new(MemorySource(file.into()));
        let mut reader = WavPackReader::open(src).expect("cut stream with unknown length should open");
        assert_eq!(reader.tracks()[0].sample_rate, 37_000.0);
        assert_eq!(reader.duration_ns(), 200_000_000);
        let p0 = reader.next_packet().unwrap();
        let p1 = reader.next_packet().unwrap();
        assert_eq!(p0.pts_ns, 0);
        assert_eq!(p1.pts_ns, 100_000_000);

        // Non-WavPack and truncated inputs cleanly return None.
        assert!(WavPackReader::open(Arc::new(MemorySource(b"RIFF\x00\x00\x00\x00WAVE".to_vec().into()))).is_none());
        assert!(WavPackReader::open(Arc::new(MemorySource(b"wvpk".to_vec().into()))).is_none());
    }
}
