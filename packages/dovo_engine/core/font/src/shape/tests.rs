//! Shaping tests: every lookup type on hand-built tables in a hand-built font, damaged tables,
//! and (ignored unless `DOVO_TEST_MEDIA` is set) real fonts.

use super::*;
use crate::sfnt;

/// A table under construction: big-endian fields, with offsets to child tables filled in when
/// the children are appended after it.
#[derive(Default)]
pub(super) struct T {
    b: Vec<u8>,
    kids: Vec<(usize, Vec<u8>, bool)>,
}

impl T {
    pub(super) fn new() -> T {
        T::default()
    }
    pub(super) fn u16(mut self, v: u16) -> T {
        self.b.extend_from_slice(&v.to_be_bytes());
        self
    }
    pub(super) fn i16(self, v: i16) -> T {
        self.u16(v as u16)
    }
    pub(super) fn u32(mut self, v: u32) -> T {
        self.b.extend_from_slice(&v.to_be_bytes());
        self
    }
    fn tag(mut self, t: &[u8; 4]) -> T {
        self.b.extend_from_slice(t);
        self
    }
    pub(super) fn u16s(self, v: &[u16]) -> T {
        v.iter().fold(self, |t, &x| t.u16(x))
    }
    /// A 16-bit offset to `child`.
    fn off(mut self, child: Vec<u8>) -> T {
        self.kids.push((self.b.len(), child, false));
        self.u16(0)
    }
    fn off32(mut self, child: Vec<u8>) -> T {
        self.kids.push((self.b.len(), child, true));
        self.u32(0)
    }
    pub(super) fn done(self) -> Vec<u8> {
        let mut out = self.b;
        for (field, child, wide) in self.kids {
            let at = out.len();
            if wide {
                out[field..field + 4].copy_from_slice(&(at as u32).to_be_bytes());
            } else {
                out[field..field + 2].copy_from_slice(&(at as u16).to_be_bytes());
            }
            out.extend_from_slice(&child);
        }
        out
    }
}

fn coverage(glyphs: &[u16]) -> Vec<u8> {
    T::new().u16(1).u16(glyphs.len() as u16).u16s(glyphs).done()
}

/// Class definition format 2 from (first, last, class) ranges.
fn class_def(ranges: &[(u16, u16, u16)]) -> Vec<u8> {
    ranges.iter().fold(T::new().u16(2).u16(ranges.len() as u16), |t, r| t.u16(r.0).u16(r.1).u16(r.2)).done()
}

pub(super) struct Lookup {
    kind: u16,
    flag: u16,
    subtables: Vec<Vec<u8>>,
    filter: Option<u16>,
}

pub(super) fn lookup(kind: u16, subtables: Vec<Vec<u8>>) -> Lookup {
    Lookup { kind, flag: 0, subtables, filter: None }
}

/// A GSUB or GPOS with one script ('DFLT', default language system holding every feature).
pub(super) fn layout(features: &[(&[u8; 4], &[u16])], lookups: &[Lookup], variations: Option<Vec<u8>>) -> Vec<u8> {
    let lang_sys = T::new().u16(0).u16(0xFFFF).u16(features.len() as u16).u16s(&(0..features.len() as u16).collect::<Vec<_>>()).done();
    let script = T::new().off(lang_sys).u16(0).done();
    let scripts = T::new().u16(1).tag(b"DFLT").off(script).done();
    let mut fl = T::new().u16(features.len() as u16);
    for (tag, lookups) in features {
        fl = fl.tag(tag).off(T::new().u16(0).u16(lookups.len() as u16).u16s(lookups).done());
    }
    let mut ll = T::new().u16(lookups.len() as u16);
    for l in lookups {
        let mut t = T::new().u16(l.kind).u16(l.flag).u16(l.subtables.len() as u16);
        for s in &l.subtables {
            t = t.off(s.clone());
        }
        if let Some(f) = l.filter {
            t = t.u16(f);
        }
        ll = ll.off(t.done());
    }
    let minor = if variations.is_some() { 1 } else { 0 };
    let mut t = T::new().u16(1).u16(minor).off(scripts).off(fl.done()).off(ll.done());
    if let Some(v) = variations {
        t = t.off32(v);
    }
    t.done()
}

/// GDEF 1.3: glyph classes, mark attachment classes, mark glyph sets, a variation store.
fn gdef(classes: &[(u16, u16, u16)], attach: &[(u16, u16, u16)], sets: &[&[u16]], store: Option<Vec<u8>>) -> Vec<u8> {
    let mut t = T::new().u16(1).u16(3).off(class_def(classes)).u16(0).u16(0);
    t = if attach.is_empty() { t.u16(0) } else { t.off(class_def(attach)) };
    let mut ms = T::new().u16(1).u16(sets.len() as u16);
    for s in sets {
        ms = ms.off32(coverage(s));
    }
    t = t.off(ms.done());
    t = match store {
        Some(s) => t.off32(s),
        None => t.u32(0),
    };
    t.done()
}

/// An item variation store with one region (axis 0 from 0 to 1, peak 1) and one delta per item.
fn store(deltas: &[i8]) -> Vec<u8> {
    let regions = T::new().u16(1).u16(1).i16(0).i16(16384).i16(16384).done();
    let mut data = T::new().u16(deltas.len() as u16).u16(0).u16(1).u16(0);
    for &d in deltas {
        data.b.push(d as u8);
    }
    T::new().u16(1).off32(regions).u16(1).off32(data.done()).done()
}

// Glyphs: 0 .notdef, 'a'..'z' 1..26, 'é' 46, U+0301 40, U+0300 41, '(' 42, ')' 43, U+200D 44; 45..63 are
// only reachable by substitution. Advances: 500, marks 300 (zeroed after positioning).
pub(super) const ACUTE: u16 = 40;
const GRAVE: u16 = 41;
pub(super) const NUM_GLYPHS: u16 = 64;

pub(super) fn g(c: char) -> u16 {
    c as u16 - 'a' as u16 + 1
}

#[derive(Default)]
pub(super) struct Fixture {
    pub gsub: Option<Vec<u8>>,
    pub gpos: Option<Vec<u8>>,
    pub gdef: Option<Vec<u8>>,
    pub kern: Option<Vec<u8>>,
    pub variations: Option<Vec<u8>>,
    /// More tables, by tag.
    pub extra: Vec<([u8; 4], Vec<u8>)>,
}

impl Fixture {
    pub(super) fn build(&self) -> Vec<u8> {
        let mut head = vec![0u8; 54];
        head[0..2].copy_from_slice(&1u16.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        let maxp = T::new().u32(0x5000).u16(NUM_GLYPHS).done();
        let mut hhea = vec![0u8; 36];
        hhea[0..2].copy_from_slice(&1u16.to_be_bytes());
        hhea[34..36].copy_from_slice(&NUM_GLYPHS.to_be_bytes());
        let mut hmtx = T::new();
        for gl in 0..NUM_GLYPHS {
            hmtx = hmtx.u16(if gl == ACUTE || gl == GRAVE { 300 } else { 500 }).i16(0);
        }
        let groups: &[(u32, u32, u32)] =
            &[(0x28, 0x28, 42), (0x29, 0x29, 43), ('a' as u32, 'z' as u32, 1), (0xE9, 0xE9, 46), (0x300, 0x300, 41), (0x301, 0x301, 40), (0x628, 0x628, 60), (0x200D, 0x200D, 44)];
        let mut f12 = T::new().u16(12).u16(0).u32(16 + 12 * groups.len() as u32).u32(0).u32(groups.len() as u32);
        for &(s, e, gl) in groups {
            f12 = f12.u32(s).u32(e).u32(gl);
        }
        let f12 = f12.done();
        // Format 14: 'a' + U+FE01 shows glyph 45.
        let non_default = {
            let mut t = T::new().u32(1);
            t.b.extend_from_slice(&[0, 0, b'a']);
            t.u16(45).done()
        };
        let mut f14 = T::new().u16(14).u32(0).u32(1);
        f14.b.extend_from_slice(&[0x00, 0xFE, 0x01]);
        let f14 = f14.u32(0).off32(non_default).done();
        let cmap = T::new().u16(0).u16(2).u16(0).u16(5).off32(f14).u16(3).u16(10).off32(f12).done();
        let mut tables: Vec<(Tag, &[u8])> = vec![
            (Tag(*b"head"), &head),
            (Tag(*b"maxp"), &maxp),
            (Tag(*b"hhea"), &hhea),
            (Tag(*b"hmtx"), &hmtx.b),
            (Tag(*b"cmap"), &cmap),
        ];
        let hmtx_b = hmtx.b.clone();
        tables[3].1 = &hmtx_b;
        for (tag, t) in [(b"GSUB", &self.gsub), (b"GPOS", &self.gpos), (b"GDEF", &self.gdef), (b"kern", &self.kern), (b"fvar", &self.variations)] {
            if let Some(t) = t {
                tables.push((Tag(*tag), t));
            }
        }
        for (tag, t) in &self.extra {
            tables.push((Tag(*tag), t));
        }
        sfnt::write(0x0001_0000, &tables)
    }
}

pub(super) fn shape_with(data: &[u8], text: &str, features: &[Feature], coords: &[i16]) -> Vec<ShapedGlyph> {
    let font = Font::parse(data, 0).unwrap();
    shape(&font, coords, text, &ShapeOptions { script: Some(Tag(*b"latn")), features, ..ShapeOptions::default() })
}

fn glyphs(data: &[u8], text: &str, features: &[Feature]) -> Vec<u16> {
    shape_with(data, text, features, &[]).iter().map(|x| x.glyph).collect()
}

fn gsub_font(features: &[(&[u8; 4], &[u16])], lookups: &[Lookup]) -> Vec<u8> {
    Fixture { gsub: Some(layout(features, lookups, None)), gdef: Some(default_gdef()), ..Fixture::default() }.build()
}

fn default_gdef() -> Vec<u8> {
    gdef(&[(1, 26, 1), (40, 41, 3), (50, 50, 2)], &[], &[], None)
}

pub(super) fn single2(from: &[u16], to: &[u16]) -> Vec<u8> {
    T::new().u16(2).off(coverage(from)).u16(to.len() as u16).u16s(to).done()
}

#[test]
fn single_substitution() {
    let f1 = T::new().u16(1).off(coverage(&[g('a')])).i16(44).done();
    let data = gsub_font(&[(b"ccmp", &[0]), (b"liga", &[1])], &[lookup(1, vec![f1]), lookup(1, vec![single2(&[g('b'), g('c')], &[46, 47])])]);
    assert_eq!(glyphs(&data, "abcd", &[]), [45, 46, 47, g('d')]);
    // Off on a byte range, and off everywhere.
    assert_eq!(glyphs(&data, "abcb", &[Feature { tag: Tag(*b"liga"), value: 0, start: 1, end: 2 }]), [45, g('b'), 47, 46]);
    assert_eq!(glyphs(&data, "ab", &[Feature::new(Tag(*b"ccmp"), 0)]), [g('a'), 46]);
}

#[test]
fn multiple_and_alternate_substitution() {
    let seq = T::new().u16(3).u16s(&[g('x'), ACUTE, g('y')]).done();
    let empty = T::new().u16(0).done();
    let mult = T::new().u16(1).off(coverage(&[g('m'), g('n')])).u16(2).off(seq).off(empty).done();
    let alts = T::new().u16(3).u16s(&[50, 51, 52]).done();
    let alt = T::new().u16(1).off(coverage(&[g('a')])).u16(1).off(alts).done();
    let data = gsub_font(&[(b"ccmp", &[0]), (b"salt", &[1])], &[lookup(2, vec![mult]), lookup(3, vec![alt])]);
    let out = shape_with(&data, "mna", &[], &[]);
    assert_eq!(out.iter().map(|x| x.glyph).collect::<Vec<_>>(), [g('x'), ACUTE, g('y'), g('a')]);
    assert!(out[..3].iter().all(|x| x.cluster == 0));
    assert_eq!(out[3].cluster, 2);
    assert_eq!(glyphs(&data, "a", &[Feature::new(Tag(*b"salt"), 1)]), [50]);
    assert_eq!(glyphs(&data, "a", &[Feature::new(Tag(*b"salt"), 3)]), [52]);
    assert_eq!(glyphs(&data, "a", &[Feature::new(Tag(*b"salt"), 4)]), [g('a')]);
    assert_eq!(glyphs(&data, "aa", &[Feature { tag: Tag(*b"salt"), value: 2, start: 1, end: 2 }]), [g('a'), 51]);
}

fn ffi_ligatures(flag: u16) -> Vec<u8> {
    // f+f+i -> 52, f+i -> 50; longest first as fonts order them.
    let ffi = T::new().u16(52).u16(3).u16s(&[g('f'), g('i')]).done();
    let fi = T::new().u16(50).u16(2).u16s(&[g('i')]).done();
    let set = T::new().u16(2).off(ffi).off(fi).done();
    let sub = T::new().u16(1).off(coverage(&[g('f')])).u16(1).off(set).done();
    gsub_font(&[(b"liga", &[0])], &[Lookup { kind: 4, flag, subtables: vec![sub], filter: None }])
}

#[test]
fn ligature_substitution() {
    let data = ffi_ligatures(0);
    let out = shape_with(&data, "affix", &[], &[]);
    assert_eq!(out.iter().map(|x| (x.glyph, x.cluster)).collect::<Vec<_>>(), [(g('a'), 0), (52, 1), (g('x'), 4)]);
    assert_eq!(glyphs(&data, "fi", &[]), [50]);
    // A mark between components blocks the ligature unless the lookup ignores marks.
    assert_eq!(glyphs(&data, "f\u{301}i", &[]), [g('f'), ACUTE, g('i')]);
    let data = ffi_ligatures(layout::lookup_flag::IGNORE_MARKS);
    assert_eq!(glyphs(&data, "f\u{301}i", &[]), [50, ACUTE]);
    // Turning the feature off on one component breaks the ligature.
    assert_eq!(glyphs(&data, "fi", &[Feature { tag: Tag(*b"liga"), value: 0, start: 1, end: 2 }]), [g('f'), g('i')]);
    // ZWNJ breaks it; ZWJ (ignorable, mapped) doesn't and leaves no glyph.
    assert_eq!(glyphs(&data, "f\u{200C}i", &[]), [g('f'), g('i')]);
    assert_eq!(glyphs(&data, "f\u{200D}i", &[]), [50]);
}

#[test]
fn arabic_forms_and_stretching() {
    // beh (60): init 53, medi 54, fina 55, isol 56; 'stch' turns 'a' into b c b, c repeating.
    let seq = T::new().u16(3).u16s(&[g('b'), g('c'), g('b')]).done();
    let stch = T::new().u16(1).off(coverage(&[g('a')])).u16(1).off(seq).done();
    let form = |to: u16| T::new().u16(1).off(coverage(&[60])).i16(to as i16 - 60).done();
    let data = gsub_font(
        &[(b"init", &[0]), (b"medi", &[1]), (b"fina", &[2]), (b"isol", &[3]), (b"stch", &[4])],
        &[lookup(1, vec![form(53)]), lookup(1, vec![form(54)]), lookup(1, vec![form(55)]), lookup(1, vec![form(56)]), lookup(2, vec![stch])],
    );
    let font = Font::parse(&data, 0).unwrap();
    let arabic = ShapeOptions { script: Some(Tag(*b"arab")), ..ShapeOptions::default() };
    let run = |text: &str| shape(&font, &[], text, &arabic);
    // Visual order: the run's first letter on the right.
    assert_eq!(run("\u{628}\u{628}\u{628}").iter().map(|x| x.glyph).collect::<Vec<_>>(), [55, 54, 53]);
    assert_eq!(run("\u{628} \u{628}").iter().map(|x| x.glyph).collect::<Vec<_>>(), [56, 0, 56]);
    // Four letters (2,000 units) after the stretch: b c b (1,000 fixed) and one more c fill it.
    let out = run("a\u{628}\u{628}\u{628}\u{628}");
    let pieces: Vec<(u16, f32, f32)> = out[4..].iter().rev().map(|x| (x.glyph, x.x_advance, x.x_offset)).collect();
    assert_eq!(pieces, [(g('b'), 0.0, -500.0), (g('c'), 0.0, -1000.0), (g('c'), 0.0, -1500.0), (g('b'), 0.0, -2000.0)]);
    assert_eq!(out[..4].iter().map(|x| x.glyph).collect::<Vec<_>>(), [55, 54, 54, 53]);
}

#[test]
fn context_substitution_formats() {
    // Lookup 1: b -> 46 (nested only).
    let nested = lookup(1, vec![single2(&[g('b')], &[46])]);
    // Format 1: a b c, apply lookup 1 at index 1.
    let rule = T::new().u16(3).u16(1).u16s(&[g('b'), g('c')]).u16(1).u16(1).done();
    let f1 = T::new().u16(1).off(coverage(&[g('a')])).u16(1).off(T::new().u16(1).off(rule).done()).done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(5, vec![f1]), nested]);
    assert_eq!(glyphs(&data, "abcab", &[]), [g('a'), 46, g('c'), g('a'), g('b')]);

    // Format 2: class 1 = {a, d}, class 2 = {b}; rule 1 2 applies lookup 1 at index 1.
    let rule = T::new().u16(2).u16(1).u16(2).u16(1).u16(1).done();
    let classes = class_def(&[(g('a'), g('a'), 1), (g('b'), g('b'), 2), (g('d'), g('d'), 1)]);
    let f2 = T::new().u16(2).off(coverage(&[g('a'), g('d')])).off(classes).u16(2).u16(0).off(T::new().u16(1).off(rule).done()).done();
    let nested = lookup(1, vec![single2(&[g('b')], &[46])]);
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(5, vec![f2]), nested]);
    assert_eq!(glyphs(&data, "dbcb", &[]), [g('d'), 46, g('c'), g('b')]);

    // Format 3: coverages {a} {b, c}; lookup 1 at index 1 and index 0 (a -> 47 via lookup 2).
    let f3 = T::new().u16(3).u16(2).u16(2).off(coverage(&[g('a')])).off(coverage(&[g('b'), g('c')])).u16(1).u16(1).u16(0).u16(2).done();
    let data = gsub_font(
        &[(b"calt", &[0])],
        &[lookup(5, vec![f3]), lookup(1, vec![single2(&[g('b')], &[46])]), lookup(1, vec![single2(&[g('a')], &[47])])],
    );
    assert_eq!(glyphs(&data, "abac", &[]), [47, 46, 47, g('c')]);
}

#[test]
fn chained_context_substitution_formats() {
    let nested = || lookup(1, vec![single2(&[g('b')], &[46])]);
    // Format 1: backtrack x, input b, lookahead y.
    let rule = T::new().u16(1).u16(g('x')).u16(1).u16(1).u16(g('y')).u16(1).u16(0).u16(1).done();
    let f1 = T::new().u16(1).off(coverage(&[g('b')])).u16(1).off(T::new().u16(1).off(rule).done()).done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(6, vec![f1]), nested()]);
    assert_eq!(glyphs(&data, "xbybxb", &[]), [g('x'), 46, g('y'), g('b'), g('x'), g('b')]);

    // Format 2: backtrack class 1 = {x, z}, input class 1 = {b}, lookahead class 1 = {y}.
    let rule = T::new().u16(1).u16(1).u16(1).u16(1).u16(1).u16(1).u16(0).u16(1).done();
    let f2 = T::new()
        .u16(2)
        .off(coverage(&[g('b')]))
        .off(class_def(&[(g('x'), g('x'), 1), (g('z'), g('z'), 1)]))
        .off(class_def(&[(g('b'), g('b'), 1)]))
        .off(class_def(&[(g('y'), g('y'), 1)]))
        .u16(2)
        .u16(0)
        .off(T::new().u16(1).off(rule).done())
        .done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(6, vec![f2]), nested()]);
    assert_eq!(glyphs(&data, "zbyxby", &[]), [g('z'), 46, g('y'), g('x'), 46, g('y')]);

    // Format 3, with a mark the lookup skips between backtrack and input.
    let f3 = T::new()
        .u16(3)
        .u16(1)
        .off(coverage(&[g('x')]))
        .u16(1)
        .off(coverage(&[g('b')]))
        .u16(1)
        .off(coverage(&[g('y')]))
        .u16(1)
        .u16(0)
        .u16(1)
        .done();
    let data = gsub_font(&[(b"calt", &[0])], &[Lookup { kind: 6, flag: layout::lookup_flag::IGNORE_MARKS, subtables: vec![f3], filter: None }, nested()]);
    assert_eq!(glyphs(&data, "x\u{301}by", &[]), [g('x'), ACUTE, 46, g('y')]);
    assert_eq!(glyphs(&data, "xbz", &[]), [g('x'), g('b'), g('z')]);
}

#[test]
fn reverse_chaining_substitution() {
    // a -> 48 when followed by a (already substituted or not: 48 counts too), processed from the end.
    let sub = T::new().u16(1).off(coverage(&[g('a')])).u16(0).u16(1).off(coverage(&[g('a'), 48])).u16(1).u16(48).done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(8, vec![sub])]);
    assert_eq!(glyphs(&data, "aaab", &[]), [48, 48, g('a'), g('b')]);
}

#[test]
fn nested_lookups_are_bounded() {
    // A context lookup whose rule applies itself at the same glyph: recursion stops at the cap.
    let f3 = T::new().u16(3).u16(1).u16(1).off(coverage(&[g('a')])).u16(0).u16(0).done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(5, vec![f3])]);
    assert_eq!(glyphs(&data, "aaaa", &[]), [g('a'); 4]);
    // A multiple substitution that grows the text stops at the buffer cap.
    let seq = T::new().u16(4).u16s(&[g('a'); 4]).done();
    let mult = T::new().u16(1).off(coverage(&[g('a')])).u16(1).off(seq).done();
    let ctx = T::new().u16(3).u16(1).u16(2).off(coverage(&[g('a')])).u16(0).u16(1).u16(0).u16(0).done();
    let data = gsub_font(&[(b"calt", &[0])], &[lookup(5, vec![ctx]), lookup(2, vec![mult])]);
    let out = glyphs(&data, "a", &[]);
    assert!(out.len() <= 1024);
}

#[test]
fn feature_variations_substitute_lookups() {
    // 'rvrn' runs lookup 0 (a -> 45) by default; at wght >= 0.5 its table is swapped for one
    // running lookup 1 (a -> 46).
    let alternate = T::new().u16(0).u16(1).u16(1).done();
    let subst = T::new().u16(1).u16(0).u16(1).u16(0).off32(alternate).done();
    let condition = T::new().u16(1).u16(0).i16(8192).i16(16384).done();
    let set = T::new().u16(1).off32(condition).done();
    let variations = T::new().u16(1).u16(0).u32(1).off32(set).off32(subst).done();
    let lookups = [lookup(1, vec![single2(&[g('a')], &[45])]), lookup(1, vec![single2(&[g('a')], &[46])])];
    let data = Fixture { gsub: Some(layout(&[(b"rvrn", &[0])], &lookups, Some(variations))), ..Fixture::default() }.build();
    let run = |coords: &[i16]| shape_with(&data, "a", &[], coords)[0].glyph;
    assert_eq!(run(&[]), 45);
    assert_eq!(run(&[4096]), 45);
    assert_eq!(run(&[8192]), 46);
    assert_eq!(run(&[16384]), 46);
}

fn gpos_font(features: &[(&[u8; 4], &[u16])], lookups: &[Lookup], gdef_table: Vec<u8>) -> Vec<u8> {
    Fixture { gpos: Some(layout(features, lookups, None)), gdef: Some(gdef_table), ..Fixture::default() }.build()
}

fn positions(data: &[u8], text: &str, coords: &[i16]) -> Vec<(u16, f32, f32, f32)> {
    shape_with(data, text, &[], coords).iter().map(|x| (x.glyph, x.x_advance, x.x_offset, x.y_offset)).collect()
}

#[test]
fn single_and_pair_positioning() {
    // Single format 1: x placement 10, x advance 20 for a; format 2: per glyph advances.
    let s1 = T::new().u16(1).off(coverage(&[g('a')])).u16(0x5).i16(10).i16(20).done();
    let s2 = T::new().u16(2).off(coverage(&[g('b'), g('c')])).u16(0x4).u16(2).i16(-5).i16(-7).done();
    // Pair format 1: (v, a) -80 on the first glyph; format 2 by class: class 1 {t} x class 1 {o} -40 / +3 on the second.
    let pair_set = T::new().u16(1).u16(g('a')).i16(-80).done();
    let p1 = T::new().u16(1).off(coverage(&[g('v')])).u16(0x4).u16(0).u16(1).off(pair_set).done();
    let p2 = T::new()
        .u16(2)
        .off(coverage(&[g('t')]))
        .u16(0x4)
        .u16(0x4)
        .off(class_def(&[(g('t'), g('t'), 1)]))
        .off(class_def(&[(g('o'), g('o'), 1)]))
        .u16(2)
        .u16(2)
        .i16s(&[0, 0, 0, 0, 0, 0, -40, 3])
        .done();
    let data = gpos_font(&[(b"kern", &[0, 1])], &[lookup(1, vec![s1, s2]), lookup(2, vec![p1, p2])], default_gdef());
    assert_eq!(positions(&data, "abc", &[]), [(g('a'), 520.0, 10.0, 0.0), (g('b'), 495.0, 0.0, 0.0), (g('c'), 493.0, 0.0, 0.0)]);
    assert_eq!(positions(&data, "vato", &[]), [
        (g('v'), 420.0, 0.0, 0.0),
        (g('a'), 520.0, 10.0, 0.0),
        (g('t'), 460.0, 0.0, 0.0),
        (g('o'), 503.0, 0.0, 0.0)
    ]);
    // Kerning off: no pair adjustments.
    let out = shape_with(&data, "va", &[Feature::new(Tag(*b"kern"), 0)], &[]);
    assert_eq!(out[0].x_advance, 500.0);
}

impl T {
    fn i16s(self, v: &[i16]) -> T {
        v.iter().fold(self, |t, &x| t.i16(x))
    }
}

fn anchor(x: i16, y: i16) -> Vec<u8> {
    T::new().u16(1).i16(x).i16(y).done()
}

#[test]
fn mark_attachment() {
    // Mark class 0: acute and grave, anchors at (150, 500) on the mark.
    let mark_array = || T::new().u16(2).u16(0).off(anchor(150, 500)).u16(0).off(anchor(150, 500)).done();
    // Base a: anchor (250, 600).
    let base_array = T::new().u16(1).off(anchor(250, 600)).done();
    let m2b = T::new().u16(1).off(coverage(&[ACUTE, GRAVE])).off(coverage(&[g('a')])).u16(1).off(mark_array()).off(base_array).done();
    // Mark-to-mark: a mark stacks on an acute at (150, 800).
    let mark2_array = T::new().u16(1).off(anchor(150, 800)).done();
    let m2m = T::new().u16(1).off(coverage(&[ACUTE, GRAVE])).off(coverage(&[ACUTE])).u16(1).off(mark_array()).off(mark2_array).done();
    // Mark-to-ligature on glyph 50 (two components: anchors at 200 and 700).
    let attach = T::new().u16(2).off(anchor(200, 650)).off(anchor(700, 650)).done();
    let lig_array = T::new().u16(1).off(attach).done();
    let m2l = T::new().u16(1).off(coverage(&[ACUTE, GRAVE])).off(coverage(&[50])).u16(1).off(mark_array()).off(lig_array).done();
    let gpos = layout(&[(b"mark", &[0, 2]), (b"mkmk", &[1])], &[lookup(4, vec![m2b]), lookup(6, vec![m2m]), lookup(5, vec![m2l])], None);
    let fi = T::new().u16(50).u16(2).u16s(&[g('i')]).done();
    let lig = T::new().u16(1).off(coverage(&[g('f')])).u16(1).off(T::new().u16(1).off(fi).done()).done();
    let gsub = layout(&[(b"liga", &[0])], &[Lookup { kind: 4, flag: layout::lookup_flag::IGNORE_MARKS, subtables: vec![lig], filter: None }], None);
    let data = Fixture { gsub: Some(gsub), gpos: Some(gpos), gdef: Some(default_gdef()), ..Fixture::default() }.build();

    // Base + two stacked marks: the first sits on the base anchor, the second on the first's
    // mark anchor; marks take no advance.
    assert_eq!(positions(&data, "a\u{301}\u{300}", &[]), [
        (g('a'), 500.0, 0.0, 0.0),
        (ACUTE, 0.0, 250.0 - 150.0 - 500.0, 100.0),
        (GRAVE, 0.0, 250.0 - 150.0 - 500.0, 100.0 + 300.0)
    ]);
    // f + acute + i ligates; the acute stays on the first component, a trailing grave goes to
    // the last.
    assert_eq!(positions(&data, "f\u{301}i\u{300}", &[]), [
        (50, 500.0, 0.0, 0.0),
        (ACUTE, 0.0, 200.0 - 150.0 - 500.0, 150.0),
        (GRAVE, 0.0, 700.0 - 150.0 - 500.0, 150.0)
    ]);
}

#[test]
fn mark_filtering_and_attachment_type() {
    // A mark-to-mark lookup that only sees marks of set 0 ({grave}): acute after grave is
    // positioned only when the lookup's set holds it.
    let mark_array = T::new().u16(1).u16(0).off(anchor(0, 0)).done();
    let mark2_array = T::new().u16(1).off(anchor(0, 100)).done();
    let m2m = T::new().u16(1).off(coverage(&[ACUTE])).off(coverage(&[GRAVE])).u16(1).off(mark_array).off(mark2_array).done();
    let with_set = |set: &[u16]| {
        gpos_font(
            &[(b"mkmk", &[0])],
            &[Lookup { kind: 6, flag: layout::lookup_flag::USE_MARK_FILTERING_SET, subtables: vec![m2m.clone()], filter: Some(0) }],
            gdef(&[(1, 26, 1), (40, 41, 3)], &[], &[set], None),
        )
    };
    let y = |data: &[u8]| positions(data, "a\u{300}\u{301}", &[])[2].3;
    assert_eq!(y(&with_set(&[ACUTE, GRAVE])), 100.0);
    assert_eq!(y(&with_set(&[GRAVE])), 0.0);
    // Mark attachment type 2 with the grave in class 2, the acute in class 1: same results.
    let typed = |acute_class: u16| {
        gpos_font(
            &[(b"mkmk", &[0])],
            &[Lookup { kind: 6, flag: 0x0200, subtables: vec![m2m.clone()], filter: None }],
            gdef(&[(1, 26, 1), (40, 41, 3)], &[(ACUTE, ACUTE, acute_class), (GRAVE, GRAVE, 2)], &[], None),
        )
    };
    assert_eq!(y(&typed(2)), 100.0);
    assert_eq!(y(&typed(1)), 0.0);
}

#[test]
fn cursive_attachment() {
    // Every letter: entry (0, 0), exit (400, 50): each next glyph starts 400 after the previous
    // and hangs 50 higher.
    let mut t = T::new().u16(1).off(coverage(&[g('a'), g('b'), g('c')])).u16(3);
    for _ in 0..3 {
        t = t.off(anchor(0, 0)).off(anchor(400, 50));
    }
    let data = gpos_font(&[(b"curs", &[0])], &[lookup(3, vec![t.done()])], default_gdef());
    assert_eq!(positions(&data, "abc", &[]), [(g('a'), 400.0, 0.0, 0.0), (g('b'), 400.0, 0.0, 50.0), (g('c'), 500.0, 0.0, 100.0)]);
}

#[test]
fn context_positioning() {
    // Chained format 3: in "a b", lookup 1 moves b up 30.
    let ctx = T::new().u16(3).u16(1).off(coverage(&[g('a')])).u16(1).off(coverage(&[g('b')])).u16(0).u16(1).u16(0).u16(1).done();
    let up = T::new().u16(1).off(coverage(&[g('b')])).u16(0x2).i16(30).done();
    let data = gpos_font(&[(b"kern", &[0])], &[lookup(8, vec![ctx]), lookup(1, vec![up])], default_gdef());
    assert_eq!(positions(&data, "abcb", &[]).iter().map(|p| p.3).collect::<Vec<_>>(), [0.0, 30.0, 0.0, 0.0]);
}

#[test]
fn variation_deltas_in_value_records_and_anchors() {
    // Single positioning: x advance 20 with a variation index (0, 0): +10 at axis 0 = 1.
    let device = T::new().u16(0).u16(0).u16(0x8000).done();
    let s1 = T::new().u16(1).off(coverage(&[g('a')])).u16(0x44).i16(20).off(device).done();
    let gdef_table = gdef(&[(1, 26, 1), (40, 41, 3)], &[], &[], Some(store(&[10])));
    let data = gpos_font(&[(b"kern", &[0])], &[lookup(1, vec![s1])], gdef_table);
    assert_eq!(positions(&data, "a", &[])[0].1, 520.0);
    assert_eq!(positions(&data, "a", &[16384])[0].1, 530.0);
    assert_eq!(positions(&data, "a", &[8192])[0].1, 525.0);
    // Pair format 1: device offsets in a pair value record are from its pair set.
    let device = T::new().u16(0).u16(0).u16(0x8000).done();
    let pair_set = T::new().u16(1).u16(g('v')).i16(-80).off(device).done();
    let p1 = T::new().u16(1).off(coverage(&[g('a')])).u16(0x44).u16(0).u16(1).off(pair_set).done();
    let gdef_table = gdef(&[(1, 26, 1), (40, 41, 3)], &[], &[], Some(store(&[-20])));
    let data = gpos_font(&[(b"kern", &[0])], &[lookup(2, vec![p1])], gdef_table);
    assert_eq!(positions(&data, "av", &[])[0].1, 420.0);
    assert_eq!(positions(&data, "av", &[16384])[0].1, 400.0);
}

#[test]
fn kern_table_fallback() {
    // kern version 0, one format 0 subtable: (a, v) -50, split between the two glyphs.
    let sub = T::new().u16(0).u16(14 + 6).u16(0x0001).u16(1).u16(6).u16(0).u16(0).u16(g('a')).u16(g('v')).i16(-50).done();
    let kern = T::new().u16(0).u16(1).done().into_iter().chain(sub).collect::<Vec<_>>();
    let data = Fixture { kern: Some(kern.clone()), ..Fixture::default() }.build();
    assert_eq!(positions(&data, "av", &[]), [(g('a'), 475.0, 0.0, 0.0), (g('v'), 475.0, -25.0, 0.0)]);
    assert_eq!(shape_with(&data, "av", &[Feature::new(Tag(*b"kern"), 0)], &[])[0].x_advance, 500.0);
    // A GPOS with a 'kern' feature for the script replaces it.
    let empty_pair = T::new().u16(1).off(coverage(&[g('a')])).u16(0x4).u16(0).u16(0).done();
    let data = Fixture { kern: Some(kern), gpos: Some(layout(&[(b"kern", &[0])], &[lookup(2, vec![empty_pair])], None)), ..Fixture::default() }.build();
    assert_eq!(positions(&data, "av", &[])[0].1, 500.0);
}

#[test]
fn characters_mirroring_and_variation_selectors() {
    let data = Fixture::default().build();
    let font = Font::parse(&data, 0).unwrap();
    // Right to left: mirrored parentheses, glyphs reversed into visual order.
    let rtl = ShapeOptions { direction: Some(Direction::RightToLeft), ..ShapeOptions::default() };
    let out = shape(&font, &[], "(ab)", &rtl);
    assert_eq!(out.iter().map(|x| (x.glyph, x.cluster)).collect::<Vec<_>>(), [(42, 3), (g('b'), 2), (g('a'), 1), (43, 0)]);
    // A supported variation sequence picks its glyph; an unsupported one is dropped.
    assert_eq!(glyphs(&data, "a\u{FE01}b\u{FE01}", &[]), [45, g('b')]);
    // Unmapped characters give .notdef with their cluster.
    let out = shape_with(&data, "a€", &[], &[]);
    assert_eq!(out.iter().map(|x| (x.glyph, x.cluster)).collect::<Vec<_>>(), [(g('a'), 0), (0, 1)]);
    // Without GDEF, marks come from the characters: zero advance.
    assert_eq!(positions(&data, "a\u{301}", &[])[1].1, 0.0);
}

#[test]
fn normalization_against_the_font() {
    let data = Fixture::default().build();
    // Composes when the font has the composite, decomposes when it lacks the character.
    assert_eq!(glyphs(&data, "e\u{301}", &[]), [46]);
    assert_eq!(glyphs(&data, "\u{E0}", &[]), [g('a'), GRAVE]);
    // Pair by pair: the font has no è, and the grave left over blocks the acute (same class);
    // with the acute first, é forms and the grave stays.
    assert_eq!(glyphs(&data, "e\u{300}\u{301}", &[]), [g('e'), GRAVE, ACUTE]);
    assert_eq!(glyphs(&data, "e\u{301}\u{300}", &[]), [46, GRAVE]);
    let out = shape_with(&data, "xe\u{301}y", &[], &[]);
    assert_eq!(out.iter().map(|x| (x.glyph, x.cluster)).collect::<Vec<_>>(), [(g('x'), 0), (46, 1), (g('y'), 4)]);
}

#[test]
fn plans_shape_runs_alike() {
    let data = ffi_ligatures(0);
    let font = Font::parse(&data, 0).unwrap();
    let options = ShapeOptions { script: Some(Tag(*b"latn")), ..ShapeOptions::default() };
    let plan = ShapePlan::new(&font, &[], &options);
    for text in ["fi", "office", "", "\u{301}"] {
        assert_eq!(plan.shape(text), shape(&font, &[], text, &options));
    }
}

/// Flips bytes of every layout table in turn: shaping must never panic.
#[test]
fn damaged_tables_never_panic() {
    let mark_array = T::new().u16(1).u16(0).off(anchor(150, 500)).done();
    let m2b = T::new().u16(1).off(coverage(&[ACUTE])).off(coverage(&[g('a')])).u16(1).off(mark_array).off(T::new().u16(1).off(anchor(1, 2)).done()).done();
    let ctx = T::new().u16(3).u16(1).off(coverage(&[g('a')])).u16(1).off(coverage(&[g('b')])).u16(0).u16(1).u16(0).u16(1).done();
    let gpos = layout(&[(b"mark", &[0]), (b"kern", &[1])], &[lookup(4, vec![m2b]), lookup(8, vec![ctx])], None);
    let base_gsub = {
        let ffi = T::new().u16(52).u16(3).u16s(&[g('f'), g('i')]).done();
        let set = T::new().u16(1).off(ffi).done();
        let lig = T::new().u16(1).off(coverage(&[g('f')])).u16(1).off(set).done();
        let seq = T::new().u16(2).u16s(&[g('x'), ACUTE]).done();
        let mult = T::new().u16(1).off(coverage(&[g('m')])).u16(1).off(seq).done();
        let f3 = T::new().u16(3).u16(2).u16(2).off(coverage(&[g('a')])).off(coverage(&[g('b')])).u16(1).u16(2).u16(0).u16(1).done();
        layout(&[(b"liga", &[0, 1]), (b"calt", &[2])], &[lookup(4, vec![lig]), lookup(2, vec![mult]), lookup(5, vec![f3])], None)
    };
    let gdef_table = default_gdef();
    let text = "affim\u{301}abab fi a\u{301}\u{300}";
    for which in 0..3 {
        let original = [&base_gsub, &gpos, &gdef_table][which].clone();
        for i in 0..original.len() {
            for v in [0x00u8, 0xFF, 0x01, 0x80] {
                let mut t = original.clone();
                t[i] = v;
                let mut f = Fixture { gsub: Some(base_gsub.clone()), gpos: Some(gpos.clone()), gdef: Some(gdef_table.clone()), ..Fixture::default() };
                match which {
                    0 => f.gsub = Some(t),
                    1 => f.gpos = Some(t),
                    _ => f.gdef = Some(t),
                }
                let data = f.build();
                let out = shape_with(&data, text, &[], &[]);
                assert!(out.len() <= 1024);
            }
        }
    }
}

#[test]
fn glyph_classes_that_contradict_the_characters_are_dropped() {
    // GDEF classes the glyph of '(' as a mark: classes then come from the characters, so '('
    // keeps its advance and the combining acute still has none.
    let font = |classes: &[(u16, u16, u16)]| {
        Fixture { gpos: Some(layout(&[], &[], None)), gdef: Some(gdef(classes, &[], &[], None)), ..Fixture::default() }.build()
    };
    let advances = |data: &[u8]| shape_with(data, "(a\u{301}", &[], &[]).iter().map(|x| x.x_advance).collect::<Vec<_>>();
    assert_eq!(advances(&font(&[(1, 26, 1), (40, 41, 3)])), [500.0, 500.0, 0.0]);
    assert_eq!(advances(&font(&[(1, 26, 1), (40, 42, 3)])), [500.0, 500.0, 0.0]);
}

/// Real fonts from the test media folder (`DOVO_TEST_MEDIA`).
mod media {
    use super::*;

    fn font_file(rel: &str) -> Option<Vec<u8>> {
        let root = std::env::var("DOVO_TEST_MEDIA").ok()?;
        let raw = std::fs::read(std::path::Path::new(&root).join("fonts").join(rel)).ok()?;
        crate::container::decode(&raw).ok().map(|d| d.into_owned())
    }

    fn names(font: &Font, out: &[ShapedGlyph]) -> Vec<String> {
        out.iter().map(|x| font.glyph_name(x.glyph).unwrap_or_else(|| x.glyph.to_string())).collect()
    }

    #[test]
    #[ignore]
    fn latin_ligatures_kerning_and_marks() {
        let Some(data) = font_file("google/NotoSans[wdth,wght].ttf") else { panic!("DOVO_TEST_MEDIA with fonts/google/NotoSans") };
        let font = Font::parse(&data, 0).unwrap();
        let opts = ShapeOptions::default();
        // Kerning: "AV" closer than the plain advances.
        let av = shape(&font, &[], "AV", &opts);
        let plain = font.advance(av[0].glyph, &[]).unwrap();
        assert!(av[0].x_advance < plain, "no kerning in AV");
        // A base and mark with a precomposed character show that character.
        let e = shape(&font, &[], "e\u{302}\u{301}", &opts);
        assert_eq!(e.len(), 1, "{:?}", names(&font, &e));
        // Without one, the combining acute lands above the base, near its centre.
        let q = shape(&font, &[], "q\u{301}", &opts);
        assert_eq!(q.len(), 2);
        assert!(q[1].y_offset >= 0.0 && q[1].x_offset < 0.0, "{q:?}");
        // Stacked marks: the second sits above the first.
        let v = shape(&font, &[], "q\u{302}\u{301}", &opts);
        assert_eq!(v.len(), 3, "{:?}", names(&font, &v));
        assert!(v[2].y_offset > v[1].y_offset, "{v:?}");
        // Variable instance: kerning varies with the weight.
        let bold = font.coords(&[(Tag(*b"wght"), 900.0)]);
        let av_bold = shape(&font, &bold, "AV", &opts);
        assert_ne!(av_bold[0].x_advance, av[0].x_advance);
    }

    #[test]
    #[ignore]
    fn shaping_time() {
        let Some(data) = font_file("google/NotoSans[wdth,wght].ttf") else { panic!("DOVO_TEST_MEDIA with fonts/google/NotoSans") };
        let font = Font::parse(&data, 0).unwrap();
        let unit = "The quick brown fox jumps over the lazy dog; officially, “AVA” waffles fly. ";
        let text: String = unit.chars().cycle().take(1000).collect();
        let options = ShapeOptions { script: Some(Tag(*b"latn")), ..ShapeOptions::default() };
        let plan = ShapePlan::new(&font, &[], &options);
        let n = 200;
        let t = std::time::Instant::now();
        for _ in 0..n {
            std::hint::black_box(plan.shape(&text));
        }
        let per_call = t.elapsed() / n;
        let t = std::time::Instant::now();
        for _ in 0..n {
            std::hint::black_box(ShapePlan::new(&font, &[], &options));
        }
        let per_plan = t.elapsed() / n;
        let t = std::time::Instant::now();
        for _ in 0..n {
            std::hint::black_box(shape(&font, &[], "Hello", &options));
        }
        let short = t.elapsed() / n;
        println!("1,000 characters: {per_call:?} per call; plan: {per_plan:?}; 5-character run with a new plan: {short:?}");
    }
}
