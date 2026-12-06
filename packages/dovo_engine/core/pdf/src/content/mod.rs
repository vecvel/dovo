//! Reading a page's content: the operators of its content streams through one interpreter into
//! any [`Sink`]: the page model, text extraction, or a sink of the caller's own.

mod encoding;
mod font;
mod interp;
mod lexer;
mod resources;

pub use resources::{DEVICE_CMYK, DEVICE_GRAY, DEVICE_RGB, PATTERN, ResourceCache, ResourceKey};

use dovo_page::model::{GroupAttrs, Matrix, ProblemKind, Source, SourceKind, SourceStream};
use dovo_page::{ModelBuilder, PageText, Sink, TextSink, Wants};

use crate::document::Document;
use crate::object::Object;
use crate::pages::Page;
use interp::{Interp, Parts};

/// Reads a page into `sink`. Nothing fails: what can't be read is reported as a problem and the
/// rest of the page goes on.
pub fn read_page<S: Sink + ?Sized>(doc: &Document, cache: &ResourceCache, page: &Page, sink: &mut S) {
    let page_dict = doc.get(page.id).ok().and_then(|o| o.dict().cloned()).unwrap_or_default();
    // The parts of the contents, joined with a line end between them (ISO 32000-2 §7.8.2).
    let mut data = Vec::new();
    let mut parts = Vec::new();
    let mut broken = 0;
    let contents = page_dict.get(b"Contents").cloned().unwrap_or(Object::Null);
    let list = match doc.resolve(&contents) {
        Ok(Object::Array(a)) => a,
        _ => vec![contents],
    };
    for part in &list {
        let Ok(Object::Stream(s)) = doc.resolve(part) else {
            if !part.is_null() {
                broken += 1;
            }
            continue;
        };
        match doc.decode_stream(&s) {
            Ok(d) => {
                let id = part.as_ref().map_or_else(|| cache.direct_id(), |r| cache.id(r)) as u64;
                let stream = sink.stream(SourceStream { kind: SourceKind::Content, id });
                if !data.is_empty() {
                    data.push(b'\n');
                }
                parts.push((data.len() as u32, stream));
                data.extend_from_slice(&d.data);
            }
            Err(_) => broken += 1,
        }
    }
    let mut interp = Interp::new(doc, cache, sink, Matrix::IDENTITY);
    for _ in 0..broken {
        interp.problem(ProblemKind::Stream, "a content stream that can't be read", Source::default());
    }
    let mut scope = interp.scope(page.resources.clone());
    interp.page(&data, &Parts::new(parts), &mut scope);
}

/// A page's model, keeping what `wants` names.
pub fn page_model(doc: &Document, cache: &ResourceCache, page: &Page, wants: Wants) -> dovo_page::Page {
    let mut b = ModelBuilder::new(wants);
    read_page(doc, cache, page, &mut b);
    let mut model = b.finish();
    model.group = page_group(doc, page);
    model
}

/// A page's text: the Unicode of every glyph on the visible page (the crop box) with its place.
pub fn page_text(doc: &Document, cache: &ResourceCache, page: &Page) -> PageText {
    let c = page.crop_box;
    let mut t = TextSink::visible_in([c.x0, c.y0, c.x1, c.y1].map(|v| v as f32));
    read_page(doc, cache, page, &mut t);
    t.finish()
}

/// The page's transparency group, when it has one.
fn page_group(doc: &Document, page: &Page) -> Option<GroupAttrs> {
    let d = doc.get(page.id).ok()?.dict()?.get(b"Group").and_then(|g| doc.resolve_dict(g).ok().flatten())?;
    (d.get_name(b"S") == Some(b"Transparency")).then(|| GroupAttrs {
        isolated: d.get(b"I").and_then(Object::as_bool).unwrap_or(false),
        knockout: d.get(b"K").and_then(Object::as_bool).unwrap_or(false),
        space: d.get(b"CS").map(|cs| match cs.as_name() {
            Some(b"DeviceGray") => DEVICE_GRAY,
            Some(b"DeviceCMYK") => DEVICE_CMYK,
            _ => DEVICE_RGB,
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::{Dict, Name, Ref, Stream};
    use dovo_page::model::{How, ItemKind, ProblemKind};

    fn name(n: &[u8]) -> Object {
        Object::Name(Name::new(n))
    }

    fn dict(entries: Vec<(&[u8], Object)>) -> Dict {
        let mut d = Dict::new();
        for (k, v) in entries {
            d.set(k, v);
        }
        d
    }

    fn stream(doc: &mut Document, d: Dict, data: &[u8]) -> Ref {
        doc.add(Object::Stream(Box::new(Stream::new(d, data.to_vec()))))
    }

    /// A document of one page with `parts` as its contents, Helvetica as /F1 and `xobjects`.
    fn page(parts: &[&[u8]], xobjects: impl FnOnce(&mut Document, Ref) -> Dict) -> (Document, Page) {
        let mut doc = Document::new();
        let font =
            doc.add(Object::Dict(dict(vec![(b"Type", name(b"Font")), (b"Subtype", name(b"Type1")), (b"BaseFont", name(b"Helvetica"))])));
        let x = xobjects(&mut doc, font);
        let res = dict(vec![(b"Font", Object::Dict(dict(vec![(b"F1", Object::Ref(font))]))), (b"XObject", Object::Dict(x))]);
        let contents: Vec<Object> = parts.iter().map(|p| Object::Ref(stream(&mut doc, Dict::new(), p))).collect();
        let contents = if contents.len() == 1 { contents[0].clone() } else { Object::Array(contents) };
        doc.insert_page(0, dict(vec![(b"Contents", contents), (b"Resources", Object::Dict(res))])).unwrap();
        let p = doc.page(0).unwrap();
        (doc, p)
    }

    fn text(parts: &[&[u8]]) -> PageText {
        let (doc, p) = page(parts, |_, _| Dict::new());
        page_text(&doc, &ResourceCache::default(), &p)
    }

    fn at(t: &PageText, i: usize) -> (f32, f32, &str) {
        let g = &t.glyphs[i];
        ((g.x * 100.0).round() / 100.0, (g.y * 100.0).round() / 100.0, t.glyph_text(g))
    }

    #[test]
    fn text_positions() {
        let t = text(&[b"BT /F1 10 Tf 100 200 Td (Hi) Tj 0 -12 TD [(A) -500 (B)] TJ T* (C) ' ET"]);
        assert_eq!(t.text, "HiABC");
        assert_eq!(at(&t, 0), (100.0, 200.0, "H"));
        // H is 722 units wide.
        assert_eq!(at(&t, 1), (107.22, 200.0, "i"));
        assert_eq!(at(&t, 2), (100.0, 188.0, "A"));
        // A's 667 and the adjustment's 500 thousandths of 10.
        assert_eq!(at(&t, 3), (111.67, 188.0, "B"));
        // TD set the leading to 12; T* and ' each move down a line.
        assert_eq!(at(&t, 4), (100.0, 164.0, "C"));
        assert!((t.glyphs[0].end_x - 107.22).abs() < 1e-3 && t.glyphs[0].size == 10.0);
        assert!(t.problems.is_empty(), "{:?}", t.problems);
    }

    #[test]
    fn spacing_scale_rise_and_matrices() {
        let t = text(&[b"2 0 0 2 0 0 cm BT /F1 10 Tf 1 Tc 5 Tw 50 Tz 3 Ts 1 0 0 1 10 20 Tm (a b) Tj (c) Tj ET"]);
        assert_eq!(t.text, "a bc");
        assert_eq!(at(&t, 0), (20.0, 46.0, "a"));
        // a: (5.56 + 1) * 0.5 text units, doubled by the CTM.
        assert_eq!(at(&t, 1), (26.56, 46.0, " "));
        // The space: (2.78 + 1 + 5) * 0.5.
        assert_eq!(at(&t, 2), (35.34, 46.0, "b"));
        // The next show starts where the last one ended.
        assert_eq!(at(&t, 3), (41.9, 46.0, "c"));
        let t = text(&[b"BT /F1 12 Tf 10 TL 2 40 Td 1 2 (x) \" ET"]);
        assert_eq!(at(&t, 0), (2.0, 30.0, "x"));
    }

    #[test]
    fn forms_are_read_once_and_placed() {
        let (doc, p) = page(&[b"q 1 0 0 1 100 0 cm /Fm Do Q /Fm Do /Loop Do"], |doc, font| {
            let res = dict(vec![(b"Font", Object::Dict(dict(vec![(b"F1", Object::Ref(font))])))]);
            let fm = dict(vec![
                (b"Subtype", name(b"Form")),
                (b"Matrix", Object::Array([2, 0, 0, 2, 0, 0].map(Object::Int).to_vec())),
                (b"BBox", Object::Array([0, 0, 50, 50].map(Object::Int).to_vec())),
                (b"Resources", Object::Dict(res)),
            ]);
            let fm = stream(doc, fm, b"BT /F1 10 Tf 5 5 Td (x) Tj ET");
            let looped = Ref::new(doc.object_numbers().iter().max().unwrap() + 1, 0);
            let l = stream(doc, dict(vec![(b"Subtype", name(b"Form"))]), b"/Loop Do");
            assert_eq!(l, looped);
            let mut x = dict(vec![(b"Fm", Object::Ref(fm)), (b"Loop", Object::Ref(l))]);
            x.set(b"Missing", Object::Ref(Ref::new(999, 0)));
            let lres = dict(vec![(b"XObject", Object::Dict(x.clone()))]);
            let mut ld = dict(vec![(b"Subtype", name(b"Form")), (b"Resources", Object::Dict(lres))]);
            ld.set(b"BBox", Object::Array([0, 0, 1, 1].map(Object::Int).to_vec()));
            doc.set(l, Object::Stream(Box::new(Stream::new(ld, b"/Loop Do".to_vec()))));
            x
        });
        let cache = ResourceCache::default();
        let t = page_text(&doc, &cache, &p);
        assert_eq!(t.text, "xx");
        assert_eq!(at(&t, 0), (110.0, 10.0, "x"));
        assert_eq!(at(&t, 1), (10.0, 10.0, "x"));
        assert_eq!(t.glyphs[0].size, 20.0);
        assert!(t.problems.iter().any(|p| p.kind == ProblemKind::Recursion));
        // The model holds the form's list once and places it twice.
        let m = page_model(&doc, &cache, &p, Wants::ALL);
        let places = m.list(m.main).iter().filter(|i| i.kind == ItemKind::Place).count();
        assert!(places >= 2 && m.runs.len() == 1, "{places} {}", m.runs.len());
        assert_eq!(m.placed[0].list, m.placed[1].list);
    }

    #[test]
    fn actual_text_goes_to_the_first_glyph() {
        let t = text(&[b"BT /F1 10 Tf /Span <</ActualText <FEFF00660069>>> BDC (ab) Tj (c) Tj EMC (d) Tj ET"]);
        assert_eq!(t.text, "fid");
        let hows: Vec<How> = t.glyphs.iter().map(|g| g.how).collect();
        assert_eq!(hows, [How::ActualText, How::ActualText, How::ActualText, How::Encoding]);
        assert_eq!((t.glyph_text(&t.glyphs[0]), t.glyph_text(&t.glyphs[1])), ("fi", ""));
    }

    #[test]
    fn damage_is_skipped_not_fatal() {
        let t = text(&[b"BT /F1 10 Tf (a) Tj ) 1 2 Tj (b) Tj foo BX bar EX (c) Tj /F9 5 Tf (d) Tj 1 2 3 Td (e) Tj q BMC"]);
        assert_eq!(t.text, "abcde");
        let kinds: Vec<ProblemKind> = t.problems.iter().map(|p| p.kind).collect();
        for k in [ProblemKind::Garbage, ProblemKind::Operands, ProblemKind::UnknownOperator, ProblemKind::Resource, ProblemKind::Unbalanced]
        {
            assert!(kinds.contains(&k), "{k:?} in {kinds:?}");
        }
        // Unknown operators inside BX … EX are allowed.
        assert_eq!(kinds.iter().filter(|&&k| k == ProblemKind::UnknownOperator).count(), 1);
        // Extra operands: the last ones count.
        let t2 = text(&[b"BT /F1 10 Tf 1 2 3 Td (e) Tj ET"]);
        assert_eq!(at(&t2, 0), (2.0, 3.0, "e"));
        // A missing font: the text keeps its places in the stand-in font.
        assert!((t.glyphs[3].x - t.glyphs[2].end_x).abs() < 1e-3);
    }

    #[test]
    fn parts_join_and_keep_their_sources() {
        let (doc, p) = page(&[b"BT /F1 10 Tf (a) Tj", b"(b\\143) Tj ET"], |_, _| Dict::new());
        let m = page_model(&doc, &ResourceCache::default(), &p, Wants::ALL);
        assert_eq!(m.text, "abc");
        assert_eq!(m.sources.len(), 2);
        let (r0, r1) = (&m.runs[0], &m.runs[1]);
        let s0 = m.item_source(0).unwrap();
        let s1 = m.item_source(1).unwrap();
        assert_eq!((s0.stream, s0.start, s0.end), (0, 13, 19));
        assert_eq!((s1.stream, s1.start, s1.end), (1, 0, 10));
        assert_eq!((r0.glyphs.clone(), r1.glyphs.clone()), (0..1, 1..3));
        // Each glyph's code: `b` at 1, `\143` at 2 for four bytes, in the second part.
        assert_eq!((m.glyphs.source_start[1], m.glyphs.source_len[1]), (1, 1));
        assert_eq!((m.glyphs.source_start[2], m.glyphs.source_len[2]), (2, 4));
    }

    #[test]
    fn paths_clips_and_images() {
        let data: &[u8] =
            b"q 0 0 10 10 re W n 0 0 m 5 5 l S Q BI /W 2 /H 1 /BPC 8 /CS /G ID \x00\xff EI 1 0 0 RG 0 0 m 1 1 l 2 2 3 3 v h f";
        let (doc, p) = page(&[data], |_, _| Dict::new());
        let cache = ResourceCache::default();
        let m = page_model(&doc, &cache, &p, Wants::ALL);
        let kinds: Vec<ItemKind> = m.list(m.main).iter().map(|i| i.kind).collect();
        assert_eq!(kinds, [ItemKind::ClipPath, ItemKind::Path, ItemKind::PopClip, ItemKind::Image, ItemKind::Path]);
        assert!(m.problems.is_empty(), "{:?}", m.problems);
        let last = &m.paths[m.list(m.main)[4].index as usize];
        assert_eq!(
            &m.verbs[last.verbs.start as usize..last.verbs.end as usize],
            [dovo_page::model::Verb::Move, dovo_page::model::Verb::Line, dovo_page::model::Verb::Cubic, dovo_page::model::Verb::Close]
        );
        let s = m.states[m.list(m.main)[4].state as usize].clone();
        assert_eq!(
            (s.stroke.space, &m.values[s.stroke.components.start as usize..s.stroke.components.end as usize]),
            (DEVICE_RGB, &[1.0, 0.0, 0.0][..])
        );
        // Text only: no paths, images or clips built.
        let m = page_model(&doc, &cache, &p, Wants::TEXT);
        assert!(m.items.is_empty() && m.paths.is_empty() && m.points.is_empty());
    }
}
