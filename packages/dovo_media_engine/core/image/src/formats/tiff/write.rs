//! Writing TIFF: one page per picture, gray, gray and alpha, RGB, RGBA (associated or not) or
//! CMYK at 8 or 16 bits, in strips of about 64 KB, uncompressed, LZW or Deflate, with or
//! without the horizontal predictor. The first page carries the EXIF tags and XMP packet; every
//! page carries the ICC profile. Files are little-endian, or big-endian when the EXIF block is
//! (its values go in as stored).

use dovo_base::compress::deflate::deflate_zlib;
use dovo_base::pixels::{Alpha, Layout, PictureRef};

use super::lzw;
use crate::formats::Error;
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
/// Pages from this many pixels on are compressed on all cores, a strip each.
const PARALLEL_PIXELS: usize = 1 << 20;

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
    let exif_order = meta.exif.as_deref().and_then(|e| exif::into_tiff(e, 0)).map(|t| t.0);
    let mut out = Out { b: Vec::new(), be: exif_order.unwrap_or(false) };
    out.b.extend_from_slice(if out.be { b"MM\0*" } else { b"II*\0" });
    let mut next_slot = out.b.len();
    out.u32(0);
    for (index, p) in pages.iter().enumerate() {
        let first = index == 0;
        let mut tags = page(&mut out, p, options)?;
        if pages.len() > 1 {
            tags.push(tag(297, 3, 2, out.shorts(&[index as u16, pages.len() as u16])));
        }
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
        out.put_u32(next_slot, at);
        next_slot = directory(&mut out, tags)?;
    }
    out.offset()?;
    Ok(out.b)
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

/// Writes the page's strips; returns its layout tags.
fn page(out: &mut Out, p: &PictureRef<'_>, options: &Options) -> Result<Vec<TiffTag>, Error> {
    let (w, h) = (p.width, p.height);
    if w == 0 || h == 0 || w > u32::MAX as usize || h > u32::MAX as usize {
        return Err(Error::Invalid("picture size"));
    }
    let layout = p.format.layout;
    let photometric: u16 = match layout {
        Layout::Gray | Layout::GrayAlpha => 1,
        Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra => 2,
        Layout::Cmyk => 5,
        _ => return Err(Error::Unsupported("Y'CbCr pictures (convert to RGB first)")),
    };
    let spp = layout.channels();
    let alpha = layout.has_alpha();
    let wide = p.format.bits > 8;
    let bits: u16 = if wide { 16 } else { 8 };
    let bgr = matches!(layout, Layout::Bgr | Layout::Bgra);
    // Samples of fewer bits than their container are widened to its full range.
    let max = p.format.max_value() as u64;
    let full = if wide { 65535 } else { 255 };
    let widen = move |v: u16| if max == full { v } else { ((v as u64 * full + max / 2) / max) as u16 };
    let row_len = w * spp * bits as usize / 8;
    let rows_per_strip = (STRIP_BYTES / row_len).clamp(1, h);
    let strips = h.div_ceil(rows_per_strip);
    let (mut offsets, mut counts) = (Vec::with_capacity(strips), Vec::with_capacity(strips));
    let be = out.be;
    let predictor = options.predictor && options.compression != Compression::None;
    // Strip `s`'s samples as stored (byte order, predictor), into `raw`.
    let fill = |s: usize, raw: &mut Vec<u8>| {
        let y0 = s * rows_per_strip;
        let rows = rows_per_strip.min(h - y0);
        raw.resize(rows * row_len, 0);
        for (r, dst) in raw.chunks_exact_mut(row_len).enumerate() {
            if let Some(src) = p.plane_u8(0) {
                let src = &src.row(y0 + r)[..w * spp];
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
            } else if let Some(src) = p.plane_u16(0) {
                let src = &src.row(y0 + r)[..w * spp];
                for (i, (d, &v)) in dst.as_chunks_mut::<2>().0.iter_mut().zip(src).enumerate() {
                    // Blue and red trade places in BGR order.
                    let c = i % spp;
                    let v = if bgr && (c == 0 || c == 2) { src[i - c + 2 - c] } else { v };
                    let v = widen(v);
                    *d = if be { v.to_be_bytes() } else { v.to_le_bytes() };
                }
            }
            if predictor {
                difference(dst, spp, bits, be);
            }
        }
    };
    let code = |raw: &[u8]| match options.compression {
        Compression::None => raw.to_vec(),
        Compression::Lzw => lzw::encode(raw),
        Compression::Deflate => deflate_zlib(raw, LEVEL),
    };
    let threads = if options.compression != Compression::None && w * h >= PARALLEL_PIXELS { dovo_base::threads::cores().min(strips) } else { 1 };
    if threads > 1 {
        // Strips compress on all cores; they are written in order.
        let coded: Vec<std::sync::Mutex<Vec<u8>>> = (0..strips).map(|_| std::sync::Mutex::new(Vec::new())).collect();
        let raws: Vec<std::sync::Mutex<Vec<u8>>> = (0..threads).map(|_| std::sync::Mutex::new(Vec::new())).collect();
        dovo_base::threads::pipeline(strips, threads, |s, thread| {
            let mut raw = raws[thread].lock().expect("one worker each");
            fill(s, &mut raw);
            *coded[s].lock().expect("one job each") = code(&raw);
        });
        for c in coded {
            let data = c.into_inner().expect("done");
            offsets.push(out.offset()?);
            counts.push(data.len() as u32);
            out.b.extend_from_slice(&data);
        }
    } else {
        out.b.reserve(if options.compression == Compression::None { row_len * h } else { row_len * h / 2 });
        let mut raw = Vec::with_capacity(row_len * rows_per_strip);
        for s in 0..strips {
            fill(s, &mut raw);
            offsets.push(out.offset()?);
            if options.compression == Compression::None {
                counts.push(raw.len() as u32);
                out.b.extend_from_slice(&raw);
            } else {
                let data = code(&raw);
                counts.push(data.len() as u32);
                out.b.extend_from_slice(&data);
            }
        }
    }
    let mut tags = vec![
        tag(256, 4, 1, out.longs(&[w as u32])),
        tag(257, 4, 1, out.longs(&[h as u32])),
        tag(258, 3, spp, out.shorts(&vec![bits; spp])),
        tag(
            259,
            3,
            1,
            out.shorts(&[match options.compression {
                Compression::None => 1,
                Compression::Lzw => 5,
                Compression::Deflate => 8,
            }]),
        ),
        tag(262, 3, 1, out.shorts(&[photometric])),
        tag(273, 4, strips, out.longs(&offsets)),
        tag(277, 3, 1, out.shorts(&[spp as u16])),
        tag(278, 4, 1, out.longs(&[rows_per_strip as u32])),
        tag(279, 4, strips, out.longs(&counts)),
        tag(282, 5, 1, out.longs(&[72, 1])),
        tag(283, 5, 1, out.longs(&[72, 1])),
        tag(284, 3, 1, out.shorts(&[1])),
        tag(296, 3, 1, out.shorts(&[2])),
    ];
    if predictor {
        tags.push(tag(317, 3, 1, out.shorts(&[2])));
    }
    if alpha {
        let kind = if p.format.alpha == Alpha::Premultiplied { 1 } else { 2 };
        tags.push(tag(338, 3, 1, out.shorts(&[kind])));
    }
    Ok(tags)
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
