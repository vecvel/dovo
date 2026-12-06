//! Objects from tokens (ISO 32000-2 sections 7.3 and 7.3.10): direct objects, indirect
//! references, indirect object definitions and streams.
//!
//! Damage is handled where it is met: a dictionary missing its `>>` ends at the next keyword that
//! can't be inside it, a key without a value is null, and a stream whose `/Length` is missing or
//! wrong ends at its `endstream`.

use std::sync::Arc;

use crate::error::{Error, Result};
use crate::lexer::{Lexer, Token, is_white};
use crate::object::{Bytes, Dict, Object, Ref, Stream};

/// How deep arrays and dictionaries may nest.
pub const MAX_DEPTH: usize = 128;

/// Keywords that end any object being read: a structure missing its closing delimiter stops
/// before them.
fn ends_object(k: &[u8]) -> bool {
    matches!(k, b"endobj" | b"stream" | b"endstream" | b"obj" | b"xref" | b"trailer" | b"startxref")
}

/// Shared data the parser slices stream data from.
pub type Owner = Arc<dyn AsRef<[u8]> + Send + Sync>;

/// Reads objects from a lexer.
pub struct Parser<'a> {
    lex: Lexer<'a>,
}

impl<'a> Parser<'a> {
    pub fn new(data: &'a [u8]) -> Parser<'a> {
        Parser { lex: Lexer::new(data) }
    }

    pub fn at(data: &'a [u8], pos: usize) -> Parser<'a> {
        Parser { lex: Lexer::at(data, pos) }
    }

    pub fn lexer(&mut self) -> &mut Lexer<'a> {
        &mut self.lex
    }

    /// The next direct object (an indirect reference stays a reference).
    pub fn object(&mut self) -> Result<Object> {
        let tok = self.lex.next_token().ok_or(Error::Malformed("data ends before an object"))?;
        self.value(tok, 0)
    }

    fn value(&mut self, tok: Token<'a>, depth: usize) -> Result<Object> {
        // The limit is on arrays and dictionaries, whatever they hold.
        if depth > MAX_DEPTH && matches!(tok, Token::ArrayStart | Token::DictStart) {
            return Err(Error::Limit("objects nested too deep"));
        }
        Ok(match tok {
            Token::Int(n) => {
                let save = self.lex.pos();
                if let (Ok(num), Some(Token::Int(g))) = (u32::try_from(n), self.lex.next_token())
                    && let Ok(generation) = u16::try_from(g)
                    && self.lex.next_token() == Some(Token::Keyword(b"R"))
                {
                    return Ok(Object::Ref(Ref::new(num, generation)));
                }
                self.lex.set_pos(save);
                Object::Int(n)
            }
            Token::Real(r) => Object::Real(r),
            Token::String(s) => Object::String(s),
            Token::Name(n) => Object::Name(n),
            Token::ArrayStart => {
                let mut items = Vec::new();
                loop {
                    let save = self.lex.pos();
                    match self.lex.next_token() {
                        None | Some(Token::ArrayEnd) => break,
                        Some(Token::Keyword(k)) if ends_object(k) => {
                            self.lex.set_pos(save);
                            break;
                        }
                        Some(Token::DictEnd | Token::BraceOpen | Token::BraceClose) => {}
                        Some(Token::Keyword(k)) if !matches!(k, b"true" | b"false" | b"null") => {}
                        Some(t) => items.push(self.value(t, depth + 1)?),
                    }
                }
                Object::Array(items)
            }
            Token::DictStart => Object::Dict(self.dict_body(depth)?),
            Token::Keyword(b"true") => Object::Bool(true),
            Token::Keyword(b"false") => Object::Bool(false),
            Token::Keyword(b"null") => Object::Null,
            Token::Keyword(_) => return Err(Error::Malformed("keyword where an object belongs")),
            Token::ArrayEnd | Token::DictEnd | Token::BraceOpen | Token::BraceClose => {
                return Err(Error::Malformed("delimiter where an object belongs"));
            }
        })
    }

    /// A dictionary's entries after its `<<`.
    fn dict_body(&mut self, depth: usize) -> Result<Dict> {
        let mut dict = Dict::new();
        loop {
            let save = self.lex.pos();
            match self.lex.next_token() {
                None | Some(Token::DictEnd) => break,
                Some(Token::Name(key)) => {
                    let save = self.lex.pos();
                    match self.lex.next_token() {
                        None | Some(Token::DictEnd) => {
                            dict.set(key, Object::Null);
                            break;
                        }
                        Some(Token::Keyword(k)) if ends_object(k) => {
                            self.lex.set_pos(save);
                            dict.set(key, Object::Null);
                            break;
                        }
                        Some(Token::Keyword(k)) if !matches!(k, b"true" | b"false" | b"null") => {
                            dict.set(key, Object::Null);
                        }
                        Some(Token::ArrayEnd | Token::BraceOpen | Token::BraceClose) => dict.set(key, Object::Null),
                        Some(t) => {
                            let v = self.value(t, depth + 1)?;
                            dict.set(key, v);
                        }
                    }
                }
                Some(Token::Keyword(k)) if ends_object(k) => {
                    self.lex.set_pos(save);
                    break;
                }
                // A value without a key: skipped.
                Some(_) => {}
            }
        }
        Ok(dict)
    }
}

/// An indirect object read from a file: its reference, the object, where its definition ends,
/// and whether it is a stream whose `/Length` was missing or wrong (its data found by
/// `endstream` instead).
#[derive(Debug)]
pub struct Indirect {
    pub id: Ref,
    pub object: Object,
    pub end: usize,
    pub length_repaired: bool,
}

/// Where `stream` data starts: after the keyword and its end-of-line (CRLF or LF; a lone CR and
/// spaces before the end-of-line are accepted).
fn stream_data_start(data: &[u8], mut pos: usize) -> usize {
    while matches!(data.get(pos), Some(b' ' | b'\t')) {
        pos += 1;
    }
    match data.get(pos) {
        Some(b'\r') if data.get(pos + 1) == Some(&b'\n') => pos + 2,
        Some(b'\r' | b'\n') => pos + 1,
        _ => pos,
    }
}

/// The first occurrence of `needle` in `data` at or after `from`.
pub fn find(data: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    if from >= data.len() || needle.is_empty() {
        return None;
    }
    let first = needle[0];
    let mut i = from;
    while i + needle.len() <= data.len() {
        i += data[i..data.len() - needle.len() + 1].iter().position(|&b| b == first)?;
        if &data[i..i + needle.len()] == needle {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Whether `keyword` starts at `pos`, after white-space.
fn keyword_at(data: &[u8], mut pos: usize, keyword: &[u8]) -> bool {
    while data.get(pos).is_some_and(|&b| is_white(b)) {
        pos += 1;
    }
    data[pos.min(data.len())..].starts_with(keyword)
}

/// Reads the indirect object defined at `pos` (`num gen obj ... endobj`). `length_of` resolves an
/// indirect `/Length`; stream data is sliced from `owner` without copying.
pub fn indirect(owner: &Owner, pos: usize, length_of: &mut dyn FnMut(Ref) -> Option<i64>) -> Result<Indirect> {
    let data: &[u8] = (**owner).as_ref();
    let mut p = Parser::at(data, pos);
    let id = match (p.lex.next_token(), p.lex.next_token(), p.lex.next_token()) {
        (Some(Token::Int(n)), Some(Token::Int(g)), Some(Token::Keyword(b"obj"))) => {
            let num = u32::try_from(n).map_err(|_| Error::Malformed("object number"))?;
            let generation = u16::try_from(g).map_err(|_| Error::Malformed("generation number"))?;
            Ref::new(num, generation)
        }
        _ => return Err(Error::Malformed("no object definition here")),
    };
    let save = p.lex.pos();
    let mut object = match p.lex.next_token() {
        // `1 0 obj endobj`: an empty definition is null.
        Some(Token::Keyword(b"endobj")) | None => {
            p.lex.set_pos(save);
            Object::Null
        }
        Some(t) => p.value(t, 0)?,
    };
    let mut length_repaired = false;
    if let Object::Dict(dict) = &object {
        let save = p.lex.pos();
        if p.lex.next_token() == Some(Token::Keyword(b"stream")) {
            let start = stream_data_start(data, p.lex.pos());
            let declared = match dict.get(b"Length") {
                Some(Object::Ref(r)) => length_of(*r),
                Some(o) => o.as_int(),
                None => None,
            };
            let fits = |len: i64| {
                let end = (start as u64).checked_add(u64::try_from(len).ok()?)?;
                (end <= data.len() as u64 && keyword_at(data, end as usize, b"endstream")).then_some(end as usize)
            };
            let end = match declared.and_then(fits) {
                Some(end) => end,
                None => {
                    length_repaired = true;
                    // Repair: the data runs to `endstream`, less the end-of-line before it.
                    let mark = find(data, b"endstream", start).or_else(|| find(data, b"endobj", start)).unwrap_or(data.len());
                    let mut end = mark;
                    if end > start && data[end - 1] == b'\n' {
                        end -= 1;
                    }
                    if end > start && data[end - 1] == b'\r' {
                        end -= 1;
                    }
                    end
                }
            };
            let bytes = Bytes::slice_of(owner.clone(), start, end);
            let Object::Dict(dict) = std::mem::take(&mut object) else { unreachable!() };
            object = Object::Stream(Box::new(Stream { dict, data: bytes }));
            p.lex.set_pos(end);
            if p.lex.peek() == Some(Token::Keyword(b"endstream")) {
                p.lex.next_token();
            }
        } else {
            p.lex.set_pos(save);
        }
    }
    let save = p.lex.pos();
    if p.lex.next_token() != Some(Token::Keyword(b"endobj")) {
        p.lex.set_pos(save);
    }
    Ok(Indirect { id, object, end: p.lex.pos(), length_repaired })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::{Name, name};

    fn parse(data: &[u8]) -> Result<Object> {
        Parser::new(data).object()
    }

    fn owner(data: &[u8]) -> Owner {
        Arc::new(data.to_vec())
    }

    #[test]
    fn direct_objects() {
        assert_eq!(parse(b"true").unwrap(), Object::Bool(true));
        assert_eq!(parse(b"null").unwrap(), Object::Null);
        assert_eq!(parse(b"12 0 R").unwrap(), Object::Ref(Ref::new(12, 0)));
        assert_eq!(parse(b"12 0").unwrap(), Object::Int(12));
        assert_eq!(
            parse(b"[1 2 R 3 4 R 5]").unwrap(),
            Object::Array(vec![Object::Ref(Ref::new(1, 2)), Object::Ref(Ref::new(3, 4)), Object::Int(5)])
        );
        assert_eq!(parse(b"-1 0 R").unwrap(), Object::Int(-1));
        let d = parse(b"<</Type/Example/Subtype/DictionaryExample/Version 0.01/IntegerItem 12/StringItem(a string)/Subdictionary<</Item1 0.4/Item2 true/LastItem(not!)/VeryLastItem(OK)>>>>").unwrap();
        let d = d.as_dict().unwrap();
        assert_eq!(d.get_name(b"Type"), Some(&b"Example"[..]));
        assert_eq!(d.get_f64(b"Version"), Some(0.01));
        assert_eq!(d.get_dict(b"Subdictionary").unwrap().get(b"Item2"), Some(&Object::Bool(true)));
        assert!(parse(b"]").is_err() && parse(b"obj").is_err() && parse(b"").is_err());
    }

    #[test]
    fn damaged_structures() {
        // Missing `>>`: the dictionary ends before `endobj`; a key without a value is null.
        let mut p = Parser::new(b"<</A 1/B endobj");
        let d = p.object().unwrap();
        assert_eq!(d.as_dict().unwrap().get(b"B"), Some(&Object::Null));
        assert_eq!(p.lexer().next_token(), Some(Token::Keyword(b"endobj")));
        // Stray values and keywords are dropped.
        let d = parse(b"<</A 1 2 /B foo /C [1 bar 2] /D>>").unwrap();
        let d = d.as_dict().unwrap();
        assert_eq!(d.get(b"B"), Some(&Object::Null));
        assert_eq!(d.get_array(b"C").unwrap(), &[Object::Int(1), Object::Int(2)]);
        assert_eq!(d.get(b"D"), Some(&Object::Null));
        assert_eq!(parse(b"[1 2").unwrap(), Object::Array(vec![Object::Int(1), Object::Int(2)]));
        let deep = [b"[".repeat(MAX_DEPTH + 5), b"]".repeat(MAX_DEPTH + 5)].concat();
        assert_eq!(parse(&deep), Err(Error::Limit("objects nested too deep")));
        let ok = [b"[".repeat(MAX_DEPTH), b"]".repeat(MAX_DEPTH)].concat();
        assert!(parse(&ok).is_ok());
        // The deepest dictionary allowed, with a value read as null: written, it reads back.
        let deepest = [b"[".repeat(MAX_DEPTH), b"<</K foo/L 1>>".to_vec(), b"]".repeat(MAX_DEPTH)].concat();
        let o = parse(&deepest).unwrap();
        let mut written = Vec::new();
        crate::write::push_object(&mut written, &o);
        assert_eq!(parse(&written).unwrap(), o);
    }

    #[test]
    fn indirect_objects_and_streams() {
        let data = owner(b"7 0 obj\n<</Length 5>>\nstream\r\nhello\nendstream\nendobj\n8 0 obj (x) endobj");
        let o = indirect(&data, 0, &mut |_| None).unwrap();
        assert_eq!(o.id, Ref::new(7, 0));
        assert_eq!(&*o.object.as_stream().unwrap().data, b"hello");
        let next = indirect(&data, o.end, &mut |_| None).unwrap();
        assert_eq!(next.object, Object::String(b"x".to_vec()));

        // An indirect length, resolved by the caller.
        let data = owner(b"1 0 obj <</Length 9 0 R>> stream\nabc\nendstream endobj");
        let o = indirect(&data, 0, &mut |r| (r == Ref::new(9, 0)).then_some(3)).unwrap();
        assert_eq!(&*o.object.as_stream().unwrap().data, b"abc");

        // Wrong, missing and unresolvable lengths: the data ends at `endstream`.
        for text in [
            &b"1 0 obj <</Length 99>> stream\nabc\r\nendstream endobj"[..],
            b"1 0 obj <<>> stream\nabc\nendstream",
            b"1 0 obj <</Length 9 0 R>>stream\r\nabc\rendstream",
        ] {
            let o = indirect(&owner(text), 0, &mut |_| None).unwrap();
            assert_eq!(&*o.object.as_stream().unwrap().data, b"abc", "{:?}", String::from_utf8_lossy(text));
        }
        // No `endstream` at all: the data runs to the end.
        let o = indirect(&owner(b"1 0 obj <</Length 99>> stream\nabc"), 0, &mut |_| None).unwrap();
        assert_eq!(&*o.object.as_stream().unwrap().data, b"abc");

        // Empty and missing endobj.
        assert_eq!(indirect(&owner(b"3 0 obj endobj"), 0, &mut |_| None).unwrap().object, Object::Null);
        assert_eq!(indirect(&owner(b"3 1 obj /N"), 0, &mut |_| None).unwrap().object, name(b"N"));
        assert!(indirect(&owner(b"3 obj"), 0, &mut |_| None).is_err());
        assert!(indirect(&owner(b"3 70000 obj 1 endobj"), 0, &mut |_| None).is_err());
        assert_eq!(Name::new(b"N").as_bytes(), b"N");
    }

    #[test]
    fn finding() {
        assert_eq!(find(b"abcabc", b"ca", 0), Some(2));
        assert_eq!(find(b"abcabc", b"bc", 2), Some(4));
        assert_eq!(find(b"abc", b"abcd", 0), None);
        assert_eq!(find(b"abc", b"c", 5), None);
    }
}
