//! Cook (RealAudio G2 / RealAudio 8) decoder for `A_REAL/COOK`.

use std::sync::OnceLock;

use super::tables::*;
use super::{MsbBits, PrefixCode};
use crate::codec::real_audio::RealAudioHeader;
use crate::decoders::audio::mdct::Mdct;
use crate::decoders::audio::speakers::speaker::*;
use crate::decoders::audio::AudioDecoder;

const BAND_SIZE: usize = 20;
const SCRAMBLE: [u8; 4] = [0x37, 0xC5, 0x11, 0xF2];

struct CookTablesCache {
    envelope: Vec<PrefixCode>,
    vector: Vec<PrefixCode>,
}

fn cook_codes() -> &'static CookTablesCache {
    static C: OnceLock<CookTablesCache> = OnceLock::new();
    C.get_or_init(|| CookTablesCache {
        envelope: (0..13)
            .map(|i| PrefixCode::from_u8(COOK_ENVELOPE_LENGTHS[i], COOK_ENVELOPE_SYMBOLS[i]))
            .collect(),
        vector: (0..7)
            .map(|i| PrefixCode::from_u16(COOK_VECTOR_LENGTHS[i], COOK_VECTOR_SYMBOLS[i]))
            .collect(),
    })
}

/// Signs of the noise-filled coefficients: the top bit of the additive lagged-Fibonacci sequence
/// `x[n] = x[n - 55] + x[n - 24]` (mod 2^32), one word per noise coefficient, shared by every
/// channel and group in decode order, starting from [`COOK_NOISE_SEED`].
struct NoiseSigns {
    lags: [u32; 55],
    at: usize,
}

impl NoiseSigns {
    fn new() -> Self {
        Self { lags: COOK_NOISE_SEED, at: 0 }
    }

    /// Whether the next noise coefficient is negative.
    #[inline]
    fn negative(&mut self) -> bool {
        // `lags[at]` holds x[n - 55]; x[n - 24] sits 31 slots further round the ring.
        let short = if self.at >= 24 { self.at - 24 } else { self.at + 31 };
        let x = self.lags[self.at].wrapping_add(self.lags[short]);
        self.lags[self.at] = x;
        self.at = if self.at == 54 { 0 } else { self.at + 1 };
        x < 0x8000_0000
    }
}

struct Group {
    channels: usize,
    joint: bool,
    subbands: usize,
    joint_start: usize,
    coupling_bits: usize,
    total_subbands: usize,
    vector_bits: usize,
    halves: bool,
    first_channel: usize,
    size: usize,
    coupling: Option<PrefixCode>,
    overlap: Vec<Vec<f32>>,
    gains: [[i32; 9]; 2],
    last_gains: [[i32; 9]; 2],
}

pub struct CookDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    groups: Vec<Group>,
    samples: usize,
    frame_bytes: usize,
    mdct: Mdct,
    window: Vec<f32>,
    smooth_gains: [f32; 31],
    frames_to_skip: usize,
    noise: NoiseSigns,
    coefficients: [[f32; 1060]; 2],
    joint_buf: [f32; 1060],
    time_buffer: Vec<f32>,
    work_block: Vec<f32>,
    output: Vec<f32>,
    pcm_out: Vec<f32>,
    unscrambled: Vec<u8>,
}

impl CookDecoder {
    pub fn new(header: &RealAudioHeader) -> Option<Self> {
        let config = &header.config;
        let channel_count = usize::try_from(header.channels).ok()?;
        if channel_count == 0
            || channel_count > 8
            || header.sample_rate <= 0
            || header.sub_packet_size == 0
            || config.len() < 8
        {
            return None;
        }
        let frame_bytes = header.sub_packet_size;
        let mut list: Vec<Group> = Vec::new();
        let mut mask = 0u32;
        let mut offset = 0usize;
        let mut used = 0usize;
        let mut spc = 0usize;

        while offset + 8 <= config.len() && list.len() < 5 {
            let be = |at: usize, n: usize| -> usize {
                if offset + at + n > config.len() {
                    return 0;
                }
                let mut v = 0usize;
                for k in 0..n {
                    v = (v << 8) | config[offset + at + k] as usize;
                }
                v
            };
            let version = be(0, 4);
            let per_frame = be(4, 2);
            let subbands = be(6, 2);
            let joint_start = be(12, 2);
            let coupling_bits = be(14, 2);
            let mut g_channels = 1usize;
            let mut g_joint = false;
            let mut g_halves = false;
            let mut total_subbands = subbands;
            let mut group_samples = per_frame / channel_count;
            let mut step = 16usize;

            match version {
                0x0100_0001 => {
                    if channel_count != 1 {
                        return None;
                    }
                }
                0x0100_0002 => {
                    if channel_count != 1 {
                        g_channels = 2;
                        g_halves = true;
                    }
                }
                0x0100_0003 => {
                    if channel_count != 2 {
                        return None;
                    }
                    if config.len() - offset >= 16 {
                        g_joint = true;
                        g_channels = 2;
                        total_subbands = subbands + joint_start;
                    }
                }
                0x0200_0000 => {
                    let group_mask = be(16, 4) as u32;
                    mask |= group_mask;
                    step = 20;
                    if group_mask.count_ones() > 1 {
                        g_joint = true;
                        g_channels = 2;
                        total_subbands = subbands + joint_start;
                        group_samples = per_frame >> 1;
                    } else {
                        group_samples = per_frame;
                    }
                }
                _ => return None,
            }

            let mut vector_bits = 5usize;
            if g_joint {
                if group_samples > 256 {
                    vector_bits = 6;
                }
                if group_samples > 512 {
                    vector_bits = 7;
                }
            }
            if joint_start >= 51
                || subbands == 0
                || subbands > 50
                || total_subbands > 53
                || (g_joint && joint_start > subbands)
                || coupling_bits > 6
                || coupling_bits < usize::from(g_joint) * 2
            {
                return None;
            }
            if list.is_empty() {
                spc = group_samples;
            } else if group_samples != spc {
                return None;
            }
            let coupling = if g_joint {
                Some(PrefixCode::from_u8(
                    COOK_COUPLING_LENGTHS[coupling_bits - 2],
                    COOK_COUPLING_SYMBOLS[coupling_bits - 2],
                ))
            } else {
                None
            };
            let first_channel = used;
            used += g_channels;
            if used > channel_count {
                return None;
            }
            list.push(Group {
                channels: g_channels,
                joint: g_joint,
                subbands,
                joint_start,
                coupling_bits,
                total_subbands,
                vector_bits,
                halves: g_halves,
                first_channel,
                size: 0,
                coupling,
                overlap: Vec::new(),
                gains: [[0; 9]; 2],
                last_gains: [[0; 9]; 2],
            });
            offset += step;
        }

        if list.is_empty() || !matches!(spc, 256 | 512 | 1024) || (mask != 0 && mask.count_ones() as usize != used) {
            return None;
        }
        let mdct = Mdct::new(2 * spc)?;
        let scale = (2.0 / spc as f64).sqrt() as f32;
        let window = Mdct::sine_window(spc).into_iter().map(|v| v * scale).collect();
        let segment = spc / 8;
        let mut smooth_gains = [0.0f32; 31];
        for (i, slot) in smooth_gains.iter_mut().enumerate() {
            *slot = 2.0f64.powi(i as i32 - 15).powf(1.0 / segment as f64) as f32;
        }
        for g in &mut list {
            g.overlap = vec![vec![0.0f32; spc]; g.channels];
        }
        let sp = Self::build_speakers(mask, used);
        Some(Self {
            sample_rate: header.sample_rate as f64,
            channels: used,
            speakers: sp,
            groups: list,
            samples: spc,
            frame_bytes,
            mdct,
            window,
            smooth_gains,
            frames_to_skip: 2,
            noise: NoiseSigns::new(),
            coefficients: [[0.0; 1060]; 2],
            joint_buf: [0.0; 1060],
            time_buffer: vec![0.0; 2 * spc],
            work_block: vec![0.0; spc],
            output: vec![0.0; spc * used],
            pcm_out: Vec::new(),
            unscrambled: Vec::new(),
        })
    }

    fn build_speakers(mask: u32, count: usize) -> Vec<u32> {
        const BY_BIT: [u32; 11] = [
            LEFT,
            RIGHT,
            CENTER,
            LFE,
            LEFT_SURROUND,
            RIGHT_SURROUND,
            LEFT_CENTER,
            RIGHT_CENTER,
            CENTER_SURROUND,
            LEFT_SURROUND_DIRECT,
            RIGHT_SURROUND_DIRECT,
        ];
        if mask != 0 {
            let list: Vec<u32> = BY_BIT
                .iter()
                .enumerate()
                .filter_map(|(i, &sp)| ((mask & (1u32 << i)) != 0).then_some(sp))
                .collect();
            if list.len() == count {
                return list;
            }
        }
        match count {
            1 => vec![CENTER],
            2 => vec![LEFT, RIGHT],
            _ => [LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND, REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT]
                .into_iter()
                .take(count)
                .collect(),
        }
    }

    fn decode_frame(&mut self, frame: &[u8]) -> bool {
        let n_groups = self.groups.len();
        let mut sizes = [0usize; 5];
        sizes[0] = self.frame_bytes;
        if n_groups > 1 {
            for i in 1..n_groups {
                sizes[i] = 2 * frame[self.frame_bytes - n_groups + i] as usize;
                let Some(rem) = sizes[0].checked_sub(sizes[i] + 1) else {
                    return false;
                };
                sizes[0] = rem;
            }
        }
        let mut offset = 0usize;
        for (i, &sz) in sizes.iter().enumerate().take(n_groups) {
            self.groups[i].size = sz;
            if offset + sz > frame.len() || !self.decode_group(i, &frame[offset..offset + sz]) {
                return false;
            }
            offset += sz;
        }
        true
    }

    fn unscramble(&mut self, bytes: &[u8]) {
        self.unscrambled.resize(bytes.len(), 0);
        for (k, &b) in bytes.iter().enumerate() {
            self.unscrambled[k] = b ^ SCRAMBLE[k & 3];
        }
    }

    fn decode_group(&mut self, g_idx: usize, data: &[u8]) -> bool {
        let halves = self.groups[g_idx].halves;
        let size = self.groups[g_idx].size;
        let joint = self.groups[g_idx].joint;
        let g_channels = self.groups[g_idx].channels;
        let channel_bits = if halves { size * 8 / 2 } else { size * 8 };
        self.coefficients[0].fill(0.0);
        self.coefficients[1].fill(0.0);

        let first_len = (channel_bits / 8).min(data.len());
        self.unscramble(&data[..first_len]);
        let buf = std::mem::take(&mut self.unscrambled);
        let ok = {
            let mut reader = MsbBits::new(&buf);
            Self::read_gains(&mut reader, 0, &mut self.groups[g_idx]);
            if joint {
                self.decode_joint(&mut reader, g_idx, channel_bits)
            } else if !self.decode_channel(&mut reader, g_idx, channel_bits, 0) {
                false
            } else if g_channels == 2 {
                let half = size / 2;
                let end = data.len().min(half + channel_bits / 8);
                if half > end {
                    false
                } else {
                    let second_bytes: Vec<u8> = data[half..end]
                        .iter()
                        .enumerate()
                        .map(|(k, &b)| b ^ SCRAMBLE[k & 3])
                        .collect();
                    let mut second = MsbBits::new(&second_bytes);
                    Self::read_gains(&mut second, 1, &mut self.groups[g_idx]);
                    self.decode_channel(&mut second, g_idx, channel_bits, 1)
                }
            } else {
                true
            }
        };
        self.unscrambled = buf;
        if !ok {
            return false;
        }
        for c in 0..g_channels {
            self.synthesize(c, g_idx, if joint { 0 } else { c });
        }
        true
    }

    fn read_gains(r: &mut MsbBits<'_>, k: usize, g: &mut Group) {
        g.last_gains[k] = g.gains[k];
        let mut steps = 0usize;
        while r.bits_left() > 0 && r.bit() {
            steps += 1;
        }
        let mut i = 0usize;
        for _ in 0..steps {
            let index = r.read(3) as usize;
            let gain = if r.bit() { r.read(4) as i32 - 7 } else { -1 };
            while i <= index && i < 9 {
                g.gains[k][i] = gain;
                i += 1;
            }
        }
        while i <= 8 {
            g.gains[k][i] = 0;
            i += 1;
        }
    }

    fn decode_joint(&mut self, r: &mut MsbBits<'_>, g_idx: usize, bits: usize) -> bool {
        let joint_start = self.groups[g_idx].joint_start;
        let subbands = self.groups[g_idx].subbands;
        let coupling_bits = self.groups[g_idx].coupling_bits;
        let mut coupling = [0usize; 20];
        let first = COOK_COUPLING_BAND[joint_start] as usize;
        let last = COOK_COUPLING_BAND[subbands - 1] as usize;
        if first <= last {
            let coded = r.bit();
            for slot in &mut coupling[first..=last] {
                if coded {
                    let Some(v) = self.groups[g_idx].coupling.as_ref().and_then(|c| c.read(r)) else {
                        return false;
                    };
                    if v < 0 {
                        return false;
                    }
                    *slot = v as usize;
                } else {
                    let v = r.read(coupling_bits) as usize;
                    if v == (1 << coupling_bits) - 1 {
                        return false;
                    }
                    *slot = v;
                }
            }
        }
        self.joint_buf.fill(0.0);
        let mut jb = self.joint_buf;
        if !self.decode_spectrum(r, g_idx, bits, &mut jb) {
            return false;
        }
        self.joint_buf = jb;
        for band in 0..joint_start {
            for j in 0..BAND_SIZE {
                self.coefficients[0][band * BAND_SIZE + j] = self.joint_buf[band * 2 * BAND_SIZE + j];
                self.coefficients[1][band * BAND_SIZE + j] = self.joint_buf[band * 2 * BAND_SIZE + BAND_SIZE + j];
            }
        }
        let gains = COOK_COUPLING_GAINS[coupling_bits - 2];
        let top = (1usize << coupling_bits) - 1;
        for band in joint_start..subbands {
            let v = coupling[COOK_COUPLING_BAND[band] as usize];
            let left = gains[v + 1];
            let right = gains[top - v];
            for j in 0..BAND_SIZE {
                let x = self.joint_buf[(joint_start + band) * BAND_SIZE + j];
                self.coefficients[0][band * BAND_SIZE + j] = left * x;
                self.coefficients[1][band * BAND_SIZE + j] = right * x;
            }
        }
        true
    }

    fn decode_channel(&mut self, r: &mut MsbBits<'_>, g_idx: usize, bits: usize, c: usize) -> bool {
        let mut buf = self.coefficients[c];
        let ok = self.decode_spectrum(r, g_idx, bits, &mut buf);
        self.coefficients[c] = buf;
        ok
    }

    fn decode_spectrum(&mut self, r: &mut MsbBits<'_>, g_idx: usize, bits: usize, out: &mut [f32; 1060]) -> bool {
        let total = self.groups[g_idx].total_subbands;
        let joint_start = self.groups[g_idx].joint_start;
        let vector_bits = self.groups[g_idx].vector_bits;
        let codes = cook_codes();

        let mut quant = [0i32; 53];
        quant[0] = r.read(6) as i32 - 6;
        for i in 1..total {
            let mut table = i;
            if i >= joint_start * 2 {
                table -= joint_start;
            } else {
                table = (table / 2).max(1);
            }
            table = table.min(13);
            let Some(step) = codes.envelope[table - 1].read(r) else {
                return false;
            };
            quant[i] = quant[i - 1] + step - 12;
            if quant[i].abs() > 63 {
                return false;
            }
        }

        let vectors = r.read(vector_bits) as usize;
        let mut category = [0usize; 53];
        let mut order = [0usize; 128];
        let slots = 1usize << vector_bits;
        let bits_left = bits as isize - r.position as isize;
        self.allocate(total, slots, &quant[..total], bits_left, &mut category[..total], &mut order[..slots]);
        for &band in &order[..vectors.min(slots)] {
            category[band] += 1;
            if category[band] >= COOK_NOISE_LEVEL.len() {
                category[band] -= 1;
            }
        }
        if category[..total].iter().any(|&c| c > 7) {
            return false;
        }

        let mut index = [0usize; BAND_SIZE];
        let mut sign = [false; BAND_SIZE];
        let mut exhausted = false;
        for band in 0..total {
            let mut cat = category[band];
            if exhausted {
                cat = 7;
            }
            if cat < 7 && !Self::read_vectors(r, cat, bits, &mut index, &mut sign) {
                exhausted = true;
                cat = 7;
            }
            if cat >= 7 {
                index.fill(0);
                sign.fill(false);
            }
            let scale = 2.0f64.powf(quant[band] as f64 / 2.0) as f32;
            let base = band * BAND_SIZE;
            for j in 0..BAND_SIZE {
                let v = if index[j] != 0 {
                    let val = COOK_CENTROIDS[cat][index[j]];
                    if sign[j] { -val } else { val }
                } else {
                    let val = COOK_NOISE_LEVEL[cat];
                    if self.noise.negative() { -val } else { val }
                };
                out[base + j] = v * scale;
            }
        }
        true
    }

    fn read_vectors(
        r: &mut MsbBits<'_>,
        cat: usize,
        bits: usize,
        index: &mut [usize; BAND_SIZE],
        sign: &mut [bool; BAND_SIZE],
    ) -> bool {
        let codes = cook_codes();
        let per = COOK_VALUES_PER_VECTOR[cat] as usize;
        let radix = COOK_LARGEST_INDEX[cat] as usize + 1;
        let count = COOK_VECTORS_PER_BAND[cat] as usize;
        let mut complete = true;
        for i in 0..count {
            let mut value = codes.vector[cat].read(r).unwrap_or(0) as usize;
            if r.position > bits {
                value = 0;
                complete = false;
            }
            for j in (0..per).rev() {
                index[per * i + j] = value % radix;
                value /= radix;
            }
            for j in 0..per {
                if index[per * i + j] != 0 {
                    if r.position < bits {
                        sign[per * i + j] = r.bit();
                    } else {
                        complete = false;
                        sign[per * i + j] = false;
                    }
                } else {
                    sign[per * i + j] = false;
                }
            }
        }
        complete
    }

    fn allocate(
        &self,
        total: usize,
        slots: usize,
        quant: &[i32],
        available: isize,
        category: &mut [usize],
        order: &mut [usize],
    ) {
        let mut budget = available as i32;
        if budget > self.samples as i32 {
            budget = self.samples as i32 + (budget - self.samples as i32) * 5 / 8;
        }
        let clip = |v: i32| -> usize { v.clamp(0, 7) as usize };
        let mut offset = -32i32;
        let mut step = 32i32;
        while step > 0 {
            let mut used = 0i32;
            for &q in quant.iter().take(total) {
                used += COOK_CATEGORY_BITS[clip((step - q + offset) / 2)];
            }
            if used >= budget - 32 {
                offset += step;
            }
            step /= 2;
        }
        let mut up = [0usize; 53];
        let mut down = [0usize; 53];
        let mut used = 0i32;
        for i in 0..total {
            let c = clip((offset - quant[i]) / 2);
            used += COOK_CATEGORY_BITS[c];
            up[i] = c;
            down[i] = c;
        }
        let mut high = used;
        let mut low = used;
        let mut queue = [0usize; 256];
        let mut tail = slots;
        let mut head = slots;
        for _ in 1..slots {
            if high + low > 2 * budget {
                let mut best = -999_999i32;
                let mut pick = None;
                for i in 0..total {
                    if up[i] < 7 {
                        let v = -2 * up[i] as i32 - quant[i] + offset;
                        if v >= best {
                            best = v;
                            pick = Some(i);
                        }
                    }
                }
                let Some(pick) = pick else { break };
                queue[tail] = pick;
                tail += 1;
                high -= COOK_CATEGORY_BITS[up[pick]] - COOK_CATEGORY_BITS[up[pick] + 1];
                up[pick] += 1;
            } else {
                let mut best = 999_999i32;
                let mut pick = None;
                for i in 0..total {
                    if down[i] > 0 {
                        let v = -2 * down[i] as i32 - quant[i] + offset;
                        if v < best {
                            best = v;
                            pick = Some(i);
                        }
                    }
                }
                let Some(pick) = pick else { break };
                head -= 1;
                queue[head] = pick;
                low -= COOK_CATEGORY_BITS[down[pick]] - COOK_CATEGORY_BITS[down[pick] - 1];
                down[pick] -= 1;
            }
        }
        category[..total].copy_from_slice(&down[..total]);
        order[..(slots - 1)].copy_from_slice(&queue[head..head + slots - 1]);
    }

    fn synthesize(&mut self, c: usize, g_idx: usize, profile: usize) {
        let n = self.samples;
        self.mdct.inverse(&self.coefficients[c][..n], &mut self.time_buffer, -1.0 / 32768.0);
        let g = &mut self.groups[g_idx];
        let current = g.gains[profile];
        let previous = g.last_gains[profile];
        let lead = 2.0f64.powi(current[0]) as f32;
        for i in 0..n {
            self.work_block[i] = self.time_buffer[n + i] * lead * self.window[i] - g.overlap[c][i] * self.window[n - 1 - i];
        }
        let segment = n / 8;
        for s in 0..8 {
            if previous[s] == 0 && previous[s + 1] == 0 {
                continue;
            }
            let mut factor = 2.0f64.powi(previous[s]) as f32;
            if previous[s] == previous[s + 1] {
                for i in 0..segment {
                    self.work_block[s * segment + i] *= factor;
                }
            } else {
                let ratio = self.smooth_gains[(15 + previous[s + 1] - previous[s]) as usize];
                for i in 0..segment {
                    self.work_block[s * segment + i] *= factor;
                    factor *= ratio;
                }
            }
        }
        g.overlap[c][..n].copy_from_slice(&self.time_buffer[..n]);
        let channel = g.first_channel + c;
        for i in 0..n {
            self.output[i * self.channels + channel] = self.work_block[i].clamp(-1.0, 1.0);
        }
    }
}

impl AudioDecoder for CookDecoder {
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
        self.samples
    }
    fn pre_roll_ns(&self) -> i64 {
        (2 * self.samples as i64) * 1_000_000_000 / (self.sample_rate.max(1.0) as i64)
    }
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        if self.frame_bytes == 0 || packet.len() < self.frame_bytes {
            return None;
        }
        self.pcm_out.clear();
        let mut start = 0usize;
        while start + self.frame_bytes <= packet.len() {
            if self.decode_frame(&packet[start..start + self.frame_bytes]) {
                if self.frames_to_skip > 0 {
                    self.frames_to_skip -= 1;
                } else {
                    self.pcm_out.extend_from_slice(&self.output);
                }
            }
            start += self.frame_bytes;
        }
        (!self.pcm_out.is_empty()).then_some(&self.pcm_out)
    }
    fn reset(&mut self) {
        self.frames_to_skip = 2;
        self.noise = NoiseSigns::new();
        for g in &mut self.groups {
            for ov in &mut g.overlap {
                ov.fill(0.0);
            }
            g.gains = [[0; 9]; 2];
            g.last_gains = [[0; 9]; 2];
        }
    }
}
