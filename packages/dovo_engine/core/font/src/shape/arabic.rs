//! Cursive joining and the Arabic shaping model.
//!
//! Joining (Unicode chapter 9.2, rules R1–R7, and the OpenType Syriac specification): every
//! character has a joining type. Transparent characters (most marks) are passed over; two
//! neighbouring characters join when the first joins its successor (dual- and left-joining
//! types, join-causing ones like ZWJ and tatweel) and the second its predecessor (dual- and
//! right-joining). A character joined on both sides takes its medial form, on one side its
//! initial or final form, on none its isolated form. Syriac Alaph has more finals: fin2 after a
//! right-joining letter, fin3 after Dalath or Rish, and med2 when it ends a joined run but more
//! letters of the word follow. The forms are the manual features isol, fina, fin2, fin3, medi,
//! med2 and init, set glyph by glyph.
//!
//! The Arabic and Syriac model (OpenType "Developing OpenType fonts for Arabic script" and its
//! Syriac counterpart) runs its features in the specification's stages: 'stch'; 'ccmp' and
//! 'locl'; each positional form on its own; 'rlig'; 'calt'; then 'liga', 'clig', 'mset' with the
//! common features. ZWJ is a glyph of the input of all of them, so it stops ligatures as ZWNJ
//! does. Before that, normalization moves the modifier combining marks (UAX #53) ahead of the
//! other marks below or above. After positioning, 'stch' tiles stretch to the width of the rest
//! of the word.
//!
//! The other joining scripts (Mongolian, N'Ko, Phags-pa, Mandaic, Manichaean, Psalter Pahlavi,
//! Adlam, Hanifi Rohingya, Sogdian, Chorasmian, Old Uyghur) get the joining forms isol, init,
//! medi and fina in the stage order of the universal shaping model; Mongolian free variation
//! selectors take the form of the letter they follow.

use super::arabic_data::{JOINING, JOINING_END, NOT_WORD, NOT_WORD_END};
use super::buffer::{Buffer, GlyphInfo, GlyphPos, flag};
use super::chars::Char;
use super::plan::FeatureSet;
use super::script::find_range;
use super::shaper::Context;
use crate::parse::Tag;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Joining {
    None,
    Left,
    Right,
    /// Dual-joining and join-causing.
    Dual,
    /// Syriac Alaph (right-joining).
    Alaph,
    /// Syriac Dalath and Rish (right-joining).
    DalathRish,
    Transparent,
}

pub(super) fn joining(c: u32) -> Joining {
    match find_range(&JOINING, &JOINING_END, c, 8).map(|i| JOINING[i] & 0xFF) {
        Some(1) => Joining::Left,
        Some(2) => Joining::Right,
        Some(3) => Joining::Dual,
        Some(4) => Joining::Alaph,
        Some(5) => Joining::DalathRish,
        Some(6) => Joining::Transparent,
        _ => Joining::None,
    }
}

impl Joining {
    /// Joins the character after it.
    fn joins_next(self) -> bool {
        matches!(self, Joining::Dual | Joining::Left)
    }

    /// Joins the character before it.
    fn joins_previous(self) -> bool {
        matches!(self, Joining::Dual | Joining::Right | Joining::Alaph | Joining::DalathRish)
    }
}

/// The positional form features; a glyph's `cat` is its form's index + 1 (0: none).
const FORMS: [Tag; 7] = [Tag(*b"isol"), Tag(*b"fina"), Tag(*b"fin2"), Tag(*b"fin3"), Tag(*b"medi"), Tag(*b"med2"), Tag(*b"init")];
const ISOL: u8 = 1;
const FINA: u8 = 2;
const FIN2: u8 = 3;
const FIN3: u8 = 4;
const MEDI: u8 = 5;
const MED2: u8 = 6;
const INIT: u8 = 7;
/// After 'stch', in `cat`: a piece of a stretched glyph that is drawn once or repeated.
const STRETCH_FIXED: u8 = 8;
const STRETCH_REPEAT: u8 = 9;

/// The pause after 'stch'.
pub(super) const PAUSE_STRETCH: u8 = 1;

fn tag(t: &[u8; 4]) -> Tag {
    Tag(*t)
}

/// The Arabic and Syriac stages.
pub(super) fn collect_features(set: &mut FeatureSet) {
    set.enable(tag(b"stch"));
    set.pause(PAUSE_STRETCH);
    for t in [b"ccmp", b"locl"] {
        set.enable(tag(t));
        set.manual_zwj(tag(t));
    }
    set.next_stage();
    for f in FORMS {
        set.enable_manual(f);
        set.manual_zwj(f);
        set.next_stage();
    }
    set.enable(tag(b"rlig"));
    set.manual_zwj(tag(b"rlig"));
    set.next_stage();
    set.enable(tag(b"calt"));
    set.manual_zwj(tag(b"calt"));
    set.next_stage();
    for t in [b"liga", b"clig", b"mset"] {
        set.enable(tag(t));
        set.manual_zwj(tag(t));
    }
}

/// The stages of the other joining scripts: the universal model's groups without its cluster
/// features (pre-processing, orthographic units, the joining forms, typographic presentation).
pub(super) fn collect_joining_features(set: &mut FeatureSet) {
    for t in [b"locl", b"ccmp", b"nukt", b"akhn"] {
        set.enable(tag(t));
    }
    set.manual_zwj(tag(b"akhn"));
    set.next_stage();
    set.enable(tag(b"pref"));
    set.manual_zwj(tag(b"pref"));
    set.next_stage();
    for t in [b"rkrf", b"abvf", b"blwf", b"half", b"pstf", b"vatu", b"cjct"] {
        set.enable(tag(t));
        set.manual_zwj(tag(t));
    }
    set.next_stage();
    for t in [b"isol", b"init", b"medi", b"fina"] {
        set.enable_manual(tag(t));
    }
    set.next_stage();
    for t in [b"abvs", b"blws", b"haln", b"pres", b"psts"] {
        set.enable(tag(t));
        set.manual_zwj(tag(t));
    }
}

/// The positional form of every glyph, in `cat`.
fn find_forms(info: &mut [GlyphInfo]) {
    // The last character that isn't transparent: index and joining type.
    let mut prev: Option<(usize, Joining)> = None;
    for i in 0..info.len() {
        let t = joining(info[i].cp);
        if t == Joining::Transparent {
            info[i].cat = 0;
            continue;
        }
        let before = prev.map(|p| p.1);
        let joined = before.is_some_and(Joining::joins_next) && t.joins_previous();
        if let Some((p, pt)) = prev {
            let form = &mut info[p].cat;
            if joined {
                *form = if *form == FINA { MEDI } else { INIT };
            } else if pt == Joining::Alaph && t.joins_previous() {
                // An Alaph that ends its word takes fina, fin2 or fin3; one more letter of the
                // word after it makes it medial (med2), or isolated after a non-joining letter.
                *form = match *form {
                    FINA => MED2,
                    FIN2 | FIN3 => ISOL,
                    f => f,
                };
            }
        }
        info[i].cat = match t {
            Joining::None => 0,
            _ if joined => FINA,
            Joining::Alaph => match before {
                Some(Joining::Right | Joining::Alaph) => FIN2,
                Some(Joining::DalathRish) => FIN3,
                _ => ISOL,
            },
            _ => ISOL,
        };
        prev = Some((i, t));
    }
}

/// Before GSUB: the joining forms, as feature masks.
pub(super) fn setup(buf: &mut Buffer, cx: &Context, mongolian: bool) {
    find_forms(&mut buf.info);
    if mongolian {
        for i in 1..buf.len() {
            if matches!(buf.info[i].cp, 0x180B..=0x180D | 0x180F) {
                buf.info[i].cat = buf.info[i - 1].cat;
            }
        }
    }
    let masks = FORMS.map(|f| cx.masks.mask(f));
    for g in &mut buf.info {
        if let Some(m) = (g.cat as usize).checked_sub(1).and_then(|f| masks.get(f)) {
            g.mask |= m;
        }
    }
}

/// After 'stch': the glyphs it multiplied become stretch pieces, the odd ones repeating.
pub(super) fn record_stretch(buf: &mut Buffer) {
    for g in &mut buf.info {
        if g.flags & flag::MULTIPLIED != 0 {
            g.cat = if g.lig_comp % 2 == 1 { STRETCH_REPEAT } else { STRETCH_FIXED };
        }
    }
}

/// Modifier combining marks (UAX #53): they modify the letter rather than its vowel, so they
/// come first among the marks of their class.
const MODIFIER_MARKS: [u32; 14] = [
    0x0654, 0x0655, 0x0658, 0x06DC, 0x06E3, 0x06E7, 0x06E8, 0x08CA, 0x08CB, 0x08CD, 0x08CE, 0x08CF, 0x08D3, 0x08F3,
];

/// In a sorted run of marks: the modifier marks that open the marks below (class 220), then
/// those that open the marks above (230), move to the front, in that order. They get classes
/// below every Arabic one (22 and 26), so the run stays sorted.
pub(super) fn reorder_marks(run: &mut [Char]) {
    let (mut front, mut i) = (0, 0);
    for (class, new) in [(220, 22), (230, 26)] {
        while i < run.len() && run[i].order < class {
            i += 1;
        }
        if i == run.len() {
            break;
        }
        let mut j = i;
        while j < run.len() && run[j].order == class && MODIFIER_MARKS.contains(&run[j].c) {
            j += 1;
        }
        if j == i {
            continue;
        }
        run[front..j].rotate_right(j - i);
        for m in &mut run[front..front + j - i] {
            m.order = new;
        }
        front += j - i;
        i = j;
    }
}

fn is_word(c: u32) -> bool {
    find_range(&NOT_WORD, &NOT_WORD_END, c, 0).is_none()
}

/// The most glyphs one stretch may grow to.
const MAX_STRETCH: i64 = 256;

/// After positioning: each run of stretch pieces fills the width of the rest of its word (the
/// glyphs after it up to a space, punctuation or a cased letter). The repeating pieces repeat
/// as often as fits, overlapping evenly when one more copy closes the gap; the pieces take no
/// advance and sit, by offset, over the word's width, centred on what is left over.
pub(super) fn stretch(buf: &mut Buffer, cx: &Context) {
    let is_piece = |g: &GlyphInfo| g.cat >= STRETCH_FIXED;
    if !buf.info.iter().any(is_piece) {
        return;
    }
    let n = buf.len();
    let mut info: Vec<GlyphInfo> = Vec::with_capacity(n);
    let mut pos: Vec<GlyphPos> = Vec::with_capacity(n);
    let mut i = 0;
    while i < n {
        if !is_piece(&buf.info[i]) {
            info.push(buf.info[i]);
            pos.push(buf.pos[i]);
            i += 1;
            continue;
        }
        let start = i;
        while i < n && is_piece(&buf.info[i]) {
            i += 1;
        }
        let pieces = start..i;
        let width = |g: &GlyphInfo| cx.font.advance(g.glyph, cx.coords).unwrap_or(0.0).round() as i64;
        let (mut fixed, mut repeating, mut n_fixed, mut n_repeating) = (0i64, 0i64, 0i64, 0i64);
        for g in &buf.info[pieces.clone()] {
            if g.cat == STRETCH_REPEAT {
                repeating += width(g);
                n_repeating += 1;
            } else {
                fixed += width(g);
                n_fixed += 1;
            }
        }
        let mut word = 0i64;
        for k in i..n {
            let g = &buf.info[k];
            if is_piece(g) || (g.flags & flag::IGNORABLE == 0 && !is_word(g.cp)) {
                break;
            }
            if g.flags & flag::IGNORABLE == 0 {
                word += buf.pos[k].x_advance.round() as i64;
            }
        }

        let gap = word - fixed;
        let mut left = gap.max(0);
        let mut copies = if gap > repeating && repeating > 0 { gap / repeating - 1 } else { 0 };
        let shortfall = gap - repeating * (copies + 1);
        if shortfall <= 0 {
            left = -shortfall;
        }
        let mut overlap = 0i64;
        if shortfall > 0 && n_repeating > 0 {
            copies += 1;
            let excess = (copies + 1) * repeating - gap;
            if excess > 0 {
                overlap = excess / (copies * n_repeating);
                left = 0;
            }
        }
        let most = if n_repeating > 0 { (MAX_STRETCH - (n_fixed + n_repeating)).max(0) / n_repeating } else { 0 };
        let copies = copies.min(most);

        let mut x = if cx.rtl { left / 2 } else { -(left / 2) };
        for k in pieces {
            let g = buf.info[k];
            let w = width(&g);
            let times = if g.cat == STRETCH_REPEAT { 1 + copies } else { 1 };
            for c in 0..times {
                if cx.rtl {
                    x -= w;
                    if c > 0 {
                        x += overlap;
                    }
                }
                info.push(g);
                pos.push(GlyphPos { x_advance: 0.0, x_offset: x as f32, ..buf.pos[k] });
                if !cx.rtl {
                    x += w;
                    if c > 0 {
                        x -= overlap;
                    }
                }
            }
        }
    }
    buf.info = info;
    buf.pos = pos;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn forms(text: &str) -> Vec<u8> {
        let mut info: Vec<GlyphInfo> = text.chars().map(|c| GlyphInfo { cp: c as u32, ..GlyphInfo::default() }).collect();
        find_forms(&mut info);
        info.iter().map(|g| g.cat).collect()
    }

    #[test]
    fn joining_types() {
        assert_eq!(joining(0x628), Joining::Dual); // beh
        assert_eq!(joining(0x627), Joining::Right); // alef
        assert_eq!(joining(0x640), Joining::Dual); // tatweel joins both sides
        assert_eq!(joining(0x200D), Joining::Dual);
        assert_eq!(joining(0x200C), Joining::None);
        assert_eq!(joining(0x64E), Joining::Transparent); // fatha
        assert_eq!(joining(0x710), Joining::Alaph);
        assert_eq!(joining(0x715), Joining::DalathRish);
        assert_eq!(joining(0xA872), Joining::Left); // Phags-pa superfixed letter ra
        assert_eq!(joining(0x20), Joining::None);
        assert_eq!(joining(0x301), Joining::Transparent); // unlisted Mn
        assert!(is_word(0x628) && is_word(0x64E) && is_word(0x30) && !is_word(0x20) && !is_word(0x41) && !is_word(0x2E));
    }

    #[test]
    fn arabic_forms() {
        // beh beh beh: init medi fina; alef breaks the run after it.
        assert_eq!(forms("\u{628}\u{628}\u{628}"), [INIT, MEDI, FINA]);
        assert_eq!(forms("\u{628}\u{627}\u{628}"), [INIT, FINA, ISOL]);
        // Marks are transparent; ZWNJ breaks, ZWJ joins.
        assert_eq!(forms("\u{628}\u{64E}\u{628}"), [INIT, 0, FINA]);
        assert_eq!(forms("\u{628}\u{200C}\u{628}"), [ISOL, 0, ISOL]);
        assert_eq!(forms("\u{628}\u{200D}"), [INIT, FINA]);
        assert_eq!(forms("a\u{628} \u{628}"), [0, ISOL, 0, ISOL]);
    }

    #[test]
    fn syriac_alaph_forms() {
        let (beh, alaph, dalath, waw) = ('\u{712}', '\u{710}', '\u{715}', '\u{718}');
        let s = |v: &[char]| forms(&v.iter().collect::<String>());
        assert_eq!(s(&[beh, alaph]), [INIT, FINA]);
        assert_eq!(s(&[beh, alaph, beh]), [INIT, MED2, ISOL]);
        assert_eq!(s(&[waw, alaph]), [ISOL, FIN2]);
        assert_eq!(s(&[dalath, alaph]), [ISOL, FIN3]);
        assert_eq!(s(&[dalath, alaph, beh]), [ISOL, ISOL, ISOL]);
        assert_eq!(s(&[alaph]), [ISOL]);
        assert_eq!(s(&[alaph, alaph]), [ISOL, FIN2]);
    }

    #[test]
    fn modifier_marks_move_first() {
        let run = |cs: &[u32]| {
            let mut v: Vec<Char> = cs.iter().map(|&c| Char::at(c, 0, 0)).collect();
            v.sort_by_key(|x| x.order);
            reorder_marks(&mut v);
            v.iter().map(|x| (x.c, x.order)).collect::<Vec<_>>()
        };
        // fatha (31) then hamza above (230) becomes hamza, fatha.
        assert_eq!(run(&[0x64E, 0x654]), [(0x654, 26), (0x64E, 31)]);
        // shadda, kasra, hamza below (220), small high seen (230).
        assert_eq!(run(&[0x651, 0x650, 0x655, 0x6DC]), [(0x655, 22), (0x6DC, 26), (0x651, 27), (0x650, 33)]);
        // A modifier behind another mark of its class stays.
        assert_eq!(run(&[0x6D6, 0x654]), [(0x6D6, 230), (0x654, 230)]);
    }
}
