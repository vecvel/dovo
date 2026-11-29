//! Sorenson Video 1 (`SVQ1` / `SVQI`) decoder.
//!
//! Hierarchical multistage vector quantizer over 4:1:0 planar Y'CbCr. Each 16×16 block is split
//! recursively (`16×16`, `16×8`, `8×8`, `8×4`, `4×4`, `4×2`) according to split bits; each leaf
//! receives a mean and up to six stages of 16-entry codebook vectors, summed with packed
//! four-sample saturation. Inter frames code each block as a skip, an intra block, or a half-pel
//! motion-compensated copy (one vector or four) plus a residual vector tree.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::tables::{
    SVQ1_BLOCK_TYPE_CODES, SVQ1_INTER_CODEBOOK4X2, SVQ1_INTER_CODEBOOK4X4, SVQ1_INTER_CODEBOOK8X4,
    SVQ1_INTER_CODEBOOK8X8, SVQ1_INTER_MEAN_CODES, SVQ1_INTER_STAGE_CODES, SVQ1_INTRA_CODEBOOK4X2,
    SVQ1_INTRA_CODEBOOK4X4, SVQ1_INTRA_CODEBOOK8X4, SVQ1_INTRA_CODEBOOK8X8, SVQ1_INTRA_MEAN_CODES,
    SVQ1_INTRA_STAGE_CODES,
};

const BIT_PADDING: usize = 16;

const PRESET_SIZES: [(usize, usize); 7] = [
    (160, 120),
    (128, 96),
    (176, 144),
    (352, 288),
    (704, 576),
    (240, 180),
    (320, 240),
];

/// Motion vector magnitude VLC codes (H.263 motion code lengths); a trailing sign bit follows
/// non-zero magnitudes.
const MOTION_CODES: [(u32, u8); 33] = [
    (1, 1),
    (1, 2),
    (1, 3),
    (1, 4),
    (3, 6),
    (5, 7),
    (4, 7),
    (3, 7),
    (11, 9),
    (10, 9),
    (9, 9),
    (17, 10),
    (16, 10),
    (15, 10),
    (14, 10),
    (13, 10),
    (12, 10),
    (11, 10),
    (10, 10),
    (9, 10),
    (8, 10),
    (7, 10),
    (6, 10),
    (5, 10),
    (4, 10),
    (7, 11),
    (6, 11),
    (5, 11),
    (4, 11),
    (3, 11),
    (2, 11),
    (3, 12),
    (2, 12),
];

const INTRA_BOOKS: [&[i8]; 4] = [
    &SVQ1_INTRA_CODEBOOK4X2,
    &SVQ1_INTRA_CODEBOOK4X4,
    &SVQ1_INTRA_CODEBOOK8X4,
    &SVQ1_INTRA_CODEBOOK8X8,
];

const INTER_BOOKS: [&[i8]; 4] = [
    &SVQ1_INTER_CODEBOOK4X2,
    &SVQ1_INTER_CODEBOOK4X4,
    &SVQ1_INTER_CODEBOOK8X4,
    &SVQ1_INTER_CODEBOOK8X8,
];

/// Big-endian bit reader over a zero-padded packet slice.
#[derive(Clone, Copy)]
struct BitReader<'a> {
    bytes: &'a [u8],
    end_bit: usize,
    position: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8], payload_len: usize) -> Self {
        Self {
            bytes,
            end_bit: payload_len * 8,
            position: 0,
        }
    }

    #[inline]
    fn bits_left(&self) -> isize {
        self.end_bit as isize - self.position as isize
    }

    #[inline]
    fn peek(&self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let byte = self.position >> 3;
        if byte >= self.bytes.len() || byte >= (self.end_bit >> 3) + 8 {
            return 0;
        }
        let mut raw = [0u8; 8];
        let avail = (self.bytes.len() - byte).min(8);
        raw[..avail].copy_from_slice(&self.bytes[byte..byte + avail]);
        let word = u64::from_be_bytes(raw);
        ((word << (self.position & 7)) >> (64 - n)) as u32
    }

    #[inline]
    fn skip(&mut self, n: usize) {
        self.position = self.position.saturating_add(n);
    }

    #[inline]
    fn read(&mut self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n);
        self.position = self.position.saturating_add(n);
        v
    }

    #[inline]
    fn bit(&mut self) -> u32 {
        let byte = (self.position >> 3).min(self.bytes.len().saturating_sub(1));
        let v = ((self.bytes[byte] >> (7 - (self.position & 7))) & 1) as u32;
        self.position = self.position.saturating_add(1);
        v
    }
}

#[derive(Clone, Copy, Default)]
struct VlcEntry {
    value: i32,
    length: u8,
    sub_bits: u8,
}

struct VlcTable {
    entries: Vec<VlcEntry>,
    root_bits: usize,
}

impl VlcTable {
    fn from_pairs(pairs: &[u16], from: usize, count: usize, root_bits: usize) -> Self {
        let mut list = Vec::with_capacity(count);
        for i in 0..count {
            let code = pairs[2 * (from + i)] as u32;
            let len = pairs[2 * (from + i) + 1] as usize;
            if len > 0 {
                list.push((code, len, i as i32));
            }
        }
        let mut table = Self {
            entries: Vec::new(),
            root_bits,
        };
        table.build(&list, root_bits);
        table
    }

    fn from_code_len(pairs: &[(u32, u8)], root_bits: usize) -> Self {
        let mut list = Vec::with_capacity(pairs.len());
        for (i, &(code, len)) in pairs.iter().enumerate() {
            if len > 0 {
                list.push((code, len as usize, i as i32));
            }
        }
        let mut table = Self {
            entries: Vec::new(),
            root_bits,
        };
        table.build(&list, root_bits);
        table
    }

    fn build(&mut self, list: &[(u32, usize, i32)], bits: usize) -> usize {
        let offset = self.entries.len();
        self.entries
            .resize(offset + (1usize << bits), VlcEntry::default());
        let mut longer: BTreeMap<usize, Vec<(u32, usize, i32)>> = BTreeMap::new();
        for &(code, length, symbol) in list {
            if length <= bits {
                let base = (code as usize) << (bits - length);
                for fill in 0..(1usize << (bits - length)) {
                    let slot = &mut self.entries[offset + base + fill];
                    if slot.length == 0 && slot.sub_bits == 0 {
                        *slot = VlcEntry {
                            value: symbol,
                            length: length as u8,
                            sub_bits: 0,
                        };
                    }
                }
            } else {
                let rest = length - bits;
                let prefix = (code >> rest) as usize;
                let mask = if rest >= 32 {
                    u32::MAX
                } else {
                    (1u32 << rest) - 1
                };
                longer
                    .entry(prefix)
                    .or_default()
                    .push((code & mask, rest, symbol));
            }
        }
        for (prefix, group) in longer {
            let max_len = group.iter().map(|x| x.1).max().unwrap_or(1);
            let sub = max_len.min(bits.max(6));
            let at = self.build(&group, sub);
            self.entries[offset + prefix] = VlcEntry {
                value: at as i32,
                length: 0,
                sub_bits: sub as u8,
            };
        }
        offset
    }

    #[inline]
    fn read(&self, r: &mut BitReader<'_>) -> Option<i32> {
        let mut offset = 0usize;
        let mut bits = self.root_bits;
        loop {
            let e = self.entries[offset + r.peek(bits) as usize];
            if e.length > 0 {
                r.skip(e.length as usize);
                return Some(e.value);
            }
            if e.sub_bits == 0 {
                return None;
            }
            r.skip(bits);
            offset = e.value as usize;
            bits = e.sub_bits as usize;
        }
    }
}

struct Svq1Tables {
    block_type: VlcTable,
    intra_stages: [VlcTable; 6],
    inter_stages: [VlcTable; 6],
    intra_mean: VlcTable,
    inter_mean: VlcTable,
    motion: VlcTable,
}

impl Svq1Tables {
    fn get() -> &'static Self {
        static TABLES: OnceLock<Svq1Tables> = OnceLock::new();
        TABLES.get_or_init(|| Svq1Tables {
            block_type: VlcTable::from_pairs(&SVQ1_BLOCK_TYPE_CODES, 0, 4, 3),
            intra_stages: std::array::from_fn(|i| {
                VlcTable::from_pairs(&SVQ1_INTRA_STAGE_CODES, i * 8, 8, 4)
            }),
            inter_stages: std::array::from_fn(|i| {
                VlcTable::from_pairs(&SVQ1_INTER_STAGE_CODES, i * 8, 8, 3)
            }),
            intra_mean: VlcTable::from_pairs(&SVQ1_INTRA_MEAN_CODES, 0, 256, 8),
            inter_mean: VlcTable::from_pairs(&SVQ1_INTER_MEAN_CODES, 0, 512, 9),
            motion: VlcTable::from_code_len(&MOTION_CODES, 7),
        })
    }
}

/// Decoder for Sorenson Video 1 (`SVQ1` / `SVQI`) streams.
pub struct Svq1Decoder {
    width: usize,
    height: usize,
    planes: [Vec<u8>; 3],
    reference: [Vec<u8>; 3],
    strides: [usize; 3],
    rows: [usize; 3],
    allocated: bool,
    have_reference: bool,
    last_temporal_reference: usize,
    has_extra: bool,
}

impl Svq1Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        if config.width > 16384 || config.height > 16384 {
            return None;
        }
        Some(Self {
            width: config.width,
            height: config.height,
            planes: [Vec::new(), Vec::new(), Vec::new()],
            reference: [Vec::new(), Vec::new(), Vec::new()],
            strides: [0; 3],
            rows: [0; 3],
            allocated: false,
            have_reference: false,
            last_temporal_reference: 0,
            has_extra: !config.extra.is_empty(),
        })
    }

    fn allocate(&mut self) {
        let lw = (self.width + 15) & !15;
        let lh = (self.height + 15) & !15;
        let cw = ((self.width / 4) + 15) & !15;
        let ch = ((self.height / 4) + 15) & !15;
        self.strides = [lw, cw, cw];
        self.rows = [lh, ch, ch];
        for p in 0..3 {
            self.planes[p] = vec![0u8; self.strides[p] * self.rows[p]];
            self.reference[p] = vec![0u8; self.strides[p] * self.rows[p]];
        }
        self.allocated = true;
        self.have_reference = false;
    }
}

/// Clamps two 16-bit lanes to 0..=255 matching the packed four-sample evaluation.
#[inline]
fn saturate(v: u32) -> u32 {
    if (v & 0xFF00_FF00) == 0 {
        return v;
    }
    let keep = (((v >> 15) & 0x0001_0001) | 0x0100_0100).wrapping_sub(0x0001_0001);
    let mut x = v.wrapping_add(0x7F00_7F00);
    x |= (((!x >> 15) & 0x0001_0001) | 0x0100_0100).wrapping_sub(0x0001_0001);
    x & keep & 0x00FF_00FF
}

/// Decodes a block's vector tree, adding to `plane` (inter) or replacing it (intra).
fn decode_vectors(
    r: &mut BitReader<'_>,
    tables: &Svq1Tables,
    plane: &mut [u8],
    origin: usize,
    stride: usize,
    intra: bool,
    buggy: bool,
) -> bool {
    let mut list = [0usize; 64];
    list[0] = origin;
    let mut n = 1usize;
    let mut m = 1usize;
    let mut level = 5usize;
    let mut i = 0usize;

    while i < n {
        while level > 0 {
            if i == m {
                m = n;
                level -= 1;
                if level == 0 {
                    break;
                }
            }
            if r.bit() == 0 {
                break;
            }
            if n + 2 > 63 {
                return false;
            }
            list[n] = list[i];
            list[n + 1] =
                list[i] + ((if (level & 1) == 1 { stride } else { 1 }) << ((level >> 1) + 1));
            n += 2;
            i += 1;
        }
        if i >= n {
            break;
        }
        let dst = list[i];
        let w = 1usize << ((4 + level) / 2);
        let h = 1usize << ((3 + level) / 2);
        let stage_table = if intra {
            &tables.intra_stages[level]
        } else {
            &tables.inter_stages[level]
        };
        let Some(raw_stages) = stage_table.read(r) else {
            return false;
        };
        let stages = raw_stages - 1;
        if stages == -1 {
            if intra {
                for y in 0..h {
                    let row = dst + y * stride;
                    plane[row..row + w].fill(0);
                }
            }
            i += 1;
            continue;
        }
        if stages > 6 || (stages > 0 && level >= 4) {
            return false;
        }
        let mean = if intra {
            let Some(v) = tables.intra_mean.read(r) else {
                return false;
            };
            v
        } else {
            let Some(v) = tables.inter_mean.read(r) else {
                return false;
            };
            let mut m = v - 256;
            if buggy {
                if m == -128 {
                    m = 128;
                } else if m == 128 {
                    m = -128;
                }
            }
            m
        };
        if intra && stages == 0 {
            let v = mean as u8;
            for y in 0..h {
                let row = dst + y * stride;
                plane[row..row + w].fill(v);
            }
            i += 1;
            continue;
        }
        let stages_u = stages as usize;
        let mut entries = [0usize; 6];
        if stages_u > 0 {
            let cache = r.read(4 * stages_u);
            for (j, slot) in entries.iter_mut().enumerate().take(stages_u) {
                *slot = (((cache >> (4 * (stages_u - j - 1))) & 0xF) as usize) + 16 * j;
            }
        }
        let book: &[i8] = if level < 4 {
            if intra {
                INTRA_BOOKS[level]
            } else {
                INTER_BOOKS[level]
            }
        } else {
            &[]
        };
        let vector_size = w * h;
        let base = (mean - stages * 128) as u32;
        let packed_mean = (base << 16).wrapping_add(base);
        for y in 0..h {
            for x4 in 0..(w / 4) {
                let o = dst + y * stride + x4 * 4;
                let (mut n1, mut n2) = if intra {
                    (packed_mean, packed_mean)
                } else {
                    let cur =
                        u32::from_le_bytes([plane[o], plane[o + 1], plane[o + 2], plane[o + 3]]);
                    (
                        packed_mean.wrapping_add((cur & 0xFF00_FF00) >> 8),
                        packed_mean.wrapping_add(cur & 0x00FF_00FF),
                    )
                };
                for &entry in entries.iter().take(stages_u) {
                    let k = entry * vector_size + y * w + x4 * 4;
                    let word = u32::from_le_bytes([
                        book[k] as u8,
                        book[k + 1] as u8,
                        book[k + 2] as u8,
                        book[k + 3] as u8,
                    ]);
                    let biased = word ^ 0x8080_8080;
                    n1 = n1.wrapping_add((biased & 0xFF00_FF00) >> 8);
                    n2 = n2.wrapping_add(biased & 0x00FF_00FF);
                }
                n1 = saturate(n1);
                n2 = saturate(n2);
                let out = (n1 << 8) | n2;
                plane[o..o + 4].copy_from_slice(&out.to_le_bytes());
            }
        }
        i += 1;
    }
    true
}

fn motion_vector(
    r: &mut BitReader<'_>,
    tables: &Svq1Tables,
    predictors: [(i32, i32); 3],
) -> Option<(i32, i32)> {
    let mut out = (0i32, 0i32);
    for c in 0..2 {
        let mut d = tables.motion.read(r)?;
        if d != 0 && r.bit() == 1 {
            d = -d;
        }
        let a = if c == 0 {
            [predictors[0].0, predictors[1].0, predictors[2].0]
        } else {
            [predictors[0].1, predictors[1].1, predictors[2].1]
        };
        let median = a[0].min(a[1]).max(a[0].max(a[1]).min(a[2]));
        let mut v = (d + median) & 63;
        if v >= 32 {
            v -= 64;
        }
        if c == 0 {
            out.0 = v;
        } else {
            out.1 = v;
        }
    }
    Some(out)
}

/// Copies a `size`×`size` block at `(dx, dy)` from `src` at `(x, y)` displaced by half-pel `(mx, my)`.
#[allow(clippy::too_many_arguments)]
fn predict_block(
    dst: &mut [u8],
    src: &[u8],
    stride: usize,
    dx: usize,
    dy: usize,
    x: usize,
    y: usize,
    mx: i32,
    my: i32,
    size: usize,
) {
    let sx = x as isize + (mx as isize >> 1);
    let sy = y as isize + (my as isize >> 1);
    let hx = mx & 1;
    let hy = my & 1;
    let stride_i = stride as isize;
    let max_idx = src.len().saturating_sub(1) as isize;
    let at = |idx: isize| -> i32 { src[idx.clamp(0, max_idx) as usize] as i32 };

    for yy in 0..size {
        let dst_row = (dy + yy) * stride + dx;
        let src_row = (sy + yy as isize) * stride_i + sx;
        for xx in 0..size {
            let s = src_row + xx as isize;
            let a = at(s);
            let v = match (hx, hy) {
                (0, 0) => a,
                (1, 0) => (a + at(s + 1) + 1) >> 1,
                (0, 1) => (a + at(s + stride_i) + 1) >> 1,
                _ => (a + at(s + 1) + at(s + stride_i) + at(s + stride_i + 1) + 2) >> 2,
            };
            dst[dst_row + xx] = v as u8;
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn delta_block(
    r: &mut BitReader<'_>,
    tables: &Svq1Tables,
    plane: &mut [u8],
    previous: &[u8],
    stride: usize,
    motion: &mut [(i32, i32)],
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    buggy: bool,
) -> bool {
    let Some(block_type) = tables.block_type.read(r) else {
        return false;
    };
    let column = x / 8;
    if block_type == 0 || block_type == 3 {
        motion[0] = (0, 0);
        motion[column + 2] = (0, 0);
        motion[column + 3] = (0, 0);
    }
    match block_type {
        0 => {
            for yy in 0..16 {
                let off = (y + yy) * stride + x;
                plane[off..off + 16].copy_from_slice(&previous[off..off + 16]);
            }
            true
        }
        1 => {
            let predictors = if y == 0 {
                [motion[0], motion[0], motion[0]]
            } else {
                [motion[0], motion[column + 2], motion[column + 4]]
            };
            let Some(mv) = motion_vector(r, tables, predictors) else {
                return false;
            };
            motion[0] = mv;
            motion[column + 2] = mv;
            motion[column + 3] = mv;
            let mx = mv.0.clamp(-2 * x as i32, 2 * (w as i32 - x as i32 - 16));
            let my = mv.1.clamp(-2 * y as i32, 2 * (h as i32 - y as i32 - 16));
            predict_block(plane, previous, stride, x, y, x, y, mx, my, 16);
            decode_vectors(r, tables, plane, y * stride + x, stride, false, buggy)
        }
        2 => {
            let above = (y != 0).then(|| (motion[column + 2], motion[column + 3], motion[column + 4]));
            let Some(v0) = motion_vector(
                r,
                tables,
                [
                    motion[0],
                    above.map_or(motion[0], |a| a.0),
                    above.map_or(motion[0], |a| a.2),
                ],
            ) else {
                return false;
            };
            let Some(v1) = motion_vector(
                r,
                tables,
                [v0, above.map_or(v0, |a| a.1), above.map_or(v0, |a| a.2)],
            ) else {
                return false;
            };
            motion[0] = v1;
            let Some(v2) = motion_vector(r, tables, [v0, v1, motion[column + 1]]) else {
                return false;
            };
            motion[column + 2] = v2;
            let Some(v3) = motion_vector(r, tables, [v0, v1, v2]) else {
                return false;
            };
            motion[column + 3] = v3;
            for (k, v) in [v0, v1, v2, v3].into_iter().enumerate() {
                let mut mx = v.0 + ((k & 1) as i32) * 16;
                let mut my = v.1 + ((k >> 1) as i32) * 16;
                mx = mx.clamp(-2 * x as i32, 2 * (w as i32 - x as i32 - 8));
                my = my.clamp(-2 * y as i32, 2 * (h as i32 - y as i32 - 8));
                predict_block(
                    plane,
                    previous,
                    stride,
                    x + (k & 1) * 8,
                    y + (k >> 1) * 8,
                    x,
                    y,
                    mx,
                    my,
                    8,
                );
            }
            decode_vectors(r, tables, plane, y * stride + x, stride, false, buggy)
        }
        3 => decode_vectors(r, tables, plane, y * stride + x, stride, true, false),
        _ => false,
    }
}

impl FrameCodec for Svq1Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() < 4 {
            return None;
        }
        let frame_code =
            ((packet[0] as usize) << 14) | ((packet[1] as usize) << 6) | ((packet[2] as usize) >> 2);
        if (frame_code & !0x70) != 0 || (frame_code & 0x60) == 0 {
            return None;
        }
        let mut buf = Vec::with_capacity(packet.len() + BIT_PADDING);
        buf.extend_from_slice(packet);
        if frame_code != 0x20 {
            if buf.len() < 36 {
                return None;
            }
            for i in 0..4 {
                let w = u32::from_le_bytes([
                    buf[4 + 4 * i],
                    buf[5 + 4 * i],
                    buf[6 + 4 * i],
                    buf[7 + 4 * i],
                ]);
                let j = 7 - i;
                let partner = u32::from_le_bytes([
                    buf[4 + 4 * j],
                    buf[5 + 4 * j],
                    buf[6 + 4 * j],
                    buf[7 + 4 * j],
                ]);
                let v = w.rotate_left(16) ^ partner;
                buf[4 + 4 * i..8 + 4 * i].copy_from_slice(&v.to_le_bytes());
            }
        }
        buf.resize(packet.len() + BIT_PADDING, 0);

        let mut r = BitReader::new(&buf, packet.len());
        r.skip(22);
        let temporal = r.read(8) as usize;
        let buggy = temporal == 0 && self.last_temporal_reference == 0 && !self.has_extra;
        self.last_temporal_reference = temporal;
        let frame_type = r.read(2);
        if frame_type > 2 {
            return None;
        }
        let intra = frame_type == 0;
        let droppable = frame_type == 2;
        if intra {
            if frame_code == 0x50 || frame_code == 0x60 {
                r.skip(16);
            }
            if (frame_code ^ 0x10) >= 0x50 {
                let length = r.read(8) as usize;
                r.skip(8 * length);
            }
            r.skip(5);
            let code = r.read(3) as usize;
            let (w, h) = if code == 7 {
                let w = r.read(12) as usize;
                let h = r.read(12) as usize;
                if w == 0 || h == 0 {
                    return None;
                }
                (w, h)
            } else {
                PRESET_SIZES[code]
            };
            if w != self.width || h != self.height || !self.allocated {
                self.width = w;
                self.height = h;
                self.allocate();
            }
        }
        if !self.allocated {
            if self.width == 0 || self.height == 0 {
                return None;
            }
            self.allocate();
        }
        if r.bit() == 1 {
            r.skip(2);
            if r.read(2) != 0 {
                return None;
            }
        }
        if r.bit() == 1 {
            r.skip(8);
            while r.bits_left() > 0 && r.bit() == 1 {
                r.skip(8);
            }
        }
        if r.bits_left() <= 0 {
            return None;
        }
        if !intra && !self.have_reference {
            return None;
        }

        let tables = Svq1Tables::get();
        let mut current = self.planes.clone();
        for (p, plane) in current.iter_mut().enumerate() {
            let pitch = self.strides[p];
            let pw = pitch;
            let ph = self.rows[p];
            if intra {
                for y in (0..ph).step_by(16) {
                    for x in (0..pw).step_by(16) {
                        if !decode_vectors(
                            &mut r,
                            tables,
                            plane,
                            y * pitch + x,
                            pitch,
                            true,
                            false,
                        ) {
                            return None;
                        }
                    }
                }
            } else {
                let mut motion = vec![(0i32, 0i32); pw / 8 + 3];
                for y in (0..ph).step_by(16) {
                    for x in (0..pw).step_by(16) {
                        if !delta_block(
                            &mut r,
                            tables,
                            plane,
                            &self.reference[p],
                            pitch,
                            &mut motion,
                            x,
                            y,
                            pw,
                            ph,
                            buggy,
                        ) {
                            return None;
                        }
                    }
                    motion[0] = (0, 0);
                }
            }
        }

        self.planes = current;
        if !droppable {
            self.reference = self.planes.clone();
            self.have_reference = true;
        }

        let mut f = DecodedFrame::blank(
            FrameLayout::Yuv {
                shift_x: 2,
                shift_y: 2,
            },
            self.width,
            self.height,
            8,
            false,
        );
        for p in 0..3 {
            let out_w = f.plane_width(p);
            let out_h = f.plane_height(p);
            let pitch = self.strides[p];
            let copy_w = out_w.min(pitch);
            let copy_h = out_h.min(self.rows[p]);
            let src = &self.planes[p];
            let dst = &mut f.planes8[p];
            for y in 0..copy_h {
                dst[y * out_w..y * out_w + copy_w]
                    .copy_from_slice(&src[y * pitch..y * pitch + copy_w]);
            }
        }
        Some(f)
    }

    fn reset_codec(&mut self) {
        self.have_reference = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::classic::ClassicVideoCodec;
    use crate::decoders::video::{FieldOrder, VideoColour};

    fn config(w: usize, h: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Svq1,
            tag: "SVQ1".to_string(),
            width: w,
            height: h,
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
    fn opens_and_rejects_invalid_packets() {
        assert!(Svq1Decoder::new(&config(16385, 120)).is_none());
        let mut dec = Svq1Decoder::new(&config(160, 120)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0, 0, 0], true).is_none());
        // Invalid frame code (0x00).
        assert!(dec.decode_frame(&[0, 0, 0, 0, 0, 0], true).is_none());
        // Scrambled frame code (0x40) with fewer than 36 bytes.
        assert!(dec.decode_frame(&[0, 0x01, 0x00, 0x00], true).is_none());
    }

    #[test]
    fn saturate_clamps_packed_lanes() {
        assert_eq!(saturate(0x0010_0020), 0x0010_0020);
        // Negative lane (-1 = 0xFFFF) clamps to 0; >255 (0x0120) clamps to 255.
        assert_eq!(saturate(0x0120_FFFF), 0x00FF_0000);
        assert_eq!(saturate(0xFFFF_0180), 0x0000_00FF);
    }

    #[test]
    fn vlc_tables_build_and_decode() {
        let tables = Svq1Tables::get();
        // Block type 0 is a single-bit or short prefix code; verify table builds non-empty.
        assert!(!tables.block_type.entries.is_empty());
        assert!(!tables.intra_mean.entries.is_empty());
        assert!(!tables.inter_mean.entries.is_empty());
        assert!(!tables.motion.entries.is_empty());
        // Motion code (1, 1) -> bit '1' decodes to 0.
        let mut buf = [0u8; 20];
        buf[0] = 0x80;
        let mut r = BitReader::new(&buf, 4);
        assert_eq!(tables.motion.read(&mut r), Some(0));
    }
}
