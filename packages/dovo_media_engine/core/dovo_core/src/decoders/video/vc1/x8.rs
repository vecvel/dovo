use std::sync::OnceLock;

use crate::kernels::{dovo_x8_idct_add, dovo_x8_loop_filter};

use super::bits::Vc1Vlc;
use super::context::Vc1Context;
use super::tables::SCAN8X8;
use super::x8_tables::{AC, DC, ORIENT_HIGH_QUANT, ORIENT_LOW_QUANT};

pub struct Vc1IntraX8Codes {
    /// [quant < 13][0 intra / 1 inter mode pair][table]
    pub ac: [[[Vc1Vlc; 8]; 2]; 2],
    /// [quant < 13][table]
    pub dc: [[Vc1Vlc; 8]; 2],
    /// [quant < 13] -> two high-quant, four low-quant tables
    pub orient_high: [Vc1Vlc; 2],
    pub orient_low: [Vc1Vlc; 4],
}

impl Vc1IntraX8Codes {
    pub fn shared() -> &'static Self {
        static SHARED: OnceLock<Vc1IntraX8Codes> = OnceLock::new();
        SHARED.get_or_init(Self::build)
    }

    fn build_tables(data: &[u8], count: usize, symbols: usize) -> Vec<Vc1Vlc> {
        (0..count)
            .map(|t| {
                let mut codes = Vec::with_capacity(symbols);
                let mut lengths = Vec::with_capacity(symbols);
                let mut values = Vec::with_capacity(symbols);
                let mut code: u64 = 0;
                for k in 0..symbols {
                    let symbol = data[(t * symbols + k) * 2];
                    let length = data[(t * symbols + k) * 2 + 1];
                    codes.push((code >> (32 - length as u64)) as u32);
                    lengths.push(length);
                    values.push(symbol as i32);
                    code += 1u64 << (32 - length as u64);
                }
                Vc1Vlc::from_codes_bits_symbols(&codes, &lengths, &values, 9)
            })
            .collect()
    }

    fn build() -> Self {
        let mut ac_all = Self::build_tables(&AC, 32, 77).into_iter();
        let ac = std::array::from_fn(|_| {
            std::array::from_fn(|_| std::array::from_fn(|_| ac_all.next().unwrap()))
        });
        let mut dc_all = Self::build_tables(&DC, 16, 34).into_iter();
        let dc = std::array::from_fn(|_| std::array::from_fn(|_| dc_all.next().unwrap()));
        let mut oh = Self::build_tables(&ORIENT_HIGH_QUANT, 2, 12).into_iter();
        let orient_high = std::array::from_fn(|_| oh.next().unwrap());
        let mut ol = Self::build_tables(&ORIENT_LOW_QUANT, 4, 12).into_iter();
        let orient_low = std::array::from_fn(|_| ol.next().unwrap());
        Self {
            ac,
            dc,
            orient_high,
            orient_low,
        }
    }
}

#[derive(Default)]
struct X8State {
    quant: i32,
    dquant: i32,
    qsum: i32,
    quant_dc_chroma: i32,
    divide_quant_dc_luma: i32,
    divide_quant_dc_chroma: i32,
    use_quant_matrix: bool,
    loop_filter: bool,
    ac_table: [Option<(usize, usize, usize)>; 4],
    dc_table: [Option<(usize, usize)>; 3],
    orient_table: Option<(bool, usize)>,
    prediction: Vec<u8>,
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

#[derive(Clone, Copy)]
struct X8AcExtra {
    bits: i32,
    extra_run: bool,
    run: usize,
    level: i32,
}

const X8_AC_EXTRA: [X8AcExtra; 27] = [
    X8AcExtra { bits: 3, extra_run: true, run: 16, level: 0 },
    X8AcExtra { bits: 3, extra_run: true, run: 24, level: 0 },
    X8AcExtra { bits: 2, extra_run: true, run: 4, level: 1 },
    X8AcExtra { bits: 3, extra_run: true, run: 8, level: 1 },
    X8AcExtra { bits: 5, extra_run: true, run: 32, level: 0 },
    X8AcExtra { bits: 4, extra_run: true, run: 16, level: 1 },
    X8AcExtra { bits: 2, extra_run: false, run: 0, level: 4 },
    X8AcExtra { bits: 2, extra_run: false, run: 0, level: 8 },
    X8AcExtra { bits: 2, extra_run: false, run: 0, level: 12 },
    X8AcExtra { bits: 3, extra_run: false, run: 0, level: 16 },
    X8AcExtra { bits: 3, extra_run: false, run: 0, level: 24 },
    X8AcExtra { bits: 2, extra_run: false, run: 1, level: 3 },
    X8AcExtra { bits: 3, extra_run: false, run: 1, level: 7 },
    X8AcExtra { bits: 2, extra_run: true, run: 16, level: 0 },
    X8AcExtra { bits: 2, extra_run: true, run: 20, level: 0 },
    X8AcExtra { bits: 2, extra_run: true, run: 24, level: 0 },
    X8AcExtra { bits: 2, extra_run: true, run: 28, level: 0 },
    X8AcExtra { bits: 4, extra_run: true, run: 32, level: 0 },
    X8AcExtra { bits: 4, extra_run: true, run: 48, level: 0 },
    X8AcExtra { bits: 2, extra_run: true, run: 4, level: 1 },
    X8AcExtra { bits: 3, extra_run: true, run: 8, level: 1 },
    X8AcExtra { bits: 4, extra_run: true, run: 16, level: 1 },
    X8AcExtra { bits: 2, extra_run: false, run: 0, level: 4 },
    X8AcExtra { bits: 3, extra_run: false, run: 0, level: 8 },
    X8AcExtra { bits: 4, extra_run: false, run: 0, level: 16 },
    X8AcExtra { bits: 2, extra_run: false, run: 1, level: 3 },
    X8AcExtra { bits: 3, extra_run: false, run: 1, level: 7 },
];

const X8_RUN_LEVEL_MIX: [u8; 32] = [
    0x22, 0x32, 0x33, 0x53, 0x23, 0x42, 0x43, 0x63, 0x24, 0x52, 0x34, 0x73, 0x25, 0x62, 0x44, 0x83,
    0x26, 0x72, 0x35, 0x54, 0x27, 0x82, 0x45, 0x64, 0x28, 0x92, 0x36, 0x74, 0x29, 0xA2, 0x46, 0x84,
];

const X8_DC_OFFSET: [i32; 17] = [0, 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193];

const X8_QUANT_MATRIX: [i32; 64] = [
    256, 256, 256, 256, 256, 256, 259, 262, 265, 269, 272, 275, 278, 282, 285, 288,
    292, 295, 299, 303, 306, 310, 314, 317, 321, 325, 329, 333, 337, 341, 345, 349,
    353, 358, 362, 366, 371, 375, 379, 384, 389, 393, 398, 403, 408, 413, 417, 422,
    428, 433, 438, 443, 448, 454, 459, 465, 470, 476, 482, 488, 493, 499, 505, 511,
];

const X8_ORIENT_MAP: [[u8; 12]; 3] = [
    [0, 8, 4, 10, 11, 2, 6, 9, 1, 3, 5, 7],
    [4, 0, 8, 11, 10, 3, 5, 2, 6, 9, 1, 7],
    [8, 0, 4, 10, 11, 1, 7, 2, 6, 9, 3, 5],
];

const X8_ZERO_WEIGHTS: [i32; 128] = [
    640, 640, 669, 480, 708, 354, 748, 257, 792, 198, 760, 143, 808, 101, 772, 72,
    480, 669, 537, 537, 598, 416, 661, 316, 719, 250, 707, 185, 768, 134, 745, 97,
    354, 708, 416, 598, 488, 488, 564, 388, 634, 317, 642, 241, 716, 179, 706, 132,
    257, 748, 316, 661, 388, 564, 469, 469, 543, 395, 571, 311, 655, 238, 660, 180,
    198, 792, 250, 719, 317, 634, 395, 543, 469, 469, 507, 380, 597, 299, 616, 231,
    161, 855, 206, 788, 266, 710, 340, 623, 411, 548, 455, 455, 548, 366, 576, 288,
    122, 972, 159, 914, 211, 842, 276, 758, 341, 682, 389, 584, 483, 483, 520, 390,
    110, 1172, 144, 1107, 193, 1028, 254, 932, 317, 846, 366, 731, 458, 611, 499, 499,
];

impl Vc1Context {
    pub fn decode_x8_picture(&mut self) -> bool {
        let mut st = X8State {
            dquant: 2 * self.pq + self.halfpq,
            ..X8State::default()
        };
        st.quant = st.dquant >> 1;
        if st.quant <= 0 {
            return false;
        }
        st.qsum = if self.pquantizer == 0 { self.pq } else { 0 };
        st.loop_filter = self.seq.loop_filter;
        st.use_quant_matrix = self.bits.flag();
        st.divide_quant_dc_luma = ((1 << 16) + (st.quant >> 1)) / st.quant;
        if st.quant < 5 {
            st.quant_dc_chroma = st.quant;
            st.divide_quant_dc_chroma = st.divide_quant_dc_luma;
        } else {
            st.quant_dc_chroma = st.quant + ((st.quant + 3) >> 3);
            st.divide_quant_dc_chroma = ((1 << 16) + (st.quant_dc_chroma >> 1)) / st.quant_dc_chroma;
        }
        st.prediction = vec![0u8; self.mb_width * 4];
        let mut scratch = [0u8; 48];

        for by in 0..(self.mb_height * 2) {
            st.by = by;
            if self.bits.bits_left() <= 0 {
                return false;
            }
            for bx in 0..(self.mb_width * 2) {
                st.bx = bx;
                self.x8_luma_prediction(&mut st);
                let luma_stride = self.cur.frame.y.stride;
                let luma_ptr = self.cur.frame.y.ptr_mut((bx * 8) as isize, (by * 8) as isize);
                if !self.x8_spatial_predictor(&mut st, luma_ptr, luma_stride, 0, &mut scratch) {
                    return false;
                }
                if !self.x8_decode_block(&mut st, luma_ptr, luma_stride, 0, &scratch) {
                    return false;
                }
                if (bx & by & 1) != 0 {
                    self.x8_chroma_prediction(&mut st);
                    for c in 1..=2 {
                        let plane = self.cur.frame.plane_mut(c);
                        let stride = plane.stride;
                        let dst = plane.ptr_mut(((bx >> 1) * 8) as isize, ((by >> 1) * 8) as isize);
                        let _ = self.x8_spatial_predictor(&mut st, dst, stride, c, &mut scratch);
                        if !self.x8_decode_block(&mut st, dst, stride, c, &scratch) {
                            return false;
                        }
                    }
                }
            }
        }
        true
    }

    fn x8_select_ac(&mut self, st: &mut X8State, mode: usize) {
        if st.ac_table[mode].is_some() {
            return;
        }
        let q = if st.quant < 13 { 1 } else { 0 };
        let idx = self.bits.read(3).clamp(0, 7) as usize;
        st.ac_table[mode] = Some((q, mode >> 1, idx));
    }

    fn x8_ac_coefficient(&mut self, st: &X8State, mode: usize) -> Option<(usize, i32, bool)> {
        let (q, m, idx) = st.ac_table[mode]?;
        let table = &Vc1IntraX8Codes::shared().ac[q][m][idx];
        let mut i = self.bits.vlc(table);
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
            let entry = X8_AC_EXTRA[(i - 46) as usize];
            let extra = self.bits.read(entry.bits);
            let run_mask = if entry.extra_run { 0xFF } else { 0 };
            let run = entry.run + (extra & run_mask) as usize;
            let level = entry.level + (extra & !run_mask);
            return Some((run, level, i - 46 > 12));
        }
        if i < 75 {
            let mixed = X8_RUN_LEVEL_MIX[(self.bits.read(5) as usize) & 31];
            return Some(((mixed >> 4) as usize, (mixed & 0x0F) as i32, (i & 1) == 0));
        }
        let level = self.bits.read(7 - 3 * (i & 1));
        let run = self.bits.read(6) as usize;
        Some((run, level, self.bits.flag()))
    }

    fn x8_dc_level(&mut self, st: &mut X8State, mode: usize) -> Option<(i32, bool)> {
        if st.dc_table[mode].is_none() {
            let q = if st.quant < 13 { 1 } else { 0 };
            let idx = self.bits.read(3).clamp(0, 7) as usize;
            st.dc_table[mode] = Some((q, idx));
        }
        let (q, idx) = st.dc_table[mode].unwrap();
        let mut i = self.bits.vlc(&Vc1IntraX8Codes::shared().dc[q][idx]);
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
        let extra = self.bits.read(c);
        let mag = X8_DC_OFFSET[i as usize] + (extra >> 1);
        Some((if (extra & 1) != 0 { -mag } else { mag }, last))
    }

    fn x8_orientation(&mut self, st: &mut X8State) -> i32 {
        if st.orient_table.is_none() {
            let low = st.quant < 13;
            let idx = self.bits.read(if low { 2 } else { 1 }) as usize;
            st.orient_table = Some((low, idx));
        }
        let (low, idx) = st.orient_table.unwrap();
        let table = if low {
            &Vc1IntraX8Codes::shared().orient_low[idx]
        } else {
            &Vc1IntraX8Codes::shared().orient_high[idx]
        };
        self.bits.vlc(table)
    }

    fn x8_luma_prediction(&self, st: &mut X8State) {
        let bx = st.bx;
        let by = st.by;
        st.edges =
            usize::from(bx == 0) | (usize::from(by == 0) << 1) | (usize::from(bx >= 2 * self.mb_width - 1) << 2);
        let odd = by & 1;
        match st.edges & 3 {
            1 => {
                st.est_run = (st.prediction[1 - odd] >> 2) as usize;
                st.orient = 1;
                return;
            }
            2 => {
                st.est_run = (st.prediction[2 * bx - 2] >> 2) as usize;
                st.orient = 2;
                return;
            }
            3 => {
                st.est_run = 16;
                st.orient = 0;
                return;
            }
            _ => {}
        }
        let mut b = st.prediction[2 * bx + 1 - odd] as usize;
        let mut a = st.prediction[2 * bx - 2 + odd] as usize;
        let c = st.prediction[2 * bx - 2 + 1 - odd] as usize;
        let mut run = a.min(b);
        if (bx & by) != 0 {
            run = c.min(run);
        }
        st.est_run = run >> 2;
        a &= 3;
        b &= 3;
        let c3 = c & 3;
        let i = (0xFFEA_F4C4u32 >> (2 * b + 8 * a)) & 3;
        st.orient = if i != 3 {
            i as usize
        } else {
            ((0xFFEAD8u32 >> (2 * c3 + 8 * usize::from(st.quant > 12))) & 3) as usize
        };
    }

    fn x8_chroma_prediction(&self, st: &mut X8State) {
        let bx = st.bx;
        let by = st.by;
        st.edges = usize::from((bx >> 1) == 0)
            | (usize::from((by >> 1) == 0) << 1)
            | (usize::from(bx >= 2 * self.mb_width - 1) << 2);
        st.raw_orient = 0;
        if (st.edges & 3) != 0 {
            st.chroma_orient = 4 << ((0xCC >> st.edges) & 1);
            return;
        }
        st.chroma_orient = ((st.prediction[2 * bx - 2] & 3) as usize) << 2;
    }

    fn x8_spatial_predictor(
        &mut self,
        st: &mut X8State,
        dest: *const u8,
        stride: usize,
        chroma: usize,
        s: &mut [u8; 48],
    ) -> bool {
        const AREA1: usize = 0;
        const AREA2: usize = 8;
        const AREA3: usize = 16;
        const AREA4: usize = 17;
        const AREA5: usize = 25;
        const AREA6: usize = 33;

        let mut range = 0i32;
        let mut sum = 0i32;
        let edges = st.edges;
        if (edges & 3) == 3 {
            sum = 0x80 * (8 + 1 + 8 + 2);
            s[..41].fill(0x80);
        } else {
            let mut min_pix = 256i32;
            let mut max_pix = -1i32;
            if (edges & 1) == 0 {
                let mut p = unsafe { dest.offset(-1) };
                for i in (0..8).rev() {
                    s[AREA1 + i] = unsafe { *p.offset(-1) };
                    let v = unsafe { *p };
                    sum += v as i32;
                    min_pix = min_pix.min(v as i32);
                    max_pix = max_pix.max(v as i32);
                    s[AREA2 + i] = v;
                    p = unsafe { p.add(stride) };
                }
            }
            if (edges & 2) == 0 {
                let p = unsafe { dest.sub(stride) };
                let mut last = 0u8;
                for i in 0..8 {
                    last = unsafe { *p.add(i) };
                    sum += last as i32;
                    min_pix = min_pix.min(last as i32);
                    max_pix = max_pix.max(last as i32);
                }
                if (edges & 4) != 0 {
                    s[AREA5..AREA5 + 8].fill(last);
                    unsafe {
                        std::ptr::copy_nonoverlapping(p, s[AREA4..].as_mut_ptr(), 8);
                    }
                } else {
                    unsafe {
                        std::ptr::copy_nonoverlapping(p, s[AREA4..].as_mut_ptr(), 16);
                    }
                }
                unsafe {
                    std::ptr::copy_nonoverlapping(p.sub(stride), s[AREA6..].as_mut_ptr(), 8);
                }
            }
            if (edges & 3) != 0 {
                let avg = ((sum + 4) >> 3) as u8;
                if (edges & 1) != 0 {
                    s[AREA1..AREA1 + 17].fill(avg);
                } else {
                    s[AREA3..AREA3 + 25].fill(avg);
                }
                sum += (avg as i32) * 9;
            } else {
                let corner = unsafe { *dest.sub(stride + 1) };
                s[AREA3] = corner;
                sum += corner as i32;
            }
            range = max_pix - min_pix;
            sum += (s[AREA5] as i32) + (s[AREA5 + 1] as i32);
        }

        let quant = if chroma != 0 {
            st.orient = st.chroma_orient;
            st.quant_dc_chroma
        } else {
            st.quant
        };
        st.flat_dc = false;
        if range < quant || range < 3 {
            st.orient = 0;
            if range < 3 {
                st.flat_dc = true;
                st.predicted_dc = ((sum + 9) * 6899) >> 17;
            }
        }
        if chroma != 0 {
            return true;
        }
        if range < 2 * st.quant {
            if (edges & 3) == 0 {
                if st.orient == 1 {
                    st.orient = 11;
                } else if st.orient == 2 {
                    st.orient = 10;
                }
            } else {
                st.orient = 0;
            }
            st.raw_orient = 0;
        } else {
            let raw = self.x8_orientation(st);
            if !(0..12).contains(&raw) {
                return false;
            }
            st.raw_orient = raw as usize;
            st.orient = X8_ORIENT_MAP[st.orient][raw as usize] as usize;
        }
        true
    }

    fn x8_decode_block(
        &mut self,
        st: &mut X8State,
        dest: *mut u8,
        stride: usize,
        chroma: usize,
        scratch: &[u8; 48],
    ) -> bool {
        self.blocks[..64].fill(0);
        let dc_mode = if chroma != 0 {
            2
        } else if st.est_run != 0 {
            1
        } else {
            0
        };
        let Some((mut dc_level, mut last)) = self.x8_dc_level(st, dc_mode) else {
            return false;
        };
        let mut n = 0usize;
        let mut zeros_only = false;
        let mut placed = false;

        if !last {
            let mut use_matrix = st.use_quant_matrix;
            let (mut ac_mode, est_run) = if chroma != 0 {
                (1usize, 64usize)
            } else {
                if st.raw_orient < 3 {
                    use_matrix = false;
                }
                if st.raw_orient > 4 {
                    (0usize, 64usize)
                } else if st.est_run > 1 {
                    (2usize, st.est_run)
                } else {
                    (3usize, 64usize)
                }
            };
            self.x8_select_ac(st, ac_mode);
            let scan_index = (0x928548usize >> (2 * st.orient)) & 3;
            let scan = SCAN8X8[if scan_index == 0 { 0 } else { scan_index + 1 }];
            let mut pos = 0usize;
            loop {
                n += 1;
                if n >= est_run {
                    ac_mode = 3;
                    self.x8_select_ac(st, 3);
                }
                let Some((run, clevel, is_last)) = self.x8_ac_coefficient(st, ac_mode) else {
                    return false;
                };
                pos += run + 1;
                if pos > 63 {
                    return false;
                }
                let mut level = (clevel + 1) * st.dquant + st.qsum;
                if self.bits.flag() {
                    level = -level;
                }
                if use_matrix {
                    level = (level * X8_QUANT_MATRIX[pos]) >> 8;
                }
                self.blocks[scan[pos] as usize] = level as i16;
                last = is_last;
                if last {
                    break;
                }
            }
        } else if st.flat_dc && (-1..=1).contains(&dc_level) {
            let divide = if chroma == 0 {
                st.divide_quant_dc_luma
            } else {
                st.divide_quant_dc_chroma
            };
            let dc_quant = if chroma == 0 {
                st.quant
            } else {
                st.quant_dc_chroma
            };
            dc_level += (st.predicted_dc * divide + (1 << 12)) >> 13;
            let fill_val = ((dc_level * dc_quant + 4) >> 3).clamp(0, 255) as u8;
            Self::x8_fill(dest, stride, fill_val);
            placed = true;
        } else {
            zeros_only = dc_level == 0;
        }

        if !placed {
            let dc_val = dc_level
                * if chroma == 0 {
                    st.quant
                } else {
                    st.quant_dc_chroma
                };
            self.blocks[0] = dc_val as i16;
            if !(-1..=1).contains(&dc_level) && (st.edges & 3) != 3 {
                let direction = (0x6A017Cu32 >> (st.orient * 2)) & 3;
                if direction != 3 {
                    let dc = self.blocks[0] as i32;
                    Self::x8_ac_compensation(&mut self.blocks[..64], direction as usize, dc);
                }
            }
            if st.flat_dc {
                Self::x8_fill(dest, stride, st.predicted_dc as u8);
            } else {
                Self::x8_spatial_compensation(st.orient, scratch, dest, stride);
            }
            if !zeros_only {
                unsafe {
                    dovo_x8_idct_add(self.blocks.as_mut_ptr(), dest, stride as isize);
                }
            }
        }

        if chroma == 0 {
            let o = st.orient;
            st.prediction[st.bx * 2 + (st.by & 1)] =
                ((n << 2) + usize::from(o == 4) + if o == 8 { 2 } else { 0 }) as u8;
        }

        if st.loop_filter {
            if !((st.edges & 2) != 0 || (zeros_only && (st.orient | 4) == 4)) {
                unsafe {
                    dovo_x8_loop_filter(dest, stride as isize, 1, st.quant);
                }
            }
            if !((st.edges & 1) != 0 || (zeros_only && (st.orient | 8) == 8)) {
                unsafe {
                    dovo_x8_loop_filter(dest, 1, stride as isize, st.quant);
                }
            }
        }
        true
    }

    fn x8_fill(dest: *mut u8, stride: usize, val: u8) {
        for y in 0..8 {
            unsafe {
                std::ptr::write_bytes(dest.add(y * stride), val, 8);
            }
        }
    }

    fn x8_ac_compensation(b: &mut [i16], direction: usize, dc: i32) {
        let t = |k: i32| -> i16 { ((k * dc + 0x8000) >> 16) as i16 };
        let at = |x: usize, y: usize| x + y * 8;
        match direction {
            0 => {
                let mut v = t(3811);
                b[at(1, 0)] = b[at(1, 0)].wrapping_sub(v);
                b[at(0, 1)] = b[at(0, 1)].wrapping_sub(v);
                v = t(487);
                b[at(2, 0)] = b[at(2, 0)].wrapping_sub(v);
                b[at(0, 2)] = b[at(0, 2)].wrapping_sub(v);
                v = t(506);
                b[at(3, 0)] = b[at(3, 0)].wrapping_sub(v);
                b[at(0, 3)] = b[at(0, 3)].wrapping_sub(v);
                v = t(135);
                b[at(4, 0)] = b[at(4, 0)].wrapping_sub(v);
                b[at(0, 4)] = b[at(0, 4)].wrapping_sub(v);
                b[at(2, 1)] = b[at(2, 1)].wrapping_add(v);
                b[at(1, 2)] = b[at(1, 2)].wrapping_add(v);
                b[at(3, 1)] = b[at(3, 1)].wrapping_add(v);
                b[at(1, 3)] = b[at(1, 3)].wrapping_add(v);
                v = t(173);
                b[at(5, 0)] = b[at(5, 0)].wrapping_sub(v);
                b[at(0, 5)] = b[at(0, 5)].wrapping_sub(v);
                v = t(61);
                b[at(6, 0)] = b[at(6, 0)].wrapping_sub(v);
                b[at(0, 6)] = b[at(0, 6)].wrapping_sub(v);
                b[at(5, 1)] = b[at(5, 1)].wrapping_add(v);
                b[at(1, 5)] = b[at(1, 5)].wrapping_add(v);
                v = t(42);
                b[at(7, 0)] = b[at(7, 0)].wrapping_sub(v);
                b[at(0, 7)] = b[at(0, 7)].wrapping_sub(v);
                b[at(4, 1)] = b[at(4, 1)].wrapping_add(v);
                b[at(1, 4)] = b[at(1, 4)].wrapping_add(v);
                b[at(4, 4)] = b[at(4, 4)].wrapping_add(v);
                let v1 = t(1084);
                b[at(1, 1)] = b[at(1, 1)].wrapping_add(v1);
            }
            1 => {
                b[at(0, 1)] = b[at(0, 1)].wrapping_sub(t(6269));
                b[at(0, 3)] = b[at(0, 3)].wrapping_sub(t(708));
                b[at(0, 5)] = b[at(0, 5)].wrapping_sub(t(172));
                b[at(0, 7)] = b[at(0, 7)].wrapping_sub(t(73));
            }
            _ => {
                b[at(1, 0)] = b[at(1, 0)].wrapping_sub(t(6269));
                b[at(3, 0)] = b[at(3, 0)].wrapping_sub(t(708));
                b[at(5, 0)] = b[at(5, 0)].wrapping_sub(t(172));
                b[at(7, 0)] = b[at(7, 0)].wrapping_sub(t(73));
            }
        }
    }

    fn x8_spatial_compensation(orient: usize, src: &[u8; 48], dst: *mut u8, stride: usize) {
        const AREA1: usize = 0;
        const AREA2: usize = 8;
        const AREA3: usize = 16;
        const AREA4: usize = 17;
        const AREA6: usize = 33;

        let s = |i: usize| src[i] as i32;
        let put = |x: usize, y: usize, v: i32| unsafe {
            *dst.add(y * stride + x) = v as u8;
        };

        match orient {
            0 => {
                let mut left = [[0i32; 8]; 2];
                let mut top = [[0i32; 8]; 2];
                for i in 0..8 {
                    let a = s(AREA2 + 7 - i) << 4;
                    for (j, col) in left[0].iter_mut().enumerate() {
                        let p = i.abs_diff(j);
                        if (p & 1) == 0 { *col += a >> (p >> 1); }
                    }
                    for (j, col) in left[1].iter_mut().enumerate() {
                        let p = i.abs_diff(j);
                        if (p & 1) != 0 { *col += a >> (p >> 1); }
                    }
                }
                for i in 0..12 {
                    let a = s(AREA4 + i) << 4;
                    let first = if i < 8 { 0 } else if i < 10 { 5 } else { 7 };
                    for (j, col) in top[0].iter_mut().enumerate().skip(first) {
                        let p = i.abs_diff(j);
                        if (p & 1) == 0 { *col += a >> (p >> 1); }
                    }
                    for (j, col) in top[1].iter_mut().enumerate().skip(first) {
                        let p = i.abs_diff(j);
                        if (p & 1) != 0 { *col += a >> (p >> 1); }
                    }
                }
                for i in 0..8 {
                    top[0][i] = (top[0][i] + ((top[1][i] * 181 + 128) >> 8)) & 0xFFFF;
                    left[0][i] = (left[0][i] + ((left[1][i] * 181 + 128) >> 8)) & 0xFFFF;
                }
                for y in 0..8 {
                    for x in 0..8 {
                        let w0 = X8_ZERO_WEIGHTS[y * 16 + x * 2];
                        let w1 = X8_ZERO_WEIGHTS[y * 16 + x * 2 + 1];
                        put(x, y, (top[0][x] * w0 + left[0][y] * w1 + 0x8000) >> 16);
                    }
                }
            }
            1 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, s(AREA4 + (2 * y + x + 2).min(15)));
                    }
                }
            }
            2 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, s(AREA4 + 1 + y + x));
                    }
                }
            }
            3 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, s(AREA4 + ((y + 1) >> 1) + x));
                    }
                }
            }
            4 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, (s(AREA4 + x) + s(AREA6 + x) + 1) >> 1);
                    }
                }
            }
            5 => {
                for y in 0..8 {
                    for x in 0..8 {
                        let d = (2 * x as isize) - (y as isize);
                        let v = if d < 0 {
                            s((AREA2 as isize + 9 + d) as usize)
                        } else {
                            s(AREA4 + x - ((y + 1) >> 1))
                        };
                        put(x, y, v);
                    }
                }
            }
            6 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, s((AREA3 as isize + x as isize - y as isize) as usize));
                    }
                }
            }
            7 => {
                for y in 0..8 {
                    for x in 0..8 {
                        let d = (x as isize) - 2 * (y as isize);
                        let v = if d > 0 {
                            (s((AREA3 as isize - 1 + d) as usize) + s((AREA3 as isize + d) as usize) + 1) >> 1
                        } else {
                            s(AREA2 + 8 - y + (x >> 1))
                        };
                        put(x, y, v);
                    }
                }
            }
            8 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, (s(AREA1 + 7 - y) + s(AREA2 + 7 - y) + 1) >> 1);
                    }
                }
            }
            9 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, s(AREA2 + 6 - (x + y).min(6)));
                    }
                }
            }
            10 => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, (s(AREA2 + 7 - y) * (8 - x as i32) + s(AREA4 + x) * (x as i32) + 4) >> 3);
                    }
                }
            }
            _ => {
                for y in 0..8 {
                    for x in 0..8 {
                        put(x, y, (s(AREA2 + 7 - y) * (y as i32) + s(AREA4 + x) * (8 - y as i32) + 4) >> 3);
                    }
                }
            }
        }
    }
}
