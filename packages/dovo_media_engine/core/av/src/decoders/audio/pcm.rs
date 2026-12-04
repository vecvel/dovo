//! Linear PCM (`A_PCM/INT/*`, `A_PCM/FLOAT/*`) and ITU-T G.711 A-law / mu-law (`A_PCM/ALAW`,
//! `A_PCM/MULAW`) decoders outputting interleaved `f32` PCM.

use dovo_base::samples::speakers;
use super::AudioDecoder;

pub struct LinearPcmDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    bytes_per_sample: usize,
    big_endian: bool,
    is_float: bool,
    pcm: Vec<f32>,
}

impl LinearPcmDecoder {
    pub fn new(sample_rate: f64, channels: i64, bits: i64, big_endian: bool, is_float: bool) -> Option<Self> {
        if !sample_rate.is_finite() || sample_rate <= 0.0 || !(1..=8).contains(&channels) {
            return None;
        }
        if !matches!(bits, 8 | 16 | 24 | 32) || (is_float && bits != 32) {
            return None;
        }
        let ch = channels as usize;
        let sp = speakers::wave_default(ch)?;
        Some(Self {
            sample_rate,
            channels: ch,
            speakers: sp,
            bytes_per_sample: (bits / 8) as usize,
            big_endian,
            is_float,
            pcm: Vec::new(),
        })
    }
}

impl AudioDecoder for LinearPcmDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let stride = self.bytes_per_sample * self.channels;
        let frames = packet.len() / stride;
        if frames == 0 {
            return None;
        }
        let count = frames * self.channels;
        self.pcm.resize(count, 0.0);
        let n = self.bytes_per_sample;
        let shift = 32 - 8 * n;

        for (i, dst) in self.pcm[..count].iter_mut().enumerate() {
            let o = i * n;
            let mut v = 0u32;
            if self.big_endian {
                for k in 0..n {
                    v = (v << 8) | packet[o + k] as u32;
                }
            } else {
                for k in (0..n).rev() {
                    v = (v << 8) | packet[o + k] as u32;
                }
            }
            *dst = if self.is_float {
                f32::from_bits(v)
            } else if n == 1 {
                (v as f32 - 128.0) / 128.0
            } else {
                ((v << shift) as i32) as f32 / 2_147_483_648.0
            };
        }
        Some(&self.pcm[..count])
    }

    fn reset(&mut self) {}
}

pub struct G711Decoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    table: [f32; 256],
    pcm: Vec<f32>,
}

impl G711Decoder {
    pub fn new(sample_rate: f64, channels: i64, a_law: bool) -> Option<Self> {
        if !sample_rate.is_finite() || sample_rate <= 0.0 || !(1..=8).contains(&channels) {
            return None;
        }
        let ch = channels as usize;
        let sp = speakers::wave_default(ch)?;
        let mut table = [0.0f32; 256];
        for (i, slot) in table.iter_mut().enumerate() {
            let sample = if a_law { Self::decode_alaw(i as u8) } else { Self::decode_mulaw(i as u8) };
            *slot = sample as f32 / 32768.0;
        }
        Some(Self { sample_rate, channels: ch, speakers: sp, table, pcm: Vec::new() })
    }

    #[inline]
    fn decode_alaw(code: u8) -> i32 {
        let b = (code ^ 0x55) as i32;
        let segment = (b >> 4) & 7;
        let step = b & 0x0F;
        let magnitude = if segment == 0 {
            (step << 4) + 8
        } else {
            ((step << 4) + 0x108) << (segment - 1)
        };
        if (b & 0x80) != 0 { magnitude } else { -magnitude }
    }

    #[inline]
    fn decode_mulaw(code: u8) -> i32 {
        let b = (!code) as i32;
        let segment = (b >> 4) & 7;
        let step = b & 0x0F;
        let magnitude = (((step << 3) + 0x84) << segment) - 0x84;
        if (b & 0x80) != 0 { -magnitude } else { magnitude }
    }
}

impl AudioDecoder for G711Decoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let frames = packet.len() / self.channels;
        if frames == 0 {
            return None;
        }
        let count = frames * self.channels;
        self.pcm.resize(count, 0.0);
        for (dst, &src) in self.pcm[..count].iter_mut().zip(&packet[..count]) {
            *dst = self.table[src as usize];
        }
        Some(&self.pcm[..count])
    }

    fn reset(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linear_pcm_int16_and_g711() {
        let mut dec = LinearPcmDecoder::new(48_000.0, 2, 16, false, false).unwrap();
        let pkt = [0x00u8, 0x40, 0x00, 0xC0]; // +16384, -16384
        let out = dec.decode(&pkt).unwrap();
        assert_eq!(out, &[0.5f32, -0.5f32]);

        let mut mulaw = G711Decoder::new(8000.0, 1, false).unwrap();
        let out = mulaw.decode(&[0xFF, 0x7F]).unwrap();
        assert_eq!(out, &[0.0f32, 0.0f32]);
    }
}
