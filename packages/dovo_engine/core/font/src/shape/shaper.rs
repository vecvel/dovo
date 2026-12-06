//! Per-script shaping models. Each script maps to the model its OpenType script development
//! specification defines; the model chooses the features the plan turns on and the stages they
//! run in (the features of one stage run together, lookup by lookup in lookup list order), and
//! works on the buffer at fixed points:
//!
//! 1. `setup`, after the character stage and before any GSUB lookup: character categories,
//!    syllables, reordering, and the masks of features it applies to some glyphs only
//!    (`FeatureSet::enable_manual`, `MaskPlan::mask`);
//! 2. `pause`, after the GSUB stages it ended with `FeatureSet::pause`;
//! 3. `ZeroMarks`: when mark advances are zeroed.

use super::buffer::{Buffer, GlyphInfo};
use super::chars;
use super::gdef::Gdef;
use super::indic::Indic;
use super::layout::LayoutTable;
use super::plan::{FeaturePlan, FeatureSet, MaskPlan};
use super::script::Script;
use crate::font::Font;
use crate::parse::Tag;

/// What a model sees of the run besides the buffer.
pub(super) struct Context<'x, 'a> {
    pub font: &'x Font<'a>,
    pub coords: &'x [i16],
    pub gdef: &'x Gdef<'a>,
    pub masks: &'x MaskPlan,
    pub rtl: bool,
    /// The GSUB script tag the font's lookups come from (`None` without GSUB or a script).
    pub gsub_script: Option<Tag>,
    pub gsub: Option<&'x LayoutTable<'a>>,
    pub plan: &'x FeaturePlan,
}

/// When mark advances are zeroed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ZeroMarks {
    /// Never: the font's positioning decides.
    None,
    /// GDEF marks, after GPOS.
    ByGdefLate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Shaper {
    /// The standard model: no reordering or contextual analysis (Latin, Greek, Cyrillic, Armenian,
    /// Georgian, CJK and every other script without its own model).
    Standard,
    /// Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu, Kannada, Malayalam.
    Indic(Indic),
}

impl Shaper {
    /// The model for a run's script; `gsub_script` is the tag the font's GSUB has the script
    /// under, which picks between a script's old and new models.
    pub fn for_script(script: Option<&Script>, gsub_script: Option<Tag>) -> Shaper {
        match script.and_then(|s| Indic::new(s.iso, gsub_script)) {
            Some(m) => Shaper::Indic(m),
            None => Shaper::Standard,
        }
    }

    /// Characters to nominal glyphs, with the model's normalization.
    pub fn map_chars(self, font: &Font, text: &str, rtl: bool) -> Vec<GlyphInfo> {
        match self {
            Shaper::Indic(m) => m.map_chars(font, text),
            Shaper::Standard => chars::map(font, text, rtl),
        }
    }

    /// The features the model turns on by default, in the order its specification lists them.
    pub fn collect_features(self, set: &mut FeatureSet) {
        match self {
            Shaper::Standard => {
                // Substitution, then positioning; all in one stage, so lookups run in the order of
                // the font's lookup lists.
                for t in [b"ccmp", b"locl", b"rlig", b"calt", b"clig", b"liga", b"rclt"] {
                    set.enable(Tag(*t));
                }
                for t in [b"abvm", b"blwm", b"curs", b"dist", b"kern", b"mark", b"mkmk"] {
                    set.enable(Tag(*t));
                }
            }
            Shaper::Indic(m) => m.collect_features(set),
        }
    }

    /// Before GSUB: categories, syllables, reordering and per-glyph feature masks.
    pub fn setup(self, buf: &mut Buffer, _cx: &Context) {
        if let Shaper::Indic(m) = self {
            m.setup(buf);
        }
    }

    /// At a pause the model asked for.
    pub fn pause(self, id: u8, buf: &mut Buffer, cx: &Context) {
        if let Shaper::Indic(m) = self {
            m.pause(id, buf, cx);
        }
    }

    pub fn zero_marks(self) -> ZeroMarks {
        match self {
            Shaper::Indic(_) => ZeroMarks::None,
            Shaper::Standard => ZeroMarks::ByGdefLate,
        }
    }

    /// Whether the old `kern` table stands in when GPOS has no kerning (the Indic model never
    /// uses it).
    pub fn legacy_kern(self) -> bool {
        matches!(self, Shaper::Standard)
    }
}
