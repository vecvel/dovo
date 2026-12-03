//! WMA 9 Professional (0x0162) software decoder.

use std::f64::consts::PI;

use super::format::{WmaCodec, WmaFormat};
use super::tables;
use crate::decoders::audio::bits::{BitReservoir, MsbBits, Vlc};
use crate::decoders::audio::mdct::Mdct;
use crate::decoders::audio::AudioDecoder;

const MAX_SUBFRAMES: usize = 32;
const MAX_BANDS: usize = 29;
const MAX_FRAME_BYTES: usize = 32768;
const BLOCK_MIN_BITS: usize = 6;
const BLOCK_MAX_BITS: usize = 13;

#[derive(Clone)]
struct Channel {
    prev_block_len: usize,
    transmit_coefs: bool,
    num_subframes: usize,
    subframe_len: [usize; 33],
    subframe_offset: [usize; 32],
    cur_subframe: usize,
    decoded_samples: usize,
    grouped: bool,
    quant_step: i32,
    reuse_sf: bool,
    scale_factor_step: i32,
    max_scale_factor: i32,
    saved_scale_factors: [[i32; 29]; 2],
    scale_factor_idx: usize,
    current: usize,
    table_idx: usize,
    coeffs: usize,
    num_vec_coeffs: usize,
}

impl Default for Channel {
    fn default() -> Self {
        Self {
            prev_block_len: 0,
            transmit_coefs: false,
            num_subframes: 0,
            subframe_len: [0; 33],
            subframe_offset: [0; 32],
            cur_subframe: 0,
            decoded_samples: 0,
            grouped: false,
            quant_step: 0,
            reuse_sf: false,
            scale_factor_step: 1,
            max_scale_factor: 0,
            saved_scale_factors: [[0; 29]; 2],
            scale_factor_idx: 0,
            current: 0,
            table_idx: 0,
            coeffs: 0,
            num_vec_coeffs: 0,
        }
    }
}

#[derive(Clone)]
struct Group {
    num_channels: usize,
    transform: bool,
    transform_band: [bool; 29],
    matrix: [f32; 64],
    members: [usize; 8],
}

impl Default for Group {
    fn default() -> Self {
        Self {
            num_channels: 0,
            transform: false,
            transform_band: [false; 29],
            matrix: [0.0; 64],
            members: [0; 8],
        }
    }
}

pub struct WmaProDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    block_align: usize,
    bits_per_sample: usize,
    len_prefix: bool,
    dynamic_range_compression: bool,
    samples_per_frame: usize,
    log2_frame_size: usize,
    max_num_subframes: usize,
    subframe_len_bits: usize,
    max_subframe_len_bit: bool,
    min_samples_per_subframe: usize,
    num_sfb: Vec<usize>,
    sfb_offsets: Vec<Vec<usize>>,
    sf_offsets: Vec<Vec<Vec<usize>>>,

    chans: Vec<Channel>,
    out: Vec<Vec<f32>>,
    tmp: Vec<f32>,
    mdcts: Vec<Mdct>,
    windows: Vec<Vec<f32>>,
    sin64: [f32; 33],
    default_decorrelation: [Vec<f32>; 9],

    sf_vlc: Vlc,
    sf_rl_vlc: Vlc,
    coef_vlc: [Vlc; 2],
    vec4_vlc: Vlc,
    vec2_vlc: Vlc,
    vec1_vlc: Vlc,

    reservoir: BitReservoir,
    gb_pos: usize,
    frame_offset: usize,
    packet_sequence: usize,
    packet_loss: bool,
    skip_frame: bool,
    parsed_all_subframes: bool,
    trim_start: usize,
    trim_end: usize,
    packet_ns: i64,

    dynamic_range_control: bool,
    drc_gain: f32,

    subframe_len: usize,
    channel_indexes: Vec<usize>,
    num_bands: usize,
    table_idx: usize,
    transmit_num_vec_coeffs: bool,
    esc_len: usize,
    groups: Vec<Group>,
    num_groups: usize,

    pcm: Vec<f32>,
    pcm_frames: usize,
    /// Frames of this call's output that started before its first packet (see `output_pts_ns`).
    carried_frames: usize,
    /// The previous packet's time (see `output_pts_ns`).
    previous_pts_ns: Option<i64>,
    /// Frames of the decoder's first frame after a reset, skipped at the start of this call's output.
    skipped_frames: usize,
    vals: [i32; 4],
}

impl WmaProDecoder {
    pub fn new(f: &WmaFormat, dynamic_range_control: bool) -> Option<Self> {
        if f.codec != WmaCodec::Pro || f.extra.len() < 18 {
            return None;
        }
        let flags = f.extra16(14)?;
        let mask = f.extra32(2)?;
        let bits = f.extra16(0)?;
        if !(1..=32).contains(&bits) {
            return None;
        }
        let count = if mask != 0 {
            mask.count_ones() as usize
        } else {
            f.channels
        };
        if count == 0 || count > 8 || count > f.channels {
            return None;
        }
        let sp = WmaFormat::speakers(mask, count)?;
        let packet_ns = if f.bit_rate > 0 {
            ((f.block_align * 8) as f64 / f.bit_rate as f64 * 1_000_000_000.0) as i64
        } else {
            0
        };
        let log2_frame_size = floor_log2(f.block_align) + 4;
        if log2_frame_size > 25 {
            return None;
        }
        let len_prefix = (flags & 0x40) != 0;
        let dynamic_range_compression = (flags & 0x80) != 0;
        let frame_bits = WmaFormat::frame_length_bits(f.sample_rate, 3, flags);
        if frame_bits > BLOCK_MAX_BITS {
            return None;
        }
        let samples_per_frame = 1usize << frame_bits;
        let log2_max_subframes = (flags & 0x38) >> 3;
        let max_num_subframes = 1usize << log2_max_subframes;
        let max_subframe_len_bit = max_num_subframes == 16 || max_num_subframes == 4;
        let subframe_len_bits = floor_log2(log2_max_subframes) + 1;
        let min_samples_per_subframe = samples_per_frame / max_num_subframes;
        if max_num_subframes > MAX_SUBFRAMES || min_samples_per_subframe < (1usize << BLOCK_MIN_BITS) {
            return None;
        }

        let mut mdcts = Vec::with_capacity(BLOCK_MAX_BITS - BLOCK_MIN_BITS + 1);
        let mut windows = Vec::with_capacity(BLOCK_MAX_BITS - BLOCK_MIN_BITS + 1);
        for b in BLOCK_MIN_BITS..=BLOCK_MAX_BITS {
            mdcts.push(Mdct::new(2usize << b)?);
            windows.push(Mdct::sine_window(1usize << b));
        }

        let mut sin64 = [0.0f32; 33];
        for (i, slot) in sin64.iter_mut().enumerate() {
            *slot = ((i as f64) * PI / 64.0).sin() as f32;
        }

        let default_decorrelation = std::array::from_fn(|n| {
            if n < 7 {
                Vec::new()
            } else {
                (0..n * n)
                    .map(|i| {
                        let r = (i / n) as f64;
                        let k = (i % n) as f64;
                        let scale = (if k == 0.0 { 1.0 } else { 2.0 }) / n as f64;
                        ((scale.sqrt() * (PI * (r + 0.5) * k / n as f64).cos() * 256.0).round()
                            / 256.0) as f32
                    })
                    .collect()
            }
        });

        let mut chans = vec![Channel::default(); count];
        for ch in &mut chans {
            ch.prev_block_len = samples_per_frame;
        }

        let mut dec = Self {
            sample_rate: f.sample_rate as f64,
            channels: count,
            speakers: sp,
            block_align: f.block_align,
            bits_per_sample: bits,
            len_prefix,
            dynamic_range_compression,
            samples_per_frame,
            log2_frame_size,
            max_num_subframes,
            subframe_len_bits,
            max_subframe_len_bit,
            min_samples_per_subframe,
            num_sfb: Vec::new(),
            sfb_offsets: Vec::new(),
            sf_offsets: Vec::new(),
            chans,
            out: vec![vec![0.0; (1usize << BLOCK_MAX_BITS) * 3 / 2]; count],
            tmp: vec![0.0; 1usize << BLOCK_MAX_BITS],
            mdcts,
            windows,
            sin64,
            default_decorrelation,
            sf_vlc: Vlc::from_pairs(tables::WMAPRO_SCALE, -60, 8),
            sf_rl_vlc: Vlc::from_pairs(tables::WMAPRO_SCALE_RL, 0, 9),
            coef_vlc: [
                Vlc::from_lengths_in_order(
                    tables::WMAPRO_COEF_0_LENGTHS,
                    tables::WMAPRO_COEF_0_SYMBOLS,
                    0,
                    9,
                ),
                Vlc::from_pairs(tables::WMAPRO_COEF_1, 0, 9),
            ],
            vec4_vlc: Vlc::from_lengths_in_order(
                tables::WMAPRO_VEC_4_LENGTHS,
                tables::WMAPRO_VEC_4_SYMBOLS,
                -1,
                9,
            ),
            vec2_vlc: Vlc::from_pairs(tables::WMAPRO_VEC_2, -1, 9),
            vec1_vlc: Vlc::from_pairs(tables::WMAPRO_VEC_1, 0, 9),
            reservoir: BitReservoir::new(MAX_FRAME_BYTES),
            gb_pos: 0,
            frame_offset: 0,
            packet_sequence: 0,
            packet_loss: true,
            skip_frame: true,
            parsed_all_subframes: false,
            trim_start: 0,
            trim_end: 0,
            packet_ns,
            dynamic_range_control,
            drc_gain: 1.0,
            subframe_len: 0,
            channel_indexes: Vec::with_capacity(count),
            num_bands: 0,
            table_idx: 0,
            transmit_num_vec_coeffs: false,
            esc_len: 0,
            groups: vec![Group::default(); 8],
            num_groups: 0,
            pcm: Vec::new(),
            pcm_frames: 0,
            carried_frames: 0,
            previous_pts_ns: None,
            skipped_frames: 0,
            vals: [0; 4],
        };
        if !dec.set_up_bands(f.sample_rate, log2_max_subframes + 1) {
            return None;
        }
        Some(dec)
    }

    fn set_up_bands(&mut self, rate: usize, block_sizes: usize) -> bool {
        self.num_sfb = vec![0; block_sizes];
        self.sfb_offsets = vec![vec![0; MAX_BANDS + 1]; block_sizes];
        for i in 0..block_sizes {
            let len = self.samples_per_frame >> i;
            let mut band = 1usize;
            let mut x = 0usize;
            while x < MAX_BANDS - 1 && self.sfb_offsets[i][band - 1] < len {
                let mut offset = (len * 2 * tables::WMAPRO_CRITICAL_FREQS[x] as usize) / rate + 2;
                offset &= !3;
                if offset > self.sfb_offsets[i][band - 1] {
                    self.sfb_offsets[i][band] = offset;
                    band += 1;
                }
                if offset >= len {
                    break;
                }
                x += 1;
            }
            self.sfb_offsets[i][band - 1] = len;
            self.num_sfb[i] = band - 1;
            if self.num_sfb[i] == 0 {
                return false;
            }
        }
        self.sf_offsets = vec![vec![vec![0; MAX_BANDS]; block_sizes]; block_sizes];
        for i in 0..block_sizes {
            for b in 0..self.num_sfb[i] {
                let offset = ((self.sfb_offsets[i][b] + self.sfb_offsets[i][b + 1] - 1) << i) >> 1;
                for x in 0..block_sizes {
                    let mut v = 0usize;
                    while v < MAX_BANDS - 1 && (self.sfb_offsets[x][v + 1] << x) < offset {
                        v += 1;
                    }
                    self.sf_offsets[i][x][b] = v;
                }
            }
        }
        true
    }

    fn save_bits(&mut self, source: &mut MsbBits<'_>, count: usize, append: bool) {
        if !append {
            self.frame_offset = source.position & 7;
            self.reservoir.reset(self.frame_offset);
        }
        if count == 0 || !self.reservoir.fits(count) {
            self.packet_loss = true;
            return;
        }
        self.reservoir.append(source, count);
        self.gb_pos = self.frame_offset;
    }

    /// `first`: the call's first packet, whose time the call's output is stamped with.
    fn decode_packet(&mut self, buf: &[u8], first: bool) {
        let size = buf.len() * 8;
        let mut pgb = MsbBits::new(buf);
        let sequence = pgb.int(4);
        pgb.skip(2);
        let mut prev_bits = pgb.int(self.log2_frame_size);
        if !self.packet_loss && ((self.packet_sequence + 1) & 0xF) != sequence {
            self.packet_loss = true;
        }
        self.packet_sequence = sequence;

        let mut done = false;
        if prev_bits > 0 {
            let remaining = size.saturating_sub(pgb.position);
            if prev_bits >= remaining {
                prev_bits = remaining;
                done = true;
            }
            self.save_bits(&mut pgb, prev_bits, true);
            let mark = self.pcm_frames;
            if !self.packet_loss {
                let _ = self.decode_frame();
            }
            if first {
                self.carried_frames += self.pcm_frames - mark;
            }
        }
        if self.packet_loss {
            self.reservoir.reset(0);
            self.gb_pos = 0;
            self.packet_loss = false;
        }

        while !done {
            let remaining = size.saturating_sub(pgb.position);
            if self.len_prefix && remaining > self.log2_frame_size {
                let frame_size = pgb.peek(self.log2_frame_size) as usize;
                if frame_size > 0 && frame_size <= remaining {
                    self.save_bits(&mut pgb, frame_size, false);
                    if self.packet_loss {
                        return;
                    }
                    done = !self.decode_frame();
                } else {
                    done = true;
                }
            } else if !self.len_prefix && self.reservoir.bit_count > self.gb_pos {
                // Without length prefixes a frame is decoded once the next packet arrives.
                let mark = self.pcm_frames;
                done = !self.decode_frame();
                if first {
                    self.carried_frames += self.pcm_frames - mark;
                }
            } else {
                done = true;
            }
            if pgb.position > size {
                self.packet_loss = true;
            }
            if self.packet_loss {
                return;
            }
        }
        let remaining = size.saturating_sub(pgb.position);
        if remaining > 0 {
            self.save_bits(&mut pgb, remaining, false);
        }
    }

    fn decode_frame(&mut self) -> bool {
        let bit_count = self.reservoir.bit_count;
        let bytes = self.reservoir.bytes.clone();
        let mut gb = MsbBits::with_bounds(&bytes[..(bit_count + 7) >> 3], Some(bit_count), self.gb_pos);

        let start = gb.position;
        let len = if self.len_prefix {
            gb.int(self.log2_frame_size)
        } else {
            0
        };
        if !self.decode_tile_header(&mut gb) {
            self.gb_pos = gb.position;
            self.packet_loss = true;
            return false;
        }
        if self.channels > 1 && gb.bit() && gb.bit() {
            gb.skip(4 * self.channels * self.channels);
        }
        if self.dynamic_range_compression {
            gb.skip(8);
        }
        if gb.bit() {
            let bits = floor_log2(self.samples_per_frame * 2);
            if gb.bit() {
                self.trim_start = gb.int(bits);
            }
            if gb.bit() {
                self.trim_end = gb.int(bits);
            }
        } else {
            self.trim_start = 0;
            self.trim_end = 0;
        }

        self.parsed_all_subframes = false;
        for c in 0..self.channels {
            self.chans[c].decoded_samples = 0;
            self.chans[c].cur_subframe = 0;
            self.chans[c].reuse_sf = false;
        }
        while !self.parsed_all_subframes {
            if !self.decode_subframe(&mut gb, bit_count) || gb.exhausted() {
                self.gb_pos = gb.position;
                self.packet_loss = true;
                return false;
            }
        }
        self.emit_frame();
        for c in 0..self.channels {
            let half = self.samples_per_frame / 2;
            self.out[c].copy_within(self.samples_per_frame..self.samples_per_frame + half, 0);
        }

        if self.len_prefix {
            let used = gb.position - start;
            if len != used + 2 {
                self.gb_pos = gb.position;
                self.packet_loss = true;
                return false;
            }
            gb.skip(len - used - 1);
        } else {
            while gb.position < bit_count && !gb.bit() {}
        }
        let res = gb.bit();
        self.gb_pos = gb.position;
        res
    }

    fn emit_frame(&mut self) {
        let trim_start = self.trim_start;
        let trim_end = self.trim_end;
        self.trim_start = 0;
        self.trim_end = 0;

        if self.skip_frame {
            // The first frame after a reset only primes the overlap, but it has its time: the
            // output starts one frame after it.
            self.skip_frame = false;
            if self.pcm_frames == 0 {
                self.skipped_frames = self.samples_per_frame;
            }
            return;
        }
        let first = trim_start.min(self.samples_per_frame);
        let count = self.samples_per_frame - first - trim_end.min(self.samples_per_frame - first);
        if count == 0 {
            return;
        }
        let needed = (self.pcm_frames + count) * self.channels;
        if self.pcm.len() < needed {
            self.pcm.resize(needed, 0.0);
        }
        let target = if self.dynamic_range_control {
            self.compressor_gain(first, count)
        } else {
            1.0
        };
        let base = self.pcm_frames * self.channels;
        for c in 0..self.channels {
            for i in 0..count {
                self.pcm[base + i * self.channels + c] = self.out[c][first + i];
            }
        }
        if self.dynamic_range_control && (target != 1.0 || self.drc_gain != 1.0) {
            let step = (target - self.drc_gain) / count as f32;
            for c in 0..self.channels {
                let mut g = self.drc_gain;
                for i in 0..count {
                    self.pcm[base + i * self.channels + c] *= g;
                    g += step;
                }
            }
            self.drc_gain = target;
        }
        self.pcm_frames += count;
    }

    fn compressor_gain(&self, first: usize, count: usize) -> f32 {
        let mut rms = 0.0f32;
        let mut peak = 0.0f32;
        for c in 0..self.channels {
            let mut sum_sq = 0.0f64;
            let mut p = 0.0f32;
            for &s in &self.out[c][first..first + count] {
                sum_sq += (s as f64) * (s as f64);
                p = p.max(s.abs());
            }
            rms = rms.max((sum_sq / count as f64).sqrt() as f32);
            peak = peak.max(p);
        }
        if rms <= 1e-6 {
            return self.drc_gain;
        }
        let level = 20.0 * rms.log10();
        let (threshold, ratio, knee, makeup) = (-24.0f32, 3.0f32, 6.0f32, 6.0f32);
        let over = level - threshold;
        let reduction = if over >= knee / 2.0 {
            over * (1.0 - 1.0 / ratio)
        } else if over > -knee / 2.0 {
            let x = over + knee / 2.0;
            (1.0 - 1.0 / ratio) * x * x / (2.0 * knee)
        } else {
            0.0
        };
        let mut gain = 10.0f32.powf((makeup - reduction) / 20.0);
        let ceiling = 0.891f32;
        if peak * gain > ceiling {
            gain = ceiling / peak;
        }
        if gain < self.drc_gain {
            gain
        } else {
            self.drc_gain + (gain - self.drc_gain) * 0.1
        }
    }

    fn decode_tile_header(&mut self, gb: &mut MsbBits<'_>) -> bool {
        let mut num_samples = vec![0usize; self.channels];
        let mut contains = vec![false; self.channels];
        let mut channels_for_cur = self.channels;
        let mut min_channel_len = 0usize;
        for c in 0..self.channels {
            self.chans[c].num_subframes = 0;
        }
        let fixed = self.max_num_subframes == 1 || gb.bit();
        loop {
            for c in 0..self.channels {
                if num_samples[c] == min_channel_len {
                    contains[c] = fixed
                        || channels_for_cur == 1
                        || min_channel_len == self.samples_per_frame - self.min_samples_per_subframe
                        || gb.bit();
                } else {
                    contains[c] = false;
                }
            }
            let Some(len) = self.decode_subframe_length(gb, min_channel_len) else {
                return false;
            };
            min_channel_len += len;
            for c in 0..self.channels {
                if contains[c] {
                    if self.chans[c].num_subframes >= MAX_SUBFRAMES {
                        return false;
                    }
                    let idx = self.chans[c].num_subframes;
                    self.chans[c].subframe_len[idx] = len;
                    num_samples[c] += len;
                    self.chans[c].num_subframes += 1;
                    if num_samples[c] > self.samples_per_frame {
                        return false;
                    }
                } else if num_samples[c] <= min_channel_len {
                    if num_samples[c] < min_channel_len {
                        channels_for_cur = 0;
                        min_channel_len = num_samples[c];
                    }
                    channels_for_cur += 1;
                }
            }
            if min_channel_len >= self.samples_per_frame {
                break;
            }
        }
        for c in 0..self.channels {
            let mut offset = 0usize;
            for i in 0..self.chans[c].num_subframes {
                self.chans[c].subframe_offset[i] = offset;
                offset += self.chans[c].subframe_len[i];
            }
        }
        true
    }

    fn decode_subframe_length(&self, gb: &mut MsbBits<'_>, offset: usize) -> Option<usize> {
        if offset == self.samples_per_frame - self.min_samples_per_subframe {
            return Some(self.min_samples_per_subframe);
        }
        if gb.bits_left() < 1 {
            return None;
        }
        let mut shift = 0usize;
        if self.max_subframe_len_bit {
            if gb.bit() {
                shift = 1 + gb.int(self.subframe_len_bits - 1);
            }
        } else {
            shift = gb.int(self.subframe_len_bits);
        }
        let len = self.samples_per_frame.checked_shr(shift as u32).unwrap_or(0);
        if len < self.min_samples_per_subframe || len > self.samples_per_frame {
            return None;
        }
        Some(len)
    }

    fn decode_subframe(&mut self, gb: &mut MsbBits<'_>, bit_count: usize) -> bool {
        let mut offset = self.samples_per_frame;
        let mut len = self.samples_per_frame;
        let mut total_samples = self.samples_per_frame * self.channels;
        for c in 0..self.channels {
            self.chans[c].grouped = false;
            if offset > self.chans[c].decoded_samples {
                offset = self.chans[c].decoded_samples;
                len = self.chans[c].subframe_len[self.chans[c].cur_subframe];
            }
        }
        self.channel_indexes.clear();
        for c in 0..self.channels {
            total_samples -= self.chans[c].decoded_samples;
            if offset == self.chans[c].decoded_samples
                && len == self.chans[c].subframe_len[self.chans[c].cur_subframe]
            {
                total_samples -= len;
                self.chans[c].decoded_samples += len;
                self.channel_indexes.push(c);
            }
        }
        if total_samples == 0 {
            self.parsed_all_subframes = true;
        }

        self.table_idx = floor_log2(self.samples_per_frame / len);
        if self.table_idx >= self.num_sfb.len() {
            return false;
        }
        self.num_bands = self.num_sfb[self.table_idx];
        let position = offset + self.samples_per_frame / 2;
        for &c in &self.channel_indexes {
            self.chans[c].coeffs = position;
        }
        self.subframe_len = len;
        self.esc_len = floor_log2(len - 1) + 1;

        if gb.bit() {
            let mut fill = gb.int(2);
            if fill == 0 {
                let bits = gb.int(4);
                fill = gb.int(bits) + 1;
            }
            if gb.position + fill > bit_count {
                return false;
            }
            gb.skip(fill);
        }
        if gb.bit() {
            return false;
        }
        if !self.decode_channel_transform(gb) {
            return false;
        }

        let mut transmit = false;
        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            let t = gb.bit();
            self.chans[c].transmit_coefs = t;
            transmit = transmit || t;
        }

        if transmit {
            let mut quant_step = ((90 * self.bits_per_sample) >> 4) as i32;
            self.transmit_num_vec_coeffs = gb.bit();
            if self.transmit_num_vec_coeffs {
                let bits = floor_log2(len.div_ceil(4)) + 1;
                for i in 0..self.channel_indexes.len() {
                    let c = self.channel_indexes[i];
                    let n = gb.int(bits) << 2;
                    if n > len {
                        return false;
                    }
                    self.chans[c].num_vec_coeffs = n;
                }
            } else {
                for i in 0..self.channel_indexes.len() {
                    let c = self.channel_indexes[i];
                    self.chans[c].num_vec_coeffs = len;
                }
            }
            let mut step = gb.read_signed(6);
            quant_step += step;
            if step == -32 || step == 31 {
                let negative = step == -32;
                let mut quant = 0i32;
                while gb.position + 5 < bit_count {
                    step = gb.int(5) as i32;
                    if step != 31 {
                        break;
                    }
                    quant += 31;
                }
                quant_step += if negative { -(quant + step) } else { quant + step };
            }
            if self.channel_indexes.len() == 1 {
                self.chans[self.channel_indexes[0]].quant_step = quant_step;
            } else {
                let modifier_len = gb.int(3);
                for i in 0..self.channel_indexes.len() {
                    let c = self.channel_indexes[i];
                    self.chans[c].quant_step = quant_step;
                    if gb.bit() {
                        self.chans[c].quant_step += if modifier_len > 0 {
                            gb.int(modifier_len) as i32 + 1
                        } else {
                            1
                        };
                    }
                }
            }
            if !self.decode_scale_factors(gb) {
                return false;
            }
        }

        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            let coeff_pos = self.chans[c].coeffs;
            if self.chans[c].transmit_coefs && gb.position < bit_count {
                let _ = self.decode_coefficients(gb, c);
            } else {
                self.out[c][coeff_pos..coeff_pos + len].fill(0.0);
            }
        }

        if transmit {
            let mdct_idx = floor_log2(len) - BLOCK_MIN_BITS;
            self.inverse_channel_transform();
            let scale = -2.0 / len as f32 / ((1u64 << (self.bits_per_sample - 1)) as f64) as f32;
            for i in 0..self.channel_indexes.len() {
                let c = self.channel_indexes[i];
                let ch = &self.chans[c];
                let coeff_pos = ch.coeffs;
                let sf = &ch.saved_scale_factors[ch.current];
                for (b, &sf_b) in sf.iter().enumerate().take(self.num_bands) {
                    let start = self.sfb_offsets[self.table_idx][b];
                    let end = self.sfb_offsets[self.table_idx][b + 1].min(len);
                    if end <= start {
                        continue;
                    }
                    let exponent =
                        ch.quant_step - (ch.max_scale_factor - sf_b) * ch.scale_factor_step;
                    let quant = 10.0f64.powf(exponent as f64 / 20.0) as f32;
                    for y in start..end {
                        self.tmp[y] = self.out[c][coeff_pos + y] * quant;
                    }
                }
                self.mdcts[mdct_idx].inverse_half(
                    &self.tmp[..len],
                    &mut self.out[c][coeff_pos..coeff_pos + len],
                    scale,
                );
            }
        }

        self.window();
        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            if self.chans[c].cur_subframe >= self.chans[c].num_subframes {
                return false;
            }
            self.chans[c].cur_subframe += 1;
        }
        true
    }

    fn window(&mut self) {
        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            let mut win_len = self.chans[c].prev_block_len;
            let mut start = self.chans[c].coeffs - win_len / 2;
            if self.subframe_len < win_len {
                start += (win_len - self.subframe_len) / 2;
                win_len = self.subframe_len;
            }
            let half = win_len / 2;
            let win = &self.windows[floor_log2(win_len) - BLOCK_MIN_BITS];
            let x = &mut self.out[c];
            for k in 0..half {
                let q = win_len - 1 - k;
                let s0 = x[start + k];
                let s1 = x[start + q];
                let wi = win[k];
                let wj = win[q];
                x[start + k] = s0 * wj - s1 * wi;
                x[start + q] = s0 * wi + s1 * wj;
            }
            self.chans[c].prev_block_len = self.subframe_len;
        }
    }

    fn decode_channel_transform(&mut self, gb: &mut MsbBits<'_>) -> bool {
        self.num_groups = 0;
        if self.channels <= 1 {
            return true;
        }
        if gb.bit() {
            return false;
        }
        let mut remaining = self.channel_indexes.len();
        while remaining > 0 && self.num_groups < self.channel_indexes.len() {
            let mut g = Group::default();
            if remaining > 2 {
                for &c in &self.channel_indexes {
                    if !self.chans[c].grouped && gb.bit() {
                        g.members[g.num_channels] = c;
                        g.num_channels += 1;
                        self.chans[c].grouped = true;
                    }
                }
            } else {
                g.num_channels = remaining;
                let mut k = 0usize;
                for &c in &self.channel_indexes {
                    if !self.chans[c].grouped && k < 8 {
                        g.members[k] = c;
                        k += 1;
                    }
                    self.chans[c].grouped = true;
                }
            }
            let n = g.num_channels;
            if n == 2 {
                if gb.bit() {
                    if gb.bit() {
                        return false;
                    }
                } else {
                    g.transform = true;
                    let v = if self.channels == 2 { 1.0 } else { 0.70703125 };
                    g.matrix[0] = v;
                    g.matrix[1] = -v;
                    g.matrix[2] = v;
                    g.matrix[3] = v;
                }
            } else if n > 2 && gb.bit() {
                g.transform = true;
                if gb.bit() {
                    self.decode_decorrelation_matrix(gb, &mut g);
                } else if n <= 6 {
                    let start = tables::WMAPRO_DECORRELATION_START[n];
                    g.matrix[..n * n]
                        .copy_from_slice(&tables::WMAPRO_DECORRELATION[start..start + n * n]);
                } else {
                    g.matrix[..n * n].copy_from_slice(&self.default_decorrelation[n][..n * n]);
                }
            }
            if g.transform {
                if !gb.bit() {
                    for b in 0..self.num_bands {
                        g.transform_band[b] = gb.bit();
                    }
                } else {
                    for b in 0..self.num_bands {
                        g.transform_band[b] = true;
                    }
                }
            }
            remaining -= n;
            self.groups[self.num_groups] = g;
            self.num_groups += 1;
        }
        true
    }

    fn decode_decorrelation_matrix(&self, gb: &mut MsbBits<'_>, g: &mut Group) {
        let n = g.num_channels;
        g.matrix[..n * n].fill(0.0);
        let mut rotation = vec![0usize; n * (n - 1) / 2];
        for r in &mut rotation {
            *r = gb.int(6);
        }
        for i in 0..n {
            g.matrix[n * i + i] = if gb.bit() { 1.0 } else { -1.0 };
        }
        let mut offset = 0usize;
        for i in 1..n {
            for x in 0..i {
                for y in 0..=i {
                    let v1 = g.matrix[x * n + y];
                    let v2 = g.matrix[i * n + y];
                    let a = rotation[offset + x];
                    let (sinv, cosv) = if a < 32 {
                        (self.sin64[a], self.sin64[32 - a])
                    } else {
                        (self.sin64[64 - a], -self.sin64[a - 32])
                    };
                    g.matrix[y + x * n] = v1 * sinv - v2 * cosv;
                    g.matrix[y + i * n] = v1 * cosv + v2 * sinv;
                }
            }
            offset += i;
        }
    }

    fn inverse_channel_transform(&mut self) {
        let mut data = [0.0f32; 8];
        for gi in 0..self.num_groups {
            if !self.groups[gi].transform {
                continue;
            }
            let g = &self.groups[gi];
            let n = g.num_channels;
            let starts: [usize; 8] = std::array::from_fn(|k| {
                if k < n {
                    self.chans[g.members[k]].coeffs
                } else {
                    0
                }
            });
            for b in 0..self.num_bands {
                let start = self.sfb_offsets[self.table_idx][b];
                let end = self.sfb_offsets[self.table_idx][b + 1].min(self.subframe_len);
                if end <= start {
                    continue;
                }
                if g.transform_band[b] {
                    for y in start..end {
                        for k in 0..n {
                            data[k] = self.out[g.members[k]][starts[k] + y];
                        }
                        for (k, &start_k) in starts.iter().enumerate().take(n) {
                            let mut sum = 0.0f32;
                            for (m, &data_m) in data.iter().enumerate().take(n) {
                                sum += data_m * g.matrix[k * n + m];
                            }
                            self.out[g.members[k]][start_k + y] = sum;
                        }
                    }
                } else if self.channels == 2 {
                    let v = 181.0 / 128.0;
                    for (k, &start_k) in starts.iter().enumerate().take(n.min(2)) {
                        for y in start..end {
                            self.out[g.members[k]][start_k + y] *= v;
                        }
                    }
                }
            }
        }
    }

    fn decode_scale_factors(&mut self, gb: &mut MsbBits<'_>) -> bool {
        for idx_c in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[idx_c];
            let mut ch = self.chans[c].clone();
            ch.current = if ch.scale_factor_idx == 0 { 1 } else { 0 };
            if ch.reuse_sf {
                let map = &self.sf_offsets[self.table_idx][ch.table_idx];
                for (b, &mapped_b) in map.iter().enumerate().take(self.num_bands) {
                    ch.saved_scale_factors[ch.current][b] = ch.saved_scale_factors[ch.scale_factor_idx][mapped_b];
                }
            }
            if ch.cur_subframe == 0 || gb.bit() {
                if !ch.reuse_sf {
                    ch.scale_factor_step = gb.int(2) as i32 + 1;
                    let mut value = 45 / ch.scale_factor_step;
                    for b in 0..self.num_bands {
                        let delta = self.sf_vlc.read(gb);
                        if delta == Vlc::INVALID {
                            return false;
                        }
                        value += delta;
                        ch.saved_scale_factors[ch.current][b] = value;
                    }
                } else {
                    let mut i = 0usize;
                    while i < self.num_bands {
                        let idx = self.sf_rl_vlc.read(gb);
                        if idx < 0 {
                            return false;
                        }
                        let idxu = idx as usize;
                        let (skip, value, negative) = if idxu == 0 {
                            let code = gb.int(14);
                            ((code & 0x3F) >> 1, (code >> 6) as i32, (code & 1) == 0)
                        } else if idxu == 1 {
                            break;
                        } else {
                            (
                                tables::WMAPRO_SCALE_RL_RUN[idxu] as usize,
                                tables::WMAPRO_SCALE_RL_LEVEL[idxu],
                                !gb.bit(),
                            )
                        };
                        i += skip;
                        if i >= self.num_bands {
                            return false;
                        }
                        ch.saved_scale_factors[ch.current][i] += if negative { -value } else { value };
                        i += 1;
                    }
                }
                ch.scale_factor_idx = ch.current;
                ch.table_idx = self.table_idx;
                ch.reuse_sf = true;
            }
            ch.max_scale_factor = ch.saved_scale_factors[ch.current][..self.num_bands]
                .iter()
                .copied()
                .max()
                .unwrap_or(0);
            self.chans[c] = ch;
        }
        true
    }

    #[inline]
    fn large_value(gb: &mut MsbBits<'_>) -> usize {
        let mut n = 8usize;
        if gb.bit() {
            n += 8;
            if gb.bit() {
                n += 8;
                if gb.bit() {
                    n += 7;
                }
            }
        }
        gb.int(n)
    }

    fn decode_coefficients(&mut self, gb: &mut MsbBits<'_>, c: usize) -> bool {
        let table = if gb.bit() { 1 } else { 0 };
        let vlc = &self.coef_vlc[table];
        let coeff_pos = self.chans[c].coeffs;
        let num_vec = self.chans[c].num_vec_coeffs;
        let mut cur = 0usize;
        let mut zeros = 0usize;
        let mut run_level = false;

        while (self.transmit_num_vec_coeffs || !run_level) && cur + 3 < num_vec {
            let idx = self.vec4_vlc.read(gb);
            if idx < 0 {
                if idx == Vlc::INVALID {
                    return false;
                }
                let mut i = 0usize;
                while i < 4 {
                    let pair = self.vec2_vlc.read(gb);
                    if pair < 0 {
                        if pair == Vlc::INVALID {
                            return false;
                        }
                        let mut v0 = self.vec1_vlc.read(gb);
                        if v0 == 100 {
                            v0 += Self::large_value(gb) as i32;
                        }
                        let mut v1 = self.vec1_vlc.read(gb);
                        if v1 == 100 {
                            v1 += Self::large_value(gb) as i32;
                        }
                        if v0 < 0 || v1 < 0 {
                            return false;
                        }
                        self.vals[i] = v0;
                        self.vals[i + 1] = v1;
                    } else {
                        self.vals[i] = pair >> 4;
                        self.vals[i + 1] = pair & 0xF;
                    }
                    i += 2;
                }
            } else {
                self.vals[0] = idx >> 12;
                self.vals[1] = (idx >> 8) & 0xF;
                self.vals[2] = (idx >> 4) & 0xF;
                self.vals[3] = idx & 0xF;
            }
            for &val in &self.vals {
                if val != 0 {
                    let fval = val as f32;
                    self.out[c][coeff_pos + cur] = if gb.bit() { fval } else { -fval };
                    zeros = 0;
                } else {
                    self.out[c][coeff_pos + cur] = 0.0;
                    zeros += 1;
                    if zeros > (self.subframe_len >> 8) {
                        run_level = true;
                    }
                }
                cur += 1;
            }
        }

        if cur >= self.subframe_len {
            return true;
        }
        self.out[c][coeff_pos + cur..coeff_pos + self.subframe_len].fill(0.0);
        let (runs, levels): (&[u16], &[f32]) = if table == 1 {
            (tables::WMAPRO_COEF_1_RUN, tables::WMAPRO_COEF_1_LEVEL)
        } else {
            (tables::WMAPRO_COEF_0_RUN, tables::WMAPRO_COEF_0_LEVEL)
        };
        let mask = self.subframe_len - 1;
        let mut offset = cur;
        while offset < self.subframe_len {
            let code = vlc.read(gb);
            if code > 1 {
                let cu = code as usize;
                offset += runs[cu] as usize;
                self.out[c][coeff_pos + (offset & mask)] =
                    if gb.bit() { levels[cu] } else { -levels[cu] };
            } else if code == 1 {
                break;
            } else if code == 0 {
                let level = Self::large_value(gb) as f32;
                if gb.bit() {
                    if gb.bit() {
                        if gb.bit() {
                            return false;
                        }
                        offset += gb.int(self.esc_len) + 4;
                    } else {
                        offset += gb.int(2) + 1;
                    }
                }
                self.out[c][coeff_pos + (offset & mask)] = if gb.bit() { level } else { -level };
            } else {
                return false;
            }
            offset += 1;
            if gb.exhausted() {
                return false;
            }
        }
        offset <= self.subframe_len
    }
}

impl AudioDecoder for WmaProDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn pre_roll_ns(&self) -> i64 {
        self.packet_ns
            + ((3 * self.samples_per_frame) as f64 / self.sample_rate * 1_000_000_000.0) as i64
    }


    /// A packet's time is the output time of the first frame that starts in it. A frame completed by
    /// this packet's leading bits comes before that time; without length prefixes every frame waits
    /// for the next packet, so the output starts at the previous packet's time. A skipped priming
    /// frame at the start moves the output one frame later.
    fn output_pts_ns(&mut self, input_pts_ns: i64, _frames: usize) -> i64 {
        let ns = |frames: usize| (frames as f64 * 1e9 / self.sample_rate).round() as i64;
        let carried = input_pts_ns - ns(self.carried_frames);
        let held = if self.len_prefix { None } else { self.previous_pts_ns };
        self.previous_pts_ns = Some(input_pts_ns);
        held.unwrap_or(carried) + ns(self.skipped_frames)
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.pcm_frames = 0;
        self.carried_frames = 0;
        self.skipped_frames = 0;
        let mut offset = 0usize;
        while offset + self.block_align <= packet.len() {
            self.decode_packet(&packet[offset..offset + self.block_align], offset == 0);
            offset += self.block_align;
        }
        if self.pcm_frames == 0 {
            return None;
        }
        Some(&self.pcm[..self.pcm_frames * self.channels])
    }

    fn reset(&mut self) {
        for c in 0..self.channels {
            self.out[c][..self.samples_per_frame].fill(0.0);
        }
        self.packet_loss = true;
        self.skip_frame = true;
        self.drc_gain = 1.0;
        self.previous_pts_ns = None;
        self.reservoir.reset(0);
        self.gb_pos = 0;
    }
}

#[inline]
fn floor_log2(v: usize) -> usize {
    if v <= 1 {
        0
    } else {
        usize::BITS as usize - 1 - v.leading_zeros() as usize
    }
}
