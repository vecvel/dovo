//! Pixel buffers, IDCT (SIMD kernel + encoder-specific integer IDCT), and motion compensation.

use crate::kernels::{dovo_idct8_store, dovo_m4v_bilinear, dovo_m4v_halfpel, dovo_m4v_qpel};

pub const LUMA_BORDER: usize = 48;
pub const CHROMA_BORDER: usize = 24;

/// One 8-bit plane with `border` replicated samples on every side.
#[derive(Clone)]
pub struct M4vPlane {
    pub width: usize,
    pub height: usize,
    pub stride: usize,
    pub border: usize,
    pub rows: usize,
    pub storage: Vec<u8>,
}

impl M4vPlane {
    pub fn new(width: usize, height: usize, border: usize) -> Self {
        let stride = (width + 2 * border + 15) & !15;
        let rows = height + 2 * border;
        Self {
            width,
            height,
            stride,
            border,
            rows,
            storage: vec![128u8; stride * rows],
        }
    }

    #[inline]
    pub fn offset(&self, x: isize, y: isize) -> usize {
        ((self.border as isize + y) * self.stride as isize + (self.border as isize + x)) as usize
    }

    #[inline]
    pub fn ptr(&self, x: isize, y: isize) -> *const u8 {
        unsafe { self.storage.as_ptr().add(self.offset(x, y)) }
    }

    #[inline]
    pub fn ptr_mut(&mut self, x: isize, y: isize) -> *mut u8 {
        let off = self.offset(x, y);
        unsafe { self.storage.as_mut_ptr().add(off) }
    }

    /// Replicates the samples of the `visible_width x visible_height` picture into the border
    /// and over everything right of and below it.
    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        let w = visible_width.min(self.width);
        let h = visible_height.min(self.height);
        if w == 0 || h == 0 {
            return;
        }
        let b = self.border;
        let stride = self.stride;
        let origin = b * stride + b;
        let right = stride - b - w;
        for y in 0..h {
            let row_off = origin + y * stride;
            let left_val = self.storage[row_off];
            let right_val = self.storage[row_off + w - 1];
            self.storage[row_off - b..row_off].fill(left_val);
            self.storage[row_off + w..row_off + w + right].fill(right_val);
        }
        let first_row_start = origin - b;
        let first_row_end = first_row_start + stride;
        for y in 1..=b {
            let dst_start = first_row_start - y * stride;
            self.storage
                .copy_within(first_row_start..first_row_end, dst_start);
        }
        let last_row_start = origin + (h - 1) * stride - b;
        let last_row_end = last_row_start + stride;
        for y in 1..=(self.rows - b - h) {
            let dst_start = last_row_start + y * stride;
            self.storage
                .copy_within(last_row_start..last_row_end, dst_start);
        }
    }

    pub fn fill_grey(&mut self) {
        self.storage.fill(128);
    }
}

/// Decoded 4:2:0 picture at macroblock-aligned size with replicated borders.
#[derive(Clone)]
pub struct M4vFrame {
    pub y: M4vPlane,
    pub cb: M4vPlane,
    pub cr: M4vPlane,
    pub width: usize,
    pub height: usize,
}

impl M4vFrame {
    pub fn new(width: usize, height: usize) -> Self {
        Self {
            y: M4vPlane::new(width, height, LUMA_BORDER),
            cb: M4vPlane::new(width / 2, height / 2, CHROMA_BORDER),
            cr: M4vPlane::new(width / 2, height / 2, CHROMA_BORDER),
            width,
            height,
        }
    }

    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        self.y.extend_edges(visible_width, visible_height);
        self.cb
            .extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
        self.cr
            .extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
    }

    pub fn fill_grey(&mut self) {
        self.y.fill_grey();
        self.cb.fill_grey();
        self.cr.fill_grey();
    }
}

/// Inverse DCT and store: uses `dovo_idct8_store` for standard streams, or the encoder-specific
/// integer IDCT followed by clamping store when `encoder_idct` is enabled.
///
/// # Safety
/// `dst` must point to a valid writable buffer of at least `8` rows spaced by `stride` bytes,
/// with `8` writable bytes per row.
#[inline]
pub unsafe fn inverse_transform_store(
    block: &mut [i16; 64],
    dst: *mut u8,
    stride: isize,
    add: bool,
    encoder_idct: bool,
) {
    if encoder_idct {
        encoder_idct_transform(block);
        unsafe { store_block(block, dst, stride, add) };
    } else {
        unsafe {
            dovo_idct8_store(block.as_mut_ptr(), dst, stride, if add { 1 } else { 0 });
        }
    }
}

#[inline]
unsafe fn store_block(block: &[i16; 64], dst: *mut u8, stride: isize, add: bool) {
    for row in 0..8usize {
        let line = unsafe { dst.offset(row as isize * stride) };
        let base = row * 8;
        if add {
            for x in 0..8usize {
                unsafe {
                    let v = block[base + x] as i32 + *line.add(x) as i32;
                    *line.add(x) = v.clamp(0, 255) as u8;
                }
            }
        } else {
            for x in 0..8usize {
                unsafe {
                    *line.add(x) = (block[base + x] as i32).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// The integer IDCT of the open-source MPEG-4 Part 2 encoder family: per-row cosine tables and
/// rounding terms, followed by tangent-butterfly columns with 32-bit wrapping arithmetic.
pub fn encoder_idct_transform(block: &mut [i16; 64]) {
    const COSINES: [[i32; 7]; 4] = [
        [22725, 21407, 19266, 16384, 12873, 8867, 4520],
        [31521, 29692, 26722, 22725, 17855, 12299, 6270],
        [29692, 27969, 25172, 21407, 16819, 11585, 5906],
        [26722, 25172, 22654, 19266, 15137, 10426, 5315],
    ];
    const ROW_TABLE: [usize; 8] = [0, 1, 2, 3, 0, 3, 2, 1];
    const ROW_ROUNDING: [i32; 8] = [65536, 3597, 2260, 1203, 0, 120, 512, 512];

    for r in 0..8 {
        encoder_idct_row(
            &mut block[r * 8..r * 8 + 8],
            &COSINES[ROW_TABLE[r]],
            ROW_ROUNDING[r],
        );
    }
    for c in 0..8 {
        encoder_idct_col(block, c);
    }
}

#[inline]
fn encoder_idct_row(x: &mut [i16], t: &[i32; 7], rounding: i32) {
    let [c1, c2, c3, c4, c5, c6, c7] = *t;
    let v = [
        x[0] as i32,
        x[1] as i32,
        x[2] as i32,
        x[3] as i32,
        x[4] as i32,
        x[5] as i32,
        x[6] as i32,
        x[7] as i32,
    ];
    let k = c4.wrapping_mul(v[0]).wrapping_add(rounding);
    if (v[1] | v[2] | v[3] | v[4] | v[5] | v[6] | v[7]) == 0 {
        let a = k >> 11;
        if a != 0 {
            let val = a as i16;
            for slot in x.iter_mut() {
                *slot = val;
            }
        }
        return;
    }
    let a0 = k
        .wrapping_add(c2.wrapping_mul(v[2]))
        .wrapping_add(c4.wrapping_mul(v[4]))
        .wrapping_add(c6.wrapping_mul(v[6]));
    let a1 = k
        .wrapping_add(c6.wrapping_mul(v[2]))
        .wrapping_sub(c4.wrapping_mul(v[4]))
        .wrapping_sub(c2.wrapping_mul(v[6]));
    let a2 = k
        .wrapping_sub(c6.wrapping_mul(v[2]))
        .wrapping_sub(c4.wrapping_mul(v[4]))
        .wrapping_add(c2.wrapping_mul(v[6]));
    let a3 = k
        .wrapping_sub(c2.wrapping_mul(v[2]))
        .wrapping_add(c4.wrapping_mul(v[4]))
        .wrapping_sub(c6.wrapping_mul(v[6]));
    let b0 = c1
        .wrapping_mul(v[1])
        .wrapping_add(c3.wrapping_mul(v[3]))
        .wrapping_add(c5.wrapping_mul(v[5]))
        .wrapping_add(c7.wrapping_mul(v[7]));
    let b1 = c3
        .wrapping_mul(v[1])
        .wrapping_sub(c7.wrapping_mul(v[3]))
        .wrapping_sub(c1.wrapping_mul(v[5]))
        .wrapping_sub(c5.wrapping_mul(v[7]));
    let b2 = c5
        .wrapping_mul(v[1])
        .wrapping_sub(c1.wrapping_mul(v[3]))
        .wrapping_add(c7.wrapping_mul(v[5]))
        .wrapping_add(c3.wrapping_mul(v[7]));
    let b3 = c7
        .wrapping_mul(v[1])
        .wrapping_sub(c5.wrapping_mul(v[3]))
        .wrapping_add(c3.wrapping_mul(v[5]))
        .wrapping_sub(c1.wrapping_mul(v[7]));
    let out = [
        a0.wrapping_add(b0),
        a1.wrapping_add(b1),
        a2.wrapping_add(b2),
        a3.wrapping_add(b3),
        a3.wrapping_sub(b3),
        a2.wrapping_sub(b2),
        a1.wrapping_sub(b1),
        a0.wrapping_sub(b0),
    ];
    for (i, &val) in out.iter().enumerate() {
        x[i] = (val >> 11) as i16;
    }
}

#[inline]
fn encoder_idct_col(p: &mut [i16; 64], col: usize) {
    const TAN1: i32 = 0x32EC;
    const TAN2: i32 = 0x6A0A;
    const TAN3: i32 = 0xAB0E;
    const SQRT2: i32 = 0x5A82;
    #[inline]
    fn mult(c: i32, x: i32) -> i32 {
        c.wrapping_mul(x) >> 16
    }
    let v = |r: usize| p[r * 8 + col] as i32;
    let mut m0 = mult(TAN1, v(7)).wrapping_add(v(1));
    let mut m1 = mult(TAN1, v(1)).wrapping_sub(v(7));
    let m2 = mult(TAN3, v(5)).wrapping_add(v(3));
    let m3 = mult(TAN3, v(3)).wrapping_sub(v(5));
    let m7 = m0.wrapping_add(m2);
    let m4 = m1.wrapping_sub(m3);
    m0 = m0.wrapping_sub(m2);
    m1 = m1.wrapping_add(m3);
    let m6 = 2i32.wrapping_mul(mult(SQRT2, m0.wrapping_add(m1)));
    let m5 = 2i32.wrapping_mul(mult(SQRT2, m0.wrapping_sub(m1)));
    let e3 = mult(TAN2, v(6)).wrapping_add(v(2));
    let e2 = mult(TAN2, v(2)).wrapping_sub(v(6));
    let s0 = v(0).wrapping_add(v(4));
    let s1 = v(0).wrapping_sub(v(4));
    let a0 = s0.wrapping_add(e3);
    let a3 = s0.wrapping_sub(e3);
    let a1 = s1.wrapping_add(e2);
    let a2 = s1.wrapping_sub(e2);
    let out = [
        a0.wrapping_add(m7),
        a1.wrapping_add(m6),
        a2.wrapping_add(m5),
        a3.wrapping_add(m4),
        a3.wrapping_sub(m4),
        a2.wrapping_sub(m5),
        a1.wrapping_sub(m6),
        a0.wrapping_sub(m7),
    ];
    for (r, &val) in out.iter().enumerate() {
        p[r * 8 + col] = (val >> 6) as i16;
    }
}

/// Half-sample motion compensation kernel wrapper.
///
/// # Safety
/// `src` and `dst` must point to valid buffers covering `w x h` (plus `1` sample right/below in
/// `src` when `dx`/`dy` are non-zero) with strides `src_stride` and `dst_stride`.
#[inline]
#[allow(clippy::too_many_arguments)]
pub unsafe fn half_pel(
    src: *const u8,
    src_stride: isize,
    dst: *mut u8,
    dst_stride: isize,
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
            src_stride,
            dst,
            dst_stride,
            w,
            h,
            dx,
            dy,
            rounding,
            if average { 1 } else { 0 },
        );
    }
}

/// Quarter-sample luma motion compensation kernel wrapper.
///
/// # Safety
/// `src` and `dst` must point to valid buffers covering `width x height` (plus filter border in
/// `src`) with strides `src_stride` and `dst_stride`.
#[inline]
#[allow(clippy::too_many_arguments)]
pub unsafe fn quarter_pel(
    src: *const u8,
    src_stride: isize,
    dst: *mut u8,
    dst_stride: isize,
    width: i32,
    height: i32,
    qx: i32,
    qy: i32,
    rounding: i32,
    average: bool,
) {
    if qx == 0 && qy == 0 {
        unsafe {
            dovo_m4v_halfpel(
                src,
                src_stride,
                dst,
                dst_stride,
                width,
                height,
                0,
                0,
                0,
                if average { 1 } else { 0 },
            );
        }
        return;
    }
    unsafe {
        dovo_m4v_qpel(
            src,
            src_stride,
            dst,
            dst_stride,
            width,
            height,
            qx,
            qy,
            rounding,
            if average { 1 } else { 0 },
        );
    }
}

/// One-point GMC bilinear interpolation kernel wrapper.
///
/// # Safety
/// `src` and `dst` must point to valid buffers covering `(w + 1) x (h + 1)` in `src` and `w x h`
/// in `dst` with strides `src_stride` and `dst_stride`.
#[inline]
#[allow(clippy::too_many_arguments)]
pub unsafe fn bilinear(
    src: *const u8,
    src_stride: isize,
    dst: *mut u8,
    dst_stride: isize,
    w: i32,
    h: i32,
    fx: i32,
    fy: i32,
    shift: i32,
    rounding: i32,
) {
    unsafe {
        dovo_m4v_bilinear(
            src, src_stride, dst, dst_stride, w, h, fx, fy, shift, rounding,
        );
    }
}
