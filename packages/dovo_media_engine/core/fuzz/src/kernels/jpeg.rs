//! `kernel_jpeg`: the JPEG kernels of `../../kernels/image` (8-bit samples) against twins written
//! from the transform and colour equations:
//!
//! - inverse DCT: any coefficients and quantisation steps (signed 16-bit, as damaged files give
//!   them); the kernel either writes what the twin writes or declines and writes nothing;
//! - forward DCT of any samples, and quantising any coefficient below 2^15 by steps 1 to 255;
//! - the nonzero mask of any block;
//! - RGB (or BGR, 3 or 4 channels) to Y'CbCr, Y'CbCr to RGB, and 2:1 upsampling across and both
//!   ways, rows of 1 (3 for upsampling) to 300 samples.

use super::{Input, same};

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
}

pub fn check(input: &mut Input) {
    match input.u8() % 8 {
        0 => idct(input),
        7 => idct4(input),
        1 => fdct_quantise(input),
        2 => nonzero(input),
        3 => rgb_ycc(input),
        4 => ycc_rgb(input),
        5 => up_h2v1(input),
        _ => up_h2v2(input),
    }
}

// ---------------------------------------------------------------------------------------------
// Transforms: the separable 8-point DCT in 13-bit fixed point, 2 extra bits between the passes.

const BITS: u32 = 13;
const PASS: u32 = 2;

// Products of cosines and sines times 2^13, named by their value (F1_175 is 1.175...).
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

fn round_shift(x: i64, n: u32) -> i64 {
    (x + (1 << (n - 1))) >> n
}

/// The 8-point inverse transform of `x`, results times 2^13.
fn inverse8(x: [i64; 8]) -> [i64; 8] {
    let rot = (x[2] + x[6]) * F0_541;
    let e3 = rot + x[2] * F0_765;
    let e2 = rot - x[6] * F1_847;
    let e0 = (x[0] + x[4]) << BITS;
    let e1 = (x[0] - x[4]) << BITS;
    let even = [e0 + e3, e1 + e2, e1 - e2, e0 - e3];
    let (p, q, r, s) = (x[7], x[5], x[3], x[1]);
    let all = (p + r + q + s) * F1_175;
    let pr = (p + r) * -F1_961 + all;
    let qs = (q + s) * -F0_390 + all;
    let ps = (p + s) * -F0_899;
    let qr = (q + r) * -F2_562;
    let odd = [s * F1_501 + ps + qs, r * F3_072 + qr + pr, q * F2_053 + qr + qs, p * F0_298 + ps + pr];
    std::array::from_fn(|i| if i < 4 { even[i] + odd[i] } else { even[7 - i] - odd[7 - i] })
}

/// Centred values to samples: clamped, and far-out values wrapped as the decoder's 1024-entry
/// table does (only damaged data reaches them).
fn to_sample(v: i64) -> u8 {
    let j = (v & 1023) as i32;
    match j {
        0..128 => (j + 128) as u8,
        128..512 => 255,
        512..896 => 0,
        _ => (j - 896) as u8,
    }
}

fn idct_twin(coef: &[i16; 64], quant: &[i16; 64]) -> [u8; 64] {
    let mut mid = [0i64; 64];
    for c in 0..8 {
        let col = inverse8(std::array::from_fn(|r| coef[r * 8 + c] as i64 * quant[r * 8 + c] as i64));
        for r in 0..8 {
            mid[r * 8 + c] = round_shift(col[r], BITS - PASS);
        }
    }
    let mut out = [0u8; 64];
    for r in 0..8 {
        let row = inverse8(std::array::from_fn(|c| mid[r * 8 + c]));
        for c in 0..8 {
            out[r * 8 + c] = to_sample(round_shift(row[c], BITS + PASS + 3));
        }
    }
    out
}

/// A block and quantisation table: realistic ones keep to the values valid files give; the rest
/// take any 16-bit values.
fn block(input: &mut Input) -> ([i16; 64], [i16; 64]) {
    let (cmax, qmax) = match input.u8() % 4 {
        0 => (64, 64),
        1 => (1023, 8),
        2 => (2047, 255),
        _ => (32768, 32768),
    };
    let density = input.u8() % 65;
    let mut coef = [0i16; 64];
    for c in coef.iter_mut() {
        if input.u8() % 64 < density {
            *c = input.edgy(-cmax, cmax - 1) as i16;
        }
    }
    let quant: [i16; 64] = std::array::from_fn(|_| input.edgy(if qmax > 255 { -qmax } else { 1 }, qmax - 1) as i16);
    (coef, quant)
}

fn idct(input: &mut Input) {
    let (coef, quant) = block(input);
    let qbig = quant.iter().map(|&q| (q as i32).abs()).max().unwrap_or(0);
    let stride = input.range(8, 24) as usize;
    let fill = input.u8();
    let mut out = vec![fill; 7 * stride + 8];
    let done = unsafe { dovo_img_jpeg_idct(coef.as_ptr(), quant.as_ptr(), qbig, out.as_mut_ptr(), stride as isize) };
    if done == 0 {
        assert!(out.iter().all(|&v| v == fill), "idct declined but wrote");
        return;
    }
    let want = idct_twin(&coef, &quant);
    let mut twin = vec![fill; 7 * stride + 8];
    for r in 0..8 {
        twin[r * stride..r * stride + 8].copy_from_slice(&want[r * 8..r * 8 + 8]);
    }
    same("idct", &out, &twin);
}

/// The reduced inverse transform: output k is the dot product of row k with inputs 0 to 7 (4
/// unused), times 2^14 (the decoder's 13-bit constants, its even part shifted one bit further).
const REDUCED: [[i64; 8]; 4] = [
    [16384, 20995, 15137, 7373, 0, -4926, -6270, -4176],
    [16384, 8697, -15137, -17799, 0, 11893, 6270, -1730],
    [16384, -8697, -15137, 17799, 0, -11893, 6270, 1730],
    [16384, -20995, 15137, -7373, 0, 4926, -6270, 4176],
];

fn idct4_twin(coef: &[i16; 64], quant: &[i16; 64]) -> [u8; 16] {
    let dot = |row: &[i64; 8], x: &dyn Fn(usize) -> i64| row.iter().enumerate().map(|(i, k)| k * x(i)).sum::<i64>();
    // Columns (all but column 4) to 4 rows, 2 extra bits kept; then each row to 4 samples.
    let mut mid = [[0i64; 8]; 4];
    for c in (0..8).filter(|&c| c != 4) {
        for (r, row) in REDUCED.iter().enumerate() {
            mid[r][c] = round_shift(dot(row, &|i| coef[i * 8 + c] as i64 * quant[i * 8 + c] as i64), BITS + 1 - PASS);
        }
    }
    let mut out = [0u8; 16];
    for r in 0..4 {
        for (c, row) in REDUCED.iter().enumerate() {
            out[r * 4 + c] = to_sample(round_shift(dot(row, &|i| mid[r][i]), BITS + 1 + PASS + 3));
        }
    }
    out
}

fn idct4(input: &mut Input) {
    let (coef, quant) = block(input);
    let stride = input.range(4, 20) as usize;
    let fill = input.u8();
    let mut out = vec![fill; 3 * stride + 4];
    let done = unsafe { dovo_img_jpeg_idct4(coef.as_ptr(), quant.as_ptr(), out.as_mut_ptr(), stride as isize) };
    if done == 0 {
        assert!(out.iter().all(|&v| v == fill), "idct4 declined but wrote");
        return;
    }
    let want = idct4_twin(&coef, &quant);
    let mut twin = vec![fill; 3 * stride + 4];
    for r in 0..4 {
        twin[r * stride..r * stride + 4].copy_from_slice(&want[r * 4..r * 4 + 4]);
    }
    same("idct4", &out, &twin);
}

/// The 8-point forward transform of `x`: outputs 0 and 4 unscaled, the others times 2^13.
fn forward8(x: [i64; 8]) -> [i64; 8] {
    let s: [i64; 4] = std::array::from_fn(|i| x[i] + x[7 - i]);
    let d: [i64; 4] = std::array::from_fn(|i| x[i] - x[7 - i]);
    let (a, b) = (s[0] + s[3], s[1] + s[2]);
    let (e, f) = (s[0] - s[3], s[1] - s[2]);
    let rot = (e + f) * F0_541;
    let (p, q, r, t) = (d[3], d[2], d[1], d[0]);
    let all = (p + r + q + t) * F1_175;
    let pr = (p + r) * -F1_961 + all;
    let qt = (q + t) * -F0_390 + all;
    let pt = (p + t) * -F0_899;
    let qr = (q + r) * -F2_562;
    [a + b, t * F1_501 + pt + qt, rot + e * F0_765, r * F3_072 + qr + pr, a - b, q * F2_053 + qr + qt, rot - f * F1_847, p * F0_298 + pt + pr]
}

fn fdct_twin(samples: &[u8], stride: usize) -> [i32; 64] {
    let mut mid = [0i64; 64];
    for r in 0..8 {
        let row = forward8(std::array::from_fn(|c| samples[r * stride + c] as i64 - 128));
        for c in 0..8 {
            mid[r * 8 + c] = if c % 4 == 0 { row[c] << PASS } else { round_shift(row[c], BITS - PASS) };
        }
    }
    let mut out = [0i32; 64];
    for c in 0..8 {
        let col = forward8(std::array::from_fn(|r| mid[r * 8 + c]));
        for r in 0..8 {
            out[r * 8 + c] = if r % 4 == 0 { round_shift(col[r], PASS) } else { round_shift(col[r], BITS + PASS) } as i32;
        }
    }
    out
}

/// Natural-order position of each zigzag index: diagonals walked alternately up-right and
/// down-left.
fn zigzag() -> [usize; 64] {
    let mut order: Vec<(usize, usize)> = (0..64).map(|i| (i % 8, i / 8)).collect();
    order.sort_by_key(|&(x, y)| {
        let d = x + y;
        (d, if d % 2 == 0 { x } else { y })
    });
    std::array::from_fn(|k| order[k].1 * 8 + order[k].0)
}

fn fdct_quantise(input: &mut Input) {
    let stride = input.range(8, 24) as usize;
    let kind = input.u8() % 3;
    let samples: Vec<u8> = (0..7 * stride + 8)
        .map(|i| match kind {
            0 => input.u8(),
            // Checkerboards of the extremes give the largest coefficients.
            1 => {
                if (i / stride + i % stride).is_multiple_of(2) {
                    0
                } else {
                    255
                }
            }
            _ => {
                if input.bool() {
                    0
                } else {
                    255
                }
            }
        })
        .collect();
    let mut coef = [0i32; 64];
    unsafe { dovo_img_jpeg_fdct(samples.as_ptr(), stride as isize, coef.as_mut_ptr()) };
    same("fdct", &coef, &fdct_twin(&samples, stride));

    // Any coefficients below 2^15 (half the time the transform's own), any steps 1 to 255.
    if input.bool() {
        for c in coef.iter_mut() {
            *c = input.edgy(-32767, 32767) as i32;
        }
    }
    let q: [u16; 64] = std::array::from_fn(|_| input.edgy(1, 255) as u16);
    // The kernel's contract: 4 times the step, and ceil(2^s / q) with s = 13 + ceil(log2 q).
    let shift = q.map(|q| 13 + (q as u32).next_power_of_two().trailing_zeros() as u16);
    let recip: [u16; 64] = std::array::from_fn(|i| (1u32 << shift[i]).div_ceil(q[i] as u32) as u16);
    let half = q.map(|q| 4 * q);
    let mut out = [0i16; 64];
    unsafe { dovo_img_jpeg_quantise(coef.as_ptr(), half.as_ptr(), recip.as_ptr(), shift.as_ptr(), out.as_mut_ptr()) };
    let zz = zigzag();
    let twin: [i16; 64] = std::array::from_fn(|k| {
        let (c, step) = (coef[zz[k]], 8 * q[zz[k]] as i32);
        // Nearest step, ties away from zero, at most 1023.
        let n = ((c.abs() + step / 2) / step).min(1023);
        (if c < 0 { -n } else { n }) as i16
    });
    same("quantise", &out, &twin);
}

fn nonzero(input: &mut Input) {
    let density = input.u8() % 65;
    let blk: [i16; 64] = std::array::from_fn(|_| if input.u8() % 64 < density { input.u16() as i16 } else { 0 });
    let got = unsafe { dovo_img_jpeg_nonzero(blk.as_ptr()) };
    let want = (0..64).filter(|&k| blk[k] != 0).fold(0u64, |m, k| m | 1 << k);
    same("nonzero", &[got], &[want]);
}

// ---------------------------------------------------------------------------------------------
// Colour (JFIF Y'CbCr) and chroma upsampling.

fn row(input: &mut Input, len: usize) -> Vec<u8> {
    (0..len).map(|_| input.u8()).collect()
}

fn rgb_ycc(input: &mut Input) {
    let w = input.range(1, 300) as usize;
    let channels = if input.bool() { 4 } else { 3 };
    let bgr = input.bool();
    let src = row(input, w * channels);
    let (mut y, mut cb, mut cr) = (vec![0u8; w], vec![0u8; w], vec![0u8; w]);
    unsafe { dovo_img_jpeg_rgb_ycc(src.as_ptr(), w, channels as i32, bgr as i32, y.as_mut_ptr(), cb.as_mut_ptr(), cr.as_mut_ptr()) };
    // Y = 0.299 R + 0.587 G + 0.114 B; Cb, Cr centred on 128; 16-bit fixed point, rounded
    // (half down for the chroma).
    let mut twin = [vec![0u8; w], vec![0u8; w], vec![0u8; w]];
    for x in 0..w {
        let p = &src[x * channels..x * channels + 3];
        let (r, g, b) = if bgr { (p[2], p[1], p[0]) } else { (p[0], p[1], p[2]) };
        let (r, g, b) = (r as i32, g as i32, b as i32);
        twin[0][x] = ((19595 * r + 38470 * g + 7471 * b + 32768) >> 16) as u8;
        twin[1][x] = ((-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16) as u8;
        twin[2][x] = ((32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16) as u8;
    }
    same("rgb_ycc y", &y, &twin[0]);
    same("rgb_ycc cb", &cb, &twin[1]);
    same("rgb_ycc cr", &cr, &twin[2]);
}

fn ycc_rgb(input: &mut Input) {
    let w = input.range(1, 300) as usize;
    let (y, cb, cr) = (row(input, w), row(input, w), row(input, w));
    let mut out = vec![0u8; 3 * w];
    unsafe { dovo_img_jpeg_ycc_rgb(y.as_ptr(), cb.as_ptr(), cr.as_ptr(), w, out.as_mut_ptr()) };
    // R = Y + 1.402 Cr', G = Y - 0.34414 Cb' - 0.71414 Cr', B = Y + 1.772 Cb', in 16-bit fixed
    // point (the constants rounded to nearest), clamped.
    let half = 1 << 15;
    let twin: Vec<u8> = (0..w)
        .flat_map(|x| {
            let (l, b, r) = (y[x] as i64, cb[x] as i64 - 128, cr[x] as i64 - 128);
            [l + ((91881 * r + half) >> 16), l + ((-22554 * b + half - 46802 * r) >> 16), l + ((116130 * b + half) >> 16)].map(|v| v.clamp(0, 255) as u8)
        })
        .collect();
    same("ycc_rgb", &out, &twin);
}

fn up_h2v1(input: &mut Input) {
    let w = input.range(3, 300) as usize;
    let src = row(input, w);
    let mut out = vec![0u8; 2 * w];
    unsafe { dovo_img_jpeg_up_h2v1(src.as_ptr(), w, out.as_mut_ptr()) };
    // Each output sample 3/4 its source sample and 1/4 the neighbour on its side, rounding
    // alternately down and up; the outermost samples copy the ends.
    let s = |i: usize| src[i] as u32;
    let mut twin = vec![0u8; 2 * w];
    for i in 0..w {
        twin[2 * i] = if i == 0 { src[0] } else { ((3 * s(i) + s(i - 1) + 1) >> 2) as u8 };
        twin[2 * i + 1] = if i == w - 1 { src[w - 1] } else { ((3 * s(i) + s(i + 1) + 2) >> 2) as u8 };
    }
    same("up_h2v1", &out, &twin);
}

fn up_h2v2(input: &mut Input) {
    let w = input.range(3, 300) as usize;
    let (near, far) = (row(input, w), row(input, w));
    let mut out = vec![0u8; 2 * w];
    unsafe { dovo_img_jpeg_up_h2v2(near.as_ptr(), far.as_ptr(), w, out.as_mut_ptr()) };
    // Vertically 3/4 near and 1/4 far, then across as above in 1/16ths; the ends use the
    // column itself in place of the missing neighbour.
    let col = |i: usize| 3 * near[i] as u32 + far[i] as u32;
    let mut twin = vec![0u8; 2 * w];
    for i in 0..w {
        let left = col(i.saturating_sub(1));
        let right = col((i + 1).min(w - 1));
        twin[2 * i] = ((3 * col(i) + left + 8) >> 4) as u8;
        twin[2 * i + 1] = ((3 * col(i) + right + 7) >> 4) as u8;
    }
    same("up_h2v2", &out, &twin);
}
