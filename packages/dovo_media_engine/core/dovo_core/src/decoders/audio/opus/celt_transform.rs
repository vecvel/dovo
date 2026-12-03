//! CELT inverse MDCT and pitch post-filter (RFC 6716 section 4.3.7).
#![allow(clippy::approx_constant)]

use super::tables;

const FACTORS: [&[usize]; 4] = [
    &[5, 96, 3, 32, 4, 8, 2, 4, 4, 1],
    &[5, 48, 3, 16, 4, 4, 4, 1],
    &[5, 24, 3, 8, 2, 4, 4, 1],
    &[5, 12, 3, 4, 4, 1],
];

const BIT_REVERSE: [&[i32]; 4] = [
    tables::CELT_BIT_REVERSE_480,
    tables::CELT_BIT_REVERSE_240,
    tables::CELT_BIT_REVERSE_120,
    tables::CELT_BIT_REVERSE_60,
];

const MDCT_OFFSETS: [usize; 4] = [0, 960, 1440, 1680];

const COMB_GAINS: [(f32, f32, f32); 3] = [
    (0.306_640_63, 0.217_041_02, 0.129_638_67),
    (0.463_867_2, 0.268_066_4, 0.0),
    (0.799_804_7, 0.100_097_656, 0.0),
];

fn butterfly2(f: &mut [f32], n: usize) {
    let tw = 0.707_106_77_f32;
    for k in 0..n {
        let o = &mut f[k * 16..k * 16 + 16];
        let mut tr = o[8];
        let mut ti = o[9];
        o[8] = o[0] - tr;
        o[9] = o[1] - ti;
        o[0] += tr;
        o[1] += ti;

        tr = (o[10] + o[11]) * tw;
        ti = (o[11] - o[10]) * tw;
        o[10] = o[2] - tr;
        o[11] = o[3] - ti;
        o[2] += tr;
        o[3] += ti;

        tr = o[13];
        ti = -o[12];
        o[12] = o[4] - tr;
        o[13] = o[5] - ti;
        o[4] += tr;
        o[5] += ti;

        tr = (o[15] - o[14]) * tw;
        ti = -(o[15] + o[14]) * tw;
        o[14] = o[6] - tr;
        o[15] = o[7] - ti;
        o[6] += tr;
        o[7] += ti;
    }
}

fn butterfly4(f: &mut [f32], fstride: usize, tw: &[f32], m: usize, n: usize, mm: usize) {
    if m == 1 {
        for k in 0..n {
            let o = &mut f[k * 8..k * 8 + 8];
            let s0r = o[0] - o[4];
            let s0i = o[1] - o[5];
            o[0] += o[4];
            o[1] += o[5];
            let s1r = o[2] + o[6];
            let s1i = o[3] + o[7];
            o[4] = o[0] - s1r;
            o[5] = o[1] - s1i;
            o[0] += s1r;
            o[1] += s1i;
            let s1r = o[2] - o[6];
            let s1i = o[3] - o[7];
            o[2] = s0r + s1i;
            o[3] = s0i - s1r;
            o[6] = s0r - s1i;
            o[7] = s0i + s1r;
        }
        return;
    }
    for i in 0..n {
        let base = 2 * i * mm;
        let (mut t1, mut t2, mut t3) = (0usize, 0usize, 0usize);
        for j in 0..m {
            let o = base + 2 * j;
            let a1r = f[o + 2 * m];
            let a1i = f[o + 2 * m + 1];
            let a2r = f[o + 4 * m];
            let a2i = f[o + 4 * m + 1];
            let a3r = f[o + 6 * m];
            let a3i = f[o + 6 * m + 1];
            let s0r = a1r * tw[2 * t1] - a1i * tw[2 * t1 + 1];
            let s0i = a1r * tw[2 * t1 + 1] + a1i * tw[2 * t1];
            let s1r = a2r * tw[2 * t2] - a2i * tw[2 * t2 + 1];
            let s1i = a2r * tw[2 * t2 + 1] + a2i * tw[2 * t2];
            let s2r = a3r * tw[2 * t3] - a3i * tw[2 * t3 + 1];
            let s2i = a3r * tw[2 * t3 + 1] + a3i * tw[2 * t3];
            let s5r = f[o] - s1r;
            let s5i = f[o + 1] - s1i;
            f[o] += s1r;
            f[o + 1] += s1i;
            let s3r = s0r + s2r;
            let s3i = s0i + s2i;
            let s4r = s0r - s2r;
            let s4i = s0i - s2i;
            f[o + 4 * m] = f[o] - s3r;
            f[o + 4 * m + 1] = f[o + 1] - s3i;
            t1 += fstride;
            t2 += 2 * fstride;
            t3 += 3 * fstride;
            f[o] += s3r;
            f[o + 1] += s3i;
            f[o + 2 * m] = s5r + s4i;
            f[o + 2 * m + 1] = s5i - s4r;
            f[o + 6 * m] = s5r - s4i;
            f[o + 6 * m + 1] = s5i + s4r;
        }
    }
}

fn butterfly3(f: &mut [f32], fstride: usize, tw: &[f32], m: usize, n: usize, mm: usize) {
    let epi3i = tw[2 * fstride * m + 1];
    for i in 0..n {
        let base = 2 * i * mm;
        let (mut t1, mut t2) = (0usize, 0usize);
        for j in 0..m {
            let o = base + 2 * j;
            let a1r = f[o + 2 * m];
            let a1i = f[o + 2 * m + 1];
            let a2r = f[o + 4 * m];
            let a2i = f[o + 4 * m + 1];
            let s1r = a1r * tw[2 * t1] - a1i * tw[2 * t1 + 1];
            let s1i = a1r * tw[2 * t1 + 1] + a1i * tw[2 * t1];
            let s2r = a2r * tw[2 * t2] - a2i * tw[2 * t2 + 1];
            let s2i = a2r * tw[2 * t2 + 1] + a2i * tw[2 * t2];
            let s3r = s1r + s2r;
            let s3i = s1i + s2i;
            let s0r = (s1r - s2r) * epi3i;
            let s0i = (s1i - s2i) * epi3i;
            t1 += fstride;
            t2 += 2 * fstride;
            f[o + 2 * m] = f[o] - s3r * 0.5;
            f[o + 2 * m + 1] = f[o + 1] - s3i * 0.5;
            f[o] += s3r;
            f[o + 1] += s3i;
            f[o + 4 * m] = f[o + 2 * m] + s0i;
            f[o + 4 * m + 1] = f[o + 2 * m + 1] - s0r;
            f[o + 2 * m] -= s0i;
            f[o + 2 * m + 1] += s0r;
        }
    }
}

fn butterfly5(f: &mut [f32], fstride: usize, tw: &[f32], m: usize, n: usize, mm: usize) {
    let yar = tw[2 * fstride * m];
    let yai = tw[2 * fstride * m + 1];
    let ybr = tw[4 * fstride * m];
    let ybi = tw[4 * fstride * m + 1];
    let mul = |ar: f32, ai: f32, k: usize| -> (f32, f32) {
        let wr = tw[2 * k];
        let wi = tw[2 * k + 1];
        (ar * wr - ai * wi, ar * wi + ai * wr)
    };
    for i in 0..n {
        let base = 2 * i * mm;
        for u in 0..m {
            let f0 = base + 2 * u;
            let f1 = f0 + 2 * m;
            let f2 = f0 + 4 * m;
            let f3 = f0 + 6 * m;
            let f4 = f0 + 8 * m;
            let s0r = f[f0];
            let s0i = f[f0 + 1];
            let (s1r, s1i) = mul(f[f1], f[f1 + 1], u * fstride);
            let (s2r, s2i) = mul(f[f2], f[f2 + 1], 2 * u * fstride);
            let (s3r, s3i) = mul(f[f3], f[f3 + 1], 3 * u * fstride);
            let (s4r, s4i) = mul(f[f4], f[f4 + 1], 4 * u * fstride);
            let s7r = s1r + s4r;
            let s7i = s1i + s4i;
            let s10r = s1r - s4r;
            let s10i = s1i - s4i;
            let s8r = s2r + s3r;
            let s8i = s2i + s3i;
            let s9r = s2r - s3r;
            let s9i = s2i - s3i;
            f[f0] += s7r + s8r;
            f[f0 + 1] += s7i + s8i;
            let s5r = s0r + (s7r * yar + s8r * ybr);
            let s5i = s0i + (s7i * yar + s8i * ybr);
            let s6r = s10i * yai + s9i * ybi;
            let s6i = -(s10r * yai + s9r * ybi);
            f[f1] = s5r - s6r;
            f[f1 + 1] = s5i - s6i;
            f[f4] = s5r + s6r;
            f[f4 + 1] = s5i + s6i;
            let s11r = s0r + (s7r * ybr + s8r * yar);
            let s11i = s0i + (s7i * ybr + s8i * yar);
            let s12r = s9i * yai - s10i * ybi;
            let s12i = s10r * ybi - s9r * yai;
            f[f2] = s11r + s12r;
            f[f2 + 1] = s11i + s12i;
            f[f3] = s11r - s12r;
            f[f3 + 1] = s11i - s12i;
        }
    }
}

/// Own FFT, not `audio::mdct`'s: CELT's lengths are 15 * 2^k (radices 2 to 5), that one is radix-2 only.
fn fft(data: &mut [f32], size: usize, twiddles: &[f32]) {
    let f = FACTORS[size];
    let shift = size;
    let mut fstride = Vec::with_capacity(6);
    fstride.push(1usize);
    let mut stages = 0usize;
    loop {
        fstride.push(fstride[stages] * f[2 * stages]);
        stages += 1;
        if f[2 * stages - 1] == 1 {
            break;
        }
    }
    let mut m = f[2 * stages - 1];
    for i in (0..stages).rev() {
        let m2 = if i != 0 { f[2 * i - 1] } else { 1 };
        match f[2 * i] {
            2 => butterfly2(data, fstride[i]),
            4 => butterfly4(data, fstride[i] << shift, twiddles, m, fstride[i], m2),
            3 => butterfly3(data, fstride[i] << shift, twiddles, m, fstride[i], m2),
            _ => butterfly5(data, fstride[i] << shift, twiddles, m, fstride[i], m2),
        }
        m = m2;
    }
}

pub fn inverse_mdct(input: &[f32], out: &mut [f32], shift: usize, stride: usize) {
    let overlap = 120usize;
    let n = 1920usize >> shift;
    let n2 = n >> 1;
    let n4 = n >> 2;
    let t = &tables::CELT_MDCT_TWIDDLES[MDCT_OFFSETS[shift]..];
    let rev = BIT_REVERSE[shift];
    let y_off = overlap / 2;

    {
        let y = &mut out[y_off..y_off + n2];
        let mut x1 = 0usize;
        let mut x2 = stride * (n2 - 1);
        for i in 0..n4 {
            let r = rev[i] as usize;
            let yr = input[x2] * t[i] + input[x1] * t[n4 + i];
            let yi = input[x1] * t[i] - input[x2] * t[n4 + i];
            y[2 * r + 1] = yr;
            y[2 * r] = yi;
            x1 += 2 * stride;
            x2 = x2.wrapping_sub(2 * stride);
        }
        fft(y, shift, tables::CELT_FFT_TWIDDLES);
        let mut p0 = 0usize;
        let mut p1 = n2 - 2;
        for i in 0..((n4 + 1) >> 1) {
            let re0 = y[p0 + 1];
            let im0 = y[p0];
            let t0 = t[i];
            let t1 = t[n4 + i];
            let yr0 = re0 * t0 + im0 * t1;
            let yi0 = re0 * t1 - im0 * t0;

            let re1 = y[p1 + 1];
            let im1 = y[p1];
            y[p0] = yr0;
            y[p1 + 1] = yi0;

            let t0b = t[n4 - i - 1];
            let t1b = t[n2 - i - 1];
            y[p1] = re1 * t0b + im1 * t1b;
            y[p0 + 1] = re1 * t1b - im1 * t0b;
            p0 += 2;
            p1 = p1.wrapping_sub(2);
        }
    }

    let w = tables::CELT_WINDOW;
    for i in 0..(overlap / 2) {
        let xp = overlap - 1 - i;
        let yp = i;
        let a = out[xp];
        let b = out[yp];
        let w1 = w[i];
        let w2 = w[overlap - 1 - i];
        out[yp] = w2 * b - w1 * a;
        out[xp] = w1 * b + w2 * a;
    }
}

#[allow(clippy::too_many_arguments)]
pub fn comb_filter_in_place(
    buf: &mut [f32],
    start: usize,
    t0: usize,
    t1: usize,
    count: usize,
    g0: f32,
    g1: f32,
    tapset0: usize,
    tapset1: usize,
    overlap: usize,
) {
    if g0 == 0.0 && g1 == 0.0 {
        return;
    }
    let t0 = t0.max(15);
    let t1 = t1.max(15);
    let a = COMB_GAINS[tapset0];
    let b = COMB_GAINS[tapset1];
    let (g00, g01, g02) = (g0 * a.0, g0 * a.1, g0 * a.2);
    let (g10, g11, g12) = (g1 * b.0, g1 * b.1, g1 * b.2);

    let mut x1 = buf[start - t1 + 1];
    let mut x2 = buf[start - t1];
    let mut x3 = buf[start - t1 - 1];
    let mut x4 = buf[start - t1 - 2];
    let fade = if g0 == g1 && t0 == t1 && tapset0 == tapset1 {
        0
    } else {
        overlap
    };
    let w = tables::CELT_WINDOW;
    let mut i = 0usize;
    while i < fade {
        let x0 = buf[start + i - t1 + 2];
        let f = w[i] * w[i];
        let mut v = buf[start + i] + (1.0 - f) * g00 * buf[start + i - t0];
        v += (1.0 - f) * g01 * (buf[start + i - t0 + 1] + buf[start + i - t0 - 1]);
        v += (1.0 - f) * g02 * (buf[start + i - t0 + 2] + buf[start + i - t0 - 2]);
        v += f * g10 * x2;
        v += f * g11 * (x1 + x3);
        v += f * g12 * (x0 + x4);
        buf[start + i] = v;
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
        i += 1;
    }
    if g1 == 0.0 {
        return;
    }
    x4 = buf[start + i - t1 - 2];
    x3 = buf[start + i - t1 - 1];
    x2 = buf[start + i - t1];
    x1 = buf[start + i - t1 + 1];
    while i < count {
        let x0 = buf[start + i - t1 + 2];
        buf[start + i] = buf[start + i] + g10 * x2 + g11 * (x1 + x3) + g12 * (x0 + x4);
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
        i += 1;
    }
}

/// The post-filter with period `t1`, gain `g1` and tap set `tapset1` over `count` samples of
/// `buf` from `start`, into `y`, with no cross-fade from the previous filter (it has none to fade
/// over), so the previous filter's parameters play no part.
pub fn comb_filter_copy(y: &mut [f32], buf: &[f32], start: usize, t1: usize, count: usize, g1: f32, tapset1: usize) {
    if g1 == 0.0 {
        y[..count].copy_from_slice(&buf[start..start + count]);
        return;
    }
    let t1 = t1.max(15);
    let b = COMB_GAINS[tapset1];
    let (g10, g11, g12) = (g1 * b.0, g1 * b.1, g1 * b.2);
    let mut x4 = buf[start - t1 - 2];
    let mut x3 = buf[start - t1 - 1];
    let mut x2 = buf[start - t1];
    let mut x1 = buf[start - t1 + 1];
    for (i, slot) in y[..count].iter_mut().enumerate() {
        let x0 = buf[start + i - t1 + 2];
        *slot = buf[start + i] + g10 * x2 + g11 * (x1 + x3) + g12 * (x0 + x4);
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
    }
}
