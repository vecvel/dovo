//! Text shaping: one run of text (one script, one direction) to positioned glyphs, with the
//! font's OpenType layout tables (GSUB, GPOS, GDEF), written from the OpenType 1.9 specification
//! and its script development specifications.
//!
//! The stages, in order:
//! 1. characters to nominal glyphs (`chars`): cmap with variation sequences, mirroring in
//!    right-to-left runs, default ignorables;
//! 2. the script's shaping model (`shaper`) and the feature plan (`plan`): the features on by
//!    default, the caller's features on their byte ranges, and the lookups they run, stage by
//!    stage, with feature variations ('rvrn' and substituted feature tables) at the coordinates;
//! 3. substitution (`gsub`), in lookup list order within each stage;
//! 4. positioning: advances from `hmtx`/`HVAR`, GPOS (`gpos`) or the old `kern` table when GPOS
//!    has no 'kern' feature for the script, mark advances zeroed, attachments resolved;
//!
//! Fonts with Apple's `morx` substitute with it instead of GSUB and may position with `kerx`
//! (`aat`), which also holds the old `kern` table and `trak` tracking.
//! 5. output in visual order: right-to-left runs come out reversed, default ignorables removed.
//!
//! Plans cache the table parsing and feature resolution: a caller shaping many runs with one
//! font, script and feature set builds a [`ShapePlan`] once.

mod aat;
mod apply;
mod buffer;
mod char_data;
mod chars;
mod gdef;
mod gpos;
mod gsub;
mod layout;
mod mark_data;
mod plan;
mod script;
mod script_data;
mod shaper;

use crate::font::{Font, tag};
use crate::parse::Tag;
use apply::{Applier, budget_for};
use buffer::{Buffer, GlyphPos, flag};
use gdef::Gdef;
use layout::{EXTENSION_GPOS, EXTENSION_GSUB, LayoutTable};
use plan::{FeaturePlan, FeatureSet};
use shaper::{Context, Shaper, ZeroMarks};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    LeftToRight,
    RightToLeft,
}

/// A feature setting: `value` on the characters starting in the byte range `start..end` of the
/// text (0 turns the feature off there; alternates count from 1).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Feature {
    pub tag: Tag,
    pub value: u32,
    pub start: usize,
    pub end: usize,
}

impl Feature {
    /// A setting for the whole text.
    pub const fn new(tag: Tag, value: u32) -> Feature {
        Feature { tag, value, start: 0, end: usize::MAX }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct ShapeOptions<'a> {
    /// OpenType script tag; `None` takes the script of the text's first character that has one.
    pub script: Option<Tag>,
    /// OpenType language system tag; `None` uses the script's default.
    pub language: Option<Tag>,
    /// `None` takes the script's direction.
    pub direction: Option<Direction>,
    pub features: &'a [Feature],
    /// The size the text is set at, in points, for the font's `trak` tracking; `None` adds none.
    pub point_size: Option<f32>,
}

/// A positioned glyph in font units. Glyphs come in visual order (left to right); `cluster` is
/// the byte offset of the first character the glyph came from.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ShapedGlyph {
    pub glyph: u16,
    pub cluster: u32,
    pub x_advance: f32,
    pub y_advance: f32,
    pub x_offset: f32,
    pub y_offset: f32,
}

/// Shapes `text` as one run.
pub fn shape(font: &Font, coords: &[i16], text: &str, options: &ShapeOptions) -> Vec<ShapedGlyph> {
    let mut o = *options;
    if o.script.is_none() {
        o.script = script_of_text(text);
    }
    ShapePlan::new(font, coords, &o).shape(text)
}

/// The OpenType script tag (newest shaping model) of the text's first character that has a
/// script: what [`shape`] uses when the options name none.
pub fn script_of_text(text: &str) -> Option<Tag> {
    script::of_text(text).map(|s| s.tags[0])
}

/// The parsed tables and resolved features for one font, instance, script, language, direction
/// and feature set.
#[derive(Clone, Debug)]
pub struct ShapePlan<'p, 'a> {
    font: &'p Font<'a>,
    coords: Vec<i16>,
    rtl: bool,
    gdef: Gdef<'a>,
    gsub: Option<LayoutTable<'a>>,
    gpos: Option<LayoutTable<'a>>,
    plan: FeaturePlan,
    aat: aat::Aat<'a>,
    /// The model zeroes mark advances (unless the font's own positioning rules that out).
    zero_marks: bool,
    shaper: Shaper,
}

impl<'p, 'a> ShapePlan<'p, 'a> {
    /// A plan for `options` (a missing script means the font's default script, a missing
    /// direction the script's).
    pub fn new(font: &'p Font<'a>, coords: &[i16], options: &ShapeOptions) -> ShapePlan<'p, 'a> {
        let script = options.script.and_then(script::of_tag);
        let mut script_tags: Vec<Tag> = options.script.into_iter().collect();
        for &t in script.map_or(&[][..], |s| s.tags) {
            if !script_tags.contains(&t) {
                script_tags.push(t);
            }
        }
        let rtl = match options.direction {
            Some(d) => d == Direction::RightToLeft,
            None => script.is_some_and(|s| s.rtl),
        };
        let mut gdef = font.table(tag::GDEF).map(Gdef::parse).unwrap_or_default();
        gdef.check_classes(font);
        let gsub = font.table(tag::GSUB).and_then(|t| LayoutTable::parse(t, EXTENSION_GSUB, &gdef.mark_sets));
        let mut gpos = font.table(tag::GPOS).and_then(|t| LayoutTable::parse(t, EXTENSION_GPOS, &gdef.mark_sets));
        let gsub_script = gsub.as_ref().and_then(|t| t.script_and_tag(&script_tags)).map(|s| s.1);
        let script_shaper = Shaper::for_script(script, gsub_script);
        // With `morx` the font shapes the script itself: the standard model stands in for the
        // script's own, keeping only its choices about marks and the `kern` table.
        let morx = aat::Aat::substitution(font, options.features);
        let shaper = if morx.is_some() { Shaper::Standard } else { script_shaper };

        let mut set = FeatureSet::default();
        set.enable(Tag(*b"rvrn"));
        set.next_stage();
        if rtl {
            set.enable(Tag(*b"rtla"));
            set.enable_per_char(Tag(*b"rtlm"));
        } else {
            set.enable(Tag(*b"ltra"));
            set.enable(Tag(*b"ltrm"));
        }
        shaper.collect_features(&mut set);
        for f in options.features {
            set.user(f);
        }

        let plan = FeaturePlan::new(&set, gsub.as_ref(), gpos.as_ref(), &script_tags, options.language, coords);
        let mut aat = morx.unwrap_or_default();
        let script_zero_marks = script_shaper.zero_marks() != ZeroMarks::None;
        let positioning = aat.position(
            font,
            gsub.is_some(),
            gpos.is_some(),
            plan.gpos.has_kern,
            script_shaper.fallback_position(),
            script_zero_marks,
            options.point_size,
        );
        if !positioning.gpos {
            gpos = None;
        }
        let zero_marks = positioning.zero_marks && shaper == script_shaper;
        ShapePlan { font, coords: coords.to_vec(), rtl, gdef, gsub, gpos, plan, aat, zero_marks, shaper }
    }

    pub fn shape(&self, text: &str) -> Vec<ShapedGlyph> {
        let mut info = chars::map(self.font, text, self.rtl);
        self.plan.masks.apply(&mut info);
        for g in info.iter_mut() {
            Buffer::classify(g, &self.gdef, None);
        }
        self.aat.prepare(&mut info);
        let mut buf = Buffer::new(info);
        let mut budget = budget_for(buf.len());
        let coords = &self.coords[..];
        let cx = Context {
            font: self.font,
            coords,
            gdef: &self.gdef,
            masks: &self.plan.masks,
            rtl: self.rtl,
            gsub_script: self.plan.gsub.script,
        };
        self.shaper.setup(&mut buf, &cx);

        let mut pauses = self.plan.pauses.iter().peekable();
        if self.aat.substitutes() {
            self.aat.substitute(self.font, &mut buf, &self.gdef, self.rtl);
        }
        for (i, stage) in self.plan.gsub.stages.iter().enumerate().filter(|_| !self.aat.substitutes()) {
            if let Some(table) = &self.gsub {
                let mut a = Applier { table, gdef: &self.gdef, coords, buf: &mut buf, budget: &mut budget, gsub: true, rtl: self.rtl };
                a.run_stage(stage);
            }
            while let Some(&(_, id)) = pauses.next_if(|p| p.0 as usize == i) {
                self.shaper.pause(id, &mut buf, &cx);
            }
        }

        buf.pos = buf
            .info
            .iter()
            .map(|g| GlyphPos { x_advance: self.font.advance(g.glyph, coords).unwrap_or(0.0), ..GlyphPos::default() })
            .collect();
        if let Some(table) = &self.gpos {
            let mut a = Applier { table, gdef: &self.gdef, coords, buf: &mut buf, budget: &mut budget, gsub: false, rtl: self.rtl };
            for stage in &self.plan.gpos.stages {
                a.run_stage(stage);
            }
        }
        self.aat.kern(self.font, coords, &mut buf, self.plan.masks.kern, self.rtl);
        if self.zero_marks && self.shaper.zero_marks() == ZeroMarks::ByGdefLate {
            gpos::zero_mark_advances(&mut buf);
        }
        gpos::resolve_attachments(&mut buf.pos, self.rtl);
        self.aat.finish(&mut buf);

        let mut out: Vec<ShapedGlyph> = buf
            .info
            .iter()
            .zip(&buf.pos)
            .filter(|(g, _)| g.flags & flag::IGNORABLE == 0)
            .map(|(g, p)| ShapedGlyph {
                glyph: g.glyph,
                cluster: g.cluster,
                x_advance: p.x_advance,
                y_advance: p.y_advance,
                x_offset: p.x_offset,
                y_offset: p.y_offset,
            })
            .collect();
        if self.rtl {
            out.reverse();
        }
        out
    }
}

#[cfg(test)]
mod tests;
