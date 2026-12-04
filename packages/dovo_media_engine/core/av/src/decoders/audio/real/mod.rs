//! RealAudio decoders: Cook, ATRAC3, RealAudio 1.0 (14.4), RealAudio 2.0 (28.8), and Sipro (ACELP.net).

pub mod atrac3;
pub mod cook;
pub mod ra144;
pub mod ra288;
pub mod sipro;
pub mod tables;

pub use dovo_base::bits::{LsbBits, MsbBits};
use super::AudioDecoder;
use crate::codec::real_audio::RealAudioHeader;
use crate::types::Track;

/// Opens any supported `A_REAL/*` software audio decoder from `track`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    let config = track.codec_private.as_deref()?;
    let header = RealAudioHeader::parse(config, false)
        .or_else(|| RealAudioHeader::parse(config, true))?;
    match track.codec_id.as_str() {
        "A_REAL/COOK" => cook::CookDecoder::new(&header).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_REAL/ATRC" => atrac3::Atrac3Decoder::new(&header).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_REAL/14_4" => ra144::RealAudio144Decoder::new(&header).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_REAL/28_8" => ra288::RealAudio288Decoder::new(&header).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_REAL/SIPR" => sipro::SiproDecoder::new(&header).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        _ => None,
    }
}

/// Canonical prefix code whose codes are assigned in increasing bit-length order.
pub struct PrefixCode {
    counts: [usize; 33],
    symbols: Vec<i32>,
}

impl PrefixCode {
    pub fn from_u8(lengths: &[u8], symbols: &[u8]) -> Self {
        Self::new(lengths, &symbols.iter().map(|&v| v as i32).collect::<Vec<_>>())
    }

    pub fn from_u16(lengths: &[u8], symbols: &[u16]) -> Self {
        Self::new(lengths, &symbols.iter().map(|&v| v as i32).collect::<Vec<_>>())
    }

    pub fn from_i8(lengths: &[u8], symbols: &[i8]) -> Self {
        Self::new(lengths, &symbols.iter().map(|&v| v as i32).collect::<Vec<_>>())
    }

    pub fn new(lengths: &[u8], symbols: &[i32]) -> Self {
        let mut counts = [0usize; 33];
        for &l in lengths {
            if l > 0 && (l as usize) <= 32 {
                counts[l as usize] += 1;
            }
        }
        Self { counts, symbols: symbols.to_vec() }
    }

    #[inline]
    pub fn read(&self, r: &mut MsbBits<'_>) -> Option<i32> {
        let mut code = 0usize;
        let mut first = 0usize;
        let mut index = 0usize;
        for length in 1..=32 {
            code |= r.read(1) as usize;
            let count = self.counts[length];
            if code >= first && code - first < count {
                return self.symbols.get(index + code - first).copied();
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
            if index >= self.symbols.len() {
                return None;
            }
        }
        None
    }
}

/// All-pole synthesis: `out[start + n] = input[n] - sum(i=1..=order) a[i - 1] * out[start + n - i]`.
#[inline]
pub fn synth_filter(out: &mut [f32], start: usize, a: &[f32], input: &[f32], count: usize, order: usize) {
    for n in 0..count {
        let mut v = input[n];
        for i in 1..=order {
            v -= a[i - 1] * out[start + n - i];
        }
        out[start + n] = v;
    }
}
