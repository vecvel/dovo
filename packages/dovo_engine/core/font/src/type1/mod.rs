//! Type 1 fonts (Adobe Type 1 Font Format): PFB segments, PFA hex, PDF FontFile (cleartext then
//! eexec-encrypted binary or hex), the font dictionary entries a reader needs, the built-in or
//! standard encoding, and decrypted charstrings and subroutines ([`charstring`] draws them).

pub mod charstring;

use crate::cff::predefined::{STANDARD_ENCODING, STANDARD_STRINGS};
use crate::error::{Error, Result};
use dovo_base::outline::OutlineSink;

const EEXEC_KEY: u16 = 55665;
pub(crate) const CHARSTRING_KEY: u16 = 4330;
/// Charstrings and subroutines one font may hold (bounded anyway by the data).
const MAX_ENTRIES: usize = 65536;

#[derive(Clone, Debug, Default)]
pub struct Type1 {
    pub font_name: String,
    pub family_name: Option<String>,
    pub full_name: Option<String>,
    pub weight: Option<String>,
    pub italic_angle: f64,
    pub fixed_pitch: bool,
    pub underline_position: f64,
    pub underline_thickness: f64,
    pub font_matrix: [f64; 6],
    pub bbox: [f64; 4],
    /// Glyph name per code; None where the code is unassigned.
    pub encoding: Vec<Option<String>>,
    /// Glyph names and decrypted charstrings, in the font's order (glyph id = index).
    pub glyphs: Vec<(String, Vec<u8>)>,
    pub subrs: Vec<Vec<u8>>,
}

/// The cleartext and the decrypted private part of a Type 1 file.
fn split(data: &[u8]) -> Result<(Vec<u8>, Vec<u8>)> {
    if data.first() == Some(&0x80) {
        // PFB: segments of (0x80, type, 32-bit little-endian length); type 1 ASCII, 2 binary.
        let (mut clear, mut binary) = (Vec::new(), Vec::new());
        let mut at = 0usize;
        while at + 2 <= data.len() && data[at] == 0x80 {
            let kind = data[at + 1];
            if kind == 3 {
                break;
            }
            let len = data.get(at + 2..at + 6).ok_or(Error::Truncated)?;
            let len = u32::from_le_bytes([len[0], len[1], len[2], len[3]]) as usize;
            let seg = data.get(at + 6..at + 6 + len).ok_or(Error::Truncated)?;
            match kind {
                1 if binary.is_empty() => clear.extend_from_slice(seg),
                1 => {} // the trailing zeros and cleartomark
                2 => binary.extend_from_slice(seg),
                _ => return Err(Error::Malformed("PFB segment type")),
            }
            at += 6 + len;
        }
        return Ok((clear, decrypt(&binary, EEXEC_KEY, 4)));
    }
    // PFA or a PDF FontFile: cleartext up to "eexec", then the encrypted part.
    let pos = find(data, b"eexec").ok_or(Error::Malformed("no eexec"))?;
    let clear = data[..pos].to_vec();
    let mut at = pos + 5;
    while at < data.len() && matches!(data[at], b' ' | b'\r' | b'\n' | b'\t') {
        at += 1;
    }
    let rest = &data[at..];
    let hex = rest.len() >= 4 && rest[..4].iter().all(|b| b.is_ascii_hexdigit());
    let binary = if hex { from_hex(rest) } else { rest.to_vec() };
    Ok((clear, decrypt(&binary, EEXEC_KEY, 4)))
}

fn find(data: &[u8], needle: &[u8]) -> Option<usize> {
    data.windows(needle.len()).position(|w| w == needle)
}

fn from_hex(s: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len() / 2);
    let mut hi: Option<u8> = None;
    for &b in s {
        let v = match b {
            b'0'..=b'9' => b - b'0',
            b'a'..=b'f' => b - b'a' + 10,
            b'A'..=b'F' => b - b'A' + 10,
            b' ' | b'\r' | b'\n' | b'\t' => continue,
            _ => break, // the trailing zeros' section or anything else ends the hex
        };
        match hi.take() {
            Some(h) => out.push((h << 4) | v),
            None => hi = Some(v),
        }
    }
    out
}

/// Type 1 decryption, dropping the first `skip` plaintext bytes.
pub(crate) fn decrypt(cipher: &[u8], key: u16, skip: usize) -> Vec<u8> {
    let mut r = key;
    let mut out = Vec::with_capacity(cipher.len().saturating_sub(skip));
    for (i, &c) in cipher.iter().enumerate() {
        let p = c ^ (r >> 8) as u8;
        r = (c as u16).wrapping_add(r).wrapping_mul(52845).wrapping_add(22719);
        if i >= skip {
            out.push(p);
        }
    }
    out
}

/// A PostScript token of the subset fonts use.
#[derive(Clone, Debug, PartialEq)]
enum Token<'a> {
    Name(&'a [u8]),    // /name
    Word(&'a [u8]),    // executable name or operator
    Number(f64),
    String(&'a [u8]),  // (…)
    Open,              // [ or {
    Close,             // ] or }
}

struct Lexer<'a> {
    d: &'a [u8],
    at: usize,
}

fn delimiter(b: u8) -> bool {
    matches!(b, b'(' | b')' | b'<' | b'>' | b'[' | b']' | b'{' | b'}' | b'/' | b'%')
}

impl<'a> Lexer<'a> {
    fn next(&mut self) -> Option<Token<'a>> {
        let d = self.d;
        loop {
            while self.at < d.len() && d[self.at].is_ascii_whitespace() || self.at < d.len() && d[self.at] == 0 {
                self.at += 1;
            }
            if self.at >= d.len() {
                return None;
            }
            if d[self.at] == b'%' {
                while self.at < d.len() && d[self.at] != b'\n' && d[self.at] != b'\r' {
                    self.at += 1;
                }
                continue;
            }
            break;
        }
        let b = d[self.at];
        match b {
            b'[' | b'{' => {
                self.at += 1;
                Some(Token::Open)
            }
            b']' | b'}' => {
                self.at += 1;
                Some(Token::Close)
            }
            b'(' => {
                let start = self.at + 1;
                let mut depth = 1;
                self.at += 1;
                while self.at < d.len() && depth > 0 {
                    match d[self.at] {
                        b'\\' => self.at += 1,
                        b'(' => depth += 1,
                        b')' => depth -= 1,
                        _ => {}
                    }
                    self.at += 1;
                }
                Some(Token::String(&d[start..self.at.saturating_sub(1).max(start)]))
            }
            b'<' | b'>' | b')' => {
                // Hex strings and dictionary brackets carry nothing a reader needs here.
                self.at += 1;
                if b == b'<' {
                    while self.at < d.len() && d[self.at] != b'>' {
                        self.at += 1;
                    }
                    self.at += 1;
                }
                self.next()
            }
            _ => {
                let name = b == b'/';
                let start = if name { self.at + 1 } else { self.at };
                self.at = start;
                while self.at < d.len() && !d[self.at].is_ascii_whitespace() && !delimiter(d[self.at]) {
                    self.at += 1;
                }
                let s = &d[start..self.at];
                if name {
                    return Some(Token::Name(s));
                }
                if s.is_empty() {
                    self.at += 1;
                    return self.next();
                }
                match std::str::from_utf8(s).ok().and_then(|t| t.parse::<f64>().ok()) {
                    Some(v) => Some(Token::Number(v)),
                    None => Some(Token::Word(s)),
                }
            }
        }
    }

    /// The `n` raw bytes after the single space that follows an RD token.
    fn binary(&mut self, n: usize) -> Option<&'a [u8]> {
        let start = self.at + 1;
        let s = self.d.get(start..start + n)?;
        self.at = start + n;
        Some(s)
    }
}

fn text(t: &[u8]) -> String {
    String::from_utf8_lossy(t).into_owned()
}

fn numbers(lex: &mut Lexer, max: usize) -> Vec<f64> {
    let mut v = Vec::new();
    if lex.next() != Some(Token::Open) {
        return v;
    }
    while let Some(t) = lex.next() {
        match t {
            Token::Number(n) if v.len() < max => v.push(n),
            Token::Close => break,
            _ => {}
        }
    }
    v
}

impl Type1 {
    pub fn parse(data: &[u8]) -> Result<Type1> {
        let (clear, private) = split(data)?;
        let mut f = Type1 { font_matrix: [0.001, 0.0, 0.0, 0.001, 0.0, 0.0], encoding: vec![None; 256], ..Default::default() };
        let mut standard = false;
        let mut lex = Lexer { d: &clear, at: 0 };
        while let Some(t) = lex.next() {
            let Token::Name(key) = t else { continue };
            match key {
                b"FontName" => {
                    if let Some(Token::Name(n)) = lex.next() {
                        f.font_name = text(n);
                    }
                }
                b"FamilyName" | b"FullName" | b"Weight" => {
                    if let Some(Token::String(s)) = lex.next() {
                        let s = Some(text(s));
                        match key {
                            b"FamilyName" => f.family_name = s,
                            b"FullName" => f.full_name = s,
                            _ => f.weight = s,
                        }
                    }
                }
                b"ItalicAngle" | b"UnderlinePosition" | b"UnderlineThickness" => {
                    if let Some(Token::Number(n)) = lex.next() {
                        match key {
                            b"ItalicAngle" => f.italic_angle = n,
                            b"UnderlinePosition" => f.underline_position = n,
                            _ => f.underline_thickness = n,
                        }
                    }
                }
                b"isFixedPitch" => f.fixed_pitch = lex.next() == Some(Token::Word(b"true")),
                b"FontMatrix" => {
                    let m = numbers(&mut lex, 6);
                    if m.len() == 6 && m[0] * m[3] - m[1] * m[2] != 0.0 {
                        f.font_matrix.copy_from_slice(&m);
                    }
                }
                b"FontBBox" => {
                    let b = numbers(&mut lex, 4);
                    if b.len() == 4 {
                        f.bbox.copy_from_slice(&b);
                    }
                }
                b"Encoding" => match lex.next() {
                    Some(Token::Word(b"StandardEncoding")) => standard = true,
                    Some(Token::Number(_)) => {
                        // "dup <code> /<name> put" entries until "def".
                        let mut last: [Option<Token>; 3] = [None, None, None];
                        while let Some(t) = lex.next() {
                            if t == Token::Word(b"def") || t == Token::Word(b"readonly") {
                                break;
                            }
                            if t == Token::Word(b"put")
                                && let (Some(Token::Number(c)), Some(Token::Name(n))) = (&last[1], &last[2])
                                    && (0.0..256.0).contains(c) {
                                        f.encoding[*c as usize] = Some(text(n));
                                    }
                            last = [last[1].take(), last[2].take(), Some(t)];
                        }
                    }
                    _ => {}
                },
                _ => {}
            }
        }
        if standard {
            for (code, &sid) in STANDARD_ENCODING.iter().enumerate() {
                if sid != 0 {
                    f.encoding[code] = Some(STANDARD_STRINGS[sid as usize].to_string());
                }
            }
        }
        f.read_private(&private)?;
        if f.glyphs.is_empty() {
            return Err(Error::Malformed("Type 1 font without CharStrings"));
        }
        Ok(f)
    }

    fn read_private(&mut self, p: &[u8]) -> Result<()> {
        let mut len_iv: i64 = 4;
        let mut lex = Lexer { d: p, at: 0 };
        let skip = |len_iv: i64| if len_iv < 0 { None } else { Some(len_iv as usize) };
        let decode = |bytes: &[u8], len_iv: i64| match skip(len_iv) {
            Some(n) => decrypt(bytes, CHARSTRING_KEY, n),
            None => bytes.to_vec(),
        };
        while let Some(t) = lex.next() {
            let Token::Name(key) = t else { continue };
            match key {
                b"lenIV" => {
                    if let Some(Token::Number(n)) = lex.next() {
                        len_iv = n as i64;
                    }
                }
                b"Subrs" => {
                    let Some(Token::Number(count)) = lex.next() else { continue };
                    let count = (count.max(0.0) as usize).min(MAX_ENTRIES);
                    self.subrs = vec![Vec::new(); count];
                    // dup <index> <length> RD <bytes> NP
                    let mut prev: [Option<Token>; 2] = [None, None];
                    let mut read = 0;
                    while read < count {
                        let Some(t) = lex.next() else { break };
                        if let Token::Word(w) = t {
                            if w == b"RD" || w == b"-|" {
                                if let (Some(Token::Number(i)), Some(Token::Number(n))) = (&prev[0], &prev[1]) {
                                    let (i, n) = (*i as usize, *n as usize);
                                    let bytes = lex.binary(n).ok_or(Error::Truncated)?;
                                    if i < count {
                                        self.subrs[i] = decode(bytes, len_iv);
                                    }
                                    read += 1;
                                }
                            } else if w == b"ND" || w == b"|-" || w == b"def" && read > 0 {
                                break;
                            }
                        }
                        prev = [prev[1].take(), Some(t)];
                    }
                }
                b"CharStrings" => {
                    // /<name> <length> RD <bytes> ND, until "end".
                    let mut prev: [Option<Token>; 2] = [None, None];
                    while let Some(t) = lex.next() {
                        match t {
                            Token::Word(w) if w == b"RD" || w == b"-|" => {
                                if let (Some(Token::Name(name)), Some(Token::Number(n))) = (&prev[0], &prev[1]) {
                                    let name = text(name);
                                    let bytes = lex.binary(*n as usize).ok_or(Error::Truncated)?;
                                    if self.glyphs.len() >= MAX_ENTRIES {
                                        return Err(Error::Limit("Type 1 charstrings"));
                                    }
                                    self.glyphs.push((name, decode(bytes, len_iv)));
                                }
                                prev = [None, None];
                                continue;
                            }
                            Token::Word(b"end") if !self.glyphs.is_empty() => break,
                            _ => {}
                        }
                        prev = [prev[1].take(), Some(t)];
                    }
                }
                _ => {}
            }
        }
        // .notdef first, so glyph 0 is .notdef as in the other formats.
        if let Some(i) = self.glyphs.iter().position(|g| g.0 == ".notdef")
            && i != 0 {
                let g = self.glyphs.remove(i);
                self.glyphs.insert(0, g);
            }
        Ok(())
    }

    pub fn num_glyphs(&self) -> u16 {
        self.glyphs.len().min(65535) as u16
    }

    pub fn glyph_name(&self, glyph: u16) -> Option<&str> {
        self.glyphs.get(glyph as usize).map(|g| g.0.as_str())
    }

    pub fn glyph_by_name(&self, name: &str) -> Option<u16> {
        self.glyphs.iter().position(|g| g.0 == name).map(|i| i as u16)
    }

    /// The glyph the font's encoding gives a code.
    pub fn glyph_for_code(&self, code: u8) -> Option<u16> {
        self.glyph_by_name(self.encoding[code as usize].as_deref()?)
    }

    /// Draws the glyph into `sink` (character space units) and returns its advance width.
    pub fn outline(&self, glyph: u16, sink: &mut dyn OutlineSink) -> Result<f64> {
        charstring::run(self, glyph, Some(sink))
    }

    pub fn width(&self, glyph: u16) -> Result<f64> {
        charstring::run(self, glyph, None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encrypt(plain: &[u8], key: u16) -> Vec<u8> {
        let mut r = key;
        plain
            .iter()
            .map(|&p| {
                let c = p ^ (r >> 8) as u8;
                r = (c as u16).wrapping_add(r).wrapping_mul(52845).wrapping_add(22719);
                c
            })
            .collect()
    }

    /// A minimal Type 1 font: a square glyph "a" and the accented "aacute" built by seac from
    /// "a" and "acute" (a short bar), the flex sequence in a subroutine.
    fn font(hex: bool) -> Vec<u8> {
        let cs = |body: &[u8]| {
            let mut p = vec![0u8; 4];
            p.extend_from_slice(body);
            encrypt(&p, CHARSTRING_KEY)
        };
        // hsbw 50 500; 0 0 rmoveto; 400 hlineto 400 vlineto -400 hlineto closepath endchar
        let a = cs(&[189, 248, 136, 13, 139, 139, 21, 248, 36, 6, 248, 36, 7, 252, 36, 6, 9, 14]);
        // hsbw 100 300; 0 600 rmoveto 100 hlineto 50 vlineto -100 hlineto closepath endchar
        let acute = cs(&[239, 247, 192, 13, 139, 248, 236, 21, 239, 6, 189, 7, 39, 6, 9, 14]);
        // hsbw 50 500; asb 100, adx 150, ady 0, bchar 97 'a', achar 194 'acute'; seac
        let aacute = cs(&[189, 248, 136, 13, 239, 247, 42, 139, 236, 247, 86, 12, 6]);
        let notdef = cs(&[139, 248, 136, 13, 14]);
        let ret = cs(&[11]);
        let mut private = b"dup /Private 8 dict dup begin\n/lenIV 4 def\n/Subrs 1 array\n".to_vec();
        private.extend_from_slice(format!("dup 0 {} RD ", ret.len()).as_bytes());
        private.extend_from_slice(&ret);
        private.extend_from_slice(b" NP\nND\n2 index /CharStrings 4 dict dup begin\n");
        for (n, c) in [(".notdef", &notdef), ("a", &a), ("acute", &acute), ("aacute", &aacute)] {
            private.extend_from_slice(format!("/{n} {} RD ", c.len()).as_bytes());
            private.extend_from_slice(c);
            private.extend_from_slice(b" ND\n");
        }
        private.extend_from_slice(b"end\nend\n");
        let mut plain = vec![1u8, 2, 3, 4];
        plain.extend(private);
        let enc = encrypt(&plain, EEXEC_KEY);
        let mut out = b"%!PS-AdobeFont-1.0: Test 001\n/FontName /Test def\n/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/Encoding StandardEncoding def\ncurrentfile eexec\n".to_vec();
        if hex {
            for b in enc {
                out.extend_from_slice(format!("{b:02x}").as_bytes());
            }
        } else {
            out.extend(enc);
        }
        out
    }

    #[derive(Default)]
    struct Rec(Vec<(char, f32, f32)>);
    impl OutlineSink for Rec {
        fn move_to(&mut self, x: f32, y: f32) {
            self.0.push(('M', x, y));
        }
        fn line_to(&mut self, x: f32, y: f32) {
            self.0.push(('L', x, y));
        }
        fn quad_to(&mut self, _: f32, _: f32, x: f32, y: f32) {
            self.0.push(('Q', x, y));
        }
        fn cubic_to(&mut self, _: f32, _: f32, _: f32, _: f32, x: f32, y: f32) {
            self.0.push(('C', x, y));
        }
        fn close(&mut self) {
            self.0.push(('Z', 0.0, 0.0));
        }
    }

    #[test]
    fn reads_binary_and_hex_and_seac() {
        for hex in [false, true] {
            let data = font(hex);
            let f = Type1::parse(&data).unwrap();
            assert_eq!(f.font_name, "Test");
            assert_eq!(f.num_glyphs(), 4);
            assert_eq!(f.glyph_for_code(b'a'), Some(1));
            let mut r = Rec::default();
            assert_eq!(f.outline(1, &mut r).unwrap(), 500.0);
            assert_eq!(r.0, vec![('M', 50.0, 0.0), ('L', 450.0, 0.0), ('L', 450.0, 400.0), ('L', 50.0, 400.0), ('Z', 0.0, 0.0)]);
            let mut r = Rec::default();
            assert_eq!(f.outline(3, &mut r).unwrap(), 500.0);
            // The accent's own side bearing (100) plus adx − asb (150 − 100).
            assert_eq!(r.0[5], ('M', 150.0, 600.0));
        }
    }
}
