//! Bit-exact integer arithmetic and LPC routines for the Opus SILK layer (RFC 6716 section 4.2).

use super::tables;

#[inline]
pub fn silk_mul_bb(a: i32, b: i32) -> i32 {
    ((a as i16) as i32).wrapping_mul((b as i16) as i32)
}

#[inline]
pub fn silk_mla_bb(a: i32, b: i32, c: i32) -> i32 {
    a.wrapping_add(silk_mul_bb(b, c))
}

#[inline]
pub fn silk_mul_wb(a: i32, b: i32) -> i32 {
    (((a as i64) * ((b as i16) as i64)) >> 16) as i32
}

#[inline]
pub fn silk_mla_wb(a: i32, b: i32, c: i32) -> i32 {
    a.wrapping_add(silk_mul_wb(b, c))
}

#[inline]
pub fn silk_mul_ww(a: i32, b: i32) -> i32 {
    (((a as i64) * (b as i64)) >> 16) as i32
}

#[inline]
pub fn silk_mla_ww(a: i32, b: i32, c: i32) -> i32 {
    a.wrapping_add(silk_mul_ww(b, c))
}

#[inline]
pub fn silk_mul_tt(a: i32, b: i32) -> i32 {
    (a >> 16).wrapping_mul(b >> 16)
}

#[inline]
pub fn silk_mul_mm(a: i32, b: i32) -> i32 {
    (((a as i64) * (b as i64)) >> 32) as i32
}

#[inline]
pub fn silk_shift_left(a: i32, s: usize) -> i32 {
    (a as u32).checked_shl(s as u32).unwrap_or(0) as i32
}

#[inline]
pub fn silk_shift_round(a: i32, s: usize) -> i32 {
    if s == 1 {
        (a >> 1).wrapping_add(a & 1)
    } else {
        ((a >> (s - 1)).wrapping_add(1)) >> 1
    }
}

#[inline]
pub fn silk_shift_round64(a: i64, s: usize) -> i64 {
    if s == 1 {
        (a >> 1).wrapping_add(a & 1)
    } else {
        ((a >> (s - 1)).wrapping_add(1)) >> 1
    }
}

#[inline]
pub fn silk_sat16(a: i32) -> i32 {
    a.clamp(-32768, 32767)
}

#[inline]
pub fn silk_limit(a: i32, l1: i32, l2: i32) -> i32 {
    if l1 > l2 {
        a.clamp(l2, l1)
    } else {
        a.clamp(l1, l2)
    }
}

#[inline]
pub fn silk_shift_left_sat(a: i32, s: usize) -> i32 {
    silk_shift_left(silk_limit(a, i32::MIN >> s, i32::MAX >> s), s)
}

#[inline]
pub fn silk_abs(a: i32) -> i32 {
    if a > 0 { a } else { 0i32.wrapping_sub(a) }
}

#[inline]
pub fn silk_clz(a: i32) -> isize {
    if a == 0 {
        32
    } else {
        (a as u32).leading_zeros() as isize
    }
}

#[inline]
pub fn silk_div(a: i32, b: i32) -> i32 {
    if b == 0 {
        return 0;
    }
    if b == -1 {
        return 0i32.wrapping_sub(a);
    }
    a / b
}

#[inline]
pub fn silk_random(seed: i32) -> i32 {
    907_633_515i32.wrapping_add(seed.wrapping_mul(196_314_165))
}

#[inline]
pub fn silk_clz_fraction(a: i32) -> (i32, i32) {
    let zeros = silk_clz(a);
    let x = a as u32;
    let rotation = 24 - zeros;
    let rotated = if rotation == 0 {
        x
    } else if rotation < 0 {
        x.checked_shl((-rotation) as u32).unwrap_or(0)
            | x.checked_shr((32 + rotation) as u32).unwrap_or(0)
    } else {
        x.checked_shl((32 - rotation) as u32).unwrap_or(0)
            | x.checked_shr(rotation as u32).unwrap_or(0)
    };
    (zeros as i32, (rotated as i32) & 0x7F)
}

pub fn silk_sqrt_approx(x: i32) -> i32 {
    if x <= 0 {
        return 0;
    }
    let (lz, fraction) = silk_clz_fraction(x);
    let mut y: i32 = if (lz & 1) != 0 { 32768 } else { 46214 };
    y >>= lz >> 1;
    silk_mla_wb(y, y, silk_mul_bb(213, fraction))
}

pub fn silk_inverse(b: i32, q: isize) -> i32 {
    let headroom = silk_clz(silk_abs(b)) - 1;
    let normalized = silk_shift_left(b, headroom as usize);
    let inverse = silk_div(i32::MAX >> 2, normalized >> 16);
    let mut result = silk_shift_left(inverse, 16);
    let error = silk_shift_left((1i32 << 29).wrapping_sub(silk_mul_wb(normalized, inverse)), 3);
    result = silk_mla_ww(result, error, inverse);
    let shift = 61 - headroom - q;
    if shift <= 0 {
        return silk_shift_left_sat(result, (-shift) as usize);
    }
    if shift < 32 { result >> shift } else { 0 }
}

pub fn silk_divide(a: i32, b: i32, q: isize) -> i32 {
    let a_headroom = silk_clz(silk_abs(a)) - 1;
    let mut a_normalized = silk_shift_left(a, a_headroom as usize);
    let b_headroom = silk_clz(silk_abs(b)) - 1;
    let b_normalized = silk_shift_left(b, b_headroom as usize);
    let inverse = silk_div(i32::MAX >> 2, b_normalized >> 16);
    let mut result = silk_mul_wb(a_normalized, inverse);
    a_normalized = a_normalized.wrapping_sub(silk_shift_left(silk_mul_mm(b_normalized, result), 3));
    result = silk_mla_wb(result, a_normalized, inverse);
    let shift = 29 + a_headroom - b_headroom - q;
    if shift < 0 {
        return silk_shift_left_sat(result, (-shift) as usize);
    }
    if shift < 32 { result >> shift } else { 0 }
}

pub fn silk_log2_lin(x: i32) -> i32 {
    if x < 0 {
        return 0;
    }
    if x >= 3967 {
        return i32::MAX;
    }
    let mut out = silk_shift_left(1, (x >> 7) as usize);
    let fraction = x & 0x7F;
    let curve = silk_mla_wb(fraction, silk_mul_bb(fraction, 128 - fraction), -174);
    if x < 2048 {
        out = out.wrapping_add((out.wrapping_mul(curve)) >> 7);
    } else {
        out = out.wrapping_add((out >> 7).wrapping_mul(curve));
    }
    out
}

pub fn silk_energy(x: &[i16]) -> (i32, isize) {
    let count = x.len();
    let pass = |shift: usize, start: u32| -> u32 {
        let mut energy = start;
        let mut i = 0usize;
        while i + 1 < count {
            let x0 = x[i] as i32;
            let x1 = x[i + 1] as i32;
            let t = ((x0.wrapping_mul(x0)) as u32).wrapping_add((x1.wrapping_mul(x1)) as u32);
            energy = energy.wrapping_add(t.checked_shr(shift as u32).unwrap_or(0));
            i += 2;
        }
        if i < count {
            let xi = x[i] as i32;
            energy = energy.wrapping_add(
                ((xi.wrapping_mul(xi)) as u32)
                    .checked_shr(shift as u32)
                    .unwrap_or(0),
            );
        }
        energy
    };
    let mut shift = (31 - silk_clz(count as i32)).max(0);
    let first = pass(shift as usize, count as u32) as i32;
    shift = (shift + 3 - silk_clz(first)).max(0);
    (pass(shift as usize, 0) as i32, shift)
}

pub fn lpc_expand(a: &mut [i32], order: usize, mut chirp: i32) {
    let step = chirp.wrapping_sub(65536);
    for slot in &mut a[..order - 1] {
        *slot = (silk_shift_round(chirp.wrapping_mul(*slot), 16) as i16) as i32;
        chirp = chirp.wrapping_add(silk_shift_round(chirp.wrapping_mul(step), 16));
    }
    a[order - 1] = (silk_shift_round(chirp.wrapping_mul(a[order - 1]), 16) as i16) as i32;
}

pub fn lpc_expand32(a: &mut [i32], order: usize, mut chirp: i32) {
    let step = chirp.wrapping_sub(65536);
    for slot in &mut a[..order - 1] {
        *slot = silk_mul_ww(chirp, *slot);
        chirp = chirp.wrapping_add(silk_shift_round(chirp.wrapping_mul(step), 16));
    }
    a[order - 1] = silk_mul_ww(chirp, a[order - 1]);
}

pub fn lpc_inverse_gain(a: &[i32], order: usize) -> i32 {
    let mut work = [0i32; 16];
    let mut dc = 0i32;
    for k in 0..order {
        dc = dc.wrapping_add(a[k]);
        work[k] = silk_shift_left(a[k], 12);
    }
    if dc >= 4096 {
        return 0;
    }
    let limit = 16_773_022i32;
    let minimum = 107_374i32;
    let mut gain = 1i32 << 30;
    let mut k = order - 1;
    while k > 0 {
        if work[k] > limit || work[k] < -limit {
            return 0;
        }
        let rc = 0i32.wrapping_sub(silk_shift_left(work[k], 7));
        let rc_mult1 = (1i32 << 30).wrapping_sub(silk_mul_mm(rc, rc));
        gain = silk_shift_left(silk_mul_mm(gain, rc_mult1), 2);
        if gain < minimum {
            return 0;
        }
        let mult2_q = 32 - silk_clz(silk_abs(rc_mult1));
        let rc_mult2 = silk_inverse(rc_mult1, mult2_q + 30);
        for n in 0..((k + 1) >> 1) {
            let t1 = work[n];
            let t2 = work[k - n - 1];
            let p1 = silk_shift_round64((t2 as i64) * (rc as i64), 31) as i32;
            let v1 = silk_shift_round64(
                (t1.saturating_sub(p1) as i64) * (rc_mult2 as i64),
                mult2_q as usize,
            );
            if v1 > i32::MAX as i64 || v1 < i32::MIN as i64 {
                return 0;
            }
            work[n] = v1 as i32;
            let p2 = silk_shift_round64((t1 as i64) * (rc as i64), 31) as i32;
            let v2 = silk_shift_round64(
                (t2.saturating_sub(p2) as i64) * (rc_mult2 as i64),
                mult2_q as usize,
            );
            if v2 > i32::MAX as i64 || v2 < i32::MIN as i64 {
                return 0;
            }
            work[k - n - 1] = v2 as i32;
        }
        k -= 1;
    }
    if work[0] > limit || work[0] < -limit {
        return 0;
    }
    let rc = 0i32.wrapping_sub(silk_shift_left(work[0], 7));
    let rc_mult1 = (1i32 << 30).wrapping_sub(silk_mul_mm(rc, rc));
    gain = silk_shift_left(silk_mul_mm(gain, rc_mult1), 2);
    if gain < minimum { 0 } else { gain }
}

const ORDER_16: [usize; 16] = [0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1];
const ORDER_10: [usize; 10] = [0, 9, 6, 3, 4, 5, 8, 1, 2, 7];

fn lpc_polynomial(out: &mut [i32; 9], cosines: &[i32; 16], start: usize, half: usize) {
    out[0] = 1i32 << 16;
    out[1] = 0i32.wrapping_sub(cosines[start]);
    for k in 1..half {
        let f = cosines[start + 2 * k] as i64;
        out[k + 1] = silk_shift_left(out[k - 1], 1)
            .wrapping_sub(silk_shift_round64(f * (out[k] as i64), 16) as i32);
        for n in (2..=k).rev() {
            out[n] = out[n]
                .wrapping_add(out[n - 2])
                .wrapping_sub(silk_shift_round64(f * (out[n - 1] as i64), 16) as i32);
        }
        out[1] = out[1].wrapping_sub(f as i32);
    }
}

fn lpc_fit(a: &mut [i32], order: usize) -> [i32; 16] {
    let mut out = [0i32; 16];
    let mut round = 0usize;
    while round < 10 {
        let mut max_abs = 0i32;
        let mut index = 0usize;
        for (k, &ak) in a[..order].iter().enumerate() {
            let v = silk_abs(ak);
            if v > max_abs {
                max_abs = v;
                index = k;
            }
        }
        max_abs = silk_shift_round(max_abs, 5);
        if max_abs <= 32767 {
            break;
        }
        max_abs = max_abs.min(163_838);
        let chirp = 65470i32.wrapping_sub(silk_div(
            silk_shift_left(max_abs.wrapping_sub(32767), 14),
            (max_abs.wrapping_mul((index + 1) as i32)) >> 2,
        ));
        lpc_expand32(a, order, chirp);
        round += 1;
    }
    if round == 10 {
        for k in 0..order {
            out[k] = silk_sat16(silk_shift_round(a[k], 5));
            a[k] = silk_shift_left(out[k], 5);
        }
    } else {
        for k in 0..order {
            out[k] = (silk_shift_round(a[k], 5) as i16) as i32;
        }
    }
    out
}

pub fn lpc_from_lsf(lsf: &[i32], order: usize) -> [i32; 16] {
    let ordering: &[usize] = if order == 16 { &ORDER_16 } else { &ORDER_10 };
    let table = tables::SILK_LSF_COSINE;
    let mut cosines = [0i32; 16];
    for k in 0..order {
        let whole = (lsf[k] >> 8) as usize;
        let fraction = lsf[k] - ((whole as i32) << 8);
        let value = table[whole];
        let delta = table[whole + 1] - value;
        cosines[ordering[k]] = silk_shift_round(
            silk_shift_left(value, 8).wrapping_add(delta.wrapping_mul(fraction)),
            4,
        );
    }
    let half = order >> 1;
    let mut p = [0i32; 9];
    let mut q = [0i32; 9];
    lpc_polynomial(&mut p, &cosines, 0, half);
    lpc_polynomial(&mut q, &cosines, 1, half);
    let mut a32 = [0i32; 16];
    for k in 0..half {
        let pt = p[k + 1].wrapping_add(p[k]);
        let qt = q[k + 1].wrapping_sub(q[k]);
        a32[k] = 0i32.wrapping_sub(qt).wrapping_sub(pt);
        a32[order - k - 1] = qt.wrapping_sub(pt);
    }
    let mut a = lpc_fit(&mut a32, order);
    let mut i = 0usize;
    while lpc_inverse_gain(&a, order) == 0 && i < 16 {
        lpc_expand32(&mut a32, order, 65536i32.wrapping_sub(silk_shift_left(2, i)));
        for k in 0..order {
            a[k] = (silk_shift_round(a32[k], 5) as i16) as i32;
        }
        i += 1;
    }
    a
}

pub fn lpc_analysis(
    out: &mut [i16],
    input: &[i16],
    a: &[i32],
    length: usize,
    order: usize,
) {
    out[..order].fill(0);
    for ix in order..length {
        let mut sum = 0i32;
        for j in 0..order {
            sum = sum.wrapping_add((input[ix - 1 - j] as i32).wrapping_mul((a[j] as i16) as i32));
        }
        sum = silk_shift_left(input[ix] as i32, 12).wrapping_sub(sum);
        out[ix] = silk_sat16(silk_shift_round(sum, 12)) as i16;
    }
}
