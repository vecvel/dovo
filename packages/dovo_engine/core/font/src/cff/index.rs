//! CFF INDEX and DICT structures.

use crate::error::{Error, Result};
use crate::parse::Reader;

/// An INDEX: `count` objects addressed by `count + 1` offsets into the data that follows them.
#[derive(Clone, Copy, Debug, Default)]
pub struct Index<'a> {
    offsets: &'a [u8],
    off_size: u8,
    objects: &'a [u8],
    count: u32,
}

impl<'a> Index<'a> {
    /// Reads an INDEX at the reader's position and moves past it. CFF2 counts are 32-bit.
    pub fn read(r: &mut Reader<'a>, cff2: bool) -> Result<Index<'a>> {
        let count = if cff2 { r.u32()? } else { r.u16()? as u32 };
        if count == 0 {
            return Ok(Index::default());
        }
        let off_size = r.u8()?;
        if !(1..=4).contains(&off_size) {
            return Err(Error::Malformed("INDEX offSize"));
        }
        let n = count as usize + 1;
        let offsets = r.bytes(n.checked_mul(off_size as usize).ok_or(Error::Limit("INDEX count"))?)?;
        let first = read_off(offsets, 0, off_size);
        let last = read_off(offsets, count as usize, off_size);
        if first != 1 || last < first {
            return Err(Error::Malformed("INDEX offsets"));
        }
        let objects = r.bytes(last - 1)?;
        Ok(Index { offsets, off_size, objects, count })
    }

    pub fn len(&self) -> u32 {
        self.count
    }

    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    /// Object `i`; an object whose offsets are out of order or outside the data reads as None.
    pub fn get(&self, i: u32) -> Option<&'a [u8]> {
        if i >= self.count {
            return None;
        }
        let a = read_off(self.offsets, i as usize, self.off_size).checked_sub(1)?;
        let b = read_off(self.offsets, i as usize + 1, self.off_size).checked_sub(1)?;
        self.objects.get(a..b)
    }
}

fn read_off(offsets: &[u8], i: usize, size: u8) -> usize {
    let s = size as usize;
    offsets[i * s..i * s + s].iter().fold(0usize, |v, &b| (v << 8) | b as usize)
}

/// One DICT operand: its value and its encoded bytes (kept so writers copy reals exactly).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Operand<'a> {
    pub value: f64,
    pub raw: &'a [u8],
}

/// One DICT entry: operator (escaped operators as 1200 + second byte) and its operands.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry<'a> {
    pub op: u16,
    pub operands: Vec<Operand<'a>>,
}

pub const MAX_DICT_OPERANDS: usize = 513;
const BLEND: u16 = 23;

/// Parses a DICT. In a CFF2 Private DICT, `blend` operands are replaced by their default values
/// (the blended entries are hints, which outlines don't use; subroutines never blend);
/// `regions(vsindex)` gives the region count a blend takes deltas for.
pub fn parse_dict<'a>(data: &'a [u8], regions: Option<&dyn Fn(u16) -> usize>) -> Result<Vec<Entry<'a>>> {
    let mut r = Reader::new(data);
    let mut entries = Vec::new();
    let mut operands: Vec<Operand> = Vec::new();
    let mut vsindex = 0u16;
    while !r.is_empty() {
        let start = r.pos();
        let b0 = r.u8()?;
        let value = match b0 {
            0..=21 => {
                let op = if b0 == 12 { 1200 + r.u8()? as u16 } else { b0 as u16 };
                entries.push(Entry { op, operands: std::mem::take(&mut operands) });
                continue;
            }
            22..=27 => {
                if b0 as u16 == BLEND {
                    // n blended values: n defaults followed by n·k deltas, then n.
                    let regions = regions.ok_or(Error::Malformed("blend outside a CFF2 Private DICT"))?;
                    let n = operands.pop().map_or(0, |o| o.value.max(0.0) as usize);
                    let total = n.checked_mul(regions(vsindex) + 1).ok_or(Error::Malformed("DICT blend"))?;
                    if total > operands.len() {
                        return Err(Error::Malformed("DICT blend"));
                    }
                    let first = operands.len() - total;
                    operands.truncate(first + n);
                    continue;
                }
                if b0 == 22 {
                    vsindex = operands.last().map_or(0, |o| o.value.max(0.0) as u16);
                }
                // 24 (vstore) and 25 (maxstack) are CFF2 Top DICT operators.
                entries.push(Entry { op: b0 as u16, operands: std::mem::take(&mut operands) });
                continue;
            }
            28 => r.i16()? as f64,
            29 => r.i32()? as f64,
            30 => real(&mut r)?,
            32..=246 => b0 as f64 - 139.0,
            247..=250 => ((b0 as f64 - 247.0) * 256.0) + r.u8()? as f64 + 108.0,
            251..=254 => -((b0 as f64 - 251.0) * 256.0) - r.u8()? as f64 - 108.0,
            _ => return Err(Error::Malformed("DICT byte")),
        };
        if operands.len() >= MAX_DICT_OPERANDS {
            return Err(Error::Limit("DICT operands"));
        }
        operands.push(Operand { value, raw: &data[start..r.pos()] });
    }
    Ok(entries)
}

/// A real number: nibbles of digits, '.', 'E', 'E-' and '-', ended by 0xF.
fn real(r: &mut Reader) -> Result<f64> {
    let mut s = String::new();
    'outer: for _ in 0..64 {
        let b = r.u8()?;
        for nib in [b >> 4, b & 0xF] {
            match nib {
                0..=9 => s.push((b'0' + nib) as char),
                0xA => s.push('.'),
                0xB => s.push('E'),
                0xC => s.push_str("E-"),
                0xE => s.push('-'),
                0xF => break 'outer,
                _ => return Err(Error::Malformed("DICT real")),
            }
        }
    }
    Ok(s.parse::<f64>().unwrap_or(0.0))
}

/// The operands of the last entry with operator `op`.
pub fn find<'d, 'a>(entries: &'d [Entry<'a>], op: u16) -> Option<&'d [Operand<'a>]> {
    entries.iter().rev().find(|e| e.op == op).map(|e| e.operands.as_slice())
}

/// The first operand of `op` as a number.
pub fn number(entries: &[Entry], op: u16) -> Option<f64> {
    find(entries, op)?.first().map(|o| o.value)
}

/// Encodes an integer DICT or charstring operand in the shortest form.
pub fn encode_int(v: i32, out: &mut Vec<u8>) {
    match v {
        -107..=107 => out.push((v + 139) as u8),
        108..=1131 => {
            let w = v - 108;
            out.push((w / 256 + 247) as u8);
            out.push((w % 256) as u8);
        }
        -1131..=-108 => {
            let w = -v - 108;
            out.push((w / 256 + 251) as u8);
            out.push((w % 256) as u8);
        }
        -32768..=32767 => {
            out.push(28);
            out.extend_from_slice(&(v as i16).to_be_bytes());
        }
        _ => {
            out.push(29);
            out.extend_from_slice(&v.to_be_bytes());
        }
    }
}

/// Writes an INDEX of `objects` (16-bit count; 32-bit for CFF2).
pub fn write_index(objects: &[&[u8]], cff2: bool, out: &mut Vec<u8>) {
    let count = objects.len();
    if cff2 {
        out.extend_from_slice(&(count as u32).to_be_bytes());
    } else {
        out.extend_from_slice(&(count as u16).to_be_bytes());
    }
    if count == 0 {
        return;
    }
    let total: usize = objects.iter().map(|o| o.len()).sum::<usize>() + 1;
    let off_size: u8 = match total {
        0..=0xFF => 1,
        0x100..=0xFFFF => 2,
        0x1_0000..=0xFF_FFFF => 3,
        _ => 4,
    };
    out.push(off_size);
    let mut off = 1usize;
    let put = |v: usize, out: &mut Vec<u8>| {
        for i in (0..off_size).rev() {
            out.push((v >> (8 * i)) as u8);
        }
    };
    put(off, out);
    for o in objects {
        off += o.len();
        put(off, out);
    }
    for o in objects {
        out.extend_from_slice(o);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn index_round_trip() {
        let objs: [&[u8]; 3] = [b"abc", b"", b"defg"];
        let mut out = Vec::new();
        write_index(&objs, false, &mut out);
        let idx = Index::read(&mut Reader::new(&out), false).unwrap();
        assert_eq!(idx.len(), 3);
        assert_eq!(idx.get(0), Some(&b"abc"[..]));
        assert_eq!(idx.get(1), Some(&b""[..]));
        assert_eq!(idx.get(2), Some(&b"defg"[..]));
        assert_eq!(idx.get(3), None);
    }

    #[test]
    fn dict_numbers() {
        let mut d = Vec::new();
        for v in [0, 107, -107, 108, 1131, -1131, 30000, -100000] {
            encode_int(v, &mut d);
        }
        d.push(17);
        d.extend_from_slice(&[30, 0xE2, 0xA2, 0x5F]); // -2.25
        d.push(12);
        d.push(7);
        let e = parse_dict(&d, None).unwrap();
        let vals: Vec<f64> = e[0].operands.iter().map(|o| o.value).collect();
        assert_eq!(vals, vec![0.0, 107.0, -107.0, 108.0, 1131.0, -1131.0, 30000.0, -100000.0]);
        assert_eq!(e[0].op, 17);
        assert_eq!(e[1].op, 1207);
        assert_eq!(e[1].operands[0].value, -2.25);
    }
}
