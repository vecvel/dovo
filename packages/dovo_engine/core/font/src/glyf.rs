//! TrueType outlines (`glyf` and `loca`): simple glyphs of quadratic contours and composite
//! glyphs built from transformed components, with `gvar` deltas for variable fonts.

use crate::error::{Error, Result};
use crate::parse::{Reader, i16_at, u16_at, u32_at};
use crate::var::gvar::Gvar;
use dovo_base::outline::OutlineSink;

#[derive(Clone, Copy, Debug)]
pub struct Glyf<'a> {
    loca: &'a [u8],
    glyf: &'a [u8],
    long: bool,
    num_glyphs: u16,
}

/// Components may nest this deep (fonts in use stay below 8).
const MAX_DEPTH: usize = 16;
/// Points of one glyph, components included.
const MAX_POINTS: usize = 1 << 20;

/// The horizontal and vertical metrics a glyph's phantom points are made from.
#[derive(Clone, Copy, Debug, Default)]
pub struct PhantomMetrics {
    pub advance: f32,
    pub side_bearing: f32,
    pub vertical_advance: f32,
    pub top_bearing: f32,
}

/// A glyph's points after components and variations: contours of (x, y, on-curve) points.
#[derive(Clone, Debug, Default)]
pub struct Points {
    pub points: Vec<(f32, f32)>,
    pub on_curve: Vec<bool>,
    /// The last point index of each contour.
    pub ends: Vec<usize>,
    /// The four phantom points after variations: horizontal origin and advance, vertical origin
    /// and advance.
    pub phantom: [(f32, f32); 4],
    /// Scratch for the flags of the simple glyph being read.
    flags: Vec<u8>,
}

const ARG_WORDS: u16 = 0x0001;
const ARGS_ARE_XY: u16 = 0x0002;
const HAVE_SCALE: u16 = 0x0008;
const MORE_COMPONENTS: u16 = 0x0020;
const HAVE_XY_SCALE: u16 = 0x0040;
const HAVE_2X2: u16 = 0x0080;
const SCALED_OFFSET: u16 = 0x0800;
const UNSCALED_OFFSET: u16 = 0x1000;

struct Component {
    glyph: u16,
    flags: u16,
    arg1: i32,
    arg2: i32,
    /// [xx, xy, yx, yy]: x' = xx·x + yx·y, y' = xy·x + yy·y.
    matrix: [f32; 4],
}

impl<'a> Glyf<'a> {
    pub fn parse(loca: &'a [u8], glyf: &'a [u8], index_to_loc_format: i16, num_glyphs: u16) -> Result<Glyf<'a>> {
        let long = match index_to_loc_format {
            0 => false,
            1 => true,
            _ => return Err(Error::Malformed("indexToLocFormat")),
        };
        // Some fonts end `loca` early; glyphs past it read as empty.
        Ok(Glyf { loca, glyf, long, num_glyphs })
    }

    /// The glyph's data, empty for a glyph without contours.
    pub fn data(&self, glyph: u16) -> Result<&'a [u8]> {
        if glyph >= self.num_glyphs {
            return Err(Error::NoGlyph);
        }
        let g = glyph as usize;
        let (a, b) = if self.long {
            match (u32_at(self.loca, g * 4), u32_at(self.loca, g * 4 + 4)) {
                (Ok(a), Ok(b)) => (a as usize, b as usize),
                _ => return Ok(&[]),
            }
        } else {
            match (u16_at(self.loca, g * 2), u16_at(self.loca, g * 2 + 2)) {
                (Ok(a), Ok(b)) => (a as usize * 2, b as usize * 2),
                _ => return Ok(&[]),
            }
        };
        if b <= a {
            return Ok(&[]);
        }
        // A glyph that runs past `glyf` is cut to it (common in fonts with a padded last glyph).
        if a >= self.glyf.len() {
            return Err(Error::Malformed("loca offset past glyf"));
        }
        Ok(&self.glyf[a..b.min(self.glyf.len())])
    }

    /// The glyph's bounding box from its header: (xMin, yMin, xMax, yMax), None if empty.
    pub fn header_box(&self, glyph: u16) -> Result<Option<[i16; 4]>> {
        let d = self.data(glyph)?;
        if d.is_empty() {
            return Ok(None);
        }
        Ok(Some([i16_at(d, 2)?, i16_at(d, 4)?, i16_at(d, 6)?, i16_at(d, 8)?]))
    }

    /// The component glyph ids of a composite glyph (empty for a simple one).
    pub fn components(&self, glyph: u16) -> Result<Vec<u16>> {
        let d = self.data(glyph)?;
        if d.len() < 10 || i16_at(d, 0)? >= 0 {
            return Ok(Vec::new());
        }
        Ok(read_components(d)?.into_iter().map(|c| c.glyph).collect())
    }

    /// The glyph's points with components resolved and `gvar` deltas at `coords` applied, placed
    /// so the horizontal origin (phantom point 1, at xMin − left side bearing before variations)
    /// is at x = 0, where TrueType rasterizers put it.
    pub fn points(&self, glyph: u16, coords: &[i16], gvar: Option<&Gvar>, metrics: &dyn Fn(u16) -> PhantomMetrics) -> Result<Points> {
        let mut out = Points::default();
        self.points_into(glyph, coords, gvar, metrics, &mut out)?;
        Ok(out)
    }

    /// `points` into `out` (cleared first), reusing its buffers.
    fn points_into(&self, glyph: u16, coords: &[i16], gvar: Option<&Gvar>, metrics: &dyn Fn(u16) -> PhantomMetrics, out: &mut Points) -> Result<()> {
        out.points.clear();
        out.on_curve.clear();
        out.ends.clear();
        self.load(glyph, coords, gvar, metrics, 0, out)?;
        let origin = out.phantom[0].0;
        if origin != 0.0 {
            for p in out.points.iter_mut().chain(out.phantom.iter_mut()) {
                p.0 -= origin;
            }
        }
        Ok(())
    }

    fn load(
        &self,
        glyph: u16,
        coords: &[i16],
        gvar: Option<&Gvar>,
        metrics: &dyn Fn(u16) -> PhantomMetrics,
        depth: usize,
        out: &mut Points,
    ) -> Result<()> {
        if depth > MAX_DEPTH {
            return Err(Error::Limit("component depth"));
        }
        let d = self.data(glyph)?;
        let m = metrics(glyph);
        let x_min = if d.len() >= 10 { i16_at(d, 2)? as f32 } else { 0.0 };
        let y_max = if d.len() >= 10 { i16_at(d, 8)? as f32 } else { 0.0 };
        // A simple glyph's origin is at xMin − left side bearing (the platform rasterizers honour
        // an `hmtx` side bearing that disagrees with the outline); a composite's at 0, its
        // components placed by their offsets alone.
        let composite = d.len() >= 10 && i16_at(d, 0)? < 0;
        let pp1x = if composite { 0.0 } else { x_min - m.side_bearing };
        let pp3y = y_max + m.top_bearing;
        let mut phantom = [(pp1x, 0.0), (pp1x + m.advance, 0.0), (0.0, pp3y), (0.0, pp3y - m.vertical_advance)];
        let vary = gvar.filter(|_| coords.iter().any(|&c| c != 0));

        if d.len() < 10 {
            // An empty glyph: only its phantom points vary.
            if let Some(g) = vary {
                let base = phantom;
                let mut deltas = [(0.0f32, 0.0f32); 4];
                g.apply(glyph, coords, &base, &[], &mut deltas)?;
                for (p, dl) in phantom.iter_mut().zip(deltas) {
                    p.0 += dl.0;
                    p.1 += dl.1;
                }
            }
            out.phantom = phantom;
            return Ok(());
        }
        let contours = i16_at(d, 0)?;
        if contours >= 0 {
            let start = out.points.len();
            let first_contour = out.ends.len();
            read_simple(d, contours as usize, out)?;
            if let Some(g) = vary {
                let n = out.points.len() - start;
                let mut pts: Vec<(f32, f32)> = out.points[start..].to_vec();
                pts.extend_from_slice(&phantom);
                let ends: Vec<usize> = out.ends[first_contour..].iter().map(|e| e - start).collect();
                let mut deltas = vec![(0.0f32, 0.0f32); n + 4];
                g.apply(glyph, coords, &pts, &ends, &mut deltas)?;
                for (p, dl) in out.points[start..].iter_mut().chain(phantom.iter_mut()).zip(&deltas) {
                    p.0 += dl.0;
                    p.1 += dl.1;
                }
            }
            // A simple glyph's origin is phantom point 1 (as varied), also as a component.
            let origin = phantom[0].0;
            if origin != 0.0 {
                for p in out.points[start..].iter_mut().chain(phantom.iter_mut()) {
                    p.0 -= origin;
                }
            }
            whole_units(&mut out.points[start..], depth, gvar.is_some());
            out.phantom = phantom;
            return Ok(());
        }

        let mut comps = read_components(d)?;
        if let Some(g) = vary {
            // One "point" per component (its offset) plus the phantoms; only offsets given as
            // x/y values vary.
            let n = comps.len();
            let mut pts: Vec<(f32, f32)> = comps.iter().map(|c| (c.arg1 as f32, c.arg2 as f32)).collect();
            pts.extend_from_slice(&phantom);
            let mut deltas = vec![(0.0f32, 0.0f32); n + 4];
            g.apply(glyph, coords, &pts, &[], &mut deltas)?;
            for (c, dl) in comps.iter_mut().zip(&deltas) {
                if c.flags & ARGS_ARE_XY != 0 {
                    c.arg1 = whole(c.arg1 as f32 + dl.0) as i32;
                    c.arg2 = whole(c.arg2 as f32 + dl.1) as i32;
                }
            }
            for (p, dl) in phantom.iter_mut().zip(&deltas[n..]) {
                p.0 += dl.0;
                p.1 += dl.1;
            }
        }
        let first = out.points.len();
        for c in &comps {
            let start = out.points.len();
            let mut sub = Points {
                points: std::mem::take(&mut out.points),
                on_curve: std::mem::take(&mut out.on_curve),
                ends: std::mem::take(&mut out.ends),
                phantom: [(0.0, 0.0); 4],
                flags: std::mem::take(&mut out.flags),
            };
            let r = self.load(c.glyph, coords, gvar, metrics, depth + 1, &mut sub);
            out.points = sub.points;
            out.on_curve = sub.on_curve;
            out.ends = sub.ends;
            out.flags = sub.flags;
            r?;
            let [xx, xy, yx, yy] = c.matrix;
            let transformed = c.flags & (HAVE_SCALE | HAVE_XY_SCALE | HAVE_2X2) != 0;
            if transformed {
                // A variable font's composites are assembled in whole font units (see
                // `whole_units`), each product of the transform rounded on its own.
                let integral = gvar.is_some();
                for p in &mut out.points[start..] {
                    *p = if integral {
                        (whole_product(xx, p.0) + whole_product(yx, p.1), whole_product(xy, p.0) + whole_product(yy, p.1))
                    } else {
                        (xx * p.0 + yx * p.1, xy * p.0 + yy * p.1)
                    };
                }
            }
            let (mut dx, mut dy);
            if c.flags & ARGS_ARE_XY != 0 {
                dx = c.arg1 as f32;
                dy = c.arg2 as f32;
                if transformed && c.flags & SCALED_OFFSET != 0 && c.flags & UNSCALED_OFFSET == 0 {
                    (dx, dy) = (whole_product(xx, dx) + whole_product(yx, dy), whole_product(xy, dx) + whole_product(yy, dy));
                }
            } else {
                // Point matching: the component's point arg2 lands on the parent's point arg1.
                let parent = c.arg1 as usize;
                let child = start + c.arg2 as usize;
                if parent >= start || child >= out.points.len() {
                    return Err(Error::Malformed("composite anchor point"));
                }
                dx = out.points[parent].0 - out.points[child].0;
                dy = out.points[parent].1 - out.points[child].1;
            }
            if dx != 0.0 || dy != 0.0 {
                for p in &mut out.points[start..] {
                    p.0 += dx;
                    p.1 += dy;
                }
            }
            if out.points.len() > MAX_POINTS {
                return Err(Error::Limit("glyph points"));
            }
        }
        whole_units(&mut out.points[first..], depth, gvar.is_some());
        out.phantom = phantom;
        Ok(())
    }

    /// Draws the glyph into `sink` (font units, y up) and returns its varied phantom points.
    pub fn outline(
        &self,
        glyph: u16,
        coords: &[i16],
        gvar: Option<&Gvar>,
        metrics: &dyn Fn(u16) -> PhantomMetrics,
        sink: &mut dyn OutlineSink,
    ) -> Result<[(f32, f32); 4]> {
        // The buffers of the thread's last glyph are reused (a sink that draws another glyph
        // meanwhile gets fresh ones).
        thread_local!(static SCRATCH: std::cell::Cell<Points> = std::cell::Cell::new(Points::default()));
        let mut p = SCRATCH.with(|s| s.take());
        let r = self.points_into(glyph, coords, gvar, metrics, &mut p);
        if r.is_ok() {
            emit(&p, sink);
        }
        let phantom = p.phantom;
        SCRATCH.with(|s| s.set(p));
        r.map(|_| phantom)
    }
}

/// In a variable font, a glyph loaded as a component lands on whole font units once its own
/// variations and components are applied, and so do transformed components, as the platform
/// rasterizers assemble them; the glyph being drawn keeps fractional deltas, and a static font's
/// composites keep fractional transforms.
fn whole_units(points: &mut [(f32, f32)], depth: usize, variable: bool) {
    if variable && depth > 0 {
        for p in points {
            *p = (whole(p.0), whole(p.1));
        }
    }
}

/// Rounds to a whole font unit, halves away from zero, as fixed-point rasterizers do.
fn whole(v: f32) -> f32 {
    v.round()
}

/// A transform coefficient times a coordinate, rounded to a whole unit, halves up, as the
/// platform's fixed-point multiply does (in f64: an F2Dot14 times a 16-bit coordinate needs more
/// than f32's 24 bits).
fn whole_product(k: f32, v: f32) -> f32 {
    (k as f64 * v as f64 + 0.5).floor() as f32
}

fn read_simple(d: &[u8], contours: usize, out: &mut Points) -> Result<()> {
    let mut r = Reader::at(d, 10)?;
    let base = out.points.len();
    let mut last_end: Option<usize> = None;
    for _ in 0..contours {
        let e = r.u16()? as usize;
        // Ends must not decrease; a repeated end is an empty contour.
        if last_end.is_some_and(|l| e < l) {
            return Err(Error::Malformed("contour end points"));
        }
        last_end = Some(e);
        out.ends.push(base + e);
    }
    let n = last_end.map_or(0, |e| e + 1);
    if base + n > MAX_POINTS {
        return Err(Error::Limit("glyph points"));
    }
    let instructions = r.u16()? as usize;
    r.skip(instructions)?;
    // The flags go into `flags` (kept with the points' buffers), then x into the points and y
    // onto them.
    out.flags.clear();
    while out.flags.len() < n {
        let f = r.u8()?;
        out.flags.push(f);
        if f & 0x08 != 0 {
            let repeat = r.u8()? as usize;
            let k = repeat.min(n - out.flags.len());
            out.flags.extend(std::iter::repeat_n(f, k));
        }
    }
    out.points.reserve(n);
    out.on_curve.reserve(n);
    let mut v = 0i32;
    for &f in &out.flags {
        if f & 0x02 != 0 {
            let b = r.u8()? as i32;
            v += if f & 0x10 != 0 { b } else { -b };
        } else if f & 0x10 == 0 {
            v += r.i16()? as i32;
        }
        out.points.push((v as f32, 0.0));
        out.on_curve.push(f & 1 != 0);
    }
    v = 0;
    for (p, &f) in out.points[base..].iter_mut().zip(&out.flags) {
        if f & 0x04 != 0 {
            let b = r.u8()? as i32;
            v += if f & 0x20 != 0 { b } else { -b };
        } else if f & 0x20 == 0 {
            v += r.i16()? as i32;
        }
        p.1 = v as f32;
    }
    Ok(())
}

fn read_components(d: &[u8]) -> Result<Vec<Component>> {
    let mut r = Reader::at(d, 10)?;
    let mut comps = Vec::new();
    loop {
        let flags = r.u16()?;
        let glyph = r.u16()?;
        let (arg1, arg2) = if flags & ARG_WORDS != 0 {
            if flags & ARGS_ARE_XY != 0 { (r.i16()? as i32, r.i16()? as i32) } else { (r.u16()? as i32, r.u16()? as i32) }
        } else if flags & ARGS_ARE_XY != 0 {
            (r.i8()? as i32, r.i8()? as i32)
        } else {
            (r.u8()? as i32, r.u8()? as i32)
        };
        let f2 = |r: &mut Reader| -> Result<f32> { Ok(r.i16()? as f32 / 16384.0) };
        let matrix = if flags & HAVE_SCALE != 0 {
            let s = f2(&mut r)?;
            [s, 0.0, 0.0, s]
        } else if flags & HAVE_XY_SCALE != 0 {
            let (x, y) = (f2(&mut r)?, f2(&mut r)?);
            [x, 0.0, 0.0, y]
        } else if flags & HAVE_2X2 != 0 {
            [f2(&mut r)?, f2(&mut r)?, f2(&mut r)?, f2(&mut r)?]
        } else {
            [1.0, 0.0, 0.0, 1.0]
        };
        comps.push(Component { glyph, flags, arg1, arg2, matrix });
        if flags & MORE_COMPONENTS == 0 || comps.len() >= 4096 {
            break;
        }
    }
    Ok(comps)
}

/// Turns quadratic contours into sink calls: consecutive off-curve points imply an on-curve point
/// halfway between them; a contour starts at its first on-curve point (or, with none, halfway
/// between its last and first points).
pub fn emit(p: &Points, sink: &mut dyn OutlineSink) {
    let mut start = 0usize;
    for &end in &p.ends {
        if end >= p.points.len() {
            break;
        }
        if end < start {
            continue; // an empty contour (its end repeats the previous one)
        }
        emit_contour(&p.points[start..=end], &p.on_curve[start..=end], sink);
        start = end + 1;
    }
}

fn mid(a: (f32, f32), b: (f32, f32)) -> (f32, f32) {
    ((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5)
}

fn emit_contour(pts: &[(f32, f32)], on: &[bool], sink: &mut dyn OutlineSink) {
    let n = pts.len();
    if n == 0 {
        return;
    }
    let (first, skip_first) = if on[0] {
        (pts[0], 1)
    } else if on[n - 1] {
        (pts[n - 1], 0)
    } else {
        // A contour of only off-curve points at its ends starts halfway between them. On whole
        // font units the rasterizers compute that point in integers (halved toward zero); so do
        // we, so the start point matches theirs.
        let (a, b) = (pts[n - 1], pts[0]);
        let whole = [a.0, a.1, b.0, b.1].iter().all(|v| v.fract() == 0.0);
        let m = if whole { (((a.0 + b.0) / 2.0).trunc(), ((a.1 + b.1) / 2.0).trunc()) } else { mid(a, b) };
        (m, 0)
    };
    // With the last point as the start, it isn't visited again.
    let count = if !on[0] && on[n - 1] { n - 1 } else { n };
    sink.move_to(first.0, first.1);
    let mut ctrl: Option<(f32, f32)> = None;
    for i in skip_first..count {
        let q = pts[i];
        if on[i] {
            match ctrl.take() {
                Some(c) => sink.quad_to(c.0, c.1, q.0, q.1),
                None => sink.line_to(q.0, q.1),
            }
        } else {
            if let Some(c) = ctrl {
                let m = mid(c, q);
                sink.quad_to(c.0, c.1, m.0, m.1);
            }
            ctrl = Some(q);
        }
    }
    match ctrl {
        Some(c) => sink.quad_to(c.0, c.1, first.0, first.1),
        None => sink.line_to(first.0, first.1),
    }
    sink.close();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transform_products_round_on_their_own_halves_up() {
        // A sheared component point (-8, 1024) with xx = 15237/16384, yx = -104/16384: the
        // products are -7.44 and exactly -6.5, which round to -7 and -6 (the sum, -13.94, would
        // round to -14).
        let (xx, yx) = (15237.0 / 16384.0, -104.0 / 16384.0);
        assert_eq!(whole_product(xx, -8.0) + whole_product(yx, 1024.0), -13.0);
        assert_eq!(whole_product(0.5, -3.0), -1.0);
        assert_eq!(whole_product(0.5, 3.0), 2.0);
    }
}
