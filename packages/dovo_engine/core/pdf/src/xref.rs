//! The cross-reference (ISO 32000-2 sections 7.5.4 to 7.5.8): classic tables, cross-reference
//! streams, hybrid files and incremental-update chains, and the repair that rebuilds a missing or
//! broken table by scanning the file for objects.

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::error::{Error, Result};
use crate::filter;
use crate::lexer::{Lexer, Token, is_regular, is_white};
use crate::object::{Dict, Object};
use crate::parser::{self, Owner, Parser};

/// Highest object number accepted (twice the 8 388 607 of ISO 32000-1 Annex C, which writers in
/// the field pass).
pub const MAX_OBJECT: u32 = 1 << 24;
/// Cross-reference sections followed through `/Prev` before the chain is taken as a loop.
const MAX_SECTIONS: usize = 4096;
/// Decoded cross-reference stream size accepted.
const MAX_XREF_STREAM: usize = 256 << 20;

/// Where an object is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Entry {
    /// Free (or never defined): the object is null.
    Free { next: u32, generation: u16 },
    /// Defined at a byte offset of the file.
    InFile { offset: u64, generation: u16 },
    /// The `index`th object of the object stream `stream` (generation 0).
    InStream { stream: u32, index: u32 },
}

/// Entries by object number: a table indexed by number for the run of numbers files use (16
/// bytes an entry), and an ordered map for numbers far past it, so a damaged section naming
/// object 16 000 000 costs one entry, not a table that long.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Entries {
    dense: Vec<Option<Entry>>,
    /// Numbers at or past `dense.len()` only.
    sparse: BTreeMap<u32, Entry>,
    len: usize,
}

impl Entries {
    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn get(&self, num: u32) -> Option<&Entry> {
        match self.dense.get(num as usize) {
            Some(slot) => slot.as_ref(),
            None => self.sparse.get(&num),
        }
    }

    pub fn contains(&self, num: u32) -> bool {
        self.get(num).is_some()
    }

    /// Sets `num`'s entry (replacing one there).
    pub fn insert(&mut self, num: u32, entry: Entry) {
        let i = num as usize;
        if i >= self.dense.len() {
            // Grow the table while it stays at most about twice the entries it holds; the
            // numbers the growth covers move in from the map.
            let bound = (self.len + 1) * 2 + 4096;
            if i < bound {
                // Doubling keeps a table filled in order cheap.
                self.dense.resize((i + 1).max(self.dense.len() * 2).min(bound), None);
                while let Some(entry) = self.sparse.first_entry()
                    && (*entry.key() as usize) < self.dense.len()
                {
                    let (n, e) = entry.remove_entry();
                    self.dense[n as usize] = Some(e);
                }
            } else {
                if self.sparse.insert(num, entry).is_none() {
                    self.len += 1;
                }
                return;
            }
        }
        if self.dense[i].replace(entry).is_none() {
            self.len += 1;
        }
    }

    /// Sets `num`'s entry unless it has one (newer sections are read first).
    pub fn insert_if_absent(&mut self, num: u32, entry: Entry) {
        if !self.contains(num) {
            self.insert(num, entry);
        }
    }

    /// Every entry, by increasing number.
    pub fn iter(&self) -> impl Iterator<Item = (u32, Entry)> + '_ {
        let dense = self.dense.iter().enumerate().filter_map(|(n, e)| e.map(|e| (n as u32, e)));
        dense.chain(self.sparse.iter().map(|(&n, &e)| (n, e)))
    }

    /// The highest number with an entry.
    pub fn last(&self) -> Option<u32> {
        self.sparse.keys().next_back().copied().or_else(|| self.dense.iter().rposition(Option::is_some).map(|n| n as u32))
    }
}

/// How a cross-reference section is written.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SectionKind {
    Table,
    Stream,
}

/// A file's cross-reference: every object's entry, newest section first, and the trailer.
#[derive(Clone, Debug, Default)]
pub struct Xref {
    pub entries: Entries,
    /// The trailer: the newest section's, with keys only older ones have filled in. `/Prev` and
    /// `/XRefStm` are removed.
    pub trailer: Dict,
    /// The offset `startxref` gives (the newest section), which an incremental update's `/Prev`
    /// points to.
    pub start: u64,
    /// How the newest section is written.
    pub kind: Option<SectionKind>,
    /// Built by scanning the file rather than read from its tables.
    pub repaired: bool,
    /// Object streams met while scanning, whose contents still need entries (scan only).
    pub object_streams: Vec<(u32, u64)>,
    /// Where each object found by scanning starts (scan only): later definitions win.
    pub scan_positions: HashMap<u32, u64>,
    /// The highest object number the objects found by scanning refer to (scan only). A damaged
    /// file can refer to objects whose definitions are gone; new objects get numbers past these,
    /// so such a reference keeps meaning null.
    pub referenced: u32,
    /// An older section the chain names couldn't be read, so objects only it defined are
    /// missing from the table (a scan finds them when one is asked for).
    pub incomplete: bool,
}

impl Xref {
    /// One past the highest object number in use (at least the trailer's `/Size`).
    pub fn size(&self) -> u32 {
        let top = self.entries.last().map_or(0, |n| n + 1);
        let declared = self.trailer.get_int(b"Size").unwrap_or(0).clamp(0, MAX_OBJECT as i64) as u32;
        top.max(declared).max(self.referenced.saturating_add(1)).max(1)
    }

    fn insert_if_absent(&mut self, num: u32, entry: Entry) {
        if num > 0 && num <= MAX_OBJECT {
            self.entries.insert_if_absent(num, entry);
        }
    }
}

/// Where the `%PDF-` header starts (within the first kilobyte), or None.
pub fn header_offset(data: &[u8]) -> Option<usize> {
    parser::find(&data[..data.len().min(1024)], b"%PDF-", 0)
}

/// The header's version, as (major, minor).
pub fn header_version(data: &[u8]) -> Option<(u8, u8)> {
    let h = header_offset(data)? + 5;
    let v = data.get(h..h + 3)?;
    (v[0].is_ascii_digit() && v[1] == b'.' && v[2].is_ascii_digit()).then(|| (v[0] - b'0', v[2] - b'0'))
}

/// The offset `startxref` gives, searched backwards from the end.
fn find_startxref(data: &[u8]) -> Option<u64> {
    let mut end = data.len();
    loop {
        let from = end.saturating_sub(4096);
        let window = &data[from..end];
        if let Some(i) = window.windows(9).rposition(|w| w == b"startxref") {
            let mut lx = Lexer::at(data, from + i + 9);
            return match lx.next_token() {
                Some(Token::Int(n)) if n >= 0 => Some(n as u64),
                _ => None,
            };
        }
        if from == 0 {
            return None;
        }
        end = from + 8; // overlap so a keyword across the boundary is found
    }
}

/// Reads the cross-reference chain from `startxref`, or rebuilds it by scanning when there is
/// none or its first section is broken. A section past the first that fails ends the chain, which
/// is marked incomplete (an object only older sections held is found by a later repair, see
/// [`rebuild`]). A file without a `%PDF-`
/// header is still read when it holds objects.
pub fn read(owner: &Owner) -> Result<Xref> {
    let data: &[u8] = (**owner).as_ref();
    let header = header_offset(data).unwrap_or(0);
    match read_chain(owner, header) {
        // The catalog must be in the table, or the table is wrong.
        Some(x)
            if x.trailer
                .get_ref(b"Root")
                .is_some_and(|r| matches!(x.entries.get(r.num), Some(Entry::InFile { .. } | Entry::InStream { .. }))) =>
        {
            Ok(x)
        }
        _ => rebuild(owner),
    }
}

fn read_chain(owner: &Owner, header: usize) -> Option<Xref> {
    let data: &[u8] = (**owner).as_ref();
    let start = find_startxref(data)?;
    // Offsets count from the start of the file, but files with bytes before the header have been
    // written counting from the header: take whichever finds a section.
    let shift = if section_at(data, start).is_some() {
        0
    } else if header > 0 && section_at(data, start + header as u64).is_some() {
        header as u64
    } else {
        return None;
    };
    let mut x = Xref { start, ..Xref::default() };
    let mut seen = HashSet::new();
    let mut next = Some(start);
    let mut first = true;
    while let Some(offset) = next.take() {
        if !seen.insert(offset) || seen.len() > MAX_SECTIONS {
            break;
        }
        let at = offset + shift;
        let section = match section_at(data, at) {
            Some(SectionKind::Table) => read_table(data, at as usize, shift),
            Some(SectionKind::Stream) => read_stream(owner, at as usize, shift),
            None => None,
        };
        let Some((entries, trailer, kind)) = section else {
            if first {
                return None;
            }
            x.incomplete = true;
            break;
        };
        if first {
            x.kind = Some(kind);
            first = false;
        }
        if entries.len() > x.entries.len() {
            // Merge the smaller table into the larger: the newer entries win.
            let newer = std::mem::replace(&mut x.entries, entries);
            for (num, e) in newer.iter() {
                x.entries.insert(num, e);
            }
        } else {
            for (num, e) in entries.iter() {
                x.insert_if_absent(num, e);
            }
        }
        // A hybrid file's table names a cross-reference stream for readers that know them; its
        // entries come after the table's and before older sections'.
        if kind == SectionKind::Table
            && let Some(stm) = trailer.get_int(b"XRefStm").and_then(|o| u64::try_from(o).ok())
            && seen.insert(stm)
            && let Some((entries, _, _)) = read_stream(owner, (stm + shift) as usize, shift)
        {
            for (num, e) in entries.iter() {
                x.insert_if_absent(num, e);
            }
        }
        next = trailer.get_int(b"Prev").and_then(|o| u64::try_from(o).ok());
        for (k, v) in trailer.iter() {
            if !x.trailer.contains(k.as_bytes())
                && !matches!(k.as_bytes(), b"Prev" | b"XRefStm" | b"Type" | b"W" | b"Index" | b"Filter" | b"DecodeParms" | b"Length")
            {
                x.trailer.set(k.clone(), v.clone());
            }
        }
    }
    // Object 0 heads the free list.
    x.entries.insert(0, Entry::Free { next: 0, generation: 65535 });
    Some(x)
}

/// What kind of section starts at `offset`, if any.
fn section_at(data: &[u8], offset: u64) -> Option<SectionKind> {
    let mut lx = Lexer::at(data, usize::try_from(offset).ok().filter(|&o| o < data.len())?);
    match lx.next_token()? {
        Token::Keyword(b"xref") => Some(SectionKind::Table),
        Token::Int(_) => match (lx.next_token()?, lx.next_token()?) {
            (Token::Int(_), Token::Keyword(b"obj")) => Some(SectionKind::Stream),
            _ => None,
        },
        _ => None,
    }
}

type Section = (Entries, Dict, SectionKind);

/// A classic table and its trailer (section 7.5.4).
fn read_table(data: &[u8], offset: usize, shift: u64) -> Option<Section> {
    let mut lx = Lexer::at(data, offset);
    lx.next_token(); // xref
    let mut entries = Entries::default();
    loop {
        let head = lx.next_token()?;
        if head == Token::Keyword(b"trailer") {
            break;
        }
        // Anything but a subsection header here means the table is broken: it is rebuilt.
        let (first, count) = match (head, lx.next_token()) {
            (Token::Int(f), Some(Token::Int(c))) if f >= 0 && c >= 0 => (f as u64, c as u64),
            _ => return None,
        };
        // Each entry takes at least 18 bytes (`o g n` with one-byte separators).
        if count > ((data.len() - lx.pos()) / 18 + 1) as u64 {
            return None;
        }
        let mut first = first;
        for i in 0..count {
            let (a, b, t) = match standard_row(data, lx.pos()) {
                Some((a, b, t, end)) => {
                    lx.set_pos(end);
                    (a, b, t)
                }
                None => match (lx.next_token(), lx.next_token(), lx.next_token()) {
                    (Some(Token::Int(a)), Some(Token::Int(b)), Some(Token::Keyword(t))) if t == b"n" || t == b"f" => (a, b, t[0]),
                    _ => return None,
                },
            };
            // A table that numbers from 1 but starts with object 0's entry: numbered from 0.
            if i == 0 && first == 1 && t == b'f' && b == 65535 {
                first = 0;
            }
            let num = first + i;
            if num > MAX_OBJECT as u64 {
                continue;
            }
            let generation = b.clamp(0, 65535) as u16;
            let e = match t {
                b'n' if a > 0 => Entry::InFile { offset: a as u64 + shift, generation },
                _ => Entry::Free { next: a.clamp(0, MAX_OBJECT as i64) as u32, generation },
            };
            // Within one section the first entry for a number counts.
            entries.insert_if_absent(num as u32, e);
        }
    }
    let trailer = match Parser::at(data, lx.pos()).object() {
        Ok(Object::Dict(d)) => d,
        _ => return None,
    };
    Some((entries, trailer, SectionKind::Table))
}

/// A table row in the standard layout (section 7.5.4): white space, then ten digits, a space, five
/// digits, a space and `n` or `f`, ended by white space. Gives the two numbers, the kind and where
/// the row ends; other layouts go through the lexer.
fn standard_row(data: &[u8], pos: usize) -> Option<(i64, i64, u8, usize)> {
    let start = pos + data.get(pos..)?.iter().take_while(|&&b| is_white(b)).count();
    let row = data.get(start..start + 19)?;
    let digits = |r: &[u8]| r.iter().try_fold(0i64, |v, &b| b.is_ascii_digit().then(|| v * 10 + (b - b'0') as i64));
    let (t, end) = (row[17], row[18]);
    if row[10] != b' ' || row[16] != b' ' || !(t == b'n' || t == b'f') || !is_white(end) {
        return None;
    }
    Some((digits(&row[..10])?, digits(&row[11..16])?, t, start + 18))
}

/// A cross-reference stream (section 7.5.8); its dictionary is the trailer.
fn read_stream(owner: &Owner, offset: usize, shift: u64) -> Option<Section> {
    let o = parser::indirect(owner, offset, &mut |_| None).ok()?;
    let Object::Stream(s) = o.object else { return None };
    if !s.dict.has_type(b"XRef") {
        return None;
    }
    let entries = xref_stream_entries(&s.dict, &s.data, shift)?;
    Some((entries, s.dict, SectionKind::Stream))
}

/// The entries of a cross-reference stream's data.
fn xref_stream_entries(dict: &Dict, raw: &[u8], shift: u64) -> Option<Entries> {
    let w = dict.get_array(b"W")?;
    if w.len() < 3 {
        return None;
    }
    let mut widths = [0usize; 3];
    for (wi, o) in widths.iter_mut().zip(w) {
        *wi = usize::try_from(o.as_int()?).ok().filter(|&v| v <= 8)?;
    }
    let row = widths.iter().sum::<usize>();
    if row == 0 {
        return None;
    }
    let chain = filter::chain(dict, &mut |o| o.clone()).ok()?;
    let data = filter::decode(raw, &chain, MAX_XREF_STREAM).ok()?.data;
    let size = dict.get_int(b"Size").unwrap_or(0).clamp(0, MAX_OBJECT as i64);
    let index: Vec<i64> = match dict.get_array(b"Index") {
        Some(a) => a.iter().filter_map(Object::as_int).collect(),
        None => vec![0, size],
    };
    let field = |bytes: &[u8]| bytes.iter().fold(0u64, |v, &b| v << 8 | b as u64);
    let mut rows = data.chunks_exact(row);
    let mut out = Entries::default();
    for pair in index.as_chunks::<2>().0 {
        let (first, count) = (pair[0].max(0) as u64, pair[1].max(0) as u64);
        for i in 0..count {
            let Some(r) = rows.next() else { return Some(out) };
            let num = first + i;
            if num > MAX_OBJECT as u64 {
                continue;
            }
            let (f1, rest) = r.split_at(widths[0]);
            let (f2, f3) = rest.split_at(widths[1]);
            let kind = if widths[0] == 0 { 1 } else { field(f1) };
            let (b, c) = (field(f2), field(f3));
            let e = match kind {
                0 => Entry::Free { next: b.min(MAX_OBJECT as u64) as u32, generation: c.min(65535) as u16 },
                1 if b > 0 => Entry::InFile { offset: b + shift, generation: c.min(65535) as u16 },
                1 => Entry::Free { next: 0, generation: c.min(65535) as u16 },
                2 if b > 0 && b <= MAX_OBJECT as u64 && c <= u32::MAX as u64 => Entry::InStream { stream: b as u32, index: c as u32 },
                // Other types are references to the null object.
                _ => continue,
            };
            out.insert_if_absent(num as u32, e);
        }
    }
    Some(out)
}

/// Rebuilds the cross-reference by scanning the whole file for `num gen obj` (the last definition
/// of each object wins), `trailer` dictionaries and cross-reference streams (their keys are
/// merged, later ones winning). Object streams found are listed in `object_streams` for the
/// document to expand once it can decrypt them.
pub fn rebuild(owner: &Owner) -> Result<Xref> {
    let data: &[u8] = (**owner).as_ref();
    let mut x = Xref { repaired: true, ..Xref::default() };
    let mut defs: HashMap<u32, (u64, u16)> = HashMap::new();
    let mut streams: HashMap<u32, u64> = HashMap::new();
    let mut pos = 0;
    while let Some(i) = parser::find(data, b"obj", pos) {
        pos = i + 3;
        if data.get(i + 3).is_some_and(|&b| is_regular(b)) {
            continue;
        }
        let Some((num, generation, start)) = object_header_before(data, i) else { continue };
        if num == 0 || num > MAX_OBJECT {
            continue;
        }
        defs.insert(num, (start as u64, generation));
        streams.remove(&num);
        // Read it: a stream's data is skipped (no false matches inside), and the
        // cross-reference streams and object streams are found. Other objects aren't skipped:
        // a damaged one (an unterminated string) could run over the definitions after it.
        let Ok(o) = parser::indirect(owner, start, &mut |_| None) else { continue };
        o.object.for_each_ref(&mut |r| x.referenced = x.referenced.max(r.num.min(MAX_OBJECT)));
        if let Object::Stream(s) = &o.object {
            if s.dict.has_type(b"XRef") {
                merge_trailer(&mut x.trailer, &s.dict);
            } else if s.dict.has_type(b"ObjStm") {
                streams.insert(num, start as u64);
            }
            pos = pos.max(o.end);
        }
    }
    let mut pos = 0;
    while let Some(i) = parser::find(data, b"trailer", pos) {
        pos = i + 7;
        if let Ok(Object::Dict(d)) = Parser::at(data, pos).object() {
            Object::Dict(d.clone()).for_each_ref(&mut |r| x.referenced = x.referenced.max(r.num.min(MAX_OBJECT)));
            merge_trailer(&mut x.trailer, &d);
        }
    }
    if defs.is_empty() {
        return Err(Error::NotPdf);
    }
    for (&num, &(offset, generation)) in &defs {
        x.entries.insert(num, Entry::InFile { offset, generation });
        x.scan_positions.insert(num, offset);
    }
    x.entries.insert(0, Entry::Free { next: 0, generation: 65535 });
    let mut object_streams: Vec<(u32, u64)> = streams.into_iter().collect();
    object_streams.sort_by_key(|&(_, offset)| offset);
    x.object_streams = object_streams;
    x.trailer.remove(b"Prev");
    x.trailer.remove(b"XRefStm");
    Ok(x)
}

fn merge_trailer(trailer: &mut Dict, d: &Dict) {
    for key in [&b"Root"[..], b"Info", b"ID", b"Encrypt", b"Size"] {
        if let Some(v) = d.get(key) {
            trailer.set(key, v.clone());
        }
    }
}

/// The `num gen` before an `obj` keyword at `obj`: (num, gen, offset of num).
fn object_header_before(data: &[u8], obj: usize) -> Option<(u32, u16, usize)> {
    let mut i = obj;
    let skip_white = |i: &mut usize| {
        while *i > 0 && is_white(data[*i - 1]) {
            *i -= 1;
        }
    };
    let digits = |i: &mut usize| -> Option<u64> {
        let end = *i;
        while *i > 0 && data[*i - 1].is_ascii_digit() && end - *i < 10 {
            *i -= 1;
        }
        if *i == end {
            return None;
        }
        std::str::from_utf8(&data[*i..end]).ok()?.parse().ok()
    };
    skip_white(&mut i);
    let generation = digits(&mut i)?;
    let before_gen = i;
    skip_white(&mut i);
    if i == before_gen {
        return None;
    }
    let num = digits(&mut i)?;
    if i > 0 && is_regular(data[i - 1]) {
        return None;
    }
    Some((u32::try_from(num).ok()?, u16::try_from(generation).ok()?, i))
}

/// The object numbers and offsets an object stream's header lists (section 7.5.7), from its
/// decoded data: `/N` pairs, offsets relative to `/First`.
pub fn object_stream_index(dict: &Dict, data: &[u8]) -> Result<Vec<(u32, usize)>> {
    let n = dict.get_int(b"N").ok_or(Error::Malformed("object stream /N"))?;
    let first = dict.get_int(b"First").ok_or(Error::Malformed("object stream /First"))?;
    let first = usize::try_from(first).ok().filter(|&f| f <= data.len()).ok_or(Error::Malformed("object stream /First"))?;
    // Each pair takes at least four bytes.
    let n = usize::try_from(n).ok().filter(|&n| n <= first / 4 + 1).ok_or(Error::Malformed("object stream /N"))?;
    let mut lx = Lexer::new(&data[..first]);
    let mut out = Vec::with_capacity(n);
    for _ in 0..n {
        match (lx.next_token(), lx.next_token()) {
            (Some(Token::Int(num)), Some(Token::Int(off))) if num > 0 && num <= MAX_OBJECT as i64 && off >= 0 => {
                let at = first.checked_add(off as usize).filter(|&a| a <= data.len());
                if let Some(at) = at {
                    out.push((num as u32, at));
                }
            }
            _ => break,
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn owner(data: &[u8]) -> Owner {
        Arc::new(data.to_vec())
    }

    /// A file with a classic table, built with correct offsets.
    pub(crate) fn classic(objects: &[&str], trailer_extra: &str) -> Vec<u8> {
        let mut out = b"%PDF-1.4\n".to_vec();
        let mut offsets = Vec::new();
        for (i, o) in objects.iter().enumerate() {
            offsets.push(out.len());
            out.extend_from_slice(format!("{} 0 obj\n{}\nendobj\n", i + 1, o).as_bytes());
        }
        let xref = out.len();
        out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f\r\n", objects.len() + 1).as_bytes());
        for o in offsets {
            out.extend_from_slice(format!("{o:010} 00000 n\r\n").as_bytes());
        }
        out.extend_from_slice(
            format!("trailer\n<</Size {} /Root 1 0 R{}>>\nstartxref\n{}\n%%EOF\n", objects.len() + 1, trailer_extra, xref).as_bytes(),
        );
        out
    }

    #[test]
    fn table_rows_in_any_layout() {
        // Standard rows with each end-of-line form, then rows the lexer reads (short numbers,
        // several spaces, an eleven-digit offset), then a row of another kind that breaks the table.
        let t = b"xref\n0 6\n0000000000 65535 f\r\n0000000017 00000 n \n0000000081 00000 n\r\n\
                  90 0 n\n  95   2  n\n00000000120 00000 n\ntrailer\n<</Size 6>>";
        let (e, trailer, _) = read_table(t, 0, 3).unwrap();
        assert_eq!(e.get(0), Some(&Entry::Free { next: 0, generation: 65535 }));
        assert_eq!(e.get(1), Some(&Entry::InFile { offset: 20, generation: 0 }));
        assert_eq!(e.get(2), Some(&Entry::InFile { offset: 84, generation: 0 }));
        assert_eq!(e.get(3), Some(&Entry::InFile { offset: 93, generation: 0 }));
        assert_eq!(e.get(4), Some(&Entry::InFile { offset: 98, generation: 2 }));
        assert_eq!(e.get(5), Some(&Entry::InFile { offset: 123, generation: 0 }));
        assert_eq!(trailer.get_int(b"Size"), Some(6));
        assert!(read_table(b"xref\n0 1\n0000000000 65535 x\r\ntrailer\n<<>>", 0, 0).is_none());
        assert_eq!(standard_row(b"\n0000000017 00000 n", 0), None, "a row needs its end-of-line");
    }

    #[test]
    fn entries_table_and_far_numbers() {
        let mut e = Entries::default();
        let at = |o| Entry::InFile { offset: o, generation: 0 };
        for n in [3, 1, 2] {
            e.insert(n, at(n as u64));
        }
        // A far number stays out of the table.
        e.insert(16_000_000, at(9));
        assert!(e.dense.len() < 10);
        assert_eq!((e.len(), e.last(), e.get(16_000_000)), (4, Some(16_000_000), Some(&at(9))));
        e.insert_if_absent(2, at(99));
        assert_eq!(e.get(2), Some(&at(2)));
        assert_eq!(e.get(4), None);
        // Numbers the table grows over move in from the map, in order.
        let mut f = Entries::default();
        f.insert(5000, at(1));
        f.insert(10, at(2));
        assert_eq!(f.sparse.keys().copied().collect::<Vec<_>>(), [5000]);
        f.insert(100_000, at(3));
        assert_eq!(f.sparse.len(), 2);
        for n in 11..50_000 {
            f.insert(n, at(4));
        }
        f.insert(100_000, at(5));
        assert!(f.sparse.is_empty());
        assert_eq!(f.iter().map(|(n, _)| n).collect::<Vec<_>>(), (10..50_000).chain([100_000]).collect::<Vec<_>>());
        assert_eq!((f.len(), f.get(100_000), f.get(5000)), (50_000 - 10 + 1, Some(&at(5)), Some(&at(4))));
    }

    #[test]
    fn classic_table() {
        let file = classic(&["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[]/Count 0>>"], "");
        let x = read(&owner(&file)).unwrap();
        assert!(!x.repaired);
        assert_eq!(x.kind, Some(SectionKind::Table));
        assert_eq!(x.size(), 3);
        let Entry::InFile { offset, generation: 0 } = x.entries.get(2).copied().unwrap() else { panic!() };
        assert!(file[offset as usize..].starts_with(b"2 0 obj"));
        assert_eq!(x.trailer.get_ref(b"Root").unwrap().num, 1);
        assert_eq!(header_version(&file), Some((1, 4)));
    }

    #[test]
    fn incremental_chain_newest_wins() {
        let mut file = classic(&["<</Type/Catalog/V 1>>", "(old)"], "/Info 2 0 R");
        let prev = find_startxref(&file).unwrap();
        let off = file.len();
        file.extend_from_slice(b"2 0 obj (new) endobj\n");
        let xref = file.len();
        file.extend_from_slice(format!("xref\n0 1\n0000000000 65535 f\r\n2 1\n{off:010} 00000 n\r\ntrailer\n<</Size 3/Root 1 0 R/Prev {prev}>>\nstartxref\n{xref}\n%%EOF\n").as_bytes());
        let x = read(&owner(&file)).unwrap();
        assert_eq!(x.entries.get(2).copied().unwrap(), Entry::InFile { offset: off as u64, generation: 0 });
        assert!(matches!(x.entries.get(1).copied().unwrap(), Entry::InFile { .. }));
        assert_eq!(x.start, xref as u64);
        // Keys only the older trailer has are kept; /Prev isn't.
        assert!(x.trailer.contains(b"Info") && !x.trailer.contains(b"Prev"));
    }

    #[test]
    fn xref_stream_and_object_stream_entries() {
        // Rows: type, offset/stream (2 bytes), generation/index (1 byte); PNG Up predictor.
        let rows: [[u8; 4]; 4] = [[0, 0, 0, 255], [1, 0, 9, 0], [2, 0, 1, 0], [2, 0, 1, 1]];
        let mut coded = Vec::new();
        let mut prev = [0u8; 4];
        for r in rows {
            coded.push(2);
            for i in 0..4 {
                coded.push(r[i].wrapping_sub(prev[i]));
            }
            prev = r;
        }
        let z = filter::codecs::flate_encode(&coded);
        let mut file = b"%PDF-1.5\n".to_vec();
        let at = file.len();
        file.extend_from_slice(format!("5 0 obj <</Type/XRef/Size 4/W[1 2 1]/Root 1 0 R/Filter/FlateDecode/DecodeParms<</Predictor 12/Columns 4>>/Length {}>>stream\n", z.len()).as_bytes());
        file.extend_from_slice(&z);
        file.extend_from_slice(format!("\nendstream endobj\nstartxref\n{at}\n%%EOF").as_bytes());
        let x = read(&owner(&file)).unwrap();
        assert_eq!(x.kind, Some(SectionKind::Stream));
        assert_eq!(x.entries.get(1).copied().unwrap(), Entry::InFile { offset: 9, generation: 0 });
        assert_eq!(x.entries.get(2).copied().unwrap(), Entry::InStream { stream: 1, index: 0 });
        assert_eq!(x.entries.get(3).copied().unwrap(), Entry::InStream { stream: 1, index: 1 });
        assert!(!x.trailer.contains(b"W") && x.trailer.contains(b"Root"));

        let d: Dict = [(&b"N"[..], 2), (b"First", 10)].into_iter().collect();
        assert_eq!(object_stream_index(&d, b"2 0 3 4   (a) (b)").unwrap(), [(2, 10), (3, 14)]);
        let bad: Dict = [(&b"N"[..], 1_000_000), (b"First", 10)].into_iter().collect();
        assert!(object_stream_index(&bad, b"2 0 3 4   (a) (b)").is_err());
    }

    #[test]
    fn hybrid_file() {
        // The table lists object 1; the stream it names lists object 2.
        let mut file = b"%PDF-1.5\n".to_vec();
        let o1 = file.len();
        file.extend_from_slice(b"1 0 obj <</Type/Catalog>> endobj\n");
        let o2 = file.len();
        file.extend_from_slice(b"2 0 obj (two) endobj\n");
        let stm = file.len();
        let rows = [1u8, 0, o2 as u8, 0];
        file.extend_from_slice(b"3 0 obj <</Type/XRef/Size 3/W[1 2 1]/Index[2 1]/Length 4>>stream\n");
        file.extend_from_slice(&rows);
        file.extend_from_slice(b"\nendstream endobj\n");
        let table = file.len();
        file.extend_from_slice(format!("xref\n0 2\n0000000000 65535 f\r\n{o1:010} 00000 n\r\ntrailer <</Size 4/Root 1 0 R/XRefStm {stm}>>\nstartxref\n{table}\n%%EOF").as_bytes());
        let x = read(&owner(&file)).unwrap();
        assert_eq!(x.entries.get(2).copied().unwrap(), Entry::InFile { offset: o2 as u64, generation: 0 });
        assert_eq!(x.kind, Some(SectionKind::Table));
    }

    #[test]
    fn repairs() {
        // No startxref at all; two definitions of object 2 (the last wins); a broken trailer.
        let file = b"%PDF-1.3\n1 0 obj <</Type/Catalog/Pages 3 0 R>> endobj\n2 0 obj (a) endobj\n2 0 obj (b) endobj\n3 0 obj <</Length 3>> stream\n4 0 obj\nendstream endobj trailer <</Root 1 0 R/Size 9>>";
        let x = read(&owner(file)).unwrap();
        assert!(x.repaired);
        let Entry::InFile { offset, .. } = x.entries.get(2).copied().unwrap() else { panic!() };
        assert!(file[offset as usize..].starts_with(b"2 0 obj (b)"));
        // `4 0 obj` inside stream data isn't an object.
        assert!(!x.entries.contains(4));
        assert_eq!(x.trailer.get_int(b"Size"), Some(9));
        // An unterminated string doesn't hide the definitions after it.
        let file = b"%PDF-1.3\n1 0 obj <</Type/Catalog/T(open endobj\n2 0 obj (a) endobj\n2 0 obj (b) endobj\ntrailer <</Root 1 0 R>>";
        let x = read(&owner(file)).unwrap();
        let Entry::InFile { offset, .. } = x.entries.get(2).copied().unwrap() else { panic!() };
        assert!(file[offset as usize..].starts_with(b"2 0 obj (b)"));

        // A startxref that points nowhere, and offsets counted from a header after junk.
        let mut bad = classic(&["<</Type/Catalog>>"], "");
        let s = parser::find(&bad, b"startxref", 0).unwrap();
        bad.truncate(s);
        bad.extend_from_slice(b"startxref\n99999\n%%EOF\n");
        assert!(read(&owner(&bad)).unwrap().repaired);
        let shifted = [b"JUNK".to_vec(), classic(&["<</Type/Catalog>>"], "")].concat();
        let x = read(&owner(&shifted)).unwrap();
        assert!(!x.repaired);
        let Entry::InFile { offset, .. } = x.entries.get(1).copied().unwrap() else { panic!() };
        assert!(shifted[offset as usize..].starts_with(b"1 0 obj"));

        assert_eq!(read(&owner(b"nothing here")).unwrap_err(), Error::NotPdf);
        assert!(read(&owner(b"junk 1 0 obj <</Type/Catalog>> endobj")).unwrap().repaired);
        assert_eq!(read(&owner(b"%PDF-1.7 no objects")).unwrap_err(), Error::NotPdf);
        assert_eq!(object_header_before(b"endobj", 3), None);
        assert_eq!(object_header_before(b"x12 0 obj", 6), None);
        assert_eq!(object_header_before(b" 12 3obj", 5), Some((12, 3, 1)));
        assert_eq!(object_header_before(b"123obj", 3), None);
        assert_eq!(object_header_before(b" 12 3 obj", 6), Some((12, 3, 1)));
    }

    #[test]
    fn table_starting_at_one_and_misnumbered() {
        let mut file = b"%PDF-1.4\n".to_vec();
        let o1 = file.len();
        file.extend_from_slice(b"1 0 obj <</Type/Catalog>> endobj\n");
        let x = file.len();
        file.extend_from_slice(
            format!("xref\n1 2\n0000000000 65535 f\r\n{o1:010} 00000 n\r\ntrailer<</Root 1 0 R/Size 2>>startxref {x} %%EOF").as_bytes(),
        );
        let xr = read(&owner(&file)).unwrap();
        assert_eq!(xr.entries.get(1).copied().unwrap(), Entry::InFile { offset: o1 as u64, generation: 0 });
    }
}
