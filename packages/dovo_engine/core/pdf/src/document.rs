//! The document: a lazy object store over the original file (cross-reference, object streams,
//! decryption, repair when an entry turns out wrong) with an edit overlay on top. Reads see the
//! overlay; the writer saves the overlay alone (incremental update) or the whole document.

use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};

use crate::crypt::{Method, Security};
use crate::error::{Error, Result};
use crate::filter::{self, Decoded};
use crate::object::{Dict, NumMap, NumSet, Object, Ref, Stream, name};
use crate::parser::{self, Owner, Parser};
use crate::xref::{self, Entry, SectionKind, Xref};

/// Limits on what one document may make the reader allocate.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    /// Bytes one decoded stream may hold.
    pub stream: usize,
}

impl Default for Limits {
    fn default() -> Limits {
        Limits { stream: 512 << 20 }
    }
}

/// How deep references may chain (a `/Length` that is a reference to a stream whose `/Length`
/// is a reference, objects in an object stream that is in an object stream).
const MAX_LOAD_DEPTH: usize = 16;

/// Objects read from the file kept for reuse, and the decoded object streams' bytes: past these
/// a cache starts over, so reading a large document whole stays within a phone's memory.
const CACHED_OBJECTS: usize = 32 * 1024;
const CACHED_STREAM_BYTES: usize = 32 << 20;

/// Values kept by object number up to a budget of cost; one that would pass it empties the
/// cache first.
struct Cache<T> {
    map: NumMap<u32, Arc<T>>,
    cost: usize,
    budget: usize,
}

impl<T> Cache<T> {
    fn new(budget: usize) -> Cache<T> {
        Cache { map: NumMap::default(), cost: 0, budget }
    }

    fn get(&self, num: u32) -> Option<Arc<T>> {
        self.map.get(&num).cloned()
    }

    /// Keeps `value` (another thread may have read it first: then the first stays).
    fn insert(&mut self, num: u32, value: Arc<T>, cost: usize) {
        if self.map.contains_key(&num) {
            return;
        }
        if self.cost + cost > self.budget {
            self.clear();
        }
        self.map.insert(num, value);
        self.cost += cost;
    }

    fn clear(&mut self) {
        self.map.clear();
        self.cost = 0;
    }
}

/// A decoded object stream: its data and where each object starts.
struct ObjectStream {
    data: Vec<u8>,
    index: Vec<(u32, usize)>,
}

/// The original file and what has been read from it.
pub(crate) struct Source {
    pub(crate) data: Owner,
    pub(crate) xref: RwLock<Arc<Xref>>,
    pub(crate) security: Option<Security>,
    /// The `/Encrypt` dictionary's object, never decrypted.
    pub(crate) encrypt_ref: Option<Ref>,
    cache: Mutex<Cache<Object>>,
    streams: Mutex<Cache<ObjectStream>>,
    /// Whether a repair has been tried after the table proved wrong.
    repaired_late: AtomicBool,
    /// Where the data ends, less trailing white space.
    content_end: usize,
    /// Objects read so far that an incremental update carries, written as they read now: those
    /// whose definition runs to `content_end` (a string never closed, a stream cut off), which
    /// bytes appended after the file would read on into, and streams whose `/Length` is wrong,
    /// which other readers read wrong.
    pub(crate) to_carry: Mutex<NumSet<u32>>,
}

/// An edit recorded on top of the original.
#[derive(Clone, Debug)]
pub(crate) enum Change {
    Set(Arc<Object>, u16),
    Delete,
}

/// Edits on top of the original: changed, new and deleted objects, and the trailer.
#[derive(Clone, Default)]
pub(crate) struct Overlay {
    pub(crate) objects: BTreeMap<u32, Change>,
    pub(crate) trailer: Option<Dict>,
    pub(crate) next: u32,
    /// Shared with the document's copies.
    pub(crate) direct: Arc<DirectKids>,
}

/// Page tree nodes and pages written whole in a `/Kids` array, where the format wants
/// references: each gets an object number the first time a walk meets it, so it reads like any
/// object (the writers make it one). Numbers come after every number the document and its copies
/// use, and new objects' numbers after these.
#[derive(Default)]
pub(crate) struct DirectKids {
    any: AtomicBool,
    inner: Mutex<DirectInner>,
}

#[derive(Default)]
struct DirectInner {
    /// (node, slot in its `/Kids`) → the number given and the dictionary.
    by_place: HashMap<(u32, usize), (u32, Arc<Object>)>,
    objects: NumMap<u32, Arc<Object>>,
    /// No number below this is free.
    next: u32,
}

impl DirectKids {
    fn get(&self, num: u32) -> Option<Arc<Object>> {
        if !self.any.load(Ordering::Acquire) {
            return None;
        }
        self.inner.lock().unwrap().objects.get(&num).cloned()
    }

    /// Marks numbers below `next` as used.
    fn reserve(&self, next: u32) {
        let mut inner = self.inner.lock().unwrap();
        inner.next = inner.next.max(next);
    }
}

/// A PDF document: the original file (if any) and the edits made to it.
#[derive(Clone)]
pub struct Document {
    pub(crate) source: Option<Arc<Source>>,
    pub(crate) overlay: Overlay,
    pub(crate) limits: Limits,
}

/// The error for a table entry that points at an object numbered otherwise.
const RENUMBERED: Error = Error::Malformed("cross-reference entry points at another object");

impl Document {
    /// Opens `data`, decrypting with `password` (tried as user, then owner) when it is
    /// encrypted; the empty password opens most encrypted files that only restrict
    /// permissions.
    pub fn open(data: impl AsRef<[u8]> + Send + Sync + 'static, password: &str) -> Result<Document> {
        Document::open_shared(Arc::new(data), password)
    }

    /// Opens shared data (a memory map, a buffer the platform layer owns).
    pub fn open_shared(data: Owner, password: &str) -> Result<Document> {
        let xref = xref::read(&data)?;
        let content_end = {
            let bytes: &[u8] = (*data).as_ref();
            bytes.len() - bytes.iter().rev().take_while(|&&b| crate::lexer::is_white(b)).count()
        };
        let mut source = Source {
            content_end,
            to_carry: Mutex::new(NumSet::default()),
            data,
            xref: RwLock::new(Arc::new(xref)),
            security: None,
            encrypt_ref: None,
            cache: Mutex::new(Cache::new(CACHED_OBJECTS)),
            streams: Mutex::new(Cache::new(CACHED_STREAM_BYTES)),
            repaired_late: AtomicBool::new(false),
        };
        let trailer = source.xref().trailer.clone();
        if let Some(enc) = trailer.get(b"Encrypt") {
            let (dict, r) = match enc {
                Object::Ref(r) => (source.load(r.num, 0)?.dict().cloned(), Some(*r)),
                Object::Dict(d) => (Some(d.clone()), None),
                _ => (None, None),
            };
            let mut dict = dict.ok_or(Error::Malformed("/Encrypt"))?;
            // The crypt filters may be indirect: the dictionary of them, and each filter.
            let direct = |o: &Object| match o {
                Object::Ref(r) => source.load(r.num, 0).ok().map(|o| (*o).clone()),
                o => Some(o.clone()),
            };
            if let Some(Object::Dict(mut cf)) = dict.get(b"CF").and_then(direct) {
                let filters: Vec<_> = cf.iter().map(|(k, v)| (k.clone(), direct(v))).collect();
                for (k, v) in filters {
                    if let Some(v) = v {
                        cf.set(k, v);
                    }
                }
                dict.set(b"CF", Object::Dict(cf));
            }
            let id0 = trailer.get_array(b"ID").and_then(|a| a.first()).and_then(Object::as_string).unwrap_or(b"");
            source.security = Some(Security::open(&dict, id0, password)?);
            source.encrypt_ref = r;
            source.cache.lock().unwrap().clear();
        }
        if source.xref().repaired {
            source.finish_repair();
        }
        let next = source.xref().size();
        Ok(Document { source: Some(Arc::new(source)), overlay: Overlay { next, ..Overlay::default() }, limits: Limits::default() })
    }

    /// A new, empty document: a catalog and a page tree with no pages.
    pub fn new() -> Document {
        let mut doc = Document { source: None, overlay: Overlay { next: 1, ..Overlay::default() }, limits: Limits::default() };
        let pages = doc.add(Object::Dict(
            [(&b"Type"[..], name(b"Pages")), (b"Kids", Object::Array(Vec::new())), (b"Count", Object::Int(0))].into_iter().collect(),
        ));
        let catalog = doc.add(Object::Dict([(&b"Type"[..], name(b"Catalog")), (b"Pages", Object::Ref(pages))].into_iter().collect()));
        doc.overlay.trailer = Some([(&b"Root"[..], Object::Ref(catalog))].into_iter().collect());
        doc
    }

    /// Sets the limits for streams decoded from now on.
    pub fn set_limits(&mut self, limits: Limits) {
        self.limits = limits;
    }

    /// The object `id` names: the overlay's if it has one, else the file's; null when it is free,
    /// deleted or missing (section 7.3.10). Damage that no repair could read is an error.
    pub fn get(&self, id: Ref) -> Result<Arc<Object>> {
        match self.overlay.objects.get(&id.num) {
            Some(Change::Set(o, _)) => return Ok(o.clone()),
            Some(Change::Delete) => return Ok(Arc::new(Object::Null)),
            None => {}
        }
        if let Some(o) = self.overlay.direct.get(id.num) {
            return Ok(o);
        }
        match &self.source {
            Some(s) => s.load(id.num, 0),
            None => Ok(Arc::new(Object::Null)),
        }
    }

    /// `object`, with a reference followed (through chains of references).
    pub fn resolve(&self, object: &Object) -> Result<Object> {
        let mut o = object.clone();
        for _ in 0..32 {
            match o {
                Object::Ref(r) => o = (*self.get(r)?).clone(),
                other => return Ok(other),
            }
        }
        Err(Error::Limit("references chained too long"))
    }

    /// The dictionary `object` is or refers to (a stream's dictionary too), if it is one.
    pub fn resolve_dict(&self, object: &Object) -> Result<Option<Dict>> {
        Ok(match self.resolve(object)? {
            Object::Dict(d) => Some(d),
            Object::Stream(s) => Some(s.dict),
            _ => None,
        })
    }

    /// The trailer as edited.
    pub fn trailer(&self) -> Dict {
        if let Some(t) = &self.overlay.trailer {
            return t.clone();
        }
        self.source.as_ref().map(|s| s.xref().trailer.clone()).unwrap_or_default()
    }

    /// Sets (or with None removes) a trailer entry, such as `/Info`.
    pub fn set_trailer(&mut self, key: &[u8], value: Option<Object>) {
        let mut t = self.trailer();
        match value {
            Some(v) => t.set(key, v),
            None => {
                t.remove(key);
            }
        }
        self.overlay.trailer = Some(t);
    }

    /// The document catalog.
    pub fn catalog(&self) -> Result<Dict> {
        let root = self.trailer().get(b"Root").cloned().ok_or(Error::Malformed("no /Root"))?;
        let catalog_ref = root.as_ref();
        self.resolve_dict(&root)?.filter(|_| catalog_ref.is_some()).ok_or(Error::Malformed("/Root is not a dictionary"))
    }

    /// The catalog's object.
    pub fn catalog_ref(&self) -> Result<Ref> {
        self.trailer().get_ref(b"Root").ok_or(Error::Malformed("no /Root"))
    }

    /// The PDF version: the header's, raised by the catalog's `/Version`.
    pub fn version(&self) -> (u8, u8) {
        let header = self.source.as_ref().and_then(|s| xref::header_version((*s.data).as_ref())).unwrap_or((1, 7));
        let catalog = self.catalog().ok().and_then(|c| c.get_name(b"Version").map(<[u8]>::to_vec));
        match catalog.as_deref() {
            Some([a @ b'0'..=b'9', b'.', b @ b'0'..=b'9']) => header.max((a - b'0', b - b'0')),
            _ => header,
        }
    }

    /// The opened security handler, when the file is encrypted.
    pub fn security(&self) -> Option<&Security> {
        self.source.as_ref()?.security.as_ref()
    }

    /// Whether the cross-reference had to be rebuilt by scanning the file.
    pub fn repaired(&self) -> bool {
        self.source.as_ref().is_some_and(|s| s.xref().repaired)
    }

    /// How the file's newest cross-reference section is written (None for a new document).
    pub fn xref_kind(&self) -> Option<SectionKind> {
        self.source.as_ref().and_then(|s| s.xref().kind)
    }

    /// The original file's bytes (None for a new document).
    pub fn original(&self) -> Option<&[u8]> {
        self.source.as_ref().map(|s| (*s.data).as_ref())
    }

    /// `stream`'s data with its filters undone (a picture coding is left for the image crate).
    pub fn decode_stream(&self, stream: &Stream) -> Result<Decoded> {
        let chain = filter::chain(&stream.dict, &mut |o| self.resolve(o).unwrap_or(Object::Null))?;
        filter::decode(&stream.data, &chain, self.limits.stream)
    }

    /// Every object number in use (the file's and the overlay's, less deletions), in order.
    pub fn object_numbers(&self) -> Vec<u32> {
        let mut nums: Vec<u32> = match &self.source {
            Some(s) => s.xref().entries.iter().filter(|(_, e)| !matches!(e, Entry::Free { .. })).map(|(n, _)| n).collect(),
            None => Vec::new(),
        };
        nums.retain(|n| !matches!(self.overlay.objects.get(n), Some(Change::Delete)));
        nums.extend(self.overlay.objects.iter().filter(|(_, c)| matches!(c, Change::Set(..))).map(|(&n, _)| n));
        if self.overlay.direct.any.load(Ordering::Acquire) {
            let direct = self.overlay.direct.inner.lock().unwrap();
            nums.extend(direct.objects.keys().filter(|n| !self.overlay.objects.contains_key(n)));
        }
        nums.sort_unstable();
        nums.dedup();
        nums
    }

    // -----------------------------------------------------------------------------------------
    // The edit overlay

    /// Adds a new object and returns its reference.
    pub fn add(&mut self, object: Object) -> Ref {
        let num = self.overlay.next.max(self.overlay.direct.inner.lock().unwrap().next);
        self.overlay.next = num + 1;
        self.overlay.direct.reserve(num + 1);
        self.overlay.objects.insert(num, Change::Set(Arc::new(object), 0));
        Ref::new(num, 0)
    }

    /// Replaces object `id` (its generation stays the file's).
    pub fn set(&mut self, id: Ref, object: Object) {
        let direct = self.is_direct_kid(id);
        self.set_raw(id, object);
        if direct {
            // A page or node written whole in `/Kids`: they become objects, so the change is
            // what every reader sees.
            let _ = self.walk_for_edit();
        }
    }

    pub(crate) fn set_raw(&mut self, id: Ref, object: Object) {
        let generation = self.generation_of(id);
        self.overlay.next = self.overlay.next.max(id.num + 1);
        self.overlay.direct.reserve(id.num + 1);
        self.overlay.objects.insert(id.num, Change::Set(Arc::new(object), generation));
    }

    /// Deletes object `id`: it reads as null, and saving frees it.
    pub fn delete(&mut self, id: Ref) {
        if self.source.as_ref().is_some_and(|s| s.xref().entries.contains(id.num)) || self.overlay.direct.get(id.num).is_some() {
            self.overlay.objects.insert(id.num, Change::Delete);
        } else {
            self.overlay.objects.remove(&id.num);
        }
    }

    /// Changes the dictionary of object `id` (a stream's dictionary too) with `f`.
    pub fn update_dict(&mut self, id: Ref, f: impl FnOnce(&mut Dict)) -> Result<()> {
        let mut o = (*self.get(id)?).clone();
        f(o.dict_mut().ok_or(Error::Invalid("not a dictionary"))?);
        self.set(id, o);
        Ok(())
    }

    /// Whether anything has been edited.
    pub fn is_modified(&self) -> bool {
        !self.overlay.objects.is_empty() || self.overlay.trailer.is_some()
    }

    /// The file's cross-reference, if the document came from one.
    pub(crate) fn source_xref(&self) -> Option<Arc<Xref>> {
        self.source.as_ref().map(|s| s.xref())
    }

    /// The number standing for the dictionary `kid`, met at `slot` in the `/Kids` of `node` (see
    /// [`DirectKids`]): the same one each time the same dictionary is met there.
    pub(crate) fn direct_kid(&self, node: Ref, slot: usize, kid: &Dict) -> Ref {
        let direct = &self.overlay.direct;
        let mut inner = direct.inner.lock().unwrap();
        if let Some((num, o)) = inner.by_place.get(&(node.num, slot))
            && o.dict() == Some(kid)
        {
            return Ref::new(*num, 0);
        }
        let num = inner.next.max(self.overlay.next);
        inner.next = num + 1;
        let o = Arc::new(Object::Dict(kid.clone()));
        inner.by_place.insert((node.num, slot), (num, o.clone()));
        inner.objects.insert(num, o);
        direct.any.store(true, Ordering::Release);
        Ref::new(num, 0)
    }

    /// Whether `id` stands for a dictionary written whole in a `/Kids` array and not yet made an
    /// object of its own in the overlay.
    pub(crate) fn is_direct_kid(&self, id: Ref) -> bool {
        !self.overlay.objects.contains_key(&id.num) && self.overlay.direct.get(id.num).is_some()
    }

    /// Rebuilds the file's cross-reference by scanning, unless that was done already; whether a
    /// new one is in place.
    pub(crate) fn repair_once(&self) -> bool {
        self.source.as_ref().is_some_and(|s| s.repair_late())
    }

    /// Whether object `num` has a definition (in the overlay, or a cross-reference entry in use):
    /// a reference to anything else means null without reading anything.
    pub(crate) fn defines(&self, num: u32, xref: Option<&Xref>) -> bool {
        match self.overlay.objects.get(&num) {
            Some(Change::Set(..)) => true,
            Some(Change::Delete) => false,
            None => {
                xref.is_some_and(|x| matches!(x.entries.get(num), Some(Entry::InFile { .. } | Entry::InStream { .. })))
                    || self.overlay.direct.get(num).is_some()
            }
        }
    }

    pub(crate) fn generation_of(&self, id: Ref) -> u16 {
        if let Some(Change::Set(_, g)) = self.overlay.objects.get(&id.num) {
            return *g;
        }
        match self.source.as_ref().and_then(|s| s.xref().entries.get(id.num).copied()) {
            Some(Entry::InFile { generation, .. }) => generation,
            _ => 0,
        }
    }
}

impl Default for Document {
    fn default() -> Document {
        Document::new()
    }
}

impl Source {
    pub(crate) fn xref(&self) -> Arc<Xref> {
        self.xref.read().unwrap().clone()
    }

    /// Object `num` from the file, decrypted, through the cache.
    fn load(&self, num: u32, depth: usize) -> Result<Arc<Object>> {
        if let Some(o) = self.cache.lock().unwrap().get(num) {
            return Ok(o);
        }
        if depth > MAX_LOAD_DEPTH {
            return Err(Error::Limit("references chained too deep"));
        }
        let o = match self.load_uncached(num, depth, true) {
            Ok(o) => o,
            Err(e) => {
                // The table may be wrong: rebuild it once by scanning, then try again. Where the
                // scan finds no object of this number either, the table's entry stands, and the
                // object it points at is taken though it is numbered otherwise.
                if !self.repair_late() && e != RENUMBERED {
                    return Err(e);
                }
                self.load_uncached(num, depth, false)?
            }
        };
        let o = Arc::new(o);
        self.cache.lock().unwrap().insert(num, o.clone(), 1);
        Ok(o)
    }

    fn load_uncached(&self, num: u32, depth: usize, strict: bool) -> Result<Object> {
        let entry = self.xref().entries.get(num).copied();
        match entry {
            // An older section that couldn't be read may have held it: scan for it, once.
            None if self.xref().incomplete && self.repair_late() => self.load_uncached(num, depth, strict),
            None | Some(Entry::Free { .. }) => Ok(Object::Null),
            Some(Entry::InFile { offset, .. }) => {
                let offset = usize::try_from(offset).map_err(|_| Error::Malformed("offset"))?;
                let mut length_of = |r: Ref| if r.num == num { None } else { self.load(r.num, depth + 1).ok().and_then(|o| o.as_int()) };
                let ind = parser::indirect(&self.data, offset, &mut length_of)?;
                if ind.id.num != num && strict {
                    return Err(RENUMBERED);
                }
                if ind.end >= self.content_end || ind.length_repaired {
                    self.to_carry.lock().unwrap().insert(num);
                }
                let mut o = ind.object;
                if let Some(sec) = &self.security
                    && self.encrypt_ref.is_none_or(|r| r.num != num)
                {
                    decrypt_object(sec, ind.id, &mut o);
                }
                Ok(o)
            }
            Some(Entry::InStream { stream, index }) => {
                let os = self.object_stream(stream, depth + 1)?;
                // The index the table gives, or the object's number found in the stream's header.
                let at = match os.index.get(index as usize) {
                    Some(&(n, at)) if n == num => at,
                    _ => os
                        .index
                        .iter()
                        .find(|&&(n, _)| n == num)
                        .map(|&(_, at)| at)
                        .ok_or(Error::Malformed("object not in its object stream"))?,
                };
                let mut p = Parser::at(&os.data, at);
                match p.object() {
                    Ok(o) => Ok(o),
                    Err(Error::Limit(e)) => Err(Error::Limit(e)),
                    Err(_) => Ok(Object::Null),
                }
            }
        }
    }

    fn object_stream(&self, num: u32, depth: usize) -> Result<Arc<ObjectStream>> {
        if let Some(s) = self.streams.lock().unwrap().get(num) {
            return Ok(s);
        }
        let o = self.load(num, depth)?;
        let Object::Stream(s) = &*o else { return Err(Error::Malformed("object stream is not a stream")) };
        let chain = filter::chain(&s.dict, &mut |o| match o {
            Object::Ref(r) => self.load(r.num, depth + 1).map(|o| (*o).clone()).unwrap_or(Object::Null),
            o => o.clone(),
        })?;
        let data = filter::decode(&s.data, &chain, Limits::default().stream)?.data;
        let index = xref::object_stream_index(&s.dict, &data)?;
        let cost = data.len() + index.len() * size_of::<(u32, usize)>();
        let os = Arc::new(ObjectStream { data, index });
        self.streams.lock().unwrap().insert(num, os.clone(), cost);
        Ok(os)
    }

    /// Rebuilds the cross-reference by scanning, once; whether a new one is in place.
    fn repair_late(&self) -> bool {
        if self.repaired_late.swap(true, Ordering::SeqCst) || self.xref().repaired {
            return false;
        }
        let Ok(mut fresh) = xref::rebuild(&self.data) else { return false };
        let old = self.xref();
        // The scan only fills in what the tables got wrong or lacked, so whatever was read before
        // reads the same after: a row whose definition is where the table says stays, even when
        // the scan found a later definition of the number (or none: one it couldn't recognise).
        // Objects in object streams stay where the scan has nothing (it only finds the streams).
        for (num, e) in old.entries.iter() {
            match e {
                Entry::InStream { .. } => fresh.entries.insert_if_absent(num, e),
                Entry::InFile { offset, .. } => {
                    let found = fresh.entries.get(num);
                    let holds = matches!(found, Some(&Entry::InFile { offset: o, .. }) if o == offset)
                        || usize::try_from(offset).is_ok_and(|o| {
                            parser::indirect(&self.data, o, &mut |_| None).is_ok_and(|i| i.id.num == num || found.is_none())
                        });
                    if holds {
                        fresh.entries.insert(num, e);
                    }
                }
                Entry::Free { .. } => {}
            }
        }
        for (k, v) in old.trailer.iter() {
            if !fresh.trailer.contains(k.as_bytes()) {
                fresh.trailer.set(k.clone(), v.clone());
            }
        }
        fresh.kind = old.kind;
        fresh.start = old.start;
        *self.xref.write().unwrap() = Arc::new(fresh);
        self.cache.lock().unwrap().clear();
        self.finish_repair();
        true
    }

    /// After a scan: entries for the objects inside the object streams found (where no later
    /// definition replaced them), and a catalog when no trailer named one.
    fn finish_repair(&self) {
        let x = self.xref();
        let mut entries = x.entries.clone();
        let mut referenced = x.referenced;
        for &(stream, pos) in &x.object_streams {
            let Ok(os) = self.object_stream(stream, 0) else { continue };
            for (i, &(num, _)) in os.index.iter().enumerate() {
                if x.scan_positions.get(&num).is_none_or(|&p| p < pos) && num != stream {
                    entries.insert(num, Entry::InStream { stream, index: i as u32 });
                }
            }
            // The references its objects make (`num gen R`), as the scan noted the others'.
            let mut lx = crate::lexer::Lexer::new(&os.data);
            let (mut a, mut b) = (None, None);
            while let Some(t) = lx.next_token() {
                if let (crate::lexer::Token::Keyword(b"R"), Some(n), Some(_)) = (&t, a, b) {
                    referenced = referenced.max(n);
                }
                (a, b) = (
                    b,
                    match t {
                        crate::lexer::Token::Int(n) => u32::try_from(n).ok().filter(|&n| n <= xref::MAX_OBJECT),
                        _ => None,
                    },
                );
            }
        }
        let mut fixed = (*x).clone();
        fixed.entries = entries;
        fixed.referenced = referenced;
        *self.xref.write().unwrap() = Arc::new(fixed);
        // What was read while the object streams' entries were missing (a stream's /Length
        // naming an object in one read as null then) is read again.
        self.cache.lock().unwrap().clear();
        self.streams.lock().unwrap().clear();
        let catalog_ok =
            x.trailer.get_ref(b"Root").is_some_and(|r| self.load(r.num, 0).is_ok_and(|o| o.dict().is_some_and(|d| d.contains(b"Pages"))));
        if !catalog_ok {
            let nums: Vec<u32> = self.xref().entries.iter().map(|(n, _)| n).collect();
            let found = nums.into_iter().rev().find(|&n| self.load(n, 0).is_ok_and(|o| o.dict().is_some_and(|d| d.has_type(b"Catalog"))));
            if let Some(n) = found {
                let mut fixed = (*self.xref()).clone();
                fixed.trailer.set(b"Root", Ref::new(n, 0));
                *self.xref.write().unwrap() = Arc::new(fixed);
            }
        }
    }
}

/// Whether a dictionary is a signature's (its `/Contents` is never encrypted, ISO 32000-2
/// section 7.6.2).
fn is_signature(d: &Dict) -> bool {
    matches!(d.get_name(b"Type"), Some(b"Sig" | b"DocTimeStamp")) && d.contains(b"ByteRange")
}

/// Decrypts every string and stream of object `id` in place.
fn decrypt_object(sec: &Security, id: Ref, o: &mut Object) {
    match o {
        Object::String(s) => *s = sec.decrypt(id, sec.strings, s),
        Object::Array(a) => a.iter_mut().for_each(|o| decrypt_object(sec, id, o)),
        Object::Dict(d) => decrypt_dict(sec, id, d),
        Object::Stream(s) => {
            decrypt_dict(sec, id, &mut s.dict);
            let method = stream_method(sec, &mut s.dict);
            if method != Method::None {
                s.data = crate::object::Bytes::from_vec(sec.decrypt(id, method, &s.data));
            }
        }
        _ => {}
    }
}

fn decrypt_dict(sec: &Security, id: Ref, d: &mut Dict) {
    let sig = is_signature(d);
    for (k, v) in d.iter_mut() {
        if sig && k.as_bytes() == b"Contents" {
            continue;
        }
        decrypt_object(sec, id, v);
    }
}

/// Takes a `/Crypt` filter out of a stream's chain (with its parameters) and gives the crypt
/// filter it names (`Identity` when none), or None when the chain has none.
pub(crate) fn take_crypt_filter(d: &mut Dict) -> Option<Vec<u8>> {
    let mut filters: Vec<Object> = match d.get(b"Filter") {
        Some(Object::Name(n)) => vec![Object::Name(n.clone())],
        Some(Object::Array(a)) => a.clone(),
        _ => Vec::new(),
    };
    let i = filters.iter().position(|f| f.as_name() == Some(b"Crypt"))?;
    let mut params: Vec<Object> = match d.get(b"DecodeParms") {
        Some(Object::Array(a)) => a.clone(),
        Some(o) => vec![o.clone()],
        None => Vec::new(),
    };
    let named = params.get(i).and_then(|p| p.as_dict()).and_then(|p| p.get_name(b"Name")).unwrap_or(b"Identity").to_vec();
    filters.remove(i);
    if i < params.len() {
        params.remove(i);
    }
    match filters.len() {
        0 => {
            d.remove(b"Filter");
        }
        1 => d.set(b"Filter", filters.remove(0)),
        _ => d.set(b"Filter", Object::Array(filters)),
    }
    if params.iter().all(Object::is_null) {
        d.remove(b"DecodeParms");
    } else if params.len() == 1 {
        d.set(b"DecodeParms", params.remove(0));
    } else {
        d.set(b"DecodeParms", Object::Array(params));
    }
    Some(named)
}

/// The method a stream's data is encrypted with. A `/Crypt` filter in its chain picks a named
/// crypt filter and is removed, so the stream reads as unencrypted data.
fn stream_method(sec: &Security, d: &mut Dict) -> Method {
    if d.has_type(b"XRef") {
        return Method::None;
    }
    if let Some(filter_name) = take_crypt_filter(d) {
        return sec.filter_method(&filter_name);
    }
    if d.has_type(b"Metadata") && !sec.encrypt_metadata {
        return Method::None;
    }
    if d.has_type(b"EmbeddedFile") {
        return sec.embedded_files;
    }
    sec.streams
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A file from objects (numbered from 1) with a classic table and a trailer.
    pub(crate) fn file(objects: &[&[u8]], trailer_extra: &str) -> Vec<u8> {
        let mut out = b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n".to_vec();
        let mut offsets = Vec::new();
        for (i, o) in objects.iter().enumerate() {
            offsets.push(out.len());
            out.extend_from_slice(format!("{} 0 obj\n", i + 1).as_bytes());
            out.extend_from_slice(o);
            out.extend_from_slice(b"\nendobj\n");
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

    /// A small document with `n` pages, each with its own content stream.
    pub(crate) fn pages_file(n: usize) -> Vec<u8> {
        let mut objects: Vec<Vec<u8>> = vec![b"<</Type/Catalog/Pages 2 0 R>>".to_vec()];
        let kids: Vec<String> = (0..n).map(|i| format!("{} 0 R", 3 + 2 * i)).collect();
        objects.push(format!("<</Type/Pages/Kids[{}]/Count {n}/MediaBox[0 0 612 792]>>", kids.join(" ")).into_bytes());
        for i in 0..n {
            objects.push(format!("<</Type/Page/Parent 2 0 R/Contents {} 0 R>>", 4 + 2 * i).into_bytes());
            let content = format!("BT /F1 12 Tf 72 720 Td (Page {}) Tj ET", i + 1);
            objects.push(format!("<</Length {}>>\nstream\n{content}\nendstream", content.len()).into_bytes());
        }
        let refs: Vec<&[u8]> = objects.iter().map(|o| o.as_slice()).collect();
        file(&refs, "")
    }

    #[test]
    fn objects_only_a_broken_older_section_held_are_found() {
        // The update redefines the catalog; the page tree is only in the original's table,
        // which is damaged.
        let mut data =
            file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>", b"<</Type/Page/Parent 2 0 R>>"], "");
        let prev = data.windows(5).rposition(|w| w == b"xref\n").unwrap();
        data[prev..prev + 4].copy_from_slice(b"xxxx");
        let catalog = data.len();
        data.extend_from_slice(b"1 0 obj\n<</Type/Catalog/Pages 2 0 R/Lang(en)>>\nendobj\n");
        let xref = data.len();
        data.extend_from_slice(
            format!("xref\n1 1\n{catalog:010} 00000 n\r\ntrailer\n<</Size 4/Root 1 0 R/Prev {prev}>>\nstartxref\n{xref}\n%%EOF\n")
                .as_bytes(),
        );
        let doc = Document::open(data, "").unwrap();
        assert!(!doc.repaired() && doc.source_xref().unwrap().incomplete);
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0)]);
        assert!(doc.repaired());
        assert_eq!(doc.catalog().unwrap().get(b"Lang"), Some(&Object::String(b"en".to_vec())));
    }

    #[test]
    fn repair_reads_lengths_kept_in_object_streams() {
        // No cross-reference: rebuilt by scanning. Object stream 5's /Length is object 7, which
        // object stream 8 holds; it must read as 10 once the streams are known, not as the
        // null it was while they weren't.
        let file = b"%PDF-1.5\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n\
            2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n\
            3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]/Length 7 0 R>> endobj\n\
            5 0 obj <</Type/ObjStm/N 1/First 4/Length 7 0 R>> stream\n9 0 (nine)\nendstream endobj\n\
            8 0 obj <</Type/ObjStm/N 1/First 4/Length 6>> stream\n7 0 10\nendstream endobj\n\
            trailer <</Root 1 0 R>>\n";
        let doc = Document::open(file.to_vec(), "").unwrap();
        assert!(doc.repaired());
        assert_eq!(*doc.get(Ref::new(7, 0)).unwrap(), Object::Int(10));
        assert_eq!(*doc.get(Ref::new(9, 0)).unwrap(), Object::String(b"nine".to_vec()));
        assert_eq!(doc.page_count().unwrap(), 1);
    }

    #[test]
    fn caches_stay_within_their_budget() {
        let mut c = Cache::new(10);
        c.insert(1, Arc::new(1), 4);
        c.insert(2, Arc::new(2), 4);
        c.insert(2, Arc::new(2), 4);
        assert_eq!((c.get(1).as_deref(), c.cost), (Some(&1), 8));
        // Past the budget: the cache starts over with the new value.
        c.insert(3, Arc::new(3), 4);
        assert_eq!((c.get(1), c.get(3).as_deref(), c.cost), (None, Some(&3), 4));
        // A document read whole through a small cache reads the same.
        let doc = Document::open(pages_file(40), "").unwrap();
        let before: Vec<_> = doc.object_numbers().into_iter().map(|n| doc.get(Ref::new(n, 0)).unwrap()).collect();
        let source = doc.source.as_ref().unwrap();
        *source.cache.lock().unwrap() = Cache::new(3);
        for _ in 0..2 {
            let again: Vec<_> = doc.object_numbers().into_iter().map(|n| doc.get(Ref::new(n, 0)).unwrap()).collect();
            assert_eq!(again, before);
            assert!(source.cache.lock().unwrap().map.len() <= 3);
        }
    }

    #[test]
    fn open_and_read() {
        let doc = Document::open(pages_file(2), "").unwrap();
        assert!(!doc.repaired() && doc.security().is_none());
        assert_eq!(doc.xref_kind(), Some(SectionKind::Table));
        assert_eq!(doc.version(), (1, 4));
        let cat = doc.catalog().unwrap();
        assert!(cat.has_type(b"Catalog"));
        assert_eq!(doc.catalog_ref().unwrap(), Ref::new(1, 0));
        let pages = doc.resolve_dict(cat.get(b"Pages").unwrap()).unwrap().unwrap();
        assert_eq!(pages.get_int(b"Count"), Some(2));
        let content = doc.get(Ref::new(4, 0)).unwrap();
        let decoded = doc.decode_stream(content.as_stream().unwrap()).unwrap();
        assert!(decoded.data.starts_with(b"BT"));
        assert_eq!(*doc.get(Ref::new(99, 0)).unwrap(), Object::Null);
        assert_eq!(doc.resolve(&Object::Int(3)).unwrap(), Object::Int(3));
        assert_eq!(doc.object_numbers(), [1, 2, 3, 4, 5, 6]);
        assert!(doc.original().unwrap().starts_with(b"%PDF-1.4"));
        assert!(Document::open(b"not a pdf".to_vec(), "").is_err());
    }

    #[test]
    fn wrong_offsets_repair_late() {
        let mut f = pages_file(1);
        // Move object 3's definition by inserting bytes before it: the table is now wrong.
        let at = parser::find(&f, b"3 0 obj", 0).unwrap();
        f.splice(at..at, b"junk that shifts every later object\n".iter().copied());
        let table = parser::find(&f, b"xref\n", 0).unwrap();
        let s = parser::find(&f, b"startxref", 0).unwrap();
        f.truncate(s);
        f.extend_from_slice(format!("startxref\n{table}\n%%EOF\n").as_bytes());
        let doc = Document::open(f, "").unwrap();
        assert!(!doc.repaired());
        let page = doc.get(Ref::new(3, 0)).unwrap();
        assert!(page.dict().unwrap().has_type(b"Page"));
        assert!(doc.repaired());

        // The repair keeps what the table had right and the scan missed: object 2's stream
        // has no `endstream`, so the scan skips to object 5's and never sees objects 3 and 4.
        let mut f = file(
            &[
                b"<</Type/Catalog/Pages 3 0 R>>",
                b"<</Length 3>>stream\nabc",
                b"<</Type/Pages/Kids[4 0 R]/Count 1>>",
                b"<</Type/Page/Parent 3 0 R>>",
                b"<</Length 3>>stream\nxyz\nendstream",
            ],
            "",
        );
        // Object 5's row points one byte off, so reading it repairs.
        let rows: Vec<usize> = (0..f.len() - 20).filter(|&i| f[i..i + 20].ends_with(b" 00000 n\r\n")).collect();
        f[rows[4] + 9] += 1;
        let doc = Document::open(f.clone(), "").unwrap();
        assert!(doc.get(Ref::new(5, 0)).is_ok() && doc.repaired());
        assert!(doc.get(Ref::new(3, 0)).unwrap().dict().unwrap().has_type(b"Pages"));
        assert_eq!(doc.page_count().unwrap(), 1);

        // What was read before the repair reads the same after it, even where the scan finds a
        // later definition the table doesn't use.
        f.extend_from_slice(b"4 0 obj\n<</Type/Page/Parent 3 0 R/Rotate 90>>\nendobj\n");
        let doc = Document::open(f, "").unwrap();
        assert_eq!(doc.pages().unwrap()[0].rotate, 0);
        assert!(doc.get(Ref::new(5, 0)).is_ok() && doc.repaired());
        assert_eq!(doc.get(Ref::new(4, 0)).unwrap().dict().unwrap().get(b"Rotate"), None);
        assert_eq!(doc.pages().unwrap()[0].rotate, 0);
    }

    #[test]
    fn object_streams_and_catalog_found_by_scan() {
        // Objects 2 and 3 live in object stream 4; no table, no trailer: the scan finds the
        // stream, expands it and finds the catalog.
        let body = b"<</Type/Pages/Kids[3 0 R]/Count 1>> <</Type/Page/Parent 2 0 R>>";
        let header = b"2 0 3 36 ";
        let mut data = header.to_vec();
        data.extend_from_slice(body);
        let z = filter::codecs::flate_encode(&data);
        let mut f = b"%PDF-1.5\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n".to_vec();
        f.extend_from_slice(
            format!("4 0 obj <</Type/ObjStm/N 2/First {}/Filter/FlateDecode/Length {}>>stream\n", header.len(), z.len()).as_bytes(),
        );
        f.extend_from_slice(&z);
        f.extend_from_slice(b"\nendstream endobj\n%%EOF");
        let doc = Document::open(f, "").unwrap();
        assert!(doc.repaired());
        assert_eq!(doc.catalog_ref().unwrap(), Ref::new(1, 0));
        let page = doc.get(Ref::new(3, 0)).unwrap();
        assert!(page.dict().unwrap().has_type(b"Page"));
        let pages = doc.get(Ref::new(2, 0)).unwrap();
        assert_eq!(pages.dict().unwrap().get_int(b"Count"), Some(1));
    }

    #[test]
    fn overlay_edits() {
        let mut doc = Document::open(pages_file(1), "").unwrap();
        assert!(!doc.is_modified());
        let r = doc.add(Object::Int(5));
        assert_eq!(r, Ref::new(5, 0));
        assert_eq!(*doc.get(r).unwrap(), Object::Int(5));
        doc.set(Ref::new(4, 0), Object::Int(7));
        assert_eq!(*doc.get(Ref::new(4, 0)).unwrap(), Object::Int(7));
        doc.update_dict(Ref::new(3, 0), |d| d.set(b"Rotate", 90)).unwrap();
        assert_eq!(doc.get(Ref::new(3, 0)).unwrap().dict().unwrap().get_int(b"Rotate"), Some(90));
        assert!(doc.update_dict(Ref::new(4, 0), |_| {}).is_err());
        doc.delete(Ref::new(4, 0));
        assert!(doc.get(Ref::new(4, 0)).unwrap().is_null());
        assert!(!doc.object_numbers().contains(&4));
        doc.delete(r);
        assert!(doc.get(r).unwrap().is_null());
        doc.set_trailer(b"Info", Some(Object::Ref(Ref::new(9, 0))));
        assert!(doc.trailer().contains(b"Info"));
        doc.set_trailer(b"Info", None);
        assert!(!doc.trailer().contains(b"Info"));
        assert!(doc.is_modified());
        // The original stays readable through a clone made before the edits.
        let fresh = Document::open(pages_file(1), "").unwrap();
        let copy = fresh.clone();
        assert_eq!(copy.get(Ref::new(4, 0)).unwrap().as_stream().unwrap().dict.get_int(b"Length"), Some(37));
    }

    #[test]
    fn new_document() {
        let doc = Document::default();
        let cat = doc.catalog().unwrap();
        let pages = doc.resolve_dict(cat.get(b"Pages").unwrap()).unwrap().unwrap();
        assert_eq!(pages.get_int(b"Count"), Some(0));
        assert_eq!(doc.version(), (1, 7));
        assert!(doc.original().is_none() && doc.xref_kind().is_none() && !doc.repaired());
    }

    #[test]
    fn crypt_filter_removal() {
        let mut rng = crate::crypt::Rng::new(b"t");
        let (sec, _) = Security::new_aes256("", "", crate::crypt::Permissions::ALL, true, &mut rng);
        let mut d: Dict = [
            (&b"Filter"[..], Object::Array(vec![name(b"Crypt"), name(b"FlateDecode")])),
            (b"DecodeParms", Object::Array(vec![Object::Dict([(&b"Name"[..], name(b"StdCF"))].into_iter().collect()), Object::Null])),
        ]
        .into_iter()
        .collect();
        assert_eq!(stream_method(&sec, &mut d), Method::Aes256);
        assert_eq!(d.get(b"Filter"), Some(&name(b"FlateDecode")));
        assert!(!d.contains(b"DecodeParms"));
        let mut d: Dict = [(&b"Filter"[..], name(b"Crypt"))].into_iter().collect();
        assert_eq!(stream_method(&sec, &mut d), Method::None);
        assert!(!d.contains(b"Filter"));
        let mut x: Dict = [(&b"Type"[..], name(b"XRef"))].into_iter().collect();
        assert_eq!(stream_method(&sec, &mut x), Method::None);
        let mut e: Dict = [(&b"Type"[..], name(b"EmbeddedFile"))].into_iter().collect();
        assert_eq!(stream_method(&sec, &mut e), Method::Aes256);
        let sig: Dict = [(&b"Type"[..], name(b"Sig")), (b"ByteRange", Object::Array(vec![]))].into_iter().collect();
        assert!(is_signature(&sig));
    }
}
