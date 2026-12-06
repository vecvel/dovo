//! Thai and Lao: the standard features, after two steps on the characters before normalization.
//!
//! - Sara Am (U+0E33, Lao U+0EB3) is nikhahit + sara aa drawn as one; it becomes the two, and the
//!   nikhahit moves back over the marks above the consonant before it, so it sits under any tone
//!   mark ("ดั๋า" style stacking, as Thai typesetting has it).
//! - A Thai font without Thai GSUB gets the shapes of the old Thai fonts (W. Thep's "Thai
//!   OpenType shaping" notes): marks above or below a consonant move by switching to the font's
//!   private-use variants (Windows or Mac code points), lowered under nothing, shifted left of a
//!   tall consonant, and a consonant drops its descender for a vowel below.
//!
//! Neither script positions marks by fallback, nor uses the old `kern` table.

use crate::font::Font;

/// A character of the text and its byte offset.
pub(super) type Text = Vec<(u32, u32)>;

/// A mark above the consonant, in Thai or (0x80 higher) Lao.
fn is_above(c: u32) -> bool {
    matches!(c & !0x80, 0x0E31 | 0x0E34..=0x0E37 | 0x0E3B | 0x0E47..=0x0E4E) && (0x0E00..=0x0EFF).contains(&c)
}

/// Splits each Sara Am and moves its nikhahit before the marks above.
fn split_sara_am(text: &mut Text) {
    let mut i = 0;
    while i < text.len() {
        let (c, at) = text[i];
        if c != 0x0E33 && c != 0x0EB3 {
            i += 1;
            continue;
        }
        text[i].0 = c - 1;
        let mut to = i;
        while to > 0 && is_above(text[to - 1].0) {
            to -= 1;
        }
        text.insert(to, (c + 0x1A, at));
        i += 2;
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Consonant {
    Plain,
    /// Ascends to the height of the marks above (po pla, fo fa, fo fan).
    Tall,
    /// Has a descender a vowel below replaces (yo ying, tho than).
    LooseTail,
    /// Has a descender that stays (do chada, to patak).
    FixedTail,
    /// Not a consonant.
    Other,
}

fn consonant(c: u32) -> Consonant {
    match c {
        0x0E1B | 0x0E1D | 0x0E1F => Consonant::Tall,
        0x0E0D | 0x0E10 => Consonant::LooseTail,
        0x0E0E | 0x0E0F => Consonant::FixedTail,
        0x0E01..=0x0E2E => Consonant::Plain,
        _ => Consonant::Other,
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mark {
    /// Vowels and signs above.
    Above,
    Below,
    Tone,
}

fn mark(c: u32) -> Option<Mark> {
    match c {
        0x0E31 | 0x0E34..=0x0E37 | 0x0E47 | 0x0E4D | 0x0E4E => Some(Mark::Above),
        0x0E38..=0x0E3A => Some(Mark::Below),
        0x0E48..=0x0E4C => Some(Mark::Tone),
        _ => None,
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Move {
    Down,
    Left,
    DownLeft,
    /// On the consonant: without its descender.
    NoTail,
}

/// (character, Windows variant, Mac variant) for each move.
const DOWN: [(u32, u32, u32); 8] = [
    (0x0E48, 0xF70A, 0xF88B),
    (0x0E49, 0xF70B, 0xF88E),
    (0x0E4A, 0xF70C, 0xF891),
    (0x0E4B, 0xF70D, 0xF894),
    (0x0E4C, 0xF70E, 0xF897),
    (0x0E38, 0xF718, 0xF89B),
    (0x0E39, 0xF719, 0xF89C),
    (0x0E3A, 0xF71A, 0xF89D),
];
const DOWN_LEFT: [(u32, u32, u32); 5] =
    [(0x0E48, 0xF705, 0xF88C), (0x0E49, 0xF706, 0xF88F), (0x0E4A, 0xF707, 0xF892), (0x0E4B, 0xF708, 0xF895), (0x0E4C, 0xF709, 0xF898)];
const LEFT: [(u32, u32, u32); 12] = [
    (0x0E48, 0xF713, 0xF88A),
    (0x0E49, 0xF714, 0xF88D),
    (0x0E4A, 0xF715, 0xF890),
    (0x0E4B, 0xF716, 0xF893),
    (0x0E4C, 0xF717, 0xF896),
    (0x0E31, 0xF710, 0xF884),
    (0x0E34, 0xF701, 0xF885),
    (0x0E35, 0xF702, 0xF886),
    (0x0E36, 0xF703, 0xF887),
    (0x0E37, 0xF704, 0xF888),
    (0x0E47, 0xF712, 0xF889),
    (0x0E4D, 0xF711, 0xF899),
];
const NO_TAIL: [(u32, u32, u32); 2] = [(0x0E0D, 0xF70F, 0xF89A), (0x0E10, 0xF700, 0xF89E)];

/// The private-use variant of `c` for `m` the font has, else `c`.
fn moved(font: &Font, c: u32, m: Move) -> u32 {
    let table: &[(u32, u32, u32)] = match m {
        Move::Down => &DOWN,
        Move::DownLeft => &DOWN_LEFT,
        Move::Left => &LEFT,
        Move::NoTail => &NO_TAIL,
    };
    let Some(&(_, windows, mac)) = table.iter().find(|e| e.0 == c) else { return c };
    [windows, mac].into_iter().find(|&v| char::from_u32(v).and_then(|v| font.glyph(v)).is_some()).unwrap_or(c)
}

/// The old fonts' private-use shapes. Above a consonant, marks stack from the consonant's top:
/// a tone mark with nothing under it drops (left too, beside a tall consonant), and a mark
/// beside a tall consonant shifts left; below, a vowel takes a loose descender's place, and one
/// under a fixed descender (or another vowel) drops.
fn private_use_shapes(font: &Font, text: &mut Text) {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Above {
        Empty,
        TallEmpty,
        TallOne,
        Done,
    }
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Below {
        Clear,
        LooseTail,
        Blocked,
    }
    let (mut above, mut below, mut base) = (Above::Done, Below::Blocked, 0);
    for i in 0..text.len() {
        let c = text[i].0;
        let Some(m) = mark(c) else {
            let k = consonant(c);
            above = match k {
                Consonant::Tall => Above::TallEmpty,
                Consonant::Other => Above::Done,
                _ => Above::Empty,
            };
            below = match k {
                Consonant::Plain | Consonant::Tall => Below::Clear,
                Consonant::LooseTail => Below::LooseTail,
                _ => Below::Blocked,
            };
            base = i;
            continue;
        };
        let (up, next_above) = match (above, m) {
            (_, Mark::Below) | (Above::Done, _) => (None, above),
            (Above::Empty, Mark::Above) | (Above::TallOne, Mark::Above) => (None, Above::Done),
            (Above::Empty, Mark::Tone) => (Some(Move::Down), Above::Done),
            (Above::TallEmpty, Mark::Above) => (Some(Move::Left), Above::TallOne),
            (Above::TallEmpty, Mark::Tone) => (Some(Move::DownLeft), Above::TallOne),
            (Above::TallOne, Mark::Tone) => (Some(Move::Left), Above::Done),
        };
        let (down, next_below) = match (below, m) {
            (Below::Clear, Mark::Below) => (None, Below::Blocked),
            (Below::LooseTail, Mark::Below) => (Some(Move::NoTail), Below::Blocked),
            (Below::Blocked, Mark::Below) => (Some(Move::Down), Below::Blocked),
            (b, _) => (None, b),
        };
        above = next_above;
        below = next_below;
        match up.or(down) {
            Some(Move::NoTail) => text[base].0 = moved(font, text[base].0, Move::NoTail),
            Some(mv) => text[i].0 = moved(font, c, mv),
            None => {}
        }
    }
}

/// Thai and Lao text before normalization.
pub(super) fn prepare(_font: &Font, text: &mut Text) {
    split_sara_am(text);
}

/// Thai text for a font without Thai GSUB, before normalization.
pub(super) fn prepare_private_use(font: &Font, text: &mut Text) {
    split_sara_am(text);
    private_use_shapes(font, text);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sara_am_splits_under_the_tone_mark() {
        let mut t: Text = [0x0E14, 0x0E4B, 0x0E33, 0x0E01].iter().enumerate().map(|(i, &c)| (c, i as u32 * 3)).collect();
        split_sara_am(&mut t);
        assert_eq!(t, [(0x0E14, 0), (0x0E4D, 6), (0x0E4B, 3), (0x0E32, 6), (0x0E01, 9)]);
        let mut t: Text = vec![(0x0EB3, 0)];
        split_sara_am(&mut t);
        assert_eq!(t, [(0x0ECD, 0), (0x0EB2, 0)]);
    }

    #[test]
    fn character_classes() {
        assert!(is_above(0x0E4B) && is_above(0x0ECB) && is_above(0x0E31) && !is_above(0x0E38) && !is_above(0x0F4B));
        assert!(consonant(0x0E1B) == Consonant::Tall && consonant(0x0E14) == Consonant::Plain && consonant(0x0E32) == Consonant::Other);
        assert!(mark(0x0E49) == Some(Mark::Tone) && mark(0x0E38) == Some(Mark::Below) && mark(0x0E32).is_none());
    }
}
