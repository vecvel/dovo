//! Sipro (ACELP.net) decoder for `A_REAL/SIPR` (5.0 / 6.5 / 8.5 kbit/s @ 8 kHz and 16 kbit/s @ 16 kHz).

use std::f64::consts::PI;

use super::tables::*;
use super::{synth_filter, LsbBits};
use crate::codec::real_audio::RealAudioHeader;
use crate::decoders::audio::speakers::speaker::CENTER;
use crate::decoders::audio::AudioDecoder;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Wide,
    K85,
    K65,
    K50,
}

struct Layout {
    subframes: usize,
    frames: usize,
    predictor_bits: usize,
    lsf_bits: [usize; 5],
    pitch_bits: &'static [usize],
    pitch_gain_bits: usize,
    pulse_bits: &'static [usize],
    gain_bits: usize,
    sharpening: f32,
}

#[derive(Default)]
struct Parameters {
    predictor: usize,
    lsf: [usize; 5],
    pitch: [usize; 5],
    pitch_gain: [usize; 5],
    pulses: [[usize; 10]; 5],
    gain: [usize; 5],
}

pub struct SiproDecoder {
    mode: Mode,
    sample_rate: f64,
    frame_bytes: usize,
    speakers: [u32; 1],
    lsf_history: [f32; 16],
    excitation_buffer: [f32; 452],
    energy_history: [f32; 4],
    lsp_history: [f32; 10],
    synth_buffer: [f32; 256],
    past_pitch_gain: f32,
    gain_memory: f32,
    high_pass: [f32; 2],
    postfilter_memory: [f32; 10],
    tilt_memory: f32,
    agc_memory: f32,
    postfilter_memory_5k0: [f32; 10],
    postfilter_synthesis: [f32; 250],
    pitch_lag_previous: i32,
    iir_memory: [f32; 16],
    filter_memories: [[f32; 16]; 2],
    pre_emphasis_memory: [f32; 16],
    synth_history: [f32; 16],
    lsp_history_wide: [f64; 16],
    /// For lost frames: the last frame's LSFs, integer pitch lag (narrow modes; the wide mode
    /// keeps `pitch_lag_previous`), fixed codebook gain (the adaptive one is `past_pitch_gain`)
    /// and LSF predictor, and the random fixed codebook's seed.
    lsf_last: [f32; 16],
    lag_last: i32,
    code_gain_last: f32,
    predictor_last: usize,
    seed: u16,
    pcm_out: Vec<f32>,
}

const POW05: [f32; 16] = [
    1.0 / 2.0,
    1.0 / 4.0,
    1.0 / 8.0,
    1.0 / 16.0,
    1.0 / 32.0,
    1.0 / 64.0,
    1.0 / 128.0,
    1.0 / 256.0,
    1.0 / 512.0,
    1.0 / 1024.0,
    1.0 / 2048.0,
    1.0 / 4096.0,
    1.0 / 8192.0,
    1.0 / 16384.0,
    1.0 / 32768.0,
    1.0 / 65536.0,
];

fn initial_lsp10() -> [f32; 10] {
    let mut out = [0.0f32; 10];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = ((i + 1) as f64 * PI / 11.0).cos() as f32;
    }
    out
}

fn initial_lsp16() -> [f64; 16] {
    let mut out = [0.0f64; 16];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = ((i + 1) as f64 * PI / 17.0).cos();
    }
    out
}

/// The LSFs (radians) the initial LSPs stand for.
fn initial_lsf(mode: Mode) -> [f32; 16] {
    let (order, step) = if mode == Mode::Wide { (16, PI / 17.0) } else { (10, PI / 11.0) };
    let mut out = [0.0f32; 16];
    for (i, slot) in out.iter_mut().enumerate().take(order) {
        *slot = ((i + 1) as f64 * step) as f32;
    }
    out
}

/// The first pitch lag a lost narrow-band frame repeats before any frame decoded (the shortest).
const INITIAL_LAG: i32 = 19;
const INITIAL_SEED: u16 = 21845;

/// Adds a lost frame's entry to the fixed codebook gain predictor's memory (dB, newest at
/// `newest`): 4 dB under the memory's mean, at least the memory's floor.
fn conceal_energy(history: &mut [f32], newest: usize) {
    let mean = history.iter().sum::<f32>() / history.len() as f32;
    if newest == 0 {
        history.copy_within(..history.len() - 1, 1);
    } else {
        history.copy_within(1.., 0);
    }
    history[newest] = (mean - 4.0).max(-14.0);
}

impl SiproDecoder {
    pub fn new(header: &RealAudioHeader) -> Option<Self> {
        let mode = match header.codec_frame_size() {
            20 => Mode::Wide,
            19 => Mode::K85,
            29 => Mode::K65,
            37 => Mode::K50,
            _ => return None,
        };
        Some(Self {
            mode,
            sample_rate: if mode == Mode::Wide { 16000.0 } else { 8000.0 },
            frame_bytes: header.codec_frame_size(),
            speakers: [CENTER],
            lsf_history: [0.0; 16],
            excitation_buffer: [0.0; 452],
            energy_history: [-14.0; 4],
            lsp_history: initial_lsp10(),
            synth_buffer: [0.0; 256],
            past_pitch_gain: 0.0,
            gain_memory: 0.0,
            high_pass: [0.0; 2],
            postfilter_memory: [0.0; 10],
            tilt_memory: 0.0,
            agc_memory: 0.0,
            postfilter_memory_5k0: [0.0; 10],
            postfilter_synthesis: [0.0; 250],
            pitch_lag_previous: 180,
            iir_memory: [0.0; 16],
            filter_memories: [[0.0; 16]; 2],
            pre_emphasis_memory: [0.0; 16],
            synth_history: [0.0; 16],
            lsp_history_wide: initial_lsp16(),
            lsf_last: initial_lsf(mode),
            lag_last: INITIAL_LAG,
            code_gain_last: 0.0,
            predictor_last: 0,
            seed: INITIAL_SEED,
            pcm_out: Vec::new(),
        })
    }

    /// One frame's parameters from the bitstream.
    fn parameters(r: &mut LsbBits<'_>, l: &Layout) -> Parameters {
        let mut q = Parameters::default();
        if l.predictor_bits > 0 {
            q.predictor = r.int(l.predictor_bits);
        }
        for i in 0..5 {
            q.lsf[i] = r.int(l.lsf_bits[i]);
        }
        for i in 0..l.subframes {
            q.pitch[i] = r.int(l.pitch_bits[i]);
            if l.pitch_gain_bits > 0 {
                q.pitch_gain[i] = r.int(l.pitch_gain_bits);
            }
            for j in 0..l.pulse_bits.len() {
                q.pulses[i][j] = r.int(l.pulse_bits[j]);
            }
            q.gain[i] = r.int(l.gain_bits);
        }
        q
    }

    /// A lost frame's parameters: random fixed codebook pulses (the rest is repeated or
    /// attenuated from the last frame).
    fn random_pulses(&mut self, l: &Layout) -> Parameters {
        let mut q = Parameters::default();
        for pulses in q.pulses.iter_mut().take(l.subframes) {
            for (slot, &bits) in pulses.iter_mut().zip(l.pulse_bits) {
                self.seed = self.seed.wrapping_mul(31821).wrapping_add(13849);
                *slot = self.seed as usize & ((1 << bits) - 1);
            }
        }
        q
    }

    fn layout(&self) -> Layout {
        match self.mode {
            Mode::Wide => Layout {
                subframes: 2,
                frames: 1,
                predictor_bits: 1,
                lsf_bits: [7, 8, 7, 7, 7],
                pitch_bits: &[9, 6],
                pitch_gain_bits: 4,
                pulse_bits: &[4, 5, 4, 5, 4, 5, 4, 5, 4, 5],
                gain_bits: 5,
                sharpening: 0.0,
            },
            Mode::K85 => Layout {
                subframes: 3,
                frames: 1,
                predictor_bits: 0,
                lsf_bits: [6, 7, 7, 7, 5],
                pitch_bits: &[8, 5, 5],
                pitch_gain_bits: 0,
                pulse_bits: &[9, 9, 9],
                gain_bits: 7,
                sharpening: 0.8,
            },
            Mode::K65 => Layout {
                subframes: 3,
                frames: 2,
                predictor_bits: 0,
                lsf_bits: [6, 7, 7, 7, 5],
                pitch_bits: &[8, 5, 5],
                pitch_gain_bits: 0,
                pulse_bits: &[5, 5, 5],
                gain_bits: 7,
                sharpening: 0.8,
            },
            Mode::K50 => Layout {
                subframes: 5,
                frames: 2,
                predictor_bits: 0,
                lsf_bits: [6, 7, 7, 7, 5],
                pitch_bits: &[8, 5, 8, 5, 5],
                pitch_gain_bits: 0,
                pulse_bits: &[10],
                gain_bits: 7,
                sharpening: 0.85,
            },
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn interpolate(
        buffer: &mut [f32],
        out_at: usize,
        in_at: usize,
        filter: &[f32],
        precision: usize,
        phase: usize,
        taps: usize,
        count: usize,
    ) {
        for n in 0..count {
            let mut v = 0.0f32;
            let mut idx = 0usize;
            let mut i = 0usize;
            while i < taps {
                v += buffer[in_at + n + i] * filter[idx + phase];
                idx += precision;
                i += 1;
                v += buffer[in_at + n - i] * filter[idx - phase];
            }
            buffer[out_at + n] = v;
        }
    }

    fn polynomial(lsp: &[f64], start: usize, half: usize) -> [f64; 9] {
        let mut f = [0.0f64; 9];
        f[0] = 1.0;
        f[1] = -2.0 * lsp[start];
        if half >= 2 {
            for i in 2..=half {
                let v = -2.0 * lsp[start + 2 * i - 2];
                f[i] = v * f[i - 1] + 2.0 * f[i - 2];
                for j in (2..i).rev() {
                    f[j] += f[j - 1] * v + f[j - 2];
                }
                f[1] += v;
            }
        }
        f
    }

    fn spacing(lsf: &mut [f32], minimum: f64, count: usize) {
        let mut previous = 0.0f32;
        for slot in lsf.iter_mut().take(count) {
            *slot = (*slot).max((previous as f64 + minimum) as f32);
            previous = *slot;
        }
    }

    fn lpc_from_pairs(lsp: &[f64; 10]) -> [f32; 10] {
        let mut lp = [0.0f32; 10];
        let pa = Self::polynomial(lsp, 0, 5);
        let q_short = Self::polynomial(lsp, 1, 4);
        let qa = |k: isize| -> f64 { if k < 0 { 0.0 } else { q_short[k as usize] } };
        let mut j = 9usize;
        for i in 1..5 {
            let paf = pa[i] * (1.0 + lsp[9]);
            let qaf = (qa(i as isize) - qa(i as isize - 2)) * (1.0 - lsp[9]);
            lp[i - 1] = ((paf + qaf) * 0.5) as f32;
            lp[j - 1] = ((paf - qaf) * 0.5) as f32;
            j -= 1;
        }
        lp[4] = ((1.0 + lsp[9]) * pa[5] * 0.5) as f32;
        lp[9] = lsp[9] as f32;
        lp
    }

    /// One frame from its parameters, or (`lost`) concealed: the last frame's LSFs, pitch lag and
    /// attenuated gains, with `q`'s random fixed codebook pulses.
    fn decode_narrow(&mut self, q: &Parameters, l: &Layout, lost: bool, out: &mut [f32]) {
        let subframes = l.subframes;
        let frame_size = subframes * 48;
        let mut lsf_new = [0.0f32; 10];
        if lost {
            // The predictor memory takes the residual that yields the repeated LSFs.
            lsf_new.copy_from_slice(&self.lsf_last[..10]);
            for i in 0..10 {
                self.lsf_history[i] =
                    (lsf_new[i] as f64 - SIPRO_MEAN_LSF[i] as f64 - self.lsf_history[i] as f64 * 0.33) as f32;
            }
        } else {
            let mut quantised = [0.0f32; 10];
            for i in 0..5 {
                let book = SIPRO_LSF_CODEBOOKS[i];
                let at = (2 * q.lsf[i]).min(book.len() - 2);
                quantised[2 * i] = book[at];
                quantised[2 * i + 1] = book[at + 1];
            }
            for i in 0..10 {
                lsf_new[i] =
                    (self.lsf_history[i] as f64 * 0.33 + quantised[i] as f64 + SIPRO_MEAN_LSF[i] as f64) as f32;
            }
            for i in 0..8 {
                let mut j = i as isize;
                while j >= 0 && lsf_new[j as usize] > lsf_new[j as usize + 1] {
                    lsf_new.swap(j as usize, j as usize + 1);
                    j -= 1;
                }
            }
            Self::spacing(&mut lsf_new, 0.0125 * PI, 9);
            lsf_new[9] = lsf_new[9].min((1.3 * PI) as f32);
            self.lsf_history[..10].copy_from_slice(&quantised);
            self.lsf_last[..10].copy_from_slice(&lsf_new);
        }
        for slot in &mut lsf_new[..9] {
            *slot = (*slot as f64).cos() as f32;
        }
        lsf_new[9] *= (6.153848 / PI) as f32;

        let mut predictors = [[0.0f32; 10]; 5];
        let step = 1.0f32 / subframes as f32;
        let mut t = step * 0.5;
        for pred in predictors.iter_mut().take(subframes) {
            let mut pairs = [0.0f64; 10];
            for j in 0..10 {
                pairs[j] = (self.lsp_history[j] * (1.0 - t) + t * lsf_new[j]) as f64;
            }
            *pred = Self::lpc_from_pairs(&pairs);
            t += step;
        }
        self.lsp_history = lsf_new;

        let mut excitation = 154usize;
        let mut first_lag = 0i32;
        let mut impulse = [0.0f32; 58];
        let synth = 16usize;
        for (i, a) in predictors.iter().enumerate().take(subframes) {
            let absolute = i == 0 || (i == 2 && self.mode == Mode::K50);
            let index = if lost {
                3 * self.lag_last + 1
            } else if absolute {
                let p = q.pitch[i] as i32;
                if p < 197 { p + 59 } else { 3 * p - 335 }
            } else {
                q.pitch[i] as i32 - 1 + 3 * (first_lag - 5).clamp(20, 143 - 9)
            };
            let lag = (index * 10923) >> 15;
            let fraction = index - 3 * lag - 1;
            if absolute {
                first_lag = lag;
            }
            self.lag_last = lag;
            let in_at = (excitation as isize - lag as isize + isize::from(fraction <= 0)) as usize;
            let phase = (2 * ((2 + fraction).rem_euclid(3) + 1)) as usize;
            Self::interpolate(&mut self.excitation_buffer, excitation, in_at, SIPRO_INTERPOLATION_6, 6, phase, 10, 48);

            let pulses = self.sparse_pulses(&q.pulses[i], self.past_pitch_gain < 0.8);
            let mut weighted = [0.0f32; 48];
            weighted[0] = 1.0;
            let mut denominator = [0.0f32; 10];
            for k in 0..10 {
                weighted[k + 1] = a[k] * SIPRO_WEIGHT_055[k];
                denominator[k] = a[k] * SIPRO_WEIGHT_07[k];
            }
            impulse[..10].fill(0.0);
            synth_filter(&mut impulse, 10, &denominator, &weighted, 48, 10);
            if (lag as usize) < 48 {
                for k in (lag as usize)..48 {
                    impulse[10 + k] += l.sharpening * impulse[10 + k - lag as usize];
                }
            }
            let mut fixed = [0.0f32; 48];
            for &(x, y) in &pulses {
                if x < 48 {
                    for k in x..48 {
                        fixed[k] += y * impulse[10 + k - x];
                    }
                }
            }
            let energy: f32 = fixed.iter().map(|v| v * v).sum();
            let average = (0.01 + energy) / 48.0;
            let (mut pitch_gain, mut gain_code) = if lost {
                conceal_energy(&mut self.energy_history, 3);
                ((0.9 * self.past_pitch_gain).min(0.9), 0.98 * self.code_gain_last)
            } else {
                let gain_index = q.gain[i].min(127);
                (SIPRO_GAINS[2 * gain_index], self.fixed_gain(SIPRO_GAINS[2 * gain_index + 1], average))
            };
            self.past_pitch_gain = pitch_gain;
            self.code_gain_last = gain_code;
            for (dst, &f) in self.excitation_buffer[excitation..excitation + 48].iter_mut().zip(fixed.iter()) {
                *dst = pitch_gain * *dst + gain_code * f;
            }
            pitch_gain = pitch_gain * (0.5 * pitch_gain);
            pitch_gain = pitch_gain.min(0.4);
            self.gain_memory = 0.7 * self.gain_memory + 0.3 * pitch_gain;
            self.gain_memory = self.gain_memory.min(pitch_gain);
            gain_code *= self.gain_memory;
            for (dst, &exc) in fixed.iter_mut().zip(self.excitation_buffer[excitation..excitation + 48].iter()) {
                *dst = exc - gain_code * *dst;
            }
            if self.mode == Mode::K50 {
                self.postfilter(a, &mut fixed);
                let mut exc = [0.0f32; 48];
                exc.copy_from_slice(&self.excitation_buffer[excitation..excitation + 48]);
                synth_filter(&mut self.postfilter_synthesis, 10 + i * 48, a, &exc, 48, 10);
            }
            synth_filter(&mut self.synth_buffer, synth + i * 48, a, &fixed, 48, 10);
            excitation += 48;
        }
        self.synth_buffer.copy_within((synth + frame_size - 10)..(synth + frame_size), synth - 10);
        if self.mode == Mode::K50 {
            for i in 0..subframes {
                let mut speech = 0.0f32;
                for k in 0..48 {
                    let s = self.postfilter_synthesis[10 + i * 48 + k];
                    speech += s * s;
                }
                self.gain_control(synth + i * 48, speech);
            }
            self.postfilter_synthesis.copy_within(frame_size..frame_size + 10, 0);
        }
        self.excitation_buffer.copy_within((excitation - 154)..excitation, 0);
        for (dst, &s) in out[..frame_size].iter_mut().zip(self.synth_buffer[synth..synth + frame_size].iter()) {
            let tmp = 0.939_805_8 * s
                - (-1.933_073_5) * self.high_pass[0]
                - 0.935_892 * self.high_pass[1];
            *dst = tmp + (-1.99997) * self.high_pass[0] + self.high_pass[1];
            self.high_pass[1] = self.high_pass[0];
            self.high_pass[0] = tmp;
        }
    }

    fn sparse_pulses(&self, p: &[usize; 10], low_gain: bool) -> Vec<(usize, f32)> {
        let mut list = Vec::with_capacity(6);
        match self.mode {
            Mode::K65 => {
                for (i, &pi) in p.iter().enumerate().take(3) {
                    list.push((3 * (pi & 0xF) + i, if (pi & 0x10) != 0 { -1.0 } else { 1.0 }));
                }
            }
            Mode::K85 => {
                for (i, &pi) in p.iter().enumerate().take(3) {
                    let x0 = 3 * ((pi >> 4) & 0xF) + i;
                    let x1 = 3 * (pi & 0xF) + i;
                    let y0 = if (pi & 0x100) != 0 { -1.0f32 } else { 1.0f32 };
                    list.push((x0, y0));
                    list.push((x1, if x1 < x0 { -y0 } else { y0 }));
                }
            }
            _ => {
                if low_gain {
                    let offset = if (p[0] & 0x200) != 0 { 2 } else { 0 };
                    let mut v = p[0];
                    for i in 0..3 {
                        let index = (v & 7) * 6 + 4 - i * 2;
                        list.push((index, if ((offset + index) & 3) != 0 { -1.0 } else { 1.0 }));
                        v >>= 3;
                    }
                } else {
                    let subset = (p[0] >> 8) & 1;
                    let sign = if (p[0] & 0x200) != 0 { -1.0f32 } else { 1.0f32 };
                    list.push((((p[0] >> 4) & 15) * 3 + subset, sign));
                    list.push(((p[0] & 15) * 3 + subset + 1, -sign));
                }
            }
        }
        list
    }

    fn fixed_gain(&mut self, correction: f32, average: f32) -> f32 {
        let mut predicted = 0.0f32;
        for (&pred, &hist) in SIPRO_ENERGY_PREDICTION.iter().zip(self.energy_history.iter()) {
            predicted += pred * hist;
        }
        let mean = (34.0 - 15.0 / (0.05 * 10.0f64.ln() / 2.0f64.ln())) as f32;
        let denom = (if average != 0.0 { average } else { 1.0 }).sqrt();
        let value = correction * 10.0f64.powf(0.05 * (predicted + mean) as f64) as f32 / denom;
        self.energy_history.copy_within(1..4, 0);
        self.energy_history[3] = 20.0 * correction.log10();
        value
    }

    fn postfilter(&mut self, a: &[f32; 10], samples: &mut [f32; 48]) {
        let mut denominator = [0.0f32; 10];
        let mut numerator = [0.0f32; 10];
        for k in 0..10 {
            denominator[k] = a[k] * SIPRO_WEIGHT_075[k];
            numerator[k] = a[k] * POW05[k];
        }
        let mut poles = [0.0f32; 58];
        poles[..10].copy_from_slice(&self.postfilter_memory);
        synth_filter(&mut poles, 10, &denominator, samples, 48, 10);
        self.postfilter_memory.copy_from_slice(&poles[48..58]);
        let last_tilt = poles[57];
        for k in (1..48).rev() {
            poles[10 + k] -= 0.4 * poles[9 + k];
        }
        poles[10] -= 0.4 * self.tilt_memory;
        self.tilt_memory = last_tilt;
        poles[..10].copy_from_slice(&self.postfilter_memory_5k0);
        self.postfilter_memory_5k0.copy_from_slice(&poles[48..58]);
        for n in 0..48 {
            let mut v = poles[10 + n];
            for i in 1..=10 {
                v += numerator[i - 1] * poles[10 + n - i];
            }
            samples[n] = v;
        }
    }

    fn gain_control(&mut self, start: usize, speech_energy: f32) {
        let mut filtered = 0.0f32;
        for k in 0..48 {
            let s = self.synth_buffer[start + k];
            filtered += s * s;
        }
        let mut scale = if filtered != 0.0 {
            ((speech_energy / filtered) as f64).sqrt() as f32
        } else {
            1.0
        };
        scale *= 1.0 - 0.9;
        let mut memory = self.agc_memory;
        for k in 0..48 {
            memory = 0.9 * memory + scale;
            self.synth_buffer[start + k] *= memory;
        }
        self.agc_memory = memory;
    }

    fn lpc_wide(lsp: &[f64; 16]) -> [f32; 16] {
        let pa = Self::polynomial(lsp, 0, 8);
        let qa = Self::polynomial(lsp, 1, 8);
        let mut lpc = [0.0f32; 16];
        for k in (0..8).rev() {
            let paf = pa[k + 1] + pa[k];
            let qaf = qa[k + 1] - qa[k];
            lpc[k] = (0.5 * (paf + qaf)) as f32;
            lpc[15 - k] = (0.5 * (paf - qaf)) as f32;
        }
        lpc
    }

    /// One frame from its parameters, or (`lost`) concealed as `decode_narrow` does.
    fn decode_wide(&mut self, q: &Parameters, lost: bool, out: &mut [f32]) {
        let mut lsf_new = [0.0f32; 16];
        if lost {
            // The predictor memory takes the residual that yields the repeated LSFs.
            let moving = SIPRO16_MOVING_AVERAGE[self.predictor_last];
            lsf_new = self.lsf_last;
            for i in 0..16 {
                self.lsf_history[i] =
                    (lsf_new[i] - SIPRO16_MEAN_LSF[i] - moving * self.lsf_history[i]) / (1.0 - moving);
            }
        } else {
            self.predictor_last = q.predictor & 1;
            let moving = SIPRO16_MOVING_AVERAGE[self.predictor_last];
            let mut quantised = [0.0f32; 16];
            for i in 0..4 {
                let book = SIPRO16_LSF_CODEBOOKS[i];
                let at = (3 * q.lsf[i]).min(book.len() - 3);
                quantised[3 * i..3 * i + 3].copy_from_slice(&book[at..at + 3]);
            }
            let last = SIPRO16_LSF_CODEBOOKS[4];
            let at = (4 * q.lsf[4]).min(last.len() - 4);
            quantised[12..16].copy_from_slice(&last[at..at + 4]);
            for i in 0..16 {
                lsf_new[i] = (1.0 - moving) * quantised[i] + moving * self.lsf_history[i] + SIPRO16_MEAN_LSF[i];
            }
            self.lsf_history = quantised;
            Self::spacing(&mut lsf_new, 0.0125 * PI / 2.0, 16);
            self.lsf_last = lsf_new;
        }
        let mut lsp_new = [0.0f64; 16];
        let mut lsp_first = [0.0f64; 16];
        for i in 0..16 {
            lsp_new[i] = lsf_new[i].cos() as f64;
            lsp_first[i] = (lsp_new[i] + self.lsp_history_wide[i]) * 0.5;
        }
        let predictors = [Self::lpc_wide(&lsp_first), Self::lpc_wide(&lsp_new)];
        self.lsp_history_wide = lsp_new;

        let synth = 16usize;
        self.synth_buffer[..16].copy_from_slice(&self.synth_history);
        let excitation = 292usize;
        for i in 0..2 {
            let sub = i * 80;
            let index = q.pitch[i] as i32;
            let delay3 = if lost || (i > 0 && index >= 62) {
                3 * self.pitch_lag_previous
            } else if i == 0 {
                if index < 390 { index + 88 } else { 3 * index - 690 }
            } else {
                3 * (self.pitch_lag_previous - 10).clamp(30, 281 - 19) + index - 2
            };
            let pitch_factor =
                if lost { (0.9 * self.past_pitch_gain).min(0.9) } else { SIPRO16_PITCH_GAINS[q.pitch_gain[i] & 15] };
            self.past_pitch_gain = pitch_factor;
            let repeat_gain = pitch_factor.min(1.0);
            let repeat_lag = ((delay3 + 1) * 10923) >> 15;
            self.pitch_lag_previous = repeat_lag;
            let delay = ((delay3 + 2) * 10923) >> 15;
            let fraction = delay3 + 2 - 3 * delay;
            Self::interpolate(
                &mut self.excitation_buffer,
                excitation + sub,
                (excitation + sub) - delay as usize + 1,
                SIPRO16_INTERPOLATION_3,
                3,
                (fraction + 1) as usize,
                10,
                80,
            );
            let mut fixed = [0.0f32; 80];
            for t in 0..5 {
                let second = q.pulses[i][2 * t + 1];
                let first = q.pulses[i][2 * t];
                let p1 = (second & 15) * 5 + t;
                let p2 = (first & 15) * 5 + t;
                let sign = if (second & 16) != 0 { -1.0f32 } else { 1.0f32 };
                for (x0, y0) in [(p2, if p2 < p1 { -sign } else { sign }), (p1, sign)] {
                    if repeat_lag <= 0 {
                        continue;
                    }
                    let mut x = x0;
                    let mut y = y0;
                    loop {
                        if x < 80 {
                            fixed[x] += y;
                        }
                        y *= repeat_gain;
                        x += repeat_lag as usize;
                        if x >= 80 {
                            break;
                        }
                    }
                }
            }
            let gain_code = if lost {
                conceal_energy(&mut self.energy_history[..2], 0);
                0.98 * self.code_gain_last
            } else {
                let correction = SIPRO16_GAINS[q.gain[i] & 31];
                let energy: f32 = fixed.iter().map(|v| v * v).sum();
                let mut mean = (19.0 - 15.0 / (0.05 * 10.0f64.ln() / 2.0f64.ln())) as f32;
                mean += self.energy_history[0] * SIPRO16_ENERGY_PREDICTION[0]
                    + self.energy_history[1] * SIPRO16_ENERGY_PREDICTION[1];
                let predicted = 80.0f32.sqrt() * ((10.0f64.ln() / 20.0 * mean as f64).exp() as f32)
                    / ((0.01 + energy as f64).sqrt() as f32);
                self.energy_history[1] = self.energy_history[0];
                self.energy_history[0] = 20.0 * correction.log10();
                correction * predicted
            };
            self.code_gain_last = gain_code;
            for (dst, &f) in self.excitation_buffer[excitation + sub..excitation + sub + 80].iter_mut().zip(fixed.iter()) {
                *dst = pitch_factor * *dst + gain_code * f;
            }
            let mut exc = [0.0f32; 80];
            exc.copy_from_slice(&self.excitation_buffer[excitation + sub..excitation + sub + 80]);
            synth_filter(&mut self.synth_buffer, synth + sub, &predictors[i], &exc, 80, 16);
        }
        self.synth_history.copy_from_slice(&self.synth_buffer[synth + 160 - 16..synth + 160]);
        self.excitation_buffer.copy_within(160..452, 0);
        self.wide_postfilter(out, synth);
        self.iir_memory = predictors[1];
    }

    fn wide_postfilter(&mut self, out: &mut [f32], synth: usize) {
        for ((dst, &mem), &p05) in self.filter_memories[0].iter_mut().zip(self.iir_memory.iter()).zip(POW05.iter()) {
            *dst = mem * p05;
        }
        let mut faded = [0.0f32; 46];
        faded[..16].copy_from_slice(&self.pre_emphasis_memory);
        let mut input30 = [0.0f32; 30];
        input30.copy_from_slice(&self.synth_buffer[synth..synth + 30]);
        synth_filter(&mut faded, 16, &self.filter_memories[1], &input30, 30, 16);
        self.synth_buffer[synth - 16..synth].copy_from_slice(&self.pre_emphasis_memory);
        for n in 0..30 {
            let mut v = self.synth_buffer[synth + n];
            for i in 1..=16 {
                v -= self.filter_memories[0][i - 1] * self.synth_buffer[synth + n - i];
            }
            self.synth_buffer[synth + n] = v;
        }
        let mut tail = [0.0f32; 146];
        tail[..16].copy_from_slice(&self.synth_buffer[synth + 14..synth + 30]);
        let mut rest = [0.0f32; 130];
        rest.copy_from_slice(&self.synth_buffer[synth + 30..synth + 160]);
        synth_filter(&mut tail, 16, &self.filter_memories[0], &rest, 130, 16);
        out[30..160].copy_from_slice(&tail[16..146]);
        self.pre_emphasis_memory.copy_from_slice(&out[144..160]);
        self.filter_memories.swap(0, 1);
        let mut s = 0.0f32;
        for i in 0..30 {
            out[i] = faded[16 + i] + s * (self.synth_buffer[synth + i] - faded[16 + i]);
            s += 1.0 / 30.0;
        }
    }
}

impl AudioDecoder for SiproDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }
    fn channels(&self) -> usize {
        1
    }
    fn speakers(&self) -> &[u32] {
        &self.speakers
    }
    fn frames_per_packet(&self) -> usize {
        match self.mode {
            Mode::Wide => 160,
            Mode::K85 => 144,
            Mode::K65 => 288,
            Mode::K50 => 480,
        }
    }
    /// Decodes the packet's frames; an empty packet is one lost frame (its bytes never arrived),
    /// concealed.
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let lost = packet.is_empty();
        let count = if lost { 1 } else { packet.len() / self.frame_bytes };
        if count == 0 {
            return None;
        }
        let l = self.layout();
        let per_frame = (if self.mode == Mode::Wide { 80 } else { 48 }) * l.subframes;
        self.pcm_out.resize(count * l.frames * per_frame, 0.0);
        for p in 0..count {
            let mut r = LsbBits::new(if lost { &[] } else { &packet[p * self.frame_bytes..(p + 1) * self.frame_bytes] });
            for f in 0..l.frames {
                let q = if lost { self.random_pulses(&l) } else { Self::parameters(&mut r, &l) };
                let base = (p * l.frames + f) * per_frame;
                if self.mode == Mode::Wide {
                    let mut out_frame = [0.0f32; 160];
                    self.decode_wide(&q, lost, &mut out_frame);
                    self.pcm_out[base..base + 160].copy_from_slice(&out_frame);
                } else {
                    let mut out_frame = [0.0f32; 240];
                    self.decode_narrow(&q, &l, lost, &mut out_frame[..per_frame]);
                    self.pcm_out[base..base + per_frame].copy_from_slice(&out_frame[..per_frame]);
                }
            }
        }
        Some(&self.pcm_out)
    }
    fn reset(&mut self) {
        self.lsf_history = [0.0; 16];
        self.excitation_buffer = [0.0; 452];
        self.energy_history = [-14.0; 4];
        self.lsp_history = initial_lsp10();
        self.synth_buffer = [0.0; 256];
        self.past_pitch_gain = 0.0;
        self.gain_memory = 0.0;
        self.high_pass = [0.0; 2];
        self.postfilter_memory = [0.0; 10];
        self.tilt_memory = 0.0;
        self.agc_memory = 0.0;
        self.postfilter_memory_5k0 = [0.0; 10];
        self.postfilter_synthesis = [0.0; 250];
        self.pitch_lag_previous = 180;
        self.iir_memory = [0.0; 16];
        self.filter_memories = [[0.0; 16]; 2];
        self.pre_emphasis_memory = [0.0; 16];
        self.synth_history = [0.0; 16];
        self.lsp_history_wide = initial_lsp16();
        self.lsf_last = initial_lsf(self.mode);
        self.lag_last = INITIAL_LAG;
        self.code_gain_last = 0.0;
        self.predictor_last = 0;
        self.seed = INITIAL_SEED;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decoder(flavor: usize) -> SiproDecoder {
        let header = RealAudioHeader {
            version: 4,
            four_cc: "sipr".into(),
            interleaver: "sipr".into(),
            flavor,
            coded_frame_size: 0,
            sub_packet_height: 6,
            frame_size: 320,
            sub_packet_size: 0,
            sample_rate: if flavor == 3 { 16000 } else { 8000 },
            sample_bits: 16,
            channels: 1,
            config: Vec::new(),
            length: 0,
        };
        SiproDecoder::new(&header).unwrap()
    }

    /// A lost frame (an empty packet) conceals one frame's worth of samples, fading: the
    /// attenuated gains bring a run of losses down towards silence.
    #[test]
    fn lost_frames_are_concealed_and_fade() {
        for flavor in 0..4 {
            let mut d = decoder(flavor);
            let frame: Vec<u8> = (0..d.frame_bytes).map(|k| (k * 37 + 11) as u8).collect();
            for _ in 0..20 {
                d.decode(&frame).unwrap();
            }
            let samples = d.frames_per_packet();
            let mut levels = Vec::new();
            for _ in 0..60 {
                let out = d.decode(&[]).unwrap();
                assert_eq!(out.len(), samples);
                assert!(out.iter().all(|v| v.is_finite()));
                levels.push(out.iter().map(|v| v * v).sum::<f32>());
            }
            assert!(levels[59] < 0.01 * levels[0].max(1e-12), "flavor {flavor}: {} then {}", levels[0], levels[59]);
            assert_eq!(d.decode(&frame).unwrap().len(), samples, "decodes on after the losses");
        }
    }
}
