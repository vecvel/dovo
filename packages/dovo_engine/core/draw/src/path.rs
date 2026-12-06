//! Paths: contours of lines and quadratic and cubic Bézier curves (PDF's path construction,
//! ISO 32000-2 §8.5.2), the shapes built from them, and their flattening into polylines.
//!
//! Curves are kept as curves, so a path drawn under any transform is flattened in device space,
//! where the tolerance is measured. Arcs are the exception: they are made of points on the curve
//! when they are added (within a twentieth of a unit), set slightly outside it so each chord cuts
//! off as much area as it adds.

use dovo_base::outline::OutlineSink;

use crate::geom::{Point, Transform};

/// Largest distance from the true curve a flattened one may stray, in device pixels, and the
/// tolerance arcs are built with, in the path's units.
pub const TOLERANCE: f64 = 0.05;

/// Coordinates beyond this are pulled in to it after a transform: far outside any picture, and
/// small enough that differences of two stay finite.
const FAR: f64 = 1e12;

/// One step of a path.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
    /// Starts a contour (one point).
    Move,
    /// A straight segment (one point).
    Line,
    /// A quadratic Bézier (control point, end).
    Quad,
    /// A cubic Bézier (two control points, end).
    Cubic,
    /// A straight segment back to the contour's start, which closes it (no point).
    Close,
}

impl Verb {
    /// Points the verb takes.
    pub const fn points(self) -> usize {
        match self {
            Verb::Move | Verb::Line => 1,
            Verb::Quad => 2,
            Verb::Cubic => 3,
            Verb::Close => 0,
        }
    }
}

/// A path: contours of lines and curves.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Path {
    verbs: Vec<Verb>,
    points: Vec<Point>,
    /// Where the last contour's start is in `points`.
    last_move: usize,
}

impl Path {
    pub fn new() -> Path {
        Path::default()
    }

    /// The path's steps and their points, in order.
    pub fn verbs(&self) -> &[Verb] {
        &self.verbs
    }

    pub fn is_empty(&self) -> bool {
        self.verbs.is_empty()
    }

    /// Starts a contour at `(x, y)`.
    pub fn move_to(&mut self, x: f64, y: f64) -> &mut Path {
        self.last_move = self.points.len();
        self.verbs.push(Verb::Move);
        self.points.push(Point::new(x, y));
        self
    }

    /// A drawing step needs a contour: without one it starts at the origin, and after a close
    /// it starts again where the closed one started.
    fn open(&mut self) {
        match self.verbs.last() {
            None => {
                self.move_to(0.0, 0.0);
            }
            Some(Verb::Close) => {
                let start = self.points[self.last_move];
                self.move_to(start.x, start.y);
            }
            _ => {}
        }
    }

    /// The current point (the origin on an empty path).
    pub fn current(&self) -> Point {
        match self.verbs.last() {
            None => Point::default(),
            Some(Verb::Close) => self.points[self.last_move],
            _ => self.points[self.points.len() - 1],
        }
    }

    pub fn line_to(&mut self, x: f64, y: f64) -> &mut Path {
        self.open();
        self.verbs.push(Verb::Line);
        self.points.push(Point::new(x, y));
        self
    }

    /// A quadratic Bézier to `(x, y)` with control point `(cx, cy)`.
    pub fn quad_to(&mut self, cx: f64, cy: f64, x: f64, y: f64) -> &mut Path {
        self.open();
        self.verbs.push(Verb::Quad);
        self.points.extend([Point::new(cx, cy), Point::new(x, y)]);
        self
    }

    /// A cubic Bézier to `(x, y)` with control points `(c1x, c1y)` and `(c2x, c2y)`.
    pub fn cubic_to(&mut self, c1x: f64, c1y: f64, c2x: f64, c2y: f64, x: f64, y: f64) -> &mut Path {
        self.open();
        self.verbs.push(Verb::Cubic);
        self.points.extend([Point::new(c1x, c1y), Point::new(c2x, c2y), Point::new(x, y)]);
        self
    }

    /// Closes the contour with a line back to its start, so a stroke draws that side and joins
    /// there; the next step starts from that point. A closed contour of one point is a dot to a
    /// stroke with round caps.
    pub fn close(&mut self) -> &mut Path {
        if matches!(self.verbs.last(), Some(Verb::Move | Verb::Line | Verb::Quad | Verb::Cubic)) {
            self.verbs.push(Verb::Close);
        }
        self
    }

    /// An elliptical arc around `(cx, cy)` from angle `a0` to `a1` (radians, clockwise on screen
    /// for increasing angles), joined to the current point by a line (or starting a contour on an
    /// empty path). Built of points within [`TOLERANCE`] units of the curve.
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
        if self.verbs.is_empty() {
            self.move_to(start[0], start[1]);
        } else {
            self.line_to(start[0], start[1]);
        }
        for i in 1..=n {
            let a = a0 + (a1 - a0) * i as f64 / n as f64;
            self.verbs.push(Verb::Line);
            self.points.push(Point::new(cx + rx * a.cos(), cy + ry * a.sin()));
        }
        self
    }

    /// Appends another path's contours.
    pub fn extend(&mut self, other: &Path) -> &mut Path {
        if !other.verbs.is_empty() {
            self.last_move = self.points.len() + other.last_move;
        }
        self.verbs.extend_from_slice(&other.verbs);
        self.points.extend_from_slice(&other.points);
        self
    }

    /// Whether every point is finite.
    pub fn is_finite(&self) -> bool {
        self.points.iter().all(|p| p.is_finite())
    }

    /// Points the path holds (curves count their control points).
    pub fn points(&self) -> usize {
        self.points.len()
    }

    /// The path through an affine map.
    pub fn transformed(&self, t: &Transform) -> Path {
        Path { verbs: self.verbs.clone(), points: self.points.iter().map(|&p| t.apply(p)).collect(), last_move: self.last_move }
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
        // min and max, not clamp: a NaN side makes a non-finite path, refused when drawn.
        let r = r.max(0.0).min(w.min(h) / 2.0);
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
        let width = width.max(0.0).min(w.min(h) / 2.0);
        let mut p = Path::rounded_rect(x, y, w, h, radius);
        let inner = Path::rounded_rect(x + width, y + width, w - 2.0 * width, h - 2.0 * width, (radius - width).max(0.0));
        p.extend(&inner.reversed());
        p
    }

    /// The path with every contour's direction reversed (a closed contour keeps its start).
    pub fn reversed(&self) -> Path {
        let mut out = Path::new();
        for c in self.contours() {
            let ends: Vec<Point> = std::iter::once(c.start).chain(c.segments.iter().map(|s| *s.1.last().expect("a segment's end"))).collect();
            // A closed contour starts where it did and runs the other way round, the implied
            // closing line first; an open one starts at its end.
            let first = if c.closed { c.start } else { *ends.last().expect("a start") };
            out.move_to(first.x, first.y);
            if c.closed && !c.segments.is_empty() {
                out.verbs.push(Verb::Line);
                out.points.push(*ends.last().expect("a start"));
            }
            for (i, &(v, pts)) in c.segments.iter().enumerate().rev() {
                // The close reaches the start by itself.
                if c.closed && i == 0 && v == Verb::Line {
                    break;
                }
                out.verbs.push(v);
                out.points.extend(pts[..pts.len() - 1].iter().rev());
                out.points.push(ends[i]);
            }
            if c.closed {
                out.verbs.push(Verb::Close);
            }
        }
        out
    }

    /// The contours: each start, its segments (verb and points) and whether a close ends it.
    fn contours(&self) -> Vec<Contour<'_>> {
        let mut out: Vec<Contour<'_>> = Vec::new();
        let mut at = 0;
        for &v in &self.verbs {
            let pts = &self.points[at..at + v.points()];
            at += v.points();
            match v {
                Verb::Move => out.push(Contour { start: pts[0], segments: Vec::new(), closed: false }),
                Verb::Close => {
                    if let Some(c) = out.last_mut() {
                        c.closed = true;
                    }
                }
                // Every contour starts with a move (the steps add one).
                _ => {
                    if let Some(c) = out.last_mut() {
                        c.segments.push((v, pts));
                    }
                }
            }
        }
        out
    }

    /// Bounds `(x0, y0, x1, y1)` of every point of the contours that draw something (curves'
    /// control points included, so the path lies within), or None.
    pub fn bounds(&self) -> Option<[f64; 4]> {
        let mut b: Option<[f64; 4]> = None;
        let mut at = 0;
        let mut pending: Option<Point> = None;
        for &v in &self.verbs {
            let n = v.points();
            let pts = &self.points[at..at + n];
            at += n;
            match v {
                Verb::Move => pending = Some(pts[0]),
                Verb::Close => {}
                _ => {
                    for p in pending.take().iter().chain(pts) {
                        b = Some(match b {
                            None => [p.x, p.y, p.x, p.y],
                            Some(b) => [b[0].min(p.x), b[1].min(p.y), b[2].max(p.x), b[3].max(p.y)],
                        });
                    }
                }
            }
        }
        b
    }

    /// The contours as polylines through `t`, flattened within `tolerance` in the mapped space.
    pub fn flatten(&self, t: &Transform, tolerance: f64) -> Flat {
        let mut flat = Flat::default();
        self.flatten_into(t, tolerance, &mut flat);
        flat
    }

    /// As [`Path::flatten`], into a reused `flat`.
    pub fn flatten_into(&self, t: &Transform, tolerance: f64, flat: &mut Flat) {
        flat.clear();
        let map = |p: Point| {
            let q = if t.is_translation() && t.e == 0.0 && t.f == 0.0 { p } else { t.apply(p) };
            Point::new(q.x.clamp(-FAR, FAR), q.y.clamp(-FAR, FAR))
        };
        let mut at = 0;
        let mut current = Point::default();
        for &v in &self.verbs {
            let n = v.points();
            let pts = &self.points[at..at + n];
            at += n;
            match v {
                Verb::Move => {
                    current = map(pts[0]);
                    flat.start(current);
                }
                Verb::Line => {
                    flat.ensure_started(current);
                    current = map(pts[0]);
                    flat.push(current, false);
                }
                Verb::Quad => {
                    flat.ensure_started(current);
                    let (c, p) = (map(pts[0]), map(pts[1]));
                    quad(current, c, p, tolerance, |q, end| flat.push(q, !end));
                    current = p;
                }
                Verb::Cubic => {
                    flat.ensure_started(current);
                    let (c1, c2, p) = (map(pts[0]), map(pts[1]), map(pts[2]));
                    cubic(current, c1, c2, p, tolerance, |q, end| flat.push(q, !end));
                    current = p;
                }
                Verb::Close => {
                    current = flat.close();
                }
            }
        }
        flat.finish();
    }
}

/// Glyph outlines (or any outline) arrive as path steps.
impl OutlineSink for Path {
    fn move_to(&mut self, x: f32, y: f32) {
        Path::move_to(self, x as f64, y as f64);
    }

    fn line_to(&mut self, x: f32, y: f32) {
        Path::line_to(self, x as f64, y as f64);
    }

    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        Path::quad_to(self, x1 as f64, y1 as f64, x as f64, y as f64);
    }

    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        Path::cubic_to(self, x1 as f64, y1 as f64, x2 as f64, y2 as f64, x as f64, y as f64);
    }

    fn close(&mut self) {
        Path::close(self);
    }
}

/// Segments for a curve straying `dev` from its chord.
fn segments(dev: f64, tolerance: f64) -> usize {
    if dev.is_finite() { (dev / tolerance).sqrt().ceil().clamp(1.0, 1024.0) as usize } else { 1 }
}

/// A quadratic from `p0` flattened: the points after `p0`, and whether each is the end.
fn quad(p0: Point, c: Point, p: Point, tolerance: f64, mut out: impl FnMut(Point, bool)) {
    // A quadratic's distance from its chord is at most a quarter of the control point's.
    let dev = ((p0.x - 2.0 * c.x + p.x).powi(2) + (p0.y - 2.0 * c.y + p.y).powi(2)).sqrt() / 4.0;
    let n = segments(dev, tolerance);
    for i in 1..=n {
        let t = i as f64 / n as f64;
        let u = 1.0 - t;
        out(Point::new(u * u * p0.x + 2.0 * u * t * c.x + t * t * p.x, u * u * p0.y + 2.0 * u * t * c.y + t * t * p.y), i == n);
    }
}

/// A cubic from `p0` flattened: the points after `p0`, and whether each is the end.
fn cubic(p0: Point, c1: Point, c2: Point, p: Point, tolerance: f64, mut out: impl FnMut(Point, bool)) {
    // Bound on the distance from the chord: 3/4 of the larger second difference.
    let d1 = ((p0.x - 2.0 * c1.x + c2.x).powi(2) + (p0.y - 2.0 * c1.y + c2.y).powi(2)).sqrt();
    let d2 = ((c1.x - 2.0 * c2.x + p.x).powi(2) + (c1.y - 2.0 * c2.y + p.y).powi(2)).sqrt();
    let n = segments(0.75 * d1.max(d2), tolerance);
    for i in 1..=n {
        let t = i as f64 / n as f64;
        let u = 1.0 - t;
        let (a, b, c, d) = (u * u * u, 3.0 * u * u * t, 3.0 * u * t * t, t * t * t);
        out(Point::new(a * p0.x + b * c1.x + c * c2.x + d * p.x, a * p0.y + b * c1.y + c * c2.y + d * p.y), i == n);
    }
}

/// One contour of a path.
struct Contour<'a> {
    start: Point,
    segments: Vec<(Verb, &'a [Point])>,
    closed: bool,
}

/// The rectangle with a negative width or height turned into its positive twin.
fn upright(x: f64, y: f64, w: f64, h: f64) -> (f64, f64, f64, f64) {
    let (x, w) = if w < 0.0 { (x + w, -w) } else { (x, w) };
    let (y, h) = if h < 0.0 { (y + h, -h) } else { (y, h) };
    (x, y, w, h)
}

/// A path flattened: polylines, each open or closed.
#[derive(Clone, Debug, Default)]
pub struct Flat {
    pub points: Vec<Point>,
    /// For each point, whether it lies inside a flattened curve (not at a segment's end): a
    /// stroke joins there round, following the curve.
    pub smooth: Vec<bool>,
    /// Each polyline's first point and point count, and whether a close ended it.
    pub contours: Vec<(usize, usize, bool)>,
    open: Option<usize>,
}

impl Flat {
    fn clear(&mut self) {
        self.points.clear();
        self.smooth.clear();
        self.contours.clear();
        self.open = None;
    }

    fn start(&mut self, p: Point) {
        self.end(false);
        self.open = Some(self.points.len());
        self.points.push(p);
        self.smooth.push(false);
    }

    fn ensure_started(&mut self, p: Point) {
        if self.open.is_none() {
            self.start(p);
        }
    }

    fn push(&mut self, p: Point, smooth: bool) {
        self.points.push(p);
        self.smooth.push(smooth);
    }

    /// Ends the open polyline as closed; its start is the current point after.
    fn close(&mut self) -> Point {
        let start = self.open.map_or(Point::default(), |s| self.points[s]);
        self.end(true);
        start
    }

    fn end(&mut self, closed: bool) {
        if let Some(s) = self.open.take() {
            self.contours.push((s, self.points.len() - s, closed));
        }
    }

    fn finish(&mut self) {
        self.end(false);
    }

    /// Each polyline's points and whether it is closed.
    pub fn polylines(&self) -> impl Iterator<Item = (&[Point], bool)> + '_ {
        self.contours.iter().map(|&(s, n, c)| (&self.points[s..s + n], c))
    }

    /// Each polyline's points, which of them are inside curves, and whether it is closed.
    pub fn polylines_smooth(&self) -> impl Iterator<Item = (&[Point], &[bool], bool)> + '_ {
        self.contours.iter().map(|&(s, n, c)| (&self.points[s..s + n], &self.smooth[s..s + n], c))
    }

    /// Bounds `(x0, y0, x1, y1)` of the polylines of two or more points, or None.
    pub fn bounds(&self) -> Option<[f64; 4]> {
        let mut b: Option<[f64; 4]> = None;
        for (pts, _) in self.polylines().filter(|(p, _)| p.len() > 1) {
            for p in pts {
                b = Some(match b {
                    None => [p.x, p.y, p.x, p.y],
                    Some(b) => [b[0].min(p.x), b[1].min(p.y), b[2].max(p.x), b[3].max(p.y)],
                });
            }
        }
        b
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn polylines(p: &Path) -> Vec<(Vec<Point>, bool)> {
        p.flatten(&Transform::IDENTITY, TOLERANCE).polylines().map(|(q, c)| (q.to_vec(), c)).collect()
    }

    #[test]
    fn steps_without_a_contour_start_one() {
        let mut p = Path::new();
        p.line_to(3.0, 4.0);
        assert_eq!(polylines(&p), vec![(vec![Point::new(0.0, 0.0), Point::new(3.0, 4.0)], false)]);
        // After a close the next line starts where the closed contour started.
        let mut q = Path::new();
        q.move_to(1.0, 1.0).line_to(5.0, 1.0).line_to(5.0, 5.0).close().line_to(0.0, 9.0);
        let lines = polylines(&q);
        assert_eq!(lines.len(), 2);
        assert!(lines[0].1 && !lines[1].1);
        assert_eq!(lines[1].0, vec![Point::new(1.0, 1.0), Point::new(0.0, 9.0)]);
        assert_eq!(q.current(), Point::new(0.0, 9.0));
        // A second close changes nothing.
        let mut r = Path::new();
        r.move_to(2.0, 2.0).close().close();
        assert_eq!(r.verbs(), &[Verb::Move, Verb::Close]);
        assert_eq!(polylines(&r), vec![(vec![Point::new(2.0, 2.0)], true)]);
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
        let lines = polylines(&p);
        let pts = &lines[0].0;
        let n = pts.iter().position(|q| *q == Point::new(40.0, 10.0)).unwrap();
        for i in 0..n {
            let (m, c) = ([(pts[i].x + pts[i + 1].x) / 2.0, (pts[i].y + pts[i + 1].y) / 2.0], cubic((i as f64 + 0.5) / n as f64));
            assert!(((m[0] - c[0]).powi(2) + (m[1] - c[1]).powi(2)).sqrt() <= TOLERANCE * 1.01, "segment {i} of {n}");
        }
        // Under a transform the tolerance holds in the mapped space: 10 times as many pixels, about
        // √10 times the segments.
        let big = p.flatten(&Transform::scale(10.0, 10.0), TOLERANCE);
        let k = big.points.len() as f64 / pts.len() as f64;
        assert!(k > 2.5 && k < 3.8, "{k}");
    }

    #[test]
    fn reversal_runs_each_contour_back() {
        let mut p = Path::new();
        p.move_to(0.0, 0.0).line_to(10.0, 0.0).quad_to(10.0, 10.0, 0.0, 10.0).close().move_to(20.0, 0.0).cubic_to(21.0, 5.0, 25.0, 5.0, 30.0, 0.0);
        let r = p.reversed();
        // The closing line first, then the curve back; the first line back to the start is the
        // close's.
        assert_eq!(r.verbs(), &[Verb::Move, Verb::Line, Verb::Quad, Verb::Close, Verb::Move, Verb::Cubic]);
        let want = [
            Point::new(0.0, 0.0),
            Point::new(0.0, 10.0),
            Point::new(10.0, 10.0),
            Point::new(10.0, 0.0),
            Point::new(30.0, 0.0),
            Point::new(25.0, 5.0),
            Point::new(21.0, 5.0),
            Point::new(20.0, 0.0),
        ];
        assert_eq!(r.points, want);
        assert_eq!(r.reversed(), p);
        // A closed polygon: same start, the other way round.
        let tri = {
            let mut t = Path::new();
            t.move_to(0.0, 0.0).line_to(4.0, 0.0).line_to(0.0, 3.0).close();
            t
        };
        assert_eq!(polylines(&tri.reversed())[0].0, vec![Point::new(0.0, 0.0), Point::new(0.0, 3.0), Point::new(4.0, 0.0)]);
    }

    #[test]
    fn shapes_with_sides_not_a_number_build_non_finite_paths() {
        // Found by fuzzing: a NaN side made the corner clamp's bounds NaN, which panics.
        assert!(!Path::rounded_rect(0.0, 0.0, f64::NAN, f64::NAN, 4.0).is_finite());
        assert!(!Path::border(0.0, 0.0, f64::NAN, f64::NAN, 4.0, 2.0).is_finite());
    }

    #[test]
    fn bounds_and_transforms() {
        let disc = Path::ellipse(20.3, 14.7, 11.0, 8.5);
        let half = disc.transformed(&Transform::scale(0.5, 0.5)).bounds().unwrap();
        let full = disc.bounds().unwrap();
        assert!(half.iter().zip(full).all(|(h, f)| (h - f / 2.0).abs() < 1e-12));
        let mut lone = Path::new();
        lone.move_to(100.0, 100.0).move_to(1.0, 2.0).line_to(3.0, 4.0);
        assert_eq!(lone.bounds(), Some([1.0, 2.0, 3.0, 4.0]));
        // Far points are pulled in once mapped.
        let mut far = Path::new();
        far.move_to(-1e300, 0.0).line_to(1e300, 1.0);
        let f = far.flatten(&Transform::IDENTITY, TOLERANCE);
        assert_eq!(f.points[0].x, -FAR);
    }

    #[test]
    fn outlines_feed_paths() {
        fn glyph(sink: &mut dyn OutlineSink) {
            sink.move_to(0.0, 0.0);
            sink.line_to(10.0, 0.0);
            sink.quad_to(10.0, 10.0, 0.0, 10.0);
            sink.close();
        }
        let mut p = Path::new();
        glyph(&mut p);
        assert_eq!(p.verbs(), &[Verb::Move, Verb::Line, Verb::Quad, Verb::Close]);
    }
}
