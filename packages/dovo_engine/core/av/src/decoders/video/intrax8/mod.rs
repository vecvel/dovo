//! IntraX8: the intra picture coding of Windows Media Video 8 key frames (J-frames) and of
//! WMV 9 simple / main profile X8 pictures. Every 8x8 block is predicted from its decoded
//! neighbours in one of twelve directions, its coefficients compensate the prediction's DC
//! leakage, and block edges are optionally deblocked as they are decoded.

mod tables;

use std::sync::OnceLock;

use crate::decoders::video::msb::MsbBits;
use crate::decoders::video::vc1::bits::Vc1Vlc;
use crate::decoders::video::vc1::tables::SCAN8X8;
use crate::kernels::{dovo_x8_idct_add, dovo_x8_loop_filter};

use tables::{AC, DC, ORIENT_HIGH_QUANT, ORIENT_LOW_QUANT};

struct Codes {
    /// `[quant < 13][intra / inter mode pair][table]`
    ac: [[[Vc1Vlc; 8]; 2]; 2],
    /// `[quant < 13][table]`
    dc: [[Vc1Vlc; 8]; 2],
    orient_high: [Vc1Vlc; 2],
    orient_low: [Vc1Vlc; 4],
}

fn codes() -> &'static Codes {
    static SHARED: OnceLock<Codes> = OnceLock::new();
    SHARED.get_or_init(|| {
        // Each table lists (symbol, length) pairs in code order.
        let build = |data: &[u8], count: usize, symbols: usize| -> Vec<Vc1Vlc> {
            (0..count)
                .map(|t| {
                    let mut codes = Vec::with_capacity(symbols);
                    let mut lengths = Vec::with_capacity(symbols);
                    let mut values = Vec::with_capacity(symbols);
                    let mut code: u64 = 0;
                    for k in 0..symbols {
                        let length = data[(t * symbols + k) * 2 + 1];
                        codes.push((code >> (32 - length as u64)) as u32);
                        lengths.push(length);
                        values.push(data[(t * symbols + k) * 2] as i32);
                        code += 1u64 << (32 - length as u64);
                    }
                    Vc1Vlc::from_codes_bits_symbols(&codes, &lengths, &values, 9)
                })
                .collect()
        };
        let mut ac = build(&AC, 32, 77).into_iter();
        let mut dc = build(&DC, 16, 34).into_iter();
        let mut high = build(&ORIENT_HIGH_QUANT, 2, 12).into_iter();
        let mut low = build(&ORIENT_LOW_QUANT, 4, 12).into_iter();
        Codes {
            ac: std::array::from_fn(|_| std::array::from_fn(|_| std::array::from_fn(|_| ac.next().unwrap()))),
            dc: std::array::from_fn(|_| std::array::from_fn(|_| dc.next().unwrap())),
            orient_high: std::array::from_fn(|_| high.next().unwrap()),
            orient_low: std::array::from_fn(|_| low.next().unwrap()),
        }
    })
}

/// One plane of the picture being decoded: its top-left sample and row stride. The plane must
/// have room for 8x8 blocks over the whole macroblock-aligned picture.
#[derive(Clone, Copy)]
pub struct X8Plane {
    pub origin: *mut u8,
    pub stride: usize,
}

impl X8Plane {
    #[inline]
    fn block(&self, x: usize, y: usize) -> *mut u8 {
        unsafe { self.origin.add(y * 8 * self.stride + x * 8) }
    }
}

/// The coefficient quantisation of an X8 picture.
#[derive(Clone, Copy)]
pub struct X8Quant {
    /// Twice the quantiser (plus the half step when the picture has one).
    pub dquant: i32,
    /// Added to every reconstructed coefficient magnitude.
    pub qsum: i32,
}

#[derive(Clone, Copy)]
struct AcExtra {
    bits: u32,
    extra_run: bool,
    run: usize,
    level: i32,
}

const fn extra(bits: u32, extra_run: bool, run: usize, level: i32) -> AcExtra {
    AcExtra { bits, extra_run, run, level }
}

/// AC symbols 46..72: a base run / level and the bits that extend one of them.
const AC_EXTRA: [AcExtra; 27] = [
    extra(3, true, 16, 0),
    extra(3, true, 24, 0),
    extra(2, true, 4, 1),
    extra(3, true, 8, 1),
    extra(5, true, 32, 0),
    extra(4, true, 16, 1),
    extra(2, false, 0, 4),
    extra(2, false, 0, 8),
    extra(2, false, 0, 12),
    extra(3, false, 0, 16),
    extra(3, false, 0, 24),
    extra(2, false, 1, 3),
    extra(3, false, 1, 7),
    extra(2, true, 16, 0),
    extra(2, true, 20, 0),
    extra(2, true, 24, 0),
    extra(2, true, 28, 0),
    extra(4, true, 32, 0),
    extra(4, true, 48, 0),
    extra(2, true, 4, 1),
    extra(3, true, 8, 1),
    extra(4, true, 16, 1),
    extra(2, false, 0, 4),
    extra(3, false, 0, 8),
    extra(4, false, 0, 16),
    extra(2, false, 1, 3),
    extra(3, false, 1, 7),
];

/// AC symbols 73 / 74: run (high nibble) and level (low nibble) chosen by five bits.
const RUN_LEVEL_MIX: [u8; 32] = [
    0x22, 0x32, 0x33, 0x53, 0x23, 0x42, 0x43, 0x63, 0x24, 0x52, 0x34, 0x73, 0x25, 0x62, 0x44, 0x83,
    0x26, 0x72, 0x35, 0x54, 0x27, 0x82, 0x45, 0x64, 0x28, 0x92, 0x36, 0x74, 0x29, 0xA2, 0x46, 0x84,
];

const DC_OFFSET: [i32; 17] = [0, 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193];

const QUANT_MATRIX: [i32; 64] = [
    256, 256, 256, 256, 256, 256, 259, 262, 265, 269, 272, 275, 278, 282, 285, 288,
    292, 295, 299, 303, 306, 310, 314, 317, 321, 325, 329, 333, 337, 341, 345, 349,
    353, 358, 362, 366, 371, 375, 379, 384, 389, 393, 398, 403, 408, 413, 417, 422,
    428, 433, 438, 443, 448, 454, 459, 465, 470, 476, 482, 488, 493, 499, 505, 511,
];

/// The coded orientation, mapped through the orientation predicted from the neighbours.
const ORIENT_MAP: [[u8; 12]; 3] = [
    [0, 8, 4, 10, 11, 2, 6, 9, 1, 3, 5, 7],
    [4, 0, 8, 11, 10, 3, 5, 2, 6, 9, 1, 7],
    [8, 0, 4, 10, 11, 1, 7, 2, 6, 9, 3, 5],
];

/// Weights of the top and left edges for the smooth (orientation 0) prediction, per sample.
const ZERO_WEIGHTS: [i32; 128] = [
    640, 640, 669, 480, 708, 354, 748, 257, 792, 198, 760, 143, 808, 101, 772, 72,
    480, 669, 537, 537, 598, 416, 661, 316, 719, 250, 707, 185, 768, 134, 745, 97,
    354, 708, 416, 598, 488, 488, 564, 388, 634, 317, 642, 241, 716, 179, 706, 132,
    257, 748, 316, 661, 388, 564, 469, 469, 543, 395, 571, 311, 655, 238, 660, 180,
    198, 792, 250, 719, 317, 634, 395, 543, 469, 469, 507, 380, 597, 299, 616, 231,
    161, 855, 206, 788, 266, 710, 340, 623, 411, 548, 455, 455, 548, 366, 576, 288,
    122, 972, 159, 914, 211, 842, 276, 758, 341, 682, 389, 584, 483, 483, 520, 390,
    110, 1172, 144, 1107, 193, 1028, 254, 932, 317, 846, 366, 731, 458, 611, 499, 499,
];

/// Decoder state of one X8 picture.
pub struct IntraX8 {
    mb_w: usize,
    quant: i32,
    dquant: i32,
    qsum: i32,
    quant_dc_chroma: i32,
    divide_dc_luma: i32,
    divide_dc_chroma: i32,
    use_quant_matrix: bool,
    loop_filter: bool,
    ac_table: [Option<(usize, usize, usize)>; 4],
    dc_table: [Option<(usize, usize)>; 3],
    orient_table: Option<(bool, usize)>,
    /// Per luma block of the row pair: coefficient count (high bits) and orientation class.
    prediction: Vec<u8>,
    block: [i16; 64],
    edge: [u8; 48],
    bx: usize,
    by: usize,
    edges: usize,
    orient: usize,
    raw_orient: usize,
    chroma_orient: usize,
    est_run: usize,
    flat_dc: bool,
    predicted_dc: i32,
}

impl Default for IntraX8 {
    fn default() -> Self {
        Self {
            mb_w: 0,
            quant: 0,
            dquant: 0,
            qsum: 0,
            quant_dc_chroma: 0,
            divide_dc_luma: 0,
            divide_dc_chroma: 0,
            use_quant_matrix: false,
            loop_filter: false,
            ac_table: [None; 4],
            dc_table: [None; 3],
            orient_table: None,
            prediction: Vec::new(),
            block: [0; 64],
            edge: [0; 48],
            bx: 0,
            by: 0,
            edges: 0,
            orient: 0,
            raw_orient: 0,
            chroma_orient: 0,
            est_run: 0,
            flat_dc: false,
            predicted_dc: 0,
        }
    }
}

impl IntraX8 {
    /// Decodes a picture of `mb_w` x `mb_h` macroblocks from `r` into `planes` (Y, Cb, Cr).
    /// False when the data is damaged or ends early; the blocks before stay decoded.
    #[allow(clippy::too_many_arguments)]
    pub fn decode<R: MsbBits>(
        &mut self,
        r: &mut R,
        planes: [X8Plane; 3],
        mb_w: usize,
        mb_h: usize,
        quant: X8Quant,
        loop_filter: bool,
    ) -> bool {
        self.mb_w = mb_w;
        self.dquant = quant.dquant;
        self.quant = quant.dquant >> 1;
        if self.quant <= 0 {
            return false;
        }
        self.qsum = quant.qsum;
        self.loop_filter = loop_filter;
        self.use_quant_matrix = r.read_flag();
        self.divide_dc_luma = ((1 << 16) + (self.quant >> 1)) / self.quant;
        if self.quant < 5 {
            self.quant_dc_chroma = self.quant;
            self.divide_dc_chroma = self.divide_dc_luma;
        } else {
            self.quant_dc_chroma = self.quant + ((self.quant + 3) >> 3);
            self.divide_dc_chroma = ((1 << 16) + (self.quant_dc_chroma >> 1)) / self.quant_dc_chroma;
        }
        self.ac_table = [None; 4];
        self.dc_table = [None; 3];
        self.orient_table = None;
        self.prediction.clear();
        self.prediction.resize(mb_w * 4, 0);

        for by in 0..mb_h * 2 {
            self.by = by;
            if r.bits_left() <= 0 {
                return false;
            }
            for bx in 0..mb_w * 2 {
                self.bx = bx;
                self.luma_prediction();
                let luma = planes[0].block(bx, by);
                if !self.spatial_predictor(r, luma, planes[0].stride, false)
                    || !self.decode_block(r, luma, planes[0].stride, false)
                {
                    return false;
                }
                if (bx & by & 1) != 0 {
                    self.chroma_prediction();
                    for plane in &planes[1..] {
                        let dst = plane.block(bx >> 1, by >> 1);
                        self.spatial_predictor(r, dst, plane.stride, true);
                        if !self.decode_block(r, dst, plane.stride, true) {
                            return false;
                        }
                    }
                }
            }
        }
        true
    }

    fn select_ac<R: MsbBits>(&mut self, r: &mut R, mode: usize) {
        if self.ac_table[mode].is_none() {
            let index = r.read_bits(3) as usize;
            self.ac_table[mode] = Some((usize::from(self.quant < 13), mode >> 1, index));
        }
    }

    /// The next coefficient's (run, level, last).
    fn ac_coefficient<R: MsbBits>(&self, r: &mut R, mode: usize) -> Option<(usize, i32, bool)> {
        let (q, m, index) = self.ac_table[mode]?;
        let mut i = codes().ac[q][m][index].decode(r);
        if i < 0 {
            return None;
        }
        if i < 46 {
            let last = i > 22;
            if last {
                i -= 23;
            }
            let level = (0xE50000 >> (i & 0x1E)) & 3;
            let mask = 0x01030F >> (level << 3);
            return Some(((i & mask) as usize, level, last));
        }
        if i < 73 {
            let entry = AC_EXTRA[(i - 46) as usize];
            let bits = r.read_bits(entry.bits) as i32;
            let run_mask = if entry.extra_run { 0xFF } else { 0 };
            let run = entry.run + (bits & run_mask) as usize;
            let level = entry.level + (bits & !run_mask);
            return Some((run, level, i - 46 > 12));
        }
        if i < 75 {
            let mixed = RUN_LEVEL_MIX[r.read_bits(5) as usize];
            return Some(((mixed >> 4) as usize, (mixed & 0x0F) as i32, (i & 1) == 0));
        }
        let level = r.read_bits(7 - 3 * (i as u32 & 1)) as i32;
        let run = r.read_bits(6) as usize;
        Some((run, level, r.read_flag()))
    }

    /// The DC level and whether it is the block's only coefficient.
    fn dc_level<R: MsbBits>(&mut self, r: &mut R, mode: usize) -> Option<(i32, bool)> {
        let (q, index) = match self.dc_table[mode] {
            Some(t) => t,
            None => {
                let t = (usize::from(self.quant < 13), r.read_bits(3) as usize);
                self.dc_table[mode] = Some(t);
                t
            }
        };
        let mut i = codes().dc[q][index].decode(r);
        if i < 0 {
            return None;
        }
        let last = i > 16;
        if last {
            i -= 17;
        }
        if i == 0 {
            return Some((0, last));
        }
        let mut c = (i + 1) >> 1;
        if c > 1 {
            c -= 1;
        }
        let bits = r.read_bits(c as u32) as i32;
        let magnitude = DC_OFFSET[i as usize] + (bits >> 1);
        Some((if (bits & 1) != 0 { -magnitude } else { magnitude }, last))
    }

    fn orientation<R: MsbBits>(&mut self, r: &mut R) -> i32 {
        let (low, index) = match self.orient_table {
            Some(t) => t,
            None => {
                let low = self.quant < 13;
                let t = (low, r.read_bits(if low { 2 } else { 1 }) as usize);
                self.orient_table = Some(t);
                t
            }
        };
        let codes = codes();
        if low { codes.orient_low[index].decode(r) } else { codes.orient_high[index].decode(r) }
    }

    fn luma_prediction(&mut self) {
        let (bx, by) = (self.bx, self.by);
        self.edges = usize::from(bx == 0) | (usize::from(by == 0) << 1) | (usize::from(bx >= 2 * self.mb_w - 1) << 2);
        let odd = by & 1;
        match self.edges & 3 {
            1 => {
                self.est_run = (self.prediction[1 - odd] >> 2) as usize;
                self.orient = 1;
                return;
            }
            2 => {
                self.est_run = (self.prediction[2 * bx - 2] >> 2) as usize;
                self.orient = 2;
                return;
            }
            3 => {
                self.est_run = 16;
                self.orient = 0;
                return;
            }
            _ => {}
        }
        let mut b = self.prediction[2 * bx + 1 - odd] as usize;
        let mut a = self.prediction[2 * bx - 2 + odd] as usize;
        let c = self.prediction[2 * bx - 2 + 1 - odd] as usize;
        let mut run = a.min(b);
        if (bx & by) != 0 {
            run = c.min(run);
        }
        self.est_run = run >> 2;
        a &= 3;
        b &= 3;
        let i = (0xFFEA_F4C4u32 >> (2 * b + 8 * a)) & 3;
        self.orient = if i != 3 {
            i as usize
        } else {
            ((0xFFEAD8u32 >> (2 * (c & 3) + 8 * usize::from(self.quant > 12))) & 3) as usize
        };
    }

    fn chroma_prediction(&mut self) {
        let (bx, by) = (self.bx, self.by);
        self.edges = usize::from((bx >> 1) == 0) | (usize::from((by >> 1) == 0) << 1) | (usize::from(bx >= 2 * self.mb_w - 1) << 2);
        self.raw_orient = 0;
        self.chroma_orient = if (self.edges & 3) != 0 {
            4 << ((0xCC >> self.edges) & 1)
        } else {
            ((self.prediction[2 * bx - 2] & 3) as usize) << 2
        };
    }

    /// Gathers the block's neighbours into `self.edge` and chooses its orientation (reading it
    /// for luma blocks when the neighbours are not flat). False when the coded orientation is
    /// out of range.
    fn spatial_predictor<R: MsbBits>(&mut self, r: &mut R, dst: *const u8, stride: usize, chroma: bool) -> bool {
        // `edge` layout: [0..8] the column two left of the block, [8..16] the column left of it,
        // [16] the corner, [17..33] the row above (and above right), [33..41] two rows above.
        const LEFT2: usize = 0;
        const LEFT: usize = 8;
        const CORNER: usize = 16;
        const ABOVE: usize = 17;
        const ABOVE_RIGHT: usize = 25;
        const ABOVE2: usize = 33;

        let s = &mut self.edge;
        let edges = self.edges;
        let mut range = 0i32;
        let mut sum = 0i32;
        if (edges & 3) == 3 {
            sum = 0x80 * (8 + 1 + 8 + 2);
            s[..41].fill(0x80);
        } else {
            let mut min = 256i32;
            let mut max = -1i32;
            unsafe {
                if (edges & 1) == 0 {
                    let mut p = dst.offset(-1);
                    for i in (0..8).rev() {
                        s[LEFT2 + i] = *p.offset(-1);
                        let v = *p;
                        sum += v as i32;
                        min = min.min(v as i32);
                        max = max.max(v as i32);
                        s[LEFT + i] = v;
                        p = p.add(stride);
                    }
                }
                if (edges & 2) == 0 {
                    let p = dst.sub(stride);
                    let mut last = 0u8;
                    for i in 0..8 {
                        last = *p.add(i);
                        sum += last as i32;
                        min = min.min(last as i32);
                        max = max.max(last as i32);
                    }
                    if (edges & 4) != 0 {
                        s[ABOVE_RIGHT..ABOVE_RIGHT + 8].fill(last);
                        std::ptr::copy_nonoverlapping(p, s[ABOVE..].as_mut_ptr(), 8);
                    } else {
                        std::ptr::copy_nonoverlapping(p, s[ABOVE..].as_mut_ptr(), 16);
                    }
                    std::ptr::copy_nonoverlapping(p.sub(stride), s[ABOVE2..].as_mut_ptr(), 8);
                }
                if (edges & 3) != 0 {
                    let avg = ((sum + 4) >> 3) as u8;
                    if (edges & 1) != 0 {
                        s[LEFT2..LEFT2 + 17].fill(avg);
                    } else {
                        s[CORNER..CORNER + 25].fill(avg);
                    }
                    sum += avg as i32 * 9;
                } else {
                    s[CORNER] = *dst.sub(stride + 1);
                    sum += s[CORNER] as i32;
                }
            }
            range = max - min;
            sum += s[ABOVE_RIGHT] as i32 + s[ABOVE_RIGHT + 1] as i32;
        }

        let quant = if chroma {
            self.orient = self.chroma_orient;
            self.quant_dc_chroma
        } else {
            self.quant
        };
        self.flat_dc = false;
        if range < quant || range < 3 {
            self.orient = 0;
            if range < 3 {
                self.flat_dc = true;
                self.predicted_dc = ((sum + 9) * 6899) >> 17;
            }
        }
        if chroma {
            return true;
        }
        if range < 2 * self.quant {
            if (edges & 3) == 0 {
                if self.orient == 1 {
                    self.orient = 11;
                } else if self.orient == 2 {
                    self.orient = 10;
                }
            } else {
                self.orient = 0;
            }
            self.raw_orient = 0;
        } else {
            let raw = self.orientation(r);
            if !(0..12).contains(&raw) {
                return false;
            }
            self.raw_orient = raw as usize;
            self.orient = ORIENT_MAP[self.orient][raw as usize] as usize;
        }
        true
    }

    fn decode_block<R: MsbBits>(&mut self, r: &mut R, dst: *mut u8, stride: usize, chroma: bool) -> bool {
        self.block = [0; 64];
        let dc_mode = if chroma { 2 } else { usize::from(self.est_run != 0) };
        let Some((mut dc_level, last)) = self.dc_level(r, dc_mode) else {
            return false;
        };
        let mut n = 0usize;
        let mut zeros_only = false;
        let mut placed = false;

        if !last {
            let mut use_matrix = self.use_quant_matrix;
            let (mut ac_mode, est_run) = if chroma {
                (1, 64)
            } else {
                if self.raw_orient < 3 {
                    use_matrix = false;
                }
                if self.raw_orient > 4 {
                    (0, 64)
                } else if self.est_run > 1 {
                    (2, self.est_run)
                } else {
                    (3, 64)
                }
            };
            self.select_ac(r, ac_mode);
            let scan_index = (0x928548usize >> (2 * self.orient)) & 3;
            let scan = &SCAN8X8[if scan_index == 0 { 0 } else { scan_index + 1 }];
            let mut pos = 0usize;
            loop {
                n += 1;
                if n >= est_run {
                    ac_mode = 3;
                    self.select_ac(r, 3);
                }
                let Some((run, level, is_last)) = self.ac_coefficient(r, ac_mode) else {
                    return false;
                };
                pos += run + 1;
                if pos > 63 {
                    return false;
                }
                let mut level = (level + 1) * self.dquant + self.qsum;
                if r.read_flag() {
                    level = -level;
                }
                if use_matrix {
                    level = (level * QUANT_MATRIX[pos]) >> 8;
                }
                self.block[scan[pos] as usize] = level as i16;
                if is_last {
                    break;
                }
            }
        } else if self.flat_dc && (-1..=1).contains(&dc_level) {
            let (divide, dc_quant) =
                if chroma { (self.divide_dc_chroma, self.quant_dc_chroma) } else { (self.divide_dc_luma, self.quant) };
            dc_level += (self.predicted_dc * divide + (1 << 12)) >> 13;
            fill(dst, stride, ((dc_level * dc_quant + 4) >> 3).clamp(0, 255) as u8);
            placed = true;
        } else {
            zeros_only = dc_level == 0;
        }

        if !placed {
            self.block[0] = (dc_level * if chroma { self.quant_dc_chroma } else { self.quant }) as i16;
            if !(-1..=1).contains(&dc_level) && (self.edges & 3) != 3 {
                let direction = (0x6A017Cu32 >> (self.orient * 2)) & 3;
                if direction != 3 {
                    let dc = self.block[0] as i32;
                    ac_compensation(&mut self.block, direction as usize, dc);
                }
            }
            if self.flat_dc {
                fill(dst, stride, self.predicted_dc as u8);
            } else {
                spatial_compensation(self.orient, &self.edge, dst, stride);
            }
            if !zeros_only {
                unsafe { dovo_x8_idct_add(self.block.as_mut_ptr(), dst, stride as isize) };
            }
        }

        if !chroma {
            let o = self.orient;
            self.prediction[self.bx * 2 + (self.by & 1)] =
                ((n << 2) + usize::from(o == 4) + if o == 8 { 2 } else { 0 }) as u8;
        }

        if self.loop_filter {
            if !((self.edges & 2) != 0 || (zeros_only && (self.orient | 4) == 4)) {
                unsafe { dovo_x8_loop_filter(dst, stride as isize, 1, self.quant) };
            }
            if !((self.edges & 1) != 0 || (zeros_only && (self.orient | 8) == 8)) {
                unsafe { dovo_x8_loop_filter(dst, 1, stride as isize, self.quant) };
            }
        }
        true
    }
}

fn fill(dst: *mut u8, stride: usize, value: u8) {
    for y in 0..8 {
        unsafe { std::ptr::write_bytes(dst.add(y * stride), value, 8) };
    }
}

/// Removes from the coefficients the part of the DC a directional prediction already carries.
fn ac_compensation(b: &mut [i16; 64], direction: usize, dc: i32) {
    let t = |k: i32| -> i16 { ((k * dc + 0x8000) >> 16) as i16 };
    let at = |x: usize, y: usize| x + y * 8;
    let sub = |b: &mut [i16; 64], points: &[(usize, usize)], v: i16| {
        for &(x, y) in points {
            b[at(x, y)] = b[at(x, y)].wrapping_sub(v);
        }
    };
    match direction {
        0 => {
            sub(b, &[(1, 0), (0, 1)], t(3811));
            sub(b, &[(2, 0), (0, 2)], t(487));
            sub(b, &[(3, 0), (0, 3)], t(506));
            let v = t(135);
            sub(b, &[(4, 0), (0, 4)], v);
            sub(b, &[(2, 1), (1, 2), (3, 1), (1, 3)], v.wrapping_neg());
            sub(b, &[(5, 0), (0, 5)], t(173));
            let v = t(61);
            sub(b, &[(6, 0), (0, 6)], v);
            sub(b, &[(5, 1), (1, 5)], v.wrapping_neg());
            let v = t(42);
            sub(b, &[(7, 0), (0, 7)], v);
            sub(b, &[(4, 1), (1, 4), (4, 4)], v.wrapping_neg());
            sub(b, &[(1, 1)], t(1084).wrapping_neg());
        }
        1 => {
            sub(b, &[(0, 1)], t(6269));
            sub(b, &[(0, 3)], t(708));
            sub(b, &[(0, 5)], t(172));
            sub(b, &[(0, 7)], t(73));
        }
        _ => {
            sub(b, &[(1, 0)], t(6269));
            sub(b, &[(3, 0)], t(708));
            sub(b, &[(5, 0)], t(172));
            sub(b, &[(7, 0)], t(73));
        }
    }
}

/// Predicts the 8x8 block at `dst` from the gathered neighbours `s` in direction `orient`.
fn spatial_compensation(orient: usize, src: &[u8; 48], dst: *mut u8, stride: usize) {
    const LEFT2: usize = 0;
    const LEFT: usize = 8;
    const CORNER: usize = 16;
    const ABOVE: usize = 17;
    const ABOVE2: usize = 33;

    #[inline(always)]
    fn fill_with(dst: *mut u8, stride: usize, f: impl Fn(usize, usize) -> i32) {
        for y in 0..8 {
            for x in 0..8 {
                unsafe { *dst.add(y * stride + x) = f(x, y) as u8 };
            }
        }
    }
    let s = |i: usize| src[i] as i32;
    match orient {
        0 => {
            // Each edge sample spreads to every position along the edge, halving per two steps;
            // odd distances weigh in at 1/sqrt(2).
            let spread = |edge: &mut [i32; 8], samples: &mut dyn Iterator<Item = (usize, i32, usize)>| {
                let mut odd = [0i32; 8];
                for (i, a, first) in samples {
                    for (j, (e, o)) in edge.iter_mut().zip(odd.iter_mut()).enumerate().skip(first) {
                        let p = i.abs_diff(j);
                        *(if p & 1 == 0 { e } else { o }) += a >> (p >> 1);
                    }
                }
                for (e, o) in edge.iter_mut().zip(odd) {
                    *e = (*e + ((o * 181 + 128) >> 8)) & 0xFFFF;
                }
            };
            let mut left = [0i32; 8];
            let mut top = [0i32; 8];
            spread(&mut left, &mut (0..8).map(|i| (i, s(LEFT + 7 - i) << 4, 0)));
            spread(&mut top, &mut (0..12).map(|i| (i, s(ABOVE + i) << 4, if i < 8 { 0 } else if i < 10 { 5 } else { 7 })));
            fill_with(dst, stride, |x, y| {
                (top[x] * ZERO_WEIGHTS[y * 16 + x * 2] + left[y] * ZERO_WEIGHTS[y * 16 + x * 2 + 1] + 0x8000) >> 16
            });
        }
        1 => fill_with(dst, stride, |x, y| s(ABOVE + (2 * y + x + 2).min(15))),
        2 => fill_with(dst, stride, |x, y| s(ABOVE + 1 + y + x)),
        3 => fill_with(dst, stride, |x, y| s(ABOVE + ((y + 1) >> 1) + x)),
        4 => fill_with(dst, stride, |x, _| (s(ABOVE + x) + s(ABOVE2 + x) + 1) >> 1),
        5 => fill_with(dst, stride, |x, y| {
            if 2 * x < y { s(LEFT + 9 + 2 * x - y) } else { s(ABOVE + x - ((y + 1) >> 1)) }
        }),
        6 => fill_with(dst, stride, |x, y| s(CORNER + x - y)),
        7 => fill_with(dst, stride, |x, y| {
            if x > 2 * y {
                let d = x - 2 * y;
                (s(CORNER - 1 + d) + s(CORNER + d) + 1) >> 1
            } else {
                s(LEFT + 8 - y + (x >> 1))
            }
        }),
        8 => fill_with(dst, stride, |_, y| (s(LEFT2 + 7 - y) + s(LEFT + 7 - y) + 1) >> 1),
        9 => fill_with(dst, stride, |x, y| s(LEFT + 6 - (x + y).min(6))),
        10 => fill_with(dst, stride, |x, y| (s(LEFT + 7 - y) * (8 - x as i32) + s(ABOVE + x) * x as i32 + 4) >> 3),
        _ => fill_with(dst, stride, |x, y| (s(LEFT + 7 - y) * y as i32 + s(ABOVE + x) * (8 - y as i32) + 4) >> 3),
    }
}
