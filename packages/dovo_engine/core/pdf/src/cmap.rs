//! CMaps (ISO 32000-2 sections 9.7.5 and 9.10.3): the codespace ranges that split a string into
//! character codes (9.7.6.2 and 9.7.6.3), the code-to-CID mappings of Type 0 fonts with their
//! notdef mappings, and the code-to-Unicode mappings of ToUnicode CMaps; the predefined CMaps of
//! 9.7.5.2 (Identity, Unicode and the CJK encodings), and the Unicode of the CIDs of the Adobe
//! character collections (9.10.2).
//!
//! Mappings are kept as sorted, non-overlapping spans per code length and found by binary search;
//! a range is never expanded per code. Where definitions overlap the later one wins, and a CMap's
//! own definitions win over those of the CMap it uses. The predefined CJK CMaps and the
//! collections' Unicode are read in place from a generated table (`data/cmaps.bin`, written by
//! tool/pdf/gen_cmaps.py, which describes its layout).
//!
//! The reader never fails on a damaged entry: it skips what doesn't fit and resynchronises on the
//! shape of the next entry, ignoring counts, stray tokens and missing `begincmap` or `end...`.

use std::borrow::Cow;
use std::collections::BTreeMap;

use crate::error::{Error, Result};
use crate::lexer::{Lexer, Token};
use crate::object::Name;

/// The mapping layers, by index into `CMap::spans`.
const CID: usize = 0;
const NOTDEF: usize = 1;
const BF: usize = 2;

/// A CMap.
#[derive(Clone, Debug, Default)]
pub struct CMap {
    /// Sorted by code length, shortest first.
    codespace: Vec<Codespace>,
    /// Per layer and code length (1 to 4 bytes), sorted by `lo`.
    spans: [[Vec<Span>; 4]; 3],
    /// The Unicode text of bf mappings, indexed by their spans' `value`.
    texts: Vec<Box<str>>,
    /// The encoding of a predefined Unicode CMap.
    form: Option<Form>,
    /// A predefined CJK CMap of the table whose mappings lie under this CMap's own.
    table: Option<usize>,
    vertical: bool,
}

/// A codespace range: each byte of a code lies between the bytes of `low` and `high` at the same
/// position (section 9.7.6.2).
#[derive(Clone, Copy, Debug)]
struct Codespace {
    len: usize,
    low: [u8; 4],
    high: [u8; 4],
}

/// Codes `lo..=hi`. For a CID span the code `c` maps to `value + c - origin`; for a notdef span
/// every code maps to `value`; for a bf span to `texts[value]` with its last character advanced
/// by `c - origin`. `origin` stays put when a span is split.
#[derive(Clone, Copy, Debug)]
struct Span {
    lo: u32,
    hi: u32,
    origin: u32,
    value: u32,
}

/// A codespace range's low and high codes.
type Bounds<'a> = (&'a [u8], &'a [u8]);

/// The Unicode encodings of the predefined Uni* CMaps.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Form {
    Ucs2,
    Utf16,
    Utf8,
    Utf32,
}

impl CMap {
    /// Parses a CMap file. `use_cmap` resolves a `usecmap` name (the caller looks up predefined
    /// ones or an embedded /UseCMap stream); the result's mappings come after the used CMap's
    /// (later definitions win). Fails only when the data defines nothing at all.
    pub fn parse(data: &[u8], use_cmap: &mut dyn FnMut(&[u8]) -> Option<CMap>) -> Result<CMap> {
        let mut file = File::default();
        let mut lx = Lexer::new(data);
        let mut last_name: Option<Name> = None;
        while let Some(t) = lx.next_token() {
            let mut name = None;
            match t {
                Token::Name(n) if n.as_bytes() == b"WMode" => {
                    if let Some(Token::Int(v)) = lx.peek() {
                        lx.next_token();
                        file.vertical = Some(v == 1);
                    }
                }
                Token::Name(n) => name = Some(n),
                Token::Keyword(b"usecmap") => {
                    if let Some(used) = last_name.take().and_then(|n| use_cmap(n.as_bytes())) {
                        file.base = Some(used);
                    }
                }
                Token::Keyword(k) => {
                    if let Some(block) = Block::begun_by(k) {
                        file.read_block(&mut lx, block);
                    }
                }
                _ => {}
            }
            last_name = name;
        }
        file.finish()
    }

    /// The predefined CMaps this engine knows by name: Identity-H and Identity-V; the CJK ones of
    /// section 9.7.5.2 (90ms-RKSJ-H, EUC-V, GBK-EUC-H, B5pc-H, KSC-EUC-H and so on, see
    /// `PREDEFINED`), which map codes to CIDs; and the Unicode ones (Uni*-UCS2, -UTF16, -UTF8 and
    /// -UTF32, with -H or -V, and -HW-H or -HW-V) whose codes are Unicode. Their CIDs aren't kept,
    /// so `cid()` is None for the Unicode ones.
    pub fn predefined(name: &[u8]) -> Option<CMap> {
        match name {
            b"Identity-H" => return Some(CMap::identity(false)),
            b"Identity-V" => return Some(CMap::identity(true)),
            _ => {}
        }
        if let Some(i) = table::find_cmap(name) {
            let codespace = table::codespace(i)?;
            return Some(CMap { codespace, table: Some(i), vertical: table::vertical(i)?, ..CMap::default() });
        }
        let parts: Vec<&[u8]> = name.split(|&b| b == b'-').collect();
        let (vertical, form) = match parts.as_slice() {
            [family, form, rest @ ..] if family.starts_with(b"Uni") => {
                let vertical = match rest {
                    [b"H"] | [b"HW", b"H"] => false,
                    [b"V"] | [b"HW", b"V"] => true,
                    _ => return None,
                };
                (vertical, *form)
            }
            _ => return None,
        };
        let (form, ranges): (Form, &[Bounds]) = match form {
            b"UCS2" => (Form::Ucs2, &[(&[0, 0], &[0xFF, 0xFF])]),
            b"UTF16" => {
                (Form::Utf16, &[(&[0, 0], &[0xD7, 0xFF]), (&[0xE0, 0], &[0xFF, 0xFF]), (&[0xD8, 0, 0xDC, 0], &[0xDB, 0xFF, 0xDF, 0xFF])])
            }
            b"UTF8" => (
                Form::Utf8,
                &[
                    (&[0], &[0x7F]),
                    (&[0xC0, 0x80], &[0xDF, 0xBF]),
                    (&[0xE0, 0x80, 0x80], &[0xEF, 0xBF, 0xBF]),
                    (&[0xF0, 0x80, 0x80, 0x80], &[0xF7, 0xBF, 0xBF, 0xBF]),
                ],
            ),
            b"UTF32" => (Form::Utf32, &[(&[0, 0, 0, 0], &[0, 0x10, 0xFF, 0xFF])]),
            _ => return None,
        };
        let mut codespace: Vec<Codespace> = ranges.iter().filter_map(|(lo, hi)| Codespace::new(lo, hi)).collect();
        codespace.sort_by_key(|r| r.len);
        Some(CMap { codespace, form: Some(form), vertical, ..CMap::default() })
    }

    /// Identity-H or Identity-V: two-byte codes, CID = code.
    pub fn identity(vertical: bool) -> CMap {
        let mut cm = CMap { vertical, ..CMap::default() };
        cm.codespace.push(Codespace { len: 2, low: [0; 4], high: [0xFF, 0xFF, 0, 0] });
        cm.spans[CID][1].push(Span { lo: 0, hi: 0xFFFF, origin: 0, value: 0 });
        cm
    }

    /// Whether the CMap writes vertically (/WMode 1).
    pub fn vertical(&self) -> bool {
        self.vertical
    }

    /// The code at the start of `bytes` and its length in bytes (1 to 4), by the codespace ranges
    /// (section 9.7.6.2): one-byte ranges are tried first, then two-byte ones, and so on. With no
    /// match (9.7.6.3) the length is that of the range with the longest partial match, the shorter
    /// range on a tie, or of the shortest range when no first byte matches; a code cut off by the
    /// end of `bytes` is as long as what is left. A CMap without codespace ranges reads one-byte
    /// codes. `bytes` is non-empty.
    pub fn next_code(&self, bytes: &[u8]) -> (u32, usize) {
        let mut best: Option<(usize, usize)> = None; // (matched bytes, range length)
        for r in &self.codespace {
            let matched = r.matched(bytes);
            if matched == r.len {
                return (code_value(&bytes[..r.len]), r.len);
            }
            if best.is_none_or(|(m, _)| matched > m) {
                best = Some((matched, r.len));
            }
        }
        let len = best.map_or(1, |(_, len)| len).min(bytes.len());
        (code_value(&bytes[..len]), len)
    }

    /// The CID for a code of `len` bytes: its CID mapping, else its notdef mapping; None when
    /// nothing maps it (the caller then uses CID 0). A predefined CMap's mappings come after the
    /// CMap's own ones of the same kind.
    pub fn cid(&self, code: u32, len: usize) -> Option<u32> {
        let i = len.checked_sub(1).filter(|&i| i < 4)?;
        if let Some(s) = find(&self.spans[CID][i], code) {
            return s.value.checked_add(code - s.origin);
        }
        if let Some(cid) = self.table.and_then(|t| table::cid(t, code, len)) {
            return Some(cid);
        }
        if let Some(s) = find(&self.spans[NOTDEF][i], code) {
            return Some(s.value);
        }
        self.table.and_then(|t| table::notdef(t, code, len))
    }

    /// The Unicode text for a code (bfchar and bfrange of a ToUnicode CMap, or a predefined
    /// Unicode CMap): the mapping of exactly (code, len) first, then the same code value at any
    /// other length, as ToUnicode CMaps in the field often disagree with the font's code length.
    /// Borrowed for single mappings, owned for codes inside a bfrange or a predefined CMap.
    pub fn unicode(&self, code: u32, len: usize) -> Option<Cow<'_, str>> {
        if let Some(t) = self.bf_text(code, len) {
            return Some(t);
        }
        if let Some(form) = self.form {
            return Some(Cow::Owned(form.decode(code, len)));
        }
        (1..=4).filter(|&l| l != len).find_map(|l| self.bf_text(code, l))
    }

    /// Whether `unicode()` can answer for any code.
    pub fn has_unicode(&self) -> bool {
        self.form.is_some() || self.spans[BF].iter().any(|s| !s.is_empty())
    }

    fn bf_text(&self, code: u32, len: usize) -> Option<Cow<'_, str>> {
        let i = len.checked_sub(1).filter(|&i| i < 4)?;
        let s = find(&self.spans[BF][i], code)?;
        let base = self.texts.get(s.value as usize)?;
        Some(advance(base, code - s.origin))
    }
}

impl Codespace {
    fn new(low: &[u8], high: &[u8]) -> Option<Codespace> {
        if low.len() != high.len() || !(1..=4).contains(&low.len()) || low.iter().zip(high).any(|(l, h)| l > h) {
            return None;
        }
        let mut r = Codespace { len: low.len(), low: [0; 4], high: [0; 4] };
        r.low[..low.len()].copy_from_slice(low);
        r.high[..high.len()].copy_from_slice(high);
        Some(r)
    }

    /// How many leading bytes of `bytes` lie in the range, up to its length.
    fn matched(&self, bytes: &[u8]) -> usize {
        bytes.iter().take(self.len).enumerate().take_while(|&(i, &b)| self.low[i] <= b && b <= self.high[i]).count()
    }
}

impl Form {
    /// The text of a code; U+FFFD when it isn't a character.
    fn decode(self, code: u32, len: usize) -> String {
        let c = match self {
            Form::Ucs2 | Form::Utf32 => char::from_u32(code),
            Form::Utf16 if len == 4 => {
                char::decode_utf16([(code >> 16) as u16, code as u16]).next().and_then(|c| c.ok()).filter(|_| code >> 16 >= 0xD800)
            }
            Form::Utf16 => char::from_u32(code),
            Form::Utf8 => {
                let bytes = code.to_be_bytes();
                let s = std::str::from_utf8(&bytes[4 - len.clamp(1, 4)..]).ok();
                s.and_then(|s| {
                    let mut chars = s.chars();
                    chars.next().filter(|_| chars.next().is_none())
                })
            }
        };
        c.unwrap_or('\u{FFFD}').to_string()
    }
}

/// The span holding `code`.
fn find(spans: &[Span], code: u32) -> Option<&Span> {
    let i = spans.partition_point(|s| s.lo <= code).checked_sub(1)?;
    spans.get(i).filter(|s| code <= s.hi)
}

/// `base` with its last character advanced by `by` (a bfrange's string destination). Advancing
/// the character rather than its last UTF-16 unit carries across surrogate pairs; a result that
/// isn't a character is U+FFFD.
fn advance(base: &str, by: u32) -> Cow<'_, str> {
    let mut chars = base.chars();
    match chars.next_back() {
        Some(last) if by != 0 && last != '\u{FFFD}' => {
            let c = (last as u32).checked_add(by).and_then(char::from_u32).unwrap_or('\u{FFFD}');
            let mut s = String::with_capacity(base.len() + 4);
            s.push_str(chars.as_str());
            s.push(c);
            Cow::Owned(s)
        }
        _ => Cow::Borrowed(base),
    }
}

/// A code's value, big-endian.
fn code_value(bytes: &[u8]) -> u32 {
    bytes.iter().fold(0u32, |v, &b| v << 8 | b as u32)
}

/// A source code: its value and length, for 1 to 4 bytes.
fn code_of(bytes: &[u8]) -> Option<(u32, usize)> {
    (1..=4).contains(&bytes.len()).then(|| (code_value(bytes), bytes.len()))
}

/// A source range: low and high values and their length, both codes the same length.
fn range_of(lo: &[u8], hi: &[u8]) -> Option<(u32, u32, usize)> {
    let (lo, len) = code_of(lo)?;
    let (hi, hi_len) = code_of(hi)?;
    (len == hi_len && lo <= hi).then_some((lo, hi, len))
}

/// A destination string, UTF-16BE (section 9.10.3). An odd leading byte is a unit of its own (a
/// one-byte destination is a Latin-1 character), a leading byte order mark is dropped, and
/// invalid sequences become U+FFFD.
fn utf16(bytes: &[u8]) -> Box<str> {
    let (head, rest) = bytes.split_at(bytes.len() % 2);
    let units = head.iter().map(|&b| b as u16).chain(rest.as_chunks::<2>().0.iter().map(|&p| u16::from_be_bytes(p)));
    let s: String = char::decode_utf16(units).map(|c| c.unwrap_or('\u{FFFD}')).collect();
    match s.strip_prefix('\u{FEFF}') {
        Some(rest) if !rest.is_empty() => rest.into(),
        _ => s.into_boxed_str(),
    }
}

/// A block of entries between `begin...` and `end...`.
#[derive(Clone, Copy, PartialEq)]
enum Block {
    Codespace,
    CidChar,
    CidRange,
    NotdefChar,
    NotdefRange,
    BfChar,
    BfRange,
}

impl Block {
    fn begun_by(k: &[u8]) -> Option<Block> {
        Some(match k {
            b"begincodespacerange" => Block::Codespace,
            b"begincidchar" => Block::CidChar,
            b"begincidrange" => Block::CidRange,
            b"beginnotdefchar" => Block::NotdefChar,
            b"beginnotdefrange" => Block::NotdefRange,
            b"beginbfchar" => Block::BfChar,
            b"beginbfrange" => Block::BfRange,
            _ => return None,
        })
    }

    fn end(self) -> &'static [u8] {
        match self {
            Block::Codespace => b"endcodespacerange",
            Block::CidChar => b"endcidchar",
            Block::CidRange => b"endcidrange",
            Block::NotdefChar => b"endnotdefchar",
            Block::NotdefRange => b"endnotdefrange",
            Block::BfChar => b"endbfchar",
            Block::BfRange => b"endbfrange",
        }
    }

    /// Operands per entry.
    fn arity(self) -> usize {
        match self {
            Block::Codespace | Block::CidChar | Block::NotdefChar | Block::BfChar => 2,
            Block::CidRange | Block::NotdefRange | Block::BfRange => 3,
        }
    }

    /// Whether `op` can be operand `i` of an entry.
    fn fits(self, i: usize, op: &Op) -> bool {
        matches!(
            (self, i, op),
            (_, 0, Op::Str(_))
                | (Block::Codespace | Block::CidRange | Block::NotdefRange | Block::BfRange, 1, Op::Str(_))
                | (Block::CidChar | Block::NotdefChar, 1, Op::Int(_))
                | (Block::CidRange | Block::NotdefRange, 2, Op::Int(_))
                | (Block::BfChar, 1, Op::Str(_) | Op::Name)
                | (Block::BfRange, 2, Op::Str(_) | Op::Array(_))
        )
    }
}

/// An entry's operand. Name destinations (glyph names in bfchar) carry no Unicode and are only
/// kept to keep entries aligned.
enum Op {
    Str(Vec<u8>),
    Int(i64),
    Name,
    /// A bfrange's destinations; None for an element that isn't a string.
    Array(Vec<Option<Vec<u8>>>),
}

/// What a file defines, before it is laid over the CMap it uses.
#[derive(Default)]
struct File {
    base: Option<CMap>,
    codespace: Vec<Codespace>,
    /// (layer, code length, span), in file order; bf values index `texts`.
    entries: Vec<(usize, usize, Span)>,
    texts: Vec<Box<str>>,
    vertical: Option<bool>,
}

impl File {
    /// Reads a block's entries up to its `end...`. Entries are told apart by the kinds of their
    /// operands: an operand that can't start or continue an entry drops the oldest pending one.
    /// Another `begin...` or `end...` keyword ends the block and is left for the caller; other
    /// stray tokens are skipped.
    fn read_block(&mut self, lx: &mut Lexer, block: Block) {
        let mut ops: Vec<Op> = Vec::with_capacity(3);
        loop {
            let save = lx.pos();
            let Some(t) = lx.next_token() else { return };
            let op = match t {
                Token::String(s) => Op::Str(s),
                Token::Int(v) => Op::Int(v),
                Token::Name(_) => Op::Name,
                Token::ArrayStart => Op::Array(read_array(lx)),
                Token::Keyword(k) if k == block.end() => return,
                Token::Keyword(k) if k.starts_with(b"begin") || k.starts_with(b"end") => {
                    lx.set_pos(save);
                    return;
                }
                _ => continue,
            };
            ops.push(op);
            while !ops.iter().enumerate().all(|(i, op)| block.fits(i, op)) {
                ops.remove(0);
            }
            if ops.len() == block.arity() {
                self.entry(block, &ops);
                ops.clear();
            }
        }
    }

    fn entry(&mut self, block: Block, ops: &[Op]) {
        use Op::{Array, Int, Str};
        match (block, ops) {
            (Block::Codespace, [Str(lo), Str(hi)]) => self.codespace.extend(Codespace::new(lo, hi)),
            (Block::CidChar | Block::NotdefChar, [Str(src), Int(cid)]) => {
                let layer = if block == Block::CidChar { CID } else { NOTDEF };
                if let (Some((code, len)), Ok(cid)) = (code_of(src), u32::try_from(*cid)) {
                    self.entries.push((layer, len, Span { lo: code, hi: code, origin: code, value: cid }));
                }
            }
            (Block::CidRange | Block::NotdefRange, [Str(lo), Str(hi), Int(cid)]) => {
                let layer = if block == Block::CidRange { CID } else { NOTDEF };
                if let (Some((lo, hi, len)), Ok(cid)) = (range_of(lo, hi), u32::try_from(*cid)) {
                    self.entries.push((layer, len, Span { lo, hi, origin: lo, value: cid }));
                }
            }
            (Block::BfChar, [Str(src), Str(dst)]) => {
                if let Some((code, len)) = code_of(src) {
                    let value = self.text(dst);
                    self.entries.push((BF, len, Span { lo: code, hi: code, origin: code, value }));
                }
            }
            (Block::BfRange, [Str(lo), Str(hi), Str(dst)]) => {
                if let Some((lo, hi, len)) = range_of(lo, hi) {
                    let value = self.text(dst);
                    self.entries.push((BF, len, Span { lo, hi, origin: lo, value }));
                }
            }
            (Block::BfRange, [Str(lo), Str(hi), Array(dsts)]) => {
                if let Some((lo, hi, len)) = range_of(lo, hi) {
                    for (code, dst) in (lo..=hi).zip(dsts) {
                        if let Some(dst) = dst {
                            let value = self.text(dst);
                            self.entries.push((BF, len, Span { lo: code, hi: code, origin: code, value }));
                        }
                    }
                }
            }
            _ => {}
        }
    }

    /// Stores a destination string; its index.
    fn text(&mut self, dst: &[u8]) -> u32 {
        self.texts.push(utf16(dst));
        self.texts.len() as u32 - 1
    }

    /// The used CMap with this file's definitions laid over it.
    fn finish(self) -> Result<CMap> {
        if self.base.is_none() && self.codespace.is_empty() && self.entries.is_empty() && self.vertical.is_none() {
            return Err(Error::Malformed("CMap without codespace ranges or mappings"));
        }
        let mut cm = self.base.unwrap_or_default();
        let text_base = cm.texts.len() as u32;
        cm.texts.extend(self.texts);
        cm.codespace.extend(self.codespace);
        cm.codespace.sort_by_key(|r| r.len);
        if let Some(v) = self.vertical {
            cm.vertical = v;
        }
        let mut maps: [[BTreeMap<u32, Span>; 4]; 3] = Default::default();
        for (layer, spans) in cm.spans.iter_mut().enumerate() {
            for (i, spans) in spans.iter_mut().enumerate() {
                maps[layer][i] = spans.drain(..).map(|s| (s.lo, s)).collect();
            }
        }
        for (layer, len, mut span) in self.entries {
            if layer == BF {
                span.value += text_base;
            }
            paint(&mut maps[layer][len - 1], span);
        }
        for (layer, maps) in maps.into_iter().enumerate() {
            for (i, map) in maps.into_iter().enumerate() {
                cm.spans[layer][i] = map.into_values().collect();
            }
        }
        Ok(cm)
    }
}

/// A bfrange's destination array, after its `[`. A keyword ends it and is left for the caller.
fn read_array(lx: &mut Lexer) -> Vec<Option<Vec<u8>>> {
    let mut out = Vec::new();
    loop {
        let save = lx.pos();
        match lx.next_token() {
            None | Some(Token::ArrayEnd) => return out,
            Some(Token::String(s)) => out.push(Some(s)),
            Some(Token::Keyword(_)) => {
                lx.set_pos(save);
                return out;
            }
            Some(_) => out.push(None),
        }
    }
}

/// Lays `s` over the disjoint spans of `map`, cutting back or splitting the ones it covers.
fn paint(map: &mut BTreeMap<u32, Span>, s: Span) {
    if let Some((&k, &prev)) = map.range(..s.lo).next_back()
        && prev.hi >= s.lo
    {
        map.insert(k, Span { hi: s.lo - 1, ..prev });
        if prev.hi > s.hi {
            map.insert(s.hi + 1, Span { lo: s.hi + 1, ..prev });
        }
    }
    while let Some((&k, _)) = map.range(s.lo..=s.hi).next() {
        if let Some(e) = map.remove(&k)
            && e.hi > s.hi
        {
            map.insert(s.hi + 1, Span { lo: s.hi + 1, ..e });
        }
    }
    map.insert(s.lo, s);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(data: &[u8]) -> CMap {
        CMap::parse(data, &mut |_| None).unwrap()
    }

    fn text(cm: &CMap, code: u32, len: usize) -> Option<String> {
        cm.unicode(code, len).map(|t| t.into_owned())
    }

    /// Splits a string into codes.
    fn codes(cm: &CMap, mut bytes: &[u8]) -> Vec<(u32, usize)> {
        let mut out = Vec::new();
        while !bytes.is_empty() {
            let (code, len) = cm.next_code(bytes);
            assert!((1..=4).contains(&len) && len <= bytes.len());
            out.push((code, len));
            bytes = &bytes[len..];
        }
        out
    }

    #[test]
    fn identity() {
        for vertical in [false, true] {
            let cm = CMap::identity(vertical);
            assert_eq!(cm.vertical(), vertical);
            assert_eq!(codes(&cm, &[0x12, 0x34, 0xFF, 0xFF, 0x56]), [(0x1234, 2), (0xFFFF, 2), (0x56, 1)]);
            assert_eq!(cm.cid(0x1234, 2), Some(0x1234));
            assert_eq!(cm.cid(0x12, 1), None);
            assert_eq!(cm.cid(0x12, 0), None);
            assert_eq!(cm.cid(0x12, 9), None);
            assert!(!cm.has_unicode() && cm.unicode(0x41, 2).is_none());
        }
        assert!(!CMap::predefined(b"Identity-H").unwrap().vertical());
        assert!(CMap::predefined(b"Identity-V").unwrap().vertical());
    }

    /// The mixed one- and two-byte codespace of section 9.7.6.2 (a Shift-JIS layout), and the
    /// partial matches of 9.7.6.3.
    #[test]
    fn mixed_codespace() {
        let cm = parse(
            b"4 begincodespacerange\n<00> <80>\n<8140> <9FFC>\n<A0> <DF>\n<E040> <FBFC>\nendcodespacerange\n\
              1 begincidrange <8140> <817E> 633 endcidrange\n2 begincidchar <41> 34 <A1> 327 endcidchar",
        );
        assert_eq!(codes(&cm, b"A\x81\x40\xA1\xE0\x40\x80"), [(0x41, 1), (0x8140, 2), (0xA1, 1), (0xE040, 2), (0x80, 1)]);
        assert_eq!(cm.cid(0x41, 1), Some(34));
        assert_eq!(cm.cid(0x8140, 2), Some(633));
        assert_eq!(cm.cid(0x817E, 2), Some(633 + 0x3E));
        assert_eq!(cm.cid(0x817F, 2), None);
        assert_eq!(cm.cid(0xA1, 1), Some(327));
        // The first byte matches a two-byte range but the second doesn't: two bytes.
        assert_eq!(cm.next_code(b"\x81\x20A"), (0x8120, 2));
        // No range starts with 0xFD: the shortest range's length.
        assert_eq!(cm.next_code(b"\xFD\x41"), (0xFD, 1));
        // A two-byte code cut off at the end.
        assert_eq!(cm.next_code(b"\x81"), (0x81, 1));
        // A longer partial match beats a shorter one; a tie goes to the shorter range.
        let cm = parse(b"begincodespacerange <A0> <A0> <A1A1A1> <A1A1A1> <A1A2> <A1A2> <B0B0> <B0B0> <B0B0B0> <B0B0B0> endcodespacerange");
        assert_eq!(cm.next_code(b"\xA1\xA1\x00\x00"), (0xA1A100, 3));
        assert_eq!(cm.next_code(b"\xA1\x00\x00\x00"), (0xA100, 2));
        assert_eq!(cm.next_code(b"\xB0\x00\x00\x00"), (0xB000, 2));
        assert_eq!(cm.next_code(b"\xC0\x00\x00\x00"), (0xC0, 1));
        // Without codespace ranges codes are one byte.
        let cm = parse(b"beginbfchar <0041> <0061> endbfchar");
        assert_eq!(codes(&cm, b"\x00\x41"), [(0, 1), (0x41, 1)]);
    }

    /// The ToUnicode example of section 9.10.3: ranges, a destination array with ligatures and a
    /// surrogate pair.
    #[test]
    fn to_unicode() {
        let cm = parse(
            b"/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n\
              /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n\
              /CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n\
              1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n\
              2 beginbfrange\n<0000> <005E> <0020>\n<005F> <0061> [<00660066> <00660069> <00660066006C>]\nendbfrange\n\
              1 beginbfchar\n<3A51> <D840DC3E>\nendbfchar\n\
              endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n",
        );
        assert!(cm.has_unicode() && !cm.vertical());
        assert_eq!(text(&cm, 0, 2).as_deref(), Some(" "));
        assert_eq!(text(&cm, 0x21, 2).as_deref(), Some("A"));
        assert_eq!(text(&cm, 0x5E, 2).as_deref(), Some("~"));
        assert_eq!(text(&cm, 0x5F, 2).as_deref(), Some("ff"));
        assert_eq!(text(&cm, 0x60, 2).as_deref(), Some("fi"));
        assert_eq!(text(&cm, 0x61, 2).as_deref(), Some("ffl"));
        assert_eq!(text(&cm, 0x3A51, 2).as_deref(), Some("\u{2003E}"));
        assert_eq!(text(&cm, 0x62, 2), None);
        assert!(matches!(cm.unicode(0x60, 2), Some(Cow::Borrowed(_))));
        assert_eq!(cm.cid(0x21, 2), None);
        // A one-byte font code finds the two-byte mapping of the same value.
        assert_eq!(text(&cm, 0x21, 1).as_deref(), Some("A"));
        assert_eq!(text(&cm, 0x21, 4).as_deref(), Some("A"));
    }

    /// Destination strings: carries, surrogates, invalid units, odd lengths and byte order marks.
    #[test]
    fn destinations() {
        let cm = parse(
            b"begincodespacerange <00> <FF> endcodespacerange\n\
              beginbfrange <01> <03> <00FF> <10> <12> <D83DDE00> <20> <21> <FFFF> <30> <32> <D7FF> <40> <41> <00410042>\n\
              <50> <51> <DC00> <60> <62> [<0061> 5 /x <0063>] <70> <71> [<0078>] <78> <79> <> endbfrange\n\
              beginbfchar <80> <D800> <81> <41> <82> <FEFF0041> <83> <FEFF> <84> <00> <85> /space endbfchar",
        );
        let t = |code| text(&cm, code, 1);
        assert_eq!([t(1), t(2), t(3)], [Some("\u{FF}".into()), Some("\u{100}".into()), Some("\u{101}".into())]);
        assert_eq!([t(0x10), t(0x12)], [Some("\u{1F600}".into()), Some("\u{1F602}".into())]);
        assert_eq!(t(0x21).as_deref(), Some("\u{10000}"));
        // Into the surrogate block, and from a lone surrogate: U+FFFD.
        assert_eq!([t(0x30), t(0x31)], [Some("\u{D7FF}".into()), Some("\u{FFFD}".into())]);
        assert_eq!([t(0x50), t(0x51)], [Some("\u{FFFD}".into()), Some("\u{FFFD}".into())]);
        // The last character of a longer string advances.
        assert_eq!(t(0x41).as_deref(), Some("AC"));
        // An array maps code by code; non-strings and missing elements map nothing.
        assert_eq!([t(0x60), t(0x61), t(0x62)], [Some("a".into()), None, None]);
        assert_eq!([t(0x70), t(0x71)], [Some("x".into()), None]);
        assert_eq!([t(0x78), t(0x79)], [Some(String::new()), Some(String::new())]);
        assert_eq!(t(0x80).as_deref(), Some("\u{FFFD}"));
        assert_eq!(t(0x81).as_deref(), Some("A"));
        assert_eq!(t(0x82).as_deref(), Some("A"));
        assert_eq!(t(0x83).as_deref(), Some("\u{FEFF}"));
        assert_eq!(t(0x84).as_deref(), Some("\0"));
        assert_eq!(t(0x85), None);
    }

    /// Later definitions win, a range is split around a later single code, and a huge range
    /// stays one span.
    #[test]
    fn overlaps_and_big_ranges() {
        let cm = parse(
            b"begincodespacerange <0000> <FFFF> endcodespacerange\n\
              begincidrange <0000> <FFFF> 0 <0100> <01FF> 1000 endcidrange\n\
              begincidchar <0150> 7 endcidchar begincidrange <00F0> <0110> 50000 endcidrange",
        );
        assert_eq!(cm.cid(0x00EF, 2), Some(0xEF));
        assert_eq!(cm.cid(0x00F0, 2), Some(50000));
        assert_eq!(cm.cid(0x0110, 2), Some(50000 + 0x20));
        assert_eq!(cm.cid(0x0111, 2), Some(1000 + 0x11));
        assert_eq!(cm.cid(0x014F, 2), Some(1000 + 0x4F));
        assert_eq!(cm.cid(0x0150, 2), Some(7));
        assert_eq!(cm.cid(0x0151, 2), Some(1000 + 0x51));
        assert_eq!(cm.cid(0x0200, 2), Some(0x200));
        assert_eq!(cm.cid(0xFFFF, 2), Some(0xFFFF));
        assert_eq!(cm.spans[CID][1].len(), 6);

        let cm = parse(
            b"begincodespacerange <00000000> <FFFFFFFF> endcodespacerange\n\
              beginbfrange <00000000> <FFFFFFFF> <0041> endbfrange begincidrange <00000000> <FFFFFFFF> 4294967295 endcidrange",
        );
        assert_eq!(cm.spans[BF][3].len(), 1);
        assert_eq!(text(&cm, 1, 4).as_deref(), Some("B"));
        assert_eq!(text(&cm, 0xFFFF_FFFF, 4).as_deref(), Some("\u{FFFD}"));
        assert_eq!(cm.cid(0, 4), Some(u32::MAX));
        assert_eq!(cm.cid(1, 4), None);
        assert_eq!(cm.next_code(b"\xFF\xFF\xFF\xFF"), (0xFFFF_FFFF, 4));
    }

    #[test]
    fn notdef() {
        let cm = parse(
            b"begincodespacerange <00> <FF> endcodespacerange\n\
              1 beginnotdefrange <00> <1F> 1 endnotdefrange 1 beginnotdefchar <80> 2 endnotdefchar\n\
              begincidrange <10> <7F> 100 endcidrange",
        );
        assert_eq!(cm.cid(0x05, 1), Some(1));
        assert_eq!(cm.cid(0x0F, 1), Some(1));
        assert_eq!(cm.cid(0x10, 1), Some(100));
        assert_eq!(cm.cid(0x80, 1), Some(2));
        assert_eq!(cm.cid(0x81, 1), None);
    }

    #[test]
    fn use_cmap() {
        let mut asked = Vec::new();
        let mut resolve = |name: &[u8]| {
            asked.push(name.to_vec());
            match name {
                b"Base-H" => CMap::parse(
                    b"/CMapName /Base-H def /WMode 0 def begincodespacerange <00> <7F> <8000> <FFFF> endcodespacerange\n\
                      begincidrange <20> <7E> 1 <8000> <80FF> 500 endcidrange beginbfchar <41> <0041> endbfchar",
                    &mut |_| None,
                )
                .ok(),
                _ => CMap::predefined(name),
            }
        };
        let cm = CMap::parse(
            b"/CMapName /Base-V def /WMode 1 def /Base-H usecmap\n\
              begincidchar <41> 9000 <8010> 9001 endcidchar beginbfchar <41> <0042> endbfchar",
            &mut resolve,
        )
        .unwrap();
        assert!(cm.vertical());
        assert_eq!(codes(&cm, b"A\x80\x10"), [(0x41, 1), (0x8010, 2)]);
        assert_eq!(cm.cid(0x40, 1), Some(0x40 - 0x20 + 1));
        assert_eq!(cm.cid(0x41, 1), Some(9000));
        assert_eq!(cm.cid(0x42, 1), Some(0x42 - 0x20 + 1));
        assert_eq!(cm.cid(0x800F, 2), Some(515));
        assert_eq!(cm.cid(0x8010, 2), Some(9001));
        assert_eq!(text(&cm, 0x41, 1).as_deref(), Some("B"));

        // The used CMap stays under the file's own definitions wherever usecmap appears, and its
        // writing mode stays when the file sets none.
        let cm = CMap::parse(b"begincidchar <41> 9000 endcidchar /Base-H usecmap /Nowhere usecmap", &mut resolve).unwrap();
        assert!(!cm.vertical());
        assert_eq!(cm.cid(0x41, 1), Some(9000));
        assert_eq!(cm.cid(0x42, 1), Some(0x23));

        // A predefined Unicode CMap used by an embedded one.
        let cm = CMap::parse(b"/UniJIS-UCS2-H usecmap begincidchar <3042> 842 endcidchar", &mut resolve).unwrap();
        assert_eq!(cm.cid(0x3042, 2), Some(842));
        assert_eq!(text(&cm, 0x3042, 2).as_deref(), Some("\u{3042}"));
        assert_eq!(asked, [b"Base-H".to_vec(), b"Base-H".to_vec(), b"Nowhere".to_vec(), b"UniJIS-UCS2-H".to_vec()]);
    }

    #[test]
    fn predefined_unicode() {
        for name in [&b"UniJIS-UCS2-H"[..], b"UniGB-UCS2-V", b"UniJIS-UCS2-HW-H", b"UniJISPro-UCS2-HW-V"] {
            let cm = CMap::predefined(name).unwrap();
            assert_eq!(cm.vertical(), name.ends_with(b"V"));
            assert_eq!(codes(&cm, b"\x30\x42\x00\x41"), [(0x3042, 2), (0x41, 2)]);
            assert_eq!(text(&cm, 0x3042, 2).as_deref(), Some("\u{3042}"));
            assert_eq!(cm.cid(0x3042, 2), None);
            assert!(cm.has_unicode());
        }
        let cm = CMap::predefined(b"UniCNS-UTF16-H").unwrap();
        assert_eq!(codes(&cm, b"\x4E\x2D\xD8\x40\xDC\x3E\xE0\x00"), [(0x4E2D, 2), (0xD840_DC3E, 4), (0xE000, 2)]);
        assert_eq!(text(&cm, 0xD840_DC3E, 4).as_deref(), Some("\u{2003E}"));
        assert_eq!(text(&cm, 0x4E2D, 2).as_deref(), Some("\u{4E2D}"));
        assert_eq!(text(&cm, 0xD840, 2).as_deref(), Some("\u{FFFD}"));
        assert_eq!(text(&cm, 0xDC3E_D840, 4).as_deref(), Some("\u{FFFD}"));
        assert_eq!(text(&cm, 0x0041_0042, 4).as_deref(), Some("\u{FFFD}"));
        // A high surrogate without its low one: the four-byte range's partial match takes four bytes.
        assert_eq!(cm.next_code(b"\xD8\x40\x00\x41"), (0xD840_0041, 4));
        assert_eq!(cm.next_code(b"\xD8\x40"), (0xD840, 2));

        let cm = CMap::predefined(b"UniKS-UTF8-V").unwrap();
        assert!(cm.vertical());
        let s = "A\u{E9}\u{D55C}\u{1F600}";
        let got: String = codes(&cm, s.as_bytes()).iter().map(|&(c, l)| text(&cm, c, l).unwrap()).collect();
        assert_eq!(got, s);
        assert_eq!(text(&cm, 0xC0, 1).as_deref(), Some("\u{FFFD}"));

        let cm = CMap::predefined(b"UniJIS2004-UTF32-H").unwrap();
        assert_eq!(codes(&cm, b"\x00\x02\x00\x3E\x00\x00\x00\x41"), [(0x2003E, 4), (0x41, 4)]);
        assert_eq!(text(&cm, 0x2003E, 4).as_deref(), Some("\u{2003E}"));
        assert_eq!(text(&cm, 0x110000, 4).as_deref(), Some("\u{FFFD}"));
        assert_eq!(cm.next_code(b"\x00\x11\x00\x00"), (0x0011_0000, 4));

        for name in [&b"90ms-RKSJ-H"[..], b"Uni-H", b"UniJIS-UCS2", b"UniJIS-UCS4-H", b"UniJIS-UCS2-X", b"UniJIS-UCS2-HW", b"Identity", b""]
        {
            assert!(CMap::predefined(name).is_none(), "{}", String::from_utf8_lossy(name));
        }
    }

    /// Missing `begincmap` and `end...` keywords, wrong counts, stray tokens and bad entries.
    #[test]
    fn damaged() {
        let cm = parse(
            b"3 begincodespacerange <00> <FF> <0000> endcodespacerange\n\
              7 begincidchar <41> 1 junk <42> 2.5 <43> <44> 3 << /x 1 >> <45> 4 <46> -1 <0102030405> 6 <47>\n\
              1 begincidrange <50> <40> 1 <50> <5050> 2 <60> <6F> 10\n\
              beginbfchar <41> <0061> <42> endbfchar endbfrange\n\
              beginbfrange <70> <71> [<0070> <0071> 99 beginbfchar <72> <0072> endbfchar",
        );
        assert_eq!(cm.codespace.len(), 1);
        assert_eq!(cm.cid(0x41, 1), Some(1));
        assert_eq!(cm.cid(0x42, 1), None);
        assert_eq!(cm.cid(0x43, 1), None);
        assert_eq!(cm.cid(0x44, 1), Some(3));
        assert_eq!(cm.cid(0x45, 1), Some(4));
        assert_eq!(cm.cid(0x46, 1), None);
        assert_eq!(cm.cid(0x50, 1), None);
        assert_eq!(cm.cid(0x65, 1), Some(15));
        assert_eq!(text(&cm, 0x41, 1).as_deref(), Some("a"));
        assert_eq!(text(&cm, 0x42, 1), None);
        assert_eq!(text(&cm, 0x71, 1).as_deref(), Some("q"));
        assert_eq!(text(&cm, 0x72, 1).as_deref(), Some("r"));

        assert!(CMap::parse(b"", &mut |_| None).is_err());
        assert!(CMap::parse(b"not a cmap at all", &mut |_| None).is_err());
        assert!(CMap::parse(b"/WMode 1 def", &mut |_| None).unwrap().vertical());
    }

    /// Every prefix and a run of byte mutations of a CMap parse without panicking, and the
    /// result's lookups stay in bounds.
    #[test]
    fn no_panics() {
        let sample: &[u8] = b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap /WMode 1 def /Base usecmap\n\
            2 begincodespacerange <00> <80> <8140> <FFFC> endcodespacerange\n\
            1 begincidrange <8140> <817E> 633 endcidrange 1 beginnotdefrange <00> <1F> 1 endnotdefrange\n\
            2 beginbfrange <00> <5E> <0020> <8140> <8142> [<D840DC3E> <00660066> <FEFF>] endbfrange\n\
            1 beginbfchar <8143> <DBFF> endbfchar endcmap end end";
        let mut resolve = |_: &[u8]| Some(CMap::identity(false));
        let probe = |cm: &CMap| {
            for bytes in [&b"\x81\x40"[..], b"\xFF", b"\x00\x00\x00\x00\x00", b"\x81"] {
                let (code, len) = cm.next_code(bytes);
                assert!((1..=bytes.len().min(4)).contains(&len));
                let _ = (cm.cid(code, len), cm.unicode(code, len), cm.has_unicode(), cm.vertical());
            }
        };
        for end in 0..=sample.len() {
            if let Ok(cm) = CMap::parse(&sample[..end], &mut resolve) {
                probe(&cm);
            }
        }
        let mut state = 0x2545_F491_4F6C_DD1Du64;
        let mut next = || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state
        };
        for _ in 0..2000 {
            let mut data = sample.to_vec();
            for _ in 0..1 + next() % 8 {
                let i = next() as usize % data.len();
                data[i] = next() as u8;
            }
            if let Ok(cm) = CMap::parse(&data, &mut resolve) {
                probe(&cm);
            }
        }
    }
}
