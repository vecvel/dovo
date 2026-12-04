//! Writing TIFF: one page per picture, gray, gray and alpha, RGB, RGBA (associated or not) or
//! CMYK at 8 or 16 bits, in strips of about 64 KB, uncompressed, LZW or Deflate, with or
//! without the horizontal predictor. The first page carries the EXIF tags and XMP packet; every
//! page carries the ICC profile. Files are little-endian, or big-endian when the EXIF block is
//! (its values go in as stored).

use dovo_base::compress::deflate::deflate_zlib;
use dovo_base::pixels::{Alpha, Format, Layout, PictureRef};

use super::lzw;
use crate::formats::{Error, PARALLEL_PIXELS};
use crate::metadata::exif::{self, TiffTag};
use crate::metadata::{Keep, Metadata, Orientation};

/// How strips are compressed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Compression {
    None,
    Lzw,
    #[default]
    Deflate,
}

/// Writer settings.
#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub compression: Compression,
    /// The horizontal predictor (each sample stored as the difference from the one to its left),
    /// which helps LZW and Deflate on photographs.
    pub predictor: bool,
    pub keep: Keep,
}

impl Default for Options {
    fn default() -> Options {
        Options { compression: Compression::Deflate, predictor: true, keep: Keep::All }
    }
}

/// Uncompressed bytes a strip holds, about.
const STRIP_BYTES: usize = 64 * 1024;
/// Deflate effort.
const LEVEL: u8 = 6;
struct Out {
    b: Vec<u8>,
    be: bool,
}

impl Out {
    fn u16(&mut self, v: u16) {
        self.b.extend_from_slice(&if self.be { v.to_be_bytes() } else { v.to_le_bytes() });
    }

    fn u32(&mut self, v: u32) {
        self.b.extend_from_slice(&if self.be { v.to_be_bytes() } else { v.to_le_bytes() });
    }

    fn put_u32(&mut self, at: usize, v: u32) {
        self.b[at..at + 4].copy_from_slice(&if self.be { v.to_be_bytes() } else { v.to_le_bytes() });
    }

    fn align(&mut self) {
        if self.b.len() % 2 == 1 {
            self.b.push(0);
        }
    }

    /// The current length as a file offset.
    fn offset(&self) -> Result<u32, Error> {
        u32::try_from(self.b.len()).map_err(|_| Error::TooLarge(dovo_base::pixels::PictureError::Size))
    }

    fn shorts(&self, v: &[u16]) -> Vec<u8> {
        v.iter().flat_map(|&x| if self.be { x.to_be_bytes() } else { x.to_le_bytes() }).collect()
    }

    fn longs(&self, v: &[u32]) -> Vec<u8> {
        v.iter().flat_map(|&x| if self.be { x.to_be_bytes() } else { x.to_le_bytes() }).collect()
    }
}

fn tag(tag: u16, kind: u16, count: usize, data: Vec<u8>) -> TiffTag {
    TiffTag { tag, kind, count: count as u32, data }
}

/// Writes `pages` as one file; `metadata` (with `options.keep` applied) goes with the first page.
pub fn write(pages: &[PictureRef<'_>], metadata: &Metadata, options: &Options) -> Result<Vec<u8>, Error> {
    if pages.is_empty() || pages.len() > u16::MAX as usize {
        return Err(Error::Invalid("page count"));
    }
    let meta = metadata.kept(options.keep);
    let mut out = start(&meta);
    let mut next_slot = 4;
    for (index, p) in pages.iter().enumerate() {
        let mut page = PageWriter::new(&out, p.width, p.height, p.format, options)?;
        page.push(&mut out, p)?;
        let mut tags = page.finish(&mut out)?;
        if pages.len() > 1 {
            tags.push(tag(297, 3, 2, out.shorts(&[index as u16, pages.len() as u16])));
        }
        next_slot = page_directory(&mut out, tags, &meta, index == 0, next_slot)?;
    }
    out.offset()?;
    Ok(out.b)
}

/// A file's header (little-endian, or big-endian when the EXIF block is), its first directory
/// offset still zero.
fn start(meta: &Metadata) -> Out {
    let exif_order = meta.exif.as_deref().and_then(|e| exif::into_tiff(e, 0)).map(|t| t.0);
    let mut out = Out { b: Vec::new(), be: exif_order.unwrap_or(false) };
    out.b.extend_from_slice(if out.be { b"MM\0*" } else { b"II*\0" });
    out.u32(0);
    out
}

/// Writes a page's directory (with the metadata tags: the profile on every page, the rest on
/// the first) and points `slot` at it; returns where the next directory's offset goes.
fn page_directory(out: &mut Out, mut tags: Vec<TiffTag>, meta: &Metadata, first: bool, slot: usize) -> Result<usize, Error> {
    if let Some(icc) = &meta.icc {
        tags.push(tag(34675, 7, icc.len(), icc.clone()));
    }
    if first {
        if meta.orientation != Orientation::Normal {
            tags.push(tag(274, 3, 1, out.shorts(&[meta.orientation as u16])));
        }
        if let Some(xmp) = &meta.xmp {
            tags.push(tag(700, 1, xmp.len(), xmp.clone()));
        }
        if let Some(e) = &meta.exif {
            out.align();
            if let Some((_, extra, payload)) = exif::into_tiff(e, out.offset()?) {
                out.b.extend_from_slice(&payload);
                // The block's resolution replaces the default one.
                tags.retain(|t| !extra.iter().any(|x| x.tag == t.tag));
                tags.extend(extra);
            }
        }
    }
    out.align();
    let at = out.offset()?;
    out.put_u32(slot, at);
    directory(out, tags)
}

/// A one-page TIFF file written from rows given top to bottom in bands ([`Encoder::push`]),
/// holding a few strips at a time and the file.
pub struct Encoder {
    out: Out,
    page: PageWriter,
    meta: Metadata,
}

impl Encoder {
    pub fn new(width: usize, height: usize, format: Format, metadata: &Metadata, options: &Options) -> Result<Encoder, Error> {
        let meta = metadata.kept(options.keep);
        let out = start(&meta);
        let page = PageWriter::new(&out, width, height, format, options)?;
        Ok(Encoder { out, page, meta })
    }

    /// Takes the next rows of the picture (the band must continue the rows given so far).
    pub fn push(&mut self, band: &PictureRef<'_>) -> Result<(), Error> {
        self.page.push(&mut self.out, band)
    }

    /// The file. Rows not given are an error.
    pub fn finish(mut self) -> Result<Vec<u8>, Error> {
        let tags = self.page.finish(&mut self.out)?;
        page_directory(&mut self.out, tags, &self.meta, true, 4)?;
        self.out.offset()?;
        Ok(self.out.b)
    }
}

/// Writes a directory of `tags` (sorted here) at the end, its long values after it; returns
/// where its next-directory offset goes.
fn directory(out: &mut Out, mut tags: Vec<TiffTag>) -> Result<usize, Error> {
    tags.sort_by_key(|t| t.tag);
    tags.dedup_by_key(|t| t.tag);
    let start = out.b.len();
    out.u16(tags.len() as u16);
    let mut fixups = Vec::new();
    for t in &tags {
        out.u16(t.tag);
        out.u16(t.kind);
        out.u32(t.count);
        if t.data.len() <= 4 {
            let mut v = t.data.clone();
            v.resize(4, 0);
            out.b.extend_from_slice(&v);
        } else {
            fixups.push((out.b.len(), &t.data));
            out.u32(0);
        }
    }
    let next_slot = out.b.len();
    out.u32(0);
    debug_assert_eq!(next_slot, start + 2 + 12 * tags.len());
    for (slot, data) in fixups {
        out.align();
        let at = out.offset()?;
        out.put_u32(slot, at);
        out.b.extend_from_slice(data);
    }
    out.offset()?;
    Ok(next_slot)
}

/// One page's strips, written as their rows come in; strips are compressed a batch at a time,
/// on all cores for large pictures.
struct PageWriter {
    width: usize,
    height: usize,
    format: Format,
    photometric: u16,
    spp: usize,
    bits: u16,
    bgr: bool,
    be: bool,
    predictor: bool,
    compression: Compression,
    row_len: usize,
    rows_per_strip: usize,
    threads: usize,
    /// Strips gathered and not yet written (the last one possibly part full).
    raw: Vec<Vec<u8>>,
    next_y: usize,
    offsets: Vec<u32>,
    counts: Vec<u32>,
}

/// Strips compressed together, per thread.
const BATCH_PER_THREAD: usize = 4;

impl PageWriter {
    fn new(out: &Out, w: usize, h: usize, format: Format, options: &Options) -> Result<PageWriter, Error> {
        if w == 0 || h == 0 || w > u32::MAX as usize || h > u32::MAX as usize {
            return Err(Error::Invalid("picture size"));
        }
        let layout = format.layout;
        let photometric: u16 = match layout {
            Layout::Gray | Layout::GrayAlpha => 1,
            Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra => 2,
            Layout::Cmyk => 5,
            _ => return Err(Error::Unsupported("Y'CbCr pictures (convert to RGB first)")),
        };
        let spp = layout.channels();
        let bits: u16 = if format.bits > 8 { 16 } else { 8 };
        let row_len = w * spp * bits as usize / 8;
        let rows_per_strip = (STRIP_BYTES / row_len).clamp(1, h);
        let strips = h.div_ceil(rows_per_strip);
        let threads = if options.compression != Compression::None && w * h >= PARALLEL_PIXELS { dovo_base::threads::cores().min(strips) } else { 1 };
        Ok(PageWriter {
            width: w,
            height: h,
            format,
            photometric,
            spp,
            bits,
            bgr: matches!(layout, Layout::Bgr | Layout::Bgra),
            be: out.be,
            predictor: options.predictor && options.compression != Compression::None,
            compression: options.compression,
            row_len,
            rows_per_strip,
            threads,
            raw: Vec::new(),
            next_y: 0,
            offsets: Vec::with_capacity(strips),
            counts: Vec::with_capacity(strips),
        })
    }

    fn push(&mut self, out: &mut Out, band: &PictureRef<'_>) -> Result<(), Error> {
        if band.width != self.width || band.format != self.format || self.next_y + band.height > self.height {
            return Err(Error::Invalid("rows that don't continue the picture"));
        }
        let (w, spp, bgr, be) = (self.width, self.spp, self.bgr, self.be);
        // Samples of fewer bits than their container are widened to its full range.
        let max = self.format.max_value() as u64;
        let full = if self.bits == 16 { 65535 } else { 255 };
        let widen = move |v: u16| if max == full { v } else { ((v as u64 * full + max / 2) / max) as u16 };
        for r in 0..band.height {
            if self.raw.last().is_none_or(|s| s.len() == self.rows_per_strip * self.row_len) {
                if self.raw.len() == self.threads * BATCH_PER_THREAD {
                    self.flush(out)?;
                }
                self.raw.push(Vec::with_capacity(self.rows_per_strip * self.row_len));
            }
            let strip = self.raw.last_mut().expect("a strip");
            let at = strip.len();
            strip.resize(at + self.row_len, 0);
            let dst = &mut strip[at..];
            if let Some(src) = band.plane_u8(0) {
                let src = &src.row(r)[..w * spp];
                if bgr {
                    for (d, s) in dst.chunks_exact_mut(spp).zip(src.chunks_exact(spp)) {
                        d.copy_from_slice(s);
                        d.swap(0, 2);
                    }
                } else {
                    dst.copy_from_slice(src);
                }
                if max != 255 {
                    dst.iter_mut().for_each(|v| *v = widen(*v as u16) as u8);
                }
            } else if let Some(src) = band.plane_u16(0) {
                let src = &src.row(r)[..w * spp];
                for (i, (d, &v)) in dst.as_chunks_mut::<2>().0.iter_mut().zip(src).enumerate() {
                    // Blue and red trade places in BGR order.
                    let c = i % spp;
                    let v = if bgr && (c == 0 || c == 2) { src[i - c + 2 - c] } else { v };
                    let v = widen(v);
                    *d = if be { v.to_be_bytes() } else { v.to_le_bytes() };
                }
            } else {
                return Err(Error::Invalid("picture planes"));
            }
            if self.predictor {
                difference(dst, spp, self.bits, be);
            }
        }
        self.next_y += band.height;
        Ok(())
    }

    /// Compresses and writes the strips gathered.
    fn flush(&mut self, out: &mut Out) -> Result<(), Error> {
        let compression = self.compression;
        let code = |raw: &[u8]| match compression {
            Compression::None => raw.to_vec(),
            Compression::Lzw => lzw::encode(raw),
            Compression::Deflate => deflate_zlib(raw, LEVEL),
        };
        let coded: Vec<std::sync::Mutex<Vec<u8>>> = self.raw.iter().map(|_| std::sync::Mutex::new(Vec::new())).collect();
        if compression != Compression::None {
            dovo_base::threads::pipeline(self.raw.len(), self.threads, |s, _| *coded[s].lock().expect("one job each") = code(&self.raw[s]));
        }
        for (raw, c) in self.raw.drain(..).zip(coded) {
            let data = if compression == Compression::None { raw } else { c.into_inner().expect("done") };
            self.offsets.push(out.offset()?);
            self.counts.push(data.len() as u32);
            out.b.extend_from_slice(&data);
        }
        Ok(())
    }

    /// Writes the strips left; returns the page's layout tags.
    fn finish(mut self, out: &mut Out) -> Result<Vec<TiffTag>, Error> {
        if self.next_y != self.height {
            return Err(Error::Truncated);
        }
        self.flush(out)?;
        let (w, h, spp, bits) = (self.width, self.height, self.spp, self.bits);
        let strips = self.offsets.len();
        let mut tags = vec![
            tag(256, 4, 1, out.longs(&[w as u32])),
            tag(257, 4, 1, out.longs(&[h as u32])),
            tag(258, 3, spp, out.shorts(&vec![bits; spp])),
            tag(
                259,
                3,
                1,
                out.shorts(&[match self.compression {
                    Compression::None => 1,
                    Compression::Lzw => 5,
                    Compression::Deflate => 8,
                }]),
            ),
            tag(262, 3, 1, out.shorts(&[self.photometric])),
            tag(273, 4, strips, out.longs(&self.offsets)),
            tag(277, 3, 1, out.shorts(&[spp as u16])),
            tag(278, 4, 1, out.longs(&[self.rows_per_strip as u32])),
            tag(279, 4, strips, out.longs(&self.counts)),
            tag(282, 5, 1, out.longs(&[72, 1])),
            tag(283, 5, 1, out.longs(&[72, 1])),
            tag(284, 3, 1, out.shorts(&[1])),
            tag(296, 3, 1, out.shorts(&[2])),
        ];
        if self.predictor {
            tags.push(tag(317, 3, 1, out.shorts(&[2])));
        }
        if self.format.layout.has_alpha() {
            let kind = if self.format.alpha == Alpha::Premultiplied { 1 } else { 2 };
            tags.push(tag(338, 3, 1, out.shorts(&[kind])));
        }
        Ok(tags)
    }
}

/// Applies the horizontal predictor to one row (8 or 16-bit samples in the file's byte order).
fn difference(row: &mut [u8], spp: usize, bits: u16, be: bool) {
    if bits == 8 {
        for i in (spp..row.len()).rev() {
            row[i] = row[i].wrapping_sub(row[i - spp]);
        }
    } else {
        let (s, _) = row.as_chunks_mut::<2>();
        let get = |b: [u8; 2]| if be { u16::from_be_bytes(b) } else { u16::from_le_bytes(b) };
        for i in (spp..s.len()).rev() {
            let v = get(s[i]).wrapping_sub(get(s[i - spp]));
            s[i] = if be { v.to_be_bytes() } else { v.to_le_bytes() };
        }
    }
}
