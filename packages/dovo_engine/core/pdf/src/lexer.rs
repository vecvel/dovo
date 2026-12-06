//! The lexical conventions of ISO 32000-2 section 7.2, shared by files and content streams:
//! white-space, delimiters, comments, numbers, strings, names and keywords.
//!
//! The lexer never fails. Damaged input turns into the nearest token a reader of the
//! specification would see: an unterminated string ends at the end of the data, a stray `)` or
//! `>` is skipped, a malformed `#xx` escape is kept as written.

use crate::object::Name;

/// The six white-space characters (Table 1).
#[inline]
pub fn is_white(b: u8) -> bool {
    matches!(b, 0 | b'\t' | b'\n' | 0x0C | b'\r' | b' ')
}

/// The ten delimiters (Table 2).
#[inline]
pub fn is_delimiter(b: u8) -> bool {
    matches!(b, b'(' | b')' | b'<' | b'>' | b'[' | b']' | b'{' | b'}' | b'/' | b'%')
}

/// Any character that is neither white-space nor a delimiter.
#[inline]
pub fn is_regular(b: u8) -> bool {
    !is_white(b) && !is_delimiter(b)
}

/// The value of a hexadecimal digit.
#[inline]
pub fn hex_value(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// One token.
#[derive(Clone, Debug, PartialEq)]
pub enum Token<'a> {
    Int(i64),
    Real(f64),
    String(Vec<u8>),
    Name(Name),
    ArrayStart,
    ArrayEnd,
    DictStart,
    DictEnd,
    /// `{`, in PostScript calculator functions.
    BraceOpen,
    BraceClose,
    /// A run of regular characters that isn't a number: `true`, `obj`, `R`, an operator.
    Keyword(&'a [u8]),
}

/// Tokens from a byte slice, by position.
#[derive(Clone)]
pub struct Lexer<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Lexer<'a> {
    pub fn new(data: &'a [u8]) -> Lexer<'a> {
        Lexer { data, pos: 0 }
    }

    /// A lexer starting at `pos`.
    pub fn at(data: &'a [u8], pos: usize) -> Lexer<'a> {
        Lexer { data, pos: pos.min(data.len()) }
    }

    pub fn data(&self) -> &'a [u8] {
        self.data
    }

    pub fn pos(&self) -> usize {
        self.pos
    }

    pub fn set_pos(&mut self, pos: usize) {
        self.pos = pos.min(self.data.len());
    }

    pub fn at_end(&self) -> bool {
        self.pos >= self.data.len()
    }

    /// Skips white-space and comments.
    pub fn skip_white(&mut self) {
        while let Some(&b) = self.data.get(self.pos) {
            if is_white(b) {
                self.pos += 1;
            } else if b == b'%' {
                while let Some(&c) = self.data.get(self.pos) {
                    if c == b'\r' || c == b'\n' {
                        break;
                    }
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    /// The next token without consuming it.
    pub fn peek(&mut self) -> Option<Token<'a>> {
        let save = self.pos;
        let t = self.next_token();
        self.pos = save;
        t
    }

    /// The next token, or None at the end of the data.
    pub fn next_token(&mut self) -> Option<Token<'a>> {
        loop {
            self.skip_white();
            let b = *self.data.get(self.pos)?;
            self.pos += 1;
            return Some(match b {
                b'[' => Token::ArrayStart,
                b']' => Token::ArrayEnd,
                b'{' => Token::BraceOpen,
                b'}' => Token::BraceClose,
                b'(' => Token::String(self.literal_string()),
                b'/' => Token::Name(self.name()),
                b'<' => {
                    if self.data.get(self.pos) == Some(&b'<') {
                        self.pos += 1;
                        Token::DictStart
                    } else {
                        Token::String(self.hex_string())
                    }
                }
                b'>' => {
                    if self.data.get(self.pos) == Some(&b'>') {
                        self.pos += 1;
                        Token::DictEnd
                    } else {
                        continue; // a stray '>'
                    }
                }
                b')' => continue, // a stray ')'
                _ => {
                    let start = self.pos - 1;
                    while self.data.get(self.pos).is_some_and(|&c| is_regular(c)) {
                        self.pos += 1;
                    }
                    let run = &self.data[start..self.pos];
                    if let Some(t) = number(run) {
                        t
                    } else if let Some(split) = glued_keyword(run) {
                        // A number run into an object keyword (`74191endobj`, `0R`), as some
                        // writers emit: the number now, the keyword next.
                        self.pos = start + split;
                        number(&run[..split]).unwrap_or(Token::Keyword(run))
                    } else {
                        Token::Keyword(run)
                    }
                }
            });
        }
    }

    /// The bytes of a literal string, after its `(` (section 7.3.4.2).
    fn literal_string(&mut self) -> Vec<u8> {
        let mut out = Vec::new();
        let mut depth = 1usize;
        while let Some(&b) = self.data.get(self.pos) {
            self.pos += 1;
            match b {
                b'(' => {
                    depth += 1;
                    out.push(b);
                }
                b')' => {
                    depth -= 1;
                    if depth == 0 {
                        return out;
                    }
                    out.push(b);
                }
                b'\\' => {
                    let Some(&e) = self.data.get(self.pos) else { break };
                    self.pos += 1;
                    match e {
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'b' => out.push(8),
                        b'f' => out.push(12),
                        b'0'..=b'7' => {
                            let mut v = (e - b'0') as u32;
                            for _ in 0..2 {
                                match self.data.get(self.pos) {
                                    Some(&d @ b'0'..=b'7') => {
                                        v = v * 8 + (d - b'0') as u32;
                                        self.pos += 1;
                                    }
                                    _ => break,
                                }
                            }
                            out.push(v as u8); // high-order overflow is ignored
                        }
                        // A backslash at the end of a line continues the string on the next.
                        b'\r' => {
                            if self.data.get(self.pos) == Some(&b'\n') {
                                self.pos += 1;
                            }
                        }
                        b'\n' => {}
                        // \( \) \\ and any other character: the character itself.
                        _ => out.push(e),
                    }
                }
                // An end-of-line marker inside a string is a line feed.
                b'\r' => {
                    if self.data.get(self.pos) == Some(&b'\n') {
                        self.pos += 1;
                    }
                    out.push(b'\n');
                }
                _ => out.push(b),
            }
        }
        out
    }

    /// The bytes of a hexadecimal string, after its `<` (section 7.3.4.3). Characters that are
    /// neither digits nor white-space are skipped; an odd final digit is followed by 0.
    fn hex_string(&mut self) -> Vec<u8> {
        let mut out = Vec::new();
        let mut high: Option<u8> = None;
        while let Some(&b) = self.data.get(self.pos) {
            self.pos += 1;
            if b == b'>' {
                break;
            }
            if let Some(v) = hex_value(b) {
                match high.take() {
                    Some(h) => out.push(h << 4 | v),
                    None => high = Some(v),
                }
            }
        }
        if let Some(h) = high {
            out.push(h << 4);
        }
        out
    }

    /// A name's bytes, after its `/` (section 7.3.5).
    fn name(&mut self) -> Name {
        let mut out = Vec::new();
        while let Some(&b) = self.data.get(self.pos) {
            if !is_regular(b) {
                break;
            }
            self.pos += 1;
            if b == b'#'
                && let (Some(h), Some(l)) =
                    (self.data.get(self.pos).and_then(|&c| hex_value(c)), self.data.get(self.pos + 1).and_then(|&c| hex_value(c)))
            {
                self.pos += 2;
                out.push(h << 4 | l);
                continue;
            }
            out.push(b);
        }
        Name::from(out)
    }
}

/// A run of regular characters read as a number (section 7.3.3), if it is one. Signs repeated
/// (`--5`) count once; a run of only signs and points (`-`, `.`) is 0, as readers in the field
/// treat it.
fn number(run: &[u8]) -> Option<Token<'static>> {
    let first = run[0];
    if !(first.is_ascii_digit() || matches!(first, b'+' | b'-' | b'.')) {
        return None;
    }
    let mut i = 0;
    let mut negative = false;
    while i < run.len() && matches!(run[i], b'+' | b'-') {
        negative |= run[i] == b'-';
        i += 1;
    }
    let body = &run[i..];
    let mut int: i64 = 0;
    let mut overflow = false;
    let mut point = None;
    let mut digits = 0;
    for (j, &b) in body.iter().enumerate() {
        match b {
            b'0'..=b'9' => {
                digits += 1;
                if point.is_none() {
                    match int.checked_mul(10).and_then(|v| v.checked_add((b - b'0') as i64)) {
                        Some(v) => int = v,
                        None => overflow = true,
                    }
                }
            }
            b'.' if point.is_none() => point = Some(j),
            _ => return None,
        }
    }
    if digits == 0 {
        // Only signs and a point: some writers emit these for zero.
        return Some(Token::Int(0));
    }
    if point.is_none() && !overflow {
        return Some(Token::Int(if negative { -int } else { int }));
    }
    let text = std::str::from_utf8(body).ok()?;
    let v: f64 = text.parse().ok()?;
    Some(Token::Real(if negative { -v } else { v }))
}

/// Where a run of digits ends when what follows it is one of the keywords that come after a
/// number in object syntax.
fn glued_keyword(run: &[u8]) -> Option<usize> {
    let split = run.iter().position(|b| !b.is_ascii_digit())?;
    let rest = &run[split..];
    (split > 0 && matches!(rest, b"R" | b"obj" | b"endobj" | b"stream" | b"endstream")).then_some(split)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tokens(data: &[u8]) -> Vec<Token<'_>> {
        let mut lx = Lexer::new(data);
        std::iter::from_fn(|| lx.next_token()).collect()
    }

    fn name(b: &[u8]) -> Token<'static> {
        Token::Name(Name::new(b))
    }

    /// The examples of section 7.3.3.
    #[test]
    fn numbers() {
        assert_eq!(tokens(b"123 43445 +17 -98 0"), [Token::Int(123), Token::Int(43445), Token::Int(17), Token::Int(-98), Token::Int(0)]);
        assert_eq!(
            tokens(b"34.5 -3.62 +123.6 4. -.002 0.0"),
            [Token::Real(34.5), Token::Real(-3.62), Token::Real(123.6), Token::Real(4.0), Token::Real(-0.002), Token::Real(0.0)]
        );
        assert_eq!(
            tokens(b"--5 - 1.2.3 99999999999999999999"),
            [Token::Int(-5), Token::Int(0), Token::Keyword(b"1.2.3"), Token::Real(1e20)]
        );
        assert_eq!(tokens(b"12abc +x"), [Token::Keyword(b"12abc"), Token::Keyword(b"+x")]);
        // Numbers run into object keywords.
        assert_eq!(
            tokens(b"74191endobj 0R 12obj 1x"),
            [
                Token::Int(74191),
                Token::Keyword(b"endobj"),
                Token::Int(0),
                Token::Keyword(b"R"),
                Token::Int(12),
                Token::Keyword(b"obj"),
                Token::Keyword(b"1x")
            ]
        );
    }

    /// The examples of section 7.3.4.
    #[test]
    fn literal_strings() {
        assert_eq!(tokens(b"(This is a string)"), [Token::String(b"This is a string".to_vec())]);
        assert_eq!(
            tokens(b"(Strings may contain balanced parentheses ( ) and\nspecial characters (*!&}^% and so on).)"),
            [Token::String(b"Strings may contain balanced parentheses ( ) and\nspecial characters (*!&}^% and so on).".to_vec())]
        );
        assert_eq!(tokens(b"()"), [Token::String(vec![])]);
        assert_eq!(tokens(b"(These \\\ntwo strings \\\r\nare the same.)"), [Token::String(b"These two strings are the same.".to_vec())]);
        assert_eq!(tokens(b"(a\r\nb\rc)"), [Token::String(b"a\nb\nc".to_vec())]);
        assert_eq!(tokens(b"(\\n\\r\\t\\b\\f\\(\\)\\\\\\q)"), [Token::String(b"\n\r\t\x08\x0c()\\q".to_vec())]);
        assert_eq!(tokens(b"(\\0053\\053\\53\\7)"), [Token::String(b"\x053++\x07".to_vec())]);
        assert_eq!(tokens(b"(\\777)"), [Token::String(vec![0xFF])]);
        assert_eq!(tokens(b"(unterminated ( string"), [Token::String(b"unterminated ( string".to_vec())]);
        assert_eq!(tokens(b"(trailing\\"), [Token::String(b"trailing".to_vec())]);
    }

    #[test]
    fn hex_strings() {
        assert_eq!(tokens(b"<4E6F762073686D6F7A206B6120706F702E>"), [Token::String(b"Nov shmoz ka pop.".to_vec())]);
        assert_eq!(tokens(b"<901FA3>"), [Token::String(vec![0x90, 0x1F, 0xA3])]);
        assert_eq!(tokens(b"<901FA>"), [Token::String(vec![0x90, 0x1F, 0xA0])]);
        assert_eq!(tokens(b"< 9 0 x 1 >"), [Token::String(vec![0x90, 0x10])]);
        assert_eq!(tokens(b"<41"), [Token::String(vec![0x41])]);
    }

    /// The examples of Table 4.
    #[test]
    fn names() {
        assert_eq!(tokens(b"/Name1"), [name(b"Name1")]);
        assert_eq!(tokens(b"/A;Name_With-Various***Characters?"), [name(b"A;Name_With-Various***Characters?")]);
        assert_eq!(tokens(b"/1.2 /$$ /@pattern /.notdef"), [name(b"1.2"), name(b"$$"), name(b"@pattern"), name(b".notdef")]);
        assert_eq!(tokens(b"/Lime#20Green /paired#28#29parentheses"), [name(b"Lime Green"), name(b"paired()parentheses")]);
        assert_eq!(tokens(b"/The_Key_of_F#23_Minor /A#42"), [name(b"The_Key_of_F#_Minor"), name(b"AB")]);
        assert_eq!(tokens(b"/ /#zz /x#4"), [name(b""), name(b"#zz"), name(b"x#4")]);
    }

    #[test]
    fn structure_comments_and_strays() {
        assert_eq!(
            tokens(b"<</A [1 2.5 (s)] /B<</C true>>>> % comment\n{ add } ) > R obj"),
            [
                Token::DictStart,
                name(b"A"),
                Token::ArrayStart,
                Token::Int(1),
                Token::Real(2.5),
                Token::String(b"s".to_vec()),
                Token::ArrayEnd,
                name(b"B"),
                Token::DictStart,
                name(b"C"),
                Token::Keyword(b"true"),
                Token::DictEnd,
                Token::DictEnd,
                Token::BraceOpen,
                Token::Keyword(b"add"),
                Token::BraceClose,
                Token::Keyword(b"R"),
                Token::Keyword(b"obj"),
            ]
        );
        let mut lx = Lexer::at(b"abc def", 100);
        assert!(lx.at_end() && lx.next_token().is_none());
        lx.set_pos(4);
        assert_eq!(lx.peek(), Some(Token::Keyword(b"def")));
        assert_eq!(lx.pos(), 4);
        assert_eq!(lx.data().len(), 7);
        assert!(is_white(0) && is_delimiter(b'%') && is_regular(b'a') && hex_value(b'g').is_none());
    }
}
