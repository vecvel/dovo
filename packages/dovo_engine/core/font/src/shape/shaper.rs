//! Per-script shaping models. Each script maps to the model its OpenType script development
//! specification defines; the model chooses the features the plan turns on and the stages they
//! run in (the features of one stage run together, lookup by lookup in lookup list order).
//! Scripts with contextual joining (Arabic and its relatives) and with syllable reordering (Indic,
//! the universal model) add their models here as further variants.

use super::plan::FeatureSet;
use super::script::Script;
use crate::parse::Tag;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Shaper {
    /// The standard model: no reordering or contextual analysis (Latin, Greek, Cyrillic, Armenian,
    /// Georgian, CJK and every other script without its own model).
    Standard,
}

impl Shaper {
    pub fn for_script(_script: Option<&Script>) -> Shaper {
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
}
