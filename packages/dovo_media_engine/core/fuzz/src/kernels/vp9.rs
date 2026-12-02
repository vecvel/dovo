//! `kernel_vp9_itx` and `kernel_vp9_filter`: the VP9 kernels against twins written from the VP9
//! bitstream specification: the inverse DCT / ADST / WHT and the 2D inverse transform (8.7), the
//! loop filter's sample filters (8.8.5) and the inter prediction filters (8.5.2.4), for 8-bit
//! samples and 10/12-bit ones in 16-bit words.
//!
//! The 8-bit transform works in wrapping 32-bit arithmetic and the high-depth one in 64-bit, as
//! the kernels promise, so coefficients take any 32-bit value (conformant streams keep them to
//! 8 + BitDepth bits, where wrapping never happens). Loop filter limits: limit 0-63, blimit
//! 0-255, thresh 0-63. Filter taps: the decoder's sub-pixel kernels, or any 16-bit taps.

use dovo_core::decoders::video::vpx::vp9::tables::SUBPEL_FILTERS;
use dovo_core::kernels as k;

use super::{same, Input, Margin, Plane};

// MARK: - 1D transforms (8.7.1)

/// The transform arithmetic: wrapping at 32 bits (8-bit video) or 64 bits (10/12-bit).
#[derive(Clone, Copy)]
struct Ar {
    narrow: bool,
}

impl Ar {
    fn w(self, v: i64) -> i64 {
        if self.narrow { v as i32 as i64 } else { v }
    }
    fn add(self, a: i64, b: i64) -> i64 {
        self.w(a.wrapping_add(b))
    }
    fn sub(self, a: i64, b: i64) -> i64 {
        self.w(a.wrapping_sub(b))
    }
    fn mul(self, a: i64, b: i64) -> i64 {
        self.w(a.wrapping_mul(b))
    }
    fn round2(self, v: i64, n: u32) -> i64 {
        self.add(v, 1 << (n - 1)) >> n
    }
}

const COS64: [i64; 33] = [
    16384, 16364, 16305, 16207, 16069, 15893, 15679, 15426, 15137, 14811, 14449, 14053, 13623, 13160, 12665, 12140,
    11585, 11003, 10394, 9760, 9102, 8423, 7723, 7005, 6270, 5520, 4756, 3981, 3196, 2404, 1606, 804, 0,
];

fn cos64(angle: i64) -> i64 {
    let a = (angle & 127) as usize;
    match a {
        0..=32 => COS64[a],
        33..=64 => -COS64[64 - a],
        65..=96 => -COS64[a - 64],
        _ => COS64[128 - a],
    }
}

fn sin64(angle: i64) -> i64 {
    cos64(angle - 32)
}

fn brev(bits: u32, x: usize) -> usize {
    (0..bits).fold(0, |t, i| t | (((x >> i) & 1) << (bits - 1 - i)))
}

struct Tx {
    t: [i64; 32],
    s: [i64; 32],
    ar: Ar,
}

impl Tx {
    /// B(a, b, angle, flip): rotation by angle, rounded by 14 bits; flip exchanges the results.
    fn b(&mut self, a: usize, b: usize, angle: i64, flip: bool) {
        let ar = self.ar;
        let x = ar.sub(ar.mul(self.t[a], cos64(angle)), ar.mul(self.t[b], sin64(angle)));
        let y = ar.add(ar.mul(self.t[a], sin64(angle)), ar.mul(self.t[b], cos64(angle)));
        self.t[a] = ar.round2(x, 14);
        self.t[b] = ar.round2(y, 14);
        if flip {
            self.t.swap(a, b);
        }
    }
    /// H(a, b, flip): sum and difference (H(a, b, 1) is H(b, a, 0)).
    fn h(&mut self, a: usize, b: usize, flip: bool) {
        let (a, b) = if flip { (b, a) } else { (a, b) };
        let (x, y) = (self.t[a], self.t[b]);
        self.t[a] = self.ar.add(x, y);
        self.t[b] = self.ar.sub(x, y);
    }
    /// SB: the rotation into the higher-precision S, unrounded.
    fn sb(&mut self, a: usize, b: usize, angle: i64, flip: bool) {
        let ar = self.ar;
        self.s[a] = ar.sub(ar.mul(self.t[a], cos64(angle)), ar.mul(self.t[b], sin64(angle)));
        self.s[b] = ar.add(ar.mul(self.t[a], sin64(angle)), ar.mul(self.t[b], cos64(angle)));
        if flip {
            self.s.swap(a, b);
        }
    }
    /// SH: sum and difference of S, rounded back into T.
    fn sh(&mut self, a: usize, b: usize) {
        let ar = self.ar;
        let (x, y) = (self.s[a], self.s[b]);
        self.t[a] = ar.round2(ar.add(x, y), 14);
        self.t[b] = ar.round2(ar.sub(x, y), 14);
    }

    /// The inverse DCT (8.7.1.2 permutation, then 8.7.1.3) of length 2^n.
    fn idct(&mut self, n: u32) {
        let copy = self.t;
        for i in 0..1usize << n {
            self.t[i] = copy[brev(n, i)];
        }
        self.idct_permuted(n);
    }

    fn idct_permuted(&mut self, n: u32) {
        let n0 = 1usize << n;
        let n1 = n0 >> 1;
        let n2 = n0 >> 2;
        let n3 = n0 >> 3;
        let ni = n as usize;
        if n == 2 {
            self.b(0, 1, 16, true);
        } else {
            self.idct_permuted(n - 1);
        }
        for i in 0..n2 {
            self.b(n1 + i, n0 - 1 - i, 32 - brev(5, n1 + i) as i64, false);
        }
        if n >= 3 {
            for i in 0..n3 {
                for j in 0..2 {
                    self.h(n1 + 4 * i + 2 * j, n1 + 1 + 4 * i + 2 * j, j == 1);
                }
            }
        }
        if n == 5 {
            for i in 0..2 {
                for j in 0..2 {
                    self.b(n0 - ni + 3 - n2 * j - 4 * i, n1 + ni - 4 + n2 * j + 4 * i, 28 - 16 * i as i64 + 56 * j as i64, true);
                }
            }
            for i in 0..2 {
                for j in 0..4 {
                    self.h(n1 + n3 * j + i, n1 + n2 - 5 + n3 * j - i, j & 1 == 1);
                }
            }
        }
        if n >= 4 {
            for i in 0..=(n == 5) as usize {
                for j in 0..2 {
                    self.b(n0 - ni + 2 - i - n2 * j, n1 + ni - 3 + i + n2 * j, 24 + 48 * j as i64, true);
                }
            }
            for i in 0..2 * ni - 6 {
                for j in 0..2 {
                    self.h(n1 + n2 * j + i, n1 + n2 - 1 + n2 * j - i, j & 1 == 1);
                }
            }
        }
        if n >= 3 {
            for i in 0..n3 {
                self.b(n0 - n3 - 1 - i, n1 + n3 + i, 16, true);
            }
        }
        for i in 0..n1 {
            self.h(i, n0 - 1 - i, false);
        }
    }

    /// The inverse ADST (8.7.1.6-8.7.1.9) of length 2^n, n = 2, 3 or 4.
    fn iadst(&mut self, n: u32) {
        let ar = self.ar;
        if n == 2 {
            let t = self.t;
            let (s1, s2, s3, s4) = (5283, 9929, 13377, 15212);
            let s0 = ar.mul(s1, t[0]);
            let s1_ = ar.mul(s2, t[0]);
            let s2_ = ar.mul(s3, t[1]);
            let s3_ = ar.mul(s4, t[2]);
            let s4_ = ar.mul(s1, t[2]);
            let s5 = ar.mul(s2, t[3]);
            let s6 = ar.mul(s4, t[3]);
            let v = ar.add(ar.sub(t[0], t[2]), t[3]);
            let s7 = ar.mul(s3, v);
            let x0 = ar.add(ar.add(s0, s3_), s5);
            let x1 = ar.sub(ar.sub(s1_, s4_), s6);
            let (x2, x3) = (s7, s2_);
            self.t[0] = ar.round2(ar.add(x0, x3), 14);
            self.t[1] = ar.round2(ar.add(x1, x3), 14);
            self.t[2] = ar.round2(x2, 14);
            self.t[3] = ar.round2(ar.sub(ar.add(x0, x1), x3), 14);
            return;
        }
        let n0 = 1usize << n;
        let n1 = n0 >> 1;
        let copy = self.t;
        for i in 0..n1 {
            self.t[2 * i] = copy[n0 - 1 - 2 * i];
            self.t[2 * i + 1] = copy[2 * i];
        }
        if n == 3 {
            for i in 0..4 {
                self.sb(2 * i, 1 + 2 * i, 30 - 8 * i as i64, true);
            }
            for i in 0..4 {
                self.sh(i, 4 + i);
            }
            for i in 0..2 {
                self.sb(4 + 3 * i, 5 + i, 24 - 16 * i as i64, true);
            }
            for i in 0..2 {
                self.sh(4 + i, 6 + i);
            }
            for i in 0..2 {
                self.h(i, 2 + i, false);
            }
            for i in 0..2 {
                self.b(2 + 4 * i, 3 + 4 * i, 16, true);
            }
            let copy = self.t;
            for a in 0..2 {
                for b in 0..2 {
                    for c in 0..2 {
                        self.t[4 * a + 2 * b + c] = copy[4 * (c ^ b) + 2 * (b ^ a) + a];
                    }
                }
            }
            for i in 0..4 {
                self.t[1 + 2 * i] = ar.sub(0, self.t[1 + 2 * i]);
            }
        } else {
            for i in 0..8 {
                self.sb(2 * i, 1 + 2 * i, 31 - 4 * i as i64, true);
            }
            for i in 0..8 {
                self.sh(i, 8 + i);
            }
            for i in 0..4 {
                self.sb(8 + 2 * i, 9 + 2 * i, 28 - 16 * i as i64, true);
            }
            for i in 0..4 {
                self.sh(8 + i, 12 + i);
            }
            for i in 0..4 {
                self.h(i, 4 + i, false);
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.sb(4 + 8 * i + 3 * j, 5 + 8 * i + j, 24 - 16 * j as i64, true);
                }
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.sh(4 + 8 * j + i, 6 + 8 * j + i);
                }
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.h(8 * j + i, 2 + 8 * j + i, false);
                }
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.b(2 + 4 * j + 8 * i, 3 + 4 * j + 8 * i, 48 + 64 * (i ^ j) as i64, false);
                }
            }
            let copy = self.t;
            for a in 0..2 {
                for b in 0..2 {
                    for c in 0..2 {
                        for d in 0..2 {
                            self.t[8 * a + 4 * b + 2 * c + d] = copy[8 * (d ^ c) + 4 * (c ^ b) + 2 * (b ^ a) + a];
                        }
                    }
                }
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.t[1 + 12 * j + 2 * i] = ar.sub(0, self.t[1 + 12 * j + 2 * i]);
                }
            }
        }
    }
}

/// The 2D inverse transform (8.7.2) of the column-major coefficients: residuals by row.
fn inverse_2d(coef_t: &[i32], log2: u32, row_adst: bool, col_adst: bool, narrow: bool) -> Vec<i64> {
    let n = 1usize << log2;
    let ar = Ar { narrow };
    let mut d = vec![0i64; n * n];
    let mut tx = Tx { t: [0; 32], s: [0; 32], ar };
    for i in 0..n {
        for j in 0..n {
            tx.t[j] = coef_t[j * n + i] as i64;
        }
        if row_adst { tx.iadst(log2) } else { tx.idct(log2) }
        d[i * n..i * n + n].copy_from_slice(&tx.t[..n]);
    }
    let shift = (log2 + 2).min(6);
    for j in 0..n {
        for i in 0..n {
            tx.t[i] = d[i * n + j];
        }
        if col_adst { tx.iadst(log2) } else { tx.idct(log2) }
        for i in 0..n {
            d[i * n + j] = ar.round2(tx.t[i], shift);
        }
    }
    d
}

/// The lossless 4x4 inverse WHT (8.7.1.10): rows with shift 2, then columns; residuals by row.
fn inverse_wht(coef_t: &[i32]) -> [i64; 16] {
    fn wht(t: [i64; 4], shift: u32) -> [i64; 4] {
        let (mut a, mut c, mut d, mut b) = (t[0] >> shift, t[1] >> shift, t[2] >> shift, t[3] >> shift);
        a += c;
        d -= b;
        let e = (a - d) >> 1;
        b = e - b;
        c = e - c;
        a -= b;
        d += c;
        [a, b, c, d]
    }
    let mut m = [0i64; 16];
    for i in 0..4 {
        let r = wht(std::array::from_fn(|j| coef_t[j * 4 + i] as i64), 2);
        m[i * 4..i * 4 + 4].copy_from_slice(&r);
    }
    let mut out = [0i64; 16];
    for j in 0..4 {
        let c = wht(std::array::from_fn(|i| m[i * 4 + j]), 0);
        for i in 0..4 {
            out[i * 4 + j] = c[i];
        }
    }
    out
}

fn coefficients(input: &mut Input, n: usize, max_row: usize) -> Vec<i32> {
    let style = input.u8() % 4;
    let mut c = vec![0i32; n * n];
    for j in 0..n {
        for i in 0..=max_row {
            c[j * n + i] = match style {
                0 => input.range(-1024, 1024) as i32,
                1 => input.edgy(-(1 << 19), (1 << 19) - 1) as i32,
                2 if (i + j) % 5 != 0 => 0,
                _ => input.edgy(i32::MIN as i64, i32::MAX as i64) as i32,
            };
        }
    }
    c
}

pub fn check_itx(input: &mut Input) {
    let high = input.bool();
    let max_value: i32 = if high { input.pick(&[1023, 4095]) } else { 255 };
    match input.u8() % 3 {
        0 => {
            let tx_size = input.range(0, 3) as u32;
            let tx_type = input.range(0, 3) as i32;
            let log2 = tx_size + 2;
            let n = 1usize << log2;
            let max_row = input.range(0, n as i64 - 1) as usize;
            let coef = coefficients(input, n, max_row);
            let adst = log2 < 5;
            let d = inverse_2d(&coef, log2, adst && tx_type >= 2, adst && tx_type & 1 == 1, !high);
            if high {
                let mut p = Plane::new(input, n, n, Margin::NONE, |i| i.edgy(0, max_value as i64) as u16);
                let mut q = p.clone();
                unsafe {
                    k::dovo_vp9_itx_add_u16(coef.as_ptr(), tx_size as i32, tx_type, max_row as i32, p.ptr(), p.stride as isize, max_value)
                };
                add_residual_u16(&mut q, &d, n, max_value);
                same("vp9 itx u16", &p.data, &q.data);
            } else {
                let mut p = Plane::new(input, n, n, Margin::NONE, |i| i.edgy(0, 255) as u8);
                let mut q = p.clone();
                unsafe { k::dovo_vp9_itx_add_u8(coef.as_ptr(), tx_size as i32, tx_type, max_row as i32, p.ptr(), p.stride as isize) };
                for y in 0..n {
                    for x in 0..n {
                        let i = q.at(x as isize, y as isize);
                        q.data[i] = (q.data[i] as i32).wrapping_add(d[y * n + x] as i32).clamp(0, 255) as u8;
                    }
                }
                same(&format!("vp9 itx u8 size {tx_size} type {tx_type}"), &p.data, &q.data);
            }
        }
        1 => {
            let coef = coefficients(input, 4, 3);
            let d = inverse_wht(&coef);
            if high {
                let mut p = Plane::new(input, 4, 4, Margin::NONE, |i| i.edgy(0, max_value as i64) as u16);
                let mut q = p.clone();
                unsafe { k::dovo_vp9_iwht_add_u16(coef.as_ptr(), p.ptr(), p.stride as isize, max_value) };
                add_residual_u16(&mut q, &d, 4, max_value);
                same("vp9 iwht u16", &p.data, &q.data);
            } else {
                let mut p = Plane::new(input, 4, 4, Margin::NONE, |i| i.edgy(0, 255) as u8);
                let mut q = p.clone();
                unsafe { k::dovo_vp9_iwht_add_u8(coef.as_ptr(), p.ptr(), p.stride as isize) };
                for y in 0..4 {
                    for x in 0..4 {
                        let i = q.at(x, y);
                        q.data[i] = (q.data[i] as i64 + d[y as usize * 4 + x as usize]).clamp(0, 255) as u8;
                    }
                }
                same("vp9 iwht u8", &p.data, &q.data);
            }
        }
        _ => {
            let n = input.pick(&[4usize, 8, 16, 32]);
            let value = input.edgy(i32::MIN as i64, i32::MAX as i64) as i32;
            if high {
                let mut p = Plane::new(input, n, n, Margin::NONE, |i| i.edgy(0, max_value as i64) as u16);
                let mut q = p.clone();
                unsafe { k::dovo_vp9_add_dc_u16(p.ptr(), p.stride as isize, n as i32, value, max_value) };
                for v in q.data.iter_mut().enumerate().filter(|(i, _)| i % p.stride < n).map(|(_, v)| v) {
                    *v = (*v as i32).wrapping_add(value).clamp(0, max_value) as u16;
                }
                same("vp9 add dc u16", &p.data, &q.data);
            } else {
                let mut p = Plane::new(input, n, n, Margin::NONE, |i| i.edgy(0, 255) as u8);
                let mut q = p.clone();
                unsafe { k::dovo_vp9_add_dc_u8(p.ptr(), p.stride as isize, n as i32, value) };
                for v in q.data.iter_mut().enumerate().filter(|(i, _)| i % p.stride < n).map(|(_, v)| v) {
                    *v = (*v as i32).wrapping_add(value).clamp(0, 255) as u8;
                }
                same("vp9 add dc u8", &p.data, &q.data);
            }
        }
    }
}

fn add_residual_u16(q: &mut Plane<u16>, d: &[i64], n: usize, max_value: i32) {
    for y in 0..n {
        for x in 0..n {
            let i = q.at(x as isize, y as isize);
            q.data[i] = (q.data[i] as i64).wrapping_add(d[y * n + x]).clamp(0, max_value as i64) as u16;
        }
    }
}

// MARK: - Loop filter (8.8.5)

/// One position's samples s[-8..8] (index 8 is q0) filtered as the spec's filter process: the
/// filter mask, hev, flat and flat2 decisions, then the narrow filter or the 7- / 15-tap ones.
fn loop_filter_position(s: &mut [i32; 16], size: u32, limit: i32, blimit: i32, thresh: i32, bit_depth: u32) {
    let at = |s: &[i32; 16], k: isize| s[(8 + k) as usize];
    let shift = bit_depth - 8;
    let (p0, p1, p2, p3) = (at(s, -1), at(s, -2), at(s, -3), at(s, -4));
    let (q0, q1, q2, q3) = (at(s, 0), at(s, 1), at(s, 2), at(s, 3));
    let (t, l, b, one) = (thresh << shift, limit << shift, blimit << shift, 1 << shift);
    let hev = (p1 - p0).abs() > t || (q1 - q0).abs() > t;
    let mask = (p3 - p2).abs() <= l
        && (p2 - p1).abs() <= l
        && (p1 - p0).abs() <= l
        && (q1 - q0).abs() <= l
        && (q2 - q1).abs() <= l
        && (q3 - q2).abs() <= l
        && (p0 - q0).abs() * 2 + (p1 - q1).abs() / 2 <= b;
    if !mask {
        return;
    }
    let flat = size >= 1
        && [p1, p2, p3].iter().all(|&p| (p - p0).abs() <= one)
        && [q1, q2, q3].iter().all(|&q| (q - q0).abs() <= one);
    let flat2 = size == 2 && (4..8).all(|k| (at(s, -1 - k) - p0).abs() <= one && (at(s, k) - q0).abs() <= one);
    if size == 0 || !flat {
        // The narrow filter on signed samples.
        let (lo, hi) = (-(1 << (bit_depth - 1)), (1 << (bit_depth - 1)) - 1);
        let c = |v: i32| v.clamp(lo, hi);
        let off = 0x80 << shift;
        let (ps1, ps0, qs0, qs1) = (p1 - off, p0 - off, q0 - off, q1 - off);
        let f = if hev { c(ps1 - qs1) } else { 0 };
        let f = c(f + 3 * (qs0 - ps0));
        let f1 = c(f + 4) >> 3;
        let f2 = c(f + 3) >> 3;
        s[8] = c(qs0 - f1) + off;
        s[7] = c(ps0 + f2) + off;
        if !hev {
            let f3 = (f1 + 1) >> 1;
            s[9] = c(qs1 - f3) + off;
            s[6] = c(ps1 + f3) + off;
        }
        return;
    }
    let (n, log2) = if flat2 { (7isize, 4) } else { (3, 3) };
    let orig = *s;
    for i in -n..n {
        let mut sum = at(&orig, i);
        for j in -n..=n {
            sum += at(&orig, (i + j).clamp(-(n + 1), n));
        }
        s[(8 + i) as usize] = (sum + (1 << (log2 - 1))) >> log2;
    }
}

fn check_lf(input: &mut Input, high: bool) {
    let size = input.range(0, 2) as u32;
    let (limit, blimit, thresh) = (input.range(0, 63) as i32, input.range(0, 255) as i32, input.range(0, 63) as i32);
    let bit_depth: u32 = if high { input.pick(&[10, 12]) } else { 8 };
    let max = (1i64 << bit_depth) - 1;
    let vertical = input.bool();
    let reach = if size == 2 { 8 } else { 4 };
    let flat = input.bool();
    // Samples around a level, so the flat filters get their turn.
    let level = input.range(0, max);
    let sample = move |i: &mut Input| if flat { (level + i.range(-2, 2)).clamp(0, max) } else { i.edgy(0, max) };
    let (m, w, h) = if vertical {
        (Margin { left: reach, ..Margin::NONE }, reach, 4)
    } else {
        (Margin { top: reach, ..Margin::NONE }, 4, reach)
    };
    let p = Plane::new(input, w, h, m, sample);
    let (across, along) = if vertical { (1isize, p.stride as isize) } else { (p.stride as isize, 1) };
    let mut twin = p.clone();
    for r in 0..4 {
        let ix = |k: isize| (twin.origin as isize + r * along + k * across) as usize;
        let mut s = [0i32; 16];
        for k in -(reach as isize)..reach as isize {
            s[(8 + k) as usize] = twin.data[ix(k)] as i32;
        }
        loop_filter_position(&mut s, size, limit, blimit, thresh, bit_depth);
        for k in -(reach as isize)..reach as isize {
            let i = ix(k);
            twin.data[i] = s[(8 + k) as usize] as i64;
        }
    }
    if high {
        let mut c: Plane<u16> = Plane { data: p.data.iter().map(|&v| v as u16).collect(), origin: p.origin, stride: p.stride };
        unsafe { k::dovo_vp9_lf_edge_u16(c.ptr(), across, along, size as i32, limit, blimit, thresh, bit_depth as i32) };
        let t: Vec<u16> = twin.data.iter().map(|&v| v as u16).collect();
        same("vp9 loop filter u16", &c.data, &t);
    } else {
        let mut c: Plane<u8> = Plane { data: p.data.iter().map(|&v| v as u8).collect(), origin: p.origin, stride: p.stride };
        unsafe { k::dovo_vp9_lf_edge_u8(c.ptr(), across, along, size as i32, limit, blimit, thresh) };
        let t: Vec<u8> = twin.data.iter().map(|&v| v as u8).collect();
        same("vp9 loop filter u8", &c.data, &t);
    }
}

// MARK: - Inter prediction filters (8.5.2.4)

fn taps(input: &mut Input, count: usize) -> Vec<i16> {
    if !input.one_in(4) {
        let kind = input.range(0, 3) as usize;
        let start = if count == 8 { kind * 128 + input.range(0, 15) as usize * 8 } else { kind * 128 };
        SUBPEL_FILTERS[start..start + count].to_vec()
    } else {
        (0..count).map(|_| input.edgy(i16::MIN as i64, i16::MAX as i64) as i16).collect()
    }
}

fn filter8(k: &[i16], x: impl Fn(usize) -> i64, max: i64) -> i64 {
    let acc: i64 = (0..8).map(|t| k[t] as i64 * x(t)).sum();
    ((acc + 64) >> 7).clamp(0, max)
}

pub fn check_filter(input: &mut Input) {
    let high = input.bool();
    let max: i64 = if high { input.pick(&[1023, 4095]) } else { 255 };
    match input.u8() % 4 {
        0 => check_lf(input, high),
        1 => {
            let (w, h) = (4 * input.range(1, 16) as usize, input.range(1, 64) as usize);
            let horizontal = input.bool();
            let kv = taps(input, 8);
            let m = if horizontal { Margin { right: 7, ..Margin::NONE } } else { Margin { bottom: 7, ..Margin::NONE } };
            let src = Plane::new(input, w, h, m, |i| i.edgy(0, max));
            let tap = if horizontal { 1 } else { src.stride as isize };
            let mut dst = Plane::new(input, w, h, Margin::NONE, |i| i.edgy(0, max));
            let mut twin = dst.clone();
            for r in 0..h {
                for c in 0..w {
                    let x = |t: usize| src.data[src.at(c as isize, r as isize) + t * tap as usize];
                    let i = twin.at(c as isize, r as isize);
                    twin.data[i] = filter8(&kv, x, max);
                }
            }
            if high {
                let s: Vec<u16> = src.data.iter().map(|&v| v as u16).collect();
                let mut d: Vec<u16> = dst.data.iter().map(|&v| v as u16).collect();
                unsafe {
                    k::dovo_vp9_mc8_u16(s.as_ptr().add(src.origin), tap, src.stride as isize, d.as_mut_ptr().add(dst.origin), dst.stride as isize, w as i32, h as i32, kv.as_ptr(), max as i32)
                };
                same("vp9 mc8 u16", &d, &twin.data.iter().map(|&v| v as u16).collect::<Vec<_>>());
            } else {
                let s: Vec<u8> = src.data.iter().map(|&v| v as u8).collect();
                let mut d: Vec<u8> = dst.data.iter().map(|&v| v as u8).collect();
                unsafe {
                    k::dovo_vp9_mc8_u8(s.as_ptr().add(src.origin), tap, src.stride as isize, d.as_mut_ptr().add(dst.origin), dst.stride as isize, w as i32, h as i32, kv.as_ptr())
                };
                same("vp9 mc8 u8", &d, &twin.data.iter().map(|&v| v as u8).collect::<Vec<_>>());
            }
            let _ = dst.ptr();
        }
        2 => {
            let w = input.range(1, 64) as usize;
            // The first tap of the first output is sample 0: startX / 16 = 3.
            let start_x = 48 + input.range(0, 15) as i32;
            let step_x = input.range(1, 80) as i32;
            let kernels = taps(input, 128);
            let last = ((start_x + step_x * (w as i32 - 1)) >> 4) as usize + 4;
            let s: Vec<i64> = (0..=last).map(|_| input.edgy(0, max)).collect();
            let twin: Vec<i64> = (0..w)
                .map(|c| {
                    let p = start_x + step_x * c as i32;
                    let base = (p >> 4) as usize - 3;
                    let kv = &kernels[(p & 15) as usize * 8..][..8];
                    filter8(kv, |t| s[base + t], max)
                })
                .collect();
            if high {
                let s16: Vec<u16> = s.iter().map(|&v| v as u16).collect();
                let mut out = vec![0u16; w];
                unsafe { k::dovo_vp9_scaled_row_u16(s16.as_ptr(), start_x, step_x, w as i32, kernels.as_ptr(), out.as_mut_ptr(), max as i32) };
                same("vp9 scaled row u16", &out, &twin.iter().map(|&v| v as u16).collect::<Vec<_>>());
            } else {
                let s8: Vec<u8> = s.iter().map(|&v| v as u8).collect();
                let mut out = vec![0u8; w];
                unsafe { k::dovo_vp9_scaled_row_u8(s8.as_ptr(), start_x, step_x, w as i32, kernels.as_ptr(), out.as_mut_ptr()) };
                same("vp9 scaled row u8", &out, &twin.iter().map(|&v| v as u8).collect::<Vec<_>>());
            }
        }
        _ => {
            let count = 4 * input.range(1, 64) as usize;
            let a: Vec<i64> = (0..count).map(|_| input.edgy(0, max)).collect();
            let b: Vec<i64> = (0..count).map(|_| input.edgy(0, max)).collect();
            let twin: Vec<i64> = a.iter().zip(&b).map(|(x, y)| (x + y + 1) >> 1).collect();
            if high {
                let (a, b): (Vec<u16>, Vec<u16>) = (a.iter().map(|&v| v as u16).collect(), b.iter().map(|&v| v as u16).collect());
                let mut out = vec![0u16; count];
                unsafe { k::dovo_vp9_avg_u16(a.as_ptr(), b.as_ptr(), out.as_mut_ptr(), count as i32) };
                same("vp9 avg u16", &out, &twin.iter().map(|&v| v as u16).collect::<Vec<_>>());
            } else {
                let (a, b): (Vec<u8>, Vec<u8>) = (a.iter().map(|&v| v as u8).collect(), b.iter().map(|&v| v as u8).collect());
                let mut out = vec![0u8; count];
                unsafe { k::dovo_vp9_avg_u8(a.as_ptr(), b.as_ptr(), out.as_mut_ptr(), count as i32) };
                same("vp9 avg u8", &out, &twin.iter().map(|&v| v as u8).collect::<Vec<_>>());
            }
        }
    }
}
