//! Checks the font engine against a reference dump (`tool/font/coretext_oracle.swift`, CoreText
//! on the Mac) and measures parsing.
//!
//!     fontcheck compare <font file> <oracle dump> [<test strings>]
//!         Opens the face the dump names (by PostScript name) at the dump's axis values and
//!         compares glyph ids from cmap, advances and outlines (point by point after scaling to
//!         the dump's size) and shaped runs (with the strings file the dump was made from, default
//!         features; skipped for AAT fonts and runs CoreText filled from another font); prints
//!         counts and the worst differences, exits non-zero past the tolerances.
//!     fontcheck outline <font file> <glyph> [face index] [axes, as wght=700,wdth=80]
//!         Prints one glyph's name and path in the dump's notation.
//!     fontcheck subset <font file> [face index]
//!         Subsets the glyphs of a sample text (TrueType: ids kept and compacted; CFF: subroutines
//!         kept and flattened, name- and CID-keyed; variable fonts instanced at a non-default
//!         position), reads every subset back and compares each kept glyph's outline and advance
//!         with the original's.
//!     fontcheck time <font file>
//!         Parse time, memory touched, and the time to draw every glyph.
//!     fontcheck shape-batch <font file> <face index> <corpus> [--script TAG] [--lang TAG] [--dir ltr|rtl] [--time [--passes N] [--stages]]
//!         Shapes every non-empty line of the corpus as one run (default features, default
//!         instance, one plan per script and direction, script from the line's first character
//!         that has one unless given) and prints `<line>\t<glyph>@<x>,<y>+<advance> …\t<total
//!         advance>`: glyphs in visual order, x,y the glyph origin (pen plus offset), font units
//!         rounded to 1/64; the format of the oracle drivers it is compared with. `--time`
//!         prints instead the best of N (default 3) times, after a warm pass, to shape the corpus and to
//!         draw every glyph's outline once, and `first_ms`: from reading the font file to the first
//!         line shaped (so plan building counts). `--stages` (built with the `stage-times`
//!         feature) adds the time per stage of one pass, `allocs_per_run` in a warm pass and
//!         `plan_bytes`, the memory the plans and their caches hold.

use dovo_base::outline::OutlineSink;
use dovo_font::{Font, Tag, container, sfnt};
use std::collections::HashMap;
use std::process::ExitCode;

/// Counts allocations and live bytes for `shape-batch --stages`.
#[cfg(feature = "stage-times")]
mod counting {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::sync::atomic::{AtomicIsize, AtomicUsize, Ordering::Relaxed};

    pub static ALLOCS: AtomicUsize = AtomicUsize::new(0);
    pub static LIVE: AtomicIsize = AtomicIsize::new(0);

    pub struct Counting;

    // SAFETY: forwards every call to the system allocator unchanged.
    unsafe impl GlobalAlloc for Counting {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            ALLOCS.fetch_add(1, Relaxed);
            LIVE.fetch_add(layout.size() as isize, Relaxed);
            unsafe { System.alloc(layout) }
        }
        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            LIVE.fetch_sub(layout.size() as isize, Relaxed);
            unsafe { System.dealloc(ptr, layout) }
        }
        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            ALLOCS.fetch_add(1, Relaxed);
            LIVE.fetch_add(new_size as isize - layout.size() as isize, Relaxed);
            unsafe { System.realloc(ptr, layout, new_size) }
        }
    }
}

#[cfg(feature = "stage-times")]
#[global_allocator]
static ALLOCATOR: counting::Counting = counting::Counting;

#[derive(Default)]
struct Path(Vec<(char, Vec<f32>)>);

impl OutlineSink for Path {
    fn move_to(&mut self, x: f32, y: f32) {
        self.0.push(('M', vec![x, y]));
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.0.push(('L', vec![x, y]));
    }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        self.0.push(('Q', vec![x1, y1, x, y]));
    }
    fn cubic_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        self.0.push(('C', vec![x1, y1, x2, y2, x, y]));
    }
    fn close(&mut self) {
        self.0.push(('Z', vec![]));
    }
}

/// Contours as lists of segments (kind, points) with zero-length lines dropped and every contour
/// closed by an explicit line back to its start when it doesn't end there, so two drawings that
/// differ only in where a contour starts compare equal after rotation.
fn contours(path: &[(char, Vec<f32>)]) -> Vec<Vec<(char, Vec<f32>)>> {
    let mut out = Vec::new();
    let mut cur: Vec<(char, Vec<f32>)> = Vec::new();
    let mut start = (0.0f32, 0.0f32);
    let mut pt = (0.0f32, 0.0f32);
    let finish = |cur: &mut Vec<(char, Vec<f32>)>, pt: (f32, f32), start: (f32, f32), out: &mut Vec<Vec<(char, Vec<f32>)>>| {
        if (pt.0 - start.0).abs() > 1e-3 || (pt.1 - start.1).abs() > 1e-3 {
            cur.push(('L', vec![start.0, start.1]));
        }
        if !cur.is_empty() {
            out.push(std::mem::take(cur));
        }
    };
    for (k, v) in path {
        match k {
            'M' => {
                finish(&mut cur, pt, start, &mut out);
                start = (v[0], v[1]);
                pt = start;
            }
            'Z' => {
                finish(&mut cur, pt, start, &mut out);
                pt = start;
            }
            _ => {
                let end = (v[v.len() - 2], v[v.len() - 1]);
                // Segments that don't move (every point at the current one) draw nothing.
                if v.chunks(2).all(|p| (p[0] - pt.0).abs() < 1e-3 && (p[1] - pt.1).abs() < 1e-3) {
                    continue;
                }
                cur.push((*k, v.clone()));
                pt = end;
            }
        }
    }
    finish(&mut cur, pt, start, &mut out);
    // Contours that enclose nothing (one or two distinct points) are left out: the reference
    // drops them.
    out.retain(|c| {
        let mut pts: Vec<(f32, f32)> = Vec::new();
        for (_, v) in c {
            for p in v.chunks(2) {
                if !pts.iter().any(|q| (q.0 - p[0]).abs() < 1e-3 && (q.1 - p[1]).abs() < 1e-3) {
                    pts.push((p[0], p[1]));
                }
            }
        }
        pts.len() > 2
    });
    out
}

/// The largest point distance between two contours under the best rotation, or None when their
/// segment kinds can't be matched.
fn contour_distance(a: &[(char, Vec<f32>)], b: &[(char, Vec<f32>)]) -> Option<f32> {
    if a.len() != b.len() {
        return None;
    }
    let n = a.len();
    let mut best: Option<f32> = None;
    for r in 0..n {
        let mut worst = 0.0f32;
        let mut ok = true;
        for i in 0..n {
            let (ka, va) = &a[i];
            let (kb, vb) = &b[(i + r) % n];
            if ka != kb || va.len() != vb.len() {
                ok = false;
                break;
            }
            for (x, y) in va.iter().zip(vb) {
                worst = worst.max((x - y).abs());
            }
        }
        if ok {
            best = Some(best.map_or(worst, |b: f32| b.min(worst)));
        }
    }
    best
}

/// The contour traversed the other way round.
fn reverse(c: &[(char, Vec<f32>)]) -> Vec<(char, Vec<f32>)> {
    let end = |i: usize| -> (f32, f32) {
        let v = &c[i].1;
        (v[v.len() - 2], v[v.len() - 1])
    };
    let n = c.len();
    (0..n)
        .rev()
        .map(|i| {
            let (k, v) = &c[i];
            let start = end((i + n - 1) % n);
            let mut pts: Vec<f32> = v[..v.len() - 2].chunks(2).rev().flatten().copied().collect();
            pts.extend([start.0, start.1]);
            (*k, pts)
        })
        .collect()
}

fn open_face<'a>(data: &'a [u8], ps_name: &str) -> Option<Font<'a>> {
    let n = sfnt::font_count(data).ok()?;
    (0..n).filter_map(|i| Font::parse(data, i).ok()).find(|f| f.name(dovo_font::tables::name::POSTSCRIPT_NAME).as_deref() == Some(ps_name))
        .or_else(|| if n == 1 { Font::parse(data, 0).ok() } else { None })
}

fn compare(font_path: &str, dump_path: &str, strings_path: Option<&String>) -> ExitCode {
    let raw = std::fs::read(font_path).expect("font file");
    let data = container::decode(&raw).expect("font container");
    let dump = std::fs::read_to_string(dump_path).expect("oracle dump");
    let mut ps = String::new();
    let mut size = 0f32;
    let mut axes: Vec<(Tag, f32)> = Vec::new();
    let mut header_done = false;
    let mut body: Vec<&str> = Vec::new();
    for l in dump.lines() {
        let mut w = l.split(' ');
        match w.next() {
            Some("font") if !header_done => ps = w.collect::<Vec<_>>().join(" "),
            Some("size") if !header_done => size = w.next().unwrap().parse().unwrap(),
            Some("axis") if !header_done => {
                let t = w.next().unwrap();
                axes.push((Tag::from_str_lossy(t), w.next().unwrap().parse().unwrap()));
            }
            Some("end-header") => header_done = true,
            _ => body.push(l),
        }
    }
    let Some(font) = open_face(&data, &ps) else {
        println!("{font_path}: no face named {ps}");
        return ExitCode::FAILURE;
    };
    let coords = font.coords(&axes);
    let scale = size / font.units_per_em() as f32;
    let mut stats: HashMap<&str, (u32, u32)> = HashMap::new();
    let mut worst_outline = 0f32;
    let mut worst_advance = 0f32;
    let mut failures: Vec<String> = Vec::new();
    let tol_outline = 1.0 / 64.0;
    let tol_advance = 1.0 / 64.0;
    let strings: Vec<String> = strings_path
        .map(|p| std::fs::read_to_string(p).expect("test strings").split('\n').map(str::to_string).collect())
        .unwrap_or_default();
    let mut aat = false;
    let mut worst_shape = 0f32;
    let has_trak = font.table(Tag(*b"trak")).is_some();
    let mut tracking: Option<f32> = None;
    for l in body {
        let mut w = l.split(' ');
        match w.next() {
            Some("cmap") => {
                let c = u32::from_str_radix(w.next().unwrap(), 16).unwrap();
                let g: u16 = w.next().unwrap().parse().unwrap();
                let ours = char::from_u32(c).and_then(|c| font.glyph(c)).unwrap_or(0);
                if ours == 0 && g != 0 && synthesized(c).iter().any(|&s| font.glyph(s) == Some(g)) {
                    // The reference maps some characters the font lacks to a stand-in (spaces
                    // and line breaks to the space, non-breaking hyphens to the hyphen, …);
                    // the font's own cmap doesn't have them.
                    stats.entry("stand-in").or_default().0 += 1;
                    continue;
                }
                let e = stats.entry("cmap").or_default();
                e.0 += 1;
                if ours != g {
                    e.1 += 1;
                    failures.push(format!("cmap U+{c:04X}: ours {ours}, reference {g}"));
                }
            }
            Some("advance") => {
                let g: u16 = w.next().unwrap().parse().unwrap();
                let a: f32 = w.next().unwrap().parse().unwrap();
                let mut ours = font.advance(g, &coords).unwrap_or(f32::NAN) * scale;
                // The reference adds the font's `trak` tracking for the size to every advance;
                // take it from the first glyph and require the same offset everywhere (glyphs
                // without an advance stay at zero).
                if has_trak && ours != 0.0 {
                    ours += *tracking.get_or_insert(a - ours);
                }
                let d = (ours - a).abs();
                worst_advance = worst_advance.max(d);
                let e = stats.entry("advance").or_default();
                e.0 += 1;
                if d.is_nan() || d > tol_advance {
                    e.1 += 1;
                    failures.push(format!("advance {g}: ours {ours}, reference {a}"));
                }
            }
            Some("outline") => {
                let g: u16 = w.next().unwrap().parse().unwrap();
                let mut reference: Vec<(char, Vec<f32>)> = Vec::new();
                let toks: Vec<&str> = w.collect();
                let mut i = 0;
                while i < toks.len() {
                    let k = toks[i].chars().next().unwrap();
                    let n = match k {
                        'M' | 'L' => 2,
                        'Q' => 4,
                        'C' => 6,
                        _ => 0,
                    };
                    let v: Vec<f32> = toks[i + 1..i + 1 + n].iter().map(|t| t.parse().unwrap()).collect();
                    reference.push((k, v));
                    i += 1 + n;
                }
                let mut ours = Path::default();
                let ok = font.outline(g, &coords, &mut ours).is_ok();
                for (_, v) in ours.0.iter_mut() {
                    for x in v.iter_mut() {
                        *x *= scale;
                    }
                }
                let (a, b) = (contours(&ours.0), contours(&reference));
                stats.entry("outline").or_default().0 += 1;
                let mut bad = !ok || a.len() != b.len();
                let mut glyph_worst = 0f32;
                let mut reversed = false;
                if !bad {
                    // Contours in order; each compared under its best rotation. The reference
                    // turns some contours around (same points, opposite direction); those are
                    // counted apart.
                    for (ca, cb) in a.iter().zip(&b) {
                        let d = contour_distance(ca, cb).filter(|&d| d <= tol_outline);
                        match d.or_else(|| contour_distance(ca, &reverse(cb)).filter(|&d| d <= tol_outline).inspect(|_| reversed = true)) {
                            Some(d) => glyph_worst = glyph_worst.max(d),
                            None => {
                                bad = true;
                                glyph_worst = glyph_worst.max(contour_distance(ca, cb).unwrap_or(0.0));
                            }
                        }
                    }
                }
                if reversed && !bad {
                    stats.entry("reversed by reference").or_default().0 += 1;
                }
                worst_outline = worst_outline.max(glyph_worst);
                if bad || glyph_worst > tol_outline {
                    stats.entry("outline").or_default().1 += 1;
                    failures.push(format!(
                        "outline {g}: {} contours ours, {} reference, worst {glyph_worst}{}",
                        a.len(),
                        b.len(),
                        if bad { " (segments differ)" } else { "" }
                    ));
                }
            }
            Some("tables") => aat = w.any(|t| t == "morx" || t == "kerx" || t == "mort"),
            Some("shape") if !aat && !strings.is_empty() => {
                let n: usize = w.next().unwrap().parse().unwrap();
                let toks: Vec<&str> = w.collect();
                if toks.contains(&"fallback") {
                    continue;
                }
                // Reference: glyph@x,y in line coordinates, then end@width.
                let mut reference: Vec<(u16, f32, f32)> = Vec::new();
                let mut width = 0f32;
                for t in toks {
                    let (g, xy) = t.split_once('@').unwrap();
                    if g == "end" {
                        width = xy.parse().unwrap();
                        continue;
                    }
                    let (x, y) = xy.split_once(',').unwrap();
                    reference.push((g.parse().unwrap(), x.parse().unwrap(), y.parse().unwrap()));
                }
                let text = &strings[n];
                let run = dovo_font::shape::shape(&font, &coords, text, &dovo_font::shape::ShapeOptions::default());
                let mut ours: Vec<(u16, f32, f32)> = Vec::with_capacity(run.len());
                let mut pen = 0f32;
                for g in &run {
                    ours.push((g.glyph, (pen + g.x_offset) * scale, g.y_offset * scale));
                    pen += g.x_advance;
                }
                let ours_width = pen * scale;
                let e = stats.entry("shape").or_default();
                e.0 += 1;
                let ids_match = ours.len() == reference.len() && ours.iter().zip(&reference).all(|(a, b)| a.0 == b.0);
                let mut worst = (ours_width - width).abs();
                let mut at = None;
                if ids_match {
                    for (k, (a, b)) in ours.iter().zip(&reference).enumerate() {
                        let d = (a.1 - b.1).abs().max((a.2 - b.2).abs());
                        if d > worst {
                            worst = d;
                            at = Some(k);
                        }
                    }
                    worst_shape = worst_shape.max(worst);
                }
                if !ids_match || worst > tol_advance {
                    e.1 += 1;
                    let show = |v: &[(u16, f32, f32)]| v.iter().map(|g| format!("{}@{},{}", g.0, g.1, g.2)).collect::<Vec<_>>().join(" ");
                    failures.push(if ids_match {
                        let k = at.unwrap_or(0);
                        format!(
                            "shape {n} {text:?}: worst {worst} at glyph {k}: ours {}, reference {}; width ours {ours_width}, reference {width}",
                            show(&ours[k..k + 1]),
                            show(&reference[k..k + 1])
                        )
                    } else {
                        format!("shape {n} {text:?}: glyphs differ\n      ours      {}\n      reference {}", show(&ours), show(&reference))
                    });
                }
            }
            _ => {}
        }
    }
    let mut keys: Vec<_> = stats.keys().copied().collect();
    keys.sort();
    print!("{}: {ps}", font_path.rsplit('/').next().unwrap_or(font_path));
    for k in keys {
        let (n, bad) = stats[k];
        print!("  {k} {}/{n}", n - bad);
    }
    if let Some(t) = tracking.filter(|&t| t != 0.0) {
        print!("  tracking {t}");
    }
    println!("  worst advance {worst_advance:.5} outline {worst_outline:.5} shape {worst_shape:.5} (units at size {size})");
    let shown = std::env::var("FONTCHECK_SHOW").ok().and_then(|v| v.parse().ok()).unwrap_or(4usize);
    for kind in ["cmap", "advance", "outline", "shape"] {
        for f in failures.iter().filter(|f| f.starts_with(kind)).take(shown) {
            println!("    {f}");
        }
    }
    if failures.is_empty() { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// Characters the reference maps to a stand-in glyph when the font has none of its own.
fn synthesized(c: u32) -> &'static [char] {
    match c {
        0x09 | 0x0A | 0x0D | 0xA0 | 0x2028 | 0x2029 => &[' '],
        0x202F => &['\u{2009}', ' '],
        0x2060 | 0xFEFF => &['\u{200B}', '\u{FEFF}', '\0', ' '],
        0x2010 => &['-'],
        0x2011 => &['-', '\u{2010}'],
        0xA789 => &[':'],
        _ => &[],
    }
}

fn time(font_path: &str) -> ExitCode {
    let raw = std::fs::read(font_path).expect("font file");
    let t0 = std::time::Instant::now();
    let data = container::decode(&raw).expect("font container");
    let t1 = std::time::Instant::now();
    let font = Font::parse(&data, 0).expect("font");
    let t2 = std::time::Instant::now();
    let mut sink = Path::default();
    let mut points = 0usize;
    for g in 0..font.num_glyphs() {
        sink.0.clear();
        let _ = font.outline(g, &[], &mut sink);
        points += sink.0.len();
    }
    let t3 = std::time::Instant::now();
    let mut mapped = 0u32;
    for c in 0..0x30000u32 {
        if char::from_u32(c).and_then(|c| font.glyph(c)).is_some() {
            mapped += 1;
        }
    }
    let t4 = std::time::Instant::now();
    println!(
        "{}: {} bytes, {} glyphs; decode {:?}, parse {:?}, all outlines {:?} ({} segments), cmap over U+0000..U+2FFFF {:?} ({} mapped)",
        font_path,
        raw.len(),
        font.num_glyphs(),
        t1 - t0,
        t2 - t1,
        t3 - t2,
        points,
        t4 - t3,
        mapped
    );
    ExitCode::SUCCESS
}

fn outline(font_path: &str, glyph: &str, index: Option<&String>, axes: Option<&String>) -> ExitCode {
    let raw = std::fs::read(font_path).expect("font file");
    let data = container::decode(&raw).expect("font container");
    let font = Font::parse(&data, index.map_or(0, |i| i.parse().expect("face index"))).expect("font");
    let glyph: u16 = glyph.parse().expect("glyph id");
    let axes: Vec<(Tag, f32)> = axes
        .map(|a| a.split(',').filter_map(|kv| kv.split_once('=')).map(|(k, v)| (Tag::from_str_lossy(k), v.parse().expect("axis value"))).collect())
        .unwrap_or_default();
    let coords = font.coords(&axes);
    let mut p = Path::default();
    if let Err(e) = font.outline(glyph, &coords, &mut p) {
        println!("error: {e}");
        return ExitCode::FAILURE;
    }
    print!("{}", font.glyph_name(glyph).unwrap_or_default());
    for (k, v) in p.0 {
        print!(" {k}");
        for x in v {
            print!(" {x}");
        }
    }
    println!();
    ExitCode::SUCCESS
}

fn same_outline(a: &Path, b: &Path, tol: f32) -> Option<f32> {
    let (ca, cb) = (contours(&a.0), contours(&b.0));
    if ca.len() != cb.len() {
        return None;
    }
    let mut worst = 0f32;
    for (x, y) in ca.iter().zip(&cb) {
        worst = worst.max(contour_distance(x, y)?);
    }
    (worst <= tol).then_some(worst)
}

fn subset(font_path: &str, index: Option<&String>) -> ExitCode {
    use dovo_font::cff::Cff;
    use dovo_font::font::Outlines;
    use dovo_font::subset::{CmapChoice, Numbering, Plan, cff as cff_subset, truetype};
    let raw = std::fs::read(font_path).expect("font file");
    let data = container::decode(&raw).expect("font container");
    let font = Font::parse(&data, index.map_or(0, |i| i.parse().expect("face index"))).expect("font");
    let text = "Hello, World! The quick brown fox — ÀÉÎõü ﬁ ﬂ “quotes” 0123456789 Ωμέγα Жизнь";
    let mut glyphs: Vec<u16> = text.chars().filter_map(|c| font.glyph(c)).collect();
    glyphs.sort();
    glyphs.dedup();
    // A variable font is also checked at an instance off the default.
    let mut instances: Vec<Vec<i16>> = vec![Vec::new()];
    if let Some(a) = font.axes().first() {
        instances.push(font.coords(&[(a.tag, a.min + (a.max - a.min) * 0.75)]));
    }
    let mut ok = true;
    let mut report = Vec::new();
    for coords in &instances {
        let mut outputs: Vec<(String, Vec<u8>, Numbering)> = Vec::new();
        match font.outlines() {
            Outlines::Glyf(_) => {
                for n in [Numbering::Keep, Numbering::Compact] {
                    match truetype::subset(&font, &glyphs, coords, n, &CmapChoice::Unicode) {
                        Ok(b) => outputs.push((format!("glyf {n:?}"), b, n)),
                        Err(e) => {
                            ok = false;
                            report.push(format!("glyf {n:?}: {e}"));
                        }
                    }
                }
            }
            Outlines::Cff(c) => {
                for (flatten, cid, n) in [(false, false, Numbering::Keep), (true, false, Numbering::Compact), (true, true, Numbering::Compact), (false, true, Numbering::Keep)] {
                    let options = cff_subset::Options { numbering: n, flatten, cid, name: Some("ABCDEF+Test".into()) };
                    let widths = |g: u16| font.advance(g, coords).unwrap_or(0.0);
                    match cff_subset::subset(c, &glyphs, coords, &widths, &options) {
                        Ok(b) => outputs.push((format!("cff flatten={flatten} cid={cid} {n:?}"), b, n)),
                        Err(e) => {
                            ok = false;
                            report.push(format!("cff flatten={flatten} cid={cid}: {e}"));
                        }
                    }
                }
            }
            Outlines::None => {}
        }
        for (label, bytes, numbering) in &outputs {
            let tol = if coords.is_empty() { 1e-3 } else { 0.5 };
            let mut bad = 0;
            let mut worst = 0f32;
            let check = |g: u16, newg: u16, draw_new: &dyn Fn(u16, &mut Path) -> f32| -> Option<f32> {
                let mut a = Path::default();
                font.outline(g, coords, &mut a).ok()?;
                let adv = font.advance(g, coords).ok()?;
                let mut b = Path::default();
                let adv_b = draw_new(newg, &mut b);
                if (adv.round() - adv_b).abs() > 0.5 {
                    return None;
                }
                same_outline(&a, &b, tol)
            };
            // The ids the subset gives: its plan covers the closure (components, seac accents).
            let kept: Vec<u16> = match font.outlines() {
                Outlines::Glyf(_) if coords.iter().all(|&c| c == 0) => truetype::closure(&font, glyphs.iter().copied()).map(|s| s.into_iter().collect()).unwrap_or_default(),
                Outlines::Cff(c) => cff_subset::closure(c, glyphs.iter().copied()).map(|s| s.into_iter().collect()).unwrap_or_default(),
                _ => glyphs.clone(),
            };
            let plan = Plan::new(kept, *numbering);
            let new_id = |_: usize, g: u16| plan.new_id(g).unwrap_or(u16::MAX);
            if label.starts_with("glyf") {
                let Ok(sub) = Font::parse(bytes, 0) else {
                    ok = false;
                    report.push(format!("{label}: doesn't parse"));
                    continue;
                };
                // Checksums: every table's and the whole file's adjustment.
                let d = sub.directory();
                let sums_ok = d.tables.iter().all(|t| {
                    let mut x = d.table(t.tag).unwrap_or(&[]).to_vec();
                    if t.tag.0 == *b"head" && x.len() >= 12 {
                        x[8..12].fill(0);
                    }
                    sfnt::checksum(&x) == t.checksum
                }) && sfnt::checksum(bytes) == 0xB1B0_AFBA;
                if !sums_ok {
                    ok = false;
                    report.push(format!("{label}: checksums"));
                }
                let mut i = 0;
                for &g in &glyphs {
                    if g == 0 {
                        continue;
                    }
                    let draw = |n: u16, p: &mut Path| -> f32 {
                        let _ = sub.outline(n, &[], p);
                        sub.advance(n, &[]).unwrap_or(-1.0)
                    };
                    match check(g, new_id(i, g), &draw) {
                        Some(w) => worst = worst.max(w),
                        None => bad += 1,
                    }
                    i += 1;
                }
                // The subset's cmap maps the text's characters to the same glyphs.
                for c in text.chars() {
                    if let Some(g) = font.glyph(c) {
                        let pos = glyphs.iter().filter(|&&x| x != 0).position(|&x| x == g).unwrap_or(0);
                        if sub.glyph(c) != Some(new_id(pos, g)) {
                            bad += 1;
                        }
                    }
                }
            } else {
                let Ok(sub) = Cff::parse(bytes) else {
                    ok = false;
                    report.push(format!("{label}: doesn't parse"));
                    continue;
                };
                let mut i = 0;
                for &g in &glyphs {
                    if g == 0 {
                        continue;
                    }
                    let draw = |n: u16, p: &mut Path| -> f32 {
                        let _ = sub.outline(n, &[], p);
                        sub.width(n).unwrap_or(-1.0)
                    };
                    match check(g, new_id(i, g), &draw) {
                        Some(w) => worst = worst.max(w),
                        None => bad += 1,
                    }
                    i += 1;
                }
            }
            if bad > 0 {
                ok = false;
            }
            report.push(format!(
                "{label}{}: {} bytes, {} glyphs, {} mismatches, worst {worst}",
                if coords.is_empty() { "" } else { " (instance)" },
                bytes.len(),
                glyphs.len(),
                bad
            ));
        }
    }
    println!("{}: original {} bytes", font_path.rsplit('/').next().unwrap_or(font_path), raw.len());
    for r in report {
        println!("    {r}");
    }
    if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// A value in font units rounded to 1/64, shortest decimal form.
fn units(v: f64) -> String {
    let r = (v * 64.0).round() / 64.0;
    let s = format!("{:.6}", if r == 0.0 { 0.0 } else { r });
    s.trim_end_matches('0').trim_end_matches('.').to_string()
}

#[derive(Default)]
struct Count(usize);

impl OutlineSink for Count {
    fn move_to(&mut self, _: f32, _: f32) {
        self.0 += 1;
    }
    fn line_to(&mut self, _: f32, _: f32) {
        self.0 += 1;
    }
    fn quad_to(&mut self, _: f32, _: f32, _: f32, _: f32) {
        self.0 += 1;
    }
    fn cubic_to(&mut self, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) {
        self.0 += 1;
    }
    fn close(&mut self) {
        self.0 += 1;
    }
}

fn shape_batch(args: &[String]) -> ExitCode {
    use dovo_font::shape::{Direction, ShapeOptions, ShapePlan, ShapedGlyph, script_of_text};
    let (mut script, mut language, mut direction, mut timing, mut passes, mut stages) = (None, None, None, false, 3usize, false);
    let mut i = 3;
    while i < args.len() {
        match (args[i].as_str(), args.get(i + 1)) {
            ("--time", _) => timing = true,
            ("--stages", _) => stages = true,
            ("--script", Some(t)) => script = Some(Tag::from_str_lossy(t)),
            ("--lang", Some(t)) => language = Some(Tag::from_str_lossy(t)),
            ("--passes", Some(n)) => passes = n.parse().unwrap_or(3).max(1),
            ("--dir", Some(d)) => direction = Some(if d == "rtl" { Direction::RightToLeft } else { Direction::LeftToRight }),
            _ => {
                eprintln!("shape-batch: unknown argument {}", args[i]);
                return ExitCode::FAILURE;
            }
        }
        i += if matches!(args[i].as_str(), "--time" | "--stages") { 1 } else { 2 };
    }
    let corpus = std::fs::read_to_string(&args[2]).expect("corpus");
    let opened = std::time::Instant::now();
    let raw = std::fs::read(&args[0]).expect("font file");
    let data = container::decode(&raw).expect("font container");
    let font = Font::parse(&data, args[1].parse().expect("face index")).expect("font");
    let lines: Vec<&str> = corpus.split('\n').collect();
    let mut plans: Vec<(Option<Tag>, ShapePlan)> = Vec::new();
    let mut shape = |text: &str| -> Vec<ShapedGlyph> {
        let s = script.or_else(|| script_of_text(text));
        let k = match plans.iter().position(|p| p.0 == s) {
            Some(k) => k,
            None => {
                plans.push((s, ShapePlan::new(&font, &[], &ShapeOptions { script: s, language, direction, features: &[], point_size: None })));
                plans.len() - 1
            }
        };
        plans[k].1.shape(text)
    };
    if timing {
        #[cfg(feature = "stage-times")]
        let live_before = counting::LIVE.load(std::sync::atomic::Ordering::Relaxed);
        if let Some(first) = lines.iter().find(|l| !l.is_empty()) {
            std::hint::black_box(shape(first));
        }
        let first_ms = opened.elapsed().as_secs_f64() * 1e3;
        let mut best = f64::INFINITY;
        for pass in 0..=passes {
            let t = std::time::Instant::now();
            for l in lines.iter().filter(|l| !l.is_empty()) {
                std::hint::black_box(shape(l));
            }
            if pass > 0 {
                best = best.min(t.elapsed().as_secs_f64() * 1e3);
            }
        }
        #[cfg(feature = "stage-times")]
        let plan_bytes = counting::LIVE.load(std::sync::atomic::Ordering::Relaxed) - live_before;
        let mut best_outline = f64::INFINITY;
        let mut sink = Count::default();
        for _ in 0..passes {
            sink.0 = 0;
            let t = std::time::Instant::now();
            for g in 0..font.num_glyphs() {
                let _ = font.outline(g, &[], &mut sink);
            }
            best_outline = best_outline.min(t.elapsed().as_secs_f64() * 1e3);
        }
        println!("shape_ms\t{best:.3}\noutline_ms\t{best_outline:.3}\nglyphs\t{}\nsegments\t{}", font.num_glyphs(), sink.0);
        println!("first_ms\t{first_ms:.3}");
        if stages {
            #[cfg(feature = "stage-times")]
            {
                use std::sync::atomic::Ordering::Relaxed;
                let runs = lines.iter().filter(|l| !l.is_empty()).count().max(1);
                let _ = dovo_font::shape::take_stage_times();
                let allocs = counting::ALLOCS.load(Relaxed);
                for l in lines.iter().filter(|l| !l.is_empty()) {
                    std::hint::black_box(shape(l));
                }
                let allocs = counting::ALLOCS.load(Relaxed) - allocs;
                let mut total = 0.0;
                for (name, ms) in dovo_font::shape::take_stage_times() {
                    println!("stage\t{name}\t{ms:.4}");
                    total += ms;
                }
                println!("stage_total_ms\t{total:.3}\nallocs_per_run\t{:.2}", allocs as f64 / runs as f64);
                println!("plan_bytes\t{plan_bytes}");
            }
            #[cfg(not(feature = "stage-times"))]
            eprintln!("shape-batch: --stages needs the stage-times feature");
        }
        return ExitCode::SUCCESS;
    }
    let mut out = String::new();
    for (n, l) in lines.iter().enumerate().filter(|(_, l)| !l.is_empty()) {
        let (mut x, mut y) = (0f64, 0f64);
        let glyphs: Vec<String> = shape(l)
            .iter()
            .map(|g| {
                let s = format!("{}@{},{}+{}", g.glyph, units(x + g.x_offset as f64), units(y + g.y_offset as f64), units(g.x_advance as f64));
                x += g.x_advance as f64;
                y += g.y_advance as f64;
                s
            })
            .collect();
        out.push_str(&format!("{}\t{}\t{}\n", n + 1, glyphs.join(" "), units(x)));
    }
    print!("{out}");
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("compare") if args.len() == 4 || args.len() == 5 => compare(&args[2], &args[3], args.get(4)),
        Some("time") if args.len() == 3 => time(&args[2]),
        Some("subset") if args.len() >= 3 => subset(&args[2], args.get(3)),
        Some("outline") if args.len() >= 4 => outline(&args[2], &args[3], args.get(4), args.get(5)),
        Some("shape-batch") if args.len() >= 5 => shape_batch(&args[2..]),
        _ => {
            eprintln!(
                "usage: fontcheck compare <font> <dump> [strings] | subset <font> [index] | outline <font> <glyph> [index] | time <font> | shape-batch <font> <index> <corpus> [--script TAG] [--lang TAG] [--dir ltr|rtl] [--time [--passes N]]"
            );
            ExitCode::FAILURE
        }
    }
}
