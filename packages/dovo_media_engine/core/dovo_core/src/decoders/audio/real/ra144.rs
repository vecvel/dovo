//! RealAudio 1.0 (14.4 kbit/s CELP) decoder for `A_REAL/14_4`.

use super::tables::*;
use super::MsbBits;
use crate::codec::real_audio::RealAudioHeader;
use crate::decoders::audio::speakers::speaker::CENTER;
use crate::decoders::audio::AudioDecoder;

const FRAME_BYTES: usize = 20;
const HISTORY: usize = 146;
const FIELD_BITS: [usize; 10] = [6, 5, 5, 4, 4, 3, 3, 3, 3, 2];

pub struct RealAudio144Decoder {
    speakers: [u32; 1],
    old_energy: i32,
    coefficients: [[i32; 10]; 2],
    reflection_rms: [i32; 2],
    excitation: [i16; HISTORY],
    synthesis: [i16; 50],
    pcm_out: Vec<f32>,
}

impl RealAudio144Decoder {
    pub fn new(_header: &RealAudioHeader) -> Option<Self> {
        Some(Self {
            speakers: [CENTER],
            old_energy: 0,
            coefficients: [[0; 10]; 2],
            reflection_rms: [0; 2],
            excitation: [0; HISTORY],
            synthesis: [0; 50],
            pcm_out: Vec::new(),
        })
    }

    fn decode_frame(&mut self, frame: &[u8], out: &mut [f32]) {
        let mut r = MsbBits::new(frame);
        let mut reflection = [0i32; 10];
        for i in 0..10 {
            let book = R144_REFLECTION[i];
            let idx = (r.read(FIELD_BITS[i]) as usize).min(book.len() - 1);
            reflection[i] = book[idx] as i32;
        }
        self.coefficients[0] = Self::predictor(&reflection);
        self.reflection_rms[0] = Self::rms(&reflection);
        let energy = R144_ENERGY[r.read(5) as usize] as i32;
        let mut block_coefs = [[0i16; 10]; 4];
        let mut gains = [0i32; 4];
        gains[0] = self.interpolate(&mut block_coefs[0], 1, true, self.old_energy);
        gains[1] = self.interpolate(
            &mut block_coefs[1],
            2,
            energy <= self.old_energy,
            Self::scaled_root((energy.wrapping_mul(self.old_energy)) as u32) >> 12,
        );
        gains[2] = self.interpolate(&mut block_coefs[2], 3, false, energy);
        gains[3] = Self::rescale(self.reflection_rms[0], energy);
        for (dst, &src) in block_coefs[3].iter_mut().zip(self.coefficients[0].iter()) {
            *dst = src as i16;
        }
        for b in 0..4 {
            let adaptive = r.read(7) as usize;
            let gain = r.read(8) as usize;
            let fixed1 = r.read(7) as usize;
            let fixed2 = r.read(7) as usize;
            self.synthesize_block(&block_coefs[b], adaptive, fixed1, fixed2, gains[b], gain);
            for j in 0..40 {
                let v = ((self.synthesis[j + 10] as i32) * 4).clamp(-32768, 32767);
                out[b * 40 + j] = v as f32 / 32768.0;
            }
        }
        self.old_energy = energy;
        self.reflection_rms[1] = self.reflection_rms[0];
        self.coefficients.swap(0, 1);
    }

    fn predictor(reflection: &[i32; 10]) -> [i32; 10] {
        let mut current = [0i32; 10];
        let mut previous = [0i32; 10];
        for i in 0..10 {
            current[i] = reflection[i].wrapping_mul(16);
            for j in 0..i {
                current[j] = ((reflection[i].wrapping_mul(previous[i - j - 1])) >> 12).wrapping_add(previous[j]);
            }
            std::mem::swap(&mut current, &mut previous);
        }
        for slot in &mut previous {
            *slot >>= 4;
        }
        previous
    }

    fn reflections(coefs: &[i16; 10]) -> Option<[i32; 10]> {
        let mut refl = [0i32; 10];
        let mut upper = [0i32; 10];
        let mut lower = [0i32; 10];
        for i in 0..10 {
            upper[i] = coefs[i] as i32;
        }
        refl[9] = upper[9];
        if (upper[9] as u32).wrapping_add(0x1000) > 0x1FFF {
            return None;
        }
        for i in (0..=8).rev() {
            let mut b = 0x1000 - ((upper[i + 1].wrapping_mul(upper[i + 1])) >> 12);
            if b == 0 {
                b = -2;
            }
            b = 0x100_0000 / b;
            for j in 0..=i {
                lower[j] = ((upper[j].wrapping_sub((refl[i + 1].wrapping_mul(upper[i - j])) >> 12)).wrapping_mul(b)) >> 12;
            }
            if (lower[i] as u32).wrapping_add(0x1000) > 0x1FFF {
                return None;
            }
            refl[i] = lower[i];
            std::mem::swap(&mut lower, &mut upper);
        }
        Some(refl)
    }

    fn scaled_root(value: u32) -> i32 {
        let mut x = value;
        let mut s = 2u32;
        while x > 0xFFF {
            s += 1;
            x >>= 2;
        }
        (Self::integer_sqrt(x << 20) as i32) << s
    }

    fn integer_sqrt(v: u32) -> u32 {
        let mut root = (v as f64).sqrt() as u32;
        while (root as u64) * (root as u64) > v as u64 {
            root -= 1;
        }
        while ((root as u64 + 1) * (root as u64 + 1)) <= v as u64 {
            root += 1;
        }
        root
    }

    fn rms(refl: &[i32; 10]) -> i32 {
        let mut result: u32 = 0x10000;
        let mut b = 10u32;
        for &r in refl {
            let factor = ((0x100_0000i32.wrapping_sub(r.wrapping_mul(r))) >> 12) as u32;
            result = factor.wrapping_mul(result) >> 12;
            if result == 0 {
                return 0;
            }
            while result <= 0x3FFF {
                b += 1;
                result <<= 2;
            }
        }
        Self::scaled_root(result) >> b
    }

    fn rescale(rms: i32, energy: i32) -> i32 {
        ((rms as u32).wrapping_mul(energy as u32) >> 10) as i32
    }

    fn interpolate(&self, out: &mut [i16; 10], weight: i32, fallback_to_old: bool, energy: i32) -> i32 {
        let b = 4 - weight;
        for (dst, (&c0, &c1)) in out.iter_mut().zip(self.coefficients[0].iter().zip(self.coefficients[1].iter())) {
            *dst = ((weight.wrapping_mul(c0).wrapping_add(b.wrapping_mul(c1))) >> 2)
                as i16;
        }
        if let Some(refl) = Self::reflections(out) {
            return Self::rescale(Self::rms(&refl), energy);
        }
        let k = usize::from(fallback_to_old);
        for (dst, &src) in out.iter_mut().zip(self.coefficients[k].iter()) {
            *dst = src as i16;
        }
        Self::rescale(self.reflection_rms[k], energy)
    }

    fn synthesize_block(
        &mut self,
        coefs: &[i16; 10],
        adaptive: usize,
        fixed1: usize,
        fixed2: usize,
        block_gain: i32,
        gain: usize,
    ) {
        let mut gains = [0i32; 3];
        let mut repeated = [0i16; 40];
        if adaptive > 0 {
            let lag = adaptive + 19;
            let start = HISTORY - lag;
            for (j, dst) in repeated.iter_mut().enumerate() {
                *dst = self.excitation[start + (j % lag)];
            }
            let mut energy: u32 = 0;
            for &v in &repeated {
                energy = energy.wrapping_add(((v as i32) * (v as i32)) as u32);
            }
            let inverse = if energy == 0 { 0 } else { 0x2000_0000 / (Self::scaled_root(energy) >> 8) };
            gains[0] = ((inverse as u32).wrapping_mul(block_gain as u32) >> 12) as i32;
        }
        gains[1] = (R144_CODEBOOK1_BASE[fixed1] as i32).wrapping_mul(block_gain) >> 8;
        gains[2] = (R144_CODEBOOK2_BASE[fixed2] as i32).wrapping_mul(block_gain) >> 8;
        self.excitation.copy_within(40..HISTORY, 0);
        let mut v = [0i32; 3];
        let shift = R144_GAIN_SHIFT[gain] as u32;
        let start_i = if adaptive > 0 { 0 } else { 1 };
        for i in start_i..3 {
            v[i] = ((R144_GAIN_VALUES[gain * 3 + i] as i32 as u32).wrapping_mul(gains[i] as u32) >> shift) as i32;
        }
        let book1 = fixed1 * 40;
        let book2 = fixed2 * 40;
        for j in 0..40 {
            let mut sum = (R144_CODEBOOK1[book1 + j] as i32)
                .wrapping_mul(v[1])
                .wrapping_add((R144_CODEBOOK2[book2 + j] as i32).wrapping_mul(v[2]));
            if v[0] != 0 {
                sum = sum.wrapping_add((repeated[j] as i32).wrapping_mul(v[0]));
            }
            self.excitation[HISTORY - 40 + j] = (sum >> 12) as i16;
        }
        self.synthesis.copy_within(40..50, 0);
        for n in 0..40 {
            let mut sum = 0xFFFi32;
            for i in 1..=10 {
                sum = sum.wrapping_sub((coefs[i - 1] as i32).wrapping_mul(self.synthesis[10 + n - i] as i32));
            }
            let value = (sum >> 12).wrapping_add(self.excitation[HISTORY - 40 + n] as i32);
            if !(-32768..=32767).contains(&value) {
                self.synthesis.fill(0);
                return;
            }
            self.synthesis[10 + n] = value as i16;
        }
    }
}

impl AudioDecoder for RealAudio144Decoder {
    fn sample_rate(&self) -> f64 {
        8000.0
    }
    fn channels(&self) -> usize {
        1
    }
    fn speakers(&self) -> &[u32] {
        &self.speakers
    }
    fn frames_per_packet(&self) -> usize {
        160
    }
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let frames = packet.len() / FRAME_BYTES;
        if frames == 0 {
            return None;
        }
        self.pcm_out.resize(frames * 160, 0.0);
        let mut frame_out = [0.0f32; 160];
        for f in 0..frames {
            self.decode_frame(&packet[f * FRAME_BYTES..(f + 1) * FRAME_BYTES], &mut frame_out);
            self.pcm_out[f * 160..(f + 1) * 160].copy_from_slice(&frame_out);
        }
        Some(&self.pcm_out)
    }
    fn reset(&mut self) {
        self.old_energy = 0;
        self.coefficients = [[0; 10]; 2];
        self.reflection_rms = [0; 2];
        self.excitation = [0; HISTORY];
        self.synthesis = [0; 50];
    }
}
