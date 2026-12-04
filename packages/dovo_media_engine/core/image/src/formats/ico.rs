//! ICO and CUR: Windows icons and cursors, reading ([`info`], [`read_entry`], [`read`]) and
//! writing ([`write`]).
//!
//! A file is a directory of pictures of one subject at several sizes and depths, each a PNG file
//! or a DIB (the BMP info header and pixels, its height counting a 1-bit AND mask after the colour
//! rows). Cursors add a hotspot to each entry. Entries come out as RGBA: a PNG entry as its file
//! gives it (widened to RGBA), a DIB entry with its alpha channel when it is 32-bit and some alpha
//! is nonzero, else with the AND mask's set bits transparent.

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};

use crate::formats::bmp::{self, Depth, Dib, Purpose};
use crate::formats::{Decoded, Error, check_size, png};
use crate::metadata::Metadata;

/// One picture of the directory.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// The size the directory gives (its 0 means 256).
    pub width: u32,
    pub height: u32,
    /// Bits per pixel the directory gives (icons; 0 when not given).
    pub bits: u16,
    /// The entry is a PNG file (else a DIB).
    pub png: bool,
    /// The cursor's hotspot, from the left and the top.
    pub hotspot: Option<(u16, u16)>,
    offset: usize,
    len: usize,
}

/// The directory.
#[derive(Clone, Debug)]
pub struct Info {
    /// A cursor file (CUR) rather than an icon.
    pub cursor: bool,
    pub entries: Vec<Entry>,
}

/// Most entries a directory may have.
const MAX_ENTRIES: usize = 1024;

fn le16(d: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([d[at], d[at + 1]])
}

fn le32(d: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([d[at], d[at + 1], d[at + 2], d[at + 3]])
}

/// The directory of an icon or cursor file.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    if data.len() < 6 || le16(data, 0) != 0 || !matches!(le16(data, 2), 1 | 2) {
        return Err(Error::Invalid("not an icon file"));
    }
    let cursor = le16(data, 2) == 2;
    let count = le16(data, 4) as usize;
    if count == 0 || count > MAX_ENTRIES {
        return Err(Error::Invalid("icon entry count"));
    }
    let mut entries = Vec::with_capacity(count);
    for i in 0..count {
        let at = 6 + 16 * i;
        let Some(e) = data.get(at..at + 16) else {
            if entries.is_empty() {
                return Err(Error::Truncated);
            }
            break;
        };
        let (len, offset) = (le32(e, 8) as usize, le32(e, 12) as usize);
        let size = |b: u8| if b == 0 { 256 } else { b as u32 };
        let png = data.get(offset..offset.saturating_add(8)) == Some(&png::SIGNATURE[..]);
        entries.push(Entry {
            width: size(e[0]),
            height: size(e[1]),
            bits: if cursor { 0 } else { le16(e, 6) },
            png,
            hotspot: cursor.then(|| (le16(e, 4), le16(e, 6))),
            offset,
            len,
        });
    }
    Ok(Info { cursor, entries })
}

/// Decodes entry `index` as RGBA. A DIB entry whose mask is cut short comes out with `damage`
/// set (the missing mask rows opaque).
pub fn read_entry(data: &[u8], index: usize, limits: &Limits) -> Result<Decoded, Error> {
    let info = info(data)?;
    let e = info.entries.get(index).ok_or(Error::Invalid("no such icon entry"))?;
    if e.offset >= data.len() {
        return Err(Error::Truncated);
    }
    // The stored length is often wrong; the entry runs at most to the end of the file.
    let body = &data[e.offset..data.len().min(e.offset.saturating_add(e.len.max(1)))];
    let body = if body.len() < e.len.min(data.len() - e.offset) { &data[e.offset..] } else { body };
    if e.png {
        let d = png::read(body, limits)?;
        let picture = to_rgba(&d.picture.view(), limits)?;
        return Ok(Decoded { picture, ..d });
    }
    let dib = Dib::parse(body, 0, None, Purpose::Icon)?;
    let (w, h) = (dib.info.width as usize, dib.info.height as usize);
    check_size(limits, w, h, Format::new(Layout::Rgba, 8))?;
    let Decoded { picture: colour, metadata, damage } = dib.decode(limits)?;
    let mut picture = to_rgba(&colour.view(), limits)?;
    // The AND mask follows the colour rows: 1 bit a pixel, rows padded to 4 bytes, bottom-up.
    let mask_stride = w.div_ceil(32) * 4;
    let mask_at = dib.pixel_offset() + dib.data_stride() * h;
    let uses_alpha = dib.info.bits == 32 && picture.plane_u8(0).expect("8-bit").rows().any(|r| r.as_chunks::<4>().0.iter().any(|p| p[3] != 0));
    let mut damage = damage;
    if !uses_alpha {
        let mut plane = picture.plane_u8_mut(0).expect("8-bit");
        for y in 0..h {
            let row = plane.row_mut(h - 1 - y);
            let Some(mask) = body.get(mask_at + y * mask_stride..mask_at + (y + 1) * mask_stride) else {
                // No mask (some writers leave it out of 32-bit entries): opaque.
                if dib.info.bits != 32 {
                    damage.get_or_insert(Error::Truncated);
                }
                row.as_chunks_mut::<4>().0.iter_mut().for_each(|p| p[3] = 255);
                continue;
            };
            for (x, p) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                p[3] = if mask[x / 8] >> (7 - x % 8) & 1 != 0 { 0 } else { 255 };
            }
        }
    }
    Ok(Decoded { picture, metadata, damage })
}

/// The entry to show when one picture is wanted: the largest, then the deepest.
pub fn best_entry(info: &Info) -> usize {
    (0..info.entries.len())
        .max_by_key(|&i| {
            let e = &info.entries[i];
            (e.width as u64 * e.height as u64, if e.png { 32 } else { e.bits }, std::cmp::Reverse(i))
        })
        .unwrap_or(0)
}

/// Decodes the file's best entry ([`best_entry`]).
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let info = info(data)?;
    read_entry(data, best_entry(&info), limits)
}

/// An RGBA 8-bit copy of a decoded picture (gray, RGB, with or without alpha, any depth).
fn to_rgba(p: &PictureRef<'_>, limits: &Limits) -> Result<Picture, Error> {
    if p.format == Format::new(Layout::Rgba, 8) {
        return Ok(p.to_picture());
    }
    check_size(limits, p.width, p.height, Format::new(Layout::Rgba, 8))?;
    let px = crate::raster::rgba8(p)?;
    Ok(Picture::from_u8(p.width, p.height, Format::new(Layout::Rgba, 8), px.concat()).expect("size"))
}

/// One picture to write, and its cursor hotspot.
#[derive(Clone, Debug)]
pub struct Image<'a> {
    pub picture: PictureRef<'a>,
    pub hotspot: (u16, u16),
}

/// Writer settings.
#[derive(Clone, Copy, Debug, Default)]
pub struct Options {
    /// A cursor (CUR) file.
    pub cursor: bool,
    /// Every entry as PNG (else only 256-pixel ones, as Windows writes them; smaller ones as
    /// 32-bit DIBs with an AND mask, which every reader takes).
    pub all_png: bool,
}

/// An icon or cursor file of `images` (each at most 256 pixels a side), in the order given.
pub fn write(images: &[Image<'_>], options: &Options) -> Result<Vec<u8>, Error> {
    if images.is_empty() || images.len() > MAX_ENTRIES {
        return Err(Error::Invalid("icon entry count"));
    }
    let mut bodies = Vec::with_capacity(images.len());
    for im in images {
        let (w, h) = (im.picture.width, im.picture.height);
        if w == 0 || h == 0 || w > 256 || h > 256 {
            return Err(Error::Invalid("icon size"));
        }
        let body = if options.all_png || w == 256 || h == 256 {
            png::write(&im.picture, &Metadata::default(), &png::Options::default())?
        } else {
            let px = crate::raster::rgba8(&im.picture)?;
            let p = bmp::pack(&px, w, h, Depth::Rgba32)?;
            let mut body = bmp::dib_header(&p, w, 2 * h as i32, 0, None);
            // A 40-byte header: icons take 32-bit pixels with alpha without bit fields.
            body.truncate(40);
            body[0..4].copy_from_slice(&40u32.to_le_bytes());
            body[16..20].copy_from_slice(&0u32.to_le_bytes());
            let mask_stride = w.div_ceil(32) * 4;
            body[20..24].copy_from_slice(&((p.rows.len() + mask_stride * h) as u32).to_le_bytes());
            body.extend_from_slice(&p.rows);
            let mut mask = vec![0u8; mask_stride * h];
            for y in 0..h {
                for x in 0..w {
                    if px[y * w + x][3] == 0 {
                        mask[(h - 1 - y) * mask_stride + x / 8] |= 0x80 >> (x % 8);
                    }
                }
            }
            body.extend_from_slice(&mask);
            body
        };
        bodies.push(body);
    }
    let mut out = Vec::new();
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(if options.cursor { 2u16 } else { 1 }).to_le_bytes());
    out.extend_from_slice(&(images.len() as u16).to_le_bytes());
    let mut offset = 6 + 16 * images.len();
    for (im, body) in images.iter().zip(&bodies) {
        let size = |v: usize| if v == 256 { 0 } else { v as u8 };
        out.extend_from_slice(&[size(im.picture.width), size(im.picture.height), 0, 0]);
        let (a, b) = if options.cursor { im.hotspot } else { (1, 32) };
        out.extend_from_slice(&a.to_le_bytes());
        out.extend_from_slice(&b.to_le_bytes());
        out.extend_from_slice(&(body.len() as u32).to_le_bytes());
        out.extend_from_slice(&(offset as u32).to_le_bytes());
        offset += body.len();
    }
    for body in &bodies {
        out.extend_from_slice(body);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let pic = |w: usize, h: usize, seed: usize| {
            let data =
                (0..w * h * 4).map(|i| if i % 4 == 3 { if (i / 4) % 7 == 0 { 0 } else { ((i * seed) % 256) as u8 } } else { (i * 7 + seed) as u8 }).collect();
            Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), data).unwrap()
        };
        let pics = [pic(16, 16, 3), pic(48, 32, 5), pic(256, 256, 9)];
        let images: Vec<Image> = pics.iter().enumerate().map(|(i, p)| Image { picture: p.view(), hotspot: (i as u16, 2 * i as u16) }).collect();
        for options in [Options::default(), Options { cursor: true, all_png: true }] {
            let file = write(&images, &options).unwrap();
            let i = info(&file).unwrap();
            assert_eq!(i.cursor, options.cursor);
            assert_eq!(i.entries.len(), 3);
            assert_eq!(best_entry(&i), 2);
            for (n, p) in pics.iter().enumerate() {
                let e = &i.entries[n];
                assert_eq!((e.width as usize, e.height as usize), (p.width, p.height));
                assert_eq!(e.png, options.all_png || n == 2);
                if options.cursor {
                    assert_eq!(e.hotspot, Some((n as u16, 2 * n as u16)));
                }
                let d = read_entry(&file, n, &Limits::DEFAULT).unwrap();
                assert!(d.damage.is_none());
                // Fully transparent pixels keep their colour only in PNG entries.
                let (a, b) = (d.picture.plane_u8(0).unwrap(), p.plane_u8(0).unwrap());
                for y in 0..p.height {
                    for (q, r) in a.row(y).as_chunks::<4>().0.iter().zip(b.row(y).as_chunks::<4>().0) {
                        assert!(q == r || (q[3] == 0 && r[3] == 0), "entry {n}");
                    }
                }
            }
        }
    }
}
