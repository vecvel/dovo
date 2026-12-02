//! AMR-WB (G.722.2) speech decoder (3GPP TS 26.173 / TS 26.190 / TS 26.191 / TS 26.192).
//!
//! The core runs at 12.8 kHz: a 20 ms frame is four 64-sample subframes. 16 ISFs per frame produce
//! a 16th-order LP filter per subframe; each subframe adds a quarter-sample pitch lag, an algebraic
//! codebook of 2 to 24 pulses on 64 positions, and a joint gain index. Synthesis runs in 32-bit
//! double precision, followed by de-emphasis, a 50 Hz high-pass, 5/4 resampling to 16 kHz, and
//! synthesis of the 6.4-7 kHz high band.

use super::fixed::*;
use super::wb_tables as t;

pub const FRAME_LENGTH: usize = 320;
const CORE: usize = 256;
const SUBFRAME: usize = 64;
const ORDER: usize = 16;
const MAX_LAG: usize = 231;
const HISTORY: usize = MAX_LAG + 17;

/// Parameter bits per mode (6.60 .. 23.85 kbit/s).
const MODE_BITS: [usize; 9] = [132, 177, 253, 285, 317, 365, 397, 461, 477];
const INTERPOLATION: [i16; 4] = [14746, 26214, 31457, 32767];

/// Comfort noise generator state (3GPP TS 26.192).
struct ComfortNoise {
    since_last_sid: i16,
    sid_period_inverse: i16,
    log_energy: i16,
    old_log_energy: i16,
    seed: i16,
    history_at: usize,
    isf: [i16; ORDER],
    isf_old: [i16; ORDER],
    isf_history: [i16; 8 * ORDER],
    log_energy_history: [i16; 8],
    hangover_count: i16,
    elapsed: i16,
    sid_frame: bool,
    valid_data: bool,
    hangover_added: bool,
    state: AmrSynthesisState,
    data_updated: bool,
    dither_seed: i16,
    dither: bool,
    vad_history: i16,
}

impl ComfortNoise {
    fn new() -> Self {
        let mut isf_history = [0i16; 8 * ORDER];
        for k in 0..8 {
            isf_history[k * ORDER..(k + 1) * ORDER].copy_from_slice(&t::ISF_START);
        }
        Self {
            since_last_sid: 0,
            sid_period_inverse: 1 << 13,
            log_energy: 3500,
            old_log_energy: 3500,
            seed: 21845,
            history_at: 0,
            isf: t::ISF_START,
            isf_old: t::ISF_START,
            isf_history,
            log_energy_history: [3500 >> 3; 8],
            hangover_count: 7,
            elapsed: 32767,
            sid_frame: false,
            valid_data: false,
            hangover_added: false,
            state: AmrSynthesisState::Speech,
            data_updated: false,
            dither_seed: 21845,
            dither: false,
            vad_history: 0,
        }
    }
}

struct BitReader<'a> {
    bits: &'a [u8],
    at: usize,
}

impl<'a> BitReader<'a> {
    fn new(bits: &'a [u8]) -> Self {
        Self { bits, at: 0 }
    }

    fn read(&mut self, n: usize) -> i16 {
        let mut v = 0i16;
        for _ in 0..n {
            let b = if self.at < self.bits.len() { self.bits[self.at] as i16 } else { 0 };
            v = (v << 1) | b;
            self.at += 1;
        }
        v
    }
}

struct PulseBuf {
    data: [usize; 6],
    len: usize,
}

impl PulseBuf {
    #[inline]
    fn new() -> Self {
        Self { data: [0; 6], len: 0 }
    }

    #[inline]
    fn push(&mut self, v: usize) {
        self.data[self.len] = v;
        self.len += 1;
    }

    #[inline]
    fn as_slice(&self) -> &[usize] {
        &self.data[..self.len]
    }
}

pub struct AmrWbSpeechDecoder {
    old_exc: [i16; HISTORY],
    past_isfq: [i16; ORDER],
    old_lag: i16,
    first_frame: bool,
    gain_threshold: i32,
    tilt_code: i16,
    disp_state: i16,
    disp_code_gain: i16,
    disp_pitch_gains: [i16; 6],
    q_old: i16,
    q_subframes: [i16; 4],

    // Gain decoding and concealment.
    past_energy: [i16; 4],
    past_pitch_gain: i16,
    past_code_gain: i16,
    prev_code_gain: i16,
    pitch_gains: [i16; 5],
    code_gains: [i16; 5],
    /// Pitch gains of good frames only (for lag concealment).
    good_pitch_gains: [i16; 5],

    upsample_memory: [i16; 24],
    hp50: [i16; 6],
    hp400: [i16; 6],
    band_memory: [i16; 30],
    low_pass_memory: [i16; 30],
    lag_history: [i16; 5],
    isp_old: [i16; ORDER],
    isf_old: [i16; ORDER],
    isf_history: [i16; 3 * ORDER],
    deemphasis: i16,
    lag_seed: i16,
    noise_seed: i16,
    high_band_seed: i16,
    bad_state: i16,
    prev_bad: bool,
    high_syn_memory: [i16; 20],
    syn_high: [i16; ORDER],
    syn_low: [i16; ORDER],
    vad_history: i16,

    cn: ComfortNoise,
}

impl Default for AmrWbSpeechDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl AmrWbSpeechDecoder {
    pub fn new() -> Self {
        let mut isf_history = [0i16; 3 * ORDER];
        for k in 0..3 {
            isf_history[k * ORDER..(k + 1) * ORDER].copy_from_slice(&t::ISF_START);
        }
        Self {
            old_exc: [0; HISTORY],
            past_isfq: [0; ORDER],
            old_lag: 64,
            first_frame: true,
            gain_threshold: 0,
            tilt_code: 0,
            disp_state: 0,
            disp_code_gain: 0,
            disp_pitch_gains: [0; 6],
            q_old: 8,
            q_subframes: [8; 4],
            past_energy: [-14336; 4],
            past_pitch_gain: 0,
            past_code_gain: 0,
            prev_code_gain: 0,
            pitch_gains: [0; 5],
            code_gains: [0; 5],
            good_pitch_gains: [0; 5],
            upsample_memory: [0; 24],
            hp50: [0; 6],
            hp400: [0; 6],
            band_memory: [0; 30],
            low_pass_memory: [0; 30],
            lag_history: [64; 5],
            isp_old: t::ISP_START,
            isf_old: t::ISF_START,
            isf_history,
            deemphasis: 0,
            lag_seed: 21845,
            noise_seed: 21845,
            high_band_seed: 21845,
            bad_state: 0,
            prev_bad: false,
            high_syn_memory: [0; 20],
            syn_high: [0; ORDER],
            syn_low: [0; ORDER],
            vad_history: 0,
            cn: ComfortNoise::new(),
        }
    }

    pub fn reset(&mut self) {
        self.reset_core();
        self.past_energy = [-14336; 4];
        self.past_pitch_gain = 0;
        self.past_code_gain = 0;
        self.prev_code_gain = 0;
        self.pitch_gains = [0; 5];
        self.code_gains = [0; 5];
        self.good_pitch_gains = [0; 5];
        self.upsample_memory = [0; 24];
        self.hp50 = [0; 6];
        self.hp400 = [0; 6];
        self.band_memory = [0; 30];
        self.low_pass_memory = [0; 30];
        self.lag_history = [64; 5];
        self.isp_old = t::ISP_START;
        self.isf_old = t::ISF_START;
        for k in 0..3 {
            self.isf_history[k * ORDER..(k + 1) * ORDER].copy_from_slice(&t::ISF_START);
        }
        self.deemphasis = 0;
        self.lag_seed = 21845;
        self.noise_seed = 21845;
        self.high_band_seed = 21845;
        self.bad_state = 0;
        self.prev_bad = false;
        self.high_syn_memory = [0; 20];
        self.syn_high = [0; ORDER];
        self.syn_low = [0; ORDER];
        self.cn = ComfortNoise::new();
        self.vad_history = 0;
    }

    fn reset_core(&mut self) {
        self.old_exc.fill(0);
        self.past_isfq = [0; ORDER];
        self.old_lag = 64;
        self.first_frame = true;
        self.gain_threshold = 0;
        self.tilt_code = 0;
        self.disp_state = 0;
        self.disp_code_gain = 0;
        self.disp_pitch_gains = [0; 6];
        self.q_old = 8;
        self.q_subframes = [8; 4];
    }

    /// Decodes one 20 ms frame into 320 samples at 16 kHz.
    /// `mode` is the speech mode (`0..=8`, last speech mode for SID/empty frames); `bits` are the
    /// parameter bits in parameter order.
    pub fn decode(
        &mut self,
        mode: usize,
        kind: AmrFrameKind,
        bits: &[u8],
        out: &mut [i16; FRAME_LENGTH],
    ) {
        let mut reader = BitReader::new(bits);
        out.fill(0);
        let nbits = MODE_BITS[mode.min(8)];
        let state = self.receive_state(kind);
        let mut exc2_all = [0i16; CORE];
        let mut isf = [0i16; ORDER];
        if state != AmrSynthesisState::Speech {
            self.comfort_noise(state, &mut exc2_all, &mut isf, &mut reader);
        }

        let bad = matches!(
            kind,
            AmrFrameKind::SpeechBad | AmrFrameKind::NoData | AmrFrameKind::SpeechLost
        );
        let unusable = matches!(kind, AmrFrameKind::NoData | AmrFrameKind::SpeechLost);
        self.bad_state = if bad { (self.bad_state + 1).min(6) } else { down(self.bad_state, 1) };
        if self.cn.state == AmrSynthesisState::ComfortNoise {
            self.bad_state = 5;
            self.prev_bad = false;
        } else if self.cn.state == AmrSynthesisState::ComfortNoiseMuted {
            self.bad_state = 5;
            self.prev_bad = true;
        }

        if state == AmrSynthesisState::Speech {
            let vad = reader.read(1);
            if !bad {
                if vad == 0 {
                    self.vad_history = plus(self.vad_history, 1);
                    self.cn.vad_history = plus(self.cn.vad_history, 1);
                } else {
                    self.vad_history = 0;
                    self.cn.vad_history = 0;
                }
            } else if self.cn.vad_history > 0 {
                self.cn.vad_history = plus(self.cn.vad_history, 1);
            }
        }

        if state != AmrSynthesisState::Speech {
            let mut isp = isf;
            isf_to_isp_in_place(&mut isp);
            let mut a = [0i16; ORDER + 1];
            isp_to_lpc(&isp, ORDER, true, &mut a);
            let old_isf = self.isf_old;
            for sub in 0..4 {
                let w = INTERPOLATION[sub];
                let mut hf_isf = [0i16; 20];
                for i in 0..ORDER {
                    hf_isf[i] = rounded(acc(wide(old_isf[i], minus(32767, w)), isf[i], w));
                }
                let mut e = [0i16; SUBFRAME];
                e.copy_from_slice(&exc2_all[sub * SUBFRAME..(sub + 1) * SUBFRAME]);
                self.synthesize(
                    &a,
                    &mut e,
                    0,
                    &mut out[sub * 80..(sub + 1) * 80],
                    1,
                    &hf_isf,
                    nbits,
                    false,
                    bad,
                );
            }
            self.reset_core();
            self.isf_old = isf;
            self.prev_bad = bad;
            self.cn.state = state;
            return;
        }

        // Speech.
        let mut exc = [0i16; HISTORY + CORE + 1];
        exc[..HISTORY].copy_from_slice(&self.old_exc);
        let base = HISTORY;

        if nbits <= 132 {
            let ind = [
                reader.read(8),
                reader.read(8),
                reader.read(7),
                reader.read(7),
                reader.read(6),
            ];
            isf = self.decode_isf(&ind, true, bad);
        } else {
            let ind = [
                reader.read(8),
                reader.read(8),
                reader.read(6),
                reader.read(7),
                reader.read(7),
                reader.read(5),
                reader.read(5),
            ];
            isf = self.decode_isf(&ind, false, bad);
        }
        let mut isp_new = isf;
        isf_to_isp_in_place(&mut isp_new);
        if self.first_frame {
            self.first_frame = false;
            self.isp_old = isp_new;
        }
        let mut az = [0i16; 4 * (ORDER + 1)];
        for k in 0..3 {
            let new_weight = INTERPOLATION[k];
            let old_weight = plus(minus(32767, new_weight), 1);
            let mut isp = [0i16; ORDER];
            for i in 0..ORDER {
                isp[i] = rounded(acc(wide(self.isp_old[i], old_weight), isp_new[i], new_weight));
            }
            isp_to_lpc(&isp, ORDER, false, &mut az[k * 17..(k + 1) * 17]);
        }
        isp_to_lpc(&isp_new, ORDER, false, &mut az[51..68]);
        self.isp_old = isp_new;

        // Stability of the ISFs (less smoothing of code gain when they move).
        let mut distance = 0i32;
        for (&cur, &old) in isf[..ORDER - 1].iter().zip(self.isf_old[..ORDER - 1].iter()) {
            let d = minus(cur, old);
            distance = acc(distance, d, d);
        }
        let mut stability = high(up32(distance, 8));
        stability = frac(stability, 26214);
        stability = minus(20480, stability);
        stability = up(stability, 1);
        if stability < 0 {
            stability = 0;
        }
        let old_isf = self.isf_old;
        self.isf_old = isf;

        let mut min_lag = 0i16;
        let mut q_new = 0i16;
        let mut code = [0i16; SUBFRAME];

        for sub in 0..4 {
            let start = sub * SUBFRAME;
            let absolute = sub == 0 || (sub == 2 && nbits > 132);
            let mut lag: i16;
            let mut lag_frac: i16;
            if absolute {
                if nbits <= 177 {
                    let index = reader.read(8);
                    if index < 116 {
                        lag = 34 + (index >> 1);
                        lag_frac = (index - 2 * (lag - 34)) * 2;
                    } else {
                        lag = index - 24;
                        lag_frac = 0;
                    }
                } else {
                    let index = reader.read(9);
                    if index < 376 {
                        lag = 34 + (index >> 2);
                        lag_frac = index - 4 * (lag - 34);
                    } else if index < 440 {
                        let i = index - 376;
                        lag = 128 + (i >> 1);
                        lag_frac = (i - 2 * (lag - 128)) * 2;
                    } else {
                        lag = index - 280;
                        lag_frac = 0;
                    }
                }
                min_lag = (lag - 8).max(34);
                if min_lag + 15 > MAX_LAG as i16 {
                    min_lag = MAX_LAG as i16 - 15;
                }
            } else if nbits <= 177 {
                let index = reader.read(5);
                lag = min_lag + (index >> 1);
                lag_frac = (index - 2 * (lag - min_lag)) * 2;
            } else {
                let index = reader.read(6);
                lag = min_lag + (index >> 2);
                lag_frac = index - 4 * (lag - min_lag);
            }
            if bad {
                lag = self.conceal_lag(lag, unusable);
                lag_frac = 0;
            }
            predict_long_term(&mut exc, base + start, lag, lag_frac);

            let select = if unusable {
                1
            } else if nbits <= 177 {
                0
            } else {
                reader.read(1)
            };
            if select == 0 {
                // Low-pass the adaptive vector (0.18, 0.64, 0.18).
                for (i, slot) in code.iter_mut().enumerate() {
                    let mut s = wide(5898, exc[base + start + i - 1]);
                    s = acc(s, 20972, exc[base + start + i]);
                    s = acc(s, 5898, exc[base + start + i + 1]);
                    *slot = rounded(s);
                }
                exc[base + start..base + start + SUBFRAME].copy_from_slice(&code);
            }

            if unusable {
                for slot in &mut code {
                    *slot = down(random(&mut self.noise_seed), 3);
                }
            } else {
                code = read_codebook(&mut reader, nbits);
            }
            let mut tilt = 0i16;
            pre_emphasize(&mut code, self.tilt_code, &mut tilt);
            let mut sharp_lag = lag;
            if lag_frac > 2 {
                sharp_lag += 1;
            }
            if sharp_lag > 0 && (sharp_lag as usize) < SUBFRAME {
                let sl = sharp_lag as usize;
                for i in sl..SUBFRAME {
                    code[i] = rounded(acc((code[i] as i32) << 16, code[i - sl], 27853));
                }
            }

            let gain_index = reader.read(if nbits <= 177 { 6 } else { 7 });
            let (gain_pitch, decoded_gain) =
                self.decode_gains(gain_index, nbits > 177, &code, bad, unusable);

            // Scale the excitation so the code contribution fills 16 bits.
            let mut q_limit = self.q_subframes.iter().copied().min().unwrap_or(8);
            if q_limit > 8 {
                q_limit = 8;
            }
            q_new = 0;
            let mut code_gain32 = decoded_gain;
            let mut g = code_gain32;
            while g < 0x0800_0000 && q_new < q_limit {
                g = up32(g, 1);
                q_new += 1;
            }
            let mut gain_code = rounded(g);
            scale_slice(
                &mut exc[base + start - HISTORY..base + start + SUBFRAME],
                minus(q_new, self.q_old) as i32,
            );
            self.q_old = q_new;

            if !bad {
                self.lag_history.copy_within(0..4, 1);
                self.lag_history[0] = lag;
                self.old_lag = lag;
            }

            let mut exc2 = [0i16; SUBFRAME];
            exc2.copy_from_slice(&exc[base + start..base + start + SUBFRAME]);
            scale_slice(&mut exc2, -3);
            let mut pitch_sharp = 0i16;
            let mut exc_p = [0i16; SUBFRAME];
            if nbits <= 177 {
                pitch_sharp = up(gain_pitch, 1);
                if pitch_sharp > 16384 {
                    for i in 0..SUBFRAME {
                        exc_p[i] = rounded(down32(wide(frac(exc2[i], pitch_sharp), gain_pitch), 1));
                    }
                }
            }
            let voicing = voice_factor(&exc2, -3, gain_pitch, &code, gain_code);
            self.tilt_code = plus(down(voicing, 2), 8192);

            exc2.copy_from_slice(&exc[base + start..base + start + SUBFRAME]);
            for i in 0..SUBFRAME {
                let mut s = up32(wide(code[i], gain_code), 5);
                s = acc(s, exc[base + start + i], gain_pitch);
                exc[base + start + i] = rounded(up32(s, 1));
            }
            let mut peak = 1i16;
            for i in 0..SUBFRAME {
                peak = peak.max(abs16(exc[base + start + i]));
            }
            self.q_subframes.copy_within(0..3, 1);
            self.q_subframes[0] = minus(plus(headroom16(peak) as i16, q_new), 1);

            let (mut g_hi, mut g_lo) = split(code_gain32);
            let disp_level = if nbits <= 132 {
                0
            } else if nbits <= 177 {
                1
            } else {
                2
            };
            self.disperse(g_hi, gain_pitch, &mut code, disp_level);

            // Noise enhancer: smooth the code gain in stationary unvoiced parts.
            let factor = frac(stability, minus(16384, down(voicing, 1)));
            let mut threshold = code_gain32;
            if threshold < self.gain_threshold {
                threshold = plus32(threshold, times(g_hi, g_lo, 6226));
                if threshold > self.gain_threshold {
                    threshold = self.gain_threshold;
                }
            } else {
                threshold = times(g_hi, g_lo, 27536);
                if threshold < self.gain_threshold {
                    threshold = self.gain_threshold;
                }
            }
            self.gain_threshold = threshold;
            code_gain32 = times(g_hi, g_lo, minus(32767, factor));
            (g_hi, g_lo) = split(threshold);
            code_gain32 = plus32(code_gain32, times(g_hi, g_lo, factor));

            // Pitch enhancer: voicing-dependent high-pass on the code.
            let enhance = plus(down(voicing, 3), 4096);
            let mut code2 = [0i16; SUBFRAME];
            code2[0] = rounded(dec((code[0] as i32) << 16, code[1], enhance));
            for i in 1..(SUBFRAME - 1) {
                let mut s = dec((code[i] as i32) << 16, code[i + 1], enhance);
                s = dec(s, code[i - 1], enhance);
                code2[i] = rounded(s);
            }
            code2[63] = rounded(dec((code[63] as i32) << 16, code[62], enhance));

            gain_code = rounded(up32(code_gain32, q_new as i32));
            for i in 0..SUBFRAME {
                let mut s = up32(wide(code2[i], gain_code), 5);
                s = acc(s, exc2[i], gain_pitch);
                exc2[i] = rounded(up32(s, 1));
            }
            if nbits <= 177 && pitch_sharp > 16384 {
                for i in 0..SUBFRAME {
                    exc_p[i] = plus(exc_p[i], exc2[i]);
                }
                match_energy(&exc2, &mut exc_p);
                exc2 = exc_p;
            }

            let mut hf_isf = [0i16; 20];
            if nbits <= 132 {
                let w = INTERPOLATION[sub];
                for i in 0..ORDER {
                    hf_isf[i] = rounded(acc(wide(old_isf[i], minus(32767, w)), isf[i], w));
                }
            } else {
                self.high_syn_memory[..4].fill(0);
            }
            let correction = if nbits >= 477 { reader.read(4) } else { 0 };
            self.synthesize(
                &az[sub * 17..(sub + 1) * 17],
                &mut exc2,
                q_new,
                &mut out[sub * 80..(sub + 1) * 80],
                correction,
                &hf_isf,
                nbits,
                true,
                bad,
            );
        }

        self.old_exc.copy_from_slice(&exc[CORE..CORE + HISTORY]);
        let mut frame_exc = [0i16; CORE];
        frame_exc.copy_from_slice(&exc[base..base + CORE]);
        scale_slice(&mut frame_exc, -(q_new as i32));
        self.record_activity(&isf, &frame_exc);
        self.cn.state = state;
        self.prev_bad = bad;
    }

    // ISF decoding.

    fn decode_isf(&mut self, ind: &[i16], small: bool, bad: bool) -> [i16; ORDER] {
        let mut isf = [0i16; ORDER];
        if !bad {
            let i0 = (ind[0] as usize) * 9;
            let i1 = (ind[1] as usize) * 7;
            isf[..9].copy_from_slice(&t::STAGE1_LOW[i0..i0 + 9]);
            isf[9..16].copy_from_slice(&t::STAGE1_HIGH[i1..i1 + 7]);

            let add = |isf: &mut [i16; ORDER], book: &[i16], index: i16, width: usize, at: usize| {
                let o = (index as usize) * width;
                for i in 0..width {
                    isf[at + i] = plus(isf[at + i], book[o + i]);
                }
            };
            if small {
                add(&mut isf, &t::STAGE2_SMALL_PART1, ind[2], 5, 0);
                add(&mut isf, &t::STAGE2_SMALL_PART2, ind[3], 4, 5);
                add(&mut isf, &t::STAGE2_SMALL_PART3, ind[4], 7, 9);
            } else {
                add(&mut isf, &t::STAGE2_PART1, ind[2], 3, 0);
                add(&mut isf, &t::STAGE2_PART2, ind[3], 3, 3);
                add(&mut isf, &t::STAGE2_PART3, ind[4], 3, 6);
                add(&mut isf, &t::STAGE2_PART4, ind[5], 3, 9);
                add(&mut isf, &t::STAGE2_PART5, ind[6], 4, 12);
            }
            for ((dst, &mean), past) in isf.iter_mut().zip(t::ISF_MEAN.iter()).zip(self.past_isfq.iter_mut()) {
                let residual = *dst;
                *dst = plus(residual, mean);
                *dst = plus(*dst, frac(10923, *past));
                *past = residual;
            }
            for (i, &val) in isf.iter().enumerate() {
                self.isf_history[32 + i] = self.isf_history[16 + i];
                self.isf_history[16 + i] = self.isf_history[i];
                self.isf_history[i] = val;
            }
        } else {
            let mut reference = [0i16; ORDER];
            for (i, slot) in reference.iter_mut().enumerate() {
                let mut s = wide(t::ISF_MEAN[i], 8192);
                for k in 0..3 {
                    s = acc(s, self.isf_history[k * 16 + i], 8192);
                }
                *slot = rounded(s);
            }
            for ((dst, &old_v), &ref_v) in isf.iter_mut().zip(self.isf_old.iter()).zip(reference.iter()) {
                *dst = plus(frac(29491, old_v), frac(3277, ref_v));
            }
            for ((past, &cur), &ref_v) in self.past_isfq.iter_mut().zip(isf.iter()).zip(reference.iter()) {
                let predicted = plus(ref_v, frac(*past, 10923));
                *past = down(minus(cur, predicted), 1);
            }
        }
        keep_apart(&mut isf, 128);
        isf
    }

    // Pitch lag concealment.

    fn conceal_lag(&mut self, received: i16, unusable: bool) -> i16 {
        let last_gain = self.good_pitch_gains[4];
        let second_last_gain = self.good_pitch_gains[3];
        let last_lag = self.lag_history[0];
        let min_lag = self.lag_history.iter().copied().min().unwrap_or(0);
        let max_lag = self.lag_history.iter().copied().max().unwrap_or(0);
        let min_gain = self.good_pitch_gains.iter().copied().min().unwrap_or(0);
        let spread = minus(max_lag, min_lag);
        let mut lag = received;

        let randomized = |lag_history: &[i16; 5], lag_seed: &mut i16| -> i16 {
            let mut sorted = *lag_history;
            for i in 0..sorted.len() {
                let x = sorted[i];
                let mut k = i as isize - 1;
                while k >= 0 && x < sorted[k as usize] {
                    sorted[(k + 1) as usize] = sorted[k as usize];
                    k -= 1;
                }
                sorted[(k + 1) as usize] = x;
            }
            let mut sp = minus(sorted[4], sorted[2]);
            if sp > 40 {
                sp = 40;
            }
            let d = random(lag_seed);
            let jitter = frac(down(sp, 1), d);
            let sum = plus(plus(sorted[2], sorted[3]), sorted[4]);
            plus(frac(sum, 10923), jitter)
        };

        if unusable {
            if min_gain > 8192 && spread < 10 {
                lag = self.old_lag;
            } else if last_gain > 8192 && second_last_gain > 8192 {
                lag = self.lag_history[0];
            } else {
                lag = randomized(&self.lag_history, &mut self.lag_seed);
            }
            return lag.clamp(min_lag, max_lag);
        }

        let mut mean = 0i16;
        for &v in &self.lag_history {
            mean = plus(mean, v);
        }
        mean = frac(mean, 6554);
        let over_max = minus(lag, max_lag);
        let from_last = minus(lag, last_lag);
        if spread < 10 && lag > minus(min_lag, 5) && over_max < 5 {
            return lag;
        }
        if last_gain > 8192 && second_last_gain > 8192 && plus(from_last, 10) > 0 && from_last < 10 {
            return lag;
        }
        if min_gain < 6554 && last_gain == min_gain && lag > min_lag && lag < max_lag {
            return lag;
        }
        if spread < 70 && lag > min_lag && lag < max_lag {
            return lag;
        }
        if lag > mean && lag < max_lag {
            return lag;
        }
        if (min_gain > 8192 && spread < 10) || (last_gain > 8192 && second_last_gain > 8192) {
            lag = self.lag_history[0];
        } else {
            lag = randomized(&self.lag_history, &mut self.lag_seed);
        }
        lag.clamp(min_lag, max_lag)
    }

    // Gains.

    fn decode_gains(
        &mut self,
        index: i16,
        large: bool,
        code: &[i16; SUBFRAME],
        bad: bool,
        unusable: bool,
    ) -> (i16, i32) {
        let (mut energy, mut e) = normalized_dot(code, code, SUBFRAME);
        e = minus(e, 24);
        inverse_sqrt_normalized(&mut energy, &mut e);
        let innovation = high(up32(energy, e as i32 - 3));

        if bad {
            self.past_pitch_gain = median5(&self.pitch_gains).min(15565);
            let pitch_down: [i16; 7] = if unusable {
                [32767, 31130, 29491, 24576, 7537, 1638, 328]
            } else {
                [32767, 32113, 31457, 24576, 7537, 1638, 328]
            };
            let code_down: [i16; 7] = if unusable {
                [32767, 16384, 8192, 8192, 8192, 4915, 3277]
            } else {
                [32767, 32113, 32113, 32113, 32113, 32113, 22938]
            };
            let bs = self.bad_state.clamp(0, 6) as usize;
            let gain_pitch = frac(pitch_down[bs], self.past_pitch_gain);
            let m = median5(&self.code_gains);
            self.past_code_gain = if self.vad_history > 2 { m } else { frac(code_down[bs], m) };
            let mut s = wide(self.past_energy[0], 8192);
            for k in 1..4 {
                s = acc(s, self.past_energy[k], 8192);
            }
            let q = minus(high(s), 3072).max(-14336);
            self.past_energy.copy_within(0..3, 1);
            self.past_energy[0] = q;
            self.code_gains.copy_within(1.., 0);
            self.code_gains[4] = self.past_code_gain;
            self.pitch_gains.copy_within(1.., 0);
            self.pitch_gains[4] = self.past_pitch_gain;
            return (gain_pitch, wide(self.past_code_gain, innovation));
        }

        let mut s = 30i32 << 24;
        const WEIGHTS: [i16; 4] = [4096, 3277, 2458, 1638];
        for (&w, &pe) in WEIGHTS.iter().zip(self.past_energy.iter()) {
            s = acc(s, w, pe);
        }
        let predicted = high(s);
        s = down32(wide(predicted, 5443), 8);
        let (mut exp_g, frac_g) = split(s);
        let g0 = low(pow2_of(14, frac_g));
        exp_g = minus(exp_g, 14);
        let table: &[i16] = if large { &t::JOINT_GAIN_7 } else { &t::JOINT_GAIN_6 };
        let at = (index as i32).clamp(0, (table.len() / 2 - 1) as i32) as usize * 2;
        let gain_pitch = table[at];
        let g = table[at + 1];
        let mut code_gain = up32(wide(g, g0), exp_g as i32 + 4);
        if self.prev_bad {
            let limit = wide(self.prev_code_gain, 5120);
            if code_gain > limit && code_gain > 6_553_600 {
                code_gain = limit;
            }
        }
        self.past_code_gain = rounded(up32(code_gain, 3));
        self.past_pitch_gain = gain_pitch;
        self.prev_code_gain = self.past_code_gain;
        self.code_gains.copy_within(1.., 0);
        self.code_gains[4] = self.past_code_gain;
        self.pitch_gains.copy_within(1.., 0);
        self.pitch_gains[4] = self.past_pitch_gain;
        self.good_pitch_gains.copy_within(1.., 0);
        self.good_pitch_gains[4] = self.past_pitch_gain;

        let (hi, lo) = split(code_gain);
        code_gain = up32(times(hi, lo, innovation), 3);
        let (mut le, lf) = log2_of(g as i32);
        le = minus(le, 11);
        let q = low(down32(times(le, lf, 24660), 3));
        self.past_energy.copy_within(0..3, 1);
        self.past_energy[0] = q;
        (gain_pitch, code_gain)
    }

    // Anti-sparseness phase dispersion.

    fn disperse(&mut self, gain_code: i16, gain_pitch: i16, code: &mut [i16; SUBFRAME], level: i16) {
        let mut state: i16 = if gain_pitch < 9830 {
            0
        } else if gain_pitch < 14746 {
            1
        } else {
            2
        };
        self.disp_pitch_gains.copy_within(0..5, 1);
        self.disp_pitch_gains[0] = gain_pitch;
        if minus(minus(gain_code, self.disp_code_gain), up(self.disp_code_gain, 1)) > 0 {
            if state < 2 {
                state += 1;
            }
        } else {
            if self.disp_pitch_gains.iter().filter(|&&g| g < 9830).count() > 2 {
                state = 0;
            }
            if minus(state, self.disp_state) > 1 {
                state -= 1;
            }
        }
        self.disp_code_gain = gain_code;
        self.disp_state = state;
        state = plus(state, level);
        if state >= 2 {
            return;
        }
        let impulse = &t::DISPERSION[state as usize];
        let mut spread = [0i16; 2 * SUBFRAME];
        for (i, &c) in code.iter().enumerate() {
            if c == 0 {
                continue;
            }
            for (j, &imp) in impulse.iter().enumerate() {
                spread[i + j] = plus(spread[i + j], frac_rounded(c, imp));
            }
        }
        for i in 0..SUBFRAME {
            code[i] = plus(spread[i], spread[i + SUBFRAME]);
        }
    }

    // Synthesis.

    #[allow(clippy::too_many_arguments)]
    fn synthesize(
        &mut self,
        a: &[i16],
        exc: &mut [i16; SUBFRAME],
        q_exc: i16,
        out: &mut [i16],
        correction: i16,
        hf_isf: &[i16; 20],
        nbits: usize,
        speech: bool,
        bad: bool,
    ) {
        let n = SUBFRAME;
        let m = ORDER;

        // 1/A(z) in double precision.
        let mut hi = [0i16; ORDER + SUBFRAME];
        let mut lo = [0i16; ORDER + SUBFRAME];
        hi[..m].copy_from_slice(&self.syn_high);
        lo[..m].copy_from_slice(&self.syn_low);
        let s0 = headroom16(a[0]) - 2;
        let a0 = down(a[0], 4 + q_exc as i32);
        for i in 0..n {
            let mut s = 0i32;
            for j in 1..=m {
                s = dec(s, lo[m + i - j], a[j]);
            }
            s = down32(s, 12);
            s = acc(s, exc[i], a0);
            for j in 1..=m {
                s = dec(s, hi[m + i - j], a[j]);
            }
            s = up32(s, 3 + s0);
            hi[m + i] = high(s);
            s = down32(s, 4);
            lo[m + i] = low(dec(s, hi[m + i], 2048));
        }
        self.syn_high.copy_from_slice(&hi[n..n + m]);
        self.syn_low.copy_from_slice(&lo[n..n + m]);

        // De-emphasis 1/(1 - 0.68 * z^-1) back to 16 bits.
        let mut synth = [0i16; SUBFRAME];
        let fac = down(22282, 1);
        for i in 0..n {
            let mut s = (hi[m + i] as i32) << 16;
            s = acc(s, lo[m + i], 8);
            s = up32(s, 3);
            let prev = if i == 0 { self.deemphasis } else { synth[i - 1] };
            s = acc(s, prev, fac);
            s = up32(s, 1);
            synth[i] = rounded(s);
        }
        self.deemphasis = synth[n - 1];

        high_pass(&mut synth, &mut self.hp50, [4053, -8106, 4053], [16211, -8021], 2, 1);

        // 12.8 -> 16 kHz resampling (5/4).
        let mut signal = [0i16; 24 + SUBFRAME];
        signal[..24].copy_from_slice(&self.upsample_memory);
        signal[24..].copy_from_slice(&synth);
        let fir = &t::UPSAMPLE;
        for (j, slot) in out[..80].iter_mut().enumerate() {
            let pos = 4 * j;
            let i = (pos * 6554) >> 15;
            let phase = pos - 5 * i;
            let mut s = 0i32;
            let mut k = 4 - phase;
            for tap in 0..24 {
                s = acc(s, signal[i + 1 + tap], fir[k]);
                k += 5;
            }
            *slot = rounded(up32(s, 1));
        }
        self.upsample_memory.copy_from_slice(&signal[n..n + 24]);

        // High band (6.4-7 kHz): noise at the core's energy, shaped by the LP envelope.
        let mut hf = [0i16; 80];
        for slot in &mut hf {
            *slot = down(random(&mut self.high_band_seed), 3);
        }
        scale_slice(exc, -3);
        let q = minus(q_exc, 3);
        let (e_exc_v, e_exc_raw) = normalized_dot(exc, exc, n);
        let energy_exc = high(e_exc_v);
        let exp_exc = minus(e_exc_raw, plus(q, q));
        let (e_hf_v, e_hf_raw) = normalized_dot(&hf, &hf, 80);
        let mut energy_hf = high(e_hf_v);
        let mut e = e_hf_raw;
        if energy_hf > energy_exc {
            energy_hf = down(energy_hf, 1);
            e = plus(e, 1);
        }
        let mut g = (ratio(energy_hf, energy_exc) as i32) << 16;
        e = minus(e, exp_exc);
        inverse_sqrt_normalized(&mut g, &mut e);
        g = up32(g, e as i32 + 1);
        let hf_gain = high(g);
        for slot in &mut hf {
            *slot = frac(*slot, hf_gain);
        }

        // Spectral tilt of the core (400 Hz high-passed) sets the high band's level.
        high_pass(&mut synth, &mut self.hp400, [915, -1830, 915], [29280, -14160], 1, 0);
        let mut r = 1i32;
        for &v in &synth {
            r = acc(r, v, v);
        }
        let norm = headroom32(r);
        let r0 = high(up32(r, norm));
        r = 1;
        for i in 1..n {
            r = acc(r, synth[i], synth[i - 1]);
        }
        let r1 = high(up32(r, norm));
        let tilt = if r1 > 0 { ratio(r1, r0) } else { 0 };
        let gain1 = minus(32767, tilt);
        let gain2 = up(frac(minus(32767, tilt), 20480), 1);
        let (w1, w2) = if self.vad_history > 0 { (0, 32767) } else { (32767, 0) };
        let mut level = plus(frac(w1, gain1), frac(w2, gain2));
        if level != 0 {
            level = plus(level, 1);
        }
        if level < 3277 {
            level = 3277;
        }
        if nbits >= 477 && !bad {
            let c = t::HIGH_BAND_GAIN[(correction & 15) as usize];
            for slot in &mut hf {
                *slot = up(frac(*slot, c), 1);
            }
        } else {
            for slot in &mut hf {
                *slot = frac(*slot, level);
            }
        }

        if nbits <= 132 && speech {
            let mut ext = *hf_isf;
            extrapolate(&mut ext);
            let mut ha = [0i16; 21];
            isp_to_lpc(&ext, 20, false, &mut ha);
            let mut ap = [0i16; 21];
            weighted_lpc(&ha, 29491, 20, &mut ap);
            filter_hf(&ap, 20, &mut hf, &mut self.high_syn_memory, 0);
        } else {
            let mut ap = [0i16; ORDER + 1];
            weighted_lpc(a, 19661, m, &mut ap);
            filter_hf(&ap, m, &mut hf, &mut self.high_syn_memory, 4);
        }
        fir31(&mut hf, &t::BAND_6_TO_7, &mut self.band_memory, 2);
        if nbits >= 477 {
            fir31(&mut hf, &t::LOW_PASS_7, &mut self.low_pass_memory, 0);
        }
        for i in 0..80 {
            out[i] = plus(out[i], hf[i]);
        }
    }

    // Comfort noise (3GPP TS 26.192).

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
        if sid
            || (in_noise
                && matches!(
                    kind,
                    AmrFrameKind::NoData | AmrFrameKind::SpeechBad | AmrFrameKind::SpeechLost
                ))
        {
            next = AmrSynthesisState::ComfortNoise;
            if self.cn.state == AmrSynthesisState::ComfortNoiseMuted
                && matches!(
                    kind,
                    AmrFrameKind::SidBad
                        | AmrFrameKind::SidFirst
                        | AmrFrameKind::SpeechLost
                        | AmrFrameKind::NoData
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
        let encoder_in_dtx = sid
            || (kind == AmrFrameKind::NoData
                && (self.cn.state != AmrSynthesisState::Speech || self.cn.vad_history >= 7));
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

    fn comfort_noise(
        &mut self,
        state: AmrSynthesisState,
        excitation: &mut [i16; CORE],
        isf: &mut [i16; ORDER],
        reader: &mut BitReader<'_>,
    ) {
        if self.cn.hangover_added && self.cn.sid_frame {
            let mut at = self.cn.history_at + 1;
            if at == 8 {
                at = 0;
            }
            for i in 0..ORDER {
                self.cn.isf_history[at * ORDER + i] =
                    self.cn.isf_history[self.cn.history_at * ORDER + i];
            }
            self.cn.log_energy_history[at] = self.cn.log_energy_history[self.cn.history_at];
            self.cn.log_energy = 0;
            let mut sums = [0i32; ORDER];
            for k in 0..8 {
                self.cn.log_energy = plus(self.cn.log_energy, self.cn.log_energy_history[k]);
                for (j, sum) in sums.iter_mut().enumerate() {
                    *sum = plus32(*sum, self.cn.isf_history[k * ORDER + j] as i32);
                }
            }
            self.cn.log_energy = down(self.cn.log_energy, 1);
            self.cn.log_energy = plus(self.cn.log_energy, 1024);
            if self.cn.log_energy < 0 {
                self.cn.log_energy = 0;
            }
            for (dst, &sum) in self.cn.isf.iter_mut().zip(sums.iter()) {
                *dst = low(down32(sum, 3));
            }
        }

        if self.cn.sid_frame {
            self.cn.isf_old = self.cn.isf;
            self.cn.old_log_energy = self.cn.log_energy;
            if self.cn.valid_data {
                let mut length = self.cn.since_last_sid;
                if length > 32 {
                    length = 32;
                }
                self.cn.sid_period_inverse = if length >= 2 {
                    ratio(1 << 10, up(length, 10))
                } else {
                    1 << 14
                };
                let ind = [
                    reader.read(6),
                    reader.read(6),
                    reader.read(6),
                    reader.read(5),
                    reader.read(5),
                ];
                let books: [&[i16]; 5] = [
                    &t::NOISE_ISF_PART1,
                    &t::NOISE_ISF_PART2,
                    &t::NOISE_ISF_PART3,
                    &t::NOISE_ISF_PART4,
                    &t::NOISE_ISF_PART5,
                ];
                const WIDTHS: [usize; 5] = [2, 3, 3, 4, 4];
                let mut at = 0;
                for k in 0..5 {
                    let w = WIDTHS[k];
                    let off = (ind[k] as usize) * w;
                    self.cn.isf[at..at + w].copy_from_slice(&books[k][off..off + w]);
                    at += w;
                }
                for i in 0..ORDER {
                    self.cn.isf[i] = plus(self.cn.isf[i], t::NOISE_ISF_MEAN[i]);
                }
                keep_apart(&mut self.cn.isf, 128);
                let energy_index = reader.read(6);
                self.cn.dither = reader.read(1) == 1;
                self.cn.log_energy = up(energy_index, 9);
                self.cn.log_energy = frac(self.cn.log_energy, 12483);
                if !self.cn.data_updated || self.cn.state == AmrSynthesisState::Speech {
                    self.cn.isf_old = self.cn.isf;
                    self.cn.old_log_energy = self.cn.log_energy;
                }
            }
        }
        if self.cn.sid_frame && self.cn.valid_data {
            self.cn.since_last_sid = 0;
        }

        let mut factor = up(self.cn.since_last_sid, 10);
        factor = frac(factor, self.cn.sid_period_inverse);
        if factor > 1024 {
            factor = 1024;
        }
        factor = up(factor, 4);
        let mut log_energy = wide(factor, self.cn.log_energy);
        for (dst, &v) in isf.iter_mut().zip(self.cn.isf.iter()) {
            *dst = frac(factor, v);
        }
        factor = minus(16384, factor);
        log_energy = acc(log_energy, factor, self.cn.old_log_energy);
        for (dst, &old_v) in isf.iter_mut().zip(self.cn.isf_old.iter()) {
            *dst = plus(*dst, frac(factor, old_v));
            *dst = up(*dst, 1);
        }
        if self.cn.dither {
            self.dither(isf, &mut log_energy);
        }

        log_energy = down32(log_energy, 9);
        let mut le = high(log_energy);
        let lm = low(down32(minus32(log_energy, (le as i32) << 16), 1));
        le = plus(le, 15);
        let mut level32 = pow2_of(le, lm);
        let norm = headroom32(level32);
        level32 = up32(level32, norm);
        let level_exp = 15 - norm;
        let level = high(level32);
        for slot in excitation.iter_mut() {
            *slot = down(random(&mut self.cn.seed), 4);
        }
        let (mut energy, mut e) = normalized_dot(excitation, excitation, CORE);
        inverse_sqrt_normalized(&mut energy, &mut e);
        let gain = frac(level, high(energy));
        let shift = plus(plus(level_exp as i16, e), 4) as i32;
        for slot in excitation.iter_mut() {
            *slot = up(frac(*slot, gain), shift);
        }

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
            self.cn.old_log_energy = self.cn.log_energy;
            self.cn.log_energy = minus(self.cn.log_energy, 64);
        }
        if self.cn.sid_frame && (self.cn.valid_data || self.cn.hangover_added) {
            self.cn.since_last_sid = 0;
            self.cn.data_updated = true;
        }
    }

    fn dither(&mut self, isf: &mut [i16; ORDER], log_energy: &mut i32) {
        let two_randoms = |seed: &mut i16| -> i16 {
            let a = down(random(seed), 1);
            let b = down(random(seed), 1);
            plus(a, b)
        };
        *log_energy = plus32(*log_energy, wide(two_randoms(&mut self.cn.dither_seed), 75));
        if *log_energy < 0 {
            *log_energy = 0;
        }
        let mut factor = 256i16;
        let mut t_val = plus(isf[0], frac_rounded(two_randoms(&mut self.cn.dither_seed), factor));
        isf[0] = if t_val < 128 { 128 } else { t_val };
        for i in 1..15 {
            factor = plus(factor, 2);
            t_val = plus(isf[i], frac_rounded(two_randoms(&mut self.cn.dither_seed), factor));
            isf[i] = if minus(t_val, isf[i - 1]) < 448 { plus(isf[i - 1], 448) } else { t_val };
        }
        if isf[14] > 16384 {
            isf[14] = 16384;
        }
    }

    fn record_activity(&mut self, isf: &[i16; ORDER], excitation: &[i16; CORE]) {
        self.cn.history_at += 1;
        if self.cn.history_at == 8 {
            self.cn.history_at = 0;
        }
        self.cn.isf_history[self.cn.history_at * ORDER..(self.cn.history_at + 1) * ORDER]
            .copy_from_slice(isf);
        let mut s = 0i32;
        for &v in excitation {
            s = acc(s, v, v);
        }
        s = down32(s, 1);
        let (e, f) = log2_of(s);
        let mut log_energy = up(e, 7);
        log_energy = plus(log_energy, down(f, 8));
        log_energy = minus(log_energy, 1024);
        self.cn.log_energy_history[self.cn.history_at] = log_energy;
    }
}

// Pure helper functions.

fn keep_apart(isf: &mut [i16], gap: i16) {
    let mut floor = gap;
    let last = isf.len() - 1;
    for slot in &mut isf[..last] {
        if *slot < floor {
            *slot = floor;
        }
        floor = plus(*slot, gap);
    }
}

/// ISF -> ISP (cosine domain) in place; the last ISF is stored at half scale.
fn isf_to_isp_in_place(v: &mut [i16]) {
    let last = v.len() - 1;
    v[last] = up(v[last], 1);
    let grid = &t::COSINE;
    for slot in v.iter_mut() {
        let index = ((*slot >> 7) as i32).clamp(0, 127) as usize;
        let offset = *slot & 0x7F;
        *slot = plus(
            grid[index],
            low(down32(wide(minus(grid[index + 1], grid[index]), offset), 8)),
        );
    }
}

/// `A(z)` of an ISP vector (Q12) of order `m` (`16` or `20`). `adaptive` rescales on overflow.
fn isp_to_lpc(isp: &[i16], m: usize, adaptive: bool, a: &mut [i16]) {
    let nc = m / 2;
    let mut f1 = [0i32; 11];
    let mut f2 = [0i32; 10];
    if nc > 8 {
        polynomial(isp, 0, nc, true, &mut f1);
        for v in &mut f1[..=nc] {
            *v = up32(*v, 2);
        }
        polynomial(isp, 1, nc - 1, true, &mut f2);
        for v in &mut f2[..nc] {
            *v = up32(*v, 2);
        }
    } else {
        polynomial(isp, 0, nc, false, &mut f1);
        polynomial(isp, 1, nc - 1, false, &mut f2);
    }
    if nc - 1 > 1 {
        for i in (2..nc).rev() {
            f2[i] = minus32(f2[i], f2[i - 2]);
        }
    }
    let last = isp[m - 1];
    for i in 0..nc {
        let (hi, lo) = split(f1[i]);
        f1[i] = plus32(f1[i], times(hi, lo, last));
        let (hi, lo) = split(f2[i]);
        f2[i] = minus32(f2[i], times(hi, lo, last));
    }
    a[0] = 4096;
    let mut peak = 1i32;
    for i in 1..nc {
        let j = m - i;
        let mut tv = plus32(f1[i], f2[i]);
        peak |= abs32(tv);
        a[i] = low(down32_rounded(tv, 12));
        tv = minus32(f1[i], f2[i]);
        peak |= abs32(tv);
        a[j] = low(down32_rounded(tv, 12));
    }
    let mut q = if adaptive { 4 - headroom32(peak) } else { 0 };
    let mut shift = 12;
    if q > 0 {
        shift = 12 + q;
        for i in 1..nc {
            let j = m - i;
            a[i] = low(down32_rounded(plus32(f1[i], f2[i]), shift));
            a[j] = low(down32_rounded(minus32(f1[i], f2[i]), shift));
        }
        a[0] = down(a[0], q);
    } else {
        q = 0;
    }
    let (hi, lo) = split(f1[nc]);
    a[nc] = low(down32_rounded(plus32(f1[nc], times(hi, lo, last)), shift));
    a[m] = down_rounded(last, 3 + q);
}

fn polynomial(isp: &[i16], from: usize, n: usize, wide_scale: bool, f: &mut [i32]) {
    f[0] = wide(4096, if wide_scale { 256 } else { 1024 });
    f[1] = wide(isp[from], if wide_scale { -64 } else { -256 });
    if n < 2 {
        return;
    }
    for i in 2..=n {
        let q = isp[from + 2 * (i - 1)];
        f[i] = f[i - 2];
        for j in (2..=i).rev() {
            let (hi, lo) = split(f[j - 1]);
            let t_val = up32(times(hi, lo, q), 1);
            f[j] = minus32(f[j], t_val);
            f[j] = plus32(f[j], f[j - 2]);
        }
        f[1] = dec(f[1], q, if wide_scale { 64 } else { 256 });
    }
}

/// Adaptive codebook vector at a quarter-sample lag (65 samples, written in place).
fn predict_long_term(exc: &mut [i16], start: usize, lag: i16, lag_frac: i16) {
    let filter = &t::INTERPOLATION;
    let mut phase = -(lag_frac as i32);
    let mut x = start as i32 - lag as i32;
    if phase < 0 {
        phase += 4;
        x -= 1;
    }
    x -= 15;
    let phase = phase.clamp(0, 3) as usize;
    let max_x = (exc.len() - (SUBFRAME + 1) - 32) as i32;
    let x = x.clamp(0, max_x) as usize;
    for j in 0..=SUBFRAME {
        let mut s = 0i32;
        let mut k = 3 - phase;
        for i in 0..32 {
            s = acc(s, exc[x + j + i], filter[k]);
            k += 4;
        }
        exc[start + j] = rounded(up32(s, 1));
    }
}

fn read_codebook(r: &mut BitReader<'_>, nbits: usize) -> [i16; SUBFRAME] {
    let mut code = [0i16; SUBFRAME];
    if nbits <= 132 {
        let index = r.read(12) as usize;
        let p0 = (index >> 5) & 0x3E;
        let p1 = ((index & 0x1F) << 1) + 1;
        code[p0] = if (index >> 6) & 32 == 0 { 512 } else { -512 };
        code[p1] = if index & 32 == 0 { 512 } else { -512 };
        return code;
    }
    let layout: &[usize] = match nbits {
        177 => &[5, 5, 5, 5],
        253 => &[9, 9, 9, 9],
        285 => &[13, 13, 9, 9],
        317 => &[13, 13, 13, 13],
        365 => &[2, 2, 2, 2, 14, 14, 14, 14],
        397 => &[10, 10, 2, 2, 10, 10, 14, 14],
        _ => &[11, 11, 11, 11, 11, 11, 11, 11],
    };
    let mut words = [0usize; 8];
    for (k, &w) in layout.iter().enumerate() {
        words[k] = r.read(w) as usize;
    }
    for track in 0..4 {
        let mut pos = PulseBuf::new();
        match nbits {
            177 => one_pulse(words[track], 4, 0, &mut pos),
            253 => two_pulses(words[track], 4, 0, &mut pos),
            285 => {
                if track < 2 {
                    three_pulses(words[track], 4, 0, &mut pos);
                } else {
                    two_pulses(words[track], 4, 0, &mut pos);
                }
            }
            317 => three_pulses(words[track], 4, 0, &mut pos),
            365 => four_pulses((words[track] << 14) + words[track + 4], 4, 0, &mut pos),
            397 => {
                if track < 2 {
                    five_pulses((words[track] << 10) + words[track + 4], 4, 0, &mut pos);
                } else {
                    four_pulses((words[track] << 14) + words[track + 4], 4, 0, &mut pos);
                }
            }
            _ => six_pulses((words[track] << 11) + words[track + 4], 4, 0, &mut pos),
        }
        for &p in pos.as_slice() {
            let i = ((p & 15) << 2) + track;
            code[i] = if p & 16 == 0 { plus(code[i], 512) } else { minus(code[i], 512) };
        }
    }
    code
}

// Joint pulse position decoders: a pulse is a 4-bit position plus a sign bit (16).

fn one_pulse(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let mut p = (index & ((1 << n) - 1)) + offset;
    if (index >> n) & 1 == 1 {
        p += 16;
    }
    out.push(p);
}

fn two_pulses(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let mask = (1 << n) - 1;
    let mut p1 = ((index >> n) & mask) + offset;
    let mut p2 = (index & mask) + offset;
    let sign = (index >> (2 * n)) & 1;
    if p2 < p1 {
        if sign == 1 {
            p1 += 16;
        } else {
            p2 += 16;
        }
    } else if sign == 1 {
        p1 += 16;
        p2 += 16;
    }
    out.push(p1);
    out.push(p2);
}

fn three_pulses(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let mut j = offset;
    if (index >> (2 * n - 1)) & 1 != 0 {
        j += 1 << (n - 1);
    }
    two_pulses(index & ((1 << (2 * n - 1)) - 1), n - 1, j, out);
    one_pulse((index >> (2 * n)) & ((1 << (n + 1)) - 1), n, offset, out);
}

fn four_pulses_signed(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let mut j = offset;
    if (index >> (2 * n - 1)) & 1 != 0 {
        j += 1 << (n - 1);
    }
    two_pulses(index & ((1 << (2 * n - 1)) - 1), n - 1, j, out);
    two_pulses((index >> (2 * n)) & ((1 << (2 * n + 1)) - 1), n, offset, out);
}

fn four_pulses(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let n1 = n - 1;
    let j = offset + (1 << n1);
    match (index >> (4 * n - 2)) & 3 {
        0 => {
            if (index >> (4 * n1 + 1)) & 1 == 0 {
                four_pulses_signed(index, n1, offset, out);
            } else {
                four_pulses_signed(index, n1, j, out);
            }
        }
        1 => {
            one_pulse(index >> (3 * n1 + 1), n1, offset, out);
            three_pulses(index, n1, j, out);
        }
        2 => {
            two_pulses(index >> (2 * n1 + 1), n1, offset, out);
            two_pulses(index, n1, j, out);
        }
        _ => {
            three_pulses(index >> (n1 + 1), n1, offset, out);
            one_pulse(index, n1, j, out);
        }
    }
}

fn five_pulses(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let n1 = n - 1;
    let j = offset + (1 << n1);
    let rest = index >> (2 * n + 1);
    if (index >> (5 * n - 1)) & 1 == 0 {
        three_pulses(rest, n1, offset, out);
    } else {
        three_pulses(rest, n1, j, out);
    }
    two_pulses(index, n, offset, out);
}

fn six_pulses(index: usize, n: usize, offset: usize, out: &mut PulseBuf) {
    let n1 = n - 1;
    let j = offset + (1 << n1);
    let mut offset_a = j;
    let mut offset_b = j;
    if (index >> (6 * n - 5)) & 1 == 0 {
        offset_a = offset;
    } else {
        offset_b = offset;
    }
    match (index >> (6 * n - 4)) & 3 {
        0 => {
            five_pulses(index >> n, n1, offset_a, out);
            one_pulse(index, n1, offset_a, out);
        }
        1 => {
            five_pulses(index >> n, n1, offset_a, out);
            one_pulse(index, n1, offset_b, out);
        }
        2 => {
            four_pulses(index >> (2 * n1 + 1), n1, offset_a, out);
            two_pulses(index, n1, offset_b, out);
        }
        _ => {
            three_pulses(index >> (3 * n1 + 1), n1, offset, out);
            three_pulses(index, n1, j, out);
        }
    }
}

#[inline]
fn median5(v: &[i16; 5]) -> i16 {
    let mut s = *v;
    s.sort_unstable();
    s[2]
}

/// Voicing: `(E_pitch - E_code) / (E_pitch + E_code)` in Q15.
fn voice_factor(
    exc: &[i16; SUBFRAME],
    q_exc: i16,
    gain_pitch: i16,
    code: &[i16; SUBFRAME],
    gain_code: i16,
) -> i16 {
    let (e1v, mut e1) = normalized_dot(exc, exc, SUBFRAME);
    let mut ener1 = high(e1v);
    e1 = minus(e1, plus(q_exc, q_exc));
    let p = wide(gain_pitch, gain_pitch);
    let shift = headroom32(p);
    ener1 = frac(ener1, high(up32(p, shift)));
    e1 = minus(minus(e1, shift as i16), 10);

    let (e2v, e2raw) = normalized_dot(code, code, SUBFRAME);
    let mut ener2 = high(e2v);
    let s2 = headroom16(gain_code);
    let mut tv = up(gain_code, s2);
    tv = frac(tv, tv);
    ener2 = frac(ener2, tv);
    let e2 = minus(e2raw, (2 * s2) as i16);

    let d = minus(e1, e2);
    if d >= 0 {
        ener1 = down(ener1, 1);
        ener2 = down(ener2, d as i32 + 1);
    } else {
        ener1 = down(ener1, 1 - d as i32);
        ener2 = down(ener2, 1);
    }
    let num = minus(ener1, ener2);
    let den = plus(plus(ener1, ener2), 1);
    if num >= 0 { ratio(num, den) } else { negated(ratio(negated(num), den)) }
}

/// Pre-emphasis `1 - mu * z^-1` in place.
fn pre_emphasize(x: &mut [i16; SUBFRAME], mu: i16, memory: &mut i16) {
    let last = x[SUBFRAME - 1];
    for i in (1..SUBFRAME).rev() {
        x[i] = rounded(dec((x[i] as i32) << 16, x[i - 1], mu));
    }
    x[0] = rounded(dec((x[0] as i32) << 16, *memory, mu));
    *memory = last;
}

fn scale_slice(x: &mut [i16], shift: i32) {
    for v in x.iter_mut() {
        *v = rounded(up32((*v as i32) << 16, shift));
    }
}

#[inline]
fn random(seed: &mut i16) -> i16 {
    *seed = (*seed as i32).wrapping_mul(31821).wrapping_add(13849) as i16;
    *seed
}

fn match_energy(reference: &[i16; SUBFRAME], out: &mut [i16; SUBFRAME]) {
    let energy = |x: &[i16; SUBFRAME]| -> i32 {
        let mut s = 0i32;
        for &v in x {
            let q = down(v, 2);
            s = acc(s, q, q);
        }
        s
    };
    let mut s = energy(out);
    if s == 0 {
        return;
    }
    let mut e = headroom32(s) - 1;
    let gain_out = rounded(up32(s, e));
    s = energy(reference);
    let mut g0 = 0i16;
    if s != 0 {
        let i = headroom32(s);
        let gain_in = rounded(up32(s, i));
        e -= i;
        let mut r = ratio(gain_out, gain_in) as i32;
        r = up32(r, 7);
        r = down32(r, e);
        g0 = rounded(up32(inverse_sqrt_wide(r), 9));
    }
    for v in out.iter_mut() {
        *v = high(up32(wide(*v, g0), 2));
    }
}

/// Second-order IIR in double precision (50 Hz and 400 Hz high-pass filters).
fn high_pass(
    x: &mut [i16; SUBFRAME],
    mem: &mut [i16; 6],
    b: [i16; 3],
    a: [i16; 2],
    shift: i32,
    final_shift: i32,
) {
    let mut y2hi = mem[0];
    let mut y2lo = mem[1];
    let mut y1hi = mem[2];
    let mut y1lo = mem[3];
    let mut x0 = mem[4];
    let mut x1 = mem[5];
    for sample in x.iter_mut() {
        let x2 = x1;
        x1 = x0;
        x0 = *sample;
        let mut s = 16384i32;
        s = acc(s, y1lo, a[0]);
        s = acc(s, y2lo, a[1]);
        s = down32(s, 15);
        s = acc(s, y1hi, a[0]);
        s = acc(s, y2hi, a[1]);
        s = acc(s, x0, b[0]);
        s = acc(s, x1, b[1]);
        s = acc(s, x2, b[2]);
        s = up32(s, shift);
        y2hi = y1hi;
        y2lo = y1lo;
        (y1hi, y1lo) = split(s);
        *sample = rounded(up32(s, final_shift));
    }
    *mem = [y2hi, y2lo, y1hi, y1lo, x0, x1];
}

fn weighted_lpc(a: &[i16], gamma: i16, m: usize, out: &mut [i16]) {
    out[0] = a[0];
    let mut f = gamma;
    for i in 1..m {
        out[i] = rounded(wide(a[i], f));
        f = rounded(wide(f, gamma));
    }
    out[m] = rounded(wide(a[m], f));
}

/// `1/A(z)` over 80 samples with memory at `memory[memory_at..memory_at + m]`.
fn filter_hf(a: &[i16], m: usize, x: &mut [i16; 80], memory: &mut [i16; 20], memory_at: usize) {
    let mut y = [0i16; 20 + 80];
    y[..m].copy_from_slice(&memory[memory_at..memory_at + m]);
    let s0 = headroom16(a[0]) - 2;
    let a0 = down(a[0], 1);
    for i in 0..80 {
        let mut s = wide(x[i], a0);
        for j in 1..=m {
            s = dec(s, a[j], y[m + i - j]);
        }
        y[m + i] = rounded(up32(s, 3 + s0));
    }
    memory[memory_at..memory_at + m].copy_from_slice(&y[80..80 + m]);
    x.copy_from_slice(&y[m..m + 80]);
}

fn fir31(x: &mut [i16; 80], taps: &[i16; 31], mem: &mut [i16; 30], input_shift: i32) {
    let mut buf = [0i16; 30 + 80];
    buf[..30].copy_from_slice(mem);
    for i in 0..80 {
        buf[30 + i] = down(x[i], input_shift);
    }
    for i in 0..80 {
        let mut s = 0i32;
        for j in 0..31 {
            s = acc(s, buf[i + j], taps[j]);
        }
        x[i] = rounded(s);
    }
    mem.copy_from_slice(&buf[80..110]);
}

/// Extends the 16 ISFs of 6.60 kbit/s to a 20th-order set for the high band, in ISP form.
fn extrapolate(isf: &mut [i16; 20]) {
    let m = ORDER;
    isf[19] = isf[m - 1];
    let mut diff = [0i16; ORDER - 2];
    for i in 1..(m - 1) {
        diff[i - 1] = minus(isf[i], isf[i - 1]);
    }
    let mut s = 0i32;
    for i in 3..(m - 1) {
        s = acc(s, diff[i - 1], 2731);
    }
    let mut mean = rounded(s);
    let mut peak = 0i16;
    for &v in &diff {
        if v > peak {
            peak = v;
        }
    }
    let e = headroom16(peak);
    for v in &mut diff {
        *v = up(*v, e);
    }
    mean = up(mean, e);
    let mut corr = [0i32; 3];
    for (lag_index, corr_slot) in corr.iter_mut().enumerate() {
        for i in 7..(m - 2) {
            let t2 = minus(diff[i], mean);
            let t3 = minus(diff[i - 2 - lag_index], mean);
            let (hi, lo) = split(wide(t2, t3));
            *corr_slot = plus32(*corr_slot, times4(hi, lo, hi, lo));
        }
    }
    let mut best = if corr[0] > corr[1] { 0 } else { 1 };
    if corr[2] > corr[best] {
        best = 2;
    }
    best += 1;
    for i in (m - 1)..19 {
        isf[i] = plus(isf[i - 1], minus(isf[i - 1 - best], isf[i - 2 - best]));
    }
    let mut top = plus(isf[4], isf[3]);
    top = minus(isf[2], top);
    top = frac(top, 5461);
    top = plus(top, 20390);
    if top > 19456 {
        top = 19456;
    }
    top = minus(top, isf[m - 2]);
    let mut span = minus(isf[18], isf[m - 2]);
    let e2 = headroom16(span);
    let e1 = headroom16(top) - 1;
    top = up(top, e1);
    span = up(span, e2);
    let coeff = ratio(top, span);
    let shift = e2 - e1;
    let mut step = [0i16; 4];
    for i in (m - 1)..19 {
        step[i - (m - 1)] = up(frac(minus(isf[i], isf[i - 1]), coeff), shift);
    }
    for i in m..19 {
        let t_val = minus(plus(step[i - (m - 1)], step[i - m]), 1280);
        if t_val < 0 {
            if step[i - (m - 1)] > step[i - m] {
                step[i - m] = minus(1280, step[i - (m - 1)]);
            } else {
                step[i - (m - 1)] = minus(1280, step[i - m]);
            }
        }
    }
    for i in (m - 1)..19 {
        isf[i] = plus(isf[i - 1], step[i - (m - 1)]);
    }
    for v in &mut isf[..19] {
        *v = frac(*v, 26214);
    }
    isf_to_isp_in_place(isf);
}
