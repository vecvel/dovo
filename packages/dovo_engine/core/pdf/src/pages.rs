//! The page tree (ISO 32000-2 section 7.7.3): pages in order with their inherited attributes,
//! and the operations the page tools use, recorded in the edit overlay with as few changed
//! objects as the tree allows (an incremental save then appends only those).

use std::collections::HashMap;

use crate::document::Document;
use crate::error::{Error, Result};
use crate::object::{Dict, NumMap, NumSet, Object, Ref, name};

/// The attributes a page inherits from its ancestors (Table 31).
pub const INHERITABLE: [&[u8]; 4] = [b"Resources", b"MediaBox", b"CropBox", b"Rotate"];

/// US Letter, the media box of a page that has none.
pub const LETTER: Rect = Rect { x0: 0.0, y0: 0.0, x1: 612.0, y1: 792.0 };

/// A rectangle in default user space, normalized so `x0 <= x1` and `y0 <= y1`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x0: f64,
    pub y0: f64,
    pub x1: f64,
    pub y1: f64,
}

impl Rect {
    /// The rectangle with these corners, in any order.
    pub fn new(x0: f64, y0: f64, x1: f64, y1: f64) -> Rect {
        Rect { x0: x0.min(x1), y0: y0.min(y1), x1: x0.max(x1), y1: y0.max(y1) }
    }

    pub fn width(&self) -> f64 {
        self.x1 - self.x0
    }

    pub fn height(&self) -> f64 {
        self.y1 - self.y0
    }

    /// The part inside `other` (empty, at `other`'s corner, when they don't meet).
    pub fn intersect(&self, other: &Rect) -> Rect {
        let x0 = self.x0.max(other.x0);
        let y0 = self.y0.max(other.y0);
        Rect { x0, y0, x1: self.x1.min(other.x1).max(x0), y1: self.y1.min(other.y1).max(y0) }
    }

    /// The rectangle as a PDF array.
    pub fn to_object(&self) -> Object {
        let n = |v: f64| if v.fract() == 0.0 && v.abs() < 1e15 { Object::Int(v as i64) } else { Object::Real(v) };
        Object::Array(vec![n(self.x0), n(self.y0), n(self.x1), n(self.y1)])
    }

    /// A rectangle from an array of four numbers (references followed).
    pub fn from_object(doc: &Document, o: &Object) -> Option<Rect> {
        let a = doc.resolve(o).ok()?;
        let a = a.as_array()?;
        if a.len() != 4 {
            return None;
        }
        let mut v = [0.0; 4];
        for (v, o) in v.iter_mut().zip(a) {
            *v = doc.resolve(o).ok()?.as_f64().filter(|x| x.is_finite())?;
        }
        Some(Rect::new(v[0], v[1], v[2], v[3]))
    }
}

/// The five page boxes (section 14.11.2).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BoxKind {
    Media,
    Crop,
    Bleed,
    Trim,
    Art,
}

impl BoxKind {
    pub fn key(self) -> &'static [u8] {
        match self {
            BoxKind::Media => b"MediaBox",
            BoxKind::Crop => b"CropBox",
            BoxKind::Bleed => b"BleedBox",
            BoxKind::Trim => b"TrimBox",
            BoxKind::Art => b"ArtBox",
        }
    }
}

/// A page with its inherited attributes resolved.
#[derive(Clone, Debug, PartialEq)]
pub struct Page {
    pub id: Ref,
    pub media_box: Rect,
    /// The crop box, clipped to the media box (the media box when there is none).
    pub crop_box: Rect,
    /// Bleed, trim and art boxes, clipped to the media box (the crop box when absent).
    pub bleed_box: Rect,
    pub trim_box: Rect,
    pub art_box: Rect,
    /// Clockwise rotation when shown: 0, 90, 180 or 270.
    pub rotate: u16,
    /// The size of a user-space unit in points (`/UserUnit`, 1 by default).
    pub user_unit: f64,
    /// The resource dictionary (empty when the page and its ancestors have none).
    pub resources: Dict,
}

/// Dictionary entries (key, raw value): the inheritable attributes a page's ancestors give, or
/// entries to set (null: to remove).
type Entries = Vec<(&'static [u8], Object)>;

/// A page's place in the tree, as a walk finds it.
#[derive(Clone, Debug)]
pub(crate) struct Leaf {
    pub(crate) id: Ref,
    /// The nodes from the root down to the page's parent (empty when the tree is damaged and
    /// the page was found by scanning).
    pub(crate) ancestors: Vec<Ref>,
    /// The page's index in its parent's `/Kids`.
    pub(crate) slot: usize,
    /// The inheritable attributes its ancestors give, raw.
    pub(crate) inherited: Entries,
}

/// Whether `d`, met while scanning for the pages of a broken tree, is a page: typed `/Page`, or
/// one whose `/Type` is missing or damaged but that hangs from a node and has a page's box or
/// contents (nodes have `/Kids`, annotations a `/Subtype`).
fn is_page(d: &Dict) -> bool {
    d.has_type(b"Page")
        || (!d.has_type(b"Pages")
            && d.contains(b"Parent")
            && (d.contains(b"MediaBox") || d.contains(b"Contents"))
            && !d.contains(b"Kids")
            && !d.contains(b"Subtype"))
}

/// A rotation normalized to 0, 90, 180 or 270 (a value not a multiple of 90 counts as 0).
fn normalize_rotation(r: i64) -> u16 {
    if r % 90 != 0 { 0 } else { r.rem_euclid(360) as u16 }
}

impl Document {
    /// The page tree's root.
    pub(crate) fn pages_root(&self) -> Result<Ref> {
        self.catalog()?.get_ref(b"Pages").ok_or(Error::Malformed("catalog has no /Pages"))
    }

    /// The page tree's root when it is a node that can be read. When it isn't, the file's table
    /// may be wrong: it is rebuilt by scanning, once, and the root looked for again.
    fn tree_root(&self) -> Option<Ref> {
        let node = || self.pages_root().ok().filter(|r| self.get(*r).is_ok_and(|o| o.dict().is_some_and(|d| d.contains(b"Kids"))));
        node().or_else(|| if self.repair_once() { node() } else { None })
    }

    /// A node's kids: its `/Kids` array, or the one node a bare reference there names (as some
    /// writers emit); `None` when it has none.
    fn kids_of(&self, d: &Dict) -> Option<Vec<Object>> {
        match d.get(b"Kids")? {
            Object::Array(a) => Some(a.clone()),
            Object::Ref(r) => match self.get(*r).ok()?.as_ref() {
                Object::Array(a) => Some(a.clone()),
                Object::Dict(_) => Some(vec![Object::Ref(*r)]),
                _ => None,
            },
            _ => None,
        }
    }

    /// Every page in order. A document whose tree root is missing or isn't a node, or whose tree
    /// holds no page though its `/Count` says it has some, falls back to every object that is a
    /// page (see [`is_page`]), in object order.
    pub(crate) fn walk(&self) -> Result<Vec<Leaf>> {
        let root = self.tree_root();
        let mut leaves = self.walk_tree(root, usize::MAX);
        let mut fallback = root.is_none();
        if let Some(root) = root
            && leaves.is_empty()
        {
            fallback = self.get(root).is_ok_and(|o| o.dict().and_then(|d| d.get_int(b"Count")).is_some_and(|n| n > 0));
        }
        if fallback {
            for num in self.object_numbers() {
                let id = Ref::new(num, self.generation_of(Ref::new(num, 0)));
                if let Ok(o) = self.get(id)
                    && o.dict().is_some_and(is_page)
                {
                    leaves.push(Leaf { id, ancestors: Vec::new(), slot: 0, inherited: Vec::new() });
                }
            }
        }
        Ok(leaves)
    }

    /// The tree's first `limit` pages in order, depth first from `root` (the walk stops there,
    /// so an early page doesn't read the whole tree).
    fn walk_tree(&self, root: Option<Ref>, limit: usize) -> Vec<Leaf> {
        let mut leaves = Vec::new();
        if let Some(root) = root {
            let mut seen = NumSet::default();
            // (node, slot in parent, ancestors above it, inherited at its parent)
            let mut stack: Vec<(Ref, usize, Vec<Ref>, Entries)> = vec![(root, 0, Vec::new(), Vec::new())];
            while let Some((id, slot, ancestors, inherited)) = stack.pop() {
                // A node no repair could read is skipped with what's under it.
                let Ok(o) = self.get(id) else { continue };
                let Some(d) = o.dict() else { continue };
                let kids = if d.has_type(b"Page") { None } else { self.kids_of(d) };
                if let Some(kids) = kids {
                    // A node is walked once (a tree that loops back stops there); a page listed
                    // twice is shown twice, as readers do.
                    if !seen.insert(id.num) {
                        continue;
                    }
                    let mut inherited = inherited;
                    for key in INHERITABLE {
                        if let Some(v) = d.get(key) {
                            inherited.retain(|(k, _)| *k != key);
                            inherited.push((key, v.clone()));
                        }
                    }
                    let mut chain = ancestors.clone();
                    chain.push(id);
                    // A dictionary written whole stands for an object (numbered in order).
                    let refs: Vec<(usize, Ref)> = kids
                        .iter()
                        .enumerate()
                        .filter_map(|(i, kid)| match kid {
                            Object::Ref(r) => Some((i, *r)),
                            Object::Dict(d) => Some((i, self.direct_kid(id, i, d))),
                            _ => None,
                        })
                        .collect();
                    for (i, r) in refs.into_iter().rev() {
                        stack.push((r, i, chain.clone(), inherited.clone()));
                    }
                } else if !ancestors.is_empty() {
                    leaves.push(Leaf { id, ancestors, slot, inherited });
                    if leaves.len() >= limit {
                        break;
                    }
                }
            }
        }
        leaves
    }

    /// The number of pages.
    pub fn page_count(&self) -> Result<usize> {
        Ok(self.walk()?.len())
    }

    /// The pages' objects, in order.
    pub fn page_ids(&self) -> Result<Vec<Ref>> {
        Ok(self.walk()?.into_iter().map(|l| l.id).collect())
    }

    /// Every page with its attributes.
    pub fn pages(&self) -> Result<Vec<Page>> {
        self.walk()?.iter().map(|l| self.page_of(l)).collect()
    }

    /// Page `index` (from 0) with its attributes.
    pub fn page(&self, index: usize) -> Result<Page> {
        // The tree read only as far as the page; the whole walk (and its fallback) otherwise.
        let mut leaves = self.walk_tree(self.tree_root(), index.saturating_add(1));
        if leaves.len() <= index {
            leaves = self.walk()?;
        }
        self.page_of(leaves.get(index).ok_or(Error::Invalid("page index past the last page"))?)
    }

    fn page_of(&self, leaf: &Leaf) -> Result<Page> {
        let o = self.get(leaf.id)?;
        let d = o.dict().ok_or(Error::Malformed("page is not a dictionary"))?;
        let attr = |key: &[u8]| d.get(key).or_else(|| leaf.inherited.iter().find(|(k, _)| *k == key).map(|(_, v)| v));
        let media_box = attr(b"MediaBox").and_then(|o| Rect::from_object(self, o)).unwrap_or(LETTER);
        let clip = |o: Option<&Object>| o.and_then(|o| Rect::from_object(self, o)).map(|r| r.intersect(&media_box));
        let crop_box = clip(attr(b"CropBox")).unwrap_or(media_box);
        let rotate = attr(b"Rotate").and_then(|o| self.resolve(o).ok()).and_then(|o| o.as_int()).map_or(0, normalize_rotation);
        // Like the boxes, resources no repair could read count as none: the page still shows.
        let resources = attr(b"Resources").and_then(|o| self.resolve_dict(o).ok().flatten()).unwrap_or_default();
        let user_unit = d
            .get(b"UserUnit")
            .and_then(|o| self.resolve(o).ok())
            .and_then(|o| o.as_f64())
            .filter(|u| *u > 0.0 && u.is_finite())
            .unwrap_or(1.0);
        Ok(Page {
            id: leaf.id,
            media_box,
            crop_box,
            bleed_box: clip(d.get(b"BleedBox")).unwrap_or(crop_box),
            trim_box: clip(d.get(b"TrimBox")).unwrap_or(crop_box),
            art_box: clip(d.get(b"ArtBox")).unwrap_or(crop_box),
            rotate,
            user_unit,
            resources,
        })
    }

    // -----------------------------------------------------------------------------------------
    // Operations

    /// Whether the catalog reads and the pages hang from a page tree (not found by the fallback
    /// scan).
    pub(crate) fn page_tree_sound(&self) -> bool {
        self.catalog().is_ok() && self.tree_root().is_some() && self.walk().is_ok_and(|l| l.iter().all(|l| !l.ancestors.is_empty()))
    }

    /// The walk, after giving a document whose catalog or tree root is missing or damaged a
    /// catalog (its direct dictionary made an object, or a new one) and a flat tree of the pages
    /// the reader found.
    pub(crate) fn walk_for_edit(&mut self) -> Result<Vec<Leaf>> {
        if self.page_tree_sound() {
            let leaves = self.walk()?;
            return if self.own_direct_kids(&leaves)? { self.walk() } else { Ok(leaves) };
        }
        let leaves = self.walk()?;
        for l in &leaves {
            if self.is_direct_kid(l.id) {
                let o = (*self.get(l.id)?).clone();
                self.set_raw(l.id, o);
            }
        }
        let kids: Vec<Object> = leaves.iter().map(|l| Object::Ref(l.id)).collect();
        let mut root = Dict::new();
        root.set(b"Type", name(b"Pages"));
        root.set(b"Kids", Object::Array(kids));
        root.set(b"Count", leaves.len());
        let root = self.add(Object::Dict(root));
        for l in &leaves {
            self.update_dict(l.id, |d| d.set(b"Parent", root))?;
        }
        let cat = match self.catalog() {
            Ok(_) => self.catalog_ref()?,
            Err(_) => {
                let mut cat = self.trailer().get(b"Root").and_then(Object::dict).cloned().unwrap_or_default();
                cat.set(b"Type", name(b"Catalog"));
                let cat = self.add(Object::Dict(cat));
                self.set_trailer(b"Root", Some(Object::Ref(cat)));
                cat
            }
        };
        self.update_dict(cat, |d| d.set(b"Pages", root))?;
        self.walk()
    }

    /// This document as the writers write it: `None` when its catalog and page tree say what
    /// the reader read, otherwise a copy where they do (a tree the reader had to guess rebuilt
    /// flat, and in every node it walked: `/Kids` holding just the children it reached, in
    /// order; `/Count` their pages; every `/Parent` the node above; every `/Type` right; a
    /// page's `/Contents` only streams; a page or node read as a stream a dictionary). So a written file
    /// shows the same pages in every reader.
    pub(crate) fn tidied_for_writing(&self) -> Result<Option<Document>> {
        let (mut doc, leaves) = match self.walk()? {
            leaves if self.catalog().is_ok() && self.tree_root().is_some() && leaves.iter().all(|l| !l.ancestors.is_empty()) => {
                (None, leaves)
            }
            _ => {
                let mut doc = self.clone();
                let leaves = doc.walk_for_edit()?;
                (Some(doc), leaves)
            }
        };
        let fixes = doc.as_ref().unwrap_or(self).page_tree_fixes(&leaves)?;
        let streams: Vec<Ref> = {
            let d = doc.as_ref().unwrap_or(self);
            let mut ids: Vec<Ref> = leaves.iter().flat_map(|l| l.ancestors.iter().copied().chain([l.id])).collect();
            ids.sort_unstable();
            ids.dedup();
            ids.retain(|&id| d.get(id).is_ok_and(|o| matches!(*o, Object::Stream(_))));
            ids
        };
        if !fixes.is_empty() || !streams.is_empty() {
            let doc = doc.get_or_insert_with(|| self.clone());
            doc.apply_fixes(fixes)?;
            doc.own_direct_kids(&leaves)?;
            for id in streams {
                doc.stream_to_dict(id)?;
            }
        }
        Ok(doc)
    }

    /// Page or node `id`, read as a stream (its dictionary was followed by stream data), made a
    /// dictionary; a page's data becomes its contents when it has none.
    fn stream_to_dict(&mut self, id: Ref) -> Result<()> {
        let Object::Stream(s) = &*self.get(id)? else { return Ok(()) };
        let mut page = s.dict.clone();
        let mut content = Dict::new();
        page.remove(b"Length");
        for key in [&b"Filter"[..], b"DecodeParms"] {
            if let Some(v) = page.remove(key) {
                content.set(key, v);
            }
        }
        if !s.data.is_empty() && !page.contains(b"Contents") && !page.contains(b"Kids") {
            let data = s.data.clone();
            let c = self.add(Object::Stream(Box::new(crate::object::Stream { dict: content, data })));
            page.set(b"Contents", Object::Ref(c));
        }
        self.set_raw(id, Object::Dict(page));
        Ok(())
    }

    fn apply_fixes(&mut self, fixes: Vec<(Ref, Entries)>) -> Result<()> {
        for (id, sets) in fixes {
            self.update_dict(id, |d| {
                for (k, v) in sets {
                    if v.is_null() {
                        d.remove(k);
                    } else {
                        d.set(k, v);
                    }
                }
            })?;
        }
        Ok(())
    }

    /// Makes each dictionary written whole in a `/Kids` array that the walk met an object of
    /// its own, with the tree's other fixes (its `/Kids` then refer to it); whether there was any.
    fn own_direct_kids(&mut self, leaves: &[Leaf]) -> Result<bool> {
        let direct: Vec<Ref> =
            leaves.iter().flat_map(|l| l.ancestors.iter().copied().chain([l.id])).filter(|&id| self.is_direct_kid(id)).collect();
        if direct.is_empty() {
            return Ok(false);
        }
        for id in direct {
            if self.is_direct_kid(id) {
                let o = (*self.get(id)?).clone();
                self.set_raw(id, o);
            }
        }
        let fixes = self.page_tree_fixes(leaves)?;
        self.apply_fixes(fixes)?;
        Ok(true)
    }

    /// The entries each walked node and page needs changed to say what the walk read.
    fn page_tree_fixes(&self, leaves: &[Leaf]) -> Result<Vec<(Ref, Entries)>> {
        // Each node once, in the order first reached: its children in order, its pages, the
        // node above. The walk is depth first and visits a node once, so a node's children
        // come in one run.
        let mut nodes: Vec<(Ref, Vec<Object>, usize, Option<Ref>)> = Vec::new();
        let mut index: NumMap<u32, usize> = NumMap::default();
        for l in leaves {
            for (i, &a) in l.ancestors.iter().enumerate() {
                let at = *index.entry(a.num).or_insert_with(|| {
                    nodes.push((a, Vec::new(), 0, i.checked_sub(1).map(|p| l.ancestors[p])));
                    nodes.len() - 1
                });
                let node = &mut nodes[at];
                node.2 += 1;
                // A node holds each child once; a page listed twice is there twice.
                match l.ancestors.get(i + 1) {
                    Some(&child) if node.1.last() == Some(&Object::Ref(child)) => {}
                    Some(&child) => node.1.push(Object::Ref(child)),
                    None => node.1.push(Object::Ref(l.id)),
                }
            }
        }
        // A root with no page under it is still the tree: it says so.
        if nodes.is_empty()
            && let Some(root) = self.tree_root()
        {
            nodes.push((root, Vec::new(), 0, None));
        }
        let mut fixes = Vec::new();
        for (id, kids, count, parent) in nodes {
            let o = self.get(id)?;
            let Some(d) = o.dict() else { continue };
            let mut sets: Entries = Vec::new();
            if !d.has_type(b"Pages") {
                sets.push((b"Type", name(b"Pages")));
            }
            // `/Kids` an array (direct or not) holding just those; a bare reference to one kid is
            // read, but written as an array.
            let kids_array = match d.get(b"Kids") {
                Some(Object::Ref(r)) => self.get(*r).ok().and_then(|o| o.as_array().map(<[Object]>::to_vec)),
                Some(Object::Array(a)) => Some(a.clone()),
                _ => None,
            };
            if kids_array.as_ref() != Some(&kids) {
                sets.push((b"Kids", Object::Array(kids)));
            }
            if d.get_int(b"Count") != Some(count as i64) {
                sets.push((b"Count", Object::from(count)));
            }
            if let Some(p) = parent
                && d.get_ref(b"Parent") != Some(p)
            {
                sets.push((b"Parent", Object::Ref(p)));
            }
            if !sets.is_empty() {
                fixes.push((id, sets));
            }
        }
        for l in leaves {
            let o = self.get(l.id)?;
            let Some(d) = o.dict() else { continue };
            let parent = l.ancestors.last().copied();
            let mut sets: Entries = Vec::new();
            if !d.has_type(b"Page") {
                sets.push((b"Type", name(b"Page")));
            }
            if let Some(p) = parent
                && d.get_ref(b"Parent") != Some(p)
            {
                sets.push((b"Parent", Object::Ref(p)));
            }
            // `/Contents` holds streams only: what's missing or isn't one (it reads as nothing
            // drawn) is left out.
            if let Some(contents) = d.get(b"Contents") {
                let is_stream = |o: &Object| matches!(o, Object::Ref(r) if self.get(*r).is_ok_and(|o| matches!(*o, Object::Stream(_))));
                // (the items, whether they're all streams already)
                let (items, sound) = match contents {
                    Object::Ref(r) => match self.get(*r).ok().as_deref() {
                        Some(Object::Stream(_)) => (Vec::new(), true),
                        Some(Object::Array(a)) => (a.clone(), a.iter().all(is_stream)),
                        _ => (Vec::new(), false),
                    },
                    Object::Array(a) => (a.clone(), a.iter().all(is_stream)),
                    _ => (Vec::new(), false),
                };
                if !sound {
                    let kept: Vec<Object> = items.into_iter().filter(is_stream).collect();
                    sets.push((b"Contents", if kept.is_empty() { Object::Null } else { Object::Array(kept) }));
                }
            }
            if !sets.is_empty() {
                fixes.push((l.id, sets));
            }
        }
        Ok(fixes)
    }

    /// Leaves under each node, from the walk (a wrong `/Count` is corrected where the
    /// operation touches it).
    fn counts(leaves: &[Leaf]) -> HashMap<u32, i64> {
        let mut counts = HashMap::new();
        for l in leaves {
            for a in &l.ancestors {
                *counts.entry(a.num).or_insert(0) += 1;
            }
        }
        counts
    }

    /// A node's `/Kids` (an indirect array followed).
    fn kids(&self, node: Ref) -> Result<Vec<Object>> {
        let o = self.get(node)?;
        let d = o.dict().ok_or(Error::Malformed("page tree node"))?;
        Ok(self.kids_of(d).unwrap_or_default())
    }

    fn set_kids(&mut self, node: Ref, kids: Vec<Object>) -> Result<()> {
        let o = self.get(node)?;
        // An indirect array is changed where it is; a bare reference to a node becomes an array.
        match o.dict().and_then(|d| d.get_ref(b"Kids")).filter(|r| self.get(*r).is_ok_and(|k| k.as_array().is_some())) {
            Some(r) => {
                self.set(r, Object::Array(kids));
                Ok(())
            }
            None => self.update_dict(node, |d| d.set(b"Kids", Object::Array(kids))),
        }
    }

    /// Sets each ancestor's `/Count` to the walk's count plus `delta`.
    fn adjust_counts(&mut self, ancestors: &[Ref], counts: &HashMap<u32, i64>, delta: i64) -> Result<()> {
        for a in ancestors {
            let n = counts.get(&a.num).copied().unwrap_or(0) + delta;
            self.update_dict(*a, |d| d.set(b"Count", n.max(0)))?;
        }
        Ok(())
    }

    /// Where a page goes to become page `index`: (parent, slot, ancestors). An index equal to
    /// the page count appends.
    fn insertion_point(&self, leaves: &[Leaf], index: usize) -> Result<(usize, Vec<Ref>)> {
        if index > leaves.len() {
            return Err(Error::Invalid("page index past the end"));
        }
        if let Some(l) = leaves.get(index) {
            return Ok((l.slot, l.ancestors.clone()));
        }
        match leaves.last() {
            Some(l) => Ok((l.slot + 1, l.ancestors.clone())),
            None => {
                let root = self.pages_root()?;
                Ok((self.kids(root)?.len(), vec![root]))
            }
        }
    }

    /// Puts existing page objects at `index`, `index + 1`, ... Inheritable attributes their new
    /// ancestors would give them and they don't have are set to what they showed before
    /// (`shown`) or the defaults.
    pub(crate) fn place(&mut self, leaves: &[Leaf], index: usize, pages: &[Ref], shown: &[(&'static [u8], Object)]) -> Result<()> {
        let (slot, ancestors) = self.insertion_point(leaves, index)?;
        let parent = *ancestors.last().ok_or(Error::Malformed("page tree"))?;
        // What the new ancestors would pass down.
        let mut inherited: Vec<&[u8]> = Vec::new();
        for a in &ancestors {
            if let Some(d) = self.get(*a)?.dict() {
                inherited.extend(INHERITABLE.iter().filter(|k| d.contains(k)).copied());
            }
        }
        for &page in pages {
            self.update_dict(page, |d| {
                d.set(b"Type", name(b"Page"));
                d.set(b"Parent", parent);
                for (k, v) in shown {
                    if !d.contains(k) {
                        d.set(*k, v.clone());
                    }
                }
                for &k in &inherited {
                    if d.contains(k) {
                        continue;
                    }
                    let default = match k {
                        b"Rotate" => Object::Int(0),
                        b"MediaBox" => LETTER.to_object(),
                        b"CropBox" => d.get(b"MediaBox").cloned().unwrap_or_else(|| LETTER.to_object()),
                        _ => Object::Dict(Dict::new()),
                    };
                    d.set(k, default);
                }
            })?;
        }
        let mut kids = self.kids(parent)?;
        let at = slot.min(kids.len());
        kids.splice(at..at, pages.iter().map(|&p| Object::Ref(p)));
        self.set_kids(parent, kids)?;
        self.adjust_counts(&ancestors, &Self::counts(leaves), pages.len() as i64)
    }

    /// Takes page `index` out of the tree (the page object stays): its parent's `/Kids` and the
    /// counts above it change, and nodes left empty are removed. Returns the page and the
    /// inherited attributes it showed.
    fn detach(&mut self, leaves: &[Leaf], index: usize) -> Result<(Ref, Entries)> {
        let leaf = leaves.get(index).ok_or(Error::Invalid("page index past the last page"))?.clone();
        let counts = Self::counts(leaves);
        let mut child = leaf.id;
        let mut slot = Some(leaf.slot);
        for (depth, &node) in leaf.ancestors.iter().enumerate().rev() {
            let mut kids = self.kids(node)?;
            let at = match slot {
                Some(s) if kids.get(s) == Some(&Object::Ref(child)) => s,
                _ => kids.iter().position(|k| *k == Object::Ref(child)).ok_or(Error::Malformed("page tree"))?,
            };
            kids.remove(at);
            let empty = kids.is_empty() && depth > 0;
            self.set_kids(node, kids)?;
            if !empty {
                break;
            }
            // An empty node below the root goes too.
            self.delete(node);
            child = node;
            slot = None;
        }
        let live: Vec<Ref> = leaf.ancestors.iter().copied().filter(|a| !self.get(*a).is_ok_and(|o| o.is_null())).collect();
        self.adjust_counts(&live, &counts, -1)?;
        Ok((leaf.id, leaf.inherited))
    }

    /// Inserts a new page made from `page` (a page dictionary; `/Type` and `/Parent` are set) so
    /// it becomes page `index`; `index` equal to the page count appends.
    pub fn insert_page(&mut self, index: usize, page: Dict) -> Result<Ref> {
        let leaves = self.walk_for_edit()?;
        if index > leaves.len() {
            return Err(Error::Invalid("page index past the end"));
        }
        let id = self.add(Object::Dict(page));
        self.place(&leaves, index, &[id], &[])?;
        Ok(id)
    }

    /// Removes page `index`. Its object is deleted, and form fields whose widgets were on it are
    /// taken out of the form.
    pub fn remove_page(&mut self, index: usize) -> Result<()> {
        let leaves = self.walk_for_edit()?;
        let (id, _) = self.detach(&leaves, index)?;
        if leaves.iter().filter(|l| l.id == id).count() > 1 {
            // The tree lists the same object at another place too: that page stays as it is.
            return Ok(());
        }
        let annots = self.annotation_refs(id)?;
        for a in annots {
            if self.get(a)?.dict().is_some_and(|d| d.get_name(b"Subtype") == Some(b"Widget")) {
                self.unlink_field(a, 0)?;
            }
        }
        self.delete(id);
        Ok(())
    }

    /// Moves page `from` so it becomes page `to` (both indices into the page order before the
    /// move; `to` counts the pages in the new order).
    pub fn move_page(&mut self, from: usize, to: usize) -> Result<()> {
        let leaves = self.walk_for_edit()?;
        if from >= leaves.len() || to >= leaves.len() {
            return Err(Error::Invalid("page index past the last page"));
        }
        if from == to {
            return Ok(());
        }
        let (id, shown) = self.detach(&leaves, from)?;
        let leaves = self.walk()?;
        self.place(&leaves, to, &[id], &shown)
    }

    /// Copies page `index` so the copy becomes page `to`; the copy shares content and resources
    /// with the original and gets copies of its annotations. Returns the copy.
    pub fn duplicate_page(&mut self, index: usize, to: usize) -> Result<Ref> {
        let leaves = self.walk_for_edit()?;
        let leaf = leaves.get(index).ok_or(Error::Invalid("page index past the last page"))?.clone();
        if to > leaves.len() {
            return Err(Error::Invalid("page index past the end"));
        }
        let copy = self.copy_page(leaf.id)?;
        self.place(&leaves, to, &[copy], &leaf.inherited)?;
        Ok(copy)
    }

    /// A copy of page object `page`, outside the tree: it shares content and resources and gets
    /// copies of the annotations.
    fn copy_page(&mut self, page: Ref) -> Result<Ref> {
        let mut d = self.get(page)?.dict().cloned().ok_or(Error::Malformed("page is not a dictionary"))?;
        d.remove(b"Parent");
        // A tagged document's structure points at one page; the copy isn't part of it.
        d.remove(b"StructParents");
        d.remove(b"Annots");
        let copy = self.add(Object::Dict(d));
        let annots = self.copy_annotations(page, copy)?;
        if !annots.is_empty() {
            self.update_dict(copy, |d| d.set(b"Annots", Object::Array(annots)))?;
        }
        Ok(copy)
    }

    /// Page `index`, ready for a change that is its own: where the tree lists the same object
    /// at another place too, a copy takes this place first, so the other page stays as it is.
    fn page_to_edit(&mut self, index: usize) -> Result<Page> {
        let leaves = self.walk_for_edit()?;
        let leaf = leaves.get(index).ok_or(Error::Invalid("page index past the last page"))?;
        if leaves.iter().filter(|l| l.id == leaf.id).count() > 1 {
            let parent = *leaf.ancestors.last().ok_or(Error::Malformed("page tree"))?;
            let mut kids = self.kids(parent)?;
            if kids.get(leaf.slot) != Some(&Object::Ref(leaf.id)) {
                return Err(Error::Malformed("page tree"));
            }
            let copy = self.copy_page(leaf.id)?;
            self.update_dict(copy, |d| d.set(b"Parent", parent))?;
            kids[leaf.slot] = Object::Ref(copy);
            self.set_kids(parent, kids)?;
        }
        self.page(index)
    }

    /// Turns page `index` by `degrees` clockwise (a multiple of 90).
    pub fn rotate_page(&mut self, index: usize, degrees: i64) -> Result<()> {
        if degrees % 90 != 0 {
            return Err(Error::Invalid("rotation not a multiple of 90"));
        }
        let page = self.page_to_edit(index)?;
        let r = (page.rotate as i64 + degrees).rem_euclid(360);
        self.update_dict(page.id, |d| d.set(b"Rotate", r))
    }

    /// Sets page `index`'s box (None removes it; the media box can't be removed).
    pub fn set_page_box(&mut self, index: usize, kind: BoxKind, rect: Option<Rect>) -> Result<()> {
        let page = self.page_to_edit(index)?;
        match rect {
            Some(r) => self.update_dict(page.id, |d| d.set(kind.key(), r.to_object())),
            None if kind == BoxKind::Media => Err(Error::Invalid("a page needs a media box")),
            None => {
                // An inherited box can only be overridden: give the page its media box instead.
                let leaves = self.walk()?;
                let inherited = leaves[index].inherited.iter().any(|(k, _)| *k == kind.key());
                self.update_dict(page.id, |d| {
                    if inherited {
                        d.set(kind.key(), page.media_box.to_object());
                    } else {
                        d.remove(kind.key());
                    }
                })
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Annotations and form fields of pages being changed

    /// The references in a page's `/Annots`.
    pub(crate) fn annotation_refs(&self, page: Ref) -> Result<Vec<Ref>> {
        let o = self.get(page)?;
        let Some(a) = o.dict().and_then(|d| d.get(b"Annots")) else { return Ok(Vec::new()) };
        Ok(self.resolve(a)?.as_array().map(|a| a.iter().filter_map(Object::as_ref).collect()).unwrap_or_default())
    }

    /// Copies page `from`'s annotations for page `to`: new objects with `/P` set to `to`, links
    /// between them (`/Popup`, `/IRT`, a popup's `/Parent`) kept among the copies. A widget joins
    /// its field (the copy shows the same field); a widget that is its own field becomes a new
    /// field named after the original. Returns the new `/Annots` array.
    fn copy_annotations(&mut self, from: Ref, to: Ref) -> Result<Vec<Object>> {
        let o = self.get(from)?;
        let Some(list) = o.dict().and_then(|d| d.get(b"Annots")) else { return Ok(Vec::new()) };
        let list = self.resolve(list)?.as_array().map(<[Object]>::to_vec).unwrap_or_default();
        let mut map: HashMap<Ref, Ref> = HashMap::new();
        for a in &list {
            if let Object::Ref(r) = a {
                let n = self.add(Object::Null);
                map.insert(*r, n);
            }
        }
        let mut out = Vec::with_capacity(list.len());
        for a in &list {
            let (src, dst) = match a {
                Object::Ref(r) => (self.get(*r)?.dict().cloned(), Some(map[r])),
                Object::Dict(d) => (Some(d.clone()), None),
                _ => (None, None),
            };
            let Some(mut d) = src else { continue };
            d.set(b"P", to);
            d.remove(b"StructParent");
            for key in [&b"Popup"[..], b"IRT", b"Parent"] {
                if let Some(r) = d.get_ref(key)
                    && let Some(n) = map.get(&r)
                {
                    d.set(key, *n);
                }
            }
            let widget = d.get_name(b"Subtype") == Some(b"Widget");
            let field_parent = d.get_ref(b"Parent").filter(|p| !map.values().any(|n| n == p));
            match dst {
                Some(dst) => {
                    if widget && d.contains(b"T") && field_parent.is_none() {
                        let t = d.get(b"T").and_then(Object::as_string).map(crate::text::decode).unwrap_or_default();
                        d.set(b"T", Object::String(crate::text::encode(&format!("{t}#{}", dst.num))));
                    }
                    self.set(dst, Object::Dict(d));
                    if widget {
                        match field_parent {
                            Some(p) => {
                                let mut kids = self
                                    .get(p)?
                                    .dict()
                                    .and_then(|d| d.get(b"Kids"))
                                    .map(|k| self.resolve(k))
                                    .transpose()?
                                    .and_then(|k| k.as_array().map(<[Object]>::to_vec))
                                    .unwrap_or_default();
                                kids.push(Object::Ref(dst));
                                self.set_entry(p, b"Kids", Object::Array(kids))?;
                            }
                            None => self.add_form_field(dst)?,
                        }
                    }
                    out.push(Object::Ref(dst));
                }
                None => out.push(Object::Dict(d)),
            }
        }
        Ok(out)
    }

    /// Sets `key` of object `holder` to `value`; when the entry is a reference, the object it
    /// refers to is replaced instead (an indirect array stays indirect).
    pub(crate) fn set_entry(&mut self, holder: Ref, key: &[u8], value: Object) -> Result<()> {
        match self.get(holder)?.dict().and_then(|d| d.get_ref(key)) {
            Some(r) => {
                self.set(r, value);
                Ok(())
            }
            None => self.update_dict(holder, |d| d.set(key, value)),
        }
    }

    /// The interactive form dictionary (`/AcroForm`), and the object that holds it.
    fn acroform(&self) -> Result<Option<(Ref, Dict)>> {
        let cat_ref = self.catalog_ref()?;
        let cat = self.catalog()?;
        Ok(match cat.get(b"AcroForm") {
            Some(Object::Ref(r)) => self.get(*r)?.dict().cloned().map(|d| (*r, d)),
            Some(Object::Dict(d)) => Some((cat_ref, d.clone())),
            _ => None,
        })
    }

    /// Changes the form dictionary with `f` (creating an empty one when there is none).
    pub(crate) fn update_acroform(&mut self, f: impl FnOnce(&mut Dict)) -> Result<()> {
        let cat_ref = self.catalog_ref()?;
        match self.acroform()? {
            Some((holder, mut d)) if holder != cat_ref => {
                f(&mut d);
                self.set(holder, Object::Dict(d));
                Ok(())
            }
            other => {
                let mut d = other.map(|(_, d)| d).unwrap_or_default();
                f(&mut d);
                self.update_dict(cat_ref, |c| c.set(b"AcroForm", Object::Dict(d)))
            }
        }
    }

    /// The form's top-level fields.
    pub(crate) fn form_fields(&self) -> Result<Vec<Object>> {
        let Some((_, d)) = self.acroform()? else { return Ok(Vec::new()) };
        Ok(match d.get(b"Fields") {
            Some(f) => self.resolve(f)?.as_array().map(<[Object]>::to_vec).unwrap_or_default(),
            None => Vec::new(),
        })
    }

    fn set_form_fields(&mut self, fields: Vec<Object>) -> Result<()> {
        let indirect = self.acroform()?.and_then(|(_, d)| d.get_ref(b"Fields"));
        match indirect {
            Some(r) => {
                self.set(r, Object::Array(fields));
                Ok(())
            }
            None => self.update_acroform(|d| d.set(b"Fields", Object::Array(fields))),
        }
    }

    /// Adds a top-level field to the form.
    pub(crate) fn add_form_field(&mut self, field: Ref) -> Result<()> {
        let mut fields = self.form_fields()?;
        if !fields.contains(&Object::Ref(field)) {
            fields.push(Object::Ref(field));
            self.set_form_fields(fields)?;
        }
        Ok(())
    }

    /// Takes a widget or field out of the form: out of its parent's `/Kids` (a parent left
    /// without kids goes too) or, at the top, out of the form's `/Fields`.
    fn unlink_field(&mut self, field: Ref, depth: usize) -> Result<()> {
        if depth > 32 {
            return Err(Error::Limit("form fields nested too deep"));
        }
        let parent = self.get(field)?.dict().and_then(|d| d.get_ref(b"Parent"));
        match parent {
            Some(p) => {
                let Some(pd) = self.get(p)?.dict().cloned() else { return Ok(()) };
                let mut kids = match pd.get(b"Kids") {
                    Some(k) => self.resolve(k)?.as_array().map(<[Object]>::to_vec).unwrap_or_default(),
                    None => return Ok(()),
                };
                kids.retain(|k| *k != Object::Ref(field));
                let empty = kids.is_empty();
                self.set_entry(p, b"Kids", Object::Array(kids))?;
                if empty {
                    self.unlink_field(p, depth + 1)?;
                }
            }
            None => {
                let mut fields = self.form_fields()?;
                let before = fields.len();
                fields.retain(|f| *f != Object::Ref(field));
                if fields.len() != before {
                    self.set_form_fields(fields)?;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::document::tests::{file, pages_file};

    /// The text drawn by each page's content stream ("Page n").
    pub(crate) fn page_labels(doc: &Document) -> Vec<String> {
        doc.page_ids()
            .unwrap()
            .iter()
            .map(|&id| {
                let p = doc.get(id).unwrap();
                let c = p.dict().unwrap().get(b"Contents").cloned().unwrap();
                let s = doc.resolve(&c).unwrap();
                let data = doc.decode_stream(s.as_stream().unwrap()).unwrap().data;
                let t = String::from_utf8_lossy(&data).into_owned();
                t[t.find('(').unwrap() + 1..t.find(')').unwrap()].to_string()
            })
            .collect()
    }

    /// The tree is consistent: every node's /Count is its leaves, every page's /Parent is the
    /// node holding it.
    pub(crate) fn check_tree(doc: &Document) {
        fn count(doc: &Document, node: Ref, parent: Option<Ref>) -> i64 {
            let o = doc.get(node).unwrap();
            let d = o.dict().unwrap();
            if let Some(p) = parent {
                assert_eq!(d.get_ref(b"Parent"), Some(p), "parent of {node:?}");
            }
            if d.has_type(b"Page") {
                return 1;
            }
            let kids = doc.resolve(d.get(b"Kids").unwrap()).unwrap();
            let n: i64 = kids.as_array().unwrap().iter().map(|k| count(doc, k.as_ref().unwrap(), Some(node))).sum();
            assert_eq!(d.get_int(b"Count"), Some(n), "count of {node:?}");
            n
        }
        count(doc, doc.pages_root().unwrap(), None);
    }

    /// A two-level tree: the root holds two nodes of three pages; the second node rotates its
    /// pages and has its own media box and resources.
    pub(crate) fn nested_file() -> Vec<u8> {
        let mut objects: Vec<Vec<u8>> = vec![
            b"<</Type/Catalog/Pages 2 0 R>>".to_vec(),
            b"<</Type/Pages/Kids[3 0 R 4 0 R]/Count 6/MediaBox[0 0 612 792]/Resources<</Font<</F1 5 0 R>>>>>>".to_vec(),
            b"<</Type/Pages/Parent 2 0 R/Kids[6 0 R 8 0 R 10 0 R]/Count 3>>".to_vec(),
            b"<</Type/Pages/Parent 2 0 R/Kids 18 0 R/Count 3/Rotate 90/MediaBox[0 0 400 300]/CropBox[10 10 390 290]>>".to_vec(),
            b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>".to_vec(),
        ];
        for i in 0..6 {
            let parent = if i < 3 { 3 } else { 4 };
            objects.push(format!("<</Type/Page/Parent {parent} 0 R/Contents {} 0 R>>", 7 + 2 * i).into_bytes());
            let content = format!("BT /F1 12 Tf 72 720 Td (Page {}) Tj ET", i + 1);
            objects.push(format!("<</Length {}>>\nstream\n{content}\nendstream", content.len()).into_bytes());
        }
        objects.push(b"[12 0 R 14 0 R 16 0 R]".to_vec());
        let refs: Vec<&[u8]> = objects.iter().map(|o| o.as_slice()).collect();
        file(&refs, "")
    }

    #[test]
    fn reading_with_inheritance() {
        let doc = Document::open(nested_file(), "").unwrap();
        assert_eq!(doc.page_count().unwrap(), 6);
        assert_eq!(page_labels(&doc), ["1", "2", "3", "4", "5", "6"].map(|n| format!("Page {n}")));
        let pages = doc.pages().unwrap();
        assert_eq!((pages[0].media_box, pages[0].rotate), (LETTER, 0));
        assert_eq!(pages[0].resources.get_dict(b"Font").unwrap().get_ref(b"F1"), Some(Ref::new(5, 0)));
        assert_eq!(pages[4].media_box, Rect::new(0.0, 0.0, 400.0, 300.0));
        assert_eq!(pages[4].crop_box, Rect::new(10.0, 10.0, 390.0, 290.0));
        assert_eq!((pages[4].rotate, pages[4].trim_box), (90, pages[4].crop_box));
        assert!(pages[4].resources.contains(b"Font"));
        assert_eq!(doc.page(5).unwrap().id, Ref::new(16, 0));
        assert!(doc.page(6).is_err());
        // Each page alone (the walk stops there) is the page the whole walk gives.
        for (i, p) in pages.iter().enumerate() {
            assert_eq!(&doc.page(i).unwrap(), p);
        }
        check_tree(&doc);
    }

    #[test]
    fn unreadable_resources_count_as_none() {
        // The resources' object nests past the parser's limit: nothing reads it.
        let deep = [b"<</X".repeat(crate::parser::MAX_DEPTH + 4), b">>".repeat(crate::parser::MAX_DEPTH + 4)].concat();
        let doc = Document::open(
            crate::document::tests::file(
                &[
                    b"<</Type/Catalog/Pages 2 0 R>>",
                    b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
                    b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 50 50]/Resources 4 0 R>>",
                    &deep,
                ],
                "",
            ),
            "",
        )
        .unwrap();
        assert!(doc.get(Ref::new(4, 0)).is_err());
        let pages = doc.pages().unwrap();
        assert_eq!((pages[0].media_box, pages[0].resources.len()), (Rect::new(0.0, 0.0, 50.0, 50.0), 0));
    }

    #[test]
    fn cycles_and_damage() {
        // The root's kids include the root itself and a page twice.
        let f = file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[2 0 R 3 0 R 3 0 R 9 0 R]/Count 3>>",
                b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 -20]/Rotate -90/CropBox[5 5 100 100]>>",
            ],
            "",
        );
        let doc = Document::open(f, "").unwrap();
        let pages = doc.pages().unwrap();
        // The loop isn't followed; the page listed twice is shown twice.
        assert_eq!(pages.len(), 2);
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0), Ref::new(3, 0)]);
        assert_eq!(pages[0].media_box, Rect::new(0.0, -20.0, 10.0, 0.0));
        assert_eq!(pages[0].crop_box, Rect::new(5.0, -20.0, 10.0, 0.0).intersect(&Rect::new(5.0, 5.0, 100.0, 100.0)));
        assert_eq!(pages[0].rotate, 270);
        // No page tree: pages are found by their type.
        let f = file(&[b"<</Type/Catalog>>", b"<</Type/Page/Rotate 45>>", b"<</Type/Page>>"], "");
        let mut doc = Document::open(f, "").unwrap();
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(2, 0), Ref::new(3, 0)]);
        assert_eq!(doc.page(0).unwrap().rotate, 0);
        // Editing gives it a tree.
        doc.rotate_page(1, 90).unwrap();
        doc.move_page(1, 0).unwrap();
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0), Ref::new(2, 0)]);
        check_tree(&doc);
        // `/Kids` as a bare reference to the one page; editing writes it as an array.
        let f =
            file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids 3 0 R/Count 1>>", b"<</Type/Page/Parent 2 0 R/Rotate 90>>"], "");
        let mut doc = Document::open(f, "").unwrap();
        assert!(doc.page_tree_sound());
        assert_eq!((doc.page_ids().unwrap(), doc.page(0).unwrap().rotate), (vec![Ref::new(3, 0)], 90));
        doc.insert_page(1, Dict::new()).unwrap();
        assert_eq!(doc.page_count().unwrap(), 2);
        check_tree(&doc);
        // A tree with no pages though its count says one: the pages are found by their type.
        let f = file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[(junk)]/Count 1>>", b"<</Type/Page/Parent 2 0 R>>"], "");
        let doc = Document::open(f, "").unwrap();
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0)]);
        assert!(!doc.page_tree_sound());
        let f = file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[]/Count 0>>", b"<</Type/Page>>"], "");
        assert_eq!(Document::open(f, "").unwrap().page_count().unwrap(), 0);
        // A tree without `/Kids` and a page whose `/Type` is damaged: still found, but not the
        // annotation or the form XObject.
        let f = file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Pages/Kids/Count 1>>",
                b"<</Type/P;ge/Parent 2 0 R/MediaBox[0 0 10 10]/Annots[4 0 R]>>",
                b"<</Type/Annot/Subtype/Popup/Parent 3 0 R/Contents(x)>>",
                b"<</Subtype/Form/BBox[0 0 1 1]/Length 0>>stream\n\nendstream",
            ],
            "",
        );
        assert_eq!(Document::open(f, "").unwrap().page_ids().unwrap(), [Ref::new(3, 0)]);
        // A table that has the tree root free: the file is scanned for it.
        let mut f = file(&[b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>", b"<</Type/Page/Parent 2 0 R>>"], "");
        let rows: Vec<usize> = (0..f.len() - 20).filter(|&i| f[i..i + 20].ends_with(b" 00000 n\r\n")).collect();
        f[rows[1] + 17] = b'f'; // object 2
        let doc = Document::open(f, "").unwrap();
        assert!(!doc.repaired());
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0)]);
        assert!(doc.repaired());
    }

    #[test]
    fn a_page_object_listed_twice_is_edited_in_one_place() {
        let f = file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Kids[3 0 R 3 0 R 4 0 R]/Count 3/MediaBox[0 0 200 300]>>",
                b"<</Type/Page/Parent 2 0 R/Annots[5 0 R]>>",
                b"<</Type/Page/Parent 2 0 R>>",
                b"<</Type/Annot/Subtype/Text/Rect[0 0 10 10]/P 3 0 R>>",
            ],
            "",
        );
        let mut doc = Document::open(f.clone(), "").unwrap();
        doc.rotate_page(1, 90).unwrap();
        let ids = doc.page_ids().unwrap();
        assert_eq!((ids[0], ids[2]), (Ref::new(3, 0), Ref::new(4, 0)));
        assert_ne!(ids[1], ids[0]);
        assert_eq!(
            doc.pages().unwrap().iter().map(|p| (p.rotate, p.media_box.height())).collect::<Vec<_>>(),
            [(0, 300.0), (90, 300.0), (0, 300.0)]
        );
        // The copy has its own annotation, pointing at it.
        let annots = doc.page_annotations(1).unwrap();
        assert_eq!(annots.len(), 1);
        assert_ne!(annots[0], Object::Ref(Ref::new(5, 0)));
        assert_eq!(doc.get(annots[0].as_ref().unwrap()).unwrap().dict().unwrap().get_ref(b"P"), Some(ids[1]));
        check_tree(&doc);
        doc.set_page_box(0, BoxKind::Crop, Some(Rect::new(0.0, 0.0, 50.0, 50.0))).unwrap();
        assert_eq!(doc.page(0).unwrap().id, Ref::new(3, 0));
        assert_eq!(doc.page(1).unwrap().crop_box, Rect::new(0.0, 0.0, 200.0, 300.0));

        // Removing one place leaves the page shown at the other whole.
        let mut doc = Document::open(f, "").unwrap();
        doc.remove_page(0).unwrap();
        assert_eq!(doc.page_ids().unwrap(), [Ref::new(3, 0), Ref::new(4, 0)]);
        assert_eq!(doc.page_annotations(0).unwrap(), [Object::Ref(Ref::new(5, 0))]);
        assert!(doc.get(Ref::new(5, 0)).unwrap().dict().is_some());
        check_tree(&doc);
    }

    #[test]
    fn pages_written_whole_in_kids() {
        // A node and two pages written in `/Kids` instead of referred to.
        let f = file(
            &[
                b"<</Type/Catalog/Pages 2 0 R>>",
                b"<</Type/Pages/Count 2/Kids[<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>> \
                  <</Type/Pages/Parent 2 0 R/Count 1/Kids[<</Type/Page/MediaBox[0 0 20 20]/Contents 3 0 R>>]>>]>>",
                b"<</Length 0>>stream\n\nendstream",
            ],
            "",
        );
        let widths = |d: &Document| d.pages().unwrap().iter().map(|p| p.media_box.width()).collect::<Vec<_>>();
        let mut doc = Document::open(f.clone(), "").unwrap();
        assert_eq!(widths(&doc), [10.0, 20.0]);
        let ids = doc.page_ids().unwrap();
        assert_eq!(ids, doc.page_ids().unwrap()); // the same numbers each walk
        assert!(ids.iter().all(|id| id.num >= 4) && ids[0].num < ids[1].num);
        // New objects don't take those numbers, in this document or a copy.
        let copy = doc.clone();
        assert!(doc.add(Object::Null).num > ids[1].num);
        assert!(copy.clone().add(Object::Null).num > ids[1].num);
        // A full rewrite makes them objects.
        let back = Document::open(doc.save_full(&crate::write::WriteOptions::default()).unwrap(), "").unwrap();
        assert_eq!(widths(&back), [10.0, 20.0]);
        check_tree(&back);
        // An edit does too, so the incremental update shows it in every reader.
        let mut doc = Document::open(f.clone(), "").unwrap();
        doc.rotate_page(1, 90).unwrap();
        let back = Document::open(doc.save_incremental().unwrap(), "").unwrap();
        assert!(!back.repaired());
        assert_eq!(back.pages().unwrap().iter().map(|p| p.rotate).collect::<Vec<_>>(), [0, 90]);
        check_tree(&back);
        let root = back.get(back.pages_root().unwrap()).unwrap();
        assert!(root.dict().unwrap().get_array(b"Kids").unwrap().iter().all(|k| matches!(k, Object::Ref(_))));
        // Edited through any change to the page, too.
        let mut doc = Document::open(f, "").unwrap();
        let first = doc.page_ids().unwrap()[0];
        doc.update_dict(first, |d| d.set(b"UserUnit", 2)).unwrap();
        let back = Document::open(doc.save_incremental().unwrap(), "").unwrap();
        assert_eq!(back.page(0).unwrap().user_unit, 2.0);
    }

    #[test]
    fn insert_remove_move() {
        let mut doc = Document::open(nested_file(), "").unwrap();
        let mut blank = Dict::new();
        blank.set(b"MediaBox", Rect::new(0.0, 0.0, 100.0, 100.0).to_object());
        let content = doc.add(Object::from(crate::object::Stream::new(Dict::new(), b"BT (Page new) Tj ET".to_vec())));
        blank.set(b"Contents", content);
        // Inserted among rotated pages, it isn't rotated and keeps its own box.
        let new = doc.insert_page(4, blank).unwrap();
        check_tree(&doc);
        let p = doc.page(4).unwrap();
        assert_eq!((p.id, p.rotate, p.crop_box), (new, 0, Rect::new(0.0, 0.0, 100.0, 100.0)));
        assert_eq!(page_labels(&doc), ["Page 1", "Page 2", "Page 3", "Page 4", "Page new", "Page 5", "Page 6"]);

        // Moving a page out of the rotated node keeps how it shows.
        let before = doc.page(5).unwrap();
        doc.move_page(5, 0).unwrap();
        check_tree(&doc);
        let after = doc.page(0).unwrap();
        assert_eq!((after.rotate, after.media_box, after.crop_box), (before.rotate, before.media_box, before.crop_box));
        assert_eq!(page_labels(&doc), ["Page 5", "Page 1", "Page 2", "Page 3", "Page 4", "Page new", "Page 6"]);
        // And moving a page into it doesn't rotate it.
        doc.move_page(1, 6).unwrap();
        check_tree(&doc);
        assert_eq!(doc.page(6).unwrap().rotate, 0);
        assert_eq!(page_labels(&doc), ["Page 5", "Page 2", "Page 3", "Page 4", "Page new", "Page 6", "Page 1"]);

        // Removing every page of the first node removes the node.
        for _ in 0..3 {
            doc.remove_page(1).unwrap();
        }
        check_tree(&doc);
        assert_eq!(page_labels(&doc), ["Page 5", "Page new", "Page 6", "Page 1"]);
        // Removing every page of a node removes the node; the root stays.
        for _ in 0..4 {
            doc.remove_page(0).unwrap();
        }
        assert!(doc.get(Ref::new(3, 0)).unwrap().is_null() && doc.get(Ref::new(4, 0)).unwrap().is_null());
        check_tree(&doc);
        // Inserting into an empty tree and at the end.
        assert_eq!(doc.page_count().unwrap(), 0);
        doc.insert_page(0, Dict::new()).unwrap();
        doc.insert_page(1, Dict::new()).unwrap();
        check_tree(&doc);
        assert_eq!(doc.page_count().unwrap(), 2);
        assert!(doc.insert_page(5, Dict::new()).is_err());
        assert!(doc.remove_page(2).is_err());
        assert!(doc.move_page(0, 2).is_err());
        doc.move_page(1, 1).unwrap();
    }

    #[test]
    fn rotate_and_boxes() {
        let mut doc = Document::open(nested_file(), "").unwrap();
        doc.rotate_page(4, 90).unwrap();
        assert_eq!(doc.page(4).unwrap().rotate, 180);
        doc.rotate_page(0, -90).unwrap();
        assert_eq!(doc.page(0).unwrap().rotate, 270);
        assert!(doc.rotate_page(0, 45).is_err());
        let r = Rect::new(50.0, 50.0, 300.5, 400.0);
        doc.set_page_box(0, BoxKind::Crop, Some(r)).unwrap();
        assert_eq!(doc.page(0).unwrap().crop_box, r);
        doc.set_page_box(0, BoxKind::Crop, None).unwrap();
        assert_eq!(doc.page(0).unwrap().crop_box, LETTER);
        // An inherited crop box is overridden with the media box.
        doc.set_page_box(3, BoxKind::Crop, None).unwrap();
        assert_eq!(doc.page(3).unwrap().crop_box, Rect::new(0.0, 0.0, 400.0, 300.0));
        doc.set_page_box(1, BoxKind::Trim, Some(r)).unwrap();
        assert_eq!(doc.page(1).unwrap().trim_box, r);
        assert!(doc.set_page_box(1, BoxKind::Media, None).is_err());
        for k in [BoxKind::Media, BoxKind::Bleed, BoxKind::Art] {
            assert!(k.key().ends_with(b"Box"));
        }
        assert_eq!(r.to_object(), Object::Array(vec![Object::Int(50), Object::Int(50), Object::Real(300.5), Object::Int(400)]));
        assert_eq!((r.width(), r.height()), (250.5, 350.0));
        assert_eq!(Rect::new(0.0, 0.0, 1.0, 1.0).intersect(&Rect::new(2.0, 2.0, 3.0, 3.0)), Rect::new(2.0, 2.0, 2.0, 2.0));
    }

    /// A page with a link, a text note with its popup, and two widgets: one a field of its own,
    /// one the kid of a field.
    pub(crate) fn form_file() -> Vec<u8> {
        file(
            &[
                b"<</Type/Catalog/Pages 2 0 R/AcroForm<</Fields[6 0 R 7 0 R]>>>>",
                b"<</Type/Pages/Kids[3 0 R 10 0 R]/Count 2/MediaBox[0 0 612 792]>>",
                b"<</Type/Page/Parent 2 0 R/Annots[4 0 R 5 0 R 6 0 R 8 0 R 9 0 R]/Contents 11 0 R/StructParents 0>>",
                b"<</Type/Annot/Subtype/Text/P 3 0 R/Popup 5 0 R/Rect[0 0 10 10]>>",
                b"<</Type/Annot/Subtype/Popup/P 3 0 R/Parent 4 0 R/Rect[0 0 10 10]>>",
                b"<</Type/Annot/Subtype/Widget/FT/Tx/T(own)/P 3 0 R/Rect[0 0 10 10]>>",
                b"<</FT/Tx/T(parent)/Kids[8 0 R 12 0 R]>>",
                b"<</Type/Annot/Subtype/Widget/Parent 7 0 R/P 3 0 R/Rect[0 0 10 10]>>",
                b"<</Type/Annot/Subtype/Link/P 3 0 R/Dest[10 0 R/Fit]/Rect[0 0 10 10]>>",
                b"<</Type/Page/Parent 2 0 R/Contents 13 0 R/Annots[12 0 R]>>",
                b"<</Length 21>>\nstream\nBT (Page 1) Tj ET    \nendstream",
                b"<</Type/Annot/Subtype/Widget/Parent 7 0 R/P 10 0 R/Rect[0 0 10 10]>>",
                b"<</Length 21>>\nstream\nBT (Page 2) Tj ET    \nendstream",
            ],
            "",
        )
    }

    #[test]
    fn duplicate_copies_annotations_and_widgets() {
        let mut doc = Document::open(form_file(), "").unwrap();
        let copy = doc.duplicate_page(0, 2).unwrap();
        check_tree(&doc);
        assert_eq!(page_labels(&doc), ["Page 1", "Page 2", "Page 1"]);
        let d = doc.get(copy).unwrap().dict().unwrap().clone();
        assert!(!d.contains(b"StructParents"));
        // Same content stream, new annotations.
        assert_eq!(d.get_ref(b"Contents"), Some(Ref::new(11, 0)));
        let annots = doc.annotation_refs(copy).unwrap();
        assert_eq!(annots.len(), 5);
        assert!(annots.iter().all(|a| a.num > 13));
        let note = doc.get(annots[0]).unwrap().dict().unwrap().clone();
        assert_eq!(note.get_ref(b"P"), Some(copy));
        assert_eq!(note.get_ref(b"Popup"), Some(annots[1]));
        assert_eq!(doc.get(annots[1]).unwrap().dict().unwrap().get_ref(b"Parent"), Some(annots[0]));
        // The own-field widget became a new field; the kid joined its field.
        let fields = doc.form_fields().unwrap();
        assert_eq!(fields.len(), 3);
        let own = doc.get(annots[2]).unwrap().dict().unwrap().clone();
        assert_eq!(doc.get(annots[4]).unwrap().dict().unwrap().get_array(b"Dest").unwrap()[0], Object::Ref(Ref::new(10, 0)));
        assert_eq!(crate::text::decode(own.get(b"T").unwrap().as_string().unwrap()), format!("own#{}", annots[2].num));
        let parent_kids = doc.get(Ref::new(7, 0)).unwrap().dict().unwrap().get_array(b"Kids").unwrap().to_vec();
        assert_eq!(parent_kids.len(), 3);
        assert!(doc.duplicate_page(0, 9).is_err());
        assert!(doc.duplicate_page(9, 0).is_err());
    }

    #[test]
    fn remove_takes_widgets_out_of_the_form() {
        let mut doc = Document::open(form_file(), "").unwrap();
        doc.remove_page(0).unwrap();
        check_tree(&doc);
        // "own" is gone from /Fields; "parent" keeps its kid on page 2.
        assert_eq!(doc.form_fields().unwrap(), [Object::Ref(Ref::new(7, 0))]);
        assert_eq!(doc.get(Ref::new(7, 0)).unwrap().dict().unwrap().get_array(b"Kids").unwrap(), [Object::Ref(Ref::new(12, 0))]);
        // Removing page 2 too empties the parent field, which leaves the form.
        doc.remove_page(0).unwrap();
        assert!(doc.form_fields().unwrap().is_empty());
        assert!(doc.get(Ref::new(3, 0)).unwrap().is_null());
    }

    #[test]
    fn indirect_kids_and_fields() {
        let mut doc = Document::open(nested_file(), "").unwrap();
        doc.remove_page(4).unwrap();
        // Node 4's kids are the indirect array 18, which is changed in place.
        assert_eq!(doc.get(Ref::new(18, 0)).unwrap().as_array().unwrap().len(), 2);
        check_tree(&doc);
        doc.update_acroform(|d| d.set(b"NeedAppearances", true)).unwrap();
        assert!(doc.catalog().unwrap().get_dict(b"AcroForm").unwrap().contains(b"NeedAppearances"));
        let fields = doc.add(Object::Array(vec![]));
        doc.update_acroform(|d| d.set(b"Fields", fields)).unwrap();
        doc.add_form_field(Ref::new(5, 0)).unwrap();
        assert_eq!(doc.get(fields).unwrap().as_array().unwrap().len(), 1);
        let _ = pages_file(1);
    }
}
