//! Per-script shaping models. Each script maps to the model its OpenType script development
//! specification defines; the model chooses the features the plan turns on and the stages they
//! run in (the features of one stage run together, lookup by lookup in lookup list order), and
//! works on the buffer at fixed points:
//!
//! 1. `setup`, after the character stage and before any GSUB lookup: character categories,
//!    syllables, reordering, and the masks of features it applies to some glyphs only
//!    (`FeatureSet::enable_manual`, `MaskPlan::mask`);
//! 2. `pause`, after the GSUB stages it ended with `FeatureSet::pause`;
//! 3. `ZeroMarks`: when mark advances are zeroed;
//! 4. `finish`, after positioning.
//!
//! A model may also change normalization (`normalization`), use GPOS only under its own script
//! tag (`gpos_script`), and decline the old `kern` table and fallback mark positioning
//! (`fallback_position`).

use super::buffer::Buffer;
use super::chars::Normalization;
use super::gdef::Gdef;
use super::indic::Indic;
use super::layout::LayoutTable;
use super::plan::{FeaturePlan, FeatureSet, MaskPlan};
use super::script::Script;
use super::{arabic, hebrew, thai};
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
    /// GDEF marks, before GPOS (so GPOS may give them an advance).
    ByGdefEarly,
    /// GDEF marks, after GPOS.
    ByGdefLate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Shaper {
    /// The standard model: no reordering or contextual analysis (Latin, Greek, Cyrillic, Armenian,
    /// Georgian, CJK and every other script without its own model).
    Standard,
    /// Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu, Kannada, Malayalam
    /// (`indic`), which map their characters themselves (`Indic::map_chars`).
    Indic(Indic),
    /// Arabic and Syriac (`arabic`).
    Arabic,
    /// The other joining scripts: their joining forms (`arabic`); Mongolian also gives its free
    /// variation selectors the forms of their letters.
    Joining { mongolian: bool },
    /// Hebrew (`hebrew`).
    Hebrew,
    /// Thai and Lao (`thai`); old Thai fonts without Thai GSUB get private-use shapes.
    Thai { private_use: bool },
}

impl Shaper {
    /// The model for a run's script; `gsub_script` is the tag the font's GSUB has the script
    /// under, which picks between a script's old and new models.
    pub fn for_script(script: Option<&Script>, gsub_script: Option<Tag>) -> Shaper {
        let Some(script) = script else { return Shaper::Standard };
        if let Some(m) = Indic::new(script.iso, gsub_script) {
            return Shaper::Indic(m);
        }
        match &script.iso {
            b"Arab" => Shaper::Arabic,
            // A Syriac font made for the default script is shaped as one.
            b"Syrc" if gsub_script != Some(Tag(*b"DFLT")) => Shaper::Arabic,
            b"Mong" => Shaper::Joining { mongolian: true },
            b"Nkoo" | b"Phag" | b"Mand" | b"Mani" | b"Phlp" | b"Adlm" | b"Rohg" | b"Sogd" | b"Chrs" | b"Ougr" => {
                Shaper::Joining { mongolian: false }
            }
            b"Hebr" => Shaper::Hebrew,
            b"Thai" => Shaper::Thai { private_use: gsub_script != Some(Tag(*b"thai")) },
            b"Laoo" => Shaper::Thai { private_use: false },
            _ => Shaper::Standard,
        }
    }

    /// The features the model turns on by default, in the order its specification lists them.
    pub fn collect_features(self, set: &mut FeatureSet) {
        match self {
            Shaper::Indic(m) => return m.collect_features(set),
            Shaper::Arabic => arabic::collect_features(set),
            Shaper::Joining { .. } => arabic::collect_joining_features(set),
            Shaper::Standard | Shaper::Hebrew | Shaper::Thai { .. } => {}
        }
        // The common features, in the model's last stage unless it placed them earlier.
        // Substitution, then positioning; all in one stage, so lookups run in the order of the
        // font's lookup lists.
        for t in [b"ccmp", b"locl", b"rlig", b"calt", b"clig", b"liga", b"rclt"] {
            set.enable(Tag(*t));
        }
        for t in [b"abvm", b"blwm", b"curs", b"dist", b"kern", b"mark", b"mkmk"] {
            set.enable(Tag(*t));
        }
    }

    /// The model's steps in normalization (`gpos_marks`: the font positions marks with GPOS).
    pub fn normalization(self, gpos_marks: bool) -> Normalization {
        match self {
            Shaper::Arabic => Normalization { reorder: Some(arabic::reorder_marks), ..Normalization::default() },
            Shaper::Hebrew => Normalization {
                reorder: Some(hebrew::reorder_marks),
                compose: (!gpos_marks).then_some(hebrew::compose as fn(u32, u32) -> Option<u32>),
                ..Normalization::default()
            },
            Shaper::Thai { private_use } => Normalization {
                prepare: Some(if private_use { thai::prepare_private_use } else { thai::prepare }),
                ..Normalization::default()
            },
            Shaper::Standard | Shaper::Joining { .. } | Shaper::Indic(_) => Normalization::default(),
        }
    }

    /// The only GPOS script tag the model uses the font's GPOS under.
    pub fn gpos_script(self) -> Option<Tag> {
        (self == Shaper::Hebrew).then_some(Tag(*b"hebr"))
    }

    /// Whether the model positions with the old `kern` table when GPOS doesn't kern, and
    /// places marks from glyph extents when nothing else positions them (`fallback`).
    pub fn fallback_position(self) -> bool {
        !matches!(self, Shaper::Thai { .. } | Shaper::Joining { .. } | Shaper::Indic(_))
    }

    /// Before GSUB: categories, syllables, reordering and per-glyph feature masks.
    pub fn setup(self, buf: &mut Buffer, cx: &Context) {
        match self {
            Shaper::Indic(m) => m.setup(buf),
            Shaper::Arabic => arabic::setup(buf, cx, false),
            Shaper::Joining { mongolian } => arabic::setup(buf, cx, mongolian),
            Shaper::Standard | Shaper::Hebrew | Shaper::Thai { .. } => {}
        }
    }

    /// At a pause the model asked for.
    pub fn pause(self, id: u8, buf: &mut Buffer, cx: &Context) {
        match self {
            Shaper::Indic(m) => m.pause(id, buf, cx),
            Shaper::Arabic if id == arabic::PAUSE_STRETCH => arabic::record_stretch(buf),
            _ => {}
        }
    }

    pub fn zero_marks(self) -> ZeroMarks {
        match self {
            Shaper::Indic(_) => ZeroMarks::None,
            Shaper::Joining { .. } => ZeroMarks::ByGdefEarly,
            _ => ZeroMarks::ByGdefLate,
        }
    }

    /// After positioning (and attachment), in logical order.
    pub fn finish(self, buf: &mut Buffer, cx: &Context) {
        if self == Shaper::Arabic {
            arabic::stretch(buf, cx);
        }
    }
}
