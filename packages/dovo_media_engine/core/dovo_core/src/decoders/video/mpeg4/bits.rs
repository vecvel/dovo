//! Bit-level reading for the MPEG-4 Part 2 / H.263 decoder: a big-endian bit reader over a
//! zero-padded packet buffer and start-code scanning.

use crate::decoders::video::mpeg4::tables::M4vVlc;

/// Zero padding bytes appended after every loaded packet so 64-bit unaligned loads never overrun.
pub const PACKET_PADDING: usize = 16;

/// A reusable packet copy with trailing zero padding.
pub struct M4vPacketBuffer {
    pub bytes: Vec<u8>,
    pub count: usize,
}

impl Default for M4vPacketBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl M4vPacketBuffer {
    pub fn new() -> Self {
        Self {
            bytes: vec![0u8; 64 * 1024 + PACKET_PADDING],
            count: 0,
        }
    }

    pub fn load(&mut self, data: &[u8]) {
        self.count = data.len();
        let needed = self.count + PACKET_PADDING;
        if self.bytes.len() < needed {
            let new_cap = needed.max(self.bytes.len() * 2);
            self.bytes.resize(new_cap, 0);
        }
        self.bytes[..self.count].copy_from_slice(data);
        self.bytes[self.count..self.count + PACKET_PADDING].fill(0);
    }

    /// Offsets of the bytes immediately after each `0x000001` start-code prefix.
    pub fn start_codes(&self, from: usize, to: Option<usize>) -> Vec<usize> {
        let mut out = Vec::new();
        self.start_codes_into(from, to, &mut out);
        out
    }

    /// Appends offsets of the bytes immediately after each `0x000001` start-code prefix into `out`.
    pub fn start_codes_into(&self, from: usize, to: Option<usize>, out: &mut Vec<usize>) {
        out.clear();
        let end = to.unwrap_or(self.count).min(self.count);
        let mut i = from;
        while i + 3 <= end {
            if self.bytes[i + 2] > 1 {
                i += 3;
            } else if self.bytes[i] == 0 && self.bytes[i + 1] == 0 && self.bytes[i + 2] == 1 {
                out.push(i + 3);
                i += 3;
            } else {
                i += 1;
            }
        }
    }

    /// Whether 23 zero bits (a start-code prefix or stuffing before one) begin at byte `i`.
    #[inline]
    pub fn start_code_at(&self, i: usize) -> bool {
        i + 2 < self.count && self.bytes[i] == 0 && self.bytes[i + 1] == 0 && self.bytes[i + 2] < 2
    }

    #[inline]
    pub fn reader(&self, from_byte: usize, to_byte: Option<usize>) -> M4vBitReader<'_> {
        M4vBitReader::new(self, from_byte, to_byte)
    }
}

/// Big-endian bit reader over `[from_byte, to_byte)` of a padded packet buffer.
/// Reading past `end_bit` yields zeros and sets `overrun() == true`.
#[derive(Clone, Copy)]
pub struct M4vBitReader<'a> {
    bytes: &'a [u8],
    pub end_bit: isize,
    pub position: isize,
}

impl<'a> M4vBitReader<'a> {
    #[inline]
    pub fn new(buffer: &'a M4vPacketBuffer, from_byte: usize, to_byte: Option<usize>) -> Self {
        let end = to_byte.unwrap_or(buffer.count).min(buffer.count);
        Self {
            bytes: &buffer.bytes,
            end_bit: (end * 8) as isize,
            position: (from_byte * 8) as isize,
        }
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.end_bit - self.position
    }

    #[inline]
    pub fn overrun(&self) -> bool {
        self.position > self.end_bit
    }

    /// The next `n` bits (`0 <= n <= 32`) without advancing; zeros past the end of the data.
    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let pos = self.position.max(0) as usize;
        let byte = pos >> 3;
        if byte >= ((self.end_bit.max(0) as usize) >> 3) + 8 || byte + 8 > self.bytes.len() {
            return 0;
        }
        let b = &self.bytes[byte..byte + 8];
        let raw = u64::from_be_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
        ((raw << (pos & 7)) >> (64 - n)) as u32
    }

    #[inline]
    pub fn skip(&mut self, n: isize) {
        self.position += n;
    }

    #[inline]
    pub fn read(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n) as i32;
        self.position += n as isize;
        v
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.read(1) == 1
    }

    /// Skips one marker bit (damaged streams still decode if the marker bit is wrong).
    #[inline]
    pub fn marker(&mut self) {
        self.position += 1;
    }

    #[inline]
    pub fn align_to_byte(&mut self) {
        self.position = (self.position + 7) & !7;
    }

    #[inline]
    pub fn seek(&mut self, bit: isize) {
        self.position = bit;
    }

    /// MPEG-4 `next_start_code` alignment: a 0 bit followed by 1 bits to the byte boundary.
    #[inline]
    pub fn skip_stuffing(&mut self) {
        self.position += 1;
        self.align_to_byte();
    }

    /// Whether the next bits are a resync marker of `length` bits (`length - 1` zeros then a 1)
    /// after byte-alignment stuffing (a 0 then ones).
    pub fn at_resync_marker(&self, length: usize) -> bool {
        let mut r = *self;
        let stuffing = 8 - ((r.position.max(0) as usize) & 7);
        let s = r.peek(stuffing);
        if s != (1u32 << (stuffing - 1)) - 1 {
            return false;
        }
        r.skip(stuffing as isize);
        r.bits_left() >= length as isize && r.peek(length) == 1
    }

    /// Moves to the next byte-aligned position holding a resync marker of `length` bits.
    pub fn find_resync_marker(&mut self, length: usize) -> bool {
        let mut byte = ((self.position + 7) >> 3).max(0) as usize;
        while ((byte * 8 + length) as isize) <= self.end_bit {
            let mut probe = *self;
            probe.position = (byte * 8) as isize;
            if probe.peek(length) == 1 {
                self.position = (byte * 8) as isize;
                return true;
            }
            byte += 1;
        }
        false
    }

    #[inline]
    pub fn vlc(&mut self, table: &M4vVlc) -> Option<i32> {
        table.read(self)
    }
}
