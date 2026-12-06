//! The canvas: ISO 32000-2's imaging model (§8 graphics, §11 transparency) over one horizontal
//! band of a page, in premultiplied RGBA f32.
//!
//! A page of any size is drawn a band at a time: the caller replays its drawing for each band
//! (`Canvas::new` or [`Canvas::reset`] with the band's first row and height), and each fill only
//! rasterises the rows inside the band. Within a band:
//!
//! - Fills and strokes turn into coverage (exact area, [`crate::raster`]), times the current clip.
//!   That is each element's *shape*; its *opacity* is the style's opacity times its soft mask.
//! - An element is composited with its blend mode (§11.3.5) onto the current group. Where its
//!   shape is partial the result moves from the backdrop toward the composite by that much, which
//!   for source-over is the same as scaling the source's alpha.
//! - Clips (§8.5.4) are anti-aliased coverage masks; a clip pushed while another is in force is
//!   their product.
//! - Groups (§11.4): an isolated group starts transparent; a non-isolated one starts with its
//!   backdrop and keeps its own alpha apart, so the backdrop can be taken out again before the
//!   group is composited as one element (§11.4.8, "backdrop removal"). In a knockout group each
//!   element composites with the group's initial backdrop instead of the elements before it,
//!   replacing them within its shape (§11.4.6). Every group keeps its shape, so a group is one
//!   element of a knockout group too.
//! - Soft masks (§11.6.5): a group drawn alone and turned into one value a pixel, from its alpha
//!   or from the luminosity of its colour over a backdrop colour, through a transfer function.
//!
//! The canvas composites in RGB; colours in other spaces are converted before they are drawn.

use std::sync::{Arc, Mutex, PoisonError};

use crate::blend::{Blend, Operator, compose, lum};
use crate::geom::{Point, Transform};
use crate::paint::Shader;
use crate::path::{Flat, Path, TOLERANCE};
use crate::raster::{Edges, FillRule, Rasterizer, Run, Source, Window};
use crate::stages;
use crate::stroke::Stroke;

/// How an element is put down.
#[derive(Clone, Debug)]
pub struct Style {
    pub blend: Blend,
    /// 0..1: PDF's constant alpha (`ca`, `CA`).
    pub opacity: f32,
    pub soft_mask: Option<SoftMask>,
}

impl Default for Style {
    fn default() -> Style {
        Style { blend: Blend::Normal, opacity: 1.0, soft_mask: None }
    }
}

/// A transparency group's attributes and how it is composited when it ends.
#[derive(Clone, Debug, Default)]
pub struct Group {
    /// Starts transparent instead of with its backdrop.
    pub isolated: bool,
    /// Elements composite with the group's initial backdrop, not with each other.
    pub knockout: bool,
    /// How the whole group is put down when it ends.
    pub style: Style,
}

/// What of a soft mask's group becomes the mask.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MaskKind {
    /// The group's alpha.
    Alpha,
    /// The luminosity of the group composited over an opaque backdrop of this colour (RGB 0..1).
    Luminosity([f32; 3]),
}

/// A soft mask for one band: a value 0..1 a pixel.
#[derive(Clone, Debug, PartialEq)]
pub struct SoftMask {
    top: usize,
    width: usize,
    values: Arc<[f32]>,
}

impl SoftMask {
    /// The mask's value at band pixel `i`, when it was made for this band.
    #[inline(always)]
    fn at(&self, i: usize) -> f32 {
        self.values.get(i).copied().unwrap_or(0.0)
    }

    pub fn values(&self) -> &[f32] {
        &self.values
    }
}

/// A clip within the band: coverage over a window (nothing outside it).
#[derive(Debug)]
struct Clip {
    win: Window,
    data: Vec<f32>,
}

/// A group being drawn.
struct Layer {
    data: Vec<[f32; 4]>,
    group: Group,
    /// The backdrop it started on (non-isolated groups; a knockout group's elements composite
    /// with it).
    backdrop: Option<Vec<[f32; 4]>>,
    /// The group's own alpha, apart from the backdrop's (non-isolated groups).
    alpha: Option<Vec<f32>>,
    /// The union of its elements' shapes.
    shape: Vec<f32>,
    /// A soft mask's group: the clips in force outside it, set aside.
    set_aside: Option<Vec<Option<Arc<Clip>>>>,
}

/// Columns of a row in one chunk of the band (see [`Chunk`]).
const CHUNK: usize = 8;

/// What a chunk of a band's row holds: its pixels, or one colour all along (so that clearing
/// and covering it whole cost one value, not a pixel's worth each).
#[derive(Clone, Copy, Debug, PartialEq)]
enum Chunk {
    /// The pixels are in `base`.
    Pixels,
    /// Every pixel is this colour; `base` there holds nothing meaningful.
    Solid([f32; 4]),
}

const CLEAR: Chunk = Chunk::Solid([0.0; 4]);

/// One band of a page being drawn.
pub struct Canvas {
    width: usize,
    top: usize,
    rows: usize,
    tolerance: f64,
    base: Vec<[f32; 4]>,
    /// The chunks of `base`, `width / CHUNK` (rounded up) a row.
    chunks: Vec<Chunk>,
    /// Where `base` may hold anything but transparent black (band rows from 0).
    dirty: Window,
    layers: Vec<Layer>,
    clips: Vec<Option<Arc<Clip>>>,
    raster: Rasterizer,
    flat: Flat,
    cover: Vec<f32>,
    runs: Vec<Run>,
    shaded: Vec<[f32; 4]>,
    row_cover: Vec<f32>,
    alphas: Vec<f32>,
}

impl Canvas {
    /// A transparent band `width` pixels wide holding rows `top .. top + rows` of the page.
    pub fn new(width: usize, top: usize, rows: usize) -> Canvas {
        let mut c = Canvas {
            width,
            top,
            rows,
            tolerance: TOLERANCE,
            base: Vec::new(),
            chunks: Vec::new(),
            dirty: Window::default(),
            layers: Vec::new(),
            clips: Vec::new(),
            raster: Rasterizer::default(),
            flat: Flat::default(),
            cover: Vec::new(),
            runs: Vec::new(),
            shaded: Vec::new(),
            row_cover: Vec::new(),
            alphas: Vec::new(),
        };
        c.reset(top, rows);
        c
    }

    /// Starts again on rows `top .. top + rows`, transparent, without clips or groups (buffers
    /// are kept).
    pub fn reset(&mut self, top: usize, rows: usize) {
        self.top = top;
        self.rows = rows;
        let per = self.width.div_ceil(CHUNK);
        if self.base.len() == self.width * rows && self.chunks.len() == per * rows {
            // Only what was drawn needs clearing, a chunk at a time.
            let d = self.dirty;
            for row in d.y0..d.y1 {
                self.chunks[row * per + d.x0 / CHUNK..row * per + d.x1.div_ceil(CHUNK)].fill(CLEAR);
            }
        } else {
            self.base.clear();
            self.base.resize(self.width * rows, [0.0; 4]);
            self.chunks.clear();
            self.chunks.resize(per * rows, CLEAR);
        }
        self.dirty = Window::default();
        self.layers.clear();
        self.clips.clear();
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

    /// The band's first row on the page.
    pub fn top(&self) -> usize {
        self.top
    }

    pub fn rows(&self) -> usize {
        self.rows
    }

    /// The band's pixels, premultiplied RGBA, row after row (what is drawn outside any group).
    pub fn pixels(&mut self) -> &[[f32; 4]] {
        self.unpack_all();
        &self.base
    }

    fn unpack_all(&mut self) {
        for row in 0..self.rows {
            self.unpack(row, 0, self.width);
        }
    }

    /// Makes the chunks holding columns `a .. b` of band row `row` hold their pixels.
    fn unpack(&mut self, row: usize, a: usize, b: usize) {
        let (w, per) = (self.width, self.width.div_ceil(CHUNK));
        for k in a / CHUNK..b.div_ceil(CHUNK) {
            if let Chunk::Solid(c) = self.chunks[row * per + k] {
                self.base[row * w + k * CHUNK..row * w + ((k + 1) * CHUNK).min(w)].fill(c);
                self.chunks[row * per + k] = Chunk::Pixels;
            }
        }
    }

    /// The band as 8-bit premultiplied RGBA, `width × rows × 4` bytes.
    pub fn to_rgba8(&self, out: &mut [u8]) {
        let _t = stages::start(stages::CONVERT);
        let (w, per, d) = (self.width, self.width.div_ceil(CHUNK), self.dirty);
        let n = (self.base.len() * 4).min(out.len());
        for (r, o) in out[..n].chunks_mut((w * 4).max(1)).enumerate() {
            // Outside what was drawn every byte is 0.
            if r < d.y0 || r >= d.y1 {
                o.fill(0);
                continue;
            }
            let (px, chunks) = (&self.base[r * w..(r + 1) * w], &self.chunks[r * per..(r + 1) * per]);
            let mut k = 0;
            while k < per && k * CHUNK * 4 < o.len() {
                // A stretch of chunks alike: pixels, or the same colour.
                let mut e = k + 1;
                while e < per && chunks[e] == chunks[k] {
                    e += 1;
                }
                let (a, b) = (k * CHUNK * 4, (e * CHUNK * 4).min(o.len()));
                match chunks[k] {
                    Chunk::Pixels => crate::kernels::to8(&px.as_flattened()[a..b], &mut o[a..b]),
                    Chunk::Solid(c) if c == [0.0; 4] => o[a..b].fill(0),
                    Chunk::Solid(c) => {
                        let mut bytes = [0u8; 4];
                        crate::kernels::to8(&c, &mut bytes);
                        let (px, rest) = o[a..b].as_chunks_mut::<4>();
                        px.fill(bytes);
                        rest.copy_from_slice(&bytes[..rest.len()]);
                    }
                }
                k = e;
            }
        }
    }

    /// Fills the current group with a premultiplied colour, ignoring clips (a page's background).
    pub fn clear(&mut self, colour: [f32; 4]) {
        if self.layers.is_empty() {
            self.dirty = Window::new(0, 0, self.width, self.rows);
            self.chunks.fill(Chunk::Solid(colour));
        } else {
            self.target().fill(colour);
        }
    }

    /// Notes that `base` row `row` (of the band) may now hold something in columns `x0 .. x1`.
    #[inline]
    fn touch(&mut self, row: usize, x0: usize, x1: usize) {
        let d = &mut self.dirty;
        if d.is_empty() {
            *d = Window::new(x0, row, x1, row + 1);
        } else {
            *d = Window::new(d.x0.min(x0), d.y0.min(row), d.x1.max(x1), d.y1.max(row + 1));
        }
    }

    fn target(&mut self) -> &mut Vec<[f32; 4]> {
        match self.layers.last_mut() {
            Some(l) => &mut l.data,
            None => &mut self.base,
        }
    }

    fn band(&self) -> Window {
        Window::new(0, self.top, self.width, self.top + self.rows)
    }

    /// Where drawing can reach: the band within the current clip.
    fn reach(&self) -> Window {
        match self.clips.last() {
            Some(Some(c)) => c.win,
            Some(None) | None => self.band(),
        }
    }

    // MARK: Clipping

    /// Clips everything drawn until the matching [`Canvas::pop_clip`] to the inside of `path`
    /// (mapped by `t`) under `rule`, within the clip already in force.
    pub fn push_clip(&mut self, path: &Path, t: &Transform, rule: FillRule) {
        let reach = self.reach();
        let mut flat = std::mem::take(&mut self.flat);
        let hit = !self.misses(path, t, 0.0, &reach);
        if hit {
            let _t = stages::start(stages::FLATTEN);
            path.flatten_into(t, self.tolerance, &mut flat);
        }
        self.clip_with(hit.then_some(Source::Flat(&flat)), rule, reach);
        self.flat = flat;
    }

    /// [`Canvas::push_clip`] with a recorded shape's edges.
    pub(crate) fn push_clip_edges(&mut self, edges: Edges, rule: FillRule) {
        let reach = self.reach();
        let hit = !misses(edges.bounds, 0.0, &reach);
        self.clip_with(hit.then_some(Source::Edges(edges)), rule, reach);
    }

    /// Pushes the clip of `source` (None: nothing) within `reach`.
    fn clip_with(&mut self, source: Option<Source>, rule: FillRule, reach: Window) {
        let _t = stages::start(stages::CLIP);
        let win = match source.map(|s| self.raster.fill_from(s, rule, reach, None, &mut self.cover)) {
            Some(Ok(Some(w))) => w,
            _ => Window::default(),
        };
        let mut data = std::mem::take(&mut self.cover);
        data.truncate(win.width() * win.height());
        if let Some(Some(outer)) = self.clips.last() {
            for (y, row) in (win.y0..win.y1).zip(data.chunks_exact_mut(win.width().max(1))) {
                clip_row(outer, y, win.x0, row);
            }
        }
        self.clips.push(Some(Arc::new(Clip { win, data })));
    }

    /// Ends the last clip pushed.
    pub fn pop_clip(&mut self) {
        self.clips.pop();
    }

    // MARK: Painting

    /// Fills `path` (mapped by `t`) under `rule` with `paint`.
    pub fn fill(&mut self, path: &Path, t: &Transform, rule: FillRule, paint: &dyn Shader, style: &Style) {
        let reach = self.reach();
        if self.misses(path, t, 0.0, &reach) {
            return;
        }
        let mut flat = std::mem::take(&mut self.flat);
        {
            let _t = stages::start(stages::FLATTEN);
            path.flatten_into(t, self.tolerance, &mut flat);
        }
        self.fill_with(Source::Flat(&flat), rule, reach, paint, style);
        self.flat = flat;
    }

    /// [`Canvas::fill`] with a recorded shape's edges.
    pub(crate) fn fill_edges(&mut self, edges: Edges, rule: FillRule, paint: &dyn Shader, style: &Style) {
        let reach = self.reach();
        if !misses(edges.bounds, 0.0, &reach) {
            self.fill_with(Source::Edges(edges), rule, reach, paint, style);
        }
    }

    fn fill_with(&mut self, source: Source, rule: FillRule, reach: Window, paint: &dyn Shader, style: &Style) {
        let _t = stages::start(stages::COVERAGE);
        let (mut raster, mut runs) = (std::mem::take(&mut self.raster), std::mem::take(&mut self.runs));
        let clip = self.clips.last().cloned().flatten();
        let opacity = style.opacity.clamp(0.0, 1.0);
        let mask = style.soft_mask.as_ref().filter(|m| m.top == self.top && m.width == self.width && m.values.len() == self.width * self.rows);
        // A solid colour put down normally, without a soft mask: straight from the runs.
        let solid = paint.solid().filter(|_| style.blend == Blend::Normal && mask.is_none() && !self.layers.last().is_some_and(|l| l.group.knockout));
        raster.runs(source, rule, reach, &mut runs, |y, row| {
            let _t = stages::start(stages::COMPOSE);
            match solid {
                Some(colour) => self.solid_row(y, row, colour, opacity, clip.as_deref()),
                None => self.paint_row(y, row, clip.as_deref(), paint, style),
            }
        });
        (self.raster, self.runs) = (raster, runs);
    }

    /// Strokes `path` (in user space, mapped to the device by `t`) with `paint`.
    pub fn stroke(&mut self, path: &Path, t: &Transform, stroke: &Stroke, paint: &dyn Shader, style: &Style) {
        let reach = self.reach();
        if self.misses(path, t, stroke.reach(t), &reach) {
            return;
        }
        let view = [reach.x0 as f64, reach.y0 as f64, reach.x1 as f64, reach.y1 as f64];
        let outline = {
            let _t = stages::start(stages::STROKE);
            stroke.outline_within(path, t, self.tolerance, Some(view))
        };
        self.fill(&outline, &Transform::IDENTITY, FillRule::NonZero, paint, style);
    }

    /// Whether `path` mapped by `t`, grown by `margin` device pixels, surely misses `reach`:
    /// a band draws only what touches its rows, the rest is skipped before any flattening.
    fn misses(&self, path: &Path, t: &Transform, margin: f64, reach: &Window) -> bool {
        if reach.is_empty() {
            return true;
        }
        let Some([x0, y0, x1, y1]) = path.bounds() else { return true };
        let corners = [Point::new(x0, y0), Point::new(x1, y0), Point::new(x0, y1), Point::new(x1, y1)].map(|p| t.apply(p));
        let (mut lo, mut hi) = (corners[0], corners[0]);
        for p in &corners[1..] {
            (lo.x, lo.y, hi.x, hi.y) = (lo.x.min(p.x), lo.y.min(p.y), hi.x.max(p.x), hi.y.max(p.y));
        }
        misses([lo.x, lo.y, hi.x, hi.y], margin, reach)
    }

    /// Composites a solid premultiplied `colour` (times `opacity`) normally onto the current
    /// group through a row's coverage `runs` and the clip.
    fn solid_row(&mut self, y: usize, runs: &[Run], colour: [f32; 4], opacity: f32, clip: Option<&Clip>) {
        let at = (y - self.top) * self.width;
        for r in runs {
            let (mut a, mut b) = (r.x0, r.x1);
            let clip = match clip {
                Some(c) => {
                    if y < c.win.y0 || y >= c.win.y1 {
                        return;
                    }
                    (a, b) = (a.max(c.win.x0), b.min(c.win.x1));
                    if a >= b {
                        continue;
                    }
                    Some(&c.data[(y - c.win.y0) * c.win.width() + a - c.win.x0..][..b - a])
                }
                None => None,
            };
            let span = at + a..at + b;
            match self.layers.last_mut() {
                Some(l) => solid_span(&mut l.data[span.clone()], l.alpha.as_mut().map(|v| &mut v[span.clone()]), Some(&mut l.shape[span]), r.cover, clip, colour, opacity),
                None if clip.is_none() => {
                    let k = opacity * r.cover;
                    self.solid_chunks(y - self.top, a, b, colour.map(|c| c * k));
                    self.touch(y - self.top, a, b);
                }
                None => {
                    self.unpack(y - self.top, a, b);
                    solid_span(&mut self.base[span], None, None, r.cover, clip, colour, opacity);
                    self.touch(y - self.top, a, b);
                }
            }
        }
    }

    /// Puts the premultiplied colour `s` over columns `a .. b` of band row `row` of `base`
    /// (`d = s + d * (1 - s[3])`, or `s` where it is opaque): chunks covered whole and of one
    /// colour stay one colour, worked out once.
    fn solid_chunks(&mut self, row: usize, a: usize, b: usize, s: [f32; 4]) {
        let (w, per) = (self.width, self.width.div_ceil(CHUNK));
        let opaque = s[3] == 1.0;
        let keep = 1.0 - s[3];
        let line = &mut self.base[row * w..(row + 1) * w];
        let chunks = &mut self.chunks[row * per..(row + 1) * per];
        let mut x = a;
        while x < b {
            let k = x / CHUNK;
            let (c0, c1) = (k * CHUNK, ((k + 1) * CHUNK).min(w));
            let mut end = c1.min(b);
            if x == c0 && end == c1 {
                // Opaque: what was there is gone (`b * 0` adds nothing to a finite colour).
                if opaque {
                    chunks[k] = Chunk::Solid(s);
                    x = end;
                    continue;
                }
                if let Chunk::Solid(c) = &mut chunks[k] {
                    *c = [s[0] + c[0] * keep, s[1] + c[1] * keep, s[2] + c[2] * keep, s[3] + c[3] * keep];
                    x = end;
                    continue;
                }
            } else if let Chunk::Solid(c) = chunks[k] {
                line[c0..c1].fill(c);
                chunks[k] = Chunk::Pixels;
            }
            // Pixels: on through the chunks after that hold pixels too (an opaque colour makes
            // those it covers whole one colour instead).
            while end < b && chunks[end / CHUNK] == Chunk::Pixels && !(opaque && (end + CHUNK).min(w) <= b) {
                end = (end + CHUNK).min(w).min(b);
            }
            if opaque {
                line[x..end].fill(s);
            } else {
                crate::kernels::solid(&mut line[x..end], s);
            }
            x = end;
        }
    }

    /// Composites `paint` onto the current group through a row's coverage `runs` and the clip.
    fn paint_row(&mut self, y: usize, runs: &[Run], clip: Option<&Clip>, paint: &dyn Shader, style: &Style) {
        let (Some(first), Some(last)) = (runs.first(), runs.last()) else { return };
        let (x0, width, top) = (first.x0, self.width, self.top);
        let opacity = style.opacity.clamp(0.0, 1.0);
        let mask = style.soft_mask.as_ref().filter(|m| m.top == top && m.width == width && m.values.len() == width * self.rows);
        let mut shaded = std::mem::take(&mut self.shaded);
        let mut row_cover = std::mem::take(&mut self.row_cover);
        let mut alphas = std::mem::take(&mut self.alphas);
        row_cover.clear();
        row_cover.resize(last.x1 - x0, 0.0);
        for r in runs {
            row_cover[r.x0 - x0..r.x1 - x0].fill(r.cover);
        }
        if let Some(c) = clip {
            clip_row(c, y, x0, &mut row_cover);
        }
        // Only the run between the first and last covered pixels.
        if let Some(a) = row_cover.iter().position(|&v| v > 0.0) {
            let b = row_cover.iter().rposition(|&v| v > 0.0).expect("one is covered") + 1;
            shaded.clear();
            match paint.solid() {
                Some(c) => shaded.resize(b - a, c),
                None => {
                    shaded.resize(b - a, [0.0; 4]);
                    paint.shade(x0 + a, y, &mut shaded);
                }
            }
            let at = (y - top) * width + x0 + a;
            alphas.clear();
            alphas.extend((0..b - a).map(|i| opacity * mask.map_or(1.0, |m| m.at(at + i))));
            self.composite_run(at, &row_cover[a..b], &shaded, &alphas, style.blend);
        }
        self.shaded = shaded;
        self.row_cover = row_cover;
        self.alphas = alphas;
    }

    /// Composites a run of premultiplied `colours` (scaled by `alphas`) with `shapes` onto the
    /// current group from band pixel `at`.
    fn composite_run(&mut self, at: usize, shapes: &[f32], colours: &[[f32; 4]], alphas: &[f32], blend: Blend) {
        let Some(layer) = self.layers.last_mut() else {
            let w = self.width.max(1);
            let (row, x) = (at / w, at % w);
            let end = at + shapes.len();
            for r in row..end.div_ceil(w) {
                // A run within one row (paint) or whole rows (a group).
                let (a, b) = (if r == row { x } else { 0 }, (end - r * w).min(w));
                self.unpack(r, a, b);
                self.touch(r, a, b);
            }
            put_run(&mut self.base[at..end], None, shapes, colours, alphas, blend);
            return;
        };
        let n = shapes.len();
        let data = &mut layer.data[at..at + n];
        if layer.group.knockout {
            let backdrop = layer.backdrop.as_ref().map(|b| &b[at..at + n]);
            for i in 0..n {
                let m = shapes[i];
                if m <= 0.0 {
                    continue;
                }
                let s = colours[i].map(|c| c * alphas[i]);
                let base = backdrop.map_or([0.0; 4], |b| b[i]);
                let o = compose(s, base, blend, Operator::SourceOver);
                data[i] = lerp4(data[i], o, m);
                if let Some(a) = &mut layer.alpha {
                    a[at + i] += (s[3] - a[at + i]) * m;
                }
                layer.shape[at + i] += (1.0 - layer.shape[at + i]) * m;
            }
            return;
        }
        put_run(data, layer.alpha.as_mut().map(|a| &mut a[at..at + n]), shapes, colours, alphas, blend);
        for (f, &m) in layer.shape[at..at + n].iter_mut().zip(shapes) {
            *f += (1.0 - *f) * m;
        }
    }

    // MARK: Groups

    /// Starts a transparency group: everything drawn until the matching [`Canvas::pop_group`]
    /// is composited as one element with `group.style`.
    pub fn push_group(&mut self, group: Group) {
        self.push_layer(group, None);
    }

    fn push_layer(&mut self, group: Group, set_aside: Option<Vec<Option<Arc<Clip>>>>) {
        let _t = stages::start(stages::GROUP);
        let n = self.width * self.rows;
        if self.layers.is_empty() && !group.isolated {
            self.unpack_all();
        }
        // The backdrop: the parent's own initial backdrop inside a knockout parent (its elements
        // all composite with that), else what the parent holds so far.
        let (data, backdrop, alpha) = if group.isolated {
            (vec![[0.0; 4]; n], None, None)
        } else {
            let b = match self.layers.last() {
                Some(p) if p.group.knockout => p.backdrop.clone().unwrap_or_else(|| vec![[0.0; 4]; n]),
                Some(p) => p.data.clone(),
                None => self.base.clone(),
            };
            (b.clone(), Some(b), Some(vec![0.0; n]))
        };
        self.layers.push(Layer { data, group, backdrop, alpha, shape: vec![0.0; n], set_aside });
    }

    /// Ends the last group and composites it onto the one it is in.
    pub fn pop_group(&mut self) {
        let _t = stages::start(stages::GROUP);
        let Some(layer) = self.layers.pop() else { return };
        if let Some(clips) = layer.set_aside {
            // A soft mask's group ended without making the mask: it draws nothing.
            self.clips = clips;
            return;
        }
        let n = layer.data.len();
        let style = &layer.group.style;
        let opacity = style.opacity.clamp(0.0, 1.0);
        let mask = style.soft_mask.as_ref().filter(|m| m.top == self.top && m.width == self.width && m.values.len() == n);
        // The group alone: its colour without the backdrop it started on, and its alpha.
        let alone: Vec<[f32; 4]> = match (&layer.backdrop, &layer.alpha) {
            (Some(b), Some(a)) if !layer.group.isolated => (0..n)
                .map(|i| {
                    let (c, ag) = (layer.data[i], a[i]);
                    let k = 1.0 - ag;
                    [(c[0] - b[i][0] * k).max(0.0), (c[1] - b[i][1] * k).max(0.0), (c[2] - b[i][2] * k).max(0.0), ag]
                })
                .collect(),
            _ => layer.data,
        };
        let alphas: Vec<f32> = (0..n).map(|i| opacity * mask.map_or(1.0, |m| m.at(i))).collect();
        let shapes = layer.shape;
        let blend = style.blend;
        // Composited with its shape; its colour already carries its coverage, so the source
        // is the colour over the shape (the shape's fraction is then put back by the lerp).
        let colours: Vec<[f32; 4]> = alone
            .iter()
            .zip(&shapes)
            .map(|(c, &f)| if f > 0.0 { c.map(|v| (v / f).min(1.0)) } else { [0.0; 4] })
            .collect();
        for start in (0..n).step_by(self.width.max(1)) {
            let end = (start + self.width).min(n);
            self.composite_run(start, &shapes[start..end], &colours[start..end], &alphas[start..end], blend);
        }
    }

    // MARK: Soft masks

    /// Starts drawing a soft mask's group: isolated, without the clips in force (push clips for
    /// it inside), until [`Canvas::end_soft_mask`].
    pub fn begin_soft_mask(&mut self) {
        let clips = std::mem::take(&mut self.clips);
        self.push_layer(Group { isolated: true, ..Group::default() }, Some(clips));
    }

    /// Ends the soft mask's group and makes the mask: `kind` of the group, through `transfer`
    /// (identity without one), clamped to 0..1. Without a soft mask begun, a mask of all 1.
    pub fn end_soft_mask(&mut self, kind: MaskKind, transfer: Option<&dyn Fn(f32) -> f32>) -> SoftMask {
        let _t = stages::start(stages::GROUP);
        let n = self.width * self.rows;
        let values: Vec<f32> = match self.layers.last() {
            Some(l) if l.set_aside.is_some() => {
                let layer = self.layers.pop().expect("just looked");
                self.clips = layer.set_aside.unwrap_or_default();
                layer
                    .data
                    .iter()
                    .map(|c| {
                        let v = match kind {
                            MaskKind::Alpha => c[3],
                            MaskKind::Luminosity(bc) => {
                                let k = 1.0 - c[3];
                                lum([c[0] + bc[0] * k, c[1] + bc[1] * k, c[2] + bc[2] * k])
                            }
                        };
                        transfer.map_or(v, |f| f(v)).clamp(0.0, 1.0)
                    })
                    .collect()
            }
            _ => vec![1.0; n],
        };
        SoftMask { top: self.top, width: self.width, values: values.into() }
    }
}

/// Draws a page `width × height` into `out` as 8-bit premultiplied RGBA (`width × height × 4`
/// bytes; as many rows as it holds): a band of `rows` rows at a time, `draw` replaying the
/// page's drawing onto each band, the bands spread over up to `threads` threads. A band holds
/// exactly what the whole page holds there, so the page is the same whatever the bands and
/// threads.
pub fn render_rgba8(width: usize, height: usize, rows: usize, threads: usize, draw: impl Fn(&mut Canvas) + Sync, out: &mut [u8]) {
    render_bands(width, height, rows, threads, out, |c, _| draw(c));
}

/// [`render_rgba8`] with each band's number handed to `draw` (`rows` at least 1).
pub(crate) fn render_bands(width: usize, height: usize, rows: usize, threads: usize, out: &mut [u8], draw: impl Fn(&mut Canvas, usize) + Sync) {
    if width == 0 || height == 0 {
        return;
    }
    let rows = rows.clamp(1, height);
    let n = (width * height * 4).min(out.len());
    let bands: Vec<Mutex<&mut [u8]>> = out[..n].chunks_mut(width * rows * 4).map(Mutex::new).collect();
    // A canvas a thread, its buffers kept from band to band.
    let canvases: Vec<Mutex<Option<Canvas>>> = (0..threads.clamp(1, bands.len())).map(|_| Mutex::new(None)).collect();
    dovo_base::threads::pipeline(bands.len(), canvases.len(), |band, thread| {
        let (top, mut c) = (band * rows, canvases[thread].lock().unwrap_or_else(PoisonError::into_inner));
        let c = c.get_or_insert_with(|| Canvas::new(width, top, 0));
        c.reset(top, rows.min(height - top));
        draw(c, band);
        c.to_rgba8(&mut bands[band].lock().unwrap_or_else(PoisonError::into_inner));
    });
}

/// Whether device bounds `b`, grown by `margin` pixels, surely miss `reach`. One pixel more than
/// the margin for rounding; non-finite bounds never miss here (the rasterizer refuses them).
fn misses(b: [f64; 4], margin: f64, reach: &Window) -> bool {
    let m = margin + 1.0;
    reach.is_empty() || b[3] + m < reach.y0 as f64 || b[1] - m > reach.y1 as f64 || b[2] + m < reach.x0 as f64 || b[0] - m > reach.x1 as f64
}

/// Values for row `y` from column `x0` on, times the clip's coverage there (0 outside it).
fn clip_row(c: &Clip, y: usize, x0: usize, row: &mut [f32]) {
    let (a, b) = (x0.max(c.win.x0), (x0 + row.len()).min(c.win.x1));
    if y < c.win.y0 || y >= c.win.y1 || a >= b {
        row.fill(0.0);
        return;
    }
    row[..a - x0].fill(0.0);
    row[b - x0..].fill(0.0);
    let cover = &c.data[(y - c.win.y0) * c.win.width() + a - c.win.x0..][..b - a];
    for (v, &k) in row[a - x0..b - x0].iter_mut().zip(cover) {
        *v *= k;
    }
}

#[inline(always)]
fn lerp4(a: [f32; 4], b: [f32; 4], t: f32) -> [f32; 4] {
    [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t]
}

/// Composites a solid premultiplied `colour` normally onto `data`: covered `cover` times `clip`
/// (when there is one), its alpha times `opacity`. `alpha` is a group's own alpha to keep up,
/// `shape` its shape. The same arithmetic as [`put_run`] with the colour, alpha and coverage
/// spread out.
#[inline]
fn solid_span(data: &mut [[f32; 4]], alpha: Option<&mut [f32]>, shape: Option<&mut [f32]>, cover: f32, clip: Option<&[f32]>, colour: [f32; 4], opacity: f32) {
    let put = |d: &mut [f32; 4], m: f32| {
        let k = opacity * m;
        let s = colour.map(|c| c * k);
        let keep = 1.0 - s[3];
        *d = [s[0] + d[0] * keep, s[1] + d[1] * keep, s[2] + d[2] * keep, s[3] + d[3] * keep];
        s[3]
    };
    match (clip, alpha, shape) {
        (None, None, None) => {
            let k = opacity * cover;
            let s = colour.map(|c| c * k);
            if s[3] == 1.0 {
                // Opaque: what was there is gone (`b * 0` adds nothing to a finite colour).
                data.fill(s);
            } else {
                crate::kernels::solid(data, s);
            }
        }
        (Some(clip), None, None) => crate::kernels::solid_masked(data, clip, cover, opacity, colour),
        (clip, mut alpha, mut shape) => {
            for i in 0..data.len() {
                let m = clip.map_or(cover, |c| cover * c[i]);
                // Nothing where it isn't covered (NaN included).
                if m.partial_cmp(&0.0) != Some(std::cmp::Ordering::Greater) {
                    continue;
                }
                let sa = put(&mut data[i], m);
                if let Some(a) = alpha.as_deref_mut() {
                    a[i] += sa * (1.0 - a[i]);
                }
                if let Some(f) = shape.as_deref_mut() {
                    f[i] += (1.0 - f[i]) * m;
                }
            }
        }
    }
}

/// Composites `colours` (scaled by `alphas`) onto `data` with `shapes`; `alpha` is a group's own
/// alpha to keep up.
fn put_run(data: &mut [[f32; 4]], mut alpha: Option<&mut [f32]>, shapes: &[f32], colours: &[[f32; 4]], alphas: &[f32], blend: Blend) {
    for i in 0..data.len() {
        let m = shapes[i];
        if m <= 0.0 {
            continue;
        }
        let k = alphas[i] * m;
        let s = colours[i].map(|c| c * k);
        let b = data[i];
        data[i] = if blend == Blend::Normal {
            let keep = 1.0 - s[3];
            [s[0] + b[0] * keep, s[1] + b[1] * keep, s[2] + b[2] * keep, s[3] + b[3] * keep]
        } else {
            compose(s, b, blend, Operator::SourceOver)
        };
        if let Some(a) = alpha.as_deref_mut() {
            a[i] += s[3] * (1.0 - a[i]);
        }
    }
}

#[cfg(test)]
mod tests;
