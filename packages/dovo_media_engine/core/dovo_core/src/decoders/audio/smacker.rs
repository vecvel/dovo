//! Smacker packed DPCM audio decoder (`A_SMACKER`).
//!
//! Each packet holds a 32-bit uncompressed byte count followed by an LSB-first bitstream
//! containing flags, 1–4 pre-order byte Huffman trees (one per byte lane per channel), initial
//! predictor samples, and Huffman-coded byte deltas outputting interleaved `f32` PCM.

use crate::decoders::audio::{AudioDecoder, speakers};
use crate::io;
use crate::media::Track;

/// Opens a Smacker audio decoder for `track` when `track.codec_id == "A_SMACKER"`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.codec_id != "A_SMACKER" {
        return None;
    }
    let bits = track.bit_depth.unwrap_or(16).max(0) as usize;
    SmackerAudioDecoder::new(track.sample_rate, track.channels.max(0) as usize, bits)
        .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

struct LsbBitReader<'a> {
    bytes: &'a [u8],
    end: usize,
    position: usize,
    overrun: bool,
}

impl<'a> LsbBitReader<'a> {
    fn new(bytes: &'a [u8], start: usize) -> Self {
        Self {
            bytes,
            end: bytes.len() * 8,
            position: start * 8,
            overrun: false,
        }
    }

    #[inline]
    fn bit(&mut self) -> usize {
        if self.position >= self.end {
            self.overrun = true;
            self.position += 1;
            return 0;
        }
        let v = ((self.bytes[self.position >> 3] >> (self.position & 7)) & 1) as usize;
        self.position += 1;
        v
    }

    fn read(&mut self, n: usize) -> usize {
        let mut v = 0usize;
        for k in 0..n {
            v |= self.bit() << k;
        }
        v
    }
}

struct ByteTree {
    nodes: Vec<i32>,
}

impl ByteTree {
    fn parse(r: &mut LsbBitReader<'_>) -> Option<Self> {
        let mut nodes = Vec::new();
        let mut leaves = 0usize;
        fn walk(
            r: &mut LsbBitReader<'_>,
            nodes: &mut Vec<i32>,
            leaves: &mut usize,
            depth: usize,
        ) -> bool {
            if depth > 32 || r.overrun {
                return false;
            }
            if r.bit() == 0 {
                if *leaves >= 256 {
                    return false;
                }
                *leaves += 1;
                nodes.push(r.read(8) as i32);
                return true;
            }
            let me = nodes.len();
            nodes.push(0);
            if !walk(r, nodes, leaves, depth + 1) {
                return false;
            }
            nodes[me] = -(nodes.len() as i32);
            walk(r, nodes, leaves, depth + 1)
        }
        if !walk(r, &mut nodes, &mut leaves, 0) {
            return None;
        }
        Some(Self { nodes })
    }

    #[inline]
    fn decode(&self, r: &mut LsbBitReader<'_>) -> usize {
        let mut i = 0usize;
        while self.nodes[i] < 0 {
            if r.bit() == 1 {
                i = (-self.nodes[i]) as usize;
            } else {
                i += 1;
            }
            if r.overrun || i >= self.nodes.len() {
                return 0;
            }
        }
        self.nodes[i] as usize
    }
}

/// Software decoder for Smacker's Huffman-coded DPCM audio (`A_SMACKER`).
pub struct SmackerAudioDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    sixteen_bit: bool,
    out: Vec<f32>,
}

impl SmackerAudioDecoder {
    pub fn new(sample_rate: f64, channels: usize, bits: usize) -> Option<Self> {
        if sample_rate <= 0.0 || (channels != 1 && channels != 2) {
            return None;
        }
        let speakers = speakers::wave_default(channels)?;
        Some(Self {
            sample_rate,
            channels,
            speakers,
            sixteen_bit: bits == 16,
            out: Vec::new(),
        })
    }

    /// Decodes one Smacker audio packet into interleaved `f32` samples scaled to `[-1, 1]`.
    pub fn unpack(b: &[u8], channels: usize, sixteen_bit: bool) -> Option<Vec<f32>> {
        if b.len() <= 4 {
            return None;
        }
        let size = io::u32_le(b, 0) as usize;
        if size > (1 << 24) {
            return None;
        }
        let mut r = LsbBitReader::new(b, 4);
        if r.bit() != 1 {
            return Some(Vec::new());
        }
        let stereo = r.bit();
        let wide = r.bit();
        if stereo != usize::from(channels == 2) || wide != usize::from(sixteen_bit) {
            return None;
        }
        let bytes_per_sample = wide + 1;
        let per_frame = channels * bytes_per_sample;
        if !size.is_multiple_of(per_frame) {
            return None;
        }
        let sample_count = size / bytes_per_sample;
        if sample_count == 0 {
            return Some(Vec::new());
        }
        let tree_count = 1usize << (wide + stereo);
        let mut trees = Vec::with_capacity(tree_count);
        for _ in 0..tree_count {
            let _ = r.bit();
            let tree = ByteTree::parse(&mut r)?;
            let _ = r.bit();
            trees.push(tree);
        }

        let mut out = vec![0.0f32; sample_count];
        let mut predictor = [0i32; 2];
        if wide == 1 {
            // Initial 16-bit values stored high-byte first (byte-swapped), last channel first.
            for c in (0..=stereo).rev() {
                let v = r.read(16);
                let swapped = (((v & 0xFF) << 8) | (v >> 8)) as u16;
                predictor[c] = (swapped as i16) as i32;
            }
            for c in 0..=stereo {
                out[c] = predictor[c] as f32 / 32768.0;
            }
            for (i, sample) in out.iter_mut().enumerate().skip(stereo + 1) {
                let c = i & stereo;
                let delta = (trees[2 * c].decode(&mut r) | (trees[2 * c + 1].decode(&mut r) << 8))
                    as i32;
                predictor[c] = (predictor[c].wrapping_add(delta) as u16 as i16) as i32;
                *sample = predictor[c] as f32 / 32768.0;
            }
        } else {
            for c in (0..=stereo).rev() {
                predictor[c] = r.read(8) as i32;
            }
            for c in 0..=stereo {
                out[c] = (predictor[c] as f32 - 128.0) / 128.0;
            }
            for (i, sample) in out.iter_mut().enumerate().skip(stereo + 1) {
                let c = i & stereo;
                predictor[c] = (predictor[c] + trees[c].decode(&mut r) as i32) & 0xFF;
                *sample = (predictor[c] as f32 - 128.0) / 128.0;
            }
        }
        Some(out)
    }
}

impl AudioDecoder for SmackerAudioDecoder {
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
        self.out.clear();
        let pcm = Self::unpack(packet, self.channels, self.sixteen_bit)?;
        if pcm.is_empty() {
            return None;
        }
        self.out = pcm;
        Some(&self.out)
    }

    fn reset(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::TrackKind;

    #[test]
    fn opens_and_rejects_short_or_mismatched_packets() {
        let track = Track {
            kind: TrackKind::Audio,
            codec_id: "A_SMACKER".to_string(),
            sample_rate: 22050.0,
            channels: 1,
            bit_depth: Some(8),
            ..Default::default()
        };
        let mut dec = open(&track).unwrap();
        assert_eq!(dec.sample_rate(), 22050.0);
        assert_eq!(dec.channels(), 1);
        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[0, 0, 0, 0]).is_none());
        // Flag bit 0 = 0 (empty packet) -> returns None.
        assert!(dec.decode(&[4, 0, 0, 0, 0]).is_none());
        // Stereo flag mismatch (bits: present=1, stereo=1, wide=0 -> 0b011 = 3).
        assert!(dec.decode(&[4, 0, 0, 0, 3]).is_none());
        dec.reset();

        let bad = Track {
            codec_id: "A_BINK".to_string(),
            ..track
        };
        assert!(open(&bad).is_none());
    }

    #[test]
    fn decodes_synthetic_8bit_mono_dpcm() {
        // 3 samples of 8-bit mono: initial predictor = 128 (0.0), delta tree = constant +16.
        // Bitstream (LSB-first):
        //   bit 0: present = 1
        //   bit 1: stereo = 0
        //   bit 2: wide = 0
        //   bit 3: tree lead = 0
        //   bit 4: leaf = 0
        //   bits 5..13: value = 16 (0x10)
        //   bit 13: tree trail = 0
        //   bits 14..22: initial predictor = 128 (0x80)
        let mut bits: u32 = 0;
        bits |= 1 << 0;
        bits |= 16 << 5;
        bits |= 128 << 14;
        let mut pkt = Vec::new();
        pkt.extend_from_slice(&3u32.to_le_bytes());
        pkt.extend_from_slice(&bits.to_le_bytes());

        let track = Track {
            kind: TrackKind::Audio,
            codec_id: "A_SMACKER".to_string(),
            sample_rate: 22050.0,
            channels: 1,
            bit_depth: Some(8),
            ..Default::default()
        };
        let mut dec = open(&track).unwrap();
        let pcm = dec.decode(&pkt).unwrap();
        assert_eq!(pcm.len(), 3);
        assert!((pcm[0] - 0.0).abs() < 1e-6);
        assert!((pcm[1] - 16.0 / 128.0).abs() < 1e-6);
        assert!((pcm[2] - 32.0 / 128.0).abs() < 1e-6);
    }
}
