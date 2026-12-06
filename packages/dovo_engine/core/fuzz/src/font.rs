//! The font engine (`../font`).
//!
//! - `font_sfnt`, `font_woff2`: each input is a font file (TrueType, OpenType, a collection,
//!   WOFF or WOFF 2.0; the two targets differ in their seeds). Up to 4 faces are read: metrics,
//!   names, cmap lookups, and the outline, advance and side bearing of up to 256 glyphs,
//!   at the default instance and, for a variable face, at every axis's end. Every coordinate must
//!   be finite. The first glyphs are subset (TrueType: ids kept; CFF: subroutines kept); a subset
//!   that's written must read back with the same outlines, and its PDF width arrays and ToUnicode
//!   map must be built.
//! - `font_cff`: the first byte picks CFF or CFF2, the rest is a bare CFF font (PDF FontFile3):
//!   names, CIDs, codes and the outline and width of up to 256 glyphs, then a subset with options
//!   from the first byte that must read back.
//! - `font_type1`: each input is a Type 1 font (PFA, PFB or hex): every glyph's outline and width
//!   and the built-in encoding.
//! - `font_shape`: a big-endian 16-bit length, a font file of that length, an options byte
//!   (script, direction, up to three features) and UTF-8 text (up to 256 characters); every
//!   shaped glyph's cluster must be a character boundary of the text and every advance finite.
//! - `font_aat`: an options byte (as `font_shape`), a count of tables, that many tables (a kind
//!   byte picking `morx`, `kerx`, `kern`, `trak`, `ankr` or `feat`, a big-endian 16-bit length and
//!   the table) added to a small TrueType font with a `STAT` table, then UTF-8 text; shaped at
//!   12 points with the same checks as `font_shape`.
//! - `font_catalog`: a font catalog's text; one that reads must write back to text that reads to
//!   the same catalog, and every name in it is matched against it.

use dovo_base::outline::OutlineSink;
use dovo_font::catalog::Catalog;
use dovo_font::cff::Cff;
use dovo_font::font::Outlines;
use dovo_font::matching::{Request, parse_name};
use dovo_font::shape::{self, Direction, Feature, ShapeOptions};
use dovo_font::subset::{self, CmapChoice, Numbering, cff as cff_subset, pdf, truetype};
use dovo_font::type1::Type1;
use dovo_font::{Font, Tag, container, sfnt};

/// The font targets.
pub const FONT_TARGETS: &[&str] = &[
    "font_sfnt",
    "font_woff2",
    "font_cff",
    "font_type1",
    "font_shape",
    "font_aat",
    "font_catalog",
];

/// Glyphs drawn per face.
const GLYPHS: u16 = 256;
/// Glyphs subset per face.
const SUBSET: usize = 8;

/// Runs one input of font target `name`.
pub fn fuzz_font(name: &str, data: &[u8]) {
    match name {
        "font_sfnt" | "font_woff2" => fuzz_sfnt(data),
        "font_cff" => fuzz_cff(data),
        "font_type1" => fuzz_type1(data),
        "font_shape" => fuzz_shape(data),
        "font_aat" => fuzz_aat(data),
        "font_catalog" => fuzz_catalog(data),
        _ => panic!("unknown font target {name}"),
    }
}

/// Records a path, checking every coordinate is finite.
#[derive(Default, PartialEq, Debug)]
struct Path(Vec<f32>);

impl Path {
    fn push(&mut self, kind: f32, v: &[f32]) {
        assert!(v.iter().all(|x| x.is_finite()), "outline coordinate not finite: {v:?}");
        self.0.push(kind);
        self.0.extend_from_slice(v);
    }
}

impl OutlineSink for Path {
    fn move_to(&mut self, x: f32, y: f32) {
        self.push(0.0, &[x, y]);
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.push(1.0, &[x, y]);
    }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        self.push(2.0, &[x1, y1, x, y]);
    }
    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        self.push(3.0, &[x1, y1, x2, y2, x, y]);
    }
    fn close(&mut self) {
        self.0.push(4.0);
    }
}

fn fuzz_sfnt(data: &[u8]) {
    let Ok(decoded) = container::decode(data) else { return };
    assert!(decoded.len() <= container::MAX_DECODED);
    let faces = sfnt::font_count(&decoded).unwrap_or(0).min(4);
    for i in 0..faces {
        if let Ok(font) = Font::parse(&decoded, i) {
            check_face(&font);
        }
    }
}

fn check_face(font: &Font) {
    let n = font.num_glyphs();
    let _ = font.metrics(&[]);
    let _ = font.names().records().len();
    for id in [1, 2, 4, 6, 16, 17] {
        let _ = font.name(id);
    }
    for c in (' '..='~').chain(['é', 'Ω', 'Ж', 'ﬁ', '€', '\u{F041}', '😀']) {
        let _ = font.glyph(c);
    }
    let mut instances: Vec<Vec<i16>> = vec![Vec::new()];
    for a in font.axes().iter().take(4) {
        instances.push(font.coords(&[(a.tag, a.min)]));
        instances.push(font.coords(&[(a.tag, a.max)]));
    }
    let all: Vec<(Tag, f32)> = font.axes().iter().map(|a| (a.tag, a.max)).collect();
    if !all.is_empty() {
        instances.push(font.coords(&all));
    }
    for coords in &instances {
        let _ = font.metrics(coords);
        for g in 0..n.min(GLYPHS) {
            let mut p = Path::default();
            let _ = font.outline(g, coords, &mut p);
            if let Ok(a) = font.advance(g, coords) {
                assert!(a.is_finite());
            }
            let _ = font.vertical_advance(g, coords);
        }
    }
    for g in 0..n.min(GLYPHS) {
        let _ = font.side_bearing(g);
        let _ = font.glyph_name(g);
    }
    check_subset(font);
}

fn check_subset(font: &Font) {
    let glyphs: Vec<u16> = (0..font.num_glyphs().min(SUBSET as u16)).collect();
    let (written, cff_font) = match font.outlines() {
        Outlines::Glyf(_) => (truetype::subset(font, &glyphs, &[], Numbering::Keep, &CmapChoice::Unicode), false),
        Outlines::Cff(c) => {
            let widths = |g: u16| font.advance(g, &[]).unwrap_or(0.0);
            let options = cff_subset::Options { numbering: Numbering::Keep, ..Default::default() };
            (cff_subset::subset(c, &glyphs, &[], &widths, &options), true)
        }
        Outlines::None => return,
    };
    let Ok(bytes) = written else { return };
    let draw_original = |g: u16| {
        let mut p = Path::default();
        font.outline(g, &[], &mut p).ok().map(|_| p)
    };
    if cff_font {
        let sub = Cff::parse(&bytes).expect("a CFF subset reads back");
        for &g in &glyphs {
            if let Some(a) = draw_original(g) {
                let mut b = Path::default();
                sub.outline(g, &[], &mut b).expect("a subset glyph draws");
                assert_eq!(a, b, "subset glyph {g} differs");
            }
        }
    } else {
        let sub = Font::parse(&bytes, 0).expect("a TrueType subset reads back");
        for &g in &glyphs {
            if let Some(a) = draw_original(g) {
                let mut b = Path::default();
                sub.outline(g, &[], &mut b).expect("a subset glyph draws");
                assert_eq!(a, b, "subset glyph {g} differs");
            }
        }
    }
    let upem = font.units_per_em();
    let widths: Vec<(u32, f32)> = glyphs.iter().filter_map(|&g| Some((g as u32, pdf::to_glyph_space(font.advance(g, &[]).ok()?, upem)))).collect();
    let runs = pdf::cid_widths(&widths, 1000.0);
    let _ = pdf::write_w(&runs);
    let map = subset::glyph_to_unicode(font);
    let pairs: std::collections::BTreeMap<u32, String> = glyphs.iter().filter_map(|g| Some((*g as u32, map.get(g)?.to_string()))).collect();
    let _ = pdf::to_unicode_cmap(&pairs, 2);
}

fn fuzz_cff(data: &[u8]) {
    let Some((&first, body)) = data.split_first() else { return };
    let parsed = if first & 1 == 0 { Cff::parse(body) } else { Cff::parse_cff2(body) };
    let Ok(cff) = parsed else { return };
    let n = cff.num_glyphs();
    let _ = cff.font_bbox();
    let _ = cff.name;
    for code in 0..=255u8 {
        let _ = cff.glyph_for_code(code);
    }
    let coords: &[i16] = if cff.cff2 { &[8192] } else { &[] };
    for g in 0..n.min(GLYPHS) {
        let _ = cff.glyph_name(g);
        let _ = cff.cid(g);
        let mut p = Path::default();
        let _ = cff.outline(g, &[], &mut p);
        let mut p = Path::default();
        let _ = cff.outline(g, coords, &mut p);
        let _ = cff.width(g);
    }
    let glyphs: Vec<u16> = (0..n.min(SUBSET as u16)).collect();
    let options = cff_subset::Options {
        numbering: if first & 2 == 0 { Numbering::Keep } else { Numbering::Compact },
        flatten: first & 4 != 0,
        cid: first & 8 != 0,
        name: None,
    };
    let widths = |g: u16| cff.width(g).unwrap_or(0.0);
    if let Ok(bytes) = cff_subset::subset(&cff, &glyphs, &[], &widths, &options) {
        let sub = Cff::parse(&bytes).expect("a CFF subset reads back");
        for g in 0..sub.num_glyphs().min(GLYPHS) {
            let mut p = Path::default();
            let _ = sub.outline(g, &[], &mut p);
        }
    }
}

fn fuzz_type1(data: &[u8]) {
    let Ok(t1) = Type1::parse(data) else { return };
    for code in 0..=255u8 {
        let _ = t1.glyph_for_code(code);
    }
    for g in 0..t1.num_glyphs().min(GLYPHS) {
        let _ = t1.glyph_name(g);
        let mut p = Path::default();
        let _ = t1.outline(g, &mut p);
        if let Ok(w) = t1.width(g) {
            assert!(w.is_finite());
        }
    }
}

/// Feature tags the shaping target can turn on or off.
const FEATURES: [&[u8; 4]; 8] = [b"liga", b"kern", b"smcp", b"dlig", b"salt", b"onum", b"frac", b"ss01"];
/// Scripts the shaping target can ask for, one per shaping model (index 0: from the text).
const SCRIPTS: [&[u8; 4]; 8] = [b"DFLT", b"latn", b"arab", b"hebr", b"thai", b"dev2", b"bng2", b"tml2"];

fn fuzz_shape(data: &[u8]) {
    if data.len() < 3 {
        return;
    }
    let len = u16::from_be_bytes([data[0], data[1]]) as usize;
    let Some(font_data) = data.get(2..2 + len) else { return };
    let rest = &data[2 + len..];
    let Some((&opts, text)) = rest.split_first() else { return };
    let Ok(decoded) = container::decode(font_data) else { return };
    let Ok(font) = Font::parse(&decoded, 0) else { return };
    shape_checked(&font, opts, text);
}

/// Tables `font_aat` inputs add, by kind byte (modulo their count).
const AAT_TABLES: [&[u8; 4]; 6] = [b"morx", b"kerx", b"kern", b"trak", b"ankr", b"feat"];

fn fuzz_aat(data: &[u8]) {
    static BASE: std::sync::OnceLock<Vec<([u8; 4], Vec<u8>)>> = std::sync::OnceLock::new();
    let base = BASE.get_or_init(|| tables(&truetype_font(false)));
    let [opts, count, rest @ ..] = data else { return };
    let mut rest = rest;
    let mut added: Vec<([u8; 4], &[u8])> = Vec::new();
    for _ in 0..*count % 8 {
        let [kind, hi, lo, after @ ..] = rest else { return };
        let len = u16::from_be_bytes([*hi, *lo]) as usize;
        let Some(table) = after.get(..len) else { return };
        let tag = *AAT_TABLES[*kind as usize % AAT_TABLES.len()];
        added.retain(|t| t.0 != tag);
        added.push((tag, table));
        rest = &after[len..];
    }
    let stat = [0u8, 1, 0, 2, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 0];
    let mut refs: Vec<(Tag, &[u8])> = base.iter().filter(|t| !added.iter().any(|a| a.0 == t.0)).map(|(t, d)| (Tag(*t), d.as_slice())).collect();
    refs.extend(added.iter().map(|(t, d)| (Tag(*t), *d)));
    refs.push((Tag(*b"STAT"), &stat));
    let file = sfnt::write(sfnt::TRUETYPE, &refs);
    let Ok(font) = Font::parse(&file, 0) else { return };
    shape_checked(&font, *opts, rest);
}

/// Shapes `text` (UTF-8, up to 256 characters) with the options `opts` encodes, at the default
/// instance and at the first axis's end: every cluster must be a character boundary and every
/// advance and offset finite.
fn shape_checked(font: &Font, opts: u8, text: &[u8]) {
    let text: String = String::from_utf8_lossy(text).chars().take(256).collect();
    let script = match (opts & 7) as usize {
        0 => None,
        i => Some(Tag(*SCRIPTS[i.min(SCRIPTS.len() - 1)])),
    };
    let direction = match (opts >> 3) & 3 {
        1 => Some(Direction::LeftToRight),
        2 => Some(Direction::RightToLeft),
        _ => None,
    };
    let features: Vec<Feature> = (0..((opts >> 5) as usize).min(3))
        .map(|i| {
            let b = text.as_bytes().get(i).copied().unwrap_or(0) as usize;
            let mut f = Feature::new(Tag(*FEATURES[b % FEATURES.len()]), (b >> 3) as u32 & 3);
            f.start = b % (text.len() + 1);
            f
        })
        .collect();
    let options = ShapeOptions { script, language: None, direction, features: &features, point_size: Some(12.0) };
    let coords = font.axes().first().map(|a| font.coords(&[(a.tag, a.max)])).unwrap_or_default();
    for c in [&[][..], &coords[..]] {
        for g in shape::shape(font, c, &text, &options) {
            assert!(text.is_char_boundary(g.cluster as usize), "cluster {} inside a character", g.cluster);
            assert!(g.x_advance.is_finite() && g.y_advance.is_finite() && g.x_offset.is_finite() && g.y_offset.is_finite());
        }
    }
}

fn fuzz_catalog(data: &[u8]) {
    let text = String::from_utf8_lossy(data);
    let Ok(catalog) = Catalog::parse(&text) else { return };
    let again = Catalog::parse(&catalog.write()).expect("a written catalog reads back");
    assert_eq!(again, catalog);
    for e in catalog.entries.iter().take(64) {
        let _ = parse_name(&e.postscript_name);
        let m = catalog.best(&Request::new(&e.postscript_name)).expect("a match in a catalog with entries");
        assert!(m.axes.iter().all(|a| a.1.is_finite()));
        let _ = e.store_path();
    }
}

// Synthesized seeds -------------------------------------------------------------------------

/// Our own small fonts for the font targets: (target, input).
pub fn synth_seeds() -> Vec<(&'static str, Vec<u8>)> {
    let ttf = truetype_font(false);
    let var = truetype_font(true);
    let mut out = vec![
        ("font_sfnt", ttf.clone()),
        ("font_sfnt", var.clone()),
        ("font_sfnt", woff1(&ttf)),
        ("font_sfnt", collection(&[&ttf, &var])),
        ("font_woff2", woff2(&ttf)),
        ("font_woff2", woff2(&var)),
        ("font_cff", [&[0u8][..], &bare_cff()].concat()),
        ("font_cff", [&[6u8][..], &bare_cff()].concat()),
        ("font_type1", type1_pfa()),
        ("font_type1", type1_pfb()),
        ("font_catalog", include_bytes!("../../font/data/google_fonts.catalog").to_vec()),
    ];
    let shaped = [
        (&ttf, "ABC AB BA", 0u8),
        (&var, "ABBA CAB", 0x29),
        (&ttf, "AÉB Ωβ", 0x41),
        // The other models, on glyphs the font lacks: joining, marks, syllables, reordering.
        (&ttf, "مرحبا بالعالم ـلا", 0x12),
        (&ttf, "שָׁלוֹם", 0x13),
        (&ttf, "กำ ป่า ลำ", 0x04),
        (&ttf, "कि र्क क्षि ि", 0x05),
        (&ttf, "কি র্ক কো", 0x06),
        (&ttf, "கொ ஸ்ரீ கை", 0x07),
    ];
    for (font, text, opts) in shaped {
        let mut input = (font.len() as u16).to_be_bytes().to_vec();
        input.extend_from_slice(font);
        input.push(opts);
        input.extend_from_slice(text.as_bytes());
        out.push(("font_shape", input));
    }
    for (opts, tables) in aat_seed_tables() {
        let mut input = vec![opts, tables.len() as u8];
        for (kind, table) in tables {
            input.push(kind);
            input.extend_from_slice(&(table.len() as u16).to_be_bytes());
            input.extend_from_slice(&table);
        }
        input.extend_from_slice("ABCAB BA CBA".as_bytes());
        out.push(("font_aat", input));
    }
    out
}

/// Big-endian 16-bit values.
fn words(v: &[u16]) -> Vec<u8> {
    v.iter().flat_map(|x| x.to_be_bytes()).collect()
}

/// AAT lookup format 8: values for `first` onwards.
fn aat_lookup(first: u16, values: &[u16]) -> Vec<u8> {
    words(&[&[8, first, values.len() as u16][..], values].concat())
}

/// An extended state table over glyphs A (class 4), B (5) and C (6), from rows of entry indices
/// and entries of 16-bit fields, followed by `parts`: each gets a 32-bit offset after the header,
/// or-ed with its high bits.
fn aat_states(rows: &[[u16; 7]], entries: &[&[u16]], parts: &[(u32, Vec<u8>)]) -> Vec<u8> {
    let classes = aat_lookup(1, &[4, 5, 6]);
    let rows: Vec<u8> = rows.iter().flat_map(|r| words(r)).collect();
    let entries: Vec<u8> = entries.iter().flat_map(|e| words(e)).collect();
    let mut at = 16 + 4 * parts.len();
    let mut out = Vec::new();
    be32(&mut out, 7);
    let pieces: Vec<&[u8]> = [&classes[..], &rows, &entries].into_iter().chain(parts.iter().map(|p| &p.1[..])).collect();
    for (k, piece) in pieces.iter().enumerate() {
        be32(&mut out, at as u32 | if k >= 3 { parts[k - 3].0 } else { 0 });
        at += piece.len();
    }
    pieces.iter().for_each(|p| out.extend_from_slice(p));
    out
}

/// The AAT tables of the `font_aat` seeds, by options byte: kind (index in `AAT_TABLES`) and
/// table. Glyphs: A 1, B 2, C 3.
fn aat_seed_tables() -> Vec<(u8, Vec<(u8, Vec<u8>)>)> {
    // Machines: A starts (state 1), B in state 1 acts; kerning machines run on B then A (GSUB
    // ligates A B first).
    let rows = [[0, 0, 0, 0, 1, 0, 0], [0, 0, 0, 0, 1, 2, 0]];
    let rows_ba = [[0, 0, 0, 0, 0, 1, 0], [0, 0, 0, 0, 2, 1, 0]];
    let morx = |subtables: Vec<(u32, Vec<u8>)>| {
        let mut body = Vec::new();
        for (kind, sub) in &subtables {
            be32(&mut body, 12 + sub.len() as u32);
            be32(&mut body, *kind);
            be32(&mut body, 1);
            body.extend_from_slice(sub);
        }
        let mut t = words(&[2, 0]);
        for v in [1, 1, 16 + body.len() as u32, 0, subtables.len() as u32] {
            be32(&mut t, v);
        }
        t.extend(body);
        t
    };
    let rearrangement = aat_states(&rows, &[&[0, 0], &[1, 0x8000], &[0, 0x2000 | 3]], &[]);
    let contextual = {
        let mut subs = Vec::new();
        be32(&mut subs, 4);
        subs.extend(aat_lookup(2, &[3]));
        aat_states(&rows, &[&[0, 0, 0xFFFF, 0xFFFF], &[1, 0x8000, 0xFFFF, 0xFFFF], &[0, 0, 0xFFFF, 0]], &[(0, subs)])
    };
    // A B → C: the components' values (A 1, B 0) index the ligature list.
    let ligature = {
        let mut actions = Vec::new();
        be32(&mut actions, 0);
        be32(&mut actions, 0x8000_0000);
        aat_states(&rows, &[&[0, 0, 0], &[1, 0x8000, 0], &[0, 0xA000, 0]], &[(0, actions), (0, words(&[0, 1, 0, 0])), (0, words(&[0, 3]))])
    };
    let insertion = aat_states(&rows, &[&[0, 0, 0xFFFF, 0xFFFF], &[1, 0x8000 | (1 << 5), 0, 0xFFFF], &[0, 0x0800 | 2, 0xFFFF, 0]], &[(0, words(&[3, 3]))]);
    let noncontextual = aat_lookup(1, &[2, 1]);
    let kerx = |coverage: u32, body: Vec<u8>| {
        let mut t = words(&[2, 0]);
        be32(&mut t, 1);
        be32(&mut t, 12 + body.len() as u32);
        be32(&mut t, coverage);
        be32(&mut t, 0);
        t.extend(body);
        t
    };
    let mut pairs = Vec::new();
    for v in [2u32, 6, 0, 0] {
        be32(&mut pairs, v);
    }
    pairs.extend(words(&[1, 2, (-80i16) as u16, 2, 1, 40]));
    let kerx1 = aat_states(&rows_ba, &[&[0, 0, 0xFFFF], &[1, 0x8000, 0xFFFF], &[0, 0x8000, 0]], &[(0, words(&[(-50i16) as u16, 20, 0xFFFF]))]);
    let classes2 = {
        let (l, r) = (aat_lookup(1, &[0, 2]), aat_lookup(1, &[0, 4]));
        let head = 12 + 16;
        let mut t = Vec::new();
        for v in [3u32, head, head + l.len() as u32, head + (l.len() + r.len()) as u32] {
            be32(&mut t, v);
        }
        t.extend(l);
        t.extend(r);
        t.extend(words(&[0, (-30i16) as u16, 0, 0, 15, 0]));
        t
    };
    let anchors = aat_states(&rows_ba, &[&[0, 0, 0xFFFF], &[1, 0x8000, 0xFFFF], &[0, 0, 0]], &[(2 << 30, words(&[200, 600, 10, 20]))]);
    let anchor_points = aat_states(&rows_ba, &[&[0, 0, 0xFFFF], &[1, 0x8000, 0xFFFF], &[0, 0, 0]], &[(1 << 30, words(&[0, 1]))]);
    // ankr: glyph B has two anchors, A one.
    let ankr = {
        let lookup = aat_lookup(1, &[0, 8]);
        let mut t = words(&[0, 0]);
        be32(&mut t, 12);
        be32(&mut t, 12 + lookup.len() as u32);
        t.extend(lookup);
        let mut anchors = Vec::new();
        be32(&mut anchors, 1);
        anchors.extend(words(&[100, 500]));
        be32(&mut anchors, 2);
        anchors.extend(words(&[50, 300, 150, 400]));
        t.extend(anchors);
        t
    };
    let table6 = {
        let (rows, cols) = (aat_lookup(1, &[0, 2]), aat_lookup(1, &[0, 1]));
        let head = 12 + 24;
        let mut t = Vec::new();
        be32(&mut t, 0);
        t.extend(words(&[2, 2]));
        for v in [head, head + rows.len() as u32, head + (rows.len() + cols.len()) as u32, 0] {
            be32(&mut t, v);
        }
        t.extend(rows);
        t.extend(cols);
        t.extend(words(&[0, (-25i16) as u16, 10, 0]));
        t
    };
    // Apple `kern` 1.0, one subtable.
    let kern = |format: u8, body: Vec<u8>| {
        let mut t = Vec::new();
        be32(&mut t, 0x0001_0000);
        be32(&mut t, 1);
        be32(&mut t, 8 + body.len() as u32);
        t.extend([0, format, 0, 0]);
        t.extend(body);
        t
    };
    let kern0 = [words(&[1, 6, 0, 0]), words(&[1, 2, (-60i16) as u16])].concat();
    let kern1 = {
        // Classes A..C as 4, 5, 6; values list at the end (an odd value ends it).
        let classes = [words(&[1, 3]), vec![4, 5, 6, 0]].concat();
        let rows: Vec<u8> = vec![0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 1, 0];
        let (class_at, rows_at) = (10u16, 10 + classes.len() as u16);
        let entries_at = rows_at + rows.len() as u16;
        let values_at = entries_at + 12;
        let entries = words(&[rows_at, 0, rows_at + 7, 0x8000, rows_at, 0x8000 | values_at]);
        [words(&[7, class_at, rows_at, entries_at, values_at]), classes, rows, entries, words(&[(-41i16) as u16, 0])].concat()
    };
    let kern2 = {
        // Old class tables: left classes are row offsets, right classes column offsets, both
        // from the subtable's start.
        let left = words(&[1, 2, 14 + 10 + 8, 14 + 10 + 8]);
        let right = words(&[1, 2, 0, 2]);
        [words(&[4, 8 + 8, 8 + 8 + left.len() as u16, 8 + 8]), left, right, words(&[(-20i16) as u16, 30])].concat()
    };
    // Format 3: B (left class 1) before A (right class 1) takes the second value.
    let kern3 = [words(&[4]), vec![2, 2, 2, 0], words(&[0, (-35i16) as u16]), vec![0, 0, 1, 0], vec![0, 1, 0, 0], vec![0, 0, 0, 1]].concat();
    let trak = {
        let mut t = Vec::new();
        be32(&mut t, 0x0001_0000);
        t.extend(words(&[0, 12, 0, 0, 1, 2]));
        be32(&mut t, 28);
        be32(&mut t, 0);
        t.extend(words(&[256, 36]));
        be32(&mut t, 9 << 16);
        be32(&mut t, 18 << 16);
        t.extend(words(&[10, (-10i16) as u16]));
        t
    };
    // feat: ligatures (type 1), settings 2 and 3.
    let feat = {
        let mut t = Vec::new();
        be32(&mut t, 0x0001_0000);
        t.extend(words(&[1, 0, 0, 0, 1, 2, 0, 24, 0, 256, 2, 257, 3, 258]));
        t
    };
    vec![
        (0, vec![(0, morx(vec![(0, rearrangement), (4, noncontextual)]))]),
        (0x08, vec![(0, morx(vec![(1, contextual), (2, ligature.clone())])), (5, feat)]),
        (0x31, vec![(0, morx(vec![(5, insertion), (2, ligature)])), (3, trak)]),
        (0x10, vec![(1, kerx(0, pairs.clone())), (1, kerx(0x4000_0000, pairs))]),
        (0, vec![(1, kerx(1, kerx1)), (2, kern(0, kern0))]),
        (0, vec![(1, kerx(2, classes2))]),
        (0, vec![(1, kerx(4, anchors))]),
        (0, vec![(1, kerx(4, anchor_points)), (4, ankr)]),
        (0, vec![(1, kerx(6, table6))]),
        (0x10, vec![(2, kern(1, kern1))]),
        (0, vec![(2, kern(2, kern2))]),
        (0, vec![(2, kern(3, kern3))]),
    ]
}

fn be16(v: &mut Vec<u8>, x: u16) {
    v.extend_from_slice(&x.to_be_bytes());
}

fn be32(v: &mut Vec<u8>, x: u32) {
    v.extend_from_slice(&x.to_be_bytes());
}

/// A TrueType font with .notdef, A (a simple glyph with curves), B (A scaled and moved) and C
/// (A and B, B through a 2×2 transform), a format 4 cmap, kerning, a ligature A B → C in GSUB
/// and, when `variable`, a weight axis moving every point of A.
fn truetype_font(variable: bool) -> Vec<u8> {
    let mut glyf = Vec::new();
    let mut loca = vec![0u32];
    // A: one contour, on- and off-curve points.
    let a: &[(i16, i16, bool)] = &[(50, 0, true), (250, 700, false), (450, 0, true), (350, 0, true), (250, 400, false), (150, 0, true)];
    let mut g = Vec::new();
    be16(&mut g, 1);
    for v in [50i16, 0, 450, 700] {
        be16(&mut g, v as u16);
    }
    be16(&mut g, a.len() as u16 - 1);
    be16(&mut g, 0);
    for p in a {
        g.push(p.2 as u8);
    }
    let (mut px, mut py) = (0i16, 0i16);
    for p in a {
        be16(&mut g, (p.0 - px) as u16);
        px = p.0;
    }
    for p in a {
        be16(&mut g, (p.1 - py) as u16);
        py = p.1;
    }
    let glyph = |glyf: &mut Vec<u8>, loca: &mut Vec<u32>, g: &[u8]| {
        glyf.extend_from_slice(g);
        while !glyf.len().is_multiple_of(4) {
            glyf.push(0);
        }
        loca.push(glyf.len() as u32);
    };
    glyph(&mut glyf, &mut loca, &[]);
    glyph(&mut glyf, &mut loca, &g);
    // B: A at half size, moved (words, x/y offsets, uniform scale).
    let mut b = Vec::new();
    for v in [-1i16, 75, 0, 275, 350] {
        be16(&mut b, v as u16);
    }
    for v in [0x0001 | 0x0002 | 0x0008, 1, 50, 0, 0x2000] {
        be16(&mut b, v);
    }
    glyph(&mut glyf, &mut loca, &b);
    // C: A, then B through a 2×2 (slanted), placed by matching B's point 0 to A's point 2.
    let mut c = Vec::new();
    for v in [-1i16, 50, 0, 900, 700] {
        be16(&mut c, v as u16);
    }
    for v in [0x0020 | 0x0002, 1] {
        be16(&mut c, v);
    }
    c.extend_from_slice(&[0, 0]);
    for v in [0x0080u16, 2] {
        be16(&mut c, v);
    }
    c.extend_from_slice(&[2, 0]);
    for v in [0x4000u16, 0, 0x0800, 0x4000] {
        be16(&mut c, v);
    }
    glyph(&mut glyf, &mut loca, &c);

    let mut loca_t = Vec::new();
    for o in &loca {
        be32(&mut loca_t, *o);
    }
    let mut head = Vec::new();
    be32(&mut head, 0x0001_0000);
    be32(&mut head, 0x0001_0000);
    be32(&mut head, 0);
    be32(&mut head, 0x5F0F_3CF5);
    be16(&mut head, 0x000B);
    be16(&mut head, 1000);
    head.extend_from_slice(&[0; 16]);
    for v in [0i16, -200, 900, 800] {
        be16(&mut head, v as u16);
    }
    for v in [0u16, 8, 2, 1, 0] {
        be16(&mut head, v);
    }
    let mut hhea = Vec::new();
    be32(&mut hhea, 0x0001_0000);
    for v in [800i16, -200, 0, 900, 0, 0, 900, 1, 0, 0, 0, 0, 0, 0, 0] {
        be16(&mut hhea, v as u16);
    }
    be16(&mut hhea, 4);
    let mut maxp = Vec::new();
    be32(&mut maxp, 0x0001_0000);
    be16(&mut maxp, 4);
    for v in [6u16, 1, 12, 2, 1, 0, 0, 0, 0, 0, 0, 2, 2] {
        be16(&mut maxp, v);
    }
    let mut hmtx = Vec::new();
    for (adv, lsb) in [(500u16, 0i16), (500, 50), (400, 75), (900, 50)] {
        be16(&mut hmtx, adv);
        be16(&mut hmtx, lsb as u16);
    }
    // cmap: format 4 for A, B, C.
    let mut cmap = Vec::new();
    for v in [0u16, 1, 3, 1] {
        be16(&mut cmap, v);
    }
    be32(&mut cmap, 12);
    for v in [4u16, 32, 0, 4, 4, 1, 0, b'C' as u16, 0xFFFF, 0, b'A' as u16, 0xFFFF, (1i16 - b'A' as i16) as u16, 1, 0, 0] {
        be16(&mut cmap, v);
    }
    let mut post = Vec::new();
    be32(&mut post, 0x0003_0000);
    post.extend_from_slice(&[0; 28]);
    let mut name = Vec::new();
    let ps = b"DovoSeed-Regular";
    for v in [0u16, 1, 18, 3, 1, 0x409, 6, ps.len() as u16 * 2, 0] {
        be16(&mut name, v);
    }
    for &ch in ps {
        be16(&mut name, ch as u16);
    }
    // kern: format 0, one pair A B.
    let mut kern = Vec::new();
    for v in [0u16, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, (-80i16) as u16] {
        be16(&mut kern, v);
    }
    // GSUB: latn/DFLT, liga, a ligature A B → C.
    let mut gsub = Vec::new();
    for v in [1u16, 0, 10, 30, 44] {
        be16(&mut gsub, v);
    }
    // ScriptList at 10: 1 script, latn, script table at 8 (from the list), default LangSys at 4.
    gsub.extend_from_slice(&[0, 1]);
    gsub.extend_from_slice(b"latn");
    for v in [8u16, 4, 0, 0, 0xFFFF, 1, 0] {
        be16(&mut gsub, v);
    }
    // FeatureList at 30: liga → lookup 0.
    gsub.extend_from_slice(&[0, 1]);
    gsub.extend_from_slice(b"liga");
    for v in [8u16, 0, 1, 0] {
        be16(&mut gsub, v);
    }
    // LookupList at 44: one lookup (type 4) with one subtable.
    for v in [1u16, 4, 4, 0, 1, 8] {
        be16(&mut gsub, v);
    }
    // Ligature substitution: coverage A, one ligature set, B → C.
    for v in [1u16, 8, 1, 14, 1, 1, 1, 1, 4, 3, 2, 2] {
        be16(&mut gsub, v);
    }
    let mut tables: Vec<(Tag, Vec<u8>)> = vec![
        (Tag(*b"GSUB"), gsub),
        (Tag(*b"cmap"), cmap),
        (Tag(*b"glyf"), glyf),
        (Tag(*b"head"), head),
        (Tag(*b"hhea"), hhea),
        (Tag(*b"hmtx"), hmtx),
        (Tag(*b"kern"), kern),
        (Tag(*b"loca"), loca_t),
        (Tag(*b"maxp"), maxp),
        (Tag(*b"name"), name),
        (Tag(*b"post"), post),
    ];
    if variable {
        // fvar: wght 100..400..900, no named instances.
        let mut fvar = Vec::new();
        for v in [1u16, 0, 16, 2, 1, 20, 0, 8] {
            be16(&mut fvar, v);
        }
        fvar.extend_from_slice(b"wght");
        for v in [100u32 << 16, 400 << 16, 900 << 16] {
            be32(&mut fvar, v);
        }
        be16(&mut fvar, 0);
        be16(&mut fvar, 256);
        // gvar: at the axis's end every point of A (and its phantoms) moves, x by 40 and y by
        // 20 (the phantoms not at all).
        let mut data = Vec::new();
        for v in [1u16, 10, 23, 0x8000 | 0x2000, 0x4000] {
            be16(&mut data, v);
        }
        data.push(0); // every point
        for d in [40u8, 20] {
            data.push(0x09); // ten byte deltas
            data.extend_from_slice(&[d; 6]);
            data.extend_from_slice(&[0; 4]);
        }
        data.push(0); // even length
        let mut gvar = Vec::new();
        for v in [1u16, 0, 1, 0] {
            be16(&mut gvar, v);
        }
        be32(&mut gvar, 30);
        be16(&mut gvar, 4);
        be16(&mut gvar, 0);
        be32(&mut gvar, 30);
        for o in [0usize, 0, data.len(), data.len(), data.len()] {
            be16(&mut gvar, (o / 2) as u16);
        }
        gvar.extend_from_slice(&data);
        tables.push((Tag(*b"fvar"), fvar));
        tables.push((Tag(*b"gvar"), gvar));
        tables.sort_by_key(|t| t.0.0);
    }
    let refs: Vec<(Tag, &[u8])> = tables.iter().map(|(t, d)| (*t, d.as_slice())).collect();
    sfnt::write(sfnt::TRUETYPE, &refs)
}

/// The sfnt's tables: (tag, data).
fn tables(font: &[u8]) -> Vec<([u8; 4], Vec<u8>)> {
    let n = u16::from_be_bytes([font[4], font[5]]) as usize;
    (0..n)
        .map(|i| {
            let e = &font[12 + i * 16..28 + i * 16];
            let off = u32::from_be_bytes([e[8], e[9], e[10], e[11]]) as usize;
            let len = u32::from_be_bytes([e[12], e[13], e[14], e[15]]) as usize;
            ([e[0], e[1], e[2], e[3]], font[off..off + len].to_vec())
        })
        .collect()
}

/// The font as WOFF 1.0, tables zlib-compressed where that's smaller.
fn woff1(font: &[u8]) -> Vec<u8> {
    let t = tables(font);
    let mut dir = Vec::new();
    let mut body = Vec::new();
    let start = 44 + t.len() * 20;
    for (tag, data) in &t {
        let z = dovo_base::compress::deflate::deflate_zlib(data, 6);
        let stored = if z.len() < data.len() { &z } else { data };
        dir.extend_from_slice(tag);
        be32(&mut dir, (start + body.len()) as u32);
        be32(&mut dir, stored.len() as u32);
        be32(&mut dir, data.len() as u32);
        be32(&mut dir, sfnt::checksum(data));
        body.extend_from_slice(stored);
        while body.len() % 4 != 0 {
            body.push(0);
        }
    }
    let mut out = b"wOFF".to_vec();
    out.extend_from_slice(&font[0..4]);
    be32(&mut out, (start + body.len()) as u32);
    be16(&mut out, t.len() as u16);
    be16(&mut out, 0);
    be32(&mut out, font.len() as u32);
    be16(&mut out, 1);
    be16(&mut out, 0);
    out.extend_from_slice(&[0; 20]);
    out.extend_from_slice(&dir);
    out.extend_from_slice(&body);
    out
}

/// A Brotli stream of `data` in one uncompressed meta-block (at most 64 KB).
fn brotli_stored(data: &[u8]) -> Vec<u8> {
    assert!(!data.is_empty() && data.len() <= 1 << 16);
    // Bits, least significant first: window 16 (0), not last (0), 4 nibbles (00), the length
    // less one (16 bits), uncompressed (1); then the bytes; then a last, empty meta-block (11).
    let m = (data.len() - 1) as u32;
    let bits: u32 = (m << 4) | (1 << 20);
    let mut out = vec![bits as u8, (bits >> 8) as u8, (bits >> 16) as u8];
    out.extend_from_slice(data);
    out.push(0b11);
    out
}

/// The font as WOFF 2.0, every table untransformed (glyf and loca with transform 3).
fn woff2(font: &[u8]) -> Vec<u8> {
    let mut t = tables(font);
    // loca follows glyf.
    if let (Some(g), Some(l)) = (t.iter().position(|x| &x.0 == b"glyf"), t.iter().position(|x| &x.0 == b"loca")) {
        let loca = t.remove(l);
        t.insert(if l < g { g } else { g + 1 }, loca);
    }
    let mut dir = Vec::new();
    let mut stream = Vec::new();
    for (tag, data) in &t {
        let known = [b"glyf", b"loca"].iter().position(|k| *k == tag).map(|i| (if i == 0 { 10u8 } else { 11 }) | 0xC0);
        match known {
            Some(code) => dir.push(code),
            None => {
                dir.push(63);
                dir.extend_from_slice(tag);
            }
        }
        // UIntBase128.
        let mut v = data.len() as u32;
        let mut bytes = vec![(v & 0x7F) as u8];
        v >>= 7;
        while v > 0 {
            bytes.push((v & 0x7F) as u8 | 0x80);
            v >>= 7;
        }
        bytes.reverse();
        dir.extend_from_slice(&bytes);
        stream.extend_from_slice(data);
    }
    let compressed = brotli_stored(&stream);
    let mut out = b"wOF2".to_vec();
    out.extend_from_slice(&font[0..4]);
    let total = 48 + dir.len() + compressed.len();
    be32(&mut out, total.div_ceil(4) as u32 * 4);
    be16(&mut out, t.len() as u16);
    be16(&mut out, 0);
    be32(&mut out, font.len() as u32);
    be32(&mut out, compressed.len() as u32);
    be16(&mut out, 1);
    be16(&mut out, 0);
    out.extend_from_slice(&[0; 20]);
    out.extend_from_slice(&dir);
    out.extend_from_slice(&compressed);
    while !out.len().is_multiple_of(4) {
        out.push(0);
    }
    out
}

/// Two fonts in one collection (tables not shared).
fn collection(fonts: &[&[u8]]) -> Vec<u8> {
    let mut out = b"ttcf".to_vec();
    be32(&mut out, 0x0001_0000);
    be32(&mut out, fonts.len() as u32);
    let mut offset = 12 + 4 * fonts.len();
    let mut bodies = Vec::new();
    for f in fonts {
        be32(&mut out, offset as u32);
        // Table offsets inside each font move by where the font now starts.
        let mut f = f.to_vec();
        let n = u16::from_be_bytes([f[4], f[5]]) as usize;
        for i in 0..n {
            let at = 12 + i * 16 + 8;
            let o = u32::from_be_bytes([f[at], f[at + 1], f[at + 2], f[at + 3]]) + offset as u32;
            f[at..at + 4].copy_from_slice(&o.to_be_bytes());
        }
        offset += f.len();
        bodies.extend_from_slice(&f);
    }
    out.extend_from_slice(&bodies);
    out
}

/// A CFF operand as the 5-byte integer form.
fn cff_int(v: i32) -> Vec<u8> {
    let mut out = vec![29];
    out.extend_from_slice(&v.to_be_bytes());
    out
}

fn cff_index(items: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    be16(&mut out, items.len() as u16);
    if items.is_empty() {
        return out;
    }
    out.push(4);
    let mut o = 1u32;
    be32(&mut out, o);
    for i in items {
        o += i.len() as u32;
        be32(&mut out, o);
    }
    for i in items {
        out.extend_from_slice(i);
    }
    out
}

/// A name-keyed bare CFF font: .notdef, A (lines and a curve), B (stem hints, a hint mask and
/// a local subroutine) and C (A with B as an accent, endchar's seac form).
fn bare_cff() -> Vec<u8> {
    // Type 2 numbers v + 139 for -107..107.
    let n = |v: i32| -> u8 { (v + 139) as u8 };
    let notdef = vec![n(0), 14];
    let a = vec![n(50), n(10), n(10), 21, n(100), 6, n(0), n(50), n(-50), n(50), n(-50), n(0), 8, 14];
    let b = vec![n(0), n(20), n(0), n(20), 18, 19, 0xC0, n(-107), 10, 14];
    let subr = vec![n(10), n(10), 21, n(80), n(80), 5, 11];
    let c = vec![n(0), n(100), n(65), n(66), 14];
    let header = [1u8, 0, 4, 4];
    let name = cff_index(&[b"DovoSeed"]);
    let strings = cff_index(&[b"DovoSeed-Regular"]);
    let gsubrs = cff_index(&[]);
    let chars = cff_index(&[&notdef, &a, &b, &c]);
    let local = cff_index(&[&subr]);
    // Private DICT: defaultWidthX, nominalWidthX, Subrs (right after it).
    let mut private = Vec::new();
    for (v, op) in [(0, 20u8), (500, 21), (18, 19)] {
        private.extend(cff_int(v));
        private.push(op);
    }
    // Top DICT: charset, CharStrings, Private (5-byte operands, so its size is fixed).
    let top_index_len = 2 + 1 + 8 + 23;
    let charset_at = header.len() + name.len() + top_index_len + strings.len() + gsubrs.len();
    let mut charset = vec![0u8];
    for sid in [34u16, 35, 36] {
        be16(&mut charset, sid);
    }
    let chars_at = charset_at + charset.len();
    let private_at = chars_at + chars.len();
    let mut top = Vec::new();
    top.extend(cff_int(charset_at as i32));
    top.push(15);
    top.extend(cff_int(chars_at as i32));
    top.push(17);
    top.extend(cff_int(private.len() as i32));
    top.extend(cff_int(private_at as i32));
    top.push(18);
    let top_index = cff_index(&[&top]);
    assert_eq!(top_index.len(), top_index_len);
    let mut out = header.to_vec();
    for part in [name, top_index, strings, gsubrs, charset, chars, private, local] {
        out.extend(part);
    }
    out
}

/// Type 1 eexec / charstring encryption.
fn encrypt(data: &[u8], mut r: u16) -> Vec<u8> {
    data.iter()
        .map(|&p| {
            let c = p ^ (r >> 8) as u8;
            r = (c as u16).wrapping_add(r).wrapping_mul(52845).wrapping_add(22719);
            c
        })
        .collect()
}

/// Type 1 charstring numbers (-1131..1131).
fn t1(ops: &[i32]) -> Vec<u8> {
    let mut out = Vec::new();
    for &v in ops {
        match v {
            -107..=107 => out.push((v + 139) as u8),
            108..=1131 => out.extend([((v - 108) / 256 + 247) as u8, ((v - 108) % 256) as u8]),
            _ => out.extend([((-v - 108) / 256 + 251) as u8, ((-v - 108) % 256) as u8]),
        }
    }
    out
}

/// A Type 1 font's clear and encrypted parts: .notdef, A (hsbw, lines, a curve, closepath) and
/// Aacute (seac of A and acute).
fn type1_parts() -> (Vec<u8>, Vec<u8>) {
    let clear = b"%!PS-AdobeFont-1.0: DovoSeed 001.000\n11 dict begin\n/FontName /DovoSeed def\n/FontType 1 def\n\
/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/FontBBox {0 -200 900 800} readonly def\n\
/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 65 /A put\ndup 193 /Aacute put\nreadonly def\n\
currentdict end\ncurrentfile eexec\n"
        .to_vec();
    // Commands: hsbw 13, rlineto 5, rrcurveto 8, closepath 9, endchar 14, seac 12 6.
    let cs = |body: Vec<u8>| encrypt(&[vec![0u8; 4], body].concat(), 4330);
    let ops = |v: &[i32], op: &[u8]| [t1(v), op.to_vec()].concat();
    let notdef = cs([ops(&[0, 500], &[13]), vec![14]].concat());
    let a = cs([ops(&[50, 500], &[13]), ops(&[0, 0], &[21]), ops(&[0, 100], &[5]), ops(&[50, 50, 50, -50, 0, -100], &[8]), vec![9, 14]].concat());
    let acute = cs([ops(&[0, 300], &[13]), ops(&[50, 500], &[21]), ops(&[100, 0], &[5]), ops(&[0, 50], &[5]), vec![9, 14]].concat());
    let aacute = cs([ops(&[0, 500], &[13]), ops(&[0, 100, 200, 65, 194], &[12, 6])].concat());
    let mut private = b"dup /Private 8 dict dup begin\n/RD{string currentfile exch readstring pop}executeonly def\n\
/ND{noaccess def}executeonly def\n/NP{noaccess put}executeonly def\n/lenIV 4 def\n/Subrs 0 array\n\
2 index /CharStrings 4 dict dup begin\n"
        .to_vec();
    for (name, s) in [("/.notdef", &notdef), ("/A", &a), ("/acute", &acute), ("/Aacute", &aacute)] {
        private.extend_from_slice(format!("{name} {} RD ", s.len()).as_bytes());
        private.extend_from_slice(s);
        private.extend_from_slice(b" ND\n");
    }
    private.extend_from_slice(b"end\nend\nreadonly put\nnoaccess put\ndup /FontName get exch definefont pop\nmark currentfile closefile\n");
    let encrypted = encrypt(&[vec![0u8; 4], private].concat(), 55665);
    (clear, encrypted)
}

fn type1_pfa() -> Vec<u8> {
    let (mut out, enc) = type1_parts();
    for line in enc.chunks(32) {
        for b in line {
            out.extend_from_slice(format!("{b:02x}").as_bytes());
        }
        out.push(b'\n');
    }
    out.extend_from_slice(&[b'0'; 64]);
    out.extend_from_slice(b"\ncleartomark\n");
    out
}

fn type1_pfb() -> Vec<u8> {
    let (clear, enc) = type1_parts();
    let trailer = [&[b'0'; 512][..], b"cleartomark\n"].concat();
    let mut out = Vec::new();
    for (kind, seg) in [(1u8, &clear), (2, &enc), (1, &trailer)] {
        out.extend_from_slice(&[0x80, kind]);
        out.extend_from_slice(&(seg.len() as u32).to_le_bytes());
        out.extend_from_slice(seg);
    }
    out.extend_from_slice(&[0x80, 3]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn synthesized_seeds_read() {
        let ttf = truetype_font(false);
        let font = Font::parse(&ttf, 0).expect("the TrueType seed");
        assert_eq!(font.glyph('C'), Some(3));
        let mut p = Path::default();
        font.outline(3, &[], &mut p).expect("the composite");
        let var = truetype_font(true);
        let vf = Font::parse(&var, 0).expect("the variable seed");
        assert!(vf.is_variable());
        let (mut a, mut b) = (Path::default(), Path::default());
        vf.outline(1, &[], &mut a).unwrap();
        vf.outline(1, &vf.coords(&[(Tag(*b"wght"), 900.0)]), &mut b).unwrap();
        assert_ne!(a, b, "the axis moves A");
        for f in [woff1(&ttf), woff2(&ttf), woff2(&var), collection(&[&ttf, &var])] {
            let d = container::decode(&f).expect("a container seed");
            Font::parse(&d, 0).expect("its first face");
        }
        let cff = bare_cff();
        let c = Cff::parse(&cff).expect("the CFF seed");
        for g in 0..c.num_glyphs() {
            let mut p = Path::default();
            c.outline(g, &[], &mut p).expect("a CFF glyph");
        }
        for t in [type1_pfa(), type1_pfb()] {
            let t = Type1::parse(&t).expect("the Type 1 seed");
            for g in 0..t.num_glyphs() {
                let mut p = Path::default();
                t.outline(g, &mut p).expect("a Type 1 glyph");
            }
        }
        let shaped = shape::shape(&font, &[], "AB", &ShapeOptions::default());
        assert_eq!(shaped.iter().map(|g| g.glyph).collect::<Vec<_>>(), [3], "the ligature");
        for (target, input) in synth_seeds() {
            fuzz_font(target, &input);
        }
    }

    #[test]
    fn aat_seeds_change_the_shaping() {
        let base = tables(&truetype_font(false));
        let shaped = |extra: &[([u8; 4], Vec<u8>)]| {
            let mut refs: Vec<(Tag, &[u8])> = base.iter().filter(|t| !extra.iter().any(|e| e.0 == t.0)).map(|(t, d)| (Tag(*t), d.as_slice())).collect();
            refs.extend(extra.iter().map(|(t, d)| (Tag(*t), d.as_slice())));
            let stat = [0u8; 20];
            refs.push((Tag(*b"STAT"), &stat));
            let file = sfnt::write(sfnt::TRUETYPE, &refs);
            let font = Font::parse(&file, 0).unwrap();
            let options = ShapeOptions { point_size: Some(12.0), ..ShapeOptions::default() };
            shape::shape(&font, &[], "ABCAB BA CBA", &options)
        };
        let plain = shaped(&[]);
        let idle: Vec<usize> = aat_seed_tables()
            .into_iter()
            .enumerate()
            .filter(|(_, (_, tables))| {
                let extra: Vec<([u8; 4], Vec<u8>)> = tables.iter().map(|(kind, t)| (*AAT_TABLES[*kind as usize], t.clone())).collect();
                shaped(&extra) == plain
            })
            .map(|(k, _)| k)
            .collect();
        assert!(idle.is_empty(), "seeds that change nothing: {idle:?}");
    }

    #[test]
    fn checked_in_seeds_run() {
        let seeds = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("seeds");
        for name in FONT_TARGETS {
            let Ok(dir) = std::fs::read_dir(seeds.join(name)) else { continue };
            for file in dir {
                fuzz_font(name, &std::fs::read(file.unwrap().path()).unwrap());
            }
        }
    }
}
