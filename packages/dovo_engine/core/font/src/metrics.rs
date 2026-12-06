//! Font-wide metrics in font units, from `head`, `hhea`, `OS/2` and `post` (or a bare CFF's Top
//! DICT), with `MVAR` deltas for a variable font's instance.

use crate::font::{Font, Outlines};
use crate::parse::Tag;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct FontMetrics {
    pub units_per_em: u16,
    /// Typographic ascent and descent (descent negative) and line gap: `OS/2` typo metrics when
    /// its USE_TYPO_METRICS bit is set or `hhea` has none, else `hhea`.
    pub ascent: f32,
    pub descent: f32,
    pub line_gap: f32,
    pub x_height: Option<f32>,
    pub cap_height: Option<f32>,
    /// Degrees counter-clockwise from vertical (negative for a right-leaning italic).
    pub italic_angle: f32,
    pub weight: u16,
    /// 1 (ultra-condensed) to 9 (ultra-expanded), 5 normal.
    pub width: u16,
    pub italic: bool,
    pub bold: bool,
    pub fixed_pitch: bool,
    pub panose: [u8; 10],
    /// xMin, yMin, xMax, yMax.
    pub bbox: [f32; 4],
    pub underline_position: f32,
    pub underline_thickness: f32,
    pub strikeout_position: f32,
    pub strikeout_size: f32,
    /// Average advance of the lower-case letters, or `OS/2` xAvgCharWidth.
    pub average_width: f32,
}

fn tag(s: &[u8; 4]) -> Tag {
    Tag(*s)
}

impl Font<'_> {
    /// The font's metrics at normalized coordinates `coords` (empty: the default instance).
    pub fn metrics(&self, coords: &[i16]) -> FontMetrics {
        let d = |t: &[u8; 4]| self.mvar_delta(tag(t), coords);
        let h = self.hhea.unwrap_or_default();
        let os2 = self.os2;
        let use_typo = os2.is_some_and(|o| o.use_typo_metrics()) || (h.ascender == 0 && h.descender == 0);
        let (ascent, descent, line_gap) = match os2 {
            Some(o) if use_typo => (
                o.typo_ascender as f32 + d(b"hasc"),
                o.typo_descender as f32 + d(b"hdsc"),
                o.typo_line_gap as f32 + d(b"hlgp"),
            ),
            _ => (h.ascender as f32 + d(b"hasc"), h.descender as f32 + d(b"hdsc"), h.line_gap as f32 + d(b"hlgp")),
        };
        let post = self.post.as_ref();
        let cff = match self.outlines() {
            Outlines::Cff(c) => Some(c),
            _ => None,
        };
        let (italic_angle, fixed_pitch) = match post {
            Some(p) => (p.italic_angle, p.is_fixed_pitch),
            None => (
                cff.and_then(|c| c.top_number(crate::cff::op::ITALIC_ANGLE)).unwrap_or(0.0) as f32,
                cff.and_then(|c| c.top_number(crate::cff::op::IS_FIXED_PITCH)).unwrap_or(0.0) != 0.0,
            ),
        };
        let x_height = os2.filter(|o| o.version >= 2 && o.x_height > 0).map(|o| o.x_height as f32 + d(b"xhgt"));
        let cap_height = os2.filter(|o| o.version >= 2 && o.cap_height > 0).map(|o| o.cap_height as f32 + d(b"cpht"));
        let head = &self.head;
        let mac_bold = head.mac_style & 1 != 0;
        let mac_italic = head.mac_style & 2 != 0;
        FontMetrics {
            units_per_em: head.units_per_em,
            ascent,
            descent,
            line_gap,
            x_height: x_height.or_else(|| self.measured_height('x', coords)),
            cap_height: cap_height.or_else(|| self.measured_height('H', coords)),
            italic_angle,
            weight: os2.map_or(if mac_bold { 700 } else { 400 }, |o| o.weight_class),
            width: os2.map_or(5, |o| o.width_class.clamp(1, 9)),
            italic: os2.map_or(mac_italic, |o| o.is_italic() || o.is_oblique()) || mac_italic,
            bold: os2.map_or(mac_bold, |o| o.is_bold()) || mac_bold,
            fixed_pitch,
            panose: os2.map_or([0; 10], |o| o.panose),
            bbox: [head.x_min as f32, head.y_min as f32, head.x_max as f32, head.y_max as f32],
            underline_position: post.map_or(0.0, |p| p.underline_position as f32) + d(b"undo"),
            underline_thickness: post.map_or(0.0, |p| p.underline_thickness as f32) + d(b"unds"),
            strikeout_position: os2.map_or(0.0, |o| o.strikeout_position as f32) + d(b"stro"),
            strikeout_size: os2.map_or(0.0, |o| o.strikeout_size as f32) + d(b"strs"),
            average_width: self.average_lowercase_width(coords).unwrap_or_else(|| os2.map_or(0.0, |o| o.avg_char_width as f32)),
        }
    }

    /// The top of a letter's outline (x-height from 'x', cap height from 'H') when `OS/2` doesn't
    /// give it.
    fn measured_height(&self, c: char, coords: &[i16]) -> Option<f32> {
        let g = self.glyph(c)?;
        let b = self.glyph_box(g, coords)?;
        Some(b[3])
    }

    fn average_lowercase_width(&self, coords: &[i16]) -> Option<f32> {
        let mut sum = 0.0;
        for c in 'a'..='z' {
            sum += self.advance(self.glyph(c)?, coords).ok()?;
        }
        Some(sum / 26.0)
    }

    /// The glyph's control box (xMin, yMin, xMax, yMax) in font units at `coords`; None for a
    /// glyph without contours.
    pub fn glyph_box(&self, glyph: u16, coords: &[i16]) -> Option<[f32; 4]> {
        let mut b = BoxSink { b: [f32::MAX, f32::MAX, f32::MIN, f32::MIN] };
        self.outline(glyph, coords, &mut b).ok()?;
        (b.b[0] <= b.b[2]).then_some(b.b)
    }
}

struct BoxSink {
    b: [f32; 4],
}

impl BoxSink {
    fn add(&mut self, x: f32, y: f32) {
        self.b[0] = self.b[0].min(x);
        self.b[1] = self.b[1].min(y);
        self.b[2] = self.b[2].max(x);
        self.b[3] = self.b[3].max(y);
    }
}

impl dovo_base::outline::OutlineSink for BoxSink {
    fn move_to(&mut self, x: f32, y: f32) {
        self.add(x, y);
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.add(x, y);
    }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        self.add(x1, y1);
        self.add(x, y);
    }
    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        self.add(x1, y1);
        self.add(x2, y2);
        self.add(x, y);
    }
    fn close(&mut self) {}
}
