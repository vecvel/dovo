//! Saturating 16-bit and 32-bit fixed-point arithmetic shared by the AMR-NB (3GPP TS 26.073)
//! and AMR-WB (3GPP TS 26.173) speech decoders.
//!
//! Q15 values are `i16` fractions (`32767 ≈ 1.0`); wide accumulators are `i32`.

use super::tables;

/// How a frame arrived, after the storage format's frame type and quality bit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AmrFrameKind {
    Speech,
    SpeechBad,
    /// Speech lost entirely (wideband frame type 14).
    SpeechLost,
    SidFirst,
    SidUpdate,
    SidBad,
    NoData,
}

/// The comfort noise state machine's output for a frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AmrSynthesisState {
    Speech,
    ComfortNoise,
    ComfortNoiseMuted,
}

// 16-bit saturating operations.

#[inline]
pub fn sat(v: i32) -> i16 {
    v.clamp(i16::MIN as i32, i16::MAX as i32) as i16
}

#[inline]
pub fn plus(a: i16, b: i16) -> i16 {
    a.saturating_add(b)
}

#[inline]
pub fn minus(a: i16, b: i16) -> i16 {
    a.saturating_sub(b)
}

/// `a * b` in Q15 (floor), saturating the single overflowing case (`-1 * -1`).
#[inline]
pub fn frac(a: i16, b: i16) -> i16 {
    sat(((a as i32) * (b as i32)) >> 15)
}

/// `a * b` in Q15, rounded.
#[inline]
pub fn frac_rounded(a: i16, b: i16) -> i16 {
    sat(((a as i32) * (b as i32) + 0x4000) >> 15)
}

#[inline]
pub fn abs16(a: i16) -> i16 {
    if a == i16::MIN { i16::MAX } else { a.abs() }
}

#[inline]
pub fn negated(a: i16) -> i16 {
    if a == i16::MIN { i16::MAX } else { -a }
}

/// `a * 2^n`, saturating; a negative `n` shifts right.
#[inline]
pub fn up(a: i16, n: i32) -> i16 {
    if n < 0 {
        return down(a, n.saturating_neg().min(16));
    }
    if a == 0 {
        return 0;
    }
    if n > 15 {
        return if a > 0 { i16::MAX } else { i16::MIN };
    }
    sat((a as i32) << n)
}

/// `a * 2^-n` (arithmetic); a negative `n` shifts left with saturation.
#[inline]
pub fn down(a: i16, n: i32) -> i16 {
    if n < 0 {
        return up(a, n.saturating_neg().min(16));
    }
    if n >= 15 {
        return if a < 0 { -1 } else { 0 };
    }
    a >> n
}

/// `a * 2^-n` rounded to nearest.
#[inline]
pub fn down_rounded(a: i16, n: i32) -> i16 {
    if n > 15 {
        return 0;
    }
    let mut r = down(a, n);
    if n > 0 && ((a as i32) >> (n - 1)) & 1 != 0 {
        r = r.wrapping_add(1);
    }
    r
}

/// Left shifts that keep a non-zero value normalized (in `[0.5, 1)` or `[-1, -0.5)`).
#[inline]
pub fn headroom16(a: i16) -> i32 {
    if a == 0 {
        return 0;
    }
    if a == -1 {
        return 15;
    }
    let v = if a < 0 { !a } else { a };
    v.leading_zeros() as i32 - 1
}

/// `num / den` in Q15 for `0 <= num <= den` (equal gives `32767`); out-of-range inputs clamp.
#[inline]
pub fn ratio(num: i16, den: i16) -> i16 {
    if num <= 0 {
        return 0;
    }
    if den <= 0 || num >= den {
        return i16::MAX;
    }
    (((num as i32) << 15) / (den as i32)) as i16
}

// 32-bit saturating operations.

#[inline]
pub fn sat32(v: i64) -> i32 {
    v.clamp(i32::MIN as i64, i32::MAX as i64) as i32
}

/// `2 * a * b`, saturating `-1 * -1`.
#[inline]
pub fn wide(a: i16, b: i16) -> i32 {
    if a == i16::MIN && b == i16::MIN {
        i32::MAX
    } else {
        ((a as i32) * (b as i32)) << 1
    }
}

#[inline]
pub fn plus32(a: i32, b: i32) -> i32 {
    a.saturating_add(b)
}

#[inline]
pub fn minus32(a: i32, b: i32) -> i32 {
    a.saturating_sub(b)
}

/// `s + 2 * a * b`.
#[inline]
pub fn acc(s: i32, a: i16, b: i16) -> i32 {
    plus32(s, wide(a, b))
}

/// `s - 2 * a * b`.
#[inline]
pub fn dec(s: i32, a: i16, b: i16) -> i32 {
    minus32(s, wide(a, b))
}

#[inline]
pub fn abs32(a: i32) -> i32 {
    if a == i32::MIN { i32::MAX } else { a.abs() }
}

/// `a * 2^n`, saturating; a negative `n` shifts right.
#[inline]
pub fn up32(a: i32, n: i32) -> i32 {
    if n <= 0 {
        return down32(a, n.saturating_neg().min(32));
    }
    if a == 0 {
        return 0;
    }
    if n >= 32 {
        return if a > 0 { i32::MAX } else { i32::MIN };
    }
    sat32((a as i64) << n)
}

/// `a * 2^-n` (arithmetic); a negative `n` shifts left with saturation.
#[inline]
pub fn down32(a: i32, n: i32) -> i32 {
    if n < 0 {
        return up32(a, n.saturating_neg().min(32));
    }
    if n >= 31 {
        return if a < 0 { -1 } else { 0 };
    }
    a >> n
}

/// `a * 2^-n` rounded to nearest.
#[inline]
pub fn down32_rounded(a: i32, n: i32) -> i32 {
    if n > 31 {
        return 0;
    }
    let mut r = down32(a, n);
    if n > 0 && (a >> (n - 1)) & 1 != 0 {
        r = r.wrapping_add(1);
    }
    r
}

/// Upper half after adding half of its least significant bit (saturating).
#[inline]
pub fn rounded(s: i32) -> i16 {
    (plus32(s, 0x8000) >> 16) as i16
}

#[inline]
pub fn high(s: i32) -> i16 {
    (s >> 16) as i16
}

#[inline]
pub fn low(s: i32) -> i16 {
    s as i16
}

#[inline]
pub fn headroom32(a: i32) -> i32 {
    if a == 0 {
        return 0;
    }
    if a == -1 {
        return 31;
    }
    let v = if a < 0 { !a } else { a };
    v.leading_zeros() as i32 - 1
}

// Double precision (a 32-bit value split into a high word and a 15-bit low word).

#[inline]
pub fn split(s: i32) -> (i16, i16) {
    let hi = high(s);
    (hi, ((s >> 1).wrapping_sub((hi as i32) << 15)) as i16)
}

#[inline]
pub fn join(hi: i16, lo: i16) -> i32 {
    acc((hi as i32) << 16, lo, 1)
}

/// `(hi, lo) * n`.
#[inline]
pub fn times(hi: i16, lo: i16, n: i16) -> i32 {
    acc(wide(hi, n), frac(lo, n), 1)
}

/// `(hi1, lo1) * (hi2, lo2)`.
#[inline]
pub fn times4(hi1: i16, lo1: i16, hi2: i16, lo2: i16) -> i32 {
    acc(acc(wide(hi1, hi2), frac(hi1, lo2), 1), frac(lo1, hi2), 1)
}

// Table-driven functions.

/// Linear interpolation in a 16-bit grid: `grid[i] - (grid[i] - grid[i + 1]) * a`, `a` in Q15.
#[inline]
fn grid_step(grid: &[i16], i: i32, a: i16) -> i32 {
    let idx = i.clamp(0, (grid.len() - 2) as i32) as usize;
    dec((grid[idx] as i32) << 16, minus(grid[idx], grid[idx + 1]), a)
}

/// `log2` of a normalized `x` (shifted left by `shift` already): `(exp, frac)` with `frac` in Q15.
pub fn log2_normalized(x: i32, shift: i32) -> (i16, i16) {
    if x <= 0 {
        return (0, 0);
    }
    let i = high(x >> 9) as i32 - 32;
    let a = low(x >> 10) & 0x7FFF;
    ((30 - shift) as i16, high(grid_step(&tables::LOG2, i, a)))
}

pub fn log2_of(x: i32) -> (i16, i16) {
    let shift = headroom32(x);
    log2_normalized(up32(x, shift), shift)
}

/// `2^(exp + frac)` for an integer part `0..=30` and a Q15 fraction.
pub fn pow2_of(exp: i16, frac_part: i16) -> i32 {
    let x = wide(frac_part, 32);
    let i = high(x) as i32;
    let a = low(x >> 1) & 0x7FFF;
    down32_rounded(grid_step(&tables::POW2, i, a), 30 - exp as i32)
}

/// `1/sqrt(x)` for `x > 0` in Q31 terms (narrowband form); `0x3FFFFFFF` for `x <= 0`.
pub fn inverse_sqrt(x: i32) -> i32 {
    if x <= 0 {
        return 0x3FFF_FFFF;
    }
    let shift = headroom32(x);
    let mut v = up32(x, shift);
    let mut e = 30 - shift;
    if e & 1 == 0 {
        v = down32(v, 1);
    }
    e = (e >> 1) + 1;
    let i = high(v >> 9) as i32 - 16;
    let a = low(v >> 10) & 0x7FFF;
    down32(grid_step(&tables::INVERSE_SQRT, i, a), e)
}

/// `sqrt(x)` of a Q31 value with an even pre-shift: `(root, shift)`; caller shifts the root back.
pub fn sqrt_with_shift(x: i32) -> (i32, i16) {
    if x <= 0 {
        return (0, 0);
    }
    let e = headroom32(x) & !1;
    let v = up32(x, e);
    let i = high(v >> 9) as i32 - 16;
    let a = low(v >> 10) & 0x7FFF;
    (grid_step(&tables::SQRT, i, a), e as i16)
}

/// `1/sqrt(frac * 2^exp)` for a normalized fraction, updated in place (wideband form).
pub fn inverse_sqrt_normalized(value: &mut i32, exp: &mut i16) {
    if *value <= 0 {
        *exp = 0;
        *value = 0x7FFF_FFFF;
        return;
    }
    if *exp & 1 == 1 {
        *value = down32(*value, 1);
    }
    *exp = negated(down(minus(*exp, 1), 1));
    let i = high(*value >> 9) as i32 - 16;
    let a = low(*value >> 10) & 0x7FFF;
    *value = grid_step(&tables::INVERSE_SQRT, i, a);
}

/// `1/sqrt(x)` in Q31 (wideband form).
pub fn inverse_sqrt_wide(x: i32) -> i32 {
    let shift = headroom32(x);
    let mut v = up32(x, shift);
    let mut e = (31 - shift) as i16;
    inverse_sqrt_normalized(&mut v, &mut e);
    up32(v, e as i32)
}

/// `sum(x[i] * y[i])` (plus 1, so never zero), normalized: `(value, exponent 0..=30)`.
pub fn normalized_dot(x: &[i16], y: &[i16], n: usize) -> (i32, i16) {
    let mut s = 1i32;
    for i in 0..n {
        s = acc(s, x[i], y[i]);
    }
    let shift = headroom32(s);
    (up32(s, shift), (30 - shift) as i16)
}
