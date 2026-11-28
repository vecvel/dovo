//! Planar 4:2:0 frame buffers with replicated borders and SIMD-backed pixel operations for WMV.

use crate::kernels::{
    dovo_idct8_store, dovo_m4v_halfpel, dovo_wmv_add4x8, dovo_wmv_add8x4, dovo_wmv_idct8x8,
    dovo_wmv_loop_filter_edge, dovo_wmv_mspel,
};

pub const LUMA_BORDER: usize = 48;
pub const CHROMA_BORDER: usize = 24;

/// One 8-bit sample plane with `border` replicated samples on every side.
pub struct WmvPlane {
    pub width: usize,
    pub height: usize,
    pub stride: usize,
    pub border: usize,
    pub storage: Vec<u8>,
    rows: usize,
}

impl WmvPlane {
    pub fn new(width: usize, height: usize, border: usize) -> Self {
        let stride = (width + 2 * border + 15) & !15;
        let rows = height + 2 * border;
        Self { width, height, stride, border, storage: vec![128u8; stride * rows], rows }
    }

    #[inline]
    pub fn origin_offset(&self) -> usize {
        self.border * self.stride + self.border
    }

    /// Pointer to `(x, y)` relative to the picture top-left (negative coordinates stay inside the border).
    #[inline]
    pub fn ptr(&self, x: isize, y: isize) -> *const u8 {
        let idx = self.origin_offset() as isize + y * self.stride as isize + x;
        unsafe { self.storage.as_ptr().offset(idx) }
    }

    /// Mutable pointer to `(x, y)` relative to the picture top-left.
    #[inline]
    pub fn ptr_mut(&mut self, x: isize, y: isize) -> *mut u8 {
        let idx = self.origin_offset() as isize + y * self.stride as isize + x;
        unsafe { self.storage.as_mut_ptr().offset(idx) }
    }

    /// Replicates samples of `visible_width` x `visible_height` into all borders.
    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        let w = visible_width.min(self.width);
        let h = visible_height.min(self.height);
        if w == 0 || h == 0 {
            return;
        }
        let origin = self.origin_offset();
        let right = self.stride - self.border - w;
        for y in 0..h {
            let row = origin + y * self.stride;
            let first_val = self.storage[row];
            let last_val = self.storage[row + w - 1];
            self.storage[row - self.border..row].fill(first_val);
            self.storage[row + w..row + w + right].fill(last_val);
        }
        let first_row = origin - self.border;
        for y in 1..=self.border {
            let dst = first_row - y * self.stride;
            self.storage.copy_within(first_row..first_row + self.stride, dst);
        }
        let last_row = origin + (h - 1) * self.stride - self.border;
        for y in 1..=(self.rows - self.border - h) {
            let dst = last_row + y * self.stride;
            self.storage.copy_within(last_row..last_row + self.stride, dst);
        }
    }

    pub fn fill_grey(&mut self) {
        self.storage.fill(128);
    }

    /// Extracts the top-left `visible_w` x `visible_h` region as a tight buffer.
    pub fn crop_tight(&self, visible_w: usize, visible_h: usize) -> Vec<u8> {
        let w = visible_w.min(self.width);
        let h = visible_h.min(self.height);
        let mut out = vec![0u8; w * h];
        let origin = self.origin_offset();
        for y in 0..h {
            let src = origin + y * self.stride;
            let dst = y * w;
            out[dst..dst + w].copy_from_slice(&self.storage[src..src + w]);
        }
        out
    }
}

/// Decoded 4:2:0 picture at coded (macroblock-aligned) size.
pub struct WmvFrame {
    pub y: WmvPlane,
    pub cb: WmvPlane,
    pub cr: WmvPlane,
    pub width: usize,
    pub height: usize,
}

impl WmvFrame {
    pub fn new(width: usize, height: usize) -> Self {
        Self {
            y: WmvPlane::new(width, height, LUMA_BORDER),
            cb: WmvPlane::new(width / 2, height / 2, CHROMA_BORDER),
            cr: WmvPlane::new(width / 2, height / 2, CHROMA_BORDER),
            width,
            height,
        }
    }

    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        self.y.extend_edges(visible_width, visible_height);
        self.cb.extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
        self.cr.extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
    }

    pub fn fill_grey(&mut self) {
        self.y.fill_grey();
        self.cb.fill_grey();
        self.cr.fill_grey();
    }
}

/// Inverse transforms and residual stores.
pub struct WmvDsp;

impl WmvDsp {
    #[inline]
    pub fn wmv2_idct8x8(block: &mut [i16; 64]) {
        unsafe { dovo_wmv_idct8x8(block.as_mut_ptr()) }
    }

    #[inline]
    pub fn idct8_store(block: &mut [i16; 64], dst: *mut u8, stride: usize, add: bool) {
        unsafe { dovo_idct8_store(block.as_mut_ptr(), dst, stride as isize, if add { 1 } else { 0 }) }
    }

    #[inline]
    pub fn store_8x8(block: &[i16; 64], dst: *mut u8, stride: usize, add: bool) {
        unsafe {
            for row in 0..8 {
                let line = dst.add(row * stride);
                let base = row * 8;
                for col in 0..8 {
                    let c = block[base + col] as i32;
                    let v = if add { *line.add(col) as i32 + c } else { c };
                    *line.add(col) = v.clamp(0, 255) as u8;
                }
            }
        }
    }

    #[inline]
    pub fn add8x4(block: &mut [i16; 64], dst: *mut u8, stride: usize) {
        unsafe { dovo_wmv_add8x4(block.as_mut_ptr(), dst, stride as isize) }
    }

    #[inline]
    pub fn add4x8(block: &mut [i16; 64], dst: *mut u8, stride: usize) {
        unsafe { dovo_wmv_add4x8(block.as_mut_ptr(), dst, stride as isize) }
    }

    #[inline]
    pub fn half_pel(
        src: *const u8,
        src_stride: usize,
        dst: *mut u8,
        dst_stride: usize,
        w: i32,
        h: i32,
        dx: i32,
        dy: i32,
        rounding: i32,
        average: bool,
    ) {
        unsafe {
            dovo_m4v_halfpel(
                src,
                src_stride as isize,
                dst,
                dst_stride as isize,
                w,
                h,
                dx,
                dy,
                rounding,
                if average { 1 } else { 0 },
            );
        }
    }

    #[inline]
    pub fn mspel_block(dxy: i32, dst: *mut u8, src: *const u8, stride: usize) {
        unsafe { dovo_wmv_mspel(dxy, dst, src, stride as isize) }
    }

    #[inline]
    pub fn loop_filter_h_edge(p: *mut u8, stride: usize, qscale: i32) {
        unsafe { dovo_wmv_loop_filter_edge(p, stride as isize, 1, qscale) }
    }

    #[inline]
    pub fn loop_filter_v_edge(p: *mut u8, stride: usize, qscale: i32) {
        unsafe { dovo_wmv_loop_filter_edge(p, 1, stride as isize, qscale) }
    }
}
