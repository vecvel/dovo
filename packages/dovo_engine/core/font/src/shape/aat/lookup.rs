//! AAT lookup tables: a glyph to a value, in one of six layouts (TrueType Reference Manual,
//! "AAT special tables", lookup tables).
//!
//! - format 0: one value per glyph of the font;
//! - format 2: sorted segments (last glyph, first glyph) with one value each;
//! - format 4: sorted segments whose value is an offset, from the lookup table, to one value
//!   per glyph of the segment;
//! - format 6: sorted single glyphs with a value each;
//! - format 8: a trimmed array of values from a first glyph;
//! - format 10: a trimmed array of 1-, 2-, 3- or 4-byte values.
//!
//! The segment formats start with a binary search header whose unit size is the record stride;
//! a last record of all 0xFFFF only ends the list. Every read is checked: a lookup that runs past
//! its data has no value for the glyphs it can't reach.

use super::super::layout::u16_;
use super::compiled::Entries;

#[derive(Clone, Copy, Debug)]
pub(in crate::shape) struct Lookup<'a> {
    data: &'a [u8],
    /// Bytes per value in formats 0 to 8 (2 or 4).
    value_size: usize,
}

/// A big-endian unsigned value of 1 to 4 bytes.
fn value_at(data: &[u8], at: usize, size: usize) -> Option<u32> {
    let b = data.get(at..at.checked_add(size)?)?;
    Some(b.iter().fold(0u32, |v, &x| (v << 8) | x as u32))
}

/// Where the records of the segment formats start (after the format and the search header).
const RECORDS: usize = 12;

impl<'a> Lookup<'a> {
    /// A lookup at the start of `data` whose values are `value_size` bytes.
    pub fn new(data: &'a [u8], value_size: usize) -> Lookup<'a> {
        Lookup { data, value_size }
    }

    /// The value for `glyph`, `None` when the lookup has none.
    pub fn get(&self, glyph: u16, num_glyphs: u16) -> Option<u32> {
        let d = self.data;
        let vs = self.value_size;
        match u16_(d, 0)? {
            0 => {
                if glyph >= num_glyphs {
                    return None;
                }
                value_at(d, 2 + glyph as usize * vs, vs)
            }
            2 => {
                let (_, at) = self.search(glyph, 4 + vs, 2)?;
                value_at(d, at + 4, vs)
            }
            4 => {
                let (first, at) = self.search(glyph, 6, 2)?;
                let offset = u16_(d, at + 4)? as usize;
                value_at(d, offset + (glyph - first) as usize * vs, vs)
            }
            6 => {
                let (_, at) = self.search(glyph, 2 + vs, 1)?;
                value_at(d, at + 2, vs)
            }
            8 => {
                let first = u16_(d, 2)?;
                let count = u16_(d, 4)?;
                let i = glyph.checked_sub(first).filter(|&i| i < count)?;
                value_at(d, 6 + i as usize * vs, vs)
            }
            10 => {
                let size = u16_(d, 2)? as usize;
                if size == 0 || size > 4 {
                    return None;
                }
                let first = u16_(d, 4)?;
                let count = u16_(d, 6)?;
                let i = glyph.checked_sub(first).filter(|&i| i < count)?;
                value_at(d, 8 + i as usize * size, size)
            }
            _ => None,
        }
    }

    /// Every glyph below `limit` the lookup gives a value, with the value, in glyph order: what
    /// `get` gives each of them. `None` when the records are out of order, overlap or run past
    /// the data, where only `get`'s own search tells what a glyph gets.
    pub fn entries(&self, limit: u16) -> Option<Entries> {
        let d = self.data;
        let vs = self.value_size;
        let mut out = Vec::new();
        let Some(format) = u16_(d, 0) else { return Some(out) };
        let array = |first: u32, count: u32, at: usize, size: usize, out: &mut Entries| {
            for i in 0..count.min((limit as u32).saturating_sub(first)) {
                if let Some(v) = value_at(d, at + i as usize * size, size) {
                    out.push(((first + i) as u16, v));
                }
            }
        };
        match format {
            0 => array(0, limit as u32, 2, vs, &mut out),
            2 | 4 | 6 => {
                let (min_unit, words) = match format {
                    2 => (4 + vs, 2),
                    4 => (6, 2),
                    _ => (2 + vs, 1),
                };
                let (Some(unit), Some(mut n)) = (u16_(d, 2).map(|u| u as usize), u16_(d, 4).map(|n| n as usize)) else { return Some(out) };
                if unit < min_unit {
                    return Some(out);
                }
                if n > 0 && (0..words).all(|w| u16_(d, RECORDS + (n - 1) * unit + w * 2) == Some(0xFFFF)) {
                    n -= 1;
                }
                let mut next = 0u32;
                for k in 0..n {
                    let at = RECORDS + k * unit;
                    let (first, last) = if words == 1 {
                        let g = u16_(d, at)?;
                        (g, g)
                    } else {
                        (u16_(d, at + 2)?, u16_(d, at)?)
                    };
                    if (first as u32) < next || first > last {
                        return None;
                    }
                    next = last as u32 + 1;
                    match format {
                        4 => array(first as u32, (last - first) as u32 + 1, u16_(d, at + 4)? as usize, vs, &mut out),
                        _ => {
                            if let Some(v) = value_at(d, at + 2 * words, vs) {
                                out.extend((first..=last).take_while(|&g| g < limit).map(|g| (g, v)));
                            }
                        }
                    }
                }
            }
            8 => {
                if let (Some(first), Some(count)) = (u16_(d, 2), u16_(d, 4)) {
                    array(first as u32, count as u32, 6, vs, &mut out);
                }
            }
            10 => {
                let size = u16_(d, 2).unwrap_or(0) as usize;
                if let (1..=4, Some(first), Some(count)) = (size, u16_(d, 4), u16_(d, 6)) {
                    array(first as u32, count as u32, 8, size, &mut out);
                }
            }
            _ => {}
        }
        Some(out)
    }

    /// Binary search of the segment formats: (the record's first glyph, the record's offset).
    /// Records of formats 2 and 4 start (last, first); format 6 with one glyph (`words` 1).
    fn search(&self, glyph: u16, min_unit: usize, words: usize) -> Option<(u16, usize)> {
        let d = self.data;
        let unit = u16_(d, 2)? as usize;
        let mut n = u16_(d, 4)? as usize;
        if unit < min_unit {
            return None;
        }
        if n > 0 && (0..words).all(|w| u16_(d, RECORDS + (n - 1) * unit + w * 2) == Some(0xFFFF)) {
            n -= 1;
        }
        let (mut lo, mut hi) = (0usize, n);
        while lo < hi {
            let mid = (lo + hi) / 2;
            let at = RECORDS + mid * unit;
            let (first, last) = if words == 1 {
                let g = u16_(d, at)?;
                (g, g)
            } else {
                (u16_(d, at + 2)?, u16_(d, at)?)
            };
            if glyph < first {
                hi = mid;
            } else if glyph > last {
                lo = mid + 1;
            } else {
                return Some((first, at));
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn be(v: &[u16]) -> Vec<u8> {
        v.iter().flat_map(|x| x.to_be_bytes()).collect()
    }

    #[test]
    fn every_format() {
        // Format 0 over 4 glyphs.
        let l0 = be(&[0, 10, 11, 12, 13]);
        let l = Lookup::new(&l0, 2);
        assert_eq!((l.get(2, 4), l.get(4, 4)), (Some(12), None));
        // Format 2: segments 3..=5 -> 7, 9..=9 -> 8, then the end marker.
        let l2 = be(&[2, 6, 3, 12, 1, 6, 5, 3, 7, 9, 9, 8, 0xFFFF, 0xFFFF, 0]);
        let l = Lookup::new(&l2, 2);
        assert_eq!((l.get(3, 99), l.get(5, 99), l.get(9, 99), l.get(6, 99), l.get(0xFFFF, 99)), (Some(7), Some(7), Some(8), None, None));
        // Format 4: one segment 10..=11 with values at offset 18.
        let l4 = be(&[4, 6, 1, 6, 0, 0, 11, 10, 18, 70, 71]);
        let l = Lookup::new(&l4, 2);
        assert_eq!((l.get(10, 99), l.get(11, 99), l.get(12, 99)), (Some(70), Some(71), None));
        // Format 6: single glyphs 4 and 8.
        let l6 = be(&[6, 4, 2, 4, 1, 0, 4, 40, 8, 80]);
        let l = Lookup::new(&l6, 2);
        assert_eq!((l.get(4, 99), l.get(8, 99), l.get(5, 99)), (Some(40), Some(80), None));
        // Format 8 from glyph 5.
        let l8 = be(&[8, 5, 2, 50, 60]);
        let l = Lookup::new(&l8, 2);
        assert_eq!((l.get(4, 99), l.get(6, 99), l.get(7, 99)), (None, Some(60), None));
        // Format 10 with 1-byte values.
        let mut l10 = be(&[10, 1, 2, 3]);
        l10.extend_from_slice(&[7, 8, 9]);
        let l = Lookup::new(&l10, 2);
        assert_eq!((l.get(2, 99), l.get(4, 99), l.get(5, 99)), (Some(7), Some(9), None));
        // 32-bit values.
        let l832: Vec<u8> = [be(&[8, 1, 1]), 0x0001_0002u32.to_be_bytes().to_vec()].concat();
        assert_eq!(Lookup::new(&l832, 4).get(1, 9), Some(0x0001_0002));
    }

    /// `entries` lists exactly what `get` gives every glyph below the limit.
    fn same_as_get(data: &[u8], vs: usize, limit: u16) {
        let l = Lookup::new(data, vs);
        let listed = l.entries(limit).expect("sorted");
        let got: Vec<(u16, u32)> = (0..limit).filter_map(|g| l.get(g, limit).map(|v| (g, v))).collect();
        assert_eq!(listed, got);
    }

    #[test]
    fn entries_match_get() {
        same_as_get(&be(&[0, 10, 11, 12, 13]), 2, 4);
        same_as_get(&be(&[2, 6, 3, 12, 1, 6, 5, 3, 7, 9, 9, 8, 0xFFFF, 0xFFFF, 0]), 2, 99);
        same_as_get(&be(&[2, 6, 3, 12, 1, 6, 5, 3, 7, 9, 9, 8, 0xFFFF, 0xFFFF, 0]), 2, 5);
        same_as_get(&be(&[4, 6, 1, 6, 0, 0, 11, 10, 18, 70, 71]), 2, 99);
        same_as_get(&be(&[6, 4, 2, 4, 1, 0, 4, 40, 8, 80]), 2, 99);
        same_as_get(&be(&[8, 5, 2, 50, 60]), 2, 99);
        same_as_get(&be(&[8, 5, 2, 50, 60]), 2, 6);
        let mut l10 = be(&[10, 1, 2, 3]);
        l10.extend_from_slice(&[7, 8, 9]);
        same_as_get(&l10, 2, 99);
        // A value past the data: neither gives one.
        same_as_get(&be(&[4, 6, 1, 6, 0, 0, 11, 10, 18, 70]), 2, 99);
    }

    #[test]
    fn unsorted_lookups_have_no_entries() {
        // Segments out of order, overlapping, and single glyphs repeated.
        for data in [be(&[2, 6, 2, 12, 1, 9, 9, 8, 5, 3, 7]), be(&[2, 6, 2, 12, 1, 6, 3, 7, 7, 5, 8]), be(&[6, 4, 2, 4, 1, 0, 4, 40, 4, 80])] {
            assert_eq!(Lookup::new(&data, 2).entries(99), None);
        }
    }

    #[test]
    fn damaged_lookups_have_no_values() {
        for data in [be(&[0]), be(&[2, 1, 5]), be(&[4, 6, 1, 6, 0, 0, 11, 10, 900]), be(&[8, 0, 9, 1]), be(&[10, 7, 0, 1, 0]), be(&[99])] {
            let l = Lookup::new(&data, 2);
            for g in [0u16, 1, 10, 11, 0xFFFF] {
                let _ = l.get(g, 20);
            }
        }
        assert_eq!(Lookup::new(&be(&[4, 6, 1, 6, 0, 0, 11, 10, 900]), 2).get(10, 99), None);
    }
}
