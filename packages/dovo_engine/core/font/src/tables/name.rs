//! `name`: the font's names (family, style, full name, PostScript name, …) in their platform
//! encodings, decoded to strings.

use crate::encoding::mac_roman_to_char;
use crate::error::{Error, Result};
use crate::parse::{Reader, slice};

pub const FAMILY: u16 = 1;
pub const SUBFAMILY: u16 = 2;
pub const UNIQUE_ID: u16 = 3;
pub const FULL_NAME: u16 = 4;
pub const VERSION: u16 = 5;
pub const POSTSCRIPT_NAME: u16 = 6;
pub const TYPOGRAPHIC_FAMILY: u16 = 16;
pub const TYPOGRAPHIC_SUBFAMILY: u16 = 17;
pub const VARIATIONS_PS_PREFIX: u16 = 25;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Record<'a> {
    pub platform: u16,
    pub encoding: u16,
    pub language: u16,
    pub name_id: u16,
    pub bytes: &'a [u8],
}

impl Record<'_> {
    /// The string, when its platform and encoding are ones text can be decoded from: Unicode
    /// and Windows (UTF-16BE) and Macintosh Roman.
    pub fn decode(&self) -> Option<String> {
        match (self.platform, self.encoding) {
            (0, _) | (3, 0) | (3, 1) | (3, 10) => {
                let units = self.bytes.as_chunks::<2>().0.iter().map(|c| u16::from_be_bytes([c[0], c[1]]));
                Some(char::decode_utf16(units).map(|c| c.unwrap_or('\u{FFFD}')).collect())
            }
            (1, 0) => Some(self.bytes.iter().map(|&b| mac_roman_to_char(b)).collect()),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct Name<'a> {
    records: Vec<Record<'a>>,
}

const MAX_RECORDS: usize = 4096;

impl<'a> Name<'a> {
    pub fn parse(data: &'a [u8]) -> Result<Name<'a>> {
        let mut r = Reader::new(data);
        let version = r.u16()?;
        if version > 1 {
            return Err(Error::Malformed("name version"));
        }
        let count = r.u16()? as usize;
        let storage = r.u16()? as usize;
        let mut records = Vec::with_capacity(count.min(MAX_RECORDS));
        for _ in 0..count.min(MAX_RECORDS) {
            let (platform, encoding, language, name_id) = (r.u16()?, r.u16()?, r.u16()?, r.u16()?);
            let (len, off) = (r.u16()? as usize, r.u16()? as usize);
            // A record pointing outside the storage is skipped, not fatal.
            if let Ok(bytes) = slice(data, storage + off, len) {
                records.push(Record { platform, encoding, language, name_id, bytes });
            }
        }
        Ok(Name { records })
    }

    pub fn records(&self) -> &[Record<'a>] {
        &self.records
    }

    /// The name with id `id`, preferring Windows US English, then any Windows or Unicode English,
    /// then Macintosh English, then anything decodable.
    pub fn get(&self, id: u16) -> Option<String> {
        let rank = |r: &Record| -> u8 {
            match (r.platform, r.encoding, r.language) {
                (3, 1 | 10, 0x409) => 0,
                (3, 1 | 10, l) if l & 0xFF == 0x09 => 1,
                (0, _, _) => 2,
                (1, 0, 0) => 3,
                (3, 1 | 10, _) => 4,
                _ => 5,
            }
        };
        self.records
            .iter()
            .filter(|r| r.name_id == id)
            .filter_map(|r| Some((rank(r), r.decode()?)))
            .filter(|(_, s)| !s.is_empty())
            .min_by_key(|(k, _)| *k)
            .map(|(_, s)| s)
    }
}
