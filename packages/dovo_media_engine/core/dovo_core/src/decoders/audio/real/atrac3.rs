//! ATRAC3 decoder: RealAudio (`A_REAL/ATRC` in RealMedia and Matroska), WAVE format 0x0270
//! (RIFF `.at3`, AVI, Matroska `A_MS/ACM`) and OMA.

use std::f64::consts::PI;
use std::sync::OnceLock;

use super::tables::*;
use super::{MsbBits, PrefixCode};
use crate::codec::real_audio::RealAudioHeader;
use crate::codec::riff;
use crate::decoders::audio::mdct::Mdct;
use crate::decoders::audio::speakers::speaker::*;
use crate::decoders::audio::AudioDecoder;

const KEY: [u8; 4] = [0x53, 0x7F, 0x61, 0x03];

struct Atrac3Statics {
    window: [f32; 512],
    qmf_window: [f32; 48],
    scale_factors: [f32; 64],
    gain_levels: [f32; 16],
    gain_steps: [f32; 31],
    codes: Vec<PrefixCode>,
}

fn statics() -> &'static Atrac3Statics {
    static S: OnceLock<Atrac3Statics> = OnceLock::new();
    S.get_or_init(|| {
        let mut window = [0.0f32; 512];
        let mut j = 255usize;
        for i in 0..128 {
            let wi = ((((i as f64 + 0.5) / 256.0 - 0.5) * PI).sin() + 1.0) as f32;
            let wj = ((((j as f64 + 0.5) / 256.0 - 0.5) * PI).sin() + 1.0) as f32;
            let norm = 0.5 * (wi * wi + wj * wj);
            window[i] = wi / norm;
            window[511 - i] = wi / norm;
            window[j] = wj / norm;
            window[511 - j] = wj / norm;
            j -= 1;
        }
        let mut qmf_window = [0.0f32; 48];
        for i in 0..24 {
            let s = ATRAC3_FILTER_HALF[i] * 2.0;
            qmf_window[i] = s;
            qmf_window[47 - i] = s;
        }
        let mut scale_factors = [0.0f32; 64];
        for (i, slot) in scale_factors.iter_mut().enumerate() {
            *slot = 2.0f64.powf((i as i32 - 15) as f64 / 3.0) as f32;
        }
        let mut gain_levels = [0.0f32; 16];
        for (i, slot) in gain_levels.iter_mut().enumerate() {
            *slot = 2.0f32.powi(4 - i as i32);
        }
        let mut gain_steps = [0.0f32; 31];
        for (i, slot) in gain_steps.iter_mut().enumerate() {
            *slot = 2.0f32.powf(-1.0 / 8.0 * (i as i32 - 15) as f32);
        }
        let codes = (0..7)
            .map(|i| PrefixCode::from_i8(ATRAC3_SPECTRAL_LENGTHS[i], ATRAC3_SPECTRAL_VALUES[i]))
            .collect();
        Atrac3Statics { window, qmf_window, scale_factors, gain_levels, gain_steps, codes }
    })
}

#[derive(Clone, Copy, Default)]
struct Gain {
    points: usize,
    levels: [usize; 8],
    locations: [usize; 8],
}

struct Tonal {
    position: usize,
    values: Vec<f32>,
}

struct Unit {
    previous: [f32; 1024],
    gains: [[Gain; 4]; 2],
    gain_switch: usize,
    spectrum: [f32; 1024],
    delays: [[f32; 46]; 3],
}

impl Default for Unit {
    fn default() -> Self {
        Self {
            previous: [0.0; 1024],
            gains: [[Gain::default(); 4]; 2],
            gain_switch: 0,
            spectrum: [0.0; 1024],
            delays: [[0.0; 46]; 3],
        }
    }
}

pub struct Atrac3Decoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    frame_bytes: usize,
    joint: bool,
    /// RealMedia's frames are XORed with `KEY`; WAVE's are plain.
    scrambled: bool,
    mdct: Mdct,
    units: Vec<Unit>,
    matrix_prev: Vec<[usize; 4]>,
    matrix_now: Vec<[usize; 4]>,
    matrix_next: Vec<[usize; 4]>,
    weighting: Vec<[usize; 6]>,
    output: Vec<[f32; 1024]>,
    descrambled: Vec<u8>,
    pcm_out: Vec<f32>,
}

impl Atrac3Decoder {
    /// RealMedia / Matroska `A_REAL/ATRC`: the RealAudio header's codec configuration (big-endian
    /// version 4, samples per frame, delay 0x88E, coding mode 2 or joint stereo 0x12). Its frames
    /// are stored scrambled.
    pub fn new(header: &RealAudioHeader) -> Option<Self> {
        let config = &header.config;
        if config.len() < 10 {
            return None;
        }
        let be = |at: usize, n: usize| -> usize {
            (0..n).fold(0usize, |acc, k| (acc << 8) | config[at + k] as usize)
        };
        let version = be(0, 4);
        let samples = be(4, 2);
        let delay = be(6, 2);
        let mode = be(8, 2);
        let count = usize::try_from(header.channels).ok()?;
        if version != 4 || samples != 1024usize.saturating_mul(count) || delay != 0x88E || (mode != 0x12 && mode != 2) {
            return None;
        }
        Self::with(count, header.sample_rate, header.sub_packet_size, mode == 0x12, true)
    }

    /// From a WAVEFORMATEX with format tag 0x0270 (RIFF `.at3`, AVI, Matroska `A_MS/ACM`; OMA
    /// files are described the same way): frames are stored as coded.
    pub fn from_wave_format(format: &[u8]) -> Option<Self> {
        let w = riff::atrac3_wave(format)?;
        Self::with(w.channels, w.sample_rate, w.frame_bytes, w.joint, false)
    }

    fn with(count: usize, sample_rate: i64, frame_bytes: usize, joint: bool, scrambled: bool) -> Option<Self> {
        if !(1..=8).contains(&count)
            || sample_rate <= 0
            || frame_bytes == 0
            || frame_bytes > 4096
            || !frame_bytes.is_multiple_of(count)
            || (joint && !count.is_multiple_of(2))
        {
            return None;
        }
        let mdct = Mdct::new(512)?;
        let pairs = (count / 2).max(1);
        let sp: Vec<u32> = if count == 1 {
            vec![CENTER]
        } else {
            [LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND, REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT]
                .into_iter()
                .take(count)
                .collect()
        };
        let _ = statics();
        Some(Self {
            sample_rate: sample_rate as f64,
            channels: count,
            speakers: sp,
            frame_bytes,
            joint,
            scrambled,
            mdct,
            units: (0..count).map(|_| Unit::default()).collect(),
            matrix_prev: vec![[3, 3, 3, 3]; pairs],
            matrix_now: vec![[3, 3, 3, 3]; pairs],
            matrix_next: vec![[3, 3, 3, 3]; pairs],
            weighting: vec![[0, 7, 0, 7, 0, 7]; pairs],
            output: vec![[0.0; 1024]; count],
            descrambled: vec![0; if scrambled { frame_bytes } else { 0 }],
            pcm_out: Vec::new(),
        })
    }

    fn decode_frame(&mut self, data: &[u8]) -> bool {
        if self.joint {
            let pair_bytes = self.frame_bytes / self.channels * 2;
            for ch in (0..self.channels).step_by(2) {
                let pair = ch / 2;
                let end = data.len().min((pair + 1) * pair_bytes);
                if pair * pair_bytes >= end {
                    return false;
                }
                let block = &data[pair * pair_bytes..end];
                if block.len() != pair_bytes {
                    return false;
                }
                let mut r = MsbBits::new(block);
                if !self.decode_unit(&mut r, ch, ch, false) {
                    return false;
                }
                let reversed: Vec<u8> = block.iter().copied().rev().collect();
                let mut skip = 0usize;
                let mut i = 4usize;
                while skip < reversed.len() && reversed[skip] == 0xF8 {
                    if i >= pair_bytes {
                        return false;
                    }
                    skip += 1;
                    i += 1;
                }
                let mut r2 = MsbBits::new(&reversed[skip..]);
                self.weighting[pair].copy_within(2..6, 0);
                self.weighting[pair][4] = r2.read(1) as usize;
                self.weighting[pair][5] = r2.read(3) as usize;
                for k in 0..4 {
                    self.matrix_prev[pair][k] = self.matrix_now[pair][k];
                    self.matrix_now[pair][k] = self.matrix_next[pair][k];
                    self.matrix_next[pair][k] = r2.read(2) as usize;
                }
                if !self.decode_unit(&mut r2, ch + 1, ch + 1, true) {
                    return false;
                }
                let (head, tail) = self.output.split_at_mut(ch + 1);
                let left = &mut head[ch];
                let right = &mut tail[0];
                Self::unmatrix(left, right, &self.matrix_prev[pair], &self.matrix_now[pair]);
                Self::apply_weights(left, right, &self.weighting[pair]);
            }
        } else {
            let unit_bytes = self.frame_bytes / self.channels;
            for c in 0..self.channels {
                let mut r = MsbBits::new(&data[c * unit_bytes..(c + 1) * unit_bytes]);
                if !self.decode_unit(&mut r, c, c, false) {
                    return false;
                }
            }
        }
        self.synthesize_output();
        true
    }

    /// A lost frame: decoded as silence (no spectrum, no gain control) with the last frame's
    /// stereo parameters, so its overlap fades out and the next frame starts from rest.
    fn conceal_frame(&mut self) {
        for c in 0..self.channels {
            let current = 1 - self.units[c].gain_switch;
            self.units[c].gains[current] = [Gain::default(); 4];
            self.reconstruct(c, c, -1);
        }
        if self.joint {
            for ch in (0..self.channels).step_by(2) {
                let pair = ch / 2;
                self.weighting[pair].copy_within(2..6, 0);
                self.matrix_prev[pair] = self.matrix_now[pair];
                self.matrix_now[pair] = self.matrix_next[pair];
                let (head, tail) = self.output.split_at_mut(ch + 1);
                Self::unmatrix(&mut head[ch], &mut tail[0], &self.matrix_prev[pair], &self.matrix_now[pair]);
                Self::apply_weights(&mut head[ch], &mut tail[0], &self.weighting[pair]);
            }
        }
        self.synthesize_output();
    }

    /// Appends the frame just decoded, interleaved.
    fn emit_output(&mut self) {
        for i in 0..1024 {
            for c in 0..self.channels {
                self.pcm_out.push(self.output[c][i]);
            }
        }
    }

    /// The QMF synthesis of each channel's four bands in `output`, in place.
    fn synthesize_output(&mut self) {
        for c in 0..self.channels {
            let mut b0 = [0.0f32; 256];
            let mut b1 = [0.0f32; 256];
            let mut b2 = [0.0f32; 256];
            let mut b3 = [0.0f32; 256];
            b0.copy_from_slice(&self.output[c][0..256]);
            b1.copy_from_slice(&self.output[c][256..512]);
            b2.copy_from_slice(&self.output[c][512..768]);
            b3.copy_from_slice(&self.output[c][768..1024]);
            let mut low = [0.0f32; 512];
            let mut high = [0.0f32; 512];
            Self::synthesis(&b0, &b1, &mut self.units[c].delays[0], &mut low);
            Self::synthesis(&b3, &b2, &mut self.units[c].delays[1], &mut high);
            Self::synthesis(&low, &high, &mut self.units[c].delays[2], &mut self.output[c]);
        }
    }

    fn decode_unit(&mut self, r: &mut MsbBits<'_>, unit_idx: usize, out_ch: usize, second: bool) -> bool {
        if self.joint && second {
            if r.read(2) != 3 {
                return false;
            }
        } else if r.read(6) != 0x28 {
            return false;
        }
        let bands = r.read(2) as usize;
        let current = 1 - self.units[unit_idx].gain_switch;
        for b in 0..4 {
            let mut g = Gain::default();
            if b <= bands {
                g.points = r.read(3) as usize;
                for j in 0..g.points {
                    g.levels[j] = r.read(4) as usize;
                    g.locations[j] = r.read(5) as usize;
                    if j > 0 && g.locations[j] <= g.locations[j - 1] {
                        return false;
                    }
                }
            }
            self.units[unit_idx].gains[current][b] = g;
        }
        let Some(tonal) = Self::read_tonal(r, bands) else {
            return false;
        };
        let subbands = Self::read_spectrum(r, &mut self.units[unit_idx]);
        if subbands < 0 {
            return false;
        }
        let mut last_tonal: isize = -1;
        for t in &tonal {
            last_tonal = last_tonal.max((t.position + t.values.len()) as isize);
            for (k, &v) in t.values.iter().enumerate() {
                if t.position + k < 1024 {
                    self.units[unit_idx].spectrum[t.position + k] += v;
                }
            }
        }
        let mut used = (ATRAC3_SUBBAND_EDGES[subbands as usize + 1] - 1) >> 8;
        if last_tonal >= 0 {
            used = used.max(((last_tonal + 256) >> 8) as i32);
        }
        self.reconstruct(unit_idx, out_ch, used);
        true
    }

    /// The unit's QMF bands up to `used` from its spectrum (the rest silent), gain compensated
    /// and overlapped with the last frame, into `output[out_ch]`.
    fn reconstruct(&mut self, unit_idx: usize, out_ch: usize, used: i32) {
        let current = 1 - self.units[unit_idx].gain_switch;
        let win = &statics().window;
        let mut transformed = [0.0f32; 512];
        let mut coeffs = [0.0f32; 256];
        for band in 0..4 {
            if band as i32 <= used {
                coeffs.copy_from_slice(&self.units[unit_idx].spectrum[band * 256..(band + 1) * 256]);
                if (band & 1) != 0 {
                    coeffs.reverse();
                }
                self.mdct.inverse(&coeffs, &mut transformed, -1.0 / 32768.0);
                for i in 0..512 {
                    transformed[i] *= win[i];
                }
            } else {
                transformed.fill(0.0);
            }
            let sw = self.units[unit_idx].gain_switch;
            let now = self.units[unit_idx].gains[sw][band];
            let next = self.units[unit_idx].gains[current][band];
            Self::compensate(
                &transformed,
                &mut self.units[unit_idx],
                band,
                now,
                next,
                &mut self.output[out_ch],
            );
        }
        self.units[unit_idx].gain_switch ^= 1;
    }

    fn compensate(input: &[f32; 512], u: &mut Unit, band: usize, now: Gain, next: Gain, out: &mut [f32; 1024]) {
        let st = statics();
        let base = band * 256;
        let scale = if next.points > 0 { st.gain_levels[next.levels[0]] } else { 1.0 };
        let mut pos = 0usize;
        if now.points > 0 {
            for i in 0..now.points {
                let last = (now.locations[i] << 3).min(256);
                let mut level = st.gain_levels[now.levels[i]];
                let following = if i + 1 < now.points { now.levels[i + 1] } else { 4 };
                let step = st.gain_steps[15 + following - now.levels[i]];
                while pos < last {
                    out[base + pos] = (input[pos] * scale + u.previous[base + pos]) * level;
                    pos += 1;
                }
                while pos < (last + 8).min(256) {
                    out[base + pos] = (input[pos] * scale + u.previous[base + pos]) * level;
                    level *= step;
                    pos += 1;
                }
            }
        }
        while pos < 256 {
            out[base + pos] = input[pos] * scale + u.previous[base + pos];
            pos += 1;
        }
        u.previous[base..base + 256].copy_from_slice(&input[256..512]);
    }

    fn mantissas(r: &mut MsbBits<'_>, selector: usize, fixed_length: bool, count: usize) -> Option<Vec<i32>> {
        let st = statics();
        let mut out = vec![0i32; count];
        let pairs = selector == 1;
        let codes = if pairs { count / 2 } else { count };
        if fixed_length {
            let bits = ATRAC3_FIXED_WIDTH[selector] as usize;
            for i in 0..codes {
                if pairs {
                    let v = if bits > 0 { r.read(bits) as usize } else { 0 };
                    out[2 * i] = ATRAC3_FIXED_PAIR_MANTISSA[v >> 2];
                    out[2 * i + 1] = ATRAC3_FIXED_PAIR_MANTISSA[v & 3];
                } else {
                    out[i] = if bits > 0 { r.read_signed(bits) } else { 0 };
                }
            }
        } else {
            for i in 0..codes {
                let v = st.codes[selector - 1].read(r)?;
                if pairs {
                    if v < 0 || 2 * v as usize + 1 >= ATRAC3_PAIR_MANTISSAS.len() {
                        return None;
                    }
                    let idx = 2 * v as usize;
                    out[2 * i] = ATRAC3_PAIR_MANTISSAS[idx];
                    out[2 * i + 1] = ATRAC3_PAIR_MANTISSAS[idx + 1];
                } else {
                    out[i] = v;
                }
            }
        }
        Some(out)
    }

    fn read_spectrum(r: &mut MsbBits<'_>, u: &mut Unit) -> isize {
        let st = statics();
        let count = r.read(5) as usize;
        let fixed = r.read(1) == 1;
        let mut selectors = [0usize; 33];
        let mut scales = [0usize; 33];
        for s in selectors.iter_mut().take(count + 1) {
            *s = r.read(3) as usize;
        }
        for i in 0..=count {
            if selectors[i] != 0 {
                scales[i] = r.read(6) as usize;
            }
        }
        for i in 0..=count {
            let first = ATRAC3_SUBBAND_EDGES[i] as usize;
            let last = ATRAC3_SUBBAND_EDGES[i + 1] as usize;
            if selectors[i] != 0 {
                let Some(m) = Self::mantissas(r, selectors[i], fixed, last - first) else {
                    return -1;
                };
                let scale = st.scale_factors[scales[i]] * ATRAC3_STEP_SCALE[selectors[i]];
                for (dst, &mantissa) in u.spectrum[first..last].iter_mut().zip(m.iter()) {
                    *dst = mantissa as f32 * scale;
                }
            } else {
                u.spectrum[first..last].fill(0.0);
            }
        }
        let edge = ATRAC3_SUBBAND_EDGES[count + 1] as usize;
        u.spectrum[edge..1024].fill(0.0);
        count as isize
    }

    fn read_tonal(r: &mut MsbBits<'_>, bands: usize) -> Option<Vec<Tonal>> {
        let st = statics();
        let count = r.read(5) as usize;
        if count == 0 {
            return Some(Vec::new());
        }
        let selector_mode = r.read(2) as usize;
        if selector_mode == 2 {
            return None;
        }
        let mut fixed = (selector_mode & 1) == 1;
        let mut list = Vec::new();
        for _ in 0..count {
            let mut flags = [false; 4];
            for f in flags.iter_mut().take(bands + 1) {
                *f = r.read(1) == 1;
            }
            let values = r.read(3) as usize;
            let step = r.read(3) as usize;
            if step <= 1 {
                return None;
            }
            if selector_mode == 3 {
                fixed = r.read(1) == 1;
            }
            for b in 0..((bands + 1) * 4) {
                if !flags[b >> 2] {
                    continue;
                }
                let coded = r.read(3) as usize;
                for _ in 0..coded {
                    let scale = r.read(6) as usize;
                    if list.len() >= 64 {
                        return None;
                    }
                    let position = b * 64 + r.read(6) as usize;
                    let n = (1024 - position).min(values + 1);
                    let m = Self::mantissas(r, step, fixed, n)?;
                    let factor = st.scale_factors[scale] * ATRAC3_STEP_SCALE[step];
                    list.push(Tonal {
                        position,
                        values: m.into_iter().map(|v| v as f32 * factor).collect(),
                    });
                }
            }
        }
        Some(list)
    }

    fn unmatrix(a: &mut [f32; 1024], b: &mut [f32; 1024], previous: &[usize; 4], current: &[usize; 4]) {
        let m = ATRAC3_MATRIX;
        for (i, band) in (0..1024).step_by(256).enumerate() {
            let s1 = previous[i];
            let s2 = current[i];
            let mut n = band;
            if s1 != s2 {
                let l1 = m[s1 * 2];
                let r1 = m[s1 * 2 + 1];
                let l2 = m[s2 * 2];
                let r2 = m[s2 * 2 + 1];
                while n < band + 8 {
                    let t = ((n - band) as f64 * 0.125) as f32;
                    let c1 = a[n];
                    let c2 = b[n];
                    let mixed = c1 * (l1 + t * (l2 - l1)) + c2 * (r1 + t * (r2 - r1));
                    a[n] = mixed;
                    b[n] = c1 * 2.0 - mixed;
                    n += 1;
                }
            }
            while n < band + 256 {
                let c1 = a[n];
                let c2 = b[n];
                match s2 {
                    0 => {
                        a[n] = c2 * 2.0;
                        b[n] = (c1 - c2) * 2.0;
                    }
                    1 => {
                        a[n] = (c1 + c2) * 2.0;
                        b[n] = c2 * -2.0;
                    }
                    _ => {
                        a[n] = c1 + c2;
                        b[n] = c1 - c2;
                    }
                }
                n += 1;
            }
        }
    }

    fn weights(index: usize, flag: usize) -> (f32, f32) {
        if index == 7 {
            return (1.0, 1.0);
        }
        let first = ((index & 7) as f64 / 7.0) as f32;
        let second = (2.0 - (first * first) as f64).sqrt() as f32;
        if flag != 0 { (second, first) } else { (first, second) }
    }

    fn apply_weights(a: &mut [f32; 1024], b: &mut [f32; 1024], p: &[usize; 6]) {
        if p[1] == 7 && p[3] == 7 {
            return;
        }
        let w0 = Self::weights(p[1], p[0]);
        let w1 = Self::weights(p[3], p[2]);
        for band in (256..1024).step_by(256) {
            let mut n = band;
            while n < band + 8 {
                let t = ((n - band) as f64 * 0.125) as f32;
                a[n] *= w0.0 + t * (w0.1 - w0.0);
                b[n] *= w1.0 + t * (w1.1 - w1.0);
                n += 1;
            }
            while n < band + 256 {
                a[n] *= w1.0;
                b[n] *= w1.1;
                n += 1;
            }
        }
    }

    /// Two-band QMF synthesis of `low` and `high` (up to 512 samples each) into twice as many
    /// samples of `out`, with the filter's 46-sample history in `delay`.
    fn synthesis(low: &[f32], high: &[f32], delay: &mut [f32; 46], out: &mut [f32]) {
        let n = low.len().min(high.len()).min(out.len() / 2).min(512);
        let mut work = [0.0f32; 46 + 1024];
        work[..46].copy_from_slice(delay);
        for (pair, (&l, &h)) in work[46..46 + 2 * n].as_chunks_mut::<2>().0.iter_mut().zip(low.iter().zip(high)) {
            *pair = [l + h, l - h];
        }
        let w = statics().qmf_window.as_chunks::<2>().0;
        for (j, o) in out[..2 * n].as_chunks_mut::<2>().0.iter_mut().enumerate() {
            let (mut s1, mut s2) = (0.0f32, 0.0f32);
            for (t, c) in work[2 * j..2 * j + 48].as_chunks::<2>().0.iter().zip(w) {
                s1 += t[0] * c[0];
                s2 += t[1] * c[1];
            }
            *o = [s2, s1];
        }
        delay.copy_from_slice(&work[2 * n..2 * n + 46]);
    }
}

impl AudioDecoder for Atrac3Decoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }
    fn channels(&self) -> usize {
        self.channels
    }
    fn speakers(&self) -> &[u32] {
        &self.speakers
    }
    fn frames_per_packet(&self) -> usize {
        1024
    }
    fn pre_roll_ns(&self) -> i64 {
        2048 * 1_000_000_000 / (self.sample_rate.max(1.0) as i64)
    }
    /// Decodes the packet's frames; an empty packet is one lost frame (its bytes never arrived),
    /// concealed.
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.pcm_out.clear();
        self.pcm_out.reserve((packet.len() / self.frame_bytes).max(1) * 1024 * self.channels);
        if packet.is_empty() {
            self.conceal_frame();
            self.emit_output();
        }
        let mut descrambled = std::mem::take(&mut self.descrambled);
        for frame in packet.chunks_exact(self.frame_bytes) {
            let data = if self.scrambled {
                for (k, (slot, &b)) in descrambled.iter_mut().zip(frame).enumerate() {
                    *slot = b ^ KEY[k & 3];
                }
                &descrambled[..]
            } else {
                frame
            };
            if self.decode_frame(data) {
                self.emit_output();
            }
        }
        self.descrambled = descrambled;
        (!self.pcm_out.is_empty()).then_some(&self.pcm_out)
    }
    fn reset(&mut self) {
        self.units = (0..self.channels).map(|_| Unit::default()).collect();
        let pairs = (self.channels / 2).max(1);
        self.matrix_prev = vec![[3, 3, 3, 3]; pairs];
        self.matrix_now = vec![[3, 3, 3, 3]; pairs];
        self.matrix_next = vec![[3, 3, 3, 3]; pairs];
        self.weighting = vec![[0, 7, 0, 7, 0, 7]; pairs];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opens_mono_config_and_decodes_zero_unit() {
        // RealAudio ATRAC3 config: version=4, samples=1024, delay=0x88E, mode=2 (single units).
        let config = [0, 0, 0, 4, 0x04, 0x00, 0x08, 0x8E, 0x00, 0x02];
        let header = RealAudioHeader {
            version: 5,
            four_cc: "atrc".into(),
            interleaver: "genr".into(),
            flavor: 0,
            coded_frame_size: 96,
            sub_packet_height: 1,
            frame_size: 96,
            sub_packet_size: 96,
            sample_rate: 44100,
            sample_bits: 16,
            channels: 1,
            config: config.to_vec(),
            length: 0,
        };
        let mut dec = Atrac3Decoder::new(&header).expect("valid ATRAC3 header");
        assert_eq!(dec.sample_rate(), 44100.0);
        assert_eq!(dec.channels(), 1);
        assert_eq!(dec.frames_per_packet(), 1024);

        // Minimal valid single unit: 6-bit sync 0x28, bands=0, points=0, tonal=0, subbands=0, fixed=0, selector=0.
        let mut raw = vec![0u8; 96];
        raw[0] = 0x28 << 2;
        let mut scrambled = raw.clone();
        for (k, slot) in scrambled.iter_mut().enumerate() {
            *slot ^= KEY[k & 3];
        }
        let pcm = dec.decode(&scrambled).expect("decodes one ATRAC3 frame");
        assert_eq!(pcm.len(), 1024);
        assert!(pcm.iter().all(|v| v.is_finite()));
        dec.reset();
    }

    /// A WAVEFORMATEX for ATRAC3 with its 14-byte extension, holding the given fields whether or
    /// not they make a usable setup.
    fn wave_format(channels: u16, block_align: u16, mode: u16, frames_per_block: u16) -> Vec<u8> {
        let setup = riff::Atrac3Wave { channels: 2, sample_rate: 44100, frame_bytes: 192, frames_per_block: 1, joint: false };
        let mut format = setup.format();
        for (at, value) in [(2, channels), (12, block_align), (24, mode), (26, mode), (28, frames_per_block)] {
            format[at..at + 2].copy_from_slice(&value.to_le_bytes());
        }
        format
    }

    fn wave_track(format: &[u8]) -> crate::media::Track {
        riff::riff_audio(format).unwrap().0
    }

    /// A unit of silence: sync, one band, nothing coded.
    fn silent_unit(bytes: usize) -> Vec<u8> {
        let mut unit = vec![0u8; bytes];
        unit[0] = 0x28 << 2;
        unit
    }

    /// ATRAC3 in RIFF (`.at3`) stores frames as coded; only RealAudio scrambles them. Every RIFF
    /// file used to fail to decode (each frame was descrambled, so no unit found its sync).
    #[test]
    fn wave_format_frames_are_not_scrambled() {
        let track = wave_track(&wave_format(1, 96, 0, 1));
        assert_eq!(track.codec_id, "A_MS/ACM");
        let mut dec = crate::decoders::audio::open(&track).expect("ATRAC3 decoder from the WAVE format");
        assert_eq!((dec.channels(), dec.sample_rate()), (1, 44100.0));
        assert_eq!(dec.decode(&silent_unit(96)).map(<[f32]>::len), Some(1024));
        let mut scrambled = silent_unit(96);
        for (k, slot) in scrambled.iter_mut().enumerate() {
            *slot ^= KEY[k & 3];
        }
        assert!(dec.decode(&scrambled).is_none());
    }

    /// A WAVE block may hold more than one frame (the format's frames per block): each decodes. A
    /// lost frame (an empty packet) is one silent frame.
    #[test]
    fn wave_format_blocks_of_two_frames_decode_both() {
        for (block_align, unit) in [(384, 96), (768, 192)] {
            let format = wave_format(2, block_align, 0, 2);
            let setup = riff::atrac3_wave(&format).expect("valid ATRAC3 format");
            assert_eq!((setup.frame_bytes, setup.frames_per_block, setup.joint), (2 * unit, 2, false));
            let mut dec = crate::decoders::audio::open(&wave_track(&format)).unwrap();
            let block: Vec<u8> = (0..4).flat_map(|_| silent_unit(unit)).collect();
            let pcm = dec.decode(&block).expect("decodes both frames");
            assert_eq!(pcm.len(), 2 * 1024 * 2);
            assert!(pcm.iter().all(|v| v.is_finite()));
            let pcm = dec.decode(&[]).expect("conceals a lost frame");
            assert_eq!(pcm.len(), 1024 * 2);
            assert!(pcm.iter().all(|v| v.is_finite()));
        }
    }

    /// A WAVE format the decoder can't use keeps the track, without a decoder. Any non-zero coding
    /// mode is joint stereo, as the reference decoder reads it.
    #[test]
    fn unusable_wave_formats_have_no_decoder() {
        for (channels, block_align, mode, frames_per_block, why) in [
            (1, 192, 1, 1, "joint stereo in mono"),
            (2, 0, 0, 1, "no frame size"),
            (2, 200, 0, 1, "not a frame size"),
            (2, 384, 0, 0, "no frames per block"),
        ] {
            let track = wave_track(&wave_format(channels, block_align, mode, frames_per_block));
            assert_eq!(track.codec_id, "A_MS/ACM/0270", "{why}");
            assert!(crate::decoders::audio::open(&track).is_none(), "{why}");
        }
        assert!(riff::atrac3_wave(&wave_format(2, 192, 2, 1)).is_some_and(|w| w.joint));
    }
}
