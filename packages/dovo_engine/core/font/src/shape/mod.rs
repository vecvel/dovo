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
//! 5. output in visual order: right-to-left runs come out reversed; default ignorables show as
//!    the font's space glyph with no advance (they keep their place in the glyph run, and follow
//!    the glyph they are attached to), or are removed when the font has no space.
//!
//! Fonts with Apple's `morx` substitute with it instead of GSUB and may position with `kerx`
//! (`aat`), which also holds the old `kern` table and `trak` tracking. In fonts where nothing
//! positions marks, they are placed from the glyphs' extents (`fallback`).
//!
//! Plans cache the table parsing and feature resolution: a caller shaping many runs with one
//! font, script and feature set builds a [`ShapePlan`] once.

mod aat;
mod apply;
mod arabic;
mod arabic_data;
mod buffer;
mod char_data;
mod chars;
mod fallback;
mod gdef;
mod memo;
mod gpos;
mod gsub;
mod hebrew;
mod indic;
mod indic_data;
mod layout;
mod mark_data;
mod plan;
mod script;
mod script_data;
mod shaper;
mod stages;
mod thai;

use crate::font::{Font, tag};
use crate::parse::Tag;
use apply::{Applier, budget_for};
use buffer::{Buffer, GlyphPos, flag};
use chars::Normalization;
use chars::CharMap;
use gdef::Gdef;
use memo::Memo;
use layout::{EXTENSION_GPOS, EXTENSION_GSUB, LayoutTable};
use plan::{FeaturePlan, FeatureSet};
use shaper::{Context, Shaper, ZeroMarks};
#[cfg(feature = "stage-times")]
pub use stages::take_stage_times;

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
    /// Zeroed marks move back by their advance (nothing positions them, left to right).
    hang: bool,
    /// Marks are placed from glyph extents (`fallback`).
    fallback_marks: bool,
    shaper: Shaper,
    normalization: Normalization,
    /// Memoized glyphs of common characters (`chars::CharMap`).
    char_memo: Memo,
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
        gdef.memoize(font.num_glyphs());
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

        let mut plan = FeaturePlan::new(&set, gsub.as_ref(), gpos.as_ref(), &script_tags, options.language, coords);
        if let Some(own) = shaper.gpos_script()
            && plan.gpos.script != Some(own)
        {
            gpos = None;
            plan.gpos = Default::default();
        }
        let mut aat = morx.unwrap_or_default();
        let positioning = aat.position(
            font,
            gsub.is_some(),
            gpos.is_some(),
            plan.gpos.has_kern,
            script_shaper.fallback_position(),
            options.point_size,
        );
        if !positioning.gpos {
            gpos = None;
        }
        // The standard model standing in for a script's own under `morx` zeroes no marks.
        let zero_marks = positioning.zero_marks && shaper == script_shaper;
        let normalization = shaper.normalization(gpos.is_some() && plan.gpos.has_mark);
        ShapePlan {
            font,
            coords: coords.to_vec(),
            rtl,
            gdef,
            gsub,
            gpos,
            plan,
            aat,
            zero_marks,
            hang: positioning.hang && !rtl,
            fallback_marks: positioning.fallback_marks,
            shaper,
            normalization,
            char_memo: CharMap::memo(),
        }
    }

    pub fn shape(&self, text: &str) -> Vec<ShapedGlyph> {
        let t = stages::start();
        let chars = CharMap::new(self.font, &self.char_memo);
        let mut info = match self.shaper {
            Shaper::Indic(m) => m.map_chars(&chars, text),
            _ => chars::map(&chars, text, self.rtl, self.normalization),
        };
        self.plan.masks.apply(&mut info);
        for g in info.iter_mut() {
            Buffer::classify(g, &self.gdef, None);
        }
        self.aat.prepare(&mut info);
        let mut buf = Buffer::new(info);
        stages::stop(stages::CHARS, t);
        let t = stages::start();
        let mut budget = budget_for(buf.len());
        let coords = &self.coords[..];
        let cx = Context {
            font: self.font,
            coords,
            masks: &self.plan.masks,
            rtl: self.rtl,
            gsub: self.gsub.as_ref(),
            plan: &self.plan,
        };
        self.shaper.setup(&mut buf, &cx);
        self.plan.masks.apply_ranges(&mut buf.info);
        stages::stop(stages::MODEL, t);

        // The pauses run without GSUB too.
        let mut pauses = self.plan.pauses.iter().peekable();
        if self.aat.substitutes() {
            let t = stages::start();
            self.aat.substitute(self.font, &mut buf, &self.gdef, self.rtl);
            stages::stop(stages::MORX, t);
        }
        let stages = self.plan.gsub.stages.len().max(self.plan.pauses.last().map_or(0, |p| p.0 as usize + 1));
        for i in 0..stages {
            if let Some(table) = &self.gsub
                && let Some(stage) = self.plan.gsub.stages.get(i)
                && !self.aat.substitutes()
            {
                let mut a = Applier { table, gdef: &self.gdef, coords, buf: &mut buf, budget: &mut budget, gsub: true, rtl: self.rtl };
                a.run_stage(stage);
            }
            while let Some(&(_, id)) = pauses.next_if(|p| p.0 as usize == i) {
                let t = stages::start();
                self.shaper.pause(id, &mut buf, &cx);
                stages::stop(stages::MODEL, t);
            }
        }

        let t = stages::start();

        buf.pos = buf
            .info
            .iter()
            .map(|g| GlyphPos { x_advance: self.font.advance(g.glyph, coords).unwrap_or(0.0), ..GlyphPos::default() })
            .collect();
        if self.zero_marks && self.shaper.zero_marks() == ZeroMarks::ByGdefEarly {
            gpos::zero_mark_advances(&mut buf, self.hang);
        }
        stages::stop(stages::ADVANCES, t);
        if let Some(table) = &self.gpos {
            let mut a = Applier { table, gdef: &self.gdef, coords, buf: &mut buf, budget: &mut budget, gsub: false, rtl: self.rtl };
            for stage in &self.plan.gpos.stages {
                a.run_stage(stage);
            }
        }
        let t = stages::start();
        self.aat.kern(self.font, coords, &mut buf, self.plan.masks.kern, self.rtl);
        stages::stop(stages::AAT_KERN, t);
        let t = stages::start();
        if self.zero_marks && self.shaper.zero_marks() == ZeroMarks::ByGdefLate {
            gpos::zero_mark_advances(&mut buf, self.hang);
        }
        for (g, p) in buf.info.iter().zip(buf.pos.iter_mut()) {
            if g.flags & flag::IGNORABLE != 0 {
                (p.x_advance, p.y_advance, p.x_offset) = (0.0, 0.0, 0.0);
            }
        }
        gpos::resolve_attachments(&mut buf.pos, self.rtl);
        if self.fallback_marks {
            fallback::position_marks(self.font, coords, &mut buf, self.rtl, self.hang);
        }
        self.aat.finish(&mut buf);
        self.shaper.finish(&mut buf, &cx);

        let space = self.font.glyph(' ');
        let mut out: Vec<ShapedGlyph> = buf
            .info
            .iter()
            .zip(&buf.pos)
            .filter_map(|(g, p)| {
                // Default ignorables lost their advance and offset along the line before attachments.
                let glyph = if g.flags & flag::IGNORABLE != 0 { space? } else { g.glyph };
                Some(ShapedGlyph {
                    glyph,
                    cluster: g.cluster,
                    x_advance: p.x_advance,
                    y_advance: p.y_advance,
                    x_offset: p.x_offset,
                    y_offset: p.y_offset,
                })
            })
            .collect();
        if self.rtl {
            out.reverse();
        }
        stages::stop(stages::FINISH, t);
        out
    }
}

#[cfg(test)]
mod tests;
