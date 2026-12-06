//! Raw `.amr` (`#!AMR\n`, `#!AMR_MC1.0\n`) and `.awb` (`#!AMR-WB\n`, `#!AMR-WB_MC1.0\n`)
//! storage format framing and container reader (3GPP TS 26.101 / TS 26.201, RFC 4867 section 5).

use dovo_base::io::{self, Source};
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Codec private prefix attached to multichannel AMR storage file tracks (followed by channel count).
pub const MULTICHANNEL_TAG: &[u8] = b"AMR_MC";

/// Bytes of an AMR-NB storage frame (TOC byte included) indexed by 4-bit frame type.
pub const NARROWBAND_SIZE: [usize; 16] = [13, 14, 16, 18, 20, 21, 27, 32, 6, 1, 1, 1, 1, 1, 1, 1];

/// Bytes of an AMR-WB storage frame (TOC byte included) indexed by 4-bit frame type.
pub const WIDEBAND_SIZE: [usize; 16] = [18, 24, 33, 37, 41, 47, 51, 59, 61, 6, 1, 1, 1, 1, 1, 1];

/// Payload bit counts for AMR-NB frame types (modes 0..7 and SID 8).
pub const NARROWBAND_BITS: [usize; 9] = [95, 103, 118, 134, 148, 159, 204, 244, 39];

/// Payload bit counts for AMR-WB frame types (modes 0..8 and SID 9).
pub const WIDEBAND_BITS: [usize; 10] = [132, 177, 253, 285, 317, 365, 397, 461, 477, 40];

/// Total byte length (TOC + payload) of one storage frame.
#[inline]
pub fn frame_size(toc: u8, wideband: bool) -> usize {
    let ft = ((toc >> 3) & 0x0F) as usize;
    if wideband { WIDEBAND_SIZE[ft] } else { NARROWBAND_SIZE[ft] }
}

/// Parsed AMR / AMR-WB storage file header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AmrHeader {
    pub wideband: bool,
    pub channels: usize,
    pub size: usize,
}

/// Sniffs and parses the storage magic line of a raw AMR or AMR-WB file.
pub fn parse_header(b: &[u8]) -> Option<AmrHeader> {
    if b.starts_with(b"#!AMR\n") {
        return Some(AmrHeader { wideband: false, channels: 1, size: 6 });
    }
    if b.starts_with(b"#!AMR-WB\n") {
        return Some(AmrHeader { wideband: true, channels: 1, size: 9 });
    }
    for (magic, wideband) in [(b"#!AMR_MC1.0\n".as_slice(), false), (b"#!AMR-WB_MC1.0\n".as_slice(), true)] {
        if b.starts_with(magic) {
            let at = magic.len();
            if b.len() < at + 4 {
                return None;
            }
            let channels = (b[at + 3] & 0x0F) as usize;
            if channels == 0 || channels > 8 {
                return None;
            }
            return Some(AmrHeader { wideband, channels, size: at + 4 });
        }
    }
    None
}

#[derive(Clone, Copy, Debug)]
struct FrameEntry {
    offset: i64,
    size: usize,
    sample: i64,
}

/// Container reader for standalone `.amr` and `.awb` storage files.
pub struct AmrFileReader {
    source: Source,
    tracks: [Track; 1],
    entries: Vec<FrameEntry>,
    total_samples: i64,
    sample_rate: f64,
    duration_ns: i64,
    next: usize,
}

impl AmrFileReader {
    pub fn open(source: Source) -> Option<Self> {
        let file_size = source.size();
        if file_size <= 6 {
            return None;
        }
        let start = skip_id3v2(&source, file_size);
        let end = trim_trailing_tags(&source, start, file_size);
        if end <= start + 6 {
            return None;
        }
        let head_len = (end - start).min(20) as usize;
        let head = source.read(start, head_len)?;
        let header = parse_header(&head)?;

        let samples_per_frame: i64 = if header.wideband { 320 } else { 160 };
        let mut entries = Vec::new();
        let mut offset = start + header.size as i64;
        let mut chunk = Vec::new();
        let mut chunk_start = offset;

        'scan: while offset < end {
            let mut block_size: i64 = 0;
            for _ in 0..header.channels {
                let pos = offset + block_size;
                if pos >= end {
                    break 'scan;
                }
                if pos < chunk_start || pos >= chunk_start + chunk.len() as i64 {
                    let len = (end - pos).min(1 << 16) as usize;
                    if len == 0 {
                        break 'scan;
                    }
                    let Some(data) = source.read(pos, len) else {
                        break 'scan;
                    };
                    chunk = data;
                    chunk_start = pos;
                }
                let toc = chunk[(pos - chunk_start) as usize];
                block_size += frame_size(toc, header.wideband) as i64;
            }
            if offset + block_size > end {
                break;
            }
            entries.push(FrameEntry {
                offset,
                size: block_size as usize,
                sample: entries.len() as i64 * samples_per_frame,
            });
            offset += block_size;
        }

        if entries.is_empty() {
            return None;
        }

        let sample_rate = if header.wideband { 16_000.0 } else { 8_000.0 };
        let total_samples = entries.len() as i64 * samples_per_frame;
        let duration_ns = ((total_samples as f64 / sample_rate) * 1e9) as i64;

        let codec_private = if header.channels > 1 {
            let mut tag = Vec::with_capacity(MULTICHANNEL_TAG.len() + 1);
            tag.extend_from_slice(MULTICHANNEL_TAG);
            tag.push(header.channels as u8);
            Some(tag)
        } else {
            None
        };

        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: if header.wideband { "A_AMR/WB" } else { "A_AMR/NB" }.to_string(),
            codec_private,
            sample_rate,
            channels: header.channels as i64,
            bit_depth: Some(16),
            default_duration_ns: Some(20_000_000),
            ..Track::default()
        };

        Some(Self {
            source,
            tracks: [track],
            entries,
            total_samples,
            sample_rate,
            duration_ns,
            next: 0,
        })
    }

    #[inline]
    fn sample_to_ns(&self, sample: i64) -> i64 {
        ((sample as f64 / self.sample_rate) * 1e9).round() as i64
    }
}

impl Reader for AmrFileReader {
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
        if self.entries.is_empty() || self.sample_rate <= 0.0 {
            return;
        }
        let target = ((ns.max(0) as f64) / 1e9 * self.sample_rate) as i64;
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
            let idx = self.next;
            let entry = self.entries[idx];
            self.next += 1;
            if entry.size == 0 {
                continue;
            }
            let Some(data) = self.source.read(entry.offset, entry.size) else {
                continue;
            };
            let end_sample = if idx + 1 < self.entries.len() {
                self.entries[idx + 1].sample
            } else {
                self.total_samples
            };
            let pts_ns = self.sample_to_ns(entry.sample);
            let end_ns = self.sample_to_ns(end_sample);
            return Some(Packet {
                track: self.tracks[0].number,
                pts_ns,
                duration_ns: Some(end_ns - pts_ns),
                keyframe: true,
                data,
                ..Packet::default()
            });
        }
        None
    }
}

/// Opens a raw `.amr` / `.awb` storage file reader if `source` starts with an AMR magic header.
pub fn open_reader(source: Source, _ext: &str) -> Option<Box<dyn Reader>> {
    AmrFileReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>)
}

fn skip_id3v2(source: &Source, file_size: i64) -> i64 {
    let mut start = 0i64;
    while start + 10 <= file_size {
        let Some(head) = source.read(start, 10) else {
            break;
        };
        if &head[0..3] != b"ID3"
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
        let size = 10 + body + if head[5] & 0x10 != 0 { 10 } else { 0 };
        if size <= 0 || io::add(start, size) > file_size {
            break;
        }
        start = io::add(start, size);
    }
    start
}

fn trim_trailing_tags(source: &Source, start: i64, file_size: i64) -> i64 {
    let mut end = file_size;
    if end >= start + 128
        && let Some(tag) = source.read(end - 128, 3)
        && tag.as_slice() == b"TAG"
    {
        end -= 128;
    }
    if end >= start + 32
        && let Some(footer) = source.read(end - 32, 32)
        && &footer[0..8] == b"APETAGEX"
    {
        let version = io::u32_le(&footer, 8);
        let size = io::u32_le(&footer, 12) as i64;
        let flags = io::u32_le(&footer, 20);
        let has_header = version >= 2000 && (flags & (1 << 31)) != 0;
        let total = size + if has_header { 32 } else { 0 };
        if size >= 32 && total <= end - start {
            end -= total;
        }
    }
    end.max(start)
}
