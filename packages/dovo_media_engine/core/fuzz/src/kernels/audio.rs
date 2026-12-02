//! `kernel_audio`: the DTS core integer synthesis (half-length inverse DCT and the 32- / 64-band
//! windowed overlap-add) and LFE interpolation, and the TrueHD / MLP prediction filters, one
//! channel and several side by side.
//!
//! Arguments: DTS subband and LFE samples are 24-bit (the decoder clips them so; 64-band input
//! adds two of them), the filter-bank state holds what earlier calls left, the ring offset is a
//! multiple of the band count, the tables are the decoder's. TrueHD: orders 0-8 with FIR + IIR at
//! most 8, coefficients of up to 16 bits, shifts 0-15, any samples, state and mask.

use dovo_core::decoders::audio::dts::tables as dts;
use dovo_core::kernels::{self as k, DovoDtsTables, DovoTrueHdChannel};

use super::{same, Input};

unsafe extern "C" {
    fn dovo_truehd_filter(
        samples: *mut i32,
        count: i32,
        fir_state: *mut i32,
        fir_coeff: *const i32,
        fir_order: i32,
        iir_state: *mut i32,
        iir_coeff: *const i32,
        iir_order: i32,
        shift: i32,
        mask: i32,
    );
}

pub fn check(input: &mut Input) {
    match input.u8() % 3 {
        0 => dts_synthesis(input),
        1 => dts_lfe(input),
        _ => truehd(input),
    }
}

// MARK: - DTS integer synthesis

const CLIP23: (i64, i64) = (-(1 << 23), (1 << 23) - 1);

fn clip23(v: i64) -> i32 {
    v.clamp(CLIP23.0, CLIP23.1) as i32
}

/// v / 2^bits rounded half up.
fn norm(v: i64, bits: u32) -> i64 {
    (v + (1 << (bits - 1))) >> bits
}

fn mul23(a: i32, b: i32) -> i32 {
    norm(a as i64 * b as i64, 23) as i32
}

/// The folding sums of the half DCT's input stage (`x` read two apart).
fn sum_a(x: &[i32], n: usize) -> Vec<i32> {
    (0..n).map(|i| x[2 * i].wrapping_add(x[2 * i + 1])).collect()
}
fn sum_b(x: &[i32], n: usize) -> Vec<i32> {
    (0..n).map(|i| if i == 0 { x[0] } else { x[2 * i].wrapping_add(x[2 * i - 1]) }).collect()
}
fn sum_c(x: &[i32], n: usize) -> Vec<i32> {
    (0..n).map(|i| x[2 * i]).collect()
}
fn sum_d(x: &[i32], n: usize) -> Vec<i32> {
    (0..n).map(|i| if i == 0 { x[1] } else { x[2 * i - 1].wrapping_add(x[2 * i + 1]) }).collect()
}

fn clip_all(x: &mut [i32]) {
    for v in x {
        *v = clip23(*v as i64);
    }
}

/// The 8 x 8 DCT: y[i] = norm(sum m[i][j] x[j], 23).
fn dct_a(x: &[i32]) -> Vec<i32> {
    (0..8).map(|i| norm((0..8).map(|j| dts::DCT_A[i * 8 + j] as i64 * x[j] as i64).sum(), 23) as i32).collect()
}

/// The 8 x 7 DCT with x[0] passed at unit gain.
fn dct_b(x: &[i32]) -> Vec<i32> {
    (0..8)
        .map(|i| {
            let s: i64 = (0..7).map(|j| dts::DCT_B[i * 7 + j] as i64 * x[1 + j] as i64).sum();
            norm(((x[0] as i64) << 23) + s, 23) as i32
        })
        .collect()
}

/// Sums then mirrored differences of the two halves of x (2n values), each scaled by its own
/// constant.
fn modulate(x: &[i32], table: &[i32], n: usize) -> Vec<i32> {
    let mut y: Vec<i32> = (0..n).map(|i| mul23(table[i], x[i].wrapping_add(x[n + i]))).collect();
    y.extend((0..n).map(|i| mul23(table[n + i], x[n - 1 - i].wrapping_sub(x[2 * n - 1 - i]))));
    y
}

/// The second half of x scaled (in place), then sums and mirrored differences unscaled.
fn scale_and_fold(x: &mut [i32], table: &[i32], n: usize) -> Vec<i32> {
    for i in 0..n {
        x[n + i] = mul23(table[i], x[n + i]);
    }
    let mut y: Vec<i32> = (0..n).map(|i| x[i].wrapping_add(x[n + i])).collect();
    y.extend((0..n).map(|i| x[n - 1 - i].wrapping_sub(x[2 * n - 1 - i])));
    y
}

/// The half-length inverse DCT of `bands` inputs.
fn half_dct(input: &[i32], bands: usize) -> Vec<i32> {
    let magnitude: i64 = input.iter().map(|&v| (v as i64).abs()).sum();
    let shift = if magnitude > 0x40_0000 { 2 } else { 0 };
    let round = if shift > 0 { 1 << (shift - 1) } else { 0 };
    let a: Vec<i32> = input.iter().map(|&v| v.wrapping_add(round) >> shift).collect();
    let mut b;
    let mut a = a;
    if bands == 32 {
        b = [sum_a(&a, 16), sum_b(&a, 16)].concat();
        clip_all(&mut b);
        a = [sum_a(&b, 8), sum_b(&b, 8), sum_c(&b[16..], 8), sum_d(&b[16..], 8)].concat();
        clip_all(&mut a);
        b = [dct_a(&a), dct_b(&a[8..]), dct_b(&a[16..]), dct_b(&a[24..])].concat();
        clip_all(&mut b);
        let first = modulate(&b, &dts::MODULATION32A, 8);
        let second = scale_and_fold(&mut b[16..], &dts::MODULATION32B, 8);
        a = [first, second].concat();
        clip_all(&mut a);
        b = modulate(&a, &dts::MODULATION32C, 16);
    } else {
        b = [sum_a(&a, 32), sum_b(&a, 32)].concat();
        clip_all(&mut b);
        a = [sum_a(&b, 16), sum_b(&b, 16), sum_c(&b[32..], 16), sum_d(&b[32..], 16)].concat();
        clip_all(&mut a);
        b = [
            sum_a(&a, 8),
            sum_b(&a, 8),
            sum_c(&a[16..], 8),
            sum_d(&a[16..], 8),
            sum_c(&a[32..], 8),
            sum_d(&a[32..], 8),
            sum_c(&a[48..], 8),
            sum_d(&a[48..], 8),
        ]
        .concat();
        clip_all(&mut b);
        a = dct_a(&b);
        for k in 1..8 {
            a.extend(dct_b(&b[8 * k..]));
        }
        clip_all(&mut a);
        b = modulate(&a, &dts::MODULATION32A, 8);
        for k in 1..4 {
            b.extend(scale_and_fold(&mut a[16 * k..], &dts::MODULATION32B, 8));
        }
        clip_all(&mut b);
        a = [modulate(&b, &dts::MODULATION64A, 16), scale_and_fold(&mut b[32..], &dts::MODULATION64B, 16)].concat();
        clip_all(&mut a);
        b = modulate(&a, &dts::MODULATION64C, 32);
    }
    // Back to scale, then the output butterflies.
    let n = bands;
    for v in b.iter_mut() {
        *v = clip23((*v as i64) << shift);
    }
    let mut out = vec![0i32; n];
    for i in 0..n / 2 {
        let k = n - 1 - i;
        out[i] = clip23(b[i].wrapping_sub(b[k]) as i64);
        out[n / 2 + i] = clip23(b[i].wrapping_add(b[k]) as i64);
    }
    out
}

static TABLES: DovoDtsTablesSync = DovoDtsTablesSync(DovoDtsTables {
    dct_a: dts::DCT_A.as_ptr(),
    dct_b: dts::DCT_B.as_ptr(),
    mod32a: dts::MODULATION32A.as_ptr(),
    mod32b: dts::MODULATION32B.as_ptr(),
    mod32c: dts::MODULATION32C.as_ptr(),
    mod64a: dts::MODULATION64A.as_ptr(),
    mod64b: dts::MODULATION64B.as_ptr(),
    mod64c: dts::MODULATION64C.as_ptr(),
});

struct DovoDtsTablesSync(DovoDtsTables);
// SAFETY: the pointers name immutable statics.
unsafe impl Sync for DovoDtsTablesSync {}

fn sample24(input: &mut Input) -> i32 {
    input.edgy(CLIP23.0, CLIP23.1) as i32
}

fn dts_synthesis(input: &mut Input) {
    let n = input.pick(&[32usize, 64]);
    let ring = 16 * n;
    let window: &[i32] = if n == 64 {
        &dts::QMF64
    } else if input.bool() {
        &dts::QMF_PERFECT
    } else {
        &dts::QMF_NON_PERFECT
    };
    let mut history: Vec<i32> = (0..ring).map(|_| sample24(input)).collect();
    let mut overlap: Vec<i32> = (0..n).map(|_| sample24(input)).collect();
    let mut offset = n * input.range(0, 15) as usize;
    let (mut h2, mut o2) = (history.clone(), overlap.clone());
    // A few steps in a row, as one channel's frame runs them.
    for _ in 0..input.range(1, 4) {
        let mut data: Vec<i32> = (0..n).map(|_| sample24(input)).collect();
        if n == 64 {
            // The 64-band input sums two 24-bit subband samples.
            for v in &mut data[..32] {
                *v = v.wrapping_add(sample24(input));
            }
        }
        let mut out = vec![0i32; n];
        unsafe {
            k::dovo_dts_synthesis(
                n as i32,
                data.as_ptr(),
                history.as_mut_ptr(),
                offset as i32,
                overlap.as_mut_ptr(),
                window.as_ptr(),
                out.as_mut_ptr(),
                &TABLES.0,
            )
        };
        // Twin: the half DCT into the ring, then the overlap-add over its 16 segments.
        h2[offset..offset + n].copy_from_slice(&half_dct(&data, n));
        let shift = if n == 32 { 21 } else { 20 };
        let half = n / 2;
        let mut twin = vec![0i32; n];
        let at = |j: usize, i: usize| h2[(offset + j) % ring + i] as i64;
        for i in 0..half {
            let (mut a, mut b) = ((o2[i] as i64) << shift, (o2[i + half] as i64) << shift);
            let (mut c, mut d) = (0i64, 0i64);
            for j in (0..ring).step_by(2 * n) {
                a += window[i + j] as i64 * at(j, i);
                b += window[i + j + half] as i64 * at(j, half - 1 - i);
                c += window[i + j + n] as i64 * at(j, half + i);
                d += window[i + j + n + half] as i64 * at(j, n - 1 - i);
            }
            twin[i] = clip23(norm(a, shift));
            twin[i + half] = clip23(norm(b, shift));
            o2[i] = norm(c, shift) as i32;
            o2[i + half] = norm(d, shift) as i32;
        }
        same("dts synthesis output", &out, &twin);
        same("dts synthesis history", &history, &h2);
        same("dts synthesis overlap", &overlap, &o2);
        offset = offset.wrapping_sub(n) & (ring - 1);
    }
}

fn dts_lfe(input: &mut Input) {
    let factor = input.pick(&[64usize, 128]);
    let filter: &[i32] = if input.bool() { &dts::LFE } else { &dts::LFE128 };
    let taps = 512 / factor;
    let half = factor / 2;
    let history = taps - 1 + input.range(0, 8) as usize;
    let decimated = input.range(0, 64) as usize;
    let samples: Vec<i32> = (0..history + decimated).map(|_| sample24(input)).collect();
    let mut out = vec![0i32; decimated * factor];
    unsafe {
        k::dovo_dts_lfe_interpolate(samples.as_ptr(), history as i32, decimated as i32, filter.as_ptr(), factor as i32, out.as_mut_ptr())
    };
    let mut twin = vec![0i32; decimated * factor];
    for d in 0..decimated {
        let cur = history + d;
        for j in 0..half {
            let (mut a, mut c) = (0i64, 0i64);
            for k in 0..taps {
                a += filter[j * taps + k] as i64 * samples[cur - k] as i64;
                c += filter[255 - j * taps - k] as i64 * samples[cur - k] as i64;
            }
            twin[d * factor + j] = clip23(norm(a, 23));
            twin[d * factor + half + j] = clip23(norm(c, 23));
        }
    }
    same("dts lfe", &out, &twin);
}

// MARK: - TrueHD / MLP prediction

struct Filter {
    fir_state: [i32; 8],
    iir_state: [i32; 8],
    fir_coeff: [i32; 8],
    iir_coeff: [i32; 8],
    fir_order: usize,
    iir_order: usize,
    shift: u32,
    mask: i32,
}

impl Filter {
    fn new(input: &mut Input) -> Filter {
        let fir_order = input.range(0, 8) as usize;
        let iir_order = input.range(0, 8 - fir_order as i64) as usize;
        let bits = input.range(1, 16) as u32;
        let coeff_shift = input.range(0, 16 - bits as i64) as u32;
        let limit = 1i64 << (bits - 1);
        let mut coeff = || (input.edgy(-limit, limit - 1) << coeff_shift) as i32;
        let fir_coeff = std::array::from_fn(|_| coeff());
        let iir_coeff = std::array::from_fn(|_| coeff());
        let state = |i: &mut Input| i.edgy(i32::MIN as i64, i32::MAX as i64) as i32;
        Filter {
            fir_state: std::array::from_fn(|_| state(input)),
            iir_state: std::array::from_fn(|_| state(input)),
            fir_coeff,
            iir_coeff,
            fir_order,
            iir_order,
            shift: input.range(0, 15) as u32,
            mask: if input.bool() { !((1i32 << input.range(0, 8)) - 1) } else { input.u32() as i32 },
        }
    }

    /// The prediction of each sample from the newest-first histories, added to the residual and
    /// masked; both histories move on every sample.
    fn run(&mut self, x: &mut [i32]) {
        for v in x {
            let fir: i64 = (0..self.fir_order).map(|k| self.fir_state[k] as i64 * self.fir_coeff[k] as i64).sum();
            let iir: i64 = (0..self.iir_order).map(|k| self.iir_state[k] as i64 * self.iir_coeff[k] as i64).sum();
            let predicted = ((fir + iir) >> self.shift) as i32;
            let result = predicted.wrapping_add(*v) & self.mask;
            self.fir_state.copy_within(0..7, 1);
            self.iir_state.copy_within(0..7, 1);
            self.fir_state[0] = result;
            self.iir_state[0] = result.wrapping_sub(predicted);
            *v = result;
        }
    }
}

fn truehd(input: &mut Input) {
    let residual = |i: &mut Input| {
        if i.one_in(8) { i.edgy(i32::MIN as i64, i32::MAX as i64) as i32 } else { i.range(-(1 << 24), 1 << 24) as i32 }
    };
    if input.bool() {
        let mut f = Filter::new(input);
        // Past 2560 samples the kernel works in blocks.
        let count = if input.one_in(16) { input.range(2561, 6000) } else { input.range(1, 400) } as usize;
        let mut x: Vec<i32> = (0..count).map(|_| residual(input)).collect();
        let (mut fs, mut is) = (f.fir_state, f.iir_state);
        let mut y = x.clone();
        unsafe {
            dovo_truehd_filter(
                x.as_mut_ptr(),
                count as i32,
                fs.as_mut_ptr(),
                f.fir_coeff.as_ptr(),
                f.fir_order as i32,
                is.as_mut_ptr(),
                f.iir_coeff.as_ptr(),
                f.iir_order as i32,
                f.shift as i32,
                f.mask,
            )
        };
        f.run(&mut y);
        same("truehd filter samples", &x, &y);
        same("truehd filter fir state", &fs, &f.fir_state);
        same("truehd filter iir state", &is, &f.iir_state);
    } else {
        let n = input.range(1, 8) as usize;
        // Past 256 samples the kernel works in chunks.
        let count = input.range(1, 600) as usize;
        let mut filters: Vec<Filter> = (0..n).map(|_| Filter::new(input)).collect();
        let mut samples: Vec<Vec<i32>> = (0..n).map(|_| (0..count).map(|_| residual(input)).collect()).collect();
        let mut twin = samples.clone();
        let mut fir: Vec<[i32; 8]> = filters.iter().map(|f| f.fir_state).collect();
        let mut iir: Vec<[i32; 8]> = filters.iter().map(|f| f.iir_state).collect();
        let channels: Vec<DovoTrueHdChannel> = (0..n)
            .map(|j| DovoTrueHdChannel {
                samples: samples[j].as_mut_ptr(),
                fir_state: fir[j].as_mut_ptr(),
                fir_coeff: filters[j].fir_coeff.as_ptr(),
                fir_order: filters[j].fir_order as i32,
                iir_state: iir[j].as_mut_ptr(),
                iir_coeff: filters[j].iir_coeff.as_ptr(),
                iir_order: filters[j].iir_order as i32,
                shift: filters[j].shift as i32,
                mask: filters[j].mask,
            })
            .collect();
        unsafe { k::dovo_truehd_filter_channels(channels.as_ptr(), n as i32, count as i32) };
        for (f, x) in filters.iter_mut().zip(&mut twin) {
            f.run(x);
        }
        for j in 0..n {
            same(&format!("truehd channel {j} samples"), &samples[j], &twin[j]);
            same(&format!("truehd channel {j} fir state"), &fir[j], &filters[j].fir_state);
            same(&format!("truehd channel {j} iir state"), &iir[j], &filters[j].iir_state);
        }
    }
}
