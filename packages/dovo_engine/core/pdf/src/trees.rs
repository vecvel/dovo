//! Name trees and number trees (ISO 32000-2 sections 7.9.6 and 7.9.7): every entry in key order,
//! and lookups that follow `/Limits` down one branch.

use std::collections::HashSet;

use crate::document::Document;
use crate::error::{Error, Result};
use crate::object::Object;

/// Nodes visited before a tree is taken as damaged past use.
const MAX_NODES: usize = 1 << 20;
const MAX_DEPTH: usize = 64;

/// Which kind of tree: the leaf array's key and the key type.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Names,
    Nums,
}

impl Kind {
    fn leaf_key(self) -> &'static [u8] {
        match self {
            Kind::Names => b"Names",
            Kind::Nums => b"Nums",
        }
    }
}

/// A tree key: a string for name trees, an integer for number trees.
#[derive(Clone, Debug, PartialEq, PartialOrd)]
enum Key {
    Name(Vec<u8>),
    Num(i64),
}

fn key_of(kind: Kind, o: &Object) -> Option<Key> {
    match kind {
        Kind::Names => o.as_string().map(|s| Key::Name(s.to_vec())),
        Kind::Nums => o.as_int().map(Key::Num),
    }
}

impl Document {
    fn tree_entries(&self, root: &Object, kind: Kind) -> Result<Vec<(Key, Object)>> {
        let mut out = Vec::new();
        let mut seen = HashSet::new();
        let mut stack = vec![(root.clone(), 0usize)];
        while let Some((node, depth)) = stack.pop() {
            if depth > MAX_DEPTH {
                return Err(Error::Limit("tree nested too deep"));
            }
            if let Object::Ref(r) = node
                && !seen.insert(r.num)
            {
                continue;
            }
            if seen.len() > MAX_NODES {
                return Err(Error::Limit("tree too large"));
            }
            let Some(d) = self.resolve_dict(&node)? else { continue };
            if let Some(leaf) = d.get(kind.leaf_key()) {
                let leaf = self.resolve(leaf)?;
                for pair in leaf.as_array().unwrap_or(&[]).as_chunks::<2>().0 {
                    if let Some(k) = key_of(kind, &self.resolve(&pair[0])?) {
                        out.push((k, pair[1].clone()));
                    }
                }
            }
            if let Some(kids) = d.get(b"Kids") {
                let kids = self.resolve(kids)?;
                for k in kids.as_array().unwrap_or(&[]).iter().rev() {
                    stack.push((k.clone(), depth + 1));
                }
            }
        }
        Ok(out)
    }

    fn tree_lookup(&self, root: &Object, kind: Kind, key: &Key) -> Result<Option<Object>> {
        let mut node = root.clone();
        let mut seen = HashSet::new();
        for _ in 0..MAX_DEPTH {
            if let Object::Ref(r) = node
                && !seen.insert(r.num)
            {
                return Ok(None);
            }
            let Some(d) = self.resolve_dict(&node)? else { return Ok(None) };
            if let Some(leaf) = d.get(kind.leaf_key()) {
                let leaf = self.resolve(leaf)?;
                for pair in leaf.as_array().unwrap_or(&[]).as_chunks::<2>().0 {
                    if key_of(kind, &self.resolve(&pair[0])?).as_ref() == Some(key) {
                        return Ok(Some(pair[1].clone()));
                    }
                }
                return Ok(None);
            }
            let Some(kids) = d.get(b"Kids") else { return Ok(None) };
            let kids = self.resolve(kids)?;
            let mut next = None;
            for k in kids.as_array().unwrap_or(&[]) {
                let kd = self.resolve_dict(k)?.unwrap_or_default();
                let limits = kd.get(b"Limits").map(|l| self.resolve(l)).transpose()?;
                let fits = match limits.as_ref().and_then(Object::as_array) {
                    Some([lo, hi]) => match (key_of(kind, &self.resolve(lo)?), key_of(kind, &self.resolve(hi)?)) {
                        (Some(lo), Some(hi)) => lo <= *key && *key <= hi,
                        _ => true,
                    },
                    _ => true,
                };
                if fits {
                    next = Some(k.clone());
                    break;
                }
            }
            match next {
                Some(n) => node = n,
                None => return Ok(None),
            }
        }
        Ok(None)
    }

    /// Every entry of the name tree at `root`, in tree order.
    pub fn name_tree(&self, root: &Object) -> Result<Vec<(Vec<u8>, Object)>> {
        Ok(self
            .tree_entries(root, Kind::Names)?
            .into_iter()
            .filter_map(|(k, v)| if let Key::Name(n) = k { Some((n, v)) } else { None })
            .collect())
    }

    /// The value of `key` in the name tree at `root`. A tree whose `/Limits` are wrong may hide
    /// an entry from a lookup; [`Document::name_tree`] lists it anyway.
    pub fn name_tree_get(&self, root: &Object, key: &[u8]) -> Result<Option<Object>> {
        self.tree_lookup(root, Kind::Names, &Key::Name(key.to_vec()))
    }

    /// Every entry of the number tree at `root`, in tree order.
    pub fn number_tree(&self, root: &Object) -> Result<Vec<(i64, Object)>> {
        Ok(self
            .tree_entries(root, Kind::Nums)?
            .into_iter()
            .filter_map(|(k, v)| if let Key::Num(n) = k { Some((n, v)) } else { None })
            .collect())
    }

    /// The value of `key` in the number tree at `root`.
    pub fn number_tree_get(&self, root: &Object, key: i64) -> Result<Option<Object>> {
        self.tree_lookup(root, Kind::Nums, &Key::Num(key))
    }

    /// The catalog's `/Names` tree of `category` (`Dests`, `EmbeddedFiles`, `JavaScript`...),
    /// if any.
    pub fn names_root(&self, category: &[u8]) -> Result<Option<Object>> {
        let cat = self.catalog()?;
        let Some(names) = cat.get(b"Names") else { return Ok(None) };
        Ok(self.resolve_dict(names)?.and_then(|d| d.get(category).cloned()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::file;
    use crate::object::Ref;

    fn tree_file() -> Vec<u8> {
        file(
            &[
                b"<</Type/Catalog/Pages 2 0 R/Names<</Dests 3 0 R>>/PageLabels 6 0 R>>",
                b"<</Type/Pages/Kids[]/Count 0>>",
                b"<</Kids[4 0 R 5 0 R 3 0 R]>>",
                b"<</Limits[(apple)(kiwi)]/Names[(apple) 1 (banana) 2 (kiwi) 3]>>",
                b"<</Limits[(lemon)(zebra)]/Names[(lemon) 4 (zebra) 5]>>",
                b"<</Kids[7 0 R 8 0 R]>>",
                b"<</Limits[0 4]/Nums[0 (a) 4 (b)]>>",
                b"<</Limits[10 20]/Nums[10 (c) 20 (d)]>>",
            ],
            "",
        )
    }

    #[test]
    fn name_and_number_trees() {
        let doc = Document::open(tree_file(), "").unwrap();
        let root = doc.names_root(b"Dests").unwrap().unwrap();
        let all = doc.name_tree(&root).unwrap();
        let keys: Vec<&[u8]> = all.iter().map(|(k, _)| k.as_slice()).collect();
        assert_eq!(keys, [&b"apple"[..], b"banana", b"kiwi", b"lemon", b"zebra"]);
        assert_eq!(doc.name_tree_get(&root, b"lemon").unwrap(), Some(Object::Int(4)));
        assert_eq!(doc.name_tree_get(&root, b"banana").unwrap(), Some(Object::Int(2)));
        assert_eq!(doc.name_tree_get(&root, b"cherry").unwrap(), None);
        assert_eq!(doc.name_tree_get(&root, b"zzz").unwrap(), None);
        assert!(doc.names_root(b"EmbeddedFiles").unwrap().is_none());

        let labels = Object::Ref(Ref::new(6, 0));
        let nums = doc.number_tree(&labels).unwrap();
        assert_eq!(nums.iter().map(|(k, _)| *k).collect::<Vec<_>>(), [0, 4, 10, 20]);
        assert_eq!(doc.number_tree_get(&labels, 20).unwrap(), Some(Object::String(b"d".to_vec())));
        assert_eq!(doc.number_tree_get(&labels, 5).unwrap(), None);
        // A direct leaf as the root.
        let direct =
            Object::Dict([(&b"Names"[..], Object::Array(vec![Object::String(b"x".to_vec()), Object::Int(9)]))].into_iter().collect());
        assert_eq!(doc.name_tree_get(&direct, b"x").unwrap(), Some(Object::Int(9)));
    }
}
