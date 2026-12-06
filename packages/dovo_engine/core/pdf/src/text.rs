//! Text strings (ISO 32000-2 section 7.9.2.2): PDFDocEncoding, UTF-16BE and UTF-8, each told
//! apart by its byte order mark.

/// PDFDocEncoding's characters from 0x18 to 0x1F and 0x80 to 0xA0 (Annex D, Table D.2); the
/// rest of the range is Latin-1 apart from the undefined 0x7F, 0x9F and 0xAD.
const HIGH: [u16; 33] = [
    0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044, 0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018, 0x2019,
    0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160, 0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0xFFFD, 0x20AC,
];
const LOW: [u16; 8] = [0x02D8, 0x02C7, 0x02C6, 0x02D9, 0x02DD, 0x02DB, 0x02DA, 0x02DC];

/// The character a PDFDocEncoding byte stands for (U+FFFD for the undefined ones).
pub fn pdf_doc_char(b: u8) -> char {
    let u = match b {
        0x18..=0x1F => LOW[(b - 0x18) as usize],
        0x7F | 0xAD => 0xFFFD,
        0x80..=0xA0 => HIGH[(b - 0x80) as usize],
        _ => b as u16,
    };
    char::from_u32(u as u32).unwrap_or('\u{FFFD}')
}

/// The PDFDocEncoding byte for `c`, if it has one.
pub fn pdf_doc_byte(c: char) -> Option<u8> {
    let u = c as u32;
    if c == '\u{FFFD}' {
        return None;
    }
    if (0x20..0x7F).contains(&u) || (0..0x18).contains(&u) || (0xA1..=0xFF).contains(&u) && u != 0xAD {
        return Some(u as u8);
    }
    if let Some(i) = LOW.iter().position(|&l| l as u32 == u) {
        return Some(0x18 + i as u8);
    }
    HIGH.iter().position(|&h| h as u32 == u).map(|i| 0x80 + i as u8)
}

/// A text string's characters. UTF-16BE language and country escapes (between two U+001B) are
/// dropped; invalid sequences become U+FFFD.
pub fn decode(bytes: &[u8]) -> String {
    if let Some(rest) = bytes.strip_prefix(&[0xFE, 0xFF]) {
        let units = rest.as_chunks::<2>().0.iter().map(|&p| u16::from_be_bytes(p));
        let mut out = String::new();
        let mut in_escape = false;
        for c in char::decode_utf16(units) {
            let c = c.unwrap_or('\u{FFFD}');
            if c == '\u{1B}' {
                in_escape = !in_escape;
            } else if !in_escape {
                out.push(c);
            }
        }
        return out;
    }
    if let Some(rest) = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(rest).into_owned();
    }
    bytes.iter().map(|&b| pdf_doc_char(b)).collect()
}

/// `text` as a text string: PDFDocEncoding when every character has a byte there, else UTF-16BE
/// with its byte order mark (understood by every version, unlike UTF-8).
pub fn encode(text: &str) -> Vec<u8> {
    if let Some(bytes) = text.chars().map(pdf_doc_byte).collect::<Option<Vec<u8>>>() {
        return bytes;
    }
    let mut out = vec![0xFE, 0xFF];
    for u in text.encode_utf16() {
        out.extend_from_slice(&u.to_be_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pdf_doc_encoding_round_trips() {
        for b in 0..=255u8 {
            let c = pdf_doc_char(b);
            if c == '\u{FFFD}' {
                assert!(matches!(b, 0x7F | 0x9F | 0xAD), "{b:#x}");
                assert_eq!(pdf_doc_byte(c), None);
            } else {
                assert_eq!(pdf_doc_byte(c), Some(b), "{b:#x} {c:?}");
            }
        }
        assert_eq!(pdf_doc_char(0x80), '•');
        assert_eq!(pdf_doc_char(0xA0), '€');
        assert_eq!(pdf_doc_char(0xE9), 'é');
        assert_eq!(pdf_doc_char(0x18), '˘');
    }

    #[test]
    fn decoding_and_encoding() {
        assert_eq!(decode(b"Plain \x84 text"), "Plain — text");
        assert_eq!(decode(&[0xFE, 0xFF, 0x00, 0x41, 0xD8, 0x3D, 0xDE, 0x00]), "A😀");
        assert_eq!(decode(&[0xFE, 0xFF, 0x00, 0x1B, 0x00, b'e', 0x00, b'n', 0x00, 0x1B, 0x00, b'H', 0x00, b'i']), "Hi");
        assert_eq!(decode(&[0xFE, 0xFF, 0xD8, 0x00]), "\u{FFFD}");
        assert_eq!(decode("\u{FEFF}Grüße".as_bytes()), "Grüße");
        assert_eq!(encode("Café – fi"), b"Caf\xe9 \x85 fi");
        assert_eq!(encode("日本"), [0xFE, 0xFF, 0x65, 0xE5, 0x67, 0x2C]);
        for s in ["", "ascii", "€uro • ﬁ", "mixed 日本 text", "😀"] {
            assert_eq!(decode(&encode(s)), s);
        }
    }
}
