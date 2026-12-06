//! Pages from another document: a deep copy of each page and everything it uses, made once per
//! source object, so resources the source's pages share (fonts, images, colour spaces) stay
//! shared in the result however many pages or calls bring them in.

use std::collections::{HashMap, HashSet, VecDeque};

use crate::document::Document;
use crate::error::{Error, Result};
use crate::object::{Dict, Object, Ref};

/// Copies from one source document into another, remembering what it has copied.
pub struct Importer<'a> {
    source: &'a Document,
    /// Source object number to its copy.
    copied: HashMap<u32, Ref>,
    /// Source page to its copy (the first copy when a page is brought in more than once).
    pages: HashMap<u32, Ref>,
}

impl<'a> Importer<'a> {
    pub fn new(source: &'a Document) -> Importer<'a> {
        Importer { source, copied: HashMap::new(), pages: HashMap::new() }
    }
}

/// Keys of a source page left out of its copy: its place in the source's tree and in the
/// source's structure tree.
const PAGE_KEYS_DROPPED: [&[u8]; 3] = [b"Parent", b"StructParents", b"B"];

impl Document {
    /// Copies the source's pages `indices` (in that order, repeats allowed) so they become pages
    /// `at`, `at + 1`, ... of this document. Links between imported pages keep working; links to
    /// pages not imported become null. Form fields come with their widgets and join this
    /// document's form. Returns the new pages.
    pub fn import_pages(&mut self, from: &mut Importer<'_>, indices: &[usize], at: usize) -> Result<Vec<Ref>> {
        let src = from.source;
        let leaves = src.walk()?;
        if at > self.page_count()? {
            return Err(Error::Invalid("page index past the end"));
        }
        if indices.iter().any(|&i| i >= leaves.len()) {
            return Err(Error::Invalid("source page index past the last page"));
        }
        let src_pages: HashSet<u32> = leaves.iter().map(|l| l.id.num).collect();
        // Every imported page gets its object first, so references between them resolve.
        let mut new_pages = Vec::with_capacity(indices.len());
        for &i in indices {
            let r = self.add(Object::Null);
            from.pages.entry(leaves[i].id.num).or_insert(r);
            new_pages.push(r);
        }
        let mut queue: VecDeque<(Ref, Ref)> = VecDeque::new();
        let mut widgets = Vec::new();
        for (&i, &dst) in indices.iter().zip(&new_pages) {
            let leaf = &leaves[i];
            let mut d = src.get(leaf.id)?.dict().cloned().ok_or(Error::Malformed("page is not a dictionary"))?;
            for (k, v) in &leaf.inherited {
                if !d.contains(k) {
                    d.set(*k, v.clone());
                }
            }
            for k in PAGE_KEYS_DROPPED {
                d.remove(k);
            }
            let mut o = Object::Dict(d);
            self.translate(from, &src_pages, &mut o, &mut queue)?;
            self.set(dst, o);
        }
        while let Some((s, dst)) = queue.pop_front() {
            let mut o = (*src.get(s)?).clone();
            if let Some(d) = o.dict_mut() {
                d.remove(b"StructParent");
                if d.get_name(b"Subtype") == Some(b"Widget") {
                    widgets.push(dst);
                }
            }
            self.translate(from, &src_pages, &mut o, &mut queue)?;
            self.set(dst, o);
        }
        // The pages go into the tree together, in order.
        let leaves = self.walk()?;
        self.place(&leaves, at, &new_pages, &[])?;
        self.register_fields(src, from, &widgets)?;
        Ok(new_pages)
    }

    /// Replaces the source's references inside `o` with references to copies, queuing objects
    /// not copied yet. Pages not imported, page-tree nodes, the catalog and annotations on pages
    /// not imported become null; nulls left in `/Kids` and `/Annots` arrays are dropped.
    fn translate(
        &mut self,
        from: &mut Importer<'_>,
        src_pages: &HashSet<u32>,
        o: &mut Object,
        queue: &mut VecDeque<(Ref, Ref)>,
    ) -> Result<()> {
        let src = from.source;
        let mut refs = Vec::new();
        o.for_each_ref(&mut |r| refs.push(r));
        let mut map: HashMap<u32, Object> = HashMap::new();
        for r in refs {
            if map.contains_key(&r.num) {
                continue;
            }
            let to = if let Some(&p) = from.pages.get(&r.num) {
                Object::Ref(p)
            } else if src_pages.contains(&r.num) {
                Object::Null
            } else if let Some(&c) = from.copied.get(&r.num) {
                Object::Ref(c)
            } else {
                let target = src.get(r)?;
                let skip = match target.dict() {
                    Some(d) => {
                        matches!(d.get_name(b"Type"), Some(b"Page" | b"Pages" | b"Catalog"))
                            || (d.contains(b"Subtype")
                                && d.get_ref(b"P").is_some_and(|p| src_pages.contains(&p.num) && !from.pages.contains_key(&p.num)))
                    }
                    None => target.is_null(),
                };
                if skip {
                    Object::Null
                } else {
                    let c = self.add(Object::Null);
                    from.copied.insert(r.num, c);
                    queue.push_back((r, c));
                    Object::Ref(c)
                }
            };
            map.insert(r.num, to);
        }
        o.map_refs(&mut |r| map.get(&r.num).cloned().unwrap_or(Object::Null));
        if let Some(d) = o.dict_mut() {
            drop_null_items(d);
        }
        Ok(())
    }

    /// Adds the top-level fields of copied widgets to this document's form, with the source
    /// form's default resources and appearance when this one has none.
    fn register_fields(&mut self, src: &Document, from: &mut Importer<'_>, widgets: &[Ref]) -> Result<()> {
        if widgets.is_empty() {
            return Ok(());
        }
        let mut tops = Vec::new();
        for &w in widgets {
            // A widget brought in after its field was copied joins the field's kids.
            if let Some(p) = self.get(w)?.dict().and_then(|d| d.get_ref(b"Parent")) {
                let pd = self.get(p)?;
                if let Some(pd) = pd.dict() {
                    let mut kids = match pd.get(b"Kids") {
                        Some(k) => self.resolve(k)?.as_array().map(<[Object]>::to_vec).unwrap_or_default(),
                        None => Vec::new(),
                    };
                    if !kids.contains(&Object::Ref(w)) {
                        kids.push(Object::Ref(w));
                        self.set_entry(p, b"Kids", Object::Array(kids))?;
                    }
                }
            }
            let mut field = w;
            for _ in 0..32 {
                match self.get(field)?.dict().and_then(|d| d.get_ref(b"Parent")) {
                    Some(p) if !self.get(p)?.is_null() => field = p,
                    _ => break,
                }
            }
            if !tops.contains(&field) {
                tops.push(field);
            }
        }
        for f in tops {
            self.add_form_field(f)?;
        }
        let src_form = match src.catalog()?.get(b"AcroForm") {
            Some(o) => src.resolve_dict(o)?.unwrap_or_default(),
            None => Dict::new(),
        };
        let mut extra = Vec::new();
        for key in [&b"DR"[..], b"DA", b"NeedAppearances"] {
            if let Some(v) = src_form.get(key) {
                let mut v = v.clone();
                let mut queue = VecDeque::new();
                self.translate(from, &HashSet::new(), &mut v, &mut queue)?;
                while let Some((s, dst)) = queue.pop_front() {
                    let mut o = (*src.get(s)?).clone();
                    self.translate(from, &HashSet::new(), &mut o, &mut queue)?;
                    self.set(dst, o);
                }
                extra.push((key, v));
            }
        }
        self.update_acroform(|d| {
            for (k, v) in extra {
                if !d.contains(k) {
                    d.set(k, v);
                }
            }
        })
    }
}

fn drop_null_items(d: &mut Dict) {
    for key in [&b"Kids"[..], b"Annots"] {
        if let Some(Object::Array(a)) = d.get_mut(key) {
            a.retain(|o| !o.is_null());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::pages_file;
    use crate::pages::tests::{check_tree, form_file, nested_file, page_labels};
    use crate::write::WriteOptions;

    #[test]
    fn merge_keeps_shared_resources_shared() {
        let a = Document::open(nested_file(), "").unwrap();
        let mut out = Document::open(pages_file(2), "").unwrap();
        let before = out.object_numbers().len();
        let mut imp = Importer::new(&a);
        let new = out.import_pages(&mut imp, &[4, 0], 1).unwrap();
        out.import_pages(&mut imp, &[1], 4).unwrap();
        check_tree(&out);
        assert_eq!(page_labels(&out), ["Page 1", "Page 5", "Page 1", "Page 2", "Page 2"]);
        // Inherited attributes came along.
        let p = out.page(1).unwrap();
        assert_eq!((p.id, p.rotate, p.media_box.width()), (new[0], 90, 400.0));
        // One copy of the shared font for all three pages.
        let font = |doc: &Document, i| doc.page(i).unwrap().resources.get_dict(b"Font").unwrap().get_ref(b"F1").unwrap();
        assert_eq!(font(&out, 1), font(&out, 2));
        assert_eq!(font(&out, 1), font(&out, 4));
        // Three pages, their three content streams and one font (the source's other pages and
        // its tree aren't copied).
        assert_eq!(out.object_numbers().len(), before + 3 + 3 + 1);
        let back = Document::open(out.save_full(&WriteOptions::default()).unwrap(), "").unwrap();
        assert_eq!(page_labels(&back), page_labels(&out));
        assert!(out.import_pages(&mut Importer::new(&a), &[9], 0).is_err());
        assert!(out.import_pages(&mut Importer::new(&a), &[0], 99).is_err());
    }

    #[test]
    fn links_fields_and_new_documents() {
        let src = Document::open(form_file(), "").unwrap();
        let mut out = Document::new();
        let mut imp = Importer::new(&src);
        let pages = out.import_pages(&mut imp, &[0], 0).unwrap();
        // The link to page 2 (not imported) is null; widgets came with their fields.
        let annots = out.annotation_refs(pages[0]).unwrap();
        assert_eq!(annots.len(), 5);
        let link = out.get(annots[4]).unwrap();
        assert_eq!(link.dict().unwrap().get_array(b"Dest").unwrap()[0], Object::Null);
        assert_eq!(out.form_fields().unwrap().len(), 2);
        // The parent field lost its kid on the page not imported.
        let parent = out.get(annots[3]).unwrap().dict().unwrap().get_ref(b"Parent").unwrap();
        assert_eq!(out.get(parent).unwrap().dict().unwrap().get_array(b"Kids").unwrap().len(), 1);
        // Page 2 imported later: its widget joins the field copied with page 1.
        let p2 = out.import_pages(&mut imp, &[1], 1).unwrap();
        assert_eq!(out.page_count().unwrap(), 2);
        check_tree(&out);
        assert_eq!(page_labels(&out), ["Page 1", "Page 2"]);
        let w = out.annotation_refs(p2[0]).unwrap();
        assert_eq!(w.len(), 1);
        assert_eq!(out.get(w[0]).unwrap().dict().unwrap().get_ref(b"Parent"), Some(parent));
        assert_eq!(out.get(parent).unwrap().dict().unwrap().get_array(b"Kids").unwrap().len(), 2);
        assert_eq!(out.form_fields().unwrap().len(), 2);
    }
}
