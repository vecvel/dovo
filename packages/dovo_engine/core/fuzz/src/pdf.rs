//! The PDF object layer (`../pdf`).
//!
//! - `pdf_parser`: each input is PDF syntax. Every token is lexed (each one must move forward),
//!   then objects are parsed one after another; each one written out must parse back to an
//!   object that writes the same bytes. Indirect objects are read at every `obj` keyword (up to
//!   64), with the stream length repair.
//! - `pdf_xref`: each input is a file, opened as the platform layers do (cross-reference read
//!   or rebuilt by the repair scan): the page tree and every page, every object and stream (16 MB
//!   a stream), the document information, outline, embedded files and XMP.
//! - `pdf_filters`: the first byte picks a filter (Flate, LZW with either EarlyChange, ASCIIHex,
//!   ASCII85, RunLength, a chain of two, or a picture coding passed through) and the next three a
//!   predictor, colours, depth and columns; the rest is decoded with a 1 MB limit, which the
//!   output may not pass. Flate also encodes the rest, which must decode back unchanged.
//! - `pdf_crypt`: the first byte's low bit picks the mode. A file: opened with no password and
//!   with `user` and `owner`; whatever opens is read whole (strings and streams decrypted). Or
//!   structured: two passwords, permissions and a seed make an AES-256 handler, which must open
//!   with either password (the owner's with every permission), refuse a wrong one, and decrypt
//!   what it encrypts.
//! - `pdf_write`: each input is a file; the last byte picks page edits (turn, duplicate, move,
//!   remove, change a box) and the write options. An incremental save must keep the original as
//!   its prefix and a full save (tables or streams, object streams, compression, AES-256) must
//!   reopen with the pages the edited document shows.
//! - `pdf_content`: the first byte picks what the sink wants; the rest, cut at the first two zero
//!   bytes, is a page's content stream and a form's. The page has a font of every kind (a
//!   standard font, a composite one with a Unicode map, a Type 3 one), the form (which may call
//!   itself), an image, a graphics state, colour spaces, a pattern, a shading and marked-content
//!   properties. The page is read three ways (text only, the model with what the byte picks, the
//!   whole model): the text must be the same each time, and every item's and glyph's source
//!   must lie inside its stream.

use std::collections::HashMap;
use std::sync::Arc;

use dovo_page::Wants;
use dovo_page::model::{ItemKind, SourceKind};
use dovo_pdf::content::{ResourceCache, page_model, page_text};

use dovo_pdf::crypt::{Method, Permissions, Rng, Security};
use dovo_pdf::filter::{self, Filter};
use dovo_pdf::lexer::Lexer;
use dovo_pdf::parser::{self, Owner, Parser};
use dovo_pdf::write::push_object;
use dovo_pdf::{BoxKind, Dict, Document, Encryption, Limits, Name, Object, Rect, Ref, Stream, WriteOptions, xref};

/// The PDF targets.
pub const PDF_TARGETS: &[&str] = &["pdf_parser", "pdf_xref", "pdf_filters", "pdf_crypt", "pdf_write", "pdf_content"];

/// Bytes one decoded stream may hold here.
const STREAM_LIMIT: usize = 16 << 20;
/// Objects read per document.
const OBJECTS: usize = 20_000;

/// Runs one input of PDF target `name`.
pub fn fuzz_pdf(name: &str, data: &[u8]) {
    match name {
        "pdf_parser" => fuzz_parser(data),
        "pdf_xref" => fuzz_xref(data),
        "pdf_filters" => fuzz_filters(data),
        "pdf_crypt" => fuzz_crypt(data),
        "pdf_write" => fuzz_write(data),
        "pdf_content" => fuzz_content(data),
        _ => panic!("unknown pdf target {name}"),
    }
}

fn owner(data: &[u8]) -> Owner {
    Arc::new(data.to_vec())
}

fn written(o: &Object) -> Vec<u8> {
    let mut out = Vec::new();
    push_object(&mut out, o);
    out
}

fn fuzz_parser(data: &[u8]) {
    let mut lx = Lexer::new(data);
    let mut last = 0;
    while lx.next_token().is_some() {
        assert!(lx.pos() > last || lx.pos() == data.len(), "the lexer didn't move forward at {last}");
        last = lx.pos();
    }
    let mut p = Parser::new(data);
    for _ in 0..4096 {
        let start = p.lexer().pos();
        let Ok(o) = p.object() else { break };
        let bytes = written(&o);
        let back = Parser::new(&bytes)
            .object()
            .unwrap_or_else(|e| panic!("written object doesn't parse ({e:?}): {:?}", String::from_utf8_lossy(&bytes)));
        assert_eq!(written(&back), bytes, "object doesn't write the same twice");
        if p.lexer().pos() <= start {
            break;
        }
    }
    let file = owner(data);
    let mut from = 0;
    for _ in 0..64 {
        let Some(at) = parser::find(data, b"obj", from) else { break };
        from = at + 3;
        // The object header starts two numbers back; read from a little before.
        let _ = parser::indirect(&file, at.saturating_sub(24), &mut |_| None);
        let _ = parser::indirect(&file, at.saturating_sub(24), &mut |r| Some(r.num as i64));
    }
}

/// Reads all a document shows: pages, objects, streams, metadata.
fn read_all(doc: &Document) {
    let _ = doc.version();
    if let Ok(pages) = doc.pages() {
        for (i, p) in pages.iter().enumerate().take(512) {
            assert!(p.media_box.width() >= 0.0 && p.media_box.height() >= 0.0);
            assert!(p.rotate % 90 == 0 && p.rotate < 360);
            let _ = doc.page_annotations(i);
        }
    }
    for n in doc.object_numbers().into_iter().take(OBJECTS) {
        if let Ok(o) = doc.get(Ref::new(n, 0))
            && let Object::Stream(s) = &*o
            && let Ok(d) = doc.decode_stream(s)
        {
            assert!(d.data.len() <= STREAM_LIMIT, "stream decoded past its limit");
        }
    }
    let _ = doc.info();
    let _ = doc.outline();
    let _ = doc.xmp();
    if let Ok(files) = doc.embedded_files() {
        for f in files.iter().take(16) {
            let _ = doc.embedded_file_data(f);
        }
    }
    let _ = doc.acroform_dict();
}

fn name(n: &[u8]) -> Object {
    Object::Name(Name::new(n))
}

fn dict(entries: &[(&[u8], Object)]) -> Dict {
    let mut d = Dict::new();
    for (k, v) in entries {
        d.set(*k, v.clone());
    }
    d
}

fn numbers(v: &[f64]) -> Object {
    Object::Array(v.iter().map(|&n| Object::Real(n)).collect())
}

/// A page with every kind of resource; its contents and its form's are the given streams.
/// Returns the document and the page's and the form's references.
fn content_page(page: &[u8], form: &[u8]) -> (Document, Ref, Ref) {
    let mut doc = Document::new();
    let helvetica = doc.add(Object::Dict(dict(&[(b"Subtype", name(b"Type1")), (b"BaseFont", name(b"Helvetica"))])));
    let to_unicode = doc.add(Object::from(Stream::new(
        Dict::new(),
        b"1 begincodespacerange <0000> <FFFF> endcodespacerange 1 beginbfrange <0001> <0005> <0041> endbfrange".to_vec(),
    )));
    let cid_font = dict(&[
        (b"Subtype", name(b"CIDFontType2")),
        (b"BaseFont", name(b"Fuzz")),
        (b"W", Object::Array(vec![Object::Int(1), numbers(&[500.0, 600.0])])),
        (b"DW", Object::Int(1000)),
    ]);
    let composite = doc.add(Object::Dict(dict(&[
        (b"Subtype", name(b"Type0")),
        (b"Encoding", name(b"Identity-V")),
        (b"DescendantFonts", Object::Array(vec![Object::Dict(cid_font)])),
        (b"ToUnicode", Object::Ref(to_unicode)),
    ])));
    let glyph = doc.add(Object::from(Stream::new(Dict::new(), b"500 0 d0 0 0 m 100 100 l f".to_vec())));
    let type3 = doc.add(Object::Dict(dict(&[
        (b"Subtype", name(b"Type3")),
        (b"FontMatrix", numbers(&[0.001, 0.0, 0.0, 0.001, 0.0, 0.0])),
        (b"FontBBox", numbers(&[0.0, 0.0, 100.0, 100.0])),
        (b"CharProcs", Object::Dict(dict(&[(b"a", Object::Ref(glyph))]))),
        (b"Encoding", Object::Dict(dict(&[(b"Differences", Object::Array(vec![Object::Int(97), name(b"a")]))]))),
        (b"FirstChar", Object::Int(97)),
        (b"LastChar", Object::Int(97)),
        (b"Widths", numbers(&[500.0])),
    ])));
    let image = doc.add(Object::from(Stream::new(
        dict(&[
            (b"Subtype", name(b"Image")),
            (b"Width", Object::Int(1)),
            (b"Height", Object::Int(1)),
            (b"BitsPerComponent", Object::Int(8)),
            (b"ColorSpace", name(b"DeviceGray")),
        ]),
        vec![128],
    )));
    let shading = doc.add(Object::Dict(dict(&[
        (b"ShadingType", Object::Int(2)),
        (b"ColorSpace", name(b"DeviceRGB")),
        (b"Coords", numbers(&[0.0, 0.0, 1.0, 0.0])),
        (
            b"Function",
            Object::Dict(dict(&[
                (b"FunctionType", Object::Int(2)),
                (b"Domain", numbers(&[0.0, 1.0])),
                (b"C0", numbers(&[0.0, 0.0, 0.0])),
                (b"C1", numbers(&[1.0, 1.0, 1.0])),
                (b"N", Object::Int(1)),
            ])),
        ),
    ])));
    let pattern = doc.add(Object::Dict(dict(&[(b"PatternType", Object::Int(2)), (b"Shading", Object::Ref(shading))])));
    let resources = Ref::new(doc.object_numbers().iter().max().map_or(1, |n| n + 1), 0);
    let fm = doc.add(Object::from(Stream::new(
        dict(&[
            (b"Subtype", name(b"Form")),
            (b"BBox", numbers(&[0.0, 0.0, 100.0, 100.0])),
            (b"Matrix", numbers(&[0.5, 0.0, 0.0, 0.5, 10.0, 10.0])),
            (b"Resources", Object::Ref(resources)),
            (b"Group", Object::Dict(dict(&[(b"S", name(b"Transparency")), (b"I", Object::Bool(true))]))),
        ]),
        form.to_vec(),
    )));
    let res = dict(&[
        (b"Font", Object::Dict(dict(&[(b"F1", Object::Ref(helvetica)), (b"F2", Object::Ref(composite)), (b"F3", Object::Ref(type3))]))),
        (b"XObject", Object::Dict(dict(&[(b"Fm0", Object::Ref(fm)), (b"Im0", Object::Ref(image))]))),
        (
            b"ExtGState",
            Object::Dict(dict(&[(
                b"GS0",
                Object::Dict(dict(&[
                    (b"Font", Object::Array(vec![Object::Ref(helvetica), Object::Int(12)])),
                    (b"CA", Object::Real(0.5)),
                    (b"BM", name(b"Multiply")),
                    (b"SMask", name(b"None")),
                    (b"D", Object::Array(vec![numbers(&[2.0, 1.0]), Object::Int(0)])),
                ])),
            )])),
        ),
        (
            b"ColorSpace",
            Object::Dict(dict(&[(
                b"CS0",
                Object::Array(vec![name(b"Indexed"), name(b"DeviceRGB"), Object::Int(1), Object::String(vec![0, 0, 0, 255, 255, 255])]),
            )])),
        ),
        (b"Pattern", Object::Dict(dict(&[(b"P0", Object::Ref(pattern))]))),
        (b"Shading", Object::Dict(dict(&[(b"Sh0", Object::Ref(shading))]))),
        (
            b"Properties",
            Object::Dict(dict(&[(
                b"MC0",
                Object::Dict(dict(&[(b"ActualText", Object::String(b"x".to_vec())), (b"MCID", Object::Int(3))])),
            )])),
        ),
    ]);
    doc.set(resources, Object::Dict(res));
    let contents = doc.add(Object::from(Stream::new(Dict::new(), page.to_vec())));
    doc.insert_page(0, dict(&[(b"Contents", Object::Ref(contents)), (b"Resources", Object::Ref(resources))])).expect("a page goes in");
    (doc, contents, fm)
}

fn fuzz_content(data: &[u8]) {
    let Some((&pick, rest)) = data.split_first() else { return };
    let (page, form) = match rest.windows(2).position(|w| w == [0, 0]) {
        Some(i) => (&rest[..i], &rest[i + 2..]),
        None => (rest, &b"BT /F1 9 Tf (form) Tj ET"[..]),
    };
    let (doc, contents, fm) = content_page(page, form);
    let Ok(p) = doc.page(0) else { return };
    let cache = ResourceCache::default();
    let lengths: HashMap<u64, usize> = [(cache.id(contents) as u64, page.len()), (cache.id(fm) as u64, form.len())].into_iter().collect();
    let text = page_text(&doc, &cache, &p);
    let wants = [Wants::TEXT, Wants::TEXT | Wants::SOURCE, Wants::ALL, Wants::PATHS | Wants::STYLE, Wants::TEXT | Wants::STRUCTURE]
        [pick as usize % 5];
    for m in [page_model(&doc, &cache, &p, wants), page_model(&doc, &cache, &p, Wants::ALL)] {
        if m.text != text.text {
            assert!(!wants.has(Wants::TEXT), "the text depends on what the sink wants: {:?} / {:?}", m.text, text.text);
            continue;
        }
        let stream_len = |s: u32| {
            let st = m.sources[s as usize];
            assert!(matches!(st.kind, SourceKind::Content | SourceKind::Form));
            lengths[&st.id]
        };
        for (i, item) in m.items.iter().enumerate() {
            let Some(src) = m.item_source(i) else { continue };
            if src == Default::default() {
                continue;
            }
            let len = stream_len(src.stream);
            assert!(src.start <= src.end && src.end as usize <= len, "item source {src:?} past its stream ({len})");
            if item.kind == ItemKind::Text {
                let run = &m.runs[item.index as usize];
                for g in run.glyphs.start as usize..run.glyphs.end as usize {
                    let end = m.glyphs.source_start[g] as usize + m.glyphs.source_len[g] as usize;
                    assert!(end <= len && m.glyphs.source_start[g] >= src.start, "glyph source past its stream");
                }
            }
        }
    }
}

fn open(data: &[u8], password: &str) -> Option<Document> {
    let mut doc = Document::open(data.to_vec(), password).ok()?;
    doc.set_limits(Limits { stream: STREAM_LIMIT });
    Some(doc)
}

fn fuzz_xref(data: &[u8]) {
    let _ = xref::rebuild(&owner(data));
    if let Some(doc) = open(data, "") {
        read_all(&doc);
    }
}

fn fuzz_filters(data: &[u8]) {
    let [pick, a, b, c, rest @ ..] = data else { return };
    let names: [&[u8]; 6] = [b"FlateDecode", b"LZWDecode", b"ASCIIHexDecode", b"ASCII85Decode", b"RunLengthDecode", b"DCTDecode"];
    let mut params = Dict::new();
    if a & 0x80 != 0 {
        let predictor = [2, 10, 11, 12, 13, 14, 15][(a & 7) as usize % 7];
        params.set(b"Predictor", Object::Int(predictor));
        params.set(b"Colors", Object::Int(1 + (a >> 3 & 3) as i64));
        params.set(b"BitsPerComponent", Object::Int([1, 2, 4, 8, 16][(b & 7) as usize % 5]));
        params.set(b"Columns", Object::Int(1 + *c as i64));
    }
    if a & 0x40 != 0 {
        params.set(b"EarlyChange", Object::Int(0));
    }
    let first = Filter::new(names[(pick % 6) as usize], params);
    let chain = if pick & 0x80 != 0 { vec![Filter::new(names[(pick >> 3 & 3) as usize + 2], Dict::new()), first] } else { vec![first] };
    const LIMIT: usize = 1 << 20;
    if let Ok(d) = filter::decode(rest, &chain, LIMIT) {
        assert!(d.data.len() <= LIMIT, "decoded past the limit");
    }
    if pick % 6 == 0 && rest.len() <= 64 << 10 {
        let packed = filter::codecs::flate_encode(rest);
        assert_eq!(filter::codecs::flate(&packed, LIMIT).expect("our own Flate data decodes"), rest);
    }
}

fn fuzz_crypt(data: &[u8]) {
    let [mode, rest @ ..] = data else { return };
    if mode & 1 == 0 {
        for pw in ["", "user", "owner"] {
            if let Some(doc) = open(rest, pw) {
                read_all(&doc);
                if doc.security().is_none() {
                    break;
                }
            }
        }
        return;
    }
    // Structured: user length, owner length, permissions (2), flags, then passwords and seed.
    let [ul, ol, p0, p1, flags, rest @ ..] = rest else { return };
    let (ul, ol) = ((*ul % 40) as usize, (*ol % 40) as usize);
    if rest.len() < ul + ol {
        return;
    }
    let text = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
    let (user, owner_pw) = (text(&rest[..ul]), text(&rest[ul..ul + ol]));
    let seed = &rest[ul + ol..];
    let perms = Permissions(u32::from_le_bytes([*p0, *p1, 0, 0]) & Permissions::ALL.0);
    let mut rng = Rng::new(seed);
    let (made, dict) = Security::new_aes256(&user, &owner_pw, perms, flags & 1 != 0, &mut rng);
    let id0 = b"0123456789abcdef";
    let as_user = Security::open(&dict, id0, &user).expect("the user password opens");
    // An empty owner password is the user password.
    let owner_pw = if owner_pw.is_empty() { user.clone() } else { owner_pw };
    let as_owner = Security::open(&dict, id0, &owner_pw).expect("the owner password opens");
    assert!(as_owner.owner);
    assert_eq!(as_user.encrypt_metadata, flags & 1 != 0);
    if !as_user.owner {
        assert_eq!(as_user.permissions.0 & Permissions::ALL.0, perms.0);
    }
    let wrong = format!("{user}{owner_pw}x");
    if wrong != user && wrong != owner_pw {
        assert!(Security::open(&dict, id0, &wrong).is_err(), "a wrong password opened");
    }
    let id = Ref::new(7, 0);
    let plain = seed.get(..seed.len().min(4096)).unwrap_or_default();
    for sec in [&made, &as_user, &as_owner] {
        let sealed = made.encrypt(id, Method::Aes256, plain, &mut rng);
        assert_eq!(sec.decrypt(id, Method::Aes256, &sealed), plain);
    }
    // Damaged ciphertext must only give bytes back.
    let _ = as_user.decrypt(id, Method::Aes256, seed);
    let _ = as_user.decrypt(id, Method::Rc4, seed);
    let _ = as_user.decrypt(id, Method::Aes128, seed);
}

fn fuzz_write(data: &[u8]) {
    let Some((&ops, file)) = data.split_last() else { return };
    let Some(mut doc) = open(file, "") else { return };
    let count = doc.page_count().unwrap_or(0);
    if count > 0 {
        let i = ops as usize % count;
        let _ = match ops >> 5 {
            0 => doc.rotate_page(i, 90),
            1 => doc.duplicate_page(i, count).map(|_| ()),
            2 => doc.move_page(i, 0),
            3 => doc.remove_page(i),
            4 => doc.set_page_box(i, BoxKind::Crop, Some(Rect::new(0.0, 0.0, 100.0, 100.0))),
            _ => Ok(()),
        };
    }
    let pages = doc.pages().ok().map(|p| p.into_iter().map(|p| (p.media_box, p.crop_box, p.rotate)).collect::<Vec<_>>());
    if let Ok(out) = doc.save_incremental() {
        assert!(out.starts_with(file), "the original isn't a prefix of its incremental update");
        assert!(Document::open(out, "").is_ok(), "an incremental update doesn't reopen");
    }
    let opts = WriteOptions {
        object_streams: ops & 1 != 0,
        xref_stream: ops & 2 != 0,
        compress: ops & 4 != 0,
        encryption: if ops & 8 != 0 {
            Encryption::Aes256 { user: "u".into(), owner: "o".into(), permissions: Permissions::ALL, encrypt_metadata: ops & 16 != 0 }
        } else {
            Encryption::None
        },
        seed: vec![ops],
    };
    if let Ok(out) = doc.save_full(&opts) {
        let back = Document::open(out, if ops & 8 != 0 { "u" } else { "" }).expect("a full save reopens");
        assert!(!back.repaired(), "a full save needed repair");
        let again = back.pages().ok().map(|p| p.into_iter().map(|p| (p.media_box, p.crop_box, p.rotate)).collect::<Vec<_>>());
        if pages.is_some() {
            assert_eq!(again, pages, "a full save shows other pages");
        }
    }
}

/// Seeds made with our own writer: (target, input) for the structured `pdf_crypt` mode, and whole
/// files (`make_seeds` feeds them to every PDF target): a three-page document written with a
/// classic table, with object and cross-reference streams, encrypted with AES-256 (with and
/// without a user password) and with an incremental update.
pub fn synth_seeds() -> (Vec<(&'static str, Vec<u8>)>, Vec<Vec<u8>>) {
    let mut doc = Document::new();
    for (i, (w, h)) in [(612.0, 792.0), (595.0, 842.0), (842.0, 595.0)].into_iter().enumerate() {
        let content = format!("BT /F1 12 Tf 72 720 Td (Page {}) Tj ET 0 0 m {w} {h} l S", i + 1);
        let contents = doc.add(Object::from(Stream::new(Dict::new(), content.into_bytes())));
        let mut page = Dict::new();
        page.set(b"MediaBox", Rect::new(0.0, 0.0, w, h).to_object());
        page.set(b"Contents", Object::Ref(contents));
        doc.insert_page(i, page).expect("a page goes in");
    }
    doc.rotate_page(2, 90).expect("the page turns");
    doc.set_info(b"Title", Some(Object::String(b"Seed".to_vec()))).expect("the title goes in");
    doc.set_info(b"Creator", Some(Object::Name(Name::new(b"Dovo")))).expect("the creator goes in");
    let save = |doc: &Document, opts: WriteOptions| doc.save_full(&opts).expect("our own document saves");
    let aes = |user: &str| Encryption::Aes256 {
        user: user.into(),
        owner: "owner".into(),
        permissions: Permissions(Permissions::ALL.0 & !4),
        encrypt_metadata: true,
    };
    let plain = save(&doc, WriteOptions { compress: true, ..WriteOptions::default() });
    let mut files = vec![
        plain.clone(),
        save(&doc, WriteOptions { object_streams: true, xref_stream: true, compress: true, ..WriteOptions::default() }),
        save(&doc, WriteOptions { compress: true, encryption: aes("user"), seed: vec![1; 32], ..WriteOptions::default() }),
        save(&doc, WriteOptions { object_streams: true, encryption: aes(""), seed: vec![2; 32], ..WriteOptions::default() }),
    ];
    let mut edited = Document::open(plain, "").expect("our own file opens");
    edited.rotate_page(0, 90).expect("the page turns");
    files.push(edited.save_incremental().expect("an update saves"));
    // Structured: user and owner password lengths, permissions, flags, the passwords, a seed.
    let mut crypt = vec![1, 4, 5, 0xFC, 0x0F, 1];
    crypt.extend_from_slice(b"userowner");
    crypt.extend((0..64u8).map(|i| i.wrapping_mul(37)));
    let content: [&[u8]; 4] = [
        b"\x02q 1 0 0 1 72 720 cm BT /F1 12 Tf (Hello) Tj 0 -14 TD [(W) 120 (orld)] TJ T* (again) ' ET Q",
        b"\x02/MC0 BDC BT /F2 10 Tf <000100020003> Tj ET EMC /Span <</ActualText (fi)>> BDC BT /F3 8 Tf (aa) Tj ET EMC\x00\x00/Fm0 Do",
        b"\x03/GS0 gs /CS0 cs 1 sc 0 0 100 100 re W n /P0 scn 0 0 m 50 50 l 10 0 20 30 40 50 c h B* /Sh0 sh /Im0 Do BI /W 2 /H 1 /BPC 8 /CS /G ID \x00\xff EI q /Fm0 Do Q",
        b"\x00BT /F1 12 Tf (a) Tj ) 1 2 Tj foo BX bar EX /F9 5 Tf (b) Tj q q BMC",
    ];
    let mut inputs = vec![("pdf_crypt", crypt)];
    inputs.extend(content.iter().map(|c| ("pdf_content", c.to_vec())));
    (inputs, files)
}
