//! VC-1 progressive macroblock layer: I, P (1MV / 4MV, skipped, intra) and B
//! (direct, forward, backward, interpolated) macroblocks, and the row-scanning loop
//! (SMPTE 421M §7.1.3, §8.1–§8.4).

use super::blocks::Vc1Quant;
use super::codes::Vc1Codes;
use super::context::{Vc1BType, Vc1Context, Vc1FrameCoding, Vc1PictureType};
use super::transform::Vc1Transform;
use crate::decoders::video::intrax8::{IntraX8, X8Plane, X8Quant};

impl Vc1Context {
    /// Decodes an X8 intra picture (simple / main profile with X8 enabled) into `cur`.
    pub fn decode_x8_picture(&mut self) -> bool {
        let frame = &mut self.cur.frame;
        let planes = [
            X8Plane { origin: frame.y.ptr_mut(0, 0), stride: frame.y.stride },
            X8Plane { origin: frame.cb.ptr_mut(0, 0), stride: frame.cb.stride },
            X8Plane { origin: frame.cr.ptr_mut(0, 0), stride: frame.cr.stride },
        ];
        let quant = X8Quant {
            dquant: 2 * self.pq + self.halfpq,
            qsum: if self.pquantizer == 0 { self.pq } else { 0 },
        };
        IntraX8::default().decode(&mut self.bits, planes, self.mb_width, self.mb_height, quant, self.seq.loop_filter)
    }

    // ── Shared helpers ─────────────────────────────────────────────────────

    /// Coded-block prediction for luma block `n` (§8.1.1.5): predicts, stores and returns.
    pub fn predict_coded(&mut self, n: usize, bit: i32) -> i32 {
        let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
        let a = self.coded_block[xy.wrapping_sub(1)] as i32;
        let b = self.coded_block[xy.wrapping_sub(1 + self.b8_stride)] as i32;
        let c = self.coded_block[xy.wrapping_sub(self.b8_stride)] as i32;
        let v = bit ^ (if b == c { a } else { c });
        self.coded_block[xy] = v as u8;
        v
    }

    /// Whether the neighbours of block `n` above (`a`) and to the left (`c`) are intra.
    pub fn intra_neighbours(&self, n: usize) -> (bool, bool) {
        if n < 4 {
            let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            let above = (n == 2 || n == 3 || !self.first_slice_line)
                && self.blk_intra[xy.wrapping_sub(self.b8_stride)] != 0;
            let left = (n == 1 || n == 3 || self.mb_x != 0)
                && self.blk_intra[xy.wrapping_sub(1)] != 0;
            return (above, left);
        }
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let bit = 1u8 << n;
        let above = !self.first_slice_line
            && (self.mb_intra_bits[mbi.wrapping_sub(self.mb_stride)] & bit) != 0;
        let left = self.mb_x != 0
            && (self.mb_intra_bits[mbi.wrapping_sub(1)] & bit) != 0;
        (above, left)
    }

    /// Stores an inverse-transformed intra block `n` from `self.blocks[block_offset..]` into the
    /// intra plane (field-interleaved luma when `field_tx`).
    pub fn store_intra(&mut self, block_offset: usize, n: usize, field_tx: bool) {
        let p = if n < 4 { 0 } else { n - 3 };
        let intra = self.intra_destination(p);
        let (base_off, stride_mult) = if p == 0 {
            let off = self.mb_y * 16 * intra.stride
                + self.mb_x * 16
                + (n & 1) * 8
                + if field_tx { (n >> 1) * intra.stride } else { (n >> 1) * 8 * intra.stride };
            let sm = if field_tx { 2 } else { 1 };
            (off, sm)
        } else {
            let off = self.mb_y * 8 * intra.stride + self.mb_x * 8;
            (off, 1usize)
        };
        let stride = intra.stride * stride_mult;
        let src = unsafe { self.blocks.as_ptr().add(block_offset) };
        for y in 0..8usize {
            let dst = unsafe { intra.base.add(base_off + y * stride) };
            unsafe {
                std::ptr::copy_nonoverlapping(src.add(y * 8), dst, 8);
            }
        }
    }

    /// Writes an intra block of a B picture straight to the sample plane.
    pub fn put_intra_direct(&mut self, block_offset: usize, n: usize, field_tx: bool) {
        let p = if n < 4 { 0 } else { n - 3 };
        let d = self.destination(p);
        let (base_off, stride_mult) = if p == 0 {
            let off = (self.mb_y * 16) as isize * d.stride as isize
                + (self.mb_x * 16 + (n & 1) * 8) as isize
                + if field_tx { (n >> 1) as isize * d.stride as isize } else { ((n >> 1) * 8) as isize * d.stride as isize };
            (off, if field_tx { 2usize } else { 1 })
        } else {
            let off = (self.mb_y * 8) as isize * d.stride as isize + (self.mb_x * 8) as isize;
            (off, 1usize)
        };
        let stride = d.stride * stride_mult;
        let dst = unsafe { d.base.offset(base_off) };
        let src = unsafe { self.blocks.as_ptr().add(block_offset) };
        unsafe { Vc1Transform::put(src, 8, dst, stride, 128) };
    }

    /// Returns `(dst_ptr, stride)` for inter block `n`.
    pub fn inter_destination(&mut self, n: usize, field_tx: bool) -> (*mut u8, usize) {
        if n >= 4 {
            let d = self.destination(n - 3);
            let off = (self.mb_y * 8) as isize * d.stride as isize + (self.mb_x * 8) as isize;
            return (unsafe { d.base.offset(off) }, d.stride);
        }
        let d = self.destination(0);
        let base = unsafe {
            d.base.offset(
                (self.mb_y * 16) as isize * d.stride as isize
                    + (self.mb_x * 16 + (n & 1) * 8) as isize,
            )
        };
        if field_tx {
            (
                unsafe { base.offset((n >> 1) as isize * d.stride as isize) },
                d.stride * 2,
            )
        } else {
            (
                unsafe { base.offset(((n >> 1) * 8) as isize * d.stride as isize) },
                d.stride,
            )
        }
    }

    /// Decodes the six intra blocks of the current macroblock. When `to_plane` the result
    /// goes to the intra plane (I / P); otherwise directly to samples (B).
    pub fn decode_intra_blocks(
        &mut self,
        cbp: i32,
        quant: Vc1Quant,
        simple_intra: bool,
        predict_cbp: bool,
        field_tx: bool,
        to_plane: bool,
    ) -> bool {
        for n in 0..6usize {
            let mut coded = (cbp >> (5 - n as i32)) & 1;
            if predict_cbp && n < 4 {
                coded = self.predict_coded(n, coded);
            }
            let avail = if simple_intra {
                (true, true)
            } else {
                self.intra_neighbours(n)
            };
            let cs = if n < 4 { self.coding_set } else { self.coding_set2 };
            let off = n * 64;
            if !self.decode_intra_block(off, n, coded != 0, quant, cs, avail.0, avail.1, simple_intra) {
                return false;
            }
            unsafe {
                let bptr = self.blocks.as_mut_ptr().add(off);
                self.inverse_intra(bptr);
            }
            if n < 4 {
                let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                self.blk_intra[bxy] = 1;
            }
            if to_plane {
                self.store_intra(off, n, field_tx);
            } else {
                self.put_intra_direct(off, n, field_tx);
            }
        }
        true
    }

    /// Clears DC predictors of the current macroblock (inter blocks predict nothing).
    pub fn clear_dc(&mut self) {
        for n in 0..4usize {
            let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            self.dc_luma[bxy] = 0;
        }
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        self.dc_cb[mbi] = 0;
        self.dc_cr[mbi] = 0;
    }

    pub fn mark_inter_blocks(&mut self) {
        for n in 0..4usize {
            let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            self.blk_intra[bxy] = 0;
        }
    }

    // ── Picture row loop ───────────────────────────────────────────────────

    /// Decodes macroblock rows `row_start..row_end` of the current picture (a slice).
    pub fn decode_rows(&mut self, row_start: usize, row_end: usize) -> bool {
        if row_start < self.mb_height && !self.slice_top.is_empty() {
            self.slice_top[row_start] = 1;
        }
        if row_start > 0 && !self.coded_block.is_empty() {
            let r = 2 * row_start * self.b8_stride;
            let end = (r + self.b8_stride).min(self.coded_block.len());
            if r < self.coded_block.len() {
                self.coded_block[r..end].fill(0);
            }
        }
        let row_end = row_end.min(self.mb_height);
        for y in row_start..row_end {
            self.mb_y = y;
            self.first_slice_line = y == row_start;
            for x in 0..self.mb_width {
                self.mb_x = x;
                let ok = if self.pict_type == Vc1PictureType::I || self.is_bi {
                    self.decode_intra_mb()
                } else if self.pict_type == Vc1PictureType::P {
                    match self.fcm {
                        Vc1FrameCoding::Progressive => self.decode_p_mb(),
                        Vc1FrameCoding::Field => self.decode_p_mb_field(),
                        Vc1FrameCoding::Frame => self.decode_p_mb_frame(),
                    }
                } else {
                    match self.fcm {
                        Vc1FrameCoding::Progressive => self.decode_b_mb(),
                        Vc1FrameCoding::Field => self.decode_b_mb_field(),
                        Vc1FrameCoding::Frame => self.decode_b_mb_frame(),
                    }
                };
                if !ok || self.bits.bits_left() < -64 {
                    return false;
                }
            }
        }
        true
    }

    // ── I macroblocks ──────────────────────────────────────────────────────

    pub fn decode_intra_mb(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        self.mb_intra = true;
        let mut ft = false;
        if self.seq.is_advanced() {
            if self.fcm == Vc1FrameCoding::Frame {
                ft = if self.raw_field_tx { self.bits.flag() } else { self.plane_field_tx[pi] != 0 };
            }
            let cbp = self.bits.vlc(&Vc1Codes::shared().intra_cbp);
            if cbp < 0 {
                return false;
            }
            self.ac_pred = if self.raw_ac_pred { self.bits.flag() } else { self.plane_ac_pred[pi] != 0 };
            let condover = self.condover;
            let overflag = if condover == 2 {
                if self.raw_overflags { self.bits.flag() } else { self.plane_overflags[pi] != 0 }
            } else {
                false
            };
            let quant = self.macroblock_quant();
            self.qscale[mbi] = quant.value as u8;
            self.field_tx[mbi] = u8::from(ft);
            self.overlap_mb[mbi] = u8::from(
                self.seq.overlap && (self.pq >= 9 || condover == 1 || (condover == 2 && overflag)),
            );
            self.mb_intra_bits[mbi] = 0x3F;
            self.cbp_bits[mbi] = 0x00FF_FFFF;
            self.tt_bits[mbi] = 0;
            return self.decode_intra_blocks(cbp, quant, false, true, ft, true);
        }
        let cbp = self.bits.vlc(&Vc1Codes::shared().intra_cbp);
        if cbp < 0 {
            return false;
        }
        self.ac_pred = self.bits.flag();
        self.qscale[mbi] = self.pq as u8;
        self.overlap_mb[mbi] = u8::from(self.seq.overlap && self.pq >= 9);
        self.mb_intra_bits[mbi] = 0x3F;
        self.cbp_bits[mbi] = 0x00FF_FFFF;
        self.tt_bits[mbi] = 0;
        let quant = Vc1Quant { value: self.pq, explicit: false };
        self.decode_intra_blocks(cbp, quant, true, true, false, true)
    }

    // ── P macroblocks ──────────────────────────────────────────────────────

    pub fn decode_p_mb(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        let four_mv = if self.raw_mv_type { self.bits.flag() } else { self.plane_mv_type[pi] != 0 };
        let skipped = if self.raw_skip { self.bits.flag() } else { self.plane_skip[pi] != 0 };
        let mut block_cbp: u32 = 0;
        let mut block_tt: u32 = 0;
        let mut intra_bits: u8 = 0;
        let mut ttmb = self.ttfrm;
        let mut first_block = true;
        self.clear_dc();
        self.overlap_mb[mbi] = u8::from(self.seq.overlap && self.pq >= 9);
        if !four_mv {
            if skipped {
                self.mb_intra = false;
                self.mark_inter_blocks();
                self.qscale[mbi] = 0;
                self.predict_mv(0, 0, 0, true, 0, 0);
                self.mc_one_mv(0, false);
                let v0 = [self.cur_mv[0][0][0], self.cur_mv[0][0][1]];
                self.store_direct(v0, None, false, false);
            } else {
                let (dx, dy, coeffs, intra) = self.read_mv_data();
                self.mb_intra = intra;
                self.predict_mv(0, dx, dy, true, 0, 0);
                let mut quant = Vc1Quant { value: self.pq, explicit: false };
                let mut cbp = 0i32;
                if self.mb_intra && !coeffs {
                    quant = self.macroblock_quant();
                    self.ac_pred = self.bits.flag();
                } else if coeffs {
                    if self.mb_intra { self.ac_pred = self.bits.flag(); }
                    let Some(cbp_vlc) = self.cbp_vlc else { return false };
                    cbp = self.bits.vlc(cbp_vlc);
                    if cbp < 0 { return false; }
                    quant = self.macroblock_quant();
                }
                self.qscale[mbi] = quant.value as u8;
                if !self.ttmbf && !self.mb_intra && coeffs {
                    ttmb = self.bits.vlc(&Vc1Codes::shared().ttmb[self.tt_index]);
                    if ttmb < 0 { return false; }
                }
                if self.mb_intra {
                    self.mark_inter_blocks();
                    for n in 0..4usize {
                        let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                        self.blk_intra[bxy] = 1;
                    }
                    self.mb_intra_bits[mbi] = 0x3F;
                    if !self.decode_intra_blocks(cbp, quant, false, false, false, true) { return false; }
                    block_cbp = 0x00FF_FFFF;
                    intra_bits = 0x3F;
                    self.store_direct([0, 0], None, true, false);
                } else {
                    self.mark_inter_blocks();
                    self.mc_one_mv(0, false);
                    for n in 0..6usize {
                        if (cbp >> (5 - n as i32)) & 1 == 0 { continue; }
                        let (dst, stride) = self.inter_destination(n, false);
                        match unsafe { self.decode_inter_block(n * 64, quant, ttmb, first_block, dst, stride) } {
                            None => return false,
                            Some((pattern, tt)) => {
                                block_cbp |= (pattern as u32) << (4 * n);
                                block_tt |= (tt as u32) << (4 * n);
                            }
                        }
                        if !self.ttmbf && ttmb < 8 { ttmb = -1; }
                        first_block = false;
                    }
                    let v0 = [self.cur_mv[0][0][0], self.cur_mv[0][0][1]];
                    self.store_direct(v0, None, false, false);
                }
            }
        } else {
            // 4MV
            if skipped {
                self.mb_intra = false;
                self.mark_inter_blocks();
                self.qscale[mbi] = 0;
                for n in 0..4usize {
                    self.predict_mv(n, 0, 0, false, 0, 0);
                    self.mc_four_mv_luma(n, 0, false);
                }
                let t = self.mc_four_mv_chroma(0, &[false; 4]);
                let v = t.unwrap_or([0, 0]);
                self.store_direct(v, None, t.is_none(), false);
            } else {
                let Some(cbp_vlc) = self.cbp_vlc else { return false };
                let cbp = self.bits.vlc(cbp_vlc);
                if cbp < 0 { return false; }
                let mut is_intra = [false; 6];
                let mut is_coded = [false; 6];
                let mut intra_count = 0usize;
                let mut coded_inter = false;
                for n in 0..4usize {
                    let (mut dx, mut dy, mut coeffs, mut intra) = (0, 0, false, false);
                    self.mb_intra = false;
                    if (cbp >> (5 - n as i32)) & 1 != 0 {
                        (dx, dy, coeffs, intra) = self.read_mv_data();
                    }
                    self.mb_intra = intra;
                    let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                    self.blk_intra[bxy] = 0;
                    self.predict_mv(n, dx, dy, false, 0, 0);
                    if !self.mb_intra { self.mc_four_mv_luma(n, 0, false); }
                    is_intra[n] = self.mb_intra;
                    is_coded[n] = coeffs;
                    if self.mb_intra { intra_count += 1; }
                    let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                    self.blk_intra[bxy] = u8::from(self.mb_intra);
                    if !self.mb_intra && coeffs { coded_inter = true; }
                }
                for n in 4..6usize {
                    is_intra[n] = intra_count >= 3;
                    is_coded[n] = (cbp >> (5 - n as i32)) & 1 != 0;
                    if !is_intra[n] && is_coded[n] { coded_inter = true; }
                }
                let t = self.mc_four_mv_chroma(0, &[is_intra[0], is_intra[1], is_intra[2], is_intra[3]]);
                let v = t.unwrap_or([0, 0]);
                self.store_direct(v, None, t.is_none(), false);
                for (n, &intra) in is_intra.iter().enumerate() {
                    if intra { intra_bits |= 1u8 << n; }
                }
                self.mb_intra_bits[mbi] = intra_bits;
                if intra_count == 0 && !coded_inter {
                    self.qscale[mbi] = self.pq as u8;
                } else {
                    let quant = self.macroblock_quant();
                    self.qscale[mbi] = quant.value as u8;
                    let mut intra_pred = false;
                    for (n, &intra) in is_intra.iter().enumerate() {
                        if intra {
                            let nb = self.intra_neighbours(n);
                            if nb.0 || nb.1 { intra_pred = true; break; }
                        }
                    }
                    self.ac_pred = if intra_pred { self.bits.flag() } else { false };
                    if !self.ttmbf && coded_inter {
                        ttmb = self.bits.vlc(&Vc1Codes::shared().ttmb[self.tt_index]);
                        if ttmb < 0 { return false; }
                    }
                    for n in 0..6usize {
                        self.mb_intra = is_intra[n];
                        let off = n * 64;
                        if is_intra[n] {
                            let avail = self.intra_neighbours(n);
                            let cs = if n < 4 { self.coding_set } else { self.coding_set2 };
                            if !self.decode_intra_block(off, n, is_coded[n], quant, cs, avail.0, avail.1, false) {
                                return false;
                            }
                            unsafe {
                                let bptr = self.blocks.as_mut_ptr().add(off);
                                self.inverse_intra(bptr);
                            }
                            self.store_intra(off, n, false);
                            block_cbp |= 0xFu32 << (4 * n);
                        } else if is_coded[n] {
                            let (dst, stride) = self.inter_destination(n, false);
                            match unsafe { self.decode_inter_block(off, quant, ttmb, first_block, dst, stride) } {
                                None => return false,
                                Some((pattern, tt)) => {
                                    block_cbp |= (pattern as u32) << (4 * n);
                                    block_tt |= (tt as u32) << (4 * n);
                                }
                            }
                            if !self.ttmbf && ttmb < 8 { ttmb = -1; }
                            first_block = false;
                        }
                    }
                    self.mb_intra = false;
                }
            }
        }
        if self.mb_intra_bits[mbi] == 0 { self.mb_intra_bits[mbi] = intra_bits; }
        self.cbp_bits[mbi] = block_cbp;
        self.tt_bits[mbi] = block_tt;
        true
    }

    // ── B macroblocks ──────────────────────────────────────────────────────

    pub fn mc_b(&mut self, direct: bool, btype: Vc1BType) {
        if direct || btype == Vc1BType::Interpolated {
            self.mc_one_mv(0, false);
            self.mc_one_mv(1, true);
        } else {
            self.mc_one_mv(if btype == Vc1BType::Backward { 1 } else { 0 }, false);
        }
    }

    pub fn decode_b_mb(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        let direct = if self.raw_direct { self.bits.flag() } else { self.plane_direct[pi] != 0 };
        let skipped = if self.raw_skip { self.bits.flag() } else { self.plane_skip[pi] != 0 };
        let mut dmv_x = [0i32; 2];
        let mut dmv_y = [0i32; 2];
        let mut btype = Vc1BType::Backward;
        let mut coeffs = false;
        let mut ttmb = self.ttfrm;
        let mut first_block = true;
        self.mb_intra = false;
        self.clear_dc();
        self.mark_inter_blocks();
        self.qscale[mbi] = 0;
        self.mb_intra_bits[mbi] = 0;
        if !direct {
            if !skipped {
                let (dx, dy, c, intra) = self.read_mv_data();
                self.mb_intra = intra;
                coeffs = c;
                dmv_x = [dx, dx];
                dmv_y = [dy, dy];
            }
            if skipped || !self.mb_intra {
                match self.bits.decode012() {
                    0 => btype = if self.bfraction >= 128 { Vc1BType::Backward } else { Vc1BType::Forward },
                    1 => btype = if self.bfraction >= 128 { Vc1BType::Forward } else { Vc1BType::Backward },
                    _ => { btype = Vc1BType::Interpolated; dmv_x[0] = 0; dmv_y[0] = 0; }
                }
            }
        }
        if skipped {
            if direct { btype = Vc1BType::Interpolated; }
            self.predict_b_mv(dmv_x, dmv_y, direct, btype);
            self.mc_b(direct, btype);
            return true;
        }
        let mut cbp = 0i32;
        let quant: Vc1Quant;
        if direct {
            let Some(cbp_vlc) = self.cbp_vlc else { return false };
            cbp = self.bits.vlc(cbp_vlc);
            if cbp < 0 { return false; }
            quant = self.macroblock_quant();
            self.qscale[mbi] = quant.value as u8;
            if !self.ttmbf {
                ttmb = self.bits.vlc(&Vc1Codes::shared().ttmb[self.tt_index]);
                if ttmb < 0 { return false; }
            }
            self.predict_b_mv(dmv_x, dmv_y, true, btype);
            self.mc_b(true, btype);
        } else {
            if !coeffs && !self.mb_intra {
                self.predict_b_mv(dmv_x, dmv_y, false, btype);
                self.mc_b(false, btype);
                return true;
            }
            if self.mb_intra && !coeffs {
                quant = self.macroblock_quant();
                self.qscale[mbi] = quant.value as u8;
                self.ac_pred = self.bits.flag();
                self.predict_b_mv(dmv_x, dmv_y, false, btype);
            } else {
                if btype == Vc1BType::Interpolated {
                    let (dx, dy, c, _) = self.read_mv_data();
                    dmv_x[0] = dx;
                    dmv_y[0] = dy;
                    if !c {
                        self.predict_b_mv(dmv_x, dmv_y, false, btype);
                        self.mc_b(false, btype);
                        return true;
                    }
                }
                self.predict_b_mv(dmv_x, dmv_y, false, btype);
                if !self.mb_intra { self.mc_b(false, btype); }
                if self.mb_intra { self.ac_pred = self.bits.flag(); }
                let Some(cbp_vlc) = self.cbp_vlc else { return false };
                cbp = self.bits.vlc(cbp_vlc);
                if cbp < 0 { return false; }
                quant = self.macroblock_quant();
                self.qscale[mbi] = quant.value as u8;
                if !self.ttmbf && !self.mb_intra {
                    ttmb = self.bits.vlc(&Vc1Codes::shared().ttmb[self.tt_index]);
                    if ttmb < 0 { return false; }
                }
            }
        }
        if self.mb_intra {
            self.mb_intra_bits[mbi] = 0x3F;
            return self.decode_intra_blocks(cbp, quant, false, false, false, false);
        }
        for n in 0..6usize {
            if (cbp >> (5 - n as i32)) & 1 == 0 { continue; }
            let (dst, stride) = self.inter_destination(n, false);
            if unsafe { self.decode_inter_block(n * 64, quant, ttmb, first_block, dst, stride) }.is_none() {
                return false;
            }
            if !self.ttmbf && ttmb < 8 { ttmb = -1; }
            first_block = false;
        }
        true
    }
}
