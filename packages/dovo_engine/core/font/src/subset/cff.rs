//! CFF subsets for FontFile3: charset, CharStrings, font DICT selection and Private DICTs
//! rebuilt for the kept glyphs (with `seac` components), subroutines either kept whole or
//! flattened into the charstrings, name-keyed or CID-keyed output. A CFF2 table becomes a
//! CID-keyed CFF instanced at the given coordinates (`blend` evaluated, widths from `hmtx`).

use super::{Numbering, Plan};
use crate::cff::charstring::bias;
use crate::cff::index::{Entry, encode_int, write_index};
use crate::cff::predefined::{STANDARD_ENCODING, STANDARD_STRINGS};
use crate::cff::{Cff, Private, op};
use crate::error::{Error, Result};
use std::collections::BTreeSet;

#[derive(Clone, Debug, Default)]
pub struct Options {
    pub numbering: Numbering,
    /// Inline every subroutine call (no subroutines in the result).
    pub flatten: bool,
    /// Write a name-keyed font as CID-keyed (Adobe-Identity-0, CID = original glyph id).
    pub cid: bool,
    /// The font's name in the result (PDF subsets use the `ABCDEF+` prefix).
    pub name: Option<String>,
}

const MAX_DEPTH: usize = 10;

/// Charstrings of the kept glyphs: flattened (subroutines inlined, `blend` evaluated) or as stored.
struct Flattener<'c, 'a> {
    cff: &'c Cff<'a>,
    private: &'c Private<'a>,
    coords: &'c [i16],
    out: Vec<u8>,
    /// Start in `out` and value of every operand on the stack.
    args: Vec<(usize, f64)>,
    stems: usize,
    vsindex: u16,
    seac: Option<(u8, u8)>,
    ended: bool,
}

fn push_number(out: &mut Vec<u8>, v: f64) {
    if v.fract() == 0.0 && (-32768.0..=32767.0).contains(&v) {
        let i = v as i32;
        if (-1131..=1131).contains(&i) {
            encode_int(i, out);
        } else {
            out.push(28);
            out.extend_from_slice(&(i as i16).to_be_bytes());
        }
    } else {
        out.push(255);
        out.extend_from_slice(&((v * 65536.0).round() as i32).to_be_bytes());
    }
}

impl Flattener<'_, '_> {
    fn run(&mut self, cs: &[u8], depth: usize) -> Result<()> {
        if depth > MAX_DEPTH {
            return Err(Error::Limit("subroutine depth"));
        }
        let mut i = 0usize;
        while i < cs.len() && !self.ended {
            let start = i;
            let b0 = cs[i];
            i += 1;
            let value = match b0 {
                32..=246 => Some(b0 as f64 - 139.0),
                247..=250 => {
                    let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                    i += 1;
                    Some((b0 as f64 - 247.0) * 256.0 + b1 + 108.0)
                }
                251..=254 => {
                    let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                    i += 1;
                    Some(-(b0 as f64 - 251.0) * 256.0 - b1 - 108.0)
                }
                28 => {
                    let b = cs.get(i..i + 2).ok_or(Error::Truncated)?;
                    i += 2;
                    Some(i16::from_be_bytes([b[0], b[1]]) as f64)
                }
                255 => {
                    let b = cs.get(i..i + 4).ok_or(Error::Truncated)?;
                    i += 4;
                    Some(i32::from_be_bytes([b[0], b[1], b[2], b[3]]) as f64 / 65536.0)
                }
                _ => None,
            };
            if let Some(v) = value {
                if self.args.len() >= 513 {
                    return Err(Error::Limit("charstring stack"));
                }
                self.args.push((self.out.len(), v));
                self.out.extend_from_slice(&cs[start..i]);
                continue;
            }
            match b0 {
                10 | 29 => {
                    let (at, n) = self.args.pop().ok_or(Error::Malformed("subroutine number"))?;
                    self.out.truncate(at);
                    let subrs = if b0 == 10 { &self.private.subrs } else { &self.cff.global_subrs };
                    let index = n as i32 + bias(subrs.len());
                    let body = u32::try_from(index).ok().and_then(|x| subrs.get(x)).ok_or(Error::Malformed("subroutine number"))?;
                    self.run(body, depth + 1)?;
                }
                11 => return Ok(()),
                14 => {
                    if self.args.len() >= 4 {
                        let n = self.args.len();
                        self.seac = Some((self.args[n - 2].1 as u8, self.args[n - 1].1 as u8));
                    }
                    self.out.push(14);
                    self.args.clear();
                    self.ended = true;
                }
                1 | 3 | 18 | 23 => {
                    self.stems += self.args.len() / 2;
                    self.args.clear();
                    self.out.push(b0);
                }
                19 | 20 => {
                    self.stems += self.args.len() / 2;
                    self.args.clear();
                    self.out.push(b0);
                    let n = self.stems.div_ceil(8);
                    self.out.extend_from_slice(cs.get(i..i + n).ok_or(Error::Truncated)?);
                    i += n;
                }
                15 if self.cff.cff2 => {
                    let (at, v) = self.args.pop().ok_or(Error::Malformed("vsindex"))?;
                    self.out.truncate(at);
                    self.vsindex = v as u16;
                }
                16 if self.cff.cff2 => self.blend()?,
                12 => {
                    let b1 = *cs.get(i).ok_or(Error::Truncated)?;
                    i += 1;
                    match b1 {
                        34..=37 | 0 => {
                            self.args.clear();
                            self.out.extend_from_slice(&[12, b1]);
                        }
                        // Arithmetic on the stack can compute subroutine numbers; such fonts
                        // keep their subroutines.
                        _ => return Err(Error::Unsupported("charstring arithmetic")),
                    }
                }
                4..=8 | 21 | 22 | 24..=27 | 30 | 31 => {
                    self.args.clear();
                    self.out.push(b0);
                }
                _ => return Err(Error::Malformed("charstring operator")),
            }
        }
        Ok(())
    }

    fn blend(&mut self) -> Result<()> {
        let (at_n, n) = self.args.pop().ok_or(Error::Malformed("blend"))?;
        let n = n.max(0.0) as usize;
        let store = self.cff.var_store.as_ref();
        let regions = store.and_then(|s| s.subtable_regions(self.vsindex)).unwrap_or_default();
        let scalars: Vec<f32> = regions.iter().map(|&r| store.map_or(0.0, |s| s.region_scalar(r as usize, self.coords) as f32)).collect();
        let k = scalars.len();
        let total = n * (k + 1);
        if total > self.args.len() {
            return Err(Error::Malformed("blend operands"));
        }
        let base = self.args.len() - total;
        let values: Vec<f64> = (0..n)
            .map(|v| {
                let mut x = self.args[base + v].1;
                for (r, &s) in scalars.iter().enumerate() {
                    x += self.args[base + n + v * k + r].1 * s as f64;
                }
                x
            })
            .collect();
        let start = if total == 0 { at_n } else { self.args[base].0 };
        self.out.truncate(start);
        self.args.truncate(base);
        for v in values {
            self.args.push((self.out.len(), v));
            push_number(&mut self.out, v);
        }
        Ok(())
    }
}

/// The base and accent codes of a `seac`.
type Seac = Option<(u8, u8)>;

/// The charstring of `glyph` flattened, and the `seac` codes it uses.
fn flatten(cff: &Cff, glyph: u16, coords: &[i16]) -> Result<(Vec<u8>, Seac)> {
    let cs = cff.char_strings.get(glyph as u32).ok_or(Error::NoGlyph)?;
    let private = cff.private_for(glyph);
    let mut f = Flattener { cff, private, coords, out: Vec::with_capacity(cs.len() * 2), args: Vec::new(), stems: 0, vsindex: private.vsindex, seac: None, ended: false };
    f.run(cs, 0)?;
    if !f.ended && !cff.cff2 {
        f.out.push(14);
    }
    Ok((f.out, f.seac))
}

/// The glyphs plus the base and accent glyphs of their accented `endchar`s.
pub fn closure(cff: &Cff, glyphs: impl IntoIterator<Item = u16>) -> Result<BTreeSet<u16>> {
    let mut set: BTreeSet<u16> = glyphs.into_iter().filter(|&g| g < cff.num_glyphs()).collect();
    set.insert(0);
    if cff.cff2 || cff.is_cid() {
        return Ok(set);
    }
    let mut todo: Vec<u16> = set.iter().copied().collect();
    while let Some(g) = todo.pop() {
        if let Ok((_, Some((b, a)))) = flatten(cff, g, &[]) {
            for code in [b, a] {
                let sid = STANDARD_ENCODING[code as usize];
                if let Some(x) = cff.glyph_by_name(STANDARD_STRINGS[sid as usize])
                    && set.insert(x) {
                        todo.push(x);
                    }
            }
        }
    }
    Ok(set)
}

/// Entries that refer to offsets or structures the writer rebuilds.
fn rebuilt(op: u16) -> bool {
    matches!(op, op::CHARSET | op::ENCODING | op::CHAR_STRINGS | op::PRIVATE | op::FD_ARRAY | op::FD_SELECT | op::VSTORE | 25 | op::SUBRS | op::VSINDEX)
}

fn write_entries(entries: &[Entry], out: &mut Vec<u8>) {
    for e in entries.iter().filter(|e| !rebuilt(e.op)) {
        for o in &e.operands {
            out.extend_from_slice(o.raw);
        }
        write_op(e.op, out);
    }
}

fn write_op(op: u16, out: &mut Vec<u8>) {
    if op >= 1200 {
        out.extend_from_slice(&[12, (op - 1200) as u8]);
    } else {
        out.push(op as u8);
    }
}

/// An offset operand in its fixed five-byte form, so layouts can be computed before offsets.
fn fixed(v: usize, out: &mut Vec<u8>) {
    out.push(29);
    out.extend_from_slice(&(v as i32).to_be_bytes());
}

/// A subset of `cff` with `glyphs`, at `coords` for CFF2. `widths` gives each original glyph's
/// advance for CFF2 (whose charstrings carry none).
pub fn subset(cff: &Cff, glyphs: &[u16], coords: &[i16], widths: &dyn Fn(u16) -> f32, options: &Options) -> Result<Vec<u8>> {
    let plan = Plan::new(closure(cff, glyphs.iter().copied())?, options.numbering);
    let flatten_all = options.flatten || cff.cff2;
    let cid = options.cid || cff.is_cid() || cff.cff2;
    let count = plan.count();

    // CharStrings, in the subset's order (empty glyphs between kept ones under `Keep`).
    let mut strings: Vec<Vec<u8>> = vec![vec![14]; count as usize];
    for (new, old) in plan.pairs() {
        strings[new as usize] = if flatten_all {
            let (mut cs, _) = flatten(cff, old, coords)?;
            if cff.cff2 {
                let mut w = Vec::new();
                push_number(&mut w, widths(old).round() as f64);
                w.extend(cs);
                w.push(14);
                cs = w;
            }
            cs
        } else {
            cff.char_strings.get(old as u32).ok_or(Error::NoGlyph)?.to_vec()
        };
    }

    // Font DICTs: the ones the kept glyphs use, renumbered.
    let source_fds: Vec<(&[Entry], &Private)> = if cff.fd_array.is_empty() {
        vec![(&[][..], &cff.private)]
    } else {
        cff.fd_array.iter().map(|f| (&f.entries[..], &f.private)).collect()
    };
    let fd_of = |g: u16| -> usize { if cff.fd_array.is_empty() { 0 } else { cff.fd_select.get(g as usize).copied().unwrap_or(0) as usize } };
    let used: BTreeSet<usize> = plan.glyphs.iter().map(|&g| fd_of(g)).collect();
    let fd_map: Vec<Option<usize>> = (0..source_fds.len()).map(|i| used.iter().position(|&u| u == i)).collect();

    // Strings: the original ones, plus "Adobe" and "Identity" for a converted ROS.
    let mut extra_strings: Vec<&[u8]> = Vec::new();
    let n_std = STANDARD_STRINGS.len() as u32;
    let mut ros: Option<(u32, u32)> = None;
    if cid && crate::cff::index::find(&cff.top, op::ROS).is_none() {
        let base = n_std + cff.strings.len();
        extra_strings.push(b"Adobe");
        extra_strings.push(b"Identity");
        ros = Some((base, base + 1));
    }

    let name = options.name.as_deref().map(str::as_bytes).unwrap_or(cff.name);
    let name = if name.is_empty() { &b"Subset"[..] } else { name };

    // Layout, in order: header, Name, Top DICT, String, Global Subr INDEXes, charset, encoding,
    // FDSelect, CharStrings, FDArray, then each Private DICT with its local subroutines.
    let mut header = vec![1, 0, 4, 4];
    let mut name_index = Vec::new();
    write_index(&[name], false, &mut name_index);
    let mut string_index = Vec::new();
    let mut all_strings: Vec<&[u8]> = (0..cff.strings.len()).filter_map(|i| cff.strings.get(i)).collect();
    all_strings.extend(extra_strings);
    write_index(&all_strings, false, &mut string_index);
    let mut gsubr_index = Vec::new();
    if flatten_all {
        write_index(&[], false, &mut gsubr_index);
    } else {
        let objs: Vec<&[u8]> = (0..cff.global_subrs.len()).filter_map(|i| cff.global_subrs.get(i)).collect();
        write_index(&objs, false, &mut gsubr_index);
    }
    // charset: SID (name-keyed) or CID per glyph from 1. Under `Keep`, glyphs left out stay as
    // empty glyphs with their own SID, or CID = glyph id, so entries stay unique.
    let mut charset = vec![0u8];
    for g in 1..count {
        let old = match plan.numbering {
            Numbering::Keep => g,
            Numbering::Compact => plan.glyphs[g as usize],
        };
        let v = if cid {
            if cff.is_cid() && plan.new_id(old).is_some() { cff.cid(old).unwrap_or(old) } else { old }
        } else {
            cff.charset.get(old as usize).copied().unwrap_or(0)
        };
        charset.extend_from_slice(&v.to_be_bytes());
    }
    // Encoding (name-keyed): the kept glyphs' codes.
    let mut encoding = Vec::new();
    if !cid {
        let mut codes: Vec<(u8, u16)> = Vec::new();
        if let Some(enc) = &cff.encoding {
            for (code, &g) in enc.iter().enumerate() {
                if g != 0
                    && let Some(n) = plan.new_id(g) {
                        codes.push((code as u8, n));
                    }
            }
        }
        // Format 0 gives glyphs 1 to n a code each, in order: glyphs without one in between take
        // codes no kept glyph uses (the document never shows them).
        let max = codes.iter().map(|c| c.1).max().unwrap_or(0);
        let mut by_glyph = vec![None; max as usize + 1];
        for &(c, g) in &codes {
            by_glyph[g as usize].get_or_insert(c);
        }
        let used_codes: BTreeSet<u8> = codes.iter().map(|c| c.0).collect();
        let mut free = (0..=255u8).filter(|c| !used_codes.contains(c));
        encoding.push(0);
        encoding.push(max.min(255) as u8);
        for g in 1..=max.min(255) {
            let c = by_glyph[g as usize].or_else(|| free.next()).unwrap_or(0);
            encoding.push(c);
        }
    }
    // FDSelect (CID-keyed): format 3 ranges.
    let mut fd_select = Vec::new();
    if cid {
        let mut ranges: Vec<(u16, u8)> = Vec::new();
        for g in 0..count {
            let old = match plan.numbering {
                Numbering::Keep => g,
                Numbering::Compact => plan.glyphs[g as usize],
            };
            let fd = if plan.new_id(old).is_some() { fd_map[fd_of(old)].unwrap_or(0) } else { 0 } as u8;
            if ranges.last().is_none_or(|r| r.1 != fd) {
                ranges.push((g, fd));
            }
        }
        fd_select.push(3);
        fd_select.extend_from_slice(&(ranges.len() as u16).to_be_bytes());
        for (g, fd) in &ranges {
            fd_select.extend_from_slice(&g.to_be_bytes());
            fd_select.push(*fd);
        }
        fd_select.extend_from_slice(&count.to_be_bytes());
    }
    let mut cs_index = Vec::new();
    let refs: Vec<&[u8]> = strings.iter().map(Vec::as_slice).collect();
    write_index(&refs, false, &mut cs_index);

    // Private DICTs and their subroutines, per kept font DICT.
    let kept_fds: Vec<usize> = used.iter().copied().collect();
    let privates: Vec<(Vec<u8>, Vec<u8>)> = kept_fds
        .iter()
        .map(|&i| {
            let p = source_fds[i].1;
            let mut subrs = Vec::new();
            if !flatten_all && !p.subrs.is_empty() {
                let objs: Vec<&[u8]> = (0..p.subrs.len()).filter_map(|k| p.subrs.get(k)).collect();
                write_index(&objs, false, &mut subrs);
            }
            let mut dict = Vec::new();
            write_entries(&p.entries, &mut dict);
            if !subrs.is_empty() {
                // Subrs follow the Private DICT directly: offset = the DICT's own size.
                let len = dict.len() + 6;
                fixed(len, &mut dict);
                write_op(op::SUBRS, &mut dict);
            }
            (dict, subrs)
        })
        .collect();

    // Top DICT and FDArray sizes don't depend on offset values (fixed-size operands).
    let top_dict = |offs: &Offsets| -> Vec<u8> {
        let mut d = Vec::new();
        if let Some((adobe, identity)) = ros {
            for v in [adobe as i32, identity as i32, 0] {
                encode_int(v, &mut d);
            }
            write_op(op::ROS, &mut d);
        }
        write_entries(&cff.top, &mut d);
        if cid {
            encode_int(count as i32, &mut d);
            write_op(1234, &mut d); // CIDCount
        }
        fixed(offs.charset, &mut d);
        write_op(op::CHARSET, &mut d);
        if !cid {
            fixed(offs.encoding, &mut d);
            write_op(op::ENCODING, &mut d);
        }
        fixed(offs.char_strings, &mut d);
        write_op(op::CHAR_STRINGS, &mut d);
        if cid {
            fixed(offs.fd_array, &mut d);
            write_op(op::FD_ARRAY, &mut d);
            fixed(offs.fd_select, &mut d);
            write_op(op::FD_SELECT, &mut d);
        } else {
            fixed(privates[0].0.len(), &mut d);
            fixed(offs.privates[0], &mut d);
            write_op(op::PRIVATE, &mut d);
        }
        d
    };
    let fd_array = |offs: &Offsets| -> Vec<u8> {
        let dicts: Vec<Vec<u8>> = kept_fds
            .iter()
            .enumerate()
            .map(|(k, &i)| {
                let mut d = Vec::new();
                write_entries(source_fds[i].0, &mut d);
                fixed(privates[k].0.len(), &mut d);
                fixed(offs.privates[k], &mut d);
                write_op(op::PRIVATE, &mut d);
                d
            })
            .collect();
        let refs: Vec<&[u8]> = dicts.iter().map(Vec::as_slice).collect();
        let mut out = Vec::new();
        write_index(&refs, false, &mut out);
        out
    };
    let mut offs = Offsets { privates: vec![0; privates.len()], ..Default::default() };
    let wrap = |d: Vec<u8>| -> Vec<u8> {
        let mut out = Vec::new();
        write_index(&[&d], false, &mut out);
        out
    };
    for _ in 0..2 {
        let mut at = header.len() + name_index.len() + wrap(top_dict(&offs)).len() + string_index.len() + gsubr_index.len();
        offs.charset = at;
        at += charset.len();
        offs.encoding = at;
        at += encoding.len();
        offs.fd_select = at;
        at += fd_select.len();
        offs.char_strings = at;
        at += cs_index.len();
        offs.fd_array = at;
        if cid {
            at += fd_array(&offs).len();
        }
        for (k, (dict, subrs)) in privates.iter().enumerate() {
            offs.privates[k] = at;
            at += dict.len() + subrs.len();
        }
    }
    let mut out = Vec::new();
    out.append(&mut header);
    out.extend(name_index);
    out.extend(wrap(top_dict(&offs)));
    out.extend(string_index);
    out.extend(gsubr_index);
    out.extend(charset);
    out.extend(encoding);
    out.extend(fd_select);
    out.extend(cs_index);
    if cid {
        out.extend(fd_array(&offs));
    }
    for (dict, subrs) in privates {
        out.extend(dict);
        out.extend(subrs);
    }
    Ok(out)
}

#[derive(Default)]
struct Offsets {
    charset: usize,
    encoding: usize,
    fd_select: usize,
    char_strings: usize,
    fd_array: usize,
    privates: Vec<usize>,
}
