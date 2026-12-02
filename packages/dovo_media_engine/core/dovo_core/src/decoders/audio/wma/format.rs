//! `WAVEFORMATEX` header parsing and WMA frame-length / speaker layout helpers.

use crate::decoders::audio::speakers;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WmaCodec {
    V1,
    V2,
    Pro,
    Lossless,
    Voice,
}

#[derive(Clone, Debug)]
pub struct WmaFormat {
    pub codec: WmaCodec,
    pub channels: usize,
    pub sample_rate: usize,
    pub bit_rate: usize,
    pub block_align: usize,
    pub bits_per_sample: usize,
    pub extra: Vec<u8>,
}

impl WmaFormat {
    pub fn codec_from_tag(tag: u16) -> Option<WmaCodec> {
        match tag {
            0x0160 => Some(WmaCodec::V1),
            0x0161 => Some(WmaCodec::V2),
            0x0162 => Some(WmaCodec::Pro),
            0x0163 => Some(WmaCodec::Lossless),
            0x000A => Some(WmaCodec::Voice),
            _ => None,
        }
    }

    pub fn parse_wave_format(data: &[u8]) -> Option<Self> {
        if data.len() < 16 {
            return None;
        }
        let u16_le = |i: usize| -> usize { u16::from_le_bytes([data[i], data[i + 1]]) as usize };
        let u32_le = |i: usize| -> usize {
            u32::from_le_bytes([data[i], data[i + 1], data[i + 2], data[i + 3]]) as usize
        };
        let codec = Self::codec_from_tag(u16_le(0) as u16)?;
        let channels = u16_le(2);
        let sample_rate = u32_le(4);
        let bit_rate = u32_le(8).saturating_mul(8);
        let block_align = u16_le(12);
        let bits_per_sample = u16_le(14);
        let extra = if data.len() >= 18 {
            let size = u16_le(16).min(data.len() - 18);
            data[18..18 + size].to_vec()
        } else {
            Vec::new()
        };
        if channels == 0 || sample_rate == 0 || block_align == 0 {
            return None;
        }
        Some(Self {
            codec,
            channels,
            sample_rate,
            bit_rate,
            block_align,
            bits_per_sample,
            extra,
        })
    }

    #[inline]
    pub fn extra16(&self, offset: usize) -> Option<usize> {
        if offset + 2 <= self.extra.len() {
            Some(u16::from_le_bytes([self.extra[offset], self.extra[offset + 1]]) as usize)
        } else {
            None
        }
    }

    #[inline]
    pub fn extra32(&self, offset: usize) -> Option<u32> {
        let lo = self.extra16(offset)? as u32;
        let hi = self.extra16(offset + 2)? as u32;
        Some(lo | (hi << 16))
    }

    pub fn frame_length_bits(sample_rate: usize, version: usize, flags: usize) -> usize {
        let mut bits: usize = if sample_rate <= 16000 {
            9
        } else if sample_rate <= 22050 || (sample_rate <= 32000 && version == 1) {
            10
        } else if sample_rate <= 48000 || version < 3 {
            11
        } else if sample_rate <= 96000 {
            12
        } else {
            13
        };
        if version == 3 {
            match flags & 0x6 {
                0x2 => bits += 1,
                0x4 => bits = bits.saturating_sub(1),
                0x6 => bits = bits.saturating_sub(2),
                _ => {}
            }
        }
        bits
    }

    pub fn speakers(mask: u32, channels: usize) -> Option<Vec<u32>> {
        speakers::wave(mask, channels)
            .or_else(|| speakers::wave_default(channels).map(|s| s.to_vec()))
    }
}
