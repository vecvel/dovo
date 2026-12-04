//! The C SIMD kernels (../../kernels/image, built by build.rs) behind safe calls. Each gives
//! exactly what the Rust scalar path beside it gives; the tests here compare them on random input.

unsafe extern "C" {
    fn dovo_img_jpeg_idct(coef: *const i16, quant: *const i16, qmax: i32, out: *mut u8, stride: isize) -> i32;
    fn dovo_img_jpeg_idct4(coef: *const i16, quant: *const i16, out: *mut u8, stride: isize) -> i32;
    fn dovo_img_jpeg_fdct(samples: *const u8, stride: isize, out: *mut i32);
    fn dovo_img_jpeg_quantise(coef: *const i32, half: *const u16, recip: *const u16, shift: *const u16, out: *mut i16);
    fn dovo_img_jpeg_nonzero(blk: *const i16) -> u64;
    fn dovo_img_jpeg_rgb_ycc(src: *const u8, width: usize, channels: i32, bgr: i32, y: *mut u8, cb: *mut u8, cr: *mut u8);
    fn dovo_img_jpeg_up_h2v1(input: *const u8, width: usize, out: *mut u8);
    fn dovo_img_jpeg_up_h2v2(near: *const u8, far: *const u8, width: usize, out: *mut u8);
    fn dovo_img_jpeg_ycc_rgb(y: *const u8, cb: *const u8, cr: *const u8, width: usize, out: *mut u8);
    fn dovo_img_over8(src: *const u8, src_pre: i32, dst: *mut u8, dst_channels: i32, dst_pre: i32, n: usize, opacity: f32);
}

/// The 8-bit inverse DCT of `coef` times `quant` (largest magnitude `qmax`) into 8 rows of
/// `out`, `stride` apart; false (nothing written) when the values are out of the kernel's range.
#[inline]
pub fn jpeg_idct(coef: &[i16; 64], quant: &[i16; 64], qmax: i32, out: &mut [u8], stride: usize) -> bool {
    assert!(stride >= 8 && out.len() >= 7 * stride + 8, "8 rows of 8");
    debug_assert_eq!(qmax, quant.iter().map(|&q| (q as i32).abs()).max().unwrap_or(0));
    // SAFETY: both arrays are 64 entries and `out` holds the 8 rows the kernel writes.
    unsafe { dovo_img_jpeg_idct(coef.as_ptr(), quant.as_ptr(), qmax, out.as_mut_ptr(), stride as isize) != 0 }
}

/// The reduced inverse DCT for half-size output: 4 rows of 4 samples into `out`, `stride` apart;
/// false (nothing written) when the values are out of the kernel's range.
#[inline]
pub fn jpeg_idct4(coef: &[i16; 64], quant: &[i16; 64], out: &mut [u8], stride: usize) -> bool {
    assert!(stride >= 4 && out.len() >= 3 * stride + 4, "4 rows of 4");
    // SAFETY: both arrays are 64 entries and `out` holds the 4 rows the kernel writes.
    unsafe { dovo_img_jpeg_idct4(coef.as_ptr(), quant.as_ptr(), out.as_mut_ptr(), stride as isize) != 0 }
}

/// The forward DCT of 8 rows of 8 samples at `samples`, `stride` apart, level-shifted, into
/// coefficients 8 times the orthonormal DCT's (natural order).
#[inline]
pub fn jpeg_fdct(samples: &[u8], stride: usize, out: &mut [i32; 64]) {
    assert!(stride >= 8 && samples.len() >= 7 * stride + 8, "8 rows of 8");
    // SAFETY: the kernel reads the 8 rows checked above and writes 64 entries.
    unsafe { dovo_img_jpeg_fdct(samples.as_ptr(), stride as isize, out.as_mut_ptr()) }
}

/// A quantisation table as the quantising kernel takes it (natural order): 4 times each step,
/// and a multiplier and shift that divide numbers below 2^13 by the step exactly (a multiply by
/// ceil(2^s / q) and a shift by s, with s at least 13 plus the bits of q).
pub struct Quantiser {
    half: [u16; 64],
    recip: [u16; 64],
    shift: [u16; 64],
}

impl Quantiser {
    /// Steps of 1 to 255.
    pub fn new(q: &[u16; 64]) -> Quantiser {
        let shift = q.map(|q| 13 + (q.max(1) as u32).next_power_of_two().trailing_zeros() as u16);
        Quantiser { half: q.map(|q| 4 * q), recip: std::array::from_fn(|i| (1u32 << shift[i]).div_ceil(q[i].max(1) as u32) as u16), shift }
    }

    /// Forward-transform coefficients (natural order, magnitudes below 2^15) to their nearest
    /// steps, ties away from zero, at most 1023 steps, into `out` in zigzag order.
    #[inline]
    pub fn quantise(&self, coef: &[i32; 64], out: &mut [i16; 64]) {
        // SAFETY: every array is 64 entries.
        unsafe { dovo_img_jpeg_quantise(coef.as_ptr(), self.half.as_ptr(), self.recip.as_ptr(), self.shift.as_ptr(), out.as_mut_ptr()) }
    }
}

/// Bit k set where coefficient k of `blk` is nonzero.
#[inline]
pub fn jpeg_nonzero(blk: &[i16; 64]) -> u64 {
    // SAFETY: the block is 64 entries.
    unsafe { dovo_img_jpeg_nonzero(blk.as_ptr()) }
}

/// A row of 8-bit RGB (`channels` 3 or 4; BGR order when `bgr`) to Y', Cb and Cr rows of
/// `y.len()` samples.
#[inline]
pub fn jpeg_rgb_ycc(src: &[u8], channels: usize, bgr: bool, y: &mut [u8], cb: &mut [u8], cr: &mut [u8]) {
    let w = y.len();
    assert!((channels == 3 || channels == 4) && src.len() >= w * channels && cb.len() >= w && cr.len() >= w, "rows of the same width");
    // SAFETY: the kernel reads `w` pixels and writes `w` samples to each row, all checked above.
    unsafe { dovo_img_jpeg_rgb_ycc(src.as_ptr(), w, channels as i32, bgr as i32, y.as_mut_ptr(), cb.as_mut_ptr(), cr.as_mut_ptr()) }
}

/// A row 2:1 across by interpolation: `input` (more than 2 samples) into twice as many.
#[inline]
pub fn jpeg_up_h2v1(input: &[u8], out: &mut [u8]) {
    let w = input.len();
    assert!(w > 2 && out.len() >= 2 * w, "a row of 3 or more");
    // SAFETY: the kernel reads `w` samples and writes `2 * w`.
    unsafe { dovo_img_jpeg_up_h2v1(input.as_ptr(), w, out.as_mut_ptr()) }
}

/// A row 2:1 both ways by interpolation from the nearer and farther source rows.
#[inline]
pub fn jpeg_up_h2v2(near: &[u8], far: &[u8], out: &mut [u8]) {
    let w = near.len();
    assert!(w > 2 && far.len() >= w && out.len() >= 2 * w, "rows of 3 or more");
    // SAFETY: the kernel reads `w` samples of each row and writes `2 * w`.
    unsafe { dovo_img_jpeg_up_h2v2(near.as_ptr(), far.as_ptr(), w, out.as_mut_ptr()) }
}

/// Y'CbCr rows (`y.len()` pixels) to interleaved RGB.
#[inline]
pub fn jpeg_ycc_rgb(y: &[u8], cb: &[u8], cr: &[u8], out: &mut [u8]) {
    let w = y.len();
    assert!(cb.len() >= w && cr.len() >= w && out.len() >= 3 * w, "rows of the same width");
    // SAFETY: the kernel reads `w` samples of each row and writes `3 * w`.
    unsafe { dovo_img_jpeg_ycc_rgb(y.as_ptr(), cb.as_ptr(), cr.as_ptr(), w, out.as_mut_ptr()) }
}

/// 8-bit pixels of `src` (4 samples, alpha last; premultiplied when `src_pre`) composited
/// source-over onto `dst` (3 samples without alpha or 4 with alpha last, by `dst_channels`;
/// premultiplied when `dst_pre`), colours in the same order, the source scaled by `opacity`;
/// as many pixels as `src` holds.
#[inline]
pub fn over8(src: &[u8], src_pre: bool, dst: &mut [u8], dst_channels: usize, dst_pre: bool, opacity: f32) {
    let n = src.len() / 4;
    assert!((dst_channels == 3 || dst_channels == 4) && dst.len() >= n * dst_channels, "rows of the same width");
    // SAFETY: the kernel reads `n` pixels of `src` and reads and writes `n` of `dst`, checked above.
    unsafe { dovo_img_over8(src.as_ptr(), src_pre as i32, dst.as_mut_ptr(), dst_channels as i32, dst_pre as i32, n, opacity) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::jpeg::colour::{YccTables, h2v1_scalar, h2v2_scalar};
    use crate::formats::jpeg::fdct::fdct;
    use crate::formats::jpeg::idct::{RangeLimit, idct_scalar};
    use crate::formats::jpeg::tables::ZIGZAG;
    use crate::formats::jpeg::write::rgb_ycc_scalar;

    /// A small deterministic generator.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u32 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 16) as u32
        }
        fn range(&mut self, lo: i32, hi: i32) -> i32 {
            lo + (self.next() % (hi - lo + 1) as u32) as i32
        }
    }

    #[test]
    fn idct_twin() {
        let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
        let range = RangeLimit::<u8>::new();
        let (mut done, mut declined) = (0, 0);
        for round in 0..40_000 {
            // Realistic blocks (few coefficients, ordinary tables), dense ones, damaged ones with
            // huge values the kernel has to decline,
            // and flat blocks of any value.
            let (cmax, qmax, density) = match round % 5 {
                0 => (60, 60, 8),
                1 => (64, 16, 64),
                2 => (400, 4, 20),
                3 => (32767, 32767, 64),
                _ => (32767, 32767, 0),
            };
            let mut coef = [0i16; 64];
            for c in coef.iter_mut() {
                if rng.range(0, 63) < density {
                    *c = rng.range(-cmax, cmax) as i16;
                }
            }
            if density == 0 {
                coef[0] = rng.range(-cmax, cmax) as i16;
            }
            let quant: [i16; 64] = std::array::from_fn(|_| rng.range(1, qmax) as i16);
            let wide = quant.map(|q| q as i32);
            let mut want = [7u8; 80];
            idct_scalar(&coef, &wide, &range, &mut want, 10);
            let mut got = [7u8; 80];
            let qmax = quant.iter().map(|&q| (q as i32).abs()).max().unwrap_or(0);
            if jpeg_idct(&coef, &quant, qmax, &mut got, 10) {
                assert_eq!(got, want, "round {round}");
                done += 1;
            } else {
                assert!(got.iter().all(|&v| v == 7), "declined but wrote");
                declined += 1;
            }
        }
        // Everything short of the damaged kind goes through the kernel.
        assert!(done >= 31_900 && declined > 0, "{done} done, {declined} declined");
    }

    #[test]
    fn fdct_and_quantise_twins() {
        let mut rng = Rng(7);
        let tables: Vec<[u16; 64]> = (0..40)
            .map(|t| {
                std::array::from_fn(|_| {
                    if t == 0 {
                        1
                    } else if t == 1 {
                        255
                    } else {
                        rng.range(1, 255) as u16
                    }
                })
            })
            .collect();
        for round in 0..20_000 {
            // Noise, flat extremes, checkerboards of the extremes (the largest coefficients), in
            // a block 11 samples apart.
            let samples: [u8; 88] = match round % 3 {
                0 => std::array::from_fn(|_| rng.next() as u8),
                1 => [if round % 2 == 0 { 0 } else { 255 }; 88],
                _ => std::array::from_fn(|i| if (i / 11 + i % 11 + round) % 2 == 0 { 0 } else { 255 }),
            };
            let mut want: [i32; 64] = std::array::from_fn(|i| samples[i / 8 * 11 + i % 8] as i32 - 128);
            fdct(&mut want);
            let mut got = [0i32; 64];
            jpeg_fdct(&samples, 11, &mut got);
            assert_eq!(got, want, "round {round}");
            let q = &tables[round % tables.len()];
            let mut out = [0i16; 64];
            Quantiser::new(q).quantise(&got, &mut out);
            for k in 0..64 {
                let (c, d) = (got[ZIGZAG[k]], 8 * q[ZIGZAG[k]] as i32);
                let v = if c >= 0 { (c + d / 2) / d } else { -((d / 2 - c) / d) };
                assert_eq!(out[k] as i32, v.clamp(-1023, 1023), "round {round}, {c} / {d}");
            }
        }
        // Every magnitude a transform can give, through every step.
        for q in 1..=255u16 {
            let quantiser = Quantiser::new(&[q; 64]);
            let d = 8 * q as i32;
            for c in (-32_767..=32_767).step_by(3) {
                let mut out = [0i16; 64];
                quantiser.quantise(&[c; 64], &mut out);
                let v = if c >= 0 { (c + d / 2) / d } else { -((d / 2 - c) / d) };
                assert_eq!(out[0] as i32, v.clamp(-1023, 1023), "{c} / {d}");
            }
        }
    }

    #[test]
    fn nonzero_and_colour_conversion_twins() {
        let mut rng = Rng(5);
        for _ in 0..10_000 {
            let blk: [i16; 64] = std::array::from_fn(|_| if rng.next().is_multiple_of(4) { rng.range(-3, 3) as i16 } else { 0 });
            let want = blk.iter().enumerate().fold(0u64, |m, (k, &v)| m | ((v != 0) as u64) << k);
            assert_eq!(jpeg_nonzero(&blk), want);
        }
        for channels in [3, 4] {
            for bgr in [false, true] {
                for w in (1..40).chain([1000]) {
                    let src: Vec<u8> = (0..w * channels).map(|_| rng.next() as u8).collect();
                    let (mut y, mut cb, mut cr) = (vec![0u8; w], vec![0u8; w], vec![0u8; w]);
                    jpeg_rgb_ycc(&src, channels, bgr, &mut y, &mut cb, &mut cr);
                    for x in 0..w {
                        let p = &src[x * channels..];
                        let (r, g, b) = if bgr { (p[2], p[1], p[0]) } else { (p[0], p[1], p[2]) };
                        assert_eq!([y[x], cb[x], cr[x]], rgb_ycc_scalar(r, g, b), "{channels} {bgr} {w} {x}");
                    }
                }
            }
        }
        // Every colour.
        let all: Vec<u8> = (0..1 << 24).flat_map(|v: u32| [(v >> 16) as u8, (v >> 8) as u8, v as u8]).collect();
        let n = 1 << 24;
        let (mut y, mut cb, mut cr) = (vec![0u8; n], vec![0u8; n], vec![0u8; n]);
        jpeg_rgb_ycc(&all, 3, false, &mut y, &mut cb, &mut cr);
        for v in 0..n {
            assert_eq!([y[v], cb[v], cr[v]], rgb_ycc_scalar((v >> 16) as u8, (v >> 8) as u8, v as u8));
        }
    }

    #[test]
    fn upsample_and_colour_twins() {
        let mut rng = Rng(99);
        let t = YccTables::new(8);
        for w in (3..80).chain([257, 1000]) {
            let mut row = || -> Vec<u8> { (0..w).map(|_| rng.next() as u8).collect() };
            let (a, b, c) = (row(), row(), row());
            let (mut got, mut want) = (vec![0u8; 2 * w], vec![0u8; 2 * w]);
            jpeg_up_h2v1(&a, &mut got);
            h2v1_scalar(&a, &mut want);
            assert_eq!(got, want, "h2v1 width {w}");
            for bias_row in [false, true] {
                let (near, far) = if bias_row { (&a, &b) } else { (&b, &a) };
                jpeg_up_h2v2(near, far, &mut got);
                h2v2_scalar(near, far, &mut want);
                assert_eq!(got, want, "h2v2 width {w}");
            }
            let mut rgb = vec![0u8; 3 * w];
            jpeg_ycc_rgb(&a, &b, &c, &mut rgb);
            for x in 0..w {
                let px = t.rgb(a[x] as i32, b[x] as i32, c[x] as i32).map(|v| v as u8);
                assert_eq!(rgb[3 * x..3 * x + 3], px, "colour width {w} at {x}");
            }
        }
        // Every Y'CbCr triple's colour.
        let ys: Vec<u8> = (0..=255).collect();
        for cb in 0..=255u8 {
            for cr in 0..=255u8 {
                let mut rgb = [0u8; 768];
                jpeg_ycc_rgb(&ys, &[cb; 256], &[cr; 256], &mut rgb);
                for y in 0..256 {
                    assert_eq!(rgb[3 * y..3 * y + 3], t.rgb(y as i32, cb as i32, cr as i32).map(|v| v as u8));
                }
            }
        }
    }

    #[test]
    fn idct4_twin() {
        use crate::formats::jpeg::idct::{Multipliers, idct_scaled};
        let mut rng = Rng(0x2545_F491_4F6C_DD1D);
        let range = RangeLimit::<u8>::new();
        let (mut done, mut declined) = (0, 0);
        for round in 0..40_000 {
            let (cmax, qmax, density) = match round % 4 {
                0 => (60, 60, 8),
                1 => (40, 20, 64),
                2 => (2000, 8, 20),
                _ => (32767, 32767, 64),
            };
            let mut coef = [0i16; 64];
            for c in coef.iter_mut() {
                if rng.range(0, 63) < density {
                    *c = rng.range(-cmax, cmax) as i16;
                }
            }
            let quant: [u16; 64] = std::array::from_fn(|_| rng.range(1, qmax) as u16);
            let mut want = [7u8; 40];
            idct_scaled(4, &coef, &Multipliers::new::<u8>(&quant), &range, &mut want, 10);
            let mut got = [7u8; 40];
            if jpeg_idct4(&coef, &quant.map(|q| q as i16), &mut got, 10) {
                assert_eq!(got, want, "round {round}");
                done += 1;
            } else {
                declined += 1;
            }
        }
        assert!(done > 15_000 && declined > 5_000, "{done} done, {declined} declined");
    }
}
