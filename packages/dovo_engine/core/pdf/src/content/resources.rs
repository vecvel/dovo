//! A document's resources as pages read them, shared by every page and thread: loaded fonts, and
//! the opaque ids the page model names resources by.
//!
//! Ids are stable for the document: an object always gets the same id, and the device colour
//! spaces have fixed ones. The loaded fonts are bounded in bytes, least recently used out first;
//! a page still holding a font keeps it alive after it leaves the cache.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use super::font::PdfFont;
use crate::document::Document;
use crate::error::Result;
use crate::object::{Dict, Ref};

/// What an id stands for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ResourceKey {
    /// An indirect object.
    Object(Ref),
    /// A device colour space: 1 gray, 3 RGB, 4 CMYK (its component count).
    Device(u8),
    /// The Pattern colour space with no underlying space.
    Pattern,
    /// A direct object (a dictionary or array written in place): one id per reading.
    Direct(u64),
}

/// The fixed ids.
pub const DEVICE_GRAY: u32 = 0;
pub const DEVICE_RGB: u32 = 1;
pub const DEVICE_CMYK: u32 = 2;
pub const PATTERN: u32 = 3;

struct Loaded {
    font: Arc<PdfFont>,
    used: u64,
}

struct Inner {
    keys: Vec<ResourceKey>,
    ids: HashMap<ResourceKey, u32>,
    direct: u64,
    fonts: HashMap<u32, Loaded>,
    bytes: usize,
    clock: u64,
}

/// The shared resources of one document.
pub struct ResourceCache {
    inner: Mutex<Inner>,
    budget: usize,
}

impl Default for ResourceCache {
    fn default() -> ResourceCache {
        ResourceCache::new(32 << 20)
    }
}

impl ResourceCache {
    /// A cache keeping loaded fonts within `budget` bytes.
    pub fn new(budget: usize) -> ResourceCache {
        let keys = vec![ResourceKey::Device(1), ResourceKey::Device(3), ResourceKey::Device(4), ResourceKey::Pattern];
        let ids = keys.iter().enumerate().map(|(i, k)| (*k, i as u32)).collect();
        ResourceCache { inner: Mutex::new(Inner { keys, ids, direct: 0, fonts: HashMap::new(), bytes: 0, clock: 0 }), budget }
    }

    /// The id of an indirect object (the same one every time).
    pub fn id(&self, r: Ref) -> u32 {
        self.id_of(ResourceKey::Object(r))
    }

    /// A new id for a direct object.
    pub fn direct_id(&self) -> u32 {
        let mut inner = self.inner.lock().unwrap();
        inner.direct += 1;
        let key = ResourceKey::Direct(inner.direct);
        Self::insert(&mut inner, key)
    }

    fn id_of(&self, key: ResourceKey) -> u32 {
        let mut inner = self.inner.lock().unwrap();
        match inner.ids.get(&key) {
            Some(&id) => id,
            None => Self::insert(&mut inner, key),
        }
    }

    fn insert(inner: &mut Inner, key: ResourceKey) -> u32 {
        let id = inner.keys.len() as u32;
        inner.keys.push(key);
        inner.ids.insert(key, id);
        id
    }

    /// What an id stands for.
    pub fn key(&self, id: u32) -> Option<ResourceKey> {
        self.inner.lock().unwrap().keys.get(id as usize).copied()
    }

    /// A font dictionary's font and id, loaded once while it stays in the cache. `r` is the
    /// font's object, when it is indirect.
    pub(crate) fn font(&self, doc: &Document, r: Option<Ref>, dict: &Dict) -> Result<(u32, Arc<PdfFont>)> {
        let Some(r) = r else {
            return Ok((self.direct_id(), Arc::new(PdfFont::load(doc, dict)?)));
        };
        let id = self.id(r);
        {
            let mut inner = self.inner.lock().unwrap();
            inner.clock += 1;
            let clock = inner.clock;
            if let Some(l) = inner.fonts.get_mut(&id) {
                l.used = clock;
                return Ok((id, l.font.clone()));
            }
        }
        // Loaded outside the lock, so pages on other threads go on; two threads may load the
        // same font at once, and the first stored wins.
        let font = Arc::new(PdfFont::load(doc, dict)?);
        let mut inner = self.inner.lock().unwrap();
        inner.clock += 1;
        let clock = inner.clock;
        if let Some(l) = inner.fonts.get_mut(&id) {
            l.used = clock;
            return Ok((id, l.font.clone()));
        }
        inner.bytes += font.bytes;
        inner.fonts.insert(id, Loaded { font: font.clone(), used: clock });
        while inner.bytes > self.budget && inner.fonts.len() > 1 {
            let Some((&old, _)) = inner.fonts.iter().filter(|(k, _)| **k != id).min_by_key(|(_, l)| l.used) else { break };
            if let Some(l) = inner.fonts.remove(&old) {
                inner.bytes -= l.font.bytes;
            }
        }
        Ok((id, font))
    }

    /// The bytes the loaded fonts hold.
    pub fn bytes(&self) -> usize {
        self.inner.lock().unwrap().bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::{Name, Object};

    #[test]
    fn ids_and_fonts() {
        let mut doc = Document::new();
        let c = ResourceCache::new(1);
        assert_eq!(c.key(DEVICE_RGB), Some(ResourceKey::Device(3)));
        assert_eq!(c.key(PATTERN), Some(ResourceKey::Pattern));
        let a = c.id(Ref::new(5, 0));
        assert_eq!((a, c.id(Ref::new(5, 0)), c.id(Ref::new(6, 0))), (4, 4, 5));
        assert_eq!(c.key(a), Some(ResourceKey::Object(Ref::new(5, 0))));
        let d = c.direct_id();
        assert_ne!(d, c.direct_id());
        assert!(matches!(c.key(d), Some(ResourceKey::Direct(_))));
        assert_eq!(c.key(999), None);

        let mut f = Dict::new();
        f.set(b"Subtype", Object::Name(Name::new(b"Type1")));
        f.set(b"BaseFont", Object::Name(Name::new(b"Courier")));
        let r1 = doc.add(Object::Dict(f.clone()));
        let r2 = doc.add(Object::Dict(f.clone()));
        let (i1, f1) = c.font(&doc, Some(r1), &f).unwrap();
        let (j1, g1) = c.font(&doc, Some(r1), &f).unwrap();
        assert!(i1 == j1 && Arc::ptr_eq(&f1, &g1));
        // Over the budget: the older font leaves, though the page still holds it.
        let (i2, _) = c.font(&doc, Some(r2), &f).unwrap();
        assert_ne!(i1, i2);
        assert!(c.bytes() > 0);
        let (_, f1b) = c.font(&doc, Some(r1), &f).unwrap();
        assert!(!Arc::ptr_eq(&f1, &f1b));
        // A direct font gets an id of its own.
        let (k, _) = c.font(&doc, None, &f).unwrap();
        assert!(matches!(c.key(k), Some(ResourceKey::Direct(_))));
    }
}
