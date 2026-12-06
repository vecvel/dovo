//! Converting colours from one profile to another.
//!
//! [`Transform::eval`] is exact: the source profile to the connection space, between XYZ and
//! L*a*b* when the two profiles connect differently (scaled by the media whites for the absolute
//! intent), and out through the destination profile, all in 64-bit float. Pictures convert
//! through a precomputed form: between two matrix-and-curve profiles, a table of each input
//! value's light, one matrix, and the destination curves run backwards; otherwise a device link,
//! a grid of exact results (33 points a side for three inputs, 17 for four) interpolated
//! tetrahedrally.

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef, PlaneMut, PlaneRef, Sample, alpha_index};
use dovo_base::threads::rows_mut;

use super::lut::Grid;
use super::profile::{Curve, D50, Intent, Pcs, Profile, invert3, lab_to_xyz, mul3, xyz_to_lab};
use crate::metadata::icc::ColourSpace;
use crate::raster::{OpError, Packed, PackedMut, new_like, packed, packed_mut};

/// A conversion from one profile to another.
pub struct Transform {
    src: Profile,
    dst: Profile,
    intent: Intent,
    scale: [f64; 3],
    fast: Fast,
}

enum Fast {
    /// Linear light per input channel, one matrix to the output's linear light, output curves.
    Shaper {
        input: Vec<Curve>,
        m: [f64; 9],
        output: Vec<Curve>,
        inverse: Vec<Vec<f32>>,
    },
    Link(Grid),
}

/// Points of the output curve tables (linear light to encoded), interpolated. The tables are
/// spaced evenly in the square root of light, so they are dense near black, where curves that
/// encode light (a power below 1) rise fastest.
const CURVE_POINTS: usize = 4096;

impl Transform {
    pub fn new(src: &Profile, dst: &Profile, intent: Intent) -> Result<Transform, OpError> {
        let scale = if intent == Intent::AbsoluteColorimetric { std::array::from_fn(|i| src.media_white[i] / dst.media_white[i]) } else { [1.0; 3] };
        let mut t =
            Transform { src: src.clone(), dst: dst.clone(), intent, scale, fast: Fast::Link(Grid { inputs: 1, outputs: 1, size: 2, data: vec![0.0, 1.0] }) };
        // Both ends must convert this way.
        let probe = vec![0.5; src.channels()];
        let mut out = vec![0.0; dst.channels()];
        if src.to_pcs(intent, &probe).is_none() || dst.from_pcs(intent, [50.0, 0.0, 0.0], &mut out).is_none() {
            return Err(OpError::Invalid("profile without a conversion for this intent"));
        }
        t.fast = match t.shaper() {
            Some(s) => s,
            None => {
                let size = match src.channels() {
                    1 => 4096,
                    3 => 33,
                    _ => 17,
                };
                let link = Grid::build(src.channels(), dst.channels(), size, |x, y| t.eval(x, y)).ok_or(OpError::Invalid("profile channels"))?;
                Fast::Link(link)
            }
        };
        Ok(t)
    }

    /// The matrix-and-curves form, when both profiles are display profiles.
    fn shaper(&self) -> Option<Fast> {
        let ends = |p: &Profile| -> Option<(Vec<Curve>, [f64; 9])> {
            if p.pcs != Pcs::Xyz {
                return None;
            }
            if let Some((m, trc)) = p.matrix() {
                Some((trc.to_vec(), *m))
            } else {
                // Gray: XYZ = D50 · Y.
                p.gray_curve().map(|c| (vec![c.clone()], [D50[0], 0.0, 0.0, 1.0, 0.0, 0.0, D50[2], 0.0, 0.0]))
            }
        };
        let (input, ms) = ends(&self.src)?;
        let (output, md) = ends(&self.dst)?;
        let to_out = if output.len() == 1 { [0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0] } else { invert3(&md)? };
        let s = self.scale;
        let scaled = mul3(&[s[0], 0.0, 0.0, 0.0, s[1], 0.0, 0.0, 0.0, s[2]], &ms);
        let m = mul3(&to_out, &scaled);
        let inverse = output
            .iter()
            .map(|c| (0..=CURVE_POINTS).map(|i| c.eval_inverse((i as f64 / CURVE_POINTS as f64).powi(2)).clamp(0.0, 1.0) as f32).collect())
            .collect();
        Some(Fast::Shaper { input, m, output, inverse })
    }

    pub fn source(&self) -> &Profile {
        &self.src
    }

    pub fn destination(&self) -> &Profile {
        &self.dst
    }

    /// The exact conversion of one colour (device values 0..1 in, 0..1 out, clamped).
    pub fn eval(&self, input: &[f64], out: &mut [f64]) {
        let Some(mut pcs) = self.src.to_pcs(self.intent, input) else {
            out.iter_mut().for_each(|v| *v = 0.0);
            return;
        };
        if self.src.pcs != self.dst.pcs || self.scale != [1.0; 3] {
            let mut xyz = if self.src.pcs == Pcs::Lab { lab_to_xyz(pcs) } else { pcs };
            for (v, s) in xyz.iter_mut().zip(self.scale) {
                *v *= s;
            }
            pcs = if self.dst.pcs == Pcs::Lab { xyz_to_lab(xyz) } else { xyz };
        }
        let n = self.dst.channels();
        if self.dst.from_pcs(self.intent, pcs, &mut out[..n]).is_none() {
            out.iter_mut().for_each(|v| *v = 0.0);
        }
        for v in &mut out[..n] {
            // Read profiles convert finitely; one built in code with absurd curves may not.
            *v = if v.is_nan() { 0.0 } else { v.clamp(0.0, 1.0) };
        }
    }

    /// The layout of a converted picture whose input had `layout`: the destination's channels,
    /// with alpha kept (CMYK has none).
    pub fn output_layout(&self, layout: Layout) -> Layout {
        let alpha = layout.has_alpha();
        match (self.dst.channels(), alpha) {
            (1, false) => Layout::Gray,
            (1, true) => Layout::GrayAlpha,
            (3, false) => Layout::Rgb,
            (3, true) => Layout::Rgba,
            _ => Layout::Cmyk,
        }
    }

    /// Converts a picture (gray, RGB in either order, or CMYK as the source profile says),
    /// keeping its depth and alpha.
    pub fn apply(&self, src: &PictureRef<'_>, limits: &Limits) -> Result<Picture, OpError> {
        let layout = src.format.layout;
        let fits = match self.src.space {
            ColourSpace::Gray => matches!(layout, Layout::Gray | Layout::GrayAlpha),
            ColourSpace::Rgb => matches!(layout, Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra),
            ColourSpace::Cmyk => layout == Layout::Cmyk,
            _ => false,
        };
        if !fits {
            return Err(OpError::Layout("a picture whose channels don't match the source profile"));
        }
        let format = Format { layout: self.output_layout(layout), ..src.format };
        let mut out = new_like(src.width, src.height, format, limits)?;
        match (packed(src)?, packed_mut(&mut out)?) {
            (Packed::U8(s), PackedMut::U8(d)) => self.rows(&s, d, layout, format),
            (Packed::U16(s), PackedMut::U16(d)) => self.rows(&s, d, layout, format),
            _ => unreachable!("same depth"),
        }
        Ok(out)
    }

    fn rows<T: Sample>(&self, s: &PlaneRef<'_, T>, d: PlaneMut<'_, T>, from: Layout, format: Format) {
        let (cin, cout) = (from.channels(), format.layout.channels());
        let (nin, nout) = (self.src.channels(), self.dst.channels());
        let (ain, aout) = (alpha_index(from), alpha_index(format.layout));
        let bgr = matches!(from, Layout::Bgr | Layout::Bgra);
        let order: [usize; 4] = if bgr { [2, 1, 0, 3] } else { [0, 1, 2, 3] };
        let max = format.max_value();
        let maxf = max as f32;
        let w = s.width / cin;
        let stride = d.stride;
        // Light of every input value, for the matrix form.
        let tables: Vec<Vec<f32>> = match &self.fast {
            Fast::Shaper { input, .. } => input.iter().map(|c| (0..=max as u32).map(|v| c.eval(v as f64 / max as f64) as f32).collect()).collect(),
            Fast::Link(_) => Vec::new(),
        };
        rows_mut(d.data, stride, s.height, w * s.height, |y, row| {
            let src = s.row(y);
            for x in 0..w {
                let i = &src[x * cin..x * cin + cin];
                let o = &mut row[x * cout..x * cout + cout];
                match &self.fast {
                    Fast::Shaper { m, output, inverse, .. } => {
                        let lin: [f32; 3] = if nin == 1 {
                            [tables[0][i[0].to_u32() as usize], 0.0, 0.0]
                        } else {
                            std::array::from_fn(|c| tables[c][i[order[c]].to_u32() as usize])
                        };
                        for c in 0..nout {
                            let v = (m[3 * c] as f32 * lin[0] + m[3 * c + 1] as f32 * lin[1] + m[3 * c + 2] as f32 * lin[2]).clamp(0.0, 1.0);
                            let e = if max <= 255 {
                                let p = v.sqrt() * CURVE_POINTS as f32;
                                let k = (p as usize).min(CURVE_POINTS - 1);
                                let t = &inverse[c];
                                t[k] + (t[k + 1] - t[k]) * (p - k as f32)
                            } else {
                                output[c].eval_inverse(v as f64) as f32
                            };
                            o[c] = T::from_f32(e * maxf, maxf);
                        }
                    }
                    Fast::Link(g) => {
                        let mut x4 = [0f32; 4];
                        for c in 0..nin {
                            x4[c] = i[order[c]].to_f32() / maxf;
                        }
                        let mut y = [0f32; 15];
                        g.eval(&x4[..nin], &mut y);
                        for c in 0..nout {
                            o[c] = T::from_f32(y[c] * maxf, maxf);
                        }
                    }
                }
                if let (Some(a), Some(b)) = (ain, aout) {
                    o[b] = i[a];
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::color::spaces::Space;

    #[test]
    fn same_space_is_identity_and_round_trips() {
        let srgb = Space::Srgb.profile();
        let t = Transform::new(&srgb, &srgb, Intent::Perceptual).unwrap();
        let px: Vec<u8> = (0..=255u8).flat_map(|v| [v, 255 - v, v.wrapping_mul(7)]).collect();
        let p = Picture::from_u8(256, 1, Format::new(Layout::Rgb, 8), px.clone()).unwrap();
        assert_eq!(t.apply(&p.view(), &Limits::DEFAULT).unwrap().plane_u8(0).unwrap().row(0), &px[..]);
        // sRGB to P3, 16-bit: within one step of the exact conversion; and back within the
        // two roundings (each spread over three channels by the matrices).
        let p3 = Space::DisplayP3.profile();
        let there = Transform::new(&srgb, &p3, Intent::RelativeColorimetric).unwrap();
        let back = Transform::new(&p3, &srgb, Intent::RelativeColorimetric).unwrap();
        let px16: Vec<u16> = (0..3000u32).map(|i| ((i * 6553) % 65536) as u16).collect();
        let p = Picture::from_u16(1000, 1, Format::new(Layout::Rgb, 16), px16.clone()).unwrap();
        let mid = there.apply(&p.view(), &Limits::DEFAULT).unwrap();
        for (i, o) in px16.chunks(3).zip(mid.plane_u16(0).unwrap().row(0).chunks(3)) {
            let mut e = [0f64; 3];
            there.eval(&i.iter().map(|&v| v as f64 / 65535.0).collect::<Vec<_>>(), &mut e);
            assert!(o.iter().zip(e).all(|(&o, e)| (o as f64 - e * 65535.0).abs() <= 1.0), "{i:?}: {o:?} vs {e:?}");
        }
        let rt = back.apply(&mid.view(), &Limits::DEFAULT).unwrap();
        assert!(rt.plane_u16(0).unwrap().row(0).iter().zip(&px16).all(|(a, b)| a.abs_diff(*b) <= 3));
    }

    #[test]
    fn gray_and_rgb_meet() {
        let t = Transform::new(&Space::GraySrgb.profile(), &Space::Srgb.profile(), Intent::Perceptual).unwrap();
        let p = Picture::from_u8(3, 1, Format::new(Layout::GrayAlpha, 8), vec![0, 9, 128, 99, 255, 7]).unwrap();
        let o = t.apply(&p.view(), &Limits::DEFAULT).unwrap();
        assert_eq!(o.format.layout, Layout::Rgba);
        assert_eq!(o.plane_u8(0).unwrap().row(0), &[0, 0, 0, 9, 128, 128, 128, 99, 255, 255, 255, 7]);
    }
}
