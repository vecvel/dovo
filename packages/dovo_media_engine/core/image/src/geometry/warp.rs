//! Warping: perspective correction from four corners, turning by any angle, and any projective
//! map in general.
//!
//! Each output pixel's centre is mapped into the source and sampled there (nearest, bilinear, or
//! Catmull-Rom bicubic) on premultiplied colour, in 32-bit float. Where the map shrinks the
//! picture, each output pixel averages a grid of up to 4 × 4 samples spread over its footprint
//! (from the map's local scale), so shrinking doesn't alias. Coordinates are continuous: pixel
//! (x, y) covers [x, x + 1) × [y, y + 1), its centre at (x + 0.5, y + 0.5).

use dovo_base::pixels::{Limits, Picture, PictureRef, PlaneMut, PlaneRef};

use crate::raster::{OpError, Packed, PackedMut, Sample, alpha_index, new_like, packed, packed_mut, rows_mut};

/// A projective map: (x, y) to ((a x + b y + c) / (g x + h y + i), (d x + e y + f) / (g x + h y + i)).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Homography(pub [f64; 9]);

impl Homography {
    pub const IDENTITY: Homography = Homography([1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0]);

    /// The map that takes each of `from` to the matching point of `to`, or None when three of
    /// either are on one line.
    pub fn from_points(from: [(f64, f64); 4], to: [(f64, f64); 4]) -> Option<Homography> {
        // Eight equations in a..h (i = 1).
        let mut m = [[0f64; 9]; 8];
        for (k, (&(x, y), &(u, v))) in from.iter().zip(&to).enumerate() {
            m[2 * k] = [x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y, u];
            m[2 * k + 1] = [0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y, v];
        }
        let scale = from.iter().chain(&to).map(|&(x, y)| x.abs().max(y.abs())).fold(1.0, f64::max);
        for col in 0..8 {
            let pivot = (col..8).max_by(|&a, &b| m[a][col].abs().total_cmp(&m[b][col].abs()))?;
            if m[pivot][col].abs() < 1e-12 * scale {
                return None;
            }
            m.swap(col, pivot);
            let pivot_row = m[col];
            for (r, row) in m.iter_mut().enumerate() {
                if r != col {
                    let f = row[col] / pivot_row[col];
                    for (v, p) in row[col..].iter_mut().zip(&pivot_row[col..]) {
                        *v -= f * p;
                    }
                }
            }
        }
        let s: [f64; 8] = std::array::from_fn(|r| m[r][8] / m[r][r]);
        Some(Homography([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7], 1.0]))
    }

    /// Turning by `degrees` clockwise about (`cx`, `cy`).
    pub fn rotation(degrees: f64, cx: f64, cy: f64) -> Homography {
        let (s, c) = degrees.to_radians().sin_cos();
        Homography([c, -s, cx - c * cx + s * cy, s, c, cy - s * cx - c * cy, 0.0, 0.0, 1.0])
    }

    /// Where (x, y) goes, or None for points the map sends to infinity or behind.
    #[inline]
    pub fn map(&self, x: f64, y: f64) -> Option<(f64, f64)> {
        let h = &self.0;
        let w = h[6] * x + h[7] * y + h[8];
        (w > 1e-12).then(|| ((h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w))
    }

    pub fn inverse(&self) -> Option<Homography> {
        let m = &self.0;
        let c = [
            m[4] * m[8] - m[5] * m[7],
            m[2] * m[7] - m[1] * m[8],
            m[1] * m[5] - m[2] * m[4],
            m[5] * m[6] - m[3] * m[8],
            m[0] * m[8] - m[2] * m[6],
            m[2] * m[3] - m[0] * m[5],
            m[3] * m[7] - m[4] * m[6],
            m[1] * m[6] - m[0] * m[7],
            m[0] * m[4] - m[1] * m[3],
        ];
        let det = m[0] * c[0] + m[1] * c[3] + m[2] * c[6];
        (det.abs() > 1e-300).then(|| {
            let n = c[8] / det;
            let s = if n.abs() > 1e-300 { 1.0 / (det * n) } else { 1.0 / det };
            Homography(c.map(|v| v * s))
        })
    }

    /// Largest stretch of a unit step at (x, y) (how many source pixels one output pixel spans).
    fn footprint(&self, x: f64, y: f64) -> f64 {
        match (self.map(x, y), self.map(x + 1.0, y), self.map(x, y + 1.0)) {
            (Some(p), Some(dx), Some(dy)) => ((dx.0 - p.0).hypot(dx.1 - p.1)).max((dy.0 - p.0).hypot(dy.1 - p.1)),
            _ => 1.0,
        }
    }
}

/// How the source is sampled.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sampling {
    Nearest,
    Bilinear,
    Bicubic,
}

/// What lies outside the source.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Edge {
    /// The nearest edge pixel.
    Clamp,
    /// This colour, as samples 0..1 in the picture's channel order (alpha straight).
    Colour([f32; 4]),
}

/// Warps `src` to a `width` × `height` picture: output point p shows source point `map(p)`.
pub fn warp(src: &PictureRef<'_>, width: usize, height: usize, map: &Homography, sampling: Sampling, edge: Edge, limits: &Limits) -> Result<Picture, OpError> {
    let mut out = new_like(width, height, src.format, limits)?;
    let ch = src.format.layout.channels();
    let alpha = alpha_index(src.format.layout);
    let max = src.format.max_value() as f32;
    match (packed(src)?, packed_mut(&mut out)?) {
        (Packed::U8(s), PackedMut::U8(d)) => warp_plane(&s, d, ch, alpha, max, map, sampling, edge),
        (Packed::U16(s), PackedMut::U16(d)) => warp_plane(&s, d, ch, alpha, max, map, sampling, edge),
        _ => unreachable!("same format"),
    }
    Ok(out)
}

/// Straightens the quadrilateral `corners` of `src` (top left, top right, bottom right, bottom
/// left, in source coordinates) into a rectangle: `size`, or by default as wide as its longer
/// top or bottom side and as tall as its longer left or right side.
pub fn perspective(
    src: &PictureRef<'_>,
    corners: [(f64, f64); 4],
    size: Option<(usize, usize)>,
    sampling: Sampling,
    limits: &Limits,
) -> Result<Picture, OpError> {
    let len = |a: (f64, f64), b: (f64, f64)| (a.0 - b.0).hypot(a.1 - b.1);
    let (w, h) = size.unwrap_or_else(|| {
        let w = len(corners[0], corners[1]).max(len(corners[3], corners[2])).round().max(1.0);
        let h = len(corners[0], corners[3]).max(len(corners[1], corners[2])).round().max(1.0);
        (w as usize, h as usize)
    });
    let (wf, hf) = (w as f64, h as f64);
    let map = Homography::from_points([(0.0, 0.0), (wf, 0.0), (wf, hf), (0.0, hf)], corners).ok_or(OpError::Invalid("corners on one line"))?;
    warp(src, w, h, &map, sampling, Edge::Clamp, limits)
}

/// Turns `src` by `degrees` clockwise about its centre. `expand` makes the picture large enough
/// to hold all of it (corners filled by `edge`); otherwise it keeps its size.
pub fn rotate_by(src: &PictureRef<'_>, degrees: f64, expand: bool, sampling: Sampling, edge: Edge, limits: &Limits) -> Result<Picture, OpError> {
    let (w, h, map) = rotation_map(src.width, src.height, degrees, expand);
    warp(src, w, h, &map, sampling, edge, limits)
}

/// The output size and the output-to-source map of [`rotate_by`].
pub fn rotation_map(width: usize, height: usize, degrees: f64, expand: bool) -> (usize, usize, Homography) {
    let (sw, sh) = (width as f64, height as f64);
    let (s, c) = degrees.to_radians().sin_cos();
    let (w, h) = if expand {
        let w = (sw * c.abs() + sh * s.abs() - 1e-9).ceil().max(1.0);
        let h = (sw * s.abs() + sh * c.abs() - 1e-9).ceil().max(1.0);
        (w as usize, h as usize)
    } else {
        (width, height)
    };
    // Output centre to source centre, turned back.
    let back = Homography::rotation(-degrees, 0.0, 0.0).0;
    let (ox, oy) = (w as f64 / 2.0, h as f64 / 2.0);
    (w, h, Homography([back[0], back[1], sw / 2.0 - back[0] * ox - back[1] * oy, back[3], back[4], sh / 2.0 - back[3] * ox - back[4] * oy, 0.0, 0.0, 1.0]))
}

#[allow(clippy::too_many_arguments)]
fn warp_plane<T: Sample>(
    src: &PlaneRef<'_, T>,
    dst: PlaneMut<'_, T>,
    ch: usize,
    alpha: Option<usize>,
    max: f32,
    map: &Homography,
    sampling: Sampling,
    edge: Edge,
) {
    match ch {
        1 => warp_px::<T, 1>(src, dst, alpha, max, map, sampling, edge),
        2 => warp_px::<T, 2>(src, dst, alpha, max, map, sampling, edge),
        3 => warp_px::<T, 3>(src, dst, alpha, max, map, sampling, edge),
        _ => warp_px::<T, 4>(src, dst, alpha, max, map, sampling, edge),
    }
}

fn catmull_rom(t: f32) -> [f32; 4] {
    let (t2, t3) = (t * t, t * t * t);
    [(-t3 + 2.0 * t2 - t) * 0.5, (3.0 * t3 - 5.0 * t2 + 2.0) * 0.5, (-3.0 * t3 + 4.0 * t2 + t) * 0.5, (t3 - t2) * 0.5]
}

fn warp_px<T: Sample, const C: usize>(
    src: &PlaneRef<'_, T>,
    dst: PlaneMut<'_, T>,
    alpha: Option<usize>,
    max: f32,
    map: &Homography,
    sampling: Sampling,
    edge: Edge,
) {
    let (sw, sh) = ((src.width / C) as isize, src.height as isize);
    let (dw, dh, stride) = (dst.width / C, dst.height, dst.stride);
    let inv = 1.0 / max;
    let premultiply = |mut px: [f32; C]| {
        if let Some(a) = alpha {
            for c in 0..C {
                if c != a {
                    px[c] *= px[a];
                }
            }
        }
        px
    };
    let fill = match edge {
        Edge::Colour(c) => Some(premultiply(std::array::from_fn(|i| c[i.min(3)]))),
        Edge::Clamp => None,
    };
    // A source pixel inside the picture (premultiplied, 0..1).
    let inside = |x: usize, y: usize| -> [f32; C] {
        let at = y * src.stride + x * C;
        premultiply(std::array::from_fn(|c| src.data[at + c].to_f32() * inv))
    };
    // Any source pixel: the fill or the nearest edge pixel outside.
    let pixel = |x: isize, y: isize| -> [f32; C] {
        match fill {
            Some(f) if x < 0 || y < 0 || x >= sw || y >= sh => f,
            _ => inside(x.clamp(0, sw - 1) as usize, y.clamp(0, sh - 1) as usize),
        }
    };
    // Taps of a k × k neighbourhood at (x0, y0) with weights wx, wy.
    let taps = |x0: isize, y0: isize, wx: &[f32], wy: &[f32]| -> [f32; C] {
        let k = wx.len() as isize;
        let mut acc = [0f32; C];
        let interior = x0 >= 0 && y0 >= 0 && x0 + k <= sw && y0 + k <= sh;
        for (j, &wj) in wy.iter().enumerate() {
            let mut row = [0f32; C];
            for (i, &wi) in wx.iter().enumerate() {
                let p = if interior { inside(x0 as usize + i, y0 as usize + j) } else { pixel(x0 + i as isize, y0 + j as isize) };
                for c in 0..C {
                    row[c] += wi * p[c];
                }
            }
            for c in 0..C {
                acc[c] += wj * row[c];
            }
        }
        acc
    };
    let sample = |x: f64, y: f64| -> [f32; C] {
        // Pixel centres are at half-integers.
        let (fx, fy) = (x - 0.5, y - 0.5);
        match sampling {
            Sampling::Nearest => pixel(x.floor() as isize, y.floor() as isize),
            Sampling::Bilinear => {
                let (x0, y0) = (fx.floor(), fy.floor());
                let (tx, ty) = ((fx - x0) as f32, (fy - y0) as f32);
                taps(x0 as isize, y0 as isize, &[1.0 - tx, tx], &[1.0 - ty, ty])
            }
            Sampling::Bicubic => {
                let (x0, y0) = (fx.floor(), fy.floor());
                taps(x0 as isize - 1, y0 as isize - 1, &catmull_rom((fx - x0) as f32), &catmull_rom((fy - y0) as f32))
            }
        }
    };
    let outside = fill.unwrap_or([0.0; C]);
    let h = &map.0;
    rows_mut(dst.data, stride, dh, dw * dh, |y, row| {
        let cy = y as f64 + 0.5;
        for x0 in (0..dw).step_by(BLOCK) {
            let x1 = (x0 + BLOCK).min(dw);
            // Samples per side over a block: one per source pixel the footprint spans (from
            // 1.5 on), the largest at the block's ends (the stretch changes smoothly).
            let n = map.footprint(x0 as f64 + 0.5, cy).max(map.footprint(x1 as f64 - 0.5, cy)).round().clamp(1.0, 4.0) as usize;
            for x in x0..x1 {
                let px: [f32; C] = if n == 1 {
                    let cx = x as f64 + 0.5;
                    let w = h[6] * cx + h[7] * cy + h[8];
                    if w > 1e-12 { sample((h[0] * cx + h[1] * cy + h[2]) / w, (h[3] * cx + h[4] * cy + h[5]) / w) } else { outside }
                } else {
                    let mut acc = [0f32; C];
                    for j in 0..n {
                        for i in 0..n {
                            let s = match map.map(x as f64 + (i as f64 + 0.5) / n as f64, y as f64 + (j as f64 + 0.5) / n as f64) {
                                Some((sx, sy)) => sample(sx, sy),
                                None => outside,
                            };
                            for c in 0..C {
                                acc[c] += s[c];
                            }
                        }
                    }
                    let k = 1.0 / (n * n) as f32;
                    acc.map(|v| v * k)
                };
                let mut px = px.map(|v| v.clamp(0.0, 1.0));
                if let Some(a) = alpha {
                    let al = px[a];
                    let un = if al > 0.0 { 1.0 / al } else { 0.0 };
                    for (c, v) in px.iter_mut().enumerate() {
                        if c != a {
                            *v = (*v * un).min(1.0);
                        }
                    }
                }
                for c in 0..C {
                    row[x * C + c] = T::from_f32(px[c] * max, max);
                }
            }
        }
    });
}

/// Output pixels that share one supersampling count.
const BLOCK: usize = 32;

#[cfg(test)]
mod tests {
    use super::*;
    use dovo_base::pixels::{Format, Layout};

    fn pic(w: usize, h: usize) -> Picture {
        Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), (0..w * h * 3).map(|i| ((i * 37) % 251) as u8).collect()).unwrap()
    }

    #[test]
    fn maps_points_and_inverts() {
        let from = [(0.0, 0.0), (100.0, 0.0), (100.0, 50.0), (0.0, 50.0)];
        let to = [(10.0, 5.0), (90.0, 12.0), (95.0, 60.0), (3.0, 48.0)];
        let h = Homography::from_points(from, to).unwrap();
        for (f, t) in from.iter().zip(&to) {
            let (x, y) = h.map(f.0, f.1).unwrap();
            assert!((x - t.0).abs() < 1e-9 && (y - t.1).abs() < 1e-9);
        }
        let inv = h.inverse().unwrap();
        let (x, y) = inv.map(to[2].0, to[2].1).unwrap();
        assert!((x - 100.0).abs() < 1e-9 && (y - 50.0).abs() < 1e-9);
        assert!(Homography::from_points(from, [(0.0, 0.0), (1.0, 1.0), (2.0, 2.0), (3.0, 3.0)]).is_none());
    }

    #[test]
    fn identity_warps_are_exact() {
        let p = pic(23, 17);
        for s in [Sampling::Nearest, Sampling::Bilinear, Sampling::Bicubic] {
            let o = warp(&p.view(), 23, 17, &Homography::IDENTITY, s, Edge::Clamp, &Limits::DEFAULT).unwrap();
            assert_eq!(o, p, "{s:?}");
            // The whole picture as the quadrilateral.
            let q = perspective(&p.view(), [(0.0, 0.0), (23.0, 0.0), (23.0, 17.0), (0.0, 17.0)], None, s, &Limits::DEFAULT).unwrap();
            assert_eq!(q, p, "{s:?}");
        }
    }

    #[test]
    fn quarter_turns_match_the_exact_rotation() {
        let p = pic(9, 6);
        let exact = super::super::orient::rotate(&p.view(), 1, &Limits::DEFAULT).unwrap();
        let o = rotate_by(&p.view(), 90.0, true, Sampling::Bicubic, Edge::Clamp, &Limits::DEFAULT).unwrap();
        assert_eq!(o, exact);
        // Kept size: corners filled.
        let p = pic(40, 20);
        let o = rotate_by(&p.view(), 45.0, false, Sampling::Bilinear, Edge::Colour([1.0, 0.0, 0.0, 1.0]), &Limits::DEFAULT).unwrap();
        assert_eq!(&o.plane_u8(0).unwrap().row(0)[..3], &[255, 0, 0]);
    }
}
