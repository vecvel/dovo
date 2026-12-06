//! WOFF 2.0 (W3C Recommendation): one Brotli stream holding every table, the table directory with
//! its known-tag codes, collections, and the reverse of the `glyf`/`loca` and `hmtx` transforms.
//! The result is an sfnt whose glyphs and metrics equal the original's (byte layout of `glyf`
//! may differ, as the format allows).

use crate::container::MAX_DECODED;
use crate::error::{Error, Result};
use crate::parse::{Reader, Tag, i16_at, slice, u16_at};
use crate::sfnt::{self, checksum};
use dovo_base::compress::brotli;

/// Tags by their directory code (0 to 62); 63 means the tag follows.
const KNOWN_TAGS: [&[u8; 4]; 63] = [
    b"cmap", b"head", b"hhea", b"hmtx", b"maxp", b"name", b"OS/2", b"post", b"cvt ", b"fpgm", b"glyf",
    b"loca", b"prep", b"CFF ", b"VORG", b"EBDT", b"EBLC", b"gasp", b"hdmx", b"kern", b"LTSH", b"PCLT",
    b"VDMX", b"vhea", b"vmtx", b"BASE", b"GDEF", b"GPOS", b"GSUB", b"EBSC", b"JSTF", b"MATH", b"CBDT",
    b"CBLC", b"COLR", b"CPAL", b"SVG ", b"sbix", b"acnt", b"avar", b"bdat", b"bloc", b"bsln", b"cvar",
    b"fdsc", b"feat", b"fmtx", b"fvar", b"gvar", b"hsty", b"just", b"lcar", b"mort", b"morx", b"opbd",
    b"prop", b"trak", b"Zapf", b"Silf", b"Glat", b"Gloc", b"Feat", b"Sill",
];

const GLYF: Tag = Tag(*b"glyf");
const LOCA: Tag = Tag(*b"loca");
const HMTX: Tag = Tag(*b"hmtx");
const HEAD: Tag = Tag(*b"head");
const HHEA: Tag = Tag(*b"hhea");
const MAXP: Tag = Tag(*b"maxp");

struct Entry {
    tag: Tag,
    transform: u8,
    orig_len: usize,
    /// Bytes in the decompressed stream (the transformed length when transformed).
    stream_len: usize,
}

impl Entry {
    fn transformed(&self) -> bool {
        if self.tag == GLYF || self.tag == LOCA { self.transform != 3 } else { self.transform != 0 }
    }
}

fn base128(r: &mut Reader) -> Result<u32> {
    let mut v = 0u32;
    for i in 0..5 {
        let b = r.u8()?;
        if i == 0 && b == 0x80 {
            return Err(Error::Malformed("UIntBase128 leading zero"));
        }
        if v & 0xFE00_0000 != 0 {
            return Err(Error::Malformed("UIntBase128 overflow"));
        }
        v = (v << 7) | (b & 0x7F) as u32;
        if b & 0x80 == 0 {
            return Ok(v);
        }
    }
    Err(Error::Malformed("UIntBase128 too long"))
}

fn u255(r: &mut Reader) -> Result<u16> {
    let code = r.u8()?;
    Ok(match code {
        253 => r.u16()?,
        254 => r.u8()? as u16 + 253 * 2,
        255 => r.u8()? as u16 + 253,
        _ => code as u16,
    })
}

pub fn decode(data: &[u8]) -> Result<Vec<u8>> {
    let mut r = Reader::new(data);
    if r.tag()? != Tag(*b"wOF2") {
        return Err(Error::Malformed("WOFF2 signature"));
    }
    let flavor = r.u32()?;
    let length = r.u32()? as usize;
    let num_tables = r.u16()? as usize;
    r.skip(2)?;
    let total_sfnt = r.u32()? as usize;
    let compressed = r.u32()? as usize;
    r.skip(4 + 12 + 8)?; // version, metadata, private data
    if length > data.len() || num_tables == 0 || total_sfnt > MAX_DECODED {
        return Err(Error::Malformed("WOFF2 header"));
    }
    let mut entries = Vec::with_capacity(num_tables.min(512));
    let mut stream_total = 0usize;
    for _ in 0..num_tables {
        let flags = r.u8()?;
        let tag = if flags & 0x3F == 63 { r.tag()? } else { Tag(*KNOWN_TAGS[(flags & 0x3F) as usize]) };
        let transform = flags >> 6;
        let orig_len = base128(&mut r)? as usize;
        let mut e = Entry { tag, transform, orig_len, stream_len: orig_len };
        if e.transformed() {
            if tag != GLYF && tag != LOCA && tag != HMTX {
                return Err(Error::Malformed("WOFF2 transform of an unknown table"));
            }
            e.stream_len = base128(&mut r)? as usize;
            if tag == LOCA && e.stream_len != 0 {
                return Err(Error::Malformed("WOFF2 loca transform length"));
            }
        }
        stream_total = stream_total.checked_add(e.stream_len).ok_or(Error::Limit("WOFF2 size"))?;
        if stream_total > MAX_DECODED || e.orig_len > MAX_DECODED {
            return Err(Error::Limit("WOFF2 size"));
        }
        entries.push(e);
    }
    // Collection directory: which tables each font uses.
    let mut fonts: Vec<(u32, Vec<usize>)> = Vec::new();
    if flavor == sfnt::COLLECTION {
        r.skip(4)?;
        let n = u255(&mut r)? as usize;
        if n == 0 {
            return Err(Error::Malformed("WOFF2 collection"));
        }
        for _ in 0..n {
            let count = u255(&mut r)? as usize;
            let f = r.u32()?;
            let mut idx = Vec::with_capacity(count);
            for _ in 0..count {
                let i = u255(&mut r)? as usize;
                if i >= entries.len() {
                    return Err(Error::Malformed("WOFF2 collection table index"));
                }
                idx.push(i);
            }
            fonts.push((f, idx));
        }
    } else {
        fonts.push((flavor, (0..entries.len()).collect()));
    }
    let packed = slice(data, r.pos(), compressed)?;
    let stream = brotli::decompress(packed, stream_total).map_err(|_| Error::Malformed("WOFF2 Brotli stream"))?;
    if stream.len() != stream_total {
        return Err(Error::Malformed("WOFF2 stream length"));
    }
    // Each table's bytes in the stream.
    let mut at = 0usize;
    let mut raw: Vec<&[u8]> = Vec::with_capacity(entries.len());
    for e in &entries {
        raw.push(&stream[at..at + e.stream_len]);
        at += e.stream_len;
    }

    // Rebuilt tables, by entry index.
    let mut tables: Vec<Option<Vec<u8>>> = vec![None; entries.len()];
    for (_, idx) in &fonts {
        let find = |t: Tag| idx.iter().copied().find(|&i| entries[i].tag == t);
        let (glyf_i, loca_i) = (find(GLYF), find(LOCA));
        if let (Some(g), Some(l)) = (glyf_i, loca_i) {
            if entries[g].transformed() != entries[l].transformed() {
                return Err(Error::Malformed("WOFF2 glyf and loca transforms differ"));
            }
            if entries[g].transformed() && tables[g].is_none() {
                let (glyf, loca) = untransform_glyf(raw[g])?;
                if loca.len() != entries[l].orig_len {
                    return Err(Error::Malformed("WOFF2 loca length"));
                }
                tables[g] = Some(glyf);
                tables[l] = Some(loca);
            }
        }
        if let Some(h) = find(HMTX)
            && entries[h].transformed() && tables[h].is_none() {
                let glyf = glyf_i.and_then(|g| tables[g].as_deref()).ok_or(Error::Malformed("WOFF2 hmtx without glyf"))?;
                let loca = loca_i.and_then(|l| tables[l].as_deref()).ok_or(Error::Malformed("WOFF2 hmtx without loca"))?;
                let head = find(HEAD).map(|i| raw[i]).ok_or(Error::Malformed("WOFF2 without head"))?;
                let hhea = find(HHEA).map(|i| raw[i]).ok_or(Error::Malformed("WOFF2 without hhea"))?;
                let maxp = find(MAXP).map(|i| raw[i]).ok_or(Error::Malformed("WOFF2 without maxp"))?;
                tables[h] = Some(untransform_hmtx(raw[h], glyf, loca, head, hhea, maxp)?);
            }
    }
    for (i, e) in entries.iter().enumerate() {
        if tables[i].is_none() {
            if e.transformed() {
                return Err(Error::Malformed("WOFF2 transformed table without its font"));
            }
            tables[i] = Some(raw[i].to_vec());
        }
    }
    let tables: Vec<Vec<u8>> = tables.into_iter().map(|t| t.unwrap_or_default()).collect();
    if fonts.len() == 1 && flavor != sfnt::COLLECTION {
        let refs: Vec<(Tag, &[u8])> = entries.iter().zip(&tables).map(|(e, t)| (e.tag, t.as_slice())).collect();
        return Ok(sfnt::write(flavor, &refs));
    }
    Ok(write_collection(&fonts, &entries, &tables))
}

/// A collection: header, one directory per font, then every table once (shared by the fonts that
/// list it). `head.checkSumAdjustment` is left as decoded: it can't hold for shared tables.
fn write_collection(fonts: &[(u32, Vec<usize>)], entries: &[Entry], tables: &[Vec<u8>]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(b"ttcf");
    out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
    out.extend_from_slice(&(fonts.len() as u32).to_be_bytes());
    let dirs_at = 12 + 4 * fonts.len();
    let mut dir_offsets = Vec::new();
    let mut pos = dirs_at;
    for (_, idx) in fonts {
        dir_offsets.push(pos);
        pos += 12 + 16 * idx.len();
    }
    let mut table_at = vec![0usize; tables.len()];
    let mut p = pos;
    for (i, t) in tables.iter().enumerate() {
        table_at[i] = p;
        p += (t.len() + 3) & !3;
    }
    for d in &dir_offsets {
        out.extend_from_slice(&(*d as u32).to_be_bytes());
    }
    for (flavor, idx) in fonts {
        let mut list: Vec<usize> = idx.clone();
        list.sort_by_key(|&i| entries[i].tag);
        let n = list.len() as u16;
        out.extend_from_slice(&flavor.to_be_bytes());
        out.extend_from_slice(&n.to_be_bytes());
        let sel = if n == 0 { 0 } else { 15 - n.leading_zeros() as u16 };
        let range = (1u16 << sel) * 16;
        out.extend_from_slice(&range.to_be_bytes());
        out.extend_from_slice(&sel.to_be_bytes());
        out.extend_from_slice(&(n * 16 - range.min(n * 16)).to_be_bytes());
        for i in list {
            out.extend_from_slice(&entries[i].tag.0);
            out.extend_from_slice(&checksum(&tables[i]).to_be_bytes());
            out.extend_from_slice(&(table_at[i] as u32).to_be_bytes());
            out.extend_from_slice(&(tables[i].len() as u32).to_be_bytes());
        }
    }
    for t in tables {
        out.extend_from_slice(t);
        while out.len() % 4 != 0 {
            out.push(0);
        }
    }
    out
}

/// One coordinate pair of the triplet encoding: (dx, dy, on-curve) from a flag and its bytes.
fn triplet(flag: u8, r: &mut Reader) -> Result<(i32, i32, bool)> {
    let on_curve = flag & 0x80 == 0;
    let f = (flag & 0x7F) as i32;
    let sign = |bit: i32, v: i32| if bit & 1 != 0 { v } else { -v };
    let (dx, dy) = if f < 10 {
        let b0 = r.u8()? as i32;
        (0, sign(f, ((f & 14) << 7) + b0))
    } else if f < 20 {
        let b0 = r.u8()? as i32;
        (sign(f, (((f - 10) & 14) << 7) + b0), 0)
    } else if f < 84 {
        let b0 = f - 20;
        let b1 = r.u8()? as i32;
        (sign(f, 1 + (b0 & 0x30) + (b1 >> 4)), sign(f >> 1, 1 + ((b0 & 0x0C) << 2) + (b1 & 0x0F)))
    } else if f < 120 {
        let b0 = f - 84;
        let (x, y) = (r.u8()? as i32, r.u8()? as i32);
        (sign(f, 1 + ((b0 / 12) << 8) + x), sign(f >> 1, 1 + (((b0 % 12) >> 2) << 8) + y))
    } else if f < 124 {
        let (b1, b2, b3) = (r.u8()? as i32, r.u8()? as i32, r.u8()? as i32);
        (sign(f, (b1 << 4) + (b2 >> 4)), sign(f >> 1, ((b2 & 0x0F) << 8) + b3))
    } else {
        let (b1, b2, b3, b4) = (r.u8()? as i32, r.u8()? as i32, r.u8()? as i32, r.u8()? as i32);
        (sign(f, (b1 << 8) + b2), sign(f >> 1, (b3 << 8) + b4))
    };
    Ok((dx, dy, on_curve))
}

fn push16(out: &mut Vec<u8>, v: i32) {
    out.extend_from_slice(&(v as i16).to_be_bytes());
}

/// The transformed `glyf` back to `glyf` and `loca`.
fn untransform_glyf(data: &[u8]) -> Result<(Vec<u8>, Vec<u8>)> {
    let mut h = Reader::new(data);
    h.skip(2)?;
    let options = h.u16()?;
    let num_glyphs = h.u16()? as usize;
    let index_format = h.u16()?;
    let mut sizes = [0usize; 7];
    for s in sizes.iter_mut() {
        *s = h.u32()? as usize;
    }
    let mut at = h.pos();
    let mut stream = |len: usize| -> Result<Reader> {
        let s = slice(data, at, len)?;
        at += len;
        Ok(Reader::new(s))
    };
    let mut contours = stream(sizes[0])?;
    let mut n_points = stream(sizes[1])?;
    let mut flags = stream(sizes[2])?;
    let mut glyphs = stream(sizes[3])?;
    let mut composites = stream(sizes[4])?;
    let bbox_all = stream(sizes[5])?;
    let mut instructions = stream(sizes[6])?;
    let overlap = if options & 1 != 0 { Some(slice(data, at, num_glyphs.div_ceil(8))?) } else { None };
    let bitmap_len = 4 * num_glyphs.div_ceil(32);
    let bbox_bitmap = slice(bbox_all.data(), 0, bitmap_len)?;
    let mut bboxes = Reader::at(bbox_all.data(), bitmap_len)?;

    let mut glyf: Vec<u8> = Vec::new();
    let mut offsets = Vec::with_capacity(num_glyphs + 1);
    let mut xs: Vec<i32> = Vec::new();
    let mut ys: Vec<i32> = Vec::new();
    let mut on: Vec<bool> = Vec::new();
    for g in 0..num_glyphs {
        offsets.push(glyf.len());
        let nc = contours.i16()?;
        let has_bbox = bbox_bitmap[g >> 3] & (0x80 >> (g & 7)) != 0;
        if nc == 0 {
            if has_bbox {
                return Err(Error::Malformed("WOFF2 bbox on an empty glyph"));
            }
            continue;
        }
        if nc < 0 {
            // Composite: copy its component records, then instructions if any.
            if !has_bbox {
                return Err(Error::Malformed("WOFF2 composite without bbox"));
            }
            let start = composites.pos();
            let mut have_instructions = false;
            loop {
                let flags = composites.u16()?;
                composites.skip(2)?;
                composites.skip(if flags & 1 != 0 { 4 } else { 2 })?;
                composites.skip(if flags & 0x08 != 0 {
                    2
                } else if flags & 0x40 != 0 {
                    4
                } else if flags & 0x80 != 0 {
                    8
                } else {
                    0
                })?;
                have_instructions |= flags & 0x100 != 0;
                if flags & 0x20 == 0 {
                    break;
                }
            }
            let records = &composites.data()[start..composites.pos()];
            push16(&mut glyf, -1);
            glyf.extend_from_slice(bboxes.bytes(8)?);
            glyf.extend_from_slice(records);
            if have_instructions {
                let n = u255(&mut glyphs)? as usize;
                glyf.extend_from_slice(&(n as u16).to_be_bytes());
                glyf.extend_from_slice(instructions.bytes(n)?);
            }
        } else {
            let nc = nc as usize;
            let mut ends = Vec::with_capacity(nc);
            let mut total = 0usize;
            for _ in 0..nc {
                total += u255(&mut n_points)? as usize;
                if total > 65535 {
                    return Err(Error::Limit("WOFF2 glyph points"));
                }
                ends.push(total - 1);
            }
            xs.clear();
            ys.clear();
            on.clear();
            let (mut x, mut y) = (0i32, 0i32);
            for _ in 0..total {
                let f = flags.u8()?;
                let (dx, dy, o) = triplet(f, &mut glyphs)?;
                x += dx;
                y += dy;
                xs.push(x);
                ys.push(y);
                on.push(o);
            }
            let n_instr = u255(&mut glyphs)? as usize;
            let instr = instructions.bytes(n_instr)?;
            let bbox = if has_bbox {
                let b = bboxes.bytes(8)?;
                [i16_at(b, 0)? as i32, i16_at(b, 2)? as i32, i16_at(b, 4)? as i32, i16_at(b, 6)? as i32]
            } else if total == 0 {
                [0; 4]
            } else {
                [
                    *xs.iter().min().unwrap_or(&0),
                    *ys.iter().min().unwrap_or(&0),
                    *xs.iter().max().unwrap_or(&0),
                    *ys.iter().max().unwrap_or(&0),
                ]
            };
            push16(&mut glyf, nc as i32);
            for v in bbox {
                push16(&mut glyf, v);
            }
            for e in &ends {
                glyf.extend_from_slice(&(*e as u16).to_be_bytes());
            }
            glyf.extend_from_slice(&(n_instr as u16).to_be_bytes());
            glyf.extend_from_slice(instr);
            let overlaps = overlap.is_some_and(|b| b[g >> 3] & (0x80 >> (g & 7)) != 0);
            // Flags, then x and y deltas in their shortest forms.
            let (mut px, mut py) = (0i32, 0i32);
            let mut coords_x: Vec<u8> = Vec::new();
            let mut coords_y: Vec<u8> = Vec::new();
            for i in 0..total {
                let (dx, dy) = (xs[i] - px, ys[i] - py);
                px = xs[i];
                py = ys[i];
                let mut f: u8 = on[i] as u8;
                if i == 0 && overlaps {
                    f |= 0x40;
                }
                if dx == 0 {
                    f |= 0x10;
                } else if dx.abs() < 256 {
                    f |= 0x02 | if dx > 0 { 0x10 } else { 0 };
                    coords_x.push(dx.unsigned_abs() as u8);
                } else {
                    push16(&mut coords_x, dx);
                }
                if dy == 0 {
                    f |= 0x20;
                } else if dy.abs() < 256 {
                    f |= 0x04 | if dy > 0 { 0x20 } else { 0 };
                    coords_y.push(dy.unsigned_abs() as u8);
                } else {
                    push16(&mut coords_y, dy);
                }
                glyf.push(f);
            }
            glyf.extend_from_slice(&coords_x);
            glyf.extend_from_slice(&coords_y);
        }
        while !glyf.len().is_multiple_of(4) {
            glyf.push(0);
        }
        if glyf.len() > MAX_DECODED {
            return Err(Error::Limit("WOFF2 glyf size"));
        }
    }
    offsets.push(glyf.len());
    let mut loca = Vec::with_capacity(offsets.len() * 4);
    for o in offsets {
        if index_format == 0 {
            if o / 2 > 0xFFFF {
                return Err(Error::Malformed("WOFF2 glyf too large for short loca"));
            }
            loca.extend_from_slice(&((o / 2) as u16).to_be_bytes());
        } else {
            loca.extend_from_slice(&(o as u32).to_be_bytes());
        }
    }
    Ok((glyf, loca))
}

/// The transformed `hmtx` back: side bearings left out are the glyphs' xMin.
fn untransform_hmtx(data: &[u8], glyf: &[u8], loca: &[u8], head: &[u8], hhea: &[u8], maxp: &[u8]) -> Result<Vec<u8>> {
    let num_glyphs = u16_at(maxp, 4)? as usize;
    let num_long = u16_at(hhea, 34)? as usize;
    let long_loca = i16_at(head, 50)? != 0;
    if num_long == 0 || num_long > num_glyphs {
        return Err(Error::Malformed("WOFF2 numberOfHMetrics"));
    }
    let x_min = |g: usize| -> i16 {
        let (a, b) = if long_loca {
            (crate::parse::u32_at(loca, g * 4).unwrap_or(0) as usize, crate::parse::u32_at(loca, g * 4 + 4).unwrap_or(0) as usize)
        } else {
            (u16_at(loca, g * 2).unwrap_or(0) as usize * 2, u16_at(loca, g * 2 + 2).unwrap_or(0) as usize * 2)
        };
        if b > a { i16_at(glyf, a + 2).unwrap_or(0) } else { 0 }
    };
    let mut r = Reader::new(data);
    let flags = r.u8()?;
    let advances = r.bytes(num_long * 2)?;
    let lsbs = if flags & 1 == 0 { Some(r.bytes(num_long * 2)?) } else { None };
    let mono = if flags & 2 == 0 { Some(r.bytes((num_glyphs - num_long) * 2)?) } else { None };
    let mut out = Vec::with_capacity(num_long * 4 + (num_glyphs - num_long) * 2);
    for g in 0..num_long {
        out.extend_from_slice(&advances[g * 2..g * 2 + 2]);
        match lsbs {
            Some(l) => out.extend_from_slice(&l[g * 2..g * 2 + 2]),
            None => out.extend_from_slice(&x_min(g).to_be_bytes()),
        }
    }
    for g in num_long..num_glyphs {
        match mono {
            Some(m) => out.extend_from_slice(&m[(g - num_long) * 2..(g - num_long) * 2 + 2]),
            None => out.extend_from_slice(&x_min(g).to_be_bytes()),
        }
    }
    Ok(out)
}
