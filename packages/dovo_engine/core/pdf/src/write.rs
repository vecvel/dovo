//! Writing: objects in the file syntax (ISO 32000-2 section 7.3), the incremental update
//! (section 7.5.6: the original bytes, then the changed objects and a new cross-reference section)
//! and the full rewrite (only the objects reachable from the trailer, renumbered in the order
//! they're reached, with object streams, a cross-reference stream and AES-256 encryption as
//! options). The same document and options always give the same bytes.

use std::collections::VecDeque;
use std::sync::Arc;

use crate::crypt::{Method, Permissions, Rng, Security};
use crate::document::{Change, Document};
use crate::error::{Error, Result};
use crate::filter::codecs::flate_encode;
use crate::lexer::{is_delimiter, is_regular};
use crate::object::{Dict, Name, NumMap, Object, Ref, Stream, name};
use crate::parser;
use crate::xref::{Entry, SectionKind};

/// Encryption for a full rewrite.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum Encryption {
    /// None (Unlock, or a document that wasn't encrypted).
    #[default]
    None,
    /// AES-256, revision 6.
    Aes256 { user: String, owner: String, permissions: Permissions, encrypt_metadata: bool },
}

/// How a full rewrite is written.
#[derive(Clone, Debug, Default)]
pub struct WriteOptions {
    /// Pack objects that aren't streams into object streams (implies a cross-reference stream).
    pub object_streams: bool,
    /// Write the cross-reference as a stream rather than a table.
    pub xref_stream: bool,
    /// Compress streams that have no filter with Flate (where it makes them smaller).
    pub compress: bool,
    pub encryption: Encryption,
    /// Bytes the encryption's salts, key and vectors come from (the platform layer passes
    /// secure random bytes; the same seed gives the same file).
    pub seed: Vec<u8>,
}

/// Objects per object stream.
const OBJECTS_PER_STREAM: usize = 100;

// ---------------------------------------------------------------------------------------------
// Syntax

/// Appends `token`, with a space first when it would otherwise run into the previous token.
fn push_token(out: &mut Vec<u8>, token: &[u8]) {
    if let (Some(&last), Some(&first)) = (out.last(), token.first())
        && is_regular(last)
        && is_regular(first)
    {
        out.push(b' ');
    }
    out.extend_from_slice(token);
}

/// A real number: the shortest decimal that reads back as the same value, always with a point
/// (so it reads back as a real); non-finite values as 0.
pub fn format_real(r: f64) -> String {
    if !r.is_finite() {
        return "0.0".into();
    }
    let s = format!("{r}");
    if s.contains('.') { s } else { s + ".0" }
}

fn push_string(out: &mut Vec<u8>, s: &[u8]) {
    let odd = s.iter().filter(|&&b| !(0x20..0x7F).contains(&b) && !matches!(b, b'\n' | b'\r' | b'\t')).count();
    if odd * 4 > s.len() {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        out.push(b'<');
        for &b in s {
            out.push(HEX[(b >> 4) as usize]);
            out.push(HEX[(b & 15) as usize]);
        }
        out.push(b'>');
        return;
    }
    out.push(b'(');
    for &b in s {
        match b {
            b'(' | b')' | b'\\' => out.extend_from_slice(&[b'\\', b]),
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            0x20..=0x7E => out.push(b),
            _ => out.extend_from_slice(format!("\\{b:03o}").as_bytes()),
        }
    }
    out.push(b')');
}

fn push_name(out: &mut Vec<u8>, n: &Name) {
    out.push(b'/');
    for &b in n.as_bytes() {
        if b <= 0x20 || b >= 0x7F || b == b'#' || is_delimiter(b) {
            out.extend_from_slice(format!("#{b:02X}").as_bytes());
        } else {
            out.push(b);
        }
    }
    if n.as_bytes().is_empty() {
        // The empty name is a lone solidus: what follows mustn't extend it.
        out.push(b' ');
    }
}

/// Appends an integer as a token.
fn push_int(out: &mut Vec<u8>, i: i64) {
    let mut buf = [0u8; 20];
    let mut at = buf.len();
    let mut v = i.unsigned_abs();
    loop {
        at -= 1;
        buf[at] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    if i < 0 {
        at -= 1;
        buf[at] = b'-';
    }
    push_token(out, &buf[at..]);
}

/// How references are written: the reference to write in a reference's place, or None for null
/// (a full rewrite renumbers as it writes, without copying objects).
type RefMap<'a> = &'a dyn Fn(Ref) -> Option<Ref>;

fn same(r: Ref) -> Option<Ref> {
    Some(r)
}

/// Appends a direct object (a stream's dictionary only; [`push_indirect`] writes its data).
pub fn push_object(out: &mut Vec<u8>, o: &Object) {
    push_object_as(out, o, &same);
}

fn push_object_as(out: &mut Vec<u8>, o: &Object, map: RefMap) {
    match o {
        Object::Null => push_token(out, b"null"),
        Object::Bool(b) => push_token(out, if *b { b"true" } else { b"false" }),
        Object::Int(i) => push_int(out, *i),
        Object::Real(r) => push_token(out, format_real(*r).as_bytes()),
        Object::String(s) => push_string(out, s),
        Object::Name(n) => push_name(out, n),
        Object::Array(a) => {
            out.push(b'[');
            for o in a {
                push_object_as(out, o, map);
            }
            out.push(b']');
        }
        Object::Dict(d) => push_dict(out, d, None, map),
        Object::Stream(s) => push_dict(out, &s.dict, None, map),
        Object::Ref(r) => match map(*r) {
            Some(r) => {
                push_int(out, r.num as i64);
                push_int(out, r.generation as i64);
                push_token(out, b"R");
            }
            None => push_token(out, b"null"),
        },
    }
}

/// Appends a dictionary; `length` replaces (or adds) its `/Length`.
fn push_dict(out: &mut Vec<u8>, d: &Dict, length: Option<usize>, map: RefMap) {
    out.extend_from_slice(b"<<");
    let mut length_done = length.is_none();
    for (k, v) in d.iter() {
        push_name(out, k);
        match length {
            Some(n) if k.as_bytes() == b"Length" => {
                push_int(out, n as i64);
                length_done = true;
            }
            _ => push_object_as(out, v, map),
        }
    }
    if let (false, Some(n)) = (length_done, length) {
        out.extend_from_slice(b"/Length");
        push_int(out, n as i64);
    }
    out.extend_from_slice(b">>");
}

/// Appends an indirect object definition. A stream's `/Length` becomes its data's length.
pub fn push_indirect(out: &mut Vec<u8>, id: Ref, o: &Object) {
    push_indirect_as(out, id, o, &same);
}

fn push_indirect_as(out: &mut Vec<u8>, id: Ref, o: &Object, map: RefMap) {
    if !ends_line(out) && !out.is_empty() {
        out.push(b'\n');
    }
    push_int(out, id.num as i64);
    push_int(out, id.generation as i64);
    out.extend_from_slice(b" obj\n");
    match o {
        Object::Stream(s) => {
            push_dict(out, &s.dict, Some(s.data.len()), map);
            out.extend_from_slice(b"\nstream\n");
            out.extend_from_slice(&s.data);
            out.extend_from_slice(b"\nendstream");
        }
        o => push_object_as(out, o, map),
    }
    out.extend_from_slice(b"\nendobj\n");
}

// ---------------------------------------------------------------------------------------------
// Encryption of what's written

/// Whether a stream's data is written unencrypted (cross-reference streams, metadata when the
/// handler leaves it clear).
fn stream_exempt(sec: &Security, d: &Dict) -> bool {
    d.has_type(b"XRef") || (d.has_type(b"Metadata") && !sec.encrypt_metadata)
}

fn encrypt_object(sec: &Security, id: Ref, o: &Object, rng: &mut Rng) -> Object {
    match o {
        Object::String(s) => Object::String(sec.encrypt(id, sec.strings, s, rng)),
        Object::Array(a) => Object::Array(a.iter().map(|o| encrypt_object(sec, id, o, rng)).collect()),
        Object::Dict(d) => Object::Dict(encrypt_dict(sec, id, d, rng)),
        Object::Stream(s) => {
            let mut dict = encrypt_dict(sec, id, &s.dict, rng);
            // A crypt filter left in the chain (a file read without its handler) names one this
            // encryption doesn't have: every stream is encrypted the one way here.
            crate::document::take_crypt_filter(&mut dict);
            let method = if stream_exempt(sec, &s.dict) {
                Method::None
            } else if s.dict.has_type(b"EmbeddedFile") {
                sec.embedded_files
            } else {
                sec.streams
            };
            Object::from(Stream::new(dict, sec.encrypt(id, method, &s.data, rng)))
        }
        o => o.clone(),
    }
}

fn encrypt_dict(sec: &Security, id: Ref, d: &Dict, rng: &mut Rng) -> Dict {
    let sig = matches!(d.get_name(b"Type"), Some(b"Sig" | b"DocTimeStamp")) && d.contains(b"ByteRange");
    d.iter()
        .map(|(k, v)| (k.clone(), if sig && k.as_bytes() == b"Contents" { v.clone() } else { encrypt_object(sec, id, v, rng) }))
        .collect()
}

// ---------------------------------------------------------------------------------------------
// Cross-reference sections

/// Groups sorted entries into runs of consecutive object numbers.
fn subsections(entries: &[(u32, Entry)]) -> Vec<(u32, &[(u32, Entry)])> {
    let mut out = Vec::new();
    let mut start = 0;
    for i in 1..=entries.len() {
        if i == entries.len() || entries[i].0 != entries[i - 1].0 + 1 {
            out.push((entries[start].0, &entries[start..i]));
            start = i;
        }
    }
    out
}

fn push_table(out: &mut Vec<u8>, entries: &[(u32, Entry)], trailer: &Dict) {
    out.extend_from_slice(b"xref\n");
    for (first, run) in subsections(entries) {
        out.extend_from_slice(format!("{first} {}\n", run.len()).as_bytes());
        for (_, e) in run {
            let line = match *e {
                Entry::Free { next, generation } => format!("{next:010} {generation:05} f\r\n"),
                Entry::InFile { offset, generation } => format!("{offset:010} {generation:05} n\r\n"),
                Entry::InStream { .. } => unreachable!("object stream entries need a cross-reference stream"),
            };
            out.extend_from_slice(line.as_bytes());
        }
    }
    out.extend_from_slice(b"trailer\n");
    push_dict(out, trailer, None, &same);
    out.push(b'\n');
}

/// Bytes needed for `v` (at least 1).
fn width(v: u64) -> usize {
    (8 - (v.leading_zeros() / 8) as usize).max(1)
}

/// A cross-reference stream object (`id`, whose own entry is added) holding `entries`, with the
/// trailer keys in its dictionary. Rows are Flate-compressed with the PNG Up predictor.
fn xref_stream(id: Ref, offset: u64, entries: &[(u32, Entry)], trailer: &Dict) -> Object {
    let mut entries = entries.to_vec();
    entries.push((id.num, Entry::InFile { offset, generation: 0 }));
    entries.sort_by_key(|e| e.0);
    let fields = |e: &Entry| match *e {
        Entry::Free { next, generation } => (0u64, next as u64, generation as u64),
        Entry::InFile { offset, generation } => (1, offset, generation as u64),
        Entry::InStream { stream, index } => (2, stream as u64, index as u64),
    };
    let w2 = entries.iter().map(|(_, e)| width(fields(e).1)).max().unwrap_or(1);
    let w3 = entries.iter().map(|(_, e)| fields(e).2).max().map_or(1, width);
    let row = 1 + w2 + w3;
    let mut rows = Vec::with_capacity(entries.len() * (row + 1));
    let mut prev = vec![0u8; row];
    for (_, e) in &entries {
        let (a, b, c) = fields(e);
        let mut r = vec![a as u8];
        r.extend_from_slice(&b.to_be_bytes()[8 - w2..]);
        r.extend_from_slice(&c.to_be_bytes()[8 - w3..]);
        rows.push(2);
        rows.extend(r.iter().zip(&prev).map(|(x, p)| x.wrapping_sub(*p)));
        prev = r;
    }
    let mut d = Dict::new();
    d.set(b"Type", name(b"XRef"));
    for (k, v) in trailer.iter() {
        d.set(k.clone(), v.clone());
    }
    d.set(b"W", Object::Array(vec![Object::Int(1), Object::from(w2), Object::from(w3)]));
    let index: Vec<Object> =
        subsections(&entries).iter().flat_map(|(first, run)| [Object::from(*first), Object::from(run.len())]).collect();
    d.set(b"Index", Object::Array(index));
    d.set(b"Filter", name(b"FlateDecode"));
    d.set(b"DecodeParms", Object::Dict([(&b"Predictor"[..], Object::Int(12)), (b"Columns", Object::from(row))].into_iter().collect()));
    Object::from(Stream::new(d, flate_encode(&rows)))
}

/// Writes `objects` (numbered) packed into object stream `stream_num`.
fn push_object_stream(
    out: &mut Vec<u8>,
    entries: &mut Vec<(u32, Entry)>,
    objects: &[(u32, Arc<Object>)],
    stream_num: u32,
    security: Option<&Security>,
    rng: &mut Rng,
    map: RefMap,
) {
    let mut header = Vec::new();
    let mut body = Vec::new();
    for (i, (num, obj)) in objects.iter().enumerate() {
        push_int(&mut header, *num as i64);
        push_int(&mut header, body.len() as i64);
        push_object_as(&mut body, obj, map);
        body.push(b'\n');
        entries.push((*num, Entry::InStream { stream: stream_num, index: i as u32 }));
    }
    header.push(b'\n');
    let mut d = Dict::new();
    d.set(b"Type", name(b"ObjStm"));
    d.set(b"N", objects.len());
    d.set(b"First", header.len());
    d.set(b"Filter", name(b"FlateDecode"));
    header.extend_from_slice(&body);
    let stream = Object::from(Stream::new(d, flate_encode(&header)));
    let id = Ref::new(stream_num, 0);
    entries.push((stream_num, Entry::InFile { offset: out.len() as u64, generation: 0 }));
    match security {
        Some(s) => push_indirect(out, id, &encrypt_object(s, id, &stream, rng)),
        None => push_indirect(out, id, &stream),
    }
}

fn ends_line(out: &[u8]) -> bool {
    matches!(out.last(), Some(b'\n' | b'\r'))
}

fn push_tail(out: &mut Vec<u8>, start: usize) {
    out.extend_from_slice(format!("startxref\n{start}\n%%EOF\n").as_bytes());
}

/// The file identifier's second part (section 14.4): 16 bytes that follow from what was written,
/// so the same document gives the same file and any change gives another identifier. Nothing
/// derives keys from it, so it needn't resist forgery: four independent multiply lanes run at
/// memory speed, where a cryptographic digest of a large file took a tenth of the save.
fn id_part(bytes: &[u8]) -> Object {
    const K: [u64; 4] = [0x9E37_79B9_7F4A_7C15, 0xC2B2_AE3D_27D4_EB4F, 0x1656_67B1_9E37_79F9, 0xD6E8_FEB8_6659_FD93];
    let mut lanes = K;
    let mut absorb = |block: &[u8; 32]| {
        for (lane, (word, k)) in lanes.iter_mut().zip(block.as_chunks::<8>().0.iter().zip(K)) {
            *lane = (*lane ^ u64::from_le_bytes(*word)).wrapping_mul(k | 1).rotate_left(29);
        }
    };
    let (blocks, rest) = bytes.as_chunks::<32>();
    blocks.iter().for_each(&mut absorb);
    let mut last = [0u8; 32];
    last[..rest.len()].copy_from_slice(rest);
    absorb(&last);
    let mut length = [0u8; 32];
    length[..8].copy_from_slice(&(bytes.len() as u64).to_le_bytes());
    absorb(&length);
    let mix = |mut x: u64| {
        x ^= x >> 32;
        x = x.wrapping_mul(K[0]);
        x ^= x >> 29;
        x = x.wrapping_mul(K[3]);
        x ^ (x >> 32)
    };
    let a = mix(lanes[0] ^ lanes[2].rotate_left(17) ^ mix(lanes[1]));
    let b = mix(lanes[3] ^ lanes[1].rotate_left(43) ^ mix(lanes[2] ^ a));
    let mut id = a.to_le_bytes().to_vec();
    id.extend_from_slice(&b.to_le_bytes());
    Object::String(id)
}

impl Document {
    /// The original file with an incremental update appended: only the changed, new and deleted
    /// objects and a new cross-reference section (a stream when the file's newest section is
    /// one, else a table), whose trailer points back to the original's. The original bytes stay
    /// an unchanged prefix. Encrypted files stay encrypted the same way; changing the
    /// encryption needs a full rewrite. In a file that had to be repaired, a missing or damaged
    /// catalog or page tree is rebuilt in the update (as [`Document::save_full`] does), so the
    /// file reopens from its new table and shows the same pages.
    pub fn save_incremental(&self) -> Result<Vec<u8>> {
        let source = self.source.as_ref().ok_or(Error::NeedsFullRewrite)?;
        if source.xref().repaired
            && let Some(fixed) = self.tidied_for_writing()?
        {
            return fixed.write_incremental();
        }
        self.write_incremental()
    }

    fn write_incremental(&self) -> Result<Vec<u8>> {
        let source = self.source.as_ref().ok_or(Error::NeedsFullRewrite)?;
        let original: &[u8] = (*source.data).as_ref();
        let xref = source.xref();
        let trailer = self.trailer();
        if trailer.get(b"Encrypt") != xref.trailer.get(b"Encrypt") {
            return Err(Error::NeedsFullRewrite);
        }
        let mut out = original.to_vec();
        if !ends_line(&out) {
            out.push(b'\n');
        }
        let appended_from = out.len();
        let sec = source.security.as_ref();
        let mut rng = Rng::new(&sec.map(|s| s.update_seed(original.len() as u64)).unwrap_or_default());
        let mut entries: Vec<(u32, Entry)> = Vec::new();
        let mut freed = Vec::new();
        let mut write = |out: &mut Vec<u8>, entries: &mut Vec<(u32, Entry)>, num: u32, generation: u16, o: &Object| {
            let id = Ref::new(num, generation);
            entries.push((num, Entry::InFile { offset: out.len() as u64, generation }));
            match sec {
                Some(s) if source.encrypt_ref.is_none_or(|r| r.num != num) => push_indirect(out, id, &encrypt_object(s, id, o, &mut rng)),
                _ => push_indirect(out, id, o),
            }
        };
        // An object whose definition runs to the end of the original (a stream cut off, a
        // string never closed) would read on into the update, and a stream whose `/Length` is
        // wrong reads wrong in other readers: such objects go into it as they read now. A file
        // that had to be repaired is checked whole; in any other, only damage the reading so far
        // met is known.
        let carried = self.objects_to_carry(original, xref.repaired);
        for &num in &carried {
            let generation = self.generation_of(Ref::new(num, 0));
            let o = self.get(Ref::new(num, generation)).unwrap_or_else(|_| Arc::new(Object::Null));
            write(&mut out, &mut entries, num, generation, &o);
        }
        for (&num, change) in &self.overlay.objects {
            match change {
                Change::Set(o, generation) => write(&mut out, &mut entries, num, *generation, o),
                Change::Delete => {
                    let generation = match xref.entries.get(num) {
                        Some(Entry::InFile { generation, .. }) => *generation,
                        _ => 0,
                    };
                    freed.push((num, generation.saturating_add(1)));
                }
            }
        }
        // Freed objects, linked from object 0 in increasing order (section 7.5.4).
        if !freed.is_empty() {
            freed.sort_unstable();
            entries.push((0, Entry::Free { next: freed[0].0, generation: 65535 }));
            for (i, &(num, generation)) in freed.iter().enumerate() {
                entries.push((num, Entry::Free { next: freed.get(i + 1).map_or(0, |f| f.0), generation }));
            }
        }
        // A file whose table had to be rebuilt gets a complete section (its old ones can't be
        // trusted) and no /Prev.
        let complete = xref.repaired;
        if complete {
            for (num, e) in xref.entries.iter() {
                if num != 0 && !self.overlay.objects.contains_key(&num) && carried.binary_search(&num).is_err() {
                    entries.push((num, e));
                }
            }
            if !entries.iter().any(|e| e.0 == 0) {
                entries.push((0, Entry::Free { next: 0, generation: 65535 }));
            }
        }
        entries.sort_by_key(|e| e.0);
        let use_stream = xref.kind == Some(SectionKind::Stream) || entries.iter().any(|(_, e)| matches!(e, Entry::InStream { .. }));
        let xref_num = self.overlay.next;
        let size = if use_stream { xref_num + 1 } else { xref_num };
        let mut t = Dict::new();
        t.set(b"Size", size.max(xref.size()));
        if !complete {
            t.set(b"Prev", xref.start as i64);
        }
        for key in [&b"Root"[..], b"Info", b"Encrypt"] {
            if let Some(v) = trailer.get(key) {
                t.set(key, v.clone());
            }
        }
        let new_id = id_part(&out[appended_from..]);
        // The first identifier never changes; an encrypted file's key was derived with it (an
        // empty one when the file had none).
        let first = match trailer.get_array(b"ID").and_then(|a| a.first()).filter(|o| o.as_string().is_some()) {
            Some(id) => id.clone(),
            None if sec.is_some() => Object::String(Vec::new()),
            None => new_id.clone(),
        };
        t.set(b"ID", Object::Array(vec![first, new_id]));
        let start = out.len();
        if use_stream {
            let id = Ref::new(xref_num, 0);
            push_indirect(&mut out, id, &xref_stream(id, start as u64, &entries, &t));
        } else {
            push_table(&mut out, &entries, &t);
        }
        push_tail(&mut out, start);
        Ok(out)
    }

    /// The whole document written anew: only the objects reachable from the trailer's `/Root`
    /// and `/Info`, numbered from 1 in the order they're reached; references to missing or
    /// unreadable objects become null. A missing or damaged catalog or page tree is rebuilt
    /// around the pages the reader found, and tree nodes whose `/Kids`, `/Count` or `/Parent`
    /// say otherwise than the reader read are corrected. Earlier revisions, unused objects and
    /// the old encryption don't survive.
    pub fn save_full(&self, options: &WriteOptions) -> Result<Vec<u8>> {
        if let Some(fixed) = self.tidied_for_writing()? {
            return fixed.write_full(options);
        }
        self.write_full(options)
    }

    /// The file's objects (not changed in the overlay) whose definition runs to the end of
    /// `original`, streams whose `/Length` is wrong, and (checking every object) objects that
    /// can't be read; with the objects inside those that are object streams; in increasing
    /// order. Without `every`, only among the objects read so far.
    fn objects_to_carry(&self, original: &[u8], every: bool) -> Vec<u32> {
        let Some(source) = &self.source else { return Vec::new() };
        let xref = source.xref();
        let end = original.len() - original.iter().rev().take_while(|&&b| crate::lexer::is_white(b)).count();
        let mut out = source.to_carry.lock().unwrap().clone();
        out.retain(|n| !self.overlay.objects.contains_key(n));
        for (num, e) in xref.entries.iter().filter(|_| every) {
            if let Entry::InFile { offset, .. } = e
                && !self.overlay.objects.contains_key(&num)
            {
                let mut length_of = |r: Ref| self.get(r).ok().and_then(|o| o.as_int());
                let reaches = match usize::try_from(offset).ok().map(|o| parser::indirect(&source.data, o, &mut length_of)) {
                    Some(Ok(ind)) => ind.end >= end || ind.length_repaired,
                    _ => true,
                };
                if reaches {
                    out.insert(num);
                }
            }
        }
        let streams = out.clone();
        for (num, e) in xref.entries.iter() {
            if let Entry::InStream { stream, .. } = e
                && streams.contains(&stream)
                && !self.overlay.objects.contains_key(&num)
            {
                out.insert(num);
            }
        }
        let mut nums: Vec<u32> = out.into_iter().collect();
        nums.sort_unstable();
        nums
    }

    fn write_full(&self, options: &WriteOptions) -> Result<Vec<u8>> {
        let trailer = self.trailer();
        let root = trailer.get_ref(b"Root").ok_or(Error::Malformed("no /Root"))?;
        let info = trailer.get_ref(b"Info").filter(|i| i.num != root.num);
        let mut rng = Rng::new(&options.seed);
        let security = match &options.encryption {
            Encryption::None => None,
            Encryption::Aes256 { user, owner, permissions, encrypt_metadata } => {
                Some(Security::new_aes256(user, owner, *permissions, *encrypt_metadata, &mut rng))
            }
        };
        let use_objstm = options.object_streams;
        let use_stream = use_objstm || options.xref_stream;
        let mut version = self.version();
        if use_stream {
            version = version.max((1, 5));
        }
        if security.is_some() {
            version = version.max((2, 0));
        }

        // The header, and a comment of bytes past 127 marking the file as binary (section 7.5.2).
        let mut out = format!("%PDF-{}.{}\n", version.0, version.1).into_bytes();
        out.extend_from_slice(b"%\xE2\xE3\xCF\xD3\n");
        // One pass, breadth first from the catalog and the information dictionary: a reference
        // gets the next number when it is first met, and each object is written when its turn
        // comes, so every object is read once and a large document isn't held whole. An object
        // no repair could read is written as null, which is what a reference to it means.
        let mut numbers: NumMap<u32, u32> = NumMap::default();
        let mut queue: VecDeque<Ref> = VecDeque::new();
        let mut next = 1;
        let xref = self.source_xref();
        let defines = |num: u32| self.defines(num, xref.as_deref());
        // A reference to nothing stays out of the numbering: it is written as null.
        let meet = |r: Ref, numbers: &mut NumMap<u32, u32>, queue: &mut VecDeque<Ref>, next: &mut u32| {
            if !numbers.contains_key(&r.num) && defines(r.num) {
                numbers.insert(r.num, *next);
                *next += 1;
                queue.push_back(r);
            }
        };
        if !defines(root.num) {
            return Err(Error::Malformed("/Root is missing"));
        }
        meet(root, &mut numbers, &mut queue, &mut next);
        if let Some(i) = info {
            meet(i, &mut numbers, &mut queue, &mut next);
        }
        let mut info_found = false;
        let mut entries: Vec<(u32, Entry)> = vec![(0, Entry::Free { next: 0, generation: 65535 })];
        let mut packed: Vec<(u32, Arc<Object>)> = Vec::new();
        while let Some(r) = queue.pop_front() {
            let num = numbers[&r.num];
            let mut obj = self.get(r).unwrap_or_else(|_| Arc::new(Object::Null));
            if r == root && obj.is_null() {
                return Err(Error::Malformed("/Root is missing"));
            }
            if Some(r) == info {
                info_found = !obj.is_null();
            }
            obj.for_each_ref(&mut |c| meet(c, &mut numbers, &mut queue, &mut next));
            if options.compress
                && let Object::Stream(s) = &*obj
                && !s.dict.contains(b"Filter")
                && !s.dict.has_type(b"Metadata")
            {
                let z = flate_encode(&s.data);
                if z.len() < s.data.len() {
                    let mut dict = s.dict.clone();
                    dict.set(b"Filter", name(b"FlateDecode"));
                    dict.remove(b"DecodeParms");
                    obj = Arc::new(Object::from(Stream::new(dict, z)));
                }
            }
            let renumber = |r: Ref| numbers.get(&r.num).map(|&n| Ref::new(n, 0));
            if use_objstm && !matches!(*obj, Object::Stream(_)) {
                packed.push((num, obj));
                if packed.len() == OBJECTS_PER_STREAM {
                    push_object_stream(&mut out, &mut entries, &packed, next, security.as_ref().map(|s| &s.0), &mut rng, &renumber);
                    packed.clear();
                    next += 1;
                }
                continue;
            }
            let id = Ref::new(num, 0);
            entries.push((num, Entry::InFile { offset: out.len() as u64, generation: 0 }));
            match &security {
                Some((s, _)) => push_indirect_as(&mut out, id, &encrypt_object(s, id, &obj, &mut rng), &renumber),
                None => push_indirect_as(&mut out, id, &obj, &renumber),
            }
        }
        if !packed.is_empty() {
            let renumber = |r: Ref| numbers.get(&r.num).map(|&n| Ref::new(n, 0));
            push_object_stream(&mut out, &mut entries, &packed, next, security.as_ref().map(|s| &s.0), &mut rng, &renumber);
            next += 1;
        }
        let mut t = Dict::new();
        let encrypt_num = security.as_ref().map(|(_, d)| {
            let id = Ref::new(next, 0);
            entries.push((next, Entry::InFile { offset: out.len() as u64, generation: 0 }));
            push_indirect(&mut out, id, &Object::Dict(d.clone()));
            next += 1;
            id
        });
        let xref_num = next;
        t.set(b"Size", if use_stream { xref_num + 1 } else { xref_num });
        t.set(b"Root", Ref::new(1, 0));
        if let Some(i) = info.filter(|_| info_found) {
            t.set(b"Info", Ref::new(numbers[&i.num], 0));
        }
        if let Some(e) = encrypt_num {
            t.set(b"Encrypt", e);
        }
        let new_id = id_part(&out);
        let first = self
            .trailer()
            .get_array(b"ID")
            .and_then(|a| a.first())
            .filter(|o| o.as_string().is_some())
            .cloned()
            .unwrap_or_else(|| new_id.clone());
        t.set(b"ID", Object::Array(vec![first, new_id]));
        entries.sort_by_key(|e| e.0);
        let start = out.len();
        if use_stream {
            let id = Ref::new(xref_num, 0);
            push_indirect(&mut out, id, &xref_stream(id, start as u64, &entries, &t));
        } else {
            push_table(&mut out, &entries, &t);
        }
        push_tail(&mut out, start);
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::pages_file;
    use crate::pages::tests::{check_tree, form_file, nested_file, page_labels};
    use crate::parser::Parser;

    fn round_trip(o: &Object) -> Object {
        let mut out = Vec::new();
        push_object(&mut out, o);
        Parser::new(&out).object().unwrap()
    }

    #[test]
    fn syntax_round_trips() {
        let strings: [&[u8]; 6] = [b"plain", b"(nested) \\ back", b"\n\r\t\x08\x0c", b"\x00\x01\x02\xff\xfe", b"caf\xe9", b""];
        for s in strings {
            assert_eq!(round_trip(&Object::String(s.to_vec())), Object::String(s.to_vec()));
        }
        for n in [&b"Name"[..], b"A B", b"#", b"()<>[]{}/%", b"\x00\xff", b""] {
            assert_eq!(round_trip(&name(n)), name(n));
        }
        for r in [0.0, -0.5, 1.0, 3.25, 1e-7, 123456789.125, -1e12, f64::MIN_POSITIVE] {
            assert_eq!(round_trip(&Object::Real(r)), Object::Real(r), "{r}");
        }
        assert_eq!(format_real(f64::NAN), "0.0");
        let d: Dict = [
            (
                &b"A"[..],
                Object::Array(vec![
                    Object::Int(1),
                    Object::Ref(Ref::new(2, 3)),
                    Object::Bool(false),
                    Object::Null,
                    name(b"N"),
                    Object::Int(-4),
                ]),
            ),
            (b"B", Object::Dict(Dict::new())),
        ]
        .into_iter()
        .collect();
        let mut out = Vec::new();
        push_object(&mut out, &Object::Dict(d.clone()));
        assert_eq!(out, b"<</A[1 2 3 R false null/N -4]/B<<>>>>");
        assert_eq!(round_trip(&Object::Dict(d)).as_dict().unwrap().get_array(b"A").unwrap().len(), 6);
        // The empty name doesn't swallow what follows it.
        let d: Dict = [(&b""[..], Object::Ref(Ref::new(24, 0))), (b"x", name(b""))].into_iter().collect();
        assert_eq!(round_trip(&Object::Dict(d.clone())), Object::Dict(d));
        assert_eq!(round_trip(&Object::Array(vec![name(b""), Object::Int(5)])), Object::Array(vec![name(b""), Object::Int(5)]));
        assert_eq!(width(0), 1);
        assert_eq!(width(255), 1);
        assert_eq!(width(256), 2);
        assert_eq!(width(u64::MAX), 8);
    }

    #[test]
    fn indirect_stream_length_is_the_data() {
        let mut out = Vec::new();
        let mut d = Dict::new();
        d.set(b"Length", Ref::new(9, 0));
        push_indirect(&mut out, Ref::new(3, 0), &Object::from(Stream::new(d, b"abc".to_vec())));
        assert_eq!(out, b"3 0 obj\n<</Length 3>>\nstream\nabc\nendstream\nendobj\n");
    }

    /// An incremental update keeps the original as a prefix and reads back with the edits.
    #[test]
    fn identifier_follows_every_byte() {
        let base: Vec<u8> = (0..1000u32).map(|i| (i * 7 + 3) as u8).collect();
        let id = |b: &[u8]| id_part(b).as_string().unwrap().to_vec();
        let mut seen = std::collections::HashSet::new();
        assert_eq!(id(&base), id(&base.clone()));
        assert_eq!(id(&base).len(), 16);
        seen.insert(id(&base));
        // Every one-bit change, in whole blocks and in the tail.
        for at in [0, 1, 31, 32, 500, 959, 960, 990, 999] {
            for bit in [0, 7] {
                let mut b = base.clone();
                b[at] ^= 1 << bit;
                assert!(seen.insert(id(&b)), "byte {at} bit {bit}");
            }
        }
        // Zeros appended, or the tail cut: other lengths, other identifiers.
        for len in [0, 1, 32, 999, 1001, 1024] {
            let mut b = base.clone();
            b.resize(len, 0);
            assert!(seen.insert(id(&b)), "length {len}");
        }
    }

    #[test]
    fn incremental_prefix_and_read_back() {
        let original = nested_file();
        let mut doc = Document::open(original.clone(), "").unwrap();
        doc.rotate_page(0, 90).unwrap();
        doc.remove_page(5).unwrap();
        doc.move_page(4, 0).unwrap();
        let out = doc.save_incremental().unwrap();
        assert!(out.starts_with(&original));
        let back = Document::open(out.clone(), "").unwrap();
        assert!(!back.repaired());
        assert_eq!(page_labels(&back), ["Page 5", "Page 1", "Page 2", "Page 3", "Page 4"]);
        assert_eq!(back.page(1).unwrap().rotate, 90);
        check_tree(&back);
        // The deleted page is free in the new section.
        assert!(back.get(Ref::new(16, 0)).unwrap().is_null());
        let ids = back.trailer().get_array(b"ID").unwrap().to_vec();
        assert_eq!(ids.len(), 2);
        // A second update chains to the first.
        let mut again = back.clone();
        again.rotate_page(0, 180).unwrap();
        let out2 = again.save_incremental().unwrap();
        assert!(out2.starts_with(&out));
        let back2 = Document::open(out2, "").unwrap();
        assert_eq!(back2.page(0).unwrap().rotate, 270);
        assert_eq!(back2.trailer().get_array(b"ID").unwrap()[0], ids[0]);
        // Saving is deterministic.
        assert_eq!(doc.save_incremental().unwrap(), out);
        // No edits: just a new empty section.
        let untouched = Document::open(original.clone(), "").unwrap().save_incremental().unwrap();
        assert!(untouched.starts_with(&original));
        assert_eq!(Document::open(untouched, "").unwrap().page_count().unwrap(), 6);
        assert_eq!(Document::new().save_incremental().unwrap_err(), Error::NeedsFullRewrite);
    }

    #[test]
    fn incremental_keeps_stream_sections() {
        // A file whose newest section is a stream gets a stream section.
        let doc = Document::open(nested_file(), "").unwrap();
        let full = doc.save_full(&WriteOptions { object_streams: true, ..WriteOptions::default() }).unwrap();
        let mut d = Document::open(full.clone(), "").unwrap();
        assert_eq!(d.xref_kind(), Some(SectionKind::Stream));
        d.rotate_page(2, 90).unwrap();
        let out = d.save_incremental().unwrap();
        assert!(out.starts_with(&full));
        let back = Document::open(out, "").unwrap();
        assert_eq!(back.xref_kind(), Some(SectionKind::Stream));
        assert_eq!(back.page(2).unwrap().rotate, 90);
        assert_eq!(page_labels(&back), page_labels(&doc));
    }

    #[test]
    fn full_rewrite_variants() {
        let doc = Document::open(form_file(), "").unwrap();
        let labels = page_labels(&doc);
        let plain = doc.save_full(&WriteOptions::default()).unwrap();
        assert!(plain.starts_with(b"%PDF-1.4\n%\xE2\xE3\xCF\xD3\n"));
        let variants = [
            WriteOptions { object_streams: true, ..WriteOptions::default() },
            WriteOptions { xref_stream: true, compress: true, ..WriteOptions::default() },
            WriteOptions {
                object_streams: true,
                compress: true,
                encryption: Encryption::Aes256 {
                    user: "u".into(),
                    owner: "o".into(),
                    permissions: Permissions(Permissions::PRINT),
                    encrypt_metadata: true,
                },
                seed: b"seed".to_vec(),
                ..WriteOptions::default()
            },
        ];
        for opts in [WriteOptions::default()].into_iter().chain(variants) {
            let out = doc.save_full(&opts).unwrap();
            assert_eq!(out, doc.save_full(&opts).unwrap(), "deterministic");
            let pw = if opts.encryption == Encryption::None { "" } else { "u" };
            let back = Document::open(out.clone(), pw).unwrap();
            assert!(!back.repaired());
            assert_eq!(page_labels(&back), labels);
            check_tree(&back);
            assert_eq!(back.form_fields().unwrap().len(), 2);
            if opts.encryption != Encryption::None {
                assert_eq!(Document::open(out.clone(), "").err(), Some(Error::Password));
                assert!(Document::open(out.clone(), "o").unwrap().security().unwrap().owner);
                assert_eq!(back.version(), (2, 0));
            }
            // Rewriting the rewrite gives the same bytes (numbering is already in reach order).
            if opts.encryption == Encryption::None && !opts.compress {
                assert_eq!(back.save_full(&opts).unwrap().len(), out.len());
            }
        }
    }

    #[test]
    fn encryption_drops_crypt_filters_it_does_not_have() {
        // A stream still naming a crypt filter (its file read without the handler that had it):
        // under AES-256 it is encrypted like every other and reads back the same.
        let mut doc = Document::open(pages_file(1), "").unwrap();
        let mut dict = Dict::new();
        dict.set(b"Filter", Object::Array(vec![name(b"Crypt"), name(b"ASCIIHexDecode")]));
        dict.set(b"DecodeParms", Object::Array(vec![Object::Dict([(&b"Name"[..], name(b"RC4CF"))].into_iter().collect()), Object::Null]));
        let s = doc.add(Object::from(Stream::new(dict, b"414243>".to_vec())));
        doc.update_dict(doc.page_ids().unwrap()[0], |d| d.set(b"Extra", s)).unwrap();
        let aes = Encryption::Aes256 { user: String::new(), owner: "o".into(), permissions: Permissions::ALL, encrypt_metadata: true };
        let out = doc.save_full(&WriteOptions { encryption: aes, seed: vec![3], ..WriteOptions::default() }).unwrap();
        let back = Document::open(out, "").unwrap();
        let page = back.get(back.page_ids().unwrap()[0]).unwrap();
        let o = back.resolve(page.dict().unwrap().get(b"Extra").unwrap()).unwrap();
        let Object::Stream(st) = &o else { panic!("{o:?}") };
        assert_eq!(st.dict.get(b"Filter"), Some(&name(b"ASCIIHexDecode")));
        assert!(!st.dict.contains(b"DecodeParms"));
        assert_eq!(back.decode_stream(st).unwrap().data, b"ABC");
    }

    #[test]
    fn full_rewrite_drops_unreachable_and_dangling() {
        let mut doc = Document::open(pages_file(3), "").unwrap();
        doc.remove_page(1).unwrap();
        let orphan = doc.add(Object::String(b"nobody points here".to_vec()));
        let page = doc.page_ids().unwrap()[0];
        doc.update_dict(page, |d| d.set(b"Dangling", Ref::new(999, 0))).unwrap();
        let out = doc.save_full(&WriteOptions::default()).unwrap();
        assert!(crate::parser::find(&out, b"nobody points here", 0).is_none());
        assert!(crate::parser::find(&out, b"Page 2", 0).is_none());
        let back = Document::open(out, "").unwrap();
        assert_eq!(page_labels(&back), ["Page 1", "Page 3"]);
        assert_eq!(back.get(back.page_ids().unwrap()[0]).unwrap().dict().unwrap().get(b"Dangling"), Some(&Object::Null));
        let _ = orphan;
        // A new document writes too.
        let mut fresh = Document::new();
        fresh.insert_page(0, [(&b"MediaBox"[..], crate::pages::LETTER.to_object())].into_iter().collect()).unwrap();
        let out = fresh.save_full(&WriteOptions::default()).unwrap();
        assert_eq!(Document::open(out, "").unwrap().page_count().unwrap(), 1);
    }

    #[test]
    fn incremental_update_of_a_cut_file_reads_as_before() {
        // Cut inside a stream: no cross-reference or trailer. Object 2 refers to object 9, whose
        // definition is gone. The second file has lost its catalog too.
        let tail = b"2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1/Extra 9 0 R>> endobj\n\
            3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]/Contents 4 0 R>> endobj\n\
            4 0 obj <</Length 100>> stream\nabcdef";
        let with_catalog = [&b"%PDF-1.4\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n"[..], tail].concat();
        let without = [&b"%PDF-1.4\n"[..], tail].concat();
        for cut in [with_catalog, without] {
            let mut doc = Document::open(cut.clone(), "").unwrap();
            assert!(doc.repaired());
            let data = |d: &Document| match &*d.get(Ref::new(4, 0)).unwrap() {
                Object::Stream(s) => s.data.to_vec(),
                o => panic!("{o:?}"),
            };
            let before = data(&doc);
            // A new object doesn't take the number the dangling reference names.
            assert!(doc.add(Object::Int(1)).num > 9);
            doc.rotate_page(0, 90).unwrap();
            let out = doc.save_incremental().unwrap();
            assert!(out.starts_with(&cut));
            // The cut stream went into the update as it reads: the bytes after it don't join it.
            let back = Document::open(out, "").unwrap();
            assert!(!back.repaired());
            assert_eq!(data(&back), before);
            assert_eq!(*back.get(Ref::new(9, 0)).unwrap(), Object::Null);
            let pages = back.pages().unwrap();
            assert_eq!((pages.len(), pages[0].rotate), (1, 90));
        }
    }

    #[test]
    fn incremental_update_rewrites_streams_whose_length_is_wrong() {
        // Two contents streams, one /Length short and one long; the table is sound.
        let data = crate::document::tests::file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]/Contents[4 0 R 5 0 R]>>",
                b"<</Length 3>>stream\nq 1 0 0 1 0 0 cm Q\nendstream",
                b"<</Length 90>>stream\nBT ET\nendstream",
                b"<</Length 5>>stream\n0 0 m\nendstream",
            ],
            "",
        );
        let read = |d: &Document, n: u32| match &*d.get(Ref::new(n, 0)).unwrap() {
            Object::Stream(s) => (s.data.to_vec(), s.dict.get_int(b"Length")),
            o => panic!("{o:?}"),
        };
        let mut doc = Document::open(data.clone(), "").unwrap();
        assert!(!doc.repaired());
        assert_eq!(read(&doc, 4).0, b"q 1 0 0 1 0 0 cm Q");
        assert_eq!(read(&doc, 5).0, b"BT ET");
        doc.rotate_page(0, 90).unwrap();
        let out = doc.save_incremental().unwrap();
        assert!(out.starts_with(&data));
        let update = &out[data.len()..];
        // The streams read so far whose /Length was wrong are in the update with the right one;
        // the sound stream, and the one not read, aren't.
        let back = Document::open(out.clone(), "").unwrap();
        assert_eq!(read(&back, 4), (b"q 1 0 0 1 0 0 cm Q".to_vec(), Some(18)));
        assert_eq!(read(&back, 5), (b"BT ET".to_vec(), Some(5)));
        assert!(update.windows(8).any(|w| w == b"4 0 obj\n") && update.windows(8).any(|w| w == b"5 0 obj\n"));
        assert!(!update.windows(8).any(|w| w == b"6 0 obj\n"));
        // A file that had to be repaired is checked whole.
        let cut = [&data[..data.windows(4).rposition(|w| w == b"xref").unwrap()], b"%%EOF\n"].concat();
        let doc = Document::open(cut.clone(), "").unwrap();
        assert!(doc.repaired());
        let out = doc.save_incremental().unwrap();
        let update = &out[cut.len()..];
        assert!(update.windows(8).any(|w| w == b"4 0 obj\n") && update.windows(8).any(|w| w == b"5 0 obj\n"));
        assert_eq!(read(&Document::open(out, "").unwrap(), 5), (b"BT ET".to_vec(), Some(5)));
    }

    #[test]
    fn rewrites_correct_a_tree_that_says_otherwise() {
        // Junk and a page listed twice in `/Kids`, counts that don't add up, a node without
        // `/Parent`, a page whose `/Parent` is another node and one whose `/Type` is damaged.
        let data = crate::document::tests::file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[3 0 R 4 0 R 9 0 0 null 3 0 R 5 0 R]/Count 10>>",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>",
                b"<</Type/Pages/Kids[6 0 R]/Count 5>>",
                b"<</Type/Pagex/Parent 9 0 R/MediaBox[0 0 30 30]>>",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 20 20]/Contents[7 0 R 9 0 R 3 0 R]>>",
                b"<</Length 0>>stream\n\nendstream",
            ],
            "",
        );
        let doc = Document::open(data, "").unwrap();
        let widths = |d: &Document| d.pages().unwrap().iter().map(|p| p.media_box.width()).collect::<Vec<_>>();
        assert_eq!(widths(&doc), [10.0, 20.0, 10.0, 30.0]);
        let back = Document::open(doc.save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        assert_eq!(widths(&back), [10.0, 20.0, 10.0, 30.0]);
        check_tree(&back);
        // Contents that are missing or not streams are left out.
        let page = back.get(back.page_ids().unwrap()[1]).unwrap();
        let contents = page.dict().unwrap().get_array(b"Contents").unwrap();
        assert_eq!(contents.len(), 1);
        assert!(matches!(*back.get(contents[0].as_ref().unwrap()).unwrap(), Object::Stream(_)));
        assert!(back.tidied_for_writing().unwrap().is_none());
        // An incremental update of a file read without repair changes only what was edited.
        let back = Document::open(doc.save_incremental().unwrap(), "").unwrap();
        assert_eq!(widths(&back), [10.0, 20.0, 10.0, 30.0]);
        assert!(!back.is_modified() && back.tidied_for_writing().unwrap().is_some());
        // A tree whose only page can't be read is written empty.
        let data =
            crate::document::tests::file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>", b"(not a page)"], "");
        let back = Document::open(Document::open(data, "").unwrap().save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        assert_eq!(back.page_count().unwrap(), 0);
        let root = back.get(back.pages_root().unwrap()).unwrap();
        assert_eq!((root.dict().unwrap().get_int(b"Count"), root.dict().unwrap().get(b"Kids")), (Some(0), Some(&Object::Array(vec![]))));
        // A page whose dictionary runs into stream data (its `/Contents` a direct dictionary):
        // written as a dictionary whose contents are that data.
        let data = crate::document::tests::file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
                b"<</Type/Page/MediaBox[0 0 10 10]/Contents<</Length 5>>\nstream\n0 0 m\nendstream /Parent 2 0 R>>",
            ],
            "",
        );
        let doc = Document::open(data, "").unwrap();
        assert!(matches!(*doc.get(Ref::new(3, 0)).unwrap(), Object::Stream(_)));
        let back = Document::open(doc.save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        let page = back.get(back.page_ids().unwrap()[0]).unwrap();
        let Object::Dict(d) = &*page else { panic!("{page:?}") };
        assert_eq!(back.page(0).unwrap().media_box.width(), 10.0);
        let Object::Stream(c) = &*back.get(d.get_ref(b"Contents").unwrap()).unwrap() else { panic!() };
        assert_eq!(&*c.data, b"0 0 m");
        // The same for the tree's node: a dictionary, its data dropped.
        let data = crate::document::tests::file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[3 0 R]/Count 1/Length 3>>stream\nabc\nendstream",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>",
            ],
            "",
        );
        let back = Document::open(Document::open(data, "").unwrap().save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        assert!(matches!(*back.get(back.pages_root().unwrap()).unwrap(), Object::Dict(_)));
        assert_eq!(back.page_count().unwrap(), 1);
        // `/Kids` a bare reference to the one page: written as an array.
        let data = crate::document::tests::file(
            &[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids 3 0 R/Count 1>>", b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>"],
            "",
        );
        let back = Document::open(Document::open(data, "").unwrap().save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        let root = back.get(back.pages_root().unwrap()).unwrap();
        assert_eq!(root.dict().unwrap().get_array(b"Kids").map(<[Object]>::len), Some(1));
        // A tree that already says what was read is written as it is.
        assert!(Document::open(nested_file(), "").unwrap().tidied_for_writing().unwrap().is_none());
    }

    #[test]
    fn full_rewrite_rebuilds_a_damaged_catalog_and_tree() {
        // No catalog at all: the pages the reader found get a new catalog and tree.
        let no_catalog = crate::document::tests::file(
            &[b"(not a catalog)", b"<</Type/Page/MediaBox[0 0 10 10]>>", b"<</Type/Page/MediaBox[0 0 20 20]/Rotate 90>>"],
            "",
        );
        // A catalog whose tree root isn't a node.
        let no_tree = crate::document::tests::file(
            &[b"<</Type/Catalog/Pages 2 0 R/Lang(en)>>", b"<</Type/Pages>>", b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 30 30]>>"],
            "",
        );
        for (data, boxes) in [(no_catalog, vec![10.0, 20.0]), (no_tree, vec![30.0])] {
            let doc = Document::open(data, "").unwrap();
            assert!(!doc.page_tree_sound());
            let before = doc.pages().unwrap();
            let back = Document::open(doc.save_full(&WriteOptions::default()).unwrap(), "").unwrap();
            assert!(back.page_tree_sound());
            check_tree(&back);
            let after = back.pages().unwrap();
            assert_eq!(after.iter().map(|p| p.media_box.width()).collect::<Vec<_>>(), boxes);
            assert_eq!(after.iter().map(|p| p.rotate).collect::<Vec<_>>(), before.iter().map(|p| p.rotate).collect::<Vec<_>>());
        }
        let back = Document::open(
            Document::open(
                crate::document::tests::file(
                    &[b"<</Type/Catalog/Pages 2 0 R/Lang(en)>>", b"<</Type/Pages>>", b"<</Type/Page/MediaBox[0 0 30 30]>>"],
                    "",
                ),
                "",
            )
            .unwrap()
            .save_full(&WriteOptions::default())
            .unwrap(),
            "",
        )
        .unwrap();
        // The catalog's other entries stay.
        assert_eq!(back.catalog().unwrap().get(b"Lang"), Some(&Object::String(b"en".to_vec())));
    }
}
