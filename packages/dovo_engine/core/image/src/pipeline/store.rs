//! A picture kept in square tiles for steps that read it out of row order (quarter turns,
//! warps): rows go in top to bottom, rectangles come out. The tiles stay in memory, or go to a
//! file in a scratch folder, read back a few at a time.

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use dovo_base::pixels::{Format, Limits, Picture, PictureRef, PlaneData};

use super::Error;
use crate::geometry::Rect;
use crate::raster::{OpError, new_like};

/// Pixels a tile has across and down.
pub const TILE: usize = 256;
/// Bytes of tiles read back from a file that stay in memory, at most (more when one step needs
/// more at once).
const CACHE_BYTES: usize = 8 << 20;

enum Backing {
    Memory(Vec<Option<Picture>>),
    File {
        file: Option<BufWriter<File>>,
        reader: Option<File>,
        path: PathBuf,
        /// Where each tile starts and its length.
        slots: Vec<(u64, usize)>,
        written: u64,
        cache: HashMap<usize, Picture>,
        /// Tiles in the cache, least recently needed first.
        order: VecDeque<usize>,
        cached_bytes: usize,
    },
}

pub struct Store {
    pub width: usize,
    pub height: usize,
    pub format: Format,
    columns: usize,
    backing: Backing,
    /// The next row of tiles, gathered as rows come in.
    gather: Picture,
    gathered: usize,
    next_y: usize,
}

/// Files made here have unique names (per process and store).
static NEXT_FILE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn io(e: std::io::Error) -> Error {
    Error::Scratch(e.kind())
}

impl Store {
    /// A store for a `width` × `height` picture in `format`: in a new file in `scratch`, or in
    /// memory (then within `limits`).
    pub fn new(width: usize, height: usize, format: Format, scratch: Option<&Path>, limits: &Limits) -> Result<Store, Error> {
        let columns = width.div_ceil(TILE);
        let count = columns * height.div_ceil(TILE);
        let backing = match scratch {
            None => {
                limits.check(width, height, format).map_err(OpError::from)?;
                Backing::Memory((0..count).map(|_| None).collect())
            }
            Some(dir) => {
                let n = NEXT_FILE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let path = dir.join(format!("dovo-tiles-{}-{n}.tmp", std::process::id()));
                let file = std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(&path).map_err(io)?;
                Backing::File {
                    file: Some(BufWriter::with_capacity(1 << 20, file)),
                    reader: None,
                    path,
                    slots: Vec::with_capacity(count),
                    written: 0,
                    cache: HashMap::new(),
                    order: VecDeque::new(),
                    cached_bytes: 0,
                }
            }
        };
        let gather = new_like(width, TILE.min(height), format, limits)?;
        Ok(Store { width, height, format, columns, backing, gather, gathered: 0, next_y: 0 })
    }

    /// Takes the next rows.
    pub fn push(&mut self, band: &PictureRef<'_>) -> Result<(), Error> {
        if band.width != self.width || band.format != self.format || self.next_y + band.height > self.height {
            return Err(Error::Op(OpError::Invalid("rows that don't continue the picture")));
        }
        let mut y = 0;
        while y < band.height {
            let rows_here = TILE.min(self.height - (self.next_y - self.gathered));
            let n = (rows_here - self.gathered).min(band.height - y);
            copy_rows(band, y, &mut self.gather, self.gathered, n);
            self.gathered += n;
            self.next_y += n;
            y += n;
            if self.gathered == rows_here {
                self.cut(rows_here)?;
            }
        }
        Ok(())
    }

    /// Cuts the gathered row of tiles (`rows` tall) into tiles.
    fn cut(&mut self, rows: usize) -> Result<(), Error> {
        for c in 0..self.columns {
            let x = c * TILE;
            let tile = self.gather.tile(x, 0, TILE.min(self.width - x), rows).expect("inside the row").to_picture();
            match &mut self.backing {
                Backing::Memory(tiles) => {
                    let ty = (self.next_y - 1) / TILE;
                    tiles[ty * self.columns + c] = Some(tile);
                }
                Backing::File { file, slots, written, .. } => {
                    let f = file.as_mut().ok_or(Error::Op(OpError::Invalid("rows after the picture")))?;
                    let bytes = to_bytes(&tile);
                    f.write_all(&bytes).map_err(io)?;
                    slots.push((*written, bytes.len()));
                    *written += bytes.len() as u64;
                }
            }
        }
        self.gathered = 0;
        Ok(())
    }

    /// Whether every row is in.
    pub fn complete(&self) -> bool {
        self.next_y == self.height
    }

    fn index(&self, tx: usize, ty: usize) -> usize {
        ty * self.columns + tx
    }

    /// The tiles `rect` covers.
    pub fn tiles_of(&self, rect: Rect) -> impl Iterator<Item = usize> + '_ {
        let (x0, x1) = (rect.x / TILE, (rect.x + rect.width).div_ceil(TILE));
        let (y0, y1) = (rect.y / TILE, (rect.y + rect.height).div_ceil(TILE));
        (y0..y1).flat_map(move |ty| (x0..x1).map(move |tx| self.index(tx, ty)))
    }

    /// Makes `needed` tiles readable by [`Store::region`] (reading them back from the file),
    /// dropping others least recently needed while over the cache budget.
    pub fn load(&mut self, needed: &[usize]) -> Result<(), Error> {
        let Backing::File { file, reader, path, slots, cache, order, cached_bytes, .. } = &mut self.backing else { return Ok(()) };
        if let Some(mut f) = file.take() {
            f.flush().map_err(io)?;
            drop(f);
            *reader = Some(File::open(&*path).map_err(io)?);
        }
        let r = reader.as_mut().ok_or(Error::Op(OpError::Invalid("a store without rows")))?;
        let wanted: std::collections::HashSet<usize> = needed.iter().copied().collect();
        // Needed tiles move to the back of the order.
        order.retain(|i| !wanted.contains(i));
        let missing: Vec<usize> = needed.iter().copied().filter(|i| !cache.contains_key(i)).collect();
        let incoming: usize = missing.iter().map(|&i| slots.get(i).map_or(0, |s| s.1)).sum();
        while *cached_bytes + incoming > CACHE_BYTES {
            let Some(old) = order.pop_front() else { break };
            if let Some(p) = cache.remove(&old) {
                *cached_bytes -= to_len(&p);
            }
        }
        let (columns, width, height, format) = (self.columns, self.width, self.height, self.format);
        for i in missing {
            let &(at, len) = slots.get(i).ok_or(Error::Op(OpError::Invalid("a tile outside the picture")))?;
            let mut bytes = vec![0u8; len];
            r.seek(SeekFrom::Start(at)).map_err(io)?;
            r.read_exact(&mut bytes).map_err(io)?;
            let (tx, ty) = (i % columns, i / columns);
            let (w, h) = (TILE.min(width - tx * TILE), TILE.min(height - ty * TILE));
            cache.insert(i, from_bytes(w, h, format, &bytes));
            *cached_bytes += len;
        }
        order.extend(needed.iter().copied());
        Ok(())
    }

    fn tile(&self, i: usize) -> Option<&Picture> {
        match &self.backing {
            Backing::Memory(tiles) => tiles.get(i)?.as_ref(),
            Backing::File { cache, .. } => cache.get(&i),
        }
    }

    /// The pixels of `rect` (inside the picture; its tiles loaded).
    pub fn region(&self, rect: Rect, limits: &Limits) -> Result<Picture, Error> {
        let mut out = new_like(rect.width, rect.height, self.format, limits)?;
        let (x1, y1) = (rect.x + rect.width, rect.y + rect.height);
        for ty in rect.y / TILE..y1.div_ceil(TILE) {
            for tx in rect.x / TILE..x1.div_ceil(TILE) {
                let tile = self.tile(self.index(tx, ty)).ok_or(Error::Op(OpError::Invalid("a tile not loaded")))?;
                // The part of the tile inside the rectangle, in picture coordinates.
                let (ax, ay) = ((tx * TILE).max(rect.x), (ty * TILE).max(rect.y));
                let (bx, by) = ((tx * TILE + tile.width).min(x1), (ty * TILE + tile.height).min(y1));
                let part = tile.tile(ax - tx * TILE, ay - ty * TILE, bx - ax, by - ay).expect("inside the tile");
                paste(&part, &mut out, ax - rect.x, ay - rect.y);
            }
        }
        Ok(out)
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        if let Backing::File { file, reader, path, .. } = &mut self.backing {
            file.take();
            reader.take();
            let _ = std::fs::remove_file(&*path);
        }
    }
}

/// Copies `n` rows from row `from` of `src` to row `to` of `dst` (same width and format).
fn copy_rows(src: &PictureRef<'_>, from: usize, dst: &mut Picture, to: usize, n: usize) {
    let part = src.tile(0, from, src.width, n).expect("rows inside the band");
    paste(&part, dst, 0, to);
}

/// Puts `src` into `dst` with its top left at `(x, y)` (inside; same format).
pub fn paste(src: &PictureRef<'_>, dst: &mut Picture, x: usize, y: usize) {
    let ch = src.format.layout.channels();
    let (w, h) = (src.width * ch, src.height);
    if let (Some(s), Some(mut d)) = (src.plane_u8(0), dst.plane_u8_mut(0)) {
        for r in 0..h {
            d.row_mut(y + r)[x * ch..x * ch + w].copy_from_slice(&s.row(r)[..w]);
        }
    } else if let (Some(s), Some(mut d)) = (src.plane_u16(0), dst.plane_u16_mut(0)) {
        for r in 0..h {
            d.row_mut(y + r)[x * ch..x * ch + w].copy_from_slice(&s.row(r)[..w]);
        }
    }
}

fn to_len(p: &Picture) -> usize {
    p.planes[0].data.len() * if p.format.wide() { 2 } else { 1 }
}

fn to_bytes(p: &Picture) -> Vec<u8> {
    match &p.planes[0].data {
        PlaneData::U8(d) => d.clone(),
        PlaneData::U16(d) => d.iter().flat_map(|v| v.to_le_bytes()).collect(),
    }
}

fn from_bytes(w: usize, h: usize, format: Format, bytes: &[u8]) -> Picture {
    let p = if format.wide() {
        Picture::from_u16(w, h, format, bytes.as_chunks::<2>().0.iter().map(|&b| u16::from_le_bytes(b)).collect())
    } else {
        Picture::from_u8(w, h, format, bytes.to_vec())
    };
    p.expect("a tile as written")
}

#[cfg(test)]
mod tests {
    use super::*;
    use dovo_base::pixels::Layout;

    #[test]
    fn regions_come_back_as_they_went_in_from_memory_and_file() {
        let (w, h) = (700, 530);
        for format in [Format::new(Layout::Rgb, 8), Format::new(Layout::GrayAlpha, 16)] {
            let ch = format.layout.channels();
            let p = if format.wide() {
                Picture::from_u16(w, h, format, (0..w * h * ch).map(|i| (i * 31 % 65521) as u16).collect()).unwrap()
            } else {
                Picture::from_u8(w, h, format, (0..w * h * ch).map(|i| (i * 7 % 251) as u8).collect()).unwrap()
            };
            let dir = std::env::temp_dir();
            for scratch in [None, Some(dir.as_path())] {
                let mut s = Store::new(w, h, format, scratch, &Limits::DEFAULT).unwrap();
                for y in (0..h).step_by(77) {
                    s.push(&p.tile(0, y, w, 77.min(h - y)).unwrap()).unwrap();
                }
                assert!(s.complete());
                for r in
                    [Rect { x: 0, y: 0, width: w, height: h }, Rect { x: 250, y: 255, width: 300, height: 2 }, Rect { x: 699, y: 529, width: 1, height: 1 }]
                {
                    let needed: Vec<usize> = s.tiles_of(r).collect();
                    s.load(&needed).unwrap();
                    assert_eq!(s.region(r, &Limits::DEFAULT).unwrap(), p.tile(r.x, r.y, r.width, r.height).unwrap().to_picture(), "{format:?} {r:?}");
                }
            }
        }
        // The file goes with the store.
        let s = Store::new(10, 10, Format::new(Layout::Gray, 8), Some(&std::env::temp_dir()), &Limits::DEFAULT).unwrap();
        let Backing::File { path, .. } = &s.backing else { panic!() };
        let path = path.clone();
        assert!(path.exists());
        drop(s);
        assert!(!path.exists());
    }
}
