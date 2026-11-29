#![allow(dead_code)]

//! Post-macroblock passes for a decoded VC-1 picture or field (§8.5, §8.6, §9, §10.9, §10.10):
//! overlap smoothing, intra-plane-to-sample copy, and in-loop deblocking.

use super::context::{tt, Vc1Context, Vc1FrameCoding, Vc1PictureType};
use super::filters::Vc1Filters;
use super::transform::Vc1Transform;

struct BlockInfo {
    intra: bool,
    cbp: i32,
    tt: i32,
    mv: [i16; 2],
    field: u8,
}

impl Vc1Context {
    /// Runs the full post-macroblock pipeline for the picture (or field) just decoded.
    pub fn finish_picture(&mut self) {
        // X8 pictures reconstruct and deblock inline.
        if self.x8_picture { return; }
        let intra_picture = self.pict_type == Vc1PictureType::I || self.is_bi;
        if self.pict_type != Vc1PictureType::B || self.is_bi {
            if self.seq.overlap { self.overlap_pass(); }
            let bias = if !self.seq.is_advanced() && intra_picture && !(self.seq.overlap && self.pq >= 9) { 0 } else { 128 };
            self.put_intra_blocks(bias);
        }
        if !self.seq.loop_filter { return; }
        if intra_picture || (self.pict_type == Vc1PictureType::B && self.fcm == Vc1FrameCoding::Progressive) {
            self.loop_filter_all_edges();
        } else if self.fcm == Vc1FrameCoding::Frame {
            self.loop_filter_interlaced_frame();
        } else if self.pict_type == Vc1PictureType::B {
            self.loop_filter_b_field();
        } else {
            self.loop_filter_p();
        }
    }

    // ── Overlap smoothing (§8.5, §10.9) ───────────────────────────────────

    fn luma_intra(&self, bx: usize, by: usize) -> bool {
        let idx = (by + 1) * self.b8_stride + bx + 1;
        self.blk_intra.get(idx).copied().unwrap_or(0) != 0
    }

    fn overlap_on(&self, mx: isize, my: isize) -> bool {
        if mx < 0 || my < 0 { return false; }
        let mbi = self.mb_index(mx, my);
        self.overlap_mb.get(mbi).copied().unwrap_or(0) != 0
    }

    fn overlap_pass(&mut self) {
        let rows = self.mb_height;
        let cols = self.mb_width;
        let start_odd = self.field_mode() && self.cur_field_type == 1;
        // Vertical edges (by macroblock rows, then columns within each row).
        for my in 0..rows {
            for mx in 0..cols {
                if !self.overlap_on(mx as isize, my as isize) { continue; }
                for n in 0..4usize {
                    let bx = 2 * mx + (n & 1);
                    let by = 2 * my + (n >> 1);
                    if bx == 0 { continue; }
                    if !self.luma_intra(bx, by) || !self.luma_intra(bx - 1, by) { continue; }
                    if n & 1 == 0 && !self.overlap_on(mx as isize - 1, my as isize) { continue; }
                    let v = self.intra_destination(0);
                    let ptr = unsafe { v.base.add(by * 8 * v.stride + bx * 8) };
                    unsafe { Vc1Filters::overlap_vertical_edge(ptr, v.stride, 8, start_odd) };
                }
                if mx > 0 && self.overlap_on(mx as isize - 1, my as isize) {
                    let mbi = self.mb_index(mx as isize, my as isize);
                    for p in 1..=2usize {
                        let bit = 1u8 << (p + 3);
                        if self.mb_intra_bits.get(mbi).copied().unwrap_or(0) & bit == 0 { continue; }
                        if self.mb_intra_bits.get(mbi.wrapping_sub(1)).copied().unwrap_or(0) & bit == 0 { continue; }
                        let v = self.intra_destination(p);
                        let ptr = unsafe { v.base.add(my * 8 * v.stride + mx * 8) };
                        unsafe { Vc1Filters::overlap_vertical_edge(ptr, v.stride, 8, start_odd) };
                    }
                }
            }
        }
        if self.fcm == Vc1FrameCoding::Frame { return; }
        // Horizontal edges (by macroblock columns).
        for mx in 0..cols {
            for my in 0..rows {
                if !self.overlap_on(mx as isize, my as isize) { continue; }
                let top_open = !self.is_slice_top(my) && self.overlap_on(mx as isize, my as isize - 1);
                for n in 0..4usize {
                    let bx = 2 * mx + (n & 1);
                    let by = 2 * my + (n >> 1);
                    if n < 2 && !top_open { continue; }
                    if by == 0 { continue; }
                    if !self.luma_intra(bx, by) || !self.luma_intra(bx, by - 1) { continue; }
                    let v = self.intra_destination(0);
                    let ptr = unsafe { v.base.add(by * 8 * v.stride + bx * 8) };
                    unsafe { Vc1Filters::overlap_horizontal_edge(ptr, v.stride, 8) };
                }
                if !top_open { continue; }
                let mbi = self.mb_index(mx as isize, my as isize);
                for p in 1..=2usize {
                    let bit = 1u8 << (p + 3);
                    if self.mb_intra_bits.get(mbi).copied().unwrap_or(0) & bit == 0 { continue; }
                    if self.mb_intra_bits.get(mbi.wrapping_sub(self.mb_stride)).copied().unwrap_or(0) & bit == 0 { continue; }
                    let v = self.intra_destination(p);
                    let ptr = unsafe { v.base.add(my * 8 * v.stride + mx * 8) };
                    unsafe { Vc1Filters::overlap_horizontal_edge(ptr, v.stride, 8) };
                }
            }
        }
    }

    fn put_intra_blocks(&mut self, bias: i32) {
        for my in 0..self.mb_height {
            for mx in 0..self.mb_width {
                let mbi = self.mb_index(mx as isize, my as isize);
                let bits_mb = self.mb_intra_bits.get(mbi).copied().unwrap_or(0);
                if bits_mb == 0 { continue; }
                for n in 0..6usize {
                    if bits_mb & (1u8 << n) == 0 { continue; }
                    let p = if n < 4 { 0 } else { n - 3 };
                    let size = if p == 0 { 16 } else { 8 };
                    let x = mx * size + if p == 0 { (n & 1) * 8 } else { 0 };
                    let y = my * size + if p == 0 { (n >> 1) * 8 } else { 0 };
                    let iv = self.intra_destination(p);
                    let dv = self.destination(p);
                    let src = unsafe { iv.base.add(y * iv.stride + x) as *const i16 };
                    let dst = unsafe { dv.base.offset(y as isize * dv.stride as isize + x as isize) };
                    unsafe { Vc1Transform::put(src, iv.stride, dst, dv.stride, bias) };
                }
            }
        }
    }

    // ── Loop filter ────────────────────────────────────────────────────────

    #[inline]
    unsafe fn filter_field_edge(
        p: *mut u8,
        stride: isize,
        horizontal: bool,
        length: usize,
        pq: i32,
    ) {
        for f in 0..2 {
            let fp = unsafe { p.offset(f * stride) };
            if horizontal {
                unsafe { Vc1Filters::filter_edge(fp, 1, 2 * stride, length, pq) };
            } else {
                unsafe { Vc1Filters::filter_edge(fp, 2 * stride, 1, length, pq) };
            }
        }
    }

    fn loop_filter_all_edges(&mut self) {
        let q = self.pq;
        let interlaced_frame = self.fcm == Vc1FrameCoding::Frame;
        let rows = self.mb_height;
        let cols = self.mb_width;
        for p in 0..3usize {
            let d = self.destination(p);
            let size = if p == 0 { 16usize } else { 8usize };
            // Horizontal edges.
            for mx in 0..cols {
                for my in 0..rows {
                    let top = unsafe { d.base.offset(my as isize * size as isize * d.stride as isize + mx as isize * size as isize) };
                    let top_open = !self.is_slice_top(my);
                    if interlaced_frame {
                        if top_open {
                            unsafe { Self::filter_field_edge(top, d.stride as isize, true, size, q) };
                        }
                        if p == 0 && self.field_tx.get(self.mb_index(mx as isize, my as isize)).copied().unwrap_or(0) == 0 {
                            unsafe { Self::filter_field_edge(top.offset(8 * d.stride as isize), d.stride as isize, true, 16, q) };
                        }
                    } else {
                        if top_open {
                            unsafe { Vc1Filters::filter_edge(top, 1, d.stride as isize, size, q) };
                        }
                        if p == 0 {
                            unsafe { Vc1Filters::filter_edge(top.offset(8 * d.stride as isize), 1, d.stride as isize, 16, q) };
                        }
                    }
                }
            }
            // Vertical edges.
            for my in 0..rows {
                for mx in 0..cols {
                    let left = unsafe { d.base.offset(my as isize * size as isize * d.stride as isize + mx as isize * size as isize) };
                    if interlaced_frame {
                        let lines = size >> 1;
                        if mx > 0 { unsafe { Self::filter_field_edge(left, d.stride as isize, false, lines, q) }; }
                        if p == 0 { unsafe { Self::filter_field_edge(left.offset(8), d.stride as isize, false, lines, q) }; }
                    } else {
                        if mx > 0 { unsafe { Vc1Filters::filter_edge(left, d.stride as isize, 1, size, q) }; }
                        if p == 0 { unsafe { Vc1Filters::filter_edge(left.offset(8), d.stride as isize, 1, 16, q) }; }
                    }
                }
            }
        }
    }

    fn loop_filter_interlaced_frame(&mut self) {
        let q = self.pq;
        let rows = self.mb_height;
        let cols = self.mb_width;
        let tt_bits = self.tt_bits.clone();
        let field_tx = self.field_tx.clone();
        let d0 = self.destination(0);
        let d1 = self.destination(1);
        let d2 = self.destination(2);
        let ys = d0.stride as isize;
        // Horizontal edges.
        for mx in 0..cols {
            for my in 0..rows {
                let mbi = self.mb_index(mx as isize, my as isize);
                let first = self.is_slice_top(my);
                let last = self.is_slice_bottom(my);
                let mb = unsafe { d0.base.offset(my as isize * 16 * ys + mx as isize * 16) };
                let ftx = field_tx.get(mbi).copied().unwrap_or(0);
                let tt_mb = tt_bits.get(mbi).copied().unwrap_or(0);
                if ftx == 0 {
                    for n in 0..4usize {
                        let blk = unsafe { mb.offset((n & 1) as isize * 8 + (n >> 1) as isize * 8 * ys) };
                        let upper = n < 2;
                        let tt_n = ((tt_mb >> (4 * n)) & 0xF) as i32;
                        let splits_rows = tt_n == tt::T8X4 || tt_n == tt::T4X4;
                        if (if upper { !first } else { !last }) && splits_rows {
                            unsafe { Self::filter_field_edge(blk.offset(4 * ys), ys, true, 8, q) };
                        }
                        if upper || !last {
                            unsafe { Self::filter_field_edge(blk.offset(8 * ys), ys, true, 8, q) };
                        }
                    }
                } else {
                    for n in 0..4usize {
                        let line = unsafe { mb.offset((n & 1) as isize * 8 + (n >> 1) as isize * ys) };
                        let tt_n = ((tt_mb >> (4 * n)) & 0xF) as i32;
                        let splits_rows = tt_n == tt::T8X4 || tt_n == tt::T4X4;
                        if splits_rows {
                            unsafe { Vc1Filters::filter_edge(line.offset(8 * ys), 1, 2 * ys, 8, q) };
                        }
                        if !last {
                            unsafe { Vc1Filters::filter_edge(line.offset(16 * ys), 1, 2 * ys, 8, q) };
                        }
                    }
                }
                for (ci, dc) in [&d1, &d2].iter().enumerate() {
                    let blk = unsafe { dc.base.offset(my as isize * 8 * dc.stride as isize + mx as isize * 8) };
                    let n_blk = 4 + ci;
                    let tt_n = ((tt_mb >> (4 * n_blk)) & 0xF) as i32;
                    let splits_rows = tt_n == tt::T8X4 || tt_n == tt::T4X4;
                    if !first && !last && splits_rows {
                        unsafe { Self::filter_field_edge(blk.offset(4 * dc.stride as isize), dc.stride as isize, true, 8, q) };
                    }
                    if !last {
                        unsafe { Self::filter_field_edge(blk.offset(8 * dc.stride as isize), dc.stride as isize, true, 8, q) };
                    }
                }
            }
        }
        // Vertical edges.
        let d0 = self.destination(0);
        let d1 = self.destination(1);
        let d2 = self.destination(2);
        for my in 0..rows {
            for mx in 0..cols {
                let mbi = self.mb_index(mx as isize, my as isize);
                let last_col = mx == cols - 1;
                let mb = unsafe { d0.base.offset(my as isize * 16 * d0.stride as isize + mx as isize * 16) };
                let ftx = field_tx.get(mbi).copied().unwrap_or(0);
                let tt_mb = tt_bits.get(mbi).copied().unwrap_or(0);
                if ftx == 0 {
                    for n in 0..4usize {
                        let blk = unsafe { mb.offset((n & 1) as isize * 8 + (n >> 1) as isize * 8 * ys) };
                        let tt_n = ((tt_mb >> (4 * n)) & 0xF) as i32;
                        let splits_cols = tt_n == tt::T4X8 || tt_n == tt::T4X4;
                        if splits_cols { unsafe { Self::filter_field_edge(blk.offset(4), ys, false, 4, q) }; }
                        if n & 1 == 0 || !last_col { unsafe { Self::filter_field_edge(blk.offset(8), ys, false, 4, q) }; }
                    }
                } else {
                    for n in 0..4usize {
                        let line = unsafe { mb.offset((n & 1) as isize * 8 + (n >> 1) as isize * ys) };
                        let tt_n = ((tt_mb >> (4 * n)) & 0xF) as i32;
                        let splits_cols = tt_n == tt::T4X8 || tt_n == tt::T4X4;
                        if splits_cols { unsafe { Vc1Filters::filter_edge(line.offset(4), 2 * ys, 1, 8, q) }; }
                        if n & 1 == 0 || !last_col { unsafe { Vc1Filters::filter_edge(line.offset(8), 2 * ys, 1, 8, q) }; }
                    }
                }
                for (ci, dc) in [&d1, &d2].iter().enumerate() {
                    let blk = unsafe { dc.base.offset(my as isize * 8 * dc.stride as isize + mx as isize * 8) };
                    let n_blk = 4 + ci;
                    let tt_n = ((tt_mb >> (4 * n_blk)) & 0xF) as i32;
                    let splits_cols = tt_n == tt::T4X8 || tt_n == tt::T4X4;
                    if splits_cols { unsafe { Self::filter_field_edge(blk.offset(4), dc.stride as isize, false, 4, q) }; }
                    if !last_col { unsafe { Self::filter_field_edge(blk.offset(8), dc.stride as isize, false, 4, q) }; }
                }
            }
        }
    }

    fn block_info(&self, mx: usize, my: usize, n: usize) -> BlockInfo {
        let mbi = self.mb_index(mx as isize, my as isize);
        let cbp = ((self.cbp_bits.get(mbi).copied().unwrap_or(0) >> (4 * n)) & 0xF) as i32;
        let tt = ((self.tt_bits.get(mbi).copied().unwrap_or(0) >> (4 * n)) & 0xF) as i32;
        if n < 4 {
            let xy = self.block_index(mx as isize, my as isize, n);
            return BlockInfo {
                intra: self.blk_intra.get(xy).copied().unwrap_or(0) != 0,
                cbp,
                tt,
                mv: self.mv[0].get(xy).copied().unwrap_or([0, 0]),
                field: self.mv_field[0].get(xy).copied().unwrap_or(0),
            };
        }
        BlockInfo {
            intra: self.mb_intra_bits.get(mbi).copied().unwrap_or(0) & (1u8 << n) != 0,
            cbp,
            tt,
            mv: self.chroma_mv.get(mbi).copied().unwrap_or([0, 0]),
            field: self.chroma_mv_field.get(mbi).copied().unwrap_or(0),
        }
    }

    fn needs_full_edge(a: &BlockInfo, b: &BlockInfo, field_mode: bool) -> bool {
        a.intra || b.intra || a.mv != b.mv || (field_mode && a.field != b.field)
    }

    fn loop_filter_p(&mut self) {
        let q = self.pq;
        let field_mode = self.field_mode();
        let rows = self.mb_height;
        let cols = self.mb_width;
        for p in 0..3usize {
            let d = self.destination(p);
            let size = if p == 0 { 16isize } else { 8isize };
            let block_list: &[usize] = if p == 0 { &[0, 1, 2, 3] } else { &[p + 3] };
            // Horizontal edges.
            for mx in 0..cols {
                for my in 0..rows {
                    for &n in block_list {
                        let bx = if p == 0 { (n & 1) as isize * 8 } else { 0 };
                        let by = if p == 0 { (n >> 1) as isize * 8 } else { 0 };
                        let origin = unsafe { d.base.offset(my as isize * size * d.stride as isize + mx as isize * size + by * d.stride as isize + bx) };
                        let a = self.block_info(mx, my, n);
                        let below: Option<BlockInfo> = if p == 0 && n < 2 {
                            Some(self.block_info(mx, my, n + 2))
                        } else if !self.is_slice_bottom(my) {
                            Some(self.block_info(mx, my + 1, if p == 0 { n - 2 } else { n }))
                        } else { None };
                        if let Some(below) = below {
                            let edge = unsafe { origin.offset(8 * d.stride as isize) };
                            if Self::needs_full_edge(&a, &below, field_mode) {
                                unsafe { Vc1Filters::filter_edge(edge, 1, d.stride as isize, 8, q) };
                            } else {
                                if a.cbp & 8 != 0 || below.cbp & 2 != 0 {
                                    unsafe { Vc1Filters::filter_edge(edge.offset(4), 1, d.stride as isize, 4, q) };
                                }
                                if a.cbp & 4 != 0 || below.cbp & 1 != 0 {
                                    unsafe { Vc1Filters::filter_edge(edge, 1, d.stride as isize, 4, q) };
                                }
                            }
                        }
                        if a.tt == tt::T4X4 || a.tt == tt::T8X4 {
                            if a.cbp & 10 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 * d.stride as isize + 4), 1, d.stride as isize, 4, q) }; }
                            if a.cbp & 5 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 * d.stride as isize), 1, d.stride as isize, 4, q) }; }
                        }
                    }
                }
            }
            // Vertical edges.
            for my in 0..rows {
                for mx in 0..cols {
                    for &n in block_list {
                        let bx = if p == 0 { (n & 1) as isize * 8 } else { 0 };
                        let by = if p == 0 { (n >> 1) as isize * 8 } else { 0 };
                        let origin = unsafe { d.base.offset(my as isize * size * d.stride as isize + mx as isize * size + by * d.stride as isize + bx) };
                        let a = self.block_info(mx, my, n);
                        let right: Option<BlockInfo> = if p == 0 && n & 1 == 0 {
                            Some(self.block_info(mx, my, n + 1))
                        } else if mx + 1 < cols {
                            Some(self.block_info(mx + 1, my, if p == 0 { n - 1 } else { n }))
                        } else { None };
                        if let Some(right) = right {
                            let edge = unsafe { origin.offset(8) };
                            if Self::needs_full_edge(&a, &right, field_mode) {
                                unsafe { Vc1Filters::filter_edge(edge, d.stride as isize, 1, 8, q) };
                            } else {
                                if a.cbp & 8 != 0 || right.cbp & 4 != 0 {
                                    unsafe { Vc1Filters::filter_edge(edge.offset(4 * d.stride as isize), d.stride as isize, 1, 4, q) };
                                }
                                if a.cbp & 2 != 0 || right.cbp & 1 != 0 {
                                    unsafe { Vc1Filters::filter_edge(edge, d.stride as isize, 1, 4, q) };
                                }
                            }
                        }
                        if a.tt == tt::T4X4 || a.tt == tt::T4X8 {
                            if a.cbp & 12 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 + 4 * d.stride as isize), d.stride as isize, 1, 4, q) }; }
                            if a.cbp & 3 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4), d.stride as isize, 1, 4, q) }; }
                        }
                    }
                }
            }
        }
    }

    fn loop_filter_b_field(&mut self) {
        let q = self.pq;
        let rows = self.mb_height;
        let cols = self.mb_width;
        for p in 0..3usize {
            let d = self.destination(p);
            let size = if p == 0 { 16isize } else { 8isize };
            let block_list: &[usize] = if p == 0 { &[0, 1, 2, 3] } else { &[p + 3] };
            for mx in 0..cols {
                for my in 0..rows {
                    for &n in block_list {
                        let bx = if p == 0 { (n & 1) as isize * 8 } else { 0 };
                        let by = if p == 0 { (n >> 1) as isize * 8 } else { 0 };
                        let origin = unsafe { d.base.offset(my as isize * size * d.stride as isize + mx as isize * size + by * d.stride as isize + bx) };
                        let a = self.block_info(mx, my, n);
                        let bottom_of_mb = p != 0 || n >= 2;
                        if !bottom_of_mb || !self.is_slice_bottom(my) {
                            unsafe { Vc1Filters::filter_edge(origin.offset(8 * d.stride as isize), 1, d.stride as isize, 8, q) };
                        }
                        if a.tt == tt::T4X4 || a.tt == tt::T8X4 {
                            if a.cbp & 10 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 * d.stride as isize + 4), 1, d.stride as isize, 4, q) }; }
                            if a.cbp & 5 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 * d.stride as isize), 1, d.stride as isize, 4, q) }; }
                        }
                    }
                }
            }
            for my in 0..rows {
                for mx in 0..cols {
                    for &n in block_list {
                        let bx = if p == 0 { (n & 1) as isize * 8 } else { 0 };
                        let by = if p == 0 { (n >> 1) as isize * 8 } else { 0 };
                        let origin = unsafe { d.base.offset(my as isize * size * d.stride as isize + mx as isize * size + by * d.stride as isize + bx) };
                        let a = self.block_info(mx, my, n);
                        let right_of_mb = p != 0 || n & 1 == 1;
                        if !right_of_mb || mx + 1 < cols {
                            unsafe { Vc1Filters::filter_edge(origin.offset(8), d.stride as isize, 1, 8, q) };
                        }
                        if a.tt == tt::T4X4 || a.tt == tt::T4X8 {
                            if a.cbp & 12 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4 + 4 * d.stride as isize), d.stride as isize, 1, 4, q) }; }
                            if a.cbp & 3 != 0 { unsafe { Vc1Filters::filter_edge(origin.offset(4), d.stride as isize, 1, 4, q) }; }
                        }
                    }
                }
            }
        }
    }
}
