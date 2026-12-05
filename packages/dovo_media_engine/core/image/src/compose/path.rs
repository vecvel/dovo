//! Shapes as coverage masks: paths of lines and Bézier curves (flattened to within a twentieth
//! of a pixel), filled with exact area coverage, and the shapes built from them (rectangles,
//! rounded rectangles, ellipses, borders, strokes with round joins and caps).
//!
//! Filling accumulates, for each pixel, the signed area each edge leaves to its right; a running
//! sum along the row then gives the winding number weighted by coverage. Where edges don't
//! overlap within a pixel that is the exact area covered; where they do, the nonzero rule clamps
//! the sum to 1 and even-odd folds it (1 at odd windings, 0 at even), so overlapping shapes come
//! out without seams.

use dovo_base::pixels::{Layout, Limits, PictureRef};

use crate::raster::{OpError, alpha_index};

/// Which points are inside.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum FillRule {
    /// Inside where the winding number isn't zero.
    #[default]
    NonZero,
    /// Inside where the winding number is odd.
    EvenOdd,
}

/// Coverage of a rectangle of pixels, 0 (none) to 255 (full), placed at `(x, y)`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Mask {
    pub x: isize,
    pub y: isize,
    pub width: usize,
    pub height: usize,
    pub data: Vec<u8>,
}

/// What of a picture becomes a mask's coverage.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskSource {
    /// The alpha channel (opaque everywhere without one).
    Alpha,
    /// The luma (BT.709) of the colour, times alpha.
    Luminance,
}

impl Mask {
    /// A mask of `data`, `width` samples a row; None when the sizes disagree.
    pub fn new(x: isize, y: isize, width: usize, height: usize, data: Vec<u8>) -> Option<Mask> {
        (width.checked_mul(height) == Some(data.len())).then_some(Mask { x, y, width, height, data })
    }

    /// An empty mask (covers nothing).
    pub fn empty() -> Mask {
        Mask { x: 0, y: 0, width: 0, height: 0, data: Vec::new() }
    }

    /// Coverage at `(x, y)`: 0 outside the mask.
    #[inline]
    pub fn at(&self, x: isize, y: isize) -> u8 {
        let (dx, dy) = (x - self.x, y - self.y);
        if dx < 0 || dy < 0 || dx as usize >= self.width || dy as usize >= self.height { 0 } else { self.data[dy as usize * self.width + dx as usize] }
    }

    /// The mask moved by `(dx, dy)`.
    pub fn offset(mut self, dx: isize, dy: isize) -> Mask {
        self.x += dx;
        self.y += dy;
        self
    }

    /// A gray or RGB picture as a mask at `(0, 0)`.
    pub fn from_picture(p: &PictureRef<'_>, source: MaskSource) -> Result<Mask, OpError> {
        let rgba = crate::raster::rgba8(p)?;
        let has_alpha = alpha_index(p.format.layout).is_some();
        let data = rgba
            .iter()
            .map(|px| match source {
                MaskSource::Alpha => {
                    if has_alpha {
                        px[3]
                    } else {
                        255
                    }
                }
                MaskSource::Luminance => {
                    let l = 0.2126 * px[0] as f32 + 0.7152 * px[1] as f32 + 0.0722 * px[2] as f32;
                    (l * px[3] as f32 / 255.0 + 0.5) as u8
                }
            })
            .collect();
        Ok(Mask { x: 0, y: 0, width: p.width, height: p.height, data })
    }
}

/// Largest distance from the true curve a flattened one may stray, in pixels.
const TOLERANCE: f64 = 0.05;

/// Contours of points (curves already flattened), in pixel coordinates.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Path {
    contours: Vec<Vec<[f64; 2]>>,
}

impl Path {
    pub fn new() -> Path {
        Path::default()
    }

    pub fn move_to(&mut self, x: f64, y: f64) -> &mut Path {
        self.contours.push(vec![[x, y]]);
        self
    }

    fn last(&mut self) -> &mut Vec<[f64; 2]> {
        if self.contours.is_empty() {
            self.contours.push(vec![[0.0, 0.0]]);
        }
        let n = self.contours.len();
        &mut self.contours[n - 1]
    }

    fn current(&mut self) -> [f64; 2] {
        *self.last().last().unwrap_or(&[0.0, 0.0])
    }

    pub fn line_to(&mut self, x: f64, y: f64) -> &mut Path {
        self.last().push([x, y]);
        self
    }

    /// A quadratic Bézier to `(x, y)` with control point `(cx, cy)`.
    pub fn quad_to(&mut self, cx: f64, cy: f64, x: f64, y: f64) -> &mut Path {
        let p0 = self.current();
        // A quadratic's distance from its chord is at most a quarter of the control point's.
        let dev = ((p0[0] - 2.0 * cx + x).powi(2) + (p0[1] - 2.0 * cy + y).powi(2)).sqrt() / 4.0;
        let n = segments(dev);
        for i in 1..=n {
            let t = i as f64 / n as f64;
            let u = 1.0 - t;
            self.last().push([u * u * p0[0] + 2.0 * u * t * cx + t * t * x, u * u * p0[1] + 2.0 * u * t * cy + t * t * y]);
        }
        self
    }

    /// A cubic Bézier to `(x, y)` with control points `(c1x, c1y)` and `(c2x, c2y)`.
    pub fn cubic_to(&mut self, c1x: f64, c1y: f64, c2x: f64, c2y: f64, x: f64, y: f64) -> &mut Path {
        let p0 = self.current();
        // Bound on the distance from the chord: 3/4 of the larger second difference.
        let d1 = ((p0[0] - 2.0 * c1x + c2x).powi(2) + (p0[1] - 2.0 * c1y + c2y).powi(2)).sqrt();
        let d2 = ((c1x - 2.0 * c2x + x).powi(2) + (c1y - 2.0 * c2y + y).powi(2)).sqrt();
        let n = segments(0.75 * d1.max(d2));
        for i in 1..=n {
            let t = i as f64 / n as f64;
            let u = 1.0 - t;
            let (a, b, c, d) = (u * u * u, 3.0 * u * u * t, 3.0 * u * t * t, t * t * t);
            self.last().push([a * p0[0] + b * c1x + c * c2x + d * x, a * p0[1] + b * c1y + c * c2y + d * y]);
        }
        self
    }

    /// An elliptical arc around `(cx, cy)` from angle `a0` to `a1` (radians, clockwise on screen
    /// for increasing angles), joined to the current point by a line.
    pub fn arc(&mut self, cx: f64, cy: f64, rx: f64, ry: f64, a0: f64, a1: f64) -> &mut Path {
        let r = rx.abs().max(ry.abs());
        let step = if r > TOLERANCE { 2.0 * (1.0 - TOLERANCE / r).acos() } else { std::f64::consts::FRAC_PI_2 };
        let n = ((a1 - a0).abs() / step).ceil().clamp(1.0, 4096.0) as usize;
        // Points slightly outside the curve, so each chord cuts off as much as it adds and the
        // area comes out exact.
        let theta = (a1 - a0).abs() / n as f64;
        let k = if theta > 1e-9 { (theta / theta.sin()).sqrt() } else { 1.0 };
        let (rx, ry) = (rx * k, ry * k);
        let start = [cx + rx * a0.cos(), cy + ry * a0.sin()];
        if self.contours.last().is_none_or(|c| c.is_empty()) {
            self.move_to(start[0], start[1]);
        } else {
            self.line_to(start[0], start[1]);
        }
        for i in 1..=n {
            let a = a0 + (a1 - a0) * i as f64 / n as f64;
            self.last().push([cx + rx * a.cos(), cy + ry * a.sin()]);
        }
        self
    }

    /// Closes the current contour with a line back to its first point, so a stroke draws that
    /// side too, and starts the next contour there (a fill closes every contour anyway).
    pub fn close(&mut self) -> &mut Path {
        let contour = self.last();
        let Some(&first) = contour.first().filter(|_| contour.len() > 1) else { return self };
        if contour.last() != Some(&first) {
            contour.push(first);
        }
        self.contours.push(vec![first]);
        self
    }

    /// Appends another path's contours.
    pub fn extend(&mut self, other: &Path) -> &mut Path {
        self.contours.extend(other.contours.iter().cloned());
        self
    }

    /// Points the path's contours hold (curves already flattened).
    pub fn points(&self) -> usize {
        self.contours.iter().map(Vec::len).sum()
    }

    /// The path moved by an affine map: (x, y) to (a x + b y + c, d x + e y + f).
    pub fn transformed(&self, [a, b, c, d, e, f]: [f64; 6]) -> Path {
        Path { contours: self.contours.iter().map(|k| k.iter().map(|&[x, y]| [a * x + b * y + c, d * x + e * y + f]).collect()).collect() }
    }

    pub fn rect(x: f64, y: f64, w: f64, h: f64) -> Path {
        let mut p = Path::new();
        p.move_to(x, y).line_to(x + w, y).line_to(x + w, y + h).line_to(x, y + h).close();
        p
    }

    /// A rectangle with corners rounded by `r` (clamped to half the shorter side). A negative
    /// width or height runs left or up from (`x`, `y`).
    pub fn rounded_rect(x: f64, y: f64, w: f64, h: f64, r: f64) -> Path {
        let (x, y, w, h) = upright(x, y, w, h);
        let r = r.clamp(0.0, w.min(h) / 2.0);
        if r == 0.0 {
            return Path::rect(x, y, w, h);
        }
        use std::f64::consts::{FRAC_PI_2, PI};
        let mut p = Path::new();
        p.arc(x + w - r, y + r, r, r, -FRAC_PI_2, 0.0)
            .arc(x + w - r, y + h - r, r, r, 0.0, FRAC_PI_2)
            .arc(x + r, y + h - r, r, r, FRAC_PI_2, PI)
            .arc(x + r, y + r, r, r, PI, 1.5 * PI)
            .close();
        p
    }

    pub fn ellipse(cx: f64, cy: f64, rx: f64, ry: f64) -> Path {
        let mut p = Path::new();
        p.arc(cx, cy, rx, ry, 0.0, std::f64::consts::TAU).close();
        p
    }

    /// A border `width` wide inside the (rounded) rectangle's edge; fill it with the nonzero rule.
    pub fn border(x: f64, y: f64, w: f64, h: f64, radius: f64, width: f64) -> Path {
        let (x, y, w, h) = upright(x, y, w, h);
        let width = width.clamp(0.0, w.min(h) / 2.0);
        let mut p = Path::rounded_rect(x, y, w, h, radius);
        let inner = Path::rounded_rect(x + width, y + width, w - 2.0 * width, h - 2.0 * width, (radius - width).max(0.0));
        p.extend(&inner.reversed());
        p
    }

    /// The path with every contour's direction reversed.
    pub fn reversed(&self) -> Path {
        Path { contours: self.contours.iter().map(|c| c.iter().rev().copied().collect()).collect() }
    }

    /// The outline of the path's lines `width` wide, with round joins and caps (a path to fill
    /// with the nonzero rule). Closed contours (last point on the first) join all the way round.
    pub fn stroke(&self, width: f64) -> Path {
        let hw = width.abs() / 2.0;
        let mut out = Path::new();
        if hw == 0.0 {
            return out;
        }
        // A lone point (a contour only moved to) draws nothing.
        for c in self.contours.iter().filter(|c| c.len() > 1) {
            for (i, p) in c.iter().enumerate() {
                // A disc at every point gives the joins and caps.
                let mut disc = Path::ellipse(p[0], p[1], hw, hw);
                disc.contours.retain(|c| c.len() > 2);
                out.extend(&disc);
                if let Some(q) = c.get(i + 1) {
                    let (dx, dy) = (q[0] - p[0], q[1] - p[1]);
                    let len = (dx * dx + dy * dy).sqrt();
                    if len == 0.0 {
                        continue;
                    }
                    let (nx, ny) = (-dy / len * hw, dx / len * hw);
                    let quad = vec![[p[0] + nx, p[1] + ny], [q[0] + nx, q[1] + ny], [q[0] - nx, q[1] - ny], [p[0] - nx, p[1] - ny]];
                    out.contours.push(oriented(quad));
                }
            }
        }
        out
    }

    /// Bounds `(x0, y0, x1, y1)` of every point, or None when empty.
    pub fn bounds(&self) -> Option<[f64; 4]> {
        let mut b: Option<[f64; 4]> = None;
        for p in self.contours.iter().filter(|c| c.len() > 1).flatten() {
            b = Some(match b {
                None => [p[0], p[1], p[0], p[1]],
                Some(b) => [b[0].min(p[0]), b[1].min(p[1]), b[2].max(p[0]), b[3].max(p[1])],
            });
        }
        b
    }

    /// The coverage of the filled path within `width × height` (larger areas than the limits
    /// allow are refused).
    pub fn fill(&self, rule: FillRule, width: usize, height: usize, limits: &Limits) -> Result<Mask, OpError> {
        let Some(b) = self.bounds() else { return Ok(Mask::empty()) };
        if !self.contours.iter().flatten().all(|p| p[0].is_finite() && p[1].is_finite()) {
            return Err(OpError::Invalid("path coordinates"));
        }
        let x0 = b[0].floor().clamp(0.0, width as f64) as usize;
        let y0 = b[1].floor().clamp(0.0, height as f64) as usize;
        let x1 = b[2].ceil().clamp(0.0, width as f64) as usize;
        let y1 = b[3].ceil().clamp(0.0, height as f64) as usize;
        if x1 <= x0 || y1 <= y0 {
            return Ok(Mask::empty());
        }
        let (w, h) = (x1 - x0, y1 - y0);
        limits.check(w, h, dovo_base::pixels::Format::new(Layout::Gray, 8))?;
        let mut acc = Accumulator { stride: w + 2, width: w as f64, height: h as f64, cells: vec![0f32; (w + 2) * h] };
        for c in &self.contours {
            if c.len() < 2 {
                continue;
            }
            for (i, p) in c.iter().enumerate() {
                let q = c[(i + 1) % c.len()];
                acc.line([p[0] - x0 as f64, p[1] - y0 as f64], [q[0] - x0 as f64, q[1] - y0 as f64]);
            }
        }
        let mut data = vec![0u8; w * h];
        for (row, out) in acc.cells.chunks_exact(w + 2).zip(data.chunks_exact_mut(w)) {
            let mut sum = 0f32;
            for (o, &a) in out.iter_mut().zip(row) {
                sum += a;
                let v = match rule {
                    FillRule::NonZero => sum.abs().min(1.0),
                    FillRule::EvenOdd => {
                        let t = sum.abs() % 2.0;
                        if t > 1.0 { 2.0 - t } else { t }
                    }
                };
                *o = (v * 255.0 + 0.5) as u8;
            }
        }
        Ok(Mask { x: x0 as isize, y: y0 as isize, width: w, height: h, data })
    }
}

/// Segments for a curve straying `dev` from its chord.
fn segments(dev: f64) -> usize {
    if dev.is_finite() { (dev / TOLERANCE).sqrt().ceil().clamp(1.0, 1024.0) as usize } else { 1 }
}

/// The contour turned to positive (clockwise on screen) orientation.
fn oriented(mut c: Vec<[f64; 2]>) -> Vec<[f64; 2]> {
    let area: f64 = (0..c.len()).map(|i| (c[i][0] * c[(i + 1) % c.len()][1]) - (c[(i + 1) % c.len()][0] * c[i][1])).sum();
    if area < 0.0 {
        c.reverse();
    }
    c
}

/// Signed area cells: a pixel's coverage is the sum of its row's cells up to it.
struct Accumulator {
    stride: usize,
    width: f64,
    height: f64,
    cells: Vec<f32>,
}

impl Accumulator {
    /// Adds the edge from `p` to `q` (coordinates relative to the mask).
    fn line(&mut self, p: [f64; 2], q: [f64; 2]) {
        if p[1] == q[1] {
            return;
        }
        let (dir, top, bot) = if p[1] < q[1] { (1.0, p, q) } else { (-1.0, q, p) };
        let dxdy = (bot[0] - top[0]) / (bot[1] - top[1]);
        let y_start = top[1].max(0.0);
        let y_end = bot[1].min(self.height);
        if y_start >= y_end {
            return;
        }
        let mut x = top[0] + (y_start - top[1]) * dxdy;
        let mut row = y_start.floor() as usize;
        let mut ya = y_start;
        while ya < y_end {
            let yb = ((row + 1) as f64).min(y_end);
            let xb = x + (yb - ya) * dxdy;
            self.span(row, x, xb, (yb - ya) * dir);
            x = xb;
            ya = yb;
            row += 1;
        }
    }

    /// Adds a piece of edge within one row, from `xa` to `xb` covering `d` of the row's height
    /// (signed by direction).
    fn span(&mut self, row: usize, xa: f64, xb: f64, d: f64) {
        let base = row * self.stride;
        let (x0, x1) = if xa < xb { (xa, xb) } else { (xb, xa) };
        let total = x1 - x0;
        let w = self.width;
        let mut add = |cell: usize, d: f64, mid: f64| {
            // `d` of height whose edge crosses `cell` at mean `mid`: the cell keeps the part to
            // the edge's right, every cell after it all of it.
            let f = (cell as f64 + 1.0 - mid).clamp(0.0, 1.0);
            self.cells[base + cell] += (d * f) as f32;
            self.cells[base + cell + 1] += (d * (1.0 - f)) as f32;
        };
        if total < 1e-9 {
            let x = x0.clamp(0.0, w);
            add((x.floor() as usize).min(self.stride - 2), d, x);
            return;
        }
        // Left of the mask: all of it counts for every pixel.
        let left = (x1.min(0.0) - x0).max(0.0);
        if left > 0.0 {
            add(0, d * left / total, 0.0);
        }
        // Within: one piece a column.
        let (s, e) = (x0.max(0.0), x1.min(w));
        let mut c = s;
        while c < e {
            let cell = (c.floor() as usize).min(self.stride - 2);
            let next = ((cell + 1) as f64).min(e);
            add(cell, d * (next - c) / total, (c + next) / 2.0);
            c = next;
        }
        // Right of the mask: nothing visible.
    }
}

/// The rectangle with a negative width or height turned into its positive twin.
fn upright(x: f64, y: f64, w: f64, h: f64) -> (f64, f64, f64, f64) {
    let (x, w) = if w < 0.0 { (x + w, -w) } else { (x, w) };
    let (y, h) = if h < 0.0 { (y + h, -h) } else { (y, h) };
    (x, y, w, h)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn total(m: &Mask) -> f64 {
        m.data.iter().map(|&v| v as f64 / 255.0).sum()
    }

    /// Coverage by point sampling at `n × n` positions a pixel.
    fn sampled(path: &Path, rule: FillRule, w: usize, h: usize, n: usize) -> Vec<f64> {
        let edges: Vec<([f64; 2], [f64; 2])> =
            path.contours.iter().filter(|c| c.len() > 1).flat_map(|c| (0..c.len()).map(move |i| (c[i], c[(i + 1) % c.len()]))).collect();
        let mut out = vec![0.0; w * h];
        for y in 0..h {
            for x in 0..w {
                let mut inside = 0;
                for sy in 0..n {
                    for sx in 0..n {
                        let (px, py) = (x as f64 + (sx as f64 + 0.5) / n as f64, y as f64 + (sy as f64 + 0.5) / n as f64);
                        let mut wn = 0;
                        for &(a, b) in &edges {
                            if (a[1] <= py) != (b[1] <= py) {
                                let t = (py - a[1]) / (b[1] - a[1]);
                                if a[0] + t * (b[0] - a[0]) > px {
                                    wn += if b[1] > a[1] { 1 } else { -1 };
                                }
                            }
                        }
                        if match rule {
                            FillRule::NonZero => wn != 0,
                            FillRule::EvenOdd => wn % 2 != 0,
                        } {
                            inside += 1;
                        }
                    }
                }
                out[y * w + x] = inside as f64 / (n * n) as f64;
            }
        }
        out
    }

    #[test]
    fn rectangles_cover_their_exact_area() {
        let m = Path::rect(1.25, 2.5, 3.5, 1.75).fill(FillRule::NonZero, 10, 10, &Limits::DEFAULT).unwrap();
        assert!((total(&m) - 3.5 * 1.75).abs() < 0.02, "{}", total(&m));
        assert_eq!(m.at(2, 3), 255);
        assert_eq!(m.at(1, 3), 191); // 0.75 of the pixel
        assert_eq!(m.at(2, 2), 128); // 0.5
        assert_eq!(m.at(1, 2), 96); // 0.75 × 0.5
    }

    #[test]
    fn discs_cover_pi_r_squared() {
        for r in [0.7, 3.3, 40.0] {
            let m = Path::ellipse(50.3, 50.6, r, r).fill(FillRule::NonZero, 100, 100, &Limits::DEFAULT).unwrap();
            let area = std::f64::consts::PI * r * r;
            assert!((total(&m) - area).abs() < 0.002 * area + 0.05, "r {r}: {} against {area}", total(&m));
        }
    }

    #[test]
    fn coverage_matches_point_sampling() {
        // A self-intersecting star, partly off the mask on the left and top.
        let mut star = Path::new();
        let pts: Vec<[f64; 2]> =
            (0..5).map(|i| (i * 2 % 5) as f64 * std::f64::consts::TAU / 5.0).map(|a| [12.0 + 13.0 * a.sin(), 11.0 - 13.0 * a.cos()]).collect();
        star.move_to(pts[0][0], pts[0][1]);
        pts[1..].iter().for_each(|p| {
            star.line_to(p[0], p[1]);
        });
        for rule in [FillRule::NonZero, FillRule::EvenOdd] {
            let m = star.fill(rule, 30, 30, &Limits::DEFAULT).unwrap();
            let s = sampled(&star, rule, 30, 30, 64);
            let mut worst = 0f64;
            for y in 0..30 {
                for x in 0..30 {
                    worst = worst.max((m.at(x as isize, y as isize) as f64 / 255.0 - s[y * 30 + x]).abs());
                }
            }
            // Exact away from the crossings; within a pixel of where edges cross, the fold.
            assert!(worst < 0.35, "{rule:?}: {worst}");
            let diff: f64 = (0..900).map(|i| (m.at((i % 30) as isize, (i / 30) as isize) as f64 / 255.0 - s[i]).abs()).sum();
            assert!(diff < 1.5, "{rule:?}: total {diff}");
        }
    }

    #[test]
    fn borders_and_strokes_leave_holes_and_join() {
        let b = Path::border(10.0, 10.0, 40.0, 30.0, 8.0, 3.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        assert_eq!(b.at(30, 25), 0);
        assert_eq!(b.at(30, 11), 255);
        let mut l = Path::new();
        l.move_to(5.0, 5.0).line_to(40.0, 5.0).line_to(40.0, 30.0);
        let s = l.stroke(4.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        // Two bars of 35 × 4 and 25 × 4 sharing a 2 × 2 corner, two half-disc caps of radius 2 and
        // the quarter disc the round join adds outside both bars.
        let area = (35.0 + 25.0) * 4.0 - 4.0 + 5.0 * std::f64::consts::PI;
        assert!((total(&s) - area).abs() < 0.5, "{} against {area}", total(&s));
        assert_eq!(s.at(20, 5), 255);
        assert_eq!(s.at(20, 9), 0);
        // A closed square strokes all four sides, the one closing it included.
        let mut sq = Path::rect(10.0, 10.0, 20.0, 20.0).stroke(2.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        for (x, y) in [(20, 10), (29, 20), (20, 29), (10, 20)] {
            assert_eq!(sq.at(x, y), 255, "side through ({x}, {y})");
        }
        assert_eq!(sq.at(20, 20), 0);
        sq = Path::rounded_rect(10.0, 10.0, 20.0, 20.0, 4.0).stroke(2.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        // The top side closes this one (arcs sit a hair outside the curve, hence not quite 255).
        assert!(sq.at(20, 10) > 240 && sq.at(10, 20) > 240, "{} {}", sq.at(20, 10), sq.at(10, 20));
        // A negative size (the fuzzer's -1e-317) is an empty border, not a panic.
        let n = Path::border(0.0, 0.0, -1e-317, 30.0, 8.0, 3.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        assert_eq!(total(&n), 0.0);
        // A negative width runs left: from x 12 to 2, the corners included.
        for rr in [0.0, 2.0] {
            let r = Path::rounded_rect(12.0, 0.0, -10.0, 5.0, rr).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
            assert_eq!((r.at(0, 2), r.at(7, 2), r.at(13, 2)), (0, 255, 0), "radius {rr}");
        }
    }

    #[test]
    fn curves_stay_within_tolerance() {
        let mut p = Path::new();
        p.move_to(0.0, 0.0).cubic_to(10.0, 40.0, 30.0, -20.0, 40.0, 10.0).quad_to(60.0, 60.0, 0.0, 0.0);
        // Every chord's midpoint against the curve half way along it.
        let cubic = |t: f64| {
            let u = 1.0 - t;
            let (b, c, d) = (3.0 * u * u * t, 3.0 * u * t * t, t * t * t);
            [b * 10.0 + c * 30.0 + d * 40.0, b * 40.0 - c * 20.0 + d * 10.0]
        };
        let pts = &p.contours[0];
        let n = pts.iter().position(|q| *q == [40.0, 10.0]).unwrap();
        for i in 0..n {
            let (m, c) = ([(pts[i][0] + pts[i + 1][0]) / 2.0, (pts[i][1] + pts[i + 1][1]) / 2.0], cubic((i as f64 + 0.5) / n as f64));
            assert!(((m[0] - c[0]).powi(2) + (m[1] - c[1]).powi(2)).sqrt() <= TOLERANCE * 1.01, "segment {i} of {n}");
        }
        let m = p.fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        assert!(m.width > 0 && total(&m) > 100.0);
    }

    #[test]
    fn masks_from_pictures() {
        use dovo_base::pixels::{Format, Picture};
        let p = Picture::from_u8(2, 1, Format::new(Layout::Rgba, 8), vec![255, 255, 255, 128, 255, 0, 0, 255]).unwrap();
        assert_eq!(Mask::from_picture(&p.view(), MaskSource::Alpha).unwrap().data, [128, 255]);
        assert_eq!(Mask::from_picture(&p.view(), MaskSource::Luminance).unwrap().data, [128, 54]);
        let g = Picture::from_u8(1, 1, Format::new(Layout::Gray, 8), vec![9]).unwrap();
        assert_eq!(Mask::from_picture(&g.view(), MaskSource::Alpha).unwrap().data, [255]);
    }

    #[test]
    fn far_and_degenerate_paths_are_safe() {
        let mut p = Path::new();
        p.move_to(-1e12, -5.0).line_to(1e12, 3.0).line_to(5.0, 1e9).close();
        assert!(p.fill(FillRule::NonZero, 50, 50, &Limits::DEFAULT).is_ok());
        let mut q = Path::new();
        q.move_to(f64::NAN, 0.0).line_to(1.0, 1.0).line_to(0.0, 1.0);
        assert!(q.fill(FillRule::NonZero, 50, 50, &Limits::DEFAULT).is_err());
        assert_eq!(Path::new().fill(FillRule::EvenOdd, 50, 50, &Limits::DEFAULT).unwrap().width, 0);
    }

    #[test]
    fn bands_of_a_moved_path_are_the_whole_fill() {
        let disc = Path::ellipse(20.3, 14.7, 11.0, 8.5);
        let whole = disc.fill(FillRule::NonZero, 40, 30, &Limits::DEFAULT).unwrap();
        for y0 in [0usize, 7, 13, 25] {
            let band = disc.transformed([1.0, 0.0, 0.0, 0.0, 1.0, -(y0 as f64)]).fill(FillRule::NonZero, 40, 5, &Limits::DEFAULT).unwrap();
            for y in 0..5 {
                for x in 0..40 {
                    assert_eq!(band.at(x, y), whole.at(x, y + y0 as isize), "{x},{} ", y + y0 as isize);
                }
            }
        }
        let half = disc.transformed([0.5, 0.0, 0.0, 0.0, 0.5, 0.0]).bounds().unwrap();
        let full = disc.bounds().unwrap();
        assert!(half.iter().zip(full).all(|(h, f)| (h - f / 2.0).abs() < 1e-12));
    }
}
