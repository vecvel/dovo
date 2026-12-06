//! The Hebrew model: the standard features, with GPOS used only when the font positions under the
//! Hebrew script tag (fonts built for other engines position Hebrew marks wrongly under 'DFLT'),
//! and two steps in normalization:
//!
//! - a patah or qamats followed by a sheva or hiriq and then a meteg or another mark below keeps
//!   the meteg (or that mark) next to the vowel: the last two swap, so fonts compose the vowel
//!   with its meteg;
//! - a font without GPOS mark positioning gets the Hebrew presentation forms for a letter with its
//!   point (U+FB1D–FB4E), which Unicode leaves out of composition, when it has them.

use super::char_data::DECOMPOSITIONS;
use super::chars::Char;

// Order classes (`chars::mark_order`) of the points involved.
const PATAH: u8 = 20;
const QAMATS: u8 = 21;
const SHEVA: u8 = 22;
const HIRIQ: u8 = 23;
const METEG: u8 = 25;
const BELOW: u8 = 220;

/// In a sorted run of marks, the first patah or qamats, sheva or hiriq, meteg or mark below:
/// the last two swap.
pub(super) fn reorder_marks(run: &mut [Char]) {
    if let Some(i) = run.windows(3).position(|w| {
        matches!(w[0].order, PATAH | QAMATS) && matches!(w[1].order, SHEVA | HIRIQ) && matches!(w[2].order, METEG | BELOW)
    }) {
        run.swap(i + 1, i + 2);
    }
}

/// The presentation form of a letter (or a letter with a point) and a point.
pub(super) fn compose(a: u32, b: u32) -> Option<u32> {
    // Shin with shin or sin dot takes a dagesh too (the dots order before dagesh).
    match (a, b) {
        (0xFB2A, 0x5BC) => return Some(0xFB2C),
        (0xFB2B, 0x5BC) => return Some(0xFB2D),
        _ => {}
    }
    let from = DECOMPOSITIONS.partition_point(|d| d.0 < 0xFB1D);
    DECOMPOSITIONS[from..].iter().take_while(|d| d.0 <= 0xFB4E).find(|d| (d.1, d.2) == (a, b)).map(|d| d.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presentation_forms() {
        assert_eq!(compose(0x5D0, 0x5B7), Some(0xFB2E)); // alef patah
        assert_eq!(compose(0x5D9, 0x5B4), Some(0xFB1D)); // yod hiriq
        assert_eq!(compose(0x5F2, 0x5B7), Some(0xFB1F)); // yod yod patah
        assert_eq!(compose(0x5E4, 0x5BC), Some(0xFB44)); // pe dagesh
        assert_eq!(compose(0x5D1, 0x5BF), Some(0xFB4C)); // bet rafe
        assert_eq!(compose(0x5E9, 0x5C1), Some(0xFB2A));
        assert_eq!(compose(0xFB2A, 0x5BC), Some(0xFB2C));
        assert_eq!(compose(0xFB49, 0x5C2), Some(0xFB2D));
        assert_eq!(compose(0x5D7, 0x5BC), None); // het has no dagesh form
        assert_eq!(compose(0x61, 0x301), None);
    }

    #[test]
    fn meteg_moves_next_to_its_vowel() {
        let order = |cs: &[u32]| {
            let mut v: Vec<Char> = cs.iter().map(|&c| Char::at(c, 0, 0)).collect();
            v.sort_by_key(|x| x.order);
            reorder_marks(&mut v);
            v.iter().map(|x| x.c).collect::<Vec<_>>()
        };
        // qamats, hiriq, meteg: sorted qamats hiriq meteg, then meteg before hiriq.
        assert_eq!(order(&[0x5B4, 0x5BD, 0x5B8]), [0x5B8, 0x5BD, 0x5B4]);
        assert_eq!(order(&[0x5B7, 0x5B0, 0x591]), [0x5B7, 0x591, 0x5B0]); // etnahta is below
        assert_eq!(order(&[0x5B6, 0x5B0, 0x5BD]), [0x5B6, 0x5B0, 0x5BD]); // segol: no change
    }
}
