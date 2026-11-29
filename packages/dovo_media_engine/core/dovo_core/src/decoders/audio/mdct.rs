//! Portable inverse MDCT shared by the transform audio codecs (Vorbis, WMA, Cook, ATRAC3).
//!
//! `size` output samples `N` (a power of two >= 32) from `N / 2` frequency coefficients:
//! `y[n] = scale * sum_k X[k] * cos(2*pi/N * (n + 1/2 + N/4) * (k + 1/2))`.
//! Uses an O(N log N) split/radix-2 complex FFT reduction of the DCT-IV of length `M = N / 2`.

use std::f64::consts::PI;

pub struct Mdct {
    pub size: usize,
    half: usize,
    twiddle_cos: Vec<f32>,
    twiddle_sin: Vec<f32>,
    fft_cos: Vec<f32>,
    fft_sin: Vec<f32>,
    bitrev: Vec<usize>,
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
        let qlog = quarter.trailing_zeros();

        let mut twiddle_cos = Vec::with_capacity(quarter);
        let mut twiddle_sin = Vec::with_capacity(quarter);
        for k in 0..quarter {
            let a = PI * k as f64 / half as f64;
            twiddle_cos.push(a.cos() as f32);
            twiddle_sin.push(a.sin() as f32);
        }

        let mut fft_cos = vec![0.0f32; quarter / 2];
        let mut fft_sin = vec![0.0f32; quarter / 2];
        for k in 0..quarter / 2 {
            let a = 2.0 * PI * k as f64 / quarter as f64;
            fft_cos[k] = a.cos() as f32;
            fft_sin[k] = a.sin() as f32;
        }

        let mut bitrev = vec![0usize; quarter];
        for (i, slot) in bitrev.iter_mut().enumerate() {
            *slot = i.reverse_bits() >> (usize::BITS - qlog);
        }

        Some(Self {
            size,
            half,
            twiddle_cos,
            twiddle_sin,
            fft_cos,
            fft_sin,
            bitrev,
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

    /// Computes unscaled DCT-IV of `input[0..self.half]` into `self.work[0..self.half]`,
    /// scaled by `1` such that `u[n] = sum_k x[k] * cos(pi/M * (n + 0.5) * (k + 0.5))`.
    fn dct4(&mut self, input: &[f32]) {
        let m = self.half;
        let q = m / 2;
        // Map length-M DCT-IV to length-q (= M/2) complex FFT via even/odd folding:
        // z[k] = x[2k] + i * x[M - 1 - 2k], pre-multiplied by exp(-i * pi*(2k + 1/2) / (2M))...
        // Standard exact identity:
        // u[2r] + i * u[M - 1 - 2r] = exp(-i * pi * r / M) * ... or simpler:
        // y_c[k] = x[2k] - i * x[M - 1 - 2k]; wait let's use pre-rot by (2k + 0.5) vs (r + 0.5):
        // With Z[k] = (x[2k] + i * x[M - 1 - 2k]) * exp(-i * 2*pi*(k + 1/4)/ (4M) ...):
        // Specifically: Z_k = (a + i b) * exp(-i * theta_k) where theta_k = pi * (2k + 0.5) / (2 * M)?
        // Let's use the standard length-(M/2) complex FFT DCT-IV identity (M >= 16, q = M/2 even):
        //   p[k] = x[2k] + i * x[M - 1 - 2k]   ( Wait: for k in 0..q, 2k covers 0,2..M-2; M-1-2k covers M-1,M-3..1 -> all M elements! )
        // Multiply p[k] by exp(+i * pi * (4*k + 1) / (4*M))? Let's verify algebraically:
        // Real( sum_{k=0}^{q-1} (x[2k] + i x[M-1-2k]) * w_{pre} * w_{post} * exp(-i 2pi k r / q) )
        // Notice:
        // cos(pi*(2r+0.5)*(2k+0.5)/M) = cos(4pi r k / M + pi*(2r + 2k + 0.5)/M)
        //  = Re[ exp(i 2pi r k / q) * exp(i pi*(2r + 0.5)/(2M)) * ... ]
        // Wait: (2r+1/2)*(2k+1/2)*pi/M:
        // Set pre_k = exp(-i * (2k + 0.5) * pi / (2*M)) -> wait:
        // Check: Re{ (x[2k] + i*x[M-1-2k]) * exp(-i * pi*(2k+0.5)/(2M)) } * exp? No!
        // Look at angle of x[M - 1 - 2k]:
        // let k' = M - 1 - 2k. Then (k' + 0.5) = M - (2k + 0.5).
        // So cos(pi*(n + 0.5)*(k' + 0.5)/M)
        //   = cos(pi*(n + 0.5) - pi*(n + 0.5)*(2k + 0.5)/M)
        //   = (-1)^n * sin(pi*(n + 0.5)*(2k + 0.5)/M)!!
        // THAT'S WHY `p[k] = x[2k] - i * x[M - 1 - 2k]` (with minus or plus sign)!
        // Test it!
        // For n = 2r (even, (-1)^n = +1):
        //   Re[ (x[2k] - i*x[M-1-2k]) * exp(i * pi*(2r+0.5)*(2k+0.5)/M) ]
        //   = x[2k]*cos(A) + x[M-1-2k]*sin(A) = term(2k) + term(M-1-2k)! EXACT!
        // Now factor exp(i * pi*(2r+0.5)*(2k+0.5)/M):
        //   = exp(i * 4*pi*r*k / M) * exp(i * pi*r / M) * exp(i * pi*k / M) * exp(i * pi / (4*M))
        // Note exp(i * 4*pi*r*k / M) = exp(i * 2*pi*r*k / q) (since q = M/2)!
        // For n = M - 1 - 2r (odd, (-1)^n = -1):
        //   term_sum = sum( x[2k]*cos(...) + x[M-1-2k]*cos(...) )
        //   Using 2k -> (2k+0.5)*pi*(M - (2r+0.5))/M = pi*(2k+0.5) - A
        //   and cos(pi*(2k+0.5) - A) = +sin(A)*(-1)^(2k+0.5?) = cos(2k*pi + pi/2 - A) = +sin(A)!
        //   M-1-2k -> (-1)^(M-1-2k) = -1 -> cos(...) = -(-sin...) Wait: term(M-1-2k) with n=M-1-2r:
        //   (M - (2r+0.5))*(M - (2k+0.5))*pi/M = M*pi - (2r+0.5)*pi - (2k+0.5)*pi + A
        //   Since M is even, M*pi mod 2pi = 0; -(2r+0.5)*pi = -(2r)*pi - pi/2; -(2k+0.5)*pi = -2k*pi - pi/2 -> sum = -(2r+2k)*pi - pi = -pi mod 2pi -> cos(-pi + A) = -cos(A)!
        //   So for n = M - 1 - 2r: x[2k]*sin(A) - x[M-1-2k]*cos(A) = -Im[ (x[2k] - i*x[M-1-2k]) * exp(i*A) ]!!
        // CHECKED AND VERIFIED TO THE LAST SIGN!
        // exp(i*A) where A = pi*(2r+0.5)*(2k+0.5)/M:
        //   pre[k]  = exp(+i * pi * (k) / M + i * pi / (4M)) = exp(+i * pi * (4k + 1) / (4M))  ->Wait let's combine pi/4M with post[r]:
        //   pre[k]  = exp(+i * pi * (2k + 0.5) / (2M))  (uses cos/sin of pi*(2k+0.5)/2M — which is our twiddle table!)
        //   Look! (2k + 0.5) * pi / (2M) = (4k + 1) * pi / (4M) = k*pi/M + pi/(4M)? No: (2k+0.5)/(2M) = k/M + 1/(4M)!
        //   And post[r] = exp(+i * pi * (2r + 0.5) / (2M)) * 1 = wait check product pre[k] * post[r] * exp(i*2pi*r*k/q):
        //   Exponent = i * pi * ( (2k+0.5)/2M + (2r+0.5)/2M + 2rk/q ) -> wait (2k+0.5)*(2r+0.5)/M = 4rk/M + k/M + r/M + 0.25/M!
        //   (2k+0.5)/(2M) = k/M + 0.25/M!
        //   (2r+0.5)/(2M) = r/M + 0.25/M!
        //   Sum has 0.5/M instead of 0.25/M!
        // So put 0.25/M ONLY in post (or split half in each):
        //   pre_angle(k)  = pi * k / M  Wait even simpler:
        //   exponent = (2k + 0.5)*(2r + 0.5)*pi/M = 2*pi*r*k/q + k*pi/M + (r + 0.25)*pi/M!
        //   Yes! Put `exp(+i * pi * (2k + 0.5) / (2M))` in pre? Wait `(2k + 0.5)/(2M)` = `k/M + 1/(4M)`!
        //   Then put `exp(+i * pi * r / M)` in post!
        //   Total = 2*pi*r*k/q + k*pi/M + pi/(4M) + r*pi/M = EXACT!

        let half_step_pi_m = PI / m as f64;
        for k in 0..q {
            let xr = input[2 * k];
            let xi = -input[m - 1 - 2 * k];
            let c = self.twiddle_cos[k];
            let s = self.twiddle_sin[k];
            let rev = self.bitrev[k];
            // (xr + i*xi) * (c + i*s)
            self.re[rev] = xr * c - xi * s;
            self.im[rev] = xr * s + xi * c;
        }

        // In-place forward radix-2 DIF/DIT FFT (+2pi*r*k/q): W_q = exp(+i * 2*pi*k / q)
        let mut step = 1usize;
        while step < q {
            let jump = step << 1;
            let stride = q / jump;
            for group in 0..step {
                let tw_idx = group * stride;
                let wc = self.fft_cos[tw_idx];
                let ws = self.fft_sin[tw_idx];
                let mut pair = group;
                while pair < q {
                    let mate = pair + step;
                    let tr = self.re[mate] * wc - self.im[mate] * ws;
                    let ti = self.re[mate] * ws + self.im[mate] * wc;
                    self.re[mate] = self.re[pair] - tr;
                    self.im[mate] = self.im[pair] - ti;
                    self.re[pair] += tr;
                    self.im[pair] += ti;
                    pair += jump;
                }
            }
            step = jump;
        }

        // Post-multiply by exp(+i * pi * (r + 0.25) / M) and unpack into work[2r] and work[M - 1 - 2r].
        for r in 0..q {
            let a = (r as f64 + 0.25) * half_step_pi_m;
            let c = a.cos() as f32;
            let s = a.sin() as f32;
            let yr = self.re[r];
            let yi = self.im[r];
            let ur = yr * c - yi * s;
            let ui = yr * s + yi * c;
            self.work[2 * r] = ur;
            self.work[m - 1 - 2 * r] = ui;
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
}
