//! Portable inverse MDCT shared by the transform audio codecs (Vorbis, WMA, Cook, ATRAC3, DTS-UHD),
//! and the complex FFT under it (also used by Bink audio).
//!
//! `size` output samples `N` (a power of two >= 32) from `N / 2` frequency coefficients:
//! `y[n] = scale * sum_k X[k] * cos(2*pi/N * (n + 1/2 + N/4) * (k + 1/2))`.
//! Uses an O(N log N) radix-2 complex FFT reduction of the DCT-IV of length `M = N / 2`.

use std::f64::consts::PI;

/// In-place radix-2 complex FFT with a positive exponent, unnormalised:
/// `X[r] = sum_k x[k] * exp(+2*pi*i * k * r / len)`, for input loaded in bit-reversed order.
pub struct Fft {
    len: usize,
    cos: Vec<f32>,
    sin: Vec<f32>,
    bitrev: Vec<usize>,
}

impl Fft {
    /// `len` is a power of two >= 2.
    pub fn new(len: usize) -> Self {
        let log = len.trailing_zeros();
        let mut cos = Vec::with_capacity(len / 2);
        let mut sin = Vec::with_capacity(len / 2);
        for k in 0..len / 2 {
            let a = 2.0 * PI * k as f64 / len as f64;
            cos.push(a.cos() as f32);
            sin.push(a.sin() as f32);
        }
        let bitrev = (0..len).map(|i| i.reverse_bits() >> (usize::BITS - log)).collect();
        Self { len, cos, sin, bitrev }
    }

    /// Where input `k` goes: the FFT reads its input in bit-reversed order.
    #[inline]
    pub fn bitrev(&self, k: usize) -> usize {
        self.bitrev[k]
    }

    /// Transforms `re[..len]`, `im[..len]` in place.
    pub fn run(&self, re: &mut [f32], im: &mut [f32]) {
        let m = self.len;
        let re = &mut re[..m];
        let im = &mut im[..m];
        let mut step = 1usize;
        while step < m {
            let jump = step << 1;
            let stride = m / jump;
            for group in 0..step {
                let tw = group * stride;
                let wc = self.cos[tw];
                let ws = self.sin[tw];
                let mut pair = group;
                while pair < m {
                    let mate = pair + step;
                    let tr = re[mate] * wc - im[mate] * ws;
                    let ti = re[mate] * ws + im[mate] * wc;
                    re[mate] = re[pair] - tr;
                    im[mate] = im[pair] - ti;
                    re[pair] += tr;
                    im[pair] += ti;
                    pair += jump;
                }
            }
            step = jump;
        }
    }
}

pub struct Mdct {
    pub size: usize,
    half: usize,
    twiddle_cos: Vec<f32>,
    twiddle_sin: Vec<f32>,
    post_cos: Vec<f32>,
    post_sin: Vec<f32>,
    fft: Fft,
    re: Vec<f32>,
    im: Vec<f32>,
    work: Vec<f32>,
}

impl Mdct {
    pub fn new(size: usize) -> Option<Self> {
        if size < 32 || !size.is_power_of_two() {
            return None;
        }
        let half = size / 2;
        let quarter = half / 2;

        let mut twiddle_cos = Vec::with_capacity(quarter);
        let mut twiddle_sin = Vec::with_capacity(quarter);
        let mut post_cos = Vec::with_capacity(quarter);
        let mut post_sin = Vec::with_capacity(quarter);
        let half_step_pi_m = PI / half as f64;
        for k in 0..quarter {
            let a = PI * k as f64 / half as f64;
            twiddle_cos.push(a.cos() as f32);
            twiddle_sin.push(a.sin() as f32);
            let a = (k as f64 + 0.25) * half_step_pi_m;
            post_cos.push(a.cos() as f32);
            post_sin.push(a.sin() as f32);
        }

        Some(Self {
            size,
            half,
            twiddle_cos,
            twiddle_sin,
            post_cos,
            post_sin,
            fft: Fft::new(quarter),
            re: vec![0.0; quarter],
            im: vec![0.0; quarter],
            work: vec![0.0; half],
        })
    }

    /// Computes unscaled DCT-IV of `input[0..self.half]` and returns `&self.work[0..self.half]`.
    pub fn dct4_slice(&mut self, input: &[f32]) -> &[f32] {
        self.dct4(input);
        &self.work[..self.half]
    }

    /// Computes unscaled DCT-IV of `input[0..self.half]` into `self.work[0..self.half]`:
    /// `u[n] = sum_k x[k] * cos(pi/M * (n + 0.5) * (k + 0.5))`.
    ///
    /// With `q = M / 2`, `z[k] = (x[2k] - i * x[M-1-2k]) * exp(i*pi*k/M)` and `Z` its length-`q`
    /// FFT, `Z[r] * exp(i*pi*(r + 1/4)/M)` holds `u[2r]` in its real part and `u[M-1-2r]` in its
    /// imaginary part, since `(2r + 1/2)(2k + 1/2)/M = 2rk/q + k/M + (r + 1/4)/M`.
    fn dct4(&mut self, input: &[f32]) {
        let m = self.half;
        let q = m / 2;
        for k in 0..q {
            let xr = input[2 * k];
            let xi = -input[m - 1 - 2 * k];
            let c = self.twiddle_cos[k];
            let s = self.twiddle_sin[k];
            let rev = self.fft.bitrev(k);
            self.re[rev] = xr * c - xi * s;
            self.im[rev] = xr * s + xi * c;
        }

        self.fft.run(&mut self.re, &mut self.im);

        for r in 0..q {
            let c = self.post_cos[r];
            let s = self.post_sin[r];
            let yr = self.re[r];
            let yi = self.im[r];
            self.work[2 * r] = yr * c - yi * s;
            self.work[m - 1 - 2 * r] = yr * s + yi * c;
        }
    }

    /// Full inverse MDCT: `input[0..N/2]` -> `output[0..N]`, multiplied by `scale`.
    pub fn inverse(&mut self, input: &[f32], output: &mut [f32], scale: f32) {
        self.dct4(input);
        let m = self.half;
        let q = m / 2;
        for (out, &w) in output[..q].iter_mut().zip(&self.work[q..q + q]) {
            *out = w * scale;
        }
        for (out, &w) in output[q..q + m].iter_mut().zip(self.work[..m].iter().rev()) {
            *out = -w * scale;
        }
        for (out, &w) in output[m + q..m + q + q].iter_mut().zip(&self.work[..q]) {
            *out = -w * scale;
        }
    }

    /// Middle half (`N/4 ..< 3N/4`) of the inverse MDCT, into `output[0..N/2]`.
    pub fn inverse_half(&mut self, input: &[f32], output: &mut [f32], scale: f32) {
        self.dct4(input);
        let m = self.half;
        for (out, &w) in output[..m].iter_mut().zip(self.work[..m].iter().rev()) {
            *out = -w * scale;
        }
    }

    /// Rising half of a sine window of length `2 * length`: `sin((i + 0.5) * pi / (2 * length))`.
    pub fn sine_window(length: usize) -> Vec<f32> {
        (0..length)
            .map(|i| ((i as f64 + 0.5) * PI / (2 * length) as f64).sin() as f32)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inverse_mdct_matches_direct_definition() {
        for &n in &[32usize, 64, 256, 512] {
            let m = n / 2;
            let mut mdct = Mdct::new(n).unwrap();
            let input: Vec<f32> = (0..m).map(|k| ((k as f32 * 0.37).sin()) * 0.8).collect();
            let mut fast = vec![0.0f32; n];
            mdct.inverse(&input, &mut fast, 0.5);

            for (i, &got) in fast.iter().enumerate() {
                let mut ref_sum = 0.0f64;
                for (k, &x) in input.iter().enumerate() {
                    let ang = 2.0 * PI / (n as f64) * (i as f64 + 0.5 + n as f64 / 4.0) * (k as f64 + 0.5);
                    ref_sum += (x as f64) * ang.cos();
                }
                let expected = (0.5 * ref_sum) as f32;
                assert!((got - expected).abs() < 1e-4, "N={n} idx={i}: got={got} expected={expected}");
            }

            let mut half_out = vec![0.0f32; m];
            mdct.inverse_half(&input, &mut half_out, 0.5);
            for i in 0..m {
                assert!((half_out[i] - fast[n / 4 + i]).abs() < 1e-5);
            }
        }
    }

    #[test]
    fn fft_matches_direct_definition() {
        for &len in &[2usize, 8, 64] {
            let fft = Fft::new(len);
            let x: Vec<(f32, f32)> = (0..len).map(|k| ((k as f32 * 0.61).sin(), (k as f32 * 0.23).cos())).collect();
            let mut re = vec![0.0f32; len];
            let mut im = vec![0.0f32; len];
            for (k, &(a, b)) in x.iter().enumerate() {
                re[fft.bitrev(k)] = a;
                im[fft.bitrev(k)] = b;
            }
            fft.run(&mut re, &mut im);
            for r in 0..len {
                let (mut er, mut ei) = (0.0f64, 0.0f64);
                for (k, &(a, b)) in x.iter().enumerate() {
                    let ang = 2.0 * PI * (k * r) as f64 / len as f64;
                    er += a as f64 * ang.cos() - b as f64 * ang.sin();
                    ei += a as f64 * ang.sin() + b as f64 * ang.cos();
                }
                assert!((re[r] as f64 - er).abs() < 1e-4 && (im[r] as f64 - ei).abs() < 1e-4, "len={len} r={r}");
            }
        }
    }
}
