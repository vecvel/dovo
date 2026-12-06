//! Compact Font Format: CFF (Adobe Technical Note 5176) as a bare font (PDF FontFile3 /Type1C
//! and /CIDFontType0C) or inside OpenType (`CFF `), and CFF2 (`CFF2`, variable). Name-keyed and
//! CID-keyed fonts, predefined and custom charsets and encodings, font DICT selection, and Type 2
//! charstrings ([`charstring`]).

pub mod charstring;
pub mod index;
pub mod predefined;

use crate::error::{Error, Result};
use crate::parse::{Reader, slice, tail, u16_at, u32_at};
use crate::var::store::ItemVariationStore;
use dovo_base::outline::OutlineSink;
use index::{Entry, Index, find, number, parse_dict};

pub mod op {
    pub const FULL_NAME: u16 = 2;
    pub const FAMILY_NAME: u16 = 3;
    pub const WEIGHT: u16 = 4;
    pub const FONT_BBOX: u16 = 5;
    pub const CHARSET: u16 = 15;
    pub const ENCODING: u16 = 16;
    pub const CHAR_STRINGS: u16 = 17;
    pub const PRIVATE: u16 = 18;
    pub const SUBRS: u16 = 19;
    pub const DEFAULT_WIDTH_X: u16 = 20;
    pub const NOMINAL_WIDTH_X: u16 = 21;
    pub const VSINDEX: u16 = 22;
    pub const VSTORE: u16 = 24;
    pub const IS_FIXED_PITCH: u16 = 1201;
    pub const ITALIC_ANGLE: u16 = 1202;
    pub const CHARSTRING_TYPE: u16 = 1206;
    pub const FONT_MATRIX: u16 = 1207;
    pub const ROS: u16 = 1230;
    pub const FD_ARRAY: u16 = 1236;
    pub const FD_SELECT: u16 = 1237;
}

/// A Private DICT: the font DICT's subroutines and width defaults.
#[derive(Clone, Debug, Default)]
pub struct Private<'a> {
    pub entries: Vec<Entry<'a>>,
    pub subrs: Index<'a>,
    pub default_width: f64,
    pub nominal_width: f64,
    pub vsindex: u16,
    /// The Private DICT's bytes (subsetters rewrite its Subrs offset).
    pub raw: &'a [u8],
}

/// A font DICT of a CID-keyed font (or CFF2): its own entries and Private DICT.
#[derive(Clone, Debug, Default)]
pub struct FontDict<'a> {
    pub entries: Vec<Entry<'a>>,
    pub private: Private<'a>,
}

#[derive(Clone, Debug)]
pub struct Cff<'a> {
    pub data: &'a [u8],
    pub cff2: bool,
    /// The font's name (CFF Name INDEX; empty for CFF2).
    pub name: &'a [u8],
    pub top: Vec<Entry<'a>>,
    pub strings: Index<'a>,
    pub global_subrs: Index<'a>,
    pub char_strings: Index<'a>,
    /// Name-keyed: SID per glyph. CID-keyed: CID per glyph. Empty for CFF2.
    pub charset: Vec<u16>,
    /// The charset as stored (0, 1, 2 predefined, else its bytes), for subset writers.
    pub charset_format: u8,
    /// Built-in encoding of a name-keyed font: glyph per code (0 = none).
    pub encoding: Option<Box<[u16; 256]>>,
    /// Name-keyed fonts: one Private DICT. CID-keyed and CFF2: the font DICTs.
    pub private: Private<'a>,
    pub fd_array: Vec<FontDict<'a>>,
    /// Font DICT per glyph (CID-keyed and CFF2 with several font DICTs).
    pub fd_select: Vec<u16>,
    pub var_store: Option<ItemVariationStore<'a>>,
    pub font_matrix: [f64; 6],
}

const MAX_FDS: u32 = 256;

impl<'a> Cff<'a> {
    /// A CFF font (the first of the font set, which is the only one in PDF and OpenType).
    pub fn parse(data: &'a [u8]) -> Result<Cff<'a>> {
        let mut r = Reader::new(data);
        let major = r.u8()?;
        r.skip(1)?;
        let header = r.u8()? as usize;
        if major != 1 || header < 4 {
            return Err(Error::Malformed("CFF header"));
        }
        let mut r = Reader::at(data, header)?;
        let names = Index::read(&mut r, false)?;
        let tops = Index::read(&mut r, false)?;
        let strings = Index::read(&mut r, false)?;
        let global_subrs = Index::read(&mut r, false)?;
        let name = names.get(0).unwrap_or(&[]);
        let top = parse_dict(tops.get(0).ok_or(Error::Malformed("no Top DICT"))?, None)?;
        if number(&top, op::CHARSTRING_TYPE).unwrap_or(2.0) != 2.0 {
            return Err(Error::Unsupported("charstring type other than 2"));
        }
        let char_strings = Self::char_strings(data, &top, false)?;
        let num_glyphs = char_strings.len();
        if num_glyphs == 0 || num_glyphs > 65535 {
            return Err(Error::Malformed("CharStrings count"));
        }
        let cid = find(&top, op::ROS).is_some();
        let charset_at = number(&top, op::CHARSET).unwrap_or(0.0) as usize;
        let (charset, charset_format) = read_charset(data, charset_at, num_glyphs as usize, cid)?;
        let mut cff = Cff {
            data,
            cff2: false,
            name,
            top,
            strings,
            global_subrs,
            char_strings,
            charset,
            charset_format,
            encoding: None,
            private: Private::default(),
            fd_array: Vec::new(),
            fd_select: Vec::new(),
            var_store: None,
            font_matrix: [0.001, 0.0, 0.0, 0.001, 0.0, 0.0],
        };
        cff.font_matrix = matrix(&cff.top).unwrap_or(cff.font_matrix);
        if cid {
            cff.read_fds(None)?;
        } else {
            cff.private = Self::private(data, &cff.top, None)?;
            let enc_at = number(&cff.top, op::ENCODING).unwrap_or(0.0) as usize;
            cff.encoding = Some(cff.read_encoding(enc_at)?);
        }
        Ok(cff)
    }

    /// A CFF2 table.
    pub fn parse_cff2(data: &'a [u8]) -> Result<Cff<'a>> {
        let mut r = Reader::new(data);
        let major = r.u8()?;
        r.skip(1)?;
        let header = r.u8()? as usize;
        let top_len = r.u16()? as usize;
        if major != 2 || header < 5 {
            return Err(Error::Malformed("CFF2 header"));
        }
        let top = parse_dict(slice(data, header, top_len)?, None)?;
        let mut r = Reader::at(data, header + top_len)?;
        let global_subrs = Index::read(&mut r, true)?;
        let char_strings = Self::char_strings(data, &top, true)?;
        if char_strings.is_empty() || char_strings.len() > 65535 {
            return Err(Error::Malformed("CharStrings count"));
        }
        let var_store = match number(&top, op::VSTORE) {
            Some(at) => {
                let at = at as usize;
                let len = u16_at(data, at)? as usize;
                Some(ItemVariationStore::parse(slice(data, at + 2, len)?)?)
            }
            None => None,
        };
        let mut cff = Cff {
            data,
            cff2: true,
            name: &[],
            top,
            strings: Index::default(),
            global_subrs,
            char_strings,
            charset: Vec::new(),
            charset_format: 0,
            encoding: None,
            private: Private::default(),
            fd_array: Vec::new(),
            fd_select: Vec::new(),
            var_store,
            font_matrix: [0.001, 0.0, 0.0, 0.001, 0.0, 0.0],
        };
        cff.font_matrix = matrix(&cff.top).unwrap_or(cff.font_matrix);
        let store = cff.var_store.clone();
        let regions = move |vsindex: u16| -> usize {
            store.as_ref().and_then(|s| s.subtable_regions(vsindex)).map_or(0, |r| r.len())
        };
        cff.read_fds(Some(&regions))?;
        Ok(cff)
    }

    fn char_strings(data: &'a [u8], top: &[Entry], cff2: bool) -> Result<Index<'a>> {
        let at = number(top, op::CHAR_STRINGS).ok_or(Error::Malformed("no CharStrings"))? as usize;
        Index::read(&mut Reader::at(data, at)?, cff2)
    }

    fn private(data: &'a [u8], dict: &[Entry], regions: Option<&dyn Fn(u16) -> usize>) -> Result<Private<'a>> {
        let Some(p) = find(dict, op::PRIVATE) else { return Ok(Private::default()) };
        if p.len() < 2 {
            return Err(Error::Malformed("Private operands"));
        }
        let (size, at) = (p[0].value as usize, p[1].value as usize);
        let raw = slice(data, at, size)?;
        let entries = parse_dict(raw, regions)?;
        let subrs = match number(&entries, op::SUBRS) {
            Some(off) if off > 0.0 => {
                let sub_at = at.checked_add(off as usize).ok_or(Error::Truncated)?;
                Index::read(&mut Reader::at(data, sub_at)?, regions.is_some())?
            }
            _ => Index::default(),
        };
        Ok(Private {
            default_width: number(&entries, op::DEFAULT_WIDTH_X).unwrap_or(0.0),
            nominal_width: number(&entries, op::NOMINAL_WIDTH_X).unwrap_or(0.0),
            vsindex: number(&entries, op::VSINDEX).unwrap_or(0.0) as u16,
            subrs,
            entries,
            raw,
        })
    }

    fn read_fds(&mut self, regions: Option<&dyn Fn(u16) -> usize>) -> Result<()> {
        let cff2 = self.cff2;
        let n = self.char_strings.len() as usize;
        let fd_at = number(&self.top, op::FD_ARRAY).ok_or(Error::Malformed("no FDArray"))? as usize;
        let fds = Index::read(&mut Reader::at(self.data, fd_at)?, cff2)?;
        if fds.is_empty() || fds.len() > MAX_FDS {
            return Err(Error::Malformed("FDArray count"));
        }
        for i in 0..fds.len() {
            let entries = parse_dict(fds.get(i).ok_or(Error::Malformed("font DICT"))?, None)?;
            let private = Self::private(self.data, &entries, regions)?;
            self.fd_array.push(FontDict { entries, private });
        }
        self.fd_select = match number(&self.top, op::FD_SELECT) {
            Some(at) => read_fd_select(self.data, at as usize, n, fds.len())?,
            None if fds.len() == 1 => vec![0; n],
            None => return Err(Error::Malformed("no FDSelect")),
        };
        Ok(())
    }

    fn read_encoding(&self, at: usize) -> Result<Box<[u16; 256]>> {
        let mut enc = Box::new([0u16; 256]);
        let predefined: Option<&[u16; 256]> = match at {
            0 => Some(&predefined::STANDARD_ENCODING),
            1 => Some(&predefined::EXPERT_ENCODING),
            _ => None,
        };
        if let Some(table) = predefined {
            for (code, &sid) in table.iter().enumerate() {
                if sid != 0 {
                    enc[code] = self.glyph_for_sid(sid).unwrap_or(0);
                }
            }
            return Ok(enc);
        }
        let mut r = Reader::at(self.data, at)?;
        let format = r.u8()?;
        match format & 0x7F {
            0 => {
                let n = r.u8()? as u16;
                for gid in 1..=n {
                    let code = r.u8()?;
                    if gid < self.char_strings.len() as u16 {
                        enc[code as usize] = gid;
                    }
                }
            }
            1 => {
                let ranges = r.u8()?;
                let mut gid = 1u32;
                for _ in 0..ranges {
                    let first = r.u8()? as u32;
                    let left = r.u8()? as u32;
                    for code in first..=(first + left).min(255) {
                        if gid < self.char_strings.len() {
                            enc[code as usize] = gid as u16;
                        }
                        gid += 1;
                    }
                }
            }
            _ => return Err(Error::Malformed("encoding format")),
        }
        if format & 0x80 != 0 {
            // Supplements: extra codes for glyphs already encoded, by SID.
            let n = r.u8()?;
            for _ in 0..n {
                let code = r.u8()?;
                let sid = r.u16()?;
                if let Some(g) = self.glyph_for_sid(sid) {
                    enc[code as usize] = g;
                }
            }
        }
        Ok(enc)
    }

    pub fn num_glyphs(&self) -> u16 {
        self.char_strings.len() as u16
    }

    pub fn is_cid(&self) -> bool {
        !self.cff2 && !self.fd_array.is_empty()
    }

    /// A string by SID: standard strings first, then the font's String INDEX.
    pub fn string(&self, sid: u16) -> Option<&'a str> {
        if (sid as usize) < predefined::STANDARD_STRINGS.len() {
            return Some(predefined::STANDARD_STRINGS[sid as usize]);
        }
        let s = self.strings.get(sid as u32 - predefined::STANDARD_STRINGS.len() as u32)?;
        std::str::from_utf8(s).ok()
    }

    /// A Top DICT string entry (FullName, FamilyName, Weight, …).
    pub fn top_string(&self, operator: u16) -> Option<&'a str> {
        self.string(number(&self.top, operator)? as u16)
    }

    pub fn top_number(&self, operator: u16) -> Option<f64> {
        number(&self.top, operator)
    }

    /// FontBBox in font units.
    pub fn font_bbox(&self) -> Option<[f64; 4]> {
        let o = find(&self.top, op::FONT_BBOX)?;
        (o.len() >= 4).then(|| [o[0].value, o[1].value, o[2].value, o[3].value])
    }

    /// The glyph's name (name-keyed fonts).
    pub fn glyph_name(&self, glyph: u16) -> Option<&'a str> {
        if self.cff2 || self.is_cid() {
            return None;
        }
        self.string(*self.charset.get(glyph as usize)?)
    }

    /// The glyph's CID (CID-keyed fonts).
    pub fn cid(&self, glyph: u16) -> Option<u16> {
        if !self.is_cid() {
            return None;
        }
        self.charset.get(glyph as usize).copied()
    }

    /// The glyph for a CID (CID-keyed fonts).
    pub fn glyph_for_cid(&self, cid: u16) -> Option<u16> {
        if !self.is_cid() {
            return None;
        }
        self.charset.iter().position(|&c| c == cid).map(|g| g as u16)
    }

    fn glyph_for_sid(&self, sid: u16) -> Option<u16> {
        self.charset.iter().position(|&s| s == sid).map(|g| g as u16)
    }

    /// The glyph named `name` (name-keyed fonts).
    pub fn glyph_by_name(&self, name: &str) -> Option<u16> {
        if self.cff2 || self.is_cid() {
            return None;
        }
        if let Some(sid) = predefined::sid_for_name(name)
            && let Some(g) = self.glyph_for_sid(sid) {
                return Some(g);
            }
        (0..self.strings.len())
            .find(|&i| self.strings.get(i) == Some(name.as_bytes()))
            .and_then(|i| self.glyph_for_sid((i + predefined::STANDARD_STRINGS.len() as u32) as u16))
    }

    /// The glyph the font's built-in encoding gives a code.
    pub fn glyph_for_code(&self, code: u8) -> Option<u16> {
        self.encoding.as_ref().map(|e| e[code as usize]).filter(|&g| g != 0)
    }

    /// The Private DICT a glyph's charstring runs with.
    pub fn private_for(&self, glyph: u16) -> &Private<'a> {
        if self.fd_array.is_empty() {
            return &self.private;
        }
        let fd = self.fd_select.get(glyph as usize).copied().unwrap_or(0) as usize;
        &self.fd_array.get(fd).unwrap_or(&self.fd_array[0]).private
    }

    /// Draws the glyph into `sink` (font units) and returns its advance width (CFF2 glyphs have
    /// none in the charstring: 0).
    pub fn outline(&self, glyph: u16, coords: &[i16], sink: &mut dyn OutlineSink) -> Result<f64> {
        charstring::run(self, glyph, coords, Some(sink))
    }

    /// The advance width a charstring gives (name-keyed and CID-keyed CFF).
    pub fn width(&self, glyph: u16) -> Result<f32> {
        Ok(charstring::run(self, glyph, &[], None)? as f32)
    }
}

fn matrix(top: &[Entry]) -> Option<[f64; 6]> {
    let o = find(top, op::FONT_MATRIX)?;
    if o.len() < 6 {
        return None;
    }
    let m = [o[0].value, o[1].value, o[2].value, o[3].value, o[4].value, o[5].value];
    // A degenerate matrix can't map glyphs; the default is used instead.
    (m[0] * m[3] - m[1] * m[2] != 0.0).then_some(m)
}

/// The charset: SID (or CID) per glyph, glyph 0 being .notdef (0).
fn read_charset(data: &[u8], at: usize, n: usize, cid: bool) -> Result<(Vec<u16>, u8)> {
    let mut out = Vec::with_capacity(n);
    out.push(0u16);
    match at {
        0 if !cid => {
            out.extend((1..n.min(229)).map(|i| i as u16));
            out.resize(n, 0);
            return Ok((out, 0));
        }
        1 if !cid => {
            out.extend(predefined::EXPERT_CHARSET.iter().skip(1).take(n - 1));
            out.resize(n, 0);
            return Ok((out, 1));
        }
        2 if !cid => {
            out.extend(predefined::EXPERT_SUBSET_CHARSET.iter().skip(1).take(n - 1));
            out.resize(n, 0);
            return Ok((out, 2));
        }
        0..=2 => {
            // A CID-keyed font without a charset: identity.
            out.extend((1..n).map(|i| i as u16));
            return Ok((out, 0));
        }
        _ => {}
    }
    let mut r = Reader::at(data, at)?;
    let format = r.u8()?;
    match format {
        0 => {
            for _ in 1..n {
                out.push(r.u16()?);
            }
        }
        1 | 2 => {
            while out.len() < n {
                let first = r.u16()? as u32;
                let left = if format == 1 { r.u8()? as u32 } else { r.u16()? as u32 };
                for k in 0..=left {
                    if out.len() >= n {
                        break;
                    }
                    out.push((first + k).min(65535) as u16);
                }
            }
        }
        _ => return Err(Error::Malformed("charset format")),
    }
    Ok((out, format + 3))
}

/// FDSelect: font DICT per glyph (formats 0 and 3; 4 in CFF2).
fn read_fd_select(data: &[u8], at: usize, n: usize, fds: u32) -> Result<Vec<u16>> {
    let d = tail(data, at)?;
    let format = *d.first().ok_or(Error::Truncated)?;
    let mut out = vec![0u16; n];
    match format {
        0 => {
            let s = slice(d, 1, n)?;
            for (o, &v) in out.iter_mut().zip(s) {
                *o = v as u16;
            }
        }
        3 | 4 => {
            let (count, first_at, rec) = if format == 3 {
                (u16_at(d, 1)? as usize, 3, 3)
            } else {
                (u32_at(d, 1)? as usize, 5, 6)
            };
            let read_gid = |at: usize| -> Result<usize> {
                Ok(if format == 3 { u16_at(d, at)? as usize } else { u32_at(d, at)? as usize })
            };
            let sentinel = if format == 3 { 2 } else { 4 };
            slice(d, first_at, count.checked_mul(rec).ok_or(Error::Truncated)? + sentinel)?;
            for i in 0..count {
                let at = first_at + i * rec;
                let first = read_gid(at)?;
                let fd = if format == 3 { d[at + 2] as u16 } else { u16_at(d, at + 4)? };
                let next = read_gid(at + rec)?;
                if first > next || next > n {
                    return Err(Error::Malformed("FDSelect ranges"));
                }
                out[first..next].fill(fd);
            }
        }
        _ => return Err(Error::Malformed("FDSelect format")),
    }
    if out.iter().any(|&f| f as u32 >= fds) {
        return Err(Error::Malformed("FDSelect index"));
    }
    Ok(out)
}
