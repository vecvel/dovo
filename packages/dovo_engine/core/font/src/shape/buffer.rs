//! The glyph buffer the shaping stages work on, in logical order.

use super::gdef::{Gdef, class};
use super::layout::Digest;

/// Per-glyph flags.
pub(super) mod flag {
    /// From a default ignorable character: skipped while matching, removed from the output.
    pub const IGNORABLE: u8 = 1;
    /// U+200C ZERO WIDTH NON-JOINER: never skipped, so it breaks ligatures and contexts.
    pub const NON_JOINER: u8 = 2;
    /// From a nonspacing mark character: the mark class when GDEF has no glyph classes.
    pub const UNICODE_MARK: u8 = 4;
    // 8 is chars::NEEDS_RTLM.
    /// A GSUB substitution replaced the glyph.
    pub const SUBSTITUTED: u8 = 16;
    /// A ligature substitution of several glyphs made the glyph (multiple substitutions keep it).
    pub const LIGATED: u8 = 32;
    /// One of the glyphs a multiple substitution made, since its last ligation (its `lig_comp`
    /// counts them from 0).
    pub const MULTIPLIED: u8 = 64;
}

#[derive(Clone, Copy, Debug, Default)]
pub(super) struct GlyphInfo {
    pub glyph: u16,
    /// Byte offset in the text of the first character the glyph came from.
    pub cluster: u32,
    /// Feature bits (see `plan`).
    pub mask: u32,
    /// GDEF glyph class (`gdef::class`), 0 when unknown.
    pub class: u8,
    pub mark_class: u8,
    pub flags: u8,
    /// The ligature this glyph formed (on the ligature) or was inside (on a mark), 0 for none.
    pub lig_id: u8,
    /// On a mark inside a ligature: the 1-based component it followed (0 elsewhere).
    pub lig_comp: u8,
    /// On a ligature: its component count.
    pub lig_count: u8,
    /// The character the glyph came from (a ligature keeps its first character's, a multiple
    /// substitution's glyphs their source's).
    pub cp: u32,
    /// The order class of the character among marks (`chars::mark_order`, 0 for none).
    pub ccc: u8,
    /// Free for the script's shaping model: a character category, a position, a syllable.
    pub cat: u8,
    pub pos: u8,
    pub syllable: u8,
}

impl GlyphInfo {
    #[inline]
    pub fn is_mark(&self) -> bool {
        self.class == class::MARK
    }
}

/// How a glyph's position depends on another one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum Attach {
    #[default]
    None,
    /// A mark placed on the glyph at this index: its offset follows that glyph's.
    Mark(u32),
    /// A cursive child of the glyph at this index: its cross-stream offset follows that glyph's.
    Cursive(u32),
}

#[derive(Clone, Copy, Debug, Default)]
pub(super) struct GlyphPos {
    pub x_advance: f32,
    pub y_advance: f32,
    pub x_offset: f32,
    pub y_offset: f32,
    pub attach: Attach,
}

#[derive(Debug, Default)]
pub(super) struct Buffer {
    pub info: Vec<GlyphInfo>,
    pub pos: Vec<GlyphPos>,
    /// The longest the buffer may grow (multiple substitutions stop there).
    pub max_len: usize,
    /// Every glyph the buffer has held, so lookups that start at none of them are skipped.
    pub digest: Digest,
    next_lig_id: u8,
}

impl Buffer {
    pub fn new(info: Vec<GlyphInfo>) -> Buffer {
        let max_len = info.len().saturating_mul(16).max(1024);
        let mut digest = Digest::default();
        info.iter().for_each(|g| digest.add(g.glyph));
        Buffer { info, pos: Vec::new(), max_len, digest, next_lig_id: 0 }
    }

    pub fn len(&self) -> usize {
        self.info.len()
    }

    /// A fresh ligature id (they wrap after 255; only ids of neighbouring glyphs are compared).
    pub fn new_lig_id(&mut self) -> u8 {
        self.next_lig_id = self.next_lig_id.wrapping_add(1).max(1);
        self.next_lig_id
    }

    /// Sets a glyph's classes from GDEF, or from the character when GDEF has no glyph classes
    /// (`fallback` is the class a substitution gives: ligature for ligatures).
    pub fn classify(info: &mut GlyphInfo, gdef: &Gdef, fallback: Option<u8>) {
        if gdef.has_glyph_classes() {
            info.class = gdef.glyph_class(info.glyph);
        } else if let Some(c) = fallback {
            info.class = c;
        } else if info.class == 0 {
            info.class = if info.flags & flag::UNICODE_MARK != 0 { class::MARK } else { class::BASE };
        }
        info.mark_class = if info.is_mark() { gdef.mark_attach_class(info.glyph) } else { 0 };
    }
}
