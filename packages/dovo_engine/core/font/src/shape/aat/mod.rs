//! Apple Advanced Typography: shaping with `morx` instead of GSUB, `kerx` or the `kern` table
//! instead of (or besides) GPOS, and `trak` tracking (TrueType Reference Manual, chapter 6).
//!
//! Who shapes what:
//! - a font with `morx` substitutes with it, never with GSUB; the caller's OpenType features
//!   turn the matching AAT feature settings on or off (`feat` lists the ones the font has), the
//!   chains' default flags do the rest;
//! - `kerx` positions instead of GPOS unless the font has both GSUB (that applies) and GPOS; it
//!   also positions besides GPOS when GPOS has no 'kern' feature, then with its in-line pair
//!   subtables only;
//! - the `kern` table positions when nothing else kerns (and the script's model allows it);
//! - `trak` adds the tracking for the run's point size after every grapheme, in fonts with a
//!   `STAT` table, when the caller gives a size.
//!
//! Glyphs `morx` deletes leave the run before positioning when GPOS positions it, otherwise after.

mod compiled;
mod kern;
mod lookup;
mod morx;
mod state;
mod trak;

#[cfg(test)]
mod tests;

use super::Feature;
use super::buffer::{Buffer, GlyphInfo};
use super::gdef::Gdef;
use super::mark_data::{PICTOGRAPHIC, PICTOGRAPHIC_END, SPACING_MARKS, SPACING_MARKS_END};
use super::script::find_range;
use crate::font::Font;
use crate::parse::Tag;
use kern::Kerning;
use morx::{AatMap, Morx};
use trak::Trak;

/// Bits of `GlyphInfo::flags` this module sets.
pub(super) mod flag {
    /// A glyph `morx` deleted: it leaves the run once substitution and positioning allow.
    pub const DELETED: u8 = 0x40;
    /// The glyph continues the grapheme before it (tracking goes after whole graphemes).
    pub const CONTINUATION: u8 = 0x80;
}

/// The font's AAT tables and what they do for one plan.
#[derive(Clone, Debug, Default)]
pub(in crate::shape) struct Aat<'a> {
    morx: Option<(Morx<'a>, AatMap)>,
    kerx: Option<Kerning<'a>>,
    kern: Option<Kerning<'a>>,
    /// The tracking to add after each grapheme, 0 for none.
    track: f32,
    /// GPOS positions too (`kerx` then keeps to its in-line pair subtables).
    with_gpos: bool,
}

/// The positioning choices for a plan.
pub(in crate::shape) struct Positioning {
    pub gpos: bool,
    /// The script's model zeroes mark advances as it would without these tables.
    pub zero_marks: bool,
    /// Nothing positions marks: a mark whose advance is zeroed moves back by it (in
    /// left-to-right runs), so it stays where it was drawn.
    pub hang: bool,
    /// Nothing positions marks and the script's model places them from glyph extents.
    pub fallback_marks: bool,
}

impl<'a> Aat<'a> {
    /// The font's `morx` with the chain flags for `features`; `None` without (or with a damaged)
    /// `morx`, when GSUB shapes.
    pub fn substitution(font: &Font<'a>, features: &[Feature]) -> Option<Aat<'a>> {
        let mut morx = Morx::parse(font.table(Tag(*b"morx"))?)?;
        let map = morx.map(font.table(Tag(*b"feat")), features);
        morx.compile(&map, font.num_glyphs());
        Some(Aat { morx: Some((morx, map)), ..Aat::default() })
    }

    /// Decides who positions, as the reference shaper does: `gsub` and `gpos` say whether the
    /// font has those tables (GSUB counts only when it substitutes), `gpos_kerns` whether GPOS
    /// has a 'kern' feature for the script; `fallback` whether the script's model positions with
    /// the old `kern` table and places marks from glyph extents.
    pub fn position(&mut self, font: &Font<'a>, gsub: bool, gpos: bool, gpos_kerns: bool, fallback: bool, point_size: Option<f32>) -> Positioning {
        let kerx = font.table(Tag(*b"kerx")).and_then(|t| Kerning::kerx(t, font.table(Tag(*b"ankr")), font.num_glyphs()));
        let has_gsub = self.morx.is_none() && gsub;
        let mut apply_gpos = gpos;
        let mut apply_kerx = false;
        if kerx.is_some() && !(has_gsub && gpos) {
            apply_kerx = true;
            apply_gpos = false;
        }
        let needs_kerning = !gpos_kerns || !apply_gpos;
        if needs_kerning && kerx.is_some() {
            apply_kerx = true;
        }
        let kern = if needs_kerning && !apply_kerx && fallback { font.table(Tag(*b"kern")).and_then(Kerning::kern) } else { None };
        let zero_marks = (!apply_kerx || apply_gpos) && !kern.as_ref().is_some_and(|k| k.has_state_machine());
        let marks_free = !apply_gpos && !apply_kerx && !kern.as_ref().is_some_and(|k| k.has_cross_stream());
        self.kerx = kerx.filter(|_| apply_kerx).map(|mut k| {
            k.compile(apply_gpos, font.num_glyphs());
            k
        });
        self.kern = kern.map(|mut k| {
            k.compile(false, font.num_glyphs());
            k
        });
        self.with_gpos = apply_gpos;
        self.track = match (point_size, font.table(Tag(*b"STAT")).is_some(), font.table(Tag(*b"trak")).and_then(Trak::parse)) {
            (Some(size), true, Some(t)) => t.tracking(size),
            _ => 0.0,
        };
        // Apple's emoji sequences expect marks not to move back.
        Positioning { gpos: apply_gpos, zero_marks, hang: marks_free && self.morx.is_none(), fallback_marks: marks_free && fallback }
    }

    /// Whether `morx` substitutes (instead of GSUB).
    pub fn substitutes(&self) -> bool {
        self.morx.is_some()
    }

    /// Marks the glyphs that continue a grapheme, when tracking needs them; call on the
    /// characters' glyphs before substitution.
    pub fn prepare(&self, info: &mut [GlyphInfo]) {
        if self.track != 0.0 {
            mark_continuations(info);
        }
    }

    /// `morx` over the run (logical order); deleted glyphs leave it here when GPOS positions.
    pub fn substitute(&self, font: &Font, buf: &mut Buffer, gdef: &Gdef, rtl: bool) {
        if let Some((morx, map)) = &self.morx {
            morx.apply(buf, map, gdef, font.num_glyphs(), rtl);
            if self.with_gpos {
                remove_deleted(buf);
            }
        }
    }

    /// `kerx` or `kern`, then tracking, after GPOS (if it applies).
    pub fn kern(&self, font: &Font, coords: &[i16], buf: &mut Buffer, kern_mask: u32, rtl: bool) {
        if let Some(k) = &self.kerx {
            k.apply(font, coords, buf, kern_mask, rtl, self.with_gpos);
        }
        if let Some(k) = &self.kern {
            k.apply(font, coords, buf, kern_mask, rtl, false);
        }
        if self.track != 0.0 {
            for (i, (g, p)) in buf.info.iter().zip(buf.pos.iter_mut()).enumerate() {
                if i == 0 || g.flags & flag::CONTINUATION == 0 {
                    p.x_advance += self.track;
                }
            }
        }
    }

    /// After attachments are resolved: deleted glyphs leave the run if they are still in it.
    pub fn finish(&self, buf: &mut Buffer) {
        if self.morx.is_some() && !self.with_gpos {
            remove_deleted(buf);
        }
    }
}

/// Removes the glyphs `morx` deleted. A deleted glyph's cluster goes to the glyph before it
/// (or after it, at the start) unless a neighbour of the same cluster keeps it.
fn remove_deleted(buf: &mut Buffer) {
    if buf.info.iter().all(|g| g.flags & flag::DELETED == 0) {
        return;
    }
    let n = buf.info.len();
    let has_pos = buf.pos.len() == n;
    let mut j = 0;
    for i in 0..n {
        let g = buf.info[i];
        if g.flags & flag::DELETED != 0 {
            if i + 1 < n && buf.info[i + 1].cluster == g.cluster {
                continue;
            }
            if j > 0 {
                let kept = buf.info[j - 1].cluster;
                if g.cluster < kept {
                    for x in buf.info[..j].iter_mut().rev().take_while(|x| x.cluster == kept) {
                        x.cluster = g.cluster;
                    }
                }
            } else if i + 1 < n {
                let next = buf.info[i + 1].cluster;
                let c = g.cluster.min(next);
                for x in buf.info[i + 1..].iter_mut().take_while(|x| x.cluster == next) {
                    x.cluster = c;
                }
            }
            continue;
        }
        buf.info[j] = g;
        if has_pos {
            buf.pos[j] = buf.pos[i];
        }
        j += 1;
    }
    buf.info.truncate(j);
    if has_pos {
        buf.pos.truncate(j);
    }
}

/// Marks the glyphs that continue the grapheme before them: marks, ZERO WIDTH JOINER and the
/// pictograph after it, emoji modifiers, the second regional indicator of a pair, the halfwidth
/// sound marks and tag characters (enough of UAX #29 to keep tracking out of graphemes).
fn mark_continuations(info: &mut [GlyphInfo]) {
    let mut i = 0;
    while i < info.len() {
        let c = info[i].cp;
        let regional = |c: u32| (0x1F1E6..=0x1F1FF).contains(&c);
        let continues = c >= 0x80
            && (info[i].flags & super::buffer::flag::UNICODE_MARK != 0
                || find_range(&SPACING_MARKS, &SPACING_MARKS_END, c, 0).is_some()
                || (0x1F3FB..=0x1F3FF).contains(&c)
                || (regional(c) && i > 0 && regional(info[i - 1].cp) && info[i - 1].flags & flag::CONTINUATION == 0)
                || matches!(c, 0x200D | 0xFF9E..=0xFF9F | 0xE0020..=0xE007F));
        if continues {
            info[i].flags |= flag::CONTINUATION;
        }
        if c == 0x200D && i + 1 < info.len() && find_range(&PICTOGRAPHIC, &PICTOGRAPHIC_END, info[i + 1].cp, 0).is_some() {
            info[i + 1].flags |= flag::CONTINUATION;
            i += 1;
        }
        i += 1;
    }
}
