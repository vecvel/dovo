//! Zero-padded big-endian bit reader and multi-level variable-length code tables for WMV 7/8
//! and MS-MPEG-4 v1-v3.

use crate::decoders::video::msb::MsbBits;

const BIT_PADDING: usize = 16;

/// Reusable packet buffer with 16 zero bytes of trailing padding so bit reads never overrun.
pub struct WmvPacketBuffer {
    bytes: Vec<u8>,
    count: usize,
}

impl WmvPacketBuffer {
    pub fn new() -> Self {
        Self { bytes: vec![0u8; 64 * 1024 + BIT_PADDING], count: 0 }
    }

    pub fn load(&mut self, data: &[u8]) {
        self.count = data.len();
        let needed = self.count + BIT_PADDING;
        if self.bytes.len() < needed {
            self.bytes.resize(needed + needed / 2, 0);
        }
        self.bytes[..self.count].copy_from_slice(data);
        self.bytes[self.count..self.count + BIT_PADDING].fill(0);
    }

    pub fn reader(&self) -> WmvBitReader<'_> {
        WmvBitReader::new(&self.bytes, self.count)
    }
}

/// Reads big-endian bit fields from a zero-padded slice.
#[derive(Clone, Copy)]
pub struct WmvBitReader<'a> {
    bytes: &'a [u8],
    end_bit: usize,
    pub position: usize,
}

impl<'a> WmvBitReader<'a> {
    pub fn new(bytes: &'a [u8], count: usize) -> Self {
        Self { bytes, end_bit: count * 8, position: 0 }
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.end_bit as isize - self.position as isize
    }

    #[inline]
    pub fn overrun(&self) -> bool {
        self.position > self.end_bit
    }

    /// Next `n` bits (0..=32) without advancing; zeros past the end of the buffer.
    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let byte = self.position >> 3;
        if byte >= self.bytes.len() || byte >= (self.end_bit >> 3) + 8 {
            return 0;
        }
        let mut raw = [0u8; 8];
        let avail = (self.bytes.len() - byte).min(8);
        raw[..avail].copy_from_slice(&self.bytes[byte..byte + avail]);
        let word = u64::from_be_bytes(raw);
        ((word << (self.position & 7)) >> (64 - n)) as u32
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        self.position += n;
    }

    #[inline]
    pub fn read(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n) as i32;
        self.position += n;
        v
    }

    #[inline]
    pub fn read_u32(&mut self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n);
        self.position += n;
        v
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.read(1) == 1
    }
}

impl MsbBits for WmvBitReader<'_> {
    #[inline]
    fn window(&self) -> u32 {
        self.peek(32)
    }

    #[inline]
    fn skip(&mut self, n: u32) {
        self.position += n as usize;
    }

    #[inline]
    fn bits_left(&self) -> isize {
        self.end_bit as isize - self.position as isize
    }
}

#[derive(Clone, Copy, Default)]
struct VlcEntry {
    value: i32,
    length: u8,
    sub_bits: u8,
}

/// Multi-level variable-length code lookup for codes up to 32 bits.
pub struct WmvVlc {
    entries: Vec<VlcEntry>,
    root_bits: usize,
}

impl WmvVlc {
    pub fn from_codes(
        codes: &[u32],
        lengths: &[u8],
        symbols: Option<&[i32]>,
        root_bits: usize,
    ) -> Self {
        let mut list = Vec::with_capacity(codes.len());
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                let sym = symbols.map_or(i as i32, |s| s[i]);
                list.push((code, len as usize, sym));
            }
        }
        let mut vlc = Self { entries: Vec::new(), root_bits };
        vlc.build(&list, root_bits);
        vlc
    }

    pub fn from_lengths(symbols: &[i32], lengths: &[u8], root_bits: usize) -> Self {
        let mut codes = Vec::with_capacity(lengths.len());
        let mut next: u64 = 0;
        for &length in lengths {
            let n = length as u64;
            codes.push(if n == 0 { 0 } else { (next >> (32 - n)) as u32 });
            if n > 0 {
                next += 1u64 << (32 - n);
            }
        }
        Self::from_codes(&codes, lengths, Some(symbols), root_bits)
    }

    fn build(&mut self, list: &[(u32, usize, i32)], bits: usize) -> usize {
        let offset = self.entries.len();
        self.entries.resize(offset + (1usize << bits), VlcEntry::default());
        let mut longer: std::collections::BTreeMap<usize, Vec<(u32, usize, i32)>> =
            std::collections::BTreeMap::new();
        for &(code, length, symbol) in list {
            if length <= bits {
                let base = (code as usize) << (bits - length);
                for fill in 0..(1usize << (bits - length)) {
                    self.entries[offset + base + fill] =
                        VlcEntry { value: symbol, length: length as u8, sub_bits: 0 };
                }
            } else {
                let rest = length - bits;
                let prefix = (code >> rest) as usize;
                let mask = if rest >= 32 { u32::MAX } else { (1u32 << rest) - 1 };
                longer.entry(prefix).or_default().push((code & mask, rest, symbol));
            }
        }
        for (prefix, group) in longer {
            let max_len = group.iter().map(|x| x.1).max().unwrap_or(1);
            let sub = max_len.min(8);
            let at = self.build(&group, sub);
            self.entries[offset + prefix] =
                VlcEntry { value: at as i32, length: 0, sub_bits: sub as u8 };
        }
        offset
    }

    #[inline]
    pub fn read(&self, r: &mut WmvBitReader<'_>) -> Option<i32> {
        let mut offset = 0usize;
        let mut bits = self.root_bits;
        loop {
            let e = self.entries[offset + r.peek(bits) as usize];
            if e.length > 0 {
                r.skip(e.length as usize);
                return Some(e.value);
            }
            if e.sub_bits == 0 {
                return None;
            }
            r.skip(bits);
            offset = e.value as usize;
            bits = e.sub_bits as usize;
        }
    }
}

/// Flat single-lookup table for short variable-length bitstring codes.
pub struct ShortVlc {
    width: usize,
    table: Vec<i32>,
}

impl ShortVlc {
    pub fn new(codes: &[(&str, i32)]) -> Self {
        let mut parsed = Vec::with_capacity(codes.len());
        let mut width = 1usize;
        for &(pattern, value) in codes {
            let mut bits = 0u32;
            let mut len = 0usize;
            for b in pattern.bytes() {
                if b == b'0' || b == b'1' {
                    bits = (bits << 1) | u32::from(b == b'1');
                    len += 1;
                }
            }
            width = width.max(len);
            parsed.push((bits, len, value));
        }
        let mut table = vec![0i32; 1usize << width];
        for (code, len, value) in parsed {
            let shift = width - len;
            let entry = (value << 8) | (len as i32);
            for fill in 0..(1usize << shift) {
                table[((code as usize) << shift) | fill] = entry;
            }
        }
        Self { width, table }
    }

    #[inline]
    pub fn read(&self, r: &mut WmvBitReader<'_>) -> Option<i32> {
        let entry = self.table[r.peek(self.width) as usize];
        let length = (entry & 0xFF) as usize;
        if length == 0 {
            return None;
        }
        r.skip(length);
        Some(entry >> 8)
    }
}
