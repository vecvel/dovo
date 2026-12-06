//! Text to nominal glyphs: canonical normalization against the font's repertoire, cmap lookup
//! with Unicode variation sequences (cmap format 14), mirroring in right-to-left runs, and the
//! character properties later stages need (default ignorables, nonspacing marks).
//!
//! Normalization follows the Unicode canonical algorithms, with the font deciding: a character
//! the font lacks is decomposed when the font has every part; marks are put in canonical order;
//! then a base with all its marks becomes one character when they all compose and the font has
//! the result, else the cluster stays decomposed for the font's mark positioning, so one
//! cluster never mixes a partial composite with marks the font positions around another base.
//! So "e" + U+0302 + U+0301 shows the font's "ế", a font without "ỡ" gets "o" with both marks
//! rather than "õ" with a horn, and "ǻ" falls back to "å" + U+0301 in a font without it.

use super::buffer::{GlyphInfo, flag};
use super::char_data::{
    COMBINING_CLASSES, COMBINING_CLASSES_END, COMPOSITIONS, DECOMPOSITIONS, IGNORABLES, IGNORABLES_END, MARKS, MARKS_END, MIRRORS,
};
use super::script::find_range;
use crate::font::Font;
use crate::tables::cmap::Variant;

/// No character below this is a mark, has a combining class or is the second of a primary
/// composite, so Latin text skips the table searches.
const FIRST_COMBINING: u32 = 0x300;

fn is_mark(c: u32) -> bool {
    c >= FIRST_COMBINING && find_range(&MARKS, &MARKS_END, c, 0).is_some()
}

fn is_ignorable(c: u32) -> bool {
    find_range(&IGNORABLES, &IGNORABLES_END, c, 0).is_some()
}

fn is_variation_selector(c: u32) -> bool {
    matches!(c, 0xFE00..=0xFE0F | 0xE0100..=0xE01EF | 0x180B..=0x180D | 0x180F)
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
fn decomposition(c: u32) -> Option<(u32, u32)> {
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
fn composition(a: u32, b: u32) -> Option<u32> {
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
struct Char {
    c: u32,
    cluster: u32,
    /// A variation selector following the character, or 0.
    selector: u32,
    /// The font's nominal glyph for `c` (0 when it has none).
    glyph: u16,
}

fn glyph_of(font: &Font, c: u32) -> Option<u16> {
    char::from_u32(c).and_then(|c| font.glyph(c))
}

/// Decomposes `c` into characters the font has, all or nothing (canonical decompositions are at
/// most four levels deep).
fn decompose(font: &Font, c: u32, cluster: u32, out: &mut Vec<Char>, depth: u8) -> bool {
    if let Some(glyph) = glyph_of(font, c) {
        out.push(Char { c, cluster, selector: 0, glyph });
        return true;
    }
    let Some((a, b)) = decomposition(c).filter(|_| depth < 8) else { return false };
    let mark = out.len();
    if decompose(font, a, cluster, out, depth + 1) && (b == 0 || decompose(font, b, cluster, out, depth + 1)) {
        return true;
    }
    out.truncate(mark);
    false
}

/// The characters of `text`, normalized against the font.
fn normalize(font: &Font, text: &str) -> Vec<Char> {
    let mut chars: Vec<Char> = Vec::with_capacity(text.len());
    for (at, ch) in text.char_indices() {
        let c = ch as u32;
        if is_variation_selector(c)
            && let Some(last) = chars.last_mut().filter(|l| l.selector == 0)
        {
            last.selector = c;
            continue;
        }
        if !decompose(font, c, at as u32, &mut chars, 0) {
            chars.push(Char { c, cluster: at as u32, selector: 0, glyph: 0 });
        }
    }
    // Canonical order: each run of marks sorted by combining class, stably.
    let mut i = 0;
    while i < chars.len() {
        if combining_class(chars[i].c) == 0 {
            i += 1;
            continue;
        }
        let start = i;
        while i < chars.len() && combining_class(chars[i].c) != 0 {
            i += 1;
        }
        if i - start > 1 {
            chars[start..i].sort_by_key(|x| combining_class(x.c));
        }
    }
    // Canonical composition, all or nothing per cluster: a starter with the marks after it (and
    // the starters that compose with it, as Hangul jamo do) becomes one character when every
    // part composes and the font has the result; otherwise the cluster stays as it is. A
    // character with a variation selector never composes.
    let mut out: Vec<Char> = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        let start = i;
        let mut composite = (chars[i].selector == 0 && combining_class(chars[i].c) == 0).then_some(chars[i].c);
        i += 1;
        while i < chars.len() && combining_class(chars[i].c) == 0 {
            match composite.and_then(|c| composition(c, chars[i].c)).filter(|_| chars[i].selector == 0) {
                Some(p) => {
                    composite = Some(p);
                    i += 1;
                }
                None => break,
            }
        }
        while i < chars.len() && combining_class(chars[i].c) != 0 {
            composite = composite.and_then(|c| composition(c, chars[i].c)).filter(|_| chars[i].selector == 0);
            i += 1;
        }
        let part = &chars[start..i];
        match composite.filter(|_| part.len() > 1).and_then(|c| Some((c, glyph_of(font, c)?))) {
            Some((c, glyph)) => out.push(Char { c, cluster: part.iter().map(|x| x.cluster).min().unwrap_or(0), selector: 0, glyph }),
            None => out.extend_from_slice(part),
        }
    }
    out
}

/// The nominal glyph of every character of `text`, in logical order. A variation selector the
/// font supports with its base selects the base's glyph; selectors are dropped.
pub(super) fn map(font: &Font, text: &str, rtl: bool) -> Vec<GlyphInfo> {
    normalize(font, text)
        .into_iter()
        .map(|ch| {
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
            if ch.selector != 0
                && let Some(Variant::Glyph(g)) = font.cmap().variant(c, ch.selector)
                && g < font.num_glyphs()
            {
                glyph = g;
            }
            GlyphInfo { glyph, cluster: ch.cluster, flags, cp: c, ccc: combining_class(ch.c), ..GlyphInfo::default() }
        })
        .collect()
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
