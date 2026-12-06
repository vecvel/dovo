//! Fallback mark positioning: in fonts where nothing positions marks (no GPOS, no `kerx`, no
//! cross-stream `kern`), each mark is placed on its base from the glyphs' ink boxes and its
//! combining class, as shaping engines do: centred, or at the left or right edge, above or below
//! the base with a gap of 1/16 em, marks of one class stacking outwards. Marks of class 0 keep
//! their place on the line, shifted back over the base. All arithmetic is on integers, rounding
//! towards zero, as the engines it matches.

use super::buffer::{Buffer, GlyphInfo, flag};
use super::chars::is_mark;
use super::gdef::class;
use super::layout::i16_;
use super::mark_data::{ENCLOSING_MARKS, ENCLOSING_MARKS_END, SPACING_MARKS, SPACING_MARKS_END};
use super::script::find_range;
use crate::font::{Font, Outlines};
use dovo_base::outline::OutlineSink;

// Canonical combining classes of fixed placement (Unicode chapter 4.3).
const ATTACHED_BELOW_LEFT: u8 = 200;
const ATTACHED_BELOW: u8 = 202;
const ATTACHED_ABOVE: u8 = 214;
const ATTACHED_ABOVE_RIGHT: u8 = 216;
const BELOW_LEFT: u8 = 218;
const BELOW: u8 = 220;
const BELOW_RIGHT: u8 = 222;
const ABOVE_LEFT: u8 = 228;
const ABOVE: u8 = 230;
const ABOVE_RIGHT: u8 = 232;
const DOUBLE_BELOW: u8 = 233;
const DOUBLE_ABOVE: u8 = 234;

fn int(v: f32) -> i64 {
    v.round() as i64
}

/// A glyph's ink box in font units: left edge, top edge, width, and height (negative: downwards).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Extents {
    x: i64,
    y: i64,
    width: i64,
    height: i64,
}

/// The general category of a glyph's character as positioning sees it (a glyph `morx` deleted is
/// a format character).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Nonspacing,
    OtherMark,
    Other,
}

fn kind(g: &GlyphInfo) -> Kind {
    if g.flags & super::aat::flag::DELETED != 0 {
        return Kind::Other;
    }
    let c = g.cp;
    if is_mark(c) {
        if find_range(&ENCLOSING_MARKS, &ENCLOSING_MARKS_END, c, 0).is_some() { Kind::OtherMark } else { Kind::Nonspacing }
    } else if c >= 0x900 && find_range(&SPACING_MARKS, &SPACING_MARKS_END, c, 0).is_some() {
        Kind::OtherMark
    } else {
        Kind::Other
    }
}

/// Glyphs the search for marks passes over: default ignorables and deleted glyphs.
fn skipped(g: &GlyphInfo) -> bool {
    g.flags & (flag::IGNORABLE | super::aat::flag::DELETED) != 0
}

/// The placement class of a mark (0 for other glyphs): its ordering class, with the fixed-position
/// classes of nonspacing marks in Hebrew, Arabic, Syriac, Thai, Lao and Tibetan mapped to where
/// those marks go, and the Thai and Lao vowel and tone marks of class 0 given one.
fn placement(g: &GlyphInfo) -> u8 {
    match kind(g) {
        Kind::Other => 0,
        Kind::OtherMark => g.ccc,
        Kind::Nonspacing => place_nonspacing(g.cp, g.ccc),
    }
}

fn place_nonspacing(c: u32, order: u8) -> u8 {
    if order >= ATTACHED_BELOW_LEFT {
        return order;
    }
    let mut order = order;
    if c & !0xFF == 0x0E00 {
        if order == 0 {
            order = match c {
                0x0E31 | 0x0E34..=0x0E37 | 0x0E47 | 0x0E4C..=0x0E4E => ABOVE_RIGHT,
                0x0EB1 | 0x0EB4..=0x0EB7 | 0x0EBB | 0x0ECC | 0x0ECD => ABOVE,
                0x0EBC => BELOW,
                _ => 0,
            };
        } else if c == 0x0E3A {
            order = BELOW_RIGHT;
        }
    }
    // The ordering classes (`chars::mark_order`) of the marks of fixed position.
    match order {
        // Hebrew points below the letter (sheva to qubuts, meteg; Arabic modifier marks below
        // share these), Arabic kasratan and kasra, Lao sign u, Tibetan signs aa and u.
        15..=25 | 30 | 33 | 118 | 129 | 131 => BELOW,
        // Hebrew rafe.
        13 => ATTACHED_ABOVE,
        // Hebrew shin dot, Thai tone marks.
        10 | 107 => ABOVE_RIGHT,
        // Hebrew sin dot and holam.
        11 | 14 => ABOVE_LEFT,
        // Hebrew point varika, Arabic and Syriac marks above, Lao tone marks, Tibetan sign i.
        26..=29 | 31 | 32 | 34..=36 | 122 | 132 => ABOVE,
        // Thai sara u and uu.
        3 => BELOW_RIGHT,
        o => o,
    }
}

/// Positions the marks of fonts nothing else positions marks in (logical order, after attachments).
/// With `hang`, a mark that keeps no advance moves back by it.
pub(super) fn position_marks(font: &Font, coords: &[i16], buf: &mut Buffer, rtl: bool, hang: bool) {
    let n = buf.len();
    let mut start = 0;
    for i in 1..=n {
        if i < n && (kind(&buf.info[i]) != Kind::Other || skipped(&buf.info[i])) {
            continue;
        }
        if i - start >= 2 {
            position_cluster(font, coords, buf, start, i, rtl, hang);
        }
        start = i;
    }
}

fn position_cluster(font: &Font, coords: &[i16], buf: &mut Buffer, start: usize, end: usize, rtl: bool, hang: bool) {
    let mut i = start;
    while i < end {
        if kind(&buf.info[i]) == Kind::Other {
            let mut j = i + 1;
            while j < end && (skipped(&buf.info[j]) || kind(&buf.info[j]) != Kind::Other) {
                j += 1;
            }
            position_around(font, coords, buf, i, j, rtl, hang);
            i = j;
        } else {
            i += 1;
        }
    }
}

fn position_around(font: &Font, coords: &[i16], buf: &mut Buffer, base: usize, end: usize, rtl: bool, hang: bool) {
    let Some(mut base_box) = extents(font, buf.info[base].glyph, coords) else {
        for (g, p) in buf.info[base + 1..end].iter().zip(&mut buf.pos[base + 1..end]) {
            if kind(g) == Kind::Nonspacing {
                if hang {
                    p.x_offset -= p.x_advance;
                    p.y_offset -= p.y_advance;
                }
                p.x_advance = 0.0;
                p.y_advance = 0.0;
            }
        }
        return;
    };
    let bp = buf.pos[base];
    base_box.y += int(bp.y_offset);
    base_box.x = int(bp.x_offset);
    base_box.width = int(font.advance(buf.info[base].glyph, coords).unwrap_or(0.0));
    let b = buf.info[base];
    let lig_id = b.lig_id;
    let components = if b.class == class::LIGATURE && b.lig_count > 0 { (b.lig_count & 0xF) as i64 } else { 1 };

    // What the line has moved since the base's origin: marks of class 0 keep their place on it.
    let (mut dx, mut dy) = if rtl { (0, 0) } else { (-int(bp.x_advance), -int(bp.y_advance)) };
    let mut component_box = base_box;
    let mut last_component = -1i64;
    let mut last_class = 255u8;
    let mut stack = base_box;
    for i in base + 1..end {
        let g = buf.info[i];
        let place_class = placement(&g);
        if place_class == 0 {
            let p = &buf.pos[i];
            let sign = if rtl { 1 } else { -1 };
            dx += sign * int(p.x_advance);
            dy += sign * int(p.y_advance);
            continue;
        }
        if components > 1 {
            let mut c = (g.lig_comp & 0xF) as i64 - 1;
            if lig_id == 0 || lig_id != g.lig_id || c >= components {
                c = components - 1;
            }
            if c != last_component {
                last_component = c;
                last_class = 255;
                component_box = base_box;
                let slot = if rtl { components - 1 - c } else { c };
                component_box.x += slot * component_box.width / components;
                component_box.width /= components;
            }
        }
        if place_class != last_class {
            last_class = place_class;
            stack = component_box;
        }
        let p = &mut buf.pos[i];
        if let Some((x, y)) = extents(font, g.glyph, coords).map(|m| place(&mut stack, &m, place_class, rtl, font.units_per_em() as i64 / 16)) {
            p.x_offset = x as f32;
            p.y_offset = y as f32;
        }
        p.x_advance = 0.0;
        p.y_advance = 0.0;
        p.x_offset += dx as f32;
        p.y_offset += dy as f32;
    }
}

/// The offset of a mark with ink box `m` and placement class `class` on the marks' stack `b`
/// (the base's box, grown by the marks of the class placed so far); grows the stack.
fn place(b: &mut Extents, m: &Extents, class: u8, rtl: bool, gap: i64) -> (i64, i64) {
    let x = match class {
        DOUBLE_BELOW | DOUBLE_ABOVE if !rtl => b.x + b.width - m.width / 2 - m.x,
        DOUBLE_BELOW | DOUBLE_ABOVE => b.x - m.width / 2 - m.x,
        ATTACHED_BELOW_LEFT | BELOW_LEFT | ABOVE_LEFT => b.x - m.x,
        ATTACHED_ABOVE_RIGHT | BELOW_RIGHT | ABOVE_RIGHT => b.x + b.width - m.width - m.x,
        _ => b.x + (b.width - m.width) / 2 - m.x,
    };
    let mut y = 0;
    match class {
        DOUBLE_BELOW | BELOW_LEFT | BELOW | BELOW_RIGHT | ATTACHED_BELOW_LEFT | ATTACHED_BELOW => {
            if class != ATTACHED_BELOW_LEFT && class != ATTACHED_BELOW {
                b.height -= gap;
            }
            y = b.y + b.height - m.y;
            // Marks below never move up.
            if (gap > 0) == (y > 0) {
                b.height -= y;
                y = 0;
            }
            b.height += m.height;
        }
        DOUBLE_ABOVE | ABOVE_LEFT | ABOVE | ABOVE_RIGHT | ATTACHED_ABOVE | ATTACHED_ABOVE_RIGHT => {
            if class != ATTACHED_ABOVE && class != ATTACHED_ABOVE_RIGHT {
                b.y += gap;
                b.height -= gap;
            }
            y = b.y - m.y - m.height;
            // Marks above move down by half at most.
            if (gap > 0) != (y > 0) {
                let correction = -(y / 2);
                b.y += correction;
                b.height -= correction;
                y += correction;
            }
            b.y -= m.height;
            b.height += m.height;
        }
        _ => {}
    }
    (x, y)
}

/// A glyph's ink box as shaping engines measure it: for `glyf` at the default instance from the
/// glyph header, with the left edge at the left side bearing; otherwise from the outline's points
/// (control points included), rounded outwards. An empty glyph has an empty box.
fn extents(font: &Font, glyph: u16, coords: &[i16]) -> Option<Extents> {
    if glyph >= font.num_glyphs() {
        return None;
    }
    let mut b = Bounds::default();
    match font.outlines() {
        Outlines::None => return None,
        Outlines::Glyf(g) if coords.iter().all(|&c| c == 0) => {
            let d = g.data(glyph).unwrap_or(&[]);
            let contours = i16_(d, 0).unwrap_or(0);
            let (Some(x0), Some(y0), Some(x1), Some(y1)) = (i16_(d, 2), i16_(d, 4), i16_(d, 6), i16_(d, 8)) else {
                return Some(Extents::default());
            };
            if contours == 0 {
                return Some(Extents::default());
            }
            let (x0, y0, x1, y1) = (x0 as i64, y0 as i64, x1 as i64, y1 as i64);
            let x = font.side_bearing(glyph) as i64;
            return Some(Extents { x, y: y0.max(y1), width: x0.max(x1) - x0.min(x1), height: y0.min(y1) - y0.max(y1) });
        }
        Outlines::Glyf(_) => {
            for &(x, y) in &font.glyf_points(glyph, coords)?.points {
                b.add(x, y);
            }
            if b.min.0 >= b.max.0 || b.min.1 >= b.max.1 {
                return Some(Extents::default());
            }
        }
        Outlines::Cff(_) => {
            font.outline(glyph, coords, &mut b).ok()?;
            // An axis without extent collapses to the origin.
            if b.min.0 >= b.max.0 {
                (b.min.0, b.max.0) = (0.0, 0.0);
            }
            if b.min.1 >= b.max.1 {
                (b.min.1, b.max.1) = (0.0, 0.0);
            }
        }
    }
    let (x, y) = (b.min.0.floor() as i64, b.max.1.ceil() as i64);
    Some(Extents { x, y, width: b.max.0.ceil() as i64 - x, height: b.min.1.floor() as i64 - y })
}

/// The bounds of an outline's points; a contour counts from its first drawn segment.
struct Bounds {
    min: (f32, f32),
    max: (f32, f32),
    start: Option<(f32, f32)>,
}

impl Default for Bounds {
    fn default() -> Bounds {
        Bounds { min: (f32::MAX, f32::MAX), max: (f32::MIN, f32::MIN), start: None }
    }
}

impl Bounds {
    fn add(&mut self, x: f32, y: f32) {
        self.min = (self.min.0.min(x), self.min.1.min(y));
        self.max = (self.max.0.max(x), self.max.1.max(y));
    }

    fn segment(&mut self) {
        if let Some((x, y)) = self.start.take() {
            self.add(x, y);
        }
    }
}

impl OutlineSink for Bounds {
    fn move_to(&mut self, x: f32, y: f32) {
        self.start = Some((x, y));
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.segment();
        self.add(x, y);
    }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        self.segment();
        self.add(x1, y1);
        self.add(x, y);
    }
    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        self.segment();
        self.add(x1, y1);
        self.add(x2, y2);
        self.add(x, y);
    }
    fn close(&mut self) {}
}
