use crate::kernels::{
    dovo_vc1_add_constant, dovo_vc1_add_residual, dovo_vc1_itx4x4, dovo_vc1_itx4x8,
    dovo_vc1_itx8x4, dovo_vc1_itx8x8, dovo_vc1_legacy_add8x8, dovo_vc1_legacy_itx8x8,
    dovo_vc1_put,
};

pub struct Vc1Transform;

impl Vc1Transform {
    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse8x8(block: *mut i16) {
        unsafe {
            dovo_vc1_itx8x8(block);
        }
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse8x4(block: *mut i16) {
        unsafe {
            dovo_vc1_itx8x4(block);
        }
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse4x8(block: *mut i16) {
        unsafe {
            dovo_vc1_itx4x8(block);
        }
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse4x4(block: *mut i16) {
        unsafe {
            dovo_vc1_itx4x4(block);
        }
    }

    #[inline]
    pub const fn dc8x8(dc: i32) -> i32 {
        (3i32.wrapping_mul((3i32.wrapping_mul(dc).wrapping_add(1)) >> 1).wrapping_add(16)) >> 5
    }

    #[inline]
    pub const fn dc8x4(dc: i32) -> i32 {
        (17i32.wrapping_mul((3i32.wrapping_mul(dc).wrapping_add(1)) >> 1).wrapping_add(64)) >> 7
    }

    #[inline]
    pub const fn dc4x8(dc: i32) -> i32 {
        (12i32.wrapping_mul((17i32.wrapping_mul(dc).wrapping_add(4)) >> 3).wrapping_add(64)) >> 7
    }

    #[inline]
    pub const fn dc4x4(dc: i32) -> i32 {
        (17i32.wrapping_mul((17i32.wrapping_mul(dc).wrapping_add(4)) >> 3).wrapping_add(64)) >> 7
    }

    /// # Safety
    /// Caller must ensure `block` and `dst` are valid for `w × h` residual addition at `stride`.
    #[inline]
    pub unsafe fn add(block: *const i16, dst: *mut u8, stride: usize, w: i32, h: i32) {
        unsafe {
            dovo_vc1_add_residual(block, dst, stride as isize, w, h);
        }
    }

    /// # Safety
    /// Caller must ensure `dst` is valid for `w × h` bytes at `stride`.
    #[inline]
    pub unsafe fn add_constant(value: i32, dst: *mut u8, stride: usize, w: i32, h: i32) {
        unsafe {
            dovo_vc1_add_constant(value, dst, stride as isize, w, h);
        }
    }

    /// # Safety
    /// Caller must ensure `block` and `dst` are valid for an 8x8 block at `block_stride` and `stride`.
    #[inline]
    pub unsafe fn put(
        block: *const i16,
        block_stride: usize,
        dst: *mut u8,
        stride: usize,
        bias: i32,
    ) {
        unsafe {
            dovo_vc1_put(block, block_stride as isize, dst, stride as isize, bias);
        }
    }
}

/// Legacy inverse transforms for Main profile streams coded with RES_FASTTX = 0.
pub struct Vc1LegacyTransform;

impl Vc1LegacyTransform {
    const W1: i32 = 22725;
    const W2: i32 = 21407;
    const W3: i32 = 19266;
    const W4: i32 = 16383;
    const W5: i32 = 12873;
    const W6: i32 = 8867;
    const W7: i32 = 4520;
    const C1: i32 = 3784;
    const C2: i32 = 1567;
    const C3: i32 = 2896;
    const R1: i32 = 30274;
    const R2: i32 = 12540;
    const R3: i32 = 23170;

    #[inline]
    unsafe fn row8(r: *mut i16) {
        unsafe {
            if *r.add(1) == 0
                && *r.add(2) == 0
                && *r.add(3) == 0
                && *r.add(4) == 0
                && *r.add(5) == 0
                && *r.add(6) == 0
                && *r.add(7) == 0
            {
                let dc = ((*r as i32) << 3) as i16;
                for i in 0..8 {
                    *r.add(i) = dc;
                }
                return;
            }
            let s0 = *r as i32;
            let s1 = *r.add(1) as i32;
            let s2 = *r.add(2) as i32;
            let s3 = *r.add(3) as i32;
            let s4 = *r.add(4) as i32;
            let s5 = *r.add(5) as i32;
            let s6 = *r.add(6) as i32;
            let s7 = *r.add(7) as i32;
            let base = Self::W4.wrapping_mul(s0).wrapping_add(1 << 10);
            let a0 = base
                .wrapping_add(Self::W2.wrapping_mul(s2))
                .wrapping_add(Self::W4.wrapping_mul(s4))
                .wrapping_add(Self::W6.wrapping_mul(s6));
            let a1 = base
                .wrapping_add(Self::W6.wrapping_mul(s2))
                .wrapping_sub(Self::W4.wrapping_mul(s4))
                .wrapping_sub(Self::W2.wrapping_mul(s6));
            let a2 = base
                .wrapping_sub(Self::W6.wrapping_mul(s2))
                .wrapping_sub(Self::W4.wrapping_mul(s4))
                .wrapping_add(Self::W2.wrapping_mul(s6));
            let a3 = base
                .wrapping_sub(Self::W2.wrapping_mul(s2))
                .wrapping_add(Self::W4.wrapping_mul(s4))
                .wrapping_sub(Self::W6.wrapping_mul(s6));
            let b0 = Self::W1
                .wrapping_mul(s1)
                .wrapping_add(Self::W3.wrapping_mul(s3))
                .wrapping_add(Self::W5.wrapping_mul(s5))
                .wrapping_add(Self::W7.wrapping_mul(s7));
            let b1 = Self::W3
                .wrapping_mul(s1)
                .wrapping_sub(Self::W7.wrapping_mul(s3))
                .wrapping_sub(Self::W1.wrapping_mul(s5))
                .wrapping_sub(Self::W5.wrapping_mul(s7));
            let b2 = Self::W5
                .wrapping_mul(s1)
                .wrapping_sub(Self::W1.wrapping_mul(s3))
                .wrapping_add(Self::W7.wrapping_mul(s5))
                .wrapping_add(Self::W3.wrapping_mul(s7));
            let b3 = Self::W7
                .wrapping_mul(s1)
                .wrapping_sub(Self::W5.wrapping_mul(s3))
                .wrapping_add(Self::W3.wrapping_mul(s5))
                .wrapping_sub(Self::W1.wrapping_mul(s7));
            *r = (a0.wrapping_add(b0) >> 11) as i16;
            *r.add(7) = (a0.wrapping_sub(b0) >> 11) as i16;
            *r.add(1) = (a1.wrapping_add(b1) >> 11) as i16;
            *r.add(6) = (a1.wrapping_sub(b1) >> 11) as i16;
            *r.add(2) = (a2.wrapping_add(b2) >> 11) as i16;
            *r.add(5) = (a2.wrapping_sub(b2) >> 11) as i16;
            *r.add(3) = (a3.wrapping_add(b3) >> 11) as i16;
            *r.add(4) = (a3.wrapping_sub(b3) >> 11) as i16;
        }
    }

    #[inline]
    unsafe fn column8(c: *const i16) -> [i32; 8] {
        unsafe {
            let s0 = *c as i32;
            let s1 = *c.add(8) as i32;
            let s2 = *c.add(16) as i32;
            let s3 = *c.add(24) as i32;
            let s4 = *c.add(32) as i32;
            let s5 = *c.add(40) as i32;
            let s6 = *c.add(48) as i32;
            let s7 = *c.add(56) as i32;
            let base = Self::W4.wrapping_mul(s0.wrapping_add(32));
            let a0 = base
                .wrapping_add(Self::W2.wrapping_mul(s2))
                .wrapping_add(Self::W4.wrapping_mul(s4))
                .wrapping_add(Self::W6.wrapping_mul(s6));
            let a1 = base
                .wrapping_add(Self::W6.wrapping_mul(s2))
                .wrapping_sub(Self::W4.wrapping_mul(s4))
                .wrapping_sub(Self::W2.wrapping_mul(s6));
            let a2 = base
                .wrapping_sub(Self::W6.wrapping_mul(s2))
                .wrapping_sub(Self::W4.wrapping_mul(s4))
                .wrapping_add(Self::W2.wrapping_mul(s6));
            let a3 = base
                .wrapping_sub(Self::W2.wrapping_mul(s2))
                .wrapping_add(Self::W4.wrapping_mul(s4))
                .wrapping_sub(Self::W6.wrapping_mul(s6));
            let b0 = Self::W1
                .wrapping_mul(s1)
                .wrapping_add(Self::W3.wrapping_mul(s3))
                .wrapping_add(Self::W5.wrapping_mul(s5))
                .wrapping_add(Self::W7.wrapping_mul(s7));
            let b1 = Self::W3
                .wrapping_mul(s1)
                .wrapping_sub(Self::W7.wrapping_mul(s3))
                .wrapping_sub(Self::W1.wrapping_mul(s5))
                .wrapping_sub(Self::W5.wrapping_mul(s7));
            let b2 = Self::W5
                .wrapping_mul(s1)
                .wrapping_sub(Self::W1.wrapping_mul(s3))
                .wrapping_add(Self::W7.wrapping_mul(s5))
                .wrapping_add(Self::W3.wrapping_mul(s7));
            let b3 = Self::W7
                .wrapping_mul(s1)
                .wrapping_sub(Self::W5.wrapping_mul(s3))
                .wrapping_add(Self::W3.wrapping_mul(s5))
                .wrapping_sub(Self::W1.wrapping_mul(s7));
            [
                a0.wrapping_add(b0) >> 20,
                a1.wrapping_add(b1) >> 20,
                a2.wrapping_add(b2) >> 20,
                a3.wrapping_add(b3) >> 20,
                a3.wrapping_sub(b3) >> 20,
                a2.wrapping_sub(b2) >> 20,
                a1.wrapping_sub(b1) >> 20,
                a0.wrapping_sub(b0) >> 20,
            ]
        }
    }

    #[inline]
    unsafe fn row4(r: *mut i16) {
        unsafe {
            let a0 = *r as i32;
            let a1 = *r.add(1) as i32;
            let a2 = *r.add(2) as i32;
            let a3 = *r.add(3) as i32;
            let e0 = (a0.wrapping_add(a2))
                .wrapping_mul(Self::R3)
                .wrapping_add(1 << 10);
            let e2 = (a0.wrapping_sub(a2))
                .wrapping_mul(Self::R3)
                .wrapping_add(1 << 10);
            let o1 = a1
                .wrapping_mul(Self::R1)
                .wrapping_add(a3.wrapping_mul(Self::R2));
            let o3 = a1
                .wrapping_mul(Self::R2)
                .wrapping_sub(a3.wrapping_mul(Self::R1));
            *r = (e0.wrapping_add(o1) >> 11) as i16;
            *r.add(1) = (e2.wrapping_add(o3) >> 11) as i16;
            *r.add(2) = (e2.wrapping_sub(o3) >> 11) as i16;
            *r.add(3) = (e0.wrapping_sub(o1) >> 11) as i16;
        }
    }

    #[inline]
    unsafe fn column4(c: *const i16) -> [i32; 4] {
        unsafe {
            let a0 = *c as i32;
            let a1 = *c.add(8) as i32;
            let a2 = *c.add(16) as i32;
            let a3 = *c.add(24) as i32;
            let e0 = (a0.wrapping_add(a2))
                .wrapping_mul(Self::C3)
                .wrapping_add(1 << 16);
            let e2 = (a0.wrapping_sub(a2))
                .wrapping_mul(Self::C3)
                .wrapping_add(1 << 16);
            let o1 = a1
                .wrapping_mul(Self::C1)
                .wrapping_add(a3.wrapping_mul(Self::C2));
            let o3 = a1
                .wrapping_mul(Self::C2)
                .wrapping_sub(a3.wrapping_mul(Self::C1));
            [
                e0.wrapping_add(o1) >> 17,
                e2.wrapping_add(o3) >> 17,
                e2.wrapping_sub(o3) >> 17,
                e0.wrapping_sub(o1) >> 17,
            ]
        }
    }

    #[inline]
    unsafe fn add_column(v: &[i32], dst: *mut u8, stride: usize) {
        for (i, &val) in v.iter().enumerate() {
            unsafe {
                let p = dst.add(i * stride);
                *p = ((*p as i32).wrapping_add(val)).clamp(0, 255) as u8;
            }
        }
    }

    /// # Safety
    /// Caller must ensure `block` points to 64 `i16` values.
    #[inline]
    pub unsafe fn inverse8x8(block: *mut i16) {
        unsafe {
            dovo_vc1_legacy_itx8x8(block);
        }
    }

    /// # Safety
    /// Caller must ensure `block` and `dst` are valid for `w × h` residual addition at `stride`.
    pub unsafe fn add(block: *mut i16, dst: *mut u8, stride: usize, w: i32, h: i32) {
        unsafe {
            if w == 8 && h == 8 {
                dovo_vc1_legacy_add8x8(block, dst, stride as isize);
                return;
            }
            match (w, h) {
                (8, 4) => {
                    for r in 0..4 {
                        Self::row8(block.add(r * 8));
                    }
                    for c in 0..8 {
                        let v = Self::column4(block.add(c));
                        Self::add_column(&v, dst.add(c), stride);
                    }
                }
                (4, 8) => {
                    for r in 0..8 {
                        Self::row4(block.add(r * 8));
                    }
                    for c in 0..4 {
                        let v = Self::column8(block.add(c));
                        Self::add_column(&v, dst.add(c), stride);
                    }
                }
                _ => {
                    for r in 0..4 {
                        Self::row4(block.add(r * 8));
                    }
                    for c in 0..4 {
                        let v = Self::column4(block.add(c));
                        Self::add_column(&v, dst.add(c), stride);
                    }
                }
            }
        }
    }
}
