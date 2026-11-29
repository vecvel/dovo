//! RFC 1951 inflate over zlib-wrapped streams (after the 2-byte header), matching the
//! chunked limit behaviour of the Swift reader.

/// One canonical Huffman table (symbols up to 288, code lengths up to 15).
struct Huffman {
    counts: [u16; 16],
    symbols: Vec<u16>,
}

impl Huffman {
    fn build(lengths: &[u8]) -> Option<Huffman> {
        let mut counts = [0u16; 16];
        for &l in lengths {
            if l as usize > 15 {
                return None;
            }
            if l > 0 {
                counts[l as usize] += 1;
            }
        }
        let mut left = 1i32;
        for &count in &counts[1..=15] {
            left <<= 1;
            left -= count as i32;
            if left < 0 {
                return None;
            }
        }
        let mut offsets = [0u16; 16];
        let mut total = 0u16;
        for bits in 1..=15 {
            offsets[bits] = total;
            total += counts[bits];
        }
        let mut symbols = vec![0u16; total as usize];
        for (sym, &l) in lengths.iter().enumerate() {
            if l > 0 {
                let idx = offsets[l as usize] as usize;
                offsets[l as usize] += 1;
                symbols[idx] = sym as u16;
            }
        }
        Some(Huffman { counts, symbols })
    }

    fn decode(&self, bits: &mut DeflateBits<'_>) -> Option<u16> {
        let mut code = 0i32;
        let mut first = 0i32;
        let mut index = 0i32;
        for len in 1..=15 {
            code |= bits.read_bit()? as i32;
            let count = self.counts[len] as i32;
            if code - count < first {
                return self.symbols.get((index + (code - first)) as usize).copied();
            }
            index += count;
            first += count;
            first <<= 1;
            code <<= 1;
        }
        None
    }
}

struct DeflateBits<'a> {
    src: &'a [u8],
    byte: usize,
    bit_buf: u32,
    bit_count: u8,
}

impl<'a> DeflateBits<'a> {
    fn new(src: &'a [u8]) -> DeflateBits<'a> {
        DeflateBits { src, byte: 0, bit_buf: 0, bit_count: 0 }
    }

    fn ensure(&mut self, n: u8) -> bool {
        while self.bit_count < n {
            if self.byte >= self.src.len() {
                return false;
            }
            self.bit_buf |= (self.src[self.byte] as u32) << self.bit_count;
            self.byte += 1;
            self.bit_count += 8;
        }
        true
    }

    #[inline]
    fn read_bit(&mut self) -> Option<u32> {
        if !self.ensure(1) {
            return None;
        }
        let v = self.bit_buf & 1;
        self.bit_buf >>= 1;
        self.bit_count -= 1;
        Some(v)
    }

    fn read_bits(&mut self, n: u8) -> Option<u32> {
        if n == 0 {
            return Some(0);
        }
        if !self.ensure(n) {
            return None;
        }
        let v = self.bit_buf & ((1u32 << n) - 1);
        self.bit_buf >>= n;
        self.bit_count -= n;
        Some(v)
    }

    fn align_byte(&mut self) {
        let drop = self.bit_count & 7;
        self.bit_buf >>= drop;
        self.bit_count -= drop;
    }

    fn read_aligned_u16(&mut self) -> Option<u16> {
        let b0 = self.read_bits(8)? as u16;
        let b1 = self.read_bits(8)? as u16;
        Some(b0 | (b1 << 8))
    }

    fn read_aligned_bytes(&mut self, len: usize, out: &mut Vec<u8>) -> bool {
        // Drain full bytes already buffered before reading directly from src.
        let mut left = len;
        while left > 0 && self.bit_count >= 8 {
            out.push((self.bit_buf & 0xFF) as u8);
            self.bit_buf >>= 8;
            self.bit_count -= 8;
            left -= 1;
        }
        if self.byte + left > self.src.len() {
            return false;
        }
        out.extend_from_slice(&self.src[self.byte..self.byte + left]);
        self.byte += left;
        true
    }
}

const LEN_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
];
const LEN_EXTRA: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385,
    24577,
];
const DIST_EXTRA: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
const CL_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

fn fixed_tables() -> (Huffman, Huffman) {
    let mut lit = [0u8; 288];
    lit[..144].fill(8);
    lit[144..256].fill(9);
    lit[256..280].fill(7);
    lit[280..288].fill(8);
    let dist = [5u8; 32];
    (Huffman::build(&lit).unwrap(), Huffman::build(&dist).unwrap())
}

fn dynamic_tables(bits: &mut DeflateBits<'_>) -> Option<(Huffman, Huffman)> {
    let hlit = bits.read_bits(5)? as usize + 257;
    let hdist = bits.read_bits(5)? as usize + 1;
    let hclen = bits.read_bits(4)? as usize + 4;
    if hlit > 286 || hdist > 30 {
        return None;
    }
    let mut cl_lengths = [0u8; 19];
    for i in 0..hclen {
        cl_lengths[CL_ORDER[i]] = bits.read_bits(3)? as u8;
    }
    let cl_tree = Huffman::build(&cl_lengths)?;
    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let sym = cl_tree.decode(bits)?;
        if sym < 16 {
            lengths.push(sym as u8);
        } else {
            let (val, extra_bits, base) = match sym {
                16 => (*lengths.last()?, 2, 3),
                17 => (0u8, 3, 3),
                18 => (0u8, 7, 11),
                _ => return None,
            };
            let repeat = bits.read_bits(extra_bits)? as usize + base;
            if lengths.len() + repeat > total {
                return None;
            }
            lengths.resize(lengths.len() + repeat, val);
        }
    }
    let lit = Huffman::build(&lengths[..hlit])?;
    let dist = Huffman::build(&lengths[hlit..])?;
    Some((lit, dist))
}

/// `data` (a zlib stream: 2-byte header, raw deflate stream, Adler-32) inflated, or None when it
/// isn't a valid stream or grows past `limit`.
pub fn inflate_zlib(data: &[u8], limit: usize) -> Option<Vec<u8>> {
    if data.len() <= 2 || data[0] & 0x0F != 8 {
        return None;
    }
    inflate_raw(&data[2..], limit)
}

/// Raw RFC 1951 deflate decompression bounded by `limit`.
pub fn inflate_raw(raw: &[u8], limit: usize) -> Option<Vec<u8>> {
    let mut bits = DeflateBits::new(raw);
    let mut out = Vec::new();
    let hard_cap = limit.saturating_add(64 * 1024);
    let mut next_chunk_check = 64 * 1024usize;
    loop {
        let bfinal = bits.read_bit()?;
        let btype = bits.read_bits(2)?;
        match btype {
            0 => {
                bits.align_byte();
                let len = bits.read_aligned_u16()?;
                let nlen = bits.read_aligned_u16()?;
                if len != !nlen {
                    return None;
                }
                let len = len as usize;
                if out.len() + len > hard_cap {
                    return None;
                }
                if !bits.read_aligned_bytes(len, &mut out) {
                    return None;
                }
                if out.len() >= next_chunk_check {
                    if out.len() > limit {
                        return None;
                    }
                    next_chunk_check = (out.len() / (64 * 1024) + 1) * (64 * 1024);
                }
            }
            1 | 2 => {
                let (lit, dist) = if btype == 1 { fixed_tables() } else { dynamic_tables(&mut bits)? };
                loop {
                    let sym = lit.decode(&mut bits)? as usize;
                    if sym < 256 {
                        if out.len() >= hard_cap {
                            return None;
                        }
                        out.push(sym as u8);
                    } else if sym == 256 {
                        break;
                    } else {
                        let len_idx = sym - 257;
                        if len_idx >= LEN_BASE.len() {
                            return None;
                        }
                        let length = LEN_BASE[len_idx] as usize + bits.read_bits(LEN_EXTRA[len_idx])? as usize;
                        let dist_sym = dist.decode(&mut bits)? as usize;
                        if dist_sym >= DIST_BASE.len() {
                            return None;
                        }
                        let distance = DIST_BASE[dist_sym] as usize + bits.read_bits(DIST_EXTRA[dist_sym])? as usize;
                        if distance == 0 || distance > out.len() || out.len() + length > hard_cap {
                            return None;
                        }
                        let start = out.len() - distance;
                        for k in 0..length {
                            let b = out[start + k];
                            out.push(b);
                        }
                    }
                    if out.len() >= next_chunk_check {
                        if out.len() > limit {
                            return None;
                        }
                        next_chunk_check = (out.len() / (64 * 1024) + 1) * (64 * 1024);
                    }
                }
            }
            _ => return None,
        }
        if bfinal == 1 {
            if out.len() > hard_cap {
                return None;
            }
            return Some(out);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stored_and_fixed_blocks() {
        // zlib header 0x78 0x9C + stored block "hello" + dummy trailer
        let stored = [0x78, 0x9C, 0x01, 0x05, 0x00, 0xFA, 0xFF, b'h', b'e', b'l', b'l', b'o', 0, 0, 0, 0];
        assert_eq!(inflate_zlib(&stored, 1024).unwrap(), b"hello");

        // Fixed Huffman encoding of "hello"
        let fixed = [0x78, 0x9C, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x06, 0x2C, 0x02, 0x15];
        assert_eq!(inflate_zlib(&fixed, 1024).unwrap(), b"hello");
    }

    #[test]
    fn rejects_over_limit() {
        let mut raw = vec![0x78, 0x9C];
        // Two 64 KB stored blocks = 128 KB
        for (i, bfinal) in [(0, 0u8), (1, 1u8)] {
            let _ = i;
            raw.push(bfinal);
            raw.extend_from_slice(&0xFFFFu16.to_le_bytes());
            raw.extend_from_slice(&(!0xFFFFu16).to_le_bytes());
            raw.extend(std::iter::repeat_n(b'a', 0xFFFF));
        }
        assert!(inflate_zlib(&raw, 32 * 1024).is_none());
    }
}
