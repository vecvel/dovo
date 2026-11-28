#![allow(dead_code)]

//! VC-1 Advanced profile interlaced macroblocks: field pictures (§10.x) and interlaced frame
//! pictures (§9.x).

use super::blocks::Vc1Quant;
use super::codes::Vc1Codes;
use super::context::{Vc1BType, Vc1Context, Vc1FrameCoding, Vc1PictureType};
use super::tables;

impl Vc1Context {
    // ── Shared interlaced helpers ──────────────────────────────────────────

    fn read_interlaced_cbp(&mut self) -> Option<i32> {
        let vlc = self.cbp_vlc?;
        let s = self.bits.vlc(vlc);
        if s >= 0 { Some(s + 1) } else { None }
    }

    fn decode_inter_residual(&mut self, cbp: i32, quant: Vc1Quant, field_tx: bool) -> bool {
        let mut ttmb = self.ttfrm;
        if !self.ttmbf && cbp != 0 {
            ttmb = self.bits.vlc(&Vc1Codes::shared().ttmb[self.tt_index]);
            if ttmb < 0 { return false; }
        }
        let mut first_block = true;
        let mut block_cbp: u32 = 0;
        let mut block_tt: u32 = 0;
        for n in 0..6usize {
            if (cbp >> (5 - n as i32)) & 1 == 0 { continue; }
            let ftx = field_tx && n < 4;
            let (dst, stride) = self.inter_destination(n, ftx);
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
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        self.cbp_bits[mbi] = block_cbp;
        self.tt_bits[mbi] = block_tt;
        true
    }

    fn decode_interlaced_intra(&mut self, has_coeffs_bit: Option<bool>, field_tx_bit: bool) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        self.mb_intra = true;
        let mut ft = false;
        if field_tx_bit { ft = self.bits.flag(); }
        let mut cbp = 0i32;
        let quant: Vc1Quant;
        if self.field_mode() {
            quant = self.macroblock_quant();
            self.ac_pred = self.bits.flag();
            if has_coeffs_bit == Some(true) {
                cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
            }
        } else {
            let has = has_coeffs_bit.unwrap_or_else(|| self.bits.flag());
            if has {
                cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
            }
            self.ac_pred = self.bits.flag();
            quant = self.macroblock_quant();
        }
        self.qscale[mbi] = quant.value as u8;
        self.field_tx[mbi] = u8::from(ft);
        self.mb_intra_bits[mbi] = 0x3F;
        self.cbp_bits[mbi] = 0xFFFF_FF;
        self.tt_bits[mbi] = 0;
        self.overlap_mb[mbi] = u8::from(self.seq.overlap && self.pq >= 9 && self.pict_type == Vc1PictureType::P);
        for n in 0..4usize {
            let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            self.blk_intra[bxy] = 1;
        }
        if self.fcm == Vc1FrameCoding::Frame {
            self.predict_mv_frame(0, 0, 0, 1, 0);
        } else {
            self.predict_mv(0, 0, 0, true, 0, 0);
        }
        self.store_direct([0, 0], None, true, false);
        self.decode_intra_blocks(cbp, quant, false, false, ft, self.pict_type == Vc1PictureType::P)
    }

    // ── Field P macroblocks ────────────────────────────────────────────────

    pub fn decode_p_mb_field(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        self.clear_dc();
        let mode_vlc = match self.mb_mode_vlc { Some(v) => v, None => return false };
        let mode = self.bits.vlc(mode_vlc);
        if mode < 0 { return false; }
        if mode <= 1 { return self.decode_interlaced_intra(Some(mode & 1 != 0), false); }
        self.mb_intra = false;
        self.mark_inter_blocks();
        self.mb_intra_bits[mbi] = 0;
        self.overlap_mb[mbi] = 0;
        let coeffs: bool;
        if mode <= 5 {
            let (mut dx, mut dy, mut pred_flag) = (0, 0, 0);
            if mode & 1 != 0 { (dx, dy, pred_flag) = self.read_mv_data_interlaced(); }
            self.predict_mv(0, dx, dy, true, pred_flag, 0);
            self.mc_one_mv(0, false);
            coeffs = mode & 2 == 0;
            let v0 = [self.cur_mv[0][0][0], self.cur_mv[0][0][1]];
            let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, 0);
            let opposite = self.mv_field[0][bxy] != 0;
            self.store_direct(v0, None, false, opposite);
        } else {
            let fv = match self.four_mv_vlc { Some(v) => v, None => return false };
            let pattern = self.bits.vlc(fv);
            if pattern < 0 { return false; }
            for n in 0..4usize {
                let (mut dx, mut dy, mut pred_flag) = (0, 0, 0);
                if pattern & (8 >> n) != 0 { (dx, dy, pred_flag) = self.read_mv_data_interlaced(); }
                self.predict_mv(n, dx, dy, false, pred_flag, 0);
                self.mc_four_mv_luma(n, 0, false);
            }
            self.mc_four_mv_chroma(0, &[false; 4]);
            let (tx, ty, dom) = self.dominant_luma_mv(0);
            self.store_direct([tx, ty], None, false, dom > 2);
            coeffs = mode & 1 != 0;
        }
        let mut cbp = 0i32;
        if coeffs {
            cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
        }
        let quant = if cbp != 0 { self.macroblock_quant() } else { Vc1Quant { value: self.pq, explicit: false } };
        self.qscale[mbi] = quant.value as u8;
        self.decode_inter_residual(cbp, quant, false)
    }

    pub fn decode_b_mb_field(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        self.clear_dc();
        let mode_vlc = match self.mb_mode_vlc { Some(v) => v, None => return false };
        let mode = self.bits.vlc(mode_vlc);
        if mode < 0 { return false; }
        if mode <= 1 { return self.decode_interlaced_intra(Some(mode & 1 != 0), false); }
        self.mb_intra = false;
        self.mark_inter_blocks();
        self.mb_intra_bits[mbi] = 0;
        let forward = if self.raw_forward { self.bits.flag() } else { self.plane_forward[pi] != 0 };
        let mut dmv_x = [0i32; 2];
        let mut dmv_y = [0i32; 2];
        let mut pred_flag = [0i32; 2];
        let coeffs: bool;
        if mode <= 5 {
            let mut interp_mvp = false;
            if forward {
                self.bmv_type = Vc1BType::Forward;
            } else {
                match self.bits.decode012() {
                    0 => self.bmv_type = Vc1BType::Backward,
                    1 => self.bmv_type = Vc1BType::Direct,
                    _ => { self.bmv_type = Vc1BType::Interpolated; interp_mvp = self.bits.flag(); }
                }
            }
            if self.bmv_type != Vc1BType::Direct && mode & 1 != 0 {
                let k = if self.bmv_type == Vc1BType::Backward { 1 } else { 0 };
                let (dx, dy, pf) = self.read_mv_data_interlaced();
                dmv_x[k] = dx; dmv_y[k] = dy; pred_flag[k] = pf;
            }
            if interp_mvp {
                let (dx, dy, pf) = self.read_mv_data_interlaced();
                dmv_x[1] = dx; dmv_y[1] = dy; pred_flag[1] = pf;
            }
            if self.bmv_type == Vc1BType::Direct { dmv_x = [0; 2]; dmv_y = [0; 2]; pred_flag = [0; 2]; }
            self.predict_b_mv_field(0, dmv_x, dmv_y, true, pred_flag);
            if self.bmv_type == Vc1BType::Direct || self.bmv_type == Vc1BType::Interpolated {
                self.mc_one_mv(0, false);
                self.mc_one_mv(1, true);
            } else {
                self.mc_one_mv(if self.bmv_type == Vc1BType::Backward { 1 } else { 0 }, false);
            }
            coeffs = mode & 2 == 0;
        } else {
            if forward { self.bmv_type = Vc1BType::Forward; } else { self.bmv_type = Vc1BType::Backward; }
            let fv = match self.four_mv_vlc { Some(v) => v, None => return false };
            let pattern = self.bits.vlc(fv);
            if pattern < 0 { return false; }
            let dir = if self.bmv_type == Vc1BType::Backward { 1 } else { 0 };
            for n in 0..4usize {
                dmv_x = [0; 2]; dmv_y = [0; 2]; pred_flag = [0; 2];
                if pattern & (8 >> n) != 0 {
                    let (dx, dy, pf) = self.read_mv_data_interlaced();
                    dmv_x[dir] = dx; dmv_y[dir] = dy; pred_flag[dir] = pf;
                }
                self.predict_b_mv_field(n, dmv_x, dmv_y, false, pred_flag);
                self.mc_four_mv_luma(n, dir, false);
            }
            self.mc_four_mv_chroma(dir, &[false; 4]);
            coeffs = mode & 1 != 0;
        }
        let mut cbp = 0i32;
        if coeffs {
            cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
        }
        let quant = if cbp != 0 { self.macroblock_quant() } else { Vc1Quant { value: self.pq, explicit: false } };
        self.qscale[mbi] = quant.value as u8;
        self.decode_inter_residual(cbp, quant, false)
    }

    // ── Interlaced frame P ─────────────────────────────────────────────────

    fn set_field_mv(&mut self, on: bool) {
        for n in 0..4usize {
            let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            self.blk_field_mv[bxy] = u8::from(on);
        }
    }

    pub fn decode_p_mb_frame(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        self.clear_dc();
        let skipped = if self.raw_skip { self.bits.flag() } else { self.plane_skip[pi] != 0 };
        if skipped {
            self.mb_intra = false;
            self.mark_inter_blocks();
            self.mb_intra_bits[mbi] = 0;
            self.qscale[mbi] = 0;
            self.set_field_mv(false);
            self.field_tx[mbi] = 0;
            self.predict_mv_frame(0, 0, 0, 1, 0);
            self.mc_one_mv(0, false);
            let v0 = [self.cur_mv[0][0][0], self.cur_mv[0][0][1]];
            self.store_direct(v0, None, false, false);
            self.cbp_bits[mbi] = 0;
            self.tt_bits[mbi] = 0;
            return true;
        }
        let mode_vlc = match self.mb_mode_vlc { Some(v) => v, None => return false };
        let symbol = self.bits.vlc(mode_vlc);
        if symbol < 0 { return false; }
        let table = tables::FRAME_MB_MODES[usize::from(self.four_mv_switch)];
        if symbol as usize >= table.len() { return false; }
        let (mb_type, has_cbp, has_mv, is_field_tx) = table[symbol as usize];
        match mb_type {
            tables::FrameMbType::FourMvField | tables::FrameMbType::TwoMvField => self.set_field_mv(true),
            _ => self.set_field_mv(false),
        }
        if mb_type == tables::FrameMbType::Intra {
            return self.decode_interlaced_intra(None, true);
        }
        self.mb_intra = false;
        self.mark_inter_blocks();
        self.mb_intra_bits[mbi] = 0;
        self.overlap_mb[mbi] = 0;
        let mut cbp = 0i32;
        if has_cbp {
            cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
        }
        let mut two_mv_pattern = 0i32;
        let mut four_mv_pattern = 0i32;
        if mb_type == tables::FrameMbType::TwoMvField {
            let Some(vlc) = self.two_mv_vlc else { return false };
            two_mv_pattern = self.bits.vlc(vlc);
        } else if mb_type == tables::FrameMbType::FourMv || mb_type == tables::FrameMbType::FourMvField {
            let Some(vlc) = self.four_mv_vlc else { return false };
            four_mv_pattern = self.bits.vlc(vlc);
        }
        self.field_tx[mbi] = u8::from(is_field_tx);
        match mb_type {
            tables::FrameMbType::FourMv | tables::FrameMbType::FourMvField => {
                for n in 0..4usize {
                    let (mut dx, mut dy) = (0, 0);
                    if four_mv_pattern & (8 >> n) != 0 { (dx, dy, _) = self.read_mv_data_interlaced(); }
                    self.predict_mv_frame(n, dx, dy, 4, 0);
                    self.mc_four_mv_luma(n, 0, false);
                }
                self.mc_chroma_four(0, 0, false);
            }
            tables::FrameMbType::TwoMvField => {
                for half in 0..2usize {
                    let (mut dx, mut dy) = (0, 0);
                    if two_mv_pattern & (2 >> half) != 0 { (dx, dy, _) = self.read_mv_data_interlaced(); }
                    self.predict_mv_frame(half * 2, dx, dy, 2, 0);
                    self.mc_four_mv_luma(half * 2, 0, false);
                    self.mc_four_mv_luma(half * 2 + 1, 0, false);
                }
                self.mc_chroma_four(0, 0, false);
            }
            _ => {
                let (mut dx, mut dy) = (0, 0);
                if has_mv { (dx, dy, _) = self.read_mv_data_interlaced(); }
                self.predict_mv_frame(0, dx, dy, 1, 0);
                self.mc_one_mv(0, false);
            }
        }
        let v0 = [self.cur_mv[0][0][0], self.cur_mv[0][0][1]];
        let v2 = [self.cur_mv[0][2][0], self.cur_mv[0][2][1]];
        self.store_direct(v0, Some(v2), false, false);
        let quant = if cbp != 0 { self.macroblock_quant() } else { Vc1Quant { value: self.pq, explicit: false } };
        self.qscale[mbi] = quant.value as u8;
        self.decode_inter_residual(cbp, quant, is_field_tx)
    }

    fn predict_unused_direction(&mut self, dir: usize) {
        self.set_field_mv(true);
        let other = 1 - dir;
        self.predict_mv_frame(0, 0, 0, 2, other);
        for n in 0..2usize {
            let dst_b = self.block_index(self.mb_x as isize, self.mb_y as isize, n + 2);
            let src_b = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
            self.mv[other][dst_b] = self.mv[other][src_b];
            self.cur_mv[other][n + 2] = self.cur_mv[other][n];
        }
    }

    pub fn decode_b_mb_frame(&mut self) -> bool {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let pi = self.plane_index(self.mb_x, self.mb_y);
        self.clear_dc();
        let skipped = if self.raw_skip { self.bits.flag() } else { self.plane_skip[pi] != 0 };
        let mut two_mv = false;
        let mut symbol = 0usize;
        let table = tables::FRAME_MB_MODES[0];
        if !skipped {
            let mode_vlc = match self.mb_mode_vlc { Some(v) => v, None => return false };
            let sym = self.bits.vlc(mode_vlc);
            if sym < 0 || (sym as usize) >= table.len() { return false; }
            symbol = sym as usize;
            two_mv = table[symbol].0 == tables::FrameMbType::TwoMvField;
            self.set_field_mv(two_mv);
            if table[symbol].0 == tables::FrameMbType::Intra {
                return self.decode_interlaced_intra(None, true);
            }
        } else {
            self.set_field_mv(false);
        }
        self.mb_intra = false;
        self.mark_inter_blocks();
        self.mb_intra_bits[mbi] = 0;
        let direct = if self.raw_direct { self.bits.flag() } else { self.plane_direct[pi] != 0 };
        let mut btype = Vc1BType::Backward;
        let mut mv_switch = false;
        if direct {
            let b0 = self.colocated_mv(0, 0);
            let b2 = self.colocated_mv(if two_mv { 2 } else { 0 }, 0);
            for d in 0..2usize {
                for n in 0..4usize {
                    let src = if n < 2 || !two_mv { b0 } else { b2 };
                    let vx = super::prediction::vc1_scale_mv(src[0], self.bfraction, d == 1, self.quarter_sample);
                    let vy = super::prediction::vc1_scale_mv(src[1], self.bfraction, d == 1, self.quarter_sample);
                    self.cur_mv[d][n] = [vx, vy];
                    let bxy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                    self.mv[d][bxy] = [vx as i16, vy as i16];
                }
            }
        } else {
            match self.bits.decode012() {
                0 => btype = if self.bfraction >= 128 { Vc1BType::Backward } else { Vc1BType::Forward },
                1 => btype = if self.bfraction >= 128 { Vc1BType::Forward } else { Vc1BType::Backward },
                _ => btype = Vc1BType::Interpolated,
            }
            if two_mv && btype != Vc1BType::Interpolated { mv_switch = self.bits.flag(); }
        }
        if skipped {
            self.qscale[mbi] = 0;
            self.field_tx[mbi] = 0;
            let mut dir = 0;
            if !direct {
                if btype == Vc1BType::Interpolated {
                    self.predict_mv_frame(0, 0, 0, 1, 0);
                    self.predict_mv_frame(0, 0, 0, 1, 1);
                } else {
                    dir = if btype == Vc1BType::Backward { 1 } else { 0 };
                    self.predict_mv_frame(0, 0, 0, 1, dir);
                    self.predict_unused_direction(dir);
                }
            }
            self.mc_one_mv(dir, false);
            if direct || btype == Vc1BType::Interpolated { self.mc_one_mv(1, true); }
            self.cbp_bits[mbi] = 0;
            self.tt_bits[mbi] = 0;
            return true;
        }
        let (_, has_cbp, has_mv, is_field_tx) = table[symbol];
        let mut cbp = 0i32;
        if has_cbp {
            cbp = match self.read_interlaced_cbp() { Some(c) => c, None => return false };
        }
        let mut two_mv_pattern = 0i32;
        let mut four_mv_pattern = 0i32;
        if !direct {
            if btype == Vc1BType::Interpolated && two_mv {
                let Some(v) = self.four_mv_vlc else { return false };
                four_mv_pattern = self.bits.vlc(v);
            } else if btype == Vc1BType::Interpolated || two_mv {
                let Some(v) = self.two_mv_vlc else { return false };
                two_mv_pattern = self.bits.vlc(v);
            }
        }
        self.field_tx[mbi] = u8::from(is_field_tx);
        let read_mv = |ctx: &mut Vc1Context, present: bool| -> (i32, i32) {
            if !present { return (0, 0); }
            let (dx, dy, _) = ctx.read_mv_data_interlaced();
            (dx, dy)
        };
        if direct {
            if two_mv {
                for n in 0..4usize { self.mc_four_mv_luma(n, 0, false); self.mc_four_mv_luma(n, 1, true); }
                self.mc_chroma_four(0, 0, false);
                self.mc_chroma_four(1, 1, true);
            } else {
                self.mc_one_mv(0, false);
                self.mc_one_mv(1, true);
            }
        } else if two_mv && btype == Vc1BType::Interpolated {
            for i in 0..4usize {
                let dir = if i == 1 || i == 3 { 1 } else { 0 };
                let (dx, dy) = read_mv(self, (four_mv_pattern >> (3 - i as i32)) & 1 != 0);
                let j = if i > 1 { 2 } else { 0 };
                self.predict_mv_frame(j, dx, dy, 2, dir);
                self.mc_four_mv_luma(j, dir, dir == 1);
                self.mc_four_mv_luma(j + 1, dir, dir == 1);
            }
            self.mc_chroma_four(0, 0, false);
            self.mc_chroma_four(1, 1, true);
        } else if btype == Vc1BType::Interpolated {
            let (dx, dy) = read_mv(self, two_mv_pattern & 2 != 0);
            self.predict_mv_frame(0, dx, dy, 1, 0);
            self.mc_one_mv(0, false);
            let (dx, dy) = read_mv(self, two_mv_pattern & 1 != 0);
            self.predict_mv_frame(0, dx, dy, 1, 1);
            self.mc_one_mv(1, true);
        } else if two_mv {
            let dir = if btype == Vc1BType::Backward { 1 } else { 0 };
            let dir2 = if mv_switch { 1 - dir } else { dir };
            let (dx, dy) = read_mv(self, two_mv_pattern & 2 != 0);
            self.predict_mv_frame(0, dx, dy, 2, dir);
            let (dx, dy) = read_mv(self, two_mv_pattern & 1 != 0);
            self.predict_mv_frame(2, dx, dy, 2, dir2);
            if mv_switch {
                for n in 0..2usize {
                    let b_src = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
                    let b_dst = self.block_index(self.mb_x as isize, self.mb_y as isize, n + 2);
                    self.mv[dir][b_dst] = self.mv[dir][b_src];
                    self.cur_mv[dir][n + 2] = self.cur_mv[dir][n];
                    self.mv[dir2][b_src] = self.mv[dir2][b_dst];
                    self.cur_mv[dir2][n] = self.cur_mv[dir2][n + 2];
                }
            } else {
                self.predict_mv_frame(0, 0, 0, 2, 1 - dir);
                self.predict_mv_frame(2, 0, 0, 2, 1 - dir);
            }
            self.mc_four_mv_luma(0, dir, false); self.mc_four_mv_luma(1, dir, false);
            self.mc_four_mv_luma(2, dir2, false); self.mc_four_mv_luma(3, dir2, false);
            self.mc_chroma_four(dir, dir2, false);
        } else {
            let dir = if btype == Vc1BType::Backward { 1 } else { 0 };
            let (dx, dy) = read_mv(self, has_mv);
            self.predict_mv_frame(0, dx, dy, 1, dir);
            self.predict_unused_direction(dir);
            self.mc_one_mv(dir, false);
        }
        let quant = if cbp != 0 { self.macroblock_quant() } else { Vc1Quant { value: self.pq, explicit: false } };
        self.qscale[mbi] = quant.value as u8;
        self.decode_inter_residual(cbp, quant, is_field_tx)
    }
}
