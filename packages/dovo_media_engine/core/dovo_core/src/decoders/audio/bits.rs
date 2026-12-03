//! Bit readers, bit reservoirs, and prefix-code (VLC) tables for audio decoders.

use std::collections::BTreeMap;

/// Least-significant-bit-first reader (Vorbis I section 2, RealAudio 2.0, Sipro, Bink, Smacker, WavPack).
///
/// Reading past the end yields zeros and marks the reader exhausted.
pub struct LsbBits<'a> {
    data: &'a [u8],
    pub position: usize,
}

impl<'a> LsbBits<'a> {
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, position: 0 }
    }

    #[inline]
    pub fn bit_count(&self) -> usize {
        self.data.len() * 8
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        (self.data.len() * 8) as isize - self.position as isize
    }

    #[inline]
    pub fn exhausted(&self) -> bool {
        self.position > self.data.len() * 8
    }

    #[inline]
    fn window(&self, byte: usize) -> u64 {
        if byte + 8 <= self.data.len() {
            let mut buf = [0u8; 8];
            buf.copy_from_slice(&self.data[byte..byte + 8]);
            u64::from_le_bytes(buf)
        } else {
            let mut w = 0u64;
            for (k, &b) in self.data[byte..].iter().take(8).enumerate() {
                w |= (b as u64) << (8 * k);
            }
            w
        }
    }

    /// Reads `n` bits (0..=32) without advancing `position`.
    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        let byte = self.position >> 3;
        if n == 0 || byte >= self.data.len() {
            return 0;
        }
        let w = self.window(byte) >> (self.position & 7);
        let mask = if n >= 32 { u64::MAX >> 32 } else { (1u64 << n) - 1 };
        (w & mask) as u32
    }

    /// Reads `n` bits (0..=32); past the end, missing bits read as zeros.
    #[inline]
    pub fn read(&mut self, n: usize) -> u32 {
        let value = self.peek(n);
        self.position += n;
        value
    }

    #[inline]
    pub fn int(&mut self, n: usize) -> usize {
        self.read(n) as usize
    }

    #[inline]
    pub fn bit(&mut self) -> bool {
        self.read(1) == 1
    }

    /// Reads a truncated binary code for one of `count` values (`count <= 2^32`), its low bits
    /// first and the extra bit of a long code last; 0 when `count <= 1`.
    #[inline]
    pub fn truncated_binary(&mut self, count: u64) -> u32 {
        if count <= 1 {
            return 0;
        }
        let width = (u64::BITS - (count - 1).leading_zeros()) as usize;
        let short = ((1u64 << width) - count) as u32;
        let code = self.peek(width);
        let value = code & ((1u32 << (width - 1)) - 1);
        if value >= short {
            self.skip(width);
            ((value << 1) | (code >> (width - 1))) - short
        } else {
            self.skip(width - 1);
            value
        }
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        self.position += n;
    }
}

/// Most-significant-bit-first reader (WMA, RealAudio, MPEG audio, Musepack, APE, DTS-UHD).
pub struct MsbBits<'a> {
    data: &'a [u8],
    pub limit: usize,
    pub position: usize,
}

impl<'a> MsbBits<'a> {
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, limit: data.len() * 8, position: 0 }
    }

    #[inline]
    pub fn with_bounds(data: &'a [u8], bit_limit: Option<usize>, bit_offset: usize) -> Self {
        let max_bits = data.len() * 8;
        Self {
            data,
            limit: bit_limit.map_or(max_bits, |l| l.min(max_bits)),
            position: bit_offset,
        }
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.limit as isize - self.position as isize
    }

    #[inline]
    pub fn exhausted(&self) -> bool {
        self.position > self.limit
    }

    #[inline]
    fn window(&self, byte: usize) -> u64 {
        if byte + 8 <= self.data.len() {
            let mut buf = [0u8; 8];
            buf.copy_from_slice(&self.data[byte..byte + 8]);
            u64::from_be_bytes(buf)
        } else {
            let mut w = 0u64;
            for k in 0..8 {
                let b = self.data.get(byte + k).copied().unwrap_or(0);
                w = (w << 8) | b as u64;
            }
            w
        }
    }

    /// Reads `n` bits (0..=32) without advancing `position`.
    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        let byte = self.position >> 3;
        if n == 0 || byte >= self.data.len() {
            return 0;
        }
        ((self.window(byte) << (self.position & 7)) >> (64 - n)) as u32
    }

    #[inline]
    pub fn read(&mut self, n: usize) -> u32 {
        let value = self.peek(n);
        self.position += n;
        value
    }

    #[inline]
    pub fn int(&mut self, n: usize) -> usize {
        self.read(n) as usize
    }

    #[inline]
    pub fn read_signed(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        let raw = self.read(n) as i64;
        let sign_bit = 1i64 << (n - 1);
        if raw >= sign_bit {
            (raw - (1i64 << n)) as i32
        } else {
            raw as i32
        }
    }

    #[inline]
    pub fn bit(&mut self) -> bool {
        self.read(1) == 1
    }

    /// Reads a truncated binary code for one of `count` values (`count <= 2^32`); 0 when `count <= 1`.
    #[inline]
    pub fn truncated_binary(&mut self, count: u64) -> u32 {
        if count <= 1 {
            return 0;
        }
        let width = (u64::BITS - (count - 1).leading_zeros()) as usize;
        let short = ((1u64 << width) - count) as u32;
        let code = self.peek(width);
        let value = code >> 1;
        if value >= short {
            self.skip(width);
            code - short
        } else {
            self.skip(width - 1);
            value
        }
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        self.position += n;
    }

    #[inline]
    pub fn seek_to_bit(&mut self, bit: usize) {
        self.position = bit;
    }
}

/// Collects bit runs MSB-first across packet boundaries (WMA bit reservoirs).
pub struct BitReservoir {
    pub capacity: usize,
    pub bytes: Vec<u8>,
    pub bit_count: usize,
}

impl BitReservoir {
    pub fn new(capacity: usize) -> Self {
        Self { capacity, bytes: vec![0u8; capacity + 8], bit_count: 0 }
    }

    /// Empties the buffer and leaves `lead` zero bits at its start so a copy preserves byte alignment.
    pub fn reset(&mut self, lead: usize) {
        self.bit_count = 0;
        if lead > 0 {
            self.bytes[0] = 0;
        }
        self.bit_count = lead;
    }

    /// Whether `bits` more bits fit within `capacity`.
    #[inline]
    pub fn fits(&self, bits: usize) -> bool {
        ((self.bit_count + bits + 7) >> 3) <= self.capacity
    }

    /// Appends `n` bits read from `source`.
    pub fn append(&mut self, source: &mut MsbBits<'_>, n: usize) {
        let mut left = n;
        while left > 0 {
            let take = left.min(24);
            let val = source.read(take);
            self.write(val, take);
            left -= take;
        }
    }

    /// Appends the low `n` (<= 24) bits of `value`.
    #[inline]
    pub fn write(&mut self, value: u32, n: usize) {
        let mut left = n;
        while left > 0 {
            let byte = self.bit_count >> 3;
            let used = self.bit_count & 7;
            let room = 8 - used;
            let take = room.min(left);
            let mask = (1u32 << take) - 1;
            let chunk = ((value >> (left - take)) & mask) as u8;
            let shifted = chunk << (room - take);
            self.bytes[byte] = if used == 0 { shifted } else { self.bytes[byte] | shifted };
            self.bit_count += take;
            left -= take;
        }
        self.bytes[(self.bit_count + 7) >> 3] = 0;
    }

    #[inline]
    pub fn reader(&self, offset: usize) -> MsbBits<'_> {
        let byte_count = (self.bit_count + 7) >> 3;
        MsbBits::with_bounds(&self.bytes[..byte_count], Some(self.bit_count), offset)
    }
}

/// Multi-level MSB-first prefix-code (Huffman) lookup table for WMA decoders.
pub struct Vlc {
    symbols: Vec<i32>,
    lengths: Vec<i8>,
    bits: usize,
}

impl Vlc {
    pub const INVALID: i32 = i32::MIN;

    /// Builds from right-aligned codes and bit lengths (`symbols` defaults to `0..codes.len()`).
    pub fn from_codes(codes: &[u32], lengths: &[u8], symbols: Option<&[i32]>, bits: usize) -> Self {
        let mut list = Vec::new();
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                let sym = symbols.map_or(i as i32, |s| s[i]);
                list.push((code, len as usize, sym));
            }
        }
        let mut vlc = Self {
            symbols: vec![0; 1usize << bits],
            lengths: vec![0; 1usize << bits],
            bits,
        };
        vlc.build(0, bits, &list);
        vlc
    }

    /// Assigns canonical prefix codes in table order (`offset` is added to every symbol).
    pub fn from_lengths_in_order(lengths: &[u8], symbols: &[i32], offset: i32, bits: usize) -> Self {
        let mut codes = vec![0u32; lengths.len()];
        let mut next: u64 = 0;
        for (i, &length) in lengths.iter().enumerate() {
            if length > 0 {
                codes[i] = (next >> (32 - length as usize)) as u32;
                next += 1u64 << (32 - length as usize);
            }
        }
        let shifted: Vec<i32> = symbols.iter().map(|&s| s + offset).collect();
        Self::from_codes(&codes, lengths, Some(&shifted), bits)
    }

    /// Builds from `[symbol, length]` pairs in table order (`offset` is added to every symbol).
    pub fn from_pairs(pairs: &[i32], offset: i32, bits: usize) -> Self {
        let mut lengths = Vec::with_capacity(pairs.len() / 2);
        let mut symbols = Vec::with_capacity(pairs.len() / 2);
        for chunk in pairs.as_chunks::<2>().0 {
            symbols.push(chunk[0]);
            lengths.push(chunk[1] as u8);
        }
        Self::from_lengths_in_order(&lengths, &symbols, offset, bits)
    }

    fn build(&mut self, offset: usize, bits: usize, list: &[(u32, usize, i32)]) {
        let mut longer: BTreeMap<u32, Vec<(u32, usize, i32)>> = BTreeMap::new();
        for &(code, length, symbol) in list {
            if length <= bits {
                let shift = bits - length;
                let first = offset + ((code as usize) << shift);
                let count = 1usize << shift;
                for i in first..(first + count) {
                    self.symbols[i] = symbol;
                    self.lengths[i] = length as i8;
                }
            } else {
                let rest = length - bits;
                let prefix = code >> rest;
                let mask = if rest >= 32 { u32::MAX } else { (1u32 << rest) - 1 };
                longer.entry(prefix).or_default().push((code & mask, rest, symbol));
            }
        }
        for (prefix, group) in longer {
            let max_len = group.iter().map(|e| e.1).max().unwrap_or(1);
            let sub_bits = max_len.min(self.bits);
            let sub_offset = self.symbols.len();
            self.symbols.resize(sub_offset + (1usize << sub_bits), 0);
            self.lengths.resize(sub_offset + (1usize << sub_bits), 0);
            self.symbols[offset + prefix as usize] = sub_offset as i32;
            self.lengths[offset + prefix as usize] = -(sub_bits as i8);
            self.build(sub_offset, sub_bits, &group);
        }
    }

    #[inline]
    pub fn read(&self, b: &mut MsbBits<'_>) -> i32 {
        let mut offset = 0usize;
        let mut n = self.bits;
        loop {
            let i = offset + b.peek(n) as usize;
            let length = self.lengths[i];
            if length > 0 {
                b.skip(length as usize);
                return self.symbols[i];
            }
            b.skip(n);
            if length == 0 {
                return Self::INVALID;
            }
            offset = self.symbols[i] as usize;
            n = (-length) as usize;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncated_binary_gives_short_codes_to_the_low_values() {
        // Five values: 0..=2 take two bits (00 01 10), 3 and 4 take three (110 111).
        let data = [0x1B, 0x70];
        let mut b = MsbBits::new(&data);
        let values: Vec<u32> = (0..5).map(|_| b.truncated_binary(5)).collect();
        assert_eq!(values, [0, 1, 2, 3, 4]);
        assert_eq!(b.position, 12);
        assert_eq!(b.truncated_binary(1), 0);
        assert_eq!(b.position, 12);
    }
}
