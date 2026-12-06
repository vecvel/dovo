//! The old `kern` table: pair kerning in format 0 (sorted pairs) and format 2 (class arrays), in
//! both the OpenType header (version 0) and the Apple header (version 1). Only horizontal,
//! non-cross-stream subtables kern; minimum-value subtables are skipped.

use crate::error::{Error, Result};
use crate::parse::{Reader, i16_at, slice, u16_at};

#[derive(Clone, Copy, Debug)]
enum Format<'a> {
    /// nPairs, then 6-byte (left, right, value) records sorted by (left, right).
    Pairs { pairs: &'a [u8] },
    /// The whole subtable (offsets in it are from the subtable's start in the Apple layout,
    /// from the header in the OpenType layout; both point inside `data`).
    Classes { data: &'a [u8], base: usize },
}

#[derive(Clone, Debug, Default)]
pub struct Kern<'a> {
    subtables: Vec<(Format<'a>, bool)>, // (format, overrides accumulated value)
}

const MAX_SUBTABLES: usize = 64;

impl<'a> Kern<'a> {
    pub fn parse(data: &'a [u8]) -> Result<Kern<'a>> {
        let mut r = Reader::new(data);
        let version = r.u16()?;
        let mut k = Kern::default();
        if version == 0 {
            let n = r.u16()? as usize;
            for _ in 0..n.min(MAX_SUBTABLES) {
                let start = r.pos();
                r.skip(2)?; // subtable version
                let length = r.u16()? as usize;
                let coverage = r.u16()?;
                let format = coverage >> 8;
                let horizontal = coverage & 1 != 0;
                let minimum = coverage & 2 != 0;
                let cross = coverage & 4 != 0;
                let overrides = coverage & 8 != 0;
                // Some fonts give a 16-bit length that overflowed for a large format 0 table:
                // the pair count then decides the extent.
                let body = r.pos();
                let next = if format == 0 {
                    let pairs = u16_at(data, body)? as usize;
                    body + 8 + pairs * 6
                } else {
                    start + length.max(6)
                };
                if horizontal && !minimum && !cross
                    && let Some(f) = Self::format(data, body, format, start)? {
                        k.subtables.push((f, overrides));
                    }
                r = Reader::at(data, next.min(data.len()))?;
            }
        } else if version == 1 {
            r.skip(2)?;
            let n = r.u32()? as usize;
            for _ in 0..n.min(MAX_SUBTABLES) {
                let start = r.pos();
                let length = r.u32()? as usize;
                let coverage = r.u16()?;
                r.skip(2)?; // tuple index
                let format = coverage & 0xFF;
                let vertical = coverage & 0x8000 != 0;
                let cross = coverage & 0x4000 != 0;
                let variation = coverage & 0x2000 != 0;
                if !vertical && !cross && !variation
                    && let Some(f) = Self::format(data, r.pos(), format, start)? {
                        k.subtables.push((f, false));
                    }
                let next = start.checked_add(length.max(8)).ok_or(Error::Truncated)?;
                if next > data.len() {
                    break;
                }
                r = Reader::at(data, next)?;
            }
        } else {
            return Err(Error::Malformed("kern version"));
        }
        Ok(k)
    }

    fn format(data: &'a [u8], body: usize, format: u16, start: usize) -> Result<Option<Format<'a>>> {
        Ok(match format {
            0 => {
                let n = u16_at(data, body)? as usize;
                // A table cut short keeps the pairs that are whole.
                let avail = data.len().saturating_sub(body + 8) / 6;
                Some(Format::Pairs { pairs: slice(data, body + 8, n.min(avail) * 6)? })
            }
            2 => Some(Format::Classes { data, base: start }),
            _ => None,
        })
    }

    pub fn is_empty(&self) -> bool {
        self.subtables.is_empty()
    }

    /// The kerning between `left` and `right` in font units.
    pub fn pair(&self, left: u16, right: u16) -> i32 {
        let mut total = 0i32;
        for (f, overrides) in &self.subtables {
            let v = match *f {
                Format::Pairs { pairs } => pair0(pairs, left, right),
                Format::Classes { data, base } => pair2(data, base, left, right),
            };
            if let Some(v) = v {
                total = if *overrides { v as i32 } else { total + v as i32 };
            }
        }
        total
    }
}

fn pair0(pairs: &[u8], left: u16, right: u16) -> Option<i16> {
    let key = ((left as u32) << 16) | right as u32;
    let (mut lo, mut hi) = (0usize, pairs.len() / 6);
    while lo < hi {
        let mid = (lo + hi) / 2;
        let at = mid * 6;
        let k = ((u16_at(pairs, at).ok()? as u32) << 16) | u16_at(pairs, at + 2).ok()? as u32;
        match k.cmp(&key) {
            std::cmp::Ordering::Less => lo = mid + 1,
            std::cmp::Ordering::Greater => hi = mid,
            std::cmp::Ordering::Equal => return i16_at(pairs, at + 4).ok(),
        }
    }
    None
}

/// Format 2: rowWidth, then offsets (from the subtable start) to the left class table, the right
/// class table and the kerning array. Class values are byte offsets from the subtable start: left
/// values are row offsets that include the array's offset, right values column offsets; their
/// sum locates the value. A glyph outside a class table is class 0, which points before the
/// array and so kerns nothing.
fn pair2(data: &[u8], base: usize, left: u16, right: u16) -> Option<i16> {
    // The four header fields follow the subtable header (6 bytes in OpenType layout; the Apple
    // layout's 8 bytes are skipped by `body`, but its offsets are from `base` too).
    let hdr = if u16_at(data, 0).ok()? == 0 { base + 6 } else { base + 8 };
    let left_table = base + u16_at(data, hdr + 2).ok()? as usize;
    let right_table = base + u16_at(data, hdr + 4).ok()? as usize;
    let array = base + u16_at(data, hdr + 6).ok()? as usize;
    let class = |table: usize, glyph: u16| -> Option<usize> {
        let first = u16_at(data, table).ok()?;
        let n = u16_at(data, table + 2).ok()?;
        let i = glyph.checked_sub(first)?;
        if i >= n {
            return None;
        }
        Some(u16_at(data, table + 4 + i as usize * 2).ok()? as usize)
    };
    let l = class(left_table, left).unwrap_or(0);
    let r = class(right_table, right).unwrap_or(0);
    let at = base + l + r;
    if at < array {
        return None;
    }
    i16_at(data, at).ok()
}
