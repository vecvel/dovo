//! Blend modes and Porter-Duff operators, per pixel on premultiplied colour.
//!
//! The arithmetic is ISO 32000-2 §11.3.5 (the same as the W3C's Compositing and Blending Level
//! 1): with premultiplied source `s` (alpha `αs`) and backdrop `b` (alpha `αb`), the source colour
//! is first mixed with the blend result, `Cs' = (1 - αb)·Cs + αb·B(Cb, Cs)`, then the operator's
//! fractions give `co = αs·Fa·Cs' + αb·Fb·Cb` and `αo = αs·Fa + αb·Fb`. PDF composites only
//! source-over; the other operators serve the photo tools.

/// How source and backdrop colours mix where both are present.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Blend {
    #[default]
    Normal,
    Multiply,
    Screen,
    Overlay,
    Darken,
    Lighten,
    ColorDodge,
    ColorBurn,
    HardLight,
    SoftLight,
    Difference,
    Exclusion,
    Hue,
    Saturation,
    Color,
    Luminosity,
}

impl Blend {
    pub const ALL: [Blend; 16] = [
        Blend::Normal,
        Blend::Multiply,
        Blend::Screen,
        Blend::Overlay,
        Blend::Darken,
        Blend::Lighten,
        Blend::ColorDodge,
        Blend::ColorBurn,
        Blend::HardLight,
        Blend::SoftLight,
        Blend::Difference,
        Blend::Exclusion,
        Blend::Hue,
        Blend::Saturation,
        Blend::Color,
        Blend::Luminosity,
    ];
}

/// Which of source and backdrop show where they overlap and where each is alone.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Operator {
    Clear,
    Copy,
    Destination,
    #[default]
    SourceOver,
    DestinationOver,
    SourceIn,
    DestinationIn,
    SourceOut,
    DestinationOut,
    SourceAtop,
    DestinationAtop,
    Xor,
    /// Sum, clamped (plus-lighter).
    Lighter,
}

impl Operator {
    pub const ALL: [Operator; 13] = [
        Operator::Clear,
        Operator::Copy,
        Operator::Destination,
        Operator::SourceOver,
        Operator::DestinationOver,
        Operator::SourceIn,
        Operator::DestinationIn,
        Operator::SourceOut,
        Operator::DestinationOut,
        Operator::SourceAtop,
        Operator::DestinationAtop,
        Operator::Xor,
        Operator::Lighter,
    ];

    /// The fractions `(Fa, Fb)` of source and backdrop kept.
    #[inline(always)]
    fn fractions(self, a_s: f32, a_b: f32) -> (f32, f32) {
        match self {
            Operator::Clear => (0.0, 0.0),
            Operator::Copy => (1.0, 0.0),
            Operator::Destination => (0.0, 1.0),
            Operator::SourceOver => (1.0, 1.0 - a_s),
            Operator::DestinationOver => (1.0 - a_b, 1.0),
            Operator::SourceIn => (a_b, 0.0),
            Operator::DestinationIn => (0.0, a_s),
            Operator::SourceOut => (1.0 - a_b, 0.0),
            Operator::DestinationOut => (0.0, 1.0 - a_s),
            Operator::SourceAtop => (a_b, 1.0 - a_s),
            Operator::DestinationAtop => (1.0 - a_b, a_s),
            Operator::Xor => (1.0 - a_b, 1.0 - a_s),
            Operator::Lighter => (1.0, 1.0),
        }
    }
}

/// The luminosity of a colour (ISO 32000-2 §11.3.5.3): 0.3 R + 0.59 G + 0.11 B.
#[inline(always)]
pub fn lum(c: [f32; 3]) -> f32 {
    0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2]
}

#[inline(always)]
fn clip_colour(c: [f32; 3]) -> [f32; 3] {
    let l = lum(c);
    let n = c[0].min(c[1]).min(c[2]);
    let x = c[0].max(c[1]).max(c[2]);
    let mut c = c;
    if n < 0.0 {
        c = c.map(|v| l + (v - l) * l / (l - n));
    }
    if x > 1.0 {
        c = c.map(|v| l + (v - l) * (1.0 - l) / (x - l));
    }
    c
}

#[inline(always)]
fn set_lum(c: [f32; 3], l: f32) -> [f32; 3] {
    let d = l - lum(c);
    clip_colour(c.map(|v| v + d))
}

#[inline(always)]
fn sat(c: [f32; 3]) -> f32 {
    c[0].max(c[1]).max(c[2]) - c[0].min(c[1]).min(c[2])
}

#[inline(always)]
fn set_sat(c: [f32; 3], s: f32) -> [f32; 3] {
    // Indices of the largest, middle and smallest channel.
    let (mut hi, mut mid, mut lo) = (0, 1, 2);
    if c[hi] < c[mid] {
        std::mem::swap(&mut hi, &mut mid);
    }
    if c[mid] < c[lo] {
        std::mem::swap(&mut mid, &mut lo);
    }
    if c[hi] < c[mid] {
        std::mem::swap(&mut hi, &mut mid);
    }
    let mut out = [0.0; 3];
    if c[hi] > c[lo] {
        out[mid] = (c[mid] - c[lo]) * s / (c[hi] - c[lo]);
        out[hi] = s;
    }
    out
}

#[inline(always)]
fn separable(blend: Blend, b: f32, s: f32) -> f32 {
    match blend {
        Blend::Multiply => b * s,
        Blend::Screen => b + s - b * s,
        Blend::Overlay => hard_light(s, b),
        Blend::Darken => b.min(s),
        Blend::Lighten => b.max(s),
        Blend::ColorDodge => {
            if b == 0.0 {
                0.0
            } else if s >= 1.0 {
                1.0
            } else {
                (b / (1.0 - s)).min(1.0)
            }
        }
        Blend::ColorBurn => {
            if b >= 1.0 {
                1.0
            } else if s <= 0.0 {
                0.0
            } else {
                1.0 - ((1.0 - b) / s).min(1.0)
            }
        }
        Blend::HardLight => hard_light(b, s),
        Blend::SoftLight => {
            if s <= 0.5 {
                b - (1.0 - 2.0 * s) * b * (1.0 - b)
            } else {
                let d = if b <= 0.25 { ((16.0 * b - 12.0) * b + 4.0) * b } else { b.sqrt() };
                b + (2.0 * s - 1.0) * (d - b)
            }
        }
        Blend::Difference => (b - s).abs(),
        Blend::Exclusion => b + s - 2.0 * b * s,
        _ => s,
    }
}

#[inline(always)]
fn hard_light(b: f32, s: f32) -> f32 {
    if s <= 0.5 { b * 2.0 * s } else { separable(Blend::Screen, b, 2.0 * s - 1.0) }
}

/// The blend result `B(Cb, Cs)` of straight colours.
#[inline(always)]
fn blend_colour(blend: Blend, b: [f32; 3], s: [f32; 3]) -> [f32; 3] {
    match blend {
        Blend::Normal => s,
        Blend::Hue => set_lum(set_sat(s, sat(b)), lum(b)),
        Blend::Saturation => set_lum(set_sat(b, sat(s)), lum(b)),
        Blend::Color => set_lum(s, lum(b)),
        Blend::Luminosity => set_lum(b, lum(s)),
        _ => [separable(blend, b[0], s[0]), separable(blend, b[1], s[1]), separable(blend, b[2], s[2])],
    }
}

/// Source `s` over backdrop `b`, both premultiplied.
#[inline(always)]
pub fn compose(s: [f32; 4], b: [f32; 4], blend: Blend, op: Operator) -> [f32; 4] {
    let (a_s, a_b) = (s[3], b[3]);
    let mut sc = [s[0], s[1], s[2]];
    if blend != Blend::Normal && a_s > 0.0 && a_b > 0.0 {
        let cs = sc.map(|v| (v / a_s).min(1.0));
        let cb = [b[0], b[1], b[2]].map(|v| (v / a_b).min(1.0));
        let m = blend_colour(blend, cb, cs);
        sc = [0, 1, 2].map(|i| (1.0 - a_b) * sc[i] + a_s * a_b * m[i]);
    }
    let (fa, fb) = op.fractions(a_s, a_b);
    let o = [sc[0] * fa + b[0] * fb, sc[1] * fa + b[1] * fb, sc[2] * fa + b[2] * fb, a_s * fa + a_b * fb];
    if op == Operator::Lighter { o.map(|v| v.min(1.0)) } else { o }
}
