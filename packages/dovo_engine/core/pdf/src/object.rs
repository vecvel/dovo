//! The object model (ISO 32000-2 section 7.3): the eight basic types, indirect references and
//! streams. Dictionaries keep their keys in file order so a document written back comes out the
//! same every time.

use std::fmt;
use std::ops::Deref;
use std::sync::Arc;

/// An indirect object's number and generation.
/// Hashes object numbers (and references) for the crate's maps: one multiply, as the keys are
/// small integers no one chooses to collide.
#[derive(Default, Clone, Copy)]
pub(crate) struct NumHasher(u64);

impl std::hash::Hasher for NumHasher {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.write_u64(b as u64);
        }
    }

    fn write_u16(&mut self, n: u16) {
        self.write_u64(n as u64);
    }

    fn write_u32(&mut self, n: u32) {
        self.write_u64(n as u64);
    }

    fn write_u64(&mut self, n: u64) {
        let h = (self.0.rotate_left(5) ^ n).wrapping_mul(0x9E37_79B9_7F4A_7C15);
        self.0 = h ^ (h >> 29);
    }
}

pub(crate) type NumMap<K, V> = std::collections::HashMap<K, V, std::hash::BuildHasherDefault<NumHasher>>;
pub(crate) type NumSet<K> = std::collections::HashSet<K, std::hash::BuildHasherDefault<NumHasher>>;

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub struct Ref {
    pub num: u32,
    pub generation: u16,
}

impl Ref {
    pub const fn new(num: u32, generation: u16) -> Ref {
        Ref { num, generation }
    }
}

impl fmt::Debug for Ref {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} {} R", self.num, self.generation)
    }
}

/// A name object's bytes, with `#xx` escapes already decoded.
#[derive(Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Name(Box<[u8]>);

impl Name {
    pub fn new(bytes: &[u8]) -> Name {
        Name(bytes.into())
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

impl From<&[u8]> for Name {
    fn from(b: &[u8]) -> Name {
        Name::new(b)
    }
}

impl<const N: usize> From<&[u8; N]> for Name {
    fn from(b: &[u8; N]) -> Name {
        Name::new(b)
    }
}

impl From<Vec<u8>> for Name {
    fn from(b: Vec<u8>) -> Name {
        Name(b.into_boxed_slice())
    }
}

impl fmt::Debug for Name {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "/{}", String::from_utf8_lossy(&self.0))
    }
}

/// Bytes shared without copying: a range of the file's data, or data of their own (decrypted or
/// newly written streams).
#[derive(Clone)]
pub struct Bytes {
    owner: Arc<dyn AsRef<[u8]> + Send + Sync>,
    start: usize,
    end: usize,
}

impl Bytes {
    /// Bytes of their own.
    pub fn from_vec(data: Vec<u8>) -> Bytes {
        let end = data.len();
        Bytes { owner: Arc::new(data), start: 0, end }
    }

    /// `range` of shared data; the range is clamped to the data.
    pub fn slice_of(owner: Arc<dyn AsRef<[u8]> + Send + Sync>, start: usize, end: usize) -> Bytes {
        let len = owner.as_ref().as_ref().len();
        let end = end.min(len);
        Bytes { owner, start: start.min(end), end }
    }
}

impl Deref for Bytes {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        &self.owner.as_ref().as_ref()[self.start..self.end]
    }
}

impl PartialEq for Bytes {
    fn eq(&self, other: &Bytes) -> bool {
        **self == **other
    }
}

impl fmt::Debug for Bytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "<{} bytes>", self.len())
    }
}

/// A dictionary: keys in the order they came, each once (a repeated key keeps its first place and
/// its last value).
#[derive(Clone, Default, PartialEq)]
pub struct Dict(Vec<(Name, Object)>);

impl Dict {
    pub fn new() -> Dict {
        Dict(Vec::new())
    }

    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn get(&self, key: &[u8]) -> Option<&Object> {
        self.0.iter().find(|(k, _)| k.as_bytes() == key).map(|(_, v)| v)
    }

    pub fn get_mut(&mut self, key: &[u8]) -> Option<&mut Object> {
        self.0.iter_mut().find(|(k, _)| k.as_bytes() == key).map(|(_, v)| v)
    }

    pub fn contains(&self, key: &[u8]) -> bool {
        self.get(key).is_some()
    }

    /// Sets `key`, in place when it's there, else at the end.
    pub fn set(&mut self, key: impl Into<Name>, value: impl Into<Object>) {
        let key = key.into();
        let value = value.into();
        match self.0.iter_mut().find(|(k, _)| *k == key) {
            Some(entry) => entry.1 = value,
            None => self.0.push((key, value)),
        }
    }

    pub fn remove(&mut self, key: &[u8]) -> Option<Object> {
        let i = self.0.iter().position(|(k, _)| k.as_bytes() == key)?;
        Some(self.0.remove(i).1)
    }

    pub fn iter(&self) -> impl Iterator<Item = (&Name, &Object)> {
        self.0.iter().map(|(k, v)| (k, v))
    }

    pub fn iter_mut(&mut self) -> impl Iterator<Item = (&Name, &mut Object)> {
        self.0.iter_mut().map(|(k, v)| (&*k, v))
    }

    /// The value of `key` when it is a name.
    pub fn get_name(&self, key: &[u8]) -> Option<&[u8]> {
        self.get(key)?.as_name()
    }

    /// The value of `key` when it is an integer (a real with no fraction counts).
    pub fn get_int(&self, key: &[u8]) -> Option<i64> {
        self.get(key)?.as_int()
    }

    /// The value of `key` when it is a number.
    pub fn get_f64(&self, key: &[u8]) -> Option<f64> {
        self.get(key)?.as_f64()
    }

    /// The value of `key` when it is a direct dictionary.
    pub fn get_dict(&self, key: &[u8]) -> Option<&Dict> {
        self.get(key)?.as_dict()
    }

    /// The value of `key` when it is a direct array.
    pub fn get_array(&self, key: &[u8]) -> Option<&[Object]> {
        self.get(key)?.as_array()
    }

    /// The value of `key` when it is an indirect reference.
    pub fn get_ref(&self, key: &[u8]) -> Option<Ref> {
        self.get(key)?.as_ref()
    }

    /// Whether `/Type` is `type_name`.
    pub fn has_type(&self, type_name: &[u8]) -> bool {
        self.get_name(b"Type") == Some(type_name)
    }
}

impl fmt::Debug for Dict {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_map().entries(self.0.iter().map(|(k, v)| (k, v))).finish()
    }
}

impl<K: Into<Name>, V: Into<Object>> FromIterator<(K, V)> for Dict {
    fn from_iter<I: IntoIterator<Item = (K, V)>>(iter: I) -> Dict {
        let mut d = Dict::new();
        for (k, v) in iter {
            d.set(k, v);
        }
        d
    }
}

/// A stream: its dictionary and its data as stored (still encoded by its filters, already
/// decrypted). The dictionary's `/Length` is what the file said; the data's length is the truth,
/// and the writer always writes that.
#[derive(Clone, Debug, PartialEq)]
pub struct Stream {
    pub dict: Dict,
    pub data: Bytes,
}

impl Stream {
    pub fn new(dict: Dict, data: Vec<u8>) -> Stream {
        Stream { dict, data: Bytes::from_vec(data) }
    }
}

/// A PDF object.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum Object {
    #[default]
    Null,
    Bool(bool),
    Int(i64),
    Real(f64),
    /// A string's bytes (literal or hexadecimal in the file, escapes decoded).
    String(Vec<u8>),
    Name(Name),
    Array(Vec<Object>),
    Dict(Dict),
    Stream(Box<Stream>),
    Ref(Ref),
}

impl Object {
    pub fn is_null(&self) -> bool {
        matches!(self, Object::Null)
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Object::Bool(b) => Some(*b),
            _ => None,
        }
    }

    /// An integer, or a real with no fractional part within range.
    pub fn as_int(&self) -> Option<i64> {
        match *self {
            Object::Int(i) => Some(i),
            Object::Real(r) if r.fract() == 0.0 && r.abs() < 9.0e15 => Some(r as i64),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match *self {
            Object::Int(i) => Some(i as f64),
            Object::Real(r) => Some(r),
            _ => None,
        }
    }

    pub fn as_name(&self) -> Option<&[u8]> {
        match self {
            Object::Name(n) => Some(n.as_bytes()),
            _ => None,
        }
    }

    pub fn as_string(&self) -> Option<&[u8]> {
        match self {
            Object::String(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Object]> {
        match self {
            Object::Array(a) => Some(a),
            _ => None,
        }
    }

    pub fn as_dict(&self) -> Option<&Dict> {
        match self {
            Object::Dict(d) => Some(d),
            _ => None,
        }
    }

    pub fn as_dict_mut(&mut self) -> Option<&mut Dict> {
        match self {
            Object::Dict(d) => Some(d),
            _ => None,
        }
    }

    pub fn as_stream(&self) -> Option<&Stream> {
        match self {
            Object::Stream(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_ref(&self) -> Option<Ref> {
        match self {
            Object::Ref(r) => Some(*r),
            _ => None,
        }
    }

    /// A dictionary, or a stream's dictionary.
    pub fn dict(&self) -> Option<&Dict> {
        match self {
            Object::Dict(d) => Some(d),
            Object::Stream(s) => Some(&s.dict),
            _ => None,
        }
    }

    /// A dictionary, or a stream's dictionary, to change.
    pub fn dict_mut(&mut self) -> Option<&mut Dict> {
        match self {
            Object::Dict(d) => Some(d),
            Object::Stream(s) => Some(&mut s.dict),
            _ => None,
        }
    }

    /// Calls `f` with every indirect reference directly inside this object (not through other
    /// indirect objects), in the order they're written.
    pub fn for_each_ref(&self, f: &mut impl FnMut(Ref)) {
        match self {
            Object::Ref(r) => f(*r),
            Object::Array(a) => a.iter().for_each(|o| o.for_each_ref(f)),
            Object::Dict(d) => d.iter().for_each(|(_, o)| o.for_each_ref(f)),
            Object::Stream(s) => s.dict.iter().for_each(|(_, o)| o.for_each_ref(f)),
            _ => {}
        }
    }

    /// Replaces every indirect reference directly inside this object with what `f` returns.
    pub fn map_refs(&mut self, f: &mut impl FnMut(Ref) -> Object) {
        match self {
            Object::Ref(r) => *self = f(*r),
            Object::Array(a) => a.iter_mut().for_each(|o| o.map_refs(f)),
            Object::Dict(d) => d.iter_mut().for_each(|(_, o)| o.map_refs(f)),
            Object::Stream(s) => s.dict.iter_mut().for_each(|(_, o)| o.map_refs(f)),
            _ => {}
        }
    }
}

impl From<bool> for Object {
    fn from(b: bool) -> Object {
        Object::Bool(b)
    }
}

impl From<i64> for Object {
    fn from(i: i64) -> Object {
        Object::Int(i)
    }
}

impl From<i32> for Object {
    fn from(i: i32) -> Object {
        Object::Int(i as i64)
    }
}

impl From<u32> for Object {
    fn from(i: u32) -> Object {
        Object::Int(i as i64)
    }
}

impl From<usize> for Object {
    fn from(i: usize) -> Object {
        Object::Int(i as i64)
    }
}

impl From<f64> for Object {
    fn from(r: f64) -> Object {
        Object::Real(r)
    }
}

impl From<Name> for Object {
    fn from(n: Name) -> Object {
        Object::Name(n)
    }
}

impl From<Ref> for Object {
    fn from(r: Ref) -> Object {
        Object::Ref(r)
    }
}

impl From<Dict> for Object {
    fn from(d: Dict) -> Object {
        Object::Dict(d)
    }
}

impl From<Vec<Object>> for Object {
    fn from(a: Vec<Object>) -> Object {
        Object::Array(a)
    }
}

impl From<Stream> for Object {
    fn from(s: Stream) -> Object {
        Object::Stream(Box::new(s))
    }
}

/// A name object from bytes.
pub fn name(bytes: &[u8]) -> Object {
    Object::Name(Name::new(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dict_keeps_order_and_replaces_in_place() {
        let mut d = Dict::new();
        d.set(b"Type", name(b"Page"));
        d.set(b"Rotate", 90);
        d.set(b"Type", name(b"Pages"));
        assert_eq!(d.len(), 2);
        let keys: Vec<&[u8]> = d.iter().map(|(k, _)| k.as_bytes()).collect();
        assert_eq!(keys, [&b"Type"[..], b"Rotate"]);
        assert!(d.has_type(b"Pages"));
        assert_eq!(d.get_int(b"Rotate"), Some(90));
        assert_eq!(d.remove(b"Rotate"), Some(Object::Int(90)));
        assert!(!d.contains(b"Rotate"));
        assert!(d.get_mut(b"Type").is_some());
        let e: Dict = [(b"A", 1)].into_iter().collect();
        assert_eq!(e.get_f64(b"A"), Some(1.0));
        assert!(e.get_dict(b"A").is_none() && e.get_array(b"A").is_none() && e.get_ref(b"A").is_none());
    }

    #[test]
    fn accessors() {
        assert_eq!(Object::Real(3.0).as_int(), Some(3));
        assert_eq!(Object::Real(3.5).as_int(), None);
        assert_eq!(Object::Int(2).as_f64(), Some(2.0));
        assert!(Object::Null.is_null() && Object::default().is_null());
        assert_eq!(Object::Bool(true).as_bool(), Some(true));
        assert_eq!(Object::String(b"x".to_vec()).as_string(), Some(&b"x"[..]));
        let s = Object::from(Stream::new(Dict::new(), vec![1, 2, 3]));
        assert_eq!(s.as_stream().unwrap().data.len(), 3);
        assert!(s.dict().is_some() && s.as_dict().is_none());
        let mut a = Object::Array(vec![Object::Ref(Ref::new(1, 0)), Object::Dict([(b"K", Ref::new(2, 0))].into_iter().collect())]);
        let mut seen = Vec::new();
        a.for_each_ref(&mut |r| seen.push(r.num));
        assert_eq!(seen, [1, 2]);
        a.map_refs(&mut |r| Object::Int(r.num as i64));
        assert_eq!(a.as_array().unwrap()[0], Object::Int(1));
        assert_eq!(format!("{:?}", Ref::new(4, 1)), "4 1 R");
        assert_eq!(format!("{:?}", Name::new(b"A B")), "/A B");
    }

    #[test]
    fn bytes_share_and_clamp() {
        let owner: Arc<dyn AsRef<[u8]> + Send + Sync> = Arc::new(b"hello world".to_vec());
        let b = Bytes::slice_of(owner.clone(), 6, 100);
        assert_eq!(&*b, b"world");
        let e = Bytes::slice_of(owner, 50, 10);
        assert!(e.is_empty());
        assert_eq!(Bytes::from_vec(b"world".to_vec()), b);
    }
}
