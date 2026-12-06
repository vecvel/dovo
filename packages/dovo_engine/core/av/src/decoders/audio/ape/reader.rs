//! Monkey's Audio (`.ape`) file reader supporting pre-3.98 and 3.98+ layouts,
//! leading ID3v2 tags, 32-bit seek tables (with >4 GiB wrap tracking), pre-3.81
//! per-frame start-bit tables, and direct frame seeking.

use dovo_base::io::{self, Source};
use super::decoder::MAX_BLOCKS;
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Stream configuration stored in `Track::codec_private` for `"A_APE"`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ApeStreamInfo {
    pub version: u16,
    /// Compression level: 1000 (fast) .. 5000 (insane).
    pub level: u16,
    pub flags: u16,
    pub channels: u16,
    pub bits: u16,
    pub blocks_per_frame: u32,
    pub sample_rate: u32,
}

impl ApeStreamInfo {
    pub const BYTE_COUNT: usize = 18;

    /// Parses our 18-byte `codec_private` layout, or the 6-byte `(version, level, flags)` triple
    /// stored by external muxers (taking channels, bit depth, and rate from `track`).
    pub fn from_track(track: &Track) -> Option<Self> {
        let c = track.codec_private.as_deref()?;
        if c.len() < 6 {
            return None;
        }
        let version = io::u16_le(c, 0);
        let level = io::u16_le(c, 2);
        let flags = io::u16_le(c, 4);
        if c.len() >= Self::BYTE_COUNT {
            Some(Self {
                version,
                level,
                flags,
                channels: io::u16_le(c, 6),
                bits: io::u16_le(c, 8),
                blocks_per_frame: io::u32_le(c, 10),
                sample_rate: io::u32_le(c, 14),
            })
        } else {
            if track.channels <= 0 || !track.sample_rate.is_finite() || track.sample_rate <= 0.0 {
                return None;
            }
            let channels = u16::try_from(track.channels).ok()?;
            let bits = match track.bit_depth {
                Some(b) => u16::try_from(b).ok()?,
                None if (flags & 1) != 0 => 8,
                None if (flags & 8) != 0 => 24,
                None => 16,
            };
            let sample_rate = track.sample_rate.clamp(0.0, u32::MAX as f64) as u32;
            Some(Self {
                version,
                level,
                flags,
                channels,
                bits,
                blocks_per_frame: 0,
                sample_rate,
            })
        }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(Self::BYTE_COUNT);
        out.extend_from_slice(&self.version.to_le_bytes());
        out.extend_from_slice(&self.level.to_le_bytes());
        out.extend_from_slice(&self.flags.to_le_bytes());
        out.extend_from_slice(&self.channels.to_le_bytes());
        out.extend_from_slice(&self.bits.to_le_bytes());
        out.extend_from_slice(&self.blocks_per_frame.to_le_bytes());
        out.extend_from_slice(&self.sample_rate.to_le_bytes());
        out
    }

    /// Whether the software decoder supports this stream: versions 3.80–3.99, the five standard
    /// levels (insane from 3.93), mono or stereo, and 8/16/24-bit PCM.
    pub fn is_decodable(&self) -> bool {
        (ApeFileHeader::FIRST_VERSION..=ApeFileHeader::LAST_VERSION).contains(&self.version)
            && self.level.is_multiple_of(1000)
            && (1000..=5000).contains(&self.level)
            && (self.version >= 3930 || self.level < 5000)
            && (1..=2).contains(&self.channels)
            && matches!(self.bits, 8 | 16 | 24)
            && self.sample_rate > 0
    }
}

/// Parsed Monkey's Audio file header from either the pre-3.98 or 3.98+ layout.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ApeFileHeader {
    pub version: u16,
    pub level: u16,
    pub flags: u16,
    pub channels: u16,
    pub bits: u16,
    pub sample_rate: u32,
    pub blocks_per_frame: u32,
    pub final_blocks: u32,
    pub frames: u32,
    pub descriptor_bytes: usize,
    pub header_bytes: usize,
    pub seek_table_bytes: usize,
    pub wav_header_bytes: usize,
    pub wav_tail_bytes: usize,
}

impl ApeFileHeader {
    pub const FIRST_VERSION: u16 = 3800;
    pub const LAST_VERSION: u16 = 3990;

    pub fn is_magic(b: &[u8]) -> bool {
        b.len() >= 6
            && &b[0..4] == b"MAC "
            && (Self::FIRST_VERSION..=Self::LAST_VERSION).contains(&io::u16_le(b, 4))
    }

    /// Parses the header beginning with `"MAC "` at byte 0 of `b`.
    pub fn parse(b: &[u8]) -> Option<Self> {
        if !Self::is_magic(b) {
            return None;
        }
        let version = io::u16_le(b, 4);
        let (
            level,
            flags,
            channels,
            bits,
            sample_rate,
            blocks_per_frame,
            final_blocks,
            frames,
            descriptor_bytes,
            header_bytes,
            seek_table_bytes,
            wav_header_bytes,
            wav_tail_bytes,
        ) = if version >= 3980 {
            if b.len() < 56 {
                return None;
            }
            let descriptor_bytes = io::u32_le(b, 8) as usize;
            let header_bytes = io::u32_le(b, 12) as usize;
            let seek_table_bytes = io::u32_le(b, 16) as usize;
            let wav_header_bytes = io::u32_le(b, 20) as usize;
            let wav_tail_bytes = io::u32_le(b, 32) as usize;
            let h = descriptor_bytes;
            if h < 52 || header_bytes < 24 || h.checked_add(24).is_none_or(|end| end > b.len()) {
                return None;
            }
            let level = io::u16_le(b, h);
            let flags = io::u16_le(b, h + 2);
            let blocks_per_frame = io::u32_le(b, h + 4);
            let final_blocks = io::u32_le(b, h + 8);
            let frames = io::u32_le(b, h + 12);
            let bits = io::u16_le(b, h + 16);
            let channels = io::u16_le(b, h + 18);
            let sample_rate = io::u32_le(b, h + 20);
            (
                level,
                flags,
                channels,
                bits,
                sample_rate,
                blocks_per_frame,
                final_blocks,
                frames,
                descriptor_bytes,
                header_bytes,
                seek_table_bytes,
                wav_header_bytes,
                wav_tail_bytes,
            )
        } else {
            if b.len() < 40 {
                return None;
            }
            let level = io::u16_le(b, 6);
            let flags = io::u16_le(b, 8);
            let channels = io::u16_le(b, 10);
            let sample_rate = io::u32_le(b, 12);
            let wav_header_bytes = io::u32_le(b, 16) as usize;
            let wav_tail_bytes = io::u32_le(b, 20) as usize;
            let frames = io::u32_le(b, 24);
            let final_blocks = io::u32_le(b, 28);
            let mut header_bytes = 32usize;
            if (flags & 4) != 0 {
                header_bytes += 4; // peak level
            }
            let seek_table_bytes = if (flags & 16) != 0 {
                let bytes = (io::u32_le(b, header_bytes) as usize).checked_mul(4)?;
                header_bytes += 4;
                bytes
            } else {
                (frames as usize).checked_mul(4)?
            };
            let bits = if (flags & 1) != 0 {
                8
            } else if (flags & 8) != 0 {
                24
            } else {
                16
            };
            let blocks_per_frame = if version >= 3950 {
                73728 * 4
            } else if version >= 3900 || (version >= 3800 && level >= 4000) {
                73728
            } else {
                9216
            };
            (
                level,
                flags,
                channels,
                bits,
                sample_rate,
                blocks_per_frame,
                final_blocks,
                frames,
                0,
                header_bytes,
                seek_table_bytes,
                wav_header_bytes,
                wav_tail_bytes,
            )
        };

        if frames == 0
            || frames >= (1 << 22)
            || seek_table_bytes / 4 < frames as usize
            || blocks_per_frame == 0
            || (blocks_per_frame as usize) > MAX_BLOCKS
            || final_blocks > blocks_per_frame
            || channels == 0
            || sample_rate == 0
            || sample_rate > 1_000_000
        {
            return None;
        }

        Some(Self {
            version,
            level,
            flags,
            channels,
            bits,
            sample_rate,
            blocks_per_frame,
            final_blocks,
            frames,
            descriptor_bytes,
            header_bytes,
            seek_table_bytes,
            wav_header_bytes,
            wav_tail_bytes,
        })
    }

    /// Byte offset of the seek table relative to the `"MAC "` magic.
    pub fn seek_table_offset(&self) -> i64 {
        if self.version >= 3980 {
            self.descriptor_bytes as i64 + self.header_bytes as i64
        } else {
            self.header_bytes as i64
                + if (self.flags & 32) != 0 {
                    0
                } else {
                    self.wav_header_bytes as i64
                }
        }
    }

    /// Byte offset of the first frame relative to the `"MAC "` magic.
    pub fn first_frame_offset(&self) -> i64 {
        self.descriptor_bytes as i64
            + self.header_bytes as i64
            + self.seek_table_bytes as i64
            + self.wav_header_bytes as i64
            + if self.version < 3810 {
                self.frames as i64
            } else {
                0
            }
    }
}

#[derive(Clone, Copy)]
struct FrameEntry {
    offset: i64,
    size: usize,
    sample: i64,
    blocks: u32,
    start_bit: u32,
}

/// Standalone Monkey's Audio (`.ape`) file reader.
pub struct ApeReader {
    source: Source,
    tracks: [Track; 1],
    entries: Vec<FrameEntry>,
    total_samples: i64,
    rate: f64,
    duration_ns: i64,
    next: usize,
}

impl ApeReader {
    pub fn open(source: Source, _ext: &str) -> Option<Self> {
        let file_size = source.size();
        if file_size <= 8 {
            return None;
        }
        let start = skip_id3v2(&source);
        let head_len = (file_size - start).clamp(0, 4096) as usize;
        let head = source.read(start, head_len)?;
        let header = ApeFileHeader::parse(&head)?;
        let n = header.frames as usize;
        let table_start = io::add(start, header.seek_table_offset());
        let table = source.read(table_start, n.checked_mul(4)?)?;

        // Before 3.81, one byte per frame follows the seek table giving the start bit (0–31).
        let start_bits = if header.version < 3810 {
            source.read(io::add(table_start, header.seek_table_bytes as i64), n)?
        } else {
            Vec::new()
        };

        // Absolute frame offsets; 32-bit wrap indicates crossing a 4 GiB boundary.
        let mut positions = vec![0i64; n];
        positions[0] = io::add(start, header.first_frame_offset());
        let mut carry = 0i64;
        for (i, pos) in positions.iter_mut().enumerate().skip(1) {
            let raw = io::u32_le(&table, i * 4) as i64;
            let prev = io::u32_le(&table, (i - 1) * 4) as i64;
            if raw < prev {
                carry += 1i64 << 32;
            }
            *pos = io::add(start, io::add(raw, carry));
        }

        // Frame slices aligned to whole 32-bit words from `positions[0]`.
        let mut offsets = vec![0i64; n];
        let mut sizes = vec![0i64; n];
        let mut first_bits = vec![0u32; n];
        for i in 0..n {
            let skip = (positions[i] - positions[0]) & 3;
            offsets[i] = positions[i] - skip;
            let length = if i + 1 < n {
                positions[i + 1] - positions[i]
            } else {
                let mut rem = file_size - header.wav_tail_bytes as i64 - positions[i];
                rem -= rem & 3;
                if rem <= 0 {
                    header.final_blocks as i64 * 8
                } else {
                    rem
                }
            };
            sizes[i] = length.saturating_add(skip + 3) & !3;
            first_bits[i] = (skip as u32) * 8;
            if !start_bits.is_empty() {
                first_bits[i] += start_bits[i] as u32;
                if i > 0 && start_bits[i] != 0 {
                    sizes[i - 1] = sizes[i - 1].saturating_add(4);
                }
            }
        }

        let mut entries = Vec::with_capacity(n);
        for i in 0..n {
            let count = if i == n - 1 {
                header.final_blocks
            } else {
                header.blocks_per_frame
            };
            if count == 0
                || offsets[i] < 0
                || offsets[i] >= file_size
                || sizes[i] <= 0
                || sizes[i] >= (1 << 28)
            {
                continue;
            }
            let size = sizes[i].min(file_size - offsets[i]) as usize;
            entries.push(FrameEntry {
                offset: offsets[i],
                size,
                sample: (i as i64) * (header.blocks_per_frame as i64),
                blocks: count,
                start_bit: first_bits[i],
            });
        }
        let last = *entries.last()?;

        let info = ApeStreamInfo {
            version: header.version,
            level: header.level,
            flags: header.flags,
            channels: header.channels,
            bits: header.bits,
            blocks_per_frame: header.blocks_per_frame,
            sample_rate: header.sample_rate,
        };
        let rate = header.sample_rate as f64;
        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_APE".to_string(),
            codec_private: Some(info.to_bytes()),
            sample_rate: rate,
            channels: header.channels as i64,
            bit_depth: Some(header.bits as i64),
            ..Default::default()
        };
        let total_samples = last.sample + last.blocks as i64;
        let duration_ns = if rate > 0.0 {
            io::ns(total_samples as f64 / rate * 1e9)
        } else {
            0
        };

        Some(Self {
            source,
            tracks: [track],
            entries,
            total_samples,
            rate,
            duration_ns,
            next: 0,
        })
    }

    #[inline]
    fn sample_ns(&self, sample: i64) -> i64 {
        io::ns((sample as f64 / self.rate * 1e9).round())
    }
}

impl Reader for ApeReader {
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
        let target = (ns.max(0) as f64 / 1e9 * self.rate) as i64;
        let mut lo = 0usize;
        let mut hi = self.entries.len() - 1;
        while lo < hi {
            let mid = (lo + hi).div_ceil(2);
            if self.entries[mid].sample <= target {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        self.next = lo;
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.next < self.entries.len() {
            let index = self.next;
            let e = self.entries[index];
            self.next += 1;
            if e.size == 0 {
                continue;
            }
            let Some(raw) = self.source.read(e.offset, e.size) else {
                continue;
            };
            let mut data = Vec::with_capacity(raw.len() + 8);
            data.extend_from_slice(&e.blocks.to_le_bytes());
            data.extend_from_slice(&e.start_bit.to_le_bytes());
            data.extend_from_slice(&raw);
            let end_sample = if index + 1 < self.entries.len() {
                self.entries[index + 1].sample
            } else {
                self.total_samples
            };
            let pts_ns = self.sample_ns(e.sample);
            let duration_ns = self.sample_ns(end_sample) - pts_ns;
            return Some(Packet {
                track: self.tracks[0].number,
                pts_ns,
                duration_ns: Some(duration_ns),
                keyframe: true,
                data,
                ..Default::default()
            });
        }
        None
    }
}

/// Skips one or more leading ID3v2 tags at the start of an audio file.
fn skip_id3v2(source: &Source) -> i64 {
    let mut start = 0i64;
    let file_size = source.size();
    while let Some(head) = source.read(start, 10) {
        if head.len() < 10
            || head[0] != b'I'
            || head[1] != b'D'
            || head[2] != b'3'
            || head[3] < 2
            || head[3] >= 5
            || (head[6] & 0x80) != 0
            || (head[7] & 0x80) != 0
            || (head[8] & 0x80) != 0
            || (head[9] & 0x80) != 0
        {
            break;
        }
        let body = ((head[6] as i64) << 21)
            | ((head[7] as i64) << 14)
            | ((head[8] as i64) << 7)
            | (head[9] as i64);
        let tag_size = 10 + body + if (head[5] & 0x10) != 0 { 10 } else { 0 };
        if tag_size <= 0 || start + tag_size > file_size {
            break;
        }
        start += tag_size;
    }
    start
}
