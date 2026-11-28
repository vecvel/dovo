//! Disc file systems (folder copied from a disc, or UDF disc image), composite byte sources,
//! and locating a Blu-ray / DVD disc at a path or ISO source.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::io::{self, ByteSource, FileSource, Source};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiscEntry {
    pub name: String,
    pub is_directory: bool,
    pub size: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiscError {
    /// AACS / BD+ or CSS protected content: refused.
    Encrypted,
    /// No title worth playing.
    NoTitle,
}

impl DiscError {
    pub fn message(self) -> &'static str {
        match self {
            DiscError::Encrypted => "encrypted disc",
            DiscError::NoTitle => "no playable title on the disc",
        }
    }
}

pub trait DiscFileSystem: Send + Sync {
    fn entries(&self, directory: &str) -> Option<Vec<DiscEntry>>;
    fn open(&self, path: &str) -> Option<Source>;
    fn total_bytes(&self) -> i64;
}

pub fn entry_ci(fs: &dyn DiscFileSystem, directory: &str, name: &str) -> Option<DiscEntry> {
    let wanted = name.to_ascii_lowercase();
    fs.entries(directory)?.into_iter().find(|e| e.name.to_ascii_lowercase() == wanted)
}

pub fn resolve_ci(fs: &dyn DiscFileSystem, path: &str) -> Option<String> {
    let mut resolved = String::new();
    for part in path.split('/').filter(|p| !p.is_empty()) {
        let e = entry_ci(fs, &resolved, part)?;
        if resolved.is_empty() {
            resolved = e.name;
        } else {
            resolved.push('/');
            resolved.push_str(&e.name);
        }
    }
    Some(resolved)
}

pub fn exists_ci(fs: &dyn DiscFileSystem, path: &str) -> bool {
    resolve_ci(fs, path).is_some()
}

pub fn read_small(fs: &dyn DiscFileSystem, path: &str) -> Option<Vec<u8>> {
    read_small_limit(fs, path, 16 << 20)
}

pub fn read_small_limit(fs: &dyn DiscFileSystem, path: &str, limit: i64) -> Option<Vec<u8>> {
    let resolved = resolve_ci(fs, path)?;
    let source = fs.open(&resolved)?;
    let size = source.size();
    if size < 0 || size > limit {
        return None;
    }
    source.read(0, size as usize)
}

/// A disc copied into a local folder.
pub struct FolderDiscFileSystem {
    root: PathBuf,
    listed: Mutex<BTreeMap<String, Vec<DiscEntry>>>,
}

impl FolderDiscFileSystem {
    pub fn new(root: PathBuf) -> FolderDiscFileSystem {
        FolderDiscFileSystem { root, listed: Mutex::new(BTreeMap::new()) }
    }
}

impl DiscFileSystem for FolderDiscFileSystem {
    fn entries(&self, directory: &str) -> Option<Vec<DiscEntry>> {
        if let Some(hit) = self.listed.lock().ok()?.get(directory).cloned() {
            return Some(hit);
        }
        let dir_path = if directory.is_empty() { self.root.clone() } else { self.root.join(directory) };
        let rd = std::fs::read_dir(&dir_path).ok()?;
        let mut made = Vec::new();
        for item in rd.flatten() {
            let name = item.file_name().to_string_lossy().into_owned();
            let meta = item.metadata().ok();
            let is_directory = meta.as_ref().is_some_and(|m| m.is_dir());
            let size = if is_directory { 0 } else { meta.as_ref().map_or(0, |m| m.len() as i64) };
            made.push(DiscEntry { name, is_directory, size });
        }
        if let Ok(mut guard) = self.listed.lock() {
            guard.insert(directory.to_string(), made.clone());
        }
        Some(made)
    }

    fn open(&self, path: &str) -> Option<Source> {
        let resolved = resolve_ci(self, path)?;
        let f = FileSource::open(&self.root.join(resolved))?;
        Some(Arc::new(f))
    }

    fn total_bytes(&self) -> i64 {
        let sum = |dir: &str| -> i64 {
            self.entries(dir)
                .map(|v| v.into_iter().filter(|e| !e.is_directory).map(|e| e.size).sum())
                .unwrap_or(0)
        };
        if let Some(stream) = resolve_ci(self, "BDMV/STREAM") {
            return sum(&stream);
        }
        if let Some(video) = resolve_ci(self, "VIDEO_TS") {
            return sum(&video);
        }
        0
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Extent {
    pub offset: Option<i64>,
    pub length: i64,
}

/// Part of another source: the extents of a file inside a disc image, in file order.
pub struct ExtentSource {
    size: i64,
    base: Source,
    extents: Vec<Extent>,
    starts: Vec<i64>,
}

impl ExtentSource {
    pub fn new(base: Source, extents: Vec<Extent>, size: Option<i64>) -> ExtentSource {
        let mut starts = Vec::with_capacity(extents.len());
        let mut at = 0i64;
        for e in &extents {
            starts.push(at);
            at += e.length;
        }
        let total = size.map_or(at, |s| s.min(at));
        ExtentSource { size: total, base, extents, starts }
    }
}

impl ByteSource for ExtentSource {
    fn size(&self) -> i64 {
        self.size
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !io::in_bounds(self.size, offset, count) {
            return None;
        }
        if count == 0 {
            return Some(Vec::new());
        }
        if self.extents.is_empty() {
            return None;
        }
        let mut lo = 0usize;
        let mut hi = self.starts.len() - 1;
        while lo < hi {
            let mid = (lo + hi + 1) / 2;
            if self.starts[mid] <= offset {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        let mut out = Vec::with_capacity(count);
        let mut at = offset;
        let mut left = count as i64;
        let mut i = lo;
        while left > 0 && i < self.extents.len() {
            let e = self.extents[i];
            let inside = at - self.starts[i];
            let take = left.min(e.length - inside);
            if take > 0 {
                if let Some(place) = e.offset {
                    let part = self.base.read(place + inside, take as usize)?;
                    if left == count as i64 && take == left {
                        return Some(part);
                    }
                    out.extend_from_slice(&part);
                } else {
                    out.resize(out.len() + take as usize, 0);
                }
                at += take;
                left -= take;
            }
            i += 1;
        }
        (left == 0).then_some(out)
    }

    fn reopen(&self) -> Option<Source> {
        let base = self.base.reopen()?;
        Some(Arc::new(ExtentSource { size: self.size, base, extents: self.extents.clone(), starts: self.starts.clone() }))
    }
}

/// Several sources end to end (a DVD title set's VOB files).
pub struct ConcatSource {
    size: i64,
    parts: Vec<Source>,
    starts: Vec<i64>,
}

impl ConcatSource {
    pub fn new(parts: Vec<Source>) -> ConcatSource {
        let mut starts = Vec::with_capacity(parts.len());
        let mut at = 0i64;
        for p in &parts {
            starts.push(at);
            at += p.size();
        }
        ConcatSource { size: at, parts, starts }
    }
}

impl ByteSource for ConcatSource {
    fn size(&self) -> i64 {
        self.size
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !io::in_bounds(self.size, offset, count) {
            return None;
        }
        if count == 0 {
            return Some(Vec::new());
        }
        let mut i = self.starts.iter().rposition(|&s| s <= offset).unwrap_or(0);
        let mut out = Vec::with_capacity(count);
        let mut at = offset;
        let mut left = count as i64;
        while left > 0 && i < self.parts.len() {
            let inside = at - self.starts[i];
            let take = left.min(self.parts[i].size() - inside);
            if take > 0 {
                let part = self.parts[i].read(inside, take as usize)?;
                if left == count as i64 && take == left {
                    return Some(part);
                }
                out.extend_from_slice(&part);
                at += take;
                left -= take;
            }
            i += 1;
        }
        (left == 0).then_some(out)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiscKind {
    BluRay,
    Dvd,
}

#[derive(Clone)]
pub struct DiscLocation {
    pub kind: DiscKind,
    pub files: Arc<dyn DiscFileSystem>,
    pub key: String,
}

impl DiscLocation {
    pub fn find_path(path: &Path) -> Option<DiscLocation> {
        let ext = path.extension().and_then(|s| s.to_str()).map(|s| s.to_ascii_lowercase()).unwrap_or_default();
        if ext == "iso" {
            let source: Source = Arc::new(FileSource::open(path)?);
            let udf = super::udf::DiscUdf::open(source)?;
            return Self::locate(Arc::new(udf), path.to_string_lossy().into_owned());
        }
        if ext == "bdmv" {
            let root = path.parent()?.parent()?.to_path_buf();
            let files = Arc::new(FolderDiscFileSystem::new(root.clone()));
            return exists_ci(files.as_ref(), "BDMV/index.bdmv")
                .then(|| DiscLocation { kind: DiscKind::BluRay, files, key: root.to_string_lossy().into_owned() });
        }
        if ext == "ifo" {
            let name = path.file_name()?.to_str()?.to_ascii_uppercase();
            if name != "VIDEO_TS.IFO" {
                return None;
            }
            let root = path.parent()?.parent()?.to_path_buf();
            return Self::locate(Arc::new(FolderDiscFileSystem::new(root.clone())), root.to_string_lossy().into_owned());
        }
        if !path.is_dir() {
            return None;
        }
        let name = path.file_name().and_then(|s| s.to_str()).map(|s| s.to_ascii_uppercase()).unwrap_or_default();
        if name == "BDMV" || name == "VIDEO_TS" {
            if let Some(parent) = path.parent() {
                if let Some(found) = Self::locate(
                    Arc::new(FolderDiscFileSystem::new(parent.to_path_buf())),
                    parent.to_string_lossy().into_owned(),
                ) {
                    return Some(found);
                }
            }
        }
        Self::locate(Arc::new(FolderDiscFileSystem::new(path.to_path_buf())), path.to_string_lossy().into_owned())
    }

    pub fn find_iso(source: Source, key: String) -> Option<DiscLocation> {
        let udf = super::udf::DiscUdf::open(source)?;
        Self::locate(Arc::new(udf), key)
    }

    fn locate(files: Arc<dyn DiscFileSystem>, key: String) -> Option<DiscLocation> {
        if exists_ci(files.as_ref(), "BDMV/index.bdmv") {
            return Some(DiscLocation { kind: DiscKind::BluRay, files, key });
        }
        if exists_ci(files.as_ref(), "VIDEO_TS/VIDEO_TS.IFO") {
            return Some(DiscLocation { kind: DiscKind::Dvd, files, key });
        }
        let vdir = resolve_ci(files.as_ref(), "VIDEO_TS")?;
        let entries = files.entries(&vdir)?;
        if entries.iter().any(|e| e.name.to_ascii_uppercase().ends_with(".VOB")) {
            return Some(DiscLocation { kind: DiscKind::Dvd, files, key });
        }
        None
    }
}
