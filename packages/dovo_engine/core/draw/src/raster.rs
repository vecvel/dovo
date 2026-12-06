//! Filling: exact area coverage of flattened paths, a window of pixels at a time.
//!
//! Each row of pixels is cut, at every edge end and every crossing of two edges within it, into
//! strips where the edges keep their left-to-right order. Within a strip the winding number is
//! constant between neighbouring edges, so the fill rule (ISO 32000-2 §8.5.3.3) picks out
//! trapezoids that don't overlap; only the edges where inside meets outside are accumulated.
//! Each leaves, in every pixel cell it crosses, the signed area to its right, and a running sum
//! along the row gives each pixel's exact covered area, however the path overlaps itself inside
//! one pixel (crossing edges, overlapping contours, a stroke's own joins).

use dovo_base::pixels::{Format, Layout, Limits};

use crate::Error;
use crate::geom::{Point, Transform};
use crate::path::{Flat, Path, TOLERANCE};

/// Which points are inside.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum FillRule {
    /// Inside where the winding number isn't zero.
    #[default]
    NonZero,
    /// Inside where the winding number is odd.
    EvenOdd,
}

/// A rectangle of pixels `[x0, x1) × [y0, y1)`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Window {
    pub x0: usize,
    pub y0: usize,
    pub x1: usize,
    pub y1: usize,
}

impl Window {
    pub const fn new(x0: usize, y0: usize, x1: usize, y1: usize) -> Window {
        Window { x0, y0, x1, y1 }
    }

    pub const fn width(&self) -> usize {
        self.x1.saturating_sub(self.x0)
    }

    pub const fn height(&self) -> usize {
        self.y1.saturating_sub(self.y0)
    }

    pub const fn is_empty(&self) -> bool {
        self.x1 <= self.x0 || self.y1 <= self.y0
    }

    pub fn intersect(&self, o: &Window) -> Window {
        Window { x0: self.x0.max(o.x0), y0: self.y0.max(o.y0), x1: self.x1.min(o.x1), y1: self.y1.min(o.y1) }
    }

    /// The pixels the bounds `(x0, y0, x1, y1)` touch, within this window.
    pub fn around(&self, b: [f64; 4]) -> Window {
        let clamp = |v: f64, lo: usize, hi: usize| v.clamp(lo as f64, hi as f64) as usize;
        Window {
            x0: clamp(b[0].floor(), self.x0, self.x1),
            y0: clamp(b[1].floor(), self.y0, self.y1),
            x1: clamp(b[2].ceil(), self.x0, self.x1),
            y1: clamp(b[3].ceil(), self.y0, self.y1),
        }
    }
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
}

impl Path {
    /// The coverage of the filled path within `width × height` (larger areas than the limits
    /// allow are refused).
    pub fn fill(&self, rule: FillRule, width: usize, height: usize, limits: &Limits) -> Result<Mask, Error> {
        if self.bounds().is_none() {
            return Ok(Mask::empty());
        }
        if !self.is_finite() {
            return Err(Error::Invalid("path coordinates"));
        }
        let flat = self.flatten(&Transform::IDENTITY, TOLERANCE);
        let mut data = Vec::new();
        let filled = Rasterizer::default().rows(Source::Flat(&flat), rule, Window::new(0, 0, width, height), Some(limits), |win, row, cells, touched| {
            let w = win.width();
            data.resize(w * win.height(), 0);
            coverage(cells, touched, &mut data[(row - win.y0) * w..][..w], |v| (v * 255.0 + 0.5) as u8);
        })?;
        let Some(w) = filled else { return Ok(Mask::empty()) };
        Ok(Mask { x: w.x0 as isize, y: w.y0 as isize, width: w.width(), height: w.height(), data })
    }
}

/// Where a fill's edges come from.
#[derive(Clone, Copy)]
pub(crate) enum Source<'a> {
    /// Flattened polylines, each closed.
    Flat(&'a Flat),
    /// A recorded shape's edges ([`crate::scene`]).
    Edges(Edges<'a>),
}

/// A recorded shape's edges: device space in fixed point ([`ONE`] a pixel), each from its top
/// end to its bottom end, sorted by [`Edge::order`], and their bounds.
#[derive(Clone, Copy)]
pub(crate) struct Edges<'a> {
    pub x0: &'a [i32],
    pub y0: &'a [i32],
    pub x1: &'a [i32],
    pub y1: &'a [i32],
    /// +1 where the path runs down the edge.
    pub dir: &'a [i8],
    pub bounds: [f64; 4],
}

/// A pixel in fixed point: recorded edges are kept to 1/256 of a pixel.
pub(crate) const ONE: f64 = 256.0;

/// Fills flattened paths; keeps its buffers between fills.
#[derive(Default)]
pub struct Rasterizer {
    cells: Vec<f64>,
    touched: Vec<usize>,
    edges: Vec<Edge>,
    active: Vec<usize>,
    pieces: Vec<Piece>,
    cuts: Vec<f64>,
    order: Vec<(f64, usize)>,
    starts: Vec<usize>,
    found: Vec<(usize, f64, f64, f64)>,
}

/// An edge of a polygon from its top end to its bottom end (page coordinates), +1 when the
/// polygon runs down it.
#[derive(Clone, Copy, Debug)]
struct Edge {
    top: Point,
    bot: Point,
    dir: f64,
}

impl Edge {
    /// x where the edge is at height `y`: by the fraction of its height, not a slope (an edge of
    /// tiny height has a slope past any float, but its fraction stays within 0..1).
    #[inline(always)]
    fn x_at(&self, y: f64) -> f64 {
        if y <= self.top.y {
            self.top.x
        } else if y >= self.bot.y {
            self.bot.x
        } else {
            self.top.x + (y - self.top.y) / (self.bot.y - self.top.y) * (self.bot.x - self.top.x)
        }
    }

    /// A total order on the edges' geometry, so that a band handles them in the order the
    /// whole page does.
    fn order(&self, o: &Edge) -> std::cmp::Ordering {
        (self.top.y.total_cmp(&o.top.y))
            .then(self.top.x.total_cmp(&o.top.x))
            .then(self.bot.y.total_cmp(&o.bot.y))
            .then(self.bot.x.total_cmp(&o.bot.x))
            .then(self.dir.total_cmp(&o.dir))
    }
}

/// The part of an edge within one row: from `ya` down to `yb`, x there (`xa`, `xb`) and its x
/// extent; then, from the strips it crosses, how many and in how many it bounds the inside with
/// `sign` (+1 inside to its right, -1 to its left; NaN when that changes).
#[derive(Clone, Copy, Debug)]
struct Piece {
    edge: usize,
    ya: f64,
    yb: f64,
    xa: f64,
    xb: f64,
    lo: f64,
    hi: f64,
    /// x at the top and bottom of the last strip it was in, which ended at `cut` (the next
    /// strip starts there).
    cut: f64,
    strip_x: (f64, f64),
    strips: u32,
    bounds: u32,
    sign: f64,
}

impl Piece {
    fn uniform(&self) -> bool {
        self.bounds > 0 && self.bounds == self.strips && !self.sign.is_nan()
    }
}

/// A row's coverage from its cells: each pixel's, 0 to 1, as `out` holds it. Only the cells
/// in `touched` (sorted) hold anything, so the running sum is level between them.
#[inline(always)]
fn coverage<T: Copy>(cells: &[f64], touched: &[usize], out: &mut [T], value: impl Fn(f32) -> T) {
    let level = |sum: f64| value(level(sum));
    let (mut sum, mut at) = (0f64, 0);
    for &i in touched {
        if i >= out.len() {
            break;
        }
        out[at..i].fill(level(sum));
        sum += cells[i];
        out[i] = level(sum);
        at = i + 1;
    }
    out[at..].fill(level(sum));
}

/// A pixel's coverage, 0 to 1, from its row's running sum. What rounding leaves past a shape's
/// end is no coverage: a band whose window ends sooner gives those pixels none at all.
#[inline(always)]
fn level(sum: f64) -> f32 {
    if sum.abs() < RESIDUE { 0.0 } else { sum.clamp(0.0, 1.0) as f32 }
}

/// Pixels `x0 .. x1` of a row (page columns), each covered `cover` (0 to 1).
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Run {
    pub x0: usize,
    pub x1: usize,
    pub cover: f32,
}

/// Coverage below this is rounding left over in a row's running sum (far below what 16 bits
/// show).
const RESIDUE: f64 = 1e-9;

impl Rasterizer {
    /// The coverage of `flat`'s polylines (each closed) under `rule` within `window`: the
    /// window of pixels they touch, and in `cover` its coverage, 0 to 1, row after row. None
    /// when they touch nothing; an error when `limits` refuse the area.
    pub fn fill(&mut self, flat: &Flat, rule: FillRule, window: Window, limits: Option<&Limits>, cover: &mut Vec<f32>) -> Result<Option<Window>, Error> {
        self.fill_from(Source::Flat(flat), rule, window, limits, cover)
    }

    /// [`Rasterizer::fill`] from either source.
    pub(crate) fn fill_from(&mut self, source: Source, rule: FillRule, window: Window, limits: Option<&Limits>, cover: &mut Vec<f32>) -> Result<Option<Window>, Error> {
        cover.clear();
        self.rows(source, rule, window, limits, |win, row, cells, touched| {
            let w = win.width();
            cover.resize(w * win.height(), 0.0);
            coverage(cells, touched, &mut cover[(row - win.y0) * w..][..w], |v| v);
        })
    }

    /// Fills like [`Rasterizer::fill`], handing over each row's coverage (top down) as runs of
    /// pixels covered alike, left to right, without the uncovered ones: `row(y, runs)`. The
    /// runs are the values [`Rasterizer::fill`] gives, pixel for pixel.
    pub(crate) fn runs(&mut self, source: Source, rule: FillRule, window: Window, runs: &mut Vec<Run>, mut row: impl FnMut(usize, &[Run])) -> Option<Window> {
        self.rows(source, rule, window, None, |win, y, cells, touched| {
            runs.clear();
            let (w, x0) = (win.width(), win.x0);
            let mut push = |a: usize, b: usize, sum: f64| {
                let cover = level(sum);
                if a >= b || cover <= 0.0 || cover.is_nan() {
                    return;
                }
                match runs.last_mut() {
                    Some(r) if r.x1 == x0 + a && r.cover == cover => r.x1 = x0 + b,
                    _ => runs.push(Run { x0: x0 + a, x1: x0 + b, cover }),
                }
            };
            let (mut sum, mut at) = (0f64, 0);
            for &i in touched {
                if i >= w {
                    break;
                }
                push(at, i, sum);
                sum += cells[i];
                push(i, i + 1, sum);
                at = i + 1;
            }
            push(at, w, sum);
            row(y, runs);
        })
        .ok()
        .flatten()
    }

    /// Fills like [`Rasterizer::fill`], handing over each row of the window in turn (top
    /// down) as cells: `row(window, row, cells, touched)`, the row's coverage being the running
    /// sum, and only the cells listed in `touched` (sorted) holding anything.
    fn rows(&mut self, source: Source, rule: FillRule, window: Window, limits: Option<&Limits>, mut row_done: impl FnMut(Window, usize, &[f64], &[usize])) -> Result<Option<Window>, Error> {
        let bounds = match source {
            Source::Flat(flat) => flat.bounds(),
            Source::Edges(e) => (!e.dir.is_empty()).then_some(e.bounds),
        };
        let Some(b) = bounds else { return Ok(None) };
        let win = window.around(b);
        if win.is_empty() {
            return Ok(None);
        }
        let (w, h) = (win.width(), win.height());
        if let Some(limits) = limits {
            limits.check(w, h, Format::new(Layout::Gray, 8))?;
        }
        let (first, end) = (win.y0 as f64, win.y1 as f64);
        self.edges.clear();
        match source {
            Source::Flat(flat) => {
                for (c, _) in flat.polylines() {
                    if c.len() < 2 {
                        continue;
                    }
                    for (i, &p) in c.iter().enumerate() {
                        let q = c[(i + 1) % c.len()];
                        if p.y == q.y || !(p.is_finite() && q.is_finite()) {
                            continue;
                        }
                        let (top, bot, dir) = if p.y < q.y { (p, q, 1.0) } else { (q, p, -1.0) };
                        if bot.y > first && top.y < end {
                            self.edges.push(Edge { top, bot, dir });
                        }
                    }
                }
                self.edges.sort_unstable_by(Edge::order);
            }
            Source::Edges(e) => {
                // Already in order: those reaching the window's rows, until one starts below it.
                let at = |v: i32| v as f64 / ONE;
                for i in 0..e.dir.len() {
                    let (top, bot) = (at(e.y0[i]), at(e.y1[i]));
                    if top >= end {
                        break;
                    }
                    if bot > first {
                        self.edges.push(Edge { top: Point::new(at(e.x0[i]), top), bot: Point::new(at(e.x1[i]), bot), dir: e.dir[i] as f64 });
                    }
                }
            }
        }
        let stride = w + 2;
        self.cells.clear();
        self.cells.resize(stride, 0.0);
        self.touched.clear();
        let inside = |winding: f64| match rule {
            FillRule::NonZero => winding != 0.0,
            FillRule::EvenOdd => winding.rem_euclid(2.0) == 1.0,
        };
        let Rasterizer { cells, touched, edges, active, pieces, cuts, order, starts, found } = self;
        let x0 = win.x0 as f64;
        let mut next = 0;
        active.clear();
        for row in win.y0..win.y1 {
            let (y0, y1) = (row as f64, row as f64 + 1.0);
            while next < edges.len() && edges[next].top.y < y1 {
                active.push(next);
                next += 1;
            }
            active.retain(|&i| edges[i].bot.y > y0);
            // The edges' parts in this row, and where it must be cut so that the edges keep
            // their order across each strip: at their ends...
            pieces.clear();
            cuts.clear();
            cuts.extend([y0, y1]);
            for &i in active.iter() {
                let e = &edges[i];
                let (ya, yb) = (e.top.y.max(y0), e.bot.y.min(y1));
                if ya >= yb {
                    continue;
                }
                let (xa, xb) = (e.x_at(ya), e.x_at(yb));
                pieces.push(Piece { edge: i, ya, yb, xa, xb, lo: xa.min(xb), hi: xa.max(xb), cut: f64::NAN, strip_x: (0.0, 0.0), strips: 0, bounds: 0, sign: 0.0 });
                if ya > y0 {
                    cuts.push(ya);
                }
                if yb < y1 {
                    cuts.push(yb);
                }
            }
            let mut acc = Accumulator { stride, origin: x0, end: x0 + w as f64, cells: &mut cells[..], touched: &mut *touched };
            if !pieces.is_empty() {
                pieces.sort_unstable_by(|a, b| a.lo.total_cmp(&b.lo).then(a.edge.cmp(&b.edge)));
                if !simple(&mut acc, edges, pieces) {
                    strips(&mut acc, edges, pieces, cuts, order, starts, found, &inside);
                }
            }
            touched.sort_unstable();
            touched.dedup();
            row_done(win, row, cells, touched);
            for &i in touched.iter() {
                cells[i] = 0.0;
            }
            touched.clear();
        }
        Ok(Some(win))
    }
}

/// One row's edge pieces (sorted by their left ends) into cells when the row is simple, as most
/// rows of most shapes are: the pieces, those continuing one another at a shared end joined,
/// make boundaries that don't meet left to right, all the same height, each going the other way
/// from the one before. Then at every height inside and outside alternate across them whatever
/// the rule, and each piece is a boundary all along. False, drawing nothing, otherwise.
fn simple(acc: &mut Accumulator, edges: &[Edge], pieces: &[Piece]) -> bool {
    // Whether piece `n` continues the one before it: the same way, from or to its end.
    let continues = |n: usize| {
        let (p, q) = (&pieces[n], &pieces[n - 1]);
        edges[p.edge].dir == edges[q.edge].dir && (((q.xb, q.yb) == (p.xa, p.ya)) || ((p.xb, p.yb) == (q.xa, q.ya)))
    };
    let mut height: Option<(f64, f64)> = None;
    let (mut hi, mut ya, mut yb) = (f64::NEG_INFINITY, 0.0f64, 0.0f64);
    let mut groups = 0;
    for (n, p) in pieces.iter().enumerate() {
        if n > 0 && continues(n) {
            (hi, ya, yb) = (hi.max(p.hi), ya.min(p.ya), yb.max(p.yb));
            continue;
        }
        if n > 0 && (*height.get_or_insert((ya, yb)) != (ya, yb) || edges[p.edge].dir == edges[pieces[n - 1].edge].dir || p.lo < hi) {
            return false;
        }
        (hi, ya, yb) = (p.hi, p.ya, p.yb);
        groups += 1;
    }
    if *height.get_or_insert((ya, yb)) != (ya, yb) || groups % 2 == 1 {
        return false;
    }
    let mut group = 0;
    for (n, p) in pieces.iter().enumerate() {
        if n > 0 && !continues(n) {
            group += 1;
        }
        let sign = if group % 2 == 0 { 1.0 } else { -1.0 };
        acc.span(0, p.xa, p.xb, (p.yb - p.ya) * sign);
    }
    true
}

/// One row's edge pieces into cells: the row cut where edges end or cross, each strip's edges
/// in order, and the boundaries between inside and outside the rule finds among them.
#[allow(clippy::too_many_arguments)]
fn strips(acc: &mut Accumulator, edges: &[Edge], pieces: &mut [Piece], cuts: &mut Vec<f64>, order: &mut Vec<(f64, usize)>, starts: &mut Vec<usize>, found: &mut Vec<(usize, f64, f64, f64)>, inside: &dyn Fn(f64) -> bool) {
    // x along a piece's edge, its ends as `rows` found them.
    let x_at = |p: &Piece, y: f64| {
        if y == p.ya {
            p.xa
        } else if y == p.yb {
            p.xb
        } else {
            edges[p.edge].x_at(y)
        }
    };
    // The row's top: the first cut, as `rows` puts it.
    let top = cuts[0];
    // Strips cost a sweep of the row's pieces each; past the budget the row is sampled.
    let most = (STRIP_BUDGET / pieces.len()).max(8);
    let mut tried = 0;
    // Where two edges cross (only pieces whose x extents meet can; they come sorted by their
    // left ends).
    for (n, p) in pieces.iter().enumerate() {
        for q in &pieces[n + 1..] {
            if q.lo > p.hi {
                break;
            }
            tried += 1;
            if tried > 4 * STRIP_BUDGET || cuts.len() > most {
                return sampled(acc, edges, pieces, order, inside, top);
            }
            let (lo, hi) = (p.ya.max(q.ya), p.yb.min(q.yb));
            if lo >= hi {
                continue;
            }
            let (f0, f1) = (x_at(p, lo) - x_at(q, lo), x_at(p, hi) - x_at(q, hi));
            if (f0 < 0.0 && f1 > 0.0) || (f0 > 0.0 && f1 < 0.0) {
                let y = lo + f0 / (f0 - f1) * (hi - lo);
                if y > lo && y < hi {
                    cuts.push(y);
                }
            }
        }
    }
    if cuts.len() > most {
        return sampled(acc, edges, pieces, order, inside, top);
    }
    cuts.sort_unstable_by(f64::total_cmp);
    cuts.dedup();
    found.clear();
    // The pieces by where they start; a strip's pieces are those started and not ended (every
    // end is a cut), kept in their left-to-right order from strip to strip.
    starts.clear();
    starts.extend(0..pieces.len());
    starts.sort_unstable_by(|&a, &b| pieces[a].ya.total_cmp(&pieces[b].ya).then(a.cmp(&b)));
    let mut next = 0;
    order.clear();
    for k in 1..cuts.len() {
        let (ya, yb) = (cuts[k - 1], cuts[k]);
        order.retain(|&(_, n)| pieces[n].yb >= yb);
        while next < starts.len() && pieces[starts[next]].ya <= ya {
            let n = starts[next];
            if pieces[n].yb >= yb {
                order.push((0.0, n));
            }
            next += 1;
        }
        for (key, n) in order.iter_mut() {
            let p = &mut pieces[*n];
            // Where the strip before ended, this one starts.
            let xa = if p.cut == ya { p.strip_x.1 } else { x_at(p, ya) };
            let xb = x_at(p, yb);
            (p.cut, p.strip_x) = (yb, (xa, xb));
            *key = xa + xb;
            p.strips += 1;
        }
        // Neighbouring strips mostly keep the order: an insertion sort moves the few that
        // crossed (a total order, so the same order whatever the sort).
        insertion_sort(order);
        let mut winding = 0.0;
        for &(_, n) in order.iter() {
            let p = &mut pieces[n];
            let was = inside(winding);
            winding += edges[p.edge].dir;
            let is = inside(winding);
            if was != is {
                let sign = if is { 1.0 } else { -1.0 };
                p.sign = if p.bounds == 0 || p.sign == sign { sign } else { f64::NAN };
                p.bounds += 1;
                found.push((n, p.strip_x.0, p.strip_x.1, (yb - ya) * sign));
            }
        }
    }
    // A piece bounding the inside the same way all along is one span; the others, a span a
    // strip where they bound it.
    for p in pieces.iter().filter(|p| p.uniform()) {
        acc.span(0, p.xa, p.xb, (p.yb - p.ya) * p.sign);
    }
    for &(n, xa, xb, d) in found.iter() {
        if !pieces[n].uniform() {
            acc.span(0, xa, xb, d);
        }
    }
}

/// Sorts by key, then index: by insertion while few move (neighbouring strips mostly keep their
/// order), else in full.
fn insertion_sort(v: &mut [(f64, usize)]) {
    let by = |a: &(f64, usize), b: &(f64, usize)| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1));
    let mut moves = 0;
    for i in 1..v.len() {
        let x = v[i];
        let mut j = i;
        while j > 0 && by(&x, &v[j - 1]).is_lt() {
            v[j] = v[j - 1];
            j -= 1;
        }
        v[j] = x;
        moves += i - j;
        if moves > 8 * v.len() + 64 {
            v.sort_unstable_by(by);
            return;
        }
    }
}

/// How many pieces a row may sweep, strips times pieces, before it is sampled instead: only rows
/// of thousands of edges all crossing one another come near it.
const STRIP_BUDGET: usize = 1 << 18;

/// Rows sampled a row, each at its exact crossings, for rows past the strip budget.
const SAMPLES: usize = 32;

/// A row whose edges cross too often for strips, from the row's top `y0`: inside spans found
/// exactly along `SAMPLES` lines across it, each covering its share of the row (bounded work,
/// within 1/32 of a pixel's area at each edge).
fn sampled(acc: &mut Accumulator, edges: &[Edge], pieces: &[Piece], order: &mut Vec<(f64, usize)>, inside: &dyn Fn(f64) -> bool, y0: f64) {
    let d = 1.0 / SAMPLES as f64;
    for k in 0..SAMPLES {
        let y = y0 + (k as f64 + 0.5) * d;
        order.clear();
        order.extend(pieces.iter().enumerate().filter(|(_, p)| p.ya <= y && y < p.yb).map(|(n, p)| (edges[p.edge].x_at(y), n)));
        order.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        let mut winding = 0.0;
        for &(x, n) in order.iter() {
            let was = inside(winding);
            winding += edges[pieces[n].edge].dir;
            if inside(winding) != was {
                acc.span(0, x, x, if was { -d } else { d });
            }
        }
    }
}

/// Signed area cells: a pixel's coverage is the sum of its row's cells up to it. Spans arrive
/// in page columns and are worked out there, the window only saying which cell is which: a
/// pixel's coverage is the same whatever window its fill has (a band's fill of a stroke leaves
/// out the dashes far from it, and so starts at another column).
struct Accumulator<'a> {
    stride: usize,
    /// The window's first and end columns.
    origin: f64,
    end: f64,
    cells: &'a mut [f64],
    /// The cells written since the last were cleared (in any order, some twice).
    touched: &'a mut Vec<usize>,
}

impl Accumulator<'_> {
    /// Adds a piece of edge within one row, from column `xa` to `xb` (page columns) covering
    /// `d` of the row's height (signed by direction).
    fn span(&mut self, row: usize, xa: f64, xb: f64, d: f64) {
        let base = row * self.stride;
        let (x0, x1) = if xa < xb { (xa, xb) } else { (xb, xa) };
        let total = x1 - x0;
        let (o, w) = (self.origin, self.end);
        let cells = &mut self.cells[base..base + self.stride];
        let touched = &mut *self.touched;
        let mut add = |column: f64, d: f64, mid: f64| {
            // `d` of height whose edge crosses `column` at mean `mid`: its cell keeps the part
            // to the edge's right, every cell after it all of it.
            let f = (column + 1.0 - mid).clamp(0.0, 1.0);
            let cell = (column - o) as usize;
            for (c, v) in [(cell, d * f), (cell + 1, d * (1.0 - f))] {
                if cells[c] == 0.0 {
                    touched.push(base + c);
                }
                cells[c] += v;
            }
        };
        if total < 1e-9 {
            let x = x0.clamp(o, w);
            add(x.floor().min(w), d, x);
            return;
        }
        // Left of the window: all of it counts for every pixel.
        let left = (x1.min(o) - x0).max(0.0);
        if left > 0.0 {
            add(o, d * left / total, o);
        }
        // Within: one piece a column.
        let (s, e) = (x0.max(o), x1.min(w));
        let mut c = s;
        while c < e {
            let column = c.floor().min(w);
            let next = (column + 1.0).min(e);
            add(column, d * (next - c) / total, (c + next) / 2.0);
            c = next;
        }
        // Right of the window: nothing visible.
    }
}

/// The earlier fill, for tests that bound how far results moved: every edge accumulated as it
/// is, the nonzero rule clamping each pixel's summed winding to 1 (overlaps inside a pixel count
/// twice).
#[cfg(test)]
pub(crate) fn accumulated(flat: &Flat, width: usize, height: usize) -> Vec<f32> {
    let stride = width + 2;
    let mut cells = vec![0f64; stride * height];
    let mut touched = Vec::new();
    let mut acc = Accumulator { stride, origin: 0.0, end: width as f64, cells: &mut cells, touched: &mut touched };
    for (c, _) in flat.polylines().filter(|(c, _)| c.len() > 1) {
        for (i, &p) in c.iter().enumerate() {
            let q = c[(i + 1) % c.len()];
            if p.y == q.y {
                continue;
            }
            let (top, bot, dir) = if p.y < q.y { (p, q, 1.0) } else { (q, p, -1.0) };
            let e = Edge { top, bot, dir };
            for row in (top.y.max(0.0).floor() as usize)..(bot.y.min(height as f64).ceil() as usize) {
                let (ya, yb) = (top.y.max(row as f64), bot.y.min(row as f64 + 1.0));
                if ya < yb {
                    acc.span(row, e.x_at(ya), e.x_at(yb), (yb - ya) * dir);
                }
            }
        }
    }
    let mut out = vec![0f32; width * height];
    for (row, o) in cells.chunks_exact(stride).zip(out.chunks_exact_mut(width)) {
        let mut sum = 0f64;
        for (v, &a) in o.iter_mut().zip(row) {
            sum += a;
            *v = sum.abs().min(1.0) as f32;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn total(m: &Mask) -> f64 {
        m.data.iter().map(|&v| v as f64 / 255.0).sum()
    }

    /// Coverage by point sampling at `n × n` positions a pixel.
    fn sampled(path: &Path, rule: FillRule, w: usize, h: usize, n: usize) -> Vec<f64> {
        let flat = path.flatten(&Transform::IDENTITY, TOLERANCE);
        let edges: Vec<(Point, Point)> = flat.polylines().filter(|c| c.0.len() > 1).flat_map(|(c, _)| (0..c.len()).map(move |i| (c[i], c[(i + 1) % c.len()]))).collect();
        let mut out = vec![0.0; w * h];
        for y in 0..h {
            for x in 0..w {
                let mut inside = 0;
                for sy in 0..n {
                    for sx in 0..n {
                        let (px, py) = (x as f64 + (sx as f64 + 0.5) / n as f64, y as f64 + (sy as f64 + 0.5) / n as f64);
                        let mut wn = 0;
                        for &(a, b) in &edges {
                            if (a.y <= py) != (b.y <= py) {
                                let t = (py - a.y) / (b.y - a.y);
                                if a.x + t * (b.x - a.x) > px {
                                    wn += if b.y > a.y { 1 } else { -1 };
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
    fn single_edges_are_exact() {
        // Triangles whose edges never share a pixel: every pixel's coverage is its exact area,
        // checked against 256 × 256 point samples (an error of at most 1/256 a pixel edge).
        let mut t = Path::new();
        t.move_to(2.3, 1.7).line_to(27.9, 6.2).line_to(9.4, 26.6).close();
        let m = t.fill(FillRule::NonZero, 30, 30, &Limits::DEFAULT).unwrap();
        let s = sampled(&t, FillRule::NonZero, 30, 30, 256);
        for y in 3..25 {
            for x in 3..25 {
                let (got, want) = (m.at(x, y) as f64 / 255.0, s[y as usize * 30 + x as usize]);
                assert!((got - want).abs() <= 0.5 / 255.0 + 2.0 / 256.0, "({x}, {y}): {got} against {want}");
            }
        }
    }

    #[test]
    fn borders_leave_holes() {
        let b = Path::border(10.0, 10.0, 40.0, 30.0, 8.0, 3.0).fill(FillRule::NonZero, 64, 64, &Limits::DEFAULT).unwrap();
        assert_eq!(b.at(30, 25), 0);
        assert_eq!(b.at(30, 11), 255);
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
        let flat = disc.flatten(&Transform::IDENTITY, TOLERANCE);
        let mut r = Rasterizer::default();
        for y0 in [0usize, 7, 13, 25] {
            let band = disc.transformed(&Transform::translate(0.0, -(y0 as f64))).fill(FillRule::NonZero, 40, 5, &Limits::DEFAULT).unwrap();
            // The same rows through a window of the unmoved path.
            let mut cover = Vec::new();
            let win = r.fill(&flat, FillRule::NonZero, Window::new(0, y0, 40, y0 + 5), None, &mut cover).unwrap();
            for y in 0..5 {
                for x in 0..40 {
                    assert_eq!(band.at(x, y), whole.at(x, y + y0 as isize), "{x},{} ", y + y0 as isize);
                    if let Some(w) = win {
                        let (xx, yy) = (x as usize, y as usize + y0);
                        let v = if xx >= w.x0 && xx < w.x1 && yy >= w.y0 && yy < w.y1 { cover[(yy - w.y0) * w.width() + xx - w.x0] } else { 0.0 };
                        assert_eq!((v * 255.0 + 0.5) as u8, whole.at(x, yy as isize));
                    }
                }
            }
        }
    }

    #[test]
    fn rows_of_too_many_crossings_are_sampled_within_bounds() {
        // A star of 201 points, each joined to the one 100 on: some 400 edges a row all
        // crossing near the middle, past the strip budget, so those rows are sampled at their
        // exact crossings; they stay close to point sampling and bands still equal the whole.
        let n = 201;
        let pts: Vec<Point> = (0..n).map(|i| (i * 100 % n) as f64 * std::f64::consts::TAU / n as f64).map(|a| Point::new(20.3 + 18.0 * a.sin(), 20.1 - 18.0 * a.cos())).collect();
        let mut star = Path::new();
        star.move_to(pts[0].x, pts[0].y);
        pts[1..].iter().for_each(|p| _ = star.line_to(p.x, p.y));
        let flat = star.flatten(&Transform::IDENTITY, TOLERANCE);
        for rule in [FillRule::NonZero, FillRule::EvenOdd] {
            let mut r = Rasterizer::default();
            let mut whole = Vec::new();
            let win = r.fill(&flat, rule, Window::new(0, 0, 41, 41), None, &mut whole).unwrap().unwrap();
            let s = sampled(&star, rule, 41, 41, 32);
            let diffs: Vec<f64> = (win.y0..win.y1).flat_map(|y| (win.x0..win.x1).map(move |x| (x, y))).map(|(x, y)| (whole[(y - win.y0) * win.width() + x - win.x0] as f64 - s[y * 41 + x]).abs()).collect();
            // Sampled rows land within 1/32 of the area at an edge; the reference within 1/32.
            let worst = diffs.iter().fold(0.0, |a: f64, &b| a.max(b));
            assert!(worst < 1.0 / 32.0, "{rule:?}: {worst}");
            let mut band = Vec::new();
            for top in [10, 19, 20, 21] {
                let b = r.fill(&flat, rule, Window::new(0, top, 41, top + 1), None, &mut band).unwrap().unwrap();
                let row = &whole[(top - win.y0) * win.width()..][..win.width()];
                assert_eq!((b.x0, &band[..]), (win.x0, row), "{rule:?} row {top}");
            }
        }
    }

    #[test]
    fn overlaps_inside_a_pixel_cover_their_exact_area() {
        // Two squares overlapping by half inside pixel (2, 2), wound the same way: the union
        // covers 0.75 of it (summing their windings gave 1). A crossing star's pixels where
        // windings 1 and 2 meet under even-odd likewise come out as their odd part.
        let mut p = Path::rect(1.5, 1.0, 1.0, 2.0);
        p.extend(&Path::rect(2.0, 2.5, 2.0, 2.0));
        let m = p.fill(FillRule::NonZero, 6, 6, &Limits::DEFAULT).unwrap();
        assert_eq!(m.at(2, 2), 191, "0.75");
        let old = accumulated(&p.flatten(&Transform::IDENTITY, TOLERANCE), 6, 6);
        assert_eq!(old[2 * 6 + 2], 1.0);
        let mut star = Path::new();
        let pts: Vec<Point> = (0..5).map(|i| (i * 2 % 5) as f64 * std::f64::consts::TAU / 5.0).map(|a| Point::new(12.3 + 11.0 * a.sin(), 11.6 - 11.0 * a.cos())).collect();
        star.move_to(pts[0].x, pts[0].y);
        pts[1..].iter().for_each(|p| _ = star.line_to(p.x, p.y));
        for rule in [FillRule::NonZero, FillRule::EvenOdd] {
            let m = star.fill(rule, 25, 25, &Limits::DEFAULT).unwrap();
            let s = sampled(&star, rule, 25, 25, 128);
            for y in 0..25 {
                for x in 0..25 {
                    let d = (m.at(x, y) as f64 / 255.0 - s[y as usize * 25 + x as usize]).abs();
                    assert!(d < 1.5 / 128.0 + 0.5 / 255.0, "{rule:?} ({x}, {y}): {d}");
                }
            }
        }
    }

    #[test]
    fn edges_of_no_height_to_speak_of_stay_finite() {
        // Found by fuzzing: an edge 1e-312 high had a slope of infinity, and its row a NaN.
        let mut p = Path::new();
        p.move_to(0.5, -5e-313).line_to(-0.5, 5e-313).line_to(3.0, 2.0).close();
        let mut cover = Vec::new();
        Rasterizer::default().fill(&p.flatten(&Transform::IDENTITY, TOLERANCE), FillRule::NonZero, Window::new(0, 0, 4, 4), None, &mut cover).unwrap();
        assert!(cover.iter().all(|v| (0.0..=1.0).contains(v)), "{cover:?}");
    }

    #[test]
    fn bands_hold_the_whole_pages_exact_coverage() {
        // Found by fuzzing: walking an edge down from a band's top rounded its x differently
        // from walking it down the whole page.
        let mut p = Path::new();
        p.move_to(0.3, 0.1).line_to(37.9, 29.7).line_to(3.1, 23.45).cubic_to(9.0, 3.0, 30.0, 40.0, 0.3, 0.1);
        let flat = p.flatten(&Transform::rotate(0.01), TOLERANCE);
        let mut r = Rasterizer::default();
        let (mut whole, mut band) = (Vec::new(), Vec::new());
        let page = r.fill(&flat, FillRule::NonZero, Window::new(0, 0, 40, 30), None, &mut whole).unwrap().unwrap();
        for (top, bottom) in [(0, 1), (1, 8), (8, 9), (9, 23), (23, 30)] {
            let b = r.fill(&flat, FillRule::NonZero, Window::new(0, top, 40, bottom), None, &mut band).unwrap().unwrap();
            assert_eq!((b.x0, b.x1), (page.x0, page.x1));
            for y in b.y0..b.y1 {
                let row = |c: &[f32], w: Window| c[(y - w.y0) * w.width()..][..w.width()].to_vec();
                assert_eq!(row(&band, b), row(&whole, page), "row {y}");
            }
        }
    }
}
