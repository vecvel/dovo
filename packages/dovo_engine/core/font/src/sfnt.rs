//! The sfnt container: the table directory of a TrueType or OpenType font, collections of them
//! (`.ttc`, `.otc`), and table checksums.

use crate::error::{Error, Result};
use crate::parse::{Reader, Tag, slice, u32_at};

pub const TRUETYPE: u32 = 0x0001_0000;
pub const OPENTYPE_CFF: u32 = u32::from_be_bytes(*b"OTTO");
pub const APPLE_TRUE: u32 = u32::from_be_bytes(*b"true");
pub const COLLECTION: u32 = u32::from_be_bytes(*b"ttcf");

/// One entry of the table directory.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TableRecord {
    pub tag: Tag,
    pub checksum: u32,
    pub offset: u32,
    pub length: u32,
}

/// A font's table directory over the file's bytes.
#[derive(Clone, Debug)]
pub struct Directory<'a> {
    pub data: &'a [u8],
    pub version: u32,
    /// Sorted by tag.
    pub tables: Vec<TableRecord>,
}

const MAX_TABLES: usize = 512;
const MAX_FONTS: u32 = 65536;

/// How many fonts the file holds: a collection's count, 1 for a single font.
pub fn font_count(data: &[u8]) -> Result<u32> {
    if u32_at(data, 0)? == COLLECTION {
        let n = u32_at(data, 8)?;
        if n == 0 || n > MAX_FONTS || n as usize * 4 + 12 > data.len() {
            return Err(Error::Malformed("collection font count"));
        }
        Ok(n)
    } else {
        Ok(1)
    }
}

impl<'a> Directory<'a> {
    /// The directory of font `index` (0 for a single font).
    pub fn parse(data: &'a [u8], index: u32) -> Result<Directory<'a>> {
        let mut start = 0usize;
        if u32_at(data, 0)? == COLLECTION {
            let n = font_count(data)?;
            if index >= n {
                return Err(Error::Malformed("collection index"));
            }
            start = u32_at(data, 12 + index as usize * 4)? as usize;
        } else if index != 0 {
            return Err(Error::Malformed("font index in a single font"));
        }
        let mut r = Reader::at(data, start)?;
        let version = r.u32()?;
        if !matches!(version, TRUETYPE | OPENTYPE_CFF | APPLE_TRUE) {
            return Err(Error::Malformed("sfnt version"));
        }
        let n = r.u16()? as usize;
        if n > MAX_TABLES {
            return Err(Error::Limit("table count"));
        }
        r.skip(6)?;
        let mut tables = Vec::with_capacity(n);
        for _ in 0..n {
            let rec = TableRecord { tag: r.tag()?, checksum: r.u32()?, offset: r.u32()?, length: r.u32()? };
            // A table outside the file is dropped; the font may still work without it.
            if slice(data, rec.offset as usize, rec.length as usize).is_ok() {
                tables.push(rec);
            }
        }
        tables.sort_by_key(|t| t.tag);
        tables.dedup_by_key(|t| t.tag);
        Ok(Directory { data, version, tables })
    }

    pub fn record(&self, tag: Tag) -> Option<&TableRecord> {
        self.tables.binary_search_by_key(&tag, |t| t.tag).ok().map(|i| &self.tables[i])
    }

    pub fn table(&self, tag: Tag) -> Option<&'a [u8]> {
        let r = self.record(tag)?;
        slice(self.data, r.offset as usize, r.length as usize).ok()
    }
}

/// The checksum of a table: the sum of its big-endian 32-bit words, the last one zero-padded.
pub fn checksum(data: &[u8]) -> u32 {
    let mut sum = 0u32;
    let (words, rest) = data.as_chunks::<4>();
    for w in words {
        sum = sum.wrapping_add(u32::from_be_bytes(*w));
    }
    if !rest.is_empty() {
        let mut w = [0u8; 4];
        w[..rest.len()].copy_from_slice(rest);
        sum = sum.wrapping_add(u32::from_be_bytes(w));
    }
    sum
}

/// Writes a single sfnt font from its tables: directory (sorted by tag, with the search fields),
/// tables 4-byte aligned and zero-padded, every checksum, and `head.checkSumAdjustment`.
pub fn write(version: u32, tables: &[(Tag, &[u8])]) -> Vec<u8> {
    let mut tables: Vec<(Tag, &[u8])> = tables.to_vec();
    tables.sort_by_key(|t| t.0);
    let n = tables.len() as u16;
    let mut out = Vec::new();
    out.extend_from_slice(&version.to_be_bytes());
    out.extend_from_slice(&n.to_be_bytes());
    let entry_selector = if n == 0 { 0 } else { 15 - n.leading_zeros() as u16 };
    let search_range = (1u16 << entry_selector) * 16;
    out.extend_from_slice(&search_range.to_be_bytes());
    out.extend_from_slice(&entry_selector.to_be_bytes());
    out.extend_from_slice(&(n * 16 - search_range.min(n * 16)).to_be_bytes());
    let mut offset = 12 + 16 * tables.len();
    let mut head_at = None;
    for (tag, data) in &tables {
        out.extend_from_slice(&tag.0);
        let sum = if tag.0 == *b"head" && data.len() >= 12 {
            let mut copy = data.to_vec();
            copy[8..12].fill(0);
            checksum(&copy)
        } else {
            checksum(data)
        };
        out.extend_from_slice(&sum.to_be_bytes());
        out.extend_from_slice(&(offset as u32).to_be_bytes());
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        offset += (data.len() + 3) & !3;
    }
    for (tag, data) in &tables {
        if tag.0 == *b"head" {
            head_at = Some(out.len());
        }
        out.extend_from_slice(data);
        while out.len() % 4 != 0 {
            out.push(0);
        }
    }
    if let Some(h) = head_at
        && out.len() >= h + 12 {
            out[h + 8..h + 12].fill(0);
            let adjust = 0xB1B0_AFBAu32.wrapping_sub(checksum(&out));
            out[h + 8..h + 12].copy_from_slice(&adjust.to_be_bytes());
        }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn written_font_reads_back_with_valid_checksums() {
        let mut head = [0u8; 54];
        head[0..2].copy_from_slice(&1u16.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        let tables = [(Tag(*b"head"), &head[..]), (Tag(*b"abcd"), &b"xyz"[..])];
        let out = write(TRUETYPE, &tables);
        let d = Directory::parse(&out, 0).unwrap();
        assert_eq!(d.tables.len(), 2);
        assert_eq!(d.table(Tag(*b"abcd")), Some(&b"xyz"[..]));
        for t in &d.tables {
            let mut data = d.table(t.tag).unwrap().to_vec();
            if t.tag.0 == *b"head" {
                data[8..12].fill(0);
            }
            assert_eq!(checksum(&data), t.checksum);
        }
        assert_eq!(checksum(&out), 0xB1B0_AFBA);
    }
}
