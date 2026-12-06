//! Unicode scripts: which script a character belongs to, a script's OpenType tags and its
//! direction.

use super::script_data::{SCRIPT_RANGES, SCRIPT_RANGES_END, SCRIPTS};
use crate::parse::Tag;

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Script {
    /// ISO 15924 code.
    pub iso: [u8; 4],
    /// OpenType script tags, the newest shaping model first.
    pub tags: &'static [Tag],
    pub rtl: bool,
}

/// The index of the range in a `start` / `end` range table that holds `c`.
pub(super) fn find_range(starts: &[u32], ends: &[u32], c: u32, shift: u32) -> Option<usize> {
    let i = starts.partition_point(|&s| (s >> shift) <= c);
    (i > 0 && c <= ends[i - 1]).then(|| i - 1)
}

/// The script of a character that has one (not Common, Inherited or unassigned).
pub(super) fn of_char(c: char) -> Option<&'static Script> {
    let i = find_range(&SCRIPT_RANGES, &SCRIPT_RANGES_END, c as u32, 8)?;
    SCRIPTS.get((SCRIPT_RANGES[i] & 0xFF) as usize)
}

/// The script of the text's first character that has one.
pub(super) fn of_text(text: &str) -> Option<&'static Script> {
    text.chars().find_map(of_char)
}

/// The script an OpenType script tag names.
pub(super) fn of_tag(tag: Tag) -> Option<&'static Script> {
    SCRIPTS.iter().find(|s| s.tags.contains(&tag))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_of_characters() {
        let tag = |c| of_char(c).map(|s| s.tags[0]);
        assert_eq!(tag('A'), Some(Tag(*b"latn")));
        assert_eq!(tag('ω'), Some(Tag(*b"grek")));
        assert_eq!(tag('Ж'), Some(Tag(*b"cyrl")));
        assert_eq!(tag('क'), Some(Tag(*b"dev2")));
        assert_eq!(tag('ア'), Some(Tag(*b"kana")));
        assert_eq!(tag('1'), None);
        assert_eq!(tag('\u{301}'), None);
        assert!(of_char('א').unwrap().rtl);
        assert!(!of_char('a').unwrap().rtl);
        assert_eq!(of_text("12, ab").map(|s| s.iso), Some(*b"Latn"));
        assert_eq!(of_tag(Tag(*b"deva")).map(|s| s.iso), Some(*b"Deva"));
    }
}
