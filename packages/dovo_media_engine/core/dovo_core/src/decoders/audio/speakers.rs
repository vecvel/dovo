//! Speaker positions matching CoreAudio labels, WAVE/Vorbis channel layouts, dense linear
//! downmix/fold matrices, and SN3D spherical-harmonic ambisonics rendering to a 7.1.4 bed.

use std::f64::consts::PI;

/// CoreAudio `AudioChannelLabel` values used across the audio decoders and FFI.
pub mod speaker {
    pub const LEFT: u32 = 1;
    pub const RIGHT: u32 = 2;
    pub const CENTER: u32 = 3;
    pub const LFE: u32 = 4;
    pub const LEFT_SURROUND: u32 = 5;
    pub const RIGHT_SURROUND: u32 = 6;
    pub const LEFT_CENTER: u32 = 7;
    pub const RIGHT_CENTER: u32 = 8;
    pub const CENTER_SURROUND: u32 = 9;
    pub const LEFT_SURROUND_DIRECT: u32 = 10;
    pub const RIGHT_SURROUND_DIRECT: u32 = 11;
    pub const TOP_CENTER_SURROUND: u32 = 12;
    pub const VERTICAL_HEIGHT_LEFT: u32 = 13;
    pub const VERTICAL_HEIGHT_CENTER: u32 = 14;
    pub const VERTICAL_HEIGHT_RIGHT: u32 = 15;
    pub const TOP_BACK_LEFT: u32 = 16;
    pub const TOP_BACK_CENTER: u32 = 17;
    pub const TOP_BACK_RIGHT: u32 = 18;
    pub const REAR_SURROUND_LEFT: u32 = 33;
    pub const REAR_SURROUND_RIGHT: u32 = 34;
    pub const LEFT_WIDE: u32 = 35;
    pub const RIGHT_WIDE: u32 = 36;
    pub const LFE2: u32 = 37;
    pub const LEFT_TOP_MIDDLE: u32 = 49;
    pub const RIGHT_TOP_MIDDLE: u32 = 51;
    pub const LEFT_TOP_REAR: u32 = 52;
    pub const CENTER_TOP_REAR: u32 = 53;
    pub const RIGHT_TOP_REAR: u32 = 54;
}

use speaker::*;

/// Usual WAVE channel order for 1..=8 channels (also used by PCM / G.711 / MPEG L1-L2).
pub fn wave_default(channels: usize) -> Option<Vec<u32>> {
    let s: &[u32] = match channels {
        1 => &[CENTER],
        2 => &[LEFT, RIGHT],
        3 => &[LEFT, RIGHT, CENTER],
        4 => &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND],
        5 => &[LEFT, RIGHT, CENTER, LEFT_SURROUND, RIGHT_SURROUND],
        6 => &[LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND],
        7 => &[LEFT, RIGHT, CENTER, LFE, CENTER_SURROUND, LEFT_SURROUND, RIGHT_SURROUND],
        8 => &[LEFT, RIGHT, CENTER, LFE, REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT, LEFT_SURROUND, RIGHT_SURROUND],
        _ => return None,
    };
    Some(s.to_vec())
}

/// Vorbis I channel order (section 4.3.9) for 1..=8 channels.
pub fn vorbis(channels: usize) -> Option<Vec<u32>> {
    let s: &[u32] = match channels {
        1 => &[CENTER],
        2 => &[LEFT, RIGHT],
        3 => &[LEFT, CENTER, RIGHT],
        4 => &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND],
        5 => &[LEFT, CENTER, RIGHT, LEFT_SURROUND, RIGHT_SURROUND],
        6 => &[LEFT, CENTER, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, LFE],
        7 => &[LEFT, CENTER, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, CENTER_SURROUND, LFE],
        8 => &[LEFT, CENTER, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT, LFE],
        _ => return None,
    };
    Some(s.to_vec())
}

/// Speakers for a WAVE `dwChannelMask` in mask-bit order when it labels every channel.
pub fn wave(mask: u32, channels: usize) -> Option<Vec<u32>> {
    if mask == 0 || mask.count_ones() as usize != channels {
        return None;
    }
    let has_side = (mask & 0x600) != 0;
    let mut out = Vec::with_capacity(channels);
    for bit in 0..18u32 {
        if (mask & (1 << bit)) == 0 {
            continue;
        }
        let sp = match bit {
            0 => LEFT,
            1 => RIGHT,
            2 => CENTER,
            3 => LFE,
            4 => if has_side { REAR_SURROUND_LEFT } else { LEFT_SURROUND },
            5 => if has_side { REAR_SURROUND_RIGHT } else { RIGHT_SURROUND },
            6 => LEFT_CENTER,
            7 => RIGHT_CENTER,
            8 => CENTER_SURROUND,
            9 => LEFT_SURROUND,
            10 => RIGHT_SURROUND,
            11 => TOP_CENTER_SURROUND,
            12 => VERTICAL_HEIGHT_LEFT,
            13 => VERTICAL_HEIGHT_CENTER,
            14 => VERTICAL_HEIGHT_RIGHT,
            _ => return None,
        };
        out.push(sp);
    }
    Some(out)
}

/// Apple Atmos 7.1.4 bed order: L R C LFE Ls Rs Lrs Rrs Ltf Rtf Ltr Rtr.
pub fn atmos_714() -> [u32; 12] {
    [
        LEFT,
        RIGHT,
        CENTER,
        LFE,
        LEFT_SURROUND,
        RIGHT_SURROUND,
        REAR_SURROUND_LEFT,
        REAR_SURROUND_RIGHT,
        VERTICAL_HEIGHT_LEFT,
        VERTICAL_HEIGHT_RIGHT,
        LEFT_TOP_REAR,
        RIGHT_TOP_REAR,
    ]
}

const ATMOS_714_DIRECTIONS: [Option<(f64, f64)>; 12] = [
    Some((30.0, 0.0)),
    Some((-30.0, 0.0)),
    Some((0.0, 0.0)),
    None,
    Some((90.0, 0.0)),
    Some((-90.0, 0.0)),
    Some((150.0, 0.0)),
    Some((-150.0, 0.0)),
    Some((45.0, 45.0)),
    Some((-45.0, 45.0)),
    Some((135.0, 45.0)),
    Some((-135.0, 45.0)),
];

/// Row-major `inputs x outputs` channel gain matrix applied over interleaved `f32` frames.
#[derive(Clone, Debug)]
pub struct ChannelMatrix {
    pub inputs: usize,
    pub outputs: usize,
    /// `coefficients[i * outputs + o]` maps input channel `i` to output channel `o`.
    pub coefficients: Vec<f32>,
}

impl ChannelMatrix {
    pub fn new(inputs: usize, outputs: usize, coefficients: Vec<f32>) -> Option<Self> {
        if inputs == 0 || outputs == 0 || coefficients.len() != inputs.checked_mul(outputs)? {
            return None;
        }
        Some(Self { inputs, outputs, coefficients })
    }

    /// Matrix representing `self(first(x))`.
    pub fn after(&self, first: &ChannelMatrix) -> Option<ChannelMatrix> {
        if first.outputs != self.inputs {
            return None;
        }
        let mut product = vec![0.0f32; first.inputs * self.outputs];
        for i in 0..first.inputs {
            for k in 0..self.inputs {
                let a = first.coefficients[i * first.outputs + k];
                if a == 0.0 {
                    continue;
                }
                for o in 0..self.outputs {
                    product[i * self.outputs + o] += a * self.coefficients[k * self.outputs + o];
                }
            }
        }
        ChannelMatrix::new(first.inputs, self.outputs, product)
    }

    pub fn scaled(&self, gain: f32) -> Self {
        Self {
            inputs: self.inputs,
            outputs: self.outputs,
            coefficients: self.coefficients.iter().map(|&c| c * gain).collect(),
        }
    }

    /// Maps `frames` interleaved input samples into `output` (`frames * self.outputs` elements).
    pub fn apply(&self, input: &[f32], frames: usize, output: &mut [f32]) {
        if frames == 0 {
            return;
        }
        let inp = self.inputs;
        let out = self.outputs;
        debug_assert!(input.len() >= frames * inp && output.len() >= frames * out);
        for f in 0..frames {
            let src = &input[f * inp..(f + 1) * inp];
            let dst = &mut output[f * out..(f + 1) * out];
            dst.fill(0.0);
            for (i, &s) in src.iter().enumerate() {
                if s == 0.0 {
                    continue;
                }
                let row = &self.coefficients[i * out..(i + 1) * out];
                for o in 0..out {
                    dst[o] += s * row[o];
                }
            }
        }
    }
}

/// Folds streams with >8 channels in Vorbis order down to 7.1 (channels >= 8 split `-3 dB` into L/R).
pub fn fold_beyond_71(channels: usize) -> Option<ChannelMatrix> {
    if channels <= 8 {
        return None;
    }
    let bed = vorbis(8)?;
    let left = bed.iter().position(|&s| s == LEFT)?;
    let right = bed.iter().position(|&s| s == RIGHT)?;
    let mut m = vec![0.0f32; channels * 8];
    for c in 0..8 {
        m[c * 8 + c] = 1.0;
    }
    let spread = 0.5f32.sqrt();
    for c in 8..channels {
        m[c * 8 + left] = spread;
        m[c * 8 + right] = spread;
    }
    ChannelMatrix::new(channels, 8, m)
}

/// SN3D / ACN ambisonics renderer targeting the 7.1.4 bed (`atmos_714`).
pub mod ambisonics {
    use super::*;

    pub const RENDER_ORDER: usize = 2;

    pub fn order(channels: usize) -> Option<(usize, bool)> {
        for n in 0..=14 {
            let sq = (n + 1) * (n + 1);
            if sq == channels {
                return Some((n, false));
            }
            if sq + 2 == channels {
                return Some((n, true));
            }
        }
        None
    }

    pub fn decoder(channels: usize) -> Option<ChannelMatrix> {
        let (ord, stereo) = order(channels)?;
        let outputs = ATMOS_714_DIRECTIONS.len();
        let used = ord.min(RENDER_ORDER);
        let used_ch = (used + 1) * (used + 1);
        let weights = max_re_weights(used);
        let loudspeakers = ATMOS_714_DIRECTIONS.iter().filter(|d| d.is_some()).count() as f64;
        let ambisonic = (ord + 1) * (ord + 1);
        let mut m = vec![0.0f32; channels * outputs];

        for (s, dir_opt) in ATMOS_714_DIRECTIONS.iter().enumerate() {
            let Some((az, el)) = *dir_opt else { continue };
            let y = harmonics(used, az, el);
            for (n, &w) in weights.iter().enumerate().take(used + 1) {
                for k in (n * n)..((n + 1) * (n + 1)) {
                    m[k * outputs + s] = ((2 * n + 1) as f64 * w * y[k] / loudspeakers) as f32;
                }
            }
        }

        let mut energy = 0.0f64;
        let probes = 256;
        for i in 0..probes {
            let z = 1.0 - (i as f64 + 0.5) * 2.0 / probes as f64;
            let y = harmonics(used, i as f64 * 137.507_764_050_037_85, z.asin() * 180.0 / PI);
            for s in 0..outputs {
                let mut g = 0.0;
                for k in 0..used_ch {
                    g += (m[k * outputs + s] as f64) * y[k];
                }
                energy += g * g;
            }
        }
        if energy <= 0.0 {
            return None;
        }
        let scale = (probes as f64 / energy).sqrt() as f32;
        for v in &mut m[..used_ch * outputs] {
            *v *= scale;
        }
        if stereo {
            m[ambisonic * outputs] = 1.0;
            m[(ambisonic + 1) * outputs + 1] = 1.0;
        }
        ChannelMatrix::new(channels, outputs, m)
    }

    pub fn harmonics(ord: usize, azimuth_deg: f64, elevation_deg: f64) -> Vec<f64> {
        let az = azimuth_deg * PI / 180.0;
        let x = (elevation_deg * PI / 180.0).sin();
        let root = (1.0 - x * x).max(0.0).sqrt();
        let mut out = vec![0.0f64; (ord + 1) * (ord + 1)];
        let mut pmm = 1.0;
        for m in 0..=ord {
            if m > 0 {
                pmm *= (2 * m - 1) as f64 * root;
            }
            let mut prev = 0.0;
            let mut curr = pmm;
            for n in m..=ord {
                if n == m + 1 {
                    prev = curr;
                    curr = x * (2 * m + 1) as f64 * pmm;
                } else if n > m + 1 {
                    let next = ((2 * n - 1) as f64 * x * curr - (n + m - 1) as f64 * prev) / (n - m) as f64;
                    prev = curr;
                    curr = next;
                }
                let mut ratio = 1.0;
                if m > 0 {
                    for f in (n - m + 1)..=(n + m) {
                        ratio /= f as f64;
                    }
                }
                let value = ((if m == 0 { 1.0 } else { 2.0 }) * ratio).sqrt() * curr;
                out[n * n + n + m] = value * (m as f64 * az).cos();
                if m > 0 {
                    out[n * n + n - m] = value * (m as f64 * az).sin();
                }
            }
        }
        out
    }

    fn max_re_weights(ord: usize) -> Vec<f64> {
        let x = (137.9 / (ord as f64 + 1.51) * PI / 180.0).cos();
        let mut w = vec![1.0f64; ord + 1];
        if ord >= 1 {
            w[1] = x;
        }
        if ord >= 2 {
            for n in 2..=ord {
                w[n] = ((2 * n - 1) as f64 * x * w[n - 1] - (n - 1) as f64 * w[n - 2]) / n as f64;
            }
        }
        w
    }
}
