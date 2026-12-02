//! DTS / DTS-ES / DTS 96/24 / DTS-HD HR / DTS-HD MA / DTS:X / DTS-UHD audio decoder.

pub mod core;
pub mod extensions;
pub mod framing;
pub mod lossless;
pub mod substream;
#[allow(clippy::excessive_precision)]
pub mod tables;
pub mod uhd;
pub mod uhd_ace;
pub mod uhd_loudness;
pub mod uhd_metadata;
pub mod uhd_renderer;
#[allow(clippy::excessive_precision)]
pub mod uhd_tables;

use std::collections::{HashMap, HashSet};

use self::core::{fixed, DtsCoreDecoder, X96Synthesis};
use self::framing::{dts_speaker_mask, DtsCoreHeader};
use self::lossless::{DtsLosslessChannelSet, DtsLosslessDecoder, DtsLosslessFrame, DtsLosslessSmoothing};
use self::substream::DtsExtensionSubstream;
use self::uhd::DtsUhdDecoder;
use crate::decoders::audio::{AudioDecoder, DynamicRange};

pub struct DtsDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    positions: Vec<usize>,
    core: DtsCoreDecoder,
    lossless: DtsLosslessDecoder,
    smoothing: DtsLosslessSmoothing,
    pcm: Vec<f32>,
    /// The frame as 24-bit integers, for lossless playback (`decode_i32`); `pcm` is these over 2^23.
    ints: Vec<i32>,
    played_lossless: bool,
    residual_ready: bool,
    heights_seen: bool,
    band_carry: Vec<Vec<Vec<i32>>>,
    uhd: Option<DtsUhdDecoder>,
    container_rate: f64,
    container_channels: usize,
    /// The loudness target and compression profile asked for (DTS:X streams apply them).
    loudness: (Option<f32>, Option<DynamicRange>),
}

impl DtsDecoder {
    const HEIGHT_POSITIONS: [usize; 4] = [
        dts_speaker_mask::LEFT_HEIGHT,
        dts_speaker_mask::RIGHT_HEIGHT,
        dts_speaker_mask::LEFT_REAR_HEIGHT,
        dts_speaker_mask::RIGHT_REAR_HEIGHT,
    ];
    const FOLD_POSITIONS: [usize; 4] = [
        dts_speaker_mask::LEFT,
        dts_speaker_mask::RIGHT,
        dts_speaker_mask::LEFT_REAR,
        dts_speaker_mask::RIGHT_REAR,
    ];
    const HEIGHT_FOLD: i32 = 23170; // sqrt(1/2) in Q15
    const BED_MASK: usize = 0x1 | 0x2 | 0x4 | 0x20 | 0x80 | 0x100;
    const SURROUND_MASK: usize = 0x8 | 0x10 | 0x200 | 0x400;

    pub fn new(sample_rate: f64, channels: usize) -> Option<Self> {
        let core = DtsCoreDecoder::new(sample_rate, channels.min(6))?;
        let positions = dts_speaker_mask::positions(core.mask);
        let speakers = core.speakers.clone();
        let rate = core.sample_rate;
        let ch = core.channels;
        Some(Self {
            sample_rate: rate,
            channels: ch,
            speakers,
            positions,
            core,
            lossless: DtsLosslessDecoder::new(),
            smoothing: DtsLosslessSmoothing::default(),
            pcm: Vec::new(),
            ints: Vec::new(),
            played_lossless: false,
            residual_ready: false,
            heights_seen: false,
            band_carry: Vec::new(),
            uhd: None,
            container_rate: sample_rate,
            container_channels: channels,
            loudness: (None, None),
        })
    }

    fn configure(&mut self, wanted: &[usize], rate: f64) {
        if wanted == self.positions.as_slice() && (rate - self.sample_rate).abs() < f64::EPSILON {
            return;
        }
        let speakers = dts_speaker_mask::speakers(wanted.iter().fold(0, |m, &p| m | 1 << p));
        if speakers.is_empty() || rate <= 0.0 {
            return;
        }
        self.positions = wanted.to_vec();
        self.channels = speakers.len();
        self.speakers = speakers;
        self.sample_rate = rate;
    }

    fn core_pcm(&mut self) -> Option<&[f32]> {
        self.core.finish_playback();
        let core_positions = dts_speaker_mask::positions(self.core.mask);
        let rate = self.core.output_rate as f64;
        let frames = self.core.frames;
        if !self.played_lossless || (rate - self.sample_rate).abs() > f64::EPSILON {
            self.configure(&core_positions, rate);
            self.core.interleave();
            return Some(&self.core.pcm[..frames * self.channels]);
        }
        let width = self.positions.len();
        self.pcm.resize(frames * width, 0.0);
        self.pcm.fill(0.0);
        self.ints.resize(frames * width, 0);
        self.ints.fill(0);
        let scale = 1.0f32 / 8_388_608.0f32;
        for &position in &core_positions {
            let o = self
                .positions
                .iter()
                .position(|&p| p == position)
                .or_else(|| {
                    if position == dts_speaker_mask::LEFT_SURROUND {
                        self.positions
                            .iter()
                            .position(|&p| p == dts_speaker_mask::LEFT_SIDE)
                    } else {
                        None
                    }
                })
                .or_else(|| {
                    if position == dts_speaker_mask::RIGHT_SURROUND {
                        self.positions
                            .iter()
                            .position(|&p| p == dts_speaker_mask::RIGHT_SIDE)
                    } else {
                        None
                    }
                });
            let Some(o) = o else {
                continue;
            };
            let samples = &self.core.output[position];
            let count = frames.min(samples.len());
            for (n, &sample) in samples[..count].iter().enumerate() {
                let v = fixed::clip23(sample);
                self.ints[n * width + o] = v;
                self.pcm[n * width + o] = v as f32 * scale;
            }
        }
        Some(&self.pcm[..frames * width])
    }

    fn combine(&mut self, frame: &mut DtsLosslessFrame) -> Option<usize> {
        let sets = &mut frame.sets;
        let first_empty = sets
            .first()
            .and_then(|s| s.bands.first())
            .and_then(|b| b.msb.first())
            .is_none_or(Vec::is_empty);
        if first_empty {
            return None;
        }

        let residual_sets = sets
            .iter()
            .filter(|s| s.residual.iter().any(|&r| r))
            .count();
        let recovery = !self.residual_ready && residual_sets > 0 && sets.len() > 1;
        let mut scalable_lsbs = frame.scalable_lsbs;
        if recovery {
            for set in sets.iter_mut() {
                set.clear();
                for c in 0..set.channel_count() {
                    if !set.residual[c] && self.core.core_position(set.positions[c]).is_some() {
                        set.residual[c] = true;
                    }
                }
                if !set.primary {
                    set.downmix_embedded = false;
                }
                set.fixed_lsb_width = 0;
            }
            scalable_lsbs = false;
        }

        for k in 0..sets.len() {
            if sets[k].residual.iter().any(|&r| r) && !self.add_core(sets, k) {
                return None;
            }
            if scalable_lsbs {
                sets[k].assemble(0);
            }
            for band in 1..sets[k].bands.len() {
                sets[k].assemble(band);
            }
        }

        for i in 1..sets.len().max(1) {
            if sets[i].is_hierarchical_downmix() {
                for band in 0..sets[i].bands.len() {
                    if sets[i].bands[band].downmix_embedded {
                        Self::undo_downmix(sets, i, band);
                    }
                }
            }
        }

        let band_count = sets.iter().map(|s| s.bands.len()).max().unwrap_or(1);
        if band_count > 1 {
            if self.band_carry.len() != sets.len() {
                self.band_carry = vec![Vec::new(); sets.len()];
            }
            for (set, carry) in sets.iter_mut().zip(self.band_carry.iter_mut()) {
                set.assemble_frequency_bands(carry);
            }
        }

        let first_sample_rate = sets[0].sample_rate;
        let first_pcm_bits = sets[0].pcm_bits;
        let first_storage_bits = sets[0].storage_bits;
        let frames = sets[0].bands[0].msb[0].len();

        let mut by_position: HashMap<usize, Vec<i32>> = HashMap::new();
        for set in sets.iter() {
            for (i, &position) in set.positions.iter().enumerate() {
                if position >= 0 {
                    let pos = position as usize;
                    if dts_speaker_mask::speaker_for_bit(pos).is_some()
                        && !by_position.contains_key(&pos)
                    {
                        by_position.insert(pos, set.bands[0].msb[i].clone());
                    }
                }
            }
        }
        let mut mask = by_position
            .keys()
            .fold(0usize, |acc, &bit| acc | (1usize << bit));

        let mut heights: Option<Vec<Vec<i32>>> = None;
        if self.heights_seen
            && band_count == 1
            && (mask & !Self::SURROUND_MASK) == Self::BED_MASK
            && mask.count_ones() == 8
        {
            if let Some(ref mut decoded) = frame.heights
                && !recovery
            {
                if scalable_lsbs {
                    decoded.assemble(0);
                }
                let adjust = first_pcm_bits as isize - decoded.pcm_bits as isize;
                heights = Some(
                    decoded.bands[0]
                        .msb
                        .iter()
                        .map(|channel| {
                            if adjust > 0 {
                                let sh = (adjust as u32).min(31);
                                channel.iter().map(|&v| v.wrapping_shl(sh)).collect()
                            } else {
                                channel.clone()
                            }
                        })
                        .collect(),
                );
            }
            for (i, &position) in Self::HEIGHT_POSITIONS.iter().enumerate() {
                let h = heights
                    .as_ref()
                    .and_then(|hs| hs.get(i).cloned())
                    .unwrap_or_else(|| vec![0i32; frames]);
                by_position.insert(position, h);
                mask |= 1usize << position;
            }
        }

        let wanted = dts_speaker_mask::positions(mask);
        self.configure(&wanted, (first_sample_rate * band_count) as f64);
        self.played_lossless = true;
        let storage = if first_storage_bits == 16 { 16usize } else { 24usize };
        let shift = storage as isize - first_pcm_bits as isize;
        let shift_sample = |v: i32, s: isize| -> i32 {
            if s >= 0 {
                v.wrapping_shl((s as u32) & 31)
            } else {
                v >> ((-s).min(31) as u32)
            }
        };
        let mut unshifted = HashSet::new();
        if let Some(ref heights) = heights {
            for (i, height_vec) in heights.iter().enumerate().take(4) {
                let height: Vec<i32> = height_vec
                    .iter()
                    .map(|&v| shift_sample(v, shift))
                    .collect();
                let bed = by_position
                    .get(&Self::FOLD_POSITIONS[i])
                    .cloned()
                    .unwrap_or_default();
                let fold_len = bed.len().min(height.len());
                let folded: Vec<i32> = (0..fold_len)
                    .map(|n| {
                        shift_sample(bed[n], shift)
                            .wrapping_sub(fixed::mul(height[n], Self::HEIGHT_FOLD, 15))
                    })
                    .collect();
                by_position.insert(Self::HEIGHT_POSITIONS[i], height);
                by_position.insert(Self::FOLD_POSITIONS[i], folded);
                unshifted.insert(Self::HEIGHT_POSITIONS[i]);
                unshifted.insert(Self::FOLD_POSITIONS[i]);
            }
        }
        let limit = 1i32 << (storage - 1);
        let scale = 1.0f32 / limit as f32;
        let width = self.positions.len();
        self.pcm.resize(frames * width, 0.0);
        self.ints.resize(frames * width, 0);
        let widen = 24 - storage as u32;
        for (o, &position) in self.positions.iter().enumerate() {
            let Some(samples) = by_position.get(&position) else {
                for n in 0..frames {
                    self.pcm[n * width + o] = 0.0;
                    self.ints[n * width + o] = 0;
                }
                continue;
            };
            let s = if unshifted.contains(&position) {
                0
            } else {
                shift
            };
            for n in 0..frames {
                let v = if n < samples.len() {
                    shift_sample(samples[n], s).clamp(-limit, limit - 1)
                } else {
                    0
                };
                self.pcm[n * width + o] = v as f32 * scale;
                self.ints[n * width + o] = v << widen;
            }
        }
        Some(frames)
    }

    fn add_core(&self, sets: &mut [DtsLosslessChannelSet], k: usize) -> bool {
        let frames = sets[k]
            .bands
            .first()
            .and_then(|b| b.msb.first())
            .map_or(0, Vec::len);
        if sets[k].sample_rate != self.core.output_rate as usize || frames != self.core.frames {
            return false;
        }
        let downmix = if sets[k].hierarchical {
            ((k + 1)..sets.len()).find(|&idx| sets[idx].is_hierarchical_downmix())
        } else {
            None
        };
        let ch_count = sets[k].channel_count();
        let pcm_bits = sets[k].pcm_bits;
        let hierarchy_offset = sets[k].hierarchy_offset;
        for ch in 0..ch_count {
            if !sets[k].residual[ch] {
                continue;
            }
            let Some(position) = self.core.core_position(sets[k].positions[ch]) else {
                return false;
            };
            let shift = 24isize - pcm_bits as isize + sets[k].lsb_width(0, ch) as isize;
            if !(0..=24).contains(&shift) {
                return false;
            }
            let shift_u = shift as u32;
            let round = if shift > 0 { 1i64 << (shift_u - 1) } else { 0 };
            let source = &self.core.output[position];
            if let Some(o) = downmix {
                let inverse = sets[o].downmix_inverse[hierarchy_offset + ch];
                let dst = &mut sets[k].bands[0].msb[ch];
                for n in 0..frames {
                    let s = fixed::mul(source[n], inverse, 16) as i64;
                    dst[n] = dst[n].wrapping_add(fixed::clip23_64((s + round) >> shift_u));
                }
            } else {
                let dst = &mut sets[k].bands[0].msb[ch];
                for n in 0..frames {
                    dst[n] = dst[n].wrapping_add(((source[n] as i64 + round) >> shift_u) as i32);
                }
            }
        }
        true
    }

    fn undo_downmix(sets: &mut [DtsLosslessChannelSet], o: usize, band: usize) {
        let down = sets[o].clone();
        let mut row = 0usize;
        for set in sets.iter_mut() {
            if !set.hierarchical || row >= down.hierarchy_offset {
                continue;
            }
            if band >= set.bands.len() {
                return;
            }
            for j in 0..set.channel_count() {
                for k in 0..down.channel_count() {
                    let coefficient = down.downmix_coefficients[row * down.channel_count() + k];
                    if coefficient == 0 {
                        continue;
                    }
                    let source = &down.bands[band].msb[k];
                    let dst = &mut set.bands[band].msb[j];
                    for (&src_s, dst_s) in source.iter().zip(dst.iter_mut()) {
                        *dst_s = dst_s.wrapping_sub(fixed::mul(src_s, coefficient, 15));
                    }
                    if (band & 1) == 1
                        && band / 2 < set.history.len()
                        && band / 2 < down.history.len()
                    {
                        let pair = band / 2;
                        for (dst_h, &src_h) in set.history[pair][j]
                            .iter_mut()
                            .zip(down.history[pair][k].iter())
                            .take(DtsLosslessChannelSet::HISTORY_LENGTH)
                        {
                            *dst_h = dst_h.wrapping_sub(fixed::mul(src_h, coefficient, 15));
                        }
                    }
                }
                row += 1;
            }
        }
    }
}

impl AudioDecoder for DtsDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn output_pts_ns(&mut self, input_pts_ns: i64, frames: usize) -> i64 {
        if let Some(ref mut uhd) = self.uhd {
            uhd.output_pts_ns(input_pts_ns, frames)
        } else {
            input_pts_ns
        }
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        if self.uhd.is_some() || DtsUhdDecoder::is_uhd(packet) {
            if self.uhd.is_none() {
                let mut uhd = DtsUhdDecoder::new(self.container_rate, self.container_channels)?;
                uhd.set_loudness(self.loudness.0, self.loudness.1);
                self.uhd = Some(uhd);
            }
            let len = self.uhd.as_mut()?.decode_packet(packet)?.len();
            let uhd = self.uhd.as_ref()?;
            self.sample_rate = uhd.sample_rate;
            self.channels = uhd.channels;
            self.speakers = uhd.speakers_slice().to_vec();
            return Some(uhd.last_pcm(len));
        }

        let (core_offset, substream) = if let Some(header) = DtsCoreHeader::parse(packet)
            && header.frame_size <= packet.len()
        {
            let aligned = (header.frame_size + 3) & !3;
            let exss = DtsExtensionSubstream::parse(packet, aligned).or_else(|| {
                (aligned != header.frame_size)
                    .then(|| DtsExtensionSubstream::parse(packet, header.frame_size))
                    .flatten()
            });
            (Some(0), exss)
        } else {
            let exss = DtsExtensionSubstream::parse(packet, 0)?;
            (exss.assets.first().and_then(|a| a.core.map(|c| c.offset)), Some(exss))
        };

        let asset = substream.as_ref().and_then(|s| s.assets.first());
        let mut frame = if let (Some(a), Some(xll)) = (asset, asset.and_then(|a| a.lossless)) {
            self.smoothing
                .frame(packet, xll, a.one_to_one, &self.lossless)
        } else {
            self.smoothing.reset();
            None
        };
        if frame.as_ref().is_some_and(|f| f.heights_present) {
            self.heights_seen = true;
        }

        let Some(core_off) = core_offset else {
            let f = frame.as_mut()?;
            if f.sets.iter().any(|s| s.residual.iter().any(|&r| r)) {
                return None;
            }
            let produced = self.combine(f)?;
            self.residual_ready = true;
            return Some(&self.pcm[..produced * self.channels]);
        };

        let header = self
            .core
            .parse(packet, core_off, asset, false, frame.is_some())?;
        if let Some(ref mut f) = frame {
            let wide = f.sets.first().is_some_and(|s| s.sample_rate == 96000)
                && header.sample_rate == 48000;
            self.core.synthesize(if wide {
                X96Synthesis::Wide
            } else {
                X96Synthesis::Off
            })?;
            let produced = self.combine(f);
            self.residual_ready = true;
            if let Some(n) = produced {
                return Some(&self.pcm[..n * self.channels]);
            }
        } else {
            self.core.synthesize(X96Synthesis::Auto)?;
            // A lossless frame that failed its checks: this frame plays the core alone, and the
            // next lossless frame starts over as after a seek.
            self.residual_ready = !self.smoothing.take_failure();
        }
        self.core_pcm()
    }

    fn reset(&mut self) {
        self.core.reset();
        self.residual_ready = false;
        self.band_carry.clear();
        self.smoothing.reset();
        if let Some(ref mut uhd) = self.uhd {
            uhd.reset();
        }
    }

    /// DTS decodes to 24-bit integers (DTS:X streams excepted): lossless frames exactly, lossy
    /// core frames as their output rounded to 24 bits.
    fn integer_bits(&self) -> Option<u32> {
        self.uhd.is_none().then_some(24)
    }

    /// Lossless frames as decoded; a frame that falls back to the core (a failed lossless frame,
    /// a core at another rate) as its `f32` output at 24 bits.
    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        self.ints.clear();
        let count = self.decode(packet)?.len();
        if self.ints.len() != count {
            // The core at its own rate: its float output, here only from `core.pcm`.
            let core = &self.core.pcm[..count];
            self.ints = core.iter().map(|&v| (v as f64 * 8_388_608.0).round().clamp(-8_388_608.0, 8_388_607.0) as i32).collect();
        }
        Some(&self.ints[..count])
    }

    fn stated_loudness_lkfs(&self) -> Option<f32> {
        self.uhd.as_ref().and_then(DtsUhdDecoder::stated_loudness)
    }

    fn set_loudness(&mut self, target_lkfs: Option<f32>, profile: Option<DynamicRange>) {
        self.loudness = (target_lkfs, profile);
        if let Some(ref mut uhd) = self.uhd {
            uhd.set_loudness(target_lkfs, profile);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opens_and_handles_short_packet_safely() {
        let mut dec = DtsDecoder::new(48000.0, 6).unwrap();
        assert_eq!(dec.channels(), 6);
        assert_eq!(dec.speakers().len(), 6);
        assert!(dec.decode(&[0u8; 8]).is_none());
        dec.reset();
    }
}
