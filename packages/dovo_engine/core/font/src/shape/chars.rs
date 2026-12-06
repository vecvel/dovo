//! Text to nominal glyphs: canonical normalization against the font's repertoire, cmap lookup
//! with Unicode variation sequences (cmap format 14), mirroring in right-to-left runs, and the
//! character properties later stages need (default ignorables, nonspacing marks).
//!
//! Normalization follows the Unicode canonical algorithms with the font deciding (see
//! `normalize`), with some scripts' mark classes renumbered ([`mark_order`]) and the steps the
//! script's shaping model adds ([`Normalization`]): "e" + U+0302 + U+0301 shows the font's "ế", "â" + U+0323 its "ậ", and a font
//! without "ỡ" gets "ơ" + U+0303.

use super::buffer::{GlyphInfo, flag};
use super::char_data::{
    COMBINING_CLASSES, COMBINING_CLASSES_END, COMPOSITIONS, DECOMPOSITIONS, IGNORABLES, IGNORABLES_END, MARKS, MARKS_END, MIRRORS,
};
use super::script::find_range;
use super::memo::Memo;
use crate::font::Font;
use crate::tables::cmap::Variant;

/// No character below this is a mark, has a combining class or is the second of a primary
/// composite, so Latin text skips the table searches.
const FIRST_COMBINING: u32 = 0x300;

pub(super) fn is_mark(c: u32) -> bool {
    c >= FIRST_COMBINING && find_range(&MARKS, &MARKS_END, c, 0).is_some()
}

pub(super) fn is_ignorable(c: u32) -> bool {
    find_range(&IGNORABLES, &IGNORABLES_END, c, 0).is_some()
}

/// Variation selectors that pick a glyph through the cmap. The Mongolian free variation selectors
/// stay characters of their own: Mongolian fonts select forms with them in GSUB contexts.
pub(super) fn is_variation_selector(c: u32) -> bool {
    matches!(c, 0xFE00..=0xFE0F | 0xE0100..=0xE01EF)
}

/// For a Bidi_Mirrored character: its mirror, or 0 when it has none.
fn mirror(c: u32) -> Option<u32> {
    MIRRORS.binary_search_by_key(&c, |m| m.0).ok().map(|i| MIRRORS[i].1)
}

pub(super) fn combining_class(c: u32) -> u8 {
    if c < FIRST_COMBINING {
        return 0;
    }
    find_range(&COMBINING_CLASSES, &COMBINING_CLASSES_END, c, 8).map_or(0, |i| (COMBINING_CLASSES[i] & 0xFF) as u8)
}

/// The class marks are put in order by: the canonical combining class, with the fixed-position
/// classes of some scripts renumbered into the order their fonts are built for (as shaping engines
/// order them). Hebrew: the consonant modifiers (shin and sin dots, dagesh, rafe) and holam come
/// before the vowels, meteg after them. Arabic: shadda before the other harakat. Telugu: the length
/// marks before everything. Thai: sara u and uu before phinthu. Tibetan: sign u before sign i.
/// A few single marks move to the end of their run (Tai Tham sakot, Tibetan padma) or before the
/// vowel signs (Tibetan tsa-phru). Zero stays zero, so the runs of marks are the canonical ones.
pub(super) fn mark_order(c: u32) -> u8 {
    match c {
        0x1A60 | 0x0FC6 => return 254,
        0x0F39 => return 127,
        _ => {}
    }
    match combining_class(c) {
        // sheva, hataf segol, hataf patah, hataf qamats, hiriq, tsere, segol, patah, qamats,
        // holam, qubuts, dagesh, meteg, rafe, shin dot, sin dot (point varika keeps 26).
        cc @ 10..=25 => [22, 15, 16, 17, 23, 18, 19, 20, 21, 14, 24, 12, 25, 13, 10, 11][cc as usize - 10],
        33 => 27,
        cc @ 27..=32 => cc + 1,
        84 => 4,
        91 => 5,
        103 => 3,
        130 => 132,
        132 => 131,
        cc => cc,
    }
}

/// Runs of more marks than this keep their order (sorting them would cost too much).
const MAX_MARK_RUN: usize = 32;

/// Characters of a text with their byte offsets.
pub(super) type Text = Vec<(u32, u32)>;

/// What a script's shaping model changes in normalization.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct Normalization {
    /// Rewrites the text's characters (with their byte offsets) before anything else.
    pub prepare: Option<fn(&Font, &mut Text)>,
    /// Reorders a run of marks after they are sorted by [`mark_order`]; a mark it moves may get a
    /// new `order` so the run stays sorted.
    pub reorder: Option<fn(&mut [Char])>,
    /// Composes pairs Unicode doesn't (presentation forms for fonts without mark positioning).
    pub compose: Option<fn(u32, u32) -> Option<u32>>,
}

// Hangul syllables (Unicode chapter 3.12).
const S_BASE: u32 = 0xAC00;
const L_BASE: u32 = 0x1100;
const V_BASE: u32 = 0x1161;
const T_BASE: u32 = 0x11A7;
const V_COUNT: u32 = 21;
const T_COUNT: u32 = 28;
const N_COUNT: u32 = V_COUNT * T_COUNT;
const S_COUNT: u32 = 19 * N_COUNT;

/// One step of canonical decomposition: (first, second or 0).
pub(super) fn decomposition(c: u32) -> Option<(u32, u32)> {
    if (S_BASE..S_BASE + S_COUNT).contains(&c) {
        let s = c - S_BASE;
        return Some(if s.is_multiple_of(T_COUNT) {
            (L_BASE + s / N_COUNT, V_BASE + (s % N_COUNT) / T_COUNT)
        } else {
            (c - s % T_COUNT, T_BASE + s % T_COUNT)
        });
    }
    DECOMPOSITIONS.binary_search_by_key(&c, |d| d.0).ok().map(|i| (DECOMPOSITIONS[i].1, DECOMPOSITIONS[i].2))
}

/// The primary composite of a pair.
pub(super) fn composition(a: u32, b: u32) -> Option<u32> {
    if b < FIRST_COMBINING {
        return None;
    }
    if (L_BASE..L_BASE + 19).contains(&a) && (V_BASE..V_BASE + V_COUNT).contains(&b) {
        return Some(S_BASE + ((a - L_BASE) * V_COUNT + (b - V_BASE)) * T_COUNT);
    }
    if (S_BASE..S_BASE + S_COUNT).contains(&a) && (a - S_BASE).is_multiple_of(T_COUNT) && (T_BASE + 1..T_BASE + T_COUNT).contains(&b) {
        return Some(a + (b - T_BASE));
    }
    COMPOSITIONS.binary_search_by(|x| (x.0, x.1).cmp(&(a, b))).ok().map(|i| COMPOSITIONS[i].2)
}

/// Per-glyph flag beyond `buffer::flag`: the character is mirrored but the font has no glyph for
/// its mirror (or it has none), so the 'rtlm' feature applies to it.
pub(super) const NEEDS_RTLM: u8 = 8;

#[derive(Clone, Copy)]
pub(super) struct Char {
    pub c: u32,
    /// [`mark_order`] of `c`, or what the model's reordering set.
    pub order: u8,
    pub cluster: u32,
    /// A variation selector following the character, or 0.
    pub selector: u32,
    /// The font's nominal glyph for `c` (0 when it has none).
    pub glyph: u16,
}

impl Char {
    pub fn at(c: u32, cluster: u32, glyph: u16) -> Char {
        Char { c, order: mark_order(c), cluster, selector: 0, glyph }
    }
}

/// Characters below this have their glyphs memoized per plan: the Latin, Greek and Cyrillic
/// blocks, where text spends most of its lookups.
const MEMO_CHARS: usize = 0x530;

/// The font's cmap as shaping reads it, with the glyphs of the commonest characters memoized.
pub(super) struct CharMap<'x, 'a> {
    pub font: &'x Font<'a>,
    memo: &'x Memo,
}

impl<'x, 'a> CharMap<'x, 'a> {
    pub fn new(font: &'x Font<'a>, memo: &'x Memo) -> CharMap<'x, 'a> {
        CharMap { font, memo }
    }

    /// The memo a plan keeps for `new`.
    pub fn memo() -> Memo {
        Memo::new(MEMO_CHARS)
    }
}

impl<'a> std::ops::Deref for CharMap<'_, 'a> {
    type Target = Font<'a>;
    fn deref(&self) -> &Font<'a> {
        self.font
    }
}

pub(super) fn glyph_of(font: &CharMap, c: u32) -> Option<u16> {
    let lookup = || char::from_u32(c).and_then(|c| font.font.glyph(c)).unwrap_or(0);
    match font.memo.get(c as usize, lookup) {
        0 => None,
        g => Some(g),
    }
}

/// Decomposes `c` as far as its canonical decomposition goes with characters the font has: each
/// step needs the font to have the step's second character, and the first is decomposed further
/// or kept when the font has it. False when the font has neither `c` nor such a decomposition.
fn decompose(font: &CharMap, c: u32, cluster: u32, out: &mut Vec<Char>, depth: u8) -> bool {
    if let Some((a, b)) = decomposition(c).filter(|_| depth < 8) {
        let second = if b == 0 { Some(0) } else { glyph_of(font, b) };
        if let Some(gb) = second {
            let mark = out.len();
            let first = decompose(font, a, cluster, out, depth + 1)
                || glyph_of(font, a).map(|ga| out.push(Char::at(a, cluster, ga))).is_some();
            if first {
                if b != 0 {
                    out.push(Char::at(b, cluster, gb));
                }
                return true;
            }
            out.truncate(mark);
        }
    }
    match glyph_of(font, c) {
        Some(glyph) => {
            out.push(Char::at(c, cluster, glyph));
            true
        }
        None => false,
    }
}

/// Whether a character is a combining mark for normalization: nonspacing or with a combining
/// class.
fn combines(c: u32) -> bool {
    combining_class(c) != 0 || is_mark(c)
}

/// The characters of `text`, normalized against the font (the Unicode canonical algorithms,
/// with the font deciding).
///
/// 1. A character followed by a combining mark is decomposed as far as the font allows (so its
///    marks can recompose with its base in canonical order); any other character only when the
///    font lacks it.
/// 2. Each run of marks is put in canonical order (stable sort by [`mark_order`]), then the model
///    reorders it.
/// 3. Each mark composes with the starter before it when the pair has a primary composite the
///    font has and no mark between them blocks it (one of equal or higher class that stayed);
///    Hangul jamo compose into syllables the font has. A character with a variation selector
///    never composes.
fn normalize(font: &CharMap, text: &str, model: Normalization) -> Vec<Char> {
    let mut chars: Vec<Char> = Vec::with_capacity(text.len());
    let plain = text.char_indices().map(|(at, ch)| (ch as u32, at as u32));
    match model.prepare {
        Some(prepare) => {
            let mut input: Text = plain.collect();
            prepare(font, &mut input);
            read(font, input.into_iter(), &mut chars);
        }
        None => read(font, plain, &mut chars),
    }
    let mut i = 0;
    while i < chars.len() {
        if chars[i].order == 0 {
            i += 1;
            continue;
        }
        let start = i;
        while i < chars.len() && chars[i].order != 0 {
            i += 1;
        }
        let run = &mut chars[start..i];
        if run.len() > 1 && run.len() <= MAX_MARK_RUN {
            run.sort_by_key(|x| x.order);
            if let Some(reorder) = model.reorder {
                reorder(run);
            }
        }
    }
    let compose = |a: u32, b: u32| composition(a, b).or_else(|| model.compose.and_then(|f| f(a, b)));
    let mut out: Vec<Char> = Vec::with_capacity(chars.len());
    // The index in `out` of the current starter, and the class of the last mark kept after it.
    let mut starter: Option<usize> = None;
    let mut last_class = 0u8;
    for ch in chars {
        let class = ch.order;
        if let Some(s) = starter {
            let blocked = out.len() > s + 1 && last_class >= class.max(1);
            let base = out[s];
            let joins = (class != 0 || is_hangul_jamo(base.c, ch.c)) && !blocked;
            if joins
                && base.selector == 0
                && ch.selector == 0
                && let Some(p) = compose(base.c, ch.c)
                && let Some(glyph) = glyph_of(font, p)
            {
                out[s] = Char::at(p, base.cluster.min(ch.cluster), glyph);
                continue;
            }
        }
        if class == 0 {
            starter = Some(out.len());
            last_class = 0;
        } else {
            last_class = class;
        }
        out.push(ch);
    }
    out
}

/// Step 1 of `normalize`: the characters, decomposed, with their variation selectors.
fn read(font: &CharMap, input: impl Iterator<Item = (u32, u32)>, chars: &mut Vec<Char>) {
    let mut iter = input.peekable();
    while let Some((c, at)) = iter.next() {
        if is_variation_selector(c)
            && let Some(last) = chars.last_mut().filter(|l| l.selector == 0)
        {
            last.selector = c;
            continue;
        }
        let marked = iter.peek().is_some_and(|&(n, _)| combines(n));
        let done = match glyph_of(font, c).filter(|_| !marked) {
            Some(glyph) => {
                chars.push(Char::at(c, at, glyph));
                true
            }
            None => decompose(font, c, at, chars, 0),
        };
        if !done {
            chars.push(Char::at(c, at, 0));
        }
    }
}

/// Whether `b` composes with `a` as Hangul jamo (a leading consonant with a vowel, or an LV
/// syllable with a trailing consonant).
fn is_hangul_jamo(a: u32, b: u32) -> bool {
    ((L_BASE..L_BASE + 19).contains(&a) && (V_BASE..V_BASE + V_COUNT).contains(&b))
        || ((S_BASE..S_BASE + S_COUNT).contains(&a) && (a - S_BASE).is_multiple_of(T_COUNT) && (T_BASE + 1..T_BASE + T_COUNT).contains(&b))
}

/// The nominal glyph of every character of `text`, in logical order. A variation selector the
/// font supports with its base selects the base's glyph and goes; one it doesn't support stays
/// as a glyph of its own (a default ignorable).
pub(super) fn map(font: &CharMap, text: &str, rtl: bool, model: Normalization) -> Vec<GlyphInfo> {
    infos(font, normalize(font, text, model), rtl)
}

/// Glyph infos for normalized characters.
pub(super) fn infos(font: &CharMap, chars: Vec<Char>, rtl: bool) -> Vec<GlyphInfo> {
    let mut out = Vec::with_capacity(chars.len());
    for ch in chars {
        let (mut c, mut glyph) = (ch.c, ch.glyph);
        let mut flags = 0u8;
        if rtl && let Some(m) = mirror(c) {
            match glyph_of(font, m).filter(|_| m != 0) {
                Some(g) => (c, glyph) = (m, g),
                None => flags |= NEEDS_RTLM,
            }
        }
        if is_ignorable(c) {
            flags |= flag::IGNORABLE;
        }
        if c == 0x200C {
            flags |= flag::NON_JOINER;
        }
        if is_mark(c) {
            flags |= flag::UNICODE_MARK;
        }
        let mut selector = ch.selector;
        if selector != 0 {
            match font.cmap().variant(c, selector) {
                Some(Variant::Glyph(g)) if g < font.num_glyphs() => (glyph, selector) = (g, 0),
                Some(Variant::Default) if glyph != 0 => selector = 0,
                _ => {}
            }
        }
        out.push(GlyphInfo { glyph, cluster: ch.cluster, flags, cp: c, ccc: ch.order, ..GlyphInfo::default() });
        if selector != 0 {
            let glyph = glyph_of(font, selector).unwrap_or(0);
            out.push(GlyphInfo { glyph, cluster: ch.cluster, flags: flag::IGNORABLE, cp: selector, ..GlyphInfo::default() });
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn character_properties() {
        assert!(is_mark(0x301) && is_mark(0x20DD) && !is_mark(b'a' as u32));
        assert!(is_ignorable(0x200D) && is_ignorable(0xAD) && is_ignorable(0xFE0F) && !is_ignorable(0x20));
        assert_eq!(mirror('(' as u32), Some(')' as u32));
        assert_eq!(mirror(0x2211), Some(0)); // N-ARY SUMMATION: mirrored, no mirror character
        assert_eq!(mirror('a' as u32), None);
        assert_eq!((combining_class(0x301), combining_class(0x323), combining_class(0x31B), combining_class(b'a' as u32)), (230, 220, 216, 0));
    }

    #[test]
    fn canonical_pairs() {
        assert_eq!(decomposition(0x1EBF), Some((0xEA, 0x301))); // ế
        assert_eq!(decomposition(0xEA), Some((b'e' as u32, 0x302)));
        assert_eq!(decomposition(0x212B), Some((0xC5, 0))); // ANGSTROM SIGN, a singleton
        assert_eq!(composition(b'e' as u32, 0x302), Some(0xEA));
        assert_eq!(composition(0xEA, 0x301), Some(0x1EBF));
        assert_eq!(composition(0xC5, 0), None);
        assert_eq!(composition(0x0344, 0), None);
        // Hangul: 한 = ᄒ ᅡ ᆫ.
        assert_eq!(decomposition(0xD55C), Some((0xD558, 0x11AB)));
        assert_eq!(decomposition(0xD558), Some((0x1112, 0x1161)));
        assert_eq!(composition(0x1112, 0x1161), Some(0xD558));
        assert_eq!(composition(0xD558, 0x11AB), Some(0xD55C));
    }
}
