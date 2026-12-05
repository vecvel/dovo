//! The colour spaces pictures come in without a profile, or are converted to: sRGB, Display P3,
//! BT.2020 and linear sRGB (D65 white, matrices adapted to the D50 connection white with the
//! Bradford transform, as ICC profiles carry them), and gray on the sRGB curve or linear.

use super::profile::{Curve, D50, Profile, invert3, mul, mul3};

/// A standard colour space.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Space {
    Srgb,
    DisplayP3,
    /// BT.2020 primaries with the BT.709/BT.2020 camera curve (as its ICC profiles have it).
    Rec2020,
    /// sRGB primaries, linear light.
    LinearSrgb,
    /// Gray on the sRGB curve.
    GraySrgb,
    /// Gray, linear light.
    LinearGray,
}

/// The D65 white (x, y).
pub const D65: (f64, f64) = (0.3127, 0.3290);

const BRADFORD: [f64; 9] = [0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296];

/// XYZ of a white given as (x, y), Y = 1.
pub fn white_xyz((x, y): (f64, f64)) -> [f64; 3] {
    [x / y, 1.0, (1.0 - x - y) / y]
}

/// The Bradford adaptation from white `from` to white `to` (XYZ).
pub fn adaptation(from: [f64; 3], to: [f64; 3]) -> [f64; 9] {
    let (s, d) = (mul(&BRADFORD, from), mul(&BRADFORD, to));
    let scale = [d[0] / s[0], 0.0, 0.0, 0.0, d[1] / s[1], 0.0, 0.0, 0.0, d[2] / s[2]];
    mul3(&invert3(&BRADFORD).expect("invertible"), &mul3(&scale, &BRADFORD))
}

/// The matrix (rows X, Y, Z of linear R, G, B) of an RGB space with these primaries and white,
/// adapted to D50.
pub fn rgb_matrix(white: (f64, f64), primaries: [(f64, f64); 3]) -> [f64; 9] {
    let p = [
        primaries[0].0,
        primaries[1].0,
        primaries[2].0,
        primaries[0].1,
        primaries[1].1,
        primaries[2].1,
        1.0 - primaries[0].0 - primaries[0].1,
        1.0 - primaries[1].0 - primaries[1].1,
        1.0 - primaries[2].0 - primaries[2].1,
    ];
    let w = white_xyz(white);
    let k = mul(&invert3(&p).expect("primaries not on one line"), w);
    let m = [p[0] * k[0], p[1] * k[1], p[2] * k[2], p[3] * k[0], p[4] * k[1], p[5] * k[2], p[6] * k[0], p[7] * k[1], p[8] * k[2]];
    mul3(&adaptation(w, D50), &m)
}

/// The sRGB curve, encoded to linear.
pub fn srgb_curve() -> Curve {
    Curve::Param { kind: 3, p: [2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0.0, 0.0] }
}

/// The inverse of the BT.709/BT.2020 camera curve, encoded to linear.
pub fn bt709_curve() -> Curve {
    Curve::Param { kind: 3, p: [1.0 / 0.45, 1.0 / 1.099, 0.099 / 1.099, 1.0 / 4.5, 0.081, 0.0, 0.0] }
}

pub const SRGB_PRIMARIES: [(f64, f64); 3] = [(0.64, 0.33), (0.30, 0.60), (0.15, 0.06)];
pub const P3_PRIMARIES: [(f64, f64); 3] = [(0.680, 0.320), (0.265, 0.690), (0.150, 0.060)];
pub const BT2020_PRIMARIES: [(f64, f64); 3] = [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)];

impl Space {
    pub fn profile(self) -> Profile {
        let rgb = |primaries, c: Curve| Profile::from_matrix(rgb_matrix(D65, primaries), [c.clone(), c.clone(), c]);
        match self {
            Space::Srgb => rgb(SRGB_PRIMARIES, srgb_curve()),
            Space::DisplayP3 => rgb(P3_PRIMARIES, srgb_curve()),
            Space::Rec2020 => rgb(BT2020_PRIMARIES, bt709_curve()),
            Space::LinearSrgb => rgb(SRGB_PRIMARIES, Curve::Gamma(1.0)),
            Space::GraySrgb => Profile::gray(srgb_curve()),
            Space::LinearGray => Profile::gray(Curve::Gamma(1.0)),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Space::Srgb => "sRGB",
            Space::DisplayP3 => "Display P3",
            Space::Rec2020 => "BT.2020",
            Space::LinearSrgb => "Linear sRGB",
            Space::GraySrgb => "Gray (sRGB curve)",
            Space::LinearGray => "Linear gray",
        }
    }

    /// The space's ICC profile, to embed in saved files.
    pub fn icc(self) -> Vec<u8> {
        self.profile().to_icc(self.name()).expect("a display profile")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn srgb_matrix_is_the_known_one() {
        // The D50-adapted sRGB matrix (D65 at x 0.3127, y 0.3290).
        let m = rgb_matrix(D65, SRGB_PRIMARIES);
        let want = [0.4360, 0.3851, 0.1430, 0.2225, 0.7169, 0.0606, 0.0139, 0.0971, 0.7139];
        assert!(m.iter().zip(want).all(|(a, b)| (a - b).abs() < 1e-4), "{m:?}");
        // White maps to D50.
        let w = mul(&m, [1.0; 3]);
        assert!(w.iter().zip(D50).all(|(a, b)| (a - b).abs() < 1e-9));
    }
}
