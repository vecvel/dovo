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

use super::buffer::Buffer;
use super::gdef::Gdef;
use super::plan::{FeatureSet, MaskPlan};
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
}

impl Shaper {
    /// The model for a run's script; `gsub_script` is the tag the font's GSUB has the script
    /// under, which picks between a script's old and new models.
    pub fn for_script(_script: Option<&Script>, _gsub_script: Option<Tag>) -> Shaper {
        Shaper::Standard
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
        }
    }

    /// Before GSUB: categories, syllables, reordering and per-glyph feature masks.
    pub fn setup(self, _buf: &mut Buffer, _cx: &Context) {}

    /// At a pause the model asked for.
    pub fn pause(self, _id: u8, _buf: &mut Buffer, _cx: &Context) {}

    pub fn zero_marks(self) -> ZeroMarks {
        ZeroMarks::ByGdefLate
    }

    /// Whether the model positions with the old `kern` table when GPOS doesn't kern.
    pub fn fallback_position(self) -> bool {
        true
    }
}
