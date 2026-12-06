//! TrueType subsets: `glyf` with composite closure (or, for a variable font, every glyph
//! instanced at the given coordinates, the default when none, and composites flattened), `loca`,
//! `hmtx`, `hhea`, `maxp`, `head`, `cmap`, `post` rebuilt, `cvt `, `fpgm`, `prep`, `OS/2` and
//! `name` copied, layout and variation tables dropped; table checksums and the head adjustment
//! recomputed.

use super::{CmapChoice, Numbering, Plan};
use crate::error::{Error, Result};
use crate::font::{Font, Outlines, tag};
use crate::glyf::{Glyf, PhantomMetrics};
use crate::parse::{Tag, i16_at, u16_at};
use crate::sfnt;
use std::collections::BTreeSet;

/// The glyphs plus every component they use, recursively.
pub fn closure(font: &Font, glyphs: impl IntoIterator<Item = u16>) -> Result<BTreeSet<u16>> {
    let Outlines::Glyf(g) = font.outlines() else { return Err(Error::Unsupported("not a TrueType font")) };
    let mut set: BTreeSet<u16> = glyphs.into_iter().filter(|&x| x < font.num_glyphs()).collect();
    set.insert(0);
    let mut todo: Vec<u16> = set.iter().copied().collect();
    while let Some(x) = todo.pop() {
        for c in g.components(x)? {
            if c < font.num_glyphs() && set.insert(c) {
                todo.push(c);
            }
        }
    }
    Ok(set)
}

/// A TrueType font with only `glyphs` (and their components), at `coords` for a variable font.
pub fn subset(font: &Font, glyphs: &[u16], coords: &[i16], numbering: Numbering, cmap: &CmapChoice) -> Result<Vec<u8>> {
    let Outlines::Glyf(glyf) = font.outlines() else { return Err(Error::Unsupported("not a TrueType font")) };
    // A variable font is always instanced (at the default too): its composites are drawn in whole
    // units, which a static font's aren't, so a copied composite could draw differently.
    let instancing = font.gvar().is_some();
    // Instanced glyphs are flattened, so components aren't needed.
    let set: BTreeSet<u16> = if instancing {
        glyphs.iter().copied().filter(|&g| g < font.num_glyphs()).chain([0]).collect()
    } else {
        closure(font, glyphs.iter().copied())?
    };
    let plan = Plan::new(set, numbering);
    let count = plan.count();

    // glyf and loca.
    let mut new_glyf: Vec<u8> = Vec::new();
    let mut offsets: Vec<u32> = Vec::with_capacity(count as usize + 1);
    let mut advances: Vec<(u16, i16)> = vec![(0, 0); count as usize];
    let mut next = 0u16;
    for (new, old) in plan.pairs() {
        while next < new {
            offsets.push(new_glyf.len() as u32);
            next += 1;
        }
        offsets.push(new_glyf.len() as u32);
        next += 1;
        let (data, x_min) = if instancing { instanced_glyph(font, glyf, old, coords)? } else { (remapped_glyph(glyf, old, &plan)?, glyph_x_min(glyf, old)?) };
        new_glyf.extend_from_slice(&data);
        while !new_glyf.len().is_multiple_of(4) {
            new_glyf.push(0);
        }
        let adv = font.advance(old, coords)?.round().clamp(0.0, 65535.0) as u16;
        let lsb = if instancing { x_min } else { font.side_bearing(old) };
        advances[new as usize] = (adv, lsb);
    }
    offsets.push(new_glyf.len() as u32);
    let long_loca = new_glyf.len() > 0x1FFFE;
    let mut loca = Vec::with_capacity(offsets.len() * 4);
    for o in &offsets {
        if long_loca {
            loca.extend_from_slice(&o.to_be_bytes());
        } else {
            loca.extend_from_slice(&((o / 2) as u16).to_be_bytes());
        }
    }

    // hmtx with trailing equal advances folded.
    let mut num_long = advances.len();
    while num_long > 1 && advances[num_long - 1].0 == advances[num_long - 2].0 {
        num_long -= 1;
    }
    let mut hmtx = Vec::with_capacity(num_long * 4 + (advances.len() - num_long) * 2);
    for (i, (a, l)) in advances.iter().enumerate() {
        if i < num_long {
            hmtx.extend_from_slice(&a.to_be_bytes());
        }
        hmtx.extend_from_slice(&l.to_be_bytes());
    }

    let table = |t: Tag| font.table(t).ok_or(Error::Malformed("missing table"));
    let mut head = table(tag::HEAD)?.to_vec();
    if head.len() < 54 {
        return Err(Error::Truncated);
    }
    head[50..52].copy_from_slice(&(long_loca as i16).to_be_bytes());
    let mut hhea = table(tag::HHEA)?.to_vec();
    if hhea.len() < 36 {
        return Err(Error::Truncated);
    }
    hhea[34..36].copy_from_slice(&(num_long as u16).to_be_bytes());
    let max_adv = advances.iter().map(|a| a.0).max().unwrap_or(0);
    hhea[10..12].copy_from_slice(&max_adv.to_be_bytes());
    let mut maxp = table(tag::MAXP)?.to_vec();
    maxp[4..6].copy_from_slice(&count.to_be_bytes());
    if instancing && maxp.len() >= 32 {
        // Flattened composites: no component depth or elements, points and contours grow.
        maxp[6..10].copy_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF]);
        maxp[10..14].fill(0);
        maxp[28..32].fill(0);
    }
    if instancing {
        // The instance's metrics: MVAR deltas applied to hhea's line metrics.
        let m = font.metrics(coords);
        let os2_typo = font.os2.is_some_and(|o| o.use_typo_metrics());
        if !os2_typo {
            hhea[4..6].copy_from_slice(&(m.ascent.round() as i16).to_be_bytes());
            hhea[6..8].copy_from_slice(&(m.descent.round() as i16).to_be_bytes());
            hhea[8..10].copy_from_slice(&(m.line_gap.round() as i16).to_be_bytes());
        }
    }

    let cmap_table = match cmap {
        CmapChoice::Unicode => {
            let mut pairs: Vec<(u32, u16)> = Vec::new();
            if let Some(st) = font.cmap().unicode_subtable() {
                st.for_each(|c, g| {
                    if let Some(n) = plan.new_id(g) {
                        pairs.push((c, n));
                    }
                });
            }
            write_cmap_unicode(&pairs)
        }
        CmapChoice::Codes(codes) => {
            let pairs: Vec<(u8, u16)> = codes.iter().filter_map(|&(c, g)| Some((c, plan.new_id(g)?))).collect();
            write_cmap_symbolic(&pairs)
        }
    };
    let post = write_post(font, &plan)?;

    let mut tables: Vec<(Tag, Vec<u8>)> = vec![
        (tag::HEAD, head),
        (tag::HHEA, hhea),
        (tag::MAXP, maxp),
        (tag::HMTX, hmtx),
        (tag::LOCA, loca),
        (tag::GLYF, new_glyf),
        (tag::CMAP, cmap_table),
        (tag::POST, post),
    ];
    for t in [Tag(*b"cvt "), Tag(*b"fpgm"), Tag(*b"prep"), tag::OS2, tag::NAME] {
        if let Some(d) = font.table(t) {
            // Hinting programs refer to the default instance's outlines; an instance drops them.
            if instancing && matches!(&t.0, b"cvt " | b"fpgm" | b"prep") {
                continue;
            }
            tables.push((t, d.to_vec()));
        }
    }
    let refs: Vec<(Tag, &[u8])> = tables.iter().map(|(t, d)| (*t, d.as_slice())).collect();
    Ok(sfnt::write(sfnt::TRUETYPE, &refs))
}

fn glyph_x_min(glyf: &Glyf, g: u16) -> Result<i16> {
    Ok(glyf.header_box(g)?.map_or(0, |b| b[0]))
}

/// The glyph's data with component ids remapped to the subset's.
fn remapped_glyph(glyf: &Glyf, g: u16, plan: &Plan) -> Result<Vec<u8>> {
    let d = glyf.data(g)?;
    if d.len() < 10 || i16_at(d, 0)? >= 0 || plan.numbering == Numbering::Keep {
        return Ok(d.to_vec());
    }
    let mut out = d.to_vec();
    let mut at = 10usize;
    loop {
        let flags = u16_at(&out, at)?;
        let comp = u16_at(&out, at + 2)?;
        let n = plan.new_id(comp).ok_or(Error::Malformed("component outside the closure"))?;
        out[at + 2..at + 4].copy_from_slice(&n.to_be_bytes());
        at += 4 + if flags & 1 != 0 { 4 } else { 2 };
        at += if flags & 0x08 != 0 {
            2
        } else if flags & 0x40 != 0 {
            4
        } else if flags & 0x80 != 0 {
            8
        } else {
            0
        };
        if flags & 0x20 == 0 {
            break;
        }
        if at >= out.len() {
            return Err(Error::Truncated);
        }
    }
    Ok(out)
}

/// The glyph at `coords` as a simple glyph (composites flattened, coordinates rounded), without
/// instructions, and its xMin.
fn instanced_glyph(font: &Font, glyf: &Glyf, g: u16, coords: &[i16]) -> Result<(Vec<u8>, i16)> {
    let gvar = font.gvar();
    let metrics = |x: u16| -> PhantomMetrics {
        PhantomMetrics { advance: font.advance(x, &[]).unwrap_or(0.0), side_bearing: font.side_bearing(x) as f32, ..Default::default() }
    };
    let p = glyf.points(g, coords, gvar, &metrics)?;
    if p.points.is_empty() {
        return Ok((Vec::new(), 0));
    }
    let pts: Vec<(i32, i32)> = p.points.iter().map(|&(x, y)| (x.round() as i32, y.round() as i32)).collect();
    let x_min = pts.iter().map(|p| p.0).min().unwrap_or(0);
    let y_min = pts.iter().map(|p| p.1).min().unwrap_or(0);
    let x_max = pts.iter().map(|p| p.0).max().unwrap_or(0);
    let y_max = pts.iter().map(|p| p.1).max().unwrap_or(0);
    let mut out = Vec::new();
    let push = |out: &mut Vec<u8>, v: i32| out.extend_from_slice(&(v.clamp(-32768, 32767) as i16).to_be_bytes());
    push(&mut out, p.ends.len() as i32);
    for v in [x_min, y_min, x_max, y_max] {
        push(&mut out, v);
    }
    for &e in &p.ends {
        out.extend_from_slice(&(e as u16).to_be_bytes());
    }
    out.extend_from_slice(&0u16.to_be_bytes());
    let (mut px, mut py) = (0i32, 0i32);
    let (mut xs, mut ys) = (Vec::new(), Vec::new());
    for (i, &(x, y)) in pts.iter().enumerate() {
        let (dx, dy) = (x - px, y - py);
        px = x;
        py = y;
        let mut f = p.on_curve[i] as u8;
        if dx == 0 {
            f |= 0x10;
        } else if dx.abs() < 256 {
            f |= 0x02 | if dx > 0 { 0x10 } else { 0 };
            xs.push(dx.unsigned_abs() as u8);
        } else {
            push(&mut xs, dx);
        }
        if dy == 0 {
            f |= 0x20;
        } else if dy.abs() < 256 {
            f |= 0x04 | if dy > 0 { 0x20 } else { 0 };
            ys.push(dy.unsigned_abs() as u8);
        } else {
            push(&mut ys, dy);
        }
        out.push(f);
    }
    out.extend(xs);
    out.extend(ys);
    Ok((out, x_min.clamp(-32768, 32767) as i16))
}

/// A Unicode `cmap`: (3,1) format 4 for the BMP, and (3,10) format 12 when any character is past
/// it.
fn write_cmap_unicode(pairs: &[(u32, u16)]) -> Vec<u8> {
    let bmp: Vec<(u32, u16)> = pairs.iter().copied().filter(|p| p.0 <= 0xFFFF).collect();
    let full = pairs.iter().any(|p| p.0 > 0xFFFF);
    let f4 = format4(&bmp);
    let mut out = Vec::new();
    let n: u16 = if full { 2 } else { 1 };
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&n.to_be_bytes());
    let header = 4 + 8 * n as u32;
    out.extend_from_slice(&[0, 3, 0, 1]);
    out.extend_from_slice(&header.to_be_bytes());
    if full {
        out.extend_from_slice(&[0, 3, 0, 10]);
        out.extend_from_slice(&(header + f4.len() as u32).to_be_bytes());
    }
    out.extend(f4);
    if full {
        out.extend(format12(pairs));
    }
    out
}

/// A symbolic `cmap`: (1,0) format 0 by code and (3,0) format 4 at U+F000 + code.
fn write_cmap_symbolic(codes: &[(u8, u16)]) -> Vec<u8> {
    let mut f0 = vec![0u8; 262];
    f0[1] = 0; // format 0
    f0[2..4].copy_from_slice(&262u16.to_be_bytes());
    for &(c, g) in codes {
        f0[6 + c as usize] = g.min(255) as u8;
    }
    let pua: Vec<(u32, u16)> = codes.iter().map(|&(c, g)| (0xF000 + c as u32, g)).collect();
    let f4 = format4(&pua);
    let mut out = vec![0, 0, 0, 2, 0, 1, 0, 0];
    out.extend_from_slice(&20u32.to_be_bytes());
    out.extend_from_slice(&[0, 3, 0, 0]);
    out.extend_from_slice(&(20 + f0.len() as u32).to_be_bytes());
    out.extend(f0);
    out.extend(f4);
    out
}

/// Format 4 from sorted (code, glyph) pairs: one segment per run of consecutive codes with
/// consecutive glyphs (delta), others through the glyph array.
fn format4(pairs: &[(u32, u16)]) -> Vec<u8> {
    let mut pairs = pairs.to_vec();
    pairs.sort();
    pairs.dedup_by_key(|p| p.0);
    // Segments of consecutive codes.
    let mut segs: Vec<(u16, u16, Vec<u16>)> = Vec::new();
    for &(c, g) in &pairs {
        let c = c as u16;
        match segs.last_mut() {
            Some(s) if s.1 != 0xFFFF && s.1 + 1 == c => {
                s.1 = c;
                s.2.push(g);
            }
            _ => segs.push((c, c, vec![g])),
        }
    }
    segs.push((0xFFFF, 0xFFFF, vec![0]));
    let n = segs.len();
    let mut ends = Vec::new();
    let mut starts = Vec::new();
    let mut deltas = Vec::new();
    let mut ranges = Vec::new();
    let mut array: Vec<u16> = Vec::new();
    for (i, (s, e, gs)) in segs.iter().enumerate() {
        ends.push(*e);
        starts.push(*s);
        let linear = gs.windows(2).all(|w| w[1] == w[0].wrapping_add(1));
        if linear || *s == 0xFFFF {
            let first = if *s == 0xFFFF { 1 } else { gs[0] };
            deltas.push(first.wrapping_sub(*s));
            ranges.push(0u16);
        } else {
            deltas.push(0);
            // Offset from this range-offset word to the segment's first array entry.
            let words_to_end = (n - i) as u16;
            ranges.push((words_to_end + array.len() as u16) * 2);
            array.extend(gs);
        }
    }
    let seg2 = (n * 2) as u16;
    let sel = 15 - (n as u16).leading_zeros() as u16;
    let range = 2 * (1u16 << sel);
    let len = 16 + 8 * n + 2 * array.len();
    let mut out = Vec::with_capacity(len);
    for v in [4u16, len as u16, 0, seg2, range, sel, seg2 - range] {
        out.extend_from_slice(&v.to_be_bytes());
    }
    for v in ends {
        out.extend_from_slice(&v.to_be_bytes());
    }
    out.extend_from_slice(&0u16.to_be_bytes());
    for list in [starts, deltas, ranges, array] {
        for v in list {
            out.extend_from_slice(&v.to_be_bytes());
        }
    }
    out
}

fn format12(pairs: &[(u32, u16)]) -> Vec<u8> {
    let mut groups: Vec<(u32, u32, u32)> = Vec::new();
    let mut pairs = pairs.to_vec();
    pairs.sort();
    pairs.dedup_by_key(|p| p.0);
    for &(c, g) in &pairs {
        match groups.last_mut() {
            Some(gr) if gr.1 + 1 == c && gr.2 + (c - gr.0) == g as u32 => gr.1 = c,
            _ => groups.push((c, c, g as u32)),
        }
    }
    let len = 16 + 12 * groups.len() as u32;
    let mut out = vec![0, 12, 0, 0];
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(&0u32.to_be_bytes());
    out.extend_from_slice(&(groups.len() as u32).to_be_bytes());
    for (s, e, g) in groups {
        out.extend_from_slice(&s.to_be_bytes());
        out.extend_from_slice(&e.to_be_bytes());
        out.extend_from_slice(&g.to_be_bytes());
    }
    out
}

/// `post` version 2 with the kept glyphs' names when the font has names, else version 3.
fn write_post(font: &Font, plan: &Plan) -> Result<Vec<u8>> {
    let src = font.table(tag::POST).ok_or(Error::Malformed("missing post"))?;
    let mut out = src.get(..32).ok_or(Error::Truncated)?.to_vec();
    let names = font.post.as_ref().is_some_and(|p| p.has_names());
    if !names {
        out[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());
        return Ok(out);
    }
    out[0..4].copy_from_slice(&0x0002_0000u32.to_be_bytes());
    let count = plan.count();
    out.extend_from_slice(&count.to_be_bytes());
    let mut extra: Vec<String> = Vec::new();
    let mut indices = vec![0u16; count as usize];
    for (new, old) in plan.pairs() {
        let name = font.glyph_name(old).unwrap_or_default();
        indices[new as usize] = match crate::tables::post::MAC_GLYPH_NAMES.iter().position(|&m| m == name) {
            Some(i) => i as u16,
            None if name.is_empty() || name.len() > 63 => 0,
            None => {
                extra.push(name);
                (257 + extra.len()) as u16
            }
        };
    }
    for i in indices {
        out.extend_from_slice(&i.to_be_bytes());
    }
    for n in extra {
        out.push(n.len() as u8);
        out.extend_from_slice(n.as_bytes());
    }
    Ok(out)
}
