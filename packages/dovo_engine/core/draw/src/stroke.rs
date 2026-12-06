//! Strokes turned into outlines to fill (ISO 32000-2 §8.5.3.2 and §8.4.3: line width, caps,
//! joins, miter limit and dash patterns).
//!
//! A stroke is worked out in user space, where the pen is round, and its outline mapped to the
//! device, so a stretched transform gives the elliptical pen PDF asks for. Curves are flattened
//! first, finely enough that the flattened line strays no more than the tolerance once mapped,
//! and the joins inside a curve are round, so the outline follows the curve's true offset. Each
//! contour's outline runs along one side, round the end cap, back along the other side and round
//! the start cap (a closed contour gives one loop each side); at a join's inner side the outline
//! passes through the joint itself, so short segments under a wide pen still come out whole.
//! Filled with the nonzero rule, the overlaps count once.

use std::ops::{Add, Sub};

use crate::geom::{Point, Transform};
use crate::path::{Path, TOLERANCE};

/// The shape at the ends of open contours and dashes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Cap {
    /// Squared off at the end.
    #[default]
    Butt,
    /// A half disc beyond the end.
    Round,
    /// Squared off half the width beyond the end.
    Square,
}

/// The shape where two segments meet.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Join {
    /// The outer edges extended until they meet, or a bevel beyond the miter limit.
    #[default]
    Miter,
    /// A disc around the joint.
    Round,
    /// The outer corners cut straight across.
    Bevel,
}

/// A dash pattern: lengths on and off in turn (an odd count repeats), started `phase` into it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Dash {
    pub array: Vec<f64>,
    pub phase: f64,
}

/// How a path is stroked. Lengths are in user space.
#[derive(Clone, Debug, PartialEq)]
pub struct Stroke {
    /// Line width; 0 is a hairline one device pixel wide.
    pub width: f64,
    pub cap: Cap,
    pub join: Join,
    /// The longest a miter may be, as a multiple of the width (PDF's default 10).
    pub miter_limit: f64,
    pub dash: Option<Dash>,
}

impl Default for Stroke {
    /// PDF's initial stroke: width 1, butt caps, miter joins, miter limit 10, solid.
    fn default() -> Stroke {
        Stroke { width: 1.0, cap: Cap::Butt, join: Join::Miter, miter_limit: 10.0, dash: None }
    }
}

/// Dashes a single stroke may make before the pattern is taken as solid (finer than any device
/// shows it, and a bound on the work).
const MAX_DASHES: f64 = 1_000_000.0;

/// A point of a polyline to stroke, and whether it lies inside a curve (joined round there).
#[derive(Clone, Copy, Debug, PartialEq)]
struct Vertex {
    p: Point,
    smooth: bool,
}

/// A polyline to stroke: its vertices (none without a direction from the one before), whether
/// it is closed, and when open the path's direction at its two ends (a dash of no length has
/// only that).
struct Piece {
    points: Vec<Vertex>,
    closed: bool,
    ends: Option<(Point, Point)>,
}

impl Stroke {
    /// A solid stroke `width` wide with round caps and joins.
    pub fn round(width: f64) -> Stroke {
        Stroke { width, cap: Cap::Round, join: Join::Round, ..Stroke::default() }
    }

    /// How far (device pixels) the outline under `t` can reach from the path: half the width,
    /// as far as the miter limit allows at miter joins, a half diagonal at square caps, a little
    /// more for the points set outside round parts.
    pub fn reach(&self, t: &Transform) -> f64 {
        let hw = if self.width == 0.0 { 0.5 } else { self.width.abs() / 2.0 * t.max_scale() };
        let miter = if self.join == Join::Miter { self.miter_limit.max(1.0) } else { 1.0 };
        let r = hw * miter.max(std::f64::consts::SQRT_2) * 1.1;
        if r.is_nan() { f64::INFINITY } else { r }
    }

    /// The outline of `path` stroked in user space and mapped by `t` to the device, flattened
    /// within `tolerance` device pixels: a path of lines in device space to fill with the
    /// nonzero rule.
    pub fn outline(&self, path: &Path, t: &Transform, tolerance: f64) -> Path {
        self.outline_within(path, t, tolerance, None)
    }

    /// [`Stroke::outline`], leaving out dashes and contours that surely miss the device box
    /// `view` (x0, y0, x1, y1): a long dashed path across a small page outlines only what shows.
    pub fn outline_within(&self, path: &Path, t: &Transform, tolerance: f64, view: Option<[f64; 4]>) -> Path {
        let mut out = Path::new();
        let scale = t.max_scale();
        let width = self.width.abs();
        if !(scale > 0.0 && scale.is_finite() && width.is_finite() && tolerance > 0.0) || !path.is_finite() {
            return out;
        }
        let user_tolerance = tolerance / scale;
        let flat = path.flatten(&Transform::IDENTITY, user_tolerance);
        let mut pieces = Vec::new();
        let dash = self.dash.as_ref().and_then(|d| Pattern::new(d, &flat));
        for (pts, smooth, closed) in flat.polylines_smooth() {
            let points = clean(pts.iter().zip(smooth).map(|(&p, &smooth)| Vertex { p, smooth }), closed);
            // A lone point drawn by a move only is nothing; a closed one, or one of segments of
            // no length, is a degenerate contour.
            if points.len() == 1 && !closed && pts.len() == 1 {
                continue;
            }
            match &dash {
                Some(d) => d.apply(&points, closed, &mut pieces),
                None => {
                    let ends = (!closed && points.len() > 1).then(|| contour_ends(&points));
                    pieces.push(Piece { points, closed, ends });
                }
            }
        }
        let hairline = width == 0.0;
        let (hw, tol) = if hairline { (0.5, tolerance) } else { (width / 2.0, user_tolerance) };
        let mut pen = Pen { hw, tol, join: self.join, cap: self.cap, miter_limit: self.miter_limit, out: Vec::new() };
        let reach = self.reach(t) + 1.0;
        let misses = |piece: &Piece| {
            let Some(v) = view else { return false };
            let (mut lo, mut hi) = (Point::new(f64::MAX, f64::MAX), Point::new(f64::MIN, f64::MIN));
            for p in piece.points.iter().map(|v| t.apply(v.p)) {
                (lo.x, lo.y, hi.x, hi.y) = (lo.x.min(p.x), lo.y.min(p.y), hi.x.max(p.x), hi.y.max(p.y));
            }
            hi.x + reach < v[0] || hi.y + reach < v[1] || lo.x - reach > v[2] || lo.y - reach > v[3]
        };
        for mut piece in pieces {
            if misses(&piece) {
                continue;
            }
            if hairline {
                // A hairline is one device pixel whatever the transform: the pen works on the
                // device.
                piece.points = clean(piece.points.iter().map(|v| Vertex { p: t.apply(v.p), smooth: v.smooth }), piece.closed);
                let device = |d: Point| unit(t.apply_vector(d)).unwrap_or(d);
                piece.ends = piece.ends.map(|(a, b)| (device(a), device(b)));
            }
            pen.stroke(&piece);
            let map = |p: Point| if hairline { p } else { t.apply(p) };
            for contour in pen.out.drain(..) {
                let mut it = contour.into_iter().map(map);
                let Some(first) = it.next() else { continue };
                out.move_to(first.x, first.y);
                for p in it {
                    out.line_to(p.x, p.y);
                }
                out.close();
            }
        }
        out
    }
}

/// The unit vector along `v`, or None when it has none (no length, or too little to divide by).
fn unit(v: Point) -> Option<Point> {
    let l = v.length();
    let u = v.scale(1.0 / l);
    (l > 0.0 && u.is_finite()).then_some(u)
}

/// The vertices without any that has no direction from the one before (and, closed, without a
/// last one that has none to the first). A corner dropped onto a smooth vertex keeps it a corner.
fn clean(points: impl Iterator<Item = Vertex>, closed: bool) -> Vec<Vertex> {
    let mut out: Vec<Vertex> = Vec::new();
    for v in points {
        match out.last_mut() {
            Some(last) if unit(v.p.sub(last.p)).is_none() => last.smooth &= v.smooth,
            _ => out.push(v),
        }
    }
    while closed && out.len() > 1 && unit(out[0].p.sub(out[out.len() - 1].p)).is_none() {
        let last = out.pop().expect("more than one");
        out[0].smooth &= last.smooth;
    }
    out
}

/// A valid dash pattern ready to walk.
struct Pattern {
    array: Vec<f64>,
    /// Where the pattern starts: the entry, what is left of it, and whether it is a dash.
    start: (usize, f64, bool),
}

impl Pattern {
    /// The pattern for a dash setting, or None for a solid line (no entries, a negative or
    /// non-finite one, all zero, or more dashes than any device shows).
    fn new(d: &Dash, flat: &crate::path::Flat) -> Option<Pattern> {
        let a = &d.array;
        if a.is_empty() || a.iter().any(|v| !(v.is_finite() && *v >= 0.0)) || !d.phase.is_finite() {
            return None;
        }
        let sum: f64 = a.iter().sum();
        if sum <= 0.0 {
            return None;
        }
        // An odd count repeats with on and off swapped, so the whole cycle is twice as long.
        let cycle = if a.len() % 2 == 1 { 2.0 * sum } else { sum };
        let length: f64 = flat
            .polylines()
            .map(|(p, closed)| p.windows(2).map(|w| w[1].sub(w[0]).length()).sum::<f64>() + if closed && p.len() > 1 { p[p.len() - 1].sub(p[0]).length() } else { 0.0 })
            .sum();
        if length / cycle * a.len() as f64 > MAX_DASHES {
            return None;
        }
        let mut phase = d.phase % cycle;
        if phase < 0.0 {
            phase += cycle;
        }
        let (mut i, mut on) = (0, true);
        while phase >= a[i] && phase > 0.0 {
            phase -= a[i];
            i = (i + 1) % a.len();
            on = !on;
        }
        Some(Pattern { array: a.clone(), start: (i, a[i] - phase, on) })
    }

    /// The dashes along one polyline (each contour starts the pattern afresh).
    fn apply(&self, points: &[Vertex], closed: bool, out: &mut Vec<Piece>) {
        let first_out = out.len();
        let (mut i, mut left, mut on) = self.start;
        let mut piece: Vec<Vertex> = Vec::new();
        if on {
            piece.push(Vertex { smooth: false, ..points[0] });
        }
        let n = points.len();
        let segments = if closed { n } else { n - 1 };
        // The path's direction where the open dash starts, and at the last chord's end.
        let mut start: Option<Point> = None;
        let mut last = Point::default();
        let starts_on = on;
        for s in 0..segments {
            let (a, b) = (points[s].p, points[(s + 1) % n]);
            let v = b.p.sub(a);
            let Some(d) = unit(v) else { continue };
            // Dashes are measured along the curve, not its chords (ISO 32000-2 §8.4.3.6), so a
            // dashed curve keeps its pattern however finely it is flattened; their ends are
            // square to the curve.
            let theta = chord_turn(points, closed, s);
            let chord = v.length();
            let len = chord * arc_ratio(theta);
            last = tangent(d, theta, 1.0);
            if on && start.is_none() {
                start = Some(tangent(d, theta, 0.0));
            }
            let mut t = 0.0;
            while left <= len - t {
                // A dash starts or ends here.
                t += left;
                let p = Vertex { p: if t >= len { b.p } else { a.add(d.scale(t * chord / len)) }, smooth: false };
                piece.push(p);
                let here = tangent(d, theta, (t / len).min(1.0));
                if on {
                    let ends = (start.take().unwrap_or(here), here);
                    out.push(Piece { points: std::mem::take(&mut piece), closed: false, ends: Some(ends) });
                } else {
                    start = Some(here);
                }
                on = !on;
                i = (i + 1) % self.array.len();
                left = self.array[i];
            }
            left -= len - t;
            if on {
                piece.push(b);
            }
        }
        if on && !piece.is_empty() {
            // Along a closed contour, a dash running over its start continues the first one.
            let mut end = last;
            if closed && starts_on && out.len() > first_out {
                let first = out.remove(first_out);
                piece.extend(first.points.into_iter().skip(1));
                end = first.ends.map_or(end, |e| e.1);
            }
            out.push(Piece { points: piece, closed: false, ends: Some((start.unwrap_or(end), end)) });
        }
        for p in &mut out[first_out..] {
            p.points = clean(p.points.drain(..), false);
        }
    }
}

/// How far the curve under segment `s` (from vertex `s`) turns, signed (0 for a line). A curve is
/// cut into chords of even turn, so the turn at a chord's ends inside the curve is the arc that
/// chord spans.
fn chord_turn(points: &[Vertex], closed: bool, s: usize) -> f64 {
    let n = points.len();
    let turn = |i: usize| {
        if !points[i].smooth || (!closed && (i == 0 || i == n - 1)) {
            return None;
        }
        let (u, v) = (points[i].p.sub(points[(i + n - 1) % n].p), points[(i + 1) % n].p.sub(points[i].p));
        Some(u.cross(v).atan2(u.dot(v)))
    };
    match (turn(s), turn((s + 1) % n)) {
        (Some(a), Some(b)) => (a + b) / 2.0,
        (Some(a), None) | (None, Some(a)) => a,
        (None, None) => 0.0,
    }
}

/// How much longer than its chord an arc turning by `theta` is: (θ/2)/sin(θ/2).
fn arc_ratio(theta: f64) -> f64 {
    let half = theta.abs() / 2.0;
    if half > 1e-6 && half < std::f64::consts::FRAC_PI_2 { half / half.sin() } else { 1.0 }
}

/// The curve's direction `f` (0 to 1) along a chord heading `d` whose arc turns by `theta`: the
/// chord's direction is the arc's at its middle.
fn tangent(d: Point, theta: f64, f: f64) -> Point {
    let (s, c) = (theta * (f - 0.5)).sin_cos();
    Point::new(d.x * c - d.y * s, d.x * s + d.y * c)
}

/// The path's direction at an open polyline's first and last points (of two or more).
fn contour_ends(points: &[Vertex]) -> (Point, Point) {
    let n = points.len();
    let dir = |s: usize| unit(points[s + 1].p.sub(points[s].p)).unwrap_or(Point::new(1.0, 0.0));
    (tangent(dir(0), chord_turn(points, false, 0), 0.0), tangent(dir(n - 2), chord_turn(points, false, n - 2), 1.0))
}

/// Builds outline contours for pieces with one pen.
struct Pen {
    hw: f64,
    tol: f64,
    join: Join,
    cap: Cap,
    miter_limit: f64,
    out: Vec<Vec<Point>>,
}

impl Pen {
    fn stroke(&mut self, piece: &Piece) {
        let pts = &piece.points;
        let n = pts.len();
        let dir = |a: Point, b: Point| unit(b.sub(a)).unwrap_or(Point::new(1.0, 0.0));
        match n {
            0 => {}
            1 => self.dot(pts[0].p, piece.ends.map(|e| e.0)),
            _ if piece.closed => {
                let mut left = Vec::new();
                self.side(pts, true, &mut left);
                let rev: Vec<Vertex> = pts.iter().rev().copied().collect();
                let mut right = Vec::new();
                self.side(&rev, true, &mut right);
                self.out.push(left);
                self.out.push(right);
            }
            _ => {
                // The ends are square to the path there, not to the first and last chords.
                let (t0, t1) = piece.ends.unwrap_or((dir(pts[0].p, pts[1].p), dir(pts[n - 2].p, pts[n - 1].p)));
                let mut c = Vec::new();
                self.side(pts, false, &mut c);
                c[0] = pts[0].p.add(t0.perp().scale(self.hw));
                *c.last_mut().expect("an end") = pts[n - 1].p.add(t1.perp().scale(self.hw));
                self.cap(pts[n - 1].p, t1, &mut c);
                let rev: Vec<Vertex> = pts.iter().rev().copied().collect();
                let mut back = Vec::new();
                self.side(&rev, false, &mut back);
                *back.last_mut().expect("an end") = pts[0].p.sub(t0.perp().scale(self.hw));
                c.extend(back.into_iter().skip(1));
                self.cap(pts[0].p, t0.scale(-1.0), &mut c);
                c.pop();
                self.out.push(c);
            }
        }
    }

    /// A contour of no length: a disc with round caps, a square along its direction with square
    /// caps when it has one (a dash), nothing otherwise (ISO 32000-2 §8.5.3.2).
    fn dot(&mut self, p: Point, direction: Option<Point>) {
        let hw = self.hw;
        match (self.cap, direction) {
            (Cap::Round, _) => {
                // A whole circle of points slightly outside it, as an arc's middle points are.
                let mut c = vec![p.add(Point::new(hw, 0.0))];
                self.arc(p, Point::new(hw, 0.0), std::f64::consts::TAU, &mut c);
                let k = c[1].sub(p).length() / hw;
                c.pop();
                c[0] = p.add(Point::new(hw * k, 0.0));
                self.out.push(c);
            }
            (Cap::Square, Some(d)) => {
                let (d, n) = (d.scale(hw), d.perp().scale(hw));
                self.out.push(vec![p.add(d).add(n), p.sub(d).add(n), p.sub(d).sub(n), p.add(d).sub(n)]);
            }
            _ => {}
        }
    }

    /// The left side (offset by the left normal) of a polyline, joins included, from its first
    /// point's offset to its last's (round to the first again when closed).
    fn side(&self, pts: &[Vertex], closed: bool, out: &mut Vec<Point>) {
        let n = pts.len();
        let segments = if closed { n } else { n - 1 };
        let seg = |i: usize| {
            let v = pts[(i + 1) % n].p.sub(pts[i].p);
            (unit(v).unwrap_or(Point::new(1.0, 0.0)), v.length())
        };
        let (mut d, mut len) = seg(0);
        let start = out.len();
        out.push(pts[0].p.add(d.perp().scale(self.hw)));
        for i in 0..segments {
            let end = pts[(i + 1) % n];
            out.push(end.p.add(d.perp().scale(self.hw)));
            if i + 1 < segments || closed {
                let (next, next_len) = seg((i + 1) % n);
                let arrived = self.join(end.p, (d, len), (next, next_len), if end.smooth { Join::Round } else { self.join }, out);
                if closed && i + 1 == segments {
                    // The last join arrives at the first point, or at the inner corner that
                    // takes its place.
                    let last = out.pop().expect("the join's end");
                    if !arrived {
                        out[start] = last;
                    }
                }
                (d, len) = (next, next_len);
            }
        }
    }

    /// From `p`'s offset along the incoming segment (direction and length) to its offset along
    /// the outgoing one, on the left side. False when an inner corner replaced the incoming
    /// offset instead (the outgoing offset's start is then that corner).
    fn join(&self, p: Point, (d0, len0): (Point, f64), (d1, len1): (Point, f64), join: Join, out: &mut Vec<Point>) -> bool {
        let (cross, dot) = (d0.cross(d1), d0.dot(d1));
        let (n0, n1) = (d0.perp().scale(self.hw), d1.perp().scale(self.hw));
        if cross == 0.0 && dot > 0.0 {
            return true;
        }
        // cos and sin of half the angle between the directions.
        let (c, s) = (((1.0 + dot) / 2.0).max(0.0).sqrt(), ((1.0 - dot) / 2.0).max(0.0).sqrt());
        if cross > 0.0 {
            // Turning toward this side: the offsets meet at the inner corner, a tan(α/2) of the
            // half width back along each segment. When both segments are long enough for that,
            // the outline takes the corner; otherwise it passes through the joint itself, so
            // short segments under a wide pen come out whole.
            let back = self.hw * s / c;
            if c > 0.0
                && back <= len0 / 2.0
                && back <= len1 / 2.0
                && let Some(m) = unit(n0.add(n1))
            {
                *out.last_mut().expect("the incoming offset") = p.add(m.scale(self.hw / c));
                return false;
            }
            out.push(p);
            out.push(p.add(n1));
            return true;
        }
        match join {
            Join::Bevel => {}
            Join::Miter => {
                // The miter is 1/sin(φ/2) widths long for segments φ apart: 1/cos(α/2) for
                // directions α apart.
                if c > 0.0
                    && 1.0 / c <= self.miter_limit
                    && let Some(m) = unit(n0.add(n1))
                {
                    out.push(p.add(m.scale(self.hw / c)));
                }
            }
            Join::Round => {
                let sweep = if cross == 0.0 { -std::f64::consts::PI } else { cross.atan2(dot) };
                self.arc(p, n0, sweep, out);
                out.pop();
            }
        }
        out.push(p.add(n1));
        true
    }

    /// From the left offset of the end `p` (heading along `d`) round to its right offset.
    fn cap(&self, p: Point, d: Point, out: &mut Vec<Point>) {
        let n = d.perp().scale(self.hw);
        match self.cap {
            Cap::Butt => out.push(p.sub(n)),
            Cap::Square => {
                let e = d.scale(self.hw);
                out.push(p.add(n).add(e));
                out.push(p.sub(n).add(e));
                out.push(p.sub(n));
            }
            Cap::Round => self.arc(p, n, -std::f64::consts::PI, out),
        }
    }

    /// Points round the circle about `c` from `c + r` turning by `sweep` (radians, negative
    /// clockwise with y up), within the tolerance; the last is the end. The points between are
    /// set slightly outside the circle, so each chord cuts off as much as it adds.
    fn arc(&self, c: Point, r: Point, sweep: f64, out: &mut Vec<Point>) {
        let step = if self.hw > self.tol { 2.0 * (1.0 - self.tol / self.hw).acos() } else { std::f64::consts::FRAC_PI_2 };
        let n = (sweep.abs() / step).ceil().clamp(1.0, 1024.0) as usize;
        let theta = sweep.abs() / n as f64;
        let out_by = if theta > 1e-9 { (theta / theta.sin()).sqrt() } else { 1.0 };
        for k in 1..=n {
            let (s, co) = (sweep * k as f64 / n as f64).sin_cos();
            let q = Point::new(r.x * co - r.y * s, r.x * s + r.y * co);
            out.push(c.add(if k < n { q.scale(out_by) } else { q }));
        }
    }
}

impl Path {
    /// The outline of this path stroked `width` wide with round caps and joins, in its own
    /// units: a path to fill with the nonzero rule.
    pub fn stroke(&self, width: f64) -> Path {
        if width == 0.0 {
            return Path::new();
        }
        Stroke::round(width).outline(self, &Transform::IDENTITY, TOLERANCE)
    }
}

#[cfg(test)]
mod tests {
    use dovo_base::pixels::Limits;

    use super::*;
    use crate::raster::{FillRule, Mask};

    fn total(m: &Mask) -> f64 {
        m.data.iter().map(|&v| v as f64 / 255.0).sum()
    }

    fn fill(p: &Path) -> Mask {
        p.fill(FillRule::NonZero, 100, 100, &Limits::DEFAULT).unwrap()
    }

    fn line(pts: &[(f64, f64)], closed: bool) -> Path {
        let mut p = Path::new();
        p.move_to(pts[0].0, pts[0].1);
        for q in &pts[1..] {
            p.line_to(q.0, q.1);
        }
        if closed {
            p.close();
        }
        p
    }

    fn with(cap: Cap, join: Join, width: f64) -> Stroke {
        Stroke { width, cap, join, ..Stroke::default() }
    }

    #[test]
    fn caps_add_their_area() {
        let l = line(&[(20.0, 50.0), (60.0, 50.0)], false);
        let area = |s: &Stroke| total(&fill(&s.outline(&l, &Transform::IDENTITY, TOLERANCE)));
        let butt = area(&with(Cap::Butt, Join::Miter, 6.0));
        assert!((butt - 240.0).abs() < 0.01, "{butt}");
        let square = area(&with(Cap::Square, Join::Miter, 6.0));
        assert!((square - 276.0).abs() < 0.01, "{square}");
        let round = area(&with(Cap::Round, Join::Miter, 6.0));
        let want = 240.0 + std::f64::consts::PI * 9.0;
        assert!((round - want).abs() < 0.1, "{round} against {want}");
    }

    #[test]
    fn joins_and_the_miter_limit() {
        // A right angle: the miter adds a 3 × 3 square at the corner, the bevel half of it, the
        // round join a quarter disc.
        let l = line(&[(20.0, 20.0), (60.0, 20.0), (60.0, 60.0)], false);
        let area = |s: &Stroke| total(&fill(&s.outline(&l, &Transform::IDENTITY, TOLERANCE)));
        let bars = 40.0 * 6.0 + 40.0 * 6.0 - 9.0;
        let miter = area(&with(Cap::Butt, Join::Miter, 6.0));
        assert!((miter - (bars + 9.0)).abs() < 0.01, "{miter}");
        let bevel = area(&with(Cap::Butt, Join::Bevel, 6.0));
        assert!((bevel - (bars + 4.5)).abs() < 0.01, "{bevel}");
        let round = area(&with(Cap::Butt, Join::Round, 6.0));
        assert!((round - (bars + std::f64::consts::PI * 9.0 / 4.0)).abs() < 0.05, "{round}");
        // A right angle's miter is √2 widths long: a limit of 1.4 bevels it, 1.5 keeps it.
        let limited = |m: f64| area(&Stroke { miter_limit: m, ..with(Cap::Butt, Join::Miter, 6.0) });
        assert!((limited(1.4) - bevel).abs() < 1e-6 && (limited(1.5) - miter).abs() < 1e-6);
    }

    #[test]
    fn closed_contours_join_all_round() {
        let sq = Path::rect(20.0, 20.0, 40.0, 40.0);
        let m = fill(&with(Cap::Butt, Join::Miter, 4.0).outline(&sq, &Transform::IDENTITY, TOLERANCE));
        // A 44 square less a 36 one, corners mitred: exactly the frame.
        assert!((total(&m) - (44.0 * 44.0 - 36.0 * 36.0)).abs() < 0.01, "{}", total(&m));
        assert_eq!(m.at(40, 40), 0);
        assert_eq!((m.at(18, 18), m.at(61, 61)), (255, 255));
        // Either direction round gives the same.
        let back = fill(&with(Cap::Butt, Join::Miter, 4.0).outline(&sq.reversed(), &Transform::IDENTITY, TOLERANCE));
        assert_eq!(m, back);
    }

    #[test]
    fn short_segments_under_a_wide_pen_stay_whole() {
        // A zigzag of segments shorter than the pen: every point within half the width of the
        // line is covered.
        let l = line(&[(30.0, 50.0), (32.0, 46.0), (34.0, 54.0), (36.0, 46.0), (38.0, 54.0), (70.0, 50.0)], false);
        for join in [Join::Miter, Join::Round, Join::Bevel] {
            let m = fill(&with(Cap::Butt, join, 12.0).outline(&l, &Transform::IDENTITY, TOLERANCE));
            for (x, y) in [(34, 50), (36, 50), (33, 45), (37, 55), (50, 50), (50, 47)] {
                assert_eq!(m.at(x, y), 255, "{join:?} ({x}, {y})");
            }
        }
    }

    #[test]
    fn dashes_follow_the_pattern_and_phase() {
        let l = line(&[(10.0, 50.0), (90.0, 50.0)], false);
        let dashed = |array: Vec<f64>, phase: f64, cap: Cap| {
            let s = Stroke { width: 2.0, cap, dash: Some(Dash { array, phase }), ..Stroke::default() };
            fill(&s.outline(&l, &Transform::IDENTITY, TOLERANCE))
        };
        // 10 on, 10 off from x 10: dashes over 10-20, 30-40, 50-60, 70-80.
        let m = dashed(vec![10.0, 10.0], 0.0, Cap::Butt);
        assert!((total(&m) - 80.0).abs() < 0.01, "{}", total(&m));
        assert_eq!((m.at(15, 49), m.at(25, 49), m.at(35, 50)), (255, 0, 255));
        // A phase of 5 starts half way into the first dash.
        let m = dashed(vec![10.0, 10.0], 5.0, Cap::Butt);
        assert_eq!((m.at(12, 49), m.at(17, 49), m.at(26, 49)), (255, 0, 255));
        // One entry repeats: [5] is 5 on, 5 off.
        let m = dashed(vec![5.0], 0.0, Cap::Butt);
        assert!((total(&m) - 80.0).abs() < 0.01, "{}", total(&m));
        // Dashes of no length with round caps are dots; with butt caps nothing.
        let m = dashed(vec![0.0, 10.0], 0.0, Cap::Round);
        let want = 9.0 * std::f64::consts::PI;
        assert!((total(&m) - want).abs() < 0.1, "{} against {want}", total(&m));
        assert_eq!(total(&dashed(vec![0.0, 10.0], 0.0, Cap::Butt)), 0.0);
        // With square caps, squares along the line.
        let m = dashed(vec![0.0, 10.0], 0.0, Cap::Square);
        assert!((total(&m) - 9.0 * 4.0).abs() < 0.01, "{}", total(&m));
        // Invalid patterns are solid.
        let m = dashed(vec![0.0, 0.0], 0.0, Cap::Butt);
        assert!((total(&m) - 160.0).abs() < 0.01);
        let m = dashed(vec![-1.0, 4.0], 0.0, Cap::Butt);
        assert!((total(&m) - 160.0).abs() < 0.01);
    }

    #[test]
    fn dashes_run_over_a_closed_start() {
        // A 40 square's perimeter of 160 in dashes of 30 on, 10 off, starting 20 into a dash: the
        // last dash (from 140) runs on over the start into the first, joined at the corner.
        let s = Stroke { width: 2.0, dash: Some(Dash { array: vec![30.0, 10.0], phase: 20.0 }), ..Stroke::default() };
        let o = s.outline(&Path::rect(20.0, 20.0, 40.0, 40.0), &Transform::IDENTITY, TOLERANCE);
        let contours = o.verbs().iter().filter(|v| **v == crate::path::Verb::Move).count();
        assert_eq!(contours, 4);
        let m = fill(&o);
        // The corner at the start is mitred, not two butt ends.
        assert_eq!(m.at(19, 19), 255);
    }

    #[test]
    fn dashes_are_measured_along_curves_and_end_square_to_them() {
        // A quarter circle of radius 50 as one cubic, dashed to end half way along: by symmetry
        // the dash ends at the curve's middle, square to it there, within the flattening
        // tolerance however finely it is cut (measured along the chords and square to them, the
        // corner stayed 0.023 off at 0.001).
        let k = 0.5522847498 * 50.0;
        let mut quarter = Path::new();
        quarter.move_to(50.0, 0.0);
        quarter.cubic_to(50.0, k, k, 50.0, 0.0, 50.0);
        let at = |t: f64| {
            let u = 1.0 - t;
            let (a, b, c, d) = (u * u * u, 3.0 * u * u * t, 3.0 * u * t * t, t * t * t);
            Point::new(a * 50.0 + b * 50.0 + c * k, b * k + c * 50.0 + d * 50.0)
        };
        let length: f64 = (0..100_000).map(|i| at((i + 1) as f64 / 1e5).sub(at(i as f64 / 1e5)).length()).sum();
        let (mid, normal) = (at(0.5), Point::new(1.0, 1.0).scale(std::f64::consts::FRAC_1_SQRT_2));
        for tolerance in [0.05, 0.001] {
            let s = Stroke { width: 8.0, dash: Some(Dash { array: vec![length / 2.0, length], phase: 0.0 }), ..Stroke::default() };
            let o = s.outline(&quarter, &Transform::IDENTITY, tolerance);
            for side in [mid.add(normal.scale(4.0)), mid.sub(normal.scale(4.0))] {
                let nearest = o.flatten(&Transform::IDENTITY, 1.0).points.iter().map(|p| p.sub(side).length()).fold(f64::MAX, f64::min);
                assert!(nearest <= tolerance + 0.001, "tolerance {tolerance}: the dash's end corner is {nearest} off");
            }
        }
    }

    #[test]
    fn degenerate_contours() {
        // A point drawn with round caps is a disc; with butt or square caps nothing.
        let mut p = Path::new();
        p.move_to(50.0, 50.0).line_to(50.0, 50.0);
        let disc = total(&fill(&with(Cap::Round, Join::Miter, 10.0).outline(&p, &Transform::IDENTITY, TOLERANCE)));
        assert!((disc - 25.0 * std::f64::consts::PI).abs() < 0.1, "{disc}");
        assert_eq!(total(&fill(&with(Cap::Square, Join::Miter, 10.0).outline(&p, &Transform::IDENTITY, TOLERANCE))), 0.0);
        let mut c = Path::new();
        c.move_to(50.0, 50.0).close();
        assert!(total(&fill(&with(Cap::Round, Join::Miter, 10.0).outline(&c, &Transform::IDENTITY, TOLERANCE))) > 70.0);
        // A move alone draws nothing.
        let mut m = Path::new();
        m.move_to(50.0, 50.0);
        assert!(with(Cap::Round, Join::Miter, 10.0).outline(&m, &Transform::IDENTITY, TOLERANCE).is_empty());
    }

    #[test]
    fn transforms_and_hairlines() {
        let l = line(&[(0.0, 0.0), (10.0, 0.0)], false);
        // Scaled by 4: a 40 × 8 bar.
        let t = Transform::scale(4.0, 4.0).then(&Transform::translate(30.0, 50.0));
        let m = fill(&with(Cap::Butt, Join::Miter, 2.0).outline(&l, &t, TOLERANCE));
        assert!((total(&m) - 320.0).abs() < 0.01, "{}", total(&m));
        // Stretched only across: the pen is an ellipse, so the bar is 4 wide and 40 long.
        let t = Transform::scale(4.0, 1.0).then(&Transform::translate(30.0, 50.0));
        let m = fill(&with(Cap::Butt, Join::Miter, 4.0).outline(&l, &t, TOLERANCE));
        assert!((total(&m) - 160.0).abs() < 0.01, "{}", total(&m));
        // A hairline is one device pixel wide at any scale.
        for k in [0.01, 1.0, 7.0] {
            let t = Transform::scale(k, k).then(&Transform::translate(20.0, 50.5));
            let len = 10.0 * k;
            let m = fill(&with(Cap::Butt, Join::Miter, 0.0).outline(&l, &t, TOLERANCE));
            assert!((total(&m) - len).abs() < 0.01, "scale {k}: {}", total(&m));
        }
    }

    #[test]
    fn curves_stroke_along_their_offset() {
        // A circle of radius 30 stroked 6 wide is a ring from 27 to 33.
        let mut c = Path::new();
        let k = 0.552_284_749_831 * 30.0;
        c.move_to(80.0, 50.0)
            .cubic_to(80.0, 50.0 + k, 50.0 + k, 80.0, 50.0, 80.0)
            .cubic_to(50.0 - k, 80.0, 20.0, 50.0 + k, 20.0, 50.0)
            .cubic_to(20.0, 50.0 - k, 50.0 - k, 20.0, 50.0, 20.0)
            .cubic_to(50.0 + k, 20.0, 80.0, 50.0 - k, 80.0, 50.0)
            .close();
        for join in [Join::Miter, Join::Bevel, Join::Round] {
            let m = fill(&with(Cap::Butt, join, 6.0).outline(&c, &Transform::IDENTITY, TOLERANCE));
            let want = std::f64::consts::PI * (33.0 * 33.0 - 27.0 * 27.0);
            assert!((total(&m) - want).abs() < 0.001 * want, "{join:?}: {} against {want}", total(&m));
        }
    }

    /// The photo tools' round strokes (only the device frame draws any: a phone's highlight
    /// ring, a window's square and cross marks) were outlined as a disc at every flattened point
    /// and a rectangle along every segment, and filled by summing every edge's winding in each
    /// pixel: where those pieces overlap inside an edge pixel its covered area counted twice, so
    /// edges came out heavier than the shape. The stroker's outline, filled exactly, covers the
    /// shape; the device frame's pictures stay at least 50 dB PSNR from the earlier ones.
    #[test]
    fn round_strokes_stay_within_50_db_of_the_disc_strokes() {
        fn polygon(out: &mut Path, p: Vec<Point>) {
            let area: f64 = (0..p.len()).map(|i| p[i].cross(p[(i + 1) % p.len()])).sum();
            let p: Vec<Point> = if area < 0.0 { p.into_iter().rev().collect() } else { p };
            out.move_to(p[0].x, p[0].y);
            for q in &p[1..] {
                out.line_to(q.x, q.y);
            }
            out.close();
        }
        fn discs(path: &Path, width: f64) -> Path {
            let hw = width / 2.0;
            let mut out = Path::new();
            for (pts, closed) in path.flatten(&Transform::IDENTITY, TOLERANCE).polylines() {
                let mut c = pts.to_vec();
                if closed && c.len() > 1 && c.last() != c.first() {
                    c.push(c[0]);
                }
                if c.len() < 2 {
                    continue;
                }
                for (i, &p) in c.iter().enumerate() {
                    for (d, _) in Path::ellipse(p.x, p.y, hw, hw).flatten(&Transform::IDENTITY, TOLERANCE).polylines() {
                        polygon(&mut out, d.to_vec());
                    }
                    let Some(&q) = c.get(i + 1) else { continue };
                    let d = q.sub(p);
                    if d.length() > 0.0 {
                        let n = d.perp().scale(hw / d.length());
                        polygon(&mut out, vec![p.add(n), q.add(n), q.sub(n), p.sub(n)]);
                    }
                }
            }
            out
        }
        fn area(p: &Path, w: usize, h: usize) -> f64 {
            total(&p.fill(FillRule::NonZero, w, h, &Limits::DEFAULT).unwrap())
        }
        // The earlier fill of the earlier outline, as 8-bit coverage over the whole window.
        let before = |p: &Path, w: usize, h: usize| -> Vec<u8> {
            crate::raster::accumulated(&p.flatten(&Transform::IDENTITY, TOLERANCE), w, h).iter().map(|&v| (v * 255.0 + 0.5) as u8).collect()
        };
        // One segment 1 wide: a rectangle and a disc's worth of caps. The disc strokes count the
        // caps' overlap with the rectangle in the end pixels again.
        let l = line(&[(10.0, 10.0), (90.0, 30.0)], false);
        let want = 80.0f64.hypot(20.0) + std::f64::consts::FRAC_PI_4;
        assert!((area(&l.stroke(1.0), 100, 100) - want).abs() < 0.03, "{}", area(&l.stroke(1.0), 100, 100));
        let old: f64 = before(&discs(&l, 1.0), 100, 100).iter().map(|&v| v as f64 / 255.0).sum();
        assert!(old - want > 0.25, "{old}");

        let psnr = |shape: &Path, width: f64, w: usize, h: usize| {
            let new = shape.stroke(width).fill(FillRule::NonZero, w, h, &Limits::DEFAULT).unwrap();
            let old = before(&discs(shape, width), w, h);
            let mut se = 0.0;
            for y in 0..h {
                for x in 0..w {
                    se += (new.at(x as isize, y as isize) as f64 - old[y * w + x] as f64).powi(2);
                }
            }
            10.0 * (255.0f64.powi(2) * (w * h) as f64 / se.max(1e-9)).log10()
        };
        // The iPhone layout (edge 0.0369, band 0.013 and corner 62/402 of the screen width; the
        // highlight a quarter of the band, at least 0.75) around screens 400, 1206 and 4032
        // wide, in the tool's picture: the device with a margin of 0.12 of its longer side, its
        // band filled and the highlight drawn over it, for the black and the silver finishes.
        // The picture is measured where it fits in a test (the coverage alone, a bound on it,
        // for 4032).
        for sw in [400.0f64, 1206.0, 4032.0] {
            let sh = sw * 2622.0 / 1206.0;
            let (e, band) = (0.0369 * sw, 0.013 * sw);
            let (w, h, r) = (sw + 2.0 * e, sh + 2.0 * e, 62.0 / 402.0 * sw + e);
            let hl = f64::max(0.75, 0.25 * band);
            let m = (0.12 * h).round();
            let ring = Path::rounded_rect(m + hl / 2.0, m + hl / 2.0, w - hl, h - hl, r - hl / 2.0);
            let (pw, ph) = ((w + 2.0 * m).round() as usize, (h + 2.0 * m).round() as usize);
            if sw > 2000.0 {
                let db = psnr(&ring, hl, pw, ph);
                assert!(db >= 50.0, "phone around {sw}: {db:.1} dB");
                continue;
            }
            let body = Path::rounded_rect(m, m, w, h, r);
            for (band, highlight) in [([0.17, 0.17, 0.18, 1.0], [0.36, 0.36, 0.38, 1.0]), ([0.79, 0.80, 0.81, 1.0], [0.95, 0.95, 0.96, 1.0])] {
                // The band, then the highlight over it (source over), 8-bit premultiplied RGBA.
                let cb = body.fill(FillRule::NonZero, pw, ph, &Limits::DEFAULT).unwrap();
                let picture = |ch: &dyn Fn(usize, usize) -> f64| -> Vec<u8> {
                    let mut out = Vec::with_capacity(pw * ph * 4);
                    for y in 0..ph {
                        for x in 0..pw {
                            let (h, b) = (ch(x, y), cb.at(x as isize, y as isize) as f64 / 255.0);
                            for c in 0..4 {
                                out.push(((h * highlight[c] + (1.0 - h) * b * band[c]) * 255.0 + 0.5) as u8);
                            }
                        }
                    }
                    out
                };
                let (now, earlier) = (ring.stroke(hl).fill(FillRule::NonZero, pw, ph, &Limits::DEFAULT).unwrap(), before(&discs(&ring, hl), pw, ph));
                let new = picture(&|x, y| now.at(x as isize, y as isize) as f64 / 255.0);
                let old = picture(&|x, y| earlier[y * pw + x] as f64 / 255.0);
                let se: f64 = new.iter().zip(&old).map(|(&a, &b)| (a as f64 - b as f64).powi(2)).sum();
                let db = 10.0 * (255.0f64.powi(2) * new.len() as f64 / se.max(1e-9)).log10();
                assert!(db >= 50.0, "phone around {sw}: {db:.1} dB");
            }
        }
        // A desktop window 600 and 2000 wide: the bar's maximise square and close cross.
        for u in [600.0f64, 2000.0] {
            let (bar, g, width) = (0.045 * u, 0.011 * u, 0.0022 * u);
            let m = (0.12 * u).round();
            let (mid, x3) = (m + bar / 2.0, m + u - 0.03 * u);
            let x2 = x3 - 0.034 * u;
            let square = Path::rect(x2 - g / 2.0, mid - g / 2.0, g, g);
            let mut cross = line(&[(x3 - g / 2.0, mid - g / 2.0), (x3 + g / 2.0, mid + g / 2.0)], false);
            cross.extend(&line(&[(x3 + g / 2.0, mid - g / 2.0), (x3 - g / 2.0, mid + g / 2.0)], false));
            let (pw, ph) = ((u + 2.0 * m) as usize, (0.75 * u + 2.0 * m) as usize);
            for marks in [square, cross] {
                let db = psnr(&marks, width, pw, ph);
                assert!(db >= 50.0, "window {u} wide: {db:.1} dB");
            }
        }
    }
}
