//! A page recorded once, then drawn in bands on any number of threads.
//!
//! Recording does what is the same for every band: paths are transformed, flattened and stroked,
//! and kept as edges in device space, in fixed point ([`ONE`] a pixel), each shape's sorted top
//! to bottom. Drawing hands each band the commands that reach it (a counting sort of the commands
//! into bands) and replays them through the [`Canvas`]: a band holds exactly the bytes the whole
//! page holds there, whatever the band height and thread count.
//!
//! Edges outside the page are cut down to what the page can see: rows above and below it are
//! dropped, and what lies left or right of it becomes an upright edge one pixel outside it, which
//! covers the page's pixels the same way.

use crate::canvas::{Canvas, Group, MaskKind, SoftMask, Style, render_bands};
use crate::geom::{Point, Transform};
use crate::paint::{Shader, Solid};
use crate::path::{Flat, Path, TOLERANCE};
use crate::raster::{Edges, FillRule, ONE};
use crate::stroke::Stroke;
use crate::{Blend, stages};

/// The largest page side a scene records (pixels); larger sides are cut to it.
pub const MAX_SIDE: usize = 1 << 20;

/// A soft mask made in a scene ([`Scene::end_soft_mask`]), for what is drawn with it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MaskId(u32);

/// How an element or group of a scene is put down: [`Style`] with a scene's soft mask.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Look {
    pub blend: Blend,
    /// 0..1: PDF's constant alpha.
    pub opacity: f32,
    pub mask: Option<MaskId>,
}

impl Default for Look {
    fn default() -> Look {
        Look { blend: Blend::Normal, opacity: 1.0, mask: None }
    }
}

/// A recorded shape: its edges (a range of the scene's), their bounds, and its fill rule.
#[derive(Clone, Copy, Debug)]
struct Shape {
    start: u32,
    end: u32,
    bounds: [f64; 4],
    rule: FillRule,
}

#[derive(Clone, Copy, Debug)]
enum Paint {
    Solid(Solid),
    /// One of the scene's shaders.
    Shader(u32),
}

#[derive(Clone, Copy, Debug)]
enum Cmd {
    Clear([f32; 4]),
    Fill(Shape, Paint, Look),
    Clip(Shape),
    Unclip,
    Group { isolated: bool, knockout: bool, look: Look },
    EndGroup,
    BeginMask,
    /// The mask's kind and its transfer function (one of the scene's).
    EndMask(MaskKind, Option<u32>),
}

/// A page's drawing, recorded once.
pub struct Scene<'a> {
    width: usize,
    height: usize,
    tolerance: f64,
    cmds: Vec<Cmd>,
    // Every shape's edges, structure of arrays (see `raster::Edges`).
    x0: Vec<i32>,
    y0: Vec<i32>,
    x1: Vec<i32>,
    y1: Vec<i32>,
    dir: Vec<i8>,
    shaders: Vec<Box<dyn Shader + 'a>>,
    transfers: Vec<Box<dyn Fn(f32) -> f32 + Sync + 'a>>,
    masks: u32,
    // Workspace.
    flat: Flat,
    edges: Vec<(i32, i32, i32, i32, i8)>,
}

impl<'a> Scene<'a> {
    /// An empty page `width × height` (each side at most [`MAX_SIDE`]).
    pub fn new(width: usize, height: usize) -> Scene<'a> {
        Scene {
            width: width.min(MAX_SIDE),
            height: height.min(MAX_SIDE),
            tolerance: TOLERANCE,
            cmds: Vec::new(),
            x0: Vec::new(),
            y0: Vec::new(),
            x1: Vec::new(),
            y1: Vec::new(),
            dir: Vec::new(),
            shaders: Vec::new(),
            transfers: Vec::new(),
            masks: 0,
            flat: Flat::default(),
            edges: Vec::new(),
        }
    }

    /// Empties the scene for another page of the same size (buffers are kept).
    pub fn reset(&mut self) {
        self.cmds.clear();
        for v in [&mut self.x0, &mut self.y0, &mut self.x1, &mut self.y1] {
            v.clear();
        }
        self.dir.clear();
        self.shaders.clear();
        self.transfers.clear();
        self.masks = 0;
    }

    /// How far flattened curves may stray, in device pixels (default [`TOLERANCE`]).
    pub fn set_tolerance(&mut self, tolerance: f64) {
        if tolerance > 0.0 && tolerance.is_finite() {
            self.tolerance = tolerance;
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }

    pub fn height(&self) -> usize {
        self.height
    }

    /// How many edges the scene keeps.
    pub fn edges(&self) -> usize {
        self.dir.len()
    }

    /// Fills the current group with a premultiplied colour, ignoring clips.
    pub fn clear(&mut self, colour: [f32; 4]) {
        self.cmds.push(Cmd::Clear(colour));
    }

    /// Fills `path` (mapped by `t`) under `rule` with `paint`.
    pub fn fill(&mut self, path: &Path, t: &Transform, rule: FillRule, paint: impl Shader + 'a, look: Look) {
        let mut flat = std::mem::take(&mut self.flat);
        {
            let _t = stages::start(stages::FLATTEN);
            path.flatten_into(t, self.tolerance, &mut flat);
        }
        let shape = self.shape(&flat, rule);
        self.flat = flat;
        self.put(shape, paint, look);
    }

    /// Strokes `path` (in user space, mapped to the device by `t`) with `paint`.
    pub fn stroke(&mut self, path: &Path, t: &Transform, stroke: &Stroke, paint: impl Shader + 'a, look: Look) {
        let page = [0.0, 0.0, self.width as f64, self.height as f64];
        let outline = {
            let _t = stages::start(stages::STROKE);
            stroke.outline_within(path, t, self.tolerance, Some(page))
        };
        self.fill(&outline, &Transform::IDENTITY, FillRule::NonZero, paint, look);
    }

    fn put(&mut self, shape: Shape, paint: impl Shader + 'a, look: Look) {
        // Nothing to draw: the edges are left for the next shape.
        if shape.start == shape.end {
            return;
        }
        let paint = match paint.solid() {
            Some(c) => Paint::Solid(Solid(c)),
            None => {
                self.shaders.push(Box::new(paint));
                Paint::Shader(self.shaders.len() as u32 - 1)
            }
        };
        self.cmds.push(Cmd::Fill(shape, paint, look));
    }

    /// Clips what is drawn until the matching [`Scene::pop_clip`] to the inside of `path`.
    pub fn push_clip(&mut self, path: &Path, t: &Transform, rule: FillRule) {
        let mut flat = std::mem::take(&mut self.flat);
        {
            let _t = stages::start(stages::FLATTEN);
            path.flatten_into(t, self.tolerance, &mut flat);
        }
        let shape = self.shape(&flat, rule);
        self.flat = flat;
        self.cmds.push(Cmd::Clip(shape));
    }

    pub fn pop_clip(&mut self) {
        self.cmds.push(Cmd::Unclip);
    }

    /// Starts a transparency group, put down with `look` when it ends.
    pub fn push_group(&mut self, isolated: bool, knockout: bool, look: Look) {
        self.cmds.push(Cmd::Group { isolated, knockout, look });
    }

    pub fn pop_group(&mut self) {
        self.cmds.push(Cmd::EndGroup);
    }

    /// Starts drawing a soft mask's group (see [`Canvas::begin_soft_mask`]).
    pub fn begin_soft_mask(&mut self) {
        self.cmds.push(Cmd::BeginMask);
    }

    /// Ends the soft mask's group: the mask, for [`Look::mask`].
    pub fn end_soft_mask(&mut self, kind: MaskKind, transfer: Option<Box<dyn Fn(f32) -> f32 + Sync + 'a>>) -> MaskId {
        let transfer = transfer.map(|f| {
            self.transfers.push(f);
            self.transfers.len() as u32 - 1
        });
        self.cmds.push(Cmd::EndMask(kind, transfer));
        self.masks += 1;
        MaskId(self.masks - 1)
    }

    /// Records `flat`'s polylines (each closed) as a shape's edges.
    fn shape(&mut self, flat: &Flat, rule: FillRule) -> Shape {
        let mut edges = std::mem::take(&mut self.edges);
        edges.clear();
        for (c, _) in flat.polylines() {
            if c.len() < 2 {
                continue;
            }
            for (i, &p) in c.iter().enumerate() {
                self.edge(p, c[(i + 1) % c.len()], &mut edges);
            }
        }
        // In the rasterizer's order (`Edge::order`).
        edges.sort_unstable();
        let start = self.dir.len() as u32;
        let mut b = [i32::MAX, i32::MAX, i32::MIN, i32::MIN];
        for &(y0, x0, y1, x1, dir) in &edges {
            b = [b[0].min(x0).min(x1), b[1].min(y0), b[2].max(x0).max(x1), b[3].max(y1)];
            self.x0.push(x0);
            self.y0.push(y0);
            self.x1.push(x1);
            self.y1.push(y1);
            self.dir.push(dir);
        }
        self.edges = edges;
        Shape { start, end: self.dir.len() as u32, bounds: b.map(|v| v as f64 / ONE), rule }
    }

    /// The edge from `p` to `q`, cut to what the page sees, in fixed point into `edges` as
    /// (top y, top x, bottom y, bottom x, direction).
    fn edge(&self, p: Point, q: Point, edges: &mut Vec<(i32, i32, i32, i32, i8)>) {
        if p.y == q.y || !(p.is_finite() && q.is_finite()) {
            return;
        }
        let (a, b, dir) = if p.y < q.y { (p, q, 1) } else { (q, p, -1) };
        // Rows outside the page and a pixel more are never drawn.
        let (top, bottom) = (-1.0, self.height as f64 + 1.0);
        if b.y <= top || a.y >= bottom {
            return;
        }
        // x along the edge, by the fraction of its height (as the rasterizer does).
        let x_at = |y: f64| if y <= a.y { a.x } else if y >= b.y { b.x } else { a.x + (y - a.y) / (b.y - a.y) * (b.x - a.x) };
        let (ya, yb) = (a.y.max(top), b.y.min(bottom));
        // Left of the page counts as an upright edge just outside it; right of it, nothing shows.
        let (left, right) = (-1.0, self.width as f64 + 1.0);
        let mut cuts = [ya, yb, yb, yb];
        let mut n = 1;
        for x in [left, right] {
            if (a.x < x) != (b.x < x) && a.x != b.x {
                let y = a.y + (x - a.x) / (b.x - a.x) * (b.y - a.y);
                if y > ya && y < yb {
                    cuts[n] = y;
                    n += 1;
                }
            }
        }
        cuts[n] = yb;
        cuts[..=n].sort_unstable_by(f64::total_cmp);
        let fixed = |v: f64| (v * ONE).round() as i32;
        for k in 0..n {
            let (y0, y1) = (fixed(cuts[k]), fixed(cuts[k + 1]));
            if y0 < y1 {
                let x0 = fixed(x_at(cuts[k]).clamp(left, right));
                let x1 = fixed(x_at(cuts[k + 1]).clamp(left, right));
                edges.push((y0, x0, y1, x1, dir));
            }
        }
    }

    fn view(&self, s: &Shape) -> Edges<'_> {
        let r = s.start as usize..s.end as usize;
        Edges { x0: &self.x0[r.clone()], y0: &self.y0[r.clone()], x1: &self.x1[r.clone()], y1: &self.y1[r.clone()], dir: &self.dir[r], bounds: s.bounds }
    }

    fn style(&self, look: &Look, masks: &[SoftMask]) -> Style {
        Style { blend: look.blend, opacity: look.opacity, soft_mask: look.mask.and_then(|m| masks.get(m.0 as usize).cloned()) }
    }

    /// Draws the scene onto `canvas` (a band of the page, or all of it).
    pub fn draw(&self, canvas: &mut Canvas) {
        self.replay(canvas, self.cmds.iter());
    }

    fn replay<'c>(&self, canvas: &mut Canvas, cmds: impl Iterator<Item = &'c Cmd>) {
        let mut masks = Vec::new();
        for cmd in cmds {
            match cmd {
                Cmd::Clear(c) => canvas.clear(*c),
                Cmd::Fill(shape, paint, look) => {
                    let style = self.style(look, &masks);
                    let paint: &dyn Shader = match paint {
                        Paint::Solid(s) => s,
                        Paint::Shader(i) => &*self.shaders[*i as usize],
                    };
                    canvas.fill_edges(self.view(shape), shape.rule, paint, &style);
                }
                Cmd::Clip(shape) => canvas.push_clip_edges(self.view(shape), shape.rule),
                Cmd::Unclip => canvas.pop_clip(),
                Cmd::Group { isolated, knockout, look } => {
                    canvas.push_group(Group { isolated: *isolated, knockout: *knockout, style: self.style(look, &masks) })
                }
                Cmd::EndGroup => canvas.pop_group(),
                Cmd::BeginMask => canvas.begin_soft_mask(),
                Cmd::EndMask(kind, transfer) => {
                    let f = transfer.map(|i| &*self.transfers[i as usize] as &dyn Fn(f32) -> f32);
                    masks.push(canvas.end_soft_mask(*kind, f));
                }
            }
        }
    }

    /// The bands each command reaches, `rows` rows a band: fills by their bounds (a pixel more
    /// for rounding, as the canvas checks), everything else all of them.
    fn reach(&self, cmd: &Cmd, rows: usize, bands: usize) -> (usize, usize) {
        match cmd {
            Cmd::Fill(s, ..) => {
                let band = |y: f64| ((y.max(0.0) as usize) / rows).min(bands);
                (band(s.bounds[1] - 1.0), (band(s.bounds[3] + 1.0) + 1).min(bands))
            }
            _ => (0, bands),
        }
    }

    /// The page as 8-bit premultiplied RGBA (`width × height × 4` bytes) in bands of `rows`
    /// on up to `threads` threads; the same bytes for any band height and thread count.
    pub fn render_rgba8(&self, rows: usize, threads: usize, out: &mut [u8]) {
        if self.width == 0 || self.height == 0 {
            return;
        }
        let rows = rows.clamp(1, self.height);
        let bands = self.height.div_ceil(rows);
        // Each band's commands, in drawing order: count, sum, place.
        let mut starts = vec![0u32; bands + 1];
        for cmd in &self.cmds {
            let (a, b) = self.reach(cmd, rows, bands);
            for s in &mut starts[a + 1..=b] {
                *s += 1;
            }
        }
        for i in 1..=bands {
            starts[i] += starts[i - 1];
        }
        let mut next = starts.clone();
        let mut list = vec![0u32; starts[bands] as usize];
        for (i, cmd) in self.cmds.iter().enumerate() {
            let (a, b) = self.reach(cmd, rows, bands);
            for n in &mut next[a..b] {
                list[*n as usize] = i as u32;
                *n += 1;
            }
        }
        render_bands(self.width, self.height, rows, threads, out, |canvas, band| {
            let ids = &list[starts[band] as usize..starts[band + 1] as usize];
            self.replay(canvas, ids.iter().map(|&i| &self.cmds[i as usize]));
        });
    }
}

#[cfg(test)]
mod tests;
