//! Decoded-picture storage shared by VP8 and VP9: three planes with replicated borders
//! and a small pool that recycles pictures once no reference slot holds them.

use std::sync::Arc;

use crate::decoders::video::PicturePlanes;
use crate::kernels;

/// A stored sample type: `u8` for 8-bit pictures, `u16` for 10- and 12-bit ones.
pub trait VpxSample: Copy + Default + Send + Sync + PartialEq + Eq + 'static {
    fn from_i32(v: i32) -> Self;
    fn to_i32(self) -> i32;
    fn into_planes(
        y: Vec<Self>,
        cb: Vec<Self>,
        cr: Vec<Self>,
        y_stride: usize,
        c_stride: usize,
    ) -> PicturePlanes;

    /// # Safety
    /// Caller must ensure `coef_t` and `dst` point to valid buffers for `tx_size` with `stride`.
    unsafe fn vp9_itx_add(
        coef_t: *const i32,
        tx_size: i32,
        tx_type: i32,
        max_row: i32,
        dst: *mut Self,
        stride: isize,
        max_value: i32,
    );
    /// # Safety
    /// Caller must ensure `coef_t` holds 16 elements and `dst` points to a valid 4x4 block.
    unsafe fn vp9_iwht_add(coef_t: *const i32, dst: *mut Self, stride: isize, max_value: i32);
    /// # Safety
    /// Caller must ensure `dst` points to a valid `n`x`n` block with `stride`.
    unsafe fn vp9_add_dc(dst: *mut Self, stride: isize, n: i32, value: i32, max_value: i32);
    /// # Safety
    /// Caller must ensure `q0` has valid 4-sample margins along `across` and `size` rows/cols along `along`.
    #[allow(clippy::too_many_arguments)]
    unsafe fn vp9_lf_edge(
        q0: *mut Self,
        across: isize,
        along: isize,
        size: i32,
        limit: i32,
        blimit: i32,
        thresh: i32,
        bit_depth: i32,
    );
    /// # Safety
    /// Caller must ensure `src` (with 3-tap margins), `dst`, and `k` (8 taps) point to valid memory.
    #[allow(clippy::too_many_arguments)]
    unsafe fn vp9_mc8(
        src: *const Self,
        tap: isize,
        src_stride: isize,
        dst: *mut Self,
        dst_stride: isize,
        w: i32,
        h: i32,
        k: *const i16,
        max_value: i32,
    );
    /// # Safety
    /// Caller must ensure `s`, `kernels`, and `out` (`w` samples) point to valid memory.
    unsafe fn vp9_scaled_row(
        s: *const Self,
        start_x: i32,
        step_x: i32,
        w: i32,
        kernels: *const i16,
        out: *mut Self,
        max_value: i32,
    );
    /// # Safety
    /// Caller must ensure `a`, `b`, and `dst` point to at least `count` valid samples.
    unsafe fn vp9_avg(a: *const Self, b: *const Self, dst: *mut Self, count: i32);
}

impl VpxSample for u8 {
    #[inline(always)]
    fn from_i32(v: i32) -> Self {
        v as u8
    }
    #[inline(always)]
    fn to_i32(self) -> i32 {
        self as i32
    }
    fn into_planes(
        y: Vec<Self>,
        cb: Vec<Self>,
        cr: Vec<Self>,
        y_stride: usize,
        c_stride: usize,
    ) -> PicturePlanes {
        PicturePlanes::U8 { y, cb, cr, y_stride, c_stride }
    }

    #[inline(always)]
    unsafe fn vp9_itx_add(
        coef_t: *const i32,
        tx_size: i32,
        tx_type: i32,
        max_row: i32,
        dst: *mut Self,
        stride: isize,
        _max_value: i32,
    ) {
        unsafe { kernels::dovo_vp9_itx_add_u8(coef_t, tx_size, tx_type, max_row, dst, stride) };
    }

    #[inline(always)]
    unsafe fn vp9_iwht_add(coef_t: *const i32, dst: *mut Self, stride: isize, _max_value: i32) {
        unsafe { kernels::dovo_vp9_iwht_add_u8(coef_t, dst, stride) };
    }

    #[inline(always)]
    unsafe fn vp9_add_dc(dst: *mut Self, stride: isize, n: i32, value: i32, _max_value: i32) {
        unsafe { kernels::dovo_vp9_add_dc_u8(dst, stride, n, value) };
    }

    #[inline(always)]
    unsafe fn vp9_lf_edge(
        q0: *mut Self,
        across: isize,
        along: isize,
        size: i32,
        limit: i32,
        blimit: i32,
        thresh: i32,
        _bit_depth: i32,
    ) {
        unsafe { kernels::dovo_vp9_lf_edge_u8(q0, across, along, size, limit, blimit, thresh) };
    }

    #[inline(always)]
    unsafe fn vp9_mc8(
        src: *const Self,
        tap: isize,
        src_stride: isize,
        dst: *mut Self,
        dst_stride: isize,
        w: i32,
        h: i32,
        k: *const i16,
        _max_value: i32,
    ) {
        unsafe { kernels::dovo_vp9_mc8_u8(src, tap, src_stride, dst, dst_stride, w, h, k) };
    }

    #[inline(always)]
    unsafe fn vp9_scaled_row(
        s: *const Self,
        start_x: i32,
        step_x: i32,
        w: i32,
        kernels: *const i16,
        out: *mut Self,
        _max_value: i32,
    ) {
        unsafe { kernels::dovo_vp9_scaled_row_u8(s, start_x, step_x, w, kernels, out) };
    }

    #[inline(always)]
    unsafe fn vp9_avg(a: *const Self, b: *const Self, dst: *mut Self, count: i32) {
        unsafe { kernels::dovo_vp9_avg_u8(a, b, dst, count) };
    }
}

impl VpxSample for u16 {
    #[inline(always)]
    fn from_i32(v: i32) -> Self {
        v as u16
    }
    #[inline(always)]
    fn to_i32(self) -> i32 {
        self as i32
    }
    fn into_planes(
        y: Vec<Self>,
        cb: Vec<Self>,
        cr: Vec<Self>,
        y_stride: usize,
        c_stride: usize,
    ) -> PicturePlanes {
        PicturePlanes::U16 { y, cb, cr, y_stride, c_stride }
    }

    #[inline(always)]
    unsafe fn vp9_itx_add(
        coef_t: *const i32,
        tx_size: i32,
        tx_type: i32,
        max_row: i32,
        dst: *mut Self,
        stride: isize,
        max_value: i32,
    ) {
        unsafe {
            kernels::dovo_vp9_itx_add_u16(coef_t, tx_size, tx_type, max_row, dst, stride, max_value)
        };
    }

    #[inline(always)]
    unsafe fn vp9_iwht_add(coef_t: *const i32, dst: *mut Self, stride: isize, max_value: i32) {
        unsafe { kernels::dovo_vp9_iwht_add_u16(coef_t, dst, stride, max_value) };
    }

    #[inline(always)]
    unsafe fn vp9_add_dc(dst: *mut Self, stride: isize, n: i32, value: i32, max_value: i32) {
        unsafe { kernels::dovo_vp9_add_dc_u16(dst, stride, n, value, max_value) };
    }

    #[inline(always)]
    unsafe fn vp9_lf_edge(
        q0: *mut Self,
        across: isize,
        along: isize,
        size: i32,
        limit: i32,
        blimit: i32,
        thresh: i32,
        bit_depth: i32,
    ) {
        unsafe {
            kernels::dovo_vp9_lf_edge_u16(q0, across, along, size, limit, blimit, thresh, bit_depth)
        };
    }

    #[inline(always)]
    unsafe fn vp9_mc8(
        src: *const Self,
        tap: isize,
        src_stride: isize,
        dst: *mut Self,
        dst_stride: isize,
        w: i32,
        h: i32,
        k: *const i16,
        max_value: i32,
    ) {
        unsafe {
            kernels::dovo_vp9_mc8_u16(src, tap, src_stride, dst, dst_stride, w, h, k, max_value)
        };
    }

    #[inline(always)]
    unsafe fn vp9_scaled_row(
        s: *const Self,
        start_x: i32,
        step_x: i32,
        w: i32,
        kernels: *const i16,
        out: *mut Self,
        max_value: i32,
    ) {
        unsafe {
            kernels::dovo_vp9_scaled_row_u16(s, start_x, step_x, w, kernels, out, max_value)
        };
    }

    #[inline(always)]
    unsafe fn vp9_avg(a: *const Self, b: *const Self, dst: *mut Self, count: i32) {
        unsafe { kernels::dovo_vp9_avg_u16(a, b, dst, count) };
    }
}

/// Raw plane view pointing inside a `VpxPicture`'s backed storage.
#[derive(Clone, Copy)]
pub struct VpxPlane<P: VpxSample> {
    pub origin: *mut P,
    pub stride: isize,
    pub width: usize,
    pub height: usize,
    pub border: usize,
}

unsafe impl<P: VpxSample> Send for VpxPlane<P> {}
unsafe impl<P: VpxSample> Sync for VpxPlane<P> {}

impl<P: VpxSample> VpxPlane<P> {
    #[inline(always)]
    pub fn row(&self, y: isize) -> *mut P {
        unsafe { self.origin.offset(y * self.stride) }
    }

    #[inline(always)]
    pub fn ptr(&self, x: isize, y: isize) -> *mut P {
        unsafe { self.origin.offset(y * self.stride + x) }
    }

    /// Replicates the edge samples of the `visible_width` x `visible_height` area into everything
    /// outside it (including the decoded area past the visible size).
    pub fn extend_edges(&self, visible_width: usize, visible_height: usize) {
        let w = visible_width.clamp(1, self.width);
        let h = visible_height.clamp(1, self.height);
        let right = self.width + self.border - w;
        let b = self.border as isize;
        unsafe {
            for y in 0..h as isize {
                let row = self.row(y);
                let left = *row;
                let last = *row.add(w - 1);
                std::slice::from_raw_parts_mut(row.offset(-b), self.border).fill(left);
                std::slice::from_raw_parts_mut(row.add(w), right).fill(last);
            }
            let full = self.width + 2 * self.border;
            let top = self.origin.offset(-b);
            let bottom_src = self.origin.offset((h as isize - 1) * self.stride - b);
            for y in 1..=b {
                std::ptr::copy_nonoverlapping(top, top.offset(-y * self.stride), full);
            }
            for y in (h as isize)..(self.height as isize + b) {
                std::ptr::copy_nonoverlapping(bottom_src, self.origin.offset(y * self.stride - b), full);
            }
        }
    }

    /// Copies the top-left `vis_w` x `vis_h` samples into a tightly packed top-down `Vec<P>`.
    pub fn copy_visible(&self, vis_w: usize, vis_h: usize) -> Vec<P> {
        let mut out = vec![P::default(); vis_w * vis_h];
        let stride = self.stride as usize;
        unsafe {
            for r in 0..vis_h {
                std::ptr::copy_nonoverlapping(
                    self.origin.add(r * stride),
                    out.as_mut_ptr().add(r * vis_w),
                    vis_w,
                );
            }
        }
        out
    }
}

/// A picture with three planes of `P` samples and replicated borders.
pub struct VpxPicture<P: VpxSample> {
    pub aligned_width: usize,
    pub aligned_height: usize,
    pub chroma_shift_x: u8,
    pub chroma_shift_y: u8,
    pub border: usize,
    pub width: usize,
    pub height: usize,
    pub bit_depth: u8,
    storage: Vec<P>,
    y_offset: usize,
    u_offset: usize,
    v_offset: usize,
    y_stride: usize,
    c_stride: usize,
    cw: usize,
    ch: usize,
}

unsafe impl<P: VpxSample> Send for VpxPicture<P> {}
unsafe impl<P: VpxSample> Sync for VpxPicture<P> {}

impl<P: VpxSample> VpxPicture<P> {
    pub fn new(
        aligned_width: usize,
        aligned_height: usize,
        chroma_shift_x: u8,
        chroma_shift_y: u8,
        border: usize,
    ) -> Self {
        let sx = chroma_shift_x as usize;
        let sy = chroma_shift_y as usize;
        let cw = (aligned_width + sx) >> sx;
        let ch = (aligned_height + sy) >> sy;
        let y_stride = (aligned_width + 2 * border + 63) & !63;
        let c_stride = (cw + 2 * border + 63) & !63;
        let y_count = y_stride * (aligned_height + 2 * border);
        let c_count = c_stride * (ch + 2 * border);
        let total = y_count + 2 * c_count + 64;
        let storage = vec![P::default(); total];
        let y_offset = border * y_stride + border;
        let u_offset = y_count + border * c_stride + border;
        let v_offset = y_count + c_count + border * c_stride + border;
        Self {
            aligned_width,
            aligned_height,
            chroma_shift_x,
            chroma_shift_y,
            border,
            width: 0,
            height: 0,
            bit_depth: 8,
            storage,
            y_offset,
            u_offset,
            v_offset,
            y_stride,
            c_stride,
            cw,
            ch,
        }
    }

    #[inline(always)]
    pub fn y(&self) -> VpxPlane<P> {
        VpxPlane {
            origin: unsafe { self.storage.as_ptr().add(self.y_offset) as *mut P },
            stride: self.y_stride as isize,
            width: self.aligned_width,
            height: self.aligned_height,
            border: self.border,
        }
    }

    #[inline(always)]
    pub fn u(&self) -> VpxPlane<P> {
        VpxPlane {
            origin: unsafe { self.storage.as_ptr().add(self.u_offset) as *mut P },
            stride: self.c_stride as isize,
            width: self.cw,
            height: self.ch,
            border: self.border,
        }
    }

    #[inline(always)]
    pub fn v(&self) -> VpxPlane<P> {
        VpxPlane {
            origin: unsafe { self.storage.as_ptr().add(self.v_offset) as *mut P },
            stride: self.c_stride as isize,
            width: self.cw,
            height: self.ch,
            border: self.border,
        }
    }

    #[inline(always)]
    pub fn plane(&self, index: usize) -> VpxPlane<P> {
        match index {
            0 => self.y(),
            1 => self.u(),
            _ => self.v(),
        }
    }

    #[inline]
    pub fn matches(
        &self,
        aligned_width: usize,
        aligned_height: usize,
        chroma_shift_x: u8,
        chroma_shift_y: u8,
    ) -> bool {
        self.aligned_width == aligned_width
            && self.aligned_height == aligned_height
            && self.chroma_shift_x == chroma_shift_x
            && self.chroma_shift_y == chroma_shift_y
    }

    /// Replicates the visible picture's edges into the borders and padded decoded area.
    pub fn extend_edges(&self, visible_width: usize, visible_height: usize) {
        let sx = self.chroma_shift_x as usize;
        let sy = self.chroma_shift_y as usize;
        let cw = (visible_width + sx) >> sx;
        let ch = (visible_height + sy) >> sy;
        self.y().extend_edges(visible_width, visible_height);
        self.u().extend_edges(cw, ch);
        self.v().extend_edges(cw, ch);
    }

    /// Copies the visible `width` x `height` samples into tightly packed `PicturePlanes`.
    pub fn to_picture_planes(&self) -> PicturePlanes {
        let sx = self.chroma_shift_x as usize;
        let sy = self.chroma_shift_y as usize;
        let cw = (self.width + sx) >> sx;
        let ch = (self.height + sy) >> sy;
        let y = self.y().copy_visible(self.width, self.height);
        let cb = self.u().copy_visible(cw, ch);
        let cr = self.v().copy_visible(cw, ch);
        P::into_planes(y, cb, cr, self.width, cw)
    }
}

/// Reference-slot entry holding either an 8-bit or 16-bit picture.
#[derive(Clone)]
pub enum VpxAnyPicture {
    U8(Arc<VpxPicture<u8>>),
    U16(Arc<VpxPicture<u16>>),
}

impl VpxAnyPicture {
    #[inline]
    pub fn width(&self) -> usize {
        match self {
            Self::U8(p) => p.width,
            Self::U16(p) => p.width,
        }
    }

    #[inline]
    pub fn height(&self) -> usize {
        match self {
            Self::U8(p) => p.height,
            Self::U16(p) => p.height,
        }
    }

    #[inline]
    pub fn bit_depth(&self) -> u8 {
        match self {
            Self::U8(p) => p.bit_depth,
            Self::U16(p) => p.bit_depth,
        }
    }

    #[inline]
    pub fn chroma_shift_x(&self) -> u8 {
        match self {
            Self::U8(p) => p.chroma_shift_x,
            Self::U16(p) => p.chroma_shift_x,
        }
    }

    #[inline]
    pub fn chroma_shift_y(&self) -> u8 {
        match self {
            Self::U8(p) => p.chroma_shift_y,
            Self::U16(p) => p.chroma_shift_y,
        }
    }
}

/// Recycles pictures once no reference slot holds an `Arc` to them.
pub struct VpxPicturePool<P: VpxSample> {
    pictures: Vec<Arc<VpxPicture<P>>>,
    border: usize,
}

impl<P: VpxSample> VpxPicturePool<P> {
    pub fn new(border: usize) -> Self {
        Self {
            pictures: Vec::new(),
            border,
        }
    }

    /// Returns a uniquely owned picture of the requested layout, reusing a pooled one if free.
    pub fn acquire(
        &mut self,
        aligned_width: usize,
        aligned_height: usize,
        chroma_shift_x: u8,
        chroma_shift_y: u8,
    ) -> VpxPicture<P> {
        if let Some(pos) = self.pictures.iter().position(|p| {
            Arc::strong_count(p) == 1
                && p.matches(aligned_width, aligned_height, chroma_shift_x, chroma_shift_y)
        }) {
            let arc = self.pictures.swap_remove(pos);
            return Arc::try_unwrap(arc).ok().expect("unique pool entry");
        }
        self.pictures.retain(|p| Arc::strong_count(p) > 1);
        VpxPicture::new(
            aligned_width,
            aligned_height,
            chroma_shift_x,
            chroma_shift_y,
            self.border,
        )
    }

    /// Returns a shared picture handle back to the pool for future reuse.
    #[inline]
    pub fn retain(&mut self, pic: Arc<VpxPicture<P>>) {
        self.pictures.push(pic);
    }

    pub fn clear(&mut self) {
        self.pictures.clear();
    }
}
