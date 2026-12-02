//! Monkey's Audio (`A_APE`) software audio decoder outputting interleaved `f32` PCM.

use super::entropy::{ApeBitReader, ApeEntropy, ApeFrameBytes, ApeRangeReader};
use super::prediction::{ApeAdaptiveStage, ApeModernPredictor, old_frame};
use super::reader::ApeStreamInfo;
use super::tables::FILTER_STAGES;
use crate::decoders::audio::{AudioDecoder, speakers};

/// Blocks decoded per run in streams 3.93+.
pub const RUN: usize = 4608;

/// Maximum blocks a single frame may claim (encoders use up to 73728 × 16).
pub const MAX_BLOCKS: usize = 1 << 21;

pub struct ApeDecoder {
    sample_rate: f64,
    channels: usize,
    bits_per_sample: usize,
    scale: f32,
    speakers: Vec<u32>,
    version: u16,
    level: u16,
    bytes: ApeFrameBytes,
    stages: [Vec<ApeAdaptiveStage>; 2],
    lane_a: Vec<i32>,
    lane_b: Vec<i32>,
    lane_a2: Vec<i32>,
    lane_b2: Vec<i32>,
    scratch: [i32; 256],
    /// 3.95+ stereo prediction width: 0 = 32-bit, 1 = 64-bit, -1 = undecided (24-bit streams).
    width: i8,
    samples: Vec<i32>,
    pcm: Vec<f32>,
}

impl ApeDecoder {
    pub fn new(info: &ApeStreamInfo) -> Option<Self> {
        if !info.is_decodable() {
            return None;
        }
        let channels = info.channels as usize;
        let bits_per_sample = info.bits as usize;
        let speakers = speakers::wave_default(channels)?;
        let scale = 1.0 / (1u64 << (bits_per_sample - 1)) as f32;
        let plan = if info.version >= 3930 {
            FILTER_STAGES[(info.level / 1000 - 1) as usize]
        } else {
            &[]
        };
        let fixed_steps = info.version < 3980;
        let make_stages = || -> Vec<ApeAdaptiveStage> {
            plan.iter()
                .map(|s| ApeAdaptiveStage::new(s.order, s.shift, fixed_steps))
                .collect()
        };
        let stages = [make_stages(), make_stages()];
        let width = if bits_per_sample == 24 { -1 } else { 0 };

        Some(Self {
            sample_rate: info.sample_rate as f64,
            channels,
            bits_per_sample,
            scale,
            speakers,
            version: info.version,
            level: info.level,
            bytes: ApeFrameBytes::new(),
            stages,
            lane_a: vec![0i32; RUN],
            lane_b: vec![0i32; RUN],
            lane_a2: vec![0i32; RUN],
            lane_b2: vec![0i32; RUN],
            scratch: [0i32; 256],
            width,
            samples: Vec::new(),
            pcm: Vec::new(),
        })
    }

    /// Decodes one packet into interleaved sign-extended integer PCM samples (reusing internal
    /// storage with no steady-state heap allocations).
    pub fn decode_samples(&mut self, packet: &[u8]) -> Option<&[i32]> {
        if packet.len() < 8 {
            return None;
        }
        let blocks = u32::from_le_bytes([packet[0], packet[1], packet[2], packet[3]]) as usize;
        let first_bit = u32::from_le_bytes([packet[4], packet[5], packet[6], packet[7]]) as usize;
        if blocks == 0 || blocks > MAX_BLOCKS || (self.version < 3930 && blocks > 73728) {
            return None;
        }
        // Pre-3.95 streams may read two bytes past their last word.
        let tail = if self.version < 3950 { 2 } else { 0 };
        self.bytes.load(&packet[8..], tail);
        self.decode_frame(blocks, first_bit)
    }

    fn decode_frame(&mut self, blocks: usize, first_bit: usize) -> Option<&[i32]> {
        let mut flags = 0u32;
        let mut entropy = if self.version >= 3900 {
            if !first_bit.is_multiple_of(8) || first_bit > 24 {
                return None;
            }
            let mut at = first_bit / 8;
            if self.bytes.count() < at + 6 {
                return None;
            }
            let crc = self.bytes.word_be(at);
            at += 4;
            if (crc & 0x8000_0000) != 0 {
                if self.bytes.count() < at + 6 {
                    return None;
                }
                flags = self.bytes.word_be(at);
                at += 4;
            }
            // The range coder's first byte carries nothing.
            let mut range = ApeRangeReader::new(&self.bytes, at + 1);
            range.begin();
            ApeEntropy::new(self.version, ApeBitReader::new(&self.bytes, 0), range)
        } else {
            let mut bits = ApeBitReader::new(&self.bytes, first_bit);
            let crc = bits.read(32);
            if self.version > 3820 && (crc & 0x8000_0000) != 0 {
                flags = bits.read(32);
            }
            ApeEntropy::new(self.version, bits, ApeRangeReader::new(&self.bytes, 0))
        };

        let total = blocks.checked_mul(self.channels)?;
        let mono = self.channels == 1 || (flags & 4) != 0;
        let silent = if mono { (flags & 3) != 0 } else { (flags & 3) == 3 };
        if silent {
            self.samples.resize(total, 0);
            self.samples[..total].fill(0);
            return Some(&self.samples[..total]);
        }

        let run = if self.version >= 3930 { RUN } else { blocks };
        if run > self.lane_a.len() {
            self.lane_a.resize(run, 0);
            self.lane_b.resize(run, 0);
            self.lane_a2.resize(run, 0);
            self.lane_b2.resize(run, 0);
        }
        self.samples.resize(total, 0);

        for lane in &mut self.stages {
            for stage in lane {
                stage.reset();
            }
        }
        let mut predictor = ApeModernPredictor::new();
        let modern = self.version >= 3930;
        let cut = (32 - self.bits_per_sample) as u32;
        let mut done = 0usize;

        while done < blocks {
            let n = run.min(blocks - done);
            let a = &mut self.lane_a[..n];
            let b = &mut self.lane_b[..n];
            if self.version >= 3900 {
                entropy.decode_range(a, if mono { None } else { Some(b) });
            } else {
                entropy.decode_rice(a, if mono { None } else { Some(b) });
            }
            if entropy.failed {
                break;
            }

            if !modern {
                old_frame(
                    a,
                    if mono { None } else { Some(b) },
                    self.level,
                    self.version,
                    &mut self.scratch,
                );
            } else {
                for stage in &mut self.stages[0] {
                    stage.run(a);
                }
                if !mono {
                    for stage in &mut self.stages[1] {
                        stage.run(b);
                    }
                }
                if self.version < 3950 {
                    if mono {
                        predictor.mono393(a);
                    } else {
                        predictor.stereo393(a, b);
                    }
                } else if mono {
                    predictor.mono395(a);
                } else if self.width >= 0 {
                    predictor.stereo395(a, b, self.width == 1, false);
                } else {
                    // Undecided 24-bit stereo: run both widths; samples leaving 24 bits rule one out.
                    let a2 = &mut self.lane_a2[..n];
                    let b2 = &mut self.lane_b2[..n];
                    a2.copy_from_slice(a);
                    b2.copy_from_slice(b);
                    let mut wide = predictor;
                    if !predictor.stereo395(a, b, false, true) {
                        self.width = 1;
                    }
                    if !wide.stereo395(a2, b2, true, true) {
                        self.width = 0;
                    }
                    if self.width == 1 {
                        a.copy_from_slice(a2);
                        b.copy_from_slice(b2);
                        predictor = wide;
                    }
                }
            }

            let dst = &mut self.samples[done * self.channels..(done + n) * self.channels];
            if !mono {
                for i in 0..n {
                    let mid = a[i];
                    let side = b[i];
                    let left = side.wrapping_sub(mid / 2);
                    let right = left.wrapping_add(mid);
                    dst[2 * i] = left.wrapping_shl(cut) >> cut;
                    dst[2 * i + 1] = right.wrapping_shl(cut) >> cut;
                }
            } else if self.channels == 2 {
                for i in 0..n {
                    let v = a[i].wrapping_shl(cut) >> cut;
                    dst[2 * i] = v;
                    dst[2 * i + 1] = v;
                }
            } else {
                for i in 0..n {
                    dst[i] = a[i].wrapping_shl(cut) >> cut;
                }
            }
            done += n;
        }

        if done == 0 {
            return None;
        }
        Some(&self.samples[..done * self.channels])
    }
}

impl AudioDecoder for ApeDecoder {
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
        let count = self.decode_samples(packet)?.len();
        self.pcm.resize(count, 0.0);
        let scale = self.scale;
        for (dst, &src) in self.pcm[..count].iter_mut().zip(&self.samples[..count]) {
            *dst = src as f32 * scale;
        }
        Some(&self.pcm[..count])
    }

    fn integer_bits(&self) -> Option<u32> {
        Some(self.bits_per_sample as u32)
    }

    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        self.decode_samples(packet)
    }

    fn reset(&mut self) {}
}
