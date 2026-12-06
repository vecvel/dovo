//! The Indic shaping model: Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu,
//! Kannada and Malayalam, for fonts made to the old script tags (deva, beng, …) and to the second
//! version (dev2, bng2, …), from the OpenType script development specifications.
//!
//! 1. Characters: split vowel signs are decomposed into their parts, nuktas compose only with the
//!    consonants that have precomposed forms outside the exclusion list, marks are not recomposed
//!    with marks; vowel sequences that would read as another vowel get a dotted circle between.
//! 2. Every character gets a category and a position (`indic_data`); the text is cut into
//!    syllables (consonant, vowel, standalone, symbol, and broken clusters, which get a dotted
//!    circle as their base when the font has one).
//! 3. After 'locl' and 'ccmp', initial reordering: find the base consonant, the reph, the
//!    pre-base matras and consonants, sort each syllable by position and set the masks of the
//!    features that apply to some glyphs only (rphf, half, blwf, abvf, pstf, pref).
//! 4. The basic features, one stage each: nukt, akhn, rphf, rkrf, pref, blwf, abvf, half, pstf,
//!    vatu, cjct.
//! 5. Final reordering: pre-base matras move next to the base past the half forms, the reph to
//!    its script's position, pre-base reordering consonants before the base; 'init' marks a
//!    word-initial pre-base matra.
//! 6. The presentation features in one stage (init, pres, abvs, blws, psts, haln with the common
//!    ones), then positioning. Mark advances are left to the font.
//!
//! Every GSUB feature of the model matches within its syllable and doesn't skip ZWJ or ZWNJ: the
//! joiners steer which forms the font makes.
//!
//! Where the specifications leave behaviour open, the model follows the reference shaper, whose
//! results Indic fonts are made and tested against.

use std::sync::OnceLock;

use super::buffer::{Buffer, GlyphInfo, flag};
use super::chars::{self, Char, combining_class, composition, decomposition, glyph_of, is_ignorable, is_mark};
use super::gsub::would_substitute;
use super::indic_data::{INDIC, INDIC_END, INDIC_PROPERTIES, NOT_WORD, NOT_WORD_END, SPACING_MARKS, SPACING_MARKS_END};
use super::plan::{FeatureSet, LookupEntry, mode};
use super::script::find_range;
use super::shaper::Context;
use crate::font::Font;
use crate::parse::Tag;

/// Categories (`GlyphInfo::cat`).
pub(super) mod cat {
    pub const X: u8 = 0;
    pub const C: u8 = 1;
    pub const V: u8 = 2;
    pub const N: u8 = 3;
    pub const H: u8 = 4;
    pub const ZWNJ: u8 = 5;
    pub const ZWJ: u8 = 6;
    pub const M: u8 = 7;
    pub const SM: u8 = 8;
    /// Vedic and cantillation signs.
    pub const A: u8 = 9;
    pub const PLACEHOLDER: u8 = 10;
    pub const DOTTED_CIRCLE: u8 = 11;
    pub const RS: u8 = 12;
    /// A post-base matra that may follow a syllable modifier.
    pub const MPST: u8 = 13;
    pub const REPHA: u8 = 14;
    pub const RA: u8 = 15;
    pub const CM: u8 = 16;
    pub const SYMBOL: u8 = 17;
    pub const CS: u8 = 18;
    /// A syllable modifier with no position of its own.
    pub const SMPST: u8 = 19;
}

/// Positions (`GlyphInfo::pos`), in visual order: a syllable is sorted by them.
pub(super) mod pos {
    pub const START: u8 = 0;
    pub const RA_TO_BECOME_REPH: u8 = 1;
    pub const PRE_M: u8 = 2;
    pub const PRE_C: u8 = 3;
    pub const BASE_C: u8 = 4;
    pub const AFTER_MAIN: u8 = 5;
    pub const BEFORE_SUB: u8 = 7;
    pub const BELOW_C: u8 = 8;
    pub const AFTER_SUB: u8 = 9;
    pub const POST_C: u8 = 11;
    pub const AFTER_POST: u8 = 12;
    pub const SMVD: u8 = 13;
    pub const END: u8 = 14;
}

const fn bit(c: u8) -> u32 {
    1 << c
}

/// Consonant-like categories: vowels and placeholders take a syllable's base the way consonants
/// do.
const CONSONANTS: u32 = bit(cat::C) | bit(cat::CS) | bit(cat::RA) | bit(cat::CM) | bit(cat::V) | bit(cat::PLACEHOLDER) | bit(cat::DOTTED_CIRCLE);
const JOINERS: u32 = bit(cat::ZWJ) | bit(cat::ZWNJ);
const MATRAS: u32 = bit(cat::M) | bit(cat::MPST);

/// The category and position of a character.
fn properties(c: u32) -> (u8, u8) {
    match find_range(&INDIC, &INDIC_END, c, 8) {
        Some(i) => INDIC_PROPERTIES.get((INDIC[i] & 0xFF) as usize).copied().unwrap_or((cat::X, pos::END)),
        None => (cat::X, pos::END),
    }
}

/// Whether a glyph's category is one of `cats`; a ligature is none.
#[inline]
fn is(g: &GlyphInfo, cats: u32) -> bool {
    g.flags & flag::LIGATED == 0 && bit(g.cat) & cats != 0
}

#[inline]
fn in_cats(g: &GlyphInfo, cats: u32) -> bool {
    g.cat < 32 && bit(g.cat) & cats != 0
}

fn is_consonant(g: &GlyphInfo) -> bool {
    is(g, CONSONANTS)
}

fn is_joiner(g: &GlyphInfo) -> bool {
    is(g, JOINERS)
}

fn is_halant(g: &GlyphInfo) -> bool {
    is(g, bit(cat::H))
}

fn ligated_alone(g: &GlyphInfo) -> bool {
    g.flags & (flag::LIGATED | flag::MULTIPLIED) == flag::LIGATED
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum IndicScript {
    Devanagari,
    Bengali,
    Gurmukhi,
    Gujarati,
    Oriya,
    Tamil,
    Telugu,
    Kannada,
    Malayalam,
}

/// Where the reph goes in final reordering.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RephPosition {
    AfterMain,
    BeforeSub,
    AfterSub,
    BeforePost,
    AfterPost,
}

/// How a reph is written.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RephMode {
    /// Ra, halant.
    Implicit,
    /// Ra, halant, ZWJ.
    Explicit,
    /// An encoded repha character in logical order.
    Logical,
}

impl IndicScript {
    fn of_iso(iso: [u8; 4]) -> Option<IndicScript> {
        Some(match &iso {
            b"Deva" => IndicScript::Devanagari,
            b"Beng" => IndicScript::Bengali,
            b"Guru" => IndicScript::Gurmukhi,
            b"Gujr" => IndicScript::Gujarati,
            b"Orya" => IndicScript::Oriya,
            b"Taml" => IndicScript::Tamil,
            b"Telu" => IndicScript::Telugu,
            b"Knda" => IndicScript::Kannada,
            b"Mlym" => IndicScript::Malayalam,
            _ => return None,
        })
    }

    fn virama(self) -> u32 {
        match self {
            IndicScript::Devanagari => 0x094D,
            IndicScript::Bengali => 0x09CD,
            IndicScript::Gurmukhi => 0x0A4D,
            IndicScript::Gujarati => 0x0ACD,
            IndicScript::Oriya => 0x0B4D,
            IndicScript::Tamil => 0x0BCD,
            IndicScript::Telugu => 0x0C4D,
            IndicScript::Kannada => 0x0CCD,
            IndicScript::Malayalam => 0x0D4D,
        }
    }

    fn reph_position(self) -> RephPosition {
        match self {
            IndicScript::Devanagari | IndicScript::Gujarati => RephPosition::BeforePost,
            IndicScript::Bengali => RephPosition::AfterSub,
            IndicScript::Gurmukhi => RephPosition::BeforeSub,
            IndicScript::Oriya | IndicScript::Malayalam => RephPosition::AfterMain,
            IndicScript::Tamil | IndicScript::Telugu | IndicScript::Kannada => RephPosition::AfterPost,
        }
    }

    fn reph_mode(self) -> RephMode {
        match self {
            IndicScript::Telugu => RephMode::Explicit,
            IndicScript::Malayalam => RephMode::Logical,
            _ => RephMode::Implicit,
        }
    }

    /// Whether below-base forms also apply before the base (else after it only).
    fn below_forms_before_base(self) -> bool {
        !matches!(self, IndicScript::Telugu | IndicScript::Kannada)
    }

    /// Scripts without half forms: what 'half' makes are chillus and explicit viramas, which
    /// pre-base matras go after.
    fn no_half_forms(self) -> bool {
        matches!(self, IndicScript::Malayalam | IndicScript::Tamil)
    }
}

/// The model for one script and spec version.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Indic {
    script: IndicScript,
    /// The font follows the first version of the script's specification (deva, beng, …):
    /// halants after the base move after the last consonant, and below-base forms before the
    /// base come from 'half'.
    old_spec: bool,
}

/// Pause ids.
const INITIAL_REORDERING: u8 = 1;
const FINAL_REORDERING: u8 = 2;

/// The basic features, each in a stage of its own; those not marked global apply to the glyphs
/// initial reordering picks.
const BASIC: [(&[u8; 4], bool); 11] = [
    (b"nukt", true),
    (b"akhn", true),
    (b"rphf", false),
    (b"rkrf", true),
    (b"pref", false),
    (b"blwf", false),
    (b"abvf", false),
    (b"half", false),
    (b"pstf", false),
    (b"vatu", true),
    (b"cjct", true),
];
const PRESENTATION: [(&[u8; 4], bool); 6] = [(b"init", false), (b"pres", true), (b"abvs", true), (b"blws", true), (b"psts", true), (b"haln", true)];

/// Syllables longer than this are cut into pieces of this length.
const MAX_SYLLABLE: usize = 64;

impl Indic {
    /// The model for a run of `iso` script when the font's GSUB has it under `gsub_script`; none
    /// for other scripts and for fonts made for the default or Latin script (or the universal
    /// model's tags).
    pub fn new(iso: [u8; 4], gsub_script: Option<Tag>) -> Option<Indic> {
        let script = IndicScript::of_iso(iso)?;
        let tag = gsub_script.map(|t| t.0);
        if matches!(tag, Some(t) if &t == b"DFLT" || &t == b"latn" || t[3] == b'3') {
            return None;
        }
        Some(Indic { script, old_spec: !matches!(tag, Some(t) if t[3] == b'2') })
    }

    pub fn collect_features(self, set: &mut FeatureSet) {
        // The stage before ends: syllables are found before any lookup runs.
        set.next_stage();
        for t in [b"locl", b"ccmp"] {
            set.enable(Tag(*t));
            set.set_mode(Tag(*t), mode::PER_SYLLABLE);
        }
        set.pause(INITIAL_REORDERING);
        for (t, global) in BASIC {
            if global {
                set.enable(Tag(*t));
            } else {
                set.enable_manual(Tag(*t));
            }
            set.set_mode(Tag(*t), mode::MANUAL_JOINERS | mode::PER_SYLLABLE);
            set.next_stage();
        }
        set.pause(FINAL_REORDERING);
        for (t, global) in PRESENTATION {
            if global {
                set.enable(Tag(*t));
            } else {
                set.enable_manual(Tag(*t));
            }
            set.set_mode(Tag(*t), mode::MANUAL_JOINERS | mode::PER_SYLLABLE);
        }
        // The common and horizontal features, without 'liga'.
        for t in [b"abvm", b"blwm", b"mark", b"mkmk", b"rlig", b"calt", b"clig", b"curs", b"dist", b"kern", b"rclt"] {
            set.enable(Tag(*t));
        }
        set.set_mode(Tag(*b"mark"), mode::MANUAL_JOINERS);
        set.set_mode(Tag(*b"mkmk"), mode::MANUAL_JOINERS);
    }

    /// Characters to nominal glyphs, normalized the way Indic fonts expect.
    pub fn map_chars(self, font: &Font, text: &str) -> Vec<GlyphInfo> {
        let mut list: Vec<Char> = Vec::with_capacity(text.len());
        for (at, ch) in text.char_indices() {
            let c = ch as u32;
            if chars::is_variation_selector(c)
                && let Some(last) = list.last_mut().filter(|l| l.selector == 0)
            {
                last.selector = c;
                continue;
            }
            list.push(Char { c, cluster: at as u32, selector: 0, glyph: 0 });
        }
        let list = self.vowel_constraints(list);
        let mut out: Vec<Char> = Vec::with_capacity(list.len() + 8);
        for ch in list {
            if ch.selector == 0 && decompose(font, ch.c, ch.cluster, &mut out, 0) {
                continue;
            }
            out.push(Char { glyph: glyph_of(font, ch.c).unwrap_or(0), ..ch });
        }
        reorder_marks(&mut out);
        chars::infos(font, compose(font, out), false)
    }

    /// Puts a dotted circle between an independent vowel and a vowel sign that together would
    /// read as another independent vowel (the scripts' "do not use" sequences). Default
    /// ignorables between them don't hide the sequence.
    fn vowel_constraints(self, list: Vec<Char>) -> Vec<Char> {
        let n = list.len();
        let mut out = Vec::with_capacity(n + 2);
        let mut i = 0;
        let at = |i: usize, k: usize| {
            let mut p = i;
            for _ in 0..k {
                p += 1;
                while p < n && is_ignorable(list[p].c) {
                    p += 1;
                }
            }
            list.get(p).map_or(0, |c| c.c)
        };
        let next = |i: &mut usize, out: &mut Vec<Char>| {
            loop {
                out.push(list[*i]);
                *i += 1;
                if *i >= n || !is_ignorable(list[*i].c) {
                    break;
                }
            }
        };
        while i + 1 < n {
            let (a, b) = (at(i, 0), at(i, 1));
            let mut extra = false;
            let matched = match self.script {
                IndicScript::Devanagari => match a {
                    0x0905 => matches!(b, 0x093A | 0x093B | 0x093E | 0x0945 | 0x0946 | 0x0949 | 0x094A | 0x094B | 0x094C | 0x094F | 0x0956 | 0x0957),
                    0x0906 => matches!(b, 0x093A | 0x0945..=0x0948),
                    0x0909 => b == 0x0941,
                    0x090F => matches!(b, 0x0945..=0x0947),
                    0x0930 => {
                        extra = b == 0x094D && i + 2 < n && at(i, 2) == 0x0907;
                        extra
                    }
                    _ => false,
                },
                IndicScript::Bengali => matches!((a, b), (0x0985, 0x09BE) | (0x098B, 0x09C3) | (0x098C, 0x09E2)),
                IndicScript::Gurmukhi => match a {
                    0x0A05 => matches!(b, 0x0A3E | 0x0A48 | 0x0A4C),
                    0x0A72 => matches!(b, 0x0A3F | 0x0A40 | 0x0A47),
                    0x0A73 => matches!(b, 0x0A41 | 0x0A42 | 0x0A4B),
                    _ => false,
                },
                IndicScript::Gujarati => match a {
                    0x0A85 => matches!(b, 0x0ABE | 0x0AC5 | 0x0AC7 | 0x0AC8 | 0x0AC9 | 0x0ACB | 0x0ACC),
                    0x0AC5 => b == 0x0ABE,
                    _ => false,
                },
                IndicScript::Oriya => matches!((a, b), (0x0B05, 0x0B3E) | (0x0B0F | 0x0B13, 0x0B57)),
                IndicScript::Tamil => (a, b) == (0x0B85, 0x0BC2),
                IndicScript::Telugu => matches!((a, b), (0x0C12, 0x0C4C | 0x0C55) | (0x0C3F | 0x0C46 | 0x0C4A, 0x0C55)),
                IndicScript::Kannada => matches!((a, b), (0x0C89 | 0x0C8B, 0x0CBE) | (0x0C92, 0x0CCC)),
                IndicScript::Malayalam => matches!((a, b), (0x0D07 | 0x0D09, 0x0D57) | (0x0D0E, 0x0D46) | (0x0D12, 0x0D3E | 0x0D57)),
            };
            if extra {
                next(&mut i, &mut out);
            }
            next(&mut i, &mut out);
            if matched && i < n {
                out.push(Char { c: 0x25CC, cluster: list[i].cluster, selector: 0, glyph: 0 });
                next(&mut i, &mut out);
            }
        }
        out.extend_from_slice(&list[i.min(n)..]);
        out
    }

    /// Before GSUB: categories, positions and syllables.
    pub fn setup(self, buf: &mut Buffer) {
        for g in buf.info.iter_mut() {
            (g.cat, g.pos) = properties(g.cp);
        }
        find_syllables(&mut buf.info);
        cut_long_syllables(&mut buf.info);
    }

    pub fn pause(self, id: u8, buf: &mut Buffer, cx: &Context) {
        let k = Knowledge::new(self, cx);
        match id {
            INITIAL_REORDERING => {
                k.consonant_positions(buf);
                insert_dotted_circles(buf, cx.font);
                cut_long_syllables(&mut buf.info);
                for (start, end) in syllables(&buf.info) {
                    let kind = buf.info[start].syllable & 0x0F;
                    if kind != syllable::SYMBOL && kind != syllable::NON_INDIC {
                        k.initial_reordering(buf, start, end);
                    }
                }
            }
            FINAL_REORDERING => {
                cut_long_syllables(&mut buf.info);
                for (start, end) in syllables(&buf.info) {
                    k.final_reordering(buf, start, end);
                }
            }
            _ => {}
        }
    }
}

/// Decomposes `c` as deep as the font has the parts, the Indic way: split vowel signs always
/// come apart when the font has their parts, a few letters stay whole.
fn decompose(font: &Font, c: u32, cluster: u32, out: &mut Vec<Char>, depth: u8) -> bool {
    // Letters whose fonts draw them whole, and Tamil AU, whose length mark is not a vowel sign.
    if matches!(c, 0x0931 | 0x09DC | 0x09DD | 0x0B94) || depth >= 8 {
        return false;
    }
    let Some((a, b)) = decomposition(c) else { return false };
    let gb = if b == 0 {
        0
    } else {
        match glyph_of(font, b) {
            Some(g) => g,
            None => return false,
        }
    };
    if !decompose(font, a, cluster, out, depth + 1) {
        let Some(ga) = glyph_of(font, a) else { return false };
        out.push(Char { c: a, cluster, selector: 0, glyph: ga });
    }
    if b != 0 {
        out.push(Char { c: b, cluster, selector: 0, glyph: gb });
    }
    true
}

/// The combining class marks are ordered by: Telugu length marks go before nukta and virama.
fn mark_class(c: u32) -> u8 {
    match combining_class(c) {
        84 => 4,
        91 => 5,
        x => x,
    }
}

/// Puts each run of marks (up to 32 long) in canonical order.
fn reorder_marks(list: &mut [Char]) {
    let mut i = 0;
    while i < list.len() {
        if mark_class(list[i].c) == 0 {
            i += 1;
            continue;
        }
        let start = i;
        while i < list.len() && mark_class(list[i].c) != 0 {
            i += 1;
        }
        if i - start > 1 && i - start <= 32 {
            list[start..i].sort_by_key(|x| mark_class(x.c));
        }
    }
}

/// A mark for composition: general category Mn, Mc or Me.
fn is_unicode_mark(c: u32) -> bool {
    is_mark(c) || find_range(&SPACING_MARKS, &SPACING_MARKS_END, c, 0).is_some()
}

/// Composes each mark with the starter before it when nothing blocks them, the font has the
/// composite and the starter is not itself a mark (split vowel signs stay split); Bengali Ya with
/// nukta becomes Yya though Unicode excludes it from composition.
fn compose(font: &Font, list: Vec<Char>) -> Vec<Char> {
    let mut out: Vec<Char> = Vec::with_capacity(list.len());
    let mut starter = 0;
    for ch in list {
        if let Some(prev) = out.last()
            && is_unicode_mark(ch.c)
            && (starter == out.len() - 1 || mark_class(prev.c) < mark_class(ch.c))
        {
            let base = out[starter];
            let composite = if base.selector != 0 || ch.selector != 0 || is_unicode_mark(base.c) {
                None
            } else if (base.c, ch.c) == (0x09AF, 0x09BC) {
                Some(0x09DF)
            } else {
                composition(base.c, ch.c)
            };
            if let Some(p) = composite
                && let Some(glyph) = glyph_of(font, p)
            {
                out[starter] = Char { c: p, cluster: base.cluster.min(ch.cluster), selector: 0, glyph };
                continue;
            }
        }
        out.push(ch);
        if mark_class(ch.c) == 0 {
            starter = out.len() - 1;
        }
    }
    out
}

/// Syllable kinds (the low nibble of `GlyphInfo::syllable`; the high one numbers syllables).
mod syllable {
    pub const CONSONANT: u8 = 0;
    pub const VOWEL: u8 = 1;
    pub const STANDALONE: u8 = 2;
    pub const SYMBOL: u8 = 3;
    pub const BROKEN: u8 = 4;
    pub const NON_INDIC: u8 = 5;
}

/// A regular expression over categories.
enum Re {
    Cats(u32),
    Seq(Vec<Re>),
    Alt(Vec<Re>),
    Star(Box<Re>),
    Opt(Box<Re>),
}

fn cats(list: &[u8]) -> Re {
    Re::Cats(list.iter().fold(0, |m, &c| m | bit(c)))
}
fn seq(v: Vec<Re>) -> Re {
    Re::Seq(v)
}
fn alt(v: Vec<Re>) -> Re {
    Re::Alt(v)
}
fn star(r: Re) -> Re {
    Re::Star(Box::new(r))
}
fn opt(r: Re) -> Re {
    Re::Opt(Box::new(r))
}

/// The syllable grammar of the specifications, as a nondeterministic automaton over categories:
/// the patterns in priority order (the longest match wins, the earlier pattern on a tie).
struct Machine {
    /// Per state: (categories, next state) transitions and empty moves.
    moves: Vec<Vec<(u32, u16)>>,
    empty: Vec<Vec<u16>>,
    /// Per state: the pattern it accepts, or `u8::MAX`.
    accepts: Vec<u8>,
    /// Per state: the states reachable without input, as a bit set.
    closure: Vec<Vec<u64>>,
}

impl Machine {
    fn state(&mut self) -> u16 {
        self.moves.push(Vec::new());
        self.empty.push(Vec::new());
        self.accepts.push(u8::MAX);
        (self.moves.len() - 1) as u16
    }

    /// Adds `re` from state `from`; the state it ends in.
    fn add(&mut self, re: &Re, from: u16) -> u16 {
        match re {
            Re::Cats(m) => {
                let to = self.state();
                self.moves[from as usize].push((*m, to));
                to
            }
            Re::Seq(v) => v.iter().fold(from, |s, r| self.add(r, s)),
            Re::Alt(v) => {
                let join = self.state();
                for r in v {
                    let end = self.add(r, from);
                    self.empty[end as usize].push(join);
                }
                join
            }
            Re::Star(r) => {
                let hub = self.state();
                self.empty[from as usize].push(hub);
                let end = self.add(r, hub);
                self.empty[end as usize].push(hub);
                hub
            }
            Re::Opt(r) => {
                let end = self.add(r, from);
                let join = self.state();
                self.empty[from as usize].push(join);
                self.empty[end as usize].push(join);
                join
            }
        }
    }

    fn build() -> Machine {
        use cat::*;
        let c = || cats(&[C, RA]);
        let n = || seq(vec![opt(seq(vec![opt(cats(&[ZWNJ])), cats(&[RS])])), opt(seq(vec![cats(&[N]), opt(cats(&[N]))]))]);
        let z = || cats(&[ZWJ, ZWNJ]);
        let reph = || alt(vec![seq(vec![cats(&[RA]), cats(&[H])]), cats(&[REPHA])]);
        let sm = || cats(&[SM, SMPST]);
        let cn = || seq(vec![c(), opt(cats(&[ZWJ])), opt(n())]);
        let matra_group = || seq(vec![star(z()), alt(vec![cats(&[M]), seq(vec![opt(sm()), cats(&[MPST])])]), opt(cats(&[N])), opt(cats(&[H]))]);
        let syllable_tail = || seq(vec![opt(seq(vec![opt(z()), sm(), opt(sm()), opt(cats(&[ZWNJ]))])), star(cats(&[A]))]);
        let halant_group = || seq(vec![opt(z()), cats(&[H]), opt(seq(vec![cats(&[ZWJ]), opt(cats(&[N]))]))]);
        let final_halant_group = || alt(vec![halant_group(), seq(vec![cats(&[H]), cats(&[ZWNJ])])]);
        let halant_or_matra_group = || alt(vec![final_halant_group(), star(matra_group())]);
        let tail = || seq(vec![star(seq(vec![halant_group(), cn()])), opt(cats(&[CM])), halant_or_matra_group(), syllable_tail()]);
        let patterns = [
            // consonant syllable
            seq(vec![opt(cats(&[REPHA, CS])), cn(), tail()]),
            // vowel syllable
            seq(vec![opt(reph()), cats(&[V]), opt(n()), alt(vec![cats(&[ZWJ]), tail()])]),
            // standalone cluster
            seq(vec![
                alt(vec![seq(vec![opt(cats(&[REPHA, CS])), cats(&[PLACEHOLDER])]), seq(vec![opt(reph()), cats(&[DOTTED_CIRCLE])])]),
                opt(n()),
                tail(),
            ]),
            // symbol cluster
            seq(vec![cats(&[SYMBOL]), opt(cats(&[N])), syllable_tail()]),
            // a post-syllable modifier on its own
            cats(&[SMPST]),
            // broken cluster
            seq(vec![opt(reph()), opt(n()), tail()]),
        ];
        let kinds = [syllable::CONSONANT, syllable::VOWEL, syllable::STANDALONE, syllable::SYMBOL, syllable::NON_INDIC, syllable::BROKEN];
        let mut m = Machine { moves: Vec::new(), empty: Vec::new(), accepts: Vec::new(), closure: Vec::new() };
        let start = m.state();
        for (re, kind) in patterns.iter().zip(kinds) {
            let end = m.add(re, start);
            m.accepts[end as usize] = kind;
        }
        let n = m.moves.len();
        let words = n.div_ceil(64);
        for s in 0..n {
            let mut set = vec![0u64; words];
            let mut stack = vec![s as u16];
            while let Some(x) = stack.pop() {
                let (w, b) = (x as usize / 64, x as usize % 64);
                if set[w] >> b & 1 != 0 {
                    continue;
                }
                set[w] |= 1 << b;
                stack.extend_from_slice(&m.empty[x as usize]);
            }
            m.closure.push(set);
        }
        m
    }

    /// The longest syllable at the start of `cats` (at most 255 long): (length, kind).
    fn scan(&self, cats: impl Iterator<Item = u8>) -> (usize, u8) {
        let words = self.closure[0].len();
        let mut cur = self.closure[0].clone();
        let mut next = vec![0u64; words];
        let mut best = (1, syllable::NON_INDIC);
        for (k, c) in cats.take(255).enumerate() {
            let m = if c < 32 { bit(c) } else { 0 };
            next.iter_mut().for_each(|w| *w = 0);
            let mut alive = false;
            for (w, &word) in cur.iter().enumerate() {
                let mut word = word;
                while word != 0 {
                    let s = w * 64 + word.trailing_zeros() as usize;
                    word &= word - 1;
                    for &(cats, to) in &self.moves[s] {
                        if cats & m != 0 {
                            alive = true;
                            for (a, b) in next.iter_mut().zip(&self.closure[to as usize]) {
                                *a |= b;
                            }
                        }
                    }
                }
            }
            if !alive {
                break;
            }
            std::mem::swap(&mut cur, &mut next);
            // The pattern listed first among those accepting here.
            let mut kind = u8::MAX;
            let mut rank = usize::MAX;
            for (w, &word) in cur.iter().enumerate() {
                let mut word = word;
                while word != 0 {
                    let s = w * 64 + word.trailing_zeros() as usize;
                    word &= word - 1;
                    let a = self.accepts[s];
                    if a != u8::MAX {
                        let r = PRIORITY.iter().position(|&p| p == a).unwrap_or(usize::MAX);
                        if r < rank {
                            rank = r;
                            kind = a;
                        }
                    }
                }
            }
            if kind != u8::MAX {
                best = (k + 1, kind);
            }
        }
        best
    }
}

/// Patterns by priority (on equal length).
const PRIORITY: [u8; 6] = [syllable::CONSONANT, syllable::VOWEL, syllable::STANDALONE, syllable::SYMBOL, syllable::NON_INDIC, syllable::BROKEN];

fn machine() -> &'static Machine {
    static MACHINE: OnceLock<Machine> = OnceLock::new();
    MACHINE.get_or_init(Machine::build)
}

/// Numbers the syllables: `serial << 4 | kind`, serials 1 to 15 over and over.
fn find_syllables(info: &mut [GlyphInfo]) {
    let m = machine();
    let mut i = 0;
    let mut serial = 1u8;
    while i < info.len() {
        let (len, kind) = m.scan(info[i..].iter().map(|g| g.cat));
        let len = len.clamp(1, info.len() - i);
        for g in &mut info[i..i + len] {
            g.syllable = serial << 4 | kind;
        }
        i += len;
        serial = if serial == 15 { 1 } else { serial + 1 };
    }
}

/// The syllables of the buffer as ranges (glyphs of one syllable share their `syllable`).
fn syllables(info: &[GlyphInfo]) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut start = 0;
    while start < info.len() {
        let s = info[start].syllable;
        let mut end = start + 1;
        while end < info.len() && info[end].syllable == s && end - start < MAX_SYLLABLE {
            end += 1;
        }
        out.push((start, end));
        start = end;
    }
    out
}

/// Cuts syllables longer than `MAX_SYLLABLE` into pieces with serials of their own, so every
/// stage sees the same pieces.
fn cut_long_syllables(info: &mut [GlyphInfo]) {
    let mut start = 0;
    while start < info.len() {
        let s = info[start].syllable;
        let mut end = start + 1;
        while end < info.len() && info[end].syllable == s {
            end += 1;
        }
        if end - start > MAX_SYLLABLE {
            let prev = if start > 0 { info[start - 1].syllable >> 4 } else { 0 };
            let own = s >> 4;
            let mut serials = [0u8; 2];
            let mut serial = 1u8;
            for slot in &mut serials {
                while serial == prev || serial == own {
                    serial += 1;
                }
                *slot = serial;
                serial += 1;
            }
            merge_clusters(info, start, end);
            let mut piece = start;
            let mut j = 0;
            while end - piece > MAX_SYLLABLE {
                for g in &mut info[piece..piece + MAX_SYLLABLE] {
                    g.syllable = serials[j] << 4 | (s & 0x0F);
                }
                piece += MAX_SYLLABLE;
                j ^= 1;
            }
        }
        start = end;
    }
}

/// Gives the glyphs of `start..end` the first cluster among them.
fn merge_clusters(info: &mut [GlyphInfo], start: usize, end: usize) {
    let end = end.min(info.len());
    if start + 1 >= end {
        return;
    }
    let min = info[start..end].iter().map(|g| g.cluster).min().unwrap_or(0);
    info[start..end].iter_mut().for_each(|g| g.cluster = min);
}

/// Gives each broken cluster a dotted circle for a base, after a leading repha.
fn insert_dotted_circles(buf: &mut Buffer, font: &Font) {
    if !buf.info.iter().any(|g| g.syllable & 0x0F == syllable::BROKEN) {
        return;
    }
    let Some(glyph) = font.glyph('\u{25CC}') else { return };
    let mut out = Vec::with_capacity(buf.info.len() + 4);
    let mut last = 0u8;
    let mut i = 0;
    while i < buf.info.len() {
        let g = buf.info[i];
        if g.syllable != last && g.syllable & 0x0F == syllable::BROKEN && out.len() < buf.max_len {
            last = g.syllable;
            while i < buf.info.len() && buf.info[i].syllable == last && buf.info[i].cat == cat::REPHA {
                out.push(buf.info[i]);
                i += 1;
            }
            out.push(GlyphInfo {
                glyph,
                cluster: g.cluster,
                mask: g.mask,
                cp: 0x25CC,
                cat: cat::DOTTED_CIRCLE,
                pos: pos::END,
                syllable: g.syllable,
                ..GlyphInfo::default()
            });
            buf.digest.add(glyph);
            continue;
        }
        out.push(g);
        i += 1;
    }
    buf.info = out;
}

/// What reordering needs to know about the font and the plan.
struct Knowledge<'x, 'a> {
    model: Indic,
    cx: &'x Context<'x, 'a>,
    rphf: u32,
    pref: u32,
    blwf: u32,
    abvf: u32,
    half: u32,
    pstf: u32,
    init: u32,
    virama: u16,
    /// Whether forms count only when a lookup takes exactly the glyphs asked about, with no
    /// context: so in the second version of the specs, except Malayalam, whose fonts use context
    /// in both.
    zero_context: bool,
}

impl<'x, 'a> Knowledge<'x, 'a> {
    fn new(model: Indic, cx: &'x Context<'x, 'a>) -> Self {
        let m = |t: &[u8; 4]| cx.masks.mask(Tag(*t));
        Knowledge {
            model,
            cx,
            rphf: m(b"rphf"),
            pref: m(b"pref"),
            blwf: m(b"blwf"),
            abvf: m(b"abvf"),
            half: m(b"half"),
            pstf: m(b"pstf"),
            init: m(b"init"),
            virama: char::from_u32(model.script.virama()).and_then(|c| cx.font.glyph(c)).unwrap_or(0),
            zero_context: !model.old_spec && model.script != IndicScript::Malayalam,
        }
    }

    /// Whether the font's `feature` stage would substitute `glyphs`.
    fn would(&self, feature: &[u8; 4], glyphs: &[u16]) -> bool {
        let Some(table) = self.cx.gsub else { return false };
        let lookups: &[LookupEntry] = self.cx.plan.gsub_stage_of(Tag(*feature));
        lookups.iter().any(|e| would_substitute(table, e.index, glyphs, self.zero_context))
    }

    /// Consonants with a below-base or post-base form (in either order with the virama, as old
    /// and new fonts write them) are positioned there; others stay base consonants.
    fn consonant_positions(&self, buf: &mut Buffer) {
        if self.virama == 0 {
            return;
        }
        let v = self.virama;
        for g in buf.info.iter_mut().filter(|g| g.pos == pos::BASE_C) {
            let pairs = [[v, g.glyph], [g.glyph, v]];
            let has = |f: &[u8; 4]| pairs.iter().any(|p| self.would(f, p));
            g.pos = if has(b"blwf") || has(b"vatu") {
                pos::BELOW_C
            } else if has(b"pstf") || has(b"pref") {
                pos::POST_C
            } else {
                pos::BASE_C
            };
        }
    }

    fn initial_reordering(&self, buf: &mut Buffer, start: usize, end: usize) {
        let script = self.model.script;
        let info = &mut buf.info;
        // Kannada: Ra, halant, ZWJ behaves as Ra, ZWJ, halant.
        if script == IndicScript::Kannada
            && start + 3 <= end
            && is(&info[start], bit(cat::RA))
            && is(&info[start + 1], bit(cat::H))
            && is(&info[start + 2], bit(cat::ZWJ))
        {
            merge_clusters(info, start + 1, start + 3);
            info.swap(start + 1, start + 2);
        }

        // The base consonant: from the end, the first consonant without a below-base or
        // post-base form (post-base forms come after below-base ones), else the first
        // consonant; an initial Ra, halant that forms a reph is not a candidate.
        let mut base = end;
        let mut has_reph = false;
        let mut limit = start;
        let reph_mode = script.reph_mode();
        if self.rphf != 0
            && start + 3 <= end
            && ((reph_mode == RephMode::Implicit && !is_joiner(&info[start + 2]))
                || (reph_mode == RephMode::Explicit && info[start + 2].cat == cat::ZWJ))
        {
            let glyphs = [info[start].glyph, info[start + 1].glyph, info[start + 2].glyph];
            if self.would(b"rphf", &glyphs[..2]) || (reph_mode == RephMode::Explicit && self.would(b"rphf", &glyphs)) {
                limit += 2;
                while limit < end && is_joiner(&info[limit]) {
                    limit += 1;
                }
                base = start;
                has_reph = true;
            }
        } else if reph_mode == RephMode::Logical && info[start].cat == cat::REPHA {
            limit += 1;
            while limit < end && is_joiner(&info[limit]) {
                limit += 1;
            }
            base = start;
            has_reph = true;
        }
        {
            let mut i = end;
            let mut seen_below = false;
            loop {
                i -= 1;
                if is_consonant(&info[i]) {
                    if info[i].pos != pos::BELOW_C && (info[i].pos != pos::POST_C || seen_below) {
                        base = i;
                        break;
                    }
                    if info[i].pos == pos::BELOW_C {
                        seen_below = true;
                    }
                    base = i;
                } else if start < i && info[i].cat == cat::ZWJ && info[i - 1].cat == cat::H {
                    // Halant, ZWJ asks for a half form: the base is after it. (ZWJ, halant asks
                    // for a subjoined form, and the search goes on.)
                    break;
                }
                if i <= limit {
                    break;
                }
            }
        }
        // A reph needs another consonant to stand on.
        if has_reph && base == start && limit - base <= 2 {
            has_reph = false;
        }

        for g in &mut info[start..base.min(end)] {
            g.pos = g.pos.min(pos::PRE_C);
        }
        if base < end {
            info[base].pos = pos::BASE_C;
        }
        if has_reph {
            info[start].pos = pos::RA_TO_BECOME_REPH;
        }

        // Old-spec fonts: the first halant after the base moves after the last consonant
        // (Kannada only when no halant ends the syllable already).
        if self.model.old_spec {
            let no_double = script == IndicScript::Kannada;
            if let Some(i) = (base + 1..end).find(|&i| info[i].cat == cat::H) {
                let mut j = end - 1;
                while j > i && !(is_consonant(&info[j]) || (no_double && info[j].cat == cat::H)) {
                    j -= 1;
                }
                if info[j].cat != cat::H && j > i {
                    info[i..=j].rotate_left(1);
                }
            }
        }

        // Joiners, nuktas, register shifters, medials and halants move with what they follow; a
        // halant after a pre-base matra stays with what came before the matra.
        let mut last_pos = pos::START;
        for i in start..end {
            let c = info[i].cat;
            if in_cats(&info[i], JOINERS | bit(cat::N) | bit(cat::RS) | bit(cat::CM) | bit(cat::H)) {
                info[i].pos = last_pos;
                if c == cat::H && info[i].pos == pos::PRE_M {
                    if let Some(j) = (start..i).rev().find(|&j| info[j].pos != pos::PRE_M) {
                        info[i].pos = info[j].pos;
                    }
                }
            } else if info[i].pos != pos::SMVD {
                if c == cat::MPST && i > start && info[i - 1].cat == cat::SM {
                    info[i - 1].pos = info[i].pos;
                }
                last_pos = info[i].pos;
            }
        }
        // Post-base consonants take what lies between them and the consonant or matra before.
        {
            let mut last = base;
            for i in base.saturating_add(1)..end {
                if is_consonant(&info[i]) {
                    let p = info[i].pos;
                    for g in &mut info[last + 1..i] {
                        if g.pos < pos::SMVD {
                            g.pos = p;
                        }
                    }
                    last = i;
                } else if in_cats(&info[i], MATRAS) {
                    last = i;
                }
            }
        }

        let before: Vec<u32> = info[start..end].iter().map(|g| g.cluster).collect();
        info[start..end].sort_by_key(|g| g.pos);
        let moved = info[start..end].iter().zip(&before).any(|(g, &c)| g.cluster != c);

        // The base again; a run of several pre-base matras keeps its logical order.
        base = end;
        let (mut first_left, mut last_left) = (end, end);
        for i in start..end {
            if info[i].pos == pos::BASE_C {
                base = i;
                break;
            }
            if info[i].pos == pos::PRE_M {
                if first_left == end {
                    first_left = i;
                }
                last_left = i;
            }
        }
        if first_left < last_left {
            info[first_left..=last_left].reverse();
            // Each matra back after its own nuktas and the like.
            let mut i = first_left;
            for j in first_left..=last_left {
                if in_cats(&info[j], MATRAS) {
                    info[i..=j].reverse();
                    i = j + 1;
                }
            }
        }
        if moved && base < end {
            merge_clusters(info, base, end);
        }

        // Masks.
        for g in info[start..end].iter_mut().take_while(|g| g.pos == pos::RA_TO_BECOME_REPH) {
            g.mask |= self.rphf;
        }
        let pre = self.half | if !self.model.old_spec && script.below_forms_before_base() { self.blwf } else { 0 };
        for g in &mut info[start..base.min(end)] {
            g.mask |= pre;
        }
        let post = self.blwf | self.abvf | self.pstf;
        for g in info.iter_mut().take(end).skip(base.saturating_add(1)) {
            g.mask |= post;
        }
        // Old-spec Devanagari: Ra, halant before the base forms the eyelash/below form with
        // 'blwf' too, unless a ZWJ asks for the half form.
        if self.model.old_spec && script == IndicScript::Devanagari {
            for i in start..base.saturating_sub(1) {
                if info[i].cat == cat::RA && info[i + 1].cat == cat::H && (i + 2 == base || info[i + 2].cat != cat::ZWJ) {
                    info[i].mask |= self.blwf;
                    info[i + 1].mask |= self.blwf;
                }
            }
        }
        // The first halant, consonant pair after the base the font forms with 'pref'.
        if self.pref != 0 && base + 2 < end {
            for i in base + 1..end - 1 {
                if self.would(b"pref", &[info[i].glyph, info[i + 1].glyph]) {
                    info[i].mask |= self.pref;
                    info[i + 1].mask |= self.pref;
                    break;
                }
            }
        }
        // A ZWNJ stops half forms back to the consonant before it. (Joiners stop 'cjct' by being
        // there: no lookup skips them.)
        for i in start + 1..end {
            if is_joiner(&info[i]) && info[i].cat == cat::ZWNJ {
                let mut j = i;
                loop {
                    j -= 1;
                    info[j].mask &= !self.half;
                    if j <= start || is_consonant(&info[j]) {
                        break;
                    }
                }
            }
        }
    }

    fn final_reordering(&self, buf: &mut Buffer, start: usize, end: usize) {
        let script = self.model.script;
        let info = &mut buf.info;
        // A virama a ligature split back out is a halant again.
        if self.virama != 0 {
            for g in &mut info[start..end] {
                if g.glyph == self.virama && g.flags & (flag::LIGATED | flag::MULTIPLIED) == flag::LIGATED | flag::MULTIPLIED {
                    g.cat = cat::H;
                    g.flags &= !(flag::LIGATED | flag::MULTIPLIED);
                }
            }
        }

        // The base again: the first glyph at or after the base position. A pre-base reordering
        // candidate that formed nothing moves the base to it.
        let mut try_pref = self.pref != 0;
        let mut base = start;
        while base < end {
            if info[base].pos >= pos::BASE_C {
                if try_pref && base + 1 < end {
                    if let Some(i) = (base + 1..end).find(|&i| info[i].mask & self.pref != 0) {
                        if !(info[i].flags & flag::SUBSTITUTED != 0 && ligated_alone(&info[i])) {
                            base = i;
                            while base < end && is_halant(&info[base]) {
                                base += 1;
                            }
                            if base < end {
                                info[base].pos = pos::BASE_C;
                            }
                            try_pref = false;
                        }
                    }
                    if base == end {
                        break;
                    }
                }
                // Malayalam: unformed below-base (not post-base) consonants are bases.
                if script == IndicScript::Malayalam {
                    let mut i = base + 1;
                    while i < end {
                        while i < end && is_joiner(&info[i]) {
                            i += 1;
                        }
                        if i == end || !is_halant(&info[i]) {
                            break;
                        }
                        i += 1;
                        while i < end && is_joiner(&info[i]) {
                            i += 1;
                        }
                        if i < end && is_consonant(&info[i]) && info[i].pos == pos::BELOW_C {
                            base = i;
                            info[base].pos = pos::BASE_C;
                        }
                        i += 1;
                    }
                }
                if start < base && info[base].pos > pos::BASE_C {
                    base -= 1;
                }
                break;
            }
            base += 1;
        }
        if base == end && start < base && is(&info[base - 1], bit(cat::ZWJ)) {
            base -= 1;
        }
        if base < end {
            while start < base && is(&info[base], bit(cat::N) | bit(cat::H)) {
                base -= 1;
            }
        }

        // Pre-base matras move to just after the last standalone halant before the base (not
        // one a ZWJ follows), or stay at the start.
        if start + 1 < end && start < base {
            let mut new_pos = if base == end { base - 2 } else { base - 1 };
            if !script.no_half_forms() {
                loop {
                    while new_pos > start && !is(&info[new_pos], MATRAS | bit(cat::H)) {
                        new_pos -= 1;
                    }
                    if is_halant(&info[new_pos]) && info[new_pos].pos != pos::PRE_M {
                        if new_pos + 1 < end && info[new_pos + 1].cat == cat::ZWJ && new_pos > start {
                            new_pos -= 1;
                            continue;
                        }
                    } else {
                        new_pos = start;
                    }
                    break;
                }
            }
            if start < new_pos && info[new_pos].pos != pos::PRE_M {
                let mut i = new_pos;
                while i > start {
                    if info[i - 1].pos == pos::PRE_M {
                        let old = i - 1;
                        if old < base && base <= new_pos {
                            base -= 1;
                        }
                        info[old..=new_pos].rotate_left(1);
                        merge_clusters(info, new_pos, end.min(base + 1));
                        new_pos -= 1;
                    }
                    i -= 1;
                }
            } else if let Some(i) = (start..base).find(|&i| info[i].pos == pos::PRE_M) {
                merge_clusters(info, i, end.min(base + 1));
            }
        }

        // The reph moves when Ra, halant formed it (an encoded repha when it didn't ligate).
        if start + 1 < end
            && info[start].pos == pos::RA_TO_BECOME_REPH
            && ((info[start].cat == cat::REPHA) ^ ligated_alone(&info[start]))
        {
            let to = self.reph_target(info, start, end, base);
            merge_clusters(info, start, to + 1);
            info[start..=to].rotate_left(1);
            if start < base && base <= to {
                base -= 1;
            }
        }

        // A pre-base reordering consonant the font formed moves before the base, after the last
        // halant (and a joiner after it) before the base.
        if try_pref && base + 1 < end {
            if let Some(i) = (base + 1..end).find(|&i| info[i].mask & self.pref != 0)
                && ligated_alone(&info[i])
            {
                let mut new_pos = base;
                if !script.no_half_forms() {
                    while new_pos > start && !is(&info[new_pos - 1], MATRAS | bit(cat::H)) {
                        new_pos -= 1;
                    }
                }
                if new_pos > start && is_halant(&info[new_pos - 1]) && new_pos < end && is_joiner(&info[new_pos]) {
                    new_pos += 1;
                }
                merge_clusters(info, new_pos, i + 1);
                info[new_pos..=i].rotate_right(1);
                if new_pos <= base && base < i {
                    base += 1;
                }
            }
        }

        // A pre-base matra at the start of a word takes the 'init' form.
        if info[start].pos == pos::PRE_M {
            let word_start = start == 0 || find_range(&NOT_WORD, &NOT_WORD_END, info[start - 1].cp, 0).is_some();
            if word_start {
                info[start].mask |= self.init;
            }
        }
    }

    /// Where the reph goes, by its script's reph position.
    fn reph_target(&self, info: &[GlyphInfo], start: usize, end: usize, base: usize) -> usize {
        let reph_pos = self.model.script.reph_position();
        // After the first halant between the reph and the base (and a joiner after it).
        let after_halant = || {
            let mut p = start + 1;
            while p < base && !is_halant(&info[p]) {
                p += 1;
            }
            (p < base && is_halant(&info[p])).then(|| if p + 1 < base && is_joiner(&info[p + 1]) { p + 1 } else { p })
        };
        if reph_pos != RephPosition::AfterPost {
            if let Some(p) = after_halant() {
                return p;
            }
            if reph_pos == RephPosition::AfterMain {
                let mut p = base;
                while p + 1 < end && info[p + 1].pos <= pos::AFTER_MAIN {
                    p += 1;
                }
                if p < end {
                    return p;
                }
            }
            if reph_pos == RephPosition::AfterSub {
                let mut p = base;
                while p + 1 < end && !matches!(info[p + 1].pos, pos::POST_C | pos::AFTER_POST | pos::SMVD) {
                    p += 1;
                }
                if p < end {
                    return p;
                }
            }
        }
        if let Some(p) = after_halant() {
            return p;
        }
        // The end of the syllable, before modifiers; before a final halant that follows a matra.
        let mut p = end - 1;
        while p > start && info[p].pos == pos::SMVD {
            p -= 1;
        }
        if is_halant(&info[p]) {
            let mut i = base.saturating_add(1);
            while i < p {
                if in_cats(&info[i], MATRAS) {
                    p -= 1;
                }
                i += 1;
            }
        }
        p
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(cps: &[u32]) -> Vec<(usize, u8)> {
        let mut info: Vec<GlyphInfo> = cps
            .iter()
            .map(|&c| {
                let (cat, pos) = properties(c);
                GlyphInfo { cp: c, cat, pos, ..GlyphInfo::default() }
            })
            .collect();
        find_syllables(&mut info);
        syllables(&info).into_iter().map(|(s, e)| (e - s, info[s].syllable & 0x0F)).collect()
    }

    #[test]
    fn categories() {
        assert_eq!(properties(0x0915), (cat::C, pos::BASE_C));
        assert_eq!(properties(0x0930), (cat::RA, pos::BASE_C));
        assert_eq!(properties(0x093F), (cat::M, pos::PRE_M));
        assert_eq!(properties(0x094D), (cat::H, pos::BELOW_C));
        assert_eq!(properties(0x0902), (cat::SM, pos::SMVD));
        assert_eq!(properties(0x09BE), (cat::M, pos::AFTER_POST));
        assert_eq!(properties(0x0D4E), (cat::REPHA, pos::END));
        assert_eq!(properties(0x200D), (cat::ZWJ, pos::END));
        assert_eq!(properties(0x25CC), (cat::DOTTED_CIRCLE, pos::BASE_C));
        assert_eq!(properties(b'a' as u32), (cat::X, pos::END));
    }

    #[test]
    fn syllables_of_text() {
        use syllable::*;
        // क्षि (ksha with i), then a space.
        assert_eq!(kinds(&[0x0915, 0x094D, 0x0937, 0x093F, 0x20]), vec![(4, CONSONANT), (1, NON_INDIC)]);
        // अं: a vowel with anusvara.
        assert_eq!(kinds(&[0x0905, 0x0902]), vec![(2, VOWEL)]);
        // A matra on its own is a broken cluster.
        assert_eq!(kinds(&[0x093F]), vec![(1, BROKEN)]);
        // र्क: reph on a consonant; ऽ with a mark: a symbol cluster.
        assert_eq!(kinds(&[0x0930, 0x094D, 0x0915, 0x093D, 0x0951]), vec![(3, CONSONANT), (2, SYMBOL)]);
        // Halant, ZWNJ ends a syllable.
        assert_eq!(kinds(&[0x0915, 0x094D, 0x200C, 0x0937]), vec![(3, CONSONANT), (1, CONSONANT)]);
    }

    #[test]
    fn long_syllables_are_cut() {
        let mut cps = vec![0x0915];
        for _ in 0..80 {
            cps.extend([0x094D, 0x0915]);
        }
        let k = kinds(&cps);
        assert_eq!(k.iter().map(|k| k.0).collect::<Vec<_>>(), vec![161]);
        let mut info: Vec<GlyphInfo> = cps.iter().map(|&c| GlyphInfo { cp: c, cat: properties(c).0, ..GlyphInfo::default() }).collect();
        find_syllables(&mut info);
        cut_long_syllables(&mut info);
        assert_eq!(syllables(&info).iter().map(|s| s.1 - s.0).collect::<Vec<_>>(), vec![64, 64, 33]);
    }

    #[test]
    fn split_matras_and_nuktas() {
        let chars = |v: &[u32]| v.iter().map(|&c| Char { c, cluster: 0, selector: 0, glyph: 0 }).collect::<Vec<_>>();
        let mut list = chars(&[0x0915, 0x094D, 0x093C]);
        reorder_marks(&mut list);
        assert_eq!(list.iter().map(|c| c.c).collect::<Vec<_>>(), vec![0x0915, 0x093C, 0x094D]);
        assert!(is_unicode_mark(0x09BE) && is_unicode_mark(0x094D) && !is_unicode_mark(0x0915));
    }

    #[test]
    fn vowel_sequences_get_a_dotted_circle() {
        let m = Indic { script: IndicScript::Devanagari, old_spec: false };
        let chars = |v: &[u32]| v.iter().enumerate().map(|(i, &c)| Char { c, cluster: i as u32, selector: 0, glyph: 0 }).collect::<Vec<_>>();
        let out = |v: Vec<Char>| v.iter().map(|c| c.c).collect::<Vec<_>>();
        assert_eq!(out(m.vowel_constraints(chars(&[0x0905, 0x093E]))), vec![0x0905, 0x25CC, 0x093E]);
        assert_eq!(out(m.vowel_constraints(chars(&[0x0930, 0x094D, 0x0907]))), vec![0x0930, 0x094D, 0x25CC, 0x0907]);
        assert_eq!(out(m.vowel_constraints(chars(&[0x0905, 0x200D, 0x0946]))), vec![0x0905, 0x200D, 0x25CC, 0x0946]);
        assert_eq!(out(m.vowel_constraints(chars(&[0x0915, 0x093E]))), vec![0x0915, 0x093E]);
    }

    #[test]
    fn models_by_tag() {
        assert_eq!(Indic::new(*b"Deva", Some(Tag(*b"dev2"))), Some(Indic { script: IndicScript::Devanagari, old_spec: false }));
        assert_eq!(Indic::new(*b"Deva", Some(Tag(*b"deva"))), Some(Indic { script: IndicScript::Devanagari, old_spec: true }));
        assert_eq!(Indic::new(*b"Deva", None), Some(Indic { script: IndicScript::Devanagari, old_spec: true }));
        assert_eq!(Indic::new(*b"Deva", Some(Tag(*b"DFLT"))), None);
        assert_eq!(Indic::new(*b"Latn", Some(Tag(*b"latn"))), None);
    }
}
