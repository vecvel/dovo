//! AMR-NB speech decoder (3GPP TS 26.073 / TS 26.090 / TS 26.091 / TS 26.092).
//!
//! A 20 ms frame is 160 samples at 8 kHz in four 40-sample subframes. Each frame carries 10 LSFs
//! (one set, or two for 12.2 kbit/s), and per subframe a pitch lag, an algebraic pulse codebook,
//! and the pitch/codebook gains. Synthesis runs the adaptive + fixed excitation through a
//! 10th-order LP filter, followed by the adaptive post-filter and a 60 Hz high-pass filter.

use super::fixed::*;
use super::nb_tables as t;

pub const FRAME_LENGTH: usize = 160;
const SUBFRAME: usize = 40;
const ORDER: usize = 10;
const MAX_LAG: usize = 143;
const INTERPOLATION_TAPS: usize = 11;
/// Where the current subframe starts in the excitation history.
const EXC_BASE: usize = MAX_LAG + INTERPOLATION_TAPS;

pub const MR475: usize = 0;
pub const MR515: usize = 1;
pub const MR59: usize = 2;
pub const MR67: usize = 3;
pub const MR74: usize = 4;
pub const MR795: usize = 5;
pub const MR102: usize = 6;
pub const MR122: usize = 7;
pub const SID: usize = 8;

/// Comfort noise generator state (3GPP TS 26.092).
struct ComfortNoise {
    since_last_sid: i16,
    sid_period_inverse: i16,
    log_energy: i16,
    old_log_energy: i16,
    seed: i32,
    lsf_history_at: usize,
    lsf_history: [i16; 80],
    lsf_deviation: [i16; 80],
    log_gain_mean: i16,
    log_energy_history_at: usize,
    log_energy_history: [i16; 8],
    log_energy_adjust: i16,
    hangover_count: i16,
    elapsed: i16,
    sid_frame: bool,
    valid_data: bool,
    hangover_added: bool,
    state: AmrSynthesisState,
    data_updated: bool,
    lsp: [i16; ORDER],
    lsp_old: [i16; ORDER],
}

impl ComfortNoise {
    fn new() -> Self {
        let mut lsf_history = [0i16; 80];
        for k in 0..8 {
            lsf_history[k * 10..(k + 1) * 10].copy_from_slice(&t::LSF_MEAN_SPLIT5);
        }
        Self {
            since_last_sid: 0,
            sid_period_inverse: 1 << 13,
            log_energy: 3500,
            old_log_energy: 3500,
            seed: 0x7081_6958,
            lsf_history_at: 0,
            lsf_history,
            lsf_deviation: [0; 80],
            log_gain_mean: 0,
            log_energy_history_at: 0,
            log_energy_history: [3500; 8],
            log_energy_adjust: 0,
            hangover_count: 7,
            elapsed: 32767,
            sid_frame: false,
            valid_data: false,
            hangover_added: false,
            state: AmrSynthesisState::ComfortNoise,
            data_updated: false,
            lsp: [0; ORDER],
            lsp_old: [0; ORDER],
        }
    }
}

struct HighPassState {
    y2hi: i16,
    y2lo: i16,
    y1hi: i16,
    y1lo: i16,
    x0: i16,
    x1: i16,
}

impl HighPassState {
    fn zero() -> Self {
        Self { y2hi: 0, y2lo: 0, y1hi: 0, y1lo: 0, x0: 0, x1: 0 }
    }
}

pub struct AmrNbSpeechDecoder {
    exc: [i16; EXC_BASE + SUBFRAME],
    syn_memory: [i16; ORDER],
    lsp_old: [i16; ORDER],
    past_lsf: [i16; ORDER],
    past_residual: [i16; ORDER],
    sharp: i16,
    old_lag: i16,
    lag_buffer: i16,
    prev_bad: bool,
    prev_degraded: bool,
    /// Bad-frame state machine (`0` good .. `6` many bad frames in a row).
    bad_state: i16,
    in_background_noise: bool,
    voiced_hangover: i16,
    exc_energy_history: [i16; 9],
    ltp_gain_history: [i16; 9],
    no_data_seed: i16,

    // Codebook gain smoothing.
    cb_gain_history: [i16; 7],
    hang_var: i16,
    hang_count: i16,
    lsp_mean: [i16; ORDER],

    // Gain concealment.
    pitch_gain_buffer: [i16; 5],
    past_pitch_gain: i16,
    prev_good_pitch_gain: i16,
    code_gain_buffer: [i16; 5],
    past_code_gain: i16,
    prev_good_code_gain: i16,

    // Code gain MA prediction (20*log10 and log2 energies, Q10).
    past_energy: [i16; 4],
    past_energy_122: [i16; 4],

    // Background noise detector.
    frame_energy_history: [i16; 60],
    bg_hangover: i16,

    // Phase dispersion.
    disp_gains: [i16; 5],
    disp_prev_state: i16,
    disp_prev_cb_gain: i16,
    disp_locked: bool,
    disp_onset: i16,

    // Comfort noise.
    cn: ComfortNoise,

    // Post-filter and output high-pass.
    post_syn_memory: [i16; ORDER],
    post_history: [i16; FRAME_LENGTH + ORDER],
    post_gain: i16,
    tilt_memory: i16,
    hp: HighPassState,
}

impl Default for AmrNbSpeechDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl AmrNbSpeechDecoder {
    pub fn new() -> Self {
        Self {
            exc: [0; EXC_BASE + SUBFRAME],
            syn_memory: [0; ORDER],
            lsp_old: t::LSP_START,
            past_lsf: t::LSF_MEAN_SPLIT5,
            past_residual: [0; ORDER],
            sharp: 0,
            old_lag: 40,
            lag_buffer: 40,
            prev_bad: false,
            prev_degraded: false,
            bad_state: 0,
            in_background_noise: false,
            voiced_hangover: 0,
            exc_energy_history: [0; 9],
            ltp_gain_history: [0; 9],
            no_data_seed: 21845,
            cb_gain_history: [0; 7],
            hang_var: 0,
            hang_count: 0,
            lsp_mean: t::LSF_MEAN_SPLIT5,
            pitch_gain_buffer: [1640; 5],
            past_pitch_gain: 0,
            prev_good_pitch_gain: 16384,
            code_gain_buffer: [1; 5],
            past_code_gain: 0,
            prev_good_code_gain: 1,
            past_energy: [-14336; 4],
            past_energy_122: [-2381; 4],
            frame_energy_history: [0; 60],
            bg_hangover: 0,
            disp_gains: [0; 5],
            disp_prev_state: 0,
            disp_prev_cb_gain: 0,
            disp_locked: false,
            disp_onset: 0,
            cn: ComfortNoise::new(),
            post_syn_memory: [0; ORDER],
            post_history: [0; FRAME_LENGTH + ORDER],
            post_gain: 4096,
            tilt_memory: 0,
            hp: HighPassState::zero(),
        }
    }

    /// Resets back to the state of a fresh decoder (also called after a homing frame).
    pub fn reset(&mut self) {
        self.reset_speech_state(true);
        self.cn = ComfortNoise::new();
        self.post_syn_memory = [0; ORDER];
        self.post_history = [0; FRAME_LENGTH + ORDER];
        self.post_gain = 4096;
        self.tilt_memory = 0;
        self.hp = HighPassState::zero();
    }

    /// Speech decoder reset; comfort noise frames perform the partial reset (`full = false`).
    fn reset_speech_state(&mut self, full: bool) {
        self.exc.fill(0);
        if full {
            self.syn_memory = [0; ORDER];
            self.lsp_old = t::LSP_START;
            self.exc_energy_history = [0; 9];
            self.lsp_mean = t::LSF_MEAN_SPLIT5;
            self.past_energy = [-14336; 4];
            self.past_energy_122 = [-2381; 4];
        }
        self.sharp = 0;
        self.old_lag = 40;
        self.prev_bad = false;
        self.prev_degraded = false;
        self.bad_state = 0;
        self.lag_buffer = 40;
        self.in_background_noise = false;
        self.voiced_hangover = 0;
        self.ltp_gain_history = [0; 9];
        self.cb_gain_history = [0; 7];
        self.hang_var = 0;
        self.hang_count = 0;
        self.past_residual = [0; ORDER];
        self.past_lsf = t::LSF_MEAN_SPLIT5;
        self.pitch_gain_buffer = [1640; 5];
        self.past_pitch_gain = 0;
        self.prev_good_pitch_gain = 16384;
        self.code_gain_buffer = [1; 5];
        self.past_code_gain = 0;
        self.prev_good_code_gain = 1;
        self.frame_energy_history = [0; 60];
        self.bg_hangover = 0;
        self.no_data_seed = 21845;
        self.disp_gains = [0; 5];
        self.disp_prev_state = 0;
        self.disp_prev_cb_gain = 0;
        self.disp_locked = false;
        self.disp_onset = 0;
    }

    /// Decodes one frame into 160 samples (13-bit, left-aligned in `i16`).
    pub fn decode(
        &mut self,
        mode: usize,
        kind: AmrFrameKind,
        input: &[i16],
        synth: &mut [i16; FRAME_LENGTH],
    ) {
        synth.fill(0);
        let mut az = [0i16; 4 * (ORDER + 1)];
        let state = self.receive_state(kind);
        if state != AmrSynthesisState::Speech {
            self.reset_speech_state(false);
            self.comfort_noise(state, mode, input, synth, &mut az);
            self.lsp_old = lsf_to_lsp(&self.past_lsf);
            let lsf = self.past_lsf;
            self.update_lsp_mean(&lsf);
        } else {
            let bad = kind != AmrFrameKind::Speech;
            let mut rand_buf = [0i16; 60];
            let params: &[i16] = if kind == AmrFrameKind::NoData {
                let n = self.random_parameters(mode, &mut rand_buf);
                &rand_buf[..n]
            } else {
                input
            };
            self.speech(mode, bad, params, synth, &mut az);
        }
        self.cn.state = state;
        self.post_filter(mode, synth, &az);
        self.high_pass(synth);
        for s in synth.iter_mut() {
            *s &= !7;
        }
    }

    // Speech frames.

    fn speech(
        &mut self,
        mode: usize,
        bad: bool,
        params: &[i16],
        synth: &mut [i16; FRAME_LENGTH],
        az: &mut [i16; 4 * (ORDER + 1)],
    ) {
        let degraded = false;
        if bad {
            self.bad_state = (self.bad_state + 1).min(6);
        } else if self.bad_state == 6 {
            self.bad_state = 5;
        } else {
            self.bad_state = 0;
        }
        if self.cn.state == AmrSynthesisState::ComfortNoise {
            self.bad_state = 5;
            self.prev_bad = false;
        } else if self.cn.state == AmrSynthesisState::ComfortNoiseMuted {
            self.bad_state = 5;
            self.prev_bad = true;
        }

        let prev_lsf = self.past_lsf;
        let mut p: usize;
        if mode != MR122 {
            let idx = [
                params.first().copied().unwrap_or(0),
                params.get(1).copied().unwrap_or(0),
                params.get(2).copied().unwrap_or(0),
            ];
            let lsp_new = self.decode_lsf_split3(mode, bad, &idx);
            p = 3;
            interpolate_quarter(&self.lsp_old, &lsp_new, az);
            self.lsp_old = lsp_new;
        } else {
            let idx = [
                params.first().copied().unwrap_or(0),
                params.get(1).copied().unwrap_or(0),
                params.get(2).copied().unwrap_or(0),
                params.get(3).copied().unwrap_or(0),
                params.get(4).copied().unwrap_or(0),
            ];
            let (lsp_mid, lsp_new) = self.decode_lsf_split5(bad, &idx);
            p = 5;
            interpolate_half(&self.lsp_old, &lsp_mid, &lsp_new, az);
            self.lsp_old = lsp_new;
        }

        let low_rate = mode == MR475 || mode == MR515 || mode == MR59;
        let mut gain_475_index = 0i16;
        let mut code: [i16; SUBFRAME];
        let mut excite_p = [0i16; SUBFRAME];
        let mut enhanced = [0i16; SUBFRAME];
        let base = EXC_BASE;

        for sub in 0..4 {
            let start = sub * SUBFRAME;
            let even = sub % 2 == 0;
            let absolute = sub == 0 || (sub == 2 && mode != MR475 && mode != MR515);
            let mut lag: i16;
            let mut lag_frac: i16;
            let lag_index = params.get(p).copied().unwrap_or(0);
            p += 1;

            if mode != MR122 {
                let four_bit = mode <= MR67;
                let (low_off, range): (i16, i16) = if mode == MR795 { (10, 19) } else { (5, 9) };
                let mut min_lag = (self.old_lag - low_off).max(20);
                let mut max_lag = min_lag + range;
                if max_lag > MAX_LAG as i16 {
                    max_lag = MAX_LAG as i16;
                    min_lag = max_lag - range;
                }
                (lag, lag_frac) = decode_lag_third(
                    lag_index,
                    min_lag,
                    max_lag,
                    absolute,
                    self.old_lag,
                    four_bit,
                );
                self.lag_buffer = lag;
                if bad {
                    if self.old_lag < MAX_LAG as i16 {
                        self.old_lag += 1;
                    }
                    lag = self.old_lag;
                    lag_frac = 0;
                    if self.in_background_noise && self.voiced_hangover > 4 && low_rate {
                        lag = self.lag_buffer;
                    }
                }
                self.predict_long_term(lag, lag_frac, true);
            } else {
                (lag, lag_frac) = decode_lag_sixth(lag_index, absolute, self.old_lag);
                if !(!bad && (absolute || lag_index < 61)) {
                    self.lag_buffer = lag;
                    lag = self.old_lag;
                    lag_frac = 0;
                }
                self.predict_long_term(lag, lag_frac, false);
            }

            // Fixed codebook.
            let mut gain_pitch = 0i16;
            let mut pitch_sharp: i16;
            match mode {
                MR475 | MR515 => {
                    let pos = params.get(p).copied().unwrap_or(0);
                    let signs = params.get(p + 1).copied().unwrap_or(0);
                    code = pulses_2_of_9(sub, signs, pos);
                    p += 2;
                    pitch_sharp = up(self.sharp, 1);
                }
                MR59 => {
                    let pos = params.get(p).copied().unwrap_or(0);
                    let signs = params.get(p + 1).copied().unwrap_or(0);
                    code = pulses_2_of_11(signs, pos);
                    p += 2;
                    pitch_sharp = up(self.sharp, 1);
                }
                MR67 => {
                    let pos = params.get(p).copied().unwrap_or(0);
                    let signs = params.get(p + 1).copied().unwrap_or(0);
                    code = pulses_3_of_14(signs, pos);
                    p += 2;
                    pitch_sharp = up(self.sharp, 1);
                }
                MR74 | MR795 => {
                    let pos = params.get(p).copied().unwrap_or(0);
                    let signs = params.get(p + 1).copied().unwrap_or(0);
                    code = pulses_4_of_17(signs, pos);
                    p += 2;
                    pitch_sharp = up(self.sharp, 1);
                }
                MR102 => {
                    let mut idx = [0i16; 7];
                    for (k, slot) in idx.iter_mut().enumerate() {
                        *slot = params.get(p + k).copied().unwrap_or(0);
                    }
                    code = pulses_8_of_31(&idx);
                    p += 7;
                    pitch_sharp = up(self.sharp, 1);
                }
                _ => {
                    let index = params.get(p).copied().unwrap_or(0);
                    p += 1;
                    gain_pitch = if bad {
                        self.conceal_pitch_gain()
                    } else {
                        quantized_pitch_gain(mode, index)
                    };
                    gain_pitch = self.update_pitch_gain(bad, gain_pitch);
                    let mut idx = [0i16; 10];
                    for (k, slot) in idx.iter_mut().enumerate() {
                        *slot = params.get(p + k).copied().unwrap_or(0);
                    }
                    code = pulses_10_of_35(&idx);
                    p += 10;
                    pitch_sharp = up(gain_pitch, 1);
                }
            }
            if lag > 0 && (lag as usize) < SUBFRAME {
                let l = lag as usize;
                for i in l..SUBFRAME {
                    code[i] = plus(code[i], frac(code[i - l], pitch_sharp));
                }
            }

            // Gains.
            let mut gain_code: i16;
            if mode == MR475 {
                if even {
                    gain_475_index = params.get(p).copied().unwrap_or(0);
                    p += 1;
                }
                if !bad {
                    (gain_pitch, gain_code) = self.decode_joint_gain(mode, gain_475_index, &code, even);
                } else {
                    gain_pitch = self.conceal_pitch_gain();
                    gain_code = self.conceal_code_gain();
                }
                gain_pitch = self.update_pitch_gain(bad, gain_pitch);
                gain_code = self.update_code_gain(bad, gain_code);
                pitch_sharp = gain_pitch.min(13017);
            } else if mode <= MR74 || mode == MR102 {
                let index = params.get(p).copied().unwrap_or(0);
                p += 1;
                if !bad {
                    (gain_pitch, gain_code) = self.decode_joint_gain(mode, index, &code, even);
                } else {
                    gain_pitch = self.conceal_pitch_gain();
                    gain_code = self.conceal_code_gain();
                }
                gain_pitch = self.update_pitch_gain(bad, gain_pitch);
                gain_code = self.update_code_gain(bad, gain_code);
                pitch_sharp = gain_pitch.min(13017);
                if mode == MR102 && self.old_lag > (SUBFRAME + 5) as i16 {
                    pitch_sharp = down(pitch_sharp, 2);
                }
            } else {
                let index = params.get(p).copied().unwrap_or(0);
                p += 1;
                if mode == MR795 {
                    gain_pitch = if bad {
                        self.conceal_pitch_gain()
                    } else {
                        quantized_pitch_gain(mode, index)
                    };
                    gain_pitch = self.update_pitch_gain(bad, gain_pitch);
                    let code_index = params.get(p).copied().unwrap_or(0);
                    p += 1;
                    gain_code = if bad {
                        self.conceal_code_gain()
                    } else {
                        self.decode_code_gain(mode, code_index, &code)
                    };
                    gain_code = self.update_code_gain(bad, gain_code);
                    pitch_sharp = gain_pitch.min(13017);
                } else {
                    gain_code = if bad {
                        self.conceal_code_gain()
                    } else {
                        self.decode_code_gain(mode, index, &code)
                    };
                    gain_code = self.update_code_gain(bad, gain_code);
                    pitch_sharp = gain_pitch;
                }
            }

            if mode != MR475 || !even {
                self.sharp = gain_pitch.min(13017);
            }

            pitch_sharp = up(pitch_sharp, 1);
            if pitch_sharp > 16384 {
                for (i, slot) in excite_p.iter_mut().enumerate() {
                    let mut s = wide(frac(self.exc[base + i], pitch_sharp), gain_pitch);
                    if mode == MR122 {
                        s = down32(s, 1);
                    }
                    *slot = rounded(s);
                }
            }

            if !bad {
                self.ltp_gain_history.copy_within(1.., 0);
                self.ltp_gain_history[8] = gain_pitch;
            }
            if (self.prev_bad || bad) && self.in_background_noise && low_rate {
                if gain_pitch > 12288 {
                    gain_pitch = plus(down(minus(gain_pitch, 12288), 1), 12288);
                }
                if gain_pitch > 14745 {
                    gain_pitch = 14745;
                }
            }

            let lsf_now = interpolate_lsf(&prev_lsf, &self.past_lsf, sub);
            let mut gain_code_mix =
                self.average_code_gain(mode, gain_code, &lsf_now, bad, degraded);
            if mode > MR67 && mode != MR102 {
                gain_code_mix = gain_code;
            }

            let (pitch_factor, shift) = if mode <= MR102 {
                (gain_pitch, 1)
            } else {
                (down(gain_pitch, 1), 2)
            };

            for i in 0..SUBFRAME {
                enhanced[i] = self.exc[base + i];
                let s = acc(wide(self.exc[base + i], pitch_factor), code[i], gain_code);
                self.exc[base + i] = rounded(up32(s, shift));
            }

            self.disp_locked =
                low_rate && self.voiced_hangover > 3 && self.in_background_noise && bad;
            self.disperse(
                mode,
                &mut enhanced,
                gain_code_mix,
                gain_pitch,
                &mut code,
                pitch_factor,
                shift,
            );

            let mut energy = 0i32;
            for &v in &enhanced {
                energy = acc(energy, v, v);
            }
            energy = down32(energy, 1);
            let (root, root_shift) = sqrt_with_shift(energy);
            energy = down32(root, plus(down(root_shift, 1), 15) as i32);
            energy = down32(energy, 2);
            let exc_energy = low(energy);

            if low_rate
                && self.voiced_hangover > 5
                && self.in_background_noise
                && self.bad_state < 4
                && ((degraded && self.prev_degraded) || bad || self.prev_bad)
            {
                let careful = degraded && !bad;
                self.control_excitation(&mut enhanced, exc_energy, careful);
            }
            if !(self.in_background_noise && (bad || self.prev_bad) && self.bad_state < 4) {
                self.exc_energy_history.copy_within(1.., 0);
                self.exc_energy_history[8] = exc_energy;
            }

            let az_slice = &az[sub * (ORDER + 1)..(sub + 1) * (ORDER + 1)];
            let overflow = if pitch_sharp > 16384 {
                for i in 0..SUBFRAME {
                    excite_p[i] = plus(excite_p[i], enhanced[i]);
                }
                scale_to_energy(&enhanced, &mut excite_p);
                synthesize(
                    az_slice,
                    &excite_p,
                    &mut synth[start..start + SUBFRAME],
                    &mut self.syn_memory,
                    false,
                )
            } else {
                synthesize(
                    az_slice,
                    &enhanced,
                    &mut synth[start..start + SUBFRAME],
                    &mut self.syn_memory,
                    false,
                )
            };
            if overflow {
                for v in &mut self.exc {
                    *v = down(*v, 2);
                }
                for v in &mut enhanced {
                    *v = down(*v, 2);
                }
                let _ = synthesize(
                    az_slice,
                    &enhanced,
                    &mut synth[start..start + SUBFRAME],
                    &mut self.syn_memory,
                    true,
                );
            } else {
                self.syn_memory
                    .copy_from_slice(&synth[start + SUBFRAME - ORDER..start + SUBFRAME]);
            }

            // Shift the excitation history by one subframe.
            self.exc.copy_within(SUBFRAME..SUBFRAME + MAX_LAG + INTERPOLATION_TAPS, 0);
            self.old_lag = lag;
        }

        self.in_background_noise = self.detect_background(synth);
        let lsf = self.past_lsf;
        self.record_activity(&lsf, synth);
        self.prev_bad = bad;
        self.prev_degraded = degraded;
        self.update_lsp_mean(&lsf);
    }

    // LSF decoding.

    fn decode_lsf_split3(&mut self, mode: usize, bad: bool, indices: &[i16; 3]) -> [i16; ORDER] {
        let mean = &t::LSF_MEAN_SPLIT3;
        let predictor = &t::LSF_PREDICTOR;
        let mut lsf = [0i16; ORDER];
        if bad {
            for i in 0..ORDER {
                lsf[i] = plus(frac(self.past_lsf[i], 29491), frac(mean[i], 3277));
            }
            for i in 0..ORDER {
                let predicted = if mode != SID {
                    plus(mean[i], frac(self.past_residual[i], predictor[i]))
                } else {
                    plus(mean[i], self.past_residual[i])
                };
                self.past_residual[i] = minus(lsf[i], predicted);
            }
        } else {
            let (first, third): (&[i16], &[i16]) = match mode {
                MR475 | MR515 => (&t::SPLIT3_FIRST, &t::SPLIT3_THIRD_LOW),
                MR795 => (&t::SPLIT3_FIRST_HIGH, &t::SPLIT3_THIRD),
                _ => (&t::SPLIT3_FIRST, &t::SPLIT3_THIRD),
            };
            let mut residual = [0i16; ORDER];
            let i0 = clamp_index(indices[0], first.len() / 3) * 3;
            let mut i1 = indices[1] as i32;
            if mode == MR475 || mode == MR515 {
                i1 *= 2;
            }
            let i1 = clamp_index(i1 as i16, t::SPLIT3_SECOND.len() / 3) * 3;
            let i2 = clamp_index(indices[2], third.len() / 4) * 4;
            residual[..3].copy_from_slice(&first[i0..i0 + 3]);
            residual[3..6].copy_from_slice(&t::SPLIT3_SECOND[i1..i1 + 3]);
            residual[6..10].copy_from_slice(&third[i2..i2 + 4]);
            for i in 0..ORDER {
                let predicted = if mode != SID {
                    plus(mean[i], frac(self.past_residual[i], predictor[i]))
                } else {
                    plus(mean[i], self.past_residual[i])
                };
                lsf[i] = plus(residual[i], predicted);
                self.past_residual[i] = residual[i];
            }
        }
        keep_apart(&mut lsf, 205);
        self.past_lsf = lsf;
        lsf_to_lsp(&lsf)
    }

    fn decode_lsf_split5(&mut self, bad: bool, indices: &[i16; 5]) -> ([i16; ORDER], [i16; ORDER]) {
        let mean = &t::LSF_MEAN_SPLIT5;
        let mut lsf1 = [0i16; ORDER];
        let mut lsf2 = [0i16; ORDER];
        if bad {
            for i in 0..ORDER {
                lsf1[i] = plus(frac(self.past_lsf[i], 31128), frac(mean[i], 1639));
                lsf2[i] = lsf1[i];
            }
            for i in 0..ORDER {
                self.past_residual[i] =
                    minus(lsf2[i], plus(mean[i], frac(self.past_residual[i], 21299)));
            }
        } else {
            let books: [&[i16]; 5] = [
                &t::SPLIT5_PART1,
                &t::SPLIT5_PART2,
                &t::SPLIT5_PART3,
                &t::SPLIT5_PART4,
                &t::SPLIT5_PART5,
            ];
            let mut r1 = [0i16; ORDER];
            let mut r2 = [0i16; ORDER];
            for part in 0..5 {
                let mut index = indices[part];
                let mut negative = false;
                if part == 2 {
                    negative = index & 1 != 0;
                    index >>= 1;
                }
                let book = books[part];
                let at = clamp_index(index, book.len() / 4) * 4;
                let mut v = [book[at], book[at + 1], book[at + 2], book[at + 3]];
                if negative {
                    for slot in &mut v {
                        *slot = negated(*slot);
                    }
                }
                r1[2 * part] = v[0];
                r1[2 * part + 1] = v[1];
                r2[2 * part] = v[2];
                r2[2 * part + 1] = v[3];
            }
            for i in 0..ORDER {
                let predicted = plus(mean[i], frac(self.past_residual[i], 21299));
                lsf1[i] = plus(r1[i], predicted);
                lsf2[i] = plus(r2[i], predicted);
                self.past_residual[i] = r2[i];
            }
        }
        keep_apart(&mut lsf1, 205);
        keep_apart(&mut lsf2, 205);
        self.past_lsf = lsf2;
        (lsf_to_lsp(&lsf1), lsf_to_lsp(&lsf2))
    }

    fn update_lsp_mean(&mut self, lsf: &[i16; ORDER]) {
        for (mean, &f) in self.lsp_mean.iter_mut().zip(lsf.iter()) {
            let mut s = (*mean as i32) << 16;
            s = dec(s, 5243, *mean);
            s = acc(s, 5243, f);
            *mean = rounded(s);
        }
    }

    // Pitch prediction.

    /// Adaptive codebook vector: past excitation at a fractional lag, written in place.
    fn predict_long_term(&mut self, lag: i16, lag_frac: i16, thirds: bool) {
        let filter = &t::INTERPOLATION;
        let mut phase = -(lag_frac as i32);
        if thirds {
            phase *= 2;
        }
        let mut x = EXC_BASE as i32 - lag as i32;
        if phase < 0 {
            phase += 6;
            x -= 1;
        }
        let phase = phase.clamp(0, 6) as usize;
        let max_x = (self.exc.len() - SUBFRAME - 10) as i32;
        let x = x.clamp(9, max_x) as usize;
        for j in 0..SUBFRAME {
            let left = x + j;
            let right = x + j + 1;
            let mut s = 0i32;
            for i in 0..10 {
                s = acc(s, self.exc[left - i], filter[phase + 6 * i]);
                s = acc(s, self.exc[right + i], filter[6 - phase + 6 * i]);
            }
            self.exc[EXC_BASE + j] = rounded(s);
        }
    }

    // Gains.

    fn predict_code_gain(&self, mode: usize, code: &[i16; SUBFRAME]) -> (i16, i16) {
        let mut energy = 0i32;
        for &c in code {
            energy = acc(energy, c, c);
        }
        if mode == MR122 {
            energy = wide(rounded(energy), 26214);
            let (e, f) = log2_of(energy);
            let log_energy = join(minus(e, 30), f);
            let mut predicted = 783_741i32;
            const WEIGHTS: [i16; 4] = [44, 37, 22, 12];
            for (&pe, &w) in self.past_energy_122.iter().zip(WEIGHTS.iter()) {
                predicted = acc(predicted, pe, w);
            }
            predicted = down32(minus32(predicted, log_energy), 1);
            return split(predicted);
        }
        let shift = headroom32(energy);
        energy = up32(energy, shift);
        let (e, f) = log2_normalized(energy, shift);
        let mut s = times(e, f, -24660);
        s = match mode {
            MR795 => acc(s, 17062, 64),
            MR74 => acc(s, 32588, 32),
            MR67 => acc(s, 32268, 32),
            _ => acc(s, 16678, 64),
        };
        s = up32(s, 10);
        const WEIGHTS: [i16; 4] = [5571, 4751, 2785, 1556];
        for (&w, &pe) in WEIGHTS.iter().zip(self.past_energy.iter()) {
            s = acc(s, w, pe);
        }
        let predicted = high(s);
        s = wide(predicted, if mode == MR74 { 5439 } else { 5443 });
        split(down32(s, 8))
    }

    fn push_energies(&mut self, e122: i16, e: i16) {
        for i in (1..4).rev() {
            self.past_energy[i] = self.past_energy[i - 1];
            self.past_energy_122[i] = self.past_energy_122[i - 1];
        }
        self.past_energy_122[0] = e122;
        self.past_energy[0] = e;
    }

    fn decode_code_gain(&mut self, mode: usize, index: i16, code: &[i16; SUBFRAME]) -> i16 {
        let (e, f) = self.predict_code_gain(mode, code);
        let at = clamp_index(index, 32) * 3;
        let row = &t::CODE_GAIN;
        let gain = if mode == MR122 {
            let g0 = up(low(pow2_of(e, f)), 4);
            up(frac(g0, row[at]), 1)
        } else {
            let g0 = low(pow2_of(14, f));
            high(down32(wide(row[at], g0), 9 - e as i32))
        };
        self.push_energies(row[at + 1], row[at + 2]);
        gain
    }

    fn decode_joint_gain(
        &mut self,
        mode: usize,
        index: i16,
        code: &[i16; SUBFRAME],
        even: bool,
    ) -> (i16, i16) {
        let (pitch, g, e122, e) = if mode == MR102 || mode == MR74 || mode == MR67 {
            let at = clamp_index(index, 128) * 4;
            let tbl = &t::JOINT_GAIN_HIGH;
            (tbl[at], tbl[at + 1], tbl[at + 2], tbl[at + 3])
        } else if mode == MR475 {
            let at = clamp_index(index, 256) * 4 + if even { 0 } else { 2 };
            let tbl = &t::JOINT_GAIN_475;
            let pitch = tbl[at];
            let g = tbl[at + 1];
            let (mut le, lf) = log2_of(g as i32);
            le = minus(le, 12);
            let e122 = plus(down_rounded(lf, 5), up(le, 10));
            let e = rounded(up32(times(le, lf, 24660), 13));
            (pitch, g, e122, e)
        } else {
            let at = clamp_index(index, 64) * 4;
            let tbl = &t::JOINT_GAIN_LOW;
            (tbl[at], tbl[at + 1], tbl[at + 2], tbl[at + 3])
        };
        let (pe, pf) = self.predict_code_gain(mode, code);
        let g0 = low(pow2_of(14, pf));
        let gain = high(down32(wide(g, g0), 10 - pe as i32));
        self.push_energies(e122, e);
        (pitch, gain)
    }

    fn conceal_pitch_gain(&self) -> i16 {
        const DOWN: [i16; 7] = [32767, 32112, 32112, 26214, 9830, 6553, 6553];
        let m = median(&self.pitch_gain_buffer).min(self.past_pitch_gain);
        frac(m, DOWN[self.bad_state.clamp(0, 6) as usize])
    }

    fn conceal_code_gain(&mut self) -> i16 {
        const DOWN: [i16; 7] = [32767, 32112, 32112, 32112, 32112, 32112, 22937];
        let m = median(&self.code_gain_buffer).min(self.past_code_gain);
        let mut sum122 = 0i16;
        let mut sum = 0i16;
        for i in 0..4 {
            sum122 = plus(sum122, self.past_energy_122[i]);
            sum = plus(sum, self.past_energy[i]);
        }
        self.push_energies(frac(sum122, 8192).max(-2381), frac(sum, 8192).max(-14336));
        frac(m, DOWN[self.bad_state.clamp(0, 6) as usize])
    }

    fn update_pitch_gain(&mut self, bad: bool, mut gain: i16) -> i16 {
        if !bad {
            if self.prev_bad && gain > self.prev_good_pitch_gain {
                gain = self.prev_good_pitch_gain;
            }
            self.prev_good_pitch_gain = gain;
        }
        self.past_pitch_gain = gain.min(16384);
        self.pitch_gain_buffer.copy_within(1.., 0);
        self.pitch_gain_buffer[4] = self.past_pitch_gain;
        gain
    }

    fn update_code_gain(&mut self, bad: bool, mut gain: i16) -> i16 {
        if !bad {
            if self.prev_bad && gain > self.prev_good_code_gain {
                gain = self.prev_good_code_gain;
            }
            self.prev_good_code_gain = gain;
        }
        self.past_code_gain = gain;
        self.code_gain_buffer.copy_within(1.., 0);
        self.code_gain_buffer[4] = gain;
        gain
    }

    fn average_code_gain(
        &mut self,
        mode: usize,
        gain_code: i16,
        lsf: &[i16; ORDER],
        bad: bool,
        degraded: bool,
    ) -> i16 {
        let mut mix = gain_code;
        self.cb_gain_history.copy_within(1.., 0);
        self.cb_gain_history[6] = gain_code;

        let mut diff = 0i16;
        for (&mean, &f) in self.lsp_mean.iter().zip(lsf.iter()) {
            let mut t1 = abs16(minus(mean, f));
            let s1 = headroom16(t1) - 1;
            t1 = up(t1, s1);
            let s2 = headroom16(mean);
            let t2 = up(mean, s2);
            let mut q = ratio(t1, t2);
            let s = 2 + s1 - s2;
            q = if s >= 0 { down(q, s) } else { up(q, -s) };
            diff = plus(diff, q);
        }
        self.hang_var = if diff > 5325 { plus(self.hang_var, 1) } else { 0 };
        if self.hang_var > 10 {
            self.hang_count = 0;
        }
        let low_rate = mode == MR475 || mode == MR515 || mode == MR59;
        if mode <= MR67 || mode == MR102 {
            let threshold = if ((degraded && self.prev_degraded) || bad || self.prev_bad)
                && self.voiced_hangover > 1
                && self.in_background_noise
                && low_rate
            {
                4506
            } else {
                3277
            };
            let over = minus(diff, threshold).max(0);
            let mut bg_mix = if over > 2048 { 8192 } else { up(over, 2) };
            if self.hang_count < 40 || diff > 5325 {
                bg_mix = 8192;
            }
            let mut s = wide(6554, self.cb_gain_history[2]);
            for i in 3..7 {
                s = acc(s, 6554, self.cb_gain_history[i]);
            }
            let mut mean = rounded(s);
            if (bad || self.prev_bad) && self.in_background_noise && low_rate {
                s = wide(4681, self.cb_gain_history[0]);
                for i in 1..7 {
                    s = acc(s, 4681, self.cb_gain_history[i]);
                }
                mean = rounded(s);
            }
            s = wide(bg_mix, mix);
            s = acc(s, 8192, mean);
            s = dec(s, bg_mix, mean);
            mix = rounded(up32(s, 2));
        }
        self.hang_count = plus(self.hang_count, 1);
        mix
    }

    // Excitation shaping.

    #[allow(clippy::too_many_arguments)]
    fn disperse(
        &mut self,
        mode: usize,
        x: &mut [i16; SUBFRAME],
        cb_gain: i16,
        ltp_gain: i16,
        code: &mut [i16; SUBFRAME],
        pitch_factor: i16,
        shift: i32,
    ) {
        self.disp_gains.copy_within(0..4, 1);
        self.disp_gains[0] = ltp_gain;
        let mut level: i16 = if ltp_gain < 14746 {
            if ltp_gain > 9830 { 1 } else { 0 }
        } else {
            2
        };
        let onset_limit = rounded(up32(wide(self.disp_prev_cb_gain, 16384), 2));
        if cb_gain > onset_limit {
            self.disp_onset = 2;
        } else if self.disp_onset > 0 {
            self.disp_onset -= 1;
        }
        if self.disp_onset == 0 && self.disp_gains.iter().filter(|&&g| g < 9830).count() > 2 {
            level = 0;
        }
        if level > self.disp_prev_state + 1 && self.disp_onset == 0 {
            level -= 1;
        }
        if level < 2 && self.disp_onset > 0 {
            level += 1;
        }
        if cb_gain < 10 {
            level = 2;
        }
        if self.disp_locked {
            level = 0;
        }
        self.disp_prev_state = level;
        self.disp_prev_cb_gain = cb_gain;

        if mode != MR122 && mode != MR102 && mode != MR74 && level < 2 {
            let impulse = &t::DISPERSION[if mode == MR795 { 0 } else { 2 } + level as usize];
            let original = *code;
            code.fill(0);
            for (p, &orig) in original.iter().enumerate() {
                if orig == 0 {
                    continue;
                }
                for (k, &imp) in impulse.iter().enumerate() {
                    let i = (p + k) % SUBFRAME;
                    code[i] = plus(code[i], frac(orig, imp));
                }
            }
        }
        for i in 0..SUBFRAME {
            let s = acc(wide(x[i], pitch_factor), code[i], cb_gain);
            x[i] = rounded(up32(s, shift));
        }
    }

    fn control_excitation(&self, x: &mut [i16; SUBFRAME], energy: i16, careful: bool) {
        let average = median(&self.exc_energy_history);
        let mut previous = down(plus(self.exc_energy_history[7], self.exc_energy_history[8]), 1);
        if self.exc_energy_history[8] < previous {
            previous = self.exc_energy_history[8];
        }
        if !(energy < average && energy > 5) {
            return;
        }
        let mut test = up(previous, 2);
        if self.voiced_hangover < 7 || self.prev_bad {
            test = minus(test, previous);
        }
        let target = average.min(test);
        let shift = headroom16(energy);
        let inverse = ratio(16383, up(energy, shift));
        let mut t = down32(wide(target, inverse), 20 - shift);
        if t > 32767 {
            t = 32767;
        }
        let mut scale = low(t);
        if careful && scale > 3072 {
            scale = 3072;
        }
        for v in x.iter_mut() {
            *v = low(down32(wide(scale, *v), 11));
        }
    }

    // Background noise and activity.

    fn detect_background(&mut self, speech: &[i16; FRAME_LENGTH]) -> bool {
        let mut s = 0i32;
        for &v in speech {
            s = acc(s, v, v);
        }
        let energy = high(up32(s, 2));
        let minimum = self.frame_energy_history.iter().copied().min().unwrap_or(0);
        let noise_floor = up(minimum, 4);
        let mut max_energy = self.frame_energy_history[0];
        for &v in &self.frame_energy_history[1..56] {
            if v > max_energy {
                max_energy = v;
            }
        }
        let mut max_last = self.frame_energy_history[40];
        for &v in &self.frame_energy_history[41..60] {
            if v > max_last {
                max_last = v;
            }
        }
        if max_energy > 20
            && energy < 17578
            && energy > 20
            && (energy < noise_floor || max_last < 1953)
        {
            self.bg_hangover = (self.bg_hangover + 1).min(30);
        } else {
            self.bg_hangover = 0;
        }
        let noise = self.bg_hangover > 1;
        self.frame_energy_history.copy_within(1.., 0);
        self.frame_energy_history[59] = energy;

        let mut limit = 13926i16;
        if self.bg_hangover > 8 {
            limit = 15565;
        }
        if self.bg_hangover > 15 {
            limit = 16383;
        }
        let mut voiced = median(&self.ltp_gain_history[4..9]) > limit;
        if self.bg_hangover > 20 {
            voiced = median(&self.ltp_gain_history) > limit;
        }
        self.voiced_hangover = if voiced { 0 } else { (self.voiced_hangover + 1).min(10) };
        noise
    }

    fn record_activity(&mut self, lsf: &[i16; ORDER], frame: &[i16; FRAME_LENGTH]) {
        self.cn.lsf_history_at += 10;
        if self.cn.lsf_history_at == 80 {
            self.cn.lsf_history_at = 0;
        }
        self.cn.lsf_history[self.cn.lsf_history_at..self.cn.lsf_history_at + 10]
            .copy_from_slice(lsf);
        let mut s = 0i32;
        for &v in frame {
            s = acc(s, v, v);
        }
        let (e, f) = log2_of(s);
        let mut log_energy = up(e, 10);
        log_energy = plus(log_energy, down(f, 5));
        log_energy = minus(log_energy, 7497 + 1024);
        self.cn.log_energy_history_at += 1;
        if self.cn.log_energy_history_at == 8 {
            self.cn.log_energy_history_at = 0;
        }
        self.cn.log_energy_history[self.cn.log_energy_history_at] = log_energy;
    }

    // Comfort noise (3GPP TS 26.092).

    fn receive_state(&mut self, kind: AmrFrameKind) -> AmrSynthesisState {
        let sid = matches!(
            kind,
            AmrFrameKind::SidFirst | AmrFrameKind::SidUpdate | AmrFrameKind::SidBad
        );
        let in_noise = matches!(
            self.cn.state,
            AmrSynthesisState::ComfortNoise | AmrSynthesisState::ComfortNoiseMuted
        );
        let mut next;
        if sid || (in_noise && matches!(kind, AmrFrameKind::NoData | AmrFrameKind::SpeechBad)) {
            next = AmrSynthesisState::ComfortNoise;
            if self.cn.state == AmrSynthesisState::ComfortNoiseMuted
                && matches!(
                    kind,
                    AmrFrameKind::SidBad | AmrFrameKind::SidFirst | AmrFrameKind::NoData
                )
            {
                next = AmrSynthesisState::ComfortNoiseMuted;
            }
            self.cn.since_last_sid = plus(self.cn.since_last_sid, 1);
            if kind != AmrFrameKind::SidUpdate && self.cn.since_last_sid > 50 {
                next = AmrSynthesisState::ComfortNoiseMuted;
            }
        } else {
            next = AmrSynthesisState::Speech;
            self.cn.since_last_sid = 0;
        }

        if !self.cn.data_updated && kind == AmrFrameKind::SidUpdate {
            self.cn.elapsed = 0;
        }
        self.cn.elapsed = plus(self.cn.elapsed, 1);
        self.cn.hangover_added = false;
        let mut encoder_in_dtx = sid || kind == AmrFrameKind::NoData;
        if kind == AmrFrameKind::NoData && next == AmrSynthesisState::Speech {
            encoder_in_dtx = false;
        }
        if !encoder_in_dtx {
            self.cn.hangover_count = 7;
        } else if self.cn.elapsed > 30 {
            self.cn.hangover_added = true;
            self.cn.elapsed = 0;
            self.cn.hangover_count = 0;
        } else if self.cn.hangover_count == 0 {
            self.cn.elapsed = 0;
        } else {
            self.cn.hangover_count -= 1;
        }

        if next != AmrSynthesisState::Speech {
            self.cn.sid_frame = false;
            self.cn.valid_data = false;
            match kind {
                AmrFrameKind::SidFirst => self.cn.sid_frame = true,
                AmrFrameKind::SidUpdate => {
                    self.cn.sid_frame = true;
                    self.cn.valid_data = true;
                }
                AmrFrameKind::SidBad => {
                    self.cn.sid_frame = true;
                    self.cn.hangover_added = false;
                }
                _ => {}
            }
        }
        next
    }

    fn noise_bits(&mut self, bits: usize) -> i16 {
        let mut out = 0i16;
        for _ in 0..bits {
            let feedback = (self.cn.seed & 1) ^ ((self.cn.seed >> 28) & 1);
            out = (out << 1) | (self.cn.seed & 1) as i16;
            self.cn.seed >>= 1;
            if feedback != 0 {
                self.cn.seed |= 0x4000_0000;
            }
        }
        out
    }

    fn noise_code(&mut self) -> [i16; SUBFRAME] {
        let mut code = [0i16; SUBFRAME];
        for k in 0..10 {
            let position = (self.noise_bits(2) as usize) * 10 + k;
            code[position] = if self.noise_bits(1) > 0 { 4096 } else { -4096 };
        }
        code
    }

    fn random_parameters(&mut self, mode: usize, out: &mut [i16; 60]) -> usize {
        self.no_data_seed =
            (self.no_data_seed as i32).wrapping_mul(31821).wrapping_add(13849) as i16;
        let widths = t::FIELD_BITS[mode.min(7)];
        let start = (self.no_data_seed & 0x7F) as usize;
        for (i, &width) in widths.iter().enumerate() {
            let mask = (!(0xFFFFu32 << (width as u32))) as i16;
            out[i] = t::NOISE_WINDOW[start + i] & mask;
        }
        widths.len()
    }

    fn comfort_noise(
        &mut self,
        state: AmrSynthesisState,
        mode: usize,
        params: &[i16],
        synth: &mut [i16; FRAME_LENGTH],
        az: &mut [i16; 4 * (ORDER + 1)],
    ) {
        const ADJUST: [i16; 9] = [-1023, -878, -732, -586, -440, -294, -148, 0, 0];
        const DEVIATION_SCALE: [i16; 10] = [20000, 20000, 20000, 20000, 20000, 18000, 16384, 8192, 0, 0];
        let mode_index = mode.min(8);

        if self.cn.hangover_added && self.cn.sid_frame {
            self.cn.log_energy_adjust = ADJUST[mode_index];
            let mut at = self.cn.lsf_history_at + 10;
            if at == 80 {
                at = 0;
            }
            for i in 0..10 {
                self.cn.lsf_history[at + i] = self.cn.lsf_history[self.cn.lsf_history_at + i];
            }
            let mut e = self.cn.log_energy_history_at + 1;
            if e == 8 {
                e = 0;
            }
            self.cn.log_energy_history[e] =
                self.cn.log_energy_history[self.cn.log_energy_history_at];
            self.cn.log_energy = 0;
            let mut sums = [0i32; 10];
            for k in 0..8 {
                self.cn.log_energy = plus(self.cn.log_energy, down(self.cn.log_energy_history[k], 3));
                for (j, sum) in sums.iter_mut().enumerate() {
                    *sum = plus32(*sum, self.cn.lsf_history[k * 10 + j] as i32);
                }
            }
            let mut lsf = [0i16; ORDER];
            for (dst, &sum) in lsf.iter_mut().zip(sums.iter()) {
                *dst = low(down32(sum, 3));
            }
            self.cn.lsp = lsf_to_lsp(&lsf);
            self.cn.log_energy = minus(self.cn.log_energy, self.cn.log_energy_adjust);
            self.cn.lsf_deviation = self.cn.lsf_history;
            for (i, &scale) in DEVIATION_SCALE.iter().enumerate() {
                let mut sum = 0i32;
                for k in 0..8 {
                    sum = plus32(sum, self.cn.lsf_deviation[i + k * 10] as i32);
                }
                let mean = low(down32(sum, 3));
                for k in 0..8 {
                    let mut d = frac(
                        minus(self.cn.lsf_deviation[i + k * 10], mean),
                        scale,
                    );
                    let negative = d < 0;
                    d = abs16(d);
                    if d > 655 {
                        d = plus(655, down(minus(d, 655), 2));
                    }
                    if d > 1310 {
                        d = 1310;
                    }
                    self.cn.lsf_deviation[i + k * 10] = if negative { -d } else { d };
                }
            }
        }

        if self.cn.sid_frame {
            self.cn.lsp_old = self.cn.lsp;
            self.cn.old_log_energy = self.cn.log_energy;
            if self.cn.valid_data {
                let mut length = self.cn.since_last_sid;
                self.cn.since_last_sid = 0;
                if length > 32 {
                    length = 32;
                }
                self.cn.sid_period_inverse = if length >= 2 {
                    ratio(1 << 10, up(length, 10))
                } else {
                    1 << 14
                };
                let start = clamp_index(params.first().copied().unwrap_or(0), 8) * 10;
                self.past_residual
                    .copy_from_slice(&t::SID_RESIDUAL_START[start..start + 10]);
                let sid_idx = [
                    params.get(1).copied().unwrap_or(0),
                    params.get(2).copied().unwrap_or(0),
                    params.get(3).copied().unwrap_or(0),
                ];
                self.cn.lsp = self.decode_lsf_split3(SID, false, &sid_idx);
                self.past_residual = [0; ORDER];
                let energy_index = params.get(4).copied().unwrap_or(0);
                self.cn.log_energy = up(energy_index, 9);
                self.cn.log_energy = minus(self.cn.log_energy, 2560 * 2);
                if energy_index == 0 {
                    self.cn.log_energy = i16::MIN;
                }
                if !self.cn.data_updated || self.cn.state == AmrSynthesisState::Speech {
                    self.cn.lsp_old = self.cn.lsp;
                    self.cn.old_log_energy = self.cn.log_energy;
                }
            }
        }

        self.cn.log_energy_adjust = plus(
            frac(self.cn.log_energy_adjust, 29491),
            down(frac(up(ADJUST[mode_index], 5), 3277), 5),
        );
        let mut factor = up(plus(1, self.cn.since_last_sid), 10);
        factor = frac(factor, self.cn.sid_period_inverse);
        if factor > 1024 {
            factor = 1024;
        }
        factor = up(factor, 4);
        let mut log_energy = wide(factor, self.cn.log_energy);
        let mut lsp = [0i16; ORDER];
        for (dst, &v) in lsp.iter_mut().zip(self.cn.lsp.iter()) {
            *dst = frac(factor, v);
        }
        factor = minus(16384, factor);
        log_energy = acc(log_energy, factor, self.cn.old_log_energy);
        for (dst, &old_v) in lsp.iter_mut().zip(self.cn.lsp_old.iter()) {
            *dst = plus(*dst, frac(factor, old_v));
            *dst = up(*dst, 1);
        }

        let mut variability = minus(self.cn.log_gain_mean, 2457);
        variability = minus(4096, frac(variability, 9830));
        variability = variability.clamp(0, 4096);
        variability = up(variability, 3);
        let row = self.noise_bits(3) as usize;
        let mut lsf = lsp_to_lsf(&lsp);
        let mut lsf_varied = lsf;
        for (dst, &dev) in lsf_varied.iter_mut().zip(&self.cn.lsf_deviation[row * 10..row * 10 + ORDER]) {
            *dst = plus(*dst, frac(variability, dev));
        }
        keep_apart(&mut lsf, 205);
        keep_apart(&mut lsf_varied, 205);
        self.past_lsf = lsf;
        let a = lsp_to_lpc(&lsf_to_lsp(&lsf));
        let a_varied = lsp_to_lpc(&lsf_to_lsp(&lsf_varied));
        for k in 0..4 {
            store_lpc(&a, k, az);
        }

        let refl = reflection(&a);
        let mut pred_error = 32767i16;
        for &r in &refl {
            pred_error = frac(pred_error, minus(32767, frac(r, r)));
        }
        let (pe, pm) = log2_of(pred_error as i32);
        let mut log_gain = up(minus(pe, 15), 12);
        log_gain = down(minus(0, plus(log_gain, down(pm, 3))), 1);
        self.cn.log_gain_mean = plus(frac(29491, self.cn.log_gain_mean), frac(3277, log_gain));

        log_energy = down32(log_energy, 10);
        log_energy = plus32(log_energy, 4 * 65536);
        log_energy = minus32(log_energy, up32(log_gain as i32, 4));
        log_energy = plus32(log_energy, up32(self.cn.log_energy_adjust as i32, 5));
        let le = high(log_energy);
        let lm = low(down32(minus32(log_energy, (le as i32) << 16), 1));
        let level = low(pow2_of(le, lm));

        for k in 0..4 {
            let mut ex = self.noise_code();
            for v in &mut ex {
                *v = frac(level, *v);
            }
            let _ = synthesize(
                &a_varied,
                &ex,
                &mut synth[k * SUBFRAME..(k + 1) * SUBFRAME],
                &mut self.syn_memory,
                true,
            );
        }
        self.hang_var = 20;
        self.hang_count = 0;

        if state == AmrSynthesisState::ComfortNoiseMuted {
            let mut length = self.cn.since_last_sid;
            if length > 32 {
                length = 32;
            }
            if length <= 0 {
                length = 8;
            }
            self.cn.sid_period_inverse = ratio(1 << 10, up(length, 10));
            self.cn.since_last_sid = 0;
            self.cn.lsp_old = self.cn.lsp;
            self.cn.old_log_energy = self.cn.log_energy;
            self.cn.log_energy = minus(self.cn.log_energy, 256);
        }
        if self.cn.sid_frame && (self.cn.valid_data || self.cn.hangover_added) {
            self.cn.since_last_sid = 0;
            self.cn.data_updated = true;
        }
    }

    // Post-processing.

    fn post_filter(
        &mut self,
        mode: usize,
        synth: &mut [i16; FRAME_LENGTH],
        az: &[i16; 4 * (ORDER + 1)],
    ) {
        self.post_history[ORDER..ORDER + FRAME_LENGTH].copy_from_slice(synth);
        let (numerator, denominator) = if mode == MR122 || mode == MR102 {
            (&t::POST_GAMMA[0], &t::POST_GAMMA[1])
        } else {
            (&t::POST_GAMMA[2], &t::POST_GAMMA[3])
        };

        for sub in 0..4 {
            let start = sub * SUBFRAME;
            let a = &az[sub * (ORDER + 1)..(sub + 1) * (ORDER + 1)];
            let ap3 = weighted(a, numerator);
            let ap4 = weighted(a, denominator);

            // Residual through A(z / gamma_n).
            let mut residual = [0i16; SUBFRAME];
            for (i, res) in residual.iter_mut().enumerate() {
                let mut s = wide(self.post_history[ORDER + start + i], ap3[0]);
                for (j, &coef) in ap3.iter().enumerate().skip(1) {
                    s = acc(s, coef, self.post_history[ORDER + start + i - j]);
                }
                *res = rounded(up32(s, 3));
            }

            // Tilt of the combined filter's impulse response.
            let mut h_in = [0i16; 22];
            h_in[..=ORDER].copy_from_slice(&ap3);
            let mut h = [0i16; 22];
            let mut zeros = [0i16; ORDER];
            let _ = synthesize(&ap4, &h_in, &mut h, &mut zeros, false);

            let mut s = wide(h[0], h[0]);
            for &v in &h[1..22] {
                s = acc(s, v, v);
            }
            let r0 = high(s);
            s = wide(h[0], h[1]);
            for i in 1..21 {
                s = acc(s, h[i], h[i + 1]);
            }
            let mut r1 = high(s);
            if r1 <= 0 {
                r1 = 0;
            } else {
                r1 = ratio(frac(r1, 26214), r0);
            }

            // Tilt compensation 1 - mu * z^-1 on the residual.
            let last = residual[SUBFRAME - 1];
            for i in (1..SUBFRAME).rev() {
                residual[i] = minus(residual[i], frac(r1, residual[i - 1]));
            }
            residual[0] = minus(residual[0], frac(r1, self.tilt_memory));
            self.tilt_memory = last;

            let _ = synthesize(
                &ap4,
                &residual,
                &mut synth[start..start + SUBFRAME],
                &mut self.post_syn_memory,
                true,
            );

            let mut input_sub = [0i16; SUBFRAME];
            input_sub.copy_from_slice(&self.post_history[ORDER + start..ORDER + start + SUBFRAME]);
            self.gain_control(&input_sub, &mut synth[start..start + SUBFRAME]);
        }
        self.post_history.copy_within(FRAME_LENGTH..FRAME_LENGTH + ORDER, 0);
    }

    fn gain_control(&mut self, input: &[i16; SUBFRAME], y: &mut [i16]) {
        let mut s = control_energy(y);
        if s == 0 {
            self.post_gain = 0;
            return;
        }
        let mut e = headroom32(s) - 1;
        let gain_out = rounded(up32(s, e));
        s = control_energy(input);
        let mut g0 = 0i16;
        if s != 0 {
            let i = headroom32(s);
            let gain_in = rounded(up32(s, i));
            e -= i;
            let mut r = ratio(gain_out, gain_in) as i32;
            r = up32(r, 7);
            r = down32(r, e);
            let g = rounded(up32(inverse_sqrt(r), 9));
            g0 = frac(g, minus(32767, 29491));
        }
        let mut gain = self.post_gain;
        for sample in y.iter_mut() {
            gain = frac(gain, 29491);
            gain = plus(gain, g0);
            *sample = high(up32(wide(*sample, gain), 3));
        }
        self.post_gain = gain;
    }

    /// Output 60 Hz high-pass filter with x2 gain.
    fn high_pass(&mut self, x: &mut [i16; FRAME_LENGTH]) {
        for sample in x.iter_mut() {
            let x2 = self.hp.x1;
            self.hp.x1 = self.hp.x0;
            self.hp.x0 = *sample;
            let mut s = times(self.hp.y1hi, self.hp.y1lo, 15836);
            s = plus32(s, times(self.hp.y2hi, self.hp.y2lo, -7667));
            s = acc(s, self.hp.x0, 7699);
            s = acc(s, self.hp.x1, -15398);
            s = acc(s, x2, 7699);
            s = up32(s, 2);
            *sample = rounded(up32(s, 1));
            self.hp.y2hi = self.hp.y1hi;
            self.hp.y2lo = self.hp.y1lo;
            (self.hp.y1hi, self.hp.y1lo) = split(s);
        }
    }
}

// Pure helper functions.

#[inline]
fn clamp_index(i: i16, count: usize) -> usize {
    (i as i32).clamp(0, (count - 1) as i32) as usize
}

/// Pushes each LSF at least `gap` above the previous one.
fn keep_apart(lsf: &mut [i16; ORDER], gap: i16) {
    let mut floor = gap;
    for v in lsf.iter_mut() {
        if *v < floor {
            *v = floor;
        }
        floor = plus(*v, gap);
    }
}

/// LSF (normalized frequency, Q15 of `0..0.5`) -> LSP (cosine, Q15).
fn lsf_to_lsp(lsf: &[i16; ORDER]) -> [i16; ORDER] {
    let grid = &t::COSINE;
    let mut out = [0i16; ORDER];
    for (dst, &f) in out.iter_mut().zip(lsf.iter()) {
        let i = ((f >> 8) as i32).clamp(0, 63) as usize;
        let offset = f & 0xFF;
        let step = wide(minus(grid[i + 1], grid[i]), offset);
        *dst = plus(grid[i], low(down32(step, 9)));
    }
    out
}

/// LSP -> LSF, walking the cosine grid down from the top.
fn lsp_to_lsf(lsp: &[i16; ORDER]) -> [i16; ORDER] {
    let grid = &t::COSINE;
    let slope = &t::COSINE_SLOPE;
    let mut out = [0i16; ORDER];
    let mut i = 63usize;
    for k in (0..ORDER).rev() {
        while i > 0 && grid[i] < lsp[k] {
            i -= 1;
        }
        let s = wide(minus(lsp[k], grid[i]), slope[i]);
        out[k] = plus(rounded(up32(s, 3)), (i << 8) as i16);
    }
    out
}

/// LP filter `A(z)` of an LSP vector (Q12, `a[0] = 4096`).
fn lsp_to_lpc(lsp: &[i16; ORDER]) -> [i16; ORDER + 1] {
    let mut f1 = [0i32; 6];
    let mut f2 = [0i32; 6];
    sum_polynomial(lsp, 0, &mut f1);
    sum_polynomial(lsp, 1, &mut f2);
    for i in (1..=5).rev() {
        f1[i] = plus32(f1[i], f1[i - 1]);
        f2[i] = minus32(f2[i], f2[i - 1]);
    }
    let mut a = [0i16; ORDER + 1];
    a[0] = 4096;
    for i in 1..=5 {
        a[i] = low(down32_rounded(plus32(f1[i], f2[i]), 13));
        a[11 - i] = low(down32_rounded(minus32(f1[i], f2[i]), 13));
    }
    a
}

fn sum_polynomial(lsp: &[i16; ORDER], from: usize, f: &mut [i32; 6]) {
    f[0] = wide(4096, 2048);
    f[1] = dec(0, lsp[from], 512);
    for i in 2..=5 {
        let q = lsp[from + 2 * (i - 1)];
        f[i] = f[i - 2];
        for j in (2..=i).rev() {
            let (hi, lo) = split(f[j - 1]);
            let t = up32(times(hi, lo, q), 1);
            f[j] = minus32(plus32(f[j], f[j - 2]), t);
        }
        f[1] = dec(f[1], q, 512);
    }
}

fn store_lpc(a: &[i16; ORDER + 1], sub: usize, az: &mut [i16; 4 * (ORDER + 1)]) {
    az[sub * (ORDER + 1)..(sub + 1) * (ORDER + 1)].copy_from_slice(a);
}

fn interpolate_quarter(
    old: &[i16; ORDER],
    new: &[i16; ORDER],
    az: &mut [i16; 4 * (ORDER + 1)],
) {
    let mut lsp = [0i16; ORDER];
    for i in 0..ORDER {
        lsp[i] = plus(down(new[i], 2), minus(old[i], down(old[i], 2)));
    }
    store_lpc(&lsp_to_lpc(&lsp), 0, az);
    for i in 0..ORDER {
        lsp[i] = plus(down(old[i], 1), down(new[i], 1));
    }
    store_lpc(&lsp_to_lpc(&lsp), 1, az);
    for i in 0..ORDER {
        lsp[i] = plus(down(old[i], 2), minus(new[i], down(new[i], 2)));
    }
    store_lpc(&lsp_to_lpc(&lsp), 2, az);
    store_lpc(&lsp_to_lpc(new), 3, az);
}

fn interpolate_half(
    old: &[i16; ORDER],
    mid: &[i16; ORDER],
    new: &[i16; ORDER],
    az: &mut [i16; 4 * (ORDER + 1)],
) {
    let mut lsp = [0i16; ORDER];
    for i in 0..ORDER {
        lsp[i] = plus(down(mid[i], 1), down(old[i], 1));
    }
    store_lpc(&lsp_to_lpc(&lsp), 0, az);
    store_lpc(&lsp_to_lpc(mid), 1, az);
    for i in 0..ORDER {
        lsp[i] = plus(down(mid[i], 1), down(new[i], 1));
    }
    store_lpc(&lsp_to_lpc(&lsp), 2, az);
    store_lpc(&lsp_to_lpc(new), 3, az);
}

fn interpolate_lsf(old: &[i16; ORDER], new: &[i16; ORDER], sub: usize) -> [i16; ORDER] {
    let mut out = [0i16; ORDER];
    for i in 0..ORDER {
        out[i] = match sub {
            0 => plus(minus(old[i], down(old[i], 2)), down(new[i], 2)),
            1 => plus(down(old[i], 1), down(new[i], 1)),
            2 => plus(down(old[i], 2), minus(new[i], down(new[i], 2))),
            _ => new[i],
        };
    }
    out
}

/// Lag of the 1/3-resolution modes: `(integer, fraction -1..=1)`.
fn decode_lag_third(
    index: i16,
    min_lag: i16,
    max_lag: i16,
    absolute: bool,
    previous: i16,
    four_bit: bool,
) -> (i16, i16) {
    let index = index as i32;
    if absolute {
        if index < 197 {
            let lag = (((index + 2) * 10923) >> 15) + 19;
            return (lag as i16, (index - 3 * lag + 58) as i16);
        }
        return ((index - 112) as i16, 0);
    }
    if !four_bit {
        let i = (((index + 2) * 10923) >> 15) - 1;
        return (i as i16 + min_lag, (index - 2 - 3 * i) as i16);
    }
    let mut center = previous as i32;
    if center - min_lag as i32 > 5 {
        center = min_lag as i32 + 5;
    }
    if max_lag as i32 - center > 4 {
        center = max_lag as i32 - 4;
    }
    if index < 4 {
        return ((center - 5 + index) as i16, 0);
    }
    if index < 12 {
        let i = (((index - 5) * 10923) >> 15) - 1;
        return ((i + center) as i16, (index - 9 - 3 * i) as i16);
    }
    ((index - 12 + center + 1) as i16, 0)
}

/// Lag of 12.2 kbit/s (1/6 resolution): `(integer, fraction -2..=3)`.
fn decode_lag_sixth(index: i16, absolute: bool, previous: i16) -> (i16, i16) {
    let index = index as i32;
    if absolute {
        if index < 463 {
            let lag = (((index + 5) * 5462) >> 15) + 17;
            return (lag as i16, (index - 6 * lag + 105) as i16);
        }
        return ((index - 368) as i16, 0);
    }
    let mut min_lag = previous as i32 - 5;
    if min_lag < 18 {
        min_lag = 18;
    }
    if min_lag + 9 > MAX_LAG as i32 {
        min_lag = MAX_LAG as i32 - 9;
    }
    let i = (((index + 5) * 5462) >> 15) - 1;
    ((i + min_lag) as i16, (index - 3 - 6 * i) as i16)
}

// Algebraic codebooks (pulses of +/-1.0 in Q13; 12.2 uses +/-0.5).

fn place_signed(code: &mut [i16; SUBFRAME], positions: &[usize], signs: i16) {
    for (k, &pos) in positions.iter().enumerate() {
        if pos < SUBFRAME {
            code[pos] = if (signs >> k) & 1 != 0 { 8191 } else { -8192 };
        }
    }
}

fn pulses_2_of_9(sub: usize, signs: i16, positions: i16) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let set = ((positions >> 6) & 1) as usize;
    let p0 = ((positions & 7) as usize) * 5 + t::TRACK_START[set * 8 + sub * 2] as usize;
    let p1 = (((positions >> 3) & 7) as usize) * 5 + t::TRACK_START[set * 8 + sub * 2 + 1] as usize;
    place_signed(&mut code, &[p0, p1], signs);
    code
}

fn pulses_2_of_11(signs: i16, positions: i16) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let v = positions as usize;
    let p0 = ((v >> 1) & 7) * 5 + 1 + (v & 1) * 2;
    let track = (v >> 4) & 3;
    let p1 = ((v >> 6) & 7) * 5 + if track == 3 { 4 } else { track };
    place_signed(&mut code, &[p0, p1], signs);
    code
}

fn pulses_3_of_14(signs: i16, positions: i16) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let v = positions as usize;
    let p0 = (v & 7) * 5;
    let p1 = ((v >> 4) & 7) * 5 + 1 + ((v >> 3) & 1) * 2;
    let p2 = ((v >> 8) & 7) * 5 + 2 + ((v >> 7) & 1) * 2;
    place_signed(&mut code, &[p0, p1, p2], signs);
    code
}

fn pulses_4_of_17(signs: i16, positions: i16) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let v = positions as usize;
    let g = &t::GRAY_DECODE;
    let p0 = g[v & 7] as usize * 5;
    let p1 = g[(v >> 3) & 7] as usize * 5 + 1;
    let p2 = g[(v >> 6) & 7] as usize * 5 + 2;
    let p3 = g[(v >> 10) & 7] as usize * 5 + 3 + ((v >> 9) & 1);
    place_signed(&mut code, &[p0, p1, p2, p3], signs);
    code
}

fn pulses_8_of_31(index: &[i16; 7]) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let mut pos = [0usize; 8];
    let unpack_three = |pos: &mut [usize; 8], word: i16, a: usize, b: usize, c: usize| {
        let msbs = ((word >> 3) as i32).clamp(0, 124) as usize;
        let lsbs = (word & 7) as usize;
        let tens = (msbs * 1311) >> 15;
        let rem = msbs - tens * 25;
        let fives = (rem * 6554) >> 15;
        pos[a] = (rem - fives * 5) * 2 + (lsbs & 1);
        pos[b] = fives * 2 + ((lsbs & 3) >> 1);
        pos[c] = tens * 2 + (lsbs >> 2);
    };
    unpack_three(&mut pos, index[4], 0, 4, 1);
    unpack_three(&mut pos, index[5], 2, 6, 5);
    let msbs = ((index[6] >> 2) as i32).max(0) as usize;
    let lsbs = (index[6] & 3) as usize;
    let scaled = (msbs * 25 + 12) >> 5;
    let fives = (scaled * 6554) >> 15;
    let mut ib = scaled.saturating_sub(fives * 5);
    if fives & 1 == 1 {
        ib = 4usize.saturating_sub(ib);
    }
    pos[3] = ib * 2 + (lsbs & 1);
    pos[7] = fives * 2 + (lsbs >> 1);

    for track in 0..4 {
        let first = pos[track] * 4 + track;
        let mut sign = if index[track] == 0 { 8191 } else { -8191 };
        if first < SUBFRAME {
            code[first] = sign;
        }
        let second = pos[track + 4] * 4 + track;
        if second < first {
            sign = negated(sign);
        }
        if second < SUBFRAME {
            code[second] = plus(code[second], sign);
        }
    }
    code
}

fn pulses_10_of_35(index: &[i16; 10]) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    let g = &t::GRAY_DECODE;
    for track in 0..5 {
        let first = g[(index[track] & 7) as usize] as usize * 5 + track;
        let mut sign = if (index[track] >> 3) & 1 == 0 { 4096 } else { -4096 };
        code[first] = sign;
        let second = g[(index[track + 5] & 7) as usize] as usize * 5 + track;
        if second < first {
            sign = negated(sign);
        }
        code[second] = plus(code[second], sign);
    }
    code
}

fn quantized_pitch_gain(mode: usize, index: i16) -> i16 {
    let g = t::PITCH_GAIN[clamp_index(index, 16)];
    if mode == MR122 { g & !3 } else { g }
}

/// Median using repeated maximum picks with ties broken toward the later index.
fn median(v: &[i16]) -> i16 {
    debug_assert!(v.len() <= 9);
    let n = v.len();
    let mut work = [0i16; 9];
    let mut order = [0usize; 9];
    work[..n].copy_from_slice(v);
    let mut at = 0usize;
    for slot in &mut order[..n] {
        let mut best = -32767i16;
        for (j, &val) in work[..n].iter().enumerate() {
            if val >= best {
                best = val;
                at = j;
            }
        }
        work[at] = i16::MIN;
        *slot = at;
    }
    v[order[n >> 1]]
}

fn control_energy(x: &[i16]) -> i32 {
    let mut s = 0i32;
    for &v in x {
        s = acc(s, v, v);
    }
    if s == i32::MAX {
        s = 0;
        for &v in x {
            let q = down(v, 2);
            s = acc(s, q, q);
        }
        return s;
    }
    down32(s, 4)
}

fn scale_to_energy(reference: &[i16; SUBFRAME], out: &mut [i16; SUBFRAME]) {
    let mut s = control_energy(out);
    if s == 0 {
        return;
    }
    let mut e = headroom32(s) - 1;
    let gain_out = rounded(up32(s, e));
    s = control_energy(reference);
    let mut g0 = 0i16;
    if s != 0 {
        let i = headroom32(s);
        let gain_in = rounded(up32(s, i));
        e -= i;
        let mut r = ratio(gain_out, gain_in) as i32;
        r = up32(r, 7);
        r = down32(r, e);
        g0 = rounded(up32(inverse_sqrt(r), 9));
    }
    for v in out.iter_mut() {
        *v = high(up32(wide(*v, g0), 3));
    }
}

/// `1/A(z)` over `x.len()` (`<= SUBFRAME`) samples; returns whether any step saturated.
fn synthesize(
    a: &[i16],
    x: &[i16],
    y: &mut [i16],
    memory: &mut [i16; ORDER],
    update: bool,
) -> bool {
    let n = x.len();
    debug_assert!(n <= SUBFRAME && y.len() >= n && a.len() > ORDER);
    let mut hit = false;
    let mut work = [0i16; ORDER + SUBFRAME];
    work[..ORDER].copy_from_slice(memory);
    for i in 0..n {
        let mut s = (x[i] as i64) * (a[0] as i64) * 2;
        for j in 1..=ORDER {
            let a16 = a[j];
            let y16 = work[ORDER + i - j];
            let mut prod = (a16 as i64) * (y16 as i64) * 2;
            if a16 == i16::MIN && y16 == i16::MIN {
                prod = i32::MAX as i64;
                hit = true;
            }
            s -= prod;
            if s > i32::MAX as i64 {
                s = i32::MAX as i64;
                hit = true;
            } else if s < i32::MIN as i64 {
                s = i32::MIN as i64;
                hit = true;
            }
        }
        s <<= 3;
        if s > i32::MAX as i64 {
            s = i32::MAX as i64;
            hit = true;
        } else if s < i32::MIN as i64 {
            s = i32::MIN as i64;
            hit = true;
        }
        s += 0x8000;
        if s > i32::MAX as i64 {
            s = i32::MAX as i64;
            hit = true;
        }
        work[ORDER + i] = (s >> 16) as i16;
    }
    y[..n].copy_from_slice(&work[ORDER..ORDER + n]);
    if update {
        memory.copy_from_slice(&work[n..n + ORDER]);
    }
    hit
}

fn reflection(a: &[i16; ORDER + 1]) -> [i16; ORDER] {
    let mut state = [0i16; ORDER];
    state.copy_from_slice(&a[1..=ORDER]);
    let mut refl = [0i16; ORDER];
    let mut next = [0i16; ORDER];
    for i in (0..ORDER).rev() {
        if abs16(state[i]) >= 4096 {
            return [0; ORDER];
        }
        refl[i] = up(state[i], 3);
        let mut s = minus32(i32::MAX, wide(refl[i], refl[i]));
        let norm = headroom32(s);
        let scale = 15 - norm;
        s = up32(s, norm);
        let mult = ratio(16384, rounded(s));
        for j in 0..i {
            let t = rounded(dec((state[j] as i32) << 16, refl[i], state[i - j - 1]));
            let v = down32_rounded(wide(mult, t), scale);
            if abs32(v) > 32767 {
                return [0; ORDER];
            }
            next[j] = low(v);
        }
        state[..i].copy_from_slice(&next[..i]);
    }
    refl
}

fn weighted(a: &[i16], gamma: &[i16; ORDER]) -> [i16; ORDER + 1] {
    let mut out = [0i16; ORDER + 1];
    out[0] = a[0];
    for i in 1..=ORDER {
        out[i] = rounded(wide(a[i], gamma[i - 1]));
    }
    out
}
