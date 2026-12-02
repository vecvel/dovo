//! DV video decoder (IEC 61834-2, SMPTE 314M, SMPTE 370M): DV25 (525/60 4:1:1, 625/50 4:2:0 and
//! 4:1:1), DVCPRO50 (4:2:2), and DVCPRO HD (1080i at 1280 or 1440 samples, 720p at 960).
//!
//! A frame consists of a fixed number of 80-byte DIF blocks arranged into video segments of five
//! scattered macroblocks. Each DCT block has a fixed bit budget; spare bits from early-ending
//! blocks are pooled per macroblock and then per segment across three passes.

use std::sync::LazyLock;

use crate::containers::dv::{DvProfile, DvSampling};
use crate::decoders::audio::bits::{MsbBits, Vlc};
use crate::decoders::video::FieldOrder;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::idct::ClassicIdct;
use super::tables::{
    DV_CODE_LENGTHS, DV_CODE_LEVELS, DV_CODE_RUNS, DV_CODES, DV_HD_WEIGHTS720_CHROMA,
    DV_HD_WEIGHTS720_LUMA, DV_HD_WEIGHTS1080_CHROMA, DV_HD_WEIGHTS1080_LUMA, DV_QUANT_OFFSETS,
    DV_QUANT_SHIFTS, DV_SCAN248, DV_WEIGHTS88, DV_WEIGHTS248,
};

static DV_VLC: LazyLock<Vlc> =
    LazyLock::new(|| Vlc::from_codes(&DV_CODES, &DV_CODE_LENGTHS, None, 10));

const ZIGZAG: [usize; 64] = {
    let mut order = [0usize; 64];
    let mut k = 0;
    let mut d: usize = 0;
    while d < 15 {
        let lo = d.saturating_sub(7);
        let hi = if d < 7 { d } else { 7 };
        if d & 1 == 0 {
            let mut i = hi + 1;
            while i > lo {
                i -= 1;
                order[k] = i * 8 + (d - i);
                k += 1;
            }
        } else {
            let mut i = lo;
            while i <= hi {
                order[k] = i * 8 + (d - i);
                k += 1;
                i += 1;
            }
        }
        d += 1;
    }
    order
};

struct Segment {
    block: usize,
    /// Five macroblock positions `(x, y)` in 8-sample units.
    positions: [(usize, usize); 5],
}

#[derive(Clone)]
struct BlockState {
    position: usize,
    factor: usize,
    scan248: bool,
    pending: Vec<u8>,
    coefficients: [i32; 64],
}

impl BlockState {
    fn new() -> Self {
        Self {
            position: 0,
            factor: 0,
            scan248: false,
            pending: Vec::new(),
            coefficients: [0; 64],
        }
    }

    #[inline]
    fn done(&self) -> bool {
        self.position >= 64
    }
}

/// Software decoder for DV / DVCPRO25 / DVCPRO50 / DVCPRO HD video frames.
pub struct DvDecoder {
    profile: Option<DvProfile>,
    segments: Vec<Segment>,
    factors: Vec<[i32; 64]>,
    picture: DecodedFrame,
    /// Second byte of the frame's first DIF block (720p frames arrive in halves).
    last_frame_header: u8,
}

impl DvDecoder {
    pub fn new(_config: &ClassicVideoConfig) -> Option<Self> {
        Some(Self {
            profile: None,
            segments: Vec::new(),
            factors: Vec::new(),
            picture: DecodedFrame::new(FrameLayout::Gray, 0, 0, 8, false),
            last_frame_header: 0,
        })
    }

    fn set_up(&mut self, p: DvProfile) {
        self.profile = Some(p);
        let (sx, sy) = match p.sampling {
            DvSampling::S411 => (2, 0),
            DvSampling::S420 => (1, 1),
            DvSampling::S422 => (1, 0),
        };
        self.picture = DecodedFrame::blank(
            FrameLayout::Yuv {
                shift_x: sx,
                shift_y: sy,
            },
            p.width,
            p.height,
            8,
            false,
        );
        self.segments.clear();
        let mut block = 0usize;
        for channel in 0..p.channels {
            for sequence in 0..p.sequences {
                block += 6;
                for slot in 0..27 {
                    if slot % 3 == 0 {
                        block += 1;
                    }
                    let skip = (p.is_1080i50() && channel != 0 && sequence == 11)
                        || (p.is_720p50() && sequence > 9);
                    if !skip {
                        let positions = std::array::from_fn(|m| {
                            Self::position(&p, channel, sequence, slot, m)
                        });
                        self.segments.push(Segment { block, positions });
                    }
                    block += 5;
                }
            }
        }
        self.factors = Self::factor_tables(&p);
    }

    /// Macroblock `(x, y)` in 8-sample units for segment macroblock `m`
    /// (SMPTE 314M section 5.3.2 / SMPTE 370M section 5.3.2).
    fn position(p: &DvProfile, chan: usize, seq: usize, slot: usize, m: usize) -> (usize, usize) {
        const ROW_SHIFT: [usize; 5] = [2, 6, 8, 0, 4];
        match p.width {
            1440 => {
                const COLUMNS: [usize; 5] = [36, 18, 54, 0, 72];
                let n = (chan * 11 + seq) * 27 + slot;
                if chan == 0 && seq == 11 {
                    let x = m * 27 + slot;
                    return if x < 90 {
                        (2 * x, 0)
                    } else {
                        (2 * ((x - 90) * 2), 2 * 67)
                    };
                }
                let row = (4 * chan + n + ROW_SHIFT[m]) % 11;
                let k = (n / 11) % 27;
                let x = COLUMNS[m] + (chan & 1) * 9 + k % 9;
                let y = (row * 3 + k / 9) * 2 + (chan >> 1) + 1;
                (2 * x, 2 * y)
            }
            1280 => {
                const COLUMNS: [usize; 5] = [36, 18, 54, 0, 72];
                let n = (chan * 10 + seq) * 27 + slot;
                let row = (4 * chan + seq / 5 + 2 * n + ROW_SHIFT[m]) % 10;
                let k = (n / 5) % 27;
                let mut x = COLUMNS[m] + (chan & 1) * 9 + k % 9;
                let mut y = (row * 3 + k / 9) * 2 + (chan >> 1) + 4;
                if x >= 80 {
                    let (base_x, new_y) = Self::edge_fold(y);
                    x = base_x + ((x - 80) << usize::from(y > 59));
                    y = new_y;
                }
                (2 * x, 2 * y)
            }
            960 => {
                const COLUMNS: [usize; 5] = [24, 12, 36, 0, 48];
                const STARTS: [usize; 10] = [0, 4, 9, 13, 18, 22, 27, 31, 36, 40];
                let n = (chan * 10 + seq) * 27 + slot;
                let row = (4 * chan + seq / 5 + 2 * n + ROW_SHIFT[m]) % 10;
                let k = (n / 5) % 27 + (row & 1) * 3;
                (
                    2 * (COLUMNS[m] + k % 6 + 6 * (chan & 1)),
                    2 * (STARTS[row] + k / 6 + 45 * (chan >> 1)),
                )
            }
            _ => {
                const COLUMNS: [usize; 5] = [18, 9, 27, 0, 36];
                match p.sampling {
                    DvSampling::S422 => {
                        const SERPENTINE: [usize; 6] = [0, 1, 2, 2, 1, 0];
                        let x = COLUMNS[m] + slot / 3;
                        let y = SERPENTINE[slot % 6]
                            + ((((seq + ROW_SHIFT[m]) % p.sequences) << 1) + chan) * 3;
                        (2 * x, y)
                    }
                    DvSampling::S420 => {
                        const SERPENTINE: [usize; 6] = [0, 1, 2, 2, 1, 0];
                        let x = COLUMNS[m] + slot / 3;
                        let y =
                            SERPENTINE[slot % 6] + ((seq + ROW_SHIFT[m]) % p.sequences) * 3;
                        (2 * x, 2 * y)
                    }
                    DvSampling::S411 => {
                        const STARTS: [usize; 5] = [9, 4, 13, 0, 18];
                        const SERPENTINE: [usize; 12] = [0, 1, 2, 3, 4, 5, 5, 4, 3, 2, 1, 0];
                        let row = (seq + ROW_SHIFT[m]) % p.sequences;
                        let k = slot + if m == 1 || m == 2 { 3 } else { 0 };
                        let x = STARTS[m] + k / 6;
                        let mut y = SERPENTINE[k % 12] + row * 6;
                        if x > 21 {
                            y = y * 2 - row * 6;
                        }
                        (4 * x, y)
                    }
                }
            }
        }
    }

    /// 1080i60 right-edge columns folded onto spare top/bottom rows.
    fn edge_fold(y: usize) -> (usize, usize) {
        if y < 4 {
            (0, 0)
        } else if y < 36 {
            (((y - 4) / 4) * 10, (y - 4) % 4)
        } else if y < 60 {
            (((y - 36) / 3) * 10, 64 + (y - 36) % 3)
        } else {
            ((y - 60) * 20, 67)
        }
    }

    /// Dequantization factors (scaled by 2^14).
    fn factor_tables(p: &DvProfile) -> Vec<[i32; 64]> {
        let mut out = Vec::new();
        if p.hd {
            const STEPS: [i32; 16] = [1, 1, 2, 3, 4, 5, 6, 7, 8, 16, 18, 20, 22, 24, 28, 52];
            let luma = if p.height == 720 {
                &DV_HD_WEIGHTS720_LUMA
            } else {
                &DV_HD_WEIGHTS1080_LUMA
            };
            let chroma = if p.height == 720 {
                &DV_HD_WEIGHTS720_CHROMA
            } else {
                &DV_HD_WEIGHTS1080_CHROMA
            };
            for weights in [luma, chroma] {
                for c in 0..4u32 {
                    for &step in &STEPS {
                        let mut row = [0i32; 64];
                        let scale = step << (c + 9);
                        for (dst, &w) in row.iter_mut().zip(weights.iter()) {
                            *dst = scale * w as i32;
                        }
                        out.push(row);
                    }
                }
            }
        } else {
            const AREAS: [usize; 4] = [6, 21, 43, 64];
            for big in 0..2u32 {
                for weights in [&DV_WEIGHTS88, &DV_WEIGHTS248] {
                    for s in 0..22usize {
                        let mut row = [0i32; 64];
                        let mut a = 0usize;
                        for i in 0..64 {
                            while i >= AREAS[a] {
                                a += 1;
                            }
                            let shift = DV_QUANT_SHIFTS[s * 4 + a] as u32 + 1 + big;
                            row[i] = (weights[i] as i32) << shift;
                        }
                        out.push(row);
                    }
                }
            }
        }
        out
    }

    fn decode_ac(factors: &[[i32; 64]], s: &mut BlockState, bits: &[u8]) -> Vec<u8> {
        let vlc = &*DV_VLC;
        let mut all = std::mem::take(&mut s.pending);
        all.extend_from_slice(bits);
        let total = all.len();
        let mut packed = vec![0u8; total.div_ceil(8) + 8];
        for (i, &bit) in all.iter().enumerate() {
            if bit != 0 {
                packed[i >> 3] |= 0x80 >> (i & 7);
            }
        }
        let mut r = MsbBits::new(&packed[..total.div_ceil(8)]);
        let used;
        loop {
            let start = r.position;
            let symbol = vlc.read(&mut r);
            if symbol < 0 || r.position > total {
                used = start;
                s.pending = all[start..total].to_vec();
                break;
            }
            let sym = symbol as usize;
            let run = DV_CODE_RUNS[sym] as usize;
            s.position += run + 1;
            if s.position >= 64 {
                used = r.position;
                break;
            }
            let level = DV_CODE_LEVELS[sym] as i32;
            let factor = factors[s.factor][s.position];
            let index = if s.scan248 {
                DV_SCAN248[s.position] as usize
            } else {
                ZIGZAG[s.position]
            };
            s.coefficients[index] = ((level as i64 * factor as i64 + 8192) >> 14) as i32;
        }
        if !s.pending.is_empty() {
            return Vec::new();
        }
        let drop = used.min(all.len());
        all[drop..].to_vec()
    }

    fn decode_segment(&mut self, b: &[u8], seg_idx: usize, p: &DvProfile, budgets: &[usize]) {
        let seg_block = self.segments[seg_idx].block;
        let seg_positions = self.segments[seg_idx].positions;
        let per_mb = p.blocks;
        let mut states = vec![BlockState::new(); 5 * per_mb];
        let mut field_mode = [false; 5];
        let mut spare: [Vec<u8>; 5] = Default::default();

        // Pass 1: each block within its own bit budget.
        for m in 0..5 {
            let base = (seg_block + m) * 80;
            let quant = (b[base + 3] & 0x0F) as usize;
            let mut at = (base + 4) * 8;
            for (j, &bits) in budgets.iter().enumerate().take(per_mb) {
                let mut area = vec![0u8; bits];
                for (k, slot) in area.iter_mut().enumerate() {
                    let pos = at + k;
                    *slot = (b[pos >> 3] >> (7 - (pos & 7))) & 1;
                }
                at += bits;
                let read_field = |from: usize, n: usize| -> usize {
                    let mut v = 0usize;
                    for k in 0..n {
                        v = (v << 1) | area[from + k] as usize;
                    }
                    v
                };
                let mut dc = read_field(0, 9) as i32;
                if dc >= 256 {
                    dc -= 512;
                }
                let mode = area[9] != 0;
                let klass = read_field(10, 2);
                let mut s = BlockState::new();
                if p.hd {
                    s.factor = (if j >= 4 { 64 } else { 0 }) + klass * 16 + quant;
                    if j == 0 && mode {
                        field_mode[m] = true;
                    }
                } else {
                    s.scan248 = mode;
                    s.factor = (if klass == 3 { 44 } else { 0 })
                        + (if mode { 22 } else { 0 })
                        + (quant + DV_QUANT_OFFSETS[klass] as usize).min(21);
                }
                s.coefficients[0] = dc * 4 + 1024;
                let rest = Self::decode_ac(&self.factors, &mut s, &area[12..]);
                if s.done() {
                    spare[m].extend_from_slice(&rest);
                }
                states[m * per_mb + j] = s;
            }
        }

        // Pass 2: overflowing blocks continue in their macroblock's spare bits.
        let mut segment_spare = Vec::new();
        for m in 0..5 {
            let mut pool = std::mem::take(&mut spare[m]);
            let mut finished = true;
            for j in 0..per_mb {
                if states[m * per_mb + j].done() {
                    continue;
                }
                if pool.is_empty() {
                    finished = false;
                    break;
                }
                pool = Self::decode_ac(&self.factors, &mut states[m * per_mb + j], &pool);
                if !states[m * per_mb + j].done() {
                    finished = false;
                    break;
                }
            }
            if finished {
                segment_spare.extend_from_slice(&pool);
            }
        }

        // Pass 3: remaining open blocks continue in the segment's spare bits.
        for state in &mut states {
            if state.done() {
                continue;
            }
            if segment_spare.is_empty() {
                break;
            }
            segment_spare = Self::decode_ac(&self.factors, state, &segment_spare);
        }

        self.place(&states, &field_mode, &seg_positions, p);
    }

    fn place(
        &mut self,
        states: &[BlockState],
        field_mode: &[bool; 5],
        positions: &[(usize, usize); 5],
        p: &DvProfile,
    ) {
        let luma_stride = p.width;
        let chroma_stride = self.picture.plane_width(1);
        let plane_heights = [
            self.picture.plane_height(0),
            self.picture.plane_height(1),
            self.picture.plane_height(2),
        ];
        let mut pixels = [0i32; 64];

        let transform = |s: &BlockState, pixels: &mut [i32; 64]| {
            if s.scan248 {
                ClassicIdct::inverse_248(&s.coefficients, pixels);
            } else {
                ClassicIdct::inverse_8x8(&s.coefficients, pixels);
            }
        };

        #[allow(clippy::too_many_arguments)]
        let put = |picture: &mut DecodedFrame,
                   pixels: &[i32; 64],
                   plane: usize,
                   x: usize,
                   y: usize,
                   line_step: usize,
                   rows: usize,
                   from_row: usize,
                   columns: usize,
                   from_column: usize| {
            let stride = if plane == 0 { luma_stride } else { chroma_stride };
            let height = plane_heights[plane];
            let dst = &mut picture.planes8[plane];
            for r in 0..rows {
                let py = y + r * line_step;
                if py >= height {
                    continue;
                }
                for c in 0..columns {
                    let px = x + c;
                    if px >= stride {
                        continue;
                    }
                    let v = pixels[(from_row + r) * 8 + from_column + c];
                    dst[py * stride + px] = v.clamp(0, 255) as u8;
                }
            }
        };

        for (m, &(mb_x, mut mb_y)) in positions.iter().enumerate() {
            if p.height == 720 && (self.last_frame_header & 0x0C) == 0 {
                if mb_y > 17 {
                    mb_y -= 18;
                } else {
                    mb_y += 72;
                }
            }
            let field = field_mode[m];
            let blocks = &states[m * p.blocks..(m + 1) * p.blocks];
            let px = mb_x * 8;
            let py = mb_y * 8;
            let last_row = p.height >= 1080 && mb_y == 134;

            // Luma.
            if last_row && field {
                for (k, dx) in [(0usize, 0usize), (1, 8), (2, 0), (3, 8)] {
                    transform(&blocks[k], &mut pixels);
                    let line = usize::from(k >= 2);
                    put(&mut self.picture, &pixels, 0, px + dx, py + line, 2, 4, 0, 8, 0);
                    put(&mut self.picture, &pixels, 0, px + dx + 16, py + line, 2, 4, 4, 8, 0);
                }
            } else {
                let line_step = if field { 2 } else { 1 };
                let second = if p.sampling == DvSampling::S420
                    || (p.sampling == DvSampling::S411 && mb_x >= 88)
                    || (p.height >= 720 && mb_y != 134)
                {
                    (0usize, if field { 1usize } else { 8usize })
                } else {
                    (16usize, 0usize)
                };
                if !p.hd && p.sampling == DvSampling::S422 {
                    transform(&blocks[0], &mut pixels);
                    put(&mut self.picture, &pixels, 0, px, py, 1, 8, 0, 8, 0);
                    transform(&blocks[2], &mut pixels);
                    put(&mut self.picture, &pixels, 0, px + 8, py, 1, 8, 0, 8, 0);
                } else {
                    transform(&blocks[0], &mut pixels);
                    put(&mut self.picture, &pixels, 0, px, py, line_step, 8, 0, 8, 0);
                    transform(&blocks[1], &mut pixels);
                    put(&mut self.picture, &pixels, 0, px + 8, py, line_step, 8, 0, 8, 0);
                    transform(&blocks[2], &mut pixels);
                    put(
                        &mut self.picture,
                        &pixels,
                        0,
                        px + second.0,
                        py + second.1,
                        line_step,
                        8,
                        0,
                        8,
                        0,
                    );
                    transform(&blocks[3], &mut pixels);
                    put(
                        &mut self.picture,
                        &pixels,
                        0,
                        px + 8 + second.0,
                        py + second.1,
                        line_step,
                        8,
                        0,
                        8,
                        0,
                    );
                }
            }

            // Chroma: Cr (plane 2) then Cb (plane 1).
            let cx = if p.sampling == DvSampling::S411 {
                mb_x >> 2
            } else {
                mb_x >> 1
            };
            let cy = if p.sampling == DvSampling::S420 {
                mb_y >> 1
            } else {
                mb_y
            };
            let mut k = 4usize;
            for plane in [2usize, 1] {
                let ox = cx * 8;
                let oy = cy * 8;
                if p.sampling == DvSampling::S411 && mb_x >= 88 {
                    transform(&blocks[k], &mut pixels);
                    k += 1;
                    put(&mut self.picture, &pixels, plane, ox, oy, 1, 8, 0, 4, 0);
                    put(&mut self.picture, &pixels, plane, ox, oy + 8, 1, 8, 0, 4, 4);
                } else if last_row && field {
                    transform(&blocks[k], &mut pixels);
                    put(&mut self.picture, &pixels, plane, ox, oy, 2, 4, 0, 8, 0);
                    put(&mut self.picture, &pixels, plane, ox + 8, oy, 2, 4, 4, 8, 0);
                    transform(&blocks[k + 1], &mut pixels);
                    put(&mut self.picture, &pixels, plane, ox, oy + 1, 2, 4, 0, 8, 0);
                    put(&mut self.picture, &pixels, plane, ox + 8, oy + 1, 2, 4, 4, 8, 0);
                    k += 2;
                } else {
                    let line_step = if field { 2 } else { 1 };
                    transform(&blocks[k], &mut pixels);
                    k += 1;
                    put(&mut self.picture, &pixels, plane, ox, oy, line_step, 8, 0, 8, 0);
                    if p.blocks == 8 {
                        let below = if last_row {
                            (8usize, 0usize)
                        } else {
                            (0usize, if field { 1usize } else { 8usize })
                        };
                        transform(&blocks[k], &mut pixels);
                        k += 1;
                        put(
                            &mut self.picture,
                            &pixels,
                            plane,
                            ox + below.0,
                            oy + below.1,
                            line_step,
                            8,
                            0,
                            8,
                            0,
                        );
                    }
                }
            }
        }
    }
}

impl FrameCodec for DvDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let p = DvProfile::of(packet, self.profile)?;
        if packet.len() < p.frame_size {
            return None;
        }
        let needs_setup = match self.profile {
            Some(cur) => {
                cur.frame_size != p.frame_size
                    || cur.width != p.width
                    || cur.sampling != p.sampling
            }
            None => true,
        };
        if needs_setup {
            self.set_up(p);
        }
        let profile = self.profile?;
        let bits = profile.block_bits();
        self.last_frame_header = packet[1];
        for seg_idx in 0..self.segments.len() {
            self.decode_segment(packet, seg_idx, &profile, bits);
        }
        let mut f = self.picture.clone();
        let vsc = 80 * 5 + 48 + 5;
        if packet[vsc] == 0x61 {
            let apt = packet[4] & 7;
            let wide = (packet[vsc + 2] & 7) == 2 || (apt == 0 && (packet[vsc + 2] & 7) == 7);
            f.pixel_aspect = Some(profile.aspect[usize::from(wide)]);
            if profile.height == 720 {
                f.field_order = FieldOrder::Progressive;
            } else if profile.height == 1080 {
                f.field_order = if packet[vsc + 3] & 0x40 != 0 {
                    FieldOrder::TopFirst
                } else {
                    FieldOrder::BottomFirst
                };
            } else if packet[vsc + 3] & 0x10 != 0 {
                f.field_order = if packet[vsc + 3] & 0x40 == 0 {
                    FieldOrder::TopFirst
                } else {
                    FieldOrder::BottomFirst
                };
            }
        } else {
            f.pixel_aspect = Some(profile.aspect[0]);
        }
        Some(f)
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::VideoColour;
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config() -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Dv,
            tag: "DVSD".to_string(),
            width: 720,
            height: 480,
            bit_count: 0,
            extra: Vec::new(),
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn rejects_short_and_damaged_packets() {
        let mut dec = DvDecoder::new(&test_config()).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8; 400], true).is_none());
        assert!(dec.decode_frame(&[0xFFu8; 1000], true).is_none());
    }

    #[test]
    fn decodes_synthetic_ntsc_frame() {
        let mut dec = DvDecoder::new(&test_config()).unwrap();
        let mut frame = vec![0u8; 120_000];
        frame[0] = 0x1F;
        frame[1] = 0x07;
        frame[2] = 0x00;
        frame[3] = 0x3F; // DSF=0 (NTSC)
        frame[80 * 5 + 48 + 3] = 0x00; // STYPE=0 (DV25 4:1:1)
        let out = dec.decode_frame(&frame, true).unwrap();
        assert_eq!((out.width, out.height), (720, 480));
        assert_eq!(out.layout, FrameLayout::Yuv { shift_x: 2, shift_y: 0 });
        assert_eq!(out.pixel_aspect, Some((8, 9)));
        dec.reset_codec();
    }
}
