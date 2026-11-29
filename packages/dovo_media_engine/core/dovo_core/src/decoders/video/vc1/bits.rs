#![allow(dead_code)]

/// Reusable packet buffer with 16 bytes of zero padding past `len` so the bit reader's
/// 32-bit lookahead never reads out of bounds, plus VC-1 EBDU unescaping and owned cursor.
pub struct Vc1PacketBuffer {
    storage: Vec<u8>,
    len: usize,
    pub bit_offset: isize,
    pub end_bit: isize,
}

impl Default for Vc1PacketBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl Vc1PacketBuffer {
    pub fn new() -> Self {
        Self {
            storage: vec![0u8; 32],
            len: 0,
            bit_offset: 0,
            end_bit: 0,
        }
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn bytes(&self) -> &[u8] {
        &self.storage[..self.len]
    }

    pub fn load(&mut self, bytes: &[u8]) {
        self.len = bytes.len();
        self.storage.resize(bytes.len() + 16, 0);
        self.storage[..bytes.len()].copy_from_slice(bytes);
        self.storage[bytes.len()..bytes.len() + 16].fill(0);
        self.bit_offset = 0;
        self.end_bit = (self.len as isize) * 8;
    }

    /// Strips VC-1 emulation prevention bytes (`00 00 03` -> `00 00`) into `self`.
    pub fn load_unescaped(&mut self, bytes: &[u8]) {
        let count = bytes.len();
        self.storage.clear();
        self.storage.reserve(count + 16);
        let mut i = 0;
        let mut zeros = 0usize;
        while i < count {
            let b = bytes[i];
            if zeros >= 2 && b == 3 {
                zeros = 0;
                i += 1;
                continue;
            }
            self.storage.push(b);
            zeros = if b == 0 { zeros + 1 } else { 0 };
            i += 1;
        }
        self.len = self.storage.len();
        self.storage.resize(self.len + 16, 0);
        self.bit_offset = 0;
        self.end_bit = (self.len as isize) * 8;
    }

    pub fn reader(&self) -> Vc1BitReader<'_> {
        Vc1BitReader {
            data: &self.storage,
            byte_len: self.len,
            bit_offset: self.bit_offset,
            end_bit: self.end_bit,
        }
    }

    #[inline]
    pub fn bits_read(&self) -> usize {
        self.bit_offset.max(0) as usize
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.end_bit - self.bit_offset
    }

    #[inline]
    pub fn has_enough(&self, bits: isize) -> bool {
        self.bits_left() >= bits
    }

    #[inline]
    pub fn is_past_end(&self) -> bool {
        self.bit_offset > self.end_bit
    }

    #[inline]
    pub fn byte_offset(&self) -> usize {
        (self.bit_offset.max(0) as usize) >> 3
    }

    #[inline]
    pub fn peek(&self, bits: i32) -> u32 {
        self.reader().peek(bits)
    }

    #[inline]
    pub fn read(&mut self, bits: i32) -> i32 {
        let mut r = self.reader();
        let v = r.read(bits);
        self.bit_offset = r.bit_offset;
        v
    }

    #[inline]
    pub fn bit(&mut self) -> i32 {
        let mut r = self.reader();
        let v = r.bit();
        self.bit_offset = r.bit_offset;
        v
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.bit() != 0
    }

    #[inline]
    pub fn skip(&mut self, bits: i32) {
        self.bit_offset += bits as isize;
    }

    #[inline]
    pub fn align_to_byte(&mut self) {
        let rem = self.bit_offset & 7;
        if rem != 0 {
            self.bit_offset += 8 - rem;
        }
    }

    #[inline]
    pub fn decode012(&mut self) -> i32 {
        if self.bit() == 0 {
            0
        } else {
            self.bit() + 1
        }
    }

    /// Reads 0 for `1`, 1 for `01`, 2 for `00`.
    #[inline]
    pub fn decode210(&mut self) -> i32 {
        if self.bit() == 1 {
            0
        } else {
            2 - self.bit()
        }
    }

    #[inline]
    pub fn unary(&mut self, stop: i32, max_bits: i32) -> i32 {
        let mut r = self.reader();
        let v = r.unary(stop, max_bits);
        self.bit_offset = r.bit_offset;
        v
    }

    #[inline]
    pub fn vlc(&mut self, table: &Vc1Vlc) -> i32 {
        let mut r = self.reader();
        let v = r.vlc(table);
        self.bit_offset = r.bit_offset;
        v
    }
}

/// MSB-first bit reader over a zero-padded slice (at least `len + 16` bytes).
#[derive(Clone, Copy)]
pub struct Vc1BitReader<'a> {
    data: &'a [u8],
    pub byte_len: usize,
    bit_offset: isize,
    end_bit: isize,
}

impl<'a> Vc1BitReader<'a> {
    pub fn new(padded_data: &'a [u8], valid_len: usize) -> Self {
        Self {
            data: padded_data,
            byte_len: valid_len,
            bit_offset: 0,
            end_bit: (valid_len as isize) * 8,
        }
    }

    #[inline]
    pub fn bits_read(&self) -> usize {
        self.bit_offset.max(0) as usize
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.end_bit - self.bit_offset
    }

    #[inline]
    pub fn has_enough(&self, bits: isize) -> bool {
        self.bits_left() >= bits
    }

    #[inline]
    pub fn is_past_end(&self) -> bool {
        self.bit_offset > self.end_bit
    }

    #[inline]
    pub fn byte_offset(&self) -> usize {
        (self.bit_offset.max(0) as usize) >> 3
    }

    /// 32 bits starting at the current bit, MSB-aligned.
    #[inline]
    pub fn window(&self) -> u32 {
        let byte = (self.bit_offset.max(0) as usize) >> 3;
        if byte >= self.byte_len {
            return 0;
        }
        // Safe because `data` has 16 bytes of zero padding past `byte_len`.
        let word = u64::from_be_bytes([
            self.data[byte],
            self.data[byte + 1],
            self.data[byte + 2],
            self.data[byte + 3],
            self.data[byte + 4],
            self.data[byte + 5],
            self.data[byte + 6],
            self.data[byte + 7],
        ]);
        let shift = 32 - (self.bit_offset.max(0) as u32 & 7);
        (word >> shift) as u32
    }

    #[inline]
    pub fn peek(&self, bits: i32) -> u32 {
        if bits <= 0 {
            return 0;
        }
        self.window() >> (32 - bits as u32)
    }

    #[inline]
    pub fn read(&mut self, bits: i32) -> i32 {
        if bits <= 0 {
            return 0;
        }
        let value = (self.window() >> (32 - bits as u32)) as i32;
        self.bit_offset += bits as isize;
        value
    }

    #[inline]
    pub fn read_u32(&mut self, bits: i32) -> u32 {
        if bits <= 0 {
            return 0;
        }
        let value = self.window() >> (32 - bits as u32);
        self.bit_offset += bits as isize;
        value
    }

    #[inline]
    pub fn bit(&mut self) -> i32 {
        let w = self.window();
        self.bit_offset += 1;
        (w >> 31) as i32
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.bit() != 0
    }

    #[inline]
    pub fn skip(&mut self, bits: i32) {
        self.bit_offset += bits as isize;
    }

    #[inline]
    pub fn align_to_byte(&mut self) {
        let rem = self.bit_offset & 7;
        if rem != 0 {
            self.bit_offset += 8 - rem;
        }
    }

    /// Reads 0 for `0`, 1 for `10`, 2 for `11`.
    #[inline]
    pub fn decode012(&mut self) -> i32 {
        if self.bit() == 0 {
            0
        } else {
            self.bit() + 1
        }
    }

    /// Reads 2 for `0`, 1 for `10`, 0 for `11`.
    /// Reads 0 for `1`, 1 for `01`, 2 for `00`.
    #[inline]
    pub fn decode210(&mut self) -> i32 {
        if self.bit() == 1 {
            0
        } else {
            2 - self.bit()
        }
    }

    /// Counts leading `!stop` bits up to `max_bits` (consumes stopping bit if found).
    #[inline]
    pub fn unary(&mut self, stop: i32, max_bits: i32) -> i32 {
        let mut count = 0;
        while count < max_bits && self.bits_left() > 0 {
            if self.bit() == stop {
                return count;
            }
            count += 1;
        }
        count
    }

    #[inline]
    pub fn vlc(&mut self, table: &Vc1Vlc) -> i32 {
        table.decode(self)
    }
}

/// Multi-level MSB-first VLC table supporting up to 32-bit codes.
#[derive(Clone, Debug)]
pub struct Vc1Vlc {
    root_bits: usize,
    /// Positive: symbol + 1, bits; Zero/Negative `bits`: subtable offset = -entry.symbol - 1, bits = -entry.bits.
    entries: Vec<VlcEntry>,
}

#[derive(Clone, Copy, Debug, Default)]
struct VlcEntry {
    symbol: i32,
    bits: i32,
}

impl Vc1Vlc {
    pub fn from_codes_and_bits(codes: &[u32], lengths: &[u8], root_bits: usize) -> Self {
        let mut list = Vec::with_capacity(codes.len());
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                list.push((i as i32, code, len as usize));
            }
        }
        Self::build(&list, root_bits)
    }

    pub fn from_pairs(pairs: &[(u32, u8)], root_bits: usize) -> Self {
        let mut list = Vec::with_capacity(pairs.len());
        for (i, &(code, len)) in pairs.iter().enumerate() {
            if len > 0 {
                list.push((i as i32, code, len as usize));
            }
        }
        Self::build(&list, root_bits)
    }

    pub fn from_codes_bits_symbols(
        codes: &[u32],
        lengths: &[u8],
        symbols: &[i32],
        root_bits: usize,
    ) -> Self {
        let mut list = Vec::with_capacity(codes.len());
        for ((&code, &len), &sym) in codes.iter().zip(lengths.iter()).zip(symbols.iter()) {
            if len > 0 {
                list.push((sym, code, len as usize));
            }
        }
        Self::build(&list, root_bits)
    }

    /// Builds a canonical Huffman table from packed `(symbol, length)` byte pairs
    /// (used by IntraX8): each code is the next value after the previous code at its length.
    pub fn from_ordered_pairs(pairs: &[u8], root_bits: usize) -> Self {
        let n = pairs.len() / 2;
        let mut list = Vec::with_capacity(n);
        let mut code: u32 = 0;
        let mut prev_len: usize = 0;
        for i in 0..n {
            let sym = pairs[i * 2] as i32;
            let len = pairs[i * 2 + 1] as usize;
            if len == 0 {
                continue;
            }
            if i == 0 {
                code = 0;
            } else {
                code = (code + 1) << (len.saturating_sub(prev_len));
            }
            prev_len = len;
            list.push((sym, code, len));
        }
        Self::build(&list, root_bits)
    }

    fn build(items: &[(i32, u32, usize)], root_bits: usize) -> Self {
        let mut entries = vec![VlcEntry::default(); 1 << root_bits];
        Self::fill_subtable(&mut entries, 0, root_bits, 0, 0, items);
        Self { root_bits, entries }
    }

    fn fill_subtable(
        entries: &mut Vec<VlcEntry>,
        offset: usize,
        table_bits: usize,
        prefix: u32,
        prefix_len: usize,
        items: &[(i32, u32, usize)],
    ) {
        let mut max_rem = 0usize;
        let mut matching = Vec::new();
        for &(sym, code, len) in items {
            if len <= prefix_len {
                continue;
            }
            let shift = len - prefix_len;
            if (code >> shift) != prefix {
                continue;
            }
            let rem_code = code & ((1u32 << shift) - 1);
            max_rem = max_rem.max(shift);
            matching.push((sym, rem_code, shift));
        }

        for &(sym, rem_code, rem_len) in &matching {
            if rem_len <= table_bits {
                let fill_bits = table_bits - rem_len;
                let base = (rem_code as usize) << fill_bits;
                let count = 1usize << fill_bits;
                for k in 0..count {
                    entries[offset + base + k] = VlcEntry {
                        symbol: sym,
                        bits: rem_len as i32,
                    };
                }
            }
        }

        if max_rem > table_bits {
            let mut sub_prefixes = vec![0usize; 1 << table_bits];
            for &(_, rem_code, rem_len) in &matching {
                if rem_len > table_bits {
                    let p = (rem_code >> (rem_len - table_bits)) as usize;
                    sub_prefixes[p] = sub_prefixes[p].max(rem_len - table_bits);
                }
            }
            for (p, &sub_max) in sub_prefixes.iter().enumerate() {
                if sub_max == 0 {
                    continue;
                }
                let sub_bits = sub_max.min(table_bits);
                let sub_offset = entries.len();
                entries.resize(sub_offset + (1 << sub_bits), VlcEntry::default());
                entries[offset + p] = VlcEntry {
                    symbol: sub_offset as i32,
                    bits: -(sub_bits as i32),
                };
                let next_prefix = (prefix << table_bits) | (p as u32);
                Self::fill_subtable(
                    entries,
                    sub_offset,
                    sub_bits,
                    next_prefix,
                    prefix_len + table_bits,
                    items,
                );
            }
        }
    }

    #[inline]
    pub fn decode(&self, bits: &mut Vc1BitReader<'_>) -> i32 {
        let mut offset = 0usize;
        let mut table_bits = self.root_bits;
        loop {
            let w = bits.window();
            let idx = (w >> (32 - table_bits)) as usize;
            let e = self.entries[offset + idx];
            if e.bits > 0 {
                bits.skip(e.bits);
                return e.symbol;
            }
            if e.bits < 0 {
                bits.skip(table_bits as i32);
                offset = e.symbol as usize;
                table_bits = (-e.bits) as usize;
                continue;
            }
            return -1;
        }
    }
}
