//! DTS-UHD loudness and dynamics (ETSI TS 103 491 V1.2.1 clause 7.7.5).

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::uhd_tables;

/// One long-term loudness measurement (7.7.6.4).
#[derive(Clone, Copy, Debug)]
pub struct DtsUhdLoudnessSet {
    pub loudness: f32,
    pub asset_type: usize,
    pub measurement: usize,
}

/// The DRC parameters of one compression type (7.7.6.7 to 7.7.6.16).
#[derive(Clone, Debug, Default)]
pub struct DtsUhdDrcProfile {
    pub curve_index: Option<usize>,
    pub curve: Option<[f32; 7]>,
    pub smoothing: Option<(f32, f32, f32, f32, f32, f32)>,
}

/// Static loudness and dynamics metadata (7.7.5).
#[derive(Clone, Debug, Default)]
pub struct DtsUhdStaticMetadata {
    pub loudness: Vec<DtsUhdLoudnessSet>,
    pub drc: Vec<DtsUhdDrcProfile>,
    pub complete: bool,
}

impl DtsUhdStaticMetadata {
    pub fn presentation_loudness(&self) -> f32 {
        self.loudness
            .iter()
            .find(|l| l.asset_type == 1)
            .or_else(|| self.loudness.first())
            .map(|l| l.loudness)
            .unwrap_or(-24.0)
    }

    pub fn parse(b: &mut MsbBits<'_>, full: bool, first_set_only: bool) -> Option<Self> {
        let mut md = Self::default();
        let nominal = if full { true } else { b.bit() };
        let sets = if nominal {
            if full {
                1
            } else if b.bit() {
                3
            } else {
                1
            }
        } else {
            b.int(4) + 1
        };
        let count = if first_set_only { 1 } else { sets };
        for n in 0..count {
            let loudness = uhd_tables::LONG_TERM_LOUDNESS[b.int(6)];
            let asset_type = if nominal {
                [1usize, 2, 3][n.min(2)]
            } else {
                b.int(5)
            };
            let measurement = b.int(if nominal { 2 } else { 4 });
            md.loudness.push(DtsUhdLoudnessSet {
                loudness,
                asset_type,
                measurement,
            });
        }
        if first_set_only {
            return Some(md);
        }
        if !nominal {
            b.skip(1); // measured off line
        }
        for _ in 0..3 {
            let mut profile = DtsUhdDrcProfile::default();
            if b.bit() {
                let index = b.int(4);
                profile.curve_index = Some(index);
                if index == 15 {
                    profile.curve = Some(Self::explicit_curve(b.int(15)));
                }
            }
            if b.bit() {
                let fast_attack = uhd_tables::DRC_FAST_ATTACK[b.int(6)];
                let slow_attack = 10.0 * uhd_tables::DRC_FAST_ATTACK[b.int(6)];
                let fast_release = uhd_tables::DRC_FAST_RELEASE[b.int(6)];
                let slow_release = 2.0 * uhd_tables::DRC_FAST_RELEASE[b.int(6)];
                let attack_threshold = 1.0 / uhd_tables::DRC_SLOW_TO_FAST[b.int(6)];
                let release_threshold = uhd_tables::DRC_SLOW_TO_FAST[b.int(6)];
                profile.smoothing = Some((
                    fast_attack,
                    slow_attack,
                    fast_release,
                    slow_release,
                    attack_threshold,
                    release_threshold,
                ));
            }
            md.drc.push(profile);
        }
        if b.bits_left() < 0 {
            return None;
        }
        md.complete = true;
        Some(md)
    }

    pub fn explicit_curve(code: usize) -> [f32; 7] {
        let sizes = &uhd_tables::DRC_CURVE_ALPHABET_SIZES;
        let mut weights = [1usize; 7];
        for k in (0..6).rev() {
            weights[k] = weights[k + 1] * sizes[k + 1];
        }
        let mut rest = code;
        let mut base = 0usize;
        let mut out = [0.0f32; 7];
        for k in 0..7 {
            let index = (rest / weights[k]).min(sizes[k] - 1);
            rest -= index * weights[k];
            out[k] = uhd_tables::DRC_CURVE_ALPHABETS[base + index];
            base += sizes[k];
        }
        out
    }
}

/// DRC compression type (Table 7-12).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[allow(dead_code)]
pub enum DtsUhdDrcType {
    Low = 0,
    Medium = 1,
    High = 2,
}

/// Applies loudness normalization and DRC to the rendered, interleaved output.
#[derive(Clone, Debug, Default)]
pub struct DtsUhdLoudnessProcessor {
    gain_db: f32,
}

impl DtsUhdLoudnessProcessor {
    const DEFAULT_CURVES: [[f32; 7]; 3] = [
        [10.0, 2.0, 0.0, 0.0, -10.0, 2.0, -20.0],
        [5.0, 2.0, 4.0, 10.0, -5.0, 2.0, -20.0],
        [2.5, 4.0, 20.0, 10.0, -5.0, 4.0, -25.0],
    ];
    const DEFAULT_SMOOTHING: (f32, f32, f32, f32, f32, f32) = (5.0, 50.0, 100.0, 400.0, 10.0, 0.1);
    const BLOCK: usize = 256;

    pub fn reset(&mut self) {
        self.gain_db = 0.0;
    }

    #[allow(clippy::too_many_arguments)]
    pub fn process(
        &mut self,
        pcm: &mut [f32],
        frames: usize,
        width: usize,
        lfe_channels: &[bool],
        sample_rate: f64,
        metadata: Option<&DtsUhdStaticMetadata>,
        target: Option<f32>,
        drc: Option<DtsUhdDrcType>,
    ) {
        if (target.is_none() && drc.is_none()) || frames == 0 || width == 0 {
            return;
        }
        let reference = metadata.map(|m| m.presentation_loudness()).unwrap_or(-24.0);
        let static_db = target.map(|t| t - reference).unwrap_or(0.0);
        let Some(drc) = drc else {
            let g = 10.0f32.powf(static_db / 20.0);
            let limit = pcm.len().min(frames * width);
            for v in &mut pcm[..limit] {
                *v *= g;
            }
            return;
        };
        let drc_idx = drc as usize;
        let profile = metadata
            .and_then(|m| m.drc.get(drc_idx))
            .cloned()
            .unwrap_or_default();
        let curve = if profile.curve_index == Some(0) {
            [f32::INFINITY, 1.0, 0.0, 0.0, -f32::INFINITY, 1.0, -f32::INFINITY]
        } else {
            profile.curve.unwrap_or(Self::DEFAULT_CURVES[drc_idx])
        };
        let s = profile.smoothing.unwrap_or(Self::DEFAULT_SMOOTHING);
        let coefficient = |ms: f32, samples: usize| -> f32 {
            if ms <= 0.0 {
                0.0
            } else {
                (-(samples as f32) / (ms / 1000.0 * sample_rate as f32)).exp()
            }
        };
        let full: Vec<usize> = (0..width)
            .filter(|&c| !lfe_channels.get(c).copied().unwrap_or(false))
            .collect();
        let mut start = 0usize;
        while start < frames {
            let count = Self::BLOCK.min(frames - start);
            let mut power = 0.0f32;
            for n in start..(start + count) {
                for &c in &full {
                    let v = pcm[n * width + c];
                    power += v * v;
                }
            }
            power /= count as f32;
            let level = 10.0 * power.max(1e-12).log10() - reference;
            let tgt = Self::curve_gain(level, &curve);
            let delta = tgt - self.gain_db;
            let ms = if delta < 0.0 {
                if 10.0f32.powf(-delta / 10.0) > s.4 {
                    s.0
                } else {
                    s.1
                }
            } else if 10.0f32.powf(-delta / 10.0) < s.5 {
                s.2
            } else {
                s.3
            };
            let a = coefficient(ms, count);
            let previous = self.gain_db;
            self.gain_db = tgt + (self.gain_db - tgt) * a;
            let g0 = 10.0f32.powf((previous + static_db) / 20.0);
            let g1 = 10.0f32.powf((self.gain_db + static_db) / 20.0);
            let step = (g1 - g0) / count as f32;
            for k in 0..count {
                let g = g0 + step * (k + 1) as f32;
                let base = (start + k) * width;
                for c in 0..width {
                    pcm[base + c] *= g;
                }
            }
            start += count;
        }
    }

    pub fn curve_gain(level: f32, c: &[f32; 7]) -> f32 {
        let (down_null, ratio1, knee) = (c[0], c[1].max(1.0), c[3]);
        let ratio2 = if c[2] > 0.0 { c[2] } else { ratio1 };
        let (up_null, up_ratio, up_knee) = (c[4], c[5].max(1.0), c[6]);
        if level > down_null {
            let first = (level - down_null).min(knee);
            let second = (level - down_null - knee).max(0.0);
            return -(first * (1.0 - 1.0 / ratio1) + second * (1.0 - 1.0 / ratio2));
        }
        if level < up_null {
            let depth = up_null - level.max(up_knee);
            return depth * (1.0 - 1.0 / up_ratio);
        }
        0.0
    }
}
