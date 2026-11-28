//! Where the readers get their bytes: a source read by offset (a local file through positioned
//! reads, memory, or the platform layer's own source through callbacks, such as an HTTP link),
//! a buffered cursor over it, and the integer helpers every reader shares.

use std::fs::File;
use std::sync::{Arc, Mutex};

/// Bytes by offset. Shared between a reader and its parts, so reads take `&self`.
pub trait ByteSource: Send + Sync {
    /// The total length in bytes.
    fn size(&self) -> i64;

    /// `count` bytes at `offset`, or None past the end or on a read error.
    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>>;

    /// A second, independent source over the same bytes, for work on another thread (an index
    /// built in the background); None when the source can't be opened again.
    fn reopen(&self) -> Option<Source> {
        None
    }

    /// Whether this source reads directly from a local file.
    fn is_local_file(&self) -> bool {
        false
    }

    /// Path on disk when opened from a local file.
    fn file_path(&self) -> Option<&std::path::Path> {
        None
    }
}

pub type Source = Arc<dyn ByteSource>;

/// Whether `count` bytes at `offset` lie inside a source of `size` bytes.
#[inline]
pub fn in_bounds(size: i64, offset: i64, count: usize) -> bool {
    offset >= 0 && offset <= size && (count as u64) <= (size - offset) as u64
}

/// A local file read by offset, with a read-ahead window.
pub struct FileSource {
    file: File,
    path: std::path::PathBuf,
    size: i64,
    window: Mutex<(i64, Vec<u8>)>,
}

const FILE_WINDOW: usize = 512 * 1024;

impl FileSource {
    pub fn open(path: &std::path::Path) -> Option<FileSource> {
        let file = File::open(path).ok()?;
        let size = file.metadata().ok()?.len() as i64;
        Some(FileSource { file, path: path.to_path_buf(), size, window: Mutex::new((0, Vec::new())) })
    }

    fn read_direct(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        let mut out = vec![0u8; count];
        let mut done = 0;
        while done < count {
            let n = positioned_read(&self.file, &mut out[done..], offset as u64 + done as u64).ok()?;
            if n == 0 {
                return None;
            }
            done += n;
        }
        Some(out)
    }
}

#[cfg(unix)]
fn positioned_read(file: &File, buf: &mut [u8], offset: u64) -> std::io::Result<usize> {
    std::os::unix::fs::FileExt::read_at(file, buf, offset)
}

#[cfg(windows)]
fn positioned_read(file: &File, buf: &mut [u8], offset: u64) -> std::io::Result<usize> {
    std::os::windows::fs::FileExt::seek_read(file, buf, offset)
}

impl ByteSource for FileSource {
    fn size(&self) -> i64 {
        self.size
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !in_bounds(self.size, offset, count) {
            return None;
        }
        if count == 0 {
            return Some(Vec::new());
        }
        let mut window = self.window.lock().ok()?;
        let (start, bytes) = &*window;
        if offset >= *start && offset + count as i64 <= *start + bytes.len() as i64 {
            let at = (offset - start) as usize;
            return Some(bytes[at..at + count].to_vec());
        }
        if count > FILE_WINDOW / 2 {
            drop(window);
            return self.read_direct(offset, count);
        }
        let fresh = self.read_direct(offset, (self.size - offset).min(FILE_WINDOW as i64) as usize)?;
        let out = fresh[..count].to_vec();
        *window = (offset, fresh);
        Some(out)
    }

    fn reopen(&self) -> Option<Source> {
        FileSource::open(&self.path).map(|s| Arc::new(s) as Source)
    }

    fn is_local_file(&self) -> bool {
        true
    }

    fn file_path(&self) -> Option<&std::path::Path> {
        Some(&self.path)
    }
}

/// Bytes in memory.
pub struct MemorySource(pub Arc<[u8]>);

impl ByteSource for MemorySource {
    fn size(&self) -> i64 {
        self.0.len() as i64
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !in_bounds(self.size(), offset, count) {
            return None;
        }
        Some(self.0[offset as usize..offset as usize + count].to_vec())
    }

    fn reopen(&self) -> Option<Source> {
        Some(Arc::new(MemorySource(self.0.clone())))
    }
}

/// Sequential reads over a source through a reusable buffer: the many small header reads of a
/// reader cost no source call each.
pub struct Cursor {
    pub source: Source,
    position: i64,
    buffer: Vec<u8>,
    buffer_start: i64,
    chunk: usize,
}

impl Cursor {
    pub fn new(source: Source) -> Cursor {
        Cursor::with_chunk(source, 256 * 1024)
    }

    pub fn with_chunk(source: Source, chunk: usize) -> Cursor {
        Cursor { source, position: 0, buffer: Vec::new(), buffer_start: 0, chunk }
    }

    #[inline]
    pub fn position(&self) -> i64 {
        self.position
    }

    #[inline]
    pub fn size(&self) -> i64 {
        self.source.size()
    }

    #[inline]
    pub fn remaining(&self) -> i64 {
        self.source.size() - self.position
    }

    #[inline]
    pub fn at_end(&self) -> bool {
        self.position >= self.source.size()
    }

    pub fn seek(&mut self, offset: i64) {
        self.position = offset.min(self.source.size()).max(0);
    }

    pub fn skip(&mut self, count: i64) {
        self.seek(add(self.position, count));
    }

    /// `count` bytes from the position (the position moves past them), or None past the end.
    pub fn read(&mut self, count: usize) -> Option<Vec<u8>> {
        let data = self.peek(count)?;
        self.position += count as i64;
        Some(data)
    }

    /// `count` bytes from the position without moving it.
    pub fn peek(&mut self, count: usize) -> Option<Vec<u8>> {
        let size = self.source.size();
        if (count as u64) > (size - self.position).max(0) as u64 {
            return None;
        }
        if count == 0 {
            return Some(Vec::new());
        }
        let buffer_end = self.buffer_start + self.buffer.len() as i64;
        if self.position >= self.buffer_start && self.position + count as i64 <= buffer_end {
            let at = (self.position - self.buffer_start) as usize;
            return Some(self.buffer[at..at + count].to_vec());
        }
        if count > self.chunk / 2 {
            return self.source.read(self.position, count);
        }
        let fresh = self.source.read(self.position, (self.chunk as i64).min(size - self.position) as usize)?;
        self.buffer = fresh;
        self.buffer_start = self.position;
        Some(self.buffer[..count].to_vec())
    }

    pub fn u8(&mut self) -> Option<u8> {
        self.read(1).map(|d| d[0])
    }

    pub fn u16le(&mut self) -> Option<u16> {
        self.read(2).map(|d| u16::from_le_bytes([d[0], d[1]]))
    }

    pub fn u32le(&mut self) -> Option<u32> {
        self.read(4).map(|d| u32_le(&d, 0))
    }

    pub fn u64le(&mut self) -> Option<u64> {
        self.read(8).map(|d| u64_le(&d, 0))
    }

    pub fn u16be(&mut self) -> Option<u16> {
        self.read(2).map(|d| u16::from_be_bytes([d[0], d[1]]))
    }

    pub fn u24be(&mut self) -> Option<u32> {
        self.read(3).map(|d| be(&d, 0, 3))
    }

    pub fn u32be(&mut self) -> Option<u32> {
        self.read(4).map(|d| be(&d, 0, 4))
    }
}

/// A big-endian unsigned integer of `count` (≤ 4) bytes at `offset`.
#[inline]
pub fn be(d: &[u8], offset: usize, count: usize) -> u32 {
    let mut v: u32 = 0;
    for &b in &d[offset..offset + count] {
        v = v << 8 | b as u32;
    }
    v
}

#[inline]
pub fn u16_le(d: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([d[i], d[i + 1]])
}

#[inline]
pub fn u32_le(d: &[u8], i: usize) -> u32 {
    u32::from_le_bytes([d[i], d[i + 1], d[i + 2], d[i + 3]])
}

#[inline]
pub fn u64_le(d: &[u8], i: usize) -> u64 {
    u32_le(d, i) as u64 | (u32_le(d, i + 4) as u64) << 32
}

#[inline]
pub fn u16_be(d: &[u8], i: usize) -> u16 {
    u16::from_be_bytes([d[i], d[i + 1]])
}

#[inline]
pub fn u32_be(d: &[u8], i: usize) -> u32 {
    u32::from_be_bytes([d[i], d[i + 1], d[i + 2], d[i + 3]])
}

#[inline]
pub fn u64_be(d: &[u8], i: usize) -> u64 {
    (u32_be(d, i) as u64) << 32 | u32_be(d, i + 4) as u64
}

/// A 64-bit little-endian size, count or time from a file as a signed value, capped at 2^48 so
/// sums and small products with it can't overflow (no real file comes near).
#[inline]
pub fn i64_le(d: &[u8], i: usize) -> i64 {
    u64_le(d, i).min(1 << 48) as i64
}

const LIMIT: i64 = 1 << 60;

/// A time or offset computed in floating point from file fields, as an integer: 0 for a value
/// that is not a number, and never beyond ±2^60 (so a later sum can't overflow).
#[inline]
pub fn ns(v: f64) -> i64 {
    if !v.is_finite() {
        return 0;
    }
    v.clamp(-1.152921504606847e18, 1.152921504606847e18) as i64
}

/// A size computed in floating point from file fields, as an integer (0 … 2^31).
#[inline]
pub fn int(v: f64) -> i64 {
    if !v.is_finite() {
        return 0;
    }
    v.clamp(0.0, 2_147_483_648.0) as i64
}

/// A product of file fields that stays within ±2^60 instead of overflowing.
#[inline]
pub fn mul(a: i64, b: i64) -> i64 {
    match a.checked_mul(b) {
        Some(v) => v.clamp(-LIMIT, LIMIT),
        None => {
            if (a < 0) == (b < 0) {
                LIMIT
            } else {
                -LIMIT
            }
        }
    }
}

/// A sum of file fields that stays within ±2^60 instead of overflowing.
#[inline]
pub fn add(a: i64, b: i64) -> i64 {
    match a.checked_add(b) {
        Some(v) => v.clamp(-LIMIT, LIMIT),
        None => {
            if a < 0 {
                -LIMIT
            } else {
                LIMIT
            }
        }
    }
}

/// A little-endian FourCC as text ("avc1", "H264"); empty when a byte isn't ASCII.
pub fn four_cc(value: u32) -> String {
    let bytes = value.to_le_bytes();
    if bytes.iter().all(|b| b.is_ascii()) { bytes.iter().map(|&b| b as char).collect() } else { String::new() }
}

/// Bytes as a string the way the Swift layer decodes them: UTF-8, or None when invalid.
pub fn utf8(bytes: &[u8]) -> Option<String> {
    String::from_utf8(bytes.to_vec()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_reads_across_its_buffer() {
        let bytes: Vec<u8> = (0..=255u8).cycle().take(5000).collect();
        let source: Source = Arc::new(MemorySource(bytes.clone().into()));
        let mut c = Cursor::with_chunk(source, 64);
        assert_eq!(c.read(10).unwrap(), bytes[..10]);
        c.seek(60);
        assert_eq!(c.read(10).unwrap(), bytes[60..70]);
        assert_eq!(c.u32be().unwrap(), be(&bytes, 70, 4));
        c.seek(4990);
        assert!(c.read(11).is_none());
        assert_eq!(c.read(10).unwrap(), bytes[4990..]);
        assert!(c.at_end());
    }

    #[test]
    fn saturating_helpers() {
        assert_eq!(add(i64::MAX, 1), LIMIT);
        assert_eq!(add(-LIMIT, -5), -LIMIT);
        assert_eq!(mul(1 << 40, 1 << 40), LIMIT);
        assert_eq!(mul(-(1 << 40), 1 << 40), -LIMIT);
        assert_eq!(ns(f64::NAN), 0);
        assert_eq!(int(-3.0), 0);
    }
}
