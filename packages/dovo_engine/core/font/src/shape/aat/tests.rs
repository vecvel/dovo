//! AAT shaping on hand-built tables: every `morx` subtable type, the `kerx` and `kern` formats,
//! tracking, mark placement from glyph extents, and damaged tables.

use super::super::tests::{ACUTE, Fixture, NUM_GLYPHS, T, g, layout, lookup, shape_with, single2};
use super::super::{Feature, ShapeOptions, shape};
use crate::font::Font;
use crate::parse::Tag;

/// AAT lookup format 8: values for `first` onwards.
fn lookup8(first: u16, values: &[u16]) -> Vec<u8> {
    T::new().u16(8).u16(first).u16(values.len() as u16).u16s(values).done()
}

/// Class lookup for (glyph, class) pairs over the glyphs from the smallest to the largest named
/// (the others in between are out of bounds, class 1).
fn classes(map: &[(u16, u16)]) -> Vec<u8> {
    let first = map.iter().map(|m| m.0).min().unwrap();
    let last = map.iter().map(|m| m.0).max().unwrap();
    let values: Vec<u16> = (first..=last).map(|gl| map.iter().find(|m| m.0 == gl).map_or(1, |m| m.1)).collect();
    lookup8(first, &values)
}

/// An extended state table with its subtable fields after the header: each (high bits, part)
/// becomes a 32-bit offset to the part, or-ed with the high bits.
fn stx(n_classes: u32, class_map: &[(u16, u16)], states: &[&[u16]], entries: &[&[u16]], parts: Vec<(u32, Vec<u8>)>) -> Vec<u8> {
    let head = 16 + 4 * parts.len();
    let class_table = classes(class_map);
    let state_array: Vec<u8> = states.iter().flat_map(|s| s.iter().flat_map(|v| v.to_be_bytes())).collect();
    let entry_table: Vec<u8> = entries.iter().flat_map(|e| e.iter().flat_map(|v| v.to_be_bytes())).collect();
    let mut at = head;
    let mut offsets = Vec::new();
    for len in [class_table.len(), state_array.len(), entry_table.len()].into_iter().chain(parts.iter().map(|p| p.1.len())) {
        offsets.push(at as u32);
        at += len;
    }
    let mut t = T::new().u32(n_classes);
    for (k, &o) in offsets.iter().enumerate() {
        t = t.u32(o | if k >= 3 { parts[k - 3].0 } else { 0 });
    }
    let mut out = t.done();
    for part in [class_table, state_array, entry_table].into_iter().chain(parts.into_iter().map(|p| p.1)) {
        out.extend(part);
    }
    out
}

/// A `morx` with one chain: its default flags, feature entries (type, setting, enable,
/// disable) and (type, flags, body) subtables.
fn morx_chain(default_flags: u32, features: &[(u16, u16, u32, u32)], subtables: Vec<(u32, u32, Vec<u8>)>) -> Vec<u8> {
    let mut body = features.iter().fold(T::new(), |t, f| t.u16(f.0).u16(f.1).u32(f.2).u32(f.3)).done();
    for (kind, flags, sub) in &subtables {
        body.extend(T::new().u32(12 + sub.len() as u32).u32(*kind).u32(*flags).done());
        body.extend(sub);
    }
    let head = T::new().u16(2).u16(0).u32(1).u32(default_flags).u32(16 + body.len() as u32).u32(features.len() as u32).u32(subtables.len() as u32);
    let mut t = head.done();
    t.extend(body);
    t
}

/// A `morx` with one chain whose subtables all run.
fn morx(subtables: Vec<(u32, Vec<u8>)>) -> Vec<u8> {
    morx_chain(1, &[], subtables.into_iter().map(|(k, b)| (k, 1, b)).collect())
}

/// A `kerx` (version 2) of (coverage, tuple count, body) subtables.
fn kerx(subtables: Vec<(u32, Vec<u8>)>) -> Vec<u8> {
    let mut t = T::new().u16(2).u16(0).u32(subtables.len() as u32).done();
    for (coverage, sub) in subtables {
        t.extend(T::new().u32(12 + sub.len() as u32).u32(coverage).u32(0).done());
        t.extend(sub);
    }
    t
}

fn font(extra: Vec<(&[u8; 4], Vec<u8>)>) -> Vec<u8> {
    Fixture { extra: extra.into_iter().map(|(t, d)| (*t, d)).collect(), ..Fixture::default() }.build()
}

fn run(data: &[u8], text: &str) -> Vec<(u16, u32, f32, f32, f32)> {
    shape_with(data, text, &[], &[]).iter().map(|x| (x.glyph, x.cluster, x.x_advance, x.x_offset, x.y_offset)).collect()
}

fn ids(data: &[u8], text: &str) -> Vec<u16> {
    run(data, text).iter().map(|x| x.0).collect()
}

#[test]
fn noncontextual_substitution_and_feature_flags() {
    let data = font(vec![(b"morx", morx(vec![(4, lookup8(g('a'), &[g('z')]))]))]);
    assert_eq!(ids(&data, "ab"), [g('z'), g('b')]);
    // A font with `morx` never runs GSUB.
    let gsub = layout(&[(b"ccmp", &[0])], &[lookup(1, vec![single2(&[g('b')], &[g('y')])])], None);
    let f = Fixture { gsub: Some(gsub), extra: vec![(*b"morx", morx(vec![(4, lookup8(g('a'), &[g('z')]))]))], ..Fixture::default() };
    assert_eq!(ids(&f.build(), "ab"), [g('z'), g('b')]);
}

#[test]
fn rearrangement() {
    // a marks the first glyph, b the last and swaps them (Ax => xA).
    let st = stx(6, &[(g('a'), 4), (g('b'), 5)], &[&[0, 0, 0, 0, 1, 0], &[0, 0, 0, 0, 1, 2]], &[&[0, 0], &[1, 0x8000], &[0, 0x2000 | 1]], vec![]);
    let data = font(vec![(b"morx", morx(vec![(0, st)]))]);
    let out = run(&data, "abc");
    assert_eq!(out.iter().map(|x| (x.0, x.1)).collect::<Vec<_>>(), [(g('b'), 0), (g('a'), 0), (g('c'), 2)]);
}

#[test]
fn contextual_substitution() {
    // After an a (marked), a b turns the a into y and itself into z.
    let subs = {
        let (l0, l1) = (lookup8(g('a'), &[g('y')]), lookup8(g('b'), &[g('z')]));
        let mut t = T::new().u32(8).u32(8 + l0.len() as u32).done();
        t.extend(l0);
        t.extend(l1);
        t
    };
    let st = stx(
        6,
        &[(g('a'), 4), (g('b'), 5)],
        &[&[0, 0, 0, 0, 1, 0], &[0, 0, 0, 0, 1, 2]],
        &[&[0, 0, 0xFFFF, 0xFFFF], &[1, 0x8000, 0xFFFF, 0xFFFF], &[0, 0, 0, 1]],
        vec![(0, subs)],
    );
    let data = font(vec![(b"morx", morx(vec![(1, st)]))]);
    assert_eq!(ids(&data, "abb"), [g('y'), g('z'), g('b')]);
    assert_eq!(ids(&data, "ba"), [g('b'), g('a')]);
}

fn fi_ligature() -> Vec<u8> {
    // f then i: the components' values (f 1, i 0) sum to ligature 1, z.
    let actions = T::new().u32(0).u32(0x8000_0000).done();
    let mut components = vec![0u16; 27];
    components[g('f') as usize] = 1;
    let components = T::new().u16s(&components).done();
    let ligatures = T::new().u16s(&[0, g('z')]).done();
    stx(
        6,
        &[(g('f'), 4), (g('i'), 5)],
        &[&[0, 0, 0, 0, 1, 0], &[0, 0, 0, 0, 1, 2]],
        &[&[0, 0, 0], &[1, 0x8000, 0], &[0, 0x8000 | 0x2000, 0]],
        vec![(0, actions), (0, components), (0, ligatures)],
    )
}

#[test]
fn ligatures_delete_their_components() {
    let data = font(vec![(b"morx", morx(vec![(2, fi_ligature())]))]);
    let out = run(&data, "fix");
    assert_eq!(out.iter().map(|x| (x.0, x.1)).collect::<Vec<_>>(), [(g('z'), 0), (g('x'), 2)]);
    assert_eq!(ids(&data, "if"), [g('i'), g('f')]);
}

#[test]
fn insertion() {
    // After every a, insert z; before every b, insert y y.
    let st = stx(
        6,
        &[(g('a'), 4), (g('b'), 5)],
        &[&[0, 0, 0, 0, 1, 2]],
        &[&[0, 0, 0xFFFF, 0xFFFF], &[0, 1 << 5, 0, 0xFFFF], &[0, (2 << 5) | 0x0800, 1, 0xFFFF]],
        vec![(0, T::new().u16s(&[g('z'), g('y'), g('y')]).done())],
    );
    let data = font(vec![(b"morx", morx(vec![(5, st)]))]);
    let out = run(&data, "ab");
    assert_eq!(out.iter().map(|x| (x.0, x.1)).collect::<Vec<_>>(), [(g('a'), 0), (g('z'), 0), (g('y'), 1), (g('y'), 1), (g('b'), 1)]);
}

#[test]
fn chains_honour_feature_flags() {
    // The ligature subtable runs under flag 2, on by default; 'liga' off (ligatures type 1,
    // setting 3) clears it.
    let m = morx_chain(3, &[(1, 2, 2, !0), (1, 3, 0, !2)], vec![(2, 2, fi_ligature())]);
    // `feat`: type 1 (ligatures), non-exclusive, settings 2 and 3.
    let feat = T::new().u32(0x0001_0000).u16(1).u16(0).u32(0).u16(1).u16(2).u32(24).u16(0).i16(256).u16(2).i16(257).u16(3).i16(258).done();
    let data = font(vec![(b"morx", m), (b"feat", feat)]);
    assert_eq!(ids(&data, "fi"), [g('z')]);
    let f = Font::parse(&data, 0).unwrap();
    let off = [Feature::new(Tag(*b"liga"), 0)];
    let out = shape(&f, &[], "fi", &ShapeOptions { script: Some(Tag(*b"latn")), features: &off, ..ShapeOptions::default() });
    assert_eq!(out.iter().map(|x| x.glyph).collect::<Vec<_>>(), [g('f'), g('i')]);
}

fn pairs_body(extended: bool) -> Vec<u8> {
    let t = if extended { T::new().u32(1).u32(6).u32(0).u32(0) } else { T::new().u16(1).u16(6).u16(0).u16(0) };
    t.u16(g('a')).u16(g('v')).i16(-50).done()
}

#[test]
fn kerx_pairs_split_between_glyphs() {
    let data = font(vec![(b"kerx", kerx(vec![(0, pairs_body(true))]))]);
    assert_eq!(run(&data, "av"), [(g('a'), 0, 475.0, 0.0, 0.0), (g('v'), 1, 475.0, -25.0, 0.0)]);
    // Marks between the two glyphs don't stop the pair.
    let out = run(&data, "a\u{301}v");
    assert_eq!((out[0].2, out[2].2), (475.0, 475.0));
    // 'kern' off: nothing.
    let font = Font::parse(&data, 0).unwrap();
    let off = [Feature::new(Tag(*b"kern"), 0)];
    let out = shape(&font, &[], "av", &ShapeOptions { script: Some(Tag(*b"latn")), features: &off, ..ShapeOptions::default() });
    assert_eq!(out[0].x_advance, 500.0);
}

#[test]
fn kerx_cross_stream_shifts_and_resets() {
    // (a, v) +100 across the line, then (v, x) resets it.
    let body = T::new().u32(2).u32(6).u32(0).u32(0).u16(g('a')).u16(g('v')).i16(100).u16(g('v')).u16(g('x')).i16(-0x8000).done();
    let data = font(vec![(b"kerx", kerx(vec![(0x4000_0000, body)]))]);
    let out = run(&data, "avb");
    assert_eq!(out.iter().map(|x| x.4).collect::<Vec<_>>(), [0.0, 100.0, 100.0]);
    let out = run(&data, "avx");
    assert_eq!(out.iter().map(|x| x.4).collect::<Vec<_>>(), [0.0, 100.0, 0.0]);
}

#[test]
fn kerx_class_formats() {
    // Format 2: left class a at byte 0, right class v at byte 2: the second value. Offsets
    // count from the subtable's start (its 12-byte header).
    let (l, r) = (lookup8(g('a'), &[0]), lookup8(g('v'), &[2]));
    let array = T::new().i16(0).i16(-50).done();
    let head = 12 + 16;
    let mut body = T::new().u32(4).u32(head).u32(head + l.len() as u32).u32(head + (l.len() + r.len()) as u32).done();
    body.extend(&l);
    body.extend(&r);
    body.extend(&array);
    let data = font(vec![(b"kerx", kerx(vec![(2, body)]))]);
    assert_eq!(run(&data, "av")[0].2, 475.0);
    assert_eq!(run(&data, "va")[0].2, 500.0);
    // Format 6: row a 0 + column v 1: the second value.
    let (rows, cols) = (lookup8(g('a'), &[0]), lookup8(g('v'), &[1]));
    let head = 12 + 24;
    let mut body = T::new().u32(0).u16(1).u16(2).u32(head).u32(head + rows.len() as u32).u32(head + (rows.len() + cols.len()) as u32).u32(0).done();
    body.extend(&rows);
    body.extend(&cols);
    body.extend(&array);
    let data = font(vec![(b"kerx", kerx(vec![(6, body)]))]);
    assert_eq!(run(&data, "av")[0].2, 475.0);
}

#[test]
fn kerx_state_machines() {
    // Format 1: push a, then at v push it and kern it by -50 (the list ends with -1).
    let values = T::new().i16(-50).i16(-1).done();
    let st = stx(6, &[(g('a'), 4), (g('v'), 5)], &[&[0, 0, 0, 0, 1, 0], &[0, 0, 0, 0, 1, 2]], &[&[0, 0, 0xFFFF], &[1, 0x8000, 0xFFFF], &[0, 0x8000, 0]], vec![(0, values)]);
    let data = font(vec![(b"kerx", kerx(vec![(1, st)]))]);
    assert_eq!(run(&data, "av"), [(g('a'), 0, 500.0, 0.0, 0.0), (g('v'), 1, 450.0, -50.0, 0.0)]);
    // Format 4, coordinates: the acute (marked a, then acute) attaches with the acute's point
    // (10, 20) on the a's (200, 600).
    let coords = T::new().i16(200).i16(600).i16(10).i16(20).done();
    let st = stx(6, &[(g('a'), 4), (ACUTE, 5)], &[&[0, 0, 0, 0, 1, 0], &[0, 0, 0, 0, 1, 2]], &[&[0, 0, 0xFFFF], &[1, 0x8000, 0xFFFF], &[0, 0, 0]], vec![(2 << 30, coords)]);
    let data = font(vec![(b"kerx", kerx(vec![(4, st)]))]);
    let out = run(&data, "a\u{301}");
    assert_eq!((out[1].3, out[1].4), (190.0 - 500.0, 580.0));
}

/// An Apple `kern` (version 1.0) with one subtable of `format`.
fn apple_kern(format: u8, body: Vec<u8>) -> Vec<u8> {
    let mut t = T::new().u32(0x0001_0000).u32(1).u32(8 + body.len() as u32).done();
    t.extend([0, format]);
    t.extend([0, 0]);
    t.extend(body);
    t
}

#[test]
fn apple_kern_formats() {
    let data = font(vec![(b"kern", apple_kern(0, pairs_body(false)))]);
    assert_eq!(run(&data, "av")[0].2, 475.0);
    // Format 1: classes a 4, v 5; at v, the value list (offset in the flags) kerns v by -50
    // (the odd low bit ends the list).
    let n_classes = 6u16;
    let class_table = T::new().u16(g('a')).u16(g('v') - g('a') + 1).done();
    let mut class_bytes = vec![1u8; (g('v') - g('a') + 1) as usize];
    class_bytes[0] = 4;
    class_bytes[(g('v') - g('a')) as usize] = 5;
    let head = 10usize;
    let class_at = head;
    let class_len = class_table.len() + class_bytes.len();
    let states_at = class_at + class_len;
    let states: Vec<u8> = vec![0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 2];
    let entries_at = states_at + states.len();
    let values_at = entries_at + 3 * 4;
    let state = |k: u16| states_at as u16 + k * n_classes;
    let entries = T::new().u16(state(0)).u16(0).u16(state(1)).u16(0x8000).u16(state(0)).u16(0x8000 | values_at as u16).done();
    let mut body = T::new().u16(n_classes).u16(class_at as u16).u16(states_at as u16).u16(entries_at as u16).u16(values_at as u16).done();
    body.extend(class_table);
    body.extend(class_bytes);
    body.extend(states);
    body.extend(entries);
    // The list must be as long as the stack is deep, even past its end.
    body.extend(T::new().i16(-49).i16(0).done());
    let data = font(vec![(b"kern", apple_kern(1, body))]);
    assert_eq!(run(&data, "av"), [(g('a'), 0, 500.0, 0.0, 0.0), (g('v'), 1, 450.0, -50.0, 0.0)]);
    // Format 3: values 0 and -50, two left and two right classes (a and v in class 1), and
    // the index of class pair (1, 1) is value 1.
    let mut body = T::new().u16(NUM_GLYPHS).done();
    body.extend([2, 2, 2, 0]);
    body.extend(T::new().i16(0).i16(-50).done());
    let class = |gl: u16| (0..NUM_GLYPHS).map(move |x| (x == gl) as u8);
    body.extend(class(g('a')));
    body.extend(class(g('v')));
    body.extend([0, 0, 0, 1]);
    let data = font(vec![(b"kern", apple_kern(3, body))]);
    assert_eq!(run(&data, "av")[0].2, 475.0);
    assert_eq!(run(&data, "va")[0].2, 500.0);
}

#[test]
fn tracking_needs_a_size_and_stat() {
    // One normal track: 10 at 12 pt, 30 at 24 pt.
    let mut trak = T::new().u32(0x0001_0000).u16(0).u16(12).u16(0).u16(0).done();
    trak.extend(T::new().u16(1).u16(2).u32(12 + 16).u32(0).u16(256).u16(12 + 16 + 8).done());
    trak.extend(T::new().u32(12 << 16).u32(24 << 16).i16(10).i16(30).done());
    let data = font(vec![(b"trak", trak.clone()), (b"STAT", vec![0; 20])]);
    let f = Font::parse(&data, 0).unwrap();
    let sized = |size| shape(&f, &[], "ab", &ShapeOptions { script: Some(Tag(*b"latn")), point_size: size, ..ShapeOptions::default() });
    assert_eq!(sized(Some(18.0)).iter().map(|x| x.x_advance).collect::<Vec<_>>(), [520.0, 520.0]);
    assert_eq!(sized(Some(6.0))[0].x_advance, 510.0);
    assert_eq!(sized(None)[0].x_advance, 500.0);
    let data = font(vec![(b"trak", trak)]);
    let f = Font::parse(&data, 0).unwrap();
    let out = shape(&f, &[], "ab", &ShapeOptions { script: Some(Tag(*b"latn")), point_size: Some(18.0), ..ShapeOptions::default() });
    assert_eq!(out[0].x_advance, 500.0);
}

#[test]
fn marks_placed_from_glyph_extents() {
    // glyf headers: a (50, 0)-(450, 500), acute (0, 600)-(200, 700); the rest empty.
    let mut glyf = Vec::new();
    let mut loca = Vec::new();
    for gl in 0..=NUM_GLYPHS {
        loca.extend(((glyf.len() / 2) as u16).to_be_bytes());
        let b = match gl {
            gl if gl == g('a') => Some([50, 0, 450, 500]),
            ACUTE => Some([0, 600, 200, 700]),
            _ => None,
        };
        if let Some(b) = b {
            glyf.extend(T::new().i16(1).i16(b[0]).i16(b[1]).i16(b[2]).i16(b[3]).u16(0).u16(0).u16(0x0100).done());
        }
    }
    let data = font(vec![(b"glyf", glyf), (b"loca", loca)]);
    // Centred over the a, 1/16 em above it, less half the overlap; shifted back over the a.
    assert_eq!(run(&data, "a\u{301}")[1], (ACUTE, 1, 0.0, 150.0 - 500.0, -19.0));
}

#[test]
fn damaged_aat_tables_never_panic() {
    let good = [
        (b"morx", morx(vec![(2, fi_ligature())])),
        (b"kerx", kerx(vec![(0, pairs_body(true))])),
        (b"kern", apple_kern(0, pairs_body(false))),
    ];
    for (tag, table) in good {
        for cut in 0..table.len() {
            let data = font(vec![(tag, table[..cut].to_vec())]);
            run(&data, "fiav\u{301}");
        }
        for at in 0..table.len() {
            let mut t = table.clone();
            t[at] ^= 0xFF;
            let data = font(vec![(tag, t)]);
            run(&data, "fiav\u{301}");
        }
    }
}
