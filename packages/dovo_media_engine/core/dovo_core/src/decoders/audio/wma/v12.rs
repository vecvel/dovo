//! WMA 7 (0x0160) and WMA 8 (0x0161) software decoder.

use super::format::{PacketClock, WmaCodec, WmaFormat};
use super::tables;
use crate::decoders::audio::bits::{MsbBits, Vlc};
use crate::decoders::audio::mdct::Mdct;
use crate::decoders::audio::speakers;
use crate::decoders::audio::AudioDecoder;

const NOISE_SIZE: usize = 8192;
const BLOCK_MAX: usize = 2048;
const MAX_SUPERFRAME: usize = 32768;
/// Frames decoded after a reset before output is valid: the overlapped window of a frame spans
/// the two frames before it (the reference decodes start with the third frame's output, and
/// stamp it with that frame's packet time).
const DELAY_FRAMES: usize = 2;

pub struct WmaDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    version: usize,
    block_align: usize,
    use_exp_vlc: bool,
    use_bit_reservoir: bool,
    use_variable_block_len: bool,
    use_noise_coding: bool,
    frame_len_bits: usize,
    frame_len: usize,
    block_sizes: usize,
    byte_offset_bits: usize,

    exponent_sizes: [usize; 5],
    exponent_bands: [[usize; 25]; 5],
    high_band_start: [usize; 5],
    coefs_start: usize,
    coefs_end: [usize; 5],
    exponent_high_sizes: [usize; 5],
    exponent_high_bands: [[usize; 16]; 5],

    coef_vlc: [Vlc; 2],
    run_table: [Vec<usize>; 2],
    level_table: [Vec<f32>; 2],
    exp_vlc: Option<Vlc>,
    gain_vlc: Option<Vlc>,

    noise_table: Vec<f32>,
    noise_index: usize,
    noise_mult: f32,

    lsp_cos: Vec<f32>,
    pow_table: [f32; 156],

    reset_block_lengths: bool,
    block_len_bits: usize,
    next_block_len_bits: usize,
    prev_block_len_bits: usize,
    block_len: usize,
    block_pos: usize,
    ms_stereo: bool,
    channel_coded: [bool; 2],
    exponents_bsize: [usize; 2],
    exponents_initialized: [bool; 2],
    max_exponent: [f32; 2],
    high_band_coded: [[bool; 16]; 2],
    high_band_values: [[i32; 16]; 2],
    high_power: [f32; 16],

    exponents: [Vec<f32>; 2],
    coefs1: [Vec<f32>; 2],
    coefs: [Vec<f32>; 2],
    frame_out: [Vec<f32>; 2],
    output: Vec<f32>,
    mdcts: Vec<Mdct>,
    windows: Vec<Vec<f32>>,

    last_superframe: Vec<u8>,
    last_superframe_len: usize,
    last_bit_offset: usize,

    clock: PacketClock,
    pcm: Vec<f32>,
    pcm_frames: usize,
    priming_frames: usize,
    packet_ns: i64,
}

impl WmaDecoder {
    pub fn new(f: &WmaFormat) -> Option<Self> {
        if (f.codec != WmaCodec::V1 && f.codec != WmaCodec::V2)
            || f.sample_rate > 50000
            || f.channels == 0
            || f.channels > 2
            || f.bit_rate == 0
            || f.block_align == 0
        {
            return None;
        }
        let sp = speakers::wave_default(f.channels)?.to_vec();
        let version = if f.codec == WmaCodec::V1 { 1 } else { 2 };
        let packet_ns = if f.bit_rate > 0 {
            ((f.block_align * 8) as f64 / f.bit_rate as f64 * 1_000_000_000.0) as i64
        } else {
            0
        };

        let flags2 = if version == 1 {
            f.extra16(2)
        } else {
            f.extra16(4)
        }
        .unwrap_or(0);
        let use_exp_vlc = (flags2 & 1) != 0;
        let use_bit_reservoir = (flags2 & 2) != 0;
        let mut variable = (flags2 & 4) != 0;
        if version == 2 && f.extra.len() >= 8 && f.extra16(4) == Some(0xD) && variable {
            variable = false;
        }
        let use_variable_block_len = variable;

        let frame_len_bits = WmaFormat::frame_length_bits(f.sample_rate, version, 0);
        if !(7..=11).contains(&frame_len_bits) {
            return None;
        }
        let frame_len = 1usize << frame_len_bits;
        let block_sizes = if variable {
            let mut nb = ((flags2 >> 3) & 3) + 1;
            if f.bit_rate / f.channels >= 32000 {
                nb += 2;
            }
            nb = nb.min(frame_len_bits - 7);
            nb + 1
        } else {
            1
        };

        let mut sample_rate1 = f.sample_rate;
        if version == 2 {
            for &rate in &[44100, 22050, 16000, 11025, 8000] {
                if sample_rate1 >= rate {
                    sample_rate1 = rate;
                    break;
                }
            }
        }
        let bps = f.bit_rate as f32 / (f.channels * f.sample_rate) as f32;
        let bps1 = if f.channels == 2 { bps * 1.6 } else { bps };
        let mut table = 2usize;
        if f.sample_rate >= 32000 {
            if bps1 < 0.72 {
                table = 0;
            } else if bps1 < 1.16 {
                table = 1;
            }
        }

        let mut vlcs = Vec::with_capacity(2);
        let mut runs = Vec::with_capacity(2);
        let mut levels = Vec::with_capacity(2);
        for k in 0..2 {
            let (codes, lengths, lvl_counts) = tables::WMA_COEF[table * 2 + k];
            vlcs.push(Vlc::from_codes(codes, lengths, None, 9));
            let mut run = vec![0usize; codes.len()];
            let mut level = vec![0.0f32; codes.len()];
            let mut i = 2usize;
            let mut value = 1.0f32;
            let mut li = 0usize;
            while i < codes.len() && li < lvl_counts.len() {
                for j in 0..(lvl_counts[li] as usize) {
                    if i >= codes.len() {
                        break;
                    }
                    run[i] = j;
                    level[i] = value;
                    i += 1;
                }
                li += 1;
                value += 1.0;
            }
            runs.push(run);
            levels.push(level);
        }
        let coef_vlc = [vlcs.remove(0), vlcs.remove(0)];
        let run_table = [runs.remove(0), runs.remove(0)];
        let level_table = [levels.remove(0), levels.remove(0)];

        let exp_vlc = if use_exp_vlc {
            Some(Vlc::from_codes(
                tables::WMA_SCALE_FACTOR_CODES,
                tables::WMA_SCALE_FACTOR_LENGTHS,
                None,
                9,
            ))
        } else {
            None
        };

        let cos_step = std::f64::consts::PI / (1usize << frame_len_bits) as f64;
        let lsp_cos: Vec<f32> = (0..(1usize << frame_len_bits))
            .map(|i| (2.0 * (cos_step * i as f64).cos()) as f32)
            .collect();

        let mut mdcts = Vec::with_capacity(block_sizes);
        let mut windows = Vec::with_capacity(block_sizes);
        for k in 0..block_sizes {
            let length = (1usize << frame_len_bits) >> k;
            mdcts.push(Mdct::new(2 * length)?);
            windows.push(Mdct::sine_window(length));
        }

        let byte_offset_bits = floor_log2((bps * frame_len as f32 / 8.0 + 0.5) as usize) + 2;
        if byte_offset_bits + 3 > 25 {
            return None;
        }

        let mut use_noise_coding = true;
        let mut high_freq = f.sample_rate as f32 * 0.5;
        match sample_rate1 {
            44100 => {
                if bps1 >= 0.61 {
                    use_noise_coding = false;
                } else {
                    high_freq *= 0.4;
                }
            }
            22050 => {
                if bps1 >= 1.16 {
                    use_noise_coding = false;
                } else if bps1 >= 0.72 {
                    high_freq *= 0.7;
                } else {
                    high_freq *= 0.6;
                }
            }
            16000 => {
                high_freq *= if bps > 0.5 { 0.5 } else { 0.3 };
            }
            11025 => {
                high_freq *= 0.7;
            }
            8000 => {
                if bps <= 0.625 {
                    high_freq *= 0.5;
                } else if bps > 0.75 {
                    use_noise_coding = false;
                } else {
                    high_freq *= 0.65;
                }
            }
            _ => {
                if bps >= 0.8 {
                    high_freq *= 0.75;
                } else if bps >= 0.6 {
                    high_freq *= 0.6;
                } else {
                    high_freq *= 0.5;
                }
            }
        }
        let gain_vlc = if use_noise_coding {
            Some(Vlc::from_pairs(tables::WMA_NOISE_GAIN, -18, 9))
        } else {
            None
        };

        let mut noise_table = vec![0.0f32; NOISE_SIZE];
        let noise_mult = if use_exp_vlc { 0.02 } else { 0.04 };
        if use_noise_coding {
            let mut seed = 1u32;
            let norm = (1.0f64 / (1u64 << 31) as f64 * 3.0f64.sqrt() * noise_mult as f64) as f32;
            for slot in &mut noise_table {
                seed = seed.wrapping_mul(314159).wrapping_add(1);
                *slot = (seed as i32) as f32 * norm;
            }
        }

        let mut pow_table = [0.0f32; 156];
        for (idx, slot) in pow_table.iter_mut().enumerate() {
            let i = idx as i32 - 60;
            *slot = 10.0f64.powf(i as f64 / 16.0) as f32;
        }

        let mut dec = Self {
            sample_rate: f.sample_rate as f64,
            channels: f.channels,
            speakers: sp,
            version,
            block_align: f.block_align,
            use_exp_vlc,
            use_bit_reservoir,
            use_variable_block_len,
            use_noise_coding,
            frame_len_bits,
            frame_len,
            block_sizes,
            byte_offset_bits,
            exponent_sizes: [0; 5],
            exponent_bands: [[0; 25]; 5],
            high_band_start: [0; 5],
            coefs_start: 0,
            coefs_end: [0; 5],
            exponent_high_sizes: [0; 5],
            exponent_high_bands: [[0; 16]; 5],
            coef_vlc,
            run_table,
            level_table,
            exp_vlc,
            gain_vlc,
            noise_table,
            noise_index: 0,
            noise_mult,
            lsp_cos,
            pow_table,
            reset_block_lengths: true,
            block_len_bits: frame_len_bits,
            next_block_len_bits: frame_len_bits,
            prev_block_len_bits: frame_len_bits,
            block_len: 0,
            block_pos: 0,
            ms_stereo: false,
            channel_coded: [false; 2],
            exponents_bsize: [0; 2],
            exponents_initialized: [false; 2],
            max_exponent: [1.0, 1.0],
            high_band_coded: [[false; 16]; 2],
            high_band_values: [[0; 16]; 2],
            high_power: [0.0; 16],
            exponents: [vec![0.0; BLOCK_MAX], vec![0.0; BLOCK_MAX]],
            coefs1: [vec![0.0; BLOCK_MAX], vec![0.0; BLOCK_MAX]],
            coefs: [vec![0.0; BLOCK_MAX], vec![0.0; BLOCK_MAX]],
            frame_out: [vec![0.0; BLOCK_MAX * 2], vec![0.0; BLOCK_MAX * 2]],
            output: vec![0.0; BLOCK_MAX * 2],
            mdcts,
            windows,
            last_superframe: vec![0; MAX_SUPERFRAME + 16],
            last_superframe_len: 0,
            last_bit_offset: 0,
            // The original encoder's packet times count in the two frames that prime the decoder.
            clock: PacketClock::new(frame_len, f.sample_rate as f64, 0, DELAY_FRAMES),
            pcm: Vec::new(),
            pcm_frames: 0,
            priming_frames: DELAY_FRAMES,
            packet_ns,
        };
        dec.set_up_bands(f.sample_rate, high_freq);
        Some(dec)
    }

    fn set_up_bands(&mut self, rate: usize, high_freq: f32) {
        self.coefs_start = if self.version == 1 { 3 } else { 0 };
        for k in 0..self.block_sizes {
            let block_len = self.frame_len >> k;
            if self.version == 1 {
                let mut lpos = 0usize;
                let mut i = 0usize;
                while i < 25 {
                    let pos = ((block_len * 2 * tables::WMA_CRITICAL_FREQS[i] as usize + (rate >> 1)) / rate)
                        .min(block_len);
                    self.exponent_bands[0][i] = pos - lpos;
                    if pos >= block_len {
                        i += 1;
                        break;
                    }
                    lpos = pos;
                    i += 1;
                }
                self.exponent_sizes[0] = i;
            } else {
                let a = self.frame_len_bits - 7 - k;
                let table: Option<&[i32]> = if a < 3 {
                    if rate >= 44100 {
                        Some(tables::WMA_EXPONENT_BANDS_44100[a])
                    } else if rate >= 32000 {
                        Some(tables::WMA_EXPONENT_BANDS_32000[a])
                    } else if rate >= 22050 {
                        Some(tables::WMA_EXPONENT_BANDS_22050[a])
                    } else {
                        None
                    }
                } else {
                    None
                };
                if let Some(table) = table {
                    let n = table[0] as usize;
                    for i in 0..n {
                        self.exponent_bands[k][i] = table[1 + i] as usize;
                    }
                    self.exponent_sizes[k] = n;
                } else {
                    let mut j = 0usize;
                    let mut lpos = 0usize;
                    for &cf in &tables::WMA_CRITICAL_FREQS[..25] {
                        let mut pos = (block_len * 2 * cf as usize + (rate << 1)) / (4 * rate);
                        pos <<= 2;
                        pos = pos.min(block_len);
                        if pos > lpos {
                            self.exponent_bands[k][j] = pos - lpos;
                            j += 1;
                        }
                        if pos >= block_len {
                            break;
                        }
                        lpos = pos;
                    }
                    self.exponent_sizes[k] = j;
                }
            }
            self.coefs_end[k] = (self.frame_len - (self.frame_len * 9) / 100) >> k;
            self.high_band_start[k] = ((block_len * 2) as f32 * high_freq / rate as f32 + 0.5) as usize;
            let mut j = 0usize;
            let mut pos = 0usize;
            for i in 0..self.exponent_sizes[k] {
                let mut start = pos;
                pos += self.exponent_bands[k][i];
                let mut end = pos;
                start = start.max(self.high_band_start[k]);
                end = end.min(self.coefs_end[k]);
                if end > start && j < 16 {
                    self.exponent_high_bands[k][j] = end - start;
                    j += 1;
                }
            }
            self.exponent_high_sizes[k] = j;
        }
    }

    fn decode_superframe(&mut self, buf: &[u8]) -> bool {
        let size = buf.len();
        let mut gb = MsbBits::new(buf);
        if self.use_bit_reservoir {
            gb.skip(4);
            // The frames that start in this superframe: all but the last decode here, after the one
            // the previous superframe began (when its data is there).
            let starting = gb.int(4) as isize;
            let pending_adj = if self.last_superframe_len == 0 { 1 } else { 0 };
            let mut frames = starting - pending_adj;
            if frames <= 0 {
                if starting > 0 {
                    self.clock.own_frames_start();
                }
                if frames != 0
                    || gb.bits_left() <= 8
                    || self.last_superframe_len + size - 1 > MAX_SUPERFRAME
                {
                    return false;
                }
                self.last_superframe[self.last_superframe_len..self.last_superframe_len + size - 1]
                    .copy_from_slice(&buf[1..size]);
                self.last_superframe_len += size - 1;
                return true;
            }
            let bit_offset = gb.int(self.byte_offset_bits + 3);
            if bit_offset as isize > gb.bits_left() {
                return false;
            }
            if self.last_superframe_len > 0 {
                let extra_bytes = (bit_offset + 7) >> 3;
                if self.last_superframe_len + extra_bytes > MAX_SUPERFRAME {
                    return false;
                }
                let mut q = self.last_superframe_len;
                let mut left = bit_offset;
                while left > 7 {
                    self.last_superframe[q] = gb.read(8) as u8;
                    q += 1;
                    left -= 8;
                }
                if left > 0 {
                    self.last_superframe[q] = (gb.read(left) << (8 - left)) as u8;
                    q += 1;
                }
                self.last_superframe[q] = 0;
                let limit = self.last_superframe_len * 8 + bit_offset;
                let total_bytes = self.last_superframe_len + extra_bytes + 1;
                let sf_copy = self.last_superframe[..total_bytes].to_vec();
                let mut reader = MsbBits::with_bounds(&sf_copy, Some(limit), self.last_bit_offset);
                if !self.decode_frame(&mut reader) {
                    return false;
                }
                frames -= 1;
            }
            self.clock.own_frames_start();
            let start = bit_offset + 4 + 4 + self.byte_offset_bits + 3;
            if start >= MAX_SUPERFRAME * 8 || start > size * 8 {
                return false;
            }
            let mut reader = MsbBits::with_bounds(&buf[(start >> 3)..], None, start & 7);
            self.reset_block_lengths = true;
            for _ in 0..frames {
                if !self.decode_frame(&mut reader) {
                    return false;
                }
            }
            let mut pos = reader.position + (start & !7);
            self.last_bit_offset = pos & 7;
            pos >>= 3;
            if pos > size {
                return false;
            }
            let length = size - pos;
            if length > MAX_SUPERFRAME {
                return false;
            }
            self.last_superframe_len = length;
            if length > 0 {
                self.last_superframe[..length].copy_from_slice(&buf[pos..size]);
            }
            return true;
        }
        self.clock.own_frames_start();
        self.decode_frame(&mut gb)
    }

    fn decode_frame(&mut self, gb: &mut MsbBits<'_>) -> bool {
        self.clock.frame();
        self.block_pos = 0;
        loop {
            match self.decode_block(gb) {
                Some(last) if !gb.exhausted() => {
                    if last {
                        break;
                    }
                }
                _ => return false,
            }
        }
        let primed = self.priming_frames == 0;
        if !primed {
            self.priming_frames -= 1;
        }
        let emit = primed && self.clock.output(0);
        if emit {
            let needed = (self.pcm_frames + self.frame_len) * self.channels;
            if self.pcm.len() < needed {
                self.pcm.resize(needed, 0.0);
            }
        }
        for c in 0..self.channels {
            if emit {
                for i in 0..self.frame_len {
                    self.pcm[(self.pcm_frames + i) * self.channels + c] = self.frame_out[c][i];
                }
            }
            self.frame_out[c].copy_within(self.frame_len..self.frame_len * 2, 0);
            self.frame_out[c][self.frame_len..self.frame_len * 2].fill(0.0);
        }
        if emit {
            self.pcm_frames += self.frame_len;
        }
        true
    }

    fn decode_block(&mut self, gb: &mut MsbBits<'_>) -> Option<bool> {
        if self.use_variable_block_len {
            let n = floor_log2(self.block_sizes.saturating_sub(1)) + 1;
            if self.reset_block_lengths {
                self.reset_block_lengths = false;
                let prev = gb.int(n);
                if prev >= self.block_sizes {
                    return None;
                }
                self.prev_block_len_bits = self.frame_len_bits - prev;
                let cur = gb.int(n);
                if cur >= self.block_sizes {
                    return None;
                }
                self.block_len_bits = self.frame_len_bits - cur;
            } else {
                self.prev_block_len_bits = self.block_len_bits;
                self.block_len_bits = self.next_block_len_bits;
            }
            let next = gb.int(n);
            if next >= self.block_sizes {
                return None;
            }
            self.next_block_len_bits = self.frame_len_bits - next;
        } else {
            self.next_block_len_bits = self.frame_len_bits;
            self.prev_block_len_bits = self.frame_len_bits;
            self.block_len_bits = self.frame_len_bits;
        }
        if self.block_len_bits > self.frame_len_bits {
            return None;
        }
        let bsize = self.frame_len_bits - self.block_len_bits;
        if bsize >= self.block_sizes {
            return None;
        }
        self.block_len = 1usize << self.block_len_bits;
        if self.block_pos + self.block_len > self.frame_len {
            return None;
        }

        if self.channels == 2 {
            self.ms_stereo = gb.bit();
        }
        let mut any_coded = false;
        for c in 0..self.channels {
            self.channel_coded[c] = gb.bit();
            any_coded = any_coded || self.channel_coded[c];
        }
        if any_coded && !self.decode_spectrum(gb, bsize) {
            return None;
        }

        let n4 = self.block_len / 2;
        for c in 0..self.channels {
            if self.channel_coded[c] {
                self.mdcts[bsize].inverse(
                    &self.coefs[c][..self.block_len],
                    &mut self.output[..self.block_len * 2],
                    -1.0 / 32768.0,
                );
            } else if !(self.ms_stereo && c == 1) {
                self.output[..self.block_len * 2].fill(0.0);
            }
            let out_start = self.frame_len / 2 + self.block_pos - n4;
            self.window(c, out_start, bsize);
        }
        self.block_pos += self.block_len;
        Some(self.block_pos >= self.frame_len)
    }

    fn decode_spectrum(&mut self, gb: &mut MsbBits<'_>, bsize: usize) -> bool {
        let mut total_gain = 1usize;
        loop {
            if gb.bits_left() < 7 {
                return false;
            }
            let a = gb.int(7);
            total_gain += a;
            if a != 127 {
                break;
            }
        }
        let coef_bits = if total_gain < 15 {
            13
        } else if total_gain < 32 {
            12
        } else if total_gain < 40 {
            11
        } else if total_gain < 45 {
            10
        } else {
            9
        };
        let n = self.coefs_end[bsize] - self.coefs_start;
        let mut coef_count = [n, n];

        if self.use_noise_coding
            && let Some(ref gain_vlc) = self.gain_vlc {
                for (c, coef_cnt) in coef_count.iter_mut().enumerate().take(self.channels) {
                    if !self.channel_coded[c] {
                        continue;
                    }
                    for i in 0..self.exponent_high_sizes[bsize] {
                        let flag = gb.bit();
                        self.high_band_coded[c][i] = flag;
                        if flag {
                            *coef_cnt = coef_cnt.saturating_sub(self.exponent_high_bands[bsize][i]);
                        }
                    }
                }
                for c in 0..self.channels {
                    if !self.channel_coded[c] {
                        continue;
                    }
                    let mut value: Option<i32> = None;
                    for i in 0..self.exponent_high_sizes[bsize] {
                        if !self.high_band_coded[c][i] {
                            continue;
                        }
                        if let Some(v) = value {
                            let delta = gain_vlc.read(gb);
                            if delta == Vlc::INVALID {
                                return false;
                            }
                            value = Some(v + delta);
                        } else {
                            value = Some(gb.int(7) as i32 - 19);
                        }
                        self.high_band_values[c][i] = value.unwrap();
                    }
                }
            }

        if self.block_len_bits == self.frame_len_bits || gb.bit() {
            for c in 0..self.channels {
                if !self.channel_coded[c] {
                    continue;
                }
                if self.use_exp_vlc {
                    if !self.decode_exponents_vlc(gb, c) {
                        return false;
                    }
                } else {
                    self.decode_exponents_lsp(gb, c);
                }
                self.exponents_bsize[c] = bsize;
                self.exponents_initialized[c] = true;
            }
        }
        for c in 0..self.channels {
            if self.channel_coded[c] && !self.exponents_initialized[c] {
                return false;
            }
        }

        for (c, &coef_cnt) in coef_count.iter().enumerate().take(self.channels) {
            if self.channel_coded[c] {
                let t = if c == 1 && self.ms_stereo { 1 } else { 0 };
                self.coefs1[c][..self.block_len].fill(0.0);
                if !self.decode_run_level(gb, t, c, coef_cnt, coef_bits) {
                    return false;
                }
            }
            if self.version == 1 && self.channels >= 2 {
                gb.seek_to_bit((gb.position + 7) & !7);
            }
        }

        let mut norm = 1.0 / (self.block_len / 2) as f32;
        if self.version == 1 {
            norm *= ((self.block_len / 2) as f32).sqrt();
        }
        for (c, &coef_cnt) in coef_count.iter().enumerate().take(self.channels) {
            if self.channel_coded[c] {
                self.reconstruct(c, bsize, total_gain, norm, coef_cnt);
            }
        }

        if self.ms_stereo && self.channel_coded[1] {
            if !self.channel_coded[0] {
                self.coefs[0][..self.block_len].fill(0.0);
                self.channel_coded[0] = true;
            }
            for i in 0..self.block_len {
                let m = self.coefs[0][i];
                let s = self.coefs[1][i];
                self.coefs[0][i] = m + s;
                self.coefs[1][i] = m - s;
            }
        }
        true
    }

    fn reconstruct(&mut self, c: usize, bsize: usize, total_gain: usize, norm: f32, coef_count: usize) {
        let esize = self.exponents_bsize[c];
        let mult = 10.0f64.powf(total_gain as f64 * 0.05) as f32 / self.max_exponent[c] * norm;

        if !self.use_noise_coding {
            for i in 0..self.coefs_start {
                self.coefs[c][i] = 0.0;
            }
            for i in 0..coef_count {
                let e = self.exponents[c][(i << bsize) >> esize];
                self.coefs[c][self.coefs_start + i] = self.coefs1[c][i] * e * mult;
            }
            let start_tail = self.coefs_start + coef_count;
            let tail = self.block_len.saturating_sub(self.coefs_end[bsize]);
            for i in 0..tail {
                if start_tail + i < self.coefs[c].len() {
                    self.coefs[c][start_tail + i] = 0.0;
                }
            }
            return;
        }

        let mut out_idx = 0usize;
        for i in 0..self.coefs_start {
            let e = self.exponents[c][(i << bsize) >> esize];
            self.coefs[c][out_idx] = self.noise_table[self.noise_index] * e * mult;
            out_idx += 1;
            self.noise_index = (self.noise_index + 1) & (NOISE_SIZE - 1);
        }

        let high_count = self.exponent_high_sizes[bsize];
        let mut last_high = 0usize;
        let mut base = (self.high_band_start[bsize] << bsize) >> esize;
        for j in 0..high_count {
            let n = self.exponent_high_bands[bsize][j];
            if self.high_band_coded[c][j] {
                let mut e2 = 0.0f32;
                for i in 0..n {
                    let v = self.exponents[c][base + ((i << bsize) >> esize)];
                    e2 += v * v;
                }
                self.high_power[j] = e2 / n as f32;
                last_high = j;
            }
            base += (n << bsize) >> esize;
        }

        let mut coded = 0usize;
        let mut base = (self.coefs_start << bsize) >> esize;
        for j in -1..(high_count as isize) {
            let n = if j < 0 {
                self.high_band_start[bsize] as isize - self.coefs_start as isize
            } else {
                self.exponent_high_bands[bsize][j as usize] as isize
            };
            let n_pos = n.max(0) as usize;
            if j >= 0 && self.high_band_coded[c][j as usize] {
                let ju = j as usize;
                let mut m = (self.high_power[ju] / self.high_power[last_high]).sqrt();
                m *= 10.0f64.powf(self.high_band_values[c][ju] as f64 * 0.05) as f32;
                m /= self.max_exponent[c] * self.noise_mult;
                m *= norm;
                for i in 0..n_pos {
                    let e = self.exponents[c][base + ((i << bsize) >> esize)];
                    self.coefs[c][out_idx] = self.noise_table[self.noise_index] * e * m;
                    out_idx += 1;
                    self.noise_index = (self.noise_index + 1) & (NOISE_SIZE - 1);
                }
            } else {
                for i in 0..n_pos {
                    let e = self.exponents[c][base + ((i << bsize) >> esize)];
                    self.coefs[c][out_idx] = (self.coefs1[c][coded] + self.noise_table[self.noise_index]) * e * mult;
                    out_idx += 1;
                    coded += 1;
                    self.noise_index = (self.noise_index + 1) & (NOISE_SIZE - 1);
                }
            }
            base += (n_pos << bsize) >> esize;
        }

        let tail = self.block_len as isize - self.coefs_end[bsize] as isize;
        let last_exp_idx = (base as isize + ((-(1isize << bsize)) >> esize)).max(0) as usize;
        let last_exp = self.exponents[c][last_exp_idx];
        let m = mult * last_exp;
        for _ in 0..tail.max(0) {
            self.coefs[c][out_idx] = self.noise_table[self.noise_index] * m;
            out_idx += 1;
            self.noise_index = (self.noise_index + 1) & (NOISE_SIZE - 1);
        }
    }

    fn window(&mut self, c: usize, out_start: usize, bsize: usize) {
        let out = &mut self.frame_out[c];
        if self.block_len_bits <= self.prev_block_len_bits {
            let win = &self.windows[bsize];
            for i in 0..self.block_len {
                out[out_start + i] += self.output[i] * win[i];
            }
        } else {
            let len = 1usize << self.prev_block_len_bits;
            let n = (self.block_len - len) / 2;
            let win = &self.windows[self.frame_len_bits - self.prev_block_len_bits];
            for i in 0..len {
                out[out_start + n + i] += self.output[n + i] * win[i];
            }
            out[out_start + n + len..out_start + n + len + n]
                .copy_from_slice(&self.output[n + len..n + len + n]);
        }

        let right_start = out_start + self.block_len;
        let in_start = self.block_len;
        if self.block_len_bits <= self.next_block_len_bits {
            let win = &self.windows[bsize];
            for i in 0..self.block_len {
                out[right_start + i] = self.output[in_start + i] * win[self.block_len - 1 - i];
            }
        } else {
            let len = 1usize << self.next_block_len_bits;
            let n = (self.block_len - len) / 2;
            out[right_start..right_start + n].copy_from_slice(&self.output[in_start..in_start + n]);
            let win = &self.windows[self.frame_len_bits - self.next_block_len_bits];
            for i in 0..len {
                out[right_start + n + i] = self.output[in_start + n + i] * win[len - 1 - i];
            }
            out[right_start + n + len..right_start + n + len + n].fill(0.0);
        }
    }

    fn decode_exponents_lsp(&mut self, gb: &mut MsbBits<'_>, c: usize) {
        let mut lsp = [0.0f32; 10];
        for (i, slot) in lsp.iter_mut().enumerate() {
            let v = gb.int(if i == 0 || i >= 8 { 3 } else { 4 });
            let row = tables::WMA_LSP_CODEBOOK[i];
            *slot = row.get(v).copied().unwrap_or(0.0);
        }
        let mut max_value = 0.0f32;
        for i in 0..self.block_len {
            let mut p = 0.5f32;
            let mut q = 0.5f32;
            let w = self.lsp_cos[i];
            let mut j = 1usize;
            while j < 10 {
                q *= w - lsp[j - 1];
                p *= w - lsp[j];
                j += 2;
            }
            p = p * (p * (2.0 - w));
            q = q * (q * (2.0 + w));
            let v = 1.0 / (p + q).sqrt().sqrt();
            max_value = max_value.max(v);
            self.exponents[c][i] = v;
        }
        self.max_exponent[c] = max_value;
    }

    fn decode_exponents_vlc(&mut self, gb: &mut MsbBits<'_>, c: usize) -> bool {
        let Some(ref exp_vlc) = self.exp_vlc else {
            return false;
        };
        let bands = &self.exponent_bands[self.frame_len_bits - self.block_len_bits];
        let mut q = 0usize;
        let mut band = 0usize;
        let mut max_scale = 0.0f32;
        let mut last: i32;

        fn fill(
            value: f32,
            exponents: &mut [f32],
            bands: &[usize],
            q: &mut usize,
            band: &mut usize,
        ) {
            let n = if *band < bands.len() { bands[*band] } else { 0 };
            *band += 1;
            let count = (if n > 0 { n } else { 4 }).min(BLOCK_MAX - *q);
            for slot in &mut exponents[*q..*q + count] {
                *slot = value;
            }
            *q += count;
        }

        if self.version == 1 {
            last = gb.int(5) as i32 + 10;
            let idx = (last + 60) as usize;
            if idx >= self.pow_table.len() {
                return false;
            }
            let v = self.pow_table[idx];
            max_scale = v;
            fill(v, &mut self.exponents[c], bands, &mut q, &mut band);
        } else {
            last = 36;
        }
        while q < self.block_len {
            let code = exp_vlc.read(gb);
            if code == Vlc::INVALID {
                return false;
            }
            last += code - 60;
            let idx = last + 60;
            if idx < 0 || idx as usize >= self.pow_table.len() {
                return false;
            }
            let v = self.pow_table[idx as usize];
            max_scale = max_scale.max(v);
            fill(v, &mut self.exponents[c], bands, &mut q, &mut band);
        }
        self.max_exponent[c] = max_scale;
        true
    }

    fn decode_run_level(
        &mut self,
        gb: &mut MsbBits<'_>,
        t: usize,
        c: usize,
        count: usize,
        coef_bits: usize,
    ) -> bool {
        let vlc = &self.coef_vlc[t];
        let runs = &self.run_table[t];
        let levels = &self.level_table[t];
        let mask = self.block_len - 1;
        let mut offset = 0usize;
        while offset < count {
            let code = vlc.read(gb);
            if code > 1 {
                let cu = code as usize;
                offset += runs[cu];
                let positive = gb.bit();
                self.coefs1[c][offset & mask] = if positive { levels[cu] } else { -levels[cu] };
            } else if code == 1 {
                break;
            } else if code == 0 {
                let level = gb.int(coef_bits) as f32;
                offset += gb.int(self.frame_len_bits);
                let positive = gb.bit();
                self.coefs1[c][offset & mask] = if positive { level } else { -level };
            } else {
                return false;
            }
            offset += 1;
            if gb.exhausted() {
                return false;
            }
        }
        offset <= count
    }
}

impl AudioDecoder for WmaDecoder {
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
            + (((DELAY_FRAMES + 2) * self.frame_len) as f64 / self.sample_rate * 1_000_000_000.0)
                as i64
    }

    fn output_pts_ns(&mut self, input_pts_ns: i64, frames: usize) -> i64 {
        self.clock.output_pts_ns(input_pts_ns, frames)
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.pcm_frames = 0;
        self.clock.begin();
        let mut offset = 0usize;
        while offset + self.block_align <= packet.len() {
            let mark = self.pcm_frames;
            if !self.decode_superframe(&packet[offset..offset + self.block_align]) {
                self.last_superframe_len = 0;
                self.pcm_frames = if self.clock.failed() { 0 } else { mark };
            }
            offset += self.block_align;
        }
        self.clock.end(self.pcm_frames);
        if self.pcm_frames == 0 {
            return None;
        }
        Some(&self.pcm[..self.pcm_frames * self.channels])
    }

    fn drain(&mut self) -> Option<&[f32]> {
        let ready = self.priming_frames == 0;
        if ready {
            let needed = self.frame_len * self.channels;
            if self.pcm.len() < needed {
                self.pcm.resize(needed, 0.0);
            }
            for c in 0..self.channels {
                for i in 0..self.frame_len {
                    self.pcm[i * self.channels + c] = self.frame_out[c][i];
                }
            }
            self.reset();
            Some(&self.pcm[..needed])
        } else {
            self.reset();
            None
        }
    }

    fn reset(&mut self) {
        self.clock.reset();
        self.last_superframe_len = 0;
        self.last_bit_offset = 0;
        self.reset_block_lengths = true;
        self.exponents_initialized = [false, false];
        self.priming_frames = DELAY_FRAMES;
        for c in 0..self.channels {
            self.frame_out[c][..BLOCK_MAX * 2].fill(0.0);
        }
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
