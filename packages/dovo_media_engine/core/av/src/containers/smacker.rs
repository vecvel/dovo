//! Smacker container reader (`.smk`).
//!
//! Reads the 104-byte header, frame size/flag tables, Huffman trees, cumulative palette updates,
//! optional first audio track (`A_SMACKER`, `A_BINK`, or `A_PCM/INT/LIT`), and packs each video
//! frame as `[flags_byte, 768-byte RGB palette, video bitstream]` for the Smacker video decoder.

use std::collections::VecDeque;

use dovo_base::io::{self, Source};
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Container reader for Smacker (`SMK2` / `SMK4`) files.
pub struct SmackerReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    frame_sizes: Vec<u32>,
    frame_flags: Vec<u8>,
    frame_offsets: Vec<i64>,
    frame_ns: i64,
    audio_index: Option<usize>,
    audio_samples: i64,
    audio_rate: usize,
    audio_frame_bytes: usize,
    audio_coded_with_sizes: bool,
    next: usize,
    palette: [u8; 768],
    pending: VecDeque<Packet>,
}

impl SmackerReader {
    pub const VIDEO_TRACK: i64 = 1;
    pub const AUDIO_TRACK: i64 = 2;

    /// Returns `true` when `head` begins with `SMK2` or `SMK4`.
    pub fn sniff(head: &[u8]) -> bool {
        head.len() >= 4
            && head[0] == b'S'
            && head[1] == b'M'
            && head[2] == b'K'
            && (head[3] == b'2' || head[3] == b'4')
    }

    /// Opens a `.smk` source, returning `None` if it is not a valid Smacker container.
    pub fn open(source: Source, _ext: &str) -> Option<Self> {
        let h = source.read(0, 104)?;
        if h.len() != 104 || !Self::sniff(&h) {
            return None;
        }
        let width = io::u32_le(&h, 4) as i64;
        let height = io::u32_le(&h, 8) as i64;
        let mut frames = io::u32_le(&h, 12) as usize;
        let period = io::u32_le(&h, 16) as i32;
        let flags = io::u32_le(&h, 20);
        if flags & 1 != 0 {
            frames = frames.checked_add(1)?;
        }
        if width <= 0 || height <= 0 || width > 8192 || height > 8192 || frames == 0 || frames > 0xFF_FFFF {
            return None;
        }
        // Positive period is in milliseconds; negative is in units of 10 microseconds.
        let frame_ns = if period < 0 {
            -(period as i64) * 10_000
        } else if period > 0 {
            (period as i64) * 1_000_000
        } else {
            100_000_000
        };
        let tree_size = io::u32_le(&h, 52) as usize;
        let table_start = 104i64;
        let table_bytes = frames.checked_mul(5)?;
        let table = source.read(table_start, table_bytes)?;
        if table.len() != table_bytes {
            return None;
        }
        let frame_sizes: Vec<u32> = (0..frames).map(|i| io::u32_le(&table, 4 * i)).collect();
        let frame_flags: Vec<u8> = table[frames * 4..].to_vec();

        let tree_start = table_start + table_bytes as i64;
        if tree_size >= (1 << 28) {
            return None;
        }
        let trees = source.read(tree_start, tree_size)?;
        if trees.len() != tree_size {
            return None;
        }
        let mut frame_offsets = Vec::with_capacity(frames);
        let mut offset = tree_start + tree_size as i64;
        for &sz in &frame_sizes {
            frame_offsets.push(offset);
            offset = io::add(offset, (sz & !3) as i64);
        }
        let duration_ns = (frames as i64).saturating_mul(frame_ns);

        let mut video_private = Vec::with_capacity(20 + trees.len());
        video_private.extend_from_slice(&h[0..4]);
        video_private.extend_from_slice(&h[56..72]);
        video_private.extend_from_slice(&trees);

        let mut video = Track {
            number: Self::VIDEO_TRACK,
            kind: TrackKind::Video,
            codec_id: "V_SMACKER".to_string(),
            codec_private: Some(video_private),
            width,
            height,
            default_duration_ns: Some(frame_ns),
            ..Default::default()
        };
        // Line-doubled or interlaced Smacker files present at double height.
        if flags & 6 != 0 {
            video.display_width = Some(width);
            video.display_height = Some(height * 2);
        }
        let mut tracks = Vec::with_capacity(2);
        tracks.push(video);

        let mut audio_index = None;
        let mut audio_rate = 0usize;
        let mut audio_frame_bytes = 1usize;
        let mut audio_coded_with_sizes = false;
        for i in 0..7usize {
            let rate = (io::u16_le(&h, 72 + 4 * i) as usize) | ((h[74 + 4 * i] as usize) << 16);
            let audio_flags = h[75 + 4 * i];
            if rate == 0 || audio_index.is_some() {
                continue;
            }
            let channels = if audio_flags & 0x10 != 0 { 2usize } else { 1usize };
            let bit_depth = if audio_flags & 0x20 != 0 { 16usize } else { 8usize };
            let (codec_id, codec_private, coded_with_sizes) =
                if audio_flags & 0x08 != 0 || audio_flags & 0x04 != 0 {
                    (
                        "A_BINK".to_string(),
                        Some(vec![u8::from(audio_flags & 0x08 == 0)]),
                        true,
                    )
                } else if audio_flags & 0x80 != 0 {
                    ("A_SMACKER".to_string(), None, true)
                } else {
                    ("A_PCM/INT/LIT".to_string(), None, false)
                };
            tracks.push(Track {
                number: Self::AUDIO_TRACK,
                kind: TrackKind::Audio,
                codec_id,
                codec_private,
                sample_rate: rate as f64,
                channels: channels as i64,
                bit_depth: Some(bit_depth as i64),
                ..Default::default()
            });
            audio_rate = rate;
            audio_frame_bytes = (channels * bit_depth / 8).max(1);
            audio_coded_with_sizes = coded_with_sizes;
            audio_index = Some(i);
        }

        Some(Self {
            source,
            tracks,
            duration_ns,
            frame_sizes,
            frame_flags,
            frame_offsets,
            frame_ns,
            audio_index,
            audio_samples: 0,
            audio_rate,
            audio_frame_bytes,
            audio_coded_with_sizes,
            next: 0,
            palette: [0u8; 768],
            pending: VecDeque::new(),
        })
    }

    fn read_frame(&mut self, i: usize, emit: bool) -> VecDeque<Packet> {
        let mut out = VecDeque::new();
        let size = (self.frame_sizes[i] & !3) as usize;
        if size >= (1 << 28) {
            return out;
        }
        let Some(data) = self.source.read(self.frame_offsets[i], size) else {
            return out;
        };
        if data.len() != size {
            return out;
        }
        let mut at = 0usize;
        let flags = self.frame_flags[i];
        if flags & 1 != 0 && at < data.len() {
            // The length (in 4-byte units) counts its own byte, so 0 is a damaged frame.
            let chunk = (data[at] as usize) * 4;
            if chunk == 0 || chunk > data.len() - at {
                return out;
            }
            self.update_palette(&data[at + 1..at + chunk]);
            at += chunk;
        }

        let pts = (i as i64).saturating_mul(self.frame_ns);
        let mut audio_packets = Vec::new();
        for track in 0..7usize {
            if flags & (2u8 << track) == 0 {
                continue;
            }
            if at + 4 > data.len() {
                return out;
            }
            let chunk = io::u32_le(&data, at) as usize;
            if chunk < 4 || chunk > data.len() - at {
                return out;
            }
            if self.audio_index == Some(track) && emit {
                let payload = data[at + 4..at + chunk].to_vec();
                let samples = if self.audio_coded_with_sizes {
                    if payload.len() >= 4 {
                        (io::u32_le(&payload, 0) as i64) / (self.audio_frame_bytes as i64)
                    } else {
                        0
                    }
                } else {
                    (payload.len() as i64) / (self.audio_frame_bytes as i64)
                };
                let a_pts = if self.audio_rate > 0 {
                    ((self.audio_samples as i128) * 1_000_000_000 / (self.audio_rate as i128)) as i64
                } else {
                    pts
                };
                self.audio_samples += samples;
                audio_packets.push(Packet {
                    track: Self::AUDIO_TRACK,
                    pts_ns: a_pts,
                    duration_ns: None,
                    keyframe: true,
                    data: payload,
                    ..Default::default()
                });
            }
            at += chunk;
        }

        if !emit {
            return out;
        }
        let key = i == 0 || (self.frame_sizes[i] & 1) != 0;
        let mut packet = Vec::with_capacity(1 + 768 + data.len().saturating_sub(at));
        packet.push(if key { 2 } else { 0 });
        packet.extend_from_slice(&self.palette);
        packet.extend_from_slice(&data[at..]);
        out.push_back(Packet {
            track: Self::VIDEO_TRACK,
            pts_ns: pts,
            duration_ns: Some(self.frame_ns),
            keyframe: key,
            data: packet,
            ..Default::default()
        });
        for pkt in audio_packets {
            out.push_back(pkt);
        }
        out
    }

    /// Applies a Smacker palette delta chunk: skip runs (`0x80`), copies from the previous
    /// palette (`0x40`), or 6-bit RGB triples widened to 8 bits.
    fn update_palette(&mut self, chunk: &[u8]) {
        let old = self.palette;
        let mut at = 0usize;
        let mut entry = 0usize;
        let widen = |v: u8| -> u8 { ((v & 0x3F) << 2) | ((v & 0x3F) >> 4) };
        while entry < 256 && at < chunk.len() {
            let t = chunk[at];
            at += 1;
            if t & 0x80 != 0 {
                entry += (t & 0x7F) as usize + 1;
            } else if t & 0x40 != 0 {
                if at >= chunk.len() {
                    return;
                }
                let from = chunk[at] as usize;
                at += 1;
                let count = (t & 0x3F) as usize + 1;
                if from + count > 256 {
                    return;
                }
                for k in 0..count {
                    if entry >= 256 {
                        break;
                    }
                    let src = (from + k) * 3;
                    let dst = entry * 3;
                    self.palette[dst..dst + 3].copy_from_slice(&old[src..src + 3]);
                    entry += 1;
                }
            } else {
                if at + 1 >= chunk.len() {
                    return;
                }
                let dst = entry * 3;
                self.palette[dst] = widen(t);
                self.palette[dst + 1] = widen(chunk[at]);
                self.palette[dst + 2] = widen(chunk[at + 1]);
                at += 2;
                entry += 1;
            }
        }
    }
}

impl Reader for SmackerReader {
    fn container(&self) -> Container {
        Container::Elementary
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        if self.frame_sizes.is_empty() {
            self.next = 0;
            self.pending.clear();
            self.audio_samples = 0;
            return;
        }
        let target = if ns <= 0 {
            0
        } else {
            usize::try_from(ns / self.frame_ns)
                .unwrap_or(self.frame_sizes.len() - 1)
                .min(self.frame_sizes.len() - 1)
        };
        let mut key = 0usize;
        for i in (0..=target).rev() {
            if i == 0 || (self.frame_sizes[i] & 1) != 0 {
                key = i;
                break;
            }
        }
        self.palette = [0u8; 768];
        self.pending.clear();
        // Palette updates are cumulative; replay them from the start up to the keyframe.
        for i in 0..key {
            let _ = self.read_frame(i, false);
        }
        self.next = key;
        self.audio_samples =
            ((key as f64) * (self.frame_ns as f64) / 1e9 * (self.audio_rate as f64)) as i64;
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending.is_empty() {
            if self.next >= self.frame_sizes.len() {
                return None;
            }
            let idx = self.next;
            self.next += 1;
            self.pending = self.read_frame(idx, true);
        }
        self.pending.pop_front()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::MemorySource;
    use super::*;

    #[test]
    fn opens_minimal_smacker_with_palette_chunk() {
        // 104-byte header + 5-byte table (1 frame) + 0-byte trees + 8-byte frame (4-byte palette chunk + 4-byte video).
        let mut buf = vec![0u8; 104 + 5 + 8];
        buf[0..4].copy_from_slice(b"SMK2");
        buf[4..8].copy_from_slice(&160u32.to_le_bytes());
        buf[8..12].copy_from_slice(&120u32.to_le_bytes());
        buf[12..16].copy_from_slice(&1u32.to_le_bytes());
        buf[16..20].copy_from_slice(&40u32.to_le_bytes()); // 40 ms -> 25 fps
        // Frame size = 8 | 1 (keyframe), flags = 1 (palette chunk present).
        buf[104..108].copy_from_slice(&9u32.to_le_bytes());
        buf[108] = 1;
        // Palette chunk: len = 1 * 4 = 4 bytes -> [1, 63, 0, 32] (entry 0 -> R=255, G=0, B=130).
        buf[109..113].copy_from_slice(&[1, 63, 0, 32]);
        // Video payload: 4 bytes.
        buf[113..117].copy_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);

        let source: Source = Arc::new(MemorySource(buf.into()));
        let mut reader = SmackerReader::open(source, "smk").unwrap();
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "V_SMACKER");
        let pkt = reader.next_packet().unwrap();
        assert!(pkt.keyframe);
        assert_eq!(pkt.data.len(), 1 + 768 + 4);
        assert_eq!(pkt.data[0], 2);
        assert_eq!(&pkt.data[1..4], &[255, 0, 130]);
        assert_eq!(&pkt.data[769..773], &[0xDE, 0xAD, 0xBE, 0xEF]);
        assert!(reader.next_packet().is_none());
    }

    /// A palette chunk of length 0 is a damaged frame: skipped, not a panic (fuzz regression).
    #[test]
    fn zero_length_palette_chunk_skips_the_frame() {
        let file: [u8; 152] = [
            0x53, 0x4d, 0x4b, 0x32, 0x40, 0x01, 0x00, 0x00, 0xc8, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00,
            0x08, 0x00, 0x00, 0x00, 0x08, 0x00, 0x30, 0x08, 0x00, 0x00, 0x0f, 0xff, 0xff, 0xff, 0xde, 0xac,
            0x30, 0x7c, 0x90, 0xe9, 0xde, 0xac, 0x30, 0xd5, 0x76, 0x44, 0xac, 0x0c, 0x89, 0x30, 0xbe, 0xa4,
            0x96, 0xd5, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x96, 0x7c, 0x90, 0x00, 0x00, 0x00, 0x00,
            0x96, 0x7c, 0x90, 0x00, 0x00, 0x00, 0x90, 0xe9, 0xac, 0x30, 0x7c, 0xac, 0x30, 0x00, 0x90, 0xff,
            0xff, 0xde, 0x00, 0x00, 0x00, 0x90, 0xe9, 0xac, 0x30, 0x7c, 0xac, 0x30, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x08, 0x00, 0x30, 0x08,
            0x00, 0x00, 0x0f, 0xff, 0xff, 0xff, 0xde, 0xac, 0x30, 0x7c, 0x90, 0xe9, 0xde, 0xac, 0x30, 0xd5,
            0x76, 0x44, 0xac, 0xde, 0x00, 0x00, 0x00, 0x90, 0xe9, 0xac, 0x30, 0x7c, 0xac, 0x30, 0xff, 0xde,
            0x00, 0x00, 0xe9, 0xac, 0x30, 0x7c, 0xac, 0x30,
        ];
        let source: Source = Arc::new(MemorySource(file.to_vec().into()));
        let mut reader = SmackerReader::open(source, "smk").unwrap();
        while reader.next_packet().is_some() {}
    }
}
