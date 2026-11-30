//! DSD-in-WavPack (`ID_DSD_BLOCK`) decompression (raw, fast range-coded, and high adaptive
//! range-coded modes) and PCM decimation reusing `crate::decoders::audio::dsd`.

use crate::decoders::audio::{AudioDecoder, dsd as dsd_dec};
use crate::media::{Track, TrackKind};

const MAX_HISTORY_BITS: u8 = 5;
const MAX_BYTES_PER_BIN: usize = 1280;

const PTABLE_BITS: usize = 8;
const PTABLE_BINS: usize = 1 << PTABLE_BITS;
const PTABLE_MASK: usize = PTABLE_BINS - 1;

const UP: i32 = 0x0100_00fe;
const DOWN: i32 = 0x0001_0000;
const DECAY: u32 = 8;

const PRECISION: u32 = 20;
const VALUE_ONE: i32 = 1 << PRECISION;
const PRECISION_USE: u32 = 12;
const EXPECTED_RATE_S: u8 = 20;

/// Checks whether the top byte of `low` and `high` match and can be shifted out.
#[inline(always)]
fn byte_ready(low: u32, high: u32) -> bool {
    ((low ^ high) & 0xff00_0000) == 0
}

/// Decodes one `ID_DSD_BLOCK` payload into MSB-first DSD bytes (mono or interleaved stereo).
///
/// `out` must have length `block_samples * (if mono_data { 1 } else { 2 })`.
/// Returns `Some(rate_shifter)` on success (including CRC match), or `None` on invalid/corrupt data.
pub fn decode_dsd_block(
    payload: &[u8],
    mono_data: bool,
    expected_crc: u32,
    out: &mut [u8],
) -> Option<u8> {
    if payload.len() < 2 {
        return None;
    }
    let rate_shifter = payload[0];
    if rate_shifter > 31 {
        return None;
    }
    let mode = payload[1];
    let body = &payload[2..];

    let crc = match mode {
        0 => decode_raw(body, out)?,
        1 => decode_fast(body, mono_data, out)?,
        3 => decode_high(body, mono_data, out)?,
        _ => return None,
    };

    if crc != expected_crc {
        return None;
    }
    Some(rate_shifter)
}

/// Mode 0: uncompressed DSD bytes.
fn decode_raw(body: &[u8], out: &mut [u8]) -> Option<u32> {
    if body.len() != out.len() {
        return None;
    }
    let mut crc = 0xffff_ffffu32;
    for (dst, &b) in out.iter_mut().zip(body) {
        *dst = b;
        crc = crc.wrapping_mul(3).wrapping_add(b as u32);
    }
    Some(crc)
}

/// Mode 1 ("fast"): byte-level range coder conditioned on `history_bits` of the previous byte.
fn decode_fast(body: &[u8], mono_data: bool, out: &mut [u8]) -> Option<u32> {
    if body.len() < 2 {
        return None;
    }
    let history_bits = body[0];
    if history_bits > MAX_HISTORY_BITS {
        return None;
    }
    let history_bins = 1usize << history_bits;
    let max_prob = body[1];
    let mut pos = 2usize;

    let mut probs = vec![[0u8; 256]; history_bins];
    if max_prob < 0xff {
        let total_entries = history_bins * 256;
        let mut out_idx = 0usize;
        while out_idx < total_entries && pos < body.len() {
            let code = body[pos];
            pos += 1;
            if code > max_prob {
                let zcount = (code - max_prob) as usize;
                let end = (out_idx + zcount).min(total_entries);
                out_idx = end;
            } else if code != 0 {
                probs[out_idx >> 8][out_idx & 0xff] = code;
                out_idx += 1;
            } else {
                break;
            }
        }
        if out_idx < total_entries {
            return None;
        }
        if pos < body.len() && body[pos] != 0 {
            return None;
        }
        if pos < body.len() {
            pos += 1;
        }
    } else {
        let table_bytes = history_bins * 256;
        if body.len().saturating_sub(pos) <= table_bytes {
            return None;
        }
        for bin in probs.iter_mut() {
            bin.copy_from_slice(&body[pos..pos + 256]);
            pos += 256;
        }
    }

    let max_lookup = history_bins * MAX_BYTES_PER_BIN;
    let mut summed = vec![[0u16; 256]; history_bins];
    let mut lookup_offsets = vec![0usize; history_bins];
    let mut lookup = Vec::with_capacity(max_lookup.min(65_536));

    for bi in 0..history_bins {
        let mut sum = 0u32;
        for i in 0..256 {
            sum += probs[bi][i] as u32;
            summed[bi][i] = sum as u16;
        }
        if sum > 0 {
            if lookup.len() + sum as usize > max_lookup {
                return None;
            }
            lookup_offsets[bi] = lookup.len();
            for i in 0..256 {
                let count = probs[bi][i] as usize;
                for _ in 0..count {
                    lookup.push(i as u8);
                }
            }
        }
    }

    if body.len().saturating_sub(pos) < 4 {
        return None;
    }
    let mut value = u32::from_be_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]);
    pos += 4;

    let mut low = 0u32;
    let mut high = 0xffff_ffffu32;
    let mut p0 = 0usize;
    let mut p1 = 0usize;
    let mask = history_bins - 1;
    let mut crc = 0xffff_ffffu32;

    for slot in out.iter_mut() {
        let total_prob = summed[p0][255] as u32;
        if total_prob == 0 {
            return None;
        }
        let mut mult = (high - low) / total_prob;
        if mult == 0 {
            if body.len().saturating_sub(pos) < 4 {
                return None;
            }
            value = u32::from_be_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]);
            pos += 4;
            low = 0;
            high = 0xffff_ffff;
            mult = high / total_prob;
            if mult == 0 {
                return None;
            }
        }

        let index = ((value - low) / mult) as usize;
        if index >= total_prob as usize {
            return None;
        }
        let code = lookup[lookup_offsets[p0] + index];
        *slot = code;
        let code_idx = code as usize;
        if code_idx != 0 {
            low = low.wrapping_add((summed[p0][code_idx - 1] as u32).wrapping_mul(mult));
        }
        high = low
            .wrapping_add((probs[p0][code_idx] as u32).wrapping_mul(mult))
            .wrapping_sub(1);
        crc = crc.wrapping_mul(3).wrapping_add(code as u32);

        if mono_data {
            p0 = code_idx & mask;
        } else {
            p0 = p1;
            p1 = code_idx & mask;
        }

        while byte_ready(low, high) {
            if pos >= body.len() {
                return None;
            }
            value = (value << 8) | body[pos] as u32;
            pos += 1;
            high = (high << 8) | 0xff;
            low <<= 8;
        }
    }

    Some(crc)
}

/// Initializes the adaptive probability table for DSD high mode.
fn init_ptable(rate_i: u8, rate_s: u8) -> [i32; PTABLE_BINS] {
    let mut table = [0i32; PTABLE_BINS];
    let mut value: i32 = 0x0080_8000;
    let mut rate: i32 = (rate_i as i32) << 8;

    let init_steps = (rate + 128) >> 8;
    for _ in 0..init_steps {
        value += (DOWN - value) >> DECAY;
    }

    for i in 0..(PTABLE_BINS / 2) {
        table[i] = value;
        table[PTABLE_BINS - 1 - i] = 0x0100_ffff - value;

        if value > 0x0001_0000 {
            rate += (rate * rate_s as i32 + 128) >> 8;
            let steps = (rate + 64) >> 7;
            for _ in 0..steps {
                value += (DOWN - value) >> DECAY;
            }
        }
    }
    table
}

#[derive(Clone, Copy, Default)]
struct DsdFilter {
    value: i32,
    filter0: i32,
    filter1: i32,
    filter2: i32,
    filter3: i32,
    filter4: i32,
    filter5: i32,
    filter6: i32,
    factor: i32,
    byte: u32,
}

impl DsdFilter {
    #[inline(always)]
    fn step(&mut self, ptable: &mut [i32; PTABLE_BINS], low: &mut u32, high: &mut u32, value: &mut u32, body: &[u8], pos: &mut usize) -> bool {
        let idx = ((self.value >> (PRECISION - PRECISION_USE)) as usize) & PTABLE_MASK;
        let pp = &mut ptable[idx];
        let split = low.wrapping_add((high.wrapping_sub(*low) >> 8).wrapping_mul((*pp >> 16) as u32));

        if *value <= split {
            *high = split;
            *pp += (UP - *pp) >> DECAY;
            self.filter0 = -1;
        } else {
            *low = split.wrapping_add(1);
            *pp += (DOWN - *pp) >> DECAY;
            self.filter0 = 0;
        }

        while byte_ready(*low, *high) {
            if *pos >= body.len() {
                return false;
            }
            *value = (*value << 8) | body[*pos] as u32;
            *pos += 1;
            *high = (*high << 8) | 0xff;
            *low <<= 8;
        }

        self.value = self.value.wrapping_add(self.filter6.wrapping_mul(8));
        self.byte = (self.byte << 1) | ((self.filter0 & 1) as u32);
        let sign_agree = ((self.value ^ self.filter0) >> 31) | 1;
        let zero_cross = (self.value ^ self.value.wrapping_sub(self.filter6.wrapping_mul(16))) >> 31;
        self.factor = self.factor.wrapping_add(sign_agree & zero_cross);

        self.filter1 = self.filter1.wrapping_add(((self.filter0 & VALUE_ONE).wrapping_sub(self.filter1)) >> 6);
        self.filter2 = self.filter2.wrapping_add(((self.filter0 & VALUE_ONE).wrapping_sub(self.filter2)) >> 4);
        self.filter3 = self.filter3.wrapping_add((self.filter2.wrapping_sub(self.filter3)) >> 4);
        self.filter4 = self.filter4.wrapping_add((self.filter3.wrapping_sub(self.filter4)) >> 4);
        let diff = self.filter4.wrapping_sub(self.filter5) >> 4;
        self.filter5 = self.filter5.wrapping_add(diff);
        self.filter6 = self.filter6.wrapping_add((diff.wrapping_sub(self.filter6)) >> 3);
        self.value = self
            .filter1
            .wrapping_sub(self.filter5)
            .wrapping_add((self.filter6.wrapping_mul(self.factor)) >> 2);
        true
    }
}

/// Mode 3 ("high"): bit-level adaptive range coder with 6-stage feedback filter.
fn decode_high(body: &[u8], mono_data: bool, out: &mut [u8]) -> Option<u32> {
    let min_header = if mono_data { 13 } else { 20 };
    if body.len() < min_header {
        return None;
    }
    let rate_i = body[0];
    let rate_s = body[1];
    if rate_s != EXPECTED_RATE_S {
        return None;
    }

    let mut ptable = init_ptable(rate_i, rate_s);
    let mut pos = 2usize;
    let num_ch = if mono_data { 1 } else { 2 };
    let mut filters = [DsdFilter::default(); 2];

    for ch in 0..num_ch {
        let f = &mut filters[ch];
        f.filter1 = (body[pos] as i32) << (PRECISION - 8);
        f.filter2 = (body[pos + 1] as i32) << (PRECISION - 8);
        f.filter3 = (body[pos + 2] as i32) << (PRECISION - 8);
        f.filter4 = (body[pos + 3] as i32) << (PRECISION - 8);
        f.filter5 = (body[pos + 4] as i32) << (PRECISION - 8);
        f.filter6 = 0;
        f.factor = i16::from_le_bytes([body[pos + 5], body[pos + 6]]) as i32;
        pos += 7;
    }

    let mut value = u32::from_be_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]);
    pos += 4;
    let mut low = 0u32;
    let mut high = 0xffff_ffffu32;
    let mut crc = 0xffff_ffffu32;

    let sample_count = out.len() / num_ch;
    for s in 0..sample_count {
        filters[0].value = filters[0]
            .filter1
            .wrapping_sub(filters[0].filter5)
            .wrapping_add((filters[0].filter6.wrapping_mul(filters[0].factor)) >> 2);
        if !mono_data {
            filters[1].value = filters[1]
                .filter1
                .wrapping_sub(filters[1].filter5)
                .wrapping_add((filters[1].filter6.wrapping_mul(filters[1].factor)) >> 2);
        }

        for _ in 0..8 {
            if !filters[0].step(&mut ptable, &mut low, &mut high, &mut value, body, &mut pos) {
                return None;
            }
            if !mono_data
                && !filters[1].step(&mut ptable, &mut low, &mut high, &mut value, body, &mut pos)
            {
                return None;
            }
        }

        let b0 = (filters[0].byte & 0xff) as u8;
        crc = crc.wrapping_mul(3).wrapping_add(b0 as u32);
        filters[0].factor -= (filters[0].factor + 512) >> 10;

        if mono_data {
            out[s] = b0;
        } else {
            out[s * 2] = b0;
            let b1 = (filters[1].byte & 0xff) as u8;
            out[s * 2 + 1] = b1;
            crc = crc.wrapping_mul(3).wrapping_add(b1 as u32);
            filters[1].factor -= (filters[1].factor + 512) >> 10;
        }
    }

    Some(crc)
}

// MARK: - DSD-to-PCM Decimation Wrapper

/// 56-tap symmetric low-pass FIR for 8x fallback decimation (1 DSD byte -> 1 PCM sample)
/// when a DSD rate falls outside the standard DSD64..DSD512 rates handled by `audio::dsd`.
const FALLBACK_FIR_TAPS: [f64; 56] = [
    4.0, 17.0, 56.0, 147.0, 336.0, 692.0, 1315.0, 2337.0, 3926.0, 6281.0, 9631.0, 14216.0,
    20275.0, 28021.0, 37619.0, 49155.0, 62616.0, 77870.0, 94649.0, 112551.0, 131049.0, 149507.0,
    167220.0, 183448.0, 197472.0, 208636.0, 216402.0, 220385.0, 220385.0, 216402.0, 208636.0,
    197472.0, 183448.0, 167220.0, 149507.0, 131049.0, 112551.0, 94649.0, 77870.0, 62616.0,
    49155.0, 37619.0, 28021.0, 20275.0, 14216.0, 9631.0, 6281.0, 3926.0, 2337.0, 1315.0, 692.0,
    336.0, 147.0, 56.0, 17.0, 4.0,
];

const FALLBACK_HISTORY_BYTES: usize = 7;

struct FallbackDecimator {
    tables: [[f32; 256]; FALLBACK_HISTORY_BYTES],
    delay: Vec<[u8; FALLBACK_HISTORY_BYTES]>,
    channels: usize,
    output_rate: f64,
}

impl FallbackDecimator {
    fn new(dsd_bit_rate: f64, channels: usize) -> Self {
        let sum: f64 = FALLBACK_FIR_TAPS.iter().sum();
        let mut tables = [[0.0f32; 256]; FALLBACK_HISTORY_BYTES];
        for (i, &tap) in FALLBACK_FIR_TAPS.iter().enumerate() {
            let weight = (tap / sum) as f32;
            let byte_idx = i >> 3;
            let bit_mask = 0x80u8 >> (i & 7);
            for v in 0..256usize {
                if (v as u8 & bit_mask) != 0 {
                    tables[byte_idx][v] += weight;
                } else {
                    tables[byte_idx][v] -= weight;
                }
            }
        }
        Self {
            tables,
            delay: vec![[0x69u8; FALLBACK_HISTORY_BYTES]; channels],
            channels,
            output_rate: dsd_bit_rate / 8.0,
        }
    }

    fn reset(&mut self) {
        for d in &mut self.delay {
            *d = [0x69u8; FALLBACK_HISTORY_BYTES];
        }
    }

    fn process(&mut self, interleaved_dsd: &[u8], out: &mut Vec<f32>) {
        let frames = interleaved_dsd.len() / self.channels;
        out.clear();
        out.reserve(frames * self.channels);
        for f in 0..frames {
            for c in 0..self.channels {
                let d = &mut self.delay[c];
                let mut acc = 0.0f32;
                for j in 0..(FALLBACK_HISTORY_BYTES - 1) {
                    d[j] = d[j + 1];
                    acc += self.tables[j][d[j] as usize];
                }
                let newest = interleaved_dsd[f * self.channels + c];
                d[FALLBACK_HISTORY_BYTES - 1] = newest;
                acc += self.tables[FALLBACK_HISTORY_BYTES - 1][newest as usize];
                out.push(acc);
            }
        }
    }
}

enum DsdPcmInner {
    Standard(Box<dyn AudioDecoder>),
    Fallback(FallbackDecimator),
}

/// DSD-to-PCM decimator that reuses `crate::decoders::audio::dsd` for standard DSD64..DSD512
/// streams and falls back to an 8x linear-phase FIR decimator for non-standard rates.
pub struct DsdPcmStage(DsdPcmInner);

impl DsdPcmStage {
    pub fn new(dsd_bit_rate: f64, channels: usize) -> Option<Self> {
        if !dsd_bit_rate.is_finite() || dsd_bit_rate <= 0.0 || channels == 0 {
            return None;
        }
        let synth = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_DSD/MSBF/INTERLEAVED".to_string(),
            sample_rate: dsd_bit_rate,
            channels: channels as i64,
            bit_depth: Some(1),
            ..Track::default()
        };
        if let Some(dec) = dsd_dec::open(&synth) {
            return Some(Self(DsdPcmInner::Standard(dec)));
        }
        Some(Self(DsdPcmInner::Fallback(FallbackDecimator::new(dsd_bit_rate, channels))))
    }

    pub fn output_rate(&self) -> f64 {
        match &self.0 {
            DsdPcmInner::Standard(d) => d.sample_rate(),
            DsdPcmInner::Fallback(f) => f.output_rate,
        }
    }

    pub fn pre_roll_ns(&self) -> i64 {
        match &self.0 {
            DsdPcmInner::Standard(d) => d.pre_roll_ns(),
            DsdPcmInner::Fallback(_) => 2_000_000,
        }
    }

    pub fn reset(&mut self) {
        match &mut self.0 {
            DsdPcmInner::Standard(d) => d.reset(),
            DsdPcmInner::Fallback(f) => f.reset(),
        }
    }

    pub fn decimate(&mut self, interleaved_dsd: &[u8], out: &mut Vec<f32>) -> bool {
        match &mut self.0 {
            DsdPcmInner::Standard(d) => {
                let Some(pcm) = d.decode(interleaved_dsd) else {
                    return false;
                };
                out.clear();
                out.extend_from_slice(pcm);
                true
            }
            DsdPcmInner::Fallback(f) => {
                f.process(interleaved_dsd, out);
                !out.is_empty()
            }
        }
    }
}
