use crate::kernels::{dovo_vc1_bicubic, dovo_vc1_chroma, dovo_vc1_halfpel};

/// Reference picture (or field) view seen by motion compensation.
#[derive(Clone, Copy)]
pub struct Vc1RefView {
    pub base: *const u8,
    pub stride: isize,
    pub width: isize,
    pub height: isize,
    pub interlaced: bool,
    pub map: Option<*const u8>,
    pub map_odd: Option<*const u8>,
    /// Parity (0 or 1) for a field of a progressive frame; -1 otherwise.
    pub progressive_field_parity: isize,
    pub frame_height: isize,
}

impl Vc1RefView {
    pub fn new(
        base: *const u8,
        stride: isize,
        width: isize,
        height: isize,
        interlaced: bool,
        map: Option<*const u8>,
    ) -> Self {
        Self {
            base,
            stride,
            width,
            height,
            interlaced,
            map,
            map_odd: map,
            progressive_field_parity: -1,
            frame_height: 0,
        }
    }

    /// # Safety
    /// Caller must ensure `self.base` is valid for the picture dimensions and borders.
    #[inline]
    pub unsafe fn line(&self, r: isize) -> (*const u8, Option<*const u8>) {
        let mut row = r;
        if r < 0 || r >= self.height {
            if self.progressive_field_parity >= 0 {
                let parity = self.progressive_field_parity;
                let frame_line = (2 * r + parity).clamp(0, self.frame_height - 1);
                return (
                    unsafe { self.base.offset((frame_line - parity) * (self.stride >> 1)) },
                    self.map,
                );
            }
            let max_y = self.height - 1;
            if r < 0 {
                row = if self.interlaced { r & 1 } else { 0 };
            } else {
                row = if self.interlaced {
                    if ((max_y ^ r) & 1) == 0 {
                        max_y
                    } else {
                        max_y - 1
                    }
                } else {
                    max_y
                };
            }
        }
        let m = if (row & 1) == 0 { self.map } else { self.map_odd };
        (unsafe { self.base.offset(row * self.stride) }, m)
    }
}

pub struct Vc1McScratch {
    pub window: Vec<u8>,
    pub window_stride: usize,
}

impl Default for Vc1McScratch {
    fn default() -> Self {
        Self {
            window: vec![0u8; 40 * 40],
            window_stride: 40,
        }
    }
}

pub struct Vc1Interpolation;

impl Vc1Interpolation {
    /// Returns `(ptr, stride)` to a `w x h` window starting at `(x, y)`.
    ///
    /// # Safety
    /// Caller must ensure `ref_view.base` is valid for the picture dimensions and borders.
    #[inline]
    pub unsafe fn window(
        ref_view: &Vc1RefView,
        x: isize,
        y: isize,
        w: usize,
        h: usize,
        scratch: &mut Vc1McScratch,
    ) -> (*const u8, isize) {
        if ref_view.map.is_none()
            && ref_view.map_odd.is_none()
            && x >= 0
            && y >= 0
            && x + (w as isize) <= ref_view.width
            && y + (h as isize) <= ref_view.height
        {
            return (
                unsafe { ref_view.base.offset(y * ref_view.stride + x) },
                ref_view.stride,
            );
        }
        let os = scratch.window_stride;
        let out_ptr = scratch.window.as_mut_ptr();
        let max_x = ref_view.width - 1;
        for j in 0..h {
            let (line, line_map) = unsafe { ref_view.line(y + j as isize) };
            let dst = unsafe { out_ptr.add(j * os) };
            if let Some(map) = line_map {
                for i in 0..w {
                    let sx = (x + i as isize).clamp(0, max_x);
                    unsafe {
                        *dst.add(i) = *map.add(*line.offset(sx) as usize);
                    }
                }
            } else if x >= 0 && x + (w as isize) <= ref_view.width {
                unsafe {
                    std::ptr::copy_nonoverlapping(line.offset(x), dst, w);
                }
            } else {
                for i in 0..w {
                    let sx = (x + i as isize).clamp(0, max_x);
                    unsafe {
                        *dst.add(i) = *line.offset(sx);
                    }
                }
            }
        }
        (out_ptr as *const u8, os as isize)
    }

    /// # Safety
    /// Caller must ensure `src` and `dst` are valid for `size × size` luma interpolation.
    #[allow(clippy::too_many_arguments)]
    #[inline]
    pub unsafe fn bicubic(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        size: i32,
        fx: i32,
        fy: i32,
        rnd: i32,
        avg: bool,
    ) {
        unsafe {
            dovo_vc1_bicubic(
                dst,
                dst_stride,
                src,
                src_stride,
                size,
                fx,
                fy,
                rnd,
                if avg { 1 } else { 0 },
            );
        }
    }

    /// # Safety
    /// Caller must ensure `src` and `dst` are valid for `size × size` half-pel interpolation.
    #[allow(clippy::too_many_arguments)]
    #[inline]
    pub unsafe fn half_pel(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        size: i32,
        hx: bool,
        hy: bool,
        rnd: i32,
        avg: bool,
    ) {
        unsafe {
            dovo_vc1_halfpel(
                dst,
                dst_stride,
                src,
                src_stride,
                size,
                if hx { 1 } else { 0 },
                if hy { 1 } else { 0 },
                rnd,
                if avg { 1 } else { 0 },
            );
        }
    }

    /// # Safety
    /// Caller must ensure `src` and `dst` are valid for `w × h` chroma interpolation.
    #[allow(clippy::too_many_arguments)]
    #[inline]
    pub unsafe fn chroma(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        w: i32,
        h: i32,
        x8: i32,
        y8: i32,
        rnd: i32,
        avg: bool,
    ) {
        unsafe {
            dovo_vc1_chroma(
                dst,
                dst_stride,
                src,
                src_stride,
                w,
                h,
                x8,
                y8,
                rnd,
                if avg { 1 } else { 0 },
            );
        }
    }
}
