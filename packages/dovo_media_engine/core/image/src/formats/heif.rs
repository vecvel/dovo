//! HEIF files (HEIC, AVIF): what the file says about its main picture without decoding it: the
//! size, how it is turned to be seen upright, and its EXIF, XMP and colour profile. The pictures
//! themselves are decoded by the platform (hardware HEVC) or, for AVIF, later by our own AV1
//! decoder.
//!
//! The file is ISO base media boxes; the `meta` box lists items (the main one in `pitm`), where
//! each item's bytes are (`iloc`), and properties shared by items (`ipco`, assigned by `ipma`):
//! `ispe` the size, `irot` and `imir` the turn and mirror, `colr` the profile.

use crate::formats::Error;
use crate::geometry::orient::combine;
use crate::metadata::{Metadata, Orientation};

/// The main picture of a HEIF file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Info {
    pub width: u32,
    pub height: u32,
    /// From the item's turn and mirror properties (which take precedence over EXIF in HEIF);
    /// None when it has neither.
    pub transform: Option<Orientation>,
    /// The EXIF block (TIFF structure), XMP packet and ICC profile; `orientation` is the
    /// transform's, else the EXIF block's.
    pub metadata: Metadata,
}

/// Boxes nested at most this deep, and items and properties read at most.
const MAX_ITEMS: usize = 4096;

struct Boxes<'a> {
    d: &'a [u8],
    at: usize,
}

impl<'a> Iterator for Boxes<'a> {
    /// The box type and its body.
    type Item = ([u8; 4], &'a [u8]);

    fn next(&mut self) -> Option<Self::Item> {
        let d = self.d;
        let head = d.get(self.at..self.at + 8)?;
        let mut size = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as u64;
        let kind = [head[4], head[5], head[6], head[7]];
        let mut body = self.at + 8;
        if size == 1 {
            size = u64::from_be_bytes(d.get(body..body + 8)?.try_into().ok()?);
            body += 8;
        } else if size == 0 {
            size = (d.len() - self.at) as u64;
        }
        let end = usize::try_from(size).ok().and_then(|s| self.at.checked_add(s)).filter(|&e| e <= d.len() && e >= body)?;
        self.at = end;
        Some((kind, &d[body..end]))
    }
}

fn boxes(d: &[u8]) -> Boxes<'_> {
    Boxes { d, at: 0 }
}

fn find<'a>(d: &'a [u8], kind: &[u8; 4]) -> Option<&'a [u8]> {
    boxes(d).find(|(k, _)| k == kind).map(|(_, b)| b)
}

/// A big-endian reader over one box body.
struct Cursor<'a> {
    d: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        let s = self.d.get(self.at..self.at.checked_add(n).ok_or(Error::Truncated)?).ok_or(Error::Truncated)?;
        self.at += n;
        Ok(s)
    }

    fn u8(&mut self) -> Result<u8, Error> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> Result<u16, Error> {
        let s = self.take(2)?;
        Ok(u16::from_be_bytes([s[0], s[1]]))
    }

    fn u32(&mut self) -> Result<u32, Error> {
        let s = self.take(4)?;
        Ok(u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
    }

    /// An unsigned integer of `n` bytes (0, 4 or 8).
    fn uint(&mut self, n: usize) -> Result<u64, Error> {
        match n {
            0 => Ok(0),
            4 => Ok(self.u32()? as u64),
            8 => Ok(u64::from_be_bytes(self.take(8)?.try_into().map_err(|_| Error::Truncated)?)),
            _ => Err(Error::Invalid("HEIF field size")),
        }
    }

    /// A NUL-terminated string (the rest of the body when unterminated).
    fn string(&mut self) -> &'a [u8] {
        let rest = &self.d[self.at.min(self.d.len())..];
        let n = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
        self.at += (n + 1).min(rest.len());
        &rest[..n]
    }

    /// A full box's version and flags.
    fn full(&mut self) -> Result<(u8, u32), Error> {
        let v = self.u32()?;
        Ok(((v >> 24) as u8, v & 0xFF_FFFF))
    }
}

struct Location {
    item: u32,
    method: u16,
    base: u64,
    extents: Vec<(u64, u64)>,
}

fn locations(body: &[u8]) -> Result<Vec<Location>, Error> {
    let mut c = Cursor { d: body, at: 0 };
    let (version, _) = c.full()?;
    if version > 2 {
        return Err(Error::Unsupported("HEIF item location version"));
    }
    let a = c.u8()?;
    let b = c.u8()?;
    let (offset_size, length_size, base_size) = ((a >> 4) as usize, (a & 15) as usize, (b >> 4) as usize);
    let index_size = if version >= 1 { (b & 15) as usize } else { 0 };
    let count = if version < 2 { c.u16()? as usize } else { c.u32()? as usize };
    if count > MAX_ITEMS {
        return Err(Error::Invalid("HEIF item count"));
    }
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let item = if version < 2 { c.u16()? as u32 } else { c.u32()? };
        let method = if version >= 1 { c.u16()? & 15 } else { 0 };
        let _data_reference = c.u16()?;
        let base = c.uint(base_size)?;
        let n = c.u16()? as usize;
        let mut extents = Vec::with_capacity(n);
        for _ in 0..n {
            c.uint(index_size)?;
            extents.push((c.uint(offset_size)?, c.uint(length_size)?));
        }
        out.push(Location { item, method, base, extents });
    }
    Ok(out)
}

/// The bytes of `item`, at most `max` of them; None when they can't be found.
fn item_bytes(file: &[u8], idat: Option<&[u8]>, locs: &[Location], item: u32, max: usize) -> Option<Vec<u8>> {
    let loc = locs.iter().find(|l| l.item == item)?;
    let src = match loc.method {
        0 => file,
        1 => idat?,
        _ => return None,
    };
    let mut out = Vec::new();
    for &(offset, length) in &loc.extents {
        let start = usize::try_from(loc.base.checked_add(offset)?).ok()?;
        // A length of 0 runs to the end of the source.
        let end = if length == 0 { src.len() } else { start.checked_add(usize::try_from(length).ok()?)? };
        if out.len() + end.saturating_sub(start) > max {
            return None;
        }
        out.extend_from_slice(src.get(start..end)?);
    }
    Some(out)
}

/// Reads the main picture's size, turn and metadata.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    let meta = find(data, b"meta").ok_or(Error::Invalid("a HEIF file without a meta box"))?;
    let meta = meta.get(4..).ok_or(Error::Truncated)?;
    let primary = {
        let mut c = Cursor { d: find(meta, b"pitm").ok_or(Error::Invalid("a HEIF file without a main item"))?, at: 0 };
        let (v, _) = c.full()?;
        if v == 0 { c.u16()? as u32 } else { c.u32()? }
    };
    // Items by type: the EXIF and XMP items.
    let mut exif_item = None;
    let mut xmp_item = None;
    if let Some(iinf) = find(meta, b"iinf") {
        let mut c = Cursor { d: iinf, at: 0 };
        let (v, _) = c.full()?;
        if v == 0 {
            c.u16()?;
        } else {
            c.u32()?;
        }
        for (kind, body) in (Boxes { d: iinf, at: c.at }).take(MAX_ITEMS) {
            if &kind != b"infe" {
                continue;
            }
            let mut e = Cursor { d: body, at: 0 };
            let (v, _) = e.full()?;
            if v < 2 {
                continue;
            }
            let id = if v == 2 { e.u16()? as u32 } else { e.u32()? };
            e.u16()?;
            let item_type: [u8; 4] = e.take(4)?.try_into().map_err(|_| Error::Truncated)?;
            e.string();
            match &item_type {
                b"Exif" => exif_item = exif_item.or(Some(id)),
                b"mime" if e.string() == b"application/rdf+xml" => xmp_item = xmp_item.or(Some(id)),
                _ => {}
            }
        }
    }
    let locs = find(meta, b"iloc").map(locations).transpose()?.unwrap_or_default();
    let idat = find(meta, b"idat");

    // The main item's properties, in the order they apply.
    let iprp = find(meta, b"iprp").ok_or(Error::Invalid("a HEIF file without item properties"))?;
    let props: Vec<([u8; 4], &[u8])> = find(iprp, b"ipco").map(|b| boxes(b).take(MAX_ITEMS).collect()).unwrap_or_default();
    let mut assigned = Vec::new();
    for (kind, body) in boxes(iprp) {
        if &kind != b"ipma" {
            continue;
        }
        let mut c = Cursor { d: body, at: 0 };
        let (v, flags) = c.full()?;
        let n = c.u32()? as usize;
        for _ in 0..n.min(MAX_ITEMS) {
            let id = if v < 1 { c.u16()? as u32 } else { c.u32()? };
            let k = c.u8()? as usize;
            for _ in 0..k {
                let index = if flags & 1 != 0 { (c.u16()? & 0x7FFF) as usize } else { (c.u8()? & 0x7F) as usize };
                if id == primary && index > 0 {
                    assigned.push(index - 1);
                }
            }
        }
    }
    let mut size = None;
    let mut transform: Option<Orientation> = None;
    let mut icc = None;
    for &i in &assigned {
        let Some(&(kind, body)) = props.get(i) else { continue };
        let mut c = Cursor { d: body, at: 0 };
        match &kind {
            b"ispe" => {
                c.full()?;
                size = Some((c.u32()?, c.u32()?));
            }
            b"irot" => {
                // Anticlockwise quarter turns.
                let turn = match c.u8()? & 3 {
                    0 => Orientation::Normal,
                    1 => Orientation::Rotate270,
                    2 => Orientation::Rotate180,
                    _ => Orientation::Rotate90,
                };
                transform = Some(combine(transform.unwrap_or_default(), turn));
            }
            b"imir" => {
                // Axis 0 is vertical: left and right swap.
                let mirror = if c.u8()? & 1 == 0 { Orientation::FlipHorizontal } else { Orientation::FlipVertical };
                transform = Some(combine(transform.unwrap_or_default(), mirror));
            }
            b"colr" if icc.is_none() => {
                if matches!(c.take(4)?, b"prof" | b"rICC") {
                    icc = Some(body[4..].to_vec());
                }
            }
            _ => {}
        }
    }
    let (width, height) = size.ok_or(Error::Invalid("a HEIF picture without a size"))?;
    let mut metadata = Metadata::default();
    if let Some(block) = exif_item.and_then(|id| item_bytes(data, idat, &locs, id, 16 << 20)) {
        // The item starts with the offset of the TIFF header from after it.
        if block.len() >= 4 {
            let skip = u32::from_be_bytes([block[0], block[1], block[2], block[3]]) as usize;
            if let Some(tiff) = block.get(4 + skip..).filter(|t| t.len() >= 8) {
                metadata = metadata.with_exif(tiff.to_vec());
            }
        }
    }
    metadata.xmp = xmp_item.and_then(|id| item_bytes(data, idat, &locs, id, 16 << 20));
    metadata.icc = icc;
    if let Some(t) = transform {
        metadata.orientation = t;
    }
    Ok(Info { width, height, transform, metadata })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut v = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        v.extend_from_slice(kind);
        v.extend_from_slice(body);
        v
    }

    fn full(kind: &[u8; 4], version: u8, flags: u32, body: &[u8]) -> Vec<u8> {
        let mut b = ((version as u32) << 24 | flags).to_be_bytes().to_vec();
        b.extend_from_slice(body);
        bx(kind, &b)
    }

    /// A HEIF file whose main item 1 is 4032 × 3024, turned a quarter anticlockwise and mirrored,
    /// with a P3 profile, an EXIF item (2) and an XMP item (3) stored in the file.
    fn sample() -> Vec<u8> {
        sample_sized(4032, 3024)
    }

    /// The sample at another size.
    pub(crate) fn sample_sized(width: u32, height: u32) -> Vec<u8> {
        let exif = crate::metadata::exif::only_orientation(Orientation::Rotate90);
        let mut exif_item = 6u32.to_be_bytes().to_vec();
        exif_item.extend_from_slice(b"Exif\0\0");
        exif_item.extend_from_slice(&exif);
        let xmp = b"<x:xmpmeta xmlns:x='adobe:ns:meta/'/>".to_vec();
        let mut infe = Vec::new();
        for (id, kind, extra) in [(1u16, b"hvc1", &b""[..]), (2, b"Exif", b""), (3, b"mime", b"application/rdf+xml\0")] {
            let mut b = id.to_be_bytes().to_vec();
            b.extend_from_slice(&0u16.to_be_bytes());
            b.extend_from_slice(kind);
            b.push(0);
            b.extend_from_slice(extra);
            infe.extend(full(b"infe", 2, 0, &b));
        }
        let mut iinf = 3u16.to_be_bytes().to_vec();
        iinf.extend(infe);
        let mut ipco = Vec::new();
        let mut ispe = width.to_be_bytes().to_vec();
        ispe.extend_from_slice(&height.to_be_bytes());
        ipco.extend(full(b"ispe", 0, 0, &ispe));
        ipco.extend(bx(b"irot", &[1]));
        ipco.extend(bx(b"imir", &[0]));
        let mut colr = b"prof".to_vec();
        colr.extend_from_slice(b"ICCDATA");
        ipco.extend(bx(b"colr", &colr));
        let ipma = full(b"ipma", 0, 0, &[0, 0, 0, 1, 0, 1, 4, 0x81, 2, 3, 0x84]);
        let mut iprp = bx(b"ipco", &ipco);
        iprp.extend(ipma);
        // The item data follows the meta box; iloc is filled in once its offset is known.
        let iloc = |data_at: u32| {
            let mut b = vec![0x44, 0x00];
            b.extend_from_slice(&2u16.to_be_bytes());
            for (id, off, len) in [(2u16, data_at, exif_item.len() as u32), (3, data_at + exif_item.len() as u32, xmp.len() as u32)] {
                b.extend_from_slice(&id.to_be_bytes());
                b.extend_from_slice(&0u16.to_be_bytes());
                b.extend_from_slice(&1u16.to_be_bytes());
                b.extend_from_slice(&off.to_be_bytes());
                b.extend_from_slice(&len.to_be_bytes());
            }
            full(b"iloc", 0, 0, &b)
        };
        let build = |data_at: u32| {
            let mut meta = vec![0, 0, 0, 0];
            meta.extend(full(b"pitm", 0, 0, &1u16.to_be_bytes()));
            meta.extend(full(b"iinf", 0, 0, &iinf));
            meta.extend(iloc(data_at));
            meta.extend(bx(b"iprp", &iprp));
            let mut file = bx(b"ftyp", b"heic\0\0\0\0mif1heic");
            file.extend(bx(b"meta", &meta));
            file
        };
        let at = build(0).len() as u32 + 8;
        let mut file = build(at);
        let mut mdat = exif_item.clone();
        mdat.extend_from_slice(&xmp);
        file.extend(bx(b"mdat", &mdat));
        file
    }

    #[test]
    fn reads_the_main_pictures_size_turn_and_metadata() {
        let file = sample();
        assert_eq!(crate::formats::detect::detect(&file), Some(crate::formats::detect::ImageFormat::Heif));
        let i = info(&file).unwrap();
        assert_eq!((i.width, i.height), (4032, 3024));
        // A quarter turn anticlockwise, then mirrored left to right: the transverse orientation.
        assert_eq!(i.transform, Some(Orientation::Transverse));
        assert_eq!(i.metadata.orientation, Orientation::Transverse);
        assert_eq!(i.metadata.icc.as_deref(), Some(&b"ICCDATA"[..]));
        assert_eq!(i.metadata.exif.as_deref().map(crate::metadata::exif::orientation), Some(Some(Orientation::Rotate90)));
        assert!(i.metadata.xmp.as_deref().is_some_and(|x| x.starts_with(b"<x:xmpmeta")));
        // Every cut of the file fails cleanly or reads less.
        for n in 0..file.len() {
            let _ = info(&file[..n]);
        }
    }
}
