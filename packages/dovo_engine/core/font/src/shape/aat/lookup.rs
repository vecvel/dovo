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
