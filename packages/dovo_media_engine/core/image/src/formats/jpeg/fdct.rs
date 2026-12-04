//! The accurate integer forward DCT: the same separable 8-point factorisation as the inverse
//! ([`super::idct`]) run the other way, rows first with 2 extra bits of precision, results scaled
//! up by 8. 32-bit arithmetic is enough for 8-bit samples. The writer runs the SIMD kernel; this is
//! its scalar twin, which the kernel tests hold it to.

const CONST_BITS: u32 = 13;
const PASS1_BITS: u32 = 2;

const F0_298: i32 = 2446;
const F0_390: i32 = 3196;
const F0_541: i32 = 4433;
const F0_765: i32 = 6270;
const F0_899: i32 = 7373;
const F1_175: i32 = 9633;
const F1_501: i32 = 12299;
const F1_847: i32 = 15137;
const F1_961: i32 = 16069;
const F2_053: i32 = 16819;
const F2_562: i32 = 20995;
const F3_072: i32 = 25172;

#[inline(always)]
fn descale(x: i32, n: u32) -> i32 {
    (x + (1 << (n - 1))) >> n
}

/// One 8-point transform of `d`: outputs 0 and 4 unscaled, outputs 1, 2, 3, 5, 6 and 7 times
/// 2^13, for the caller to descale.
#[inline(always)]
fn butterfly(d: [i32; 8]) -> ([i32; 2], [i32; 6]) {
    let (t0, t7) = (d[0] + d[7], d[0] - d[7]);
    let (t1, t6) = (d[1] + d[6], d[1] - d[6]);
    let (t2, t5) = (d[2] + d[5], d[2] - d[5]);
    let (t3, t4) = (d[3] + d[4], d[3] - d[4]);
    // Even part.
    let (t10, t13) = (t0 + t3, t0 - t3);
    let (t11, t12) = (t1 + t2, t1 - t2);
    let z1 = (t12 + t13) * F0_541;
    let o2 = z1 + t13 * F0_765;
    let o6 = z1 - t12 * F1_847;
    // Odd part.
    let (z1, z2, z3, z4) = (t4 + t7, t5 + t6, t4 + t6, t5 + t7);
    let z5 = (z3 + z4) * F1_175;
    let z3 = z3 * -F1_961 + z5;
    let z4 = z4 * -F0_390 + z5;
    let z1 = z1 * -F0_899;
    let z2 = z2 * -F2_562;
    let o7 = t4 * F0_298 + z1 + z3;
    let o5 = t5 * F2_053 + z2 + z4;
    let o3 = t6 * F3_072 + z2 + z3;
    let o1 = t7 * F1_501 + z1 + z4;
    ([t10 + t11, t10 - t11], [o1, o2, o3, o5, o6, o7])
}

/// Transforms the 8x8 samples (level-shifted to be centred on zero) in `block` in place, natural
/// order; the results are 8 times the orthonormal DCT's.
pub fn fdct(block: &mut [i32; 64]) {
    for row in block.as_chunks_mut::<8>().0 {
        let ([e0, e4], [o1, o2, o3, o5, o6, o7]) = butterfly(*row);
        let n = CONST_BITS - PASS1_BITS;
        row.copy_from_slice(&[
            e0 << PASS1_BITS,
            descale(o1, n),
            descale(o2, n),
            descale(o3, n),
            e4 << PASS1_BITS,
            descale(o5, n),
            descale(o6, n),
            descale(o7, n),
        ]);
    }
    for col in 0..8 {
        let d = std::array::from_fn(|r| block[r * 8 + col]);
        let ([e0, e4], [o1, o2, o3, o5, o6, o7]) = butterfly(d);
        let n = CONST_BITS + PASS1_BITS;
        for (r, v) in
            [descale(e0, PASS1_BITS), descale(o1, n), descale(o2, n), descale(o3, n), descale(e4, PASS1_BITS), descale(o5, n), descale(o6, n), descale(o7, n)]
                .into_iter()
                .enumerate()
        {
            block[r * 8 + col] = v;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::jpeg::idct::{RangeLimit, idct_scalar};

    #[test]
    fn forward_then_inverse() {
        // A smooth gradient and a hard edge come back within one level after the round trip.
        for f in [|x: usize, y: usize| (x * 9 + y * 5) as i32 - 60, |x: usize, _y: usize| if x < 4 { -100 } else { 90 }] {
            let mut b = [0i32; 64];
            for (i, v) in b.iter_mut().enumerate() {
                *v = f(i % 8, i / 8);
            }
            let orig = b;
            fdct(&mut b);
            let coef: [i16; 64] = b.map(|c| ((c + 4 * c.signum()) / 8) as i16);
            let mut out = [0u8; 64];
            idct_scalar(&coef, &[1; 64], &RangeLimit::<u8>::new(), &mut out, 8);
            for (o, s) in out.iter().zip(orig) {
                assert!((*o as i32 - 128 - s).abs() <= 1, "{o} vs {s}");
            }
        }
        // A flat block is all DC: 8 times the mean times 8.
        let mut b = [10i32; 64];
        fdct(&mut b);
        assert_eq!(b[0], 640);
        assert!(b[1..].iter().all(|&c| c == 0));
    }
}
