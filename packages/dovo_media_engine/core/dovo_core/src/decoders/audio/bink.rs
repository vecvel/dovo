//! Bink audio decoder (`A_BINK`): transform audio codec used in Bink and Smacker files.
//!
//! Each packet (after a 32-bit decoded byte-size prefix) contains 32-bit-aligned blocks. Per
//! channel, a block encodes two DC/Nyquist floats, per-critical-band quantizers, and runs of
//! signed variable-width coefficients, followed by either an inverse real DFT (RDFT variant,
//! interleaved across channels) or an inverse DCT-III per channel (DCT variant) of length 512,
//! 1024, 2048, or 4096, with a 1/16-block linear cross-fade between consecutive blocks.

use std::f64::consts::PI;

use crate::decoders::audio::wma::tables::WMA_CRITICAL_FREQS;
use crate::decoders::audio::{AudioDecoder, speakers};
use crate::media::Track;

/// Opens a Bink audio decoder for `track` when `track.codec_id == "A_BINK"`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.codec_id != "A_BINK" {
        return None;
    }
    let priv_data = track.codec_private.as_deref().unwrap_or(&[]);
    let dct = priv_data.first().copied() == Some(1);
    let version = priv_data.get(1).copied().unwrap_or(0) as usize;
    BinkAudioDecoder::new(track.sample_rate, track.channels.max(0) as usize, dct, version)
        .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

/// LSB-first bit reader over a packet slice starting at a byte offset.
struct LsbBitReader<'a> {
    bytes: &'a [u8],
    end: usize,
    position: usize,
    overrun: bool,
}

impl<'a> LsbBitReader<'a> {
    fn new(bytes: &'a [u8], start: usize) -> Self {
        Self {
            bytes,
            end: bytes.len() * 8,
            position: start * 8,
            overrun: false,
        }
    }

    #[inline]
    fn bits_left(&self) -> isize {
        self.end as isize - self.position as isize
    }

    #[inline]
    fn bit(&mut self) -> u32 {
        if self.position >= self.end {
            self.overrun = true;
            self.position += 1;
            return 0;
        }
        let v = ((self.bytes[self.position >> 3] >> (self.position & 7)) & 1) as u32;
        self.position += 1;
        v
    }

    fn read(&mut self, n: usize) -> u32 {
        let mut v = 0u32;
        for k in 0..n {
            v |= self.bit() << k;
        }
        v
    }
}

/// Portable O(N log N) inverse real DFT and DCT-III engine for power-of-two lengths.
struct BinkTransform {
    fft_len: usize,
    bitrev: Vec<usize>,
    fft_cos: Vec<f32>,
    fft_sin: Vec<f32>,
    tw_cos: Vec<f32>,
    tw_sin: Vec<f32>,
    re: Vec<f32>,
    im: Vec<f32>,
}

impl BinkTransform {
    fn new(frame_len: usize, dct: bool) -> Self {
        // DCT-III uses a length-N complex IFFT; IRDFT uses a length-(N/2) complex IFFT.
        let fft_len = if dct { frame_len } else { frame_len / 2 };
        let log_n = fft_len.trailing_zeros();
        let bitrev: Vec<usize> = (0..fft_len)
            .map(|i| i.reverse_bits() >> (usize::BITS - log_n))
            .collect();
        let mut fft_cos = Vec::with_capacity(fft_len / 2);
        let mut fft_sin = Vec::with_capacity(fft_len / 2);
        for k in 0..fft_len / 2 {
            let a = 2.0 * PI * k as f64 / fft_len as f64;
            fft_cos.push(a.cos() as f32);
            fft_sin.push(a.sin() as f32);
        }
        let (tw_cos, tw_sin) = if dct {
            // exp(+i * pi * k / (2 * N)) for k = 0..N
            let mut c = Vec::with_capacity(frame_len);
            let mut s = Vec::with_capacity(frame_len);
            for k in 0..frame_len {
                let a = PI * k as f64 / (2 * frame_len) as f64;
                c.push(a.cos() as f32);
                s.push(a.sin() as f32);
            }
            (c, s)
        } else {
            // exp(+i * 2 * pi * k / N) for k = 0..N/2
            let mut c = Vec::with_capacity(fft_len);
            let mut s = Vec::with_capacity(fft_len);
            for k in 0..fft_len {
                let a = 2.0 * PI * k as f64 / frame_len as f64;
                c.push(a.cos() as f32);
                s.push(a.sin() as f32);
            }
            (c, s)
        };
        Self {
            fft_len,
            bitrev,
            fft_cos,
            fft_sin,
            tw_cos,
            tw_sin,
            re: vec![0.0; fft_len],
            im: vec![0.0; fft_len],
        }
    }

    /// In-place unnormalized radix-2 complex IFFT: `sum_k X[k] * exp(+i * 2*pi * k * r / M)`.
    fn run_ifft(&mut self) {
        let m = self.fft_len;
        let mut step = 1usize;
        while step < m {
            let jump = step << 1;
            let stride = m / jump;
            for group in 0..step {
                let tw = group * stride;
                let wc = self.fft_cos[tw];
                let ws = self.fft_sin[tw];
                let mut pair = group;
                while pair < m {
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
    }

    /// Computes Bink's scaled DCT-III:
    /// `out[n] = (2 / N) * (x[0] + sum_{k=1}^{N-1} x[k] * cos(pi * (n + 0.5) * k / N))`.
    fn inverse_dct(&mut self, x: &[f32], out: &mut [f32]) {
        let n = self.fft_len;
        for (k, &xk) in x.iter().enumerate().take(n) {
            let rev = self.bitrev[k];
            self.re[rev] = xk * self.tw_cos[k];
            self.im[rev] = xk * self.tw_sin[k];
        }
        self.run_ifft();
        let scale = 2.0 / n as f32;
        let half = n / 2;
        for r in 0..half {
            out[2 * r] = self.re[r] * scale;
            out[2 * r + 1] = self.re[n - 1 - r] * scale;
        }
    }

    /// Computes Bink's inverse real DFT:
    /// `out[n] = 0.5 * x[0] + 0.5 * (-1)^n * x[1] + sum_{k=1}^{N/2-1} (x[2k]*cos + x[2k+1]*sin)`.
    fn inverse_rdft(&mut self, x: &[f32], out: &mut [f32]) {
        let m = self.fft_len;
        // k = 0: DC = x[0], Nyquist = x[1]
        self.re[0] = 0.5 * (x[0] + x[1]);
        self.im[0] = 0.5 * (x[0] - x[1]);
        for k in 1..m {
            let ar = x[2 * k];
            let ai = -x[2 * k + 1];
            let mk = m - k;
            let br = x[2 * mk];
            let bi = x[2 * mk + 1];
            let er = 0.5 * (ar + br);
            let ei = 0.5 * (ai + bi);
            let dr = 0.5 * (ar - br);
            let di = 0.5 * (ai - bi);
            let wc = self.tw_cos[k];
            let ws = self.tw_sin[k];
            // odd = (dr + i*di) * (wc + i*ws)
            let or = dr * wc - di * ws;
            let oi = dr * ws + di * wc;
            // G[k] = even + i * odd = (er - oi) + i * (ei + or)
            let rev = self.bitrev[k];
            self.re[rev] = er - oi;
            self.im[rev] = ei + or;
        }
        self.run_ifft();
        for r in 0..m {
            out[2 * r] = self.re[r];
            out[2 * r + 1] = self.im[r];
        }
    }
}

const RUN_LENGTHS: [usize; 16] = [2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 32, 64];

/// Portable software decoder for Bink audio (RDFT and DCT variants, Bink 1 and Bink 2).
pub struct BinkAudioDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    dct: bool,
    raw_floats: bool,
    second_generation: bool,
    coded: usize,
    frame_length: usize,
    overlap: usize,
    bands: Vec<usize>,
    quantizers: [f32; 96],
    root_scale: f32,
    previous: Vec<Vec<f32>>,
    first: bool,
    transform: BinkTransform,
    out: Vec<f32>,
}

impl BinkAudioDecoder {
    /// Creates a Bink audio decoder.
    ///
    /// `version`: Bink revision byte (`b'b'` reads raw IEEE-754 floats); bit 7 flags Bink 2.
    pub fn new(sample_rate: f64, channels: usize, dct: bool, version: usize) -> Option<Self> {
        let max_ch = if dct { 6 } else { 2 };
        if sample_rate <= 0.0 || channels == 0 || channels > max_ch {
            return None;
        }
        let speakers = speakers::wave_default(channels)?;
        let raw_floats = (version & 0x7F) == b'b' as usize;
        let second_generation = (version & 0x80) != 0;

        let mut rate = sample_rate as usize;
        let mut bits = if rate < 22050 {
            9usize
        } else if rate < 44100 {
            10
        } else {
            11
        };
        let coded = if !dct {
            if !raw_floats && channels == 2 {
                bits += 1;
            }
            rate *= channels;
            1
        } else {
            channels
        };

        let frame_length = 1usize << bits;
        let overlap = frame_length / 16;
        let half = rate.div_ceil(2);
        let root_scale = if dct {
            frame_length as f32 / ((frame_length as f32).sqrt() * 32768.0)
        } else {
            2.0 / ((frame_length as f32).sqrt() * 32768.0)
        };
        let quantizers: [f32; 96] = std::array::from_fn(|i| {
            ((i as f32) * 0.152_891_65).exp() * root_scale
        });

        let mut count = 1usize;
        while count < 25 && half > WMA_CRITICAL_FREQS[count - 1] as usize {
            count += 1;
        }
        let mut bands = Vec::with_capacity(count + 1);
        bands.push(2);
        for i in 1..count {
            bands.push(((WMA_CRITICAL_FREQS[i - 1] as usize) * frame_length / half) & !1);
        }
        bands.push(frame_length);

        let previous = vec![vec![0.0f32; overlap]; coded];
        let transform = BinkTransform::new(frame_length, dct);

        Some(Self {
            sample_rate,
            channels,
            speakers,
            dct,
            raw_floats,
            second_generation,
            coded,
            frame_length,
            overlap,
            bands,
            quantizers,
            root_scale,
            previous,
            first: true,
            transform,
            out: Vec::new(),
        })
    }

    fn read_float(&self, r: &mut LsbBitReader<'_>) -> f32 {
        if self.raw_floats {
            return f32::from_bits(r.read(32));
        }
        let power = r.read(5) as i32;
        let mantissa = r.read(23) as f32;
        let mut f = mantissa * 2.0f32.powi(power - 23);
        if r.bit() == 1 {
            f = -f;
        }
        f
    }

    fn decode_block(
        &mut self,
        r: &mut LsbBitReader<'_>,
        out: &mut [Vec<f32>],
        count: usize,
        offset: usize,
    ) -> bool {
        if self.dct {
            let _ = r.read(2);
        }
        let quant_bits = if self.second_generation { 7 } else { 8 };
        let mut coefficients = vec![0.0f32; self.frame_length + 2];
        let band_count = self.bands.len().saturating_sub(1);

        for ch in 0..count {
            let min_hdr = if self.raw_floats { 64 } else { 58 };
            if r.bits_left() < min_hdr {
                return false;
            }
            coefficients[0] = self.read_float(r) * self.root_scale;
            coefficients[1] = self.read_float(r) * self.root_scale;
            if r.bits_left() < (band_count * quant_bits) as isize {
                return false;
            }
            let mut q = Vec::with_capacity(band_count);
            for _ in 0..band_count {
                let idx = (r.read(quant_bits) as usize).min(95);
                q.push(self.quantizers[idx]);
            }
            let mut band = 0usize;
            let mut quant = q[0];
            let mut i = 2usize;
            while i < self.frame_length {
                let mut j = if self.raw_floats {
                    i + 16
                } else if r.bit() == 1 {
                    i + RUN_LENGTHS[r.read(4) as usize] * 8
                } else {
                    i + 8
                };
                j = j.min(self.frame_length);
                let width = r.read(4) as usize;
                if width == 0 {
                    coefficients[i..j].fill(0.0);
                    i = j;
                    while band < self.bands.len() && self.bands[band] < i {
                        quant = q[band.min(q.len() - 1)];
                        band += 1;
                    }
                } else if self.second_generation {
                    let run_len = j - i;
                    let mut values = vec![0u32; run_len];
                    for slot in &mut values {
                        *slot = r.read(width);
                    }
                    for &v in &values {
                        if band < self.bands.len() && self.bands[band] == i {
                            quant = q[band.min(q.len() - 1)];
                            band += 1;
                        }
                        coefficients[i] = if v > 0 {
                            (if r.bit() == 1 { -quant } else { quant }) * v as f32
                        } else {
                            0.0
                        };
                        i += 1;
                    }
                } else {
                    while i < j {
                        if band < self.bands.len() && self.bands[band] == i {
                            quant = q[band.min(q.len() - 1)];
                            band += 1;
                        }
                        let v = r.read(width);
                        coefficients[i] = if v != 0 {
                            (if r.bit() == 1 { -quant } else { quant }) * v as f32
                        } else {
                            0.0
                        };
                        i += 1;
                    }
                }
                if r.overrun {
                    return false;
                }
            }
            if self.dct {
                self.transform.inverse_dct(&coefficients, &mut out[ch + offset]);
            } else {
                self.transform.inverse_rdft(&coefficients, &mut out[ch + offset]);
            }
        }

        for ch in 0..count {
            let c = ch + offset;
            let total = (self.overlap * count) as f32;
            if !self.first {
                for (i, sample) in out[c].iter_mut().enumerate().take(self.overlap) {
                    let j = (ch + i * count) as f32;
                    *sample = (self.previous[c][i] * (total - j) + *sample * j) / total;
                }
            }
            self.previous[c]
                .copy_from_slice(&out[c][self.frame_length - self.overlap..self.frame_length]);
        }
        self.first = false;
        true
    }
}

impl AudioDecoder for BinkAudioDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.out.clear();
        if packet.len() < 4 {
            return None;
        }
        let mut r = LsbBitReader::new(packet, 4);
        let per_block = self.frame_length - self.overlap;
        let coded = self.coded.max(1);

        while r.bits_left() > 0 {
            let mut block = vec![vec![0.0f32; self.frame_length]; coded];
            let mut offset = 0usize;
            let mut ok = true;
            while offset < coded {
                let n = (coded - offset).min(2);
                if !self.decode_block(&mut r, &mut block, n, offset) {
                    ok = false;
                    break;
                }
                offset += 2;
                let pad = r.position.wrapping_neg() & 31;
                let _ = r.read(pad);
            }
            if !ok {
                break;
            }
            if self.dct {
                for i in 0..per_block {
                    for ch_buf in &block {
                        self.out.push(ch_buf[i]);
                    }
                }
            } else {
                self.out.extend_from_slice(&block[0][..per_block]);
            }
        }

        let aligned = (self.out.len() / self.channels) * self.channels;
        self.out.truncate(aligned);
        (!self.out.is_empty()).then_some(&self.out)
    }

    fn reset(&mut self) {
        self.first = true;
        for prev in &mut self.previous {
            prev.fill(0.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::TrackKind;

    #[test]
    fn inverse_rdft_matches_direct_formula() {
        for &n in &[64usize, 256, 512] {
            let mut tr = BinkTransform::new(n, false);
            let x: Vec<f32> = (0..n).map(|k| ((k as f32) * 0.23).sin() * 0.7).collect();
            let mut fast = vec![0.0f32; n];
            tr.inverse_rdft(&x, &mut fast);
            for (i, &got) in fast.iter().enumerate() {
                let mut expected = 0.5 * x[0] as f64
                    + 0.5 * if i & 1 == 0 { 1.0 } else { -1.0 } * x[1] as f64;
                for k in 1..(n / 2) {
                    let ang = 2.0 * PI * (k * i) as f64 / n as f64;
                    expected += x[2 * k] as f64 * ang.cos() + x[2 * k + 1] as f64 * ang.sin();
                }
                assert!(
                    (got as f64 - expected).abs() < 1e-3,
                    "RDFT N={n} i={i}: got={got} expected={expected}"
                );
            }
        }
    }

    #[test]
    fn inverse_dct3_matches_direct_formula() {
        for &n in &[64usize, 256, 512] {
            let mut tr = BinkTransform::new(n, true);
            let x: Vec<f32> = (0..n).map(|k| ((k as f32) * 0.31).cos() * 0.6).collect();
            let mut fast = vec![0.0f32; n];
            tr.inverse_dct(&x, &mut fast);
            let scale = 2.0 / n as f64;
            for (i, &got) in fast.iter().enumerate() {
                let mut sum = x[0] as f64;
                for (k, &xk) in x.iter().enumerate().skip(1) {
                    let ang = PI * (i as f64 + 0.5) * k as f64 / n as f64;
                    sum += xk as f64 * ang.cos();
                }
                let expected = sum * scale;
                assert!(
                    (got as f64 - expected).abs() < 1e-4,
                    "DCT-III N={n} i={i}: got={got} expected={expected}"
                );
            }
        }
    }

    #[test]
    fn opens_from_track_and_handles_short_packets() {
        let track = Track {
            kind: TrackKind::Audio,
            codec_id: "A_BINK".to_string(),
            codec_private: Some(vec![0, b'i']),
            sample_rate: 44100.0,
            channels: 2,
            ..Default::default()
        };
        let mut dec = open(&track).unwrap();
        assert_eq!(dec.sample_rate(), 44100.0);
        assert_eq!(dec.channels(), 2);
        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[0, 0, 0]).is_none());
        assert!(dec.decode(&[0, 0, 0, 0, 0xFF]).is_none());
        dec.reset();

        let bad = Track {
            codec_id: "A_OTHER".to_string(),
            ..track
        };
        assert!(open(&bad).is_none());
    }
}
