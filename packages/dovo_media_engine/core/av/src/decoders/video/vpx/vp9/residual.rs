//! VP9 residual parsing (sections 6.4.21-6.4.26, 9.3): coefficient tokens, contexts,
//! Pareto-derived probabilities, and dequantization.

use std::sync::LazyLock;

use super::constants as c;
use super::frame_state::{Vp9BlockRecord, Vp9TxRecord};
use super::probabilities::{count, prob};
use super::tables as t;
use super::tile::Vp9TileWorker;

pub struct Vp9ScanSet {
    pub scan: Vec<i16>,
    pub transposed: Vec<i16>,
    pub neighbors: Vec<i16>,
}

impl Vp9ScanSet {
    fn new(scan_table: &[i16], log2: usize, tx_type: usize) -> Self {
        let n = 1usize << log2;
        let size = n * n;
        let scan = scan_table.to_vec();
        let mut transposed = vec![0i16; size];
        let mut neighbors = vec![0i16; size * 2];
        for idx in 0..size {
            let pos = scan_table[idx] as usize;
            let i = pos / n;
            let j = pos % n;
            transposed[idx] = (j * n + i) as i16;
            if idx == 0 {
                continue;
            }
            let (a, b) = if i > 0 && j > 0 {
                let up = (i - 1) * n + j;
                let left = i * n + j - 1;
                if tx_type == c::DCT_ADST {
                    (up, up)
                } else if tx_type == c::ADST_DCT {
                    (left, left)
                } else {
                    (up, left)
                }
            } else if i > 0 {
                let up = (i - 1) * n + j;
                (up, up)
            } else {
                let left = i * n + j - 1;
                (left, left)
            };
            neighbors[2 * idx] = a as i16;
            neighbors[2 * idx + 1] = b as i16;
        }
        Self {
            scan,
            transposed,
            neighbors,
        }
    }
}

pub static SCAN_SETS: LazyLock<[Vp9ScanSet; 10]> = LazyLock::new(|| {
    [
        Vp9ScanSet::new(&t::DEFAULT_SCAN_4X4, 2, c::DCT_DCT),
        Vp9ScanSet::new(&t::COL_SCAN_4X4, 2, c::DCT_ADST),
        Vp9ScanSet::new(&t::ROW_SCAN_4X4, 2, c::ADST_DCT),
        Vp9ScanSet::new(&t::DEFAULT_SCAN_8X8, 3, c::DCT_DCT),
        Vp9ScanSet::new(&t::COL_SCAN_8X8, 3, c::DCT_ADST),
        Vp9ScanSet::new(&t::ROW_SCAN_8X8, 3, c::ADST_DCT),
        Vp9ScanSet::new(&t::DEFAULT_SCAN_16X16, 4, c::DCT_DCT),
        Vp9ScanSet::new(&t::COL_SCAN_16X16, 4, c::DCT_ADST),
        Vp9ScanSet::new(&t::ROW_SCAN_16X16, 4, c::ADST_DCT),
        Vp9ScanSet::new(&t::DEFAULT_SCAN_32X32, 5, c::DCT_DCT),
    ]
});

static PARETO_FULL: LazyLock<[u8; 256 * 8]> = LazyLock::new(|| {
    let mut full = [0u8; 256 * 8];
    for p in 1..=255usize {
        let x = (p - 1) / 2;
        for node in 0..8 {
            full[p * 8 + node] = if (p & 1) == 1 {
                t::PARETO_TABLE[x * 8 + node]
            } else {
                ((t::PARETO_TABLE[x * 8 + node] as usize + t::PARETO_TABLE[(x + 1) * 8 + node] as usize) >> 1) as u8
            };
        }
    }
    full
});

impl<'a> Vp9TileWorker<'a> {
    /// Parsing half of `residual()` (6.4.21).
    ///
    /// # Safety
    /// Caller must ensure `sb_coefficients` and `sb_transforms` have capacity for this superblock.
    pub unsafe fn parse_residual(&mut self) {
        let bsize = self.mi_size.max(c::BLOCK_8X8);
        let f = self.f;
        unsafe {
            for plane_idx in 0..3 {
                let sub_x = if plane_idx > 0 { f.subsampling_x } else { 0 };
                let sub_y = if plane_idx > 0 { f.subsampling_y } else { 0 };
                let tx_sz = if plane_idx > 0 {
                    self.uv_tx_size()
                } else {
                    self.tx_size
                };
                let step = 1usize << tx_sz;
                let plane_sz = c::SS_SIZE[bsize * 4 + sub_x * 2 + sub_y];
                if plane_sz == c::BLOCK_INVALID {
                    self.corrupt = true;
                    return;
                }
                let num4x4_w = c::NUM_4X4_WIDE[plane_sz];
                let num4x4_h = c::NUM_4X4_HIGH[plane_sz];
                let base_x = (self.mi_col * 8) >> sub_x;
                let base_y = (self.mi_row * 8) >> sub_y;
                let max_x = (f.mi_cols * 8) >> sub_x;
                let max_y = (f.mi_rows * 8) >> sub_y;
                let above = f.above_nonzero[plane_idx];
                let left = self.state.left_nonzero.as_mut_ptr().add(plane_idx * 16);

                if self.skip {
                    std::slice::from_raw_parts_mut(above.add(base_x >> 2), num4x4_w).fill(0);
                    for i in 0..num4x4_h {
                        *left.add(((base_y >> 2) + i) & 15) = 0;
                    }
                    continue;
                }

                let mut block_idx = 0usize;
                let mut y = 0usize;
                while y < num4x4_h {
                    let mut x = 0usize;
                    while x < num4x4_w {
                        let start_x = base_x + 4 * x;
                        let start_y = base_y + 4 * y;
                        let nonzero = if start_x < max_x && start_y < max_y {
                            if self.tokens(plane_idx, start_x, start_y, tx_sz, block_idx) > 0 {
                                1u8
                            } else {
                                0u8
                            }
                        } else {
                            0u8
                        };
                        for i in 0..step {
                            *above.add((start_x >> 2) + i) = nonzero;
                            *left.add(((start_y >> 2) + i) & 15) = nonzero;
                        }
                        block_idx += 1;
                        x += step;
                    }
                    y += step;
                }
            }

            let mut flags = 0u8;
            if self.is_inter {
                flags |= Vp9BlockRecord::INTER;
            }
            if !self.skip {
                flags |= Vp9BlockRecord::TOKENS;
            }
            if self.avail_l {
                flags |= Vp9BlockRecord::LEFT;
            }
            if self.avail_u {
                flags |= Vp9BlockRecord::ABOVE;
            }
            *self.sb_blocks.add(self.block_count) = Vp9BlockRecord {
                mi_row: self.mi_row as i32,
                mi_col: self.mi_col as i32,
                uv_mode: self.uv_mode,
                flags,
            };
            self.block_count += 1;
        }
    }

    #[inline(always)]
    pub fn uv_tx_size(&self) -> usize {
        if self.mi_size < c::BLOCK_8X8 {
            return c::TX_4X4;
        }
        let uv_size = c::SS_SIZE[self.mi_size * 4 + self.f.subsampling_x * 2 + self.f.subsampling_y];
        if uv_size == c::BLOCK_INVALID {
            return c::TX_4X4;
        }
        self.tx_size.min(c::MAX_TX_SIZE[uv_size])
    }

    #[inline(always)]
    fn transform_type(&self, plane_idx: usize, tx_sz: usize, block_idx: usize) -> usize {
        if plane_idx > 0 || tx_sz == c::TX_32X32 {
            return c::DCT_DCT;
        }
        if tx_sz == c::TX_4X4 {
            if self.f.lossless || self.is_inter {
                return c::DCT_DCT;
            }
            let m = if self.mi_size < c::BLOCK_8X8 {
                self.sub_modes[block_idx]
            } else {
                self.y_mode
            };
            return c::MODE_TO_TX_TYPE[m as usize];
        }
        c::MODE_TO_TX_TYPE[self.y_mode as usize]
    }

    unsafe fn tokens(
        &mut self,
        plane_idx: usize,
        start_x: usize,
        start_y: usize,
        tx_sz: usize,
        block_idx: usize,
    ) -> usize {
        let f = self.f;
        let tx_type = self.transform_type(plane_idx, tx_sz, block_idx);
        let scan_index = if tx_sz == c::TX_32X32 {
            9
        } else {
            tx_sz * 3 + if tx_type == c::DCT_ADST { 1 } else if tx_type == c::ADST_DCT { 2 } else { 0 }
        };
        let scans = &SCAN_SETS[scan_index];
        let scan = &scans.scan;
        let transposed = &scans.transposed;
        let nb = &scans.neighbors;
        let seg_eob = 16usize << (tx_sz << 1);
        let bands: &[u8] = if tx_sz == c::TX_4X4 {
            &c::COEFBAND_4X4
        } else {
            &t::COEFBAND_8X8PLUS
        };

        let sx = if plane_idx > 0 { f.subsampling_x } else { 0 };
        let sy = if plane_idx > 0 { f.subsampling_y } else { 0 };
        let max_x4 = (2 * f.mi_cols) >> sx;
        let max_y4 = (2 * f.mi_rows) >> sy;
        let x4 = start_x >> 2;
        let y4 = start_y >> 2;

        unsafe {
            let above = f.above_nonzero[plane_idx];
            let left = self.state.left_nonzero.as_ptr().add(plane_idx * 16);
            let mut a = 0u8;
            let mut l = 0u8;
            for i in 0..(1usize << tx_sz) {
                if x4 + i < max_x4 {
                    a |= *above.add(x4 + i);
                }
                if y4 + i < max_y4 {
                    l |= *left.add((y4 + i) & 15);
                }
            }
            let mut ctx = (a + l) as usize;

            let is_ref = if self.is_inter { 1 } else { 0 };
            let set = (tx_sz * 2 + if plane_idx > 0 { 1 } else { 0 }) * 2 + is_ref;
            let probs = &self.p[prob::COEF + set * 108..prob::COEF + (set + 1) * 108];
            let token_base = count::TOKEN + set * 108;
            let more_base = count::MORE_COEFS + set * 72;
            let counts = &mut self.state.counts;
            let counts_on = self.counts_on;
            let seg = self.segment_id * 4 + if plane_idx > 0 { 2 } else { 0 };
            let dc_q = f.dequant[seg] as i64;
            let ac_q = f.dequant[seg + 1] as i64;
            let dq_shift = if tx_sz == c::TX_32X32 { 1 } else { 0 };
            let bit_depth = f.bit_depth as usize;
            let cache = &mut self.state.token_cache;
            let coef = self.sb_coefficients.add(self.coef_used);
            let pareto = &*PARETO_FULL;

            let mut c_idx = 0usize;
            let mut check_eob = true;
            let mut max_row_seen = 0usize;
            let n = 4usize << tx_sz;

            while c_idx < seg_eob {
                let pos = scan[c_idx] as usize;
                let band = bands[c_idx] as usize;
                let pr_off = (band * 6 + ctx) * 3;
                if check_eob {
                    let more = self.bool.read(probs[pr_off]);
                    if counts_on {
                        let m_idx = more_base + (band * 6 + ctx) * 2 + if more { 1 } else { 0 };
                        counts[m_idx] = counts[m_idx].wrapping_add(1);
                    }
                    if !more {
                        break;
                    }
                }
                if !self.bool.read(probs[pr_off + 1]) {
                    if counts_on {
                        counts[token_base + pr_off] = counts[token_base + pr_off].wrapping_add(1);
                    }
                    cache[pos] = 0;
                    check_eob = false;
                    c_idx += 1;
                    if c_idx < seg_eob {
                        ctx = (1 + cache[nb[2 * c_idx] as usize] as usize + cache[nb[2 * c_idx + 1] as usize] as usize)
                            >> 1;
                    }
                    continue;
                }
                check_eob = true;
                let value: i64;
                let token: usize;
                if !self.bool.read(probs[pr_off + 2]) {
                    token = 1;
                    value = 1;
                    if counts_on {
                        counts[token_base + pr_off + 1] = counts[token_base + pr_off + 1].wrapping_add(1);
                    }
                } else {
                    if counts_on {
                        counts[token_base + pr_off + 2] = counts[token_base + pr_off + 2].wrapping_add(1);
                    }
                    let pp = &pareto[(probs[pr_off + 2] as usize) * 8..];
                    if !self.bool.read(pp[0]) {
                        token = if !self.bool.read(pp[1]) {
                            2
                        } else if self.bool.read(pp[2]) {
                            4
                        } else {
                            3
                        };
                        value = token as i64;
                    } else if !self.bool.read(pp[3]) {
                        if !self.bool.read(pp[4]) {
                            token = 5;
                            value = 5 + if self.bool.read(159) { 1 } else { 0 };
                        } else {
                            token = 6;
                            value = 7 + if self.bool.read(165) { 2 } else { 0 } + if self.bool.read(145) { 1 } else { 0 };
                        }
                    } else if !self.bool.read(pp[5]) {
                        if !self.bool.read(pp[6]) {
                            token = 7;
                            value = 11 + Self::extra_bits(&mut self.bool, &c::CAT3_PROBS);
                        } else {
                            token = 8;
                            value = 19 + Self::extra_bits(&mut self.bool, &c::CAT4_PROBS);
                        }
                    } else if !self.bool.read(pp[7]) {
                        token = 9;
                        value = 35 + Self::extra_bits(&mut self.bool, &c::CAT5_PROBS);
                    } else {
                        token = 10;
                        let mut high = 0i64;
                        for e in 0..bit_depth.saturating_sub(8) {
                            if self.bool.read(255) {
                                high += 1i64 << (5 + bit_depth - e);
                            }
                        }
                        value = 67 + high + Self::extra_bits(&mut self.bool, &c::CAT6_PROBS);
                    }
                }
                cache[pos] = c::ENERGY_CLASS[token];
                let q = if c_idx == 0 { dc_q } else { ac_q };
                let dq = (value * q) >> dq_shift;
                let signed = if self.bool.read(128) { -dq } else { dq };
                *coef.add(transposed[c_idx] as usize) = signed as i32;
                let row = pos / n;
                if row > max_row_seen {
                    max_row_seen = row;
                }
                c_idx += 1;
                if c_idx < seg_eob {
                    ctx = (1 + cache[nb[2 * c_idx] as usize] as usize + cache[nb[2 * c_idx + 1] as usize] as usize)
                        >> 1;
                }
            }

            *self.sb_transforms.add(self.tx_count) = Vp9TxRecord {
                coef_offset: self.coef_used as i32,
                eob: c_idx as i16,
                max_row: max_row_seen as u8,
                tx_type: tx_type as u8,
            };
            self.tx_count += 1;
            if c_idx > 0 {
                self.coef_used += n * n;
                self.eob_total += 1;
            }
            c_idx
        }
    }

    #[inline(always)]
    fn extra_bits(bool_dec: &mut crate::decoders::video::vpx::bool_decoder::BoolDecoder<'_>, probs: &[u8]) -> i64 {
        let mut v = 0i64;
        for &pr in probs {
            v = (v << 1) | if bool_dec.read(pr) { 1 } else { 0 };
        }
        v
    }
}
