//! Subsets for embedding (PDF FontFile2 and FontFile3): the glyphs a document uses, their
//! closure (composite components, `seac` parts), and fonts rebuilt with only those glyphs. A
//! variable font is instanced at the given coordinates, since a document embeds one static
//! instance. [`pdf`] gives the width arrays and the ToUnicode map that go with them.

pub mod cff;
pub mod pdf;
pub mod truetype;

use crate::font::Font;
use std::collections::BTreeSet;

/// Which glyph ids the subset has.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Numbering {
    /// Kept glyphs keep their ids; the others become empty (content streams and CIDToGIDMap
    /// Identity stay valid).
    #[default]
    Keep,
    /// Kept glyphs are renumbered densely in their original order, .notdef first.
    Compact,
}

/// The subset's glyph list: the requested glyphs, .notdef, and everything they draw with.
#[derive(Clone, Debug)]
pub struct Plan {
    /// Original glyph ids, sorted; glyph 0 first.
    pub glyphs: Vec<u16>,
    pub numbering: Numbering,
}

impl Plan {
    pub fn new(glyphs: impl IntoIterator<Item = u16>, numbering: Numbering) -> Plan {
        let mut set: BTreeSet<u16> = glyphs.into_iter().collect();
        set.insert(0);
        Plan { glyphs: set.into_iter().collect(), numbering }
    }

    /// The subset's id for an original glyph.
    pub fn new_id(&self, old: u16) -> Option<u16> {
        match self.numbering {
            Numbering::Keep => self.glyphs.binary_search(&old).ok().map(|_| old),
            Numbering::Compact => self.glyphs.binary_search(&old).ok().map(|i| i as u16),
        }
    }

    /// The subset's glyph count.
    pub fn count(&self) -> u16 {
        match self.numbering {
            Numbering::Keep => self.glyphs.last().map_or(1, |&g| g + 1),
            Numbering::Compact => self.glyphs.len() as u16,
        }
    }

    /// (new id, original id) for every glyph of the subset.
    pub fn pairs(&self) -> impl Iterator<Item = (u16, u16)> + '_ {
        self.glyphs.iter().enumerate().map(|(i, &g)| (if self.numbering == Numbering::Keep { g } else { i as u16 }, g))
    }
}

/// Characters for the subset's `cmap`.
#[derive(Clone, Debug, Default)]
pub enum CmapChoice {
    /// Unicode mappings of the kept glyphs from the font's own `cmap`.
    #[default]
    Unicode,
    /// A symbolic font's codes (PDF simple TrueType fonts): (3,0) at U+F000 + code and (1,0).
    Codes(Vec<(u8, u16)>),
}

/// Unicode for every glyph the font's `cmap` reaches (the lowest character mapping to it).
pub fn glyph_to_unicode(font: &Font) -> std::collections::HashMap<u16, char> {
    let mut map = std::collections::HashMap::new();
    if let Some(st) = font.cmap().unicode_subtable() {
        st.for_each(|c, g| {
            if let Some(ch) = char::from_u32(c) {
                map.entry(g).or_insert(ch);
            }
        });
    }
    map
}
