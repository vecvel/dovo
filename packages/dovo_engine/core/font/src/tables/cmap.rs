//! `cmap`: character codes to glyph ids, in every subtable format the specification defines
//! (0, 2, 4, 6, 8 is refused as deprecated mixed 16/32-bit, 10, 12, 13) and the Unicode Variation
//! Sequences of format 14.

use crate::error::{Error, Result};
use crate::parse::{Reader, tail, u16_at, u32_at};

/// One subtable: its format and the bytes from its start to the end of the `cmap` table (some
/// fonts declare a wrong length, so lookups bound themselves by the arrays, all checked).
#[derive(Clone, Copy, Debug)]
pub struct Subtable<'a> {
    pub platform: u16,
    pub encoding: u16,
    pub format: u16,
    data: &'a [u8],
}

/// The result of looking up a variation sequence.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Variant {
    /// The sequence is supported and shows the base character's default glyph.
    Default,
    /// The sequence has its own glyph.
    Glyph(u16),
}

#[derive(Clone, Debug, Default)]
pub struct Cmap<'a> {
    subtables: Vec<Subtable<'a>>,
    unicode: Option<usize>,
    symbol: Option<usize>,
    mac_roman: Option<usize>,
    variations: Option<&'a [u8]>,
}

const MAX_RECORDS: usize = 256;

impl<'a> Cmap<'a> {
    pub fn parse(data: &'a [u8]) -> Result<Cmap<'a>> {
        let mut r = Reader::new(data);
        if r.u16()? != 0 {
            return Err(Error::Malformed("cmap version"));
        }
        let n = r.u16()? as usize;
        let mut c = Cmap::default();
        for _ in 0..n.min(MAX_RECORDS) {
            let (platform, encoding, offset) = (r.u16()?, r.u16()?, r.u32()? as usize);
            let Ok(sub) = tail(data, offset) else { continue };
            let Ok(format) = u16_at(sub, 0) else { continue };
            let st = Subtable { platform, encoding, format, data: sub };
            if st.validate().is_err() {
                continue; // a damaged subtable is skipped; another may still map the text
            }
            if format == 14 {
                if platform == 0 && encoding == 5 {
                    c.variations = Some(sub);
                }
                continue;
            }
            c.subtables.push(st);
        }
        // Unicode subtables, best first: full repertoire, then the BMP.
        let rank = |s: &Subtable| -> Option<u8> {
            match (s.platform, s.encoding, s.format) {
                (3, 10, 12 | 13) => Some(0),
                (0, 6, 13) | (0, 4, 12 | 13) => Some(1),
                (0, 4 | 6, _) => Some(2),
                (3, 1, _) => Some(3),
                (0, 3, _) => Some(4),
                (0, 0..=2, _) => Some(5),
                (3, 10, _) => Some(6),
                _ => None,
            }
        };
        c.unicode = (0..c.subtables.len()).filter_map(|i| Some((rank(&c.subtables[i])?, i))).min().map(|(_, i)| i);
        c.symbol = c.subtables.iter().position(|s| s.platform == 3 && s.encoding == 0);
        c.mac_roman = c.subtables.iter().position(|s| s.platform == 1 && s.encoding == 0);
        Ok(c)
    }

    pub fn subtables(&self) -> &[Subtable<'a>] {
        &self.subtables
    }

    /// The subtable for a platform and encoding (PDF selects (3,1), (1,0) and (3,0) directly).
    pub fn subtable(&self, platform: u16, encoding: u16) -> Option<Subtable<'a>> {
        self.subtables.iter().find(|s| s.platform == platform && s.encoding == encoding).copied()
    }

    /// The best Unicode subtable.
    pub fn unicode_subtable(&self) -> Option<Subtable<'a>> {
        self.unicode.map(|i| self.subtables[i])
    }

    /// The glyph for a Unicode scalar: from the Unicode subtable, else (symbol fonts) the
    /// private-use code U+F000 plus the character for U+0020 to U+00FF, else the Macintosh Roman
    /// subtable.
    pub fn glyph(&self, c: u32) -> Option<u16> {
        if let Some(i) = self.unicode
            && let Some(g) = self.subtables[i].glyph(c).filter(|&g| g != 0) {
                return Some(g);
            }
        if let Some(i) = self.symbol {
            let s = &self.subtables[i];
            if let Some(g) = s.glyph(c).filter(|&g| g != 0) {
                return Some(g);
            }
            if (0x20..=0xFF).contains(&c)
                && let Some(g) = s.glyph(0xF000 + c).filter(|&g| g != 0) {
                    return Some(g);
                }
        }
        if self.unicode.is_none()
            && let Some(i) = self.mac_roman {
                let ch = char::from_u32(c)?;
                let b = crate::encoding::char_to_mac_roman(ch)?;
                return self.subtables[i].glyph(b as u32).filter(|&g| g != 0);
            }
        None
    }

    /// A Unicode Variation Sequence: `None` when the font doesn't support it (the caller then
    /// uses the base character alone).
    pub fn variant(&self, c: u32, selector: u32) -> Option<Variant> {
        let data = self.variations?;
        let n = u32_at(data, 6).ok()? as usize;
        // Records are sorted by selector: 11 bytes each from byte 10.
        let (mut lo, mut hi) = (0usize, n.min((data.len().saturating_sub(10)) / 11));
        let rec = loop {
            if lo >= hi {
                return None;
            }
            let mid = (lo + hi) / 2;
            let at = 10 + mid * 11;
            let vs = u24(data, at)?;
            match vs.cmp(&selector) {
                std::cmp::Ordering::Less => lo = mid + 1,
                std::cmp::Ordering::Greater => hi = mid,
                std::cmp::Ordering::Equal => break at,
            }
        };
        let default = u32_at(data, rec + 3).ok()? as usize;
        let non_default = u32_at(data, rec + 7).ok()? as usize;
        if default != 0 {
            // Ranges of (start u24, additional u8), sorted.
            let count = u32_at(data, default).ok()? as usize;
            let base = default + 4;
            let (mut lo, mut hi) = (0usize, count.min(data.len().saturating_sub(base) / 4));
            while lo < hi {
                let mid = (lo + hi) / 2;
                let start = u24(data, base + mid * 4)?;
                let extra = *data.get(base + mid * 4 + 3)? as u32;
                if c < start {
                    hi = mid;
                } else if c > start + extra {
                    lo = mid + 1;
                } else {
                    return Some(Variant::Default);
                }
            }
        }
        if non_default != 0 {
            let count = u32_at(data, non_default).ok()? as usize;
            let base = non_default + 4;
            let (mut lo, mut hi) = (0usize, count.min(data.len().saturating_sub(base) / 5));
            while lo < hi {
                let mid = (lo + hi) / 2;
                let u = u24(data, base + mid * 5)?;
                match u.cmp(&c) {
                    std::cmp::Ordering::Less => lo = mid + 1,
                    std::cmp::Ordering::Greater => hi = mid,
                    std::cmp::Ordering::Equal => return Some(Variant::Glyph(u16_at(data, base + mid * 5 + 3).ok()?)),
                }
            }
        }
        None
    }
}

fn u24(data: &[u8], at: usize) -> Option<u32> {
    let b = data.get(at..at + 3)?;
    Some(((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32)
}

impl<'a> Subtable<'a> {
    /// Checks that the fixed parts of the subtable lie inside the data, once, so lookups can stay
    /// simple (every lookup still bounds its reads).
    fn validate(&self) -> Result<()> {
        let d = self.data;
        let need = match self.format {
            0 => 6 + 256,
            2 => 6 + 512,
            4 => {
                let seg2 = u16_at(d, 6)? as usize;
                if seg2 == 0 || !seg2.is_multiple_of(2) {
                    return Err(Error::Malformed("cmap format 4 segCountX2"));
                }
                16 + seg2 * 4
            }
            6 => 10 + u16_at(d, 8)? as usize * 2,
            10 => 20 + (u32_at(d, 16)? as usize).saturating_mul(2),
            12 | 13 => 16 + (u32_at(d, 12)? as usize).saturating_mul(12),
            14 => 10 + (u32_at(d, 6)? as usize).saturating_mul(11),
            8 => return Err(Error::Unsupported("cmap format 8")),
            _ => return Err(Error::Malformed("cmap format")),
        };
        if need > d.len() { Err(Error::Truncated) } else { Ok(()) }
    }

    /// The glyph for a character code (format 2: a one- or two-byte code, high byte first).
    pub fn glyph(&self, code: u32) -> Option<u16> {
        let d = self.data;
        match self.format {
            0 => (code < 256).then(|| d[6 + code as usize] as u16),
            2 => self.glyph2(code),
            4 => self.glyph4(code),
            6 => {
                let first = u16_at(d, 6).ok()? as u32;
                let count = u16_at(d, 8).ok()? as u32;
                let i = code.checked_sub(first)?;
                (i < count).then(|| u16_at(d, 10 + i as usize * 2).ok()).flatten()
            }
            10 => {
                let first = u32_at(d, 12).ok()?;
                let count = u32_at(d, 16).ok()?;
                let i = code.checked_sub(first)?;
                (i < count).then(|| u16_at(d, 20 + i as usize * 2).ok()).flatten()
            }
            12 | 13 => {
                let n = u32_at(d, 12).ok()? as usize;
                let (mut lo, mut hi) = (0usize, n);
                while lo < hi {
                    let mid = (lo + hi) / 2;
                    let at = 16 + mid * 12;
                    let start = u32_at(d, at).ok()?;
                    let end = u32_at(d, at + 4).ok()?;
                    if code < start {
                        hi = mid;
                    } else if code > end {
                        lo = mid + 1;
                    } else {
                        let g = u32_at(d, at + 8).ok()?;
                        let g = if self.format == 12 { g.checked_add(code - start)? } else { g };
                        return u16::try_from(g).ok();
                    }
                }
                None
            }
            _ => None,
        }
    }

    fn glyph2(&self, code: u32) -> Option<u16> {
        let d = self.data;
        let (hi, lo) = if code > 0xFF { ((code >> 8) as usize, code & 0xFF) } else { (code as usize, code) };
        if hi > 0xFF {
            return None;
        }
        let key = u16_at(d, 6 + hi * 2).ok()? as usize / 8;
        // A key of 0 marks a single-byte code, read through subheader 0; a two-byte code needs a
        // non-zero key for its first byte.
        if (code > 0xFF) != (key != 0) {
            return None;
        }
        let sub = 6 + 512 + key * 8;
        let first = u16_at(d, sub).ok()? as u32;
        let count = u16_at(d, sub + 2).ok()? as u32;
        let delta = u16_at(d, sub + 4).ok()?;
        let range_offset = u16_at(d, sub + 6).ok()? as usize;
        let i = lo.checked_sub(first)?;
        if i >= count {
            return None;
        }
        let g = u16_at(d, sub + 6 + range_offset + i as usize * 2).ok()?;
        Some(if g == 0 { 0 } else { g.wrapping_add(delta) })
    }

    fn glyph4(&self, code: u32) -> Option<u16> {
        if code > 0xFFFF {
            return None;
        }
        let d = self.data;
        let seg2 = u16_at(d, 6).ok()? as usize;
        let segs = seg2 / 2;
        let ends = 14;
        let starts = 16 + seg2;
        let deltas = starts + seg2;
        let ranges = deltas + seg2;
        let (mut lo, mut hi) = (0usize, segs);
        while lo < hi {
            let mid = (lo + hi) / 2;
            if (u16_at(d, ends + mid * 2).ok()? as u32) < code { lo = mid + 1 } else { hi = mid }
        }
        if lo >= segs {
            return None;
        }
        let start = u16_at(d, starts + lo * 2).ok()? as u32;
        if code < start {
            return None;
        }
        let delta = u16_at(d, deltas + lo * 2).ok()?;
        let range = u16_at(d, ranges + lo * 2).ok()? as usize;
        if range == 0 {
            return Some((code as u16).wrapping_add(delta));
        }
        let at = ranges + lo * 2 + range + (code - start) as usize * 2;
        let g = u16_at(d, at).ok()?;
        Some(if g == 0 { 0 } else { g.wrapping_add(delta) })
    }

    /// Calls `f(code, glyph)` for every mapped code, in increasing code order, skipping glyph 0.
    /// Ranges must be sorted and disjoint as the specification requires; overlapping ones are
    /// skipped, which bounds the work by the code space.
    pub fn for_each(&self, mut f: impl FnMut(u32, u16)) {
        let d = self.data;
        match self.format {
            0 | 6 | 10 => {
                let (first, count) = match self.format {
                    0 => (0, 256),
                    6 => (u16_at(d, 6).unwrap_or(0) as u32, u16_at(d, 8).unwrap_or(0) as u32),
                    _ => (u32_at(d, 12).unwrap_or(0), u32_at(d, 16).unwrap_or(0)),
                };
                for i in 0..count {
                    let Some(c) = first.checked_add(i) else { break };
                    if let Some(g) = self.glyph(c).filter(|&g| g != 0) {
                        f(c, g);
                    }
                }
            }
            2 => {
                for hi in 0..256u32 {
                    let key = u16_at(d, 6 + hi as usize * 2).unwrap_or(0);
                    if key == 0 {
                        if let Some(g) = self.glyph2(hi).filter(|&g| g != 0) {
                            f(hi, g);
                        }
                    } else {
                        for lo in 0..256u32 {
                            let c = (hi << 8) | lo;
                            if let Some(g) = self.glyph2(c).filter(|&g| g != 0) {
                                f(c, g);
                            }
                        }
                    }
                }
            }
            4 => {
                let seg2 = u16_at(d, 6).unwrap_or(0) as usize;
                let mut next = 0u32;
                for s in 0..seg2 / 2 {
                    let end = u16_at(d, 14 + s * 2).unwrap_or(0) as u32;
                    let start = u16_at(d, 16 + seg2 + s * 2).unwrap_or(0xFFFF) as u32;
                    for c in start.max(next)..=end {
                        if let Some(g) = self.glyph4(c).filter(|&g| g != 0) {
                            f(c, g);
                        }
                    }
                    next = next.max(end + 1);
                }
            }
            12 | 13 => {
                let n = u32_at(d, 12).unwrap_or(0) as usize;
                let mut next = 0u32;
                for i in 0..n {
                    let at = 16 + i * 12;
                    let (Ok(start), Ok(end), Ok(g0)) = (u32_at(d, at), u32_at(d, at + 4), u32_at(d, at + 8)) else {
                        break;
                    };
                    let end = end.min(0x10FFFF);
                    for c in start.max(next)..=end {
                        let g = if self.format == 12 { g0.checked_add(c - start) } else { Some(g0) };
                        match g.and_then(|g| u16::try_from(g).ok()) {
                            Some(g) if g != 0 => f(c, g),
                            Some(_) => {}
                            None => break,
                        }
                    }
                    next = next.max(end.saturating_add(1));
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn be16(v: &[u16]) -> Vec<u8> {
        v.iter().flat_map(|x| x.to_be_bytes()).collect()
    }

    fn wrap(platform: u16, encoding: u16, sub: Vec<u8>) -> Vec<u8> {
        let mut t = be16(&[0, 1, platform, encoding]);
        t.extend_from_slice(&12u32.to_be_bytes());
        t.extend(sub);
        t
    }

    #[test]
    fn format4_delta_and_range_offset() {
        // Two segments: 'A'..'C' by delta to 10.., 'a'..'b' through the glyph array, then 0xFFFF.
        let seg = 3u16;
        let mut s = be16(&[4, 0, 0, seg * 2, 4, 1, 2]);
        s.extend(be16(&[0x43, 0x62, 0xFFFF])); // ends
        s.extend(be16(&[0])); // pad
        s.extend(be16(&[0x41, 0x61, 0xFFFF])); // starts
        s.extend(be16(&[(10u16).wrapping_sub(0x41), 0, 1])); // deltas
        s.extend(be16(&[0, 4, 0])); // range offsets: segment 1 points 4 bytes on, to the array
        s.extend(be16(&[20, 21]));
        let len = s.len() as u16;
        s[2..4].copy_from_slice(&len.to_be_bytes());
        let t = wrap(3, 1, s);
        let c = Cmap::parse(&t).unwrap();
        assert_eq!(c.glyph('A' as u32), Some(10));
        assert_eq!(c.glyph('C' as u32), Some(12));
        assert_eq!(c.glyph('a' as u32), Some(20));
        assert_eq!(c.glyph('b' as u32), Some(21));
        assert_eq!(c.glyph('D' as u32), None);
        let mut all = Vec::new();
        c.unicode_subtable().unwrap().for_each(|c, g| all.push((c, g)));
        assert_eq!(all, vec![(0x41, 10), (0x42, 11), (0x43, 12), (0x61, 20), (0x62, 21)]);
    }

    #[test]
    fn format12_and_13() {
        let mut s = be16(&[12, 0]);
        s.extend(&28u32.to_be_bytes());
        s.extend(&0u32.to_be_bytes());
        s.extend(&1u32.to_be_bytes());
        for v in [0x1F600u32, 0x1F602, 5] {
            s.extend(&v.to_be_bytes());
        }
        let t = wrap(3, 10, s.clone());
        let c = Cmap::parse(&t).unwrap();
        assert_eq!(c.glyph(0x1F601), Some(6));
        assert_eq!(c.glyph(0x1F603), None);
        s[1] = 13;
        let t = wrap(3, 10, s);
        let c = Cmap::parse(&t).unwrap();
        assert_eq!(c.glyph(0x1F602), Some(5));
    }

    #[test]
    fn format2_single_and_double_bytes() {
        // Keys: 0x81 → subheader 1. Subheader 0 maps single bytes 0x20..0x7E from the array start;
        // subheader 1 maps 0x40..0x41 after the byte.
        let mut s = be16(&[2, 0, 0]);
        let mut keys = vec![0u16; 256];
        keys[0x81] = 8;
        s.extend(be16(&keys));
        // Subheader 0 at 518: first 0x20, count 95, delta 0, rangeOffset → array at 534.
        s.extend(be16(&[0x20, 95, 0, 10]));
        // Subheader 1 at 526: first 0x40, count 2, delta 100, rangeOffset → array + 95*2.
        s.extend(be16(&[0x40, 2, 100, 2 + 95 * 2]));
        let arr: Vec<u16> = (1..=95).chain([1, 2]).collect();
        s.extend(be16(&arr));
        let t = wrap(3, 3, s);
        let c = Cmap::parse(&t).unwrap();
        let st = c.subtable(3, 3).unwrap();
        assert_eq!(st.glyph(0x20), Some(1));
        assert_eq!(st.glyph(0x41), Some(34));
        assert_eq!(st.glyph(0x8140), Some(101));
        assert_eq!(st.glyph(0x8141), Some(102));
        assert_eq!(st.glyph(0x81), None);
    }
}
