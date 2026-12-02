//! WMA 9 Voice (0x000A) CELP speech software decoder.

use std::f64::consts::{LN_10, PI};

use super::format::{WmaCodec, WmaFormat};
use super::tables;
use crate::decoders::audio::bits::{BitReservoir, MsbBits, Vlc};
use crate::decoders::audio::speakers;
use crate::decoders::audio::AudioDecoder;

const FRAME_SIZE: usize = 160;
const HALF_FRAME: usize = 80;
const SUPERFRAME_SIZE: usize = 480;
const MAX_LSPS: usize = 16;
const MAX_HISTORY: usize = 416;
const CACHE_BYTES: usize = 256;
const DFT_SIZE: usize = 128;
const BINS: usize = DFT_SIZE / 2 + 1;
/// Taps of the postfilter's spectral shaping filter: what a 128-point circular convolution of a
/// half-frame holds without wrapping. Its ringing past the half-frame is added to the next one.
const SHAPING_TAPS: usize = DFT_SIZE - 1 - HALF_FRAME;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Adaptive {
    None,
    PerFrame,
    PerBlock,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Fixed {
    Silence = 0,
    Hardcoded = 1,
    WindowPulses = 2,
    PulseTracks = 3,
}

#[derive(Clone, Copy)]
struct FrameType {
    blocks: usize,
    log2_blocks: usize,
    adaptive: Adaptive,
    fixed: Fixed,
    pairs: usize,
}

const FRAME_TYPES: [FrameType; 17] = [
    FrameType { blocks: 1, log2_blocks: 0, adaptive: Adaptive::None, fixed: Fixed::Silence, pairs: 0 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::None, fixed: Fixed::Hardcoded, pairs: 0 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerFrame, fixed: Fixed::WindowPulses, pairs: 0 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerFrame, fixed: Fixed::PulseTracks, pairs: 2 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerFrame, fixed: Fixed::PulseTracks, pairs: 5 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerFrame, fixed: Fixed::PulseTracks, pairs: 0 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerFrame, fixed: Fixed::PulseTracks, pairs: 2 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerFrame, fixed: Fixed::PulseTracks, pairs: 5 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 0 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 2 },
    FrameType { blocks: 2, log2_blocks: 1, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 5 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 0 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 2 },
    FrameType { blocks: 4, log2_blocks: 2, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 5 },
    FrameType { blocks: 8, log2_blocks: 3, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 0 },
    FrameType { blocks: 8, log2_blocks: 3, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 2 },
    FrameType { blocks: 8, log2_blocks: 3, adaptive: Adaptive::PerBlock, fixed: Fixed::PulseTracks, pairs: 5 },
];

const FRAME_CODE_LENGTHS: [u8; 22] = [
    2, 2, 2, 4, 4, 4, 6, 6, 6, 8, 8, 8, 10, 10, 10, 12, 12, 12, 14, 14, 14, 14,
];

struct LspQuantizer {
    table: &'static [u8],
    count: usize,
    widths: &'static [usize],
    scale: &'static [f64],
    base_pi: &'static [f64],
    first_stage: usize,
}

const LSP10_INDEPENDENT: LspQuantizer = LspQuantizer {
    table: tables::WMAVOICE_LSP_10_INDEPENDENT,
    count: 10,
    widths: &[8, 6, 5, 5],
    scale: tables::WMAVOICE_LSP_10_INDEPENDENT_SCALE,
    base_pi: tables::WMAVOICE_LSP_10_INDEPENDENT_BASE,
    first_stage: 0,
};

const LSP16_INDEPENDENT: [LspQuantizer; 3] = [
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_INDEPENDENT_1,
        count: 5,
        widths: &[8, 6],
        scale: tables::WMAVOICE_LSP_16_INDEPENDENT_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_INDEPENDENT_BASE,
        first_stage: 0,
    },
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_INDEPENDENT_2,
        count: 5,
        widths: &[7, 6],
        scale: tables::WMAVOICE_LSP_16_INDEPENDENT_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_INDEPENDENT_BASE,
        first_stage: 2,
    },
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_INDEPENDENT_3,
        count: 6,
        widths: &[7],
        scale: tables::WMAVOICE_LSP_16_INDEPENDENT_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_INDEPENDENT_BASE,
        first_stage: 4,
    },
];

const LSP10_RESIDUAL: LspQuantizer = LspQuantizer {
    table: tables::WMAVOICE_LSP_10_RESIDUAL,
    count: 20,
    widths: &[7, 6, 6],
    scale: tables::WMAVOICE_LSP_10_RESIDUAL_SCALE,
    base_pi: tables::WMAVOICE_LSP_10_RESIDUAL_BASE,
    first_stage: 0,
};

const LSP16_RESIDUAL: [LspQuantizer; 3] = [
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_RESIDUAL_1,
        count: 10,
        widths: &[7],
        scale: tables::WMAVOICE_LSP_16_RESIDUAL_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_RESIDUAL_BASE,
        first_stage: 0,
    },
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_RESIDUAL_2,
        count: 10,
        widths: &[7],
        scale: tables::WMAVOICE_LSP_16_RESIDUAL_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_RESIDUAL_BASE,
        first_stage: 1,
    },
    LspQuantizer {
        table: tables::WMAVOICE_LSP_16_RESIDUAL_3,
        count: 12,
        widths: &[7],
        scale: tables::WMAVOICE_LSP_16_RESIDUAL_SCALE,
        base_pi: tables::WMAVOICE_LSP_16_RESIDUAL_BASE,
        first_stage: 2,
    },
];

pub struct WmaVoiceDecoder {
    sample_rate: f64,
    speakers: [u32; 1],
    block_align: usize,
    spillover_bits: usize,
    lsp_count: usize,
    lsp_second_interp: bool,
    mean_lsf: &'static [f64],
    postfilter_on: bool,
    tilt_correction: bool,
    dc_removal: bool,
    symbol_types: [isize; 25],
    frame_type_vlc: Vlc,
    min_pitch: usize,
    max_pitch: usize,
    pitch_bits: usize,
    history_length: usize,
    block_pitch_steps: (usize, usize, usize, usize),
    block_pitch_bits: usize,
    block_pitch_range: usize,
    block_delta_bits: usize,
    block_delta_half_range: usize,

    has_residual_lsps: bool,
    cache: BitReservoir,

    last_pitch: isize,
    last_adaptive: Adaptive,
    pitch_slope: isize,
    silence_gain: f32,
    frame_counter: usize,
    gain_errors: [f32; 6],
    block_pitch: [usize; 8],

    window_wide_index: bool,
    window_range: isize,
    window_pulse_count: [isize; 2],
    window_first_pulse: [isize; 2],
    window_next_pulse: isize,
    window_mask: [u16; 9],

    pulse_x: [isize; 10],
    pulse_y: [f32; 10],
    pulse_count: usize,
    pulse_no_repeat: u32,

    prev_lsps: [f64; MAX_LSPS],
    frame_lsps: [[f64; MAX_LSPS]; 3],
    residual_a: [f64; 2 * MAX_LSPS],
    residual_b: [f64; 2 * MAX_LSPS],
    lsp_scratch: [f64; MAX_LSPS],
    poly_p: [f64; MAX_LSPS / 2 + 1],
    poly_q: [f64; MAX_LSPS / 2 + 1],
    lpcs: [f32; MAX_LSPS],

    excitation: Vec<f32>,
    synth: Vec<f32>,
    pulses: [f32; HALF_FRAME],
    superframe: [f32; SUPERFRAME_SIZE],

    denoise_power: Vec<f32>,
    cos_table: Vec<f32>,
    sin_table: Vec<f32>,
    dct_matrix: Vec<f32>,
    dst_matrix: Vec<f32>,
    noise_divisors: [(u32, u32); 9],

    gain_memory: f32,
    dc_memory: (f32, f32),
    denoise_ringing: bool,
    residual: Vec<f32>,
    smoothed: [f32; HALF_FRAME],
    resynth: Vec<f32>,
    denoise_tail: [f32; SHAPING_TAPS],
    tilted_lpcs: [f32; DFT_SIZE],
    filter_taps: [f32; DFT_SIZE],
    spec_re: [f32; BINS],
    spec_im: [f32; BINS],
    tap_re: [f32; BINS],
    tap_im: [f32; BINS],
    levels: [f32; BINS],
    gains: [f32; BINS],
    angles: [f32; BINS],
    cepstrum: [f32; BINS],
    phases: [f32; BINS],

    dft_cos: [f32; DFT_SIZE],
    dft_sin: [f32; DFT_SIZE],

    pcm: Vec<f32>,
}

impl WmaVoiceDecoder {
    pub fn new(f: &WmaFormat) -> Option<Self> {
        if f.codec != WmaCodec::Voice
            || f.extra.len() < 46
            || f.block_align == 0
            || f.block_align > (1usize << 22)
            || f.sample_rate == 0
            || f.sample_rate >= (i32::MAX as usize) / (256 * 37)
        {
            return None;
        }
        let flags = f.extra32(18)? as usize;
        let spillover_bits = 3 + ceil_log2(f.block_align);

        let postfilter_on = (flags & 0x1) != 0;
        let strength = (flags >> 2) & 0xF;
        if strength >= 12 {
            return None;
        }
        let tilt_correction = (flags & 0x40) != 0;
        let dc_removal = ((flags >> 7) & 0xF) > 8;
        let lsp_second_interp = (flags & 0x2000) != 0;
        let second_mean = if (flags & 0x4000) != 0 { 1 } else { 0 };
        let lsp_count = if (flags & 0x1000) != 0 { 16 } else { 10 };
        let mean_lsf = if lsp_count == 16 {
            tables::WMAVOICE_MEAN_LSF_16[second_mean]
        } else {
            tables::WMAVOICE_MEAN_LSF_10[second_mean]
        };

        let mut symbol_types = [-1isize; 25];
        let mut group_fill = [0usize; 8];
        let mut bits = MsbBits::new(&f.extra[22..]);
        for t in 0..17isize {
            let group = bits.int(3);
            if group_fill[group] > 3 {
                return None;
            }
            symbol_types[group * 3 + group_fill[group]] = t;
            group_fill[group] += 1;
        }
        let syms: Vec<i32> = (0..22).collect();
        let frame_type_vlc = Vlc::from_lengths_in_order(&FRAME_CODE_LENGTHS, &syms, 0, 7);

        let rate = f.sample_rate;
        let min_pitch = ((rate << 8) / 400 + 50) >> 8;
        let max_pitch = ((rate << 8) * 37 / 2000 + 50) >> 8;
        let range = max_pitch.saturating_sub(min_pitch);
        if range == 0 || min_pitch < 1 || max_pitch + 8 > MAX_HISTORY {
            return None;
        }
        let pitch_bits = ceil_log2(range);
        let history_length = max_pitch + 8;
        let s1 = (range * 25) >> 6;
        let s2 = (range * 44) >> 6;
        let s3 = max_pitch - 1;
        let block_pitch_steps = (min_pitch, s1, s2, s3);
        let block_delta_half_range = (range >> 3) & !0xFusize;
        let block_delta_bits = 1 + ceil_log2(block_delta_half_range);
        if s1 < 2 * min_pitch || s2 < s1 || s3 + 1 < s2 {
            return None;
        }
        let block_pitch_range = s2 + s3 + 1 + 2 * (s1 - 2 * min_pitch);
        let block_pitch_bits = ceil_log2(block_pitch_range);
        if block_delta_half_range == 0 || block_pitch_range < 2 * block_delta_half_range {
            return None;
        }

        let exponent = 0.025 * (strength + 1) as f64;
        let denoise_power: Vec<f32> = (0..64)
            .map(|i| (((i as f64 + 6.9) / 64.0).powf(exponent)) as f32)
            .collect();
        let cos_table: Vec<f32> = (0..511)
            .map(|i| ((255.5 - (i as isize - 255).abs() as f64) * PI / 512.0).sin() as f32)
            .collect();
        let sin_table: Vec<f32> = (0..511)
            .map(|i| {
                let k = i as isize - 255;
                let value = (((k.abs() as f64) + 0.5) * PI / 512.0).sin() as f32;
                if k < 0 { -value } else { value }
            })
            .collect();

        let (dct_matrix, dst_matrix) = if postfilter_on {
            (Self::cosine_matrix(), Self::sine_matrix())
        } else {
            (Vec::new(), Vec::new())
        };

        let noise_divisors: [(u32, u32); 9] = std::array::from_fn(|k| {
            let d = (5 * k + 6) as u64;
            let reciprocal = (1u64 << 32).div_ceil(d);
            ((49995 / d) as u32, ((49995 % d).wrapping_mul(reciprocal)) as u32)
        });

        let mut dft_cos = [0.0f32; DFT_SIZE];
        let mut dft_sin = [0.0f32; DFT_SIZE];
        for n in 0..DFT_SIZE {
            let angle = 2.0 * PI * n as f64 / DFT_SIZE as f64;
            dft_cos[n] = angle.cos() as f32;
            dft_sin[n] = angle.sin() as f32;
        }

        let mut dec = Self {
            sample_rate: f.sample_rate as f64,
            speakers: [speakers::speaker::CENTER],
            block_align: f.block_align,
            spillover_bits,
            lsp_count,
            lsp_second_interp,
            mean_lsf,
            postfilter_on,
            tilt_correction,
            dc_removal,
            symbol_types,
            frame_type_vlc,
            min_pitch,
            max_pitch,
            pitch_bits,
            history_length,
            block_pitch_steps,
            block_pitch_bits,
            block_pitch_range,
            block_delta_bits,
            block_delta_half_range,
            has_residual_lsps: false,
            cache: BitReservoir::new(CACHE_BYTES),
            last_pitch: 40,
            last_adaptive: Adaptive::None,
            pitch_slope: 0,
            silence_gain: 0.0,
            frame_counter: 0,
            gain_errors: [0.0; 6],
            block_pitch: [0; 8],
            window_wide_index: false,
            window_range: 16,
            window_pulse_count: [0; 2],
            window_first_pulse: [0; 2],
            window_next_pulse: 0,
            window_mask: [0; 9],
            pulse_x: [0; 10],
            pulse_y: [0.0; 10],
            pulse_count: 0,
            pulse_no_repeat: 0,
            prev_lsps: [0.0; MAX_LSPS],
            frame_lsps: [[0.0; MAX_LSPS]; 3],
            residual_a: [0.0; 2 * MAX_LSPS],
            residual_b: [0.0; 2 * MAX_LSPS],
            lsp_scratch: [0.0; MAX_LSPS],
            poly_p: [0.0; MAX_LSPS / 2 + 1],
            poly_q: [0.0; MAX_LSPS / 2 + 1],
            lpcs: [0.0; MAX_LSPS],
            excitation: vec![0.0; MAX_HISTORY + SUPERFRAME_SIZE + 16],
            synth: vec![0.0; MAX_LSPS + SUPERFRAME_SIZE],
            pulses: [0.0; HALF_FRAME],
            superframe: [0.0; SUPERFRAME_SIZE],
            denoise_power,
            cos_table,
            sin_table,
            dct_matrix,
            dst_matrix,
            noise_divisors,
            gain_memory: 0.0,
            dc_memory: (0.0, 0.0),
            denoise_ringing: false,
            residual: vec![0.0; MAX_HISTORY + SUPERFRAME_SIZE],
            smoothed: [0.0; HALF_FRAME],
            resynth: vec![0.0; MAX_LSPS + DFT_SIZE + 2],
            denoise_tail: [0.0; SHAPING_TAPS],
            tilted_lpcs: [0.0; DFT_SIZE],
            filter_taps: [0.0; DFT_SIZE],
            spec_re: [0.0; BINS],
            spec_im: [0.0; BINS],
            tap_re: [0.0; BINS],
            tap_im: [0.0; BINS],
            levels: [0.0; BINS],
            gains: [0.0; BINS],
            angles: [0.0; BINS],
            cepstrum: [0.0; BINS],
            phases: [0.0; BINS],
            dft_cos,
            dft_sin,
            pcm: Vec::with_capacity(SUPERFRAME_SIZE * 8),
        };
        dec.reset();
        Some(dec)
    }

    fn cosine_matrix() -> Vec<f32> {
        let mut m = vec![0.0f32; 64 * 64];
        for k in 0..64 {
            for n in 0..64 {
                let weight = if n == 0 || n == 63 { 1.0 } else { 2.0 };
                m[k * 64 + n] = (weight * (PI * (n * k) as f64 / 63.0).cos() / 64.0) as f32;
            }
        }
        m
    }

    fn sine_matrix() -> Vec<f32> {
        let mut m = vec![0.0f32; 65 * 64];
        for k in 0..64 {
            for n in 0..64 {
                m[k * 64 + n] = (2.0 * (PI * ((n + 1) * (k + 1)) as f64 / 65.0).sin() / 64.0) as f32;
            }
        }
        let a = PI / 65.0;
        for n in 0..64 {
            m[64 * 64 + n] = if (n & 1) == 1 {
                (-2.0 * (a * (n + 1) as f64).sin()) as f32
            } else {
                ((a * (n + 2) as f64).cos() - (a * n as f64).cos()) as f32
            };
        }
        m
    }

    fn reset_history(&mut self) {
        self.gain_memory = 0.0;
        self.cache.reset(0);
        for n in 0..self.lsp_count {
            self.prev_lsps[n] = PI * (n + 1) as f64 / (self.lsp_count + 1) as f64;
        }
        self.excitation[..MAX_HISTORY].fill(0.0);
        self.synth[..MAX_LSPS].fill(0.0);
        self.gain_errors.fill(0.0);
        self.resynth[..MAX_LSPS].fill(0.0);
        self.dc_memory = (0.0, 0.0);
        self.residual[..MAX_HISTORY].fill(0.0);
        self.denoise_tail.fill(0.0);
    }

    fn decode_packet(&mut self, buf: &[u8]) {
        let mut gb = MsbBits::new(buf);
        gb.skip(4);
        self.has_residual_lsps = gb.bit();
        let mut superframes = 0usize;
        loop {
            if gb.bits_left() < (6 + self.spillover_bits) as isize {
                self.cache.reset(0);
                return;
            }
            let count = gb.int(6);
            superframes += count;
            if count != 0x3F {
                break;
            }
        }
        let spillover = gb.int(self.spillover_bits);
        let header_end = gb.position;

        if self.cache.bit_count > 0 {
            let tail = spillover.min(gb.bits_left().max(0) as usize);
            if self.cache.fits(tail) {
                self.cache.append(&mut gb, tail);
            }
            self.decode_cached();
        }
        self.cache.reset(0);
        gb.seek_to_bit(header_end + spillover);

        for index in 0..superframes {
            if index + 1 < superframes {
                if !self.decode_superframe(&mut gb) {
                    return;
                }
            } else {
                let left = gb.bits_left().max(0) as usize;
                if left > 0 && self.cache.fits(left) {
                    self.cache.append(&mut gb, left);
                }
            }
        }
    }

    /// Decodes the superframe the previous packet ended with (its bits, completed by this packet's
    /// spillover, or as they are at the end of the stream).
    fn decode_cached(&mut self) {
        let cache_bytes = self.cache.bytes.clone();
        let cache_bits = self.cache.bit_count;
        let mut reader = MsbBits::with_bounds(&cache_bytes[..(cache_bits + 7) >> 3], Some(cache_bits), 0);
        let _ = self.decode_superframe(&mut reader);
    }

    fn decode_superframe(&mut self, gb: &mut MsbBits<'_>) -> bool {
        if !gb.bit() {
            return false;
        }
        let mut samples = SUPERFRAME_SIZE;
        if gb.bit() {
            samples = gb.int(12);
            if samples > SUPERFRAME_SIZE {
                return false;
            }
        }
        let n = self.lsp_count;
        if self.has_residual_lsps {
            for i in 0..n {
                self.lsp_scratch[i] = self.prev_lsps[i] - self.mean_lsf[i];
            }
            self.decode_residual_lsps(gb);
            for i in 0..n {
                self.frame_lsps[0][i] = self.mean_lsf[i] + self.residual_a[i] - self.residual_b[2 * i];
                self.frame_lsps[1][i] =
                    self.mean_lsf[i] + self.residual_a[n + i] - self.residual_b[2 * i + 1];
                self.frame_lsps[2][i] += self.mean_lsf[i];
            }
            for frame in 0..3 {
                Self::stabilize(&mut self.frame_lsps[frame], n);
            }
        }
        for frame in 0..3 {
            if !self.has_residual_lsps {
                self.decode_independent_lsps(gb, frame);
                for i in 0..n {
                    self.frame_lsps[frame][i] += self.mean_lsf[i];
                }
                Self::stabilize(&mut self.frame_lsps[frame], n);
            }
            let prev = if frame == 0 {
                self.prev_lsps
            } else {
                self.frame_lsps[frame - 1]
            };
            let lsps = self.frame_lsps[frame];
            if !self.decode_frame(gb, frame, &lsps, &prev) {
                return false;
            }
        }
        if gb.bit() {
            let words = gb.int(4) + 1;
            gb.skip(10 * words);
        }
        if gb.exhausted() {
            self.reset_history();
            return false;
        }
        self.prev_lsps[..n].copy_from_slice(&self.frame_lsps[2][..n]);
        self.synth.copy_within(SUPERFRAME_SIZE..SUPERFRAME_SIZE + MAX_LSPS, 0);
        self.excitation
            .copy_within(SUPERFRAME_SIZE..SUPERFRAME_SIZE + self.history_length, 0);
        if self.postfilter_on {
            self.residual
                .copy_within(SUPERFRAME_SIZE..SUPERFRAME_SIZE + self.history_length, 0);
        }
        self.pcm.extend_from_slice(&self.superframe[..samples]);
        true
    }

    fn dequantize(gb: &mut MsbBits<'_>, q: &LspQuantizer, out: &mut [f64]) {
        out[..q.count].fill(0.0);
        let mut start = 0usize;
        for (k, &width) in q.widths.iter().enumerate() {
            let index = gb.int(width);
            let step = q.scale[q.first_stage + k];
            let base = PI * q.base_pi[q.first_stage + k];
            let entry = start + index * q.count;
            for (dst, &val) in out[..q.count].iter_mut().zip(q.table[entry..entry + q.count].iter()) {
                *dst += base + step * (val as f64);
            }
            start += (1usize << width) * q.count;
        }
    }

    fn decode_independent_lsps(&mut self, gb: &mut MsbBits<'_>, frame: usize) {
        let out = &mut self.frame_lsps[frame];
        if self.lsp_count == 10 {
            Self::dequantize(gb, &LSP10_INDEPENDENT, out);
        } else {
            Self::dequantize(gb, &LSP16_INDEPENDENT[0], &mut out[0..5]);
            Self::dequantize(gb, &LSP16_INDEPENDENT[1], &mut out[5..10]);
            Self::dequantize(gb, &LSP16_INDEPENDENT[2], &mut out[10..16]);
        }
    }

    fn decode_residual_lsps(&mut self, gb: &mut MsbBits<'_>) {
        let n = self.lsp_count;
        self.decode_independent_lsps(gb, 2);
        let interp = gb.int(5);
        let weights: &'static [f32] = if n == 10 {
            if self.lsp_second_interp {
                tables::WMAVOICE_LSP_10_INTERP_B
            } else {
                tables::WMAVOICE_LSP_10_INTERP_A
            }
        } else if self.lsp_second_interp {
            tables::WMAVOICE_LSP_16_INTERP_B
        } else {
            tables::WMAVOICE_LSP_16_INTERP_A
        };
        let last = &self.frame_lsps[2];
        for i in 0..n {
            let delta = self.lsp_scratch[i] - last[i];
            self.residual_a[i] = (weights[(interp * 2) * n + i] as f64) * delta + last[i];
            self.residual_a[n + i] = (weights[(interp * 2 + 1) * n + i] as f64) * delta + last[i];
        }
        if n == 10 {
            Self::dequantize(gb, &LSP10_RESIDUAL, &mut self.residual_b[..20]);
        } else {
            Self::dequantize(gb, &LSP16_RESIDUAL[0], &mut self.residual_b[0..10]);
            Self::dequantize(gb, &LSP16_RESIDUAL[1], &mut self.residual_b[10..20]);
            Self::dequantize(gb, &LSP16_RESIDUAL[2], &mut self.residual_b[20..32]);
        }
    }

    fn stabilize(lsps: &mut [f64], n: usize) {
        lsps[0] = lsps[0].max(0.0015 * PI);
        for i in 1..n {
            lsps[i] = lsps[i].max(lsps[i - 1] + 0.0125 * PI);
        }
        lsps[n - 1] = lsps[n - 1].min(0.9985 * PI);
        for i in 1..n {
            if lsps[i] < lsps[i - 1] {
                for m in 1..n {
                    let value = lsps[m];
                    let mut l = m as isize - 1;
                    while l >= 0 && lsps[l as usize] > value {
                        lsps[(l + 1) as usize] = lsps[l as usize];
                        l -= 1;
                    }
                    lsps[(l + 1) as usize] = value;
                }
                break;
            }
        }
    }

    fn lsp_to_lpc(&mut self) {
        let half = self.lsp_count / 2;
        fn poly(lsp: &[f64], first: usize, half: usize, f: &mut [f64]) {
            f[0] = 1.0;
            f[1] = -2.0 * lsp[first];
            if half < 2 {
                return;
            }
            for i in 2..=half {
                let v = -2.0 * lsp[first + 2 * (i - 1)];
                f[i] = v * f[i - 1] + 2.0 * f[i - 2];
                for j in (2..i).rev() {
                    f[j] += f[j - 1] * v + f[j - 2];
                }
                f[1] += v;
            }
        }
        poly(&self.lsp_scratch, 0, half, &mut self.poly_p);
        poly(&self.lsp_scratch, 1, half, &mut self.poly_q);
        for k in (0..half).rev() {
            let p = self.poly_p[k + 1] + self.poly_p[k];
            let q = self.poly_q[k + 1] - self.poly_q[k];
            self.lpcs[k] = (0.5 * (p + q)) as f32;
            self.lpcs[2 * half - 1 - k] = (0.5 * (p - q)) as f32;
        }
    }

    fn interpolated_lpcs(&mut self, lsps: &[f64; MAX_LSPS], previous: &[f64; MAX_LSPS], t: f64) {
        for i in 0..self.lsp_count {
            self.lsp_scratch[i] = (previous[i] + t * (lsps[i] - previous[i])).cos();
        }
        self.lsp_to_lpc();
    }

    fn decode_frame(
        &mut self,
        gb: &mut MsbBits<'_>,
        index: usize,
        lsps: &[f64; MAX_LSPS],
        previous: &[f64; MAX_LSPS],
    ) -> bool {
        let symbol = self.frame_type_vlc.read(gb);
        if symbol < 0 {
            return false;
        }
        let su = symbol as usize;
        if su >= self.symbol_types.len() || self.symbol_types[su] < 0 {
            return false;
        }
        let ft = FRAME_TYPES[self.symbol_types[su] as usize];
        let block_size = FRAME_SIZE / ft.blocks;
        self.block_pitch[0] = usize::MAX;

        let mut frame_pitch = 0isize;
        if ft.adaptive == Adaptive::PerFrame {
            frame_pitch = (self.min_pitch + gb.int(self.pitch_bits)).min(self.max_pitch - 1) as isize;
            if self.last_adaptive == Adaptive::None
                || 20 * (frame_pitch - self.last_pitch).abs() >= frame_pitch + self.last_pitch
            {
                self.last_pitch = frame_pitch;
            }
            let span = (ft.blocks << 1) as isize;
            for n in 0..ft.blocks {
                let w = (2 * n + 1) as isize;
                self.block_pitch[n] = ((w * frame_pitch + (span - w) * self.last_pitch + ft.blocks as isize)
                    >> (ft.log2_blocks + 1)) as usize;
            }
            self.pitch_slope = (frame_pitch - self.last_pitch) * (1 << 16) / FRAME_SIZE as isize;
        }

        match ft.fixed {
            Fixed::Silence => {
                self.silence_gain = tables::WMAVOICE_SILENCE_GAIN[gb.int(8)];
            }
            Fixed::WindowPulses
                if !self.decode_window_positions(gb) => {
                    return false;
                }
            _ => {}
        }

        let mut last_code = 0isize;
        for n in 0..ft.blocks {
            let pitch_q2: isize;
            match ft.adaptive {
                Adaptive::PerBlock => {
                    let mut code = if n == 0 {
                        gb.int(self.block_pitch_bits) as isize
                    } else {
                        last_code - self.block_delta_half_range as isize
                            + gb.int(self.block_delta_bits) as isize
                    };
                    last_code = code.clamp(
                        self.block_delta_half_range as isize,
                        (self.block_pitch_range - self.block_delta_half_range) as isize,
                    );
                    let s = self.block_pitch_steps;
                    let t1 = ((s.1 - s.0) << 2) as isize;
                    let t2 = ((s.2 - s.1) << 1) as isize;
                    let t3 = (s.3 - s.2 + 1) as isize;
                    if code < t1 {
                        pitch_q2 = ((s.0 as isize) << 2) + code;
                    } else {
                        code -= t1;
                        if code < t2 {
                            pitch_q2 = ((s.1 as isize) << 2) + (code << 1);
                        } else {
                            code -= t2;
                            pitch_q2 = if code < t3 {
                                ((s.2 as isize) + code) << 2
                            } else {
                                (s.3 as isize) << 2
                            };
                        }
                    }
                    self.block_pitch[n] = (pitch_q2 >> 2) as usize;
                }
                Adaptive::PerFrame => {
                    pitch_q2 = (self.block_pitch[n] as isize) << 2;
                }
                Adaptive::None => {
                    pitch_q2 = 0;
                }
            }
            let offset = index * FRAME_SIZE + n * block_size;
            let exc_off = self.history_length + offset;
            if !self.decode_block(gb, ft, n, block_size, pitch_q2, exc_off) {
                return false;
            }
            let t = ((n as f64 + 0.5) as f32 / ft.blocks as f32) as f64;
            self.interpolated_lpcs(lsps, previous, t);
            let synth_off = MAX_LSPS + offset;
            Self::synthesize(
                &mut self.synth,
                synth_off,
                &self.lpcs,
                &self.excitation,
                exc_off,
                block_size,
                self.lsp_count,
            );
        }

        let frame_off = index * FRAME_SIZE;
        let speech_off = MAX_LSPS + frame_off;
        if self.postfilter_on {
            if ft.fixed >= Fixed::WindowPulses && self.block_pitch[0] == usize::MAX {
                return false;
            }
            let pitch0 = self.block_pitch[0];
            let tail_off = self.history_length + frame_off;
            self.interpolated_lpcs(lsps, previous, 0.5);
            self.postfilter(speech_off, frame_off, tail_off, ft.fixed, pitch0);
            self.interpolated_lpcs(lsps, previous, 1.0);
            self.postfilter(
                speech_off + HALF_FRAME,
                frame_off + HALF_FRAME,
                tail_off + HALF_FRAME,
                ft.fixed,
                pitch0,
            );
        } else {
            self.superframe[frame_off..frame_off + FRAME_SIZE]
                .copy_from_slice(&self.synth[speech_off..speech_off + FRAME_SIZE]);
        }

        self.frame_counter += 1;
        if self.frame_counter >= 0xFFFF {
            self.frame_counter -= 0xFFFF;
        }
        self.last_adaptive = ft.adaptive;
        self.last_pitch = match ft.adaptive {
            Adaptive::None => 0,
            Adaptive::PerFrame => frame_pitch,
            Adaptive::PerBlock => self.block_pitch[ft.blocks - 1] as isize,
        };
        true
    }

    fn synthesize(
        synth: &mut [f32],
        out_off: usize,
        a: &[f32],
        input: &[f32],
        in_off: usize,
        count: usize,
        order: usize,
    ) {
        for n in 0..count {
            let mut v = input[in_off + n];
            for i in 0..order {
                v -= a[i] * synth[out_off + n - 1 - i];
            }
            synth[out_off + n] = v;
        }
    }

    fn analyze(residual: &mut [f32], out_off: usize, a: &[f32], input: &[f32], in_off: usize, count: usize, order: usize) {
        for n in 0..count {
            let mut v = input[in_off + n];
            for i in 0..order {
                v += a[i] * input[in_off + n - 1 - i];
            }
            residual[out_off + n] = v;
        }
    }

    fn decode_block(
        &mut self,
        gb: &mut MsbBits<'_>,
        ft: FrameType,
        index: usize,
        size: usize,
        pitch_q2: isize,
        exc_off: usize,
    ) -> bool {
        if ft.adaptive == Adaptive::None {
            let (start, gain) = if ft.fixed == Fixed::Silence {
                (self.noise_start(index, size), self.silence_gain)
            } else {
                (gb.int(8), tables::WMAVOICE_HARDCODED_GAIN[gb.int(6)])
            };
            self.gain_errors.fill(0.0);
            Self::fill_from_codebook(&mut self.excitation[exc_off..], start, size, gain);
            return true;
        }

        let pitch_lag = (pitch_q2 >> 2) as usize;
        if pitch_lag == 0 || pitch_lag + 8 > self.history_length || size > HALF_FRAME {
            return false;
        }
        self.pulses[..size].fill(0.0);
        self.pulse_count = 0;
        self.pulse_no_repeat = 0;
        if ft.fixed == Fixed::WindowPulses {
            self.decode_window_pulses(gb, index, pitch_lag as isize);
            if !self.decode_window_extra_pulse(gb, index, pitch_lag as isize) {
                let start = self.noise_start(index, size);
                Self::fill_from_codebook(&mut self.excitation[exc_off..], start, size, self.silence_gain);
                gb.skip(8);
                return true;
            }
        } else {
            let position_bits = 5 - ft.log2_blocks;
            self.pulse_no_repeat = u32::MAX;
            for track in 0..5isize {
                let sign = if gb.bit() { 1.0 } else { -1.0 };
                let first = gb.int(position_bits) as isize;
                self.add_pulse(track + 5 * first, sign);
                if (track as usize) < ft.pairs {
                    let second = gb.int(position_bits) as isize;
                    self.add_pulse(track + 5 * second, if first < second { -sign } else { sign });
                }
            }
        }

        for i in 0..self.pulse_count {
            let mut x = self.pulse_x[i];
            let repeats = ((self.pulse_no_repeat >> i) & 1) == 0;
            if x < 0 || x as usize >= size {
                continue;
            }
            loop {
                self.pulses[x as usize] += self.pulse_y[i];
                x += pitch_lag as isize;
                if (x as usize) >= size || !repeats {
                    break;
                }
            }
        }

        let gain_index = gb.int(7);
        let mut prediction = 0.0f32;
        for i in 0..6 {
            prediction += self.gain_errors[i] * tables::WMAVOICE_GAIN_PREDICTION[i];
        }
        let correction = tables::WMAVOICE_FIXED_GAIN_LOG[gain_index];
        let fixed_gain = (prediction as f64 - 5.2409161640 + correction as f64).exp() as f32;
        let adaptive_gain = tables::WMAVOICE_ADAPTIVE_GAIN[gain_index];
        let error = correction.clamp(-2.995_732_3, 1.609_438);
        let weight = 8 >> ft.log2_blocks;
        for i in (weight..6).rev() {
            self.gain_errors[i] = self.gain_errors[i - weight];
        }
        for i in 0..weight {
            self.gain_errors[i] = error;
        }

        if ft.adaptive == Adaptive::PerFrame {
            let mut n = 0usize;
            while n < size {
                let position = (index * size + n) as isize;
                let lag_q16 = (self.last_pitch << 16) + self.pitch_slope * position;
                let lag = (lag_q16 + 0x6FFF) >> 16;
                let phase_q16 = ((lag << 16) - lag_q16) * 8 + 0x58000;
                let phase = (phase_q16 >> 16).clamp(1, 8) as usize;
                let mut run = size;
                if self.pitch_slope != 0 {
                    let next = if self.pitch_slope > 0 {
                        phase_q16 & !0xFFFF
                    } else {
                        (phase_q16 + 0x10000) & !0xFFFF
                    };
                    run = (((phase_q16 - next) / self.pitch_slope / 8).clamp(1, (size - n) as isize))
                        as usize;
                }
                if lag <= 0 || (lag as usize) + 9 > self.history_length {
                    return false;
                }
                let base_in = exc_off + n - lag as usize;
                Self::interpolate(
                    &mut self.excitation,
                    exc_off + n,
                    base_in,
                    tables::WMAVOICE_PITCH_INTERP_FRAME,
                    17,
                    phase,
                    9,
                    run,
                );
                n += run;
            }
        } else {
            let phase = (pitch_q2 & 3) as usize;
            if phase != 0 {
                Self::interpolate(
                    &mut self.excitation,
                    exc_off,
                    exc_off - pitch_lag,
                    tables::WMAVOICE_PITCH_INTERP_BLOCK,
                    4,
                    phase,
                    8,
                    size,
                );
            } else {
                for i in 0..size {
                    self.excitation[exc_off + i] = self.excitation[exc_off - pitch_lag + i];
                }
            }
        }
        for i in 0..size {
            self.excitation[exc_off + i] =
                adaptive_gain * self.excitation[exc_off + i] + fixed_gain * self.pulses[i];
        }
        true
    }

    fn add_pulse(&mut self, x: isize, y: f32) {
        if self.pulse_count >= self.pulse_x.len() {
            return;
        }
        self.pulse_x[self.pulse_count] = x;
        self.pulse_y[self.pulse_count] = y;
        self.pulse_count += 1;
    }

    fn fill_from_codebook(out: &mut [f32], start: usize, count: usize, gain: f32) {
        let book = tables::WMAVOICE_FIXED_CODEBOOK;
        for i in 0..count {
            out[i] = if start + i < book.len() {
                book[start + i] * gain
            } else {
                0.0
            };
        }
    }

    fn noise_start(&self, block: usize, size: usize) -> usize {
        let mut x = (block * 1877 + self.frame_counter) as u32;
        if x >= 0xFFFF {
            x -= 0xFFFF;
        }
        let (whole, fraction) = self.noise_divisors[(x % 9) as usize];
        let z = (x.wrapping_mul(whole).wrapping_add((((x as u64) * (fraction as u64)) >> 32) as u32))
            as u16;
        (z as usize) % (1000 - size)
    }

    #[allow(clippy::too_many_arguments)]
    fn interpolate(
        buf: &mut [f32],
        out_off: usize,
        in_off: usize,
        c: &[f32],
        precision: usize,
        phase: usize,
        taps: usize,
        count: usize,
    ) {
        for n in 0..count {
            let mut v = 0.0f32;
            let mut idx = 0usize;
            for i in 0..taps {
                v += buf[in_off + n + i] * c[idx + phase];
                idx += precision;
                v += buf[in_off + n - i - 1] * c[idx - phase];
            }
            buf[out_off + n] = v;
        }
    }

    fn decode_window_positions(&mut self, gb: &mut MsbBits<'_>) -> bool {
        let p0 = self.block_pitch[0] as isize;
        let p1 = self.block_pitch[1] as isize;
        if p0 <= 0 || p1 <= 0 {
            return false;
        }
        let mut code = gb.int(6);
        self.window_wide_index = false;
        if code >= 54 {
            self.window_wide_index = true;
            code += (code - 54) * 3 + gb.int(2);
        }
        let start = tables::WMAVOICE_PULSE_START[code] as isize;
        self.window_range = if p0.min(p1) > 32 { 24 } else { 16 };
        let mut offset = start;
        while offset < 0 {
            offset += p0;
        }
        self.window_pulse_count[0] = (p0 - 1 + HALF_FRAME as isize - offset) / p0;
        self.window_first_pulse[0] = offset - self.window_range / 2;
        offset += self.window_pulse_count[0] * p0;
        self.window_pulse_count[1] = (p1 - 1 + FRAME_SIZE as isize - offset) / p1;
        self.window_first_pulse[1] = offset - (FRAME_SIZE as isize + self.window_range) / 2;
        if start < HALF_FRAME as isize {
            while self.window_first_pulse[1] - p1 + self.window_range > 0 {
                self.window_first_pulse[1] -= p1;
            }
            if start < 0 {
                while self.window_first_pulse[0] - p0 + self.window_range > 0 {
                    self.window_first_pulse[0] -= p0;
                }
            }
        }
        true
    }

    fn decode_window_pulses(&mut self, gb: &mut MsbBits<'_>, block: usize, pitch_lag: isize) {
        let bits = 12 - if self.window_wide_index && block == 0 { 2 } else { 0 };
        let mut value = gb.int(bits);
        if self.window_pulse_count[block] > 0 {
            let wide = self.window_range == 24;
            let count = if wide { 3 } else { 4 };
            let sign_bit = if wide { 8 } else { 4 };
            let index_mask = if wide { 7 } else { 3 };
            let shift = if wide { 4 } else { 3 };
            for n in (0..count).rev() {
                let mut x = ((value & index_mask) * count + n) as isize
                    + self.window_first_pulse[block];
                while x < 0 {
                    x += pitch_lag;
                }
                if x < HALF_FRAME as isize {
                    self.add_pulse(x, if (value & sign_bit) != 0 { -1.0 } else { 1.0 });
                }
                value >>= shift;
            }
        } else {
            let code = ((value & 0x1FF) >> 1) as isize;
            let (delta, position) = if code < 79 {
                (1isize, code + 1)
            } else if code < 156 {
                (3, code + 1 - 77)
            } else if code < 231 {
                (5, code + 1 - 152)
            } else {
                (7, code + 1 - 225)
            };
            let sign = if (value & 0x200) != 0 { -1.0 } else { 1.0 };
            self.pulse_no_repeat |= 3u32 << self.pulse_count;
            self.add_pulse(position - delta, sign);
            self.add_pulse(position, if (value & 1) != 0 { -sign } else { sign });
        }
    }

    fn decode_window_extra_pulse(&mut self, gb: &mut MsbBits<'_>, block: usize, pitch_lag: isize) -> bool {
        let mut pulse_at = self.window_first_pulse[block];
        let has_windows = self.window_pulse_count[block] > 0;
        if has_windows {
            while pulse_at + self.window_range < 1 {
                pulse_at += pitch_lag;
            }
        }
        // The second block after a windowed first block codes its pulse as one of 8 positions around
        // the continuation of the first block's pulse; nothing is excluded there. The wider searches
        // (32 or 16 positions) skip the window positions the window pulses already cover.
        let continues = self.window_pulse_count[0] > 0 && block == 1;
        let range = if continues {
            if has_windows {
                pulse_at = self.window_next_pulse;
            }
            8
        } else if self.window_pulse_count[0] > 0 {
            32isize
        } else {
            16
        };
        let mut start = if has_windows { pulse_at - range / 2 } else { 0 };

        let base = 2usize;
        self.window_mask.fill(0);
        for i in 0..5 {
            self.window_mask[base + i] = 0xFFFF;
        }
        if has_windows && !continues {
            let mut idx = pulse_at;
            while idx < HALF_FRAME as isize {
                let mut word = (base as isize) + (idx >> 4);
                if word < 0 {
                    break;
                }
                let first_shift = 16 - (idx & 15);
                self.window_mask[word as usize] &=
                    (0xFFFFu32.checked_shl(first_shift as u32).unwrap_or(0)) as u16;
                word += 1;
                let rest = self.window_range - first_shift;
                if rest >= 16 {
                    self.window_mask[word as usize] = 0;
                    word += 1;
                    self.window_mask[word as usize] &= (0xFFFFu32 >> (rest - 16) as u32) as u16;
                } else {
                    self.window_mask[word as usize] &= (0xFFFFu32 >> rest as u32) as u16;
                }
                idx += pitch_lag;
            }
        }

        let target = gb.int(if self.window_pulse_count[0] > 0 { 5 - 2 * block } else { 4 });
        let mut found = 0usize;
        let mut position = 0isize;
        while found <= target {
            let mut idx = start;
            while idx < 0 {
                idx += pitch_lag;
            }
            if idx >= HALF_FRAME as isize {
                let Some(word) = (0..5).find(|&w| self.window_mask[base + w] != 0) else {
                    return false;
                };
                let bits = self.window_mask[base + word];
                idx = (word * 16 + bits.leading_zeros() as usize) as isize;
            }
            let bit = 0x8000u16 >> ((idx & 15) as u32);
            let slot = &mut self.window_mask[(base as isize + (idx >> 4)) as usize];
            if (*slot & bit) != 0 {
                *slot &= !bit;
                found += 1;
                position = idx;
            }
            start += 1;
        }
        self.add_pulse(position, if gb.bit() { -1.0 } else { 1.0 });
        let rest = (HALF_FRAME as isize - position) % pitch_lag;
        self.window_next_pulse = if rest != 0 { pitch_lag - rest } else { 0 };
        true
    }

    fn postfilter(
        &mut self,
        speech_off: usize,
        out_off: usize,
        tail_off: usize,
        fixed: Fixed,
        pitch: usize,
    ) {
        let size = HALF_FRAME;
        let order = self.lsp_count;
        Self::analyze(&mut self.residual, tail_off, &self.lpcs, &self.synth, speech_off, size, order);
        let use_smoothed =
            fixed >= Fixed::WindowPulses && self.smooth_along_pitch(tail_off, pitch);

        let filtered_off = MAX_LSPS;
        if use_smoothed {
            Self::synthesize(
                &mut self.resynth,
                filtered_off,
                &self.lpcs,
                &self.smoothed,
                0,
                size,
                order,
            );
        } else {
            Self::synthesize(
                &mut self.resynth,
                filtered_off,
                &self.lpcs,
                &self.residual,
                tail_off,
                size,
                order,
            );
        }
        self.resynth
            .copy_within((filtered_off + size - order)..(filtered_off + size), filtered_off - order);

        if fixed == Fixed::Silence {
            // Comfort noise leaves the postfilter as synthesised: no spectral shaping, no gain
            // control, and no ringing of the last speech frame's shaping filter carried into it.
            self.superframe[out_off..out_off + size]
                .copy_from_slice(&self.synth[speech_off..speech_off + size]);
            self.denoise_ringing = false;
        } else {
            self.denoise(filtered_off, size, fixed == Fixed::Hardcoded);

            let speech_level: f32 = self.synth[speech_off..speech_off + size]
                .iter()
                .map(|v| v.abs())
                .sum();
            let filtered_level: f32 = self.resynth[filtered_off..filtered_off + size]
                .iter()
                .map(|v| v.abs())
                .sum();
            let alpha = 0.99f32;
            let scale = if filtered_level == 0.0 {
                0.0
            } else {
                ((1.0 - alpha as f64) * speech_level as f64 / filtered_level as f64) as f32
            };
            let mut memory = self.gain_memory;
            for i in 0..size {
                memory = alpha * memory + scale;
                self.superframe[out_off + i] = self.resynth[filtered_off + i] * memory;
            }
            self.gain_memory = memory;
        }

        if self.dc_removal {
            let (mut m0, mut m1) = self.dc_memory;
            for i in 0..size {
                let s = self.superframe[out_off + i];
                let v = 0.939_805_8 * s - (-1.933_073_5) * m0 - 0.935_892 * m1;
                self.superframe[out_off + i] = v + (-1.99997) * m0 + m1;
                m1 = m0;
                m0 = v;
            }
            self.dc_memory = (m0, m1);
        }
    }

    fn smooth_along_pitch(&mut self, tail_off: usize, pitch: usize) -> bool {
        let nearest = (pitch as isize - 3)
            .max(self.min_pitch as isize)
            .min(self.history_length as isize) as usize;
        let farthest = (pitch as isize + 3)
            .min(self.max_pitch as isize)
            .min(self.history_length as isize) as usize;
        let mut best_lag = None;
        let mut best_dot = 0.0f32;
        let mut lag = nearest;
        loop {
            let mut dot = 0.0f32;
            for n in 0..HALF_FRAME {
                dot += self.residual[tail_off + n] * self.residual[tail_off - lag + n];
            }
            if dot > best_dot {
                best_dot = dot;
                best_lag = Some(lag);
            }
            if lag >= farthest {
                break;
            }
            lag += 1;
        }
        let Some(match_lag) = best_lag else {
            return false;
        };
        if best_dot <= 0.0 {
            return false;
        }
        let match_off = tail_off - match_lag;
        let mut energy = 0.0f32;
        for n in 0..HALF_FRAME {
            let m = self.residual[match_off + n];
            energy += m * m;
        }
        if energy <= 0.0 {
            return false;
        }
        let blend = if best_dot <= energy {
            (energy as f64 / (energy as f64 + 0.6 * best_dot as f64)) as f32
        } else {
            0.625
        };
        for n in 0..HALF_FRAME {
            let m = self.residual[match_off + n];
            self.smoothed[n] = m + blend * (self.residual[tail_off + n] - m);
        }
        true
    }

    fn tilt_factor(c: &[f32], count: usize) -> f32 {
        let mut rh0 = 0.0f32;
        let mut rh1 = 0.0f32;
        for &v in &c[..count] {
            rh0 += v * v;
        }
        if count > 1 {
            for i in 0..(count - 1) {
                rh1 += c[i] * c[i + 1];
            }
        }
        (c[0] + rh1) / (1.0 + rh0)
    }

    fn compensate_tilt(x: &mut [f32], count: usize, tilt: f32) {
        for i in (1..count).rev() {
            x[i] -= tilt * x[i - 1];
        }
    }

    fn denoise(&mut self, filtered_off: usize, size: usize, hardcoded: bool) {
        self.tilted_lpcs[0] = 1.0;
        self.tilted_lpcs[1..1 + self.lsp_count].copy_from_slice(&self.lpcs[..self.lsp_count]);
        self.tilted_lpcs[1 + self.lsp_count..DFT_SIZE].fill(0.0);
        let tilt = (0.7 * Self::tilt_factor(&self.lpcs, self.lsp_count) as f64) as f32;
        Self::compensate_tilt(&mut self.tilted_lpcs, self.lsp_count + 2, tilt);
        self.build_denoise_filter(hardcoded);

        self.resynth[filtered_off + size..filtered_off + DFT_SIZE].fill(0.0);
        Self::forward_dft(
            &self.dft_cos,
            &self.dft_sin,
            &self.resynth[filtered_off..filtered_off + DFT_SIZE],
            &mut self.spec_re,
            &mut self.spec_im,
        );
        Self::forward_dft(
            &self.dft_cos,
            &self.dft_sin,
            &self.filter_taps,
            &mut self.tap_re,
            &mut self.tap_im,
        );
        for k in 0..BINS {
            let ar = self.spec_re[k];
            let ai = self.spec_im[k];
            let br = self.tap_re[k];
            let bi = self.tap_im[k];
            self.spec_re[k] = ar * br - ai * bi;
            self.spec_im[k] = ar * bi + ai * br;
        }
        Self::inverse_dft(
            &self.dft_cos,
            &self.dft_sin,
            &self.spec_re,
            &self.spec_im,
            &mut self.resynth[filtered_off..filtered_off + DFT_SIZE],
        );

        if self.denoise_ringing {
            for (out, &tail) in self.resynth[filtered_off..].iter_mut().zip(self.denoise_tail.iter()) {
                *out += tail;
            }
        }
        self.denoise_tail
            .copy_from_slice(&self.resynth[filtered_off + size..filtered_off + size + SHAPING_TAPS]);
        self.denoise_ringing = true;
    }

    fn build_denoise_filter(&mut self, hardcoded: bool) {
        Self::forward_dft(
            &self.dft_cos,
            &self.dft_sin,
            &self.tilted_lpcs,
            &mut self.spec_re,
            &mut self.spec_im,
        );
        let middle = BINS / 2;
        self.levels[0] = (self.spec_re[0] * self.spec_re[0]).log10();
        for n in 1..(BINS - 1) {
            self.levels[n] =
                (self.spec_re[n] * self.spec_re[n] + self.spec_im[n] * self.spec_im[n]).log10();
        }
        self.levels[BINS - 1] = (self.spec_re[middle] * self.spec_re[middle]).log10();
        let mut low = 15.0f32;
        let mut high = -15.0f32;
        for &l in &self.levels {
            low = low.min(l);
            high = high.max(l);
        }
        let range = high - low;
        if !range.is_finite() || range <= 0.0 {
            return;
        }

        let steps = 64.0 / range;
        let gain_scale = (range as f64 * if hardcoded { 5.0 / 13.0 } else { 5.0 / 14.7 }) as f32;
        let angle_scale = (gain_scale as f64 * (8.0 * LN_10 / PI)) as f32;
        for n in 0..BINS {
            let level = ((high - self.levels[n]) * steps - 1.0).round_ties_even();
            let li = if level.is_finite() {
                (level.clamp(0.0, 63.0)) as usize
            } else {
                0
            };
            let power = self.denoise_power[li];
            self.angles[n] = angle_scale * power;
            let step = ((power * gain_scale) as f64 - 0.0295) * 70.570526123;
            let index = step.clamp(0.0, 4000.0) as usize;
            self.gains[n] = if index > 127 {
                tables::WMAVOICE_ENERGY[127] * 1.0331663f32.powi((index - 127) as i32)
            } else {
                tables::WMAVOICE_ENERGY[index]
            };
        }

        for k in 0..64 {
            let mut sum = 0.0f32;
            for n in 0..64 {
                sum += self.dct_matrix[k * 64 + n] * self.angles[n];
            }
            self.cepstrum[k] = sum;
        }
        for k in 0..65 {
            let mut sum = 0.0f32;
            for n in 0..64 {
                sum += self.dst_matrix[k * 64 + n] * self.cepstrum[n];
            }
            self.phases[k] = sum;
        }

        let step_idx = |angle: f32| -> usize {
            if angle.is_finite() {
                (255 + angle.clamp(-255.0, 255.0) as isize) as usize
            } else {
                255
            }
        };
        let alternating = self.phases[64];
        self.tap_re[0] = self.gains[0] * self.cos_table[step_idx(alternating)];
        self.tap_im[0] = 0.0;
        let top = self.gains[64] * self.cos_table[step_idx(alternating - 2.0 * self.phases[63])];
        for n in 1..64 {
            let s = if (n & 1) == 1 { -alternating } else { alternating };
            let i = step_idx(s - 2.0 * self.phases[n - 1]);
            self.tap_re[n] = self.gains[n] * self.cos_table[i];
            self.tap_im[n] = self.gains[n] * self.sin_table[i];
        }
        self.tap_re[middle] = top;
        self.tap_re[64] = 0.0;
        self.tap_im[64] = 0.0;
        Self::inverse_dft(
            &self.dft_cos,
            &self.dft_sin,
            &self.tap_re,
            &self.tap_im,
            &mut self.filter_taps,
        );

        self.filter_taps[SHAPING_TAPS..DFT_SIZE].fill(0.0);
        if self.tilt_correction {
            self.filter_taps[SHAPING_TAPS - 1] = 0.0;
            let tilt = (-1.8 * Self::tilt_factor(&self.filter_taps, SHAPING_TAPS - 1) as f64) as f32;
            Self::compensate_tilt(&mut self.filter_taps, SHAPING_TAPS, tilt);
        }
        let energy_sum: f32 = self.filter_taps[..SHAPING_TAPS].iter().map(|v| v * v).sum();
        if energy_sum <= 0.0 || !energy_sum.is_finite() {
            self.filter_taps.fill(0.0);
            self.filter_taps[0] = 1.0 / 64.0;
            return;
        }
        let norm = ((1.0 / 64.0) * (1.0f32 / energy_sum).sqrt() as f64) as f32;
        for slot in &mut self.filter_taps[..SHAPING_TAPS] {
            *slot *= norm;
        }
    }

    /// 128-point real DFT: `X[k] = Σ x[n] e^(-2πikn/128)` for bins `0..=64`.
    fn forward_dft(
        cos: &[f32; DFT_SIZE],
        sin: &[f32; DFT_SIZE],
        x: &[f32],
        re: &mut [f32; BINS],
        im: &mut [f32; BINS],
    ) {
        let mut dc = 0.0f32;
        let mut nyq = 0.0f32;
        for (n, &xn) in x[..DFT_SIZE].iter().enumerate() {
            dc += xn;
            nyq += if (n & 1) == 0 { xn } else { -xn };
        }
        re[0] = dc;
        im[0] = 0.0;
        re[64] = nyq;
        im[64] = 0.0;
        for k in 1..64 {
            let mut sum_re = 0.0f32;
            let mut sum_im = 0.0f32;
            for (n, &xn) in x[..DFT_SIZE].iter().enumerate() {
                let idx = (k * n) & (DFT_SIZE - 1);
                sum_re += xn * cos[idx];
                sum_im -= xn * sin[idx];
            }
            re[k] = sum_re;
            im[k] = sum_im;
        }
    }

    /// Unscaled inverse of `forward_dft`: `Σ X[k] e^(+2πikn/128)` (= `128 * x[n]`),
    /// matching Apple `vDSP_DFT_zrop(.INVERSE)` on un-doubled split-complex spectrum.
    fn inverse_dft(
        cos: &[f32; DFT_SIZE],
        sin: &[f32; DFT_SIZE],
        re: &[f32; BINS],
        im: &[f32; BINS],
        x: &mut [f32],
    ) {
        let dc = re[0];
        let nyq = re[64];
        for (n, slot) in x[..DFT_SIZE].iter_mut().enumerate() {
            let mut sum = dc + if (n & 1) == 0 { nyq } else { -nyq };
            let mut inner = 0.0f32;
            for k in 1..64 {
                let idx = (k * n) & (DFT_SIZE - 1);
                inner += re[k] * cos[idx] - im[k] * sin[idx];
            }
            sum += 2.0 * inner;
            *slot = sum;
        }
    }
}

impl AudioDecoder for WmaVoiceDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        1
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.pcm.clear();
        let mut offset = 0usize;
        while offset < packet.len() {
            let size = self.block_align.min(packet.len() - offset);
            self.decode_packet(&packet[offset..offset + size]);
            offset += size;
        }
        if self.pcm.is_empty() {
            None
        } else {
            Some(&self.pcm)
        }
    }

    /// The stream's last superframe, which no later packet completes (it states its own length).
    fn drain(&mut self) -> Option<&[f32]> {
        self.pcm.clear();
        if self.cache.bit_count > 0 {
            self.decode_cached();
            self.cache.reset(0);
        }
        if self.pcm.is_empty() { None } else { Some(&self.pcm) }
    }

    fn reset(&mut self) {
        self.reset_history();
        self.last_pitch = 40;
        self.last_adaptive = Adaptive::None;
        self.pitch_slope = 0;
        self.silence_gain = 0.0;
        self.frame_counter = 0;
        self.window_next_pulse = 0;
        self.denoise_ringing = false;
        self.filter_taps.fill(0.0);
        self.filter_taps[0] = 1.0 / 64.0;
    }
}

#[inline]
fn ceil_log2(v: usize) -> usize {
    if v <= 1 {
        0
    } else {
        usize::BITS as usize - (v - 1).leading_zeros() as usize
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn real_dft_128_matches_vdsp_scale() {
        let mut cos = [0.0f32; DFT_SIZE];
        let mut sin = [0.0f32; DFT_SIZE];
        for n in 0..DFT_SIZE {
            let angle = 2.0 * PI * n as f64 / DFT_SIZE as f64;
            cos[n] = angle.cos() as f32;
            sin[n] = angle.sin() as f32;
        }
        let mut x = [0.0f32; DFT_SIZE];
        x[0] = 1.0;
        x[1] = 2.0;
        let mut re = [0.0f32; BINS];
        let mut im = [0.0f32; BINS];
        WmaVoiceDecoder::forward_dft(&cos, &sin, &x, &mut re, &mut im);
        assert!((re[0] - 3.0).abs() < 1e-4);
        assert!((re[64] - (-1.0)).abs() < 1e-4);
        let mut out = [0.0f32; DFT_SIZE];
        WmaVoiceDecoder::inverse_dft(&cos, &sin, &re, &im, &mut out);
        assert!((out[0] - 128.0).abs() < 1e-3);
        assert!((out[1] - 256.0).abs() < 1e-3);
        assert!(out[2].abs() < 1e-3);
    }
}
