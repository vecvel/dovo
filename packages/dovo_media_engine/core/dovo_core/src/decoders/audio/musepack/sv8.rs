//! Musepack SV8 (`A_MPC8`) `SH` header parser and `AP` audio packet decoder.

use std::sync::OnceLock;

use crate::io;

use super::sv7::SAMPLE_RATES;
use super::synth::{FRAME_SAMPLES, NoiseGen, PolyphaseSynth, SUBBANDS, SUBBAND_SAMPLES, SYNTH_DELAY};
use crate::decoders::audio::bits::MsbBits;

use super::tables::{QUANT_OFFSET, read_enum, requantize_pair, sv8_tables};

/// Maximum supported SV8 channel count (standard WAVE layouts 1..=8).
pub const MAX_SV8_CHANNELS: usize = 8;

/// Standard IEEE 802.3 CRC-32 used to validate SV8 `SH` stream headers.
pub(crate) fn crc32_ieee(data: &[u8]) -> u32 {
    static TABLE: OnceLock<[u32; 256]> = OnceLock::new();
    let tbl = TABLE.get_or_init(|| {
        let mut t = [0u32; 256];
        for (i, slot) in t.iter_mut().enumerate() {
            let mut c = i as u32;
            for _ in 0..8 {
                c = if (c & 1) != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            }
            *slot = c;
        }
        t
    });
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc = tbl[((crc ^ b as u32) & 0xFF) as usize] ^ (crc >> 8);
    }
    crc ^ 0xFFFF_FFFF
}

/// Decodes an SV8 big-endian base-128 variable-length unsigned integer.
/// Returns `(value, bytes_consumed)` or `None` on truncation / overflow.
pub(crate) fn read_varint(bytes: &[u8]) -> Option<(u64, usize)> {
    let mut val = 0u64;
    for (i, &b) in bytes.iter().take(10).enumerate() {
        if i == 9 && (val >> 57) != 0 {
            return None;
        }
        val = (val << 7) | (b & 0x7F) as u64;
        if (b & 0x80) == 0 {
            return Some((val, i + 1));
        }
    }
    None
}

/// Parsed Musepack SV8 `SH` stream header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sv8Header {
    pub stream_version: u8,
    /// Total samples in stream (including `beg_silence`, excluding `SYNTH_DELAY`). `0` = unknown.
    pub samples: u64,
    /// Leading silence samples to discard after the filterbank delay.
    pub beg_silence: u64,
    pub sample_rate: u32,
    /// Highest used subband index (`1..=31`, so bands `0..=max_band` are active).
    pub max_band: usize,
    pub channels: usize,
    pub ms: bool,
    /// `frames_per_packet = 1 << block_pwr` (`block_pwr` is even: `0, 2, 4, ..., 14`).
    pub block_pwr: usize,
}

impl Sv8Header {
    /// Parses either a full SV8 `SH` packet body (CRC32 + version + varints + 2 config bytes)
    /// or a compact 2-byte extradata block (just the final 2 config bytes).
    pub fn parse(raw: &[u8]) -> Option<Self> {
        if raw.len() == 2 {
            return Self::from_config_bytes(raw[0], raw[1], 0, 0);
        }
        if raw.len() < 9 {
            return None;
        }
        let expected_crc = io::u32_be(raw, 0);
        if expected_crc != crc32_ieee(&raw[4..]) {
            return None;
        }
        let version = raw[4];
        if version != 8 {
            return None;
        }
        let mut pos = 5usize;
        let (samples, n1) = read_varint(&raw[pos..])?;
        pos += n1;
        let (beg_silence, n2) = read_varint(&raw[pos..])?;
        pos += n2;
        if pos + 2 > raw.len() {
            return None;
        }
        Self::from_config_bytes(raw[pos], raw[pos + 1], samples, beg_silence)
    }

    fn from_config_bytes(b0: u8, b1: u8, samples: u64, beg_silence: u64) -> Option<Self> {
        let sr_idx = (b0 >> 5) as usize;
        let sample_rate = *SAMPLE_RATES.get(sr_idx)?;
        let max_band = (b0 & 0x1F) as usize + 1;
        if max_band == 0 || max_band >= SUBBANDS {
            return None;
        }
        let channels = ((b1 >> 4) & 0x0F) as usize + 1;
        if channels == 0 || channels > MAX_SV8_CHANNELS {
            return None;
        }
        let ms = ((b1 >> 3) & 1) != 0;
        let block_pwr = ((b1 & 0x07) as usize) * 2;
        Some(Self {
            stream_version: 8,
            samples,
            beg_silence,
            sample_rate,
            max_band,
            channels,
            ms,
            block_pwr,
        })
    }

    #[inline]
    pub fn frames_per_packet(&self) -> usize {
        1usize << self.block_pwr
    }

    /// Net output PCM samples per channel after discarding `beg_silence`.
    #[inline]
    pub fn net_samples(&self) -> u64 {
        self.samples.saturating_sub(self.beg_silence)
    }
}

/// Per-stereo-pair coding state carried across frames within an `AP` packet.
#[derive(Clone)]
struct PairState {
    last_max_band: i32,
    scf_l: [[i32; 3]; SUBBANDS],
    scf_r: [[i32; 3]; SUBBANDS],
    dscf_flag_l: [bool; SUBBANDS],
    dscf_flag_r: [bool; SUBBANDS],
    res_l: [i32; SUBBANDS],
    res_r: [i32; SUBBANDS],
    scfi_l: [i32; SUBBANDS],
    scfi_r: [i32; SUBBANDS],
    ms_flag: [bool; SUBBANDS],
    q_l: [[i32; SUBBAND_SAMPLES]; SUBBANDS],
    q_r: [[i32; SUBBAND_SAMPLES]; SUBBANDS],
    y_l: [[f32; SUBBANDS]; SUBBAND_SAMPLES],
    y_r: [[f32; SUBBANDS]; SUBBAND_SAMPLES],
}

impl PairState {
    fn new() -> Self {
        Self {
            last_max_band: 0,
            scf_l: [[0; 3]; SUBBANDS],
            scf_r: [[0; 3]; SUBBANDS],
            dscf_flag_l: [true; SUBBANDS],
            dscf_flag_r: [true; SUBBANDS],
            res_l: [0; SUBBANDS],
            res_r: [0; SUBBANDS],
            scfi_l: [0; SUBBANDS],
            scfi_r: [0; SUBBANDS],
            ms_flag: [false; SUBBANDS],
            q_l: [[0; SUBBAND_SAMPLES]; SUBBANDS],
            q_r: [[0; SUBBAND_SAMPLES]; SUBBANDS],
            y_l: [[0.0; SUBBANDS]; SUBBAND_SAMPLES],
            y_r: [[0.0; SUBBANDS]; SUBBAND_SAMPLES],
        }
    }

    fn reset(&mut self) {
        self.last_max_band = 0;
        self.scf_l = [[0; 3]; SUBBANDS];
        self.scf_r = [[0; 3]; SUBBANDS];
        self.dscf_flag_l.fill(true);
        self.dscf_flag_r.fill(true);
        self.res_l.fill(0);
        self.res_r.fill(0);
        self.scfi_l.fill(0);
        self.scfi_r.fill(0);
        self.ms_flag.fill(false);
        self.y_l = [[0.0; SUBBANDS]; SUBBAND_SAMPLES];
        self.y_r = [[0.0; SUBBANDS]; SUBBAND_SAMPLES];
    }
}

/// Musepack SV8 decoder state.
pub struct Sv8State {
    header: Sv8Header,
    decoded_samples: u64,
    samples_to_skip: u64,
    pairs: Vec<PairState>,
    synths: Vec<PolyphaseSynth>,
    noise: NoiseGen,
    frame_pcm: Vec<f32>,
    out_pcm: Vec<f32>,
}

impl Sv8State {
    pub fn new(header: Sv8Header) -> Self {
        let ch = header.channels;
        let pair_count = ch.div_ceil(2);
        Self {
            header,
            decoded_samples: 0,
            samples_to_skip: SYNTH_DELAY as u64 + header.beg_silence,
            pairs: vec![PairState::new(); pair_count],
            synths: vec![PolyphaseSynth::new(); ch],
            noise: NoiseGen::new(),
            frame_pcm: vec![0.0; FRAME_SAMPLES * ch],
            out_pcm: Vec::new(),
        }
    }

    pub fn reset(&mut self) {
        self.decoded_samples = 0;
        self.samples_to_skip = SYNTH_DELAY as u64 + self.header.beg_silence;
        for pair in &mut self.pairs {
            pair.reset();
        }
        for s in &mut self.synths {
            s.reset();
        }
        self.noise.reset();
        self.out_pcm.clear();
    }

    /// Decodes one SV8 `AP` packet payload containing up to `2^block_pwr` frames.
    pub fn decode_packet(&mut self, packet: &[u8]) -> Option<&[f32]> {
        if packet.is_empty() {
            return None;
        }
        self.out_pcm.clear();

        let frames_per_block = self.header.frames_per_packet();
        let ch = self.header.channels;
        let total_samples = self.header.samples;
        let mut bits = MsbBits::new(packet);
        let mut decoded_any = false;

        for frame_idx in 0..frames_per_block {
            let samples_left = if total_samples > 0 {
                let left = (total_samples + SYNTH_DELAY as u64) as i64 - self.decoded_samples as i64;
                if left <= 0 {
                    break;
                }
                left
            } else {
                FRAME_SAMPLES as i64
            };

            if frame_idx > 0 {
                if bits.bits_left() <= 0 {
                    break;
                }
                if total_samples == 0 && bits.bits_left() <= 7 {
                    break;
                }
            }

            let start_pos = bits.position;
            let is_keyframe = frame_idx == 0;

            let mut frame_ok = true;
            for p in 0..self.pairs.len() {
                if !decode_sv8_pair(
                    &mut self.pairs[p],
                    &mut bits,
                    &mut self.noise,
                    self.header.max_band,
                    self.header.ms,
                    is_keyframe,
                ) || bits.exhausted()
                {
                    frame_ok = false;
                    break;
                }
            }

            if !frame_ok {
                if !decoded_any {
                    return None;
                }
                break;
            }

            // Requantize and synthesize each channel pair.
            for (p, pair) in self.pairs.iter_mut().enumerate() {
                for band in 0..=self.header.max_band {
                    requantize_pair(
                        band,
                        pair.res_l[band],
                        pair.res_r[band],
                        pair.ms_flag[band],
                        &pair.scf_l[band],
                        &pair.scf_r[band],
                        &pair.q_l[band],
                        &pair.q_r[band],
                        &mut pair.y_l,
                        &mut pair.y_r,
                    );
                }
                let c0 = p * 2;
                self.synths[c0].synthesize_frame(&pair.y_l, &mut self.frame_pcm, c0, ch);
                let c1 = c0 + 1;
                if c1 < ch {
                    self.synths[c1].synthesize_frame(&pair.y_r, &mut self.frame_pcm, c1, ch);
                }
            }

            self.decoded_samples += FRAME_SAMPLES as u64;
            decoded_any = true;

            let valid = samples_left.clamp(0, FRAME_SAMPLES as i64) as usize;
            let skip = (self.samples_to_skip.min(valid as u64)) as usize;
            self.samples_to_skip -= skip as u64;
            if skip < valid {
                self.out_pcm
                    .extend_from_slice(&self.frame_pcm[skip * ch..valid * ch]);
            }

            if bits.position == start_pos {
                break;
            }
        }

        if decoded_any {
            Some(&self.out_pcm)
        } else {
            None
        }
    }
}

fn decode_sv8_pair(
    pair: &mut PairState,
    bits: &mut MsbBits<'_>,
    noise: &mut NoiseGen,
    max_band: usize,
    ms_enabled: bool,
    is_keyframe: bool,
) -> bool {
    let t = sv8_tables();

    // 1. Active subband count (`0..=max_band + 1`).
    let max_used = if is_keyframe {
        bits.truncated_binary(max_band as u64 + 2) as usize
    } else {
        let mut m = pair.last_max_band + t.bands.decode(bits) as i32;
        if m > 32 {
            m -= 33;
        }
        if m < 0 || m > (max_band + 1) as i32 {
            return false;
        }
        m as usize
    };
    if max_used > max_band + 1 {
        return false;
    }
    pair.last_max_band = max_used as i32;

    // 2. Resolutions (decoded top-down from `max_used - 1` down to `0`) and MS flags.
    if max_used > 0 {
        let top = max_used - 1;
        let mut rl = t.res[0].decode(bits) as i32;
        if rl > 15 {
            rl -= 17;
        }
        let mut rr = t.res[0].decode(bits) as i32;
        if rr > 15 {
            rr -= 17;
        }
        pair.res_l[top] = rl;
        pair.res_r[top] = rr;

        for n in (0..top).rev() {
            let prev_l = pair.res_l[n + 1];
            let mut vl = t.res[usize::from(prev_l > 2)].decode(bits) as i32 + prev_l;
            if vl > 15 {
                vl -= 17;
            }
            pair.res_l[n] = vl;

            let prev_r = pair.res_r[n + 1];
            let mut vr = t.res[usize::from(prev_r > 2)].decode(bits) as i32 + prev_r;
            if vr > 15 {
                vr -= 17;
            }
            pair.res_r[n] = vr;
        }

        if ms_enabled {
            let mut tot = 0usize;
            for n in 0..max_used {
                if pair.res_l[n] != 0 || pair.res_r[n] != 0 {
                    tot += 1;
                }
            }
            let cnt = bits.truncated_binary(tot as u64 + 1) as usize;
            let mut mask = if cnt != 0 && cnt != tot {
                read_enum(bits, cnt.min(tot - cnt), tot)
            } else {
                0
            };
            if cnt * 2 > tot {
                mask = !mask;
            }
            for n in (0..max_used).rev() {
                if pair.res_l[n] != 0 || pair.res_r[n] != 0 {
                    pair.ms_flag[n] = (mask & 1) != 0;
                    mask >>= 1;
                } else {
                    pair.ms_flag[n] = false;
                }
            }
        } else {
            pair.ms_flag[..max_used].fill(false);
        }
    }

    for n in max_used..=max_band {
        pair.res_l[n] = 0;
        pair.res_r[n] = 0;
        pair.ms_flag[n] = false;
    }
    if bits.exhausted() {
        return false;
    }

    // 3. Reset differential SCF flags on keyframe, then decode SCFI.
    if is_keyframe {
        pair.dscf_flag_l.fill(true);
        pair.dscf_flag_r.fill(true);
    }

    for n in 0..max_used {
        let act_l = pair.res_l[n] != 0;
        let act_r = pair.res_r[n] != 0;
        match (act_l, act_r) {
            (true, true) => {
                let packed = t.scfi[1].decode(bits) as i32;
                pair.scfi_l[n] = packed >> 2;
                pair.scfi_r[n] = packed & 3;
            }
            (true, false) => {
                pair.scfi_l[n] = t.scfi[0].decode(bits) as i32;
            }
            (false, true) => {
                pair.scfi_r[n] = t.scfi[0].decode(bits) as i32;
            }
            (false, false) => {}
        }
    }
    if bits.exhausted() {
        return false;
    }

    // 4. Scalefactors (7-bit absolute on keyframe first use, else differential canonical Huffman).
    for n in 0..max_used {
        if pair.res_l[n] != 0 {
            decode_sv8_scf(bits, &mut pair.scf_l[n], &mut pair.dscf_flag_l[n], pair.scfi_l[n]);
        }
        if pair.res_r[n] != 0 {
            decode_sv8_scf(bits, &mut pair.scf_r[n], &mut pair.dscf_flag_r[n], pair.scfi_r[n]);
        }
    }
    if bits.exhausted() {
        return false;
    }

    // 5. Subband samples.
    for n in 0..max_used {
        if !decode_sv8_samples(bits, pair.res_l[n], &mut pair.q_l[n], noise) {
            return false;
        }
        if !decode_sv8_samples(bits, pair.res_r[n], &mut pair.q_r[n], noise) {
            return false;
        }
        if bits.exhausted() {
            return false;
        }
    }

    true
}

#[inline]
fn decode_sv8_scf(
    bits: &mut MsbBits<'_>,
    scf: &mut [i32; 3],
    first_in_block: &mut bool,
    scfi: i32,
) {
    let t = sv8_tables();
    if *first_in_block {
        scf[0] = bits.read(7) as i32 - 6;
        *first_in_block = false;
    } else {
        let mut delta = t.dscf[1].decode(bits) as u8 as i32;
        if delta == 64 {
            delta += bits.read(6) as i32;
        }
        scf[0] = ((scf[2] - 25 + delta) & 127) - 6;
    }
    for m in 0..2 {
        if ((scfi << m) & 2) == 0 {
            let mut delta = t.dscf[0].decode(bits) as u8 as i32;
            if delta == 31 {
                delta = 64 + bits.read(6) as i32;
            }
            scf[m + 1] = ((scf[m] - 25 + delta) & 127) - 6;
        } else {
            scf[m + 1] = scf[m];
        }
    }
}

fn decode_sv8_samples(
    bits: &mut MsbBits<'_>,
    res: i32,
    q: &mut [i32; SUBBAND_SAMPLES],
    noise: &mut NoiseGen,
) -> bool {
    const ADAPT_THRES: [u32; 9] = [0, 0, 3, 0, 0, 1, 3, 4, 8];
    let t = sv8_tables();

    match res {
        0 => {}
        -1 => {
            for slot in q.iter_mut() {
                *slot = noise.next_sample();
            }
        }
        1 => {
            // Two 18-sample combinadic blocks with sign bits for nonzero positions.
            for half in 0..2 {
                let base = half * 18;
                let cnt = (t.q1.decode(bits) as u8 as usize).min(18);
                let mut mask = if cnt > 0 && cnt < 18 {
                    read_enum(bits, cnt.min(18 - cnt), 18)
                } else {
                    0
                };
                if cnt > 9 {
                    mask = !mask;
                }
                for j in 0..18 {
                    if (mask & (1 << 17)) != 0 {
                        q[base + j] = (bits.read(1) as i32 * 2) - 1;
                    } else {
                        q[base + j] = 0;
                    }
                    mask <<= 1;
                }
            }
        }
        2 => {
            // 12 triplets packed base-5 with adaptive codebook switching.
            let thres = ADAPT_THRES[2];
            let mut metric = 2 * thres;
            for chunk in q.as_chunks_mut::<3>().0 {
                let tbl = &t.q2[usize::from(metric > thres)];
                let code = (tbl.decode(bits) as u8 as i32).clamp(0, 124);
                let s0 = (code % 5) - 2;
                let s1 = ((code / 5) % 5) - 2;
                let s2 = (code / 25) - 2;
                chunk[0] = s0;
                chunk[1] = s1;
                chunk[2] = s2;
                metric = (metric >> 1) + (s0.abs() + s1.abs() + s2.abs()) as u32;
            }
        }
        3 | 4 => {
            let tbl = if res == 3 { &t.q3 } else { &t.q4 };
            for chunk in q.as_chunks_mut::<2>().0 {
                let sym = tbl.decode(bits);
                // Low 4 bits (sign-extended) = first sample; high 4 bits (sign-extended) = second sample.
                chunk[0] = (sym.wrapping_shl(4) >> 4) as i32;
                chunk[1] = (sym >> 4) as i32;
            }
        }
        5..=8 => {
            let pair = match res {
                5 => &t.q5,
                6 => &t.q6,
                7 => &t.q7,
                _ => &t.q8,
            };
            let thres = ADAPT_THRES[res as usize];
            let mut metric = 2 * thres;
            for slot in q.iter_mut() {
                let val = pair[usize::from(metric > thres)].decode(bits) as i32;
                *slot = val;
                metric = (metric >> 1) + val.unsigned_abs();
            }
        }
        9..=17 => {
            let extra = (res - 9) as usize;
            let dc = QUANT_OFFSET[(res + 1) as usize];
            for slot in q.iter_mut() {
                let mut val = (t.q9up.decode(bits) as u8) as i32;
                if extra > 0 {
                    val = (val << extra) | bits.read(extra) as i32;
                }
                *slot = val - dc;
            }
        }
        _ => return false,
    }
    true
}
