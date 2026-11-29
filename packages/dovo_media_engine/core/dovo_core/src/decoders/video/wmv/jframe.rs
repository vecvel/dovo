//! J-frames of Windows Media Video 8 (WMV2): key frames coded 8x8 block by block with a
//! spatial predictor, directional AC compensation, and optional block edge deblocking.

use std::sync::OnceLock;

use super::dsp::{WmvDsp, WmvFrame};
use super::tables;
use super::vlc::{WmvBitReader, WmvVlc};

struct JCodes {
    /// `[quant < 13][intra / inter][table]`
    ac: [[[WmvVlc; 8]; 2]; 2],
    /// `[quant < 13][table]`
    dc: [[WmvVlc; 8]; 2],
    orient_high: [WmvVlc; 2],
    orient_low: [WmvVlc; 4],
}

fn j_codes() -> &'static JCodes {
    static INSTANCE: OnceLock<JCodes> = OnceLock::new();
    INSTANCE.get_or_init(|| {
        let make = |flat: &[u8], index: usize, size: usize| -> WmvVlc {
            let start = index * size * 2;
            let mut symbols = Vec::with_capacity(size);
            let mut lengths = Vec::with_capacity(size);
            for i in 0..size {
                symbols.push(flat[start + i * 2] as i32);
                lengths.push(flat[start + i * 2 + 1]);
            }
            WmvVlc::from_lengths(&symbols, &lengths, 9)
        };
        let ac = std::array::from_fn(|q| {
            std::array::from_fn(|m| {
                std::array::from_fn(|t| make(&tables::J_AC, (q * 2 + m) * 8 + t, 77))
            })
        });
        let dc = std::array::from_fn(|q| std::array::from_fn(|t| make(&tables::J_DC, q * 8 + t, 34)));
        let orient_high = std::array::from_fn(|t| make(&tables::J_ORIENT_HIGH, t, 12));
        let orient_low = std::array::from_fn(|t| make(&tables::J_ORIENT_LOW, t, 12));
        JCodes { ac, dc, orient_high, orient_low }
    })
}

pub struct WmvJFrame {
    mb_w: usize,
    mb_h: usize,
    prediction_table: Vec<i32>,
    block: [i16; 64],
    edge_buffer: [u8; 48],
    // Picture state.
    quant: i32,
    dquant: i32,
    qsum: i32,
    quant_dc_chroma: i32,
    divide_dc_luma: i32,
    divide_dc_chroma: i32,
    use_quant_matrix: bool,
    loop_filter: bool,
    ac_tables: [Option<&'static WmvVlc>; 4],
    dc_tables: [Option<&'static WmvVlc>; 3],
    orient_table: Option<&'static WmvVlc>,
    // Block state.
    x: usize,
    y: usize,
    edges: usize,
    orient: usize,
    raw_orient: usize,
    chroma_orient: usize,
    est_run: i32,
    flat_dc: bool,
    predicted_dc: i32,
}

impl WmvJFrame {
    pub fn new(mb_width: usize, mb_height: usize) -> Self {
        Self {
            mb_w: mb_width,
            mb_h: mb_height,
            prediction_table: vec![0; mb_width * 4],
            block: [0; 64],
            edge_buffer: [0; 48],
            quant: 1,
            dquant: 2,
            qsum: 1,
            quant_dc_chroma: 1,
            divide_dc_luma: 0,
            divide_dc_chroma: 0,
            use_quant_matrix: false,
            loop_filter: false,
            ac_tables: [None; 4],
            dc_tables: [None; 3],
            orient_table: None,
            x: 0,
            y: 0,
            edges: 0,
            orient: 0,
            raw_orient: 0,
            chroma_orient: 0,
            est_run: 0,
            flat_dc: false,
            predicted_dc: 0,
        }
    }

    pub fn decode(
        &mut self,
        r: &mut WmvBitReader<'_>,
        frame: &mut WmvFrame,
        qscale: i32,
        loop_filter: bool,
    ) {
        self.dquant = 2 * qscale;
        self.quant = qscale;
        self.qsum = (qscale - 1) | 1;
        self.loop_filter = loop_filter;
        self.use_quant_matrix = r.flag();
        self.divide_dc_luma = ((1 << 16) + (self.quant >> 1)) / self.quant;
        if self.quant < 5 {
            self.quant_dc_chroma = self.quant;
            self.divide_dc_chroma = self.divide_dc_luma;
        } else {
            self.quant_dc_chroma = self.quant + ((self.quant + 3) >> 3);
            self.divide_dc_chroma = ((1 << 16) + (self.quant_dc_chroma >> 1)) / self.quant_dc_chroma;
        }
        self.ac_tables = [None; 4];
        self.dc_tables = [None; 3];
        self.orient_table = None;
        self.prediction_table.fill(0);

        for by in 0..(self.mb_h * 2) {
            self.y = by;
            for bx in 0..(self.mb_w * 2) {
                self.x = bx;
                if r.bits_left() <= 0 {
                    return;
                }
                let luma_stride = frame.y.stride;
                let luma = frame.y.ptr_mut((bx * 8) as isize, (by * 8) as isize);
                self.luma_prediction();
                if !self.setup_predictor(luma, luma_stride, 0, r)
                    || !self.decode_block(r, 0, luma, luma_stride)
                {
                    return;
                }
                if (bx & by & 1) == 1 {
                    self.chroma_prediction();
                    let cb_stride = frame.cb.stride;
                    let cb = frame.cb.ptr_mut(((bx >> 1) * 8) as isize, ((by >> 1) * 8) as isize);
                    let _ = self.setup_predictor(cb, cb_stride, 1, r);
                    if !self.decode_block(r, 1, cb, cb_stride) {
                        return;
                    }
                    let cr_stride = frame.cr.stride;
                    let cr = frame.cr.ptr_mut(((bx >> 1) * 8) as isize, ((by >> 1) * 8) as isize);
                    let _ = self.setup_predictor(cr, cr_stride, 2, r);
                    if !self.decode_block(r, 2, cr, cr_stride) {
                        return;
                    }
                }
            }
        }
    }

    fn ac_table(&mut self, mode: usize, r: &mut WmvBitReader<'_>) -> &'static WmvVlc {
        if let Some(t) = self.ac_tables[mode] {
            return t;
        }
        let idx = r.read(3) as usize;
        let t = &j_codes().ac[usize::from(self.quant < 13)][mode >> 1][idx];
        self.ac_tables[mode] = Some(t);
        t
    }

    fn dc_table(&mut self, mode: usize, r: &mut WmvBitReader<'_>) -> &'static WmvVlc {
        if let Some(t) = self.dc_tables[mode] {
            return t;
        }
        let idx = r.read(3) as usize;
        let t = &j_codes().dc[usize::from(self.quant < 13)][idx];
        self.dc_tables[mode] = Some(t);
        t
    }

    fn read_orient(&mut self, r: &mut WmvBitReader<'_>) -> Option<i32> {
        if self.orient_table.is_none() {
            let low = self.quant < 13;
            let index = r.read(1 + usize::from(low)) as usize;
            let codes = j_codes();
            self.orient_table = Some(if low {
                &codes.orient_low[index]
            } else {
                &codes.orient_high[index]
            });
        }
        self.orient_table.unwrap().read(r)
    }

    const AC_EXTRA: [(usize, bool, i32, i32); 27] = [
        (3, true, 16, 0),
        (3, true, 24, 0),
        (2, true, 4, 1),
        (3, true, 8, 1),
        (5, true, 32, 0),
        (4, true, 16, 1),
        (2, false, 0, 4),
        (2, false, 0, 8),
        (2, false, 0, 12),
        (3, false, 0, 16),
        (3, false, 0, 24),
        (2, false, 1, 3),
        (3, false, 1, 7),
        (2, true, 16, 0),
        (2, true, 20, 0),
        (2, true, 24, 0),
        (2, true, 28, 0),
        (4, true, 32, 0),
        (4, true, 48, 0),
        (2, true, 4, 1),
        (3, true, 8, 1),
        (4, true, 16, 1),
        (2, false, 0, 4),
        (3, false, 0, 8),
        (4, false, 0, 16),
        (2, false, 1, 3),
        (3, false, 1, 7),
    ];

    const MIXED_RUN_LEVEL: [u8; 32] = [
        0x22, 0x32, 0x33, 0x53, 0x23, 0x42, 0x43, 0x63, 0x24, 0x52, 0x34, 0x73, 0x25, 0x62, 0x44, 0x83,
        0x26, 0x72, 0x35, 0x54, 0x27, 0x82, 0x45, 0x64, 0x28, 0x92, 0x36, 0x74, 0x29, 0xA2, 0x46, 0x84,
    ];

    fn ac_symbol(&self, table: &WmvVlc, r: &mut WmvBitReader<'_>) -> Option<(i32, i32, bool)> {
        let mut i = table.read(r)?;
        if i < 46 {
            let final_coeff = i > 22;
            if final_coeff {
                i -= 23;
            }
            let level = (0xE50000i32 >> (i & 0x1E)) & 3;
            let mask = 0x01030Fi32 >> (level << 3);
            return Some((i & mask & 0xFF, level, final_coeff));
        }
        if i < 73 {
            let e = Self::AC_EXTRA[(i - 46) as usize];
            let extra = r.read(e.0);
            let mask = if e.1 { 0xFF } else { 0 };
            return Some((e.2 + (extra & mask), e.3 + (extra & !mask), i - 46 > 12));
        }
        if i < 75 {
            let v = Self::MIXED_RUN_LEVEL[r.read(5) as usize] as i32;
            return Some((v >> 4, v & 0x0F, (i & 1) == 0));
        }
        let level = r.read((7 - 3 * (i & 1)) as usize);
        let run = r.read(6);
        Some((run, level, r.flag()))
    }

    const DC_OFFSET: [i32; 17] = [0, 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193];

    fn dc_symbol(&mut self, mode: usize, r: &mut WmvBitReader<'_>) -> Option<(i32, bool)> {
        let table = self.dc_table(mode, r);
        let mut i = table.read(r)?;
        let final_dc = i > 16;
        if final_dc {
            i -= 17;
        }
        if i <= 0 {
            return Some((0, final_dc));
        }
        let mut c = (i + 1) >> 1;
        if c > 1 {
            c -= 1;
        }
        let e = r.read(c as usize);
        let magnitude = Self::DC_OFFSET[i as usize] + (e >> 1);
        Some((if (e & 1) == 1 { -magnitude } else { magnitude }, final_dc))
    }

    fn luma_prediction(&mut self) {
        let x = self.x;
        let y = self.y;
        self.edges = usize::from(x == 0)
            | (usize::from(y == 0) << 1)
            | (usize::from(x >= 2 * self.mb_w - 1) << 2);
        match self.edges & 3 {
            1 => {
                self.est_run = self.prediction_table[usize::from((y & 1) == 0)] >> 2;
                self.orient = 1;
                return;
            }
            2 => {
                self.est_run = self.prediction_table[2 * x - 2] >> 2;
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
        let b = self.prediction_table[2 * x + usize::from((y & 1) == 0)];
        let a = self.prediction_table[2 * x - 2 + (y & 1)];
        let c = self.prediction_table[2 * x - 2 + usize::from((y & 1) == 0)];
        let mut est = b.min(a);
        if (x & y) != 0 {
            est = est.min(c);
        }
        self.est_run = est >> 2;
        let a = (a & 3) as u32;
        let b = (b & 3) as u32;
        let c = (c & 3) as u32;
        let i = ((0xFFEA_F4C4u64 >> (2 * b + 8 * a)) & 3) as usize;
        self.orient = if i != 3 {
            i
        } else {
            ((0xFFEAD8u64 >> (2 * c + 8 * u32::from(self.quant > 12))) & 3) as usize
        };
    }

    fn chroma_prediction(&mut self) {
        let x = self.x;
        let y = self.y;
        self.edges = usize::from((x >> 1) == 0)
            | (usize::from((y >> 1) == 0) << 1)
            | (usize::from(x >= 2 * self.mb_w - 1) << 2);
        self.raw_orient = 0;
        if (self.edges & 3) != 0 {
            self.chroma_orient = 4 << ((0xCCusize >> self.edges) & 1);
            return;
        }
        self.chroma_orient = ((self.prediction_table[2 * x - 2] & 3) as usize) << 2;
    }

    const ORIENT_TABLE: [[usize; 12]; 3] = [
        [0, 8, 4, 10, 11, 2, 6, 9, 1, 3, 5, 7],
        [4, 0, 8, 11, 10, 3, 5, 2, 6, 9, 1, 7],
        [8, 0, 4, 10, 11, 1, 7, 2, 6, 9, 3, 5],
    ];

    fn setup_predictor(
        &mut self,
        dst: *const u8,
        stride: usize,
        chroma: i32,
        r: &mut WmvBitReader<'_>,
    ) -> bool {
        let (range, mut sum) = self.gather_edges(dst, stride);
        let q = if chroma > 0 {
            self.orient = self.chroma_orient;
            self.quant_dc_chroma
        } else {
            self.quant
        };
        self.flat_dc = false;
        if range < q || range < 3 {
            self.orient = 0;
            if range < 3 {
                self.flat_dc = true;
                sum += 9;
                self.predicted_dc = (sum * 6899) >> 17;
            }
        }
        if chroma > 0 {
            return true;
        }
        if range < 2 * self.quant {
            if (self.edges & 3) == 0 {
                if self.orient == 1 {
                    self.orient = 11;
                }
                if self.orient == 2 {
                    self.orient = 10;
                }
            } else {
                self.orient = 0;
            }
            self.raw_orient = 0;
        } else {
            let Some(code) = self.read_orient(r) else { return false };
            if !(0..12).contains(&code) {
                return false;
            }
            self.raw_orient = code as usize;
            self.orient = Self::ORIENT_TABLE[self.orient.min(2)][self.raw_orient];
        }
        true
    }

    const AREA1: usize = 0;
    const AREA2: usize = 8;
    const AREA3: usize = 16;
    const AREA4: usize = 17;
    const AREA5: usize = 25;
    const AREA6: usize = 33;

    fn gather_edges(&mut self, src: *const u8, stride: usize) -> (i32, i32) {
        let e = &mut self.edge_buffer;
        if (self.edges & 3) == 3 {
            e[..41].fill(0x80);
            return (0, 0x80 * (8 + 1 + 8 + 2));
        }
        let mut min_pixel = 256i32;
        let mut max_pixel = -1i32;
        let mut sum = 0i32;
        unsafe {
            if (self.edges & 1) == 0 {
                let mut p = src.sub(1);
                for i in (0..8).rev() {
                    e[Self::AREA1 + i] = *p.sub(1);
                    let c = *p as i32;
                    sum += c;
                    min_pixel = min_pixel.min(c);
                    max_pixel = max_pixel.max(c);
                    e[Self::AREA2 + i] = c as u8;
                    p = p.add(stride);
                }
            }
            if (self.edges & 2) == 0 {
                let top = src.sub(stride);
                let mut last = 0u8;
                for i in 0..8 {
                    let c = *top.add(i);
                    last = c;
                    sum += c as i32;
                    min_pixel = min_pixel.min(c as i32);
                    max_pixel = max_pixel.max(c as i32);
                }
                if (self.edges & 4) != 0 {
                    e[Self::AREA5..Self::AREA5 + 8].fill(last);
                    std::ptr::copy_nonoverlapping(top, e.as_mut_ptr().add(Self::AREA4), 8);
                } else {
                    std::ptr::copy_nonoverlapping(top, e.as_mut_ptr().add(Self::AREA4), 16);
                }
                std::ptr::copy_nonoverlapping(top.sub(stride), e.as_mut_ptr().add(Self::AREA6), 8);
            }
            if (self.edges & 3) != 0 {
                let avg = ((sum + 4) >> 3) as u8;
                if (self.edges & 1) != 0 {
                    e[..17].fill(avg);
                } else {
                    e[Self::AREA3..Self::AREA3 + 25].fill(avg);
                }
                sum += avg as i32 * 9;
            } else {
                let c = *src.sub(stride + 1);
                e[Self::AREA3] = c;
                sum += c as i32;
            }
        }
        sum += e[Self::AREA5] as i32 + e[Self::AREA5 + 1] as i32;
        (max_pixel - min_pixel, sum)
    }

    const QUANT_TABLE: [i32; 64] = [
        256, 256, 256, 256, 256, 256, 259, 262, 265, 269, 272, 275, 278, 282, 285, 288,
        292, 295, 299, 303, 306, 310, 314, 317, 321, 325, 329, 333, 337, 341, 345, 349,
        353, 358, 362, 366, 371, 375, 379, 384, 389, 393, 398, 403, 408, 413, 417, 422,
        428, 433, 438, 443, 448, 454, 459, 465, 470, 476, 482, 488, 493, 499, 505, 511,
    ];

    fn decode_block(
        &mut self,
        r: &mut WmvBitReader<'_>,
        chroma: usize,
        dst: *mut u8,
        stride: usize,
    ) -> bool {
        self.block.fill(0);
        let dc_mode = if chroma > 0 { 2 } else if self.est_run != 0 { 1 } else { 0 };
        let Some((mut dc_level, final_dc)) = self.dc_symbol(dc_mode, r) else {
            return false;
        };
        let mut n = 0i32;
        let mut zeros_only = false;
        let mut placed = false;
        if !final_dc {
            let mut matrix = self.use_quant_matrix;
            let (mut ac_mode, est) = if chroma > 0 {
                (1usize, 64i32)
            } else {
                if self.raw_orient < 3 {
                    matrix = false;
                }
                if self.raw_orient > 4 {
                    (0, 64)
                } else if self.est_run > 1 {
                    (2, self.est_run)
                } else {
                    (3, 64)
                }
            };
            let mut table = self.ac_table(ac_mode, r);
            const SCANS: [&[u8; 64]; 4] = [&tables::SCAN0, &tables::SCAN1, &tables::SCAN2, &tables::SCAN3];
            let scan_idx = [0usize, 2, 3][(0x928548usize >> (2 * self.orient)) & 3];
            let scan = SCANS[scan_idx];
            let mut pos = 0i32;
            loop {
                n += 1;
                if n >= est {
                    table = self.ac_table(3, r);
                    let _ = ac_mode;
                    ac_mode = 3;
                }
                let _ = ac_mode;
                let Some((run, lvl, is_final)) = self.ac_symbol(table, r) else {
                    return false;
                };
                pos += run + 1;
                if pos > 63 {
                    return false;
                }
                let mut level = (lvl + 1) * self.dquant + self.qsum;
                if r.flag() {
                    level = -level;
                }
                if matrix {
                    level = (level * Self::QUANT_TABLE[pos as usize]) >> 8;
                }
                self.block[scan[pos as usize] as usize] = level.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                if is_final {
                    break;
                }
            }
        } else if self.flat_dc && (-1..=1).contains(&dc_level) {
            let divide = if chroma == 0 { self.divide_dc_luma } else { self.divide_dc_chroma };
            let q = if chroma == 0 { self.quant } else { self.quant_dc_chroma };
            dc_level += (self.predicted_dc * divide + (1 << 12)) >> 13;
            Self::fill(dst, stride, ((dc_level * q + 4) >> 3).clamp(0, 255) as u8);
            placed = true;
        } else {
            zeros_only = dc_level == 0;
        }

        if !placed {
            let q = if chroma == 0 { self.quant } else { self.quant_dc_chroma };
            self.block[0] = (dc_level * q).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            if !(-1..=1).contains(&dc_level) && (self.edges & 3) != 3 {
                let direction = (0x6A017Cusize >> (self.orient * 2)) & 3;
                if direction != 3 {
                    self.ac_compensation(direction, self.block[0] as i32);
                }
            }
            if self.flat_dc {
                Self::fill(dst, stride, self.predicted_dc.clamp(0, 255) as u8);
            } else {
                spatial_predict(self.orient, &self.edge_buffer, dst, stride);
            }
            if !zeros_only {
                WmvDsp::wmv2_idct8x8(&mut self.block);
                WmvDsp::store_8x8(&self.block, dst, stride, true);
            }
        }
        if chroma == 0 {
            self.prediction_table[self.x * 2 + (self.y & 1)] =
                (n << 2) + i32::from(self.orient == 4) + if self.orient == 8 { 2 } else { 0 };
        }
        if self.loop_filter {
            if !((self.edges & 2) != 0 || (zeros_only && (self.orient | 4) == 4)) {
                j_filter(dst, stride as isize, 1, self.quant);
            }
            if !((self.edges & 1) != 0 || (zeros_only && (self.orient | 8) == 8)) {
                j_filter(dst, 1, stride as isize, self.quant);
            }
        }
        true
    }

    fn fill(dst: *mut u8, stride: usize, value: u8) {
        unsafe {
            for row in 0..8 {
                std::slice::from_raw_parts_mut(dst.add(row * stride), 8).fill(value);
            }
        }
    }

    fn ac_compensation(&mut self, direction: usize, dc: i32) {
        let t = |k: i32| -> i16 { ((k * dc + 0x8000) >> 16) as i16 };
        let b = &mut self.block;
        match direction {
            0 => {
                let mut v = t(3811);
                b[1] = b[1].wrapping_sub(v);
                b[8] = b[8].wrapping_sub(v);
                v = t(487);
                b[2] = b[2].wrapping_sub(v);
                b[16] = b[16].wrapping_sub(v);
                v = t(506);
                b[3] = b[3].wrapping_sub(v);
                b[24] = b[24].wrapping_sub(v);
                v = t(135);
                b[4] = b[4].wrapping_sub(v);
                b[32] = b[32].wrapping_sub(v);
                b[10] = b[10].wrapping_add(v);
                b[17] = b[17].wrapping_add(v);
                b[11] = b[11].wrapping_add(v);
                b[25] = b[25].wrapping_add(v);
                v = t(173);
                b[5] = b[5].wrapping_sub(v);
                b[40] = b[40].wrapping_sub(v);
                v = t(61);
                b[6] = b[6].wrapping_sub(v);
                b[48] = b[48].wrapping_sub(v);
                b[13] = b[13].wrapping_add(v);
                b[41] = b[41].wrapping_add(v);
                v = t(42);
                b[7] = b[7].wrapping_sub(v);
                b[56] = b[56].wrapping_sub(v);
                b[12] = b[12].wrapping_add(v);
                b[33] = b[33].wrapping_add(v);
                b[36] = b[36].wrapping_add(v);
                v = t(1084);
                b[9] = b[9].wrapping_add(v);
            }
            1 => {
                b[8] = b[8].wrapping_sub(t(6269));
                b[24] = b[24].wrapping_sub(t(708));
                b[40] = b[40].wrapping_sub(t(172));
                b[56] = b[56].wrapping_sub(t(73));
            }
            _ => {
                b[1] = b[1].wrapping_sub(t(6269));
                b[3] = b[3].wrapping_sub(t(708));
                b[5] = b[5].wrapping_sub(t(172));
                b[7] = b[7].wrapping_sub(t(73));
            }
        }
    }
}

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

fn spatial_predict(mode: usize, s: &[u8; 48], dst: *mut u8, stride: usize) {
    const A1: isize = 0;
    const A2: isize = 8;
    const A3: isize = 16;
    const A4: isize = 17;
    const A6: isize = 33;
    let px = |i: isize| -> i32 { s[i as usize] as i32 };
    let put = |x: usize, y: usize, v: i32| unsafe {
        *dst.add(y * stride + x) = v as u8;
    };
    match mode {
        0 => {
            let mut left = [[0i32; 8]; 2];
            let mut top = [[0i32; 8]; 2];
            for i in 0..8usize {
                let a = px(A2 + 7 - i as isize) << 4;
                for (j, slot) in left[0].iter_mut().enumerate() {
                    let p = i.abs_diff(j);
                    if (p & 1) == 0 {
                        *slot += a >> (p >> 1);
                    }
                }
                for (j, slot) in left[1].iter_mut().enumerate() {
                    let p = i.abs_diff(j);
                    if (p & 1) != 0 {
                        *slot += a >> (p >> 1);
                    }
                }
            }
            for i in 0..12usize {
                let a = px(A4 + i as isize) << 4;
                let from = if i < 8 { 0 } else if i < 10 { 5 } else { 7 };
                for (j, slot) in top[0].iter_mut().enumerate().skip(from) {
                    let p = i.abs_diff(j);
                    if (p & 1) == 0 {
                        *slot += a >> (p >> 1);
                    }
                }
                for (j, slot) in top[1].iter_mut().enumerate().skip(from) {
                    let p = i.abs_diff(j);
                    if (p & 1) != 0 {
                        *slot += a >> (p >> 1);
                    }
                }
            }
            for i in 0..8 {
                top[0][i] += (top[1][i] * 181 + 128) >> 8;
                left[0][i] += (left[1][i] * 181 + 128) >> 8;
            }
            for y in 0..8 {
                for x in 0..8 {
                    let v = (top[0][x] * ZERO_WEIGHTS[y * 16 + x * 2]
                        + left[0][y] * ZERO_WEIGHTS[y * 16 + x * 2 + 1]
                        + 0x8000)
                        >> 16;
                    put(x, y, v);
                }
            }
        }
        1 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, px(A4 + (2 * y + x + 2).min(15) as isize));
                }
            }
        }
        2 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, px(A4 + 1 + y as isize + x as isize));
                }
            }
        }
        3 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, px(A4 + ((y + 1) >> 1) as isize + x as isize));
                }
            }
        }
        4 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, (px(A4 + x as isize) + px(A6 + x as isize) + 1) >> 1);
                }
            }
        }
        5 => {
            for y in 0..8isize {
                for x in 0..8isize {
                    let v = if 2 * x - y < 0 {
                        px(A2 + 9 + 2 * x - y)
                    } else {
                        px(A4 + x - ((y + 1) >> 1))
                    };
                    put(x as usize, y as usize, v);
                }
            }
        }
        6 => {
            for y in 0..8isize {
                for x in 0..8isize {
                    put(x as usize, y as usize, px(A3 - y + x));
                }
            }
        }
        7 => {
            for y in 0..8isize {
                for x in 0..8isize {
                    let v = if x - 2 * y > 0 {
                        (px(A3 - 1 + x - 2 * y) + px(A3 + x - 2 * y) + 1) >> 1
                    } else {
                        px(A2 + 8 - y + (x >> 1))
                    };
                    put(x as usize, y as usize, v);
                }
            }
        }
        8 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, (px(A1 + 7 - y as isize) + px(A2 + 7 - y as isize) + 1) >> 1);
                }
            }
        }
        9 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(x, y, px(A2 + 6 - (x + y).min(6) as isize));
                }
            }
        }
        10 => {
            for y in 0..8 {
                for x in 0..8 {
                    put(
                        x,
                        y,
                        (px(A2 + 7 - y as isize) * (8 - x as i32) + px(A4 + x as isize) * x as i32 + 4) >> 3,
                    );
                }
            }
        }
        _ => {
            for y in 0..8 {
                for x in 0..8 {
                    put(
                        x,
                        y,
                        (px(A2 + 7 - y as isize) * y as i32 + px(A4 + x as isize) * (8 - y as i32) + 4) >> 3,
                    );
                }
            }
        }
    }
}

fn j_filter(ptr: *mut u8, step: isize, along: isize, quant: i32) {
    let ql = (quant + 10) >> 3;
    unsafe {
        for i in 0..8isize {
            let q = ptr.offset(i * along);
            let mut p = [0i32; 10];
            for (k, slot) in p.iter_mut().enumerate() {
                *slot = *q.offset((k as isize - 5) * step) as i32;
            }
            let mut t = i32::from((p[1] - p[2]).abs() <= ql)
                + i32::from((p[2] - p[3]).abs() <= ql)
                + i32::from((p[3] - p[4]).abs() <= ql)
                + i32::from((p[4] - p[5]).abs() <= ql);
            if t > 0 {
                t += i32::from((p[5] - p[6]).abs() <= ql)
                    + i32::from((p[6] - p[7]).abs() <= ql)
                    + i32::from((p[7] - p[8]).abs() <= ql)
                    + i32::from((p[8] - p[9]).abs() <= ql)
                    + i32::from((p[0] - p[1]).abs() <= ql);
                if t >= 6 {
                    let mut lo = p[1].min(p[3]).min(p[5]).min(p[8]);
                    let mut hi = p[1].max(p[3]).max(p[5]).max(p[8]);
                    if hi - lo < 2 * quant {
                        lo = lo.min(p[2]).min(p[4]).min(p[6]).min(p[7]);
                        hi = hi.max(p[2]).max(p[4]).max(p[6]).max(p[7]);
                        if hi - lo < 2 * quant {
                            *q.offset(-2 * step) = ((4 * p[2] + 3 * p[3] + p[7] + 4) >> 3) as u8;
                            *q.offset(-step) = ((3 * p[2] + 3 * p[4] + 2 * p[7] + 4) >> 3) as u8;
                            *q = ((2 * p[2] + 3 * p[5] + 3 * p[7] + 4) >> 3) as u8;
                            *q.offset(step) = ((p[2] + 3 * p[6] + 4 * p[7] + 4) >> 3) as u8;
                            continue;
                        }
                    }
                }
            }
            let x0 = (2 * p[3] - 5 * p[4] + 5 * p[5] - 2 * p[6] + 4) >> 3;
            if x0.abs() >= quant {
                continue;
            }
            let x1 = (2 * p[1] - 5 * p[2] + 5 * p[3] - 2 * p[4] + 4) >> 3;
            let x2 = (2 * p[5] - 5 * p[6] + 5 * p[7] - 2 * p[8] + 4) >> 3;
            let mut x = x0.abs() - x1.abs().min(x2.abs());
            let mut m = p[4] - p[5];
            if x <= 0 || (m ^ x0) >= 0 {
                continue;
            }
            let negative = m < 0;
            m = m.abs() >> 1;
            x = ((5 * x) >> 3).min(m);
            if negative {
                x = -x;
            }
            *q.offset(-step) = (p[4] - x) as u8;
            *q = (p[5] + x) as u8;
        }
    }
}
