//! `kernel_canvas`: the canvas's single-precision kernels (`../../kernels/draw`) against twins
//! written from their contracts, one sample at a time in single precision, nothing fused:
//! - `to8`: `v · 255 + 0.5`, clamped to 0..255 and truncated, NaN giving 0;
//! - `solid`: `d = s + d · (1 - s₃)` for every sample of every pixel;
//! - `solid_masked`: pixel `i` covered `m = cover · mask[i]`; where `m > 0`, `k = opacity · m`,
//!   `s = colour · k` and `d = s + d · (1 - s₃)`, elsewhere `d` kept.
//! Rows of 0 to 300 pixels; any samples, colours, coverage and opacity (0..1 mostly, but also
//! past it, negative, infinite and NaN, as damaged input gives), compared bit for bit (any NaN
//! matching any other).

use super::{Input, same};

unsafe extern "C" {
    fn dovo_draw_to8(src: *const f32, dst: *mut u8, n: usize);
    fn dovo_draw_solid(dst: *mut f32, n: usize, s: *const f32);
    fn dovo_draw_solid_masked(dst: *mut f32, n: usize, mask: *const f32, cover: f32, opacity: f32, colour: *const f32);
}

/// A sample: mostly 0..1 and its ends, sometimes any bits at all.
fn sample(input: &mut Input) -> f32 {
    match input.u8() % 8 {
        0 => 0.0,
        1 => 1.0,
        2 => f32::from_bits(input.u32()),
        3 => (input.u16() as f32 / 65535.0) * 4.0 - 2.0,
        _ => input.u16() as f32 / 65535.0,
    }
}

fn byte(v: f32) -> u8 {
    let v = v * 255.0 + 0.5;
    if !(v > 0.0) {
        0
    } else if v >= 255.0 {
        255
    } else {
        v as u8
    }
}

fn over(d: &mut [f32], s: [f32; 4]) {
    let keep = 1.0 - s[3];
    for c in 0..4 {
        d[c] = s[c] + d[c] * keep;
    }
}

/// The samples' bits, every NaN alike: which NaN an operation passes on is the compiler's and
/// the CPU's choice (operands of an add may be swapped), and any NaN is equally not a number.
fn bits(v: &[f32]) -> Vec<u32> {
    v.iter().map(|v| if v.is_nan() { f32::NAN.to_bits() } else { v.to_bits() }).collect()
}

pub fn check(input: &mut Input) {
    let n = input.range(0, 300) as usize;
    match input.u8() % 3 {
        0 => {
            let src: Vec<f32> = (0..n * 4).map(|_| sample(input)).collect();
            let mut got = vec![0u8; n * 4];
            unsafe { dovo_draw_to8(src.as_ptr(), got.as_mut_ptr(), n * 4) };
            let want: Vec<u8> = src.iter().map(|&v| byte(v)).collect();
            same("to8", &got, &want);
        }
        1 => {
            let s: [f32; 4] = std::array::from_fn(|_| sample(input));
            let dst: Vec<f32> = (0..n * 4).map(|_| sample(input)).collect();
            let mut got = dst.clone();
            unsafe { dovo_draw_solid(got.as_mut_ptr(), n, s.as_ptr()) };
            let mut want = dst;
            for d in want.chunks_exact_mut(4) {
                over(d, s);
            }
            same("solid", &bits(&got), &bits(&want));
        }
        _ => {
            let colour: [f32; 4] = std::array::from_fn(|_| sample(input));
            let (cover, opacity) = (sample(input), sample(input));
            let mask: Vec<f32> = (0..n).map(|_| sample(input)).collect();
            let dst: Vec<f32> = (0..n * 4).map(|_| sample(input)).collect();
            let mut got = dst.clone();
            unsafe { dovo_draw_solid_masked(got.as_mut_ptr(), n, mask.as_ptr(), cover, opacity, colour.as_ptr()) };
            let mut want = dst;
            for (d, &mk) in want.chunks_exact_mut(4).zip(&mask) {
                let m = cover * mk;
                if m > 0.0 {
                    let k = opacity * m;
                    over(d, colour.map(|c| c * k));
                }
            }
            same("solid_masked", &bits(&got), &bits(&want));
        }
    }
}
