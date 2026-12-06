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

use std::sync::Arc;

use crate::blend::{Blend, Operator, compose, lum};
use crate::geom::{Point, Transform};
use crate::paint::Shader;
use crate::path::{Flat, Path, TOLERANCE};
use crate::raster::{FillRule, Rasterizer, Window};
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

/// One band of a page being drawn.
pub struct Canvas {
    width: usize,
    top: usize,
    rows: usize,
    tolerance: f64,
    base: Vec<[f32; 4]>,
    layers: Vec<Layer>,
    clips: Vec<Option<Arc<Clip>>>,
    raster: Rasterizer,
    flat: Flat,
    cover: Vec<f32>,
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
            layers: Vec::new(),
            clips: Vec::new(),
            raster: Rasterizer::default(),
            flat: Flat::default(),
            cover: Vec::new(),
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
        self.base.clear();
        self.base.resize(self.width * rows, [0.0; 4]);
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
    pub fn pixels(&self) -> &[[f32; 4]] {
        &self.base
    }

    /// The band as 8-bit premultiplied RGBA, `width × rows × 4` bytes.
    pub fn to_rgba8(&self, out: &mut [u8]) {
        for (px, o) in self.base.iter().zip(out.as_chunks_mut::<4>().0) {
            for c in 0..4 {
                o[c] = (px[c] * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
            }
        }
    }

    /// Fills the current group with a premultiplied colour, ignoring clips (a page's background).
    pub fn clear(&mut self, colour: [f32; 4]) {
        self.target().fill(colour);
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
        let win = if self.misses(path, t, 0.0, &reach) {
            Window::default()
        } else {
            path.flatten_into(t, self.tolerance, &mut self.flat);
            match self.raster.fill(&self.flat, rule, reach, None, &mut self.cover) {
                Ok(Some(w)) => w,
                _ => Window::default(),
            }
        };
        let mut data = std::mem::take(&mut self.cover);
        data.truncate(win.width() * win.height());
        if let Some(Some(outer)) = self.clips.last() {
            for y in win.y0..win.y1 {
                for x in win.x0..win.x1 {
                    data[(y - win.y0) * win.width() + x - win.x0] *= clip_at(outer, x, y);
                }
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
        path.flatten_into(t, self.tolerance, &mut self.flat);
        let mut cover = std::mem::take(&mut self.cover);
        if let Ok(Some(win)) = self.raster.fill(&self.flat, rule, reach, None, &mut cover) {
            self.paint(win, &cover, paint, style);
        }
        self.cover = cover;
    }

    /// Strokes `path` (in user space, mapped to the device by `t`) with `paint`.
    pub fn stroke(&mut self, path: &Path, t: &Transform, stroke: &Stroke, paint: &dyn Shader, style: &Style) {
        let reach = self.reach();
        if self.misses(path, t, stroke.reach(t), &reach) {
            return;
        }
        let view = [reach.x0 as f64, reach.y0 as f64, reach.x1 as f64, reach.y1 as f64];
        let outline = stroke.outline_within(path, t, self.tolerance, Some(view));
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
        // One pixel more than the margin for rounding; a non-finite box never misses here (the
        // rasterizer refuses it).
        let m = margin + 1.0;
        hi.y + m < reach.y0 as f64 || lo.y - m > reach.y1 as f64 || hi.x + m < reach.x0 as f64 || lo.x - m > reach.x1 as f64
    }

    /// Composites `paint` through coverage `cover` (over `win`) onto the current group.
    fn paint(&mut self, win: Window, cover: &[f32], paint: &dyn Shader, style: &Style) {
        let (w, width, top) = (win.width(), self.width, self.top);
        let clip = self.clips.last().cloned().flatten();
        let solid = paint.solid();
        let opacity = style.opacity.clamp(0.0, 1.0);
        let mask = style.soft_mask.as_ref().filter(|m| m.top == top && m.width == width && m.values.len() == width * self.rows);
        let mut shaded = std::mem::take(&mut self.shaded);
        let mut row_cover = std::mem::take(&mut self.row_cover);
        let mut alphas = std::mem::take(&mut self.alphas);
        row_cover.resize(w, 0.0);
        for y in win.y0..win.y1 {
            let src = &cover[(y - win.y0) * w..][..w];
            row_cover.copy_from_slice(src);
            if let Some(c) = &clip {
                for (i, v) in row_cover.iter_mut().enumerate() {
                    *v *= clip_at(c, win.x0 + i, y);
                }
            }
            // Only the run between the first and last covered pixels.
            let Some(a) = row_cover.iter().position(|&v| v > 0.0) else { continue };
            let b = row_cover.iter().rposition(|&v| v > 0.0).expect("one is covered") + 1;
            let colours: &[[f32; 4]] = match solid {
                Some(c) => {
                    shaded.clear();
                    shaded.resize(b - a, c);
                    &shaded
                }
                None => {
                    shaded.clear();
                    shaded.resize(b - a, [0.0; 4]);
                    paint.shade(win.x0 + a, y, &mut shaded);
                    &shaded
                }
            };
            let at = (y - top) * width + win.x0 + a;
            alphas.clear();
            alphas.extend((0..b - a).map(|i| opacity * mask.map_or(1.0, |m| m.at(at + i))));
            self.composite_run(at, &row_cover[a..b], colours, &alphas, style.blend);
        }
        self.shaded = shaded;
        self.row_cover = row_cover;
        self.alphas = alphas;
    }

    /// Composites a run of premultiplied `colours` (scaled by `alphas`) with `shapes` onto the
    /// current group from band pixel `at`.
    fn composite_run(&mut self, at: usize, shapes: &[f32], colours: &[[f32; 4]], alphas: &[f32], blend: Blend) {
        let Some(layer) = self.layers.last_mut() else {
            put_run(&mut self.base[at..at + shapes.len()], None, shapes, colours, alphas, blend);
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
        let n = self.width * self.rows;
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

/// A clip's coverage at device pixel `(x, y)`.
#[inline(always)]
fn clip_at(c: &Clip, x: usize, y: usize) -> f32 {
    if x < c.win.x0 || x >= c.win.x1 || y < c.win.y0 || y >= c.win.y1 { 0.0 } else { c.data[(y - c.win.y0) * c.win.width() + x - c.win.x0] }
}

#[inline(always)]
fn lerp4(a: [f32; 4], b: [f32; 4], t: f32) -> [f32; 4] {
    [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t]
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
