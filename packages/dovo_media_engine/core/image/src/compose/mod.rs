//! Compositing: one picture or a solid colour onto another through a blend mode and a
//! Porter-Duff operator, optionally through a coverage mask (shapes, glyphs, shadows).
//!
//! The arithmetic is the W3C's Compositing and Blending Level 1: with premultiplied source `s`
//! (alpha `αs`) and backdrop `b` (alpha `αb`), the source colour is first mixed with the blend
//! result, `Cs' = (1 - αb)·Cs + αb·B(Cb, Cs)`, then the operator's fractions give
//! `co = αs·Fa·Cs' + αb·Fb·Cb` and `αo = αs·Fa + αb·Fb`. Samples are worked on as f32 in 0..1,
//! straight or premultiplied as the picture's format says, 8 or 16 bits.
//!
//! The operator works within the source's rectangle (and mask); the destination outside it is
//! left as it is. A mask clips: each pixel moves from the destination toward the composited
//! result by its coverage. Opacity scales the source's alpha. A destination without alpha keeps
//! the colour as if composited over black; a gray destination keeps the result's luma (BT.709).

pub mod blur;
pub mod path;

pub use blur::drop_shadow;
pub use path::{FillRule, Mask, Path};

#[cfg(test)]
mod conformance;

use dovo_base::pixels::{Alpha, Layout, Picture, PictureRef};

use crate::raster::{OpError, Sample, alpha_index, rows_mut};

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

/// How a source is put down.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Paint {
    pub blend: Blend,
    pub operator: Operator,
    /// 0..1, scales the source's alpha.
    pub opacity: f32,
}

impl Default for Paint {
    fn default() -> Paint {
        Paint { blend: Blend::Normal, operator: Operator::SourceOver, opacity: 1.0 }
    }
}

/// A colour: straight RGBA in 0..1.
pub type Colour = [f32; 4];

#[inline(always)]
fn lum(c: [f32; 3]) -> f32 {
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
pub(crate) fn compose(s: [f32; 4], b: [f32; 4], blend: Blend, op: Operator) -> [f32; 4] {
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

/// Where a picture's samples are and how to read them as premultiplied RGBA.
#[derive(Clone, Copy)]
struct Io {
    channels: usize,
    order: [usize; 3],
    alpha: Option<usize>,
    premultiplied: bool,
    max: f32,
}

impl Io {
    fn of(p: &PictureRef<'_>) -> Result<Io, OpError> {
        let f = p.format;
        let order = match f.layout {
            Layout::Gray | Layout::GrayAlpha => [0, 0, 0],
            Layout::Rgb | Layout::Rgba => [0, 1, 2],
            Layout::Bgr | Layout::Bgra => [2, 1, 0],
            _ => return Err(OpError::Layout("gray or RGB pictures")),
        };
        Ok(Io { channels: f.layout.channels(), order, alpha: alpha_index(f.layout), premultiplied: f.alpha == Alpha::Premultiplied, max: f.max_value() as f32 })
    }

    #[inline(always)]
    fn load<T: Sample>(&self, px: &[T]) -> [f32; 4] {
        let k = 1.0 / self.max;
        let a = self.alpha.map_or(1.0, |i| px[i].to_f32() * k);
        let c = self.order.map(|i| px[i].to_f32() * k);
        if self.premultiplied { [c[0], c[1], c[2], a] } else { [c[0] * a, c[1] * a, c[2] * a, a] }
    }

    #[inline(always)]
    fn store<T: Sample>(&self, v: [f32; 4], px: &mut [T]) {
        let a = v[3].clamp(0.0, 1.0);
        let mut c = [v[0], v[1], v[2]];
        if self.alpha.is_some() && !self.premultiplied {
            let r = if a > 0.0 { 1.0 / a } else { 0.0 };
            c = c.map(|x| x * r);
        }
        let m = self.max;
        if self.channels <= 2 {
            px[0] = T::from_f32((0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) * m, m);
        } else {
            for (i, &o) in self.order.iter().enumerate() {
                px[o] = T::from_f32(c[i] * m, m);
            }
        }
        if let Some(i) = self.alpha {
            px[i] = T::from_f32(a * m, m);
        }
    }
}

/// The rectangle of the destination `(x0, y0, x1, y1)` a source of `w × h` at `(x, y)` covers.
fn overlap(dst_w: usize, dst_h: usize, x: isize, y: isize, w: usize, h: usize) -> Option<(usize, usize, usize, usize)> {
    let x0 = x.max(0) as usize;
    let y0 = y.max(0) as usize;
    let x1 = (x.saturating_add(w as isize)).clamp(0, dst_w as isize) as usize;
    let y1 = (y.saturating_add(h as isize)).clamp(0, dst_h as isize) as usize;
    (x0 < x1 && y0 < y1).then_some((x0, y0, x1, y1))
}

/// Runs `f(y, row)` on each destination row, rows in parallel; `row` holds every sample of the
/// row.
fn each_row(dst: &mut Picture, rows: (usize, usize), f: impl Fn(usize, RowMut<'_>) + Sync) -> Result<(), OpError> {
    let pixels = dst.width * (rows.1 - rows.0);
    match crate::raster::packed_mut(dst)? {
        crate::raster::PackedMut::U8(p) => {
            let stride = p.stride;
            rows_mut(&mut p.data[rows.0 * stride..], stride, rows.1 - rows.0, pixels, |y, row| f(rows.0 + y, RowMut::U8(row)));
        }
        crate::raster::PackedMut::U16(p) => {
            let stride = p.stride;
            rows_mut(&mut p.data[rows.0 * stride..], stride, rows.1 - rows.0, pixels, |y, row| f(rows.0 + y, RowMut::U16(row)));
        }
    }
    Ok(())
}

enum RowMut<'a> {
    U8(&'a mut [u8]),
    U16(&'a mut [u16]),
}

/// Composites `src` onto `dst` with its top left at `(x, y)`, through `mask` (in destination
/// coordinates) when given.
pub fn composite(dst: &mut Picture, src: &PictureRef<'_>, x: isize, y: isize, mask: Option<&Mask>, paint: Paint) -> Result<(), OpError> {
    let (di, si) = (Io::of(&dst.view())?, Io::of(src)?);
    let Some((x0, y0, x1, y1)) = overlap(dst.width, dst.height, x, y, src.width, src.height) else { return Ok(()) };
    let src_plane = crate::raster::packed(src)?;
    let opacity = paint.opacity.clamp(0.0, 1.0);
    let sx0 = (x0 as isize - x) as usize;
    if let (Some(kernel), crate::raster::Packed::U8(p)) = (Over8::of(&si, &di, mask, paint), src_plane) {
        return each_row(dst, (y0, y1), |yy, row| {
            let RowMut::U8(row) = row else { return };
            let s = &p.row((yy as isize - y) as usize)[sx0 * 4..][..(x1 - x0) * 4];
            crate::kernels::over8(s, kernel.src_pre, &mut row[x0 * di.channels..], di.channels, kernel.dst_pre, opacity);
        });
    }
    each_row(dst, (y0, y1), |yy, mut row| {
        let sy = (yy as isize - y) as usize;
        let mut s = vec![[0f32; 4]; x1 - x0];
        match src_plane {
            crate::raster::Packed::U8(p) => load_row(&si, &p.row(sy)[sx0 * si.channels..], &mut s),
            crate::raster::Packed::U16(p) => load_row(&si, &p.row(sy)[sx0 * si.channels..], &mut s),
        }
        if opacity < 1.0 {
            s.iter_mut().for_each(|v| *v = v.map(|c| c * opacity));
        }
        let cover = mask.map(|m| (x0..x1).map(|xx| m.at(xx as isize, yy as isize) as f32 / 255.0).collect::<Vec<_>>());
        put_row(&di, &mut row, x0, Source::Row(&s), cover.as_deref(), paint);
    })
}

/// The SIMD kernel's case: 8-bit RGB(A) with alpha over 8-bit RGB or RGBA in the same colour
/// order, plain source-over without a mask.
struct Over8 {
    src_pre: bool,
    dst_pre: bool,
}

impl Over8 {
    fn of(si: &Io, di: &Io, mask: Option<&Mask>, paint: Paint) -> Option<Over8> {
        let plain = mask.is_none() && paint.blend == Blend::Normal && paint.operator == Operator::SourceOver;
        let shapes = si.channels == 4 && si.alpha == Some(3) && (di.channels == 3 || di.alpha == Some(3)) && si.order == di.order;
        (plain && shapes && si.max == 255.0 && di.max == 255.0).then_some(Over8 { src_pre: si.premultiplied, dst_pre: di.premultiplied })
    }
}

/// Paints `colour` through `mask`'s coverage onto `dst`.
pub fn fill_mask(dst: &mut Picture, mask: &Mask, colour: Colour, paint: Paint) -> Result<(), OpError> {
    let di = Io::of(&dst.view())?;
    let Some((x0, y0, x1, y1)) = overlap(dst.width, dst.height, mask.x, mask.y, mask.width, mask.height) else { return Ok(()) };
    let a = colour[3].clamp(0.0, 1.0) * paint.opacity.clamp(0.0, 1.0);
    let s = [colour[0].clamp(0.0, 1.0) * a, colour[1].clamp(0.0, 1.0) * a, colour[2].clamp(0.0, 1.0) * a, a];
    each_row(dst, (y0, y1), |yy, mut row| {
        let mrow = &mask.data[(yy as isize - mask.y) as usize * mask.width..][..mask.width];
        let cover: Vec<f32> = (x0..x1).map(|xx| mrow[(xx as isize - mask.x) as usize] as f32 / 255.0).collect();
        put_row(&di, &mut row, x0, Source::Solid(s), Some(&cover), paint);
    })
}

/// What is composited along a row: premultiplied pixels, or one colour.
#[derive(Clone, Copy)]
enum Source<'a> {
    Row(&'a [[f32; 4]]),
    Solid([f32; 4]),
}

fn load_row<T: Sample>(io: &Io, samples: &[T], out: &mut [[f32; 4]]) {
    for (o, px) in out.iter_mut().zip(samples.chunks_exact(io.channels)) {
        *o = io.load(px);
    }
}

/// Composites `src` onto the row's pixels from `x0` on (as many as `cover` or the source has),
/// each moved toward the result by its coverage (full without `cover`).
fn put_row(io: &Io, row: &mut RowMut<'_>, x0: usize, src: Source<'_>, cover: Option<&[f32]>, paint: Paint) {
    match row {
        RowMut::U8(r) => put_row_t(io, r, x0, src, cover, paint),
        RowMut::U16(r) => put_row_t(io, r, x0, src, cover, paint),
    }
}

fn put_row_t<T: Sample>(io: &Io, row: &mut [T], x0: usize, src: Source<'_>, cover: Option<&[f32]>, paint: Paint) {
    // Fixed pixel sizes let the per-pixel indexing go unchecked.
    match io.channels {
        1 => put_row_n::<T, 1>(io, row, x0, src, cover, paint),
        2 => put_row_n::<T, 2>(io, row, x0, src, cover, paint),
        3 => put_row_n::<T, 3>(io, row, x0, src, cover, paint),
        _ => put_row_n::<T, 4>(io, row, x0, src, cover, paint),
    }
}

fn put_row_n<T: Sample, const N: usize>(io: &Io, row: &mut [T], x0: usize, src: Source<'_>, cover: Option<&[f32]>, paint: Paint) {
    let n = match (src, cover) {
        (Source::Row(s), _) => s.len(),
        (Source::Solid(_), Some(c)) => c.len(),
        (Source::Solid(_), None) => return,
    };
    let Some(pixels) = row.get_mut(x0 * N..(x0 + n) * N) else { return };
    let source_over = paint.blend == Blend::Normal && paint.operator == Operator::SourceOver;
    for (i, px) in pixels.as_chunks_mut::<N>().0.iter_mut().enumerate() {
        let m = cover.map_or(1.0, |c| c[i]);
        if m == 0.0 {
            continue;
        }
        let s = match src {
            Source::Row(r) => r[i],
            Source::Solid(c) => c,
        };
        let b = io.load(px);
        let o = if source_over {
            let k = 1.0 - s[3];
            [s[0] + b[0] * k, s[1] + b[1] * k, s[2] + b[2] * k, s[3] + b[3] * k]
        } else {
            compose(s, b, paint.blend, paint.operator)
        };
        let o = if m < 1.0 { [0, 1, 2, 3].map(|c| b[c] + (o[c] - b[c]) * m) } else { o };
        io.store(o, px);
    }
}

#[cfg(test)]
mod tests {
    use dovo_base::pixels::{Format, Limits};

    use super::*;

    /// The specification's formulas in f64 on straight colours, written out separately.
    mod model {
        use super::super::{Blend, Operator};

        fn lum(c: [f64; 3]) -> f64 {
            0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2]
        }

        fn clip(c: [f64; 3]) -> [f64; 3] {
            let l = lum(c);
            let n = c.iter().cloned().fold(f64::INFINITY, f64::min);
            let x = c.iter().cloned().fold(f64::NEG_INFINITY, f64::max);
            let mut c = c;
            if n < 0.0 {
                c = c.map(|v| l + (v - l) * l / (l - n));
            }
            if x > 1.0 {
                c = c.map(|v| l + (v - l) * (1.0 - l) / (x - l));
            }
            c
        }

        fn set_lum(c: [f64; 3], l: f64) -> [f64; 3] {
            let d = l - lum(c);
            clip(c.map(|v| v + d))
        }

        fn sat(c: [f64; 3]) -> f64 {
            c.iter().cloned().fold(f64::NEG_INFINITY, f64::max) - c.iter().cloned().fold(f64::INFINITY, f64::min)
        }

        fn set_sat(c: [f64; 3], s: f64) -> [f64; 3] {
            let mut idx = [0usize, 1, 2];
            idx.sort_by(|&a, &b| c[a].total_cmp(&c[b]));
            let (lo, mid, hi) = (idx[0], idx[1], idx[2]);
            let mut out = [0.0; 3];
            if c[hi] > c[lo] {
                out[mid] = (c[mid] - c[lo]) * s / (c[hi] - c[lo]);
                out[hi] = s;
            }
            out
        }

        fn one(blend: Blend, cb: f64, cs: f64) -> f64 {
            let multiply = |b: f64, s: f64| b * s;
            let screen = |b: f64, s: f64| b + s - b * s;
            let hard = |b: f64, s: f64| if s <= 0.5 { multiply(b, 2.0 * s) } else { screen(b, 2.0 * s - 1.0) };
            match blend {
                Blend::Normal => cs,
                Blend::Multiply => multiply(cb, cs),
                Blend::Screen => screen(cb, cs),
                Blend::Overlay => hard(cs, cb),
                Blend::Darken => cb.min(cs),
                Blend::Lighten => cb.max(cs),
                Blend::ColorDodge => match () {
                    _ if cb == 0.0 => 0.0,
                    _ if cs == 1.0 => 1.0,
                    _ => (cb / (1.0 - cs)).min(1.0),
                },
                Blend::ColorBurn => match () {
                    _ if cb == 1.0 => 1.0,
                    _ if cs == 0.0 => 0.0,
                    _ => 1.0 - ((1.0 - cb) / cs).min(1.0),
                },
                Blend::HardLight => hard(cb, cs),
                Blend::SoftLight => {
                    if cs <= 0.5 {
                        cb - (1.0 - 2.0 * cs) * cb * (1.0 - cb)
                    } else {
                        let d = if cb <= 0.25 { ((16.0 * cb - 12.0) * cb + 4.0) * cb } else { cb.sqrt() };
                        cb + (2.0 * cs - 1.0) * (d - cb)
                    }
                }
                Blend::Difference => (cb - cs).abs(),
                Blend::Exclusion => cb + cs - 2.0 * cb * cs,
                _ => unreachable!(),
            }
        }

        fn mix(blend: Blend, cb: [f64; 3], cs: [f64; 3]) -> [f64; 3] {
            match blend {
                Blend::Hue => set_lum(set_sat(cs, sat(cb)), lum(cb)),
                Blend::Saturation => set_lum(set_sat(cb, sat(cs)), lum(cb)),
                Blend::Color => set_lum(cs, lum(cb)),
                Blend::Luminosity => set_lum(cb, lum(cs)),
                _ => [0, 1, 2].map(|i| one(blend, cb[i], cs[i])),
            }
        }

        /// Straight RGBA source over straight RGBA backdrop: straight RGBA.
        pub fn composite(s: [f64; 4], b: [f64; 4], blend: Blend, op: Operator) -> [f64; 4] {
            let (a_s, a_b) = (s[3], b[3]);
            let (cs, cb) = ([s[0], s[1], s[2]], [b[0], b[1], b[2]]);
            let m = mix(blend, cb, cs);
            let cs2 = [0, 1, 2].map(|i| (1.0 - a_b) * cs[i] + a_b * m[i]);
            let (fa, fb) = match op {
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
            };
            let mut co = [0, 1, 2].map(|i| a_s * fa * cs2[i] + a_b * fb * cb[i]);
            let mut ao = a_s * fa + a_b * fb;
            if op == Operator::Lighter {
                co = co.map(|v| v.min(1.0));
                ao = ao.min(1.0);
            }
            if ao > 0.0 { [co[0] / ao, co[1] / ao, co[2] / ao, ao] } else { [0.0; 4] }
        }
    }

    fn noise(n: usize, seed: u32) -> Vec<u8> {
        let mut x = seed;
        (0..n)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                // Plenty of the edge values 0 and 255 too.
                match x % 7 {
                    0 => 0,
                    1 => 255,
                    _ => (x >> 8) as u8,
                }
            })
            .collect()
    }

    /// How far a stored straight pixel may be from the model's: the colour of a nearly
    /// transparent result is uncertain by the alpha's rounding over the alpha itself.
    fn allowed(a: f64) -> f64 {
        1.01 + if a > 0.0 { 0.5 / a } else { 255.0 }
    }

    #[test]
    fn every_blend_and_operator_matches_the_specification() {
        let n = 4096;
        let (sd, bd) = (noise(n * 4, 7), noise(n * 4, 99));
        let src = Picture::from_u8(n, 1, Format::new(Layout::Rgba, 8), sd.clone()).unwrap();
        for blend in Blend::ALL {
            for op in Operator::ALL {
                let mut dst = Picture::from_u8(n, 1, Format::new(Layout::Rgba, 8), bd.clone()).unwrap();
                composite(&mut dst, &src.view(), 0, 0, None, Paint { blend, operator: op, opacity: 1.0 }).unwrap();
                let got = dst.plane_u8(0).unwrap().row(0).to_vec();
                for i in 0..n {
                    let f = |d: &[u8]| [0, 1, 2, 3].map(|c| d[i * 4 + c] as f64 / 255.0);
                    let want = model::composite(f(&sd), f(&bd), blend, op);
                    let tol = allowed(want[3]);
                    for c in 0..4 {
                        let d = (got[i * 4 + c] as f64 - want[c] * 255.0).abs();
                        assert!(d <= if c == 3 { 0.51 } else { tol }, "{blend:?} {op:?} pixel {i} channel {c}: {} against {}", got[i * 4 + c], want[c] * 255.0);
                    }
                }
            }
        }
    }

    #[test]
    fn layouts_depths_masks_and_opacity() {
        // 16-bit premultiplied BGRA destination, RGB source at an offset, half opacity, a mask.
        let (w, h) = (16, 8);
        let src = Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), noise(w * h * 3, 3)).unwrap();
        let base: Vec<u16> = noise(w * h * 4, 5).iter().map(|&v| v as u16 * 257).collect();
        let mut fmt = Format::new(Layout::Bgra, 16);
        fmt.alpha = Alpha::Premultiplied;
        // Premultiplied input must have colour ≤ alpha.
        let base: Vec<u16> = base.as_chunks::<4>().0.iter().flat_map(|p| [p[0].min(p[3]), p[1].min(p[3]), p[2].min(p[3]), p[3]]).collect();
        let mut dst = Picture::from_u16(w, h, fmt, base.clone()).unwrap();
        let mask = Mask::new(2, 1, 6, 3, (0..18).map(|i| (i * 15) as u8).collect()).unwrap();
        let paint = Paint { blend: Blend::Multiply, operator: Operator::SourceOver, opacity: 0.5 };
        composite(&mut dst, &src.view(), 3, -2, Some(&mask), paint).unwrap();
        let got = dst.plane_u16(0).unwrap();
        let sp = src.plane_u8(0).unwrap();
        for y in 0..h {
            for x in 0..w {
                let b = &base[(y * w + x) * 4..][..4];
                let a_b = b[3] as f64 / 65535.0;
                let bs = if a_b > 0.0 { [b[2], b[1], b[0]].map(|v| v as f64 / 65535.0 / a_b) } else { [0.0; 3] };
                let m = mask.at(x as isize, y as isize) as f64 / 255.0;
                let (sx, sy) = (x as isize - 3, y as isize + 2);
                let inside = sx >= 0 && (sx as usize) < w && (sy as usize) < h;
                let want = if inside && m > 0.0 {
                    let s = &sp.row(sy as usize)[sx as usize * 3..][..3];
                    let o = model::composite(
                        [s[0] as f64 / 255.0, s[1] as f64 / 255.0, s[2] as f64 / 255.0, 0.5],
                        [bs[0], bs[1], bs[2], a_b],
                        Blend::Multiply,
                        Operator::SourceOver,
                    );
                    let pre = |c: [f64; 4]| [c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3]];
                    let (o, bb) = (pre(o), pre([bs[0], bs[1], bs[2], a_b]));
                    [0, 1, 2, 3].map(|i| bb[i] + (o[i] - bb[i]) * m)
                } else {
                    [b[2], b[1], b[0], b[3]].map(|v| v as f64 / 65535.0)
                };
                let px = &got.row(y)[x * 4..][..4];
                let have = [px[2], px[1], px[0], px[3]].map(|v| v as f64 / 65535.0);
                for c in 0..4 {
                    assert!((have[c] - want[c]).abs() * 65535.0 <= 1.5, "({x}, {y}) channel {c}: {} against {}", have[c] * 65535.0, want[c] * 65535.0);
                }
            }
        }
    }

    #[test]
    fn simd_source_over_twin() {
        // Every case the kernel takes, against the scalar path, at lengths around its 16 pixels.
        for (dst_layout, src_pre, dst_pre) in [
            (Layout::Rgba, false, false),
            (Layout::Rgba, true, false),
            (Layout::Rgba, false, true),
            (Layout::Rgba, true, true),
            (Layout::Rgb, false, false),
            (Layout::Rgb, true, false),
        ] {
            for (n, opacity) in [(1, 1.0), (15, 0.37), (16, 1.0), (17, 0.5), (1000, 1.0), (4099, 0.81)] {
                let alpha = |pre: bool| if pre { Alpha::Premultiplied } else { Alpha::Straight };
                let mut sf = Format::new(Layout::Rgba, 8);
                sf.alpha = alpha(src_pre);
                let mut df = Format::new(dst_layout, 8);
                if dst_layout == Layout::Rgba {
                    df.alpha = alpha(dst_pre);
                }
                // Premultiplied colour no more than alpha.
                let legal = |d: Vec<u8>, pre: bool, ch: usize| -> Vec<u8> {
                    if !pre || ch == 3 {
                        return d;
                    }
                    d.as_chunks::<4>().0.iter().flat_map(|p| [p[0].min(p[3]), p[1].min(p[3]), p[2].min(p[3]), p[3]]).collect()
                };
                let ch = dst_layout.channels();
                let src = Picture::from_u8(n, 1, sf, legal(noise(n * 4, n as u32 + 1), src_pre, 4)).unwrap();
                let base = legal(noise(n * ch, n as u32 * 3 + 7), dst_pre, ch);
                let mut got = Picture::from_u8(n, 1, df, base.clone()).unwrap();
                composite(&mut got, &src.view(), 0, 0, None, Paint { opacity, ..Paint::default() }).unwrap();
                let (si, di) = (Io::of(&src.view()).unwrap(), Io::of(&got.view()).unwrap());
                assert!(Over8::of(&si, &di, None, Paint::default()).is_some());
                let mut s = vec![[0f32; 4]; n];
                load_row(&si, src.plane_u8(0).unwrap().row(0), &mut s);
                if opacity < 1.0 {
                    s.iter_mut().for_each(|v| *v = v.map(|c| c * opacity));
                }
                let mut want = base;
                put_row(&di, &mut RowMut::U8(&mut want), 0, Source::Row(&s), None, Paint::default());
                assert_eq!(got.plane_u8(0).unwrap().row(0), &want[..], "{dst_layout:?} {src_pre} {dst_pre} {n}");
            }
        }
    }

    #[test]
    fn solid_fills_through_masks_and_gray_destinations() {
        let mut g = Picture::new(8, 8, Format::new(Layout::Gray, 8), &Limits::DEFAULT).unwrap();
        let m = Path::ellipse(4.0, 4.0, 3.0, 3.0).fill(FillRule::NonZero, 8, 8, &Limits::DEFAULT).unwrap();
        fill_mask(&mut g, &m, [1.0, 1.0, 1.0, 1.0], Paint::default()).unwrap();
        let p = g.plane_u8(0).unwrap();
        assert_eq!(p.row(4)[4], 255);
        assert_eq!(p.row(0)[0], 0);
        assert!(p.row(1)[4] > 0 && p.row(1)[4] < 255);
        // Red over gray keeps the luma.
        let mut g2 = Picture::new(1, 1, Format::new(Layout::Gray, 8), &Limits::DEFAULT).unwrap();
        fill_mask(&mut g2, &Mask::new(0, 0, 1, 1, vec![255]).unwrap(), [1.0, 0.0, 0.0, 1.0], Paint::default()).unwrap();
        assert_eq!(g2.plane_u8(0).unwrap().row(0)[0], 54);
        // CMYK is refused.
        let mut c = Picture::new(1, 1, Format::new(Layout::Cmyk, 8), &Limits::DEFAULT).unwrap();
        assert!(fill_mask(&mut c, &m, [1.0; 4], Paint::default()).is_err());
    }
}
