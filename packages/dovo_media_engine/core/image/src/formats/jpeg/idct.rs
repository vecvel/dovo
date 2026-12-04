//! The accurate integer inverse DCT (and the sample range limiting after it), exact to the
//! reference decoder's default method: a separable 8-point transform with 13-bit fixed-point
//! constants, columns first with 2 extra bits of precision (1 for 12-bit samples), rows second.

/// Fixed-point bits of the constants.
const CONST_BITS: u32 = 13;

// cos/sin products, times 2^13.
const F0_298: i64 = 2446;
const F0_390: i64 = 3196;
const F0_541: i64 = 4433;
const F0_765: i64 = 6270;
const F0_899: i64 = 7373;
const F1_175: i64 = 9633;
const F1_501: i64 = 12299;
const F1_847: i64 = 15137;
const F1_961: i64 = 16069;
const F2_053: i64 = 16819;
const F2_562: i64 = 20995;
const F3_072: i64 = 25172;
// The reduced transforms' odd-part constants, 2^13 times their value.
const R0_211: i64 = 1730;
const R0_509: i64 = 4176;
const R0_601: i64 = 4926;
const R0_720: i64 = 5906;
const R0_850: i64 = 6967;
const R1_061: i64 = 8697;
const R1_272: i64 = 10426;
const R1_451: i64 = 11893;
const R2_172: i64 = 17799;
const R3_624: i64 = 29692;

/// `x / 2^n` rounded half up.
#[inline(always)]
fn descale(x: i64, n: u32) -> i64 {
    (x + (1 << (n - 1))) >> n
}

/// A sample type: 8-bit (`u8`) or 12-bit (`u16`).
pub trait Sample: Copy + Default + Send + Sync + 'static {
    /// Bits of precision.
    const BITS: u32;
    fn from_u16(v: u16) -> Self;
    fn get(self) -> i32;
    /// The samples as bytes when they are 8-bit, for the SIMD kernels.
    fn bytes(s: &[Self]) -> Option<&[u8]>;
    fn bytes_mut(s: &mut [Self]) -> Option<&mut [u8]>;
}

impl Sample for u8 {
    const BITS: u32 = 8;
    #[inline(always)]
    fn from_u16(v: u16) -> u8 {
        v as u8
    }
    #[inline(always)]
    fn get(self) -> i32 {
        self as i32
    }
    #[inline(always)]
    fn bytes(s: &[u8]) -> Option<&[u8]> {
        Some(s)
    }
    #[inline(always)]
    fn bytes_mut(s: &mut [u8]) -> Option<&mut [u8]> {
        Some(s)
    }
}

impl Sample for u16 {
    const BITS: u32 = 12;
    #[inline(always)]
    fn from_u16(v: u16) -> u16 {
        v
    }
    #[inline(always)]
    fn get(self) -> i32 {
        self as i32
    }
    #[inline(always)]
    fn bytes(_: &[u16]) -> Option<&[u8]> {
        None
    }
    #[inline(always)]
    fn bytes_mut(_: &mut [u16]) -> Option<&mut [u8]> {
        None
    }
}

/// What the inverse transform's output goes through: values centred on zero are shifted to
/// unsigned samples and clamped; values far out of range (only damaged data makes them) wrap
/// the way the reference's table does.
pub struct RangeLimit<S> {
    table: Vec<S>,
    mask: usize,
}

impl<S: Sample> RangeLimit<S> {
    pub fn new() -> RangeLimit<S> {
        let m = 1usize << S::BITS;
        let c = m / 2;
        let table = (0..4 * m)
            .map(|j| {
                // Centred values to samples, clamped; the top quarter wraps to the low samples.
                let v = match j {
                    _ if j < c => j + c,
                    _ if j < 2 * m => m - 1,
                    _ => j.saturating_sub(4 * m - c),
                };
                S::from_u16(v as u16)
            })
            .collect();
        RangeLimit { table, mask: 4 * m - 1 }
    }

    #[inline(always)]
    fn get(&self, x: i64) -> S {
        self.table[(x as usize) & self.mask]
    }
}

/// A quantisation table as the transform multiplies by it: 8-bit decoding takes the entries as
/// signed 16-bit numbers (as the reference does), 12-bit decoding as they are.
#[derive(Clone)]
pub struct Multipliers {
    wide: [i32; 64],
    /// The 8-bit entries for the SIMD kernel, and the largest magnitude among them.
    narrow: [i16; 64],
    narrow_max: i32,
}

impl Multipliers {
    pub fn new<S: Sample>(quant: &[u16; 64]) -> Multipliers {
        let narrow = quant.map(|q| q as i16);
        let narrow_max = narrow.iter().map(|&q| (q as i32).abs()).max().unwrap_or(0);
        Multipliers { wide: quant.map(|q| if S::BITS == 8 { q as i16 as i32 } else { q as i32 }), narrow, narrow_max }
    }
}

/// Inverse-transforms one block of quantised coefficients (natural order) with its quantisation
/// multipliers into 8 rows of 8 samples at `out` (rows `stride` apart): 8-bit samples through the
/// SIMD kernel when the values suit it, everything else on the scalar path.
#[inline]
pub fn idct_block<S: Sample>(coef: &[i16; 64], quant: &Multipliers, range: &RangeLimit<S>, out: &mut [S], stride: usize) {
    if let Some(bytes) = S::bytes_mut(out)
        && crate::kernels::jpeg_idct(coef, &quant.narrow, quant.narrow_max, bytes, stride)
    {
        return;
    }
    idct_scalar(coef, &quant.wide, range, out, stride);
}

/// The scalar inverse transform. The intermediate results are kept to 32 bits, as the reference
/// keeps them, so even damaged data gives the same samples.
pub fn idct_scalar<S: Sample>(coef: &[i16; 64], quant: &[i32; 64], range: &RangeLimit<S>, out: &mut [S], stride: usize) {
    let pass1: u32 = if S::BITS == 8 { 2 } else { 1 };
    let mut ws = [0i32; 64];
    for col in 0..8 {
        let q = |r: usize| coef[r * 8 + col] as i64 * quant[r * 8 + col] as i64;
        if (1..8).all(|r| coef[r * 8 + col] == 0) {
            let dc = (q(0) << pass1) as i32;
            for r in 0..8 {
                ws[r * 8 + col] = dc;
            }
            continue;
        }
        let o = butterfly(q(0), q(1), q(2), q(3), q(4), q(5), q(6), q(7));
        let n = CONST_BITS - pass1;
        for (r, v) in o.into_iter().enumerate() {
            ws[r * 8 + col] = descale(v, n) as i32;
        }
    }
    let n = CONST_BITS + pass1 + 3;
    for row in 0..8 {
        let w = &ws[row * 8..row * 8 + 8];
        let dst = &mut out[row * stride..row * stride + 8];
        if w[1..].iter().all(|&v| v == 0) {
            let v = range.get(descale(w[0] as i64, pass1 + 3));
            dst.fill(v);
            continue;
        }
        let w = |i: usize| w[i] as i64;
        let o = butterfly(w(0), w(1), w(2), w(3), w(4), w(5), w(6), w(7));
        for (d, v) in dst.iter_mut().zip(o) {
            *d = range.get(descale(v, n));
        }
    }
}

/// The reduced inverse transforms the reference decoder uses for scaled output: `size` × `size`
/// samples (4, 2 or 1) from the block's low frequencies, as an 8-point transform keeping only
/// the outputs it needs would give them. The 4-point form reads every coefficient but those of
/// row and column 4, the 2-point form only rows and columns 0, 1, 3, 5 and 7, and the 1-point
/// form the DC alone; the constants are √2 times sums of the cosines the 8-point odd part uses.
pub fn idct_scaled<S: Sample>(size: usize, coef: &[i16; 64], quant: &Multipliers, range: &RangeLimit<S>, out: &mut [S], stride: usize) {
    if size == 4
        && let Some(bytes) = S::bytes_mut(out)
        && crate::kernels::jpeg_idct4(coef, &quant.narrow, bytes, stride)
    {
        return;
    }
    idct_scaled_scalar(size, coef, quant, range, out, stride)
}

/// [`idct_scaled`] without the SIMD kernel.
pub fn idct_scaled_scalar<S: Sample>(size: usize, coef: &[i16; 64], quant: &Multipliers, range: &RangeLimit<S>, out: &mut [S], stride: usize) {
    let pass1: u32 = if S::BITS == 8 { 2 } else { 1 };
    let q = |i: usize| coef[i] as i64 * quant.wide[i] as i64;
    match size {
        4 => {
            // Even part from inputs 0, 2 and 6; odd part from 1, 3, 5 and 7 (columns, then rows).
            let four = |i0: i64, i1: i64, i2: i64, i3: i64, i5: i64, i6: i64, i7: i64| {
                let t0 = i0 << (CONST_BITS + 1);
                let t2 = i2 * F1_847 - i6 * F0_765;
                let (t10, t12) = (t0 + t2, t0 - t2);
                let o0 = -i7 * R0_211 + i5 * R1_451 - i3 * R2_172 + i1 * R1_061;
                let o2 = -i7 * R0_509 - i5 * R0_601 + i3 * F0_899 + i1 * F2_562;
                [t10 + o2, t12 + o0, t12 - o0, t10 - o2]
            };
            let mut ws = [0i32; 32];
            for col in [0, 1, 2, 3, 5, 6, 7] {
                let v = four(q(col), q(8 + col), q(16 + col), q(24 + col), q(40 + col), q(48 + col), q(56 + col));
                for (r, v) in v.into_iter().enumerate() {
                    ws[r * 8 + col] = descale(v, CONST_BITS - pass1 + 1) as i32;
                }
            }
            for r in 0..4 {
                let w = |i: usize| ws[r * 8 + i] as i64;
                let v = four(w(0), w(1), w(2), w(3), w(5), w(6), w(7));
                for (d, v) in out[r * stride..r * stride + 4].iter_mut().zip(v) {
                    *d = range.get(descale(v, CONST_BITS + pass1 + 4));
                }
            }
        }
        2 => {
            let two = |i0: i64, i1: i64, i3: i64, i5: i64, i7: i64| {
                let t10 = i0 << (CONST_BITS + 2);
                let o = -i7 * R0_720 + i5 * R0_850 - i3 * R1_272 + i1 * R3_624;
                [t10 + o, t10 - o]
            };
            let mut ws = [0i32; 16];
            for col in [0, 1, 3, 5, 7] {
                let v = two(q(col), q(8 + col), q(24 + col), q(40 + col), q(56 + col));
                for (r, v) in v.into_iter().enumerate() {
                    ws[r * 8 + col] = descale(v, CONST_BITS - pass1 + 2) as i32;
                }
            }
            for r in 0..2 {
                let w = |i: usize| ws[r * 8 + i] as i64;
                let v = two(w(0), w(1), w(3), w(5), w(7));
                for (d, v) in out[r * stride..r * stride + 2].iter_mut().zip(v) {
                    *d = range.get(descale(v, CONST_BITS + pass1 + 5));
                }
            }
        }
        _ => out[0] = range.get(descale(q(0), 3)),
    }
}

/// One 8-point inverse transform, outputs scaled by 2^13 (before descaling).
#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn butterfly(i0: i64, i1: i64, i2: i64, i3: i64, i4: i64, i5: i64, i6: i64, i7: i64) -> [i64; 8] {
    // Even part.
    let z1 = (i2 + i6) * F0_541;
    let t2 = z1 + i6 * -F1_847;
    let t3 = z1 + i2 * F0_765;
    let t0 = (i0 + i4) << CONST_BITS;
    let t1 = (i0 - i4) << CONST_BITS;
    let t10 = t0 + t3;
    let t13 = t0 - t3;
    let t11 = t1 + t2;
    let t12 = t1 - t2;
    // Odd part.
    let (a0, a1, a2, a3) = (i7, i5, i3, i1);
    let z1 = a0 + a3;
    let z2 = a1 + a2;
    let z3 = a0 + a2;
    let z4 = a1 + a3;
    let z5 = (z3 + z4) * F1_175;
    let a0 = a0 * F0_298;
    let a1 = a1 * F2_053;
    let a2 = a2 * F3_072;
    let a3 = a3 * F1_501;
    let z1 = z1 * -F0_899;
    let z2 = z2 * -F2_562;
    let z3 = z3 * -F1_961 + z5;
    let z4 = z4 * -F0_390 + z5;
    let a0 = a0 + z1 + z3;
    let a1 = a1 + z2 + z4;
    let a2 = a2 + z2 + z3;
    let a3 = a3 + z1 + z4;
    [t10 + a3, t11 + a2, t12 + a1, t13 + a0, t13 - a0, t12 - a1, t11 - a2, t10 - a3]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flat_blocks_and_range() {
        let range = RangeLimit::<u8>::new();
        let quant = Multipliers::new::<u8>(&[1; 64]);
        let mut out = [0u8; 64];
        // DC 0 is mid-gray; DC -1024 (x8 scale) is black; large values clamp.
        for (dc, want) in [(0i16, 128u8), (-1024, 0), (1016, 255), (2000, 255), (-80, 118)] {
            let mut c = [0i16; 64];
            c[0] = dc;
            idct_block(&c, &quant, &range, &mut out, 8);
            assert!(out.iter().all(|&v| v == want), "dc {dc}: {:?}", &out[..8]);
        }
        // A horizontal cosine: rows equal, columns mirror around the centre.
        let mut c = [0i16; 64];
        c[1] = 100;
        idct_block(&c, &quant, &range, &mut out, 8);
        assert!(out[0] > 128 && out[7] < 128 && out[0] as i32 + out[7] as i32 - 256 <= 1);
        assert_eq!(&out[..8], &out[56..]);
        let r12 = RangeLimit::<u16>::new();
        let mut o12 = [0u16; 64];
        let mut c = [0i16; 64];
        c[0] = 8;
        idct_block(&c, &Multipliers::new::<u16>(&[1; 64]), &r12, &mut o12, 8);
        assert!(o12.iter().all(|&v| v == 2049));
    }

    #[test]
    fn reduced_transforms_agree_on_flat_and_smooth_blocks() {
        let range = RangeLimit::<u8>::new();
        let quant = Multipliers::new::<u8>(&[1; 64]);
        // Flat blocks: every size gives the full transform's value.
        for dc in [0i16, -1024, 1016, -80, 333] {
            let mut c = [0i16; 64];
            c[0] = dc;
            let mut full = [0u8; 64];
            idct_block(&c, &quant, &range, &mut full, 8);
            for size in [4, 2, 1] {
                let mut out = [0u8; 16];
                idct_scaled(size, &c, &quant, &range, &mut out, 4);
                assert!((0..size).all(|r| out[r * 4..r * 4 + size].iter().all(|&v| v == full[0])), "dc {dc} size {size}");
            }
        }
        // A horizontal ramp: the 4-point output follows the 8-point one averaged in pairs.
        let mut c = [0i16; 64];
        c[1] = 200;
        let mut full = [0u8; 64];
        idct_block(&c, &quant, &range, &mut full, 8);
        let mut out = [0u8; 16];
        idct_scaled(4, &c, &quant, &range, &mut out, 4);
        for x in 0..4 {
            let pair = (full[2 * x] as i32 + full[2 * x + 1] as i32) / 2;
            assert!((out[x] as i32 - pair).abs() <= 2, "{x}: {} against {pair}", out[x]);
        }
    }
}
