//! 32-subband PQMF synthesis filterbank and dual-LFSR noise generator for Musepack audio.
//!
//! Uses a 32-point fast cosine transform (Lee radix-2 DCT-II) feeding the 1024-sample
//! polyphase ring buffer and the ISO/IEC 11172-3 512-tap synthesis prototype window.

use std::f64::consts::PI;
use std::sync::OnceLock;

/// Number of PCM samples per channel in one Musepack frame (`36 * 32`).
pub const FRAME_SAMPLES: usize = 1152;

/// Number of subband sample sets per frame.
pub const SUBBAND_SAMPLES: usize = 36;

/// Number of frequency subbands.
pub const SUBBANDS: usize = 32;

/// Built-in synthesis filterbank group delay in samples per channel.
pub const SYNTH_DELAY: usize = 481;

/// Half of the symmetric 512-tap ISO/IEC 11172-3 synthesis prototype window (scaled by `2^16`).
const PROTOTYPE_HALF: [i32; 257] = [
    0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3, -3, -4, -4, -5, -5, -6, -7, -7, -8, -9, -10,
    -11, -13, -14, -16, -17, -19, -21, -24, -26, -29, -31, -35, -38, -41, -45, -49, -53, -58, -63,
    -68, -73, -79, -85, -91, -97, -104, -111, -117, -125, -132, -139, -147, -154, -161, -169, -176,
    -183, -190, -196, -202, -208, -213, -218, -222, -225, -227, -228, -228, -227, -224, -221, -215,
    -208, -200, -189, -177, -163, -146, -127, -106, -83, -57, -29, 2, 36, 72, 111, 153, 197, 244,
    294, 347, 401, 459, 519, 581, 645, 711, 779, 848, 919, 991, 1064, 1137, 1210, 1283, 1356, 1428,
    1498, 1567, 1634, 1698, 1759, 1817, 1870, 1919, 1962, 2001, 2032, 2057, 2075, 2085, 2087, 2080,
    2063, 2037, 2000, 1952, 1893, 1822, 1739, 1644, 1535, 1414, 1280, 1131, 970, 794, 605, 402,
    185, -45, -288, -545, -814, -1095, -1388, -1692, -2006, -2330, -2663, -3004, -3351, -3705,
    -4063, -4425, -4788, -5153, -5517, -5879, -6237, -6589, -6935, -7271, -7597, -7910, -8209,
    -8491, -8755, -8998, -9219, -9416, -9585, -9727, -9838, -9916, -9959, -9966, -9935, -9863,
    -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134, -6574, -5959, -5288, -4561,
    -3776, -2935, -2037, -1082, -70, 998, 2122, 3300, 4533, 5818, 7154, 8540, 9975, 11455, 12980,
    14548, 16155, 17799, 19478, 21189, 22929, 24694, 26482, 28289, 30112, 31947, 33791, 35640,
    37489, 39336, 41176, 43006, 44821, 46617, 48390, 50137, 51853, 53534, 55178, 56778, 58333,
    59838, 61289, 62684, 64019, 65290, 66494, 67629, 68692, 69679, 70590, 71420, 72169, 72835,
    73415, 73908, 74313, 74630, 74856, 74992, 75038,
];

/// Precomputed polyphase synthesis window and cosine butterfly factors.
struct SynthTables {
    /// Window weights laid out as `[sample_in_block 0..32][tap 0..16]`.
    window: [[f32; 16]; 32],
    /// `0.5 / cos((2*k + 1) * pi / 64)` for radix-2 32-point DCT-II stage 0.
    c32: [f32; 16],
    /// `0.5 / cos((2*k + 1) * pi / 32)` for 16-point DCT-II stage 1.
    c16: [f32; 8],
    /// `0.5 / cos((2*k + 1) * pi / 16)` for 8-point DCT-II stage 2.
    c8: [f32; 4],
    /// `0.5 / cos((2*k + 1) * pi / 8)` for 4-point DCT-II stage 3.
    c4: [f32; 2],
    /// `0.5 / cos(pi / 4) = sqrt(0.5)` for 2-point DCT-II stage 4.
    c2: f32,
}

fn synth_tables() -> &'static SynthTables {
    static TABLES: OnceLock<SynthTables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut window = [[0.0f32; 16]; 32];
        for (k, row) in window.iter_mut().enumerate() {
            for j in 0..8 {
                let i0 = j * 64 + k;
                let i1 = j * 64 + 32 + k;
                let p0 = PROTOTYPE_HALF[if i0 <= 256 { i0 } else { 512 - i0 }] as f64 / 65536.0;
                let p1 = PROTOTYPE_HALF[if i1 <= 256 { i1 } else { 512 - i1 }] as f64 / 65536.0;
                let sign = if (j & 1) == 1 { -1.0 } else { 1.0 };
                row[j * 2] = (sign * p0) as f32;
                row[j * 2 + 1] = (sign * p1) as f32;
            }
        }
        let mut c32 = [0.0f32; 16];
        for (k, v) in c32.iter_mut().enumerate() {
            *v = (0.5 / ((2 * k + 1) as f64 * PI / 64.0).cos()) as f32;
        }
        let mut c16 = [0.0f32; 8];
        for (k, v) in c16.iter_mut().enumerate() {
            *v = (0.5 / ((2 * k + 1) as f64 * PI / 32.0).cos()) as f32;
        }
        let mut c8 = [0.0f32; 4];
        for (k, v) in c8.iter_mut().enumerate() {
            *v = (0.5 / ((2 * k + 1) as f64 * PI / 16.0).cos()) as f32;
        }
        let mut c4 = [0.0f32; 2];
        for (k, v) in c4.iter_mut().enumerate() {
            *v = (0.5 / ((2 * k + 1) as f64 * PI / 8.0).cos()) as f32;
        }
        let c2 = (0.5 / (PI / 4.0).cos()) as f32;
        SynthTables { window, c32, c16, c8, c4, c2 }
    })
}

/// Computes the 16-point unnormalized DCT-II of `x` in place via Lee's algorithm:
/// `X[m] = sum_{k=0..15} x[k] * cos(m * (2*k + 1) * pi / 32)`.
#[inline]
fn dct16(x: &mut [f32; 16], t: &SynthTables) {
    // Stage 1: 16 -> two 8-point subproblems
    let mut b = [0.0f32; 16];
    for k in 0..8 {
        let u = x[k];
        let v = x[15 - k];
        b[k] = u + v;
        b[8 + k] = (u - v) * t.c16[k];
    }

    // Stage 2: two 8-point -> four 4-point subproblems
    let mut a = [0.0f32; 16];
    for g in 0..2 {
        let o = g * 8;
        for k in 0..4 {
            let u = b[o + k];
            let v = b[o + 7 - k];
            a[o + k] = u + v;
            a[o + 4 + k] = (u - v) * t.c8[k];
        }
    }

    // Stage 3: four 4-point -> eight 2-point subproblems
    for g in 0..4 {
        let o = g * 4;
        for k in 0..2 {
            let u = a[o + k];
            let v = a[o + 3 - k];
            b[o + k] = u + v;
            b[o + 2 + k] = (u - v) * t.c4[k];
        }
    }

    // Stage 4: eight 2-point butterflies
    for g in 0..8 {
        let o = g * 2;
        let u = b[o];
        let v = b[o + 1];
        a[o] = u + v;
        a[o + 1] = (u - v) * t.c2;
    }

    // Recombine 4-point blocks (indices 2,3; 6,7; 10,11; 14,15)
    for g in 0..4 {
        let o = g * 4;
        a[o + 2] += a[o + 3];
    }

    // Recombine 8-point blocks (odd halves)
    for g in 0..2 {
        let o = g * 8;
        let o0 = a[o + 4];
        let o1 = a[o + 5];
        let o2 = a[o + 6];
        let o3 = a[o + 7];
        // Odd frequencies of 8-point DCT-II: X[1], X[3], X[5], X[7]
        // From recursive relation: odd[m] = ev[m] + ev[m+1]
        // where ev = [o0, o2, o1, o3] in bit-reversed order!
        // Specifically for 4-pt DCT-II output order [0, 2, 1, 3]:
        // d0 = o0, d1 = o2, d2 = o1, d3 = o3
        let d0 = o0 + o2;
        let d1 = o2 + o1;
        let d2 = o1 + o3;
        let d3 = o3;
        a[o + 4] = d0;
        a[o + 5] = d1;
        a[o + 6] = d2;
        a[o + 7] = d3;
    }

    // Extract the two 8-point DCT-II spectra in natural order:
    // Even 8-pt: [a[0], a[4], a[2], a[5], a[1], a[6], a[3], a[7]]
    // Odd  8-pt: [a[8], a[12], a[10], a[13], a[9], a[14], a[11], a[15]]
    let ev = [a[0], a[4], a[2], a[5], a[1], a[6], a[3], a[7]];
    let od = [a[8], a[12], a[10], a[13], a[9], a[14], a[11], a[15]];

    for k in 0..8 {
        x[2 * k] = ev[k];
    }
    for k in 0..7 {
        x[2 * k + 1] = od[k] + od[k + 1];
    }
    x[15] = od[7];
}

/// Computes the 64 polyphase vector values `v[0..64]` for a single 32-subband slice `s[0..32]`:
/// `v[i] = sum_{k=0..31} s[k] * cos((16 + i) * (2*k + 1) * pi / 64)`.
#[inline]
fn matrix_step(s: &[f32; 32], v: &mut [f32; 64], t: &SynthTables) {
    // Split 32-point DCT-II into even (16-pt) and odd (16-pt) halves.
    let mut ev = [0.0f32; 16];
    let mut od = [0.0f32; 16];
    for k in 0..16 {
        let u = s[k];
        let w = s[31 - k];
        ev[k] = u + w;
        od[k] = (u - w) * t.c32[k];
    }
    dct16(&mut ev, t);
    dct16(&mut od, t);

    // Full 32-point DCT-II X[0..32]:
    // X[2m]     = ev[m]
    // X[2m + 1] = od[m] + od[m + 1]  (for m < 15), X[31] = od[15]
    let mut x = [0.0f32; 32];
    for m in 0..16 {
        x[2 * m] = ev[m];
    }
    for m in 0..15 {
        x[2 * m + 1] = od[m] + od[m + 1];
    }
    x[31] = od[15];

    // Map X[m] = sum s[k] * cos(m * (2k+1) * pi / 64) to v[i] = X_ext[16 + i]:
    //   i = 0..16  -> 16 + i = 16..32:  v[i] =  x[16 + i] (with v[16] = 0)
    //   i = 17..32 -> 16 + i = 33..48:  cos((64 - r)(2k+1)pi/64) = -cos(r(2k+1)pi/64)
    //                 so v[16 + d] = -x[32 - d] = -v[16 - d] for d = 1..=16 (with v[32] = -x[16])
    //   i = 33..48 -> 16 + i = 49..64:  v[48 - d] = -x[d] for d = 0..=15
    //   i = 49..63 -> 16 + i = 65..79:  cos((64 + d)(2k+1)pi/64) = -cos(d(2k+1)pi/64) = v[48 - d]
    for i in 0..16 {
        v[i] = x[16 + i];
    }
    v[16] = 0.0;
    for d in 1..=16 {
        v[16 + d] = -x[32 - d];
    }
    v[48] = -x[0];
    for d in 1..=15 {
        let val = -x[d];
        v[48 - d] = val;
        v[48 + d] = val;
    }
}

/// Per-channel PQMF synthesis filterbank state.
#[derive(Clone)]
pub struct PolyphaseSynth {
    /// Sliding 1024-sample polyphase state buffer (`v[0..64]` is the newest block).
    v: [f32; 1024],
    scratch: [f32; 64],
}

impl Default for PolyphaseSynth {
    fn default() -> Self {
        Self::new()
    }
}

impl PolyphaseSynth {
    pub fn new() -> Self {
        Self { v: [0.0; 1024], scratch: [0.0; 64] }
    }

    pub fn reset(&mut self) {
        self.v.fill(0.0);
    }

    /// Synthesizes 36 subband sets (`subbands[0..36][0..32]`) into interleaved output
    /// `out[ch_offset + n * stride]` for `n in 0..1152`.
    pub fn synthesize_frame(
        &mut self,
        subbands: &[[f32; SUBBANDS]; SUBBAND_SAMPLES],
        out: &mut [f32],
        ch_offset: usize,
        stride: usize,
    ) {
        let t = synth_tables();
        for (set_idx, sb) in subbands.iter().enumerate() {
            self.v.copy_within(0..960, 64);
            matrix_step(sb, &mut self.scratch, t);
            self.v[..64].copy_from_slice(&self.scratch);

            let base = set_idx * 32 * stride + ch_offset;
            for (k, w) in t.window.iter().enumerate() {
                let mut acc = 0.0f32;
                for j in 0..8 {
                    acc += self.v[j * 128 + k] * w[j * 2];
                    acc += self.v[j * 128 + 96 + k] * w[j * 2 + 1];
                }
                out[base + k * stride] = acc;
            }
        }
    }
}

/// Dual-LFSR pseudo-random generator used for noise-fill subbands (`res == -1`).
#[derive(Clone, Copy, Debug)]
pub struct NoiseGen {
    r1: u32,
    r2: u32,
}

impl Default for NoiseGen {
    fn default() -> Self {
        Self::new()
    }
}

impl NoiseGen {
    pub fn new() -> Self {
        Self { r1: 1, r2: 1 }
    }

    pub fn reset(&mut self) {
        self.r1 = 1;
        self.r2 = 1;
    }

    #[inline]
    pub fn next_u32(&mut self) -> u32 {
        let p1 = (self.r1 & 0xF5).count_ones() & 1;
        let p2 = ((self.r2 >> 25) & 0x63).count_ones() & 1;
        self.r1 = (self.r1 >> 1) | (p1 << 31);
        self.r2 = (self.r2 << 1) | p2;
        self.r1 ^ self.r2
    }

    /// Generates one zero-mean noise sample in `[-510, 510]`.
    #[inline]
    pub fn next_sample(&mut self) -> i32 {
        let v = self.next_u32();
        (((v >> 24) & 0xFF) + ((v >> 16) & 0xFF) + ((v >> 8) & 0xFF) + (v & 0xFF)) as i32 - 510
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_dct_matrix_matches_direct_cosine_formula() {
        let t = synth_tables();
        let mut s = [0.0f32; 32];
        for (k, v) in s.iter_mut().enumerate() {
            *v = ((k as f32 * 0.73).sin() * 0.8) + ((k as f32 * 1.91).cos() * 0.3);
        }
        let mut fast = [0.0f32; 64];
        matrix_step(&s, &mut fast, t);

        let mut max_err = 0.0f64;
        for (i, &got) in fast.iter().enumerate() {
            let mut exact = 0.0f64;
            for (k, &sk) in s.iter().enumerate() {
                exact += sk as f64 * (((16 + i) * (2 * k + 1)) as f64 * PI / 64.0).cos();
            }
            max_err = max_err.max((got as f64 - exact).abs());
        }
        assert!(max_err < 1e-5, "fast PQMF matrix differed from direct cosine by {max_err}");
    }
}
