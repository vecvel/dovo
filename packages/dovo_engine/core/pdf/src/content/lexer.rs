//! Operators and operands of a content stream (ISO 32000-2 §7.8.2), borrowed from the decoded
//! stream: no token allocates. Strings, arrays and dictionaries are kept as their byte ranges and
//! read when an operator uses them; a string's bytes come with where each one was written, so
//! every glyph knows the bytes of its code.

use std::borrow::Cow;

use crate::lexer::{hex_value, is_delimiter, is_white};

/// An operand.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Operand<'a> {
    Number(f64),
    Bool(bool),
    Null,
    /// A name as written (`#xx` escapes not yet undone, see [`name`]).
    Name(&'a [u8]),
    /// A string's bytes between its delimiters, and the offset of the first of them.
    Str {
        raw: &'a [u8],
        hex: bool,
        at: u32,
    },
    /// An array's bytes between `[` and `]`.
    Array {
        raw: &'a [u8],
        at: u32,
    },
    /// A dictionary's bytes including `<<` and `>>`.
    Dict {
        raw: &'a [u8],
        at: u32,
    },
}

impl Operand<'_> {
    pub(crate) fn number(&self) -> Option<f64> {
        match *self {
            Operand::Number(n) => Some(n),
            _ => None,
        }
    }
}

/// A token of a content stream.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Token<'a> {
    Operand(Operand<'a>),
    Operator(&'a [u8]),
    /// Bytes that start no token (a stray `)`, `>` or `}`, an unterminated string).
    Garbage,
}

/// Reads tokens from a decoded content stream.
pub(crate) struct OpLexer<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> OpLexer<'a> {
    pub(crate) fn new(data: &'a [u8]) -> OpLexer<'a> {
        OpLexer { data, pos: 0 }
    }

    pub(crate) fn pos(&self) -> usize {
        self.pos
    }

    fn skip_white(&mut self) {
        let d = self.data;
        while self.pos < d.len() {
            match d[self.pos] {
                b if is_white(b) => self.pos += 1,
                b'%' => {
                    while self.pos < d.len() && !matches!(d[self.pos], b'\r' | b'\n') {
                        self.pos += 1;
                    }
                }
                _ => break,
            }
        }
    }

    /// The next token and where it starts; None at the end.
    pub(crate) fn next(&mut self) -> Option<(Token<'a>, usize)> {
        self.skip_white();
        let d = self.data;
        let start = self.pos;
        let &b = d.get(start)?;
        let token = match b {
            b'(' => match literal_end(d, start + 1) {
                Some(end) => {
                    self.pos = end + 1;
                    Token::Operand(Operand::Str { raw: &d[start + 1..end], hex: false, at: (start + 1) as u32 })
                }
                None => {
                    self.pos = d.len();
                    Token::Garbage
                }
            },
            b'<' if d.get(start + 1) == Some(&b'<') => {
                let end = dict_end(d, start + 2);
                self.pos = end;
                Token::Operand(Operand::Dict { raw: &d[start..end], at: start as u32 })
            }
            b'<' => {
                let end = d[start + 1..].iter().position(|&c| c == b'>').map_or(d.len(), |p| start + 1 + p);
                self.pos = (end + 1).min(d.len());
                Token::Operand(Operand::Str { raw: &d[start + 1..end], hex: true, at: (start + 1) as u32 })
            }
            b'[' => {
                let end = array_end(d, start + 1);
                // Past the `]`, or at the operator an unclosed array stopped before.
                self.pos = if d.get(end) == Some(&b']') { end + 1 } else { end };
                Token::Operand(Operand::Array { raw: &d[start + 1..end], at: (start + 1) as u32 })
            }
            b'/' => {
                let end = word_end(d, start + 1);
                self.pos = end;
                Token::Operand(Operand::Name(&d[start + 1..end]))
            }
            b')' | b'>' | b']' | b'{' | b'}' => {
                self.pos += 1;
                Token::Garbage
            }
            _ => {
                let end = word_end(d, start).max(start + 1);
                self.pos = end;
                let w = &d[start..end];
                match w {
                    b"true" => Token::Operand(Operand::Bool(true)),
                    b"false" => Token::Operand(Operand::Bool(false)),
                    b"null" => Token::Operand(Operand::Null),
                    _ if matches!(w[0], b'0'..=b'9' | b'+' | b'-' | b'.') => match number(w) {
                        Some(n) => Token::Operand(Operand::Number(n)),
                        None => Token::Garbage,
                    },
                    _ => Token::Operator(w),
                }
            }
        };
        Some((token, start))
    }

    /// After `BI`: the inline image's parameters (the bytes up to `ID`) and data (up to `EI`),
    /// with the position after `EI`. `length` is the data's length when the parameters say
    /// (uncompressed data); otherwise the data ends at an `EI` followed by white space and an
    /// operator or the end.
    pub(crate) fn inline_image(&mut self, length: impl FnOnce(&[u8]) -> Option<usize>) -> Option<(&'a [u8], &'a [u8])> {
        let d = self.data;
        let params_start = self.pos;
        let id = loop {
            let (tok, at) = self.next()?;
            if tok == Token::Operator(b"ID") {
                break at;
            }
        };
        let params = &d[params_start..id];
        let params = &params[params.iter().position(|&b| !is_white(b)).unwrap_or(params.len())..];
        // One white-space byte after ID, then the data.
        let start = (id + 2 + 1).min(d.len());
        if let Some(n) = length(params)
            && let Some(end) = start.checked_add(n)
            && end <= d.len()
        {
            let mut after = OpLexer { data: d, pos: end };
            if let Some((Token::Operator(b"EI"), _)) = after.next() {
                self.pos = after.pos;
                return Some((params, &d[start..end]));
            }
        }
        let mut i = start;
        while let Some(p) = d[i.min(d.len())..].windows(2).position(|w| w == b"EI") {
            let at = i + p;
            let before = at == start || is_white(d[at - 1]);
            let after_ok = d.get(at + 2).is_none_or(|&b| is_white(b) || is_delimiter(b));
            if before && after_ok && Self::then_operator(d, at + 2) {
                let end = if at > start && is_white(d[at - 1]) { at - 1 } else { at };
                self.pos = at + 2;
                return Some((params, &d[start..end]));
            }
            i = at + 1;
        }
        self.pos = d.len();
        Some((params, &d[start.min(d.len())..]))
    }

    /// Whether what follows `pos` starts like content: the end, or a few tokens that are numbers,
    /// names or short operators (binary image data rarely looks like that).
    fn then_operator(d: &[u8], pos: usize) -> bool {
        let mut l = OpLexer { data: d, pos };
        for _ in 0..4 {
            match l.next() {
                None => return true,
                Some((Token::Operator(op), _)) => return op.len() <= 3 && op.iter().all(|b| b.is_ascii_graphic()),
                Some((Token::Operand(_), _)) => {}
                Some((Token::Garbage, _)) => return false,
            }
        }
        true
    }
}

/// Where a word (number, operator, name) ends.
fn word_end(d: &[u8], from: usize) -> usize {
    d[from..].iter().position(|&b| is_white(b) || is_delimiter(b)).map_or(d.len(), |p| from + p)
}

/// The `)` closing a literal string whose bytes start at `from`.
fn literal_end(d: &[u8], from: usize) -> Option<usize> {
    let mut depth = 0usize;
    let mut i = from;
    while i < d.len() {
        match d[i] {
            b'\\' => i += 1,
            b'(' => depth += 1,
            b')' if depth == 0 => return Some(i),
            b')' => depth -= 1,
            _ => {}
        }
        i += 1;
    }
    None
}

/// The `]` closing an array whose bytes start at `from` (strings and nested arrays inside are
/// skipped whole); the end of the data when it never closes.
fn array_end(d: &[u8], from: usize) -> usize {
    let mut depth = 0usize;
    let mut i = from;
    while i < d.len() {
        match d[i] {
            b'(' => match literal_end(d, i + 1) {
                Some(e) => i = e,
                None => return d.len(),
            },
            b'<' if d.get(i + 1) != Some(&b'<') => i += d[i..].iter().position(|&c| c == b'>').unwrap_or(d.len() - i),
            b'%' => i += d[i..].iter().position(|&c| matches!(c, b'\r' | b'\n')).unwrap_or(d.len() - i),
            b'[' => depth += 1,
            b']' if depth == 0 => return i,
            b']' => depth -= 1,
            // An operator can't be inside an array: one that is means the `]` is missing.
            b'T' if d.get(i + 1).is_some_and(|&c| matches!(c, b'j' | b'J'))
                && d.get(i + 2).is_none_or(|&c| is_white(c) || is_delimiter(c)) =>
            {
                return i;
            }
            _ => {}
        }
        i += 1;
    }
    d.len()
}

/// The position after the `>>` closing a dictionary whose contents start at `from`.
fn dict_end(d: &[u8], from: usize) -> usize {
    let mut depth = 0usize;
    let mut i = from;
    while i < d.len() {
        match d[i] {
            b'(' => match literal_end(d, i + 1) {
                Some(e) => i = e,
                None => return d.len(),
            },
            b'<' if d.get(i + 1) == Some(&b'<') => {
                depth += 1;
                i += 1;
            }
            // A hexadecimal string: its `>` may sit next to the dictionary's `>>`.
            b'<' => match d[i + 1..].iter().position(|&c| c == b'>') {
                Some(p) => i += 1 + p,
                None => return d.len(),
            },
            b'>' if d.get(i + 1) == Some(&b'>') => {
                if depth == 0 {
                    return i + 2;
                }
                depth -= 1;
                i += 1;
            }
            _ => {}
        }
        i += 1;
    }
    d.len()
}

/// A number as content streams write them, leniently: a sign or two, digits with one point;
/// trailing junk after a valid prefix is ignored (`1.2.3` is 1.2, `--5` and `+-5` are -5).
fn number(w: &[u8]) -> Option<f64> {
    let mut i = 0;
    let mut neg = false;
    while i < w.len() && matches!(w[i], b'+' | b'-') {
        neg |= w[i] == b'-';
        i += 1;
    }
    let mut int: f64 = 0.0;
    let mut digits = 0;
    while i < w.len() && w[i].is_ascii_digit() {
        int = int * 10.0 + (w[i] - b'0') as f64;
        i += 1;
        digits += 1;
    }
    if i < w.len() && w[i] == b'.' {
        i += 1;
        let mut scale = 0.1;
        while i < w.len() && w[i].is_ascii_digit() {
            int += (w[i] - b'0') as f64 * scale;
            scale *= 0.1;
            i += 1;
            digits += 1;
        }
    }
    if digits == 0 {
        return None;
    }
    Some(if neg { -int } else { int })
}

/// A name's bytes with `#xx` escapes undone.
pub(crate) fn name(raw: &[u8]) -> Cow<'_, [u8]> {
    if !raw.contains(&b'#') {
        return Cow::Borrowed(raw);
    }
    let mut out = Vec::with_capacity(raw.len());
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == b'#'
            && let (Some(h), Some(l)) = (raw.get(i + 1).and_then(|&b| hex_value(b)), raw.get(i + 2).and_then(|&b| hex_value(b)))
        {
            out.push(h << 4 | l);
            i += 3;
            continue;
        }
        out.push(raw[i]);
        i += 1;
    }
    Cow::Owned(out)
}

/// A string's bytes, each with the offset and length of what wrote it in the stream.
pub(crate) struct StrBytes<'a> {
    raw: &'a [u8],
    hex: bool,
    at: u32,
    i: usize,
}

impl<'a> StrBytes<'a> {
    pub(crate) fn new(raw: &'a [u8], hex: bool, at: u32) -> StrBytes<'a> {
        StrBytes { raw, hex, at, i: 0 }
    }
}

impl Iterator for StrBytes<'_> {
    /// (byte, offset in the stream, bytes that wrote it)
    type Item = (u8, u32, u8);

    fn next(&mut self) -> Option<(u8, u32, u8)> {
        let r = self.raw;
        if self.hex {
            let mut hi = None;
            let mut start = 0;
            while self.i < r.len() {
                let i = self.i;
                self.i += 1;
                let Some(v) = hex_value(r[i]) else { continue };
                match hi {
                    None => {
                        hi = Some(v);
                        start = i;
                    }
                    Some(h) => return Some((h << 4 | v, self.at + start as u32, (i + 1 - start) as u8)),
                }
            }
            // An odd last digit is followed by a 0.
            return hi.map(|h| (h << 4, self.at + start as u32, (r.len() - start).min(255) as u8));
        }
        loop {
            let start = self.i;
            let &b = r.get(start)?;
            self.i += 1;
            let byte = match b {
                b'\\' => {
                    let &e = r.get(self.i)?;
                    self.i += 1;
                    match e {
                        b'n' => b'\n',
                        b'r' => b'\r',
                        b't' => b'\t',
                        b'b' => 8,
                        b'f' => 12,
                        b'0'..=b'7' => {
                            let mut v = (e - b'0') as u32;
                            for _ in 0..2 {
                                match r.get(self.i) {
                                    Some(&d @ b'0'..=b'7') => {
                                        v = v * 8 + (d - b'0') as u32;
                                        self.i += 1;
                                    }
                                    _ => break,
                                }
                            }
                            v as u8
                        }
                        // A backslash before an end of line continues the string.
                        b'\r' => {
                            if r.get(self.i) == Some(&b'\n') {
                                self.i += 1;
                            }
                            continue;
                        }
                        b'\n' => continue,
                        other => other,
                    }
                }
                // An end of line in a string reads as one line feed.
                b'\r' => {
                    if r.get(self.i) == Some(&b'\n') {
                        self.i += 1;
                    }
                    b'\n'
                }
                other => other,
            };
            return Some((byte, self.at + start as u32, (self.i - start) as u8));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tokens(s: &[u8]) -> Vec<Token<'_>> {
        let mut l = OpLexer::new(s);
        std::iter::from_fn(|| l.next().map(|t| t.0)).collect()
    }

    #[test]
    fn tokens_and_operands() {
        let t = tokens(b"1 -2.5 .5 --3 1.2.3 /Na#20me (a(b)\\)) <4142> [1 (x]) 2] <</A <</B 1>> /C <41>>> true null BT % c\nTj }");
        use Operand::*;
        assert_eq!(t[0], Token::Operand(Number(1.0)));
        assert_eq!(t[1], Token::Operand(Number(-2.5)));
        assert_eq!(t[2], Token::Operand(Number(0.5)));
        assert_eq!(t[3], Token::Operand(Number(-3.0)));
        assert_eq!(t[4], Token::Operand(Number(1.2)));
        assert_eq!(t[5], Token::Operand(Name(b"Na#20me")));
        assert_eq!(name(b"Na#20me").as_ref(), b"Na me");
        assert_eq!(name(b"plain"), Cow::Borrowed(b"plain"));
        assert!(matches!(t[6], Token::Operand(Str { raw: b"a(b)\\)", hex: false, .. })));
        assert!(matches!(t[7], Token::Operand(Str { raw: b"4142", hex: true, .. })));
        assert!(matches!(t[8], Token::Operand(Array { raw: b"1 (x]) 2", .. })));
        assert!(matches!(t[9], Token::Operand(Dict { raw: b"<</A <</B 1>> /C <41>>>", .. })));
        assert_eq!(
            &t[10..],
            [Token::Operand(Bool(true)), Token::Operand(Null), Token::Operator(b"BT"), Token::Operator(b"Tj"), Token::Garbage]
        );
        assert_eq!(Operand::Number(2.0).number(), Some(2.0));
        assert_eq!(Operand::Null.number(), None);
        // Garbage: an unterminated string, a lone sign.
        assert_eq!(tokens(b"- (abc"), [Token::Garbage, Token::Garbage]);
        // An array whose `]` is missing stops before the next show operator.
        let t = tokens(b"[(a) 10 (b) TJ");
        assert!(matches!(t[0], Token::Operand(Array { raw: b"(a) 10 (b) ", .. })));
        assert_eq!(t[1], Token::Operator(b"TJ"));
    }

    #[test]
    fn string_bytes_know_their_source() {
        let s = b"(A\\101\\n\\\nB\r\nC)";
        let mut l = OpLexer::new(s);
        let Some((Token::Operand(Operand::Str { raw, hex, at }), 0)) = l.next() else { panic!() };
        let b: Vec<(u8, u32, u8)> = StrBytes::new(raw, hex, at).collect();
        assert_eq!(b, [(b'A', 1, 1), (b'A', 2, 4), (b'\n', 6, 2), (b'B', 10, 1), (b'\n', 11, 2), (b'C', 13, 1)]);
        let b: Vec<(u8, u32, u8)> = StrBytes::new(b"41 4 2a", true, 10).collect();
        assert_eq!(b, [(0x41, 10, 2), (0x42, 13, 3), (0xa0, 16, 1)]);
        let b: Vec<u8> = StrBytes::new(b"\\0053", false, 0).map(|b| b.0).collect();
        assert_eq!(b, [5, b'3']);
        assert_eq!(StrBytes::new(b"\\", false, 0).count(), 0);
    }

    #[test]
    fn inline_images() {
        // The length from the parameters: the data may hold anything.
        let mut l = OpLexer::new(b"BI /W 2 /H 1 /BPC 8 /CS /G ID E\xff\nEI Q");
        assert_eq!(l.next().unwrap().0, Token::Operator(b"BI"));
        let (params, data) = l.inline_image(|_| Some(3)).unwrap();
        assert_eq!((params, data), (&b"/W 2 /H 1 /BPC 8 /CS /G "[..], &b"E\xff\n"[..]));
        assert_eq!(l.next().unwrap().0, Token::Operator(b"Q"));
        let s = b"BI /W 2 /H 1 /BPC 8 /CS /G ID \x01EI\x02 EI Q";
        let mut l = OpLexer::new(s);
        l.next();
        // Without a length: `EI` inside the data isn't followed by content; the last one is.
        let (_, data) = l.inline_image(|_| None).unwrap();
        assert_eq!(data, b"\x01EI\x02");
        assert_eq!(l.next().unwrap().0, Token::Operator(b"Q"));
        // No end at all.
        let mut l = OpLexer::new(b"BI /W 1 ID xyz");
        l.next();
        assert_eq!(l.inline_image(|_| None).unwrap().1, b"xyz");
        let mut l = OpLexer::new(b"BI /W 1");
        l.next();
        assert!(l.inline_image(|_| None).is_none());
    }
}
