//! Bink container reader (`.bik`, `.bk2`).
//!
//! Reads the Bink header (including 512-byte `SMUS`-wrapped variants), frame offset/keyframe
//! table, video packets (`V_BINK`), and the first audio track (`A_BINK`).

use std::collections::VecDeque;

use dovo_base::io::{self, Source};
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Container reader for Bink 1 (`BIK*`) and Bink 2 (`KB2*`) files.
pub struct BinkReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    offsets: Vec<i64>,
    keyframes: Vec<bool>,
    frame_ns: f64,
    audio_tracks: usize,
    audio_channels: usize,
    audio_rate: usize,
    audio_samples: i64,
    next: usize,
    pending: VecDeque<Packet>,
}

impl BinkReader {
    pub const VIDEO_TRACK: i64 = 1;
    pub const AUDIO_TRACK: i64 = 2;

    /// Returns the byte offset of the Bink header within `head` (0, or after `SMUS` padding blocks).
    pub fn header_offset(head: &[u8]) -> Option<usize> {
        let mut at = 0usize;
        let wrapped = head.len() >= 4 && &head[..4] == b"SMUS";
        loop {
            if at + 36 <= head.len() && Self::is_header(head, at) {
                return Some(at);
            }
            at += 512;
            if !wrapped || at + 36 > head.len() {
                break;
            }
        }
        None
    }

    fn is_header(b: &[u8], at: usize) -> bool {
        let bink1 = b[at] == b'B'
            && b[at + 1] == b'I'
            && b[at + 2] == b'K'
            && b"bfghik".contains(&b[at + 3]);
        let bink2 = b[at] == b'K'
            && b[at + 1] == b'B'
            && b[at + 2] == b'2'
            && b"adfghijk".contains(&b[at + 3]);
        if !(bink1 || bink2) {
            return false;
        }
        let frames = io::u32_le(b, at + 8);
        let w = io::u32_le(b, at + 20);
        let h = io::u32_le(b, at + 24);
        let rate_num = io::u32_le(b, at + 28);
        let rate_den = io::u32_le(b, at + 32);
        frames > 0 && w > 0 && w <= 7680 && h > 0 && h <= 4800 && rate_num > 0 && rate_den > 0
    }

    /// Opens a `.bik` / `.bk2` source, returning `None` if it is not a valid Bink container.
    pub fn open(source: Source, _ext: &str) -> Option<Self> {
        let size = source.size();
        if size < 44 {
            return None;
        }
        let head = source.read(0, size.min(16_384) as usize)?;
        let base = Self::header_offset(&head)?;
        let h = source.read(base as i64, 44)?;
        if h.len() != 44 {
            return None;
        }

        let bink2 = h[0] == b'K';
        let revision = h[3];
        let file_size = io::u32_le(&h, 4) as i64 + 8;
        let frames = io::u32_le(&h, 8) as usize;
        if frames == 0 || frames > 1_000_000 {
            return None;
        }
        let width = io::u32_le(&h, 20) as i64;
        let height = io::u32_le(&h, 24) as i64;
        let rate_num = io::u32_le(&h, 28);
        let rate_den = io::u32_le(&h, 32);
        if rate_num == 0 || rate_den == 0 {
            return None;
        }
        let frame_ns = (rate_den as f64 / rate_num as f64) * 1e9;
        if !frame_ns.is_finite() || frame_ns <= 0.0 {
            return None;
        }
        let audio_tracks = io::u32_le(&h, 40) as usize;
        if audio_tracks > 256 {
            return None;
        }

        let mut at = base as i64 + 44;
        if (!bink2 && revision == b'k') || (bink2 && matches!(revision, b'i' | b'j' | b'k')) {
            at += 4;
        }

        let mut video_private = Vec::with_capacity(8);
        video_private.extend_from_slice(&h[0..4]);
        video_private.extend_from_slice(&h[36..40]);

        let mut tracks = Vec::with_capacity(2);
        tracks.push(Track {
            number: Self::VIDEO_TRACK,
            kind: TrackKind::Video,
            codec_id: "V_BINK".to_string(),
            codec_private: Some(video_private),
            width,
            height,
            default_duration_ns: Some(io::ns(frame_ns)),
            ..Default::default()
        });

        let mut audio_rate = 0usize;
        let mut audio_channels = 1usize;
        if audio_tracks > 0 {
            at += 4 * audio_tracks as i64;
            let info = source.read(at, 4 * audio_tracks)?;
            if info.len() != 4 * audio_tracks {
                return None;
            }
            at += 8 * audio_tracks as i64;
            let rate = io::u16_le(&info, 0) as usize;
            let flags = io::u16_le(&info, 2);
            if rate > 0 {
                let channels = if flags & 0x2000 != 0 { 2usize } else { 1usize };
                // Private data: byte 0 = DCT flag (1) vs RDFT (0);
                // byte 1 = revision letter with bit 7 set for Bink 2.
                let dct_flag = u8::from(flags & 0x1000 != 0);
                let rev_byte = revision | if bink2 { 0x80 } else { 0 };
                tracks.push(Track {
                    number: Self::AUDIO_TRACK,
                    kind: TrackKind::Audio,
                    codec_id: "A_BINK".to_string(),
                    codec_private: Some(vec![dct_flag, rev_byte]),
                    sample_rate: rate as f64,
                    channels: channels as i64,
                    bit_depth: Some(16),
                    ..Default::default()
                });
                audio_rate = rate;
                audio_channels = channels;
            }
        }

        let table = source.read(at, 4 * frames)?;
        if table.len() != 4 * frames {
            return None;
        }
        let mut offsets = Vec::with_capacity(frames + 1);
        let mut keyframes = Vec::with_capacity(frames);
        for i in 0..frames {
            let raw = io::u32_le(&table, 4 * i);
            offsets.push((raw & !1) as i64 + base as i64);
            keyframes.push(i == 0 || (raw & 1) != 0);
        }
        offsets.push(file_size + base as i64);
        for i in 0..frames {
            if offsets[i + 1] <= offsets[i] {
                return None;
            }
        }

        let duration_ns = io::ns(frames as f64 * frame_ns);
        Some(Self {
            source,
            tracks,
            duration_ns,
            offsets,
            keyframes,
            frame_ns,
            audio_tracks,
            audio_channels,
            audio_rate,
            audio_samples: 0,
            next: 0,
            pending: VecDeque::new(),
        })
    }

    fn read_frame(&mut self, i: usize) -> VecDeque<Packet> {
        let mut out = VecDeque::new();
        let diff = self.offsets[i + 1] - self.offsets[i];
        if diff <= 0 || diff >= (1i64 << 28) {
            return out;
        }
        let size = diff as usize;
        let Some(data) = self.source.read(self.offsets[i], size) else {
            return out;
        };
        if data.len() != size {
            return out;
        }
        let mut at = 0usize;
        let pts = io::ns(i as f64 * self.frame_ns);
        let mut audio_packets = Vec::new();
        for t in 0..self.audio_tracks {
            if at + 4 > data.len() {
                return out;
            }
            let chunk = io::u32_le(&data, at) as usize;
            at += 4;
            if chunk > data.len() - at {
                return out;
            }
            if t == 0 && chunk >= 4 && self.tracks.len() > 1 {
                let a_pts = if self.audio_rate > 0 {
                    ((self.audio_samples as i128) * 1_000_000_000 / (self.audio_rate as i128)) as i64
                } else {
                    pts
                };
                let decoded_bytes = io::u32_le(&data, at) as i64;
                self.audio_samples += decoded_bytes / (2 * self.audio_channels as i64);
                audio_packets.push(Packet {
                    track: Self::AUDIO_TRACK,
                    pts_ns: a_pts,
                    duration_ns: None,
                    keyframe: true,
                    data: data[at..at + chunk].to_vec(),
                    ..Default::default()
                });
            }
            at += chunk;
        }
        out.push_back(Packet {
            track: Self::VIDEO_TRACK,
            pts_ns: pts,
            duration_ns: Some(io::ns(self.frame_ns)),
            keyframe: self.keyframes[i],
            data: data[at..].to_vec(),
            ..Default::default()
        });
        for pkt in audio_packets {
            out.push_back(pkt);
        }
        out
    }
}

impl Reader for BinkReader {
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
        if self.keyframes.is_empty() {
            self.next = 0;
            self.pending.clear();
            self.audio_samples = 0;
            return;
        }
        let target = if ns <= 0 {
            0
        } else {
            ((ns as f64 / self.frame_ns) as usize).min(self.keyframes.len() - 1)
        };
        let mut key = 0usize;
        for i in (0..=target).rev() {
            if self.keyframes[i] {
                key = i;
                break;
            }
        }
        self.next = key;
        self.pending.clear();
        self.audio_samples =
            ((key as f64) * self.frame_ns / 1e9 * (self.audio_rate as f64)) as i64;
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending.is_empty() {
            if self.next >= self.keyframes.len() {
                return None;
            }
            let idx = self.next;
            self.next += 1;
            self.pending = self.read_frame(idx);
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
    fn opens_minimal_bink1_file() {
        // 44-byte header + 4-byte offset table (1 frame) + 8 bytes payload = 56 bytes.
        let mut buf = vec![0u8; 56];
        buf[0..4].copy_from_slice(b"BIKi");
        buf[4..8].copy_from_slice(&48u32.to_le_bytes()); // file_size = 56 - 8
        buf[8..12].copy_from_slice(&1u32.to_le_bytes()); // 1 frame
        buf[20..24].copy_from_slice(&320u32.to_le_bytes());
        buf[24..28].copy_from_slice(&240u32.to_le_bytes());
        buf[28..32].copy_from_slice(&30u32.to_le_bytes());
        buf[32..36].copy_from_slice(&1u32.to_le_bytes());
        buf[44..48].copy_from_slice(&49u32.to_le_bytes()); // offset 48 | keyframe bit 1
        buf[48..56].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);

        let source: Source = Arc::new(MemorySource(buf.into()));
        let mut reader = BinkReader::open(source, "bik").unwrap();
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "V_BINK");
        let pkt = reader.next_packet().unwrap();
        assert!(pkt.keyframe);
        assert_eq!(pkt.data, vec![1, 2, 3, 4, 5, 6, 7, 8]);
        assert!(reader.next_packet().is_none());
    }
}
