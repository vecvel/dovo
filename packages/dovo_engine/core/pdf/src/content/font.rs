//! Fonts as a PDF uses them (ISO 32000-2 §9.5–§9.10): how a string's bytes split into codes, the
//! glyph and width of each code, and its Unicode.
//!
//! Unicode is found in the order of the page model's design (§5.3); the marked content's
//! replacement text, the first step, is the interpreter's:
//! 2. the font's ToUnicode map;
//! 3. the encoding: glyph names through the glyph list, the predefined Unicode CMaps;
//! 4. the embedded font program's own tables: its character map read backwards, its glyph names.
//!
//! What a font program is parsed for here is done once, when the font is loaded.

use std::borrow::Cow;

use dovo_font::cff::Cff;
use dovo_font::font::Outlines;
use dovo_font::glyph_names;
use dovo_font::type1::Type1;
use dovo_page::How;

use super::encoding::{self, Table};
use crate::cmap::CMap;
use crate::document::Document;
use crate::error::{Error, Result};
use crate::object::{Dict, Object};

/// One code's glyph and metrics.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct GlyphInfo {
    pub gid: u16,
    /// Horizontal advance in text space units for a font size of 1.
    pub width: f32,
    /// Vertical writing: the vertical advance and the position vector (vx, vy), likewise.
    pub vertical: Option<[f32; 3]>,
}

/// A font's embedded program, parsed.
enum Program<'a> {
    Type1(Box<Type1>),
    Cff(Box<Cff<'a>>),
    Sfnt(Box<dovo_font::Font<'a>>),
}

impl Program<'_> {
    /// Parses `data` as the kind `hint` names, else as whatever it looks like.
    fn parse(data: &[u8], hint: Option<dovo_font::container::Kind>) -> Option<Program<'_>> {
        use dovo_font::container::Kind;
        let kind = dovo_font::container::detect(data).or(hint)?;
        match kind {
            Kind::Type1 => Type1::parse(data).ok().map(|t| Program::Type1(Box::new(t))),
            Kind::Cff => Cff::parse(data).ok().map(|c| Program::Cff(Box::new(c))),
            Kind::TrueType | Kind::OpenTypeCff | Kind::Collection => {
                dovo_font::Font::parse(data, 0).ok().map(|f| Program::Sfnt(Box::new(f)))
            }
            Kind::Woff | Kind::Woff2 => None,
        }
    }

    /// The name of glyph `gid` in the program.
    fn glyph_name(&self, gid: u16) -> Option<Cow<'_, str>> {
        match self {
            Program::Type1(t) => t.glyph_name(gid).map(Cow::Borrowed),
            Program::Cff(c) => c.glyph_name(gid).map(Cow::Borrowed),
            Program::Sfnt(f) => f.glyph_name(gid).map(Cow::Owned),
        }
    }

    /// The advance of glyph `gid` in text space units for size 1.
    fn advance(&self, gid: u16) -> Option<f32> {
        match self {
            Program::Type1(t) => t.width(gid).ok().map(|w| (w * t.font_matrix[0]) as f32),
            Program::Cff(c) => c.width(gid).ok().map(|w| w * c.font_matrix[0] as f32),
            Program::Sfnt(f) => f.advance(gid, &[]).ok().map(|w| w / f.units_per_em().max(1) as f32),
        }
    }

    fn sfnt(&self) -> Option<&dovo_font::Font<'_>> {
        match self {
            Program::Sfnt(f) => Some(f),
            _ => None,
        }
    }

    fn cff(&self) -> Option<&Cff<'_>> {
        match self {
            Program::Cff(c) => Some(c),
            Program::Sfnt(f) => match f.outlines() {
                Outlines::Cff(c) => Some(c),
                _ => None,
            },
            _ => None,
        }
    }
}

/// The font's program bytes from its descriptor, and the kind the key names.
fn program_bytes(doc: &Document, desc: &Dict) -> Option<(Vec<u8>, Option<dovo_font::container::Kind>)> {
    use dovo_font::container::Kind;
    for (key, kind) in [(&b"FontFile"[..], Some(Kind::Type1)), (b"FontFile2", Some(Kind::TrueType)), (b"FontFile3", None)] {
        let Some(o) = desc.get(key) else { continue };
        let Ok(Object::Stream(s)) = doc.resolve(o) else { continue };
        let kind = kind.or_else(|| match s.dict.get_name(b"Subtype") {
            Some(b"Type1C" | b"CIDFontType0C") => Some(Kind::Cff),
            Some(b"OpenType") => Some(Kind::OpenTypeCff),
            _ => None,
        });
        if let Ok(d) = doc.decode_stream(&s) {
            return Some((d.data, kind));
        }
    }
    None
}

/// Per code of a simple font.
struct Simple {
    gid: [u16; 256],
    width: [f32; 256],
    /// Every code's Unicode back to back; code `c`'s runs from `starts[c]` to `starts[c + 1]`.
    text: String,
    starts: [u32; 257],
    how: [How; 256],
}

/// A composite (Type 0) font.
struct Composite {
    encoding: CMap,
    /// CID to glyph: none for identity.
    cid_to_gid: Option<Vec<u16>>,
    /// CID-keyed CFF: its charset maps CIDs.
    cff_cids: Option<Vec<(u16, u16)>>,
    /// (first CID, last CID, width), sorted.
    widths: Vec<(u32, u32, f32)>,
    default_width: f32,
    /// (first CID, last CID, [w1y, vx, vy]), sorted.
    v_widths: Vec<(u32, u32, [f32; 3])>,
    default_v: [f32; 2],
    /// Glyph to character from the embedded program's character map (step 4), sorted.
    gid_chars: Vec<(u16, char)>,
}

enum Kind {
    Simple(Box<Simple>),
    Composite(Box<Composite>),
}

/// A font, ready for text.
pub(crate) struct PdfFont {
    kind: Kind,
    to_unicode: Option<CMap>,
    pub vertical: bool,
    /// What it holds, for the resource cache's budget.
    pub bytes: usize,
}

impl PdfFont {
    /// Loads a font dictionary.
    pub(crate) fn load(doc: &Document, dict: &Dict) -> Result<PdfFont> {
        let name = dict.get_name(b"BaseFont").map(|n| String::from_utf8_lossy(n).into_owned()).unwrap_or_default();
        let to_unicode = dict.get(b"ToUnicode").and_then(|o| match doc.resolve(o).ok()? {
            Object::Stream(s) => CMap::parse(&doc.decode_stream(&s).ok()?.data, &mut |n| CMap::predefined(n)).ok(),
            Object::Name(n) => CMap::predefined(n.as_bytes()),
            _ => None,
        });
        match dict.get_name(b"Subtype") {
            Some(b"Type0") => Self::load_composite(doc, dict, to_unicode),
            _ => Self::load_simple(doc, dict, name, to_unicode),
        }
    }

    fn load_simple(doc: &Document, dict: &Dict, name: String, to_unicode: Option<CMap>) -> Result<PdfFont> {
        let subtype = dict.get_name(b"Subtype").unwrap_or(b"Type1");
        let type3 = subtype == b"Type3";
        let desc = dict.get(b"FontDescriptor").and_then(|d| doc.resolve_dict(d).ok().flatten()).unwrap_or_default();
        let flags = desc.get_int(b"Flags").unwrap_or(0);
        let symbolic = flags & 4 != 0 && flags & 32 == 0;
        let bytes = if type3 { None } else { program_bytes(doc, &desc) };
        let program = bytes.as_ref().and_then(|(b, k)| Program::parse(b, *k));
        let std14 = if program.is_none() && !type3 { dovo_font::std14::find(&name) } else { None };
        let dingbats = std14.is_some_and(|f| f.name == "ZapfDingbats");
        let truetype = matches!(program, Some(Program::Sfnt(_))) || (program.is_none() && subtype == b"TrueType");

        // Glyph names by code: the base encoding, then the differences.
        let builtin = |code: usize| -> Option<Cow<'static, str>> {
            match &program {
                Some(Program::Type1(t)) => t.encoding.get(code).cloned().flatten().map(Cow::Owned),
                Some(p @ Program::Cff(_)) => {
                    p.cff().and_then(|c| c.glyph_for_code(code as u8).and_then(|g| c.glyph_name(g))).map(|s| Cow::Owned(s.to_string()))
                }
                _ => None,
            }
        };
        let mut names: Vec<Option<Cow<'static, str>>> = vec![None; 256];
        let enc = dict.get(b"Encoding").map(|e| doc.resolve(e).unwrap_or(Object::Null));
        let (base_name, differences) = match &enc {
            Some(Object::Name(n)) => (Some(n.as_bytes().to_vec()), None),
            Some(Object::Dict(d)) => (d.get_name(b"BaseEncoding").map(<[u8]>::to_vec), d.get_array(b"Differences").map(<[Object]>::to_vec)),
            _ => (None, None),
        };
        let table: Option<&Table> = match base_name.as_deref().and_then(encoding::named_table) {
            Some(t) => Some(t),
            None if type3 => None,
            None if std14.is_some_and(|f| f.name == "Symbol") || dingbats => Some(encoding::symbolic_table(dingbats)),
            None if program.is_some() && !truetype => None,
            // A nonsymbolic TrueType font's table starts from the standard encoding (§9.6.5.4).
            None if symbolic => None,
            None => Some(encoding::standard_table()),
        };
        for (code, n) in names.iter_mut().enumerate() {
            *n = match table {
                Some(t) => t[code].map(Cow::Borrowed),
                None => builtin(code),
            };
        }
        if let Some(diffs) = differences {
            let mut code = 0usize;
            for o in diffs {
                match doc.resolve(&o).unwrap_or(Object::Null) {
                    Object::Int(c) => code = c.clamp(0, 256) as usize,
                    Object::Real(c) => code = (c as i64).clamp(0, 256) as usize,
                    Object::Name(n) if code < 256 => {
                        names[code] = Some(Cow::Owned(String::from_utf8_lossy(n.as_bytes()).into_owned()));
                        code += 1;
                    }
                    _ => {}
                }
            }
        }

        // Glyphs.
        let mut gid = [0u16; 256];
        for code in 0..256 {
            let name = names[code].as_deref();
            gid[code] = match &program {
                _ if type3 => code as u16,
                Some(Program::Type1(t)) => name.and_then(|n| t.glyph_by_name(n)).or_else(|| t.glyph_for_code(code as u8)).unwrap_or(0),
                Some(Program::Cff(c)) => name.and_then(|n| c.glyph_by_name(n)).or_else(|| c.glyph_for_code(code as u8)).unwrap_or(0),
                Some(Program::Sfnt(f)) => truetype_glyph(f, code as u8, name, symbolic),
                None => 0,
            };
        }

        // Widths: the dictionary's, else the standard font's metrics, else the program's.
        let font_matrix =
            if type3 { dict.get_array(b"FontMatrix").and_then(|m| m.first()).and_then(Object::as_f64).unwrap_or(0.001) } else { 0.001 };
        let missing = desc.get_f64(b"MissingWidth").unwrap_or(0.0);
        let mut width = [f32::NAN; 256];
        let widths = dict.get(b"Widths").and_then(|w| doc.resolve(w).ok()).filter(|w| w.as_array().is_some());
        if let Some(w) = &widths {
            let first = dict.get_int(b"FirstChar").unwrap_or(0).clamp(0, 255) as usize;
            if let Some(w) = w.as_array() {
                for (i, v) in w.iter().enumerate().take(256 - first) {
                    width[first + i] = (doc.resolve(v).ok().and_then(|v| v.as_f64()).unwrap_or(missing) * font_matrix) as f32;
                }
            }
        }
        for code in 0..256 {
            if !width[code].is_nan() {
                continue;
            }
            // With a widths array, a code outside it has the missing width (§9.6.2.1).
            if widths.is_some() {
                width[code] = (missing * font_matrix) as f32;
                continue;
            }
            let name = names[code].as_deref();
            width[code] = std14
                .and_then(|f| f.width(name?).map(|w| w as f32 / 1000.0))
                .or_else(|| program.as_ref().and_then(|p| p.advance(gid[code])).filter(|_| gid[code] != 0 || name.is_some()))
                .unwrap_or((missing * font_matrix) as f32);
        }

        // Unicode by code.
        let mut text = String::new();
        let mut starts = [0u32; 257];
        let mut how = [How::None; 256];
        for code in 0..256 {
            starts[code] = text.len() as u32;
            let name = names[code].as_deref();
            // A ToUnicode entry of U+0000 alone, as some writers give unmapped glyphs, maps nothing.
            if let Some(u) = to_unicode.as_ref().and_then(|m| m.unicode(code as u32, 1)).filter(|u| u != "\0") {
                text.push_str(&u);
                how[code] = How::ToUnicode;
            } else if let Some(c) = name.and_then(|n| name_to_unicode(n, dingbats)) {
                text.extend(c);
                how[code] = How::Encoding;
            } else if let Some(c) = program.as_ref().and_then(|p| program_unicode(p, gid[code], code as u8, symbolic)) {
                text.push_str(&c);
                how[code] = How::FontCmap;
            } else if let Some(c) = name.filter(|n| numbered_name(n) == Some(code)).and_then(|_| {
                // A name that only numbers the code (`g65`, `a224`, as TeX's Type 3 fonts write
                // them) says nothing more than the code: read it as ASCII in the standard
                // encoding, and from 0xA0 as Latin-1, where TeX's 8-bit text encoding agrees.
                let table = if code >= 0xA0 { encoding::win_ansi_table() } else { encoding::standard_table() };
                table[code].and_then(|n| name_to_unicode(n, false)).filter(|_| !(0x80..0xA0).contains(&code))
            }) {
                text.extend(c);
                how[code] = How::Encoding;
            } else {
                text.push('\u{FFFD}');
            }
        }
        starts[256] = text.len() as u32;
        let bytes = bytes.as_ref().map_or(0, |(b, _)| b.len()) + text.len() + 256 * 12;
        Ok(PdfFont { kind: Kind::Simple(Box::new(Simple { gid, width, text, starts, how })), to_unicode, vertical: false, bytes })
    }

    fn load_composite(doc: &Document, dict: &Dict, to_unicode: Option<CMap>) -> Result<PdfFont> {
        let encoding = match dict.get(b"Encoding").map(|e| doc.resolve(e).unwrap_or(Object::Null)) {
            Some(Object::Name(n)) => CMap::predefined(n.as_bytes()),
            Some(Object::Stream(s)) => {
                let data = doc.decode_stream(&s)?.data;
                let use_stream = s.dict.get(b"UseCMap").cloned();
                CMap::parse(&data, &mut |n| {
                    CMap::predefined(n).or_else(|| match use_stream.as_ref().and_then(|u| doc.resolve(u).ok()) {
                        Some(Object::Stream(u)) => CMap::parse(&doc.decode_stream(&u).ok()?.data, &mut |n| CMap::predefined(n)).ok(),
                        _ => None,
                    })
                })
                .ok()
            }
            _ => None,
        }
        // A CMap this engine doesn't have: two-byte codes, read as CIDs.
        .unwrap_or_else(|| CMap::identity(false));
        let vertical = encoding.vertical();
        // An array of one CIDFont, itself often a reference (or, in damaged files, the CIDFont).
        let cid_font = match dict.get(b"DescendantFonts").map(|d| doc.resolve(d).unwrap_or(Object::Null)) {
            Some(Object::Array(a)) => a.first().and_then(|o| doc.resolve_dict(o).ok().flatten()),
            Some(Object::Dict(d)) => Some(d),
            _ => None,
        }
        .ok_or(Error::Malformed("Type0 font without its CIDFont"))?;
        let desc = cid_font.get(b"FontDescriptor").and_then(|d| doc.resolve_dict(d).ok().flatten()).unwrap_or_default();
        let bytes = program_bytes(doc, &desc);
        let program = bytes.as_ref().and_then(|(b, k)| Program::parse(b, *k));

        let cid_to_gid = match cid_font.get(b"CIDToGIDMap").map(|m| doc.resolve(m).unwrap_or(Object::Null)) {
            Some(Object::Stream(s)) => {
                doc.decode_stream(&s).ok().map(|d| d.data.as_chunks::<2>().0.iter().map(|&c| u16::from_be_bytes(c)).collect())
            }
            _ => None,
        };
        let cff_cids = program.as_ref().and_then(Program::cff).filter(|c| c.is_cid()).map(|c| {
            let mut v: Vec<(u16, u16)> = (0..c.num_glyphs()).filter_map(|g| Some((c.cid(g)?, g))).collect();
            v.sort_unstable();
            v
        });

        let num = |o: &Object| doc.resolve(o).ok().and_then(|v| v.as_f64());
        let mut widths = Vec::new();
        if let Some(Object::Array(w)) = cid_font.get(b"W").map(|w| doc.resolve(w).unwrap_or(Object::Null)) {
            let mut i = 0;
            while i < w.len() {
                let Some(first) = num(&w[i]) else { break };
                match w.get(i + 1).map(|o| doc.resolve(o).unwrap_or(Object::Null)) {
                    Some(Object::Array(list)) => {
                        for (k, v) in list.iter().enumerate() {
                            if let Some(v) = num(v) {
                                let c = first as u32 + k as u32;
                                widths.push((c, c, v as f32 / 1000.0));
                            }
                        }
                        i += 2;
                    }
                    Some(_) => {
                        if let (Some(last), Some(v)) = (w.get(i + 1).and_then(num), w.get(i + 2).and_then(num)) {
                            widths.push((first as u32, last.max(first) as u32, v as f32 / 1000.0));
                        }
                        i += 3;
                    }
                    None => break,
                }
            }
        }
        widths.sort_by_key(|w| w.0);
        let mut v_widths = Vec::new();
        if let Some(Object::Array(w)) = cid_font.get(b"W2").map(|w| doc.resolve(w).unwrap_or(Object::Null)) {
            let mut i = 0;
            while i < w.len() {
                let Some(first) = num(&w[i]) else { break };
                match w.get(i + 1).map(|o| doc.resolve(o).unwrap_or(Object::Null)) {
                    Some(Object::Array(list)) => {
                        for (k, [a, b, c]) in list.as_chunks::<3>().0.iter().enumerate() {
                            if let (Some(a), Some(b), Some(c)) = (num(a), num(b), num(c)) {
                                let cid = first as u32 + k as u32;
                                v_widths.push((cid, cid, [a as f32 / 1000.0, b as f32 / 1000.0, c as f32 / 1000.0]));
                            }
                        }
                        i += 2;
                    }
                    Some(_) => {
                        let v: Vec<f64> = (1..5).filter_map(|k| w.get(i + k).and_then(num)).collect();
                        if v.len() == 4 {
                            v_widths.push((
                                first as u32,
                                v[0].max(first) as u32,
                                [v[1] as f32 / 1000.0, v[2] as f32 / 1000.0, v[3] as f32 / 1000.0],
                            ));
                        }
                        i += 5;
                    }
                    None => break,
                }
            }
        }
        v_widths.sort_by_key(|w| w.0);
        let default_v = match cid_font.get_array(b"DW2") {
            Some([a, b]) => [num(a).unwrap_or(880.0) as f32 / 1000.0, num(b).unwrap_or(-1000.0) as f32 / 1000.0],
            _ => [0.88, -1.0],
        };

        // Step 4: the program's own character map, read backwards (only needed without a full
        // ToUnicode map).
        let mut gid_chars = Vec::new();
        if let Some(f) = program.as_ref().and_then(Program::sfnt)
            && to_unicode.is_none()
            && let Some(sub) = f.cmap().unicode_subtable()
        {
            sub.for_each(|code, g| {
                if let Some(c) = char::from_u32(code) {
                    gid_chars.push((g, c));
                }
            });
            gid_chars.sort_unstable();
            gid_chars.dedup_by_key(|e| e.0);
        }
        let bytes = bytes.as_ref().map_or(0, |(b, _)| b.len())
            + widths.len() * 12
            + gid_chars.len() * 8
            + cid_to_gid.as_ref().map_or(0, |v: &Vec<u16>| v.len() * 2);
        Ok(PdfFont {
            kind: Kind::Composite(Box::new(Composite {
                encoding,
                cid_to_gid,
                cff_cids,
                widths,
                default_width: cid_font.get(b"DW").and_then(num).unwrap_or(1000.0) as f32 / 1000.0,
                v_widths,
                default_v,
                gid_chars,
            })),
            to_unicode,
            vertical,
            bytes,
        })
    }

    /// The code at the start of `bytes` (non-empty) and its length.
    pub(crate) fn next_code(&self, bytes: &[u8]) -> (u32, usize) {
        match &self.kind {
            Kind::Simple(_) => (bytes[0] as u32, 1),
            Kind::Composite(c) => {
                let (code, len) = c.encoding.next_code(bytes);
                (code, len.clamp(1, bytes.len()))
            }
        }
    }

    /// Whether word spacing applies to a code: the single-byte code 32 (ISO 32000-2 §9.3.3).
    pub(crate) fn is_word_space(&self, code: u32, len: usize) -> bool {
        code == 32 && len == 1
    }

    pub(crate) fn glyph(&self, code: u32, len: usize) -> GlyphInfo {
        match &self.kind {
            Kind::Simple(s) => {
                let c = (code & 0xFF) as usize;
                GlyphInfo { gid: s.gid[c], width: s.width[c], vertical: None }
            }
            Kind::Composite(c) => {
                let cid = c.encoding.cid(code, len).unwrap_or(0);
                let gid = match (&c.cff_cids, &c.cid_to_gid) {
                    (Some(map), _) => map.binary_search_by_key(&(cid as u16), |e| e.0).map_or(0, |i| map[i].1),
                    (None, Some(map)) => map.get(cid as usize).copied().unwrap_or(0),
                    (None, None) => cid.min(u16::MAX as u32) as u16,
                };
                let width = find_range(&c.widths, cid).copied().unwrap_or(c.default_width);
                let vertical =
                    self.vertical.then(|| find_range(&c.v_widths, cid).copied().unwrap_or([c.default_v[1], width / 2.0, c.default_v[0]]));
                GlyphInfo { gid, width, vertical }
            }
        }
    }

    /// Appends the Unicode of a code to `out` and says how it was found.
    pub(crate) fn unicode(&self, code: u32, len: usize, gid: u16, out: &mut String) -> How {
        match &self.kind {
            Kind::Simple(s) => {
                let c = (code & 0xFF) as usize;
                out.push_str(&s.text[s.starts[c] as usize..s.starts[c + 1] as usize]);
                s.how[c]
            }
            Kind::Composite(c) => {
                if let Some(u) = self.to_unicode.as_ref().and_then(|m| m.unicode(code, len)).filter(|u| u != "\0") {
                    out.push_str(&u);
                    return How::ToUnicode;
                }
                if let Some(u) = c.encoding.unicode(code, len) {
                    out.push_str(&u);
                    return How::Encoding;
                }
                if let Ok(i) = c.gid_chars.binary_search_by_key(&gid, |e| e.0) {
                    out.push(c.gid_chars[i].1);
                    return How::FontCmap;
                }
                out.push('\u{FFFD}');
                How::None
            }
        }
    }
}

/// The value of the range holding `cid`.
fn find_range<T>(ranges: &[(u32, u32, T)], cid: u32) -> Option<&T> {
    let i = ranges.partition_point(|r| r.0 <= cid);
    // Ranges may overlap: the last one starting at or before the CID that reaches it.
    ranges[..i].iter().rev().take(8).find(|r| r.1 >= cid).map(|r| &r.2)
}

/// The characters a glyph name stands for.
/// The number of a name made of one or two letters and a decimal number (`g65`, `cs32`).
fn numbered_name(name: &str) -> Option<usize> {
    let digits = name.trim_start_matches(|c: char| c.is_ascii_alphabetic());
    let letters = name.len() - digits.len();
    ((1..=2).contains(&letters) && (1..=3).contains(&digits.len()) && digits.bytes().all(|b| b.is_ascii_digit())).then(|| digits.parse().ok())?
}

fn name_to_unicode(name: &str, dingbats: bool) -> Option<Vec<char>> {
    if dingbats { glyph_names::to_unicode_zapf_dingbats(name) } else { glyph_names::to_unicode(name) }
}

/// A TrueType font's glyph for a code (ISO 32000-2 §9.6.5.4): through the (3, 1) map by the
/// glyph name's character, the (1, 0) map by its Mac OS Roman code, the (3, 0) map by the code in
/// the symbol range, then the glyph names of `post`.
fn truetype_glyph(f: &dovo_font::Font<'_>, code: u8, name: Option<&str>, symbolic: bool) -> u16 {
    let cmap = f.cmap();
    let n = f.num_glyphs();
    let ok = |g: Option<u16>| g.filter(|&g| g != 0 && g < n);
    if !symbolic && let Some(name) = name {
        if let Some(sub) = cmap.subtable(3, 1).or_else(|| cmap.subtable(0, 3))
            && let Some(c) = glyph_names::to_unicode(name).and_then(|c| c.first().copied())
            && let Some(g) = ok(sub.glyph(c as u32))
        {
            return g;
        }
        if let Some(sub) = cmap.subtable(1, 0)
            && let Some(g) = ok(encoding::mac_roman_code(name).and_then(|c| sub.glyph(c as u32)))
        {
            return g;
        }
    }
    if let Some(sub) = cmap.subtable(3, 0) {
        for base in [0, 0xF000, 0xF100, 0xF200] {
            if let Some(g) = ok(sub.glyph(base + code as u32)) {
                return g;
            }
        }
    }
    if let Some(sub) = cmap.subtable(1, 0)
        && let Some(g) = ok(sub.glyph(code as u32))
    {
        return g;
    }
    if let Some(name) = name
        && let Some(p) = &f.post
        && let Some(g) = (0..n).find(|&g| p.glyph_name(g) == Some(name))
    {
        return g;
    }
    // A symbolic font with a Unicode map: the code as a character.
    ok(cmap.subtable(3, 1).and_then(|s| s.glyph(code as u32))).unwrap_or(0)
}

/// Step 4 for a simple font: the program's own tables. What names the glyph comes first (its
/// character in the Unicode map, its name in the program); then, for a symbolic TrueType font,
/// what the code means in the map that reached it.
fn program_unicode(p: &Program<'_>, gid: u16, code: u8, symbolic: bool) -> Option<String> {
    if gid == 0 {
        return None;
    }
    let sfnt = p.sfnt();
    if let Some(sub) = sfnt.as_ref().and_then(|f| f.cmap().subtable(3, 1).or_else(|| f.cmap().unicode_subtable())) {
        let mut found = None;
        sub.for_each(|c, g| {
            if g == gid && found.is_none() {
                found = char::from_u32(c);
            }
        });
        if let Some(c) = found {
            return Some(c.to_string());
        }
    }
    if let Some(c) = p.glyph_name(gid).and_then(|n| glyph_names::to_unicode(&n)) {
        return Some(c.into_iter().collect());
    }
    let cmap = sfnt?.cmap();
    if !symbolic || code < 0x20 {
        return None;
    }
    let named = |table: &Table| table[code as usize].and_then(glyph_names::to_unicode).map(|c| c.into_iter().collect());
    // Reached through the Mac OS Roman map: the code in that encoding.
    if cmap.subtable(1, 0).is_some_and(|s| s.glyph(code as u32) == Some(gid)) {
        return encoding::named_table(b"MacRomanEncoding").and_then(named);
    }
    // Through the private-use range of the symbol map: the code's character, read as Windows
    // writes it.
    if cmap.subtable(3, 0).is_some_and(|s| s.glyph(0xF000 + code as u32) == Some(gid)) {
        return if code < 0x80 { Some(char::from(code).to_string()) } else { named(encoding::win_ansi_table()) };
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::{Name, Stream};

    fn font(doc: &mut Document, entries: &[(&[u8], Object)]) -> PdfFont {
        let mut d = Dict::new();
        d.set(b"Type", Object::Name(Name::new(b"Font")));
        for (k, v) in entries {
            d.set(*k, v.clone());
        }
        PdfFont::load(doc, &d).unwrap()
    }

    fn text(f: &PdfFont, bytes: &[u8]) -> (String, Vec<How>) {
        let mut out = String::new();
        let mut hows = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let (code, len) = f.next_code(&bytes[i..]);
            let g = f.glyph(code, len);
            hows.push(f.unicode(code, len, g.gid, &mut out));
            i += len;
        }
        (out, hows)
    }

    fn name(n: &[u8]) -> Object {
        Object::Name(Name::new(n))
    }

    #[test]
    fn standard_font_with_differences_and_to_unicode() {
        let mut doc = Document::new();
        let cmap = doc.add(Object::from(Stream::new(
            Dict::new(),
            b"begincmap 1 begincodespacerange <00> <FF> endcodespacerange 1 beginbfchar <03> <00660069> endbfchar endcmap".to_vec(),
        )));
        let mut enc = Dict::new();
        enc.set(b"Differences", Object::Array(vec![Object::Int(1), name(b"Eacute"), name(b"g17")]));
        let f = font(
            &mut doc,
            &[
                (b"Subtype", name(b"Type1")),
                (b"BaseFont", name(b"Helvetica")),
                (b"Encoding", Object::Dict(enc)),
                (b"ToUnicode", Object::Ref(cmap)),
            ],
        );
        let (t, how) = text(&f, b"A\x01\x02\x03");
        assert_eq!(t, "A\u{c9}\u{fffd}fi");
        assert_eq!(how, [How::Encoding, How::Encoding, How::None, How::ToUnicode]);
        // Widths from the standard font's metrics.
        assert_eq!(f.glyph(b'A' as u32, 1).width, 0.667);
        assert_eq!(f.glyph(1, 1).width, 0.667);
        assert!(f.is_word_space(32, 1) && !f.is_word_space(32, 2));
        assert!(!f.vertical);
    }

    #[test]
    fn widths_array_and_win_ansi() {
        let mut doc = Document::new();
        let f = font(
            &mut doc,
            &[
                (b"Subtype", name(b"TrueType")),
                (b"BaseFont", name(b"Arial,Bold")),
                (b"Encoding", name(b"WinAnsiEncoding")),
                (b"FirstChar", Object::Int(65)),
                (b"Widths", Object::Array(vec![Object::Int(600), Object::Real(250.5)])),
            ],
        );
        assert_eq!(f.glyph(65, 1).width, 0.6);
        assert_eq!(f.glyph(66, 1).width, 0.2505);
        assert_eq!(f.glyph(67, 1).width, 0.0);
        assert_eq!(text(&f, b"\x80\x93").0, "\u{20ac}\u{201c}");
    }

    #[test]
    fn numbered_names_read_as_their_codes() {
        assert_eq!((numbered_name("g65"), numbered_name("cs32"), numbered_name("a1b"), numbered_name("abc1"), numbered_name("g")), (
            Some(65),
            Some(32),
            None,
            None,
            None
        ));
        let mut doc = Document::new();
        let diffs = Object::Array(vec![
            Object::Int(65),
            name(b"g65"),
            name(b"g67"),
            name(b"a10"),
            Object::Int(0x85),
            name(b"a133"),
            Object::Int(224),
            name(b"a224"),
        ]);
        let enc = Object::Dict([(&b"Differences"[..], diffs)].into_iter().collect());
        let f = font(&mut doc, &[(b"Subtype", name(b"Type3")), (b"Encoding", enc)]);
        // g65 at 65 is "A"; g67 at 66 numbers another code, and a10 has no standard character.
        // From 0xA0 the code reads as Latin-1; 0x80 to 0x9F differ between encodings.
        assert_eq!(text(&f, b"AB\x43\x85\xE0").0, "A\u{fffd}\u{fffd}\u{fffd}\u{e0}");
    }

    #[test]
    fn type3_widths_in_glyph_space() {
        let mut doc = Document::new();
        let mut enc = Dict::new();
        enc.set(b"Differences", Object::Array(vec![Object::Int(0), name(b"a"), name(b"b")]));
        let f = font(
            &mut doc,
            &[
                (b"Subtype", name(b"Type3")),
                (b"FontMatrix", Object::Array([0.01, 0.0, 0.0, 0.01, 0.0, 0.0].map(Object::Real).to_vec())),
                (b"Encoding", Object::Dict(enc)),
                (b"FirstChar", Object::Int(0)),
                (b"Widths", Object::Array(vec![Object::Int(50), Object::Int(70)])),
            ],
        );
        assert_eq!((f.glyph(1, 1).gid, f.glyph(1, 1).width), (1, 0.7));
        assert_eq!(text(&f, b"\x00\x01").0, "ab");
    }

    #[test]
    fn composite_font() {
        let mut doc = Document::new();
        let mut cid = Dict::new();
        cid.set(b"Subtype", name(b"CIDFontType2"));
        cid.set(b"DW", Object::Int(500));
        cid.set(
            b"W",
            Object::Array(vec![
                Object::Int(1),
                Object::Array(vec![Object::Int(100), Object::Int(200)]),
                Object::Int(10),
                Object::Int(20),
                Object::Int(300),
            ]),
        );
        let cid = doc.add(Object::Dict(cid));
        let tu = doc.add(Object::from(Stream::new(
            Dict::new(),
            b"1 begincodespacerange <0000> <FFFF> endcodespacerange 1 beginbfrange <0001> <0002> <0041> endbfrange".to_vec(),
        )));
        let f = font(
            &mut doc,
            &[
                (b"Subtype", name(b"Type0")),
                (b"BaseFont", name(b"ABCDEF+Some")),
                (b"Encoding", name(b"Identity-H")),
                (b"DescendantFonts", Object::Array(vec![Object::Ref(cid)])),
                (b"ToUnicode", Object::Ref(tu)),
            ],
        );
        let (t, how) = text(&f, b"\x00\x01\x00\x02\x00\x0f\x00");
        assert_eq!(t, "AB\u{fffd}\u{fffd}");
        assert_eq!(how, [How::ToUnicode, How::ToUnicode, How::None, How::None]);
        assert_eq!(f.next_code(b"\x00\x01"), (1, 2));
        // A code cut off at the end is as long as what is left.
        assert_eq!(f.next_code(b"\x07"), (7, 1));
        assert_eq!([1, 2, 3, 15, 25].map(|c| f.glyph(c, 2).width), [0.1, 0.2, 0.5, 0.3, 0.5]);
        assert_eq!(f.glyph(7, 2).gid, 7);
        // Vertical writing: the default metrics.
        let mut d = Dict::new();
        d.set(b"Subtype", name(b"Type0"));
        d.set(b"Encoding", name(b"Identity-V"));
        d.set(b"DescendantFonts", Object::Array(vec![Object::Ref(cid)]));
        let v = PdfFont::load(&doc, &d).unwrap();
        assert!(v.vertical);
        assert_eq!(v.glyph(3, 2).vertical, Some([-1.0, 0.25, 0.88]));
        // A Unicode CMap as the encoding gives the text by itself.
        d.set(b"Encoding", name(b"UniGB-UCS2-H"));
        let u = PdfFont::load(&doc, &d).unwrap();
        assert_eq!(text(&u, b"\x4e\x2d").0, "\u{4e2d}");
        // No descendant font.
        d.remove(b"DescendantFonts");
        assert!(PdfFont::load(&doc, &d).is_err());
    }

    #[test]
    fn ranges() {
        let r = [(1, 5, 'a'), (3, 3, 'b'), (10, 20, 'c')];
        assert_eq!(
            [0, 1, 3, 4, 6, 10, 21].map(|c| find_range(&r, c).copied()),
            [None, Some('a'), Some('b'), Some('a'), None, Some('c'), None]
        );
    }
}
