#![allow(dead_code)]

//! VC-1 motion compensation: reference-picture selection, chroma derivation, FASTUVMC rounding,
//! reference-area clipping, 1MV / 4MV luma, chroma, interlaced-frame chroma, and direct-mode
//! anchor data (SMPTE 421M §8.3.6, §9.1.4, §10.3.6).

use super::context::{Vc1Context, Vc1FrameCoding, Vc1IntensityTarget};
use super::interpolation::{Vc1Interpolation, Vc1RefView};

/// Per-block chroma rounding table for interlaced-frame field-MV macroblocks.
const FIELD_CHROMA_ROUND: [i32; 16] = [0, 0, 1, 2, 4, 4, 5, 6, 2, 2, 3, 8, 6, 6, 7, 12];

impl Vc1Context {
    // ── Reference-sample maps ──────────────────────────────────────────────

    /// Applies any pending intensity-compensation operations (signalled in the picture header)
    /// to the forward reference or to the current frame's first field.
    pub fn apply_pending_intensity(&mut self) {
        let ops: Vec<_> = std::mem::take(&mut self.pending_intensity);
        for op in ops {
            let pic = if op.target == Vc1IntensityTarget::Forward {
                self.fwd.as_mut()
            } else {
                Some(&mut self.cur)
            };
            if let Some(p) = pic {
                p.apply_intensity(op.scale, op.shift, op.parity);
            }
        }
    }

    /// Builds the per-reference sample remapping tables (intensity compensation + range
    /// conversion) for directions 0 (fwd), 1 (bwd) and 2 (cur).
    pub fn prepare_reference_maps(&mut self) {
        let down: [u8; 256] = {
            let mut t = [0u8; 256];
            for (i, slot) in t.iter_mut().enumerate() {
                let v = ((i as i32 - 128) >> 1) + 128;
                *slot = v.clamp(0, 255) as u8;
            }
            t
        };
        let up: [u8; 256] = {
            let mut t = [0u8; 256];
            for (i, slot) in t.iter_mut().enumerate() {
                let v = ((i as i32 - 128) << 1) + 128;
                *slot = v.clamp(0, 255) as u8;
            }
            t
        };
        // Build maps for each (source, parity, plane) triple.
        // source 0 = fwd, 1 = bwd, 2 = cur.
        for source in 0..3usize {
            let range_map: Option<[u8; 256]> = if !self.seq.is_advanced() && source != 2 {
                let pic_range_reduced = match source {
                    0 => self.fwd.as_ref().map(|p| p.range_reduced).unwrap_or(false),
                    1 => self.bwd.as_ref().map(|p| p.range_reduced).unwrap_or(false),
                    _ => false,
                };
                if self.rangeredfrm && !pic_range_reduced {
                    Some(down)
                } else if !self.rangeredfrm && pic_range_reduced {
                    Some(up)
                } else {
                    None
                }
            } else {
                None
            };

            for parity in 0..2usize {
                for plane in 0..2usize {
                    let slot = (source * 2 + parity) * 2 + plane;
                    let ic = match source {
                        0 => self.fwd.as_ref().and_then(|p| p.intensity_map(parity, plane)),
                        1 => self.bwd.as_ref().and_then(|p| p.intensity_map(parity, plane)),
                        _ => self.cur.intensity_map(parity, plane),
                    };
                    if let Some(ic) = ic {
                        // Range conversion first (8.3.4.11, 8.3.8), then IC remap.
                        for i in 0..256usize {
                            let ri = if let Some(ref r) = range_map { r[i] as usize } else { i };
                            self.ref_maps[slot][i] = ic[ri];
                        }
                        self.ref_map_in_use[slot] = true;
                    } else if let Some(ref r) = range_map {
                        self.ref_maps[slot] = *r;
                        self.ref_map_in_use[slot] = true;
                    } else {
                        self.ref_map_in_use[slot] = false;
                    }
                }
            }
        }
    }

    /// Returns a `Vc1RefView` for direction `dir`, component plane `p`, field parity `parity`.
    /// `frame_field` = true when pulling a field from an interlaced-frame reference.
    pub fn reference_view(
        &self,
        dir: usize,
        p: usize,
        parity: usize,
        frame_field: bool,
    ) -> Option<Vc1RefView> {
        let mut source = dir;
        if dir == 0 && self.field_mode() && self.second_field && parity != self.cur_field_type {
            source = 2;
        }
        let pic = match source {
            0 => self.fwd.as_ref()?,
            1 => self.bwd.as_ref()?,
            _ => &self.cur,
        };
        let plane = pic.frame.plane(p);
        let edge_w = if self.seq.is_advanced() {
            self.width
        } else {
            self.mb_width << 4
        };
        let edge_h = if self.seq.is_advanced() {
            self.height
        } else {
            ((self.height + 15) >> 4) << 4
        };
        let w = if p == 0 { edge_w } else { (edge_w + 1) >> 1 } as isize;
        let h = if p == 0 { edge_h } else { (edge_h + 1) >> 1 } as isize;
        let slot = (source * 2 + parity) * 2 + usize::from(p != 0);
        let map: Option<*const u8> = if self.ref_map_in_use[slot] {
            Some(self.ref_maps[slot].as_ptr())
        } else {
            None
        };
        if self.field_mode() || frame_field {
            let field_h = (h + 1 - parity as isize) >> 1;
            let base = plane.ptr(0, parity as isize);
            let stride = plane.stride as isize * 2;
            let mut view = Vc1RefView::new(base, stride, w, field_h, false, map);
            if !pic.interlaced() {
                view.progressive_field_parity = parity as isize;
                view.frame_height = h;
            }
            return Some(view);
        }
        let base = plane.ptr(0, 0);
        let stride = plane.stride as isize;
        let interlaced = pic.interlaced();
        let mut view = Vc1RefView::new(base, stride, w, h, interlaced, map);
        let odd_slot = slot + 2;
        view.map_odd = if self.ref_map_in_use[odd_slot] {
            Some(self.ref_maps[odd_slot].as_ptr())
        } else {
            None
        };
        Some(view)
    }

    // ── Block predictors ───────────────────────────────────────────────────

    /// Predicts a luma block from `ref_view` at integer sample position `(x,y)` with quarter-pel
    /// fractions `(fx,fy)`.  When `mspel` is set uses bicubic; otherwise halfpel.
    ///
    /// # Safety
    /// Caller must ensure `dst` is valid for `size × size` bytes at `dst_stride`.
    #[allow(clippy::too_many_arguments)]
    pub unsafe fn predict_luma(
        &mut self,
        ref_view: Vc1RefView,
        x: isize,
        y: isize,
        fx: i32,
        fy: i32,
        size: i32,
        dst: *mut u8,
        dst_stride: isize,
        avg: bool,
    ) {
        if self.mspel {
            let (src, s) = unsafe {
                Vc1Interpolation::window(&ref_view, x - 1, y - 1, size as usize + 3, size as usize + 3, &mut self.scratch)
            };
            unsafe {
                Vc1Interpolation::bicubic(
                    dst,
                    dst_stride,
                    src.offset(s + 1),
                    s,
                    size,
                    fx,
                    fy,
                    self.rnd,
                    avg,
                );
            }
        } else {
            let (src, s) = unsafe {
                Vc1Interpolation::window(&ref_view, x, y, size as usize + 1, size as usize + 1, &mut self.scratch)
            };
            unsafe {
                Vc1Interpolation::half_pel(
                    dst,
                    dst_stride,
                    src,
                    s,
                    size,
                    (fx & 2) != 0,
                    (fy & 2) != 0,
                    self.rnd,
                    avg,
                );
            }
        }
    }

    /// Predicts a `w × h` chroma block.
    ///
    /// # Safety
    /// Caller must ensure `dst` is valid for `w × h` bytes at `dst_stride`.
    #[allow(clippy::too_many_arguments)]
    pub unsafe fn predict_chroma(
        &mut self,
        ref_view: Vc1RefView,
        x: isize,
        y: isize,
        fx: i32,
        fy: i32,
        w: i32,
        h: i32,
        dst: *mut u8,
        dst_stride: isize,
        avg: bool,
    ) {
        let (src, s) = unsafe {
            Vc1Interpolation::window(
                &ref_view,
                x,
                y,
                w as usize + 1,
                h as usize + 1,
                &mut self.scratch,
            )
        };
        unsafe {
            Vc1Interpolation::chroma(
                dst,
                dst_stride,
                src,
                s,
                w,
                h,
                (fx & 3) << 1,
                (fy & 3) << 1,
                self.rnd,
                avg,
            );
        }
    }

    /// Derives a chroma vector component from a luma one.
    #[inline]
    pub fn chroma_component(&self, v: i32) -> i32 {
        (v + i32::from((v & 3) == 3)) >> 1
    }

    #[inline]
    fn fast_uv(&self, v: i32, reversed: bool) -> i32 {
        if v & 1 == 0 {
            return v;
        }
        if reversed {
            if v < 0 { v - 1 } else { v + 1 }
        } else {
            if v < 0 { v + 1 } else { v - 1 }
        }
    }

    fn clip_luma(&self, x: &mut isize, y: &mut isize) {
        if !self.seq.is_advanced() {
            *x = (*x).clamp(-16, (self.mb_width * 16) as isize);
            *y = (*y).clamp(-16, (self.mb_height * 16) as isize);
        } else {
            *x = (*x).clamp(-17, self.width as isize);
            let h = if self.field_mode() {
                ((self.height as isize) + 1) >> 1
            } else {
                self.height as isize
            };
            if self.fcm == Vc1FrameCoding::Frame {
                *y = (*y).clamp(-18 + (*y & 1), h + (*y & 1));
            } else {
                *y = (*y).clamp(-18, h + 1);
            }
        }
    }

    fn clip_chroma(&self, x: &mut isize, y: &mut isize) {
        if !self.seq.is_advanced() {
            *x = (*x).clamp(-8, (self.mb_width * 8) as isize);
            *y = (*y).clamp(-8, (self.mb_height * 8) as isize);
        } else {
            *x = (*x).clamp(-8, (self.width >> 1) as isize);
            let h = if self.field_mode() {
                ((self.height as isize) + 1) >> 1
            } else {
                self.height as isize
            } >> 1;
            if self.fcm == Vc1FrameCoding::Frame {
                *y = (*y).clamp(-8 + (*y & 1), h + (*y & 1));
            } else {
                *y = (*y).clamp(-8, h);
            }
        }
    }

    // ── Macroblock motion compensation ─────────────────────────────────────

    /// 1MV: applies the single motion vector of direction `dir` to the whole 16×16 macroblock.
    pub fn mc_one_mv(&mut self, dir: usize, avg: bool) {
        let mx = self.cur_mv[dir][0][0];
        let my_raw = self.cur_mv[dir][0][1];
        let mut my = my_raw;
        let mut uvmx = self.chroma_component(mx);
        let mut uvmy = self.chroma_component(my);
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        if !avg {
            self.chroma_mv[mbi] = [uvmx as i16, uvmy as i16];
        }
        let parity = if self.field_mode() { self.ref_field_type[dir] } else { 0 };
        if self.field_mode() && self.cur_field_type != parity {
            my += 4 * self.cur_field_type as i32 - 2;
            uvmy += 4 * self.cur_field_type as i32 - 2;
        }
        if self.seq.fast_uv_mc && self.fcm != Vc1FrameCoding::Frame {
            let reversed = avg && dir == 1;
            uvmx = self.fast_uv(uvmx, reversed);
            uvmy = self.fast_uv(uvmy, reversed);
        }
        let mut sx: isize = (self.mb_x * 16) as isize + (mx >> 2) as isize;
        let mut sy: isize = (self.mb_y * 16) as isize + (my >> 2) as isize;
        let mut cx: isize = (self.mb_x * 8) as isize + (uvmx >> 2) as isize;
        let mut cy: isize = (self.mb_y * 8) as isize + (uvmy >> 2) as isize;
        self.clip_luma(&mut sx, &mut sy);
        self.clip_chroma(&mut cx, &mut cy);
        // Luma
        if let Some(ref_view) = self.reference_view(dir, 0, parity, false) {
            let dy_view = self.destination(0);
            let dst = unsafe {
                dy_view
                    .base
                    .offset((self.mb_y * 16) as isize * dy_view.stride as isize + (self.mb_x * 16) as isize)
            };
            let stride = dy_view.stride as isize;
            unsafe { self.predict_luma(ref_view, sx, sy, mx & 3, my & 3, 16, dst, stride, avg) };
        }
        // Chroma
        for p in 1..=2usize {
            if let Some(ref_view) = self.reference_view(dir, p, parity, false) {
                let dv = self.destination(p);
                let dst = unsafe {
                    dv.base.offset((self.mb_y * 8) as isize * dv.stride as isize + (self.mb_x * 8) as isize)
                };
                let stride = dv.stride as isize;
                unsafe { self.predict_chroma(ref_view, cx, cy, uvmx, uvmy, 8, 8, dst, stride, avg) };
            }
        }
        if self.field_mode() && !avg {
            let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
            self.chroma_mv_field[mbi] = if self.cur_field_type != parity { 1 } else { 0 };
        }
    }

    /// 4MV: luma only — block `n` with its own vector.
    pub fn mc_four_mv_luma(&mut self, n: usize, dir: usize, avg: bool) {
        let field_mv = self.fcm == Vc1FrameCoding::Frame
            && self.blk_field_mv[self.block_index(self.mb_x as isize, self.mb_y as isize, n)] != 0;
        let mx = self.cur_mv[dir][n][0];
        let mut my = self.cur_mv[dir][n][1];
        let parity = if self.field_mode() { self.ref_field_type[dir] } else { 0 };
        if self.field_mode() && self.cur_field_type != parity {
            my += 4 * self.cur_field_type as i32 - 2;
        }
        // Interlaced frame pull-back (block may reach at most one block past picture).
        if self.fcm == Vc1FrameCoding::Frame {
            let qx = (self.mb_x * 16) as i32 + (mx >> 2);
            let qy = (self.mb_y * 8) as i32 + (my >> 3);
            let field_height = (self.height >> 1) as i32;
            let mx_ref = &mut self.cur_mv[dir][n][0];
            if qx < -17 {
                *mx_ref -= 4 * (qx + 17);
            } else if qx > self.width as i32 {
                *mx_ref -= 4 * (qx - self.width as i32);
            }
            let my_ref = &mut self.cur_mv[dir][n][1];
            if qy < -18 {
                *my_ref -= 8 * (qy + 18);
            } else if qy > field_height + 1 {
                *my_ref -= 8 * (qy - field_height - 1);
            }
        }
        let mx = self.cur_mv[dir][n][0];
        let my = self.cur_mv[dir][n][1];
        let d = self.destination(0);
        let mut sx: isize = (self.mb_x * 16 + (n & 1) * 8) as isize + (mx >> 2) as isize;
        let sy_base: isize = if field_mv {
            (self.mb_y * 16 + if n > 1 { 1 } else { 0 }) as isize + (my >> 2) as isize
        } else {
            (self.mb_y * 16 + (n & 2) * 4) as isize + (my >> 2) as isize
        };
        let mut sy = sy_base;
        self.clip_luma(&mut sx, &mut sy);
        if field_mv {
            let off = if n > 1 { d.stride as isize } else { 0 } + (n & 1) as isize * 8;
            let field_parity = (sy & 1) as usize;
            if let Some(ref_view) = self.reference_view(dir, 0, field_parity, true) {
                let dst = unsafe {
                    d.base.offset((self.mb_y * 16) as isize * d.stride as isize + (self.mb_x * 16) as isize + off)
                };
                unsafe { self.predict_luma(ref_view, sx, sy >> 1, mx & 3, my & 3, 8, dst, d.stride as isize * 2, avg) };
            }
        } else {
            let off = ((n & 2) * 4) as isize * d.stride as isize + (n & 1) as isize * 8;
            if let Some(ref_view) = self.reference_view(dir, 0, parity, false) {
                let dst = unsafe {
                    d.base.offset((self.mb_y * 16) as isize * d.stride as isize + (self.mb_x * 16) as isize + off)
                };
                unsafe { self.predict_luma(ref_view, sx, sy, mx & 3, my & 3, 8, dst, d.stride as isize, avg) };
            }
        }
    }

    /// 4MV chroma: derive from four luma vectors (progressive and field pictures).
    /// Returns the unhalved vector, or `None` when chroma is intra.
    pub fn mc_four_mv_chroma(&mut self, dir: usize, intra: &[bool; 4]) -> Option<[i32; 2]> {
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        let (tx, ty, mut parity);
        parity = if self.field_mode() { self.ref_field_type[dir] } else { 0 };
        if !self.field_mode() || self.numref == 0 {
            let lx: [i32; 4] = [
                self.cur_mv[dir][0][0],
                self.cur_mv[dir][1][0],
                self.cur_mv[dir][2][0],
                self.cur_mv[dir][3][0],
            ];
            let ly: [i32; 4] = [
                self.cur_mv[dir][0][1],
                self.cur_mv[dir][1][1],
                self.cur_mv[dir][2][1],
                self.cur_mv[dir][3][1],
            ];
            let (tx2, ty2, weight) = self.chroma_from_four(&lx, &ly, intra);
            if weight == 0 {
                self.chroma_mv[mbi] = [0, 0];
                return None;
            }
            tx = tx2;
            ty = ty2;
        } else {
            let (tx2, ty2, dom) = self.dominant_luma_mv(dir);
            tx = tx2;
            ty = ty2;
            parity = self.cur_field_type ^ usize::from(dom > 2);
        }
        let mut uvmx = self.chroma_component(tx);
        let mut uvmy = self.chroma_component(ty);
        self.chroma_mv[mbi] = [uvmx as i16, uvmy as i16];
        if self.seq.fast_uv_mc {
            uvmx = self.fast_uv(uvmx, false);
            uvmy = self.fast_uv(uvmy, false);
        }
        if self.field_mode() && self.cur_field_type != parity {
            uvmy += 2 - 4 * parity as i32;
        }
        let mut cx: isize = (self.mb_x * 8) as isize + (uvmx >> 2) as isize;
        let mut cy: isize = (self.mb_y * 8) as isize + (uvmy >> 2) as isize;
        self.clip_chroma(&mut cx, &mut cy);
        for p in 1..=2usize {
            if let Some(ref_view) = self.reference_view(dir, p, parity, false) {
                let dv = self.destination(p);
                let dst = unsafe {
                    dv.base.offset((self.mb_y * 8) as isize * dv.stride as isize + (self.mb_x * 8) as isize)
                };
                unsafe { self.predict_chroma(ref_view, cx, cy, uvmx, uvmy, 8, 8, dst, dv.stride as isize, false) };
            }
        }
        if self.field_mode() {
            let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
            self.chroma_mv_field[mbi] = if self.cur_field_type != parity { 1 } else { 0 };
        }
        Some([tx, ty])
    }

    /// Interlaced-frame chroma for 2MV-field and 4MV macroblocks (§10.3.6.2):
    /// four 4×4 blocks, the top two from direction `dir`, the bottom two from `dir2`.
    pub fn mc_chroma_four(&mut self, dir: usize, dir2: usize, avg: bool) {
        let field_mv =
            self.blk_field_mv[self.block_index(self.mb_x as isize, self.mb_y as isize, 0)] != 0;
        let v_dist: isize = if field_mv { 1 } else { 4 };
        for i in 0..4usize {
            let d = if i < 2 { dir } else { dir2 };
            let tx = self.cur_mv[d][i][0];
            let ty = self.cur_mv[d][i][1];
            let uvmx = self.chroma_component(tx);
            let uvmy = if field_mv {
                (ty >> 4) * 8 + FIELD_CHROMA_ROUND[(ty & 15) as usize]
            } else {
                self.chroma_component(ty)
            };
            let mut cx: isize = (self.mb_x * 8 + (i & 1) * 4) as isize + (uvmx >> 2) as isize;
            let mut cy: isize = (self.mb_y * 8) as isize
                + if (i & 2) != 0 { v_dist } else { 0 }
                + (uvmy >> 2) as isize;
            self.clip_chroma(&mut cx, &mut cy);
            for p in 1..=2usize {
                let dv = self.destination(p);
                let off = (i & 1) as isize * 4
                    + if (i & 2) != 0 { v_dist * dv.stride as isize } else { 0 };
                let dst = unsafe {
                    dv.base.offset(
                        (self.mb_y * 8) as isize * dv.stride as isize
                            + (self.mb_x * 8) as isize
                            + off,
                    )
                };
                if field_mv {
                    if let Some(ref_view) = self.reference_view(d, p, (cy & 1) as usize, true) {
                        unsafe {
                            self.predict_chroma(
                                ref_view,
                                cx,
                                cy >> 1,
                                uvmx,
                                uvmy,
                                4,
                                4,
                                dst,
                                dv.stride as isize * 2,
                                avg,
                            );
                        }
                    }
                } else if let Some(ref_view) = self.reference_view(d, p, 0, false) {
                    unsafe {
                        self.predict_chroma(ref_view, cx, cy, uvmx, uvmy, 4, 4, dst, dv.stride as isize, avg);
                    }
                }
            }
        }
        if !avg {
            let t = self.cur_mv[dir][0];
            let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
            self.chroma_mv[mbi] = [
                self.chroma_component(t[0]) as i16,
                self.chroma_component(t[1]) as i16,
            ];
        }
    }

    // ── Direct-mode data ───────────────────────────────────────────────────

    /// Writes what B pictures need from the current anchor macroblock into `cur.direct_mv/flags`.
    pub fn store_direct(&mut self, v0: [i32; 2], v2: Option<[i32; 2]>, intra: bool, opposite: bool) {
        let mb_height = self.cur.mb_height;
        if self.mb_y >= mb_height {
            return;
        }
        let field = if self.second_field { 1 } else { 0 };
        let mb = self.mb_y * self.mb_width + self.mb_x;
        let i = self.cur.direct_index(field, mb);
        self.cur.direct_mv[2 * i] = [v0[0] as i16, v0[1] as i16];
        let w = v2.unwrap_or(v0);
        self.cur.direct_mv[2 * i + 1] = [w[0] as i16, w[1] as i16];
        self.cur.direct_flags[i] = u8::from(intra) | (u8::from(opposite) << 1);
    }
}
