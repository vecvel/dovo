use super::codes::{Vc1AcSet, Vc1Codes};
use super::context::{tt, Vc1Context, Vc1FrameCoding, Vc1PictureType};
use super::tables::*;
use super::transform::{Vc1LegacyTransform, Vc1Transform};

#[derive(Clone, Copy, Debug)]
pub struct Vc1Quant {
    pub value: i32,
    pub explicit: bool,
}

impl Vc1Context {
    #[inline]
    pub fn decode_ac_coefficient(&mut self, set: &Vc1AcSet) -> Option<(bool, usize, i32)> {
        let index = self.bits.vlc(&set.vlc);
        if index < 0 {
            return None;
        }
        let idx = index as usize;
        let (mut run, mut level, last, sign): (usize, i32, bool, i32);
        if idx != set.escape {
            run = set.run[idx] as usize;
            level = set.level[idx] as i32;
            last = idx >= set.first_last || self.bits.bits_left() < 0;
            sign = self.bits.bit();
        } else {
            let mode = self.bits.decode210();
            if mode != 2 {
                let i = self.bits.vlc(&set.vlc);
                if i < 0 || (i as usize) >= set.escape {
                    return None;
                }
                let iu = i as usize;
                run = set.run[iu] as usize;
                level = set.level[iu] as i32;
                last = iu >= set.first_last;
                if mode == 0 {
                    level += if last {
                        set.last_delta_level[run]
                    } else {
                        set.delta_level[run]
                    };
                } else {
                    let clamped_l = level.min(127) as usize;
                    let delta = if last {
                        set.last_delta_run[clamped_l]
                    } else {
                        set.delta_run[clamped_l]
                    };
                    run += (delta as usize) + 1;
                }
                sign = self.bits.bit();
            } else {
                last = self.bits.flag();
                if self.esc3_level_length == 0 {
                    if self.pq < 8 || self.dquantfrm {
                        self.esc3_level_length = self.bits.read(3);
                        if self.esc3_level_length == 0 {
                            self.esc3_level_length = self.bits.read(2) + 8;
                        }
                    } else {
                        self.esc3_level_length = self.bits.unary(1, 6) + 2;
                    }
                    self.esc3_run_length = 3 + self.bits.read(2);
                }
                run = self.bits.read(self.esc3_run_length) as usize;
                sign = self.bits.bit();
                level = self.bits.read(self.esc3_level_length);
            }
        }
        Some((last, run, if sign != 0 { -level } else { level }))
    }

    pub fn macroblock_quant(&mut self) -> Vc1Quant {
        if !self.dquantfrm {
            return Vc1Quant {
                value: self.pq,
                explicit: false,
            };
        }
        let mut q = Vc1Quant {
            value: self.pq,
            explicit: false,
        };
        if self.dqprofile == 3 {
            if self.dqbilevel {
                if self.bits.flag() {
                    q = Vc1Quant {
                        value: self.altpq,
                        explicit: true,
                    };
                }
            } else {
                let diff = self.bits.read(3);
                q = Vc1Quant {
                    value: if diff != 7 {
                        self.pq + diff
                    } else {
                        self.bits.read(5)
                    },
                    explicit: true,
                };
            }
        }
        let edges = match self.dqprofile {
            2 => 1 << self.dqsbedge,
            1 => (3 << self.dqsbedge) % 15,
            0 => 15,
            _ => 0,
        };
        if ((edges & 1) != 0 && self.mb_x == 0)
            || ((edges & 2) != 0 && self.mb_y == 0)
            || ((edges & 4) != 0 && self.mb_x == self.mb_width - 1)
            || ((edges & 8) != 0 && self.mb_y == self.mb_height - 1)
        {
            q = Vc1Quant {
                value: self.altpq,
                explicit: true,
            };
        }
        if q.value <= 0 || q.value > 31 {
            q.value = 1;
        }
        q
    }

    #[inline]
    fn neighbour_quants(&self, n: usize, q: i32) -> (i32, i32, i32) {
        let i = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let left = if n == 1 || n == 3 {
            q
        } else {
            self.qscale[i - 1] as i32
        };
        let top = if n == 2 || n == 3 {
            q
        } else {
            self.qscale[i - self.mb_stride] as i32
        };
        let top_left = match n {
            3 => q,
            1 => self.qscale[i - self.mb_stride] as i32,
            2 => self.qscale[i - 1] as i32,
            _ => self.qscale[i - self.mb_stride - 1] as i32,
        };
        (left, top, top_left)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn decode_intra_block(
        &mut self,
        block_offset: usize,
        n: usize,
        coded: bool,
        quant: Vc1Quant,
        coding_set: usize,
        a_avail: bool,
        c_avail: bool,
        simple_intra: bool,
    ) -> bool {
        self.blocks[block_offset..block_offset + 64].fill(0);
        let q = quant.value;
        let codes = Vc1Codes::shared();
        let dc_vlc = &codes.dc[self.dc_table][usize::from(n >= 4)];
        let mut dc_diff = self.bits.vlc(dc_vlc);
        if dc_diff < 0 {
            return false;
        }
        if dc_diff != 0 {
            let m = if q == 1 || q == 2 { 3 - q } else { 0 };
            if dc_diff == 119 {
                dc_diff = self.bits.read(8 + m);
            } else if m > 0 {
                dc_diff = (dc_diff << m) + self.bits.read(m) - ((1 << m) - 1);
            }
            if self.bits.flag() {
                dc_diff = -dc_diff;
            }
        }
        let dc_scale = DC_SCALE[q as usize];

        let (dc_idx, dc_stride, ac_idx, ac_stride) = if n < 4 {
            let idx = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            (idx, self.b8_stride, idx * 16, self.b8_stride * 16)
        } else {
            let idx = self.mb_index(self.mb_x as isize, self.mb_y as isize);
            (idx, self.mb_stride, idx * 16, self.mb_stride * 16)
        };

        let dc_slice = if n < 4 {
            &self.dc_luma
        } else if n == 4 {
            &self.dc_cb
        } else {
            &self.dc_cr
        };

        let mut a = dc_slice[dc_idx - dc_stride] as i32;
        let mut b = dc_slice[dc_idx - dc_stride - 1] as i32;
        let mut c = dc_slice[dc_idx - 1] as i32;
        let left_pred: bool;
        let mut use_pred = self.ac_pred;
        let (nq_left, nq_top, nq_top_left) = self.neighbour_quants(n, q);

        if simple_intra {
            let outer = if self.pq < 9 || !self.seq.overlap {
                (1024 + (dc_scale >> 1)) / dc_scale
            } else {
                0
            };
            if self.first_slice_line && n != 2 && n != 3 {
                b = outer;
                a = outer;
            }
            if self.mb_x == 0 && n != 1 && n != 3 {
                b = outer;
                c = outer;
            }
            left_pred = (a - b).abs() <= (b - c).abs();
            dc_diff += if left_pred { c } else { a };
        } else {
            let dq_index = (dc_scale - 1) as usize;
            let rescale = |v: i32, q2: i32| -> i32 {
                (v * DC_SCALE[q2 as usize] * DQ_SCALE[dq_index] + 0x20000) >> 18
            };
            if c_avail && n != 1 && n != 3 && nq_left != 0 && nq_left != q {
                c = rescale(c, nq_left);
            }
            if a_avail && n != 2 && n != 3 && nq_top != 0 && nq_top != q {
                a = rescale(a, nq_top);
            }
            if a_avail && c_avail && n != 3 && nq_top_left != 0 && nq_top_left != q {
                b = rescale(b, nq_top_left);
            }
            if c_avail && (!a_avail || (a - b).abs() <= (b - c).abs()) {
                left_pred = true;
                dc_diff += c;
            } else if a_avail {
                left_pred = false;
                dc_diff += a;
            } else {
                left_pred = true;
            }
            if !a_avail && !c_avail {
                use_pred = false;
            }
        }

        {
            let dc_mut = if n < 4 {
                &mut self.dc_luma
            } else if n == 4 {
                &mut self.dc_cb
            } else {
                &mut self.dc_cr
            };
            dc_mut[dc_idx] = dc_diff as i16;
        }
        self.blocks[block_offset] = (dc_diff * dc_scale) as i16;

        let scale = q * 2 + if quant.explicit { 0 } else { self.halfpq };
        let neighbour_part_start = if left_pred {
            ac_idx - 16
        } else {
            ac_idx - ac_stride + 8
        };
        let step = if left_pred { 8 } else { 1 };
        let mut q1 = 0i32;
        let mut q2 = 0i32;
        if !simple_intra && use_pred {
            let qn = if left_pred {
                if c_avail { nq_left } else { 0 }
            } else if a_avail {
                nq_top
            } else {
                0
            };
            q1 = q * 2 + if q == self.pq { self.halfpq } else { 0 } - 1;
            q2 = if qn != 0 {
                qn * 2 + if qn == self.pq { self.halfpq } else { 0 } - 1
            } else {
                0
            };
            if q1 < 1 {
                return false;
            }
        }

        let mut pred_vals = [0i32; 8];
        if use_pred {
            let ac_slice = if n < 4 {
                &self.ac_luma
            } else if n == 4 {
                &self.ac_cb
            } else {
                &self.ac_cr
            };
            for k in 1..8 {
                let v = ac_slice[neighbour_part_start + k] as i32;
                pred_vals[k] = if q2 != 0 && q1 != q2 {
                    (v * q2 * DQ_SCALE[(q1 - 1) as usize] + 0x20000) >> 18
                } else {
                    v
                };
            }
        }

        if coded {
            let scan: &[u8] = if self.pict_type != Vc1PictureType::I && !self.is_bi {
                match self.fcm {
                    Vc1FrameCoding::Progressive => &SCAN8X8[0],
                    Vc1FrameCoding::Frame => {
                        if use_pred {
                            &SCAN8X8[if left_pred { 3 } else { 2 }]
                        } else {
                            &INTERLACED8X8
                        }
                    }
                    Vc1FrameCoding::Field => &INTERLACED8X8,
                }
            } else if self.ac_pred {
                if !use_pred && self.fcm == Vc1FrameCoding::Frame {
                    &INTERLACED8X8
                } else {
                    &SCAN8X8[if left_pred { 3 } else { 2 }]
                }
            } else if self.fcm == Vc1FrameCoding::Frame {
                &INTERLACED8X8
            } else {
                &SCAN8X8[1]
            };

            let ac_set = &codes.ac[coding_set];
            let mut i = 1usize;
            loop {
                let Some((last, run, val)) = self.decode_ac_coefficient(ac_set) else {
                    return false;
                };
                i += run;
                if i > 63 {
                    break;
                }
                self.blocks[block_offset + (scan[i] as usize)] = val as i16;
                i += 1;
                if last {
                    break;
                }
            }
            if use_pred {
                for (k, &pv) in pred_vals.iter().enumerate().skip(1) {
                    let p = block_offset + k * step;
                    self.blocks[p] = (self.blocks[p] as i32 + pv) as i16;
                }
            }
            {
                let ac_mut = if n < 4 {
                    &mut self.ac_luma
                } else if n == 4 {
                    &mut self.ac_cb
                } else {
                    &mut self.ac_cr
                };
                for k in 1..8 {
                    ac_mut[ac_idx + k] = self.blocks[block_offset + k * 8];
                    ac_mut[ac_idx + k + 8] = self.blocks[block_offset + k];
                }
            }
            for k in 1..64 {
                let b = self.blocks[block_offset + k];
                if b != 0 {
                    let mut v = (b as i32) * scale;
                    if self.pquantizer == 0 {
                        v += if v < 0 { -q } else { q };
                    }
                    self.blocks[block_offset + k] = v as i16;
                }
            }
        } else {
            let ac_mut = if n < 4 {
                &mut self.ac_luma
            } else if n == 4 {
                &mut self.ac_cb
            } else {
                &mut self.ac_cr
            };
            ac_mut[ac_idx..ac_idx + 16].fill(0);
            if use_pred {
                let base = if left_pred { 0 } else { 8 };
                for k in 1..8 {
                    let v = pred_vals[k];
                    ac_mut[ac_idx + base + k] = v as i16;
                    let mut s = v * scale;
                    if self.pquantizer == 0 && s != 0 {
                        s += if s < 0 { -q } else { q };
                    }
                    self.blocks[block_offset + k * step] = s as i16;
                }
            }
        }
        true
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values and `dst` has `h` rows of `w` bytes at `stride`.
    #[inline]
    pub unsafe fn add_residual(
        &self,
        block: *mut i16,
        lone_dc: bool,
        dst: *mut u8,
        stride: usize,
        w: i32,
        h: i32,
    ) {
        unsafe {
            if !self.seq.res_fast_tx {
                Vc1LegacyTransform::add(block, dst, stride, w, h);
                return;
            }
            match (w, h) {
                (8, 8) => {
                    if lone_dc {
                        Vc1Transform::add_constant(
                            Vc1Transform::dc8x8(*block as i32),
                            dst,
                            stride,
                            8,
                            8,
                        );
                        return;
                    }
                    Vc1Transform::inverse8x8(block);
                }
                (8, 4) => {
                    if lone_dc {
                        Vc1Transform::add_constant(
                            Vc1Transform::dc8x4(*block as i32),
                            dst,
                            stride,
                            8,
                            4,
                        );
                        return;
                    }
                    Vc1Transform::inverse8x4(block);
                }
                (4, 8) => {
                    if lone_dc {
                        Vc1Transform::add_constant(
                            Vc1Transform::dc4x8(*block as i32),
                            dst,
                            stride,
                            4,
                            8,
                        );
                        return;
                    }
                    Vc1Transform::inverse4x8(block);
                }
                _ => {
                    if lone_dc {
                        Vc1Transform::add_constant(
                            Vc1Transform::dc4x4(*block as i32),
                            dst,
                            stride,
                            4,
                            4,
                        );
                        return;
                    }
                    Vc1Transform::inverse4x4(block);
                }
            }
            Vc1Transform::add(block, dst, stride, w, h);
        }
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse_intra(&self, block: *mut i16) {
        unsafe {
            if self.seq.res_fast_tx {
                Vc1Transform::inverse8x8(block);
            } else {
                Vc1LegacyTransform::inverse8x8(block);
            }
        }
    }

    /// # Safety
    /// Caller must ensure `dst` is valid for an 8x8 block at `stride`.
    pub unsafe fn decode_inter_block(
        &mut self,
        block_offset: usize,
        quant: Vc1Quant,
        ttmb: i32,
        first_block: bool,
        dst: *mut u8,
        stride: usize,
    ) -> Option<(i32, i32)> {
        self.blocks[block_offset..block_offset + 64].fill(0);
        let codes = Vc1Codes::shared();
        let q = quant.value;
        let mut t = ttmb & 7;
        let mut sub_pattern = 0;
        if ttmb == -1 {
            let s = self.bits.vlc(&codes.ttblk[self.tt_index]);
            if s < 0 {
                return None;
            }
            t = tt::FROM_TTBLK[self.tt_index][s as usize];
        }
        let mut subblocks_4x4 = 0xFi32;
        if t == tt::T4X4 {
            let s = self.bits.vlc(&codes.subblock[self.tt_index]);
            if s < 0 {
                return None;
            }
            let coded_pattern = s + 1;
            subblocks_4x4 = 0;
            for j in 0..4 {
                if (coded_pattern & (8 >> j)) != 0 {
                    subblocks_4x4 |= 1 << j;
                }
            }
        }
        if t != tt::T8X8
            && t != tt::T4X4
            && ((self.ttmbf || (ttmb != -1 && (ttmb & 8) != 0 && !first_block))
                || (!self.seq.res_rtm_flag && !first_block))
        {
            sub_pattern = self.bits.decode012();
            if sub_pattern != 0 {
                sub_pattern ^= 3;
            }
            if t == tt::T8X4_TOP || t == tt::T8X4_BOTTOM {
                t = tt::T8X4;
            }
            if t == tt::T4X8_RIGHT || t == tt::T4X8_LEFT {
                t = tt::T4X8;
            }
        }
        if t == tt::T8X4_TOP || t == tt::T8X4_BOTTOM {
            sub_pattern = if t == tt::T8X4_TOP { 1 } else { 2 };
            t = tt::T8X4;
        }
        if t == tt::T4X8_RIGHT || t == tt::T4X8_LEFT {
            sub_pattern = if t == tt::T4X8_LEFT { 1 } else { 2 };
            t = tt::T4X8;
        }
        let scale = q * 2 + if quant.explicit { 0 } else { self.halfpq };
        let coding_set2 = self.coding_set2;
        let pquantizer = self.pquantizer;
        let interlaced_scan = self.fcm != Vc1FrameCoding::Progressive;

        let read_coeffs = |ctx: &mut Vc1Context, scan: &[u8], count: usize, offset: usize| -> Option<usize> {
            let ac_set = &Vc1Codes::shared().ac[coding_set2];
            let mut i = 0usize;
            loop {
                let (last, run, val) = ctx.decode_ac_coefficient(ac_set)?;
                i += run;
                if i >= count {
                    break;
                }
                let mut v = val * scale;
                if pquantizer == 0 {
                    v += if v < 0 { -q } else { q };
                }
                ctx.blocks[block_offset + offset + (scan[i] as usize)] = v as i16;
                i += 1;
                if last {
                    break;
                }
            }
            Some(i)
        };

        let mut pattern = 0;
        match t {
            tt::T8X8 => {
                pattern = 0xF;
                let scan: &[u8] = if interlaced_scan {
                    &INTERLACED8X8
                } else {
                    &SCAN8X8[0]
                };
                let used = read_coeffs(self, scan, 64, 0)?;
                let bptr = unsafe { self.blocks.as_mut_ptr().add(block_offset) };
                unsafe { self.add_residual(bptr, used == 1, dst, stride, 8, 8) };
            }
            tt::T4X4 => {
                pattern = subblocks_4x4;
                let scan: &[u8] = if interlaced_scan {
                    &INTERLACED4X4
                } else {
                    &PROGRESSIVE4X4
                };
                for j in 0..4 {
                    if (subblocks_4x4 & (1 << j)) == 0 {
                        continue;
                    }
                    let off = (j & 1) * 4 + (j & 2) * 16;
                    let used = read_coeffs(self, scan, 16, off)?;
                    let bptr = unsafe { self.blocks.as_mut_ptr().add(block_offset + off) };
                    let d = unsafe { dst.add((j & 1) * 4 + (j & 2) * 2 * stride) };
                    unsafe { self.add_residual(bptr, used == 1, d, stride, 4, 4) };
                }
            }
            tt::T8X4 => {
                let scan: &[u8] = if interlaced_scan {
                    &INTERLACED8X4
                } else if self.seq.is_advanced() {
                    &ADVANCED8X4
                } else {
                    &SIMPLE8X4
                };
                for j in 0..2 {
                    if (sub_pattern & (2 >> j)) != 0 {
                        continue;
                    }
                    pattern |= if j == 0 { 3 } else { 12 };
                    let off = j * 32;
                    let used = read_coeffs(self, scan, 32, off)?;
                    let bptr = unsafe { self.blocks.as_mut_ptr().add(block_offset + off) };
                    let d = unsafe { dst.add(j * 4 * stride) };
                    unsafe { self.add_residual(bptr, used == 1, d, stride, 8, 4) };
                }
            }
            _ => {
                let scan: &[u8] = if interlaced_scan {
                    &INTERLACED4X8
                } else if self.seq.is_advanced() {
                    &ADVANCED4X8
                } else {
                    &SIMPLE4X8
                };
                for j in 0..2 {
                    if (sub_pattern & (2 >> j)) != 0 {
                        continue;
                    }
                    pattern |= if j == 0 { 5 } else { 10 };
                    let off = j * 4;
                    let used = read_coeffs(self, scan, 32, off)?;
                    let bptr = unsafe { self.blocks.as_mut_ptr().add(block_offset + off) };
                    let d = unsafe { dst.add(j * 4) };
                    unsafe { self.add_residual(bptr, used == 1, d, stride, 4, 8) };
                }
            }
        }
        Some((pattern, t))
    }
}
