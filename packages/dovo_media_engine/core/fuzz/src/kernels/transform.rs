//! `kernel_transform`: the 8x8 inverse DCT of the MPEG family, the VC-1 transforms (fast 8x8,
//! 8x4, 4x8, 4x4 and the reference-precision 8x8), the WMV 7/8 and X8 11-bit-cosine transforms,
//! the WMV adaptive halves, and the residual writers.
//!
//! Coefficients take any 16-bit value: the kernels promise the same wrapping arithmetic as the
//! decoders' scalar definitions on every input, not just on conformant streams.

use dovo_core::kernels as k;

use super::{clamp_u8, same, Input, Margin, Plane};

fn block(input: &mut Input) -> [i16; 64] {
    let mut b = [0i16; 64];
    let style = input.u8() % 4;
    for (i, v) in b.iter_mut().enumerate() {
        *v = match style {
            // Small values, the common case.
            0 => input.range(-64, 64) as i16,
            // A few coefficients, the rest zero.
            1 if i % 9 != 0 && !input.one_in(4) => 0,
            // Only the first coefficient, or only the first row / column.
            2 if i != 0 && input.bool() => 0,
            _ => input.edgy(i16::MIN as i64, i16::MAX as i64) as i16,
        };
    }
    b
}

fn dst8(input: &mut Input, w: usize, h: usize) -> Plane<u8> {
    Plane::new(input, w, h, Margin::NONE, |i| i.edgy(0, 255) as u8)
}

pub fn check(input: &mut Input) {
    let which = input.u8() % 13;
    let mut b = block(input);
    let mut t = b;
    match which {
        0 => {
            let add = input.bool();
            let mut d = dst8(input, 8, 8);
            let mut e = d.clone();
            unsafe { k::dovo_idct8_store(b.as_mut_ptr(), d.ptr(), d.stride as isize, add as i32) };
            mpeg_idct_store(&mut t, &mut e, add);
            same("idct8 block", &b, &t);
            same("idct8 picture", &d.data, &e.data);
        }
        1..=4 => {
            let (w, h) = [(8, 8), (8, 4), (4, 8), (4, 4)][which as usize - 1];
            unsafe {
                match (w, h) {
                    (8, 8) => k::dovo_vc1_itx8x8(b.as_mut_ptr()),
                    (8, 4) => k::dovo_vc1_itx8x4(b.as_mut_ptr()),
                    (4, 8) => k::dovo_vc1_itx4x8(b.as_mut_ptr()),
                    _ => k::dovo_vc1_itx4x4(b.as_mut_ptr()),
                }
            }
            vc1_fast(&mut t, w, h);
            same(&format!("vc1 itx {w}x{h}"), &b, &t);
        }
        5 => {
            let (w, h) = (input.pick(&[4usize, 8]), input.range(1, 8) as usize);
            let mut d = dst8(input, w, h);
            let mut e = d.clone();
            unsafe { k::dovo_vc1_add_residual(b.as_ptr(), d.ptr(), d.stride as isize, w as i32, h as i32) };
            for y in 0..h {
                for x in 0..w {
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = clamp_u8(e.data[i] as i32 + t[y * 8 + x] as i32);
                }
            }
            same("vc1 add residual", &d.data, &e.data);
        }
        6 => {
            let (w, h) = (input.pick(&[4usize, 8]), input.range(1, 8) as usize);
            let value = input.edgy(i32::MIN as i64, i32::MAX as i64) as i32;
            let mut d = dst8(input, w, h);
            let mut e = d.clone();
            unsafe { k::dovo_vc1_add_constant(value, d.ptr(), d.stride as isize, w as i32, h as i32) };
            for y in 0..h {
                for x in 0..w {
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = clamp_u8((e.data[i] as i32).wrapping_add(value));
                }
            }
            same("vc1 add constant", &d.data, &e.data);
        }
        7 => {
            // The block is read at its own stride (a 16-wide macroblock buffer or an 8x8 block).
            let block_stride = input.pick(&[8usize, 16]);
            let src: Vec<i16> =
                (0..7 * block_stride + 8).map(|_| input.edgy(i16::MIN as i64, i16::MAX as i64) as i16).collect();
            let bias = input.edgy(i32::MIN as i64, i32::MAX as i64) as i32;
            let mut d = dst8(input, 8, 8);
            let mut e = d.clone();
            unsafe { k::dovo_vc1_put(src.as_ptr(), block_stride as isize, d.ptr(), d.stride as isize, bias) };
            for y in 0..8 {
                for x in 0..8 {
                    let i = e.at(x as isize, y as isize);
                    e.data[i] = clamp_u8((src[y * block_stride + x] as i32).wrapping_add(bias));
                }
            }
            same("vc1 put", &d.data, &e.data);
        }
        8 => {
            unsafe { k::dovo_vc1_legacy_itx8x8(b.as_mut_ptr()) };
            legacy_rows(&mut t);
            let out = legacy_columns(&t);
            for (v, o) in t.iter_mut().zip(out) {
                *v = o as i16;
            }
            same("vc1 legacy itx", &b, &t);
        }
        9 => {
            let mut d = dst8(input, 8, 8);
            let mut e = d.clone();
            unsafe { k::dovo_vc1_legacy_add8x8(b.as_mut_ptr(), d.ptr(), d.stride as isize) };
            legacy_rows(&mut t);
            let out = legacy_columns(&t);
            add_block(&mut e, &out, 8, 8);
            same("vc1 legacy add block", &b, &t);
            same("vc1 legacy add picture", &d.data, &e.data);
        }
        10 => {
            unsafe { k::dovo_wmv_idct8x8(b.as_mut_ptr()) };
            eleven_bit_rows(&mut t);
            for c in 0..8 {
                let o = eleven_bit_column(&t, c);
                for r in 0..8 {
                    t[r * 8 + c] = o[r] as i16;
                }
            }
            same("wmv idct", &b, &t);
        }
        11 => {
            let mut d = dst8(input, 8, 8);
            let mut e = d.clone();
            unsafe { k::dovo_x8_idct_add(b.as_mut_ptr(), d.ptr(), d.stride as isize) };
            eleven_bit_rows(&mut t);
            let mut out = [0i32; 64];
            for c in 0..8 {
                let o = eleven_bit_column(&t, c);
                for r in 0..8 {
                    // The column results are kept to 16 bits before they are added.
                    out[r * 8 + c] = o[r] as i16 as i32;
                }
            }
            add_block(&mut e, &out, 8, 8);
            same("x8 idct block", &b, &t);
            same("x8 idct picture", &d.data, &e.data);
        }
        _ => {
            let wide = input.bool();
            let (w, h) = if wide { (8, 4) } else { (4, 8) };
            let mut d = dst8(input, w, h);
            let mut e = d.clone();
            unsafe {
                if wide {
                    k::dovo_wmv_add8x4(b.as_mut_ptr(), d.ptr(), d.stride as isize);
                } else {
                    k::dovo_wmv_add4x8(b.as_mut_ptr(), d.ptr(), d.stride as isize);
                }
            }
            wmv_half(&mut t, &mut e, wide);
            same("wmv half block", &b, &t);
            same("wmv half picture", &d.data, &e.data);
        }
    }
}

/// dst += out (clamped), w x h.
fn add_block(dst: &mut Plane<u8>, out: &[i32; 64], w: usize, h: usize) {
    for y in 0..h {
        for x in 0..w {
            let i = dst.at(x as isize, y as isize);
            dst.data[i] = clamp_u8((dst.data[i] as i32).wrapping_add(out[y * 8 + x]));
        }
    }
}

// MARK: - MPEG-family 8x8 inverse DCT

/// The 14-bit cosines sqrt(2) cos(k pi / 16) * 2^14 (C4 one below 2^14, as the integer
/// transform has it).
const MC: [i32; 8] = [0, 22725, 21407, 19266, 16383, 12873, 8867, 4520];

/// One 8-point pass: the even half from inputs 0, 2, 4, 6 (with `bias`), the odd half from 1, 3,
/// 5, 7, outputs even +- odd, all in wrapping 32-bit arithmetic.
fn mpeg_pass(x: [i32; 8], bias: i32) -> [i32; 8] {
    let m = |v: i32, c: usize| v.wrapping_mul(MC[c]);
    let e = bias.wrapping_add(m(x[0], 4));
    let even = [
        e.wrapping_add(m(x[2], 2)).wrapping_add(m(x[4], 4)).wrapping_add(m(x[6], 6)),
        e.wrapping_add(m(x[2], 6)).wrapping_sub(m(x[4], 4)).wrapping_sub(m(x[6], 2)),
        e.wrapping_sub(m(x[2], 6)).wrapping_sub(m(x[4], 4)).wrapping_add(m(x[6], 2)),
        e.wrapping_sub(m(x[2], 2)).wrapping_add(m(x[4], 4)).wrapping_sub(m(x[6], 6)),
    ];
    let odd = [
        m(x[1], 1).wrapping_add(m(x[3], 3)).wrapping_add(m(x[5], 5)).wrapping_add(m(x[7], 7)),
        m(x[1], 3).wrapping_sub(m(x[3], 7)).wrapping_sub(m(x[5], 1)).wrapping_sub(m(x[7], 5)),
        m(x[1], 5).wrapping_sub(m(x[3], 1)).wrapping_add(m(x[5], 7)).wrapping_add(m(x[7], 3)),
        m(x[1], 7).wrapping_sub(m(x[3], 5)).wrapping_add(m(x[5], 3)).wrapping_sub(m(x[7], 1)),
    ];
    let mut s = [0; 8];
    for i in 0..4 {
        s[i] = even[i].wrapping_add(odd[i]);
        s[7 - i] = even[i].wrapping_sub(odd[i]);
    }
    s
}

/// Rows ((sum + 2^10) >> 11, kept to 16 bits), then columns (32 added to the first input at 16
/// bits, the top 16 bits of each sum shifted right by 4 more); the block is left zeroed.
fn mpeg_idct_store(block: &mut [i16; 64], dst: &mut Plane<u8>, add: bool) {
    let mut rows = [0i16; 64];
    for r in 0..8 {
        let x: [i32; 8] = std::array::from_fn(|c| block[r * 8 + c] as i32);
        let s = mpeg_pass(x, 1 << 10);
        for c in 0..8 {
            rows[r * 8 + c] = (s[c] >> 11) as i16;
        }
    }
    for c in 0..8 {
        let mut x: [i32; 8] = std::array::from_fn(|r| rows[r * 8 + c] as i32);
        x[0] = (x[0] as i16).wrapping_add(32) as i32;
        let s = mpeg_pass(x, 0);
        for (r, &sum) in s.iter().enumerate() {
            let v = ((sum >> 16) as i16 >> 4) as i32;
            let i = dst.at(c as isize, r as isize);
            dst.data[i] = clamp_u8(v + if add { dst.data[i] as i32 } else { 0 });
        }
    }
    block.fill(0);
}

// MARK: - VC-1 fast transform (SMPTE 421M 8.1.4)

/// The 8-point transform: `round` added to the even part, `bias` to the lower four outputs,
/// then the shift.
fn vc1_8(s: [i32; 8], round: i32, bias: i32, shift: u32) -> [i32; 8] {
    let w = |v: i32, c: i32| v.wrapping_mul(c);
    let t1 = w(s[0].wrapping_add(s[4]), 12).wrapping_add(round);
    let t2 = w(s[0].wrapping_sub(s[4]), 12).wrapping_add(round);
    let t3 = w(s[2], 16).wrapping_add(w(s[6], 6));
    let t4 = w(s[2], 6).wrapping_sub(w(s[6], 16));
    let even = [t1.wrapping_add(t3), t2.wrapping_add(t4), t2.wrapping_sub(t4), t1.wrapping_sub(t3)];
    let odd = [
        w(s[1], 16).wrapping_add(w(s[3], 15)).wrapping_add(w(s[5], 9)).wrapping_add(w(s[7], 4)),
        w(s[1], 15).wrapping_sub(w(s[3], 4)).wrapping_sub(w(s[5], 16)).wrapping_sub(w(s[7], 9)),
        w(s[1], 9).wrapping_sub(w(s[3], 16)).wrapping_add(w(s[5], 4)).wrapping_add(w(s[7], 15)),
        w(s[1], 4).wrapping_sub(w(s[3], 9)).wrapping_add(w(s[5], 15)).wrapping_sub(w(s[7], 16)),
    ];
    let mut d = [0; 8];
    for i in 0..4 {
        d[i] = even[i].wrapping_add(odd[i]) >> shift;
        d[7 - i] = even[i].wrapping_sub(odd[i]).wrapping_add(bias) >> shift;
    }
    d
}

/// The 4-point transform.
fn vc1_4(s: [i32; 4], round: i32, shift: u32) -> [i32; 4] {
    let w = |v: i32, c: i32| v.wrapping_mul(c);
    let t1 = w(s[0].wrapping_add(s[2]), 17).wrapping_add(round);
    let t2 = w(s[0].wrapping_sub(s[2]), 17).wrapping_add(round);
    let t3 = w(s[1], 22).wrapping_add(w(s[3], 10));
    let t4 = w(s[3], 22).wrapping_sub(w(s[1], 10));
    [
        t1.wrapping_add(t3) >> shift,
        t2.wrapping_sub(t4) >> shift,
        t2.wrapping_add(t4) >> shift,
        t1.wrapping_sub(t3) >> shift,
    ]
}

/// Rows (+4, >> 3) at full precision, then columns (+64, >> 7, +1 on the lower half of 8-point
/// columns), results kept to 16 bits in the w x h corner of the block.
fn vc1_fast(b: &mut [i16; 64], w: usize, h: usize) {
    let mut tmp = [0i32; 64];
    for r in 0..h {
        if w == 8 {
            let d = vc1_8(std::array::from_fn(|c| b[r * 8 + c] as i32), 4, 0, 3);
            tmp[r * 8..r * 8 + 8].copy_from_slice(&d);
        } else {
            let d = vc1_4(std::array::from_fn(|c| b[r * 8 + c] as i32), 4, 3);
            tmp[r * 8..r * 8 + 4].copy_from_slice(&d);
        }
    }
    for c in 0..w {
        if h == 8 {
            let o = vc1_8(std::array::from_fn(|r| tmp[r * 8 + c]), 64, 1, 7);
            for r in 0..8 {
                b[r * 8 + c] = o[r] as i16;
            }
        } else {
            let o = vc1_4(std::array::from_fn(|r| tmp[r * 8 + c]), 64, 7);
            for r in 0..4 {
                b[r * 8 + c] = o[r] as i16;
            }
        }
    }
}

// MARK: - VC-1 reference-precision 8x8 (RES_FASTTX = 0)

/// The 14-bit-cosine 8-point sums with `base` the even part's common term (input 0's product
/// and the rounding): outputs 0-3 even + odd, 4-7 even - odd (mirrored).
fn cos14(s: [i32; 8], base: i32) -> [i32; 8] {
    let m = |v: i32, c: usize| v.wrapping_mul(MC[c]);
    let even = [
        base.wrapping_add(m(s[2], 2)).wrapping_add(m(s[4], 4)).wrapping_add(m(s[6], 6)),
        base.wrapping_add(m(s[2], 6)).wrapping_sub(m(s[4], 4)).wrapping_sub(m(s[6], 2)),
        base.wrapping_sub(m(s[2], 6)).wrapping_sub(m(s[4], 4)).wrapping_add(m(s[6], 2)),
        base.wrapping_sub(m(s[2], 2)).wrapping_add(m(s[4], 4)).wrapping_sub(m(s[6], 6)),
    ];
    let odd = [
        m(s[1], 1).wrapping_add(m(s[3], 3)).wrapping_add(m(s[5], 5)).wrapping_add(m(s[7], 7)),
        m(s[1], 3).wrapping_sub(m(s[3], 7)).wrapping_sub(m(s[5], 1)).wrapping_sub(m(s[7], 5)),
        m(s[1], 5).wrapping_sub(m(s[3], 1)).wrapping_add(m(s[5], 7)).wrapping_add(m(s[7], 3)),
        m(s[1], 7).wrapping_sub(m(s[3], 5)).wrapping_add(m(s[5], 3)).wrapping_sub(m(s[7], 1)),
    ];
    let mut o = [0; 8];
    for i in 0..4 {
        o[i] = even[i].wrapping_add(odd[i]);
        o[7 - i] = even[i].wrapping_sub(odd[i]);
    }
    o
}

/// Rows in place, kept to 16 bits: (sum + 2^10) >> 11, or the first input times 8 when the
/// other seven are zero.
fn legacy_rows(b: &mut [i16; 64]) {
    for r in 0..8 {
        let s: [i32; 8] = std::array::from_fn(|c| b[r * 8 + c] as i32);
        if s[1..].iter().all(|&v| v == 0) {
            b[r * 8..r * 8 + 8].fill(s[0].wrapping_shl(3) as i16);
        } else {
            let o = cos14(s, s[0].wrapping_mul(MC[4]).wrapping_add(1 << 10));
            for c in 0..8 {
                b[r * 8 + c] = (o[c] >> 11) as i16;
            }
        }
    }
}

/// Columns: 32 added to the first input before its product, outputs >> 20.
fn legacy_columns(b: &[i16; 64]) -> [i32; 64] {
    let mut out = [0i32; 64];
    for c in 0..8 {
        let s: [i32; 8] = std::array::from_fn(|r| b[r * 8 + c] as i32);
        let o = cos14(s, s[0].wrapping_add(32).wrapping_mul(MC[4]));
        for r in 0..8 {
            out[r * 8 + c] = o[r] >> 20;
        }
    }
    out
}

// MARK: - WMV 7/8 and X8 11-bit-cosine transform

/// 2048 sqrt(2) cos(k pi / 16), with 2048 for k = 0 and 4.
const W11: [i32; 8] = [2048, 2841, 2676, 2408, 2048, 1609, 1108, 565];

/// The odd butterfly's 181/256 scaling, the product wrapping at 32 bits.
fn odd181(x: i32) -> i32 {
    x.wrapping_mul(181).wrapping_add(128) >> 8
}

/// The 8-point 11-bit-cosine transform with each product term passed through `term` (identity on
/// rows, rounded >> 3 on columns), then `round` added and `shift` applied to every output.
fn eleven_bit(s: [i32; 8], term: impl Fn(i32) -> i32, dc_term: impl Fn(i32) -> i32, round: i32, shift: u32) -> [i32; 8] {
    let m =|v: i32, c: i32| v.wrapping_mul(c);
    let a1 = term(m(s[1], W11[1]).wrapping_add(m(s[7], W11[7])));
    let a7 = term(m(s[1], W11[7]).wrapping_sub(m(s[7], W11[1])));
    let a5 = term(m(s[5], W11[5]).wrapping_add(m(s[3], W11[3])));
    let a3 = term(m(s[5], W11[3]).wrapping_sub(m(s[3], W11[5])));
    let a2 = term(m(s[2], W11[2]).wrapping_add(m(s[6], W11[6])));
    let a6 = term(m(s[2], W11[6]).wrapping_sub(m(s[6], W11[2])));
    let a0 = dc_term(m(s[0], 2048).wrapping_add(m(s[4], 2048)));
    let a4 = dc_term(m(s[0], 2048).wrapping_sub(m(s[4], 2048)));
    let t1 = odd181(a1.wrapping_sub(a5).wrapping_add(a7).wrapping_sub(a3));
    let t2 = odd181(a1.wrapping_sub(a5).wrapping_sub(a7).wrapping_add(a3));
    let o = [
        a0.wrapping_add(a2).wrapping_add(a1).wrapping_add(a5),
        a4.wrapping_add(a6).wrapping_add(t1),
        a4.wrapping_sub(a6).wrapping_add(t2),
        a0.wrapping_sub(a2).wrapping_add(a7).wrapping_add(a3),
        a0.wrapping_sub(a2).wrapping_sub(a7).wrapping_sub(a3),
        a4.wrapping_sub(a6).wrapping_sub(t2),
        a4.wrapping_add(a6).wrapping_sub(t1),
        a0.wrapping_add(a2).wrapping_sub(a1).wrapping_sub(a5),
    ];
    o.map(|v| v.wrapping_add(round) >> shift)
}

/// Rows in place, kept to 16 bits: (v + 128) >> 8.
fn eleven_bit_rows(b: &mut [i16; 64]) {
    for r in 0..8 {
        let o = eleven_bit(std::array::from_fn(|c| b[r * 8 + c] as i32), |v| v, |v| v, 128, 8);
        for c in 0..8 {
            b[r * 8 + c] = o[c] as i16;
        }
    }
}

/// Column `c`: products rounded >> 3 (the DC pair truncated >> 3), outputs (v + 8192) >> 14.
fn eleven_bit_column(b: &[i16; 64], c: usize) -> [i32; 8] {
    eleven_bit(std::array::from_fn(|r| b[r * 8 + c] as i32), |v| v.wrapping_add(4) >> 3, |v| v >> 3, 1 << 13, 14)
}

// MARK: - WMV 7/8 adaptive transform halves (exact 64-bit arithmetic)

/// The 8-point reference-precision row in 64 bits, kept to 16 bits; the first input times 8 when
/// the AC inputs are zero.
fn wmv_row8(row: &mut [i16]) {
    if row[1..8].iter().all(|&v| v == 0) {
        let dc = ((row[0] as i32) << 3) as i16;
        row[..8].fill(dc);
        return;
    }
    let o = cos14_64(std::array::from_fn(|i| row[i] as i64), MC[4] as i64 * row[0] as i64 + (1 << 10));
    for i in 0..8 {
        row[i] = (o[i] >> 11) as i16;
    }
}

fn cos14_64(s: [i64; 8], base: i64) -> [i64; 8] {
    let c = |k: usize| MC[k] as i64;
    let even = [
        base + c(2) * s[2] + c(4) * s[4] + c(6) * s[6],
        base + c(6) * s[2] - c(4) * s[4] - c(2) * s[6],
        base - c(6) * s[2] - c(4) * s[4] + c(2) * s[6],
        base - c(2) * s[2] + c(4) * s[4] - c(6) * s[6],
    ];
    let odd = [
        c(1) * s[1] + c(3) * s[3] + c(5) * s[5] + c(7) * s[7],
        c(3) * s[1] - c(7) * s[3] - c(1) * s[5] - c(5) * s[7],
        c(5) * s[1] - c(1) * s[3] + c(7) * s[5] + c(3) * s[7],
        c(7) * s[1] - c(5) * s[3] + c(3) * s[5] - c(1) * s[7],
    ];
    let mut o = [0; 8];
    for i in 0..4 {
        o[i] = even[i] + odd[i];
        o[7 - i] = even[i] - odd[i];
    }
    o
}

/// The 4-point transform: cosines `k` (sqrt(2) cos(pi/8), sqrt(2) sin(pi/8), cos(pi/4) at the
/// pass's scale), `round` and `shift`.
fn wmv_4(a: [i64; 4], k: [i64; 3], round: i64, shift: u32) -> [i64; 4] {
    let k0 = (a[0] + a[2]) * k[2] + round;
    let k2 = (a[0] - a[2]) * k[2] + round;
    let k1 = a[1] * k[0] + a[3] * k[1];
    let k3 = a[1] * k[1] - a[3] * k[0];
    [(k0 + k1) >> shift, (k2 + k3) >> shift, (k2 - k3) >> shift, (k0 - k1) >> shift]
}

/// 8x4 (rows 0-3 of 8 coefficients, 4-point columns added) or 4x8 (8 rows of 4, 8-point columns
/// added); the block keeps the row pass.
fn wmv_half(b: &mut [i16; 64], dst: &mut Plane<u8>, wide: bool) {
    let add = |dst: &mut Plane<u8>, x: usize, y: usize, v: i64| {
        let i = dst.at(x as isize, y as isize);
        dst.data[i] = (dst.data[i] as i64 + v).clamp(0, 255) as u8;
    };
    if wide {
        for r in 0..4 {
            wmv_row8(&mut b[r * 8..r * 8 + 8]);
        }
        for c in 0..8 {
            let o = wmv_4(std::array::from_fn(|r| b[r * 8 + c] as i64), [3784, 1567, 2896], 1 << 16, 17);
            for (r, &v) in o.iter().enumerate() {
                add(dst, c, r, v);
            }
        }
    } else {
        for r in 0..8 {
            let o = wmv_4(std::array::from_fn(|c| b[r * 8 + c] as i64), [30274, 12540, 23170], 1 << 10, 11);
            for c in 0..4 {
                b[r * 8 + c] = o[c] as i16;
            }
        }
        for c in 0..4 {
            let s: [i64; 8] = std::array::from_fn(|r| b[r * 8 + c] as i64);
            let o = cos14_64(s, MC[4] as i64 * (s[0] + (1 << 19) / MC[4] as i64));
            for (r, &v) in o.iter().enumerate() {
                add(dst, c, r, v >> 20);
            }
        }
    }
}
