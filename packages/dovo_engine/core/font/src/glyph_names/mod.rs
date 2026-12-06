//! Glyph names and the characters they stand for, by the Adobe Glyph List specification: the name
//! up to its first period, split at underscores, each component looked up in the AGL or read as
//! `uniXXXX…` or `uXXXX`–`uXXXXXX`. Also the AGLFN name of a character, for fonts Dovo writes.

mod list;

use core::cmp::Ordering;

use list::*;

/// Names written end to end in byte order, with where each ends: half the size of a table of
/// string slices, and still searched by bisection.
#[derive(Clone, Copy)]
pub(crate) struct PackedNames {
    text: &'static str,
    ends: &'static [u16],
}

impl PackedNames {
    pub(crate) const fn new(text: &'static str, ends: &'static [u16]) -> Self {
        PackedNames { text, ends }
    }

    /// The name at `index`; the caller keeps `index` below the number of names.
    pub(crate) fn get(&self, index: usize) -> &'static str {
        let start = if index == 0 {
            0
        } else {
            self.ends[index - 1] as usize
        };
        &self.text[start..self.ends[index] as usize]
    }

    /// The index of `name`.
    pub(crate) fn find(&self, name: &str) -> Option<usize> {
        let (mut lo, mut hi) = (0, self.ends.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            match self.get(mid).cmp(name) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Some(mid),
            }
        }
        None
    }
}

const AGL: PackedNames = PackedNames::new(AGL_TEXT, &AGL_ENDS);
const DINGBATS: PackedNames = PackedNames::new(DINGBATS_TEXT, &DINGBATS_ENDS);

/// The characters a glyph name stands for, or `None` if it stands for none (`.notdef`, names
/// outside the AGL without a `uni` or `u` form).
pub fn to_unicode(name: &str) -> Option<Vec<char>> {
    map(name, false)
}

/// [`to_unicode`] for a glyph of the ZapfDingbats font, whose names (`a1` to `a191`) the ITC Zapf
/// Dingbats Glyph List maps before the AGL is consulted.
pub fn to_unicode_zapf_dingbats(name: &str) -> Option<Vec<char>> {
    map(name, true)
}

/// The AGLFN name for a character, if it has one; others are named `uniXXXX` (BMP) or `uXXXXX`.
pub fn from_unicode(c: char) -> Option<&'static str> {
    let c = u16::try_from(c as u32).ok()?;
    let i = AGLFN_CHARS.binary_search(&c).ok()?;
    Some(AGL.get(AGLFN_NAMES[i] as usize))
}

fn map(name: &str, dingbats: bool) -> Option<Vec<char>> {
    let base = name.split('.').next().unwrap_or("");
    let mut out = Vec::new();
    for component in base.split('_') {
        component_chars(component, dingbats, &mut out);
    }
    (!out.is_empty()).then_some(out)
}

fn component_chars(component: &str, dingbats: bool, out: &mut Vec<char>) {
    if dingbats && let Some(i) = DINGBATS.find(component) {
        out.extend(char::from_u32(DINGBATS_CHARS[i] as u32));
        return;
    }
    if let Some(i) = AGL.find(component) {
        let c = AGL_CHARS[i];
        if (0xD800..0xE000).contains(&c) {
            let sequence = &AGL_SEQUENCES[(c - 0xD800) as usize];
            out.extend(
                sequence
                    .iter()
                    .take_while(|&&c| c != 0)
                    .filter_map(|&c| char::from_u32(c as u32)),
            );
        } else {
            out.extend(char::from_u32(c as u32));
        }
        return;
    }
    if let Some(digits) = component.strip_prefix("uni")
        && !digits.is_empty()
        && digits.len() % 4 == 0
    {
        let start = out.len();
        for group in digits.as_bytes().chunks(4) {
            match upper_hex(group).and_then(char::from_u32) {
                Some(c) => out.push(c),
                None => {
                    out.truncate(start);
                    break;
                }
            }
        }
        return;
    }
    if let Some(digits) = component.strip_prefix('u')
        && (4..=6).contains(&digits.len())
    {
        out.extend(upper_hex(digits.as_bytes()).and_then(char::from_u32));
    }
}

/// The value of uppercase hexadecimal digits (the specification allows no lowercase).
fn upper_hex(digits: &[u8]) -> Option<u32> {
    digits.iter().try_fold(0u32, |v, &d| {
        let n = match d {
            b'0'..=b'9' => d - b'0',
            b'A'..=b'F' => d - b'A' + 10,
            _ => return None,
        };
        Some(v << 4 | n as u32)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chars(name: &str) -> Option<Vec<u32>> {
        to_unicode(name).map(|v| v.into_iter().map(|c| c as u32).collect())
    }

    // The examples of the specification's section 3.
    #[test]
    fn specification_examples() {
        assert_eq!(chars("Lcommaaccent"), Some(vec![0x013B]));
        assert_eq!(chars("uni20AC0308"), Some(vec![0x20AC, 0x0308]));
        assert_eq!(chars("u1040C"), Some(vec![0x1040C]));
        assert_eq!(chars("uniD801DC0C"), None);
        assert_eq!(chars("uni20ac"), None);
        assert_eq!(
            chars("Lcommaaccent_uni20AC0308_u1040C.alternate"),
            Some(vec![0x013B, 0x20AC, 0x0308, 0x1040C])
        );
        for name in ["Lcommaaccent", "uni013B", "u013B"] {
            assert_eq!(chars(name), Some(vec![0x013B]), "{name}");
        }
        assert_eq!(chars("foo"), None);
        assert_eq!(chars(".notdef"), None);
    }

    #[test]
    fn private_use_and_sequences() {
        assert_eq!(chars("Ogoneksmall"), Some(vec![0xF6FB]));
        assert_eq!(chars("uniF6FB"), Some(vec![0xF6FB]));
        assert_eq!(
            chars("lamedholamdagesh"),
            Some(vec![0x05DC, 0x05B9, 0x05BC])
        );
        assert_eq!(
            chars("rehyehaleflamarabic"),
            Some(vec![0x0631, 0xFEF3, 0xFE8E, 0x0644])
        );
        assert_eq!(chars("f_f_i"), Some(vec![0x66, 0x66, 0x69]));
        assert_eq!(chars("ffi"), Some(vec![0xFB03]));
    }

    #[test]
    fn u_and_uni_forms() {
        assert_eq!(chars("u10FFFF"), Some(vec![0x10FFFF]));
        assert_eq!(chars("u110000"), None);
        assert_eq!(chars("uD800"), None);
        assert_eq!(chars("u123"), None);
        assert_eq!(chars("u1234567"), None);
        assert_eq!(chars("uni"), None);
        assert_eq!(chars("uni004"), None);
        assert_eq!(chars("uni0041.sc"), Some(vec![0x41]));
        assert_eq!(chars("A.swash_B"), Some(vec![0x41]));
        assert_eq!(chars("T_h.swash"), Some(vec![0x54, 0x68]));
        assert_eq!(chars("foo_A"), Some(vec![0x41]));
    }

    #[test]
    fn zapf_dingbats() {
        let dingbat = |name| {
            to_unicode_zapf_dingbats(name)
                .map(|v| v.into_iter().map(|c| c as u32).collect::<Vec<_>>())
        };
        assert_eq!(dingbat("a1"), Some(vec![0x2701]));
        assert_eq!(dingbat("a100"), Some(vec![0x275E]));
        assert_eq!(dingbat("a191"), Some(vec![0x27BE]));
        assert_eq!(dingbat("space"), Some(vec![0x20]));
        assert_eq!(chars("a1"), None);
    }

    #[test]
    fn aglfn_names() {
        assert_eq!(from_unicode('A'), Some("A"));
        assert_eq!(from_unicode('\u{0141}'), Some("Lslash"));
        assert_eq!(from_unicode('\u{2126}'), Some("Omega"));
        assert_eq!(from_unicode('\u{013B}'), None);
        assert_eq!(from_unicode('\u{20AC}'), Some("Euro"));
        assert_eq!(from_unicode(' '), Some("space"));
        assert_eq!(from_unicode('\u{F761}'), None);
        assert_eq!(from_unicode('\u{FB03}'), None);
        assert_eq!(from_unicode('\u{1F600}'), None);
        for c in AGLFN_CHARS {
            let c = char::from_u32(c as u32).unwrap();
            assert_eq!(to_unicode(from_unicode(c).unwrap()), Some(vec![c]));
        }
    }

    #[test]
    fn every_agl_name_is_found() {
        for i in 0..AGL_ENDS.len() {
            assert_eq!(AGL.find(AGL.get(i)), Some(i));
        }
        for i in 0..DINGBATS_ENDS.len() {
            assert_eq!(DINGBATS.find(DINGBATS.get(i)), Some(i));
        }
    }
}
