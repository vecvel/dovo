//! TIFF's LZW (TIFF 6.0, section 13): codes of 9 to 12 bits, most significant bit first, 256
//! clears the table and 257 ends the data; the code width grows one code early (when the table
//! reaches 511, 1023 and 2047 entries). Files from before 6.0 pack the codes least significant
//! bit first and grow the width on time; they start with the bytes 0x00 0x01 and are read too.
//!
//! The decoder keeps each table entry as where its string was last written in the output and
//! its length: a new entry is the previous string followed by the first byte of the current one,
//! which is exactly the output from where the previous string starts, one byte longer. Decoding
//! a code is then a copy within the output.

use crate::formats::Error;

const CLEAR: u16 = 256;
const END: u16 = 257;
const FIRST: u16 = 258;
const TABLE: usize = 4096;

/// Reads codes most significant bit first (or, for old files, least significant first).
struct Codes<'a> {
    data: &'a [u8],
    at: usize,
    buf: u64,
    have: u32,
    lsb: bool,
}

impl Codes<'_> {
    /// The next code of `width` bits, or None at the end of the data.
    #[inline(always)]
    fn next(&mut self, width: u32) -> Option<u16> {
        if self.have < width {
            if self.at + 8 <= self.data.len() && self.have <= 32 {
                // Room for four more bytes.
                let mut w = [0u8; 4];
                w.copy_from_slice(&self.data[self.at..self.at + 4]);
                if self.lsb {
                    self.buf |= (u32::from_le_bytes(w) as u64) << self.have;
                } else {
                    self.buf |= (u32::from_be_bytes(w) as u64) << (32 - self.have);
                }
                self.at += 4;
                self.have += 32;
            } else {
                while self.have < width {
                    let b = *self.data.get(self.at)? as u64;
                    self.at += 1;
                    if self.lsb {
                        self.buf |= b << self.have;
                    } else {
                        self.buf |= b << (56 - self.have);
                    }
                    self.have += 8;
                }
            }
        }
        let code = if self.lsb {
            let c = self.buf & ((1 << width) - 1);
            self.buf >>= width;
            c
        } else {
            let c = self.buf >> (64 - width);
            self.buf <<= width;
            c
        };
        self.have -= width;
        Some(code as u16)
    }
}

/// Decodes `data` into `out` until it is full or the data ends. Returns the bytes written and
/// what was wrong: Truncated when the data (or its end code) comes first, Invalid for a code the
/// table doesn't hold.
pub fn decode(data: &[u8], out: &mut [u8]) -> (usize, Option<Error>) {
    let lsb = data.len() >= 2 && data[0] == 0 && data[1] & 1 != 0;
    // The width grows when the next free entry reaches this (one early in the 6.0 layout).
    let early = u16::from(!lsb);
    let mut codes = Codes { data, at: 0, buf: 0, have: 0, lsb };
    // Each entry: where its string starts in `out` (high bits) and its length (low 16 bits).
    let mut table: Box<[u64; TABLE]> = vec![0; TABLE].into_boxed_slice().try_into().expect("table size");
    let mut width = 9;
    let mut free = FIRST as usize;
    // The previous string: where it starts and its length (0 right after a clear).
    let (mut prev_at, mut prev_len) = (0usize, 0usize);
    let mut pos = 0;
    while pos < out.len() {
        let Some(code) = codes.next(width) else { return (pos, Some(Error::Truncated)) };
        let code = code as usize & (TABLE - 1);
        let (at, n) = if code < 256 {
            out[pos] = code as u8;
            (pos, 1)
        } else if code >= FIRST as usize && code < free && prev_len > 0 {
            let e = table[code];
            ((e >> 16) as usize, (e & 0xFFFF) as usize)
        } else if code == CLEAR as usize {
            width = 9;
            free = FIRST as usize;
            prev_len = 0;
            continue;
        } else if code == END as usize {
            return (pos, Some(Error::Truncated));
        } else if code == free && prev_len > 0 {
            // The string being defined: the previous one and its own first byte.
            (prev_at, prev_len + 1)
        } else {
            return (pos, Some(Error::Invalid("LZW code not in the table")));
        };
        if prev_len > 0 && free < TABLE {
            table[free] = (prev_at as u64) << 16 | (prev_len + 1) as u64;
            free += 1;
            if free + early as usize == 1 << width && width < 12 {
                width += 1;
            }
        }
        let n = n.min(out.len() - pos);
        if code >= 256 {
            if n <= 8 && at + n <= pos && pos + 8 <= out.len() {
                // Most strings are short: one 8-byte copy (the bytes past the string are
                // written over by the next ones).
                let mut w = [0u8; 8];
                w.copy_from_slice(&out[at..at + 8]);
                out[pos..pos + 8].copy_from_slice(&w);
            } else if at + n <= pos {
                out.copy_within(at..at + n, pos);
            } else {
                // Overlapping (the string being defined): byte by byte, front to back.
                for i in 0..n {
                    out[pos + i] = out[at + i];
                }
            }
        }
        prev_at = pos;
        prev_len = n;
        pos += n;
    }
    (pos, None)
}

/// Writes codes most significant bit first.
struct Packer {
    out: Vec<u8>,
    buf: u64,
    have: u32,
}

impl Packer {
    #[inline(always)]
    fn put(&mut self, code: u16, width: u32) {
        self.buf = self.buf << width | code as u64;
        self.have += width;
        while self.have >= 8 {
            self.have -= 8;
            self.out.push((self.buf >> self.have) as u8);
        }
    }

    fn finish(mut self) -> Vec<u8> {
        if self.have > 0 {
            self.out.push((self.buf << (8 - self.have)) as u8);
        }
        self.out
    }
}

/// Bits of the string table's hash (twice the 4096 entries, so probes stay short).
const HASH_BITS: u32 = 13;

/// The encoder's string table: (prefix code, byte) to code, open addressing. Entries carry the
/// generation they were added in, so clearing the table is one increment.
struct Table {
    keys: Vec<u32>,
    codes: Vec<u16>,
    generation: Vec<u16>,
    now: u16,
}

impl Table {
    fn new() -> Table {
        let n = 1 << HASH_BITS;
        Table { keys: vec![0; n], codes: vec![0; n], generation: vec![0; n], now: 1 }
    }

    fn clear(&mut self) {
        self.now = self.now.wrapping_add(1);
        if self.now == 0 {
            self.generation.fill(0);
            self.now = 1;
        }
    }

    /// The code for `key`, or the slot to add it in.
    #[inline(always)]
    fn find(&self, key: u32) -> Result<u16, usize> {
        let mask = (1 << HASH_BITS) - 1;
        let mut i = (key.wrapping_mul(0x9E37_79B1) >> (32 - HASH_BITS)) as usize;
        loop {
            if self.generation[i] != self.now {
                return Err(i);
            }
            if self.keys[i] == key {
                return Ok(self.codes[i]);
            }
            i = (i + 1) & mask;
        }
    }
}

/// After each code written the decoder adds a table entry; the width and the clear follow its
/// table.
fn added(p: &mut Packer, free: &mut u16, width: &mut u32, table: &mut Table) {
    *free += 1;
    if *free == 4094 {
        p.put(CLEAR, *width);
        table.clear();
        *free = FIRST;
        *width = 9;
    } else if *free > (1 << *width) - 1 {
        *width += 1;
    }
}

/// `data` coded as TIFF 6.0 LZW (clear first, end code last).
pub fn encode(data: &[u8]) -> Vec<u8> {
    let mut p = Packer { out: Vec::with_capacity(data.len() / 2 + 16), buf: 0, have: 0 };
    let mut width = 9;
    p.put(CLEAR, width);
    let Some((&first, rest)) = data.split_first() else {
        p.put(END, width);
        return p.finish();
    };
    let mut table = Table::new();
    let mut free = FIRST;
    let mut ent = first as u16;
    for &c in rest {
        let key = (ent as u32) << 8 | c as u32;
        match table.find(key) {
            Ok(code) => ent = code,
            Err(slot) => {
                p.put(ent, width);
                table.keys[slot] = key;
                table.codes[slot] = free;
                table.generation[slot] = table.now;
                added(&mut p, &mut free, &mut width, &mut table);
                ent = c as u16;
            }
        }
    }
    p.put(ent, width);
    added(&mut p, &mut free, &mut width, &mut table);
    p.put(END, width);
    p.finish()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(n: usize, seed: u32) -> Vec<u8> {
        let mut x = seed;
        (0..n)
            .map(|i| {
                x = x.wrapping_mul(1_103_515_245).wrapping_add(12345);
                // Runs and repeats, with some noise.
                if (x >> 16).is_multiple_of(5) { (x >> 24) as u8 } else { (i / 7 % 13) as u8 }
            })
            .collect()
    }

    #[test]
    fn round_trips() {
        for (n, seed) in [(0, 1), (1, 2), (2, 3), (300, 4), (5000, 5), (70_000, 6), (300_000, 7)] {
            let data = sample(n, seed);
            let coded = encode(&data);
            let mut out = vec![0; n];
            assert_eq!(decode(&coded, &mut out), (n, None), "n {n}");
            assert_eq!(out, data);
        }
        // Constant data: long strings, the code being defined used at once.
        let data = vec![7u8; 100_000];
        let mut out = vec![0; data.len()];
        assert_eq!(decode(&encode(&data), &mut out), (data.len(), None));
        assert_eq!(out, data);
    }

    #[test]
    fn spec_example() {
        // Hand-packed codes: clear, 7, 7, 258 (the string being defined), 7, end at 9 bits.
        let mut p = Packer { out: Vec::new(), buf: 0, have: 0 };
        for c in [CLEAR, 7, 7, 258, 7, END] {
            p.put(c, 9);
        }
        let mut out = [0u8; 5];
        assert_eq!(decode(&p.finish(), &mut out), (5, None));
        assert_eq!(out, [7; 5]);
    }

    #[test]
    fn old_layout() {
        // Least significant bit first: a clear code makes the first bytes 0x00 and an odd one.
        let codes = [CLEAR, 0u16, 1, 258, 1];
        let (mut bytes, mut buf, mut have) = (Vec::new(), 0u64, 0);
        for c in codes {
            buf |= (c as u64) << have;
            have += 9;
            while have >= 8 {
                bytes.push(buf as u8);
                buf >>= 8;
                have -= 8;
            }
        }
        bytes.push(buf as u8);
        let mut out = [0u8; 5];
        assert_eq!(decode(&bytes, &mut out), (5, None));
        assert_eq!(out, [0, 1, 0, 1, 1]);
    }

    #[test]
    fn damaged() {
        let data = sample(20_000, 9);
        let coded = encode(&data);
        let mut out = vec![0; data.len()];
        for cut in [0, 1, 2, 10, coded.len() / 2, coded.len() - 4] {
            let (n, e) = decode(&coded[..cut], &mut out);
            assert!(n < data.len() && e.is_some(), "cut {cut}");
            assert_eq!(&out[..n], &data[..n]);
        }
        // A code past the table.
        let mut p = Packer { out: Vec::new(), buf: 0, have: 0 };
        for c in [CLEAR, 7, 300] {
            p.put(c, 9);
        }
        assert_eq!(decode(&p.finish(), &mut out).1, Some(Error::Invalid("LZW code not in the table")));
        // Output smaller than the data: stops when full.
        let mut small = vec![0; 100];
        assert_eq!(decode(&coded, &mut small), (100, None));
        assert_eq!(small, data[..100]);
    }
}
