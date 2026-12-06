//! MagicYUV lossless intra video decoder.
//!
//! Each frame carries a self-describing header (format, dimensions, slice height, interlacing),
//! per-plane slice offsets, and run-length coded Huffman code lengths (canonical codes ordered
//! longest first, then by ascending symbol). Each slice of each plane selects its own predictor
//! (left, gradient, or median, restarting at the slice's first row) or is stored raw; RGB streams
//! store B and R as differences from G at 8 to 14 bits per sample.

use dovo_base::io;
use crate::decoders::video::FieldOrder;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

const MAX_DIMENSION: usize = 16384;
const BIT_PADDING: usize = 16;

#[derive(Clone, Copy)]
struct Format {
    layout: FrameLayout,
    alpha: bool,
    bits: u8,
    rgb: bool,
}

/// Lossless intra decoder for MagicYUV (`MAGY` / `M8*` / `M0*` / `M2*`) streams.
pub struct MagicYuvDecoder;

impl MagicYuvDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        if config.width == 0 || config.height == 0 {
            return None;
        }
        Some(Self)
    }

    fn format(code: u8) -> Option<Format> {
        let yuv444 = FrameLayout::Yuv {
            shift_x: 0,
            shift_y: 0,
        };
        let yuv422 = FrameLayout::Yuv {
            shift_x: 1,
            shift_y: 0,
        };
        let yuv420 = FrameLayout::Yuv {
            shift_x: 1,
            shift_y: 1,
        };
        Some(match code {
            0x65 => Format {
                layout: FrameLayout::Gbr,
                alpha: false,
                bits: 8,
                rgb: true,
            },
            0x66 => Format {
                layout: FrameLayout::Gbr,
                alpha: true,
                bits: 8,
                rgb: true,
            },
            0x67 => Format {
                layout: yuv444,
                alpha: false,
                bits: 8,
                rgb: false,
            },
            0x68 => Format {
                layout: yuv422,
                alpha: false,
                bits: 8,
                rgb: false,
            },
            0x69 => Format {
                layout: yuv420,
                alpha: false,
                bits: 8,
                rgb: false,
            },
            0x6A => Format {
                layout: yuv444,
                alpha: true,
                bits: 8,
                rgb: false,
            },
            0x6B => Format {
                layout: FrameLayout::Gray,
                alpha: false,
                bits: 8,
                rgb: false,
            },
            0x6C => Format {
                layout: yuv422,
                alpha: false,
                bits: 10,
                rgb: false,
            },
            0x76 => Format {
                layout: yuv444,
                alpha: false,
                bits: 10,
                rgb: false,
            },
            0x6D => Format {
                layout: FrameLayout::Gbr,
                alpha: false,
                bits: 10,
                rgb: true,
            },
            0x6E => Format {
                layout: FrameLayout::Gbr,
                alpha: true,
                bits: 10,
                rgb: true,
            },
            0x6F => Format {
                layout: FrameLayout::Gbr,
                alpha: false,
                bits: 12,
                rgb: true,
            },
            0x70 => Format {
                layout: FrameLayout::Gbr,
                alpha: true,
                bits: 12,
                rgb: true,
            },
            0x71 => Format {
                layout: FrameLayout::Gbr,
                alpha: false,
                bits: 14,
                rgb: true,
            },
            0x72 => Format {
                layout: FrameLayout::Gbr,
                alpha: true,
                bits: 14,
                rgb: true,
            },
            0x73 => Format {
                layout: FrameLayout::Gray,
                alpha: false,
                bits: 10,
                rgb: false,
            },
            0x7B => Format {
                layout: yuv420,
                alpha: false,
                bits: 10,
                rgb: false,
            },
            _ => return None,
        })
    }

    /// Parses per-plane code lengths: a byte of length (low 7 bits), with its top bit set a count
    /// byte follows (`repeat count - 1`).
    fn build_tables(
        b: &[u8],
        start: usize,
        end: usize,
        planes: usize,
        symbols: usize,
    ) -> Option<Vec<VlcTable>> {
        let mut out = Vec::with_capacity(planes);
        let mut lengths = vec![0u8; symbols];
        let mut at = start;
        let mut j = 0usize;
        while at < end && out.len() < planes {
            let more = (b[at] & 0x80) != 0;
            let length = b[at] & 0x7F;
            at += 1;
            let mut count = 1usize;
            if more {
                if at >= end {
                    break;
                }
                count += b[at] as usize;
                at += 1;
            }
            if j + count > symbols || length == 0 || length > 32 {
                return None;
            }
            for _ in 0..count {
                lengths[j] = length;
                j += 1;
            }
            if j == symbols {
                // Longest first, ascending symbols within a length; codes count up from zero.
                let mut order: Vec<usize> = (0..symbols).collect();
                order.sort_unstable_by(|&a, &b| {
                    lengths[b].cmp(&lengths[a]).then_with(|| a.cmp(&b))
                });
                let mut codes = vec![0u32; symbols];
                let mut next = 0u64;
                for s in order {
                    let l = lengths[s] as u64;
                    if next >= (1u64 << 32) {
                        return None;
                    }
                    codes[s] = (next >> (32 - l)) as u32;
                    next += 1u64 << (32 - l);
                }
                out.push(VlcTable::new(&codes, &lengths, 12));
                j = 0;
            }
        }
        (out.len() == planes).then_some(out)
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    /// Undoes one slice's prediction in place. Rows before `step` (1 progressive, 2 interlaced)
    /// are left-predicted from zero; subsequent rows reference `step` rows above.
    fn predict(
        p: &mut [u16],
        w: usize,
        h: usize,
        mode: usize,
        interlaced: bool,
        max_val: i32,
        eight: bool,
    ) {
        if !(1..=3).contains(&mode) || h == 0 || w == 0 {
            return;
        }
        let step = if interlaced { 2 } else { 1 };
        let left_row = |row: &mut [u16], start: i32| {
            let mut acc = start;
            for px in row.iter_mut() {
                acc = acc.wrapping_add(*px as i32) & max_val;
                *px = acc as u16;
            }
        };
        for y in 0..step.min(h) {
            left_row(&mut p[y * w..(y + 1) * w], 0);
        }
        if h <= step {
            return;
        }
        match mode {
            1 => {
                for y in step..h {
                    let start = p[(y - step) * w] as i32;
                    left_row(&mut p[y * w..(y + 1) * w], start);
                }
            }
            2 => {
                for y in step..h {
                    let (head, tail) = p.split_at_mut(y * w);
                    let above = &head[(y - step) * w..(y - step + 1) * w];
                    let row = &mut tail[..w];
                    let mut left = (above[0] as i32).wrapping_add(row[0] as i32);
                    row[0] = (left & max_val) as u16;
                    for x in 1..w {
                        left = left
                            .wrapping_add(above[x] as i32)
                            .wrapping_sub(above[x - 1] as i32)
                            .wrapping_add(row[x] as i32);
                        row[x] = (left & max_val) as u16;
                    }
                }
            }
            _ => {
                let mut left = p[step * w] as i32;
                let mut left_top = left;
                for y in step..h {
                    let (head, tail) = p.split_at_mut(y * w);
                    let above = &head[(y - step) * w..(y - step + 1) * w];
                    let row = &mut tail[..w];
                    let mut l = left;
                    let mut lt = left_top;
                    for x in 0..w {
                        let t = above[x] as i32;
                        // 8-bit streams wrap the gradient before the median; deeper ones do not.
                        let grad = l.wrapping_add(t).wrapping_sub(lt);
                        let gradient = if eight { grad & 0xFF } else { grad };
                        l = Self::median(l, t, gradient).wrapping_add(row[x] as i32) & max_val;
                        lt = t;
                        row[x] = l as u16;
                    }
                    left = row[0] as i32;
                    left_top = left;
                }
            }
        }
    }
}

impl FrameCodec for MagicYuvDecoder {
    fn reset_codec(&mut self) {}

    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let b = packet;
        if b.len() < 36 || &b[0..4] != b"MAGY" {
            return None;
        }
        let header_size = io::u32_le(b, 4) as usize;
        if header_size < 32 || header_size >= b.len() || b[8] != 7 {
            return None;
        }
        let format = Self::format(b[9])?;
        let interlaced = (b[12] & 2) != 0;
        let width = io::u32_le(b, 16) as usize;
        let height = io::u32_le(b, 20) as usize;
        if width == 0
            || height == 0
            || width > MAX_DIMENSION
            || height > MAX_DIMENSION
            || io::u32_le(b, 24) as usize != width
        {
            return None;
        }
        let slice_height = io::u32_le(b, 28) as usize;
        let mut frame =
            DecodedFrame::blank(format.layout, width, height, format.bits, format.alpha);
        let plane_count = frame.plane_count();
        let (shift_x, shift_y) = match format.layout {
            FrameLayout::Yuv { shift_x, shift_y } => (shift_x as usize, shift_y as usize),
            _ => (0, 0),
        };
        if slice_height == 0
            || slice_height > height.saturating_add(65536)
            || (slice_height & ((1usize << shift_y) - 1)) != 0
            || (slice_height >> shift_y) <= usize::from(interlaced)
        {
            return None;
        }
        let slice_count = height.div_ceil(slice_height);
        let mut at = 36usize;
        let header_entries = slice_count.checked_mul(plane_count)?.checked_mul(5)?;
        if b.len().saturating_sub(at) <= header_entries {
            return None;
        }

        let mut slices: Vec<Vec<(usize, usize)>> = Vec::with_capacity(plane_count);
        let mut first_offset = 0usize;
        for p in 0..plane_count {
            let mut list = Vec::with_capacity(slice_count);
            let mut offset = io::u32_le(b, at) as usize;
            at += 4;
            if offset >= b.len() - header_size {
                return None;
            }
            if p == 0 {
                first_offset = offset;
            }
            for _ in 0..(slice_count - 1) {
                let next = io::u32_le(b, at) as usize;
                at += 4;
                if next <= offset || next >= b.len() - header_size || next - offset < 2 {
                    return None;
                }
                list.push((offset + header_size, next - offset));
                offset = next;
            }
            let start = offset + header_size;
            if b.len().saturating_sub(start) < 2 {
                return None;
            }
            list.push((start, b.len() - start));
            slices.push(list);
        }

        if at >= b.len() || b[at] as usize != plane_count {
            return None;
        }
        at = at.checked_add(1)?.checked_add(slice_count.checked_mul(plane_count)?)?;
        let table_end = header_size.checked_add(first_offset)?;
        if table_end > b.len() || table_end.saturating_sub(at) < 2 {
            return None;
        }
        let tables = Self::build_tables(b, at, table_end, plane_count, 1usize << format.bits)?;
        let max_value = (1i32 << format.bits) - 1;
        let mut planes: Vec<Vec<u16>> = (0..plane_count)
            .map(|p| vec![0u16; frame.plane_width(p) * frame.plane_height(p)])
            .collect();

        let mut padded = Vec::new();
        for s in 0..slice_count {
            for (p, (plane_slices, plane)) in slices.iter().zip(planes.iter_mut()).enumerate() {
                let (sx, sy) = if p == 1 || p == 2 {
                    (shift_x, shift_y)
                } else {
                    (0, 0)
                };
                let w = (width + (1usize << sx) - 1) >> sx;
                let rows =
                    (slice_height.min(height - s * slice_height) + (1usize << sy) - 1) >> sy;
                let first_row = s * ((slice_height + (1usize << sy) - 1) >> sy);
                let (slice_start, slice_size) = plane_slices[s];
                if slice_start + 2 > b.len() || slice_start + slice_size > b.len() {
                    return None;
                }
                let flags = b[slice_start];
                let predictor = b[slice_start + 1] as usize;
                let base_idx = first_row.checked_mul(w)?;
                let count = rows.checked_mul(w)?;
                let dst = plane.get_mut(base_idx..base_idx + count)?;
                if (flags & 1) != 0 {
                    // Raw samples: bytes at 8 bits, MSB-first fields above.
                    let mut r = BitWindow::new(b, slice_start + 2, slice_start + slice_size);
                    let read_bits = format.bits as usize;
                    for sample in dst.iter_mut() {
                        *sample = r.read(read_bits) as u16;
                    }
                } else {
                    let payload = &b[slice_start + 2..slice_start + slice_size];
                    padded.clear();
                    padded.extend_from_slice(payload);
                    padded.resize(payload.len() + BIT_PADDING, 0);
                    let mut r = BitReader::new(&padded, payload.len());
                    for sample in dst.iter_mut() {
                        if r.bits_left() <= 0 {
                            break;
                        }
                        *sample = r.vlc(&tables[p]).max(0) as u16;
                    }
                }
                Self::predict(
                    dst,
                    w,
                    rows,
                    predictor,
                    interlaced,
                    max_value,
                    format.bits == 8,
                );
            }
        }

        if format.rgb {
            // Stored B, G, R(, A): B and R are differences from G; output expects G, B, R(, A).
            let max_u32 = max_value as u32;
            let (p0, rest) = planes.split_at_mut(1);
            let (p1, p2_rest) = rest.split_at_mut(1);
            for ((b_px, &g_px), r_px) in p0[0]
                .iter_mut()
                .zip(p1[0].iter())
                .zip(p2_rest[0].iter_mut())
            {
                let g = g_px as u32;
                *b_px = ((*b_px as u32 + g) & max_u32) as u16;
                *r_px = ((*r_px as u32 + g) & max_u32) as u16;
            }
            planes.swap(0, 1);
        }
        if format.bits == 8 {
            frame.planes8 = planes
                .into_iter()
                .map(|pl| pl.into_iter().map(|v| v as u8).collect())
                .collect();
        } else {
            frame.planes16 = planes;
        }
        if interlaced {
            frame.field_order = FieldOrder::TopFirst;
        }
        Some(frame)
    }
}

/// MSB-first bit fields over a byte range (zeros past the end).
struct BitWindow<'a> {
    bytes: &'a [u8],
    end: usize,
    bit: usize,
}

impl<'a> BitWindow<'a> {
    fn new(bytes: &'a [u8], start: usize, end: usize) -> Self {
        Self {
            bytes,
            end: end.min(bytes.len()),
            bit: start * 8,
        }
    }

    fn read(&mut self, n: usize) -> usize {
        let mut v = 0usize;
        for _ in 0..n {
            let byte = self.bit >> 3;
            let b = if byte < self.end {
                ((self.bytes[byte] >> (7 - (self.bit & 7))) & 1) as usize
            } else {
                0
            };
            v = (v << 1) | b;
            self.bit += 1;
        }
        v
    }
}

/// Big-endian bit reader over a zero-padded slice (`payload_len + BIT_PADDING` bytes).
struct BitReader<'a> {
    bytes: &'a [u8],
    count: usize,
    position: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8], count: usize) -> Self {
        Self {
            bytes,
            count,
            position: 0,
        }
    }

    #[inline]
    fn bits_left(&self) -> isize {
        (self.count * 8) as isize - self.position as isize
    }

    #[inline]
    fn window(&self) -> u64 {
        let byte = (self.position >> 3).min(self.count);
        let raw = u64::from_be_bytes(self.bytes[byte..byte + 8].try_into().unwrap_or([0; 8]));
        raw << (self.position & 7)
    }

    #[inline]
    fn peek(&self, n: usize) -> usize {
        (self.window() >> (64 - n)) as usize
    }

    #[inline]
    fn vlc(&mut self, table: &VlcTable) -> i32 {
        let mut bits = table.root_bits;
        let mut index = self.peek(bits);
        let mut entry = table.entries[index];
        while entry < 0 {
            self.position += bits;
            bits = ((entry >> 24) & 0x7F) as usize;
            index = ((entry & 0x00FF_FFFF) as usize) + self.peek(bits);
            entry = table.entries[index];
        }
        let length = (entry & 0xFF) as usize;
        if length == 0 {
            return -1;
        }
        self.position += length;
        entry >> 8
    }
}

/// Multi-level prefix-code lookup table.
struct VlcTable {
    root_bits: usize,
    entries: Vec<i32>,
}

impl VlcTable {
    fn new(codes: &[u32], lengths: &[u8], root_bits: usize) -> Self {
        let mut list = Vec::new();
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                list.push((code, len as usize, i));
            }
        }
        let mut entries = Vec::new();
        Self::build(&list, 0, 0, root_bits, &mut entries);
        Self { root_bits, entries }
    }

    fn build(
        codes: &[(u32, usize, usize)],
        prefix: u32,
        prefix_len: usize,
        bits: usize,
        table: &mut Vec<i32>,
    ) {
        let start = table.len();
        table.resize(start + (1usize << bits), 0);
        let mut longer: std::collections::BTreeMap<usize, Vec<(u32, usize, usize)>> =
            std::collections::BTreeMap::new();
        for &(code, length, symbol) in codes {
            let Some(rest) = length.checked_sub(prefix_len) else {
                continue;
            };
            if rest == 0 {
                continue;
            }
            if prefix_len > 0 && (code >> rest) != prefix {
                continue;
            }
            let tail = if rest >= 32 {
                code
            } else {
                code & ((1u32 << rest) - 1)
            };
            if rest <= bits {
                let first = (tail as usize) << (bits - rest);
                let value = ((symbol as i32) << 8) | (rest as i32);
                for k in 0..(1usize << (bits - rest)) {
                    if table[start + first + k] == 0 {
                        table[start + first + k] = value;
                    }
                }
            } else {
                let slot = (tail >> (rest - bits)) as usize;
                longer.entry(slot).or_default().push((code, length, symbol));
            }
        }
        for (slot, group) in longer {
            let sub_prefix_len = prefix_len + bits;
            let max_rest = group
                .iter()
                .map(|c| c.1.saturating_sub(sub_prefix_len))
                .max()
                .unwrap_or(1)
                .max(1);
            let sub_bits = max_rest.min(bits.max(6));
            let sub_prefix = if prefix_len > 0 {
                (prefix << bits) | (slot as u32)
            } else {
                slot as u32
            };
            let offset = table.len();
            Self::build(&group, sub_prefix, sub_prefix_len, sub_bits, table);
            table[start + slot] =
                (0x8000_0000u32 | ((sub_bits as u32) << 24) | (offset as u32)) as i32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::VideoColour;
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config(width: usize, height: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::MagicYuv,
            tag: "MAGY".to_string(),
            width,
            height,
            bit_count: 24,
            extra: Vec::new(),
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn open_and_reject_invalid_dimensions() {
        assert!(MagicYuvDecoder::new(&test_config(0, 16)).is_none());
        assert!(MagicYuvDecoder::new(&test_config(16, 0)).is_none());
        assert!(MagicYuvDecoder::new(&test_config(64, 64)).is_some());
    }

    #[test]
    fn empty_and_truncated_packets_return_none() {
        let mut dec = MagicYuvDecoder::new(&test_config(16, 16)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(b"MAGY", true).is_none());
        let mut partial = vec![0u8; 40];
        partial[0..4].copy_from_slice(b"MAGY");
        partial[4..8].copy_from_slice(&32u32.to_le_bytes());
        partial[8] = 7;
        partial[9] = 0x65;
        assert!(dec.decode_frame(&partial, true).is_none());
    }
}
