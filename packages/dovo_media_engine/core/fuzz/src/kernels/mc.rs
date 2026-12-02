//! `kernel_mc`: motion compensation of the VC-1 (bicubic quarter-sample and bilinear half-sample
//! luma, eighth-sample chroma; SMPTE 421M 8.3.6-8.3.7), MPEG-4 Part 2 / H.263 (half-sample,
//! quarter-sample with mirrored block edges, one-point GMC bilinear; ISO/IEC 14496-2 7.6),
//! MPEG-1/2 (half-sample; ISO/IEC 13818-2 7.6.4) and WMV 7/8 (mspel) decoders.
//!
//! The source block gets exactly the margin each mode's taps reach; block sizes and phases are
//! the ones the decoders use.

use dovo_core::kernels as k;

use super::{clamp_u8, same, Input, Margin, Plane};

fn pixels(input: &mut Input, w: usize, h: usize, m: Margin) -> Plane<u8> {
    Plane::new(input, w, h, m, |i| i.edgy(0, 255) as u8)
}

/// Writes `v` (clamped) or its rounded average with what is there.
fn emit(dst: &mut Plane<u8>, x: usize, y: usize, v: i32, avg: bool) {
    let i = dst.at(x as isize, y as isize);
    let s = clamp_u8(v) as i32;
    dst.data[i] = if avg { ((s + dst.data[i] as i32 + 1) >> 1) as u8 } else { s as u8 };
}

pub fn check(input: &mut Input) {
    match input.u8() % 8 {
        0 => vc1_bicubic(input),
        1 => {
            let size = input.pick(&[8usize, 16]);
            let (hx, hy, rnd, avg) = (input.bool(), input.bool(), input.range(0, 1) as i32, input.bool());
            let src = pixels(input, size, size, Margin { right: hx as usize, bottom: hy as usize, ..Margin::NONE });
            let mut d = pixels(input, size, size, Margin::NONE);
            let mut e = d.clone();
            let mut s = src.clone();
            unsafe {
                k::dovo_vc1_halfpel(d.ptr(), d.stride as isize, s.ptr(), s.stride as isize, size as i32, hx as i32, hy as i32, rnd, avg as i32)
            };
            for y in 0..size {
                for x in 0..size {
                    let p = |dx: isize, dy: isize| src.data[src.at(x as isize + dx, y as isize + dy)] as i32;
                    let v = match (hx, hy) {
                        (false, false) => p(0, 0),
                        (true, false) => (p(0, 0) + p(1, 0) + 1 - rnd) >> 1,
                        (false, true) => (p(0, 0) + p(0, 1) + 1 - rnd) >> 1,
                        (true, true) => (p(0, 0) + p(1, 0) + p(0, 1) + p(1, 1) + 2 - rnd) >> 2,
                    };
                    emit(&mut e, x, y, v, avg);
                }
            }
            same("vc1 halfpel", &d.data, &e.data);
        }
        2 => {
            let (w, h) = (input.pick(&[4usize, 8]), input.range(1, 8) as usize);
            let (x8, y8) = (input.range(0, 7) as i32, input.range(0, 7) as i32);
            let (rnd, avg) = (input.range(0, 1) as i32, input.bool());
            let src = pixels(input, w, h, Margin { right: 1, bottom: 1, ..Margin::NONE });
            let mut d = pixels(input, w, h, Margin::NONE);
            let mut e = d.clone();
            let mut s = src.clone();
            unsafe {
                k::dovo_vc1_chroma(d.ptr(), d.stride as isize, s.ptr(), s.stride as isize, w as i32, h as i32, x8, y8, rnd, avg as i32)
            };
            let (a, b, c, dd) = ((8 - x8) * (8 - y8), x8 * (8 - y8), (8 - x8) * y8, x8 * y8);
            let round = if rnd == 0 { 32 } else { 28 };
            for y in 0..h {
                for x in 0..w {
                    let p = |dx: isize, dy: isize| src.data[src.at(x as isize + dx, y as isize + dy)] as i32;
                    let v = (a * p(0, 0) + b * p(1, 0) + c * p(0, 1) + dd * p(1, 1) + round) >> 6;
                    emit(&mut e, x, y, v, avg);
                }
            }
            same("vc1 chroma", &d.data, &e.data);
        }
        3 => {
            let (w, h) = (input.pick(&[8usize, 16]), input.range(1, 16) as usize);
            let (dx, dy, rounding, average) = (input.bool(), input.bool(), input.range(0, 1) as i32, input.bool());
            let src = pixels(input, w, h, Margin { right: dx as usize, bottom: dy as usize, ..Margin::NONE });
            let mut d = pixels(input, w, h, Margin::NONE);
            let mut e = d.clone();
            let mut s = src.clone();
            unsafe {
                k::dovo_m4v_halfpel(s.ptr(), s.stride as isize, d.ptr(), d.stride as isize, w as i32, h as i32, dx as i32, dy as i32, rounding, average as i32)
            };
            for y in 0..h {
                for x in 0..w {
                    let p = |ox: isize, oy: isize| src.data[src.at(x as isize + ox, y as isize + oy)] as i32;
                    let v = match (dx, dy) {
                        (false, false) => p(0, 0),
                        (true, false) => (p(0, 0) + p(1, 0) + 1 - rounding) >> 1,
                        (false, true) => (p(0, 0) + p(0, 1) + 1 - rounding) >> 1,
                        (true, true) => (p(0, 0) + p(1, 0) + p(0, 1) + p(1, 1) + 2 - rounding) >> 2,
                    };
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = if average { ((e.data[i] as i32 + v + 1) >> 1) as u8 } else { v as u8 };
                }
            }
            same("m4v halfpel", &d.data, &e.data);
        }
        4 => m4v_qpel(input),
        5 => {
            let (w, h) = (input.range(1, 16) as usize, input.range(1, 16) as usize);
            let shift = input.range(1, 4) as i32;
            let (fx, fy) = (input.range(0, (1 << shift) - 1) as i32, input.range(0, (1 << shift) - 1) as i32);
            let rounding = input.range(0, 1) as i32;
            let src = pixels(input, w, h, Margin { right: 1, bottom: 1, ..Margin::NONE });
            let mut d = pixels(input, w, h, Margin::NONE);
            let mut e = d.clone();
            let mut s = src.clone();
            unsafe {
                k::dovo_m4v_bilinear(s.ptr(), s.stride as isize, d.ptr(), d.stride as isize, w as i32, h as i32, fx, fy, shift, rounding)
            };
            let one = 1 << shift;
            let (a, b, c, dd) = ((one - fx) * (one - fy), fx * (one - fy), (one - fx) * fy, fx * fy);
            let bias = (1 << (2 * shift - 1)) - rounding;
            for y in 0..h {
                for x in 0..w {
                    let p = |ox: isize, oy: isize| src.data[src.at(x as isize + ox, y as isize + oy)] as i32;
                    let v = (a * p(0, 0) + b * p(1, 0) + c * p(0, 1) + dd * p(1, 1) + bias) >> (2 * shift);
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = v as u8;
                }
            }
            same("m4v bilinear", &d.data, &e.data);
        }
        6 => {
            let (w, h) = (input.pick(&[4usize, 8, 16]), input.range(1, 16) as usize);
            let (hx, hy, average) = (input.bool(), input.bool(), input.bool());
            let src = pixels(input, w, h, Margin { right: hx as usize, bottom: hy as usize, ..Margin::NONE });
            let mut d = pixels(input, w, h, Margin::NONE);
            let mut e = d.clone();
            let mut s = src.clone();
            unsafe {
                k::dovo_mpeg2_mc_u8(s.ptr(), s.stride as isize, d.ptr(), d.stride as isize, w as i32, h as i32, hx as i32, hy as i32, average as i32)
            };
            for y in 0..h {
                for x in 0..w {
                    let p = |ox: isize, oy: isize| src.data[src.at(x as isize + ox, y as isize + oy)] as i32;
                    let v = match (hx, hy) {
                        (false, false) => p(0, 0),
                        (true, false) => (p(0, 0) + p(1, 0) + 1) >> 1,
                        (false, true) => (p(0, 0) + p(0, 1) + 1) >> 1,
                        (true, true) => (p(0, 0) + p(1, 0) + p(0, 1) + p(1, 1) + 2) >> 2,
                    };
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = if average { ((e.data[i] as i32 + v + 1) >> 1) as u8 } else { v as u8 };
                }
            }
            same("mpeg2 mc", &d.data, &e.data);
        }
        _ => wmv_mspel(input),
    }
}

/// The VC-1 bicubic taps at quarter (1, 3) and half (2) positions.
fn vc1_tap(m: i32, a: i32, b: i32, c: i32, d: i32) -> i32 {
    match m {
        1 => -4 * a + 53 * b + 18 * c - 3 * d,
        2 => 9 * (b + c) - a - d,
        _ => -3 * a + 18 * b + 53 * c - 4 * d,
    }
}

fn vc1_bicubic(input: &mut Input) {
    let size = input.pick(&[8usize, 16]);
    let (fx, fy) = (input.range(0, 3) as i32, input.range(0, 3) as i32);
    let (rnd, avg) = (input.range(0, 1) as i32, input.bool());
    let (h, v) = ((fx != 0) as usize, (fy != 0) as usize);
    let src = pixels(input, size, size, Margin { left: h, right: 2 * h, top: v, bottom: 2 * v });
    let mut d = pixels(input, size, size, Margin::NONE);
    let mut e = d.clone();
    let mut s = src.clone();
    unsafe {
        k::dovo_vc1_bicubic(d.ptr(), d.stride as isize, s.ptr(), s.stride as isize, size as i32, fx, fy, rnd, avg as i32)
    };
    let p = |x: isize, y: isize| src.data[src.at(x, y)] as i32;
    let (n, sz) = (size as isize, size);
    if fx == 0 && fy == 0 {
        for y in 0..sz {
            for x in 0..sz {
                emit(&mut e, x, y, p(x as isize, y as isize), avg);
            }
        }
    } else if fx == 0 || fy == 0 {
        // One direction: rounding 32 - rnd horizontally, 32 - (1 - rnd) vertically (8 at half).
        let m = fx.max(fy);
        let (round, shift) = if m == 2 { (8, 4) } else { (32, 6) };
        let r = if fy == 0 { round - rnd } else { round - (1 - rnd) };
        for y in 0..n {
            for x in 0..n {
                let t = |k: isize| if fy == 0 { p(x + k, y) } else { p(x, y + k) };
                let v = (vc1_tap(m, t(-1), t(0), t(1), t(2)) + r) >> shift;
                emit(&mut e, x as usize, y as usize, v, avg);
            }
        }
    } else {
        // Vertical first into 16-bit intermediates, then horizontal with 64 - rnd and >> 7.
        let shift_of = |f: i32| [0, 5, 1, 5][f as usize];
        let shift = (shift_of(fx) + shift_of(fy)) >> 1;
        let r1 = (1 << (shift - 1)) + rnd - 1;
        let r2 = 64 - rnd;
        let mut t = vec![0i32; sz * (sz + 3)];
        for y in 0..n {
            for x in -1..n + 2 {
                let v = (vc1_tap(fy, p(x, y - 1), p(x, y), p(x, y + 1), p(x, y + 2)) + r1) >> shift;
                t[y as usize * (sz + 3) + (x + 1) as usize] = v as i16 as i32;
            }
        }
        for y in 0..sz {
            for x in 0..sz {
                let q = |k: usize| t[y * (sz + 3) + x + k];
                let v = (vc1_tap(fx, q(0), q(1), q(2), q(3)) + r2) >> 7;
                emit(&mut e, x, y, v, avg);
            }
        }
    }
    same("vc1 bicubic", &d.data, &e.data);
}

/// The MPEG-4 half-sample filter (20, -6, 3, -1 on each side) between `e(0)` and `e(1)`.
fn m4v_half(e: impl Fn(isize) -> i32, rounding: i32) -> i32 {
    let sum = 20 * (e(0) + e(1)) - 6 * (e(-1) + e(2)) + 3 * (e(-2) + e(3)) - (e(-3) + e(4));
    ((sum + 16 - rounding) >> 5).clamp(0, 255)
}

/// Sample `k` of a line of `n + 1` samples, mirrored past both ends.
fn mirror(k: isize, n: isize) -> isize {
    if k < 0 {
        -1 - k
    } else if k > n {
        2 * n + 1 - k
    } else {
        k
    }
}

fn m4v_qpel(input: &mut Input) {
    let (width, height) = (input.pick(&[8usize, 16]), input.pick(&[8usize, 16]));
    let (qx, qy) = (input.range(0, 3) as i32, input.range(0, 3) as i32);
    let qy = if qx == 0 && qy == 0 { 1 } else { qy };
    let (rounding, average) = (input.range(0, 1) as i32, input.bool());
    let src = pixels(input, width, height, Margin { right: 1, bottom: 1, ..Margin::NONE });
    let mut d = pixels(input, width, height, Margin::NONE);
    let mut e = d.clone();
    let mut s = src.clone();
    unsafe {
        k::dovo_m4v_qpel(s.ptr(), s.stride as isize, d.ptr(), d.stride as isize, width as i32, height as i32, qx, qy, rounding, average as i32)
    };
    let (w, h) = (width as isize, height as isize);
    // Quarter position q between `at(0)` and `at(1)` given the half-sample value there.
    let quarter = |q: i32, near: i32, far: i32, half: i32| match q {
        1 => (near + half + 1 - rounding) >> 1,
        2 => half,
        _ => (far + half + 1 - rounding) >> 1,
    };
    // Horizontal pass over height + 1 rows.
    let mut rows = vec![0i32; (width + 1) * (height + 1)];
    for y in 0..=h {
        let line = |k: isize| src.data[src.at(mirror(k, w), y)] as i32;
        for x in 0..w {
            rows[y as usize * (width + 1) + x as usize] = if qx == 0 {
                line(x)
            } else {
                quarter(qx, line(x), line(x + 1), m4v_half(|k| line(x + k), rounding))
            };
        }
    }
    for y in 0..h {
        for x in 0..w {
            let col = |k: isize| rows[mirror(k, h) as usize * (width + 1) + x as usize];
            let v = if qy == 0 { col(y) } else { quarter(qy, col(y), col(y + 1), m4v_half(|k| col(y + k), rounding)) };
            let i = e.at(x, y);
            e.data[i] = if average { ((e.data[i] as i32 + v + 1) >> 1) as u8 } else { v as u8 };
        }
    }
    same("m4v qpel", &d.data, &e.data);
}

fn wmv_mspel(input: &mut Input) {
    let dxy = input.range(0, 7) as i32;
    let (hm, vm) = match dxy {
        0 => (false, false),
        1..=3 => (true, false),
        4 => (false, true),
        _ => (true, true),
    };
    let m = Margin { left: hm as usize, right: 2 * hm as usize, top: vm as usize, bottom: 2 * vm as usize };
    // Source and destination share one stride, as the decoder's pictures do.
    let src = pixels(input, 8, 8, m);
    let mut d = Plane { data: vec![0u8; 7 * src.stride + 8], origin: 0, stride: src.stride };
    for v in d.data.iter_mut() {
        *v = input.u8();
    }
    let mut e = d.clone();
    let mut s = src.clone();
    unsafe { k::dovo_wmv_mspel(dxy, d.ptr(), s.ptr(), s.stride as isize) };
    let p = |x: isize, y: isize| src.data[src.at(x, y)] as i32;
    let lowpass = |a: i32, b: i32, c: i32, d: i32| ((9 * (b + c) - (a + d) + 8) >> 4).clamp(0, 255);
    let horizontal = |x: isize, y: isize| lowpass(p(x - 1, y), p(x, y), p(x + 1, y), p(x + 2, y));
    let vertical = |x: isize, y: isize| lowpass(p(x, y - 1), p(x, y), p(x, y + 1), p(x, y + 2));
    // Both: horizontal first over rows -1..=9, then vertical over those.
    let both = |x: isize, y: isize| {
        lowpass(horizontal(x, y - 1), horizontal(x, y), horizontal(x, y + 1), horizontal(x, y + 2))
    };
    let avg = |a: i32, b: i32| (a + b + 1) >> 1;
    for y in 0..8 {
        for x in 0..8 {
            let v = match dxy {
                0 => p(x, y),
                1 => avg(p(x, y), horizontal(x, y)),
                2 => horizontal(x, y),
                3 => avg(p(x + 1, y), horizontal(x, y)),
                4 => vertical(x, y),
                5 => avg(vertical(x, y), both(x, y)),
                7 => avg(vertical(x + 1, y), both(x, y)),
                _ => both(x, y),
            };
            let i = e.at(x, y);
            e.data[i] = v as u8;
        }
    }
    same("wmv mspel", &d.data, &e.data);
}
