//! Simple fonts' encodings (ISO 32000-2 §9.6.5 and Annex D): code to glyph name.
//!
//! StandardEncoding is CFF's standard encoding (the same table); WinAnsiEncoding and
//! MacRomanEncoding are their character sets (Windows code page 1252, Mac OS Roman) named
//! through the glyph list, with the differences Annex D gives; Symbol and ZapfDingbats use the
//! standard fonts' built-in encodings.

use std::sync::OnceLock;

use dovo_font::cff::predefined::{STANDARD_ENCODING, STANDARD_STRINGS};
use dovo_font::encoding::mac_roman_to_char;
use dovo_font::glyph_names;

/// Glyph names by code.
pub(crate) type Table = [Option<&'static str>; 256];

/// The characters of code page 1252's upper half from 0x80 to 0x9F (0 where it has none).
const CP1252_HIGH: [u16; 32] = [
    0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0, 0, 0x2018, 0x2019,
    0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
];

/// The glyph name for a character, as the glyph list names it; Annex D's names for the
/// characters of the two tables that list leaves out.
fn named(c: char) -> Option<&'static str> {
    glyph_names::from_unicode(c).or(match c {
        '\u{B9}' => Some("onesuperior"),
        '\u{B2}' => Some("twosuperior"),
        '\u{B3}' => Some("threesuperior"),
        '\u{3A9}' => Some("Omega"),
        '\u{FB01}' => Some("fi"),
        '\u{FB02}' => Some("fl"),
        _ => None,
    })
}

fn standard() -> &'static Table {
    static T: OnceLock<Table> = OnceLock::new();
    T.get_or_init(|| std::array::from_fn(|code| Some(STANDARD_ENCODING[code]).filter(|&s| s != 0).map(|s| STANDARD_STRINGS[s as usize])))
}

fn win_ansi() -> &'static Table {
    static T: OnceLock<Table> = OnceLock::new();
    T.get_or_init(|| {
        std::array::from_fn(|code| match code {
            0..=0x1F => None,
            // Annex D: unused codes above octal 40 show the bullet.
            0x7F => Some("bullet"),
            // The no-break space and the soft hyphen are named as their plain forms.
            0xA0 => Some("space"),
            0xAD => Some("hyphen"),
            0x80..=0x9F => match CP1252_HIGH[code - 0x80] {
                // Unused codes show the bullet.
                0 => Some("bullet"),
                c => char::from_u32(c as u32).and_then(named),
            },
            _ => char::from_u32(code as u32).and_then(named),
        })
    })
}

fn mac_roman() -> &'static Table {
    static T: OnceLock<Table> = OnceLock::new();
    T.get_or_init(|| {
        std::array::from_fn(|code| match code {
            0..=0x1F | 0x7F => None,
            // PDF's table has the currency sign where later Mac OS Roman has the euro, and names
            // the no-break space as a space.
            0xCA => Some("space"),
            0xDB => Some("currency"),
            _ => named(mac_roman_to_char(code as u8)),
        })
    })
}

fn builtin(font: &str) -> &'static Table {
    static SYMBOL: OnceLock<Table> = OnceLock::new();
    static DINGBATS: OnceLock<Table> = OnceLock::new();
    let (cell, name) = if font == "ZapfDingbats" { (&DINGBATS, "ZapfDingbats") } else { (&SYMBOL, "Symbol") };
    cell.get_or_init(|| {
        let f = dovo_font::std14::find(name);
        std::array::from_fn(|code| f.and_then(|f| f.name_for_code(code as u8)))
    })
}

/// A named base encoding.
pub(crate) fn named_table(name: &[u8]) -> Option<&'static Table> {
    match name {
        b"StandardEncoding" => Some(standard()),
        b"WinAnsiEncoding" => Some(win_ansi()),
        b"MacRomanEncoding" => Some(mac_roman()),
        _ => None,
    }
}

/// StandardEncoding.
pub(crate) fn standard_table() -> &'static Table {
    standard()
}

/// WinAnsiEncoding.
pub(crate) fn win_ansi_table() -> &'static Table {
    win_ansi()
}

/// The built-in encoding of the Symbol or ZapfDingbats standard font.
pub(crate) fn symbolic_table(dingbats: bool) -> &'static Table {
    builtin(if dingbats { "ZapfDingbats" } else { "Symbol" })
}

/// The Mac OS Roman code of a glyph name (for TrueType fonts' (1, 0) character maps).
pub(crate) fn mac_roman_code(name: &str) -> Option<u8> {
    let c = glyph_names::to_unicode(name)?;
    match c.as_slice() {
        [c] => dovo_font::encoding::char_to_mac_roman(*c),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tables() {
        let s = named_table(b"StandardEncoding").unwrap();
        assert_eq!((s[0x41], s[0x27], s[0x60], s[0xA0], s[0xE1]), (Some("A"), Some("quoteright"), Some("quoteleft"), None, Some("AE")));
        let w = named_table(b"WinAnsiEncoding").unwrap();
        assert_eq!(
            (w[0x27], w[0x60], w[0x80], w[0x81], w[0x8A], w[0xA0], w[0xAD], w[0xE9]),
            (
                Some("quotesingle"),
                Some("grave"),
                Some("Euro"),
                Some("bullet"),
                Some("Scaron"),
                Some("space"),
                Some("hyphen"),
                Some("eacute")
            )
        );
        assert_eq!((w[0x1F], w[0x7F]), (None, Some("bullet")));
        assert_eq!((w[0xB2], w[0xB9]), (Some("twosuperior"), Some("onesuperior")));
        assert!(std::ptr::eq(w, win_ansi_table()) && std::ptr::eq(s, standard_table()));
        let m = named_table(b"MacRomanEncoding").unwrap();
        assert_eq!((m[0x80], m[0xCA], m[0xDB], m[0xD5]), (Some("Adieresis"), Some("space"), Some("currency"), Some("quoteright")));
        assert_eq!((m[0xBD], m[0xDE], m[0xDF], m[0xF0]), (Some("Omega"), Some("fi"), Some("fl"), None));
        assert!(named_table(b"MacExpertEncoding").is_none() && named_table(b"Junk").is_none());
        assert_eq!(symbolic_table(false)[0x61], Some("alpha"));
        assert_eq!(symbolic_table(true)[0x21], Some("a1"));
        assert_eq!((mac_roman_code("Adieresis"), mac_roman_code("A"), mac_roman_code("uni4E00")), (Some(0x80), Some(0x41), None));
    }
}
