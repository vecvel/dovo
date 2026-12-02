//! Opus SILK layer decoder (RFC 6716 section 4.2).

use super::range::OpusRangeDecoder;
use super::silk_math::{
    lpc_analysis, lpc_expand, lpc_from_lsf, lpc_inverse_gain, silk_clz, silk_div, silk_divide,
    silk_energy, silk_inverse, silk_limit, silk_log2_lin, silk_mla_bb, silk_mla_wb, silk_mul_bb,
    silk_mul_tt, silk_mul_wb, silk_mul_ww, silk_random, silk_sat16, silk_shift_left,
    silk_shift_left_sat, silk_shift_round, silk_sqrt_approx,
};
use super::tables;

const CODE_INDEPENDENTLY: usize = 0;
const CODE_INDEPENDENTLY_NO_LTP_SCALING: usize = 1;
const CODE_CONDITIONALLY: usize = 2;

const INACTIVE: usize = 0;
const VOICED: usize = 2;

#[derive(Clone, Copy)]
struct SilkLsfCodebook {
    order: usize,
    step_q16: i32,
    stage1: &'static [i32],
    weights: &'static [i32],
    stage1_icdf: &'static [u8],
    select: &'static [u8],
    stage2_icdf: &'static [u8],
    predictor: &'static [i32],
    min_spacing: &'static [i32],
}

const NARROW_CODEBOOK: SilkLsfCodebook = SilkLsfCodebook {
    order: 10,
    step_q16: 11796,
    stage1: tables::SILK_LSF_NB_STAGE_1,
    weights: tables::SILK_LSF_NB_WEIGHTS,
    stage1_icdf: tables::SILK_LSF_NB_STAGE_1_ICDF,
    select: tables::SILK_LSF_NB_SELECT,
    stage2_icdf: tables::SILK_LSF_NB_STAGE_2_ICDF,
    predictor: tables::SILK_LSF_NB_PREDICTOR,
    min_spacing: tables::SILK_LSF_NB_MIN_SPACING,
};

const WIDE_CODEBOOK: SilkLsfCodebook = SilkLsfCodebook {
    order: 16,
    step_q16: 9830,
    stage1: tables::SILK_LSF_WB_STAGE_1,
    weights: tables::SILK_LSF_WB_WEIGHTS,
    stage1_icdf: tables::SILK_LSF_WB_STAGE_1_ICDF,
    select: tables::SILK_LSF_WB_SELECT,
    stage2_icdf: tables::SILK_LSF_WB_STAGE_2_ICDF,
    predictor: tables::SILK_LSF_WB_PREDICTOR,
    min_spacing: tables::SILK_LSF_WB_MIN_SPACING,
};

impl SilkLsfCodebook {
    fn unpack(&self, index: usize) -> ([usize; 16], [i32; 16]) {
        let mut tbl = [0usize; 16];
        let mut pred = [0i32; 16];
        let mut i = 0usize;
        let mut at = index * self.order / 2;
        while i < self.order {
            let entry = self.select[at] as usize;
            at += 1;
            tbl[i] = ((entry >> 1) & 7) * 9;
            pred[i] = self.predictor[i + (entry & 1) * (self.order - 1)];
            tbl[i + 1] = ((entry >> 5) & 7) * 9;
            pred[i + 1] = self.predictor[i + ((entry >> 4) & 1) * (self.order - 1) + 1];
            i += 2;
        }
        (tbl, pred)
    }
}

#[derive(Clone)]
struct SilkResampler {
    allpass: [i32; 6],
    fir: [i16; 8],
    delay_buffer: [i16; 48],
    input_khz: usize,
    input_delay: usize,
    batch: usize,
    step: i32,
    work: Vec<i16>,
}

impl SilkResampler {
    fn new(input_rate: usize) -> Self {
        let input_khz = input_rate / 1000;
        let input_delay = match input_khz {
            8 => 0,
            12 => 4,
            16 => 7,
            _ => 0,
        };
        let batch = input_khz * 10;
        let mut step = silk_shift_left(silk_div(silk_shift_left(input_rate as i32, 15), 48000), 2);
        while silk_mul_ww(step, 48000) < silk_shift_left(input_rate as i32, 1) {
            step += 1;
        }
        Self {
            allpass: [0; 6],
            fir: [0; 8],
            delay_buffer: [0; 48],
            input_khz,
            input_delay,
            batch,
            step,
            work: vec![0; 2 * 160 + 8],
        }
    }

    fn upsample2(&mut self, out_off: usize, input: &[i16]) {
        let even = tables::SILK_ALLPASS_EVEN;
        let odd = tables::SILK_ALLPASS_ODD;
        let (mut s0, mut s1, mut s2, mut s3, mut s4, mut s5) = (
            self.allpass[0],
            self.allpass[1],
            self.allpass[2],
            self.allpass[3],
            self.allpass[4],
            self.allpass[5],
        );
        for (k, &inp) in input.iter().enumerate() {
            let x = silk_shift_left(inp as i32, 10);
            let mut y = x.wrapping_sub(s0);
            let mut t = silk_mul_wb(y, even[0]);
            let mut o1 = s0.wrapping_add(t);
            s0 = x.wrapping_add(t);
            y = o1.wrapping_sub(s1);
            t = silk_mul_wb(y, even[1]);
            let mut o2 = s1.wrapping_add(t);
            s1 = o1.wrapping_add(t);
            y = o2.wrapping_sub(s2);
            t = silk_mla_wb(y, y, even[2]);
            o1 = s2.wrapping_add(t);
            s2 = o2.wrapping_add(t);
            self.work[out_off + 2 * k] = silk_sat16(silk_shift_round(o1, 10)) as i16;

            y = x.wrapping_sub(s3);
            t = silk_mul_wb(y, odd[0]);
            o1 = s3.wrapping_add(t);
            s3 = x.wrapping_add(t);
            y = o1.wrapping_sub(s4);
            t = silk_mul_wb(y, odd[1]);
            o2 = s4.wrapping_add(t);
            s4 = o1.wrapping_add(t);
            y = o2.wrapping_sub(s5);
            t = silk_mla_wb(y, y, odd[2]);
            o1 = s5.wrapping_add(t);
            s5 = o2.wrapping_add(t);
            self.work[out_off + 2 * k + 1] = silk_sat16(silk_shift_round(o1, 10)) as i16;
        }
        self.allpass = [s0, s1, s2, s3, s4, s5];
    }

    fn upsample_block(&mut self, out: &mut [i16], mut out_idx: usize, input: &[i16]) {
        let mut in_idx = 0usize;
        let mut left = input.len();
        let step = self.step;
        let filter = tables::SILK_UPSAMPLE_FIR;
        self.work[..8].copy_from_slice(&self.fir);
        let taken = loop {
            let taken = left.min(self.batch);
            self.upsample2(8, &input[in_idx..in_idx + taken]);
            let end = (taken as i32) << 17;
            let mut index = 0i32;
            while index < end {
                let phase = silk_mul_wb(index & 0xFFFF, 12) as usize;
                let p = (index >> 16) as usize;
                let mut r = (self.work[p] as i32).wrapping_mul(filter[phase * 4]);
                r = r.wrapping_add((self.work[p + 1] as i32).wrapping_mul(filter[phase * 4 + 1]));
                r = r.wrapping_add((self.work[p + 2] as i32).wrapping_mul(filter[phase * 4 + 2]));
                r = r.wrapping_add((self.work[p + 3] as i32).wrapping_mul(filter[phase * 4 + 3]));
                r = r.wrapping_add(
                    (self.work[p + 4] as i32).wrapping_mul(filter[(11 - phase) * 4 + 3]),
                );
                r = r.wrapping_add(
                    (self.work[p + 5] as i32).wrapping_mul(filter[(11 - phase) * 4 + 2]),
                );
                r = r.wrapping_add(
                    (self.work[p + 6] as i32).wrapping_mul(filter[(11 - phase) * 4 + 1]),
                );
                r = r.wrapping_add((self.work[p + 7] as i32).wrapping_mul(filter[(11 - phase) * 4]));
                out[out_idx] = silk_sat16(silk_shift_round(r, 15)) as i16;
                out_idx += 1;
                index += step;
            }
            in_idx += taken;
            left -= taken;
            if left == 0 {
                break taken;
            }
            self.work.copy_within(2 * taken..2 * taken + 8, 0);
        };
        self.fir.copy_from_slice(&self.work[2 * taken..2 * taken + 8]);
    }

    fn process(&mut self, out: &mut [i16], input: &[i16], count: usize) {
        let fresh = self.input_khz - self.input_delay;
        self.delay_buffer[self.input_delay..self.input_delay + fresh]
            .copy_from_slice(&input[..fresh]);
        let delay_copy = self.delay_buffer;
        self.upsample_block(out, 0, &delay_copy[..self.input_khz]);
        self.upsample_block(out, 48, &input[fresh..fresh + (count - self.input_khz)]);
        self.delay_buffer[..self.input_delay]
            .copy_from_slice(&input[count - self.input_delay..count]);
    }
}

#[derive(Default)]
struct SilkSideInfo {
    signal_type: usize,
    quant_offset_type: usize,
    gains: [usize; 4],
    lsf: [isize; 17],
    lsf_interpolation: usize,
    lag_index: isize,
    contour_index: usize,
    periodicity: usize,
    ltp_index: [usize; 4],
    ltp_scale_index: usize,
    seed: usize,
}

#[derive(Default)]
struct SilkFrameParameters {
    pitch: [usize; 4],
    gains_q16: [i32; 4],
    lpc_q12: [[i32; 16]; 2],
    ltp_q14: [i32; 20],
    ltp_scale_q14: i32,
}

struct SilkChannel {
    prev_gain_q16: i32,
    excitation: [i32; 320],
    lpc_state: [i32; 16],
    output: [i16; 480],
    lag_prev: usize,
    last_gain_index: isize,
    sample_khz: usize,
    api_rate: usize,
    subframes: usize,
    frame_length: usize,
    subframe_length: usize,
    ltp_memory: usize,
    lpc_order: usize,
    prev_lsf: [i32; 16],
    first_frame_after_reset: bool,
    lag_low_icdf: &'static [u8],
    contour_icdf: &'static [u8],
    frames_decoded: usize,
    frames_per_packet: usize,
    ec_prev_signal_type: usize,
    ec_prev_lag_index: isize,
    vad: [bool; 3],
    lbrr_flag: bool,
    lbrr: [bool; 3],
    resampler: SilkResampler,
    codebook: SilkLsfCodebook,
    info: SilkSideInfo,
    loss_count: usize,
    prev_signal_type: usize,

    cng_excitation: [i32; 320],
    cng_lsf: [i32; 16],
    cng_synthesis: [i32; 16],
    cng_gain_q16: i32,
    cng_seed: i32,
    cng_khz: usize,

    plc_pitch_q8: i32,
    plc_ltp_q14: [i32; 5],
    plc_lpc_q12: [i32; 16],
    plc_last_frame_lost: bool,
    plc_seed: i32,
    plc_random_scale_q14: i32,
    plc_concealed_energy: i32,
    plc_concealed_shift: isize,
    plc_prev_ltp_scale_q14: i32,
    plc_prev_gain_q16: [i32; 2],
    plc_khz: usize,
    plc_subframes: usize,
    plc_subframe_length: usize,

    pulses: [i16; 320],
    ltp_state: [i16; 320],
    ltp_state_q15: [i32; 640],
    residual: [i32; 80],
    lpc_work: [i32; 336],
}

impl SilkChannel {
    fn new() -> Self {
        let mut ch = Self {
            prev_gain_q16: 65536,
            excitation: [0; 320],
            lpc_state: [0; 16],
            output: [0; 480],
            lag_prev: 0,
            last_gain_index: 0,
            sample_khz: 0,
            api_rate: 0,
            subframes: 0,
            frame_length: 0,
            subframe_length: 0,
            ltp_memory: 0,
            lpc_order: 0,
            prev_lsf: [0; 16],
            first_frame_after_reset: true,
            lag_low_icdf: tables::SILK_UNIFORM_8,
            contour_icdf: tables::SILK_CONTOUR_WIDE_20,
            frames_decoded: 0,
            frames_per_packet: 0,
            ec_prev_signal_type: 0,
            ec_prev_lag_index: 0,
            vad: [false; 3],
            lbrr_flag: false,
            lbrr: [false; 3],
            resampler: SilkResampler::new(16000),
            codebook: NARROW_CODEBOOK,
            info: SilkSideInfo { lsf_interpolation: 4, ..SilkSideInfo::default() },
            loss_count: 0,
            prev_signal_type: 0,
            cng_excitation: [0; 320],
            cng_lsf: [0; 16],
            cng_synthesis: [0; 16],
            cng_gain_q16: 0,
            cng_seed: 3_176_576,
            cng_khz: 0,
            plc_pitch_q8: 0,
            plc_ltp_q14: [0; 5],
            plc_lpc_q12: [0; 16],
            plc_last_frame_lost: false,
            plc_seed: 0,
            plc_random_scale_q14: 0,
            plc_concealed_energy: 0,
            plc_concealed_shift: 0,
            plc_prev_ltp_scale_q14: 0,
            plc_prev_gain_q16: [65536, 65536],
            plc_khz: 0,
            plc_subframes: 2,
            plc_subframe_length: 20,
            pulses: [0; 320],
            ltp_state: [0; 320],
            ltp_state_q15: [0; 640],
            residual: [0; 80],
            lpc_work: [0; 336],
        };
        ch.reset();
        ch
    }

    fn reset(&mut self) {
        self.prev_gain_q16 = 65536;
        self.excitation.fill(0);
        self.cng_excitation.fill(0);
        self.lpc_state.fill(0);
        self.prev_lsf.fill(0);
        self.cng_lsf.fill(0);
        self.cng_synthesis.fill(0);
        self.plc_lpc_q12.fill(0);
        self.output.fill(0);
        self.lag_prev = 0;
        self.last_gain_index = 0;
        self.sample_khz = 0;
        self.api_rate = 0;
        self.subframes = 0;
        self.frame_length = 0;
        self.subframe_length = 0;
        self.ltp_memory = 0;
        self.lpc_order = 0;
        self.first_frame_after_reset = true;
        self.frames_decoded = 0;
        self.frames_per_packet = 0;
        self.ec_prev_signal_type = 0;
        self.ec_prev_lag_index = 0;
        self.vad = [false; 3];
        self.lbrr_flag = false;
        self.lbrr = [false; 3];
        self.resampler = SilkResampler::new(16000);
        self.info = SilkSideInfo { lsf_interpolation: 4, ..SilkSideInfo::default() };
        self.loss_count = 0;
        self.prev_signal_type = 0;
        self.cng_gain_q16 = 0;
        self.cng_khz = 0;
        self.cng_seed = 3_176_576;
        self.plc_ltp_q14 = [0; 5];
        self.plc_last_frame_lost = false;
        self.plc_seed = 0;
        self.plc_random_scale_q14 = 0;
        self.plc_concealed_energy = 0;
        self.plc_concealed_shift = 0;
        self.plc_prev_ltp_scale_q14 = 0;
        self.plc_khz = 0;
        self.reset_concealment();
    }

    fn reset_concealment(&mut self) {
        self.plc_pitch_q8 = silk_shift_left(self.frame_length as i32, 7);
        self.plc_prev_gain_q16 = [65536, 65536];
        self.plc_subframe_length = 20;
        self.plc_subframes = 2;
    }

    fn reset_comfort_noise(&mut self) {
        let step = silk_div(32767, (self.lpc_order + 1) as i32);
        let mut acc = 0i32;
        for i in 0..self.lpc_order {
            acc += step;
            self.cng_lsf[i] = acc;
        }
        self.cng_gain_q16 = 0;
        self.cng_seed = 3_176_576;
    }

    fn set_rate(&mut self, khz: usize, api: usize) {
        self.subframe_length = 5 * khz;
        let length = self.subframes * self.subframe_length;
        if self.sample_khz != khz || self.api_rate != api {
            self.resampler = SilkResampler::new(khz * 1000);
            self.api_rate = api;
        }
        if self.sample_khz == khz && length == self.frame_length {
            return;
        }
        self.contour_icdf = if khz == 8 {
            if self.subframes == 4 {
                tables::SILK_CONTOUR_NARROW_20
            } else {
                tables::SILK_CONTOUR_NARROW_10
            }
        } else if self.subframes == 4 {
            tables::SILK_CONTOUR_WIDE_20
        } else {
            tables::SILK_CONTOUR_WIDE_10
        };
        if self.sample_khz != khz {
            self.ltp_memory = 20 * khz;
            if khz == 16 {
                self.lpc_order = 16;
                self.codebook = WIDE_CODEBOOK;
                self.lag_low_icdf = tables::SILK_UNIFORM_8;
            } else {
                self.lpc_order = 10;
                self.codebook = NARROW_CODEBOOK;
                self.lag_low_icdf = if khz == 12 {
                    tables::SILK_UNIFORM_6
                } else {
                    tables::SILK_UNIFORM_4
                };
            }
            self.first_frame_after_reset = true;
            self.lag_prev = 100;
            self.last_gain_index = 10;
            self.prev_signal_type = INACTIVE;
            self.output.fill(0);
            self.lpc_state.fill(0);
        }
        self.sample_khz = khz;
        self.frame_length = length;
    }

    fn decode_indices(
        &mut self,
        rd: &mut OpusRangeDecoder<'_>,
        frame: usize,
        redundant: bool,
        cond_coding: usize,
    ) {
        let index = if redundant || self.vad[frame] {
            rd.icdf(tables::SILK_TYPE_OFFSET_VAD, 8) + 2
        } else {
            rd.icdf(tables::SILK_TYPE_OFFSET_NO_VAD, 8)
        };
        self.info.signal_type = index >> 1;
        self.info.quant_offset_type = index & 1;
        if cond_coding == CODE_CONDITIONALLY {
            self.info.gains[0] = rd.icdf(tables::SILK_DELTA_GAIN, 8);
        } else {
            self.info.gains[0] =
                rd.icdf(&tables::SILK_GAIN_MSB[self.info.signal_type * 8..], 8) << 3;
            self.info.gains[0] += rd.icdf(tables::SILK_UNIFORM_8, 8);
        }
        for i in 1..self.subframes {
            self.info.gains[i] = rd.icdf(tables::SILK_DELTA_GAIN, 8);
        }
        let cb = self.codebook;
        let s0 = rd.icdf(&cb.stage1_icdf[(self.info.signal_type >> 1) * 32..], 8);
        self.info.lsf[0] = s0 as isize;
        let (tbls, _) = cb.unpack(s0);
        for (i, &tbl) in tbls.iter().enumerate().take(cb.order) {
            let mut v = rd.icdf(&cb.stage2_icdf[tbl..], 8) as isize;
            if v == 0 {
                v -= rd.icdf(tables::SILK_NLSF_EXTENSION, 8) as isize;
            } else if v == 8 {
                v += rd.icdf(tables::SILK_NLSF_EXTENSION, 8) as isize;
            }
            self.info.lsf[i + 1] = v - 4;
        }
        self.info.lsf_interpolation = if self.subframes == 4 {
            rd.icdf(tables::SILK_INTERPOLATION, 8)
        } else {
            4
        };
        if self.info.signal_type == VOICED {
            let mut absolute = true;
            if cond_coding == CODE_CONDITIONALLY && self.ec_prev_signal_type == VOICED {
                let delta = rd.icdf(tables::SILK_PITCH_DELTA, 8) as isize;
                if delta > 0 {
                    self.info.lag_index =
                        ((self.ec_prev_lag_index + delta - 9) as i16) as isize;
                    absolute = false;
                }
            }
            if absolute {
                self.info.lag_index = (rd.icdf(tables::SILK_PITCH_LAG_HIGH, 8)
                    * (self.sample_khz >> 1)) as isize;
                self.info.lag_index += rd.icdf(self.lag_low_icdf, 8) as isize;
            }
            self.ec_prev_lag_index = self.info.lag_index;
            self.info.contour_index = rd.icdf(self.contour_icdf, 8);
            self.info.periodicity = rd.icdf(tables::SILK_LTP_PERIODICITY, 8);
            let gain_table = match self.info.periodicity {
                0 => tables::SILK_LTP_GAIN_0,
                1 => tables::SILK_LTP_GAIN_1,
                _ => tables::SILK_LTP_GAIN_2,
            };
            for k in 0..self.subframes {
                self.info.ltp_index[k] = rd.icdf(gain_table, 8);
            }
            self.info.ltp_scale_index = if cond_coding == CODE_INDEPENDENTLY {
                rd.icdf(tables::SILK_LTP_SCALE_ICDF, 8)
            } else {
                0
            };
        }
        self.ec_prev_signal_type = self.info.signal_type;
        self.info.seed = rd.icdf(tables::SILK_UNIFORM_4, 8);
    }

    fn shell_split(rd: &mut OpusRangeDecoder<'_>, out: &mut [i16], count: usize, p: usize) {
        if count == 1 {
            out[0] = p as i16;
            return;
        }
        let table = match count {
            2 => tables::SILK_SHELL_0,
            4 => tables::SILK_SHELL_1,
            8 => tables::SILK_SHELL_2,
            _ => tables::SILK_SHELL_3,
        };
        let left = if p > 0 {
            rd.icdf(&table[tables::SILK_SHELL_OFFSETS[p] as usize..], 8)
        } else {
            0
        };
        if count == 2 {
            out[0] = left as i16;
            out[1] = (p - left) as i16;
            return;
        }
        let (first, second) = out.split_at_mut(count / 2);
        Self::shell_split(rd, first, count / 2, left);
        Self::shell_split(rd, second, count / 2, p - left);
    }

    fn decode_pulses(&mut self, rd: &mut OpusRangeDecoder<'_>) {
        let rate = rd.icdf(&tables::SILK_RATE_LEVELS[(self.info.signal_type >> 1) * 9..], 8);
        let mut blocks = self.frame_length >> 4;
        if blocks * 16 < self.frame_length {
            blocks += 1;
        }
        let mut sums = [0usize; 20];
        let mut shifts = [0usize; 20];
        for i in 0..blocks {
            sums[i] = rd.icdf(&tables::SILK_PULSE_COUNTS[rate * 18..], 8);
            while sums[i] == 17 {
                shifts[i] += 1;
                let extra = usize::from(shifts[i] == 10);
                sums[i] = rd.icdf(&tables::SILK_PULSE_COUNTS[9 * 18 + extra..], 8);
            }
        }
        for (i, &sum) in sums.iter().enumerate().take(blocks) {
            if sum > 0 {
                Self::shell_split(rd, &mut self.pulses[16 * i..16 * (i + 1)], 16, sum);
            } else {
                self.pulses[16 * i..16 * (i + 1)].fill(0);
            }
        }
        for i in 0..blocks {
            if shifts[i] == 0 {
                continue;
            }
            for k in 0..16 {
                let mut q = self.pulses[16 * i + k] as i32;
                for _ in 0..shifts[i] {
                    q = (q << 1) + rd.icdf(tables::SILK_LSB_ICDF, 8) as i32;
                }
                self.pulses[16 * i + k] = q as i16;
            }
            sums[i] |= shifts[i] << 5;
        }
        let sign_base = 7 * (self.info.quant_offset_type + (self.info.signal_type << 1));
        let mut icdf = [0u8, 0u8];
        let sign_blocks = (self.frame_length + 8) >> 4;
        for (i, &sum_val) in sums.iter().enumerate().take(sign_blocks) {
            if sum_val == 0 {
                continue;
            }
            icdf[0] = tables::SILK_SIGNS[sign_base + (sum_val & 0x1F).min(6)];
            for j in 0..16 {
                if self.pulses[16 * i + j] > 0 {
                    let s = rd.icdf(&icdf, 8) as i32;
                    let val = self.pulses[16 * i + j] as i32;
                    self.pulses[16 * i + j] = (val * ((s << 1) - 1)) as i16;
                }
            }
        }
    }

    fn dequant_gains(&mut self, conditional: bool) -> [i32; 4] {
        let mut out = [0i32; 4];
        for (k, slot) in out.iter_mut().enumerate().take(self.subframes) {
            if k == 0 && !conditional {
                self.last_gain_index =
                    (self.info.gains[k] as isize).max(self.last_gain_index - 16);
            } else {
                let delta = self.info.gains[k] as isize - 4;
                let threshold = 2 * 36 - 64 + self.last_gain_index;
                self.last_gain_index += if delta > threshold {
                    (delta << 1) - threshold
                } else {
                    delta
                };
            }
            self.last_gain_index = self.last_gain_index.clamp(0, 63);
            *slot = silk_log2_lin(
                (silk_mul_wb(1_907_825, self.last_gain_index as i32) + 2090).min(3967),
            );
        }
        out
    }

    fn decode_lsf(&self) -> [i32; 16] {
        let cb = self.codebook;
        let (_, pred) = cb.unpack(self.info.lsf[0] as usize);
        let order = cb.order;
        let mut residual = [0i32; 16];
        let mut out = 0i32;
        for i in (0..order).rev() {
            let prediction = silk_mul_bb(out, pred[i]) >> 8;
            out = silk_shift_left(self.info.lsf[i + 1] as i32, 10);
            if out > 0 {
                out -= 102;
            } else if out < 0 {
                out += 102;
            }
            out = silk_mla_wb(prediction, out, cb.step_q16);
            residual[i] = (out as i16) as i32;
        }
        let mut lsf = [0i32; 16];
        let base = (self.info.lsf[0] as usize) * order;
        for i in 0..order {
            let v = silk_div(silk_shift_left(residual[i], 14), cb.weights[base + i])
                .wrapping_add(silk_shift_left(cb.stage1[base + i], 7));
            lsf[i] = v.clamp(0, 32767);
        }
        Self::stabilize(&mut lsf, cb.min_spacing, order);
        lsf
    }

    fn stabilize(lsf: &mut [i32; 16], spacing: &[i32], order: usize) {
        for _ in 0..20 {
            let mut min_diff = lsf[0] - spacing[0];
            let mut at = 0usize;
            for i in 1..order {
                let d = lsf[i] - (lsf[i - 1] + spacing[i]);
                if d < min_diff {
                    min_diff = d;
                    at = i;
                }
            }
            let last = 32768 - (lsf[order - 1] + spacing[order]);
            if last < min_diff {
                min_diff = last;
                at = order;
            }
            if min_diff >= 0 {
                return;
            }
            if at == 0 {
                lsf[0] = spacing[0];
            } else if at == order {
                lsf[order - 1] = 32768 - spacing[order];
            } else {
                let mut min_center = 0i32;
                for &sp in &spacing[..at] {
                    min_center += sp;
                }
                min_center += spacing[at] >> 1;
                let mut max_center = 32768i32;
                for k in (at + 1..=order).rev() {
                    max_center -= spacing[k];
                }
                max_center -= spacing[at] >> 1;
                let center = silk_limit(silk_shift_round(lsf[at - 1] + lsf[at], 1), min_center, max_center)
                    as i16 as i32;
                lsf[at - 1] = ((center - (spacing[at] >> 1)) as i16) as i32;
                lsf[at] = ((lsf[at - 1] + spacing[at]) as i16) as i32;
            }
        }
        for i in 1..order {
            let value = lsf[i];
            let mut j = i as isize - 1;
            while j >= 0 && value < lsf[j as usize] {
                lsf[(j + 1) as usize] = lsf[j as usize];
                j -= 1;
            }
            lsf[(j + 1) as usize] = value;
        }
        lsf[0] = lsf[0].max(spacing[0]);
        for i in 1..order {
            lsf[i] = lsf[i].max(silk_sat16(lsf[i - 1] + spacing[i]));
        }
        lsf[order - 1] = lsf[order - 1].min(32768 - spacing[order]);
        for i in (0..order - 1).rev() {
            lsf[i] = lsf[i].min(lsf[i + 1] - spacing[i + 1]);
        }
    }

    fn decode_parameters(&mut self, cond_coding: usize) -> SilkFrameParameters {
        let mut p = SilkFrameParameters {
            gains_q16: self.dequant_gains(cond_coding == CODE_CONDITIONALLY),
            ..SilkFrameParameters::default()
        };
        let lsf = self.decode_lsf();
        p.lpc_q12[1] = lpc_from_lsf(&lsf, self.lpc_order);
        if self.first_frame_after_reset {
            self.info.lsf_interpolation = 4;
        }
        if self.info.lsf_interpolation < 4 {
            let mut lsf0 = [0i32; 16];
            for i in 0..self.lpc_order {
                let d = (self.info.lsf_interpolation as i32).wrapping_mul(lsf[i] - self.prev_lsf[i]);
                lsf0[i] = ((self.prev_lsf[i] + (d >> 2)) as i16) as i32;
            }
            p.lpc_q12[0] = lpc_from_lsf(&lsf0, self.lpc_order);
        } else {
            p.lpc_q12[0] = p.lpc_q12[1];
        }
        self.prev_lsf[..self.lpc_order].copy_from_slice(&lsf[..self.lpc_order]);
        if self.loss_count != 0 {
            lpc_expand(&mut p.lpc_q12[0], self.lpc_order, 63570);
            lpc_expand(&mut p.lpc_q12[1], self.lpc_order, 63570);
        }
        if self.info.signal_type == VOICED {
            let (table, size): (&[i32], usize) = if self.sample_khz == 8 {
                if self.subframes == 4 {
                    (tables::SILK_LAGS_NARROW_20, 11)
                } else {
                    (tables::SILK_LAGS_NARROW_10, 3)
                }
            } else if self.subframes == 4 {
                (tables::SILK_LAGS_WIDE_20, 34)
            } else {
                (tables::SILK_LAGS_WIDE_10, 12)
            };
            let min_lag = (2 * self.sample_khz) as isize;
            let max_lag = (18 * self.sample_khz) as isize;
            let lag = min_lag + self.info.lag_index;
            for k in 0..self.subframes {
                p.pitch[k] = (lag + table[k * size + self.info.contour_index] as isize)
                    .clamp(min_lag, max_lag) as usize;
            }
            let filters = match self.info.periodicity {
                0 => tables::SILK_LTP_FILTERS_0,
                1 => tables::SILK_LTP_FILTERS_1,
                _ => tables::SILK_LTP_FILTERS_2,
            };
            for k in 0..self.subframes {
                for i in 0..5 {
                    p.ltp_q14[k * 5 + i] = filters[self.info.ltp_index[k] * 5 + i] << 7;
                }
            }
            p.ltp_scale_q14 = tables::SILK_LTP_SCALES[self.info.ltp_scale_index];
        } else {
            self.info.periodicity = 0;
        }
        p
    }

    fn synthesize(&mut self, p: &mut SilkFrameParameters, xq: &mut [i16]) {
        let offset = tables::SILK_QUANT_OFFSETS
            [(self.info.signal_type >> 1) * 2 + self.info.quant_offset_type];
        let interpolated = self.info.lsf_interpolation < 4;
        let mut seed = self.info.seed as i32;
        for i in 0..self.frame_length {
            seed = silk_random(seed);
            let pp = self.pulses[i] as i32;
            let mut e = silk_shift_left(pp, 14);
            if e > 0 {
                e -= 80 << 4;
            } else if e < 0 {
                e += 80 << 4;
            }
            e += offset << 4;
            if seed < 0 {
                e = 0i32.wrapping_sub(e);
            }
            self.excitation[i] = e;
            seed = seed.wrapping_add(pp);
        }

        let order = self.lpc_order;
        self.lpc_work[..16].copy_from_slice(&self.lpc_state);
        let mut ltp_index = self.ltp_memory;
        for k in 0..self.subframes {
            let a = p.lpc_q12[k >> 1];
            let mut signal_type = self.info.signal_type;
            let gain_q10 = p.gains_q16[k] >> 6;
            let mut inv_gain_q31 = silk_inverse(p.gains_q16[k], 47);
            let gain_adjust = if p.gains_q16[k] != self.prev_gain_q16 {
                let adj = silk_divide(self.prev_gain_q16, p.gains_q16[k], 16);
                for slot in &mut self.lpc_work[..16] {
                    *slot = silk_mul_ww(adj, *slot);
                }
                adj
            } else {
                1i32 << 16
            };
            self.prev_gain_q16 = p.gains_q16[k];
            if self.loss_count != 0
                && self.prev_signal_type == VOICED
                && self.info.signal_type != VOICED
                && k < 2
            {
                p.ltp_q14[k * 5..k * 5 + 5].fill(0);
                p.ltp_q14[k * 5 + 2] = 4096;
                signal_type = VOICED;
                p.pitch[k] = self.lag_prev;
            }
            let exc_at = k * self.subframe_length;
            let use_res = signal_type == VOICED;
            if use_res {
                let lag = p.pitch[k];
                if k == 0 || (k == 2 && interpolated) {
                    let start = self.ltp_memory as isize - lag as isize - order as isize - 2;
                    if start > 0 {
                        let st = start as usize;
                        if k == 2 {
                            self.output[self.ltp_memory..self.ltp_memory + 2 * self.subframe_length]
                                .copy_from_slice(&xq[..2 * self.subframe_length]);
                        }
                        let in_off = st + k * self.subframe_length;
                        let count = self.ltp_memory - st;
                        lpc_analysis(
                            &mut self.ltp_state[st..],
                            &self.output[in_off..in_off + count],
                            &a,
                            count,
                            order,
                        );
                    }
                    if k == 0 {
                        inv_gain_q31 =
                            silk_shift_left(silk_mul_wb(inv_gain_q31, p.ltp_scale_q14), 2);
                    }
                    for i in 0..(lag + 2) {
                        if ltp_index > i && self.ltp_memory > i {
                            self.ltp_state_q15[ltp_index - i - 1] = silk_mul_wb(
                                inv_gain_q31,
                                self.ltp_state[self.ltp_memory - i - 1] as i32,
                            );
                        }
                    }
                } else if gain_adjust != (1i32 << 16) {
                    for i in 0..(lag + 2) {
                        if ltp_index > i {
                            self.ltp_state_q15[ltp_index - i - 1] =
                                silk_mul_ww(gain_adjust, self.ltp_state_q15[ltp_index - i - 1]);
                        }
                    }
                }
                let b0 = p.ltp_q14[k * 5];
                let b1 = p.ltp_q14[k * 5 + 1];
                let b2 = p.ltp_q14[k * 5 + 2];
                let b3 = p.ltp_q14[k * 5 + 3];
                let b4 = p.ltp_q14[k * 5 + 4];
                for (at, i) in (ltp_index - lag + 2..).zip(0..self.subframe_length) {
                    let mut prediction = 2i32;
                    if at >= 4 {
                        prediction = silk_mla_wb(prediction, self.ltp_state_q15[at], b0);
                        prediction = silk_mla_wb(prediction, self.ltp_state_q15[at - 1], b1);
                        prediction = silk_mla_wb(prediction, self.ltp_state_q15[at - 2], b2);
                        prediction = silk_mla_wb(prediction, self.ltp_state_q15[at - 3], b3);
                        prediction = silk_mla_wb(prediction, self.ltp_state_q15[at - 4], b4);
                    }
                    self.residual[i] =
                        self.excitation[exc_at + i].wrapping_add(silk_shift_left(prediction, 1));
                    self.ltp_state_q15[ltp_index] = silk_shift_left(self.residual[i], 1);
                    ltp_index += 1;
                }
            }
            let out_off = k * self.subframe_length;
            for i in 0..self.subframe_length {
                let mut prediction = (order >> 1) as i32;
                for (j, &aj) in a.iter().enumerate().take(order) {
                    prediction = silk_mla_wb(prediction, self.lpc_work[16 + i - 1 - j], aj);
                }
                let src = if use_res {
                    self.residual[i]
                } else {
                    self.excitation[exc_at + i]
                };
                self.lpc_work[16 + i] = src.saturating_add(silk_shift_left_sat(prediction, 4));
                xq[out_off + i] =
                    silk_sat16(silk_shift_round(silk_mul_ww(self.lpc_work[16 + i], gain_q10), 8))
                        as i16;
            }
            self.lpc_work.copy_within(self.subframe_length..self.subframe_length + 16, 0);
        }
        self.lpc_state.copy_from_slice(&self.lpc_work[..16]);
    }

    fn update_concealment(&mut self, p: &SilkFrameParameters) {
        self.prev_signal_type = self.info.signal_type;
        let mut ltp_gain = 0i32;
        if self.info.signal_type == VOICED {
            let mut j = 0usize;
            while j * self.subframe_length < p.pitch[self.subframes - 1] {
                if j == self.subframes {
                    break;
                }
                let mut gain = 0i32;
                let row = (self.subframes - 1 - j) * 5;
                for i in 0..5 {
                    gain += p.ltp_q14[row + i];
                }
                if gain > ltp_gain {
                    ltp_gain = gain;
                    self.plc_ltp_q14.copy_from_slice(&p.ltp_q14[row..row + 5]);
                    self.plc_pitch_q8 =
                        silk_shift_left(p.pitch[self.subframes - 1 - j] as i32, 8);
                }
                j += 1;
            }
            self.plc_ltp_q14 = [0, 0, ltp_gain, 0, 0];
            if ltp_gain < 11469 {
                let scale = silk_div(silk_shift_left(11469, 10), ltp_gain.max(1));
                for slot in &mut self.plc_ltp_q14 {
                    *slot = ((silk_mul_bb(*slot, scale) >> 10) as i16) as i32;
                }
            } else if ltp_gain > 15565 {
                let scale = silk_div(silk_shift_left(15565, 14), ltp_gain.max(1));
                for slot in &mut self.plc_ltp_q14 {
                    *slot = ((silk_mul_bb(*slot, scale) >> 14) as i16) as i32;
                }
            }
        } else {
            self.plc_pitch_q8 = silk_shift_left(silk_mul_bb(self.sample_khz as i32, 18), 8);
            self.plc_ltp_q14 = [0; 5];
        }
        self.plc_lpc_q12[..self.lpc_order]
            .copy_from_slice(&p.lpc_q12[1][..self.lpc_order]);
        self.plc_prev_ltp_scale_q14 = (p.ltp_scale_q14 as i16) as i32;
        self.plc_prev_gain_q16 = [
            p.gains_q16[self.subframes - 2],
            p.gains_q16[self.subframes - 1],
        ];
        self.plc_subframe_length = self.subframe_length;
        self.plc_subframes = self.subframes;
    }

    fn conceal(&mut self, p: &mut SilkFrameParameters, frame: &mut [i16]) {
        let prev_gain_q10 = [
            self.plc_prev_gain_q16[0] >> 6,
            self.plc_prev_gain_q16[1] >> 6,
        ];
        if self.first_frame_after_reset {
            self.plc_lpc_q12.fill(0);
        }
        let mut scaled = vec![0i16; 2 * self.subframe_length];
        for (k, &pg) in prev_gain_q10.iter().enumerate() {
            for i in 0..self.subframe_length {
                let e = self.excitation[i + (k + self.subframes - 2) * self.subframe_length];
                scaled[k * self.subframe_length + i] =
                    silk_sat16(silk_mul_ww(e, pg) >> 8) as i16;
            }
        }
        let (energy1, shift1) = silk_energy(&scaled[..self.subframe_length]);
        let (energy2, shift2) =
            silk_energy(&scaled[self.subframe_length..2 * self.subframe_length]);
        let random_start = if (energy1 >> shift2) < (energy2 >> shift1) {
            ((self.plc_subframes - 1) * self.plc_subframe_length).saturating_sub(128)
        } else {
            (self.plc_subframes * self.plc_subframe_length).saturating_sub(128)
        };
        let mut b = self.plc_ltp_q14;
        let mut random_scale = self.plc_random_scale_q14;
        let idx_lc = self.loss_count.min(1);
        let harmonic_gain = [32440i32, 31130][idx_lc];
        let mut random_gain = if self.prev_signal_type == VOICED {
            [31130i32, 26214][idx_lc]
        } else {
            [32440i32, 29491][idx_lc]
        };
        lpc_expand(&mut self.plc_lpc_q12, self.lpc_order, 64881);
        let a = self.plc_lpc_q12;
        if self.loss_count == 0 {
            random_scale = 1 << 14;
            if self.prev_signal_type == VOICED {
                for &bv in &b {
                    random_scale -= bv;
                }
                random_scale = (random_scale as i16 as i32).max(3277);
                random_scale =
                    ((silk_mul_bb(random_scale, self.plc_prev_ltp_scale_q14) >> 14) as i16) as i32;
            } else {
                let inv_gain = lpc_inverse_gain(&self.plc_lpc_q12, self.lpc_order);
                let down = inv_gain.clamp((1 << 30) >> 8, (1 << 30) >> 3);
                let down = silk_shift_left(down, 3);
                random_gain = silk_mul_wb(down, random_gain) >> 14;
            }
        }
        let mut seed = self.plc_seed;
        let mut lag = silk_shift_round(self.plc_pitch_q8, 8) as usize;
        let mut ltp_index = self.ltp_memory;
        let mut s_ltp_q14 = vec![0i32; self.ltp_memory + self.frame_length];
        let mut whitened = vec![0i16; self.ltp_memory];
        let start = self.ltp_memory as isize - lag as isize - self.lpc_order as isize - 2;
        if start > 0 {
            let st = start as usize;
            let count = self.ltp_memory - st;
            lpc_analysis(
                &mut whitened[st..],
                &self.output[st..st + count],
                &a,
                count,
                self.lpc_order,
            );
        }
        let mut inv_gain_q30 = silk_inverse(self.plc_prev_gain_q16[1], 46);
        inv_gain_q30 = inv_gain_q30.min(i32::MAX >> 1);
        if start + (self.lpc_order as isize) < self.ltp_memory as isize {
            let from = (start + self.lpc_order as isize).max(0) as usize;
            for i in from..self.ltp_memory {
                s_ltp_q14[i] = silk_mul_wb(inv_gain_q30, whitened[i] as i32);
            }
        }
        for _ in 0..self.subframes {
            for at in (ltp_index - lag + 2..).take(self.subframe_length) {
                let mut prediction = 2i32;
                if at >= 4 {
                    prediction = silk_mla_wb(prediction, s_ltp_q14[at], b[0]);
                    prediction = silk_mla_wb(prediction, s_ltp_q14[at - 1], b[1]);
                    prediction = silk_mla_wb(prediction, s_ltp_q14[at - 2], b[2]);
                    prediction = silk_mla_wb(prediction, s_ltp_q14[at - 3], b[3]);
                    prediction = silk_mla_wb(prediction, s_ltp_q14[at - 4], b[4]);
                }
                seed = silk_random(seed);
                let index = ((seed >> 25) & 127) as usize;
                s_ltp_q14[ltp_index] = silk_shift_left(
                    silk_mla_wb(prediction, self.excitation[random_start + index], random_scale),
                    2,
                );
                ltp_index += 1;
            }
            for slot in &mut b {
                *slot = ((silk_mul_bb(harmonic_gain, *slot) >> 15) as i16) as i32;
            }
            random_scale = ((silk_mul_bb(random_scale, random_gain) >> 15) as i16) as i32;
            self.plc_pitch_q8 = silk_mla_wb(self.plc_pitch_q8, self.plc_pitch_q8, 655);
            self.plc_pitch_q8 = self
                .plc_pitch_q8
                .min(silk_shift_left(silk_mul_bb(18, self.sample_khz as i32), 8));
            lag = silk_shift_round(self.plc_pitch_q8, 8) as usize;
        }
        let base = self.ltp_memory - 16;
        s_ltp_q14[base..base + 16].copy_from_slice(&self.lpc_state);
        for i in 0..self.frame_length {
            let mut prediction = (self.lpc_order >> 1) as i32;
            for j in 0..self.lpc_order {
                prediction = silk_mla_wb(prediction, s_ltp_q14[base + 16 + i - j - 1], a[j]);
            }
            s_ltp_q14[base + 16 + i] =
                s_ltp_q14[base + 16 + i].saturating_add(silk_shift_left_sat(prediction, 4));
            frame[i] = silk_sat16(silk_shift_round(
                silk_mul_ww(s_ltp_q14[base + 16 + i], prev_gain_q10[1]),
                8,
            )) as i16;
        }
        self.lpc_state
            .copy_from_slice(&s_ltp_q14[base + self.frame_length..base + self.frame_length + 16]);
        self.plc_seed = seed;
        self.plc_random_scale_q14 = random_scale;
        self.plc_ltp_q14 = b;
        p.pitch = [lag; 4];
    }

    fn comfort_noise(&mut self, p: &SilkFrameParameters, frame: &mut [i16], length: usize) {
        if self.sample_khz != self.cng_khz {
            self.reset_comfort_noise();
            self.cng_khz = self.sample_khz;
        }
        if self.loss_count == 0 && self.prev_signal_type == INACTIVE {
            for i in 0..self.lpc_order {
                self.cng_lsf[i] = (self.cng_lsf[i]
                    .wrapping_add(silk_mul_wb(self.prev_lsf[i] - self.cng_lsf[i], 16348))
                    as i16) as i32;
            }
            let mut max_gain = 0i32;
            let mut loudest = 0usize;
            for i in 0..self.subframes {
                if p.gains_q16[i] > max_gain {
                    max_gain = p.gains_q16[i];
                    loudest = i;
                }
            }
            let move_len = (self.subframes - 1) * self.subframe_length;
            self.cng_excitation
                .copy_within(0..move_len, self.subframe_length);
            self.cng_excitation[..self.subframe_length].copy_from_slice(
                &self.excitation
                    [loudest * self.subframe_length..(loudest + 1) * self.subframe_length],
            );
            for i in 0..self.subframes {
                self.cng_gain_q16 = self.cng_gain_q16.wrapping_add(silk_mul_wb(
                    p.gains_q16[i].wrapping_sub(self.cng_gain_q16),
                    4634,
                ));
                if silk_mul_ww(self.cng_gain_q16, 46396) > p.gains_q16[i] {
                    self.cng_gain_q16 = p.gains_q16[i];
                }
            }
        }
        if self.loss_count != 0 {
            let mut gain_q16 = silk_mul_ww(self.plc_random_scale_q14, self.plc_prev_gain_q16[1]);
            if gain_q16 >= (1 << 21) || self.cng_gain_q16 > (1 << 23) {
                gain_q16 = silk_mul_tt(gain_q16, gain_q16);
                gain_q16 = silk_mul_tt(self.cng_gain_q16, self.cng_gain_q16)
                    .wrapping_sub(silk_shift_left(gain_q16, 5));
                gain_q16 = silk_shift_left(silk_sqrt_approx(gain_q16), 16);
            } else {
                gain_q16 = silk_mul_ww(gain_q16, gain_q16);
                gain_q16 = silk_mul_ww(self.cng_gain_q16, self.cng_gain_q16)
                    .wrapping_sub(silk_shift_left(gain_q16, 5));
                gain_q16 = silk_shift_left(silk_sqrt_approx(gain_q16), 8);
            }
            let gain_q10 = gain_q16 >> 6;
            let mut signal = vec![0i32; length + 16];
            let mut mask = 255usize;
            while mask > length {
                mask >>= 1;
            }
            let mut seed = self.cng_seed;
            for i in 0..length {
                seed = silk_random(seed);
                signal[16 + i] = self.cng_excitation[((seed >> 24) as usize) & mask];
            }
            self.cng_seed = seed;
            let a = lpc_from_lsf(&self.cng_lsf, self.lpc_order);
            signal[..16].copy_from_slice(&self.cng_synthesis);
            for i in 0..length {
                let mut prediction = (self.lpc_order >> 1) as i32;
                for j in 0..self.lpc_order {
                    prediction = silk_mla_wb(prediction, signal[16 + i - j - 1], a[j]);
                }
                signal[16 + i] = signal[16 + i].saturating_add(silk_shift_left_sat(prediction, 4));
                let noise = silk_sat16(silk_shift_round(silk_mul_ww(signal[16 + i], gain_q10), 8));
                frame[i] = silk_sat16(frame[i] as i32 + noise) as i16;
            }
            self.cng_synthesis.copy_from_slice(&signal[length..length + 16]);
        } else {
            self.cng_synthesis[..self.lpc_order].fill(0);
        }
    }

    fn glue(&mut self, frame: &mut [i16], length: usize) {
        if self.loss_count != 0 {
            let (e, s) = silk_energy(&frame[..length]);
            self.plc_concealed_energy = e;
            self.plc_concealed_shift = s;
            self.plc_last_frame_lost = true;
            return;
        }
        if self.plc_last_frame_lost {
            let (mut energy, shift) = silk_energy(&frame[..length]);
            if shift > self.plc_concealed_shift {
                self.plc_concealed_energy >>= (shift - self.plc_concealed_shift) as usize;
            } else if shift < self.plc_concealed_shift {
                energy >>= (self.plc_concealed_shift - shift) as usize;
            }
            if energy > self.plc_concealed_energy {
                let lz = silk_clz(self.plc_concealed_energy) - 1;
                self.plc_concealed_energy =
                    silk_shift_left(self.plc_concealed_energy, lz.max(0) as usize);
                energy >>= (24 - lz).max(0) as usize;
                let fraction = silk_div(self.plc_concealed_energy, energy.max(1));
                let mut gain = silk_shift_left(silk_sqrt_approx(fraction), 4);
                let slope = silk_shift_left(silk_div((1 << 16) - gain, length as i32), 2);
                for slot in &mut frame[..length] {
                    *slot = silk_mul_wb(gain, *slot as i32) as i16;
                    gain = gain.wrapping_add(slope);
                    if gain > (1 << 16) {
                        break;
                    }
                }
            }
        }
        self.plc_last_frame_lost = false;
    }

    fn decode_frame(
        &mut self,
        rd: &mut OpusRangeDecoder<'_>,
        out: &mut [i16],
        lost: bool,
        cond_coding: usize,
    ) -> usize {
        let length = self.frame_length;
        let mut p = SilkFrameParameters::default();
        if self.plc_khz != self.sample_khz {
            self.reset_concealment();
            self.plc_khz = self.sample_khz;
        }
        if !lost {
            self.decode_indices(rd, self.frames_decoded, false, cond_coding);
            self.decode_pulses(rd);
            p = self.decode_parameters(cond_coding);
            self.synthesize(&mut p, out);
            self.shift_output(out);
            self.update_concealment(&p);
            self.loss_count = 0;
            self.prev_signal_type = self.info.signal_type;
            self.first_frame_after_reset = false;
        } else {
            self.conceal(&mut p, out);
            self.loss_count += 1;
            self.shift_output(out);
        }
        self.comfort_noise(&p, out, length);
        self.glue(out, length);
        self.lag_prev = p.pitch[self.subframes - 1];
        length
    }

    fn shift_output(&mut self, frame: &[i16]) {
        let keep = self.ltp_memory - self.frame_length;
        self.output
            .copy_within(self.frame_length..self.frame_length + keep, 0);
        self.output[keep..keep + self.frame_length]
            .copy_from_slice(&frame[..self.frame_length]);
    }

    fn skip_redundant(&mut self, rd: &mut OpusRangeDecoder<'_>, frame: usize, cond_coding: usize) {
        self.decode_indices(rd, frame, true, cond_coding);
        self.decode_pulses(rd);
    }
}

pub struct OpusSilkDecoder {
    channel: [SilkChannel; 2],
    pred_prev_q13: [i32; 2],
    mid: [i16; 2],
    side: [i16; 2],
    api_channels: usize,
    internal_channels: usize,
    prev_decode_only_middle: bool,
    work: [Vec<i16>; 2],
    upsampled: [i16; 960],
}

impl OpusSilkDecoder {
    pub fn new() -> Self {
        Self {
            channel: [SilkChannel::new(), SilkChannel::new()],
            pred_prev_q13: [0; 2],
            mid: [0; 2],
            side: [0; 2],
            api_channels: 0,
            internal_channels: 0,
            prev_decode_only_middle: false,
            work: [vec![0; 322], vec![0; 322]],
            upsampled: [0; 960],
        }
    }

    pub fn reset(&mut self) {
        self.channel[0].reset();
        self.channel[1].reset();
        self.pred_prev_q13 = [0; 2];
        self.mid = [0; 2];
        self.side = [0; 2];
        self.api_channels = 0;
        self.internal_channels = 0;
        self.prev_decode_only_middle = false;
    }

    fn decode_stereo_prediction(&self, rd: &mut OpusRangeDecoder<'_>) -> [i32; 2] {
        let n = rd.icdf(tables::SILK_STEREO_JOINT, 8);
        let mut ix = [[0usize, 0, n / 5], [0usize, 0, n - 5 * (n / 5)]];
        for row in &mut ix {
            row[0] = rd.icdf(tables::SILK_UNIFORM_3, 8);
            row[1] = rd.icdf(tables::SILK_UNIFORM_5, 8);
        }
        let mut pred = [0i32; 2];
        for (k, row) in ix.iter_mut().enumerate() {
            row[0] += 3 * row[2];
            let low = tables::SILK_STEREO_QUANT[row[0]];
            let step = silk_mul_wb(tables::SILK_STEREO_QUANT[row[0] + 1] - low, 6554);
            pred[k] = silk_mla_bb(low, step, (2 * row[1] + 1) as i32);
        }
        pred[0] -= pred[1];
        pred
    }

    fn unmix(&mut self, pred: [i32; 2], khz: usize, length: usize) {
        self.work[0][0] = self.mid[0];
        self.work[0][1] = self.mid[1];
        self.work[1][0] = self.side[0];
        self.work[1][1] = self.side[1];
        self.mid = [self.work[0][length], self.work[0][length + 1]];
        self.side = [self.work[1][length], self.work[1][length + 1]];
        let mut p0 = self.pred_prev_q13[0];
        let mut p1 = self.pred_prev_q13[1];
        let interpolation = 8 * khz;
        let denominator = silk_div(1 << 16, interpolation as i32);
        let d0 = silk_shift_round(silk_mul_bb(pred[0] - self.pred_prev_q13[0], denominator), 16);
        let d1 = silk_shift_round(silk_mul_bb(pred[1] - self.pred_prev_q13[1], denominator), 16);
        for n in 0..length {
            if n < interpolation {
                p0 = p0.wrapping_add(d0);
                p1 = p1.wrapping_add(d1);
            } else if n == interpolation {
                p0 = pred[0];
                p1 = pred[1];
            }
            let x0 = self.work[0][n] as i32;
            let x1 = self.work[0][n + 1] as i32;
            let x2 = self.work[0][n + 2] as i32;
            let mut sum = silk_shift_left(x0.wrapping_add(x2).wrapping_add(silk_shift_left(x1, 1)), 9);
            sum = silk_mla_wb(silk_shift_left(self.work[1][n + 1] as i32, 8), sum, p0);
            sum = silk_mla_wb(sum, silk_shift_left(x1, 11), p1);
            self.work[1][n + 1] = silk_sat16(silk_shift_round(sum, 8)) as i16;
        }
        self.pred_prev_q13 = [(pred[0] as i16) as i32, (pred[1] as i16) as i32];
        for n in 0..length {
            let m = self.work[0][n + 1] as i32;
            let s = self.work[1][n + 1] as i32;
            self.work[0][n + 1] = silk_sat16(m + s) as i16;
            self.work[1][n + 1] = silk_sat16(m - s) as i16;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn decode(
        &mut self,
        rd: &mut OpusRangeDecoder<'_>,
        out_channels: usize,
        stream_channels: usize,
        internal_rate: usize,
        payload_ms: usize,
        lost: bool,
        first_frame: bool,
        out: &mut [i16],
    ) -> usize {
        if first_frame {
            for n in 0..stream_channels {
                self.channel[n].frames_decoded = 0;
            }
        }
        if stream_channels > self.internal_channels {
            self.channel[1].reset();
        }
        let stereo_to_mono = stream_channels == 1
            && self.internal_channels == 2
            && internal_rate == 1000 * self.channel[0].sample_khz;
        if self.channel[0].frames_decoded == 0 {
            for n in 0..stream_channels {
                let (fpp, sf) = match payload_ms {
                    20 => (1, 4),
                    40 => (2, 4),
                    60 => (3, 4),
                    _ => (1, 2),
                };
                self.channel[n].frames_per_packet = fpp;
                self.channel[n].subframes = sf;
                self.channel[n].set_rate((internal_rate >> 10) + 1, 48000);
            }
        }
        if out_channels == 2
            && stream_channels == 2
            && (self.api_channels == 1 || self.internal_channels == 1)
        {
            self.pred_prev_q13 = [0, 0];
            self.side = [0, 0];
            self.channel[1].resampler = self.channel[0].resampler.clone();
        }
        self.api_channels = out_channels;
        self.internal_channels = stream_channels;

        if !lost && self.channel[0].frames_decoded == 0 {
            for n in 0..stream_channels {
                let fpp = self.channel[n].frames_per_packet;
                for i in 0..fpp {
                    self.channel[n].vad[i] = rd.bit(1);
                }
                self.channel[n].lbrr_flag = rd.bit(1);
            }
            for n in 0..stream_channels {
                self.channel[n].lbrr = [false; 3];
                if !self.channel[n].lbrr_flag {
                    continue;
                }
                if self.channel[n].frames_per_packet == 1 {
                    self.channel[n].lbrr[0] = true;
                } else {
                    let table = if self.channel[n].frames_per_packet == 2 {
                        tables::SILK_LBRR_FLAGS_2
                    } else {
                        tables::SILK_LBRR_FLAGS_3
                    };
                    let symbol = rd.icdf(table, 8) + 1;
                    for i in 0..self.channel[n].frames_per_packet {
                        self.channel[n].lbrr[i] = ((symbol >> i) & 1) != 0;
                    }
                }
            }
            for i in 0..self.channel[0].frames_per_packet {
                for n in 0..stream_channels {
                    if !self.channel[n].lbrr[i] {
                        continue;
                    }
                    if stream_channels == 2 && n == 0 {
                        let _ = self.decode_stereo_prediction(rd);
                        if !self.channel[1].lbrr[i] {
                            let _ = rd.icdf(tables::SILK_STEREO_MID_ONLY, 8);
                        }
                    }
                    let cond = if i > 0 && self.channel[n].lbrr[i - 1] {
                        CODE_CONDITIONALLY
                    } else {
                        CODE_INDEPENDENTLY
                    };
                    self.channel[n].skip_redundant(rd, i, cond);
                }
            }
        }

        let mut pred = [0i32; 2];
        let mut decode_only_middle = false;
        if stream_channels == 2 {
            if !lost {
                pred = self.decode_stereo_prediction(rd);
                let fd = self.channel[0].frames_decoded;
                if !self.channel[1].vad[fd] {
                    decode_only_middle = rd.icdf(tables::SILK_STEREO_MID_ONLY, 8) != 0;
                }
            } else {
                pred = self.pred_prev_q13;
            }
        }
        if stream_channels == 2 && !decode_only_middle && self.prev_decode_only_middle {
            let c = &mut self.channel[1];
            c.output.fill(0);
            c.lpc_state.fill(0);
            c.lag_prev = 100;
            c.last_gain_index = 10;
            c.prev_signal_type = INACTIVE;
            c.first_frame_after_reset = true;
        }
        let has_side = if lost {
            !self.prev_decode_only_middle
        } else {
            !decode_only_middle
        };
        let mut decoded = 0usize;
        for n in 0..stream_channels {
            if n == 0 || has_side {
                let frame_index = self.channel[0].frames_decoded as isize - n as isize;
                let cond = if frame_index <= 0 {
                    CODE_INDEPENDENTLY
                } else if n > 0 && self.prev_decode_only_middle {
                    CODE_INDEPENDENTLY_NO_LTP_SCALING
                } else {
                    CODE_CONDITIONALLY
                };
                decoded = self.channel[n].decode_frame(rd, &mut self.work[n][2..], lost, cond);
            } else {
                self.work[n][2..2 + decoded].fill(0);
            }
            self.channel[n].frames_decoded += 1;
        }

        if out_channels == 2 && stream_channels == 2 {
            self.unmix(pred, self.channel[0].sample_khz, decoded);
        } else {
            self.work[0][0] = self.mid[0];
            self.work[0][1] = self.mid[1];
            self.mid = [self.work[0][decoded], self.work[0][decoded + 1]];
        }
        let produced = decoded * 48 / self.channel[0].sample_khz;
        for n in 0..out_channels.min(stream_channels) {
            self.channel[n]
                .resampler
                .process(&mut self.upsampled, &self.work[n][1..], decoded);
            if out_channels == 2 {
                for i in 0..produced {
                    out[n + 2 * i] = self.upsampled[i];
                }
            } else {
                out[..produced].copy_from_slice(&self.upsampled[..produced]);
            }
        }
        if out_channels == 2 && stream_channels == 1 {
            if stereo_to_mono {
                self.channel[1]
                    .resampler
                    .process(&mut self.upsampled, &self.work[0][1..], decoded);
                for i in 0..produced {
                    out[1 + 2 * i] = self.upsampled[i];
                }
            } else {
                for i in 0..produced {
                    out[1 + 2 * i] = out[2 * i];
                }
            }
        }
        if lost {
            for n in 0..self.internal_channels {
                self.channel[n].last_gain_index = 10;
            }
        } else {
            self.prev_decode_only_middle = decode_only_middle;
        }
        produced
    }
}

impl Default for OpusSilkDecoder {
    fn default() -> Self {
        Self::new()
    }
}
