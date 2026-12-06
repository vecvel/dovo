//! Font file containers: plain sfnt (TrueType, OpenType, collections) is used in place; WOFF
//! (W3C WOFF 1.0, zlib) and WOFF2 (W3C WOFF 2.0, Brotli with the `glyf`, `loca` and `hmtx`
//! transforms) are decoded back to sfnt. Bare CFF and Type 1 are recognised for the callers that
//! read them ([`crate::cff`], [`crate::type1`]).

use crate::error::{Error, Result};
use crate::parse::{Reader, Tag, slice};
use crate::sfnt;
use dovo_base::compress::inflate;
use std::borrow::Cow;

/// What kind of font file some bytes are.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    TrueType,
    OpenTypeCff,
    Collection,
    Woff,
    Woff2,
    /// A bare CFF font (PDF FontFile3).
    Cff,
    /// A Type 1 font, PFA (text) or PFB (segmented binary).
    Type1,
}

pub fn detect(data: &[u8]) -> Option<Kind> {
    let head = data.get(..4)?;
    match head {
        [0, 1, 0, 0] | b"true" => Some(Kind::TrueType),
        b"OTTO" => Some(Kind::OpenTypeCff),
        b"ttcf" => Some(Kind::Collection),
        b"wOFF" => Some(Kind::Woff),
        b"wOF2" => Some(Kind::Woff2),
        [0x80, 1, ..] => Some(Kind::Type1),
        _ if data.starts_with(b"%!PS-AdobeFont") || data.starts_with(b"%!FontType1") => Some(Kind::Type1),
        // CFF: major 1, a header size of at least 4, and an offset size of 1 to 4.
        [1, 0, h, o] if *h >= 4 && (1..=4).contains(o) => Some(Kind::Cff),
        _ => None,
    }
}

/// Largest decoded font: CJK fonts reach about 30 MB; collections of them more.
pub const MAX_DECODED: usize = 256 << 20;

/// The sfnt bytes of a font file: borrowed for sfnt and collections, decoded for WOFF and WOFF2.
pub fn decode(data: &[u8]) -> Result<Cow<'_, [u8]>> {
    match detect(data) {
        Some(Kind::TrueType | Kind::OpenTypeCff | Kind::Collection) => Ok(Cow::Borrowed(data)),
        Some(Kind::Woff) => Ok(Cow::Owned(woff(data)?)),
        Some(Kind::Woff2) => Ok(Cow::Owned(crate::woff2::decode(data)?)),
        Some(Kind::Cff | Kind::Type1) => Err(Error::Unsupported("not an sfnt font")),
        None => Err(Error::Malformed("unknown font format")),
    }
}

fn woff(data: &[u8]) -> Result<Vec<u8>> {
    let mut r = Reader::new(data);
    r.skip(4)?;
    let flavor = r.u32()?;
    let length = r.u32()? as usize;
    let n = r.u16()? as usize;
    r.skip(2)?;
    let total = r.u32()? as usize;
    if length > data.len() || total > MAX_DECODED {
        return Err(Error::Malformed("WOFF header"));
    }
    if flavor == sfnt::COLLECTION {
        return Err(Error::Malformed("WOFF 1 collection"));
    }
    let mut r = Reader::at(data, 44)?;
    let mut tables: Vec<(Tag, Vec<u8>)> = Vec::with_capacity(n.min(512));
    let mut budget = total.max(1 << 20);
    for _ in 0..n {
        let tag = r.tag()?;
        let offset = r.u32()? as usize;
        let comp = r.u32()? as usize;
        let orig = r.u32()? as usize;
        r.skip(4)?;
        if comp > orig || orig > budget {
            return Err(Error::Malformed("WOFF table lengths"));
        }
        budget -= orig;
        let bytes = slice(data, offset, comp)?;
        let table = if comp == orig {
            bytes.to_vec()
        } else {
            let out = inflate::inflate_zlib(bytes, orig).ok_or(Error::Malformed("WOFF table data"))?;
            if out.len() != orig {
                return Err(Error::Malformed("WOFF table length"));
            }
            out
        };
        tables.push((tag, table));
    }
    let refs: Vec<(Tag, &[u8])> = tables.iter().map(|(t, d)| (*t, d.as_slice())).collect();
    Ok(sfnt::write(flavor, &refs))
}
