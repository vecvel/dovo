//! Document-level parts: the document information dictionary and its dates (ISO 32000-2
//! sections 14.3.3 and 7.9.4), the XMP metadata stream (14.3.2), the outline (12.3.3) and
//! embedded files (7.11.4).

use std::collections::HashSet;

use crate::document::Document;
use crate::error::{Error, Result};
use crate::object::{Dict, Object, Ref, Stream, name};
use crate::text;

/// A date (section 7.9.4): `D:YYYYMMDDHHmmSSOHH'mm`. Parts a file leaves out take their
/// defaults (month and day 1, the rest 0); `offset` is minutes east of UTC, None when unknown.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Date {
    pub year: u16,
    pub month: u8,
    pub day: u8,
    pub hour: u8,
    pub minute: u8,
    pub second: u8,
    pub offset: Option<i16>,
}

impl Date {
    /// Reads a date string; the `D:` prefix may be missing, and a trailing `'` after the minutes
    /// (PDF 1.x) is accepted.
    pub fn parse(s: &[u8]) -> Option<Date> {
        let s = s.strip_prefix(b"D:").unwrap_or(s);
        let s: Vec<u8> = s.iter().copied().filter(|b| *b != b' ').collect();
        let digits = |from: usize, n: usize| -> Option<u32> {
            let part = s.get(from..from + n)?;
            part.iter().all(u8::is_ascii_digit).then(|| part.iter().fold(0, |v, &d| v * 10 + (d - b'0') as u32))
        };
        let year = digits(0, 4)? as u16;
        let mut d = Date { year, month: 1, day: 1, hour: 0, minute: 0, second: 0, offset: None };
        let mut pos = 4;
        for (field, max) in [(&mut d.month, 12), (&mut d.day, 31), (&mut d.hour, 23), (&mut d.minute, 59), (&mut d.second, 59)] {
            match digits(pos, 2) {
                Some(v) if v <= max => {
                    *field = v as u8;
                    pos += 2;
                }
                _ => break,
            }
        }
        if d.month == 0 || d.day == 0 {
            return None;
        }
        match s.get(pos) {
            Some(b'Z') => d.offset = Some(0),
            Some(&sign @ (b'+' | b'-')) => {
                let h = digits(pos + 1, 2).filter(|&h| h <= 23)?;
                let m = s.get(pos + 3).filter(|&&c| c == b'\'').and_then(|_| digits(pos + 4, 2)).filter(|&m| m <= 59).unwrap_or(0);
                let minutes = (h * 60 + m) as i16;
                d.offset = Some(if sign == b'-' { -minutes } else { minutes });
            }
            _ => {}
        }
        Some(d)
    }

    /// The date as PDF writes it.
    pub fn to_pdf(&self) -> Vec<u8> {
        let mut s = format!("D:{:04}{:02}{:02}{:02}{:02}{:02}", self.year, self.month, self.day, self.hour, self.minute, self.second);
        match self.offset {
            Some(0) => s.push('Z'),
            Some(o) => s.push_str(&format!("{}{:02}'{:02}", if o < 0 { '-' } else { '+' }, o.abs() / 60, o.abs() % 60)),
            None => {}
        }
        s.into_bytes()
    }
}

/// The document information dictionary's standard entries (Table 349), as text.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Info {
    pub title: Option<String>,
    pub author: Option<String>,
    pub subject: Option<String>,
    pub keywords: Option<String>,
    pub creator: Option<String>,
    pub producer: Option<String>,
    pub creation_date: Option<Date>,
    pub mod_date: Option<Date>,
    /// `/Trapped`: `True`, `False` or `Unknown`.
    pub trapped: Option<String>,
}

/// An entry of the outline (bookmarks).
#[derive(Clone, Debug, PartialEq)]
pub struct OutlineItem {
    pub id: Ref,
    pub title: String,
    /// `/Dest` (a destination or a name), as stored.
    pub dest: Option<Object>,
    /// `/A` (an action dictionary), as stored.
    pub action: Option<Object>,
    /// Whether the item shows its children (a positive `/Count`).
    pub open: bool,
    pub children: Vec<OutlineItem>,
}

/// A file embedded in the document (the `EmbeddedFiles` name tree).
#[derive(Clone, Debug, PartialEq)]
pub struct EmbeddedFile {
    /// The name tree's key.
    pub key: String,
    /// The file's name: `/UF`, else `/F`.
    pub file_name: String,
    pub description: Option<String>,
    /// The media type (`/Subtype` of the stream).
    pub mime: Option<String>,
    /// The size the file says (`/Params /Size`).
    pub size: Option<i64>,
    pub creation_date: Option<Date>,
    pub mod_date: Option<Date>,
    /// The embedded file stream.
    pub stream: Object,
}

/// Items of the outline read at most (a cycle or a damaged chain ends there).
const MAX_OUTLINE_ITEMS: usize = 1 << 20;

impl Document {
    /// The information dictionary, if any.
    pub fn info_dict(&self) -> Result<Option<Dict>> {
        match self.trailer().get(b"Info") {
            Some(o) => self.resolve_dict(o),
            None => Ok(None),
        }
    }

    /// The information dictionary's standard entries.
    pub fn info(&self) -> Result<Info> {
        let Some(d) = self.info_dict()? else { return Ok(Info::default()) };
        let text = |key: &[u8]| -> Option<String> { self.resolve(d.get(key)?).ok()?.as_string().map(text::decode) };
        let date = |key: &[u8]| -> Option<Date> { Date::parse(self.resolve(d.get(key)?).ok()?.as_string()?) };
        Ok(Info {
            title: text(b"Title"),
            author: text(b"Author"),
            subject: text(b"Subject"),
            keywords: text(b"Keywords"),
            creator: text(b"Creator"),
            producer: text(b"Producer"),
            creation_date: date(b"CreationDate"),
            mod_date: date(b"ModDate"),
            trapped: d.get(b"Trapped").and_then(|o| {
                o.as_name()
                    .map(|n| String::from_utf8_lossy(n).into_owned())
                    .or_else(|| o.as_bool().map(|b| if b { "True".into() } else { "False".into() }))
            }),
        })
    }

    /// Sets (or with None removes) an information dictionary entry: text as a text string,
    /// dates with [`Date::to_pdf`]. The dictionary is made when there is none.
    pub fn set_info(&mut self, key: &[u8], value: Option<Object>) -> Result<()> {
        let mut d = self.info_dict()?.unwrap_or_default();
        match value {
            Some(v) => d.set(key, v),
            None => {
                d.remove(key);
            }
        }
        match self.trailer().get_ref(b"Info") {
            Some(r) => self.set(r, Object::Dict(d)),
            None => {
                let r = self.add(Object::Dict(d));
                self.set_trailer(b"Info", Some(Object::Ref(r)));
            }
        }
        Ok(())
    }

    /// A text value for [`Document::set_info`].
    pub fn text_object(value: &str) -> Object {
        Object::String(text::encode(value))
    }

    /// The document's XMP metadata (the catalog's `/Metadata` stream), decoded.
    pub fn xmp(&self) -> Result<Option<Vec<u8>>> {
        let Some(m) = self.catalog()?.get(b"Metadata").cloned() else { return Ok(None) };
        match self.resolve(&m)? {
            Object::Stream(s) => Ok(Some(self.decode_stream(&s)?.data)),
            _ => Ok(None),
        }
    }

    /// Replaces the document's XMP metadata (None removes it).
    pub fn set_xmp(&mut self, xmp: Option<&[u8]>) -> Result<()> {
        let cat = self.catalog_ref()?;
        let existing = self.catalog()?.get_ref(b"Metadata");
        match (xmp, existing) {
            (Some(x), existing) => {
                let mut d = Dict::new();
                d.set(b"Type", name(b"Metadata"));
                d.set(b"Subtype", name(b"XML"));
                let stream = Object::from(Stream::new(d, x.to_vec()));
                match existing {
                    Some(r) => self.set(r, stream),
                    None => {
                        let r = self.add(stream);
                        self.update_dict(cat, |c| c.set(b"Metadata", r))?;
                    }
                }
            }
            (None, _) => self.update_dict(cat, |c| {
                c.remove(b"Metadata");
            })?,
        }
        Ok(())
    }

    /// The outline's top-level items with their children.
    pub fn outline(&self) -> Result<Vec<OutlineItem>> {
        let Some(root) = self.catalog()?.get(b"Outlines").cloned() else { return Ok(Vec::new()) };
        let Some(d) = self.resolve_dict(&root)? else { return Ok(Vec::new()) };
        let mut seen = HashSet::new();
        if let Some(r) = root.as_ref() {
            seen.insert(r.num);
        }
        self.outline_level(d.get_ref(b"First"), &mut seen, 0)
    }

    fn outline_level(&self, first: Option<Ref>, seen: &mut HashSet<u32>, depth: usize) -> Result<Vec<OutlineItem>> {
        let mut items = Vec::new();
        let mut next = first;
        if depth > 64 {
            return Err(Error::Limit("outline nested too deep"));
        }
        while let Some(id) = next {
            if !seen.insert(id.num) || seen.len() > MAX_OUTLINE_ITEMS {
                break;
            }
            let o = self.get(id)?;
            let Some(d) = o.dict() else { break };
            let title =
                d.get(b"Title").map(|t| self.resolve(t)).transpose()?.and_then(|t| t.as_string().map(text::decode)).unwrap_or_default();
            let children = self.outline_level(d.get_ref(b"First"), seen, depth + 1)?;
            items.push(OutlineItem {
                id,
                title,
                dest: d.get(b"Dest").cloned(),
                action: d.get(b"A").cloned(),
                open: d.get_int(b"Count").is_some_and(|c| c > 0),
                children,
            });
            next = d.get_ref(b"Next");
        }
        Ok(items)
    }

    /// The files in the `EmbeddedFiles` name tree.
    pub fn embedded_files(&self) -> Result<Vec<EmbeddedFile>> {
        let Some(root) = self.names_root(b"EmbeddedFiles")? else { return Ok(Vec::new()) };
        let mut out = Vec::new();
        for (key, spec) in self.name_tree(&root)? {
            let Some(spec) = self.resolve_dict(&spec)? else { continue };
            let text = |o: Option<&Object>| -> Option<String> { self.resolve(o?).ok()?.as_string().map(text::decode) };
            let Some(ef) = spec.get(b"EF").map(|e| self.resolve_dict(e)).transpose()?.flatten() else { continue };
            let Some(stream) = ef.get(b"UF").or_else(|| ef.get(b"F")).cloned() else { continue };
            let sd = self.resolve_dict(&stream)?.unwrap_or_default();
            let params = sd.get(b"Params").map(|p| self.resolve_dict(p)).transpose()?.flatten().unwrap_or_default();
            let date = |k: &[u8]| params.get(k).and_then(|o| self.resolve(o).ok()).and_then(|o| o.as_string().and_then(Date::parse));
            out.push(EmbeddedFile {
                key: text::decode(&key),
                file_name: text(spec.get(b"UF")).or_else(|| text(spec.get(b"F"))).unwrap_or_default(),
                description: text(spec.get(b"Desc")),
                mime: sd.get_name(b"Subtype").map(|n| String::from_utf8_lossy(n).into_owned()),
                size: params.get(b"Size").and_then(|o| self.resolve(o).ok()).and_then(|o| o.as_int()),
                creation_date: date(b"CreationDate"),
                mod_date: date(b"ModDate"),
                stream,
            });
        }
        Ok(out)
    }

    /// An embedded file's contents, decoded.
    pub fn embedded_file_data(&self, file: &EmbeddedFile) -> Result<Vec<u8>> {
        match self.resolve(&file.stream)? {
            Object::Stream(s) => Ok(self.decode_stream(&s)?.data),
            _ => Err(Error::Malformed("embedded file is not a stream")),
        }
    }

    /// The form dictionary (`/AcroForm`), as stored; its fields are read in a later layer.
    pub fn acroform_dict(&self) -> Result<Option<Dict>> {
        match self.catalog()?.get(b"AcroForm") {
            Some(o) => self.resolve_dict(o),
            None => Ok(None),
        }
    }

    /// Page `index`'s annotations (`/Annots`), as stored.
    pub fn page_annotations(&self, index: usize) -> Result<Vec<Object>> {
        let page = self.page(index)?;
        let o = self.get(page.id)?;
        Ok(match o.dict().and_then(|d| d.get(b"Annots")) {
            Some(a) => self.resolve(a)?.as_array().map(<[Object]>::to_vec).unwrap_or_default(),
            None => Vec::new(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::file;
    use crate::write::WriteOptions;

    #[test]
    fn dates() {
        let d = Date::parse(b"D:20231105143000+05'30'").unwrap();
        assert_eq!((d.year, d.month, d.day, d.hour, d.minute, d.second, d.offset), (2023, 11, 5, 14, 30, 0, Some(330)));
        assert_eq!(d.to_pdf(), b"D:20231105143000+05'30");
        assert_eq!(Date::parse(&d.to_pdf()), Some(d));
        let y = Date::parse(b"D:1998").unwrap();
        assert_eq!((y.month, y.day, y.offset), (1, 1, None));
        assert_eq!(Date::parse(b"20200229120000Z").unwrap().offset, Some(0));
        assert_eq!(Date::parse(b"D:20200101-08").unwrap().offset, Some(-480));
        assert_eq!(Date::parse(b"D:2020130100").unwrap().month, 1);
        assert!(Date::parse(b"D:20").is_none() && Date::parse(b"garbage").is_none() && Date::parse(b"D:20200001").is_none());
        let z = Date { year: 2026, month: 12, day: 6, hour: 1, minute: 2, second: 3, offset: Some(0) };
        assert_eq!(z.to_pdf(), b"D:20261206010203Z");
        assert_eq!(Date { offset: Some(-90), ..z }.to_pdf(), b"D:20261206010203-01'30");
        assert_eq!(Date { offset: None, ..z }.to_pdf(), b"D:20261206010203");
    }

    fn doc_file() -> Vec<u8> {
        let xmp = b"<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";
        let ef = b"hello, attachment";
        let meta =
            [format!("<</Type/Metadata/Subtype/XML/Length {}>>\nstream\n", xmp.len()).into_bytes(), xmp.to_vec(), b"\nendstream".to_vec()]
                .concat();
        let emb = [
            format!(
                "<</Type/EmbeddedFile/Subtype/text#2Fplain/Params<</Size 17/ModDate(D:20240101000000Z)>>/Length {}>>\nstream\n",
                ef.len()
            )
            .into_bytes(),
            ef.to_vec(),
            b"\nendstream".to_vec(),
        ]
        .concat();
        file(
            &[
                b"<</Type/Catalog/Pages 2 0 R/Metadata 4 0 R/Outlines 5 0 R/Names<</EmbeddedFiles<</Names[(note.txt) 9 0 R]>>>>/AcroForm<</Fields[]>>>>",
                b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]/Annots[<</Subtype/Text/Rect[0 0 1 1]>>]>>",
                &meta,
                b"<</Type/Outlines/First 6 0 R/Last 7 0 R/Count 3>>",
                b"<</Title(Chapter 1)/Parent 5 0 R/Next 7 0 R/First 8 0 R/Last 8 0 R/Count 1/Dest[3 0 R/Fit]>>",
                b"<</Title<FEFF00430068002E00A00032>/Parent 5 0 R/Prev 6 0 R/Next 6 0 R/A<</S/URI/URI(https://example.org)>>>>",
                b"<</Title(Section 1.1)/Parent 6 0 R>>",
                b"<</Type/Filespec/F(note.txt)/UF<FEFF006E006F00740065002E007400780074>/Desc(A note)/EF<</F 10 0 R>>>>",
                &emb,
                b"<</Title(Doc \\(1\\))/Author(Ann)/CreationDate(D:20240102030405-05'00)/Trapped/False/Producer<FEFF00500072006F0064>>>",
            ],
            "/Info 11 0 R",
        )
    }

    #[test]
    fn info_xmp_outline_attachments() {
        let doc = Document::open(doc_file(), "").unwrap();
        let info = doc.info().unwrap();
        assert_eq!(info.title.as_deref(), Some("Doc (1)"));
        assert_eq!(info.producer.as_deref(), Some("Prod"));
        assert_eq!(info.creation_date.unwrap().offset, Some(-300));
        assert_eq!(info.trapped.as_deref(), Some("False"));
        assert!(info.keywords.is_none() && info.mod_date.is_none());
        assert!(doc.xmp().unwrap().unwrap().starts_with(b"<x:xmpmeta"));

        // The second item's /Next loops back to the first: the loop ends there.
        let outline = doc.outline().unwrap();
        assert_eq!(outline.len(), 2);
        assert_eq!(outline[0].title, "Chapter 1");
        assert!(outline[0].open && outline[0].dest.is_some());
        assert_eq!(outline[0].children[0].title, "Section 1.1");
        assert_eq!(outline[1].title, "Ch.\u{a0}2");
        assert!(outline[1].action.is_some() && !outline[1].open);

        let files = doc.embedded_files().unwrap();
        assert_eq!(files.len(), 1);
        let f = &files[0];
        assert_eq!(
            (f.key.as_str(), f.file_name.as_str(), f.description.as_deref(), f.mime.as_deref(), f.size),
            ("note.txt", "note.txt", Some("A note"), Some("text/plain"), Some(17))
        );
        assert_eq!(f.mod_date.unwrap().year, 2024);
        assert_eq!(doc.embedded_file_data(f).unwrap(), b"hello, attachment");
        assert!(doc.acroform_dict().unwrap().unwrap().contains(b"Fields"));
        assert_eq!(doc.page_annotations(0).unwrap().len(), 1);
    }

    #[test]
    fn editing_metadata() {
        let mut doc = Document::open(doc_file(), "").unwrap();
        doc.set_info(b"Title", Some(Document::text_object("Neuer Titel ✓"))).unwrap();
        doc.set_info(b"Author", None).unwrap();
        doc.set_xmp(Some(b"<new/>")).unwrap();
        let back = Document::open(doc.save_incremental().unwrap(), "").unwrap();
        let info = back.info().unwrap();
        assert_eq!(info.title.as_deref(), Some("Neuer Titel ✓"));
        assert!(info.author.is_none());
        assert_eq!(back.xmp().unwrap().unwrap(), b"<new/>");

        // Remove metadata: no Info, no XMP, then a full rewrite leaves no trace.
        let mut doc = back;
        doc.set_trailer(b"Info", None);
        doc.set_xmp(None).unwrap();
        let out = doc.save_full(&WriteOptions::default()).unwrap();
        assert!(crate::parser::find(&out, b"(Ann)", 0).is_none() && crate::parser::find(&out, b"<new/>", 0).is_none());
        let clean = Document::open(out, "").unwrap();
        assert_eq!(clean.info().unwrap(), Info::default());
        assert!(clean.xmp().unwrap().is_none());

        // A document without metadata gets new objects.
        let mut fresh = Document::new();
        fresh.set_info(b"Creator", Some(Document::text_object("Dovo"))).unwrap();
        fresh.set_xmp(Some(b"<x/>")).unwrap();
        fresh.set_xmp(Some(b"<y/>")).unwrap();
        let back = Document::open(fresh.save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        assert_eq!(back.info().unwrap().creator.as_deref(), Some("Dovo"));
        assert_eq!(back.xmp().unwrap().unwrap(), b"<y/>");
        assert!(back.outline().unwrap().is_empty() && back.embedded_files().unwrap().is_empty() && back.acroform_dict().unwrap().is_none());
    }
}
