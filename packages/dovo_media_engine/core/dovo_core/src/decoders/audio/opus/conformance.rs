//! The decoder conformance criterion of RFC 6716 section 6 (kept by RFC 8251): a decode passes a
//! test vector when its quality against the reference decode is at least 0 on a 0..100 scale, and
//! every packet leaves the range decoder in the state the vector records.
//!
//! The quality is a perceptually weighted spectral distance at 48 kHz. Both decodes, as 16-bit
//! samples, are cut into 480-sample Hann windows every 120 samples. In each window the power of
//! the first 200 DFT bins (plus a floor of 1e5) is taken per channel. The reference's power, averaged
//! over 21 bands, is spread to its neighbours (+0.1 of the band below, then +0.03 of the band above,
//! +0.5 of the previous window, +0.01 of the other channel) and a tenth of it is added to every bin
//! of both spectra as a masking floor. Each bin then also gets its previous window's power. The
//! distance of a bin is `r - ln r - 1` for the power ratio `r` (ours over reference), damped tenfold
//! on bins 79 and 81 and a hundredfold on bin 80 (the crossover between the two coding layers),
//! averaged per band; a window scores the mean square of its bands, and the file
//! `e = (mean of score^4)^(1/16)`. The quality is `100 * (1 - 0.5 * ln(1 + e) / ln 1.13)`, 100 for
//! identical decodes.

use std::f64::consts::PI;

const WINDOW: usize = 480;
const HOP: usize = 120;
const EDGES: [usize; 22] = [0, 2, 4, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 68, 80, 96, 120, 156, 200];
const BANDS: usize = EDGES.len() - 1;
const BINS: usize = EDGES[BANDS];

/// Complex DFT of length 480 = 2^5 * 3 * 5 by recursive decimation in time.
struct Dft {
    twiddles: Vec<(f64, f64)>,
}

impl Dft {
    const RADICES: [usize; 7] = [2, 2, 2, 2, 2, 3, 5];

    fn new() -> Self {
        let twiddles = (0..WINDOW)
            .map(|k| {
                let a = -2.0 * PI * k as f64 / WINDOW as f64;
                (a.cos(), a.sin())
            })
            .collect();
        Self { twiddles }
    }

    /// `out[k] = sum_j input[j * step] * e^(-2 pi i j k / n)` for `k < n`.
    fn run(&self, input: &[(f64, f64)], step: usize, n: usize, radices: &[usize], out: &mut [(f64, f64)]) {
        let Some((&p, rest)) = radices.split_first() else {
            out[0] = input[0];
            return;
        };
        let m = n / p;
        for j in 0..p {
            self.run(&input[j * step..], step * p, m, rest, &mut out[j * m..(j + 1) * m]);
        }
        let scale = WINDOW / n;
        let mut column = [(0.0, 0.0); 5];
        for k in 0..m {
            for (j, slot) in column[..p].iter_mut().enumerate() {
                *slot = out[j * m + k];
            }
            for q in 0..p {
                let bin = k + q * m;
                let (mut re, mut im) = (0.0, 0.0);
                for (j, &(xr, xi)) in column[..p].iter().enumerate() {
                    let (wr, wi) = self.twiddles[(j * bin * scale) % WINDOW];
                    re += xr * wr - xi * wi;
                    im += xr * wi + xi * wr;
                }
                out[bin] = (re, im);
            }
        }
    }
}

/// Bin powers (`[window][bin][channel]`, flattened) and, for the reference, band means
/// (`[window][band][channel]`).
fn spectra(pcm: &[f32], channels: usize, windows: usize, dft: &Dft) -> (Vec<f64>, Vec<f64>) {
    let hann: Vec<f64> = (0..WINDOW).map(|k| 0.5 - 0.5 * (2.0 * PI * k as f64 / (WINDOW - 1) as f64).cos()).collect();
    let mut power = vec![0.0; windows * BINS * channels];
    let mut bands = vec![0.0; windows * BANDS * channels];
    let mut input = vec![(0.0, 0.0); WINDOW];
    let mut out = vec![(0.0, 0.0); WINDOW];
    for w in 0..windows {
        for c in 0..channels {
            for (k, slot) in input.iter_mut().enumerate() {
                *slot = (hann[k] * 32768.0 * pcm[(w * HOP + k) * channels + c] as f64, 0.0);
            }
            dft.run(&input, 1, WINDOW, &Dft::RADICES, &mut out);
            for (b, edge) in EDGES.windows(2).enumerate() {
                let mut sum = 0.0;
                for (bin, &(re, im)) in out.iter().enumerate().take(edge[1]).skip(edge[0]) {
                    let p = re * re + im * im + 100_000.0;
                    power[(w * BINS + bin) * channels + c] = p;
                    sum += p;
                }
                bands[(w * BANDS + b) * channels + c] = sum / (edge[1] - edge[0]) as f64;
            }
        }
    }
    (power, bands)
}

/// The quality of `ours` against `reference` (interleaved 48 kHz samples in [-1, 1), `channels`
/// 1 or 2), or None when the lengths differ or are shorter than one window.
pub fn quality(reference: &[f32], ours: &[f32], channels: usize) -> Option<f64> {
    let frames = reference.len() / channels;
    if ours.len() != reference.len() || frames < WINDOW {
        return None;
    }
    let windows = (frames - WINDOW) / HOP + 1;
    let dft = Dft::new();
    let (mut x, mut mask) = spectra(reference, channels, windows, &dft);
    let (mut y, _) = spectra(ours, channels, windows, &dft);
    let at = |w: usize, b: usize, c: usize| (w * BANDS + b) * channels + c;
    for w in 0..windows {
        for c in 0..channels {
            for b in 1..BANDS {
                mask[at(w, b, c)] += 0.1 * mask[at(w, b - 1, c)];
            }
            for b in (0..BANDS - 1).rev() {
                mask[at(w, b, c)] += 0.03 * mask[at(w, b + 1, c)];
            }
            if w > 0 {
                for b in 0..BANDS {
                    mask[at(w, b, c)] += 0.5 * mask[at(w - 1, b, c)];
                }
            }
        }
        if channels == 2 {
            for b in 0..BANDS {
                let (l, r) = (mask[at(w, b, 0)], mask[at(w, b, 1)]);
                mask[at(w, b, 0)] += 0.01 * r;
                mask[at(w, b, 1)] += 0.01 * l;
            }
        }
        for (b, edge) in EDGES.windows(2).enumerate() {
            for bin in edge[0]..edge[1] {
                for c in 0..channels {
                    let floor = 0.1 * mask[at(w, b, c)];
                    x[(w * BINS + bin) * channels + c] += floor;
                    y[(w * BINS + bin) * channels + c] += floor;
                }
            }
        }
    }
    // Each window also counts its predecessor's power (the values before this pass), so walk backwards.
    for spectrum in [&mut x, &mut y] {
        for i in (BINS * channels..spectrum.len()).rev() {
            spectrum[i] += spectrum[i - BINS * channels];
        }
    }
    let mut total = 0.0;
    for w in 0..windows {
        let mut score = 0.0;
        for edge in EDGES.windows(2) {
            let mut distance = 0.0;
            for bin in edge[0]..edge[1] {
                let weight = match bin {
                    80 => 0.01,
                    79 | 81 => 0.1,
                    _ => 1.0,
                };
                for c in 0..channels {
                    let i = (w * BINS + bin) * channels + c;
                    let r = y[i] / x[i];
                    distance += weight * (r - r.ln() - 1.0);
                }
            }
            distance /= ((edge[1] - edge[0]) * channels) as f64;
            score += distance * distance;
        }
        score /= BANDS as f64;
        total += score.powi(4);
    }
    let error = (total / windows as f64).powf(1.0 / 16.0);
    Some(100.0 * (1.0 - 0.5 * (1.0 + error).ln() / 1.13f64.ln()))
}

#[cfg(test)]
mod tests {
    use super::super::{MAX_FRAMES, OpusElementaryDecoder};
    use super::*;
    use crate::decoders::audio::reftest::media;

    /// The official vectors as the specification ships them (`opus_demo` streams: per packet a
    /// big-endian length and final range state, then the packet; a length of 0 is a lost packet).
    #[test]
    fn every_packet_of_the_vectors_leaves_the_recorded_range_state() {
        for n in 1..=12 {
            let Some(path) = media(&format!("opus-rfc8251/testvector{n:02}.bit")) else { return };
            let data = std::fs::read(&path).expect("read vector");
            let mut decoder = OpusElementaryDecoder::new(2);
            let mut pcm = vec![0.0; MAX_FRAMES * 2];
            let (mut rest, mut index, mut last) = (&data[..], 0usize, 960usize);
            while let Some((head, tail)) = rest.split_first_chunk::<8>() {
                let length = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
                let range = u32::from_be_bytes([head[4], head[5], head[6], head[7]]);
                assert!(tail.len() >= length, "vector {n}: packet {index} truncated");
                let (packet, next) = tail.split_at(length);
                if length == 0 {
                    last = decoder.decode_packet(None, last, &mut pcm).expect("concealment");
                } else {
                    last = decoder.decode_packet(Some(packet), 960, &mut pcm).expect("decodable packet");
                    assert_eq!(decoder.final_range, range, "vector {n}: packet {index} range state");
                }
                rest = next;
                index += 1;
            }
            eprintln!("testvector{n:02}.bit: {index} packets, every range state matches");
        }
    }

    #[test]
    fn dft_matches_the_direct_sum() {
        let input: Vec<(f64, f64)> = (0..WINDOW).map(|k| ((k as f64 * 0.37).sin(), (k as f64 * 0.11).cos())).collect();
        let mut out = vec![(0.0, 0.0); WINDOW];
        Dft::new().run(&input, 1, WINDOW, &Dft::RADICES, &mut out);
        for (bin, &(re, im)) in out.iter().enumerate() {
            let (mut wr, mut wi) = (0.0, 0.0);
            for (j, &(xr, xi)) in input.iter().enumerate() {
                let a = -2.0 * PI * (j * bin) as f64 / WINDOW as f64;
                wr += xr * a.cos() - xi * a.sin();
                wi += xr * a.sin() + xi * a.cos();
            }
            assert!((re - wr).abs() < 1e-9 && (im - wi).abs() < 1e-9, "bin {bin}");
        }
    }

    /// Two seconds of stereo tones over a noise bed and the same with white noise added at
    /// `snr_db`, both on the 16-bit grid.
    fn noisy(snr_db: f64) -> (Vec<f32>, Vec<f32>) {
        let mut seed = 1u32;
        let mut uniform = move || {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            seed as f64 / u32::MAX as f64 - 0.5
        };
        let tone = |f: f64, i: usize| (2.0 * PI * f * i as f64 / 48_000.0).sin();
        let clean: Vec<f64> = (0..48_000 * 2)
            .flat_map(|i| [0.2 * tone(220.0, i) + 0.05 * tone(6_100.0, i), 0.1 * tone(1_250.0, i) + 0.02 * tone(9_000.0, i)])
            .map(|v| v + 0.1 * uniform())
            .collect();
        let power = clean.iter().map(|v| v * v).sum::<f64>() / clean.len() as f64;
        let amplitude = (12.0 * power / 10f64.powf(snr_db / 10.0)).sqrt();
        let grid = |v: f64| ((v * 32768.0).round() / 32768.0) as f32;
        let dirty = clean.iter().map(|v| grid(v + amplitude * uniform())).collect();
        (clean.iter().map(|&v| grid(v)).collect(), dirty)
    }

    /// The qualities the specification's comparison tool reports for these signals.
    #[test]
    fn quality_matches_the_reference_tool() {
        let (clean, _) = noisy(0.0);
        assert_eq!(quality(&clean, &clean, 2), Some(100.0));
        for (snr, expected) in [(20.0, -17.0), (25.0, 34.1), (30.0, 61.3), (40.0, 87.2)] {
            let (clean, dirty) = noisy(snr);
            let q = quality(&clean, &dirty, 2).unwrap();
            assert!((q - expected).abs() < 0.06, "{snr} dB of noise: quality {q:.2}, expected {expected}");
        }
    }
}
