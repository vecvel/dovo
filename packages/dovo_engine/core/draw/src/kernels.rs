//! The C SIMD kernels (../../kernels/draw, built by build.rs) behind safe calls. Each gives
//! exactly what the Rust scalar path beside it gives; the tests compare them on random input.

unsafe extern "C" {
    fn dovo_draw_over8(src: *const u8, src_pre: i32, dst: *mut u8, dst_channels: i32, dst_pre: i32, n: usize, opacity: f32);
    fn dovo_draw_to8(src: *const f32, dst: *mut u8, n: usize);
    fn dovo_draw_solid(dst: *mut f32, n: usize, s: *const f32);
    fn dovo_draw_solid_masked(dst: *mut f32, n: usize, mask: *const f32, cover: f32, opacity: f32, colour: *const f32);
}

/// Samples 0..1 as bytes: `(v * 255 + 0.5)` clamped to 0..255 and truncated (NaN gives 0), as
/// many as both hold.
#[inline]
pub fn to8(src: &[f32], dst: &mut [u8]) {
    let n = src.len().min(dst.len());
    // SAFETY: the kernel reads `n` samples of `src` and writes `n` bytes of `dst`.
    unsafe { dovo_draw_to8(src.as_ptr(), dst.as_mut_ptr(), n) }
}

/// The premultiplied colour `s` put over every pixel of `dst`: `d = s + d * (1 - s[3])`.
#[inline]
pub fn solid(dst: &mut [[f32; 4]], s: [f32; 4]) {
    if dst.len() < 4 {
        // A few pixels (the edges of thin strokes): cheaper here than a call.
        let keep = 1.0 - s[3];
        for d in dst {
            *d = [s[0] + d[0] * keep, s[1] + d[1] * keep, s[2] + d[2] * keep, s[3] + d[3] * keep];
        }
        return;
    }
    // SAFETY: the kernel reads and writes `dst.len()` pixels of 4 samples and reads 4 of `s`.
    unsafe { dovo_draw_solid(dst.as_mut_ptr().cast(), dst.len(), s.as_ptr()) }
}

/// `colour` (premultiplied) put over `dst`, pixel `i` covered `m = cover * mask[i]`: where
/// `m > 0`, `s = colour * (opacity * m)` and `d = s + d * (1 - s[3])`; as many pixels as both
/// hold.
#[inline]
pub fn solid_masked(dst: &mut [[f32; 4]], mask: &[f32], cover: f32, opacity: f32, colour: [f32; 4]) {
    let n = dst.len().min(mask.len());
    // SAFETY: the kernel reads and writes `n` pixels of `dst`, reads `n` values of `mask` and 4
    // samples of `colour`.
    unsafe { dovo_draw_solid_masked(dst.as_mut_ptr().cast(), n, mask.as_ptr(), cover, opacity, colour.as_ptr()) }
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
    unsafe { dovo_draw_over8(src.as_ptr(), src_pre as i32, dst.as_mut_ptr(), dst_channels as i32, dst_pre as i32, n, opacity) }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Samples of every kind: 0..1, just past it, negative, huge, infinite and NaN.
    fn samples(n: usize, seed: u64) -> Vec<f32> {
        let mut s = seed;
        (0..n)
            .map(|_| {
                s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let u = (s >> 40) as f32 / (1u64 << 24) as f32;
                match s >> 61 {
                    0 => [f32::NAN, f32::INFINITY, -1.5, 1e30][(s >> 33) as usize % 4],
                    1 => u * 3.0 - 1.0,
                    2 => (u * 255.0).round() / 255.0 + [0.0, 0.5 / 255.0, -0.5 / 255.0][(s >> 33) as usize % 3],
                    _ => u,
                }
            })
            .collect()
    }

    fn same(a: &[[f32; 4]], b: &[[f32; 4]]) {
        for (i, (x, y)) in a.iter().zip(b).enumerate() {
            assert!(x.iter().zip(y).all(|(x, y)| x.to_bits() == y.to_bits() || (x.is_nan() && y.is_nan())), "pixel {i}: {x:?} vs {y:?}");
        }
    }

    #[test]
    fn to8_is_the_scalar_rounding() {
        for n in [0, 1, 15, 16, 17, 100, 1003] {
            let src = samples(n, n as u64 + 1);
            let mut got = vec![7u8; n];
            to8(&src, &mut got);
            let want: Vec<u8> = src.iter().map(|&v| (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8).collect();
            assert_eq!(got, want);
        }
    }

    #[test]
    fn solid_is_the_scalar_source_over() {
        for n in [0, 1, 3, 4, 9, 257] {
            let dst: Vec<[f32; 4]> = samples(n * 4, 3).as_chunks::<4>().0.to_vec();
            for s in samples(40, n as u64).as_chunks::<4>().0 {
                let mut got = dst.clone();
                solid(&mut got, *s);
                let keep = 1.0 - s[3];
                let want: Vec<[f32; 4]> = dst.iter().map(|d| std::array::from_fn(|c| s[c] + d[c] * keep)).collect();
                same(&got, &want);
            }
        }
    }

    #[test]
    fn solid_masked_is_the_scalar_source_over() {
        for n in [0, 1, 3, 4, 9, 257] {
            let dst: Vec<[f32; 4]> = samples(n * 4, 5).as_chunks::<4>().0.to_vec();
            let mask = samples(n, 6);
            let colours = samples(16, n as u64 + 9);
            for (colour, &cover, &opacity) in colours.as_chunks::<4>().0.iter().zip(&[1.0, 0.5, 0.0, 0.25]).zip(&[1.0, 0.75, 1.0, 0.3]).map(|((c, v), o)| (c, v, o)) {
                let mut got = dst.clone();
                solid_masked(&mut got, &mask, cover, opacity, *colour);
                let mut want = dst.clone();
                for (d, &m) in want.iter_mut().zip(&mask) {
                    let m = cover * m;
                    if m > 0.0 {
                        let s = colour.map(|c| c * (opacity * m));
                        let keep = 1.0 - s[3];
                        *d = std::array::from_fn(|c| s[c] + d[c] * keep);
                    }
                }
                same(&got, &want);
            }
        }
    }
}
