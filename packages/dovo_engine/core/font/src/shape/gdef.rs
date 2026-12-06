//! GDEF: glyph classes, mark attachment classes, mark glyph sets and the item variation store
//! that device tables in GPOS point into.

use super::layout::{ClassDef, Coverage, offset16, offset32, u16_};
use super::memo::Memo;
use crate::font::Font;
use crate::var::store::ItemVariationStore;

/// Glyph classes as GDEF numbers them.
pub(super) mod class {
    pub const BASE: u8 = 1;
    pub const LIGATURE: u8 = 2;
    pub const MARK: u8 = 3;
}

const MAX_MARK_SETS: usize = 1024;

#[derive(Clone, Debug, Default)]
pub(super) struct Gdef<'a> {
    glyph_classes: Option<ClassDef<'a>>,
    mark_attach: ClassDef<'a>,
    pub mark_sets: Vec<Coverage<'a>>,
    pub store: Option<ItemVariationStore<'a>>,
    /// Per glyph: its class (low 3 bits, 7 for any class above 6) and mark attachment class.
    props: Memo,
}

/// Mark attachment classes up to this are memoized (with the class, below `u16::MAX`).
const MEMO_ATTACH: u16 = 0x1FFE;

impl<'a> Gdef<'a> {
    /// A damaged GDEF loses only the parts that are damaged.
    pub fn parse(data: &'a [u8]) -> Gdef<'a> {
        let mut g = Gdef::default();
        if u16_(data, 0) != Some(1) {
            return g;
        }
        let minor = u16_(data, 2).unwrap_or(0);
        g.glyph_classes = offset16(data, 4).and_then(ClassDef::parse);
        g.mark_attach = ClassDef::at(data, 10);
        if minor >= 2
            && let Some(sets) = offset16(data, 12).filter(|s| u16_(s, 0) == Some(1))
        {
            let n = (u16_(sets, 2).unwrap_or(0) as usize).min(MAX_MARK_SETS);
            g.mark_sets = (0..n).map(|i| offset32(sets, 4 + i * 4).and_then(Coverage::parse).unwrap_or(Coverage::EMPTY)).collect();
        }
        if minor >= 3 {
            g.store = offset32(data, 14).and_then(|s| ItemVariationStore::parse(s).ok());
        }
        g
    }

    /// Drops the glyph classes when they contradict the font's own characters: some shipped
    /// fonts class the glyph of an ASCII character (a quotation mark) or a Latin letter as a
    /// mark, often with combining marks classed as bases, which zeroes the wrong advances and
    /// hides glyphs from lookups that skip marks. Classes then come from the characters, as for
    /// a font without them; the other GDEF parts stay.
    pub fn check_classes(&mut self, font: &Font) {
        // Printable ASCII and the Latin letters up to U+024F: none of them is a mark.
        let never_marks = (0x21u32..0x7F).chain(0xC0..0x250).filter(|&c| c != 0xD7 && c != 0xF7);
        let contradicts = never_marks.filter_map(char::from_u32).any(|c| font.glyph(c).is_some_and(|g| self.glyph_class(g) == class::MARK));
        if contradicts {
            self.glyph_classes = None;
        }
    }

    pub fn has_glyph_classes(&self) -> bool {
        self.glyph_classes.is_some()
    }

    /// Memoizes the glyph classes of a font with `num_glyphs` glyphs (after `check_classes`).
    pub fn memoize(&mut self, num_glyphs: u16) {
        self.props = Memo::new(num_glyphs as usize);
    }

    fn props(&self, glyph: u16) -> (u8, u16) {
        let raw = || {
            let class = self.glyph_classes.map_or(0, |c| c.get(glyph).min(7));
            let attach = self.mark_attach.get(glyph);
            if attach > MEMO_ATTACH { u16::MAX } else { class | attach << 3 }
        };
        match self.props.get(glyph as usize, raw) {
            u16::MAX => (self.glyph_classes.map_or(0, |c| c.get(glyph).min(7)) as u8, self.mark_attach.get(glyph)),
            v => ((v & 7) as u8, v >> 3),
        }
    }

    /// The glyph's class (0 when GDEF doesn't classify it; 7 stands for any class above 6, which
    /// all mean nothing).
    pub fn glyph_class(&self, glyph: u16) -> u8 {
        self.props(glyph).0
    }

    pub fn mark_attach_class(&self, glyph: u16) -> u8 {
        self.props(glyph).1.min(255) as u8
    }
}
