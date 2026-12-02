//! Fast little-endian (LSB-first) bitstream reader for WavPack entropy and extended data.

/// Maximum consecutive 1-bits before escaping to a length-prefixed value.
pub const MAX_UNARY_ONES: u32 = 16;

/// LSB-first bitstream reader over a byte slice with a 64-bit shift register.
///
/// Reading past the end of the slice sets `exhausted` and yields zero bits (never panics).
pub struct WvBits<'a> {
    data: &'a [u8],
    pos: usize,
    acc: u64,
    bits: u32,
    pub exhausted: bool,
}

impl<'a> WvBits<'a> {
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        let mut s = Self {
            data,
            pos: 0,
            acc: 0,
            bits: 0,
            exhausted: false,
        };
        s.refill();
        s
    }

    /// Refills the 64-bit accumulator so at least 32 bits are buffered when data remains.
    #[inline(always)]
    fn refill(&mut self) {
        if self.bits >= 32 {
            return;
        }
        let rem = self.data.len().saturating_sub(self.pos);
        if rem >= 4 {
            let word = u32::from_le_bytes([
                self.data[self.pos],
                self.data[self.pos + 1],
                self.data[self.pos + 2],
                self.data[self.pos + 3],
            ]);
            self.acc |= (word as u64) << self.bits;
            self.pos += 4;
            self.bits += 32;
        } else {
            while self.pos < self.data.len() && self.bits <= 56 {
                self.acc |= (self.data[self.pos] as u64) << self.bits;
                self.pos += 1;
                self.bits += 8;
            }
        }
    }

    /// Reads one bit (0 or 1).
    #[inline(always)]
    pub fn read_bit(&mut self) -> u32 {
        if self.bits == 0 {
            self.refill();
            if self.bits == 0 {
                self.exhausted = true;
                return 0;
            }
        }
        let b = (self.acc & 1) as u32;
        self.acc >>= 1;
        self.bits -= 1;
        b
    }

    /// Reads `n` bits (`0..=32`) LSB-first.
    #[inline(always)]
    pub fn read_bits(&mut self, n: u32) -> u32 {
        if n == 0 {
            return 0;
        }
        debug_assert!(n <= 32);
        if self.bits < n {
            self.refill();
            if self.bits < n {
                self.exhausted = true;
                let mask = if n == 32 { u64::MAX >> 32 } else { (1u64 << n) - 1 };
                let val = (self.acc & mask) as u32;
                self.acc = 0;
                self.bits = 0;
                return val;
            }
        }
        let mask = if n == 32 { u64::MAX >> 32 } else { (1u64 << n) - 1 };
        let val = (self.acc & mask) as u32;
        self.acc >>= n;
        self.bits -= n;
        val
    }

    /// Reads a unary count of consecutive 1-bits terminated by a 0-bit (up to `limit` ones).
    ///
    /// Returns `None` if `limit` consecutive 1-bits are seen (including EOF/stream error).
    #[inline(always)]
    pub fn read_unary_ones(&mut self, limit: u32) -> Option<u32> {
        let mut count = 0u32;
        loop {
            if self.bits == 0 {
                self.refill();
                if self.bits == 0 {
                    self.exhausted = true;
                    return None;
                }
            }
            let avail = self.bits;
            let tz = (!self.acc).trailing_zeros().min(avail);
            if tz < avail {
                let total = count + tz;
                if total >= limit {
                    return None;
                }
                // Consume the `tz` ones and the terminating 0-bit.
                let consume = tz + 1;
                self.acc = if consume >= 64 { 0 } else { self.acc >> consume };
                self.bits -= consume;
                return Some(total);
            }
            // All buffered bits were 1.
            count += avail;
            self.acc = 0;
            self.bits = 0;
            if count >= limit {
                return None;
            }
        }
    }

    /// Reads an escaped unary count (used for zero-run lengths and `ones_count >= 16`).
    #[inline]
    pub fn read_escaped_count(&mut self) -> Option<u32> {
        let cbits = self.read_unary_ones(33)?;
        if cbits < 2 {
            Some(cbits)
        } else {
            let extra = self.read_bits(cbits - 1);
            Some(extra | (1u32 << (cbits - 1)))
        }
    }

    /// Reads a truncated-binary unsigned integer in `0..=max_code`.
    #[inline(always)]
    pub fn read_code(&mut self, max_code: u32) -> u32 {
        if max_code < 2 {
            return if max_code == 0 { 0 } else { self.read_bit() };
        }
        let bit_count = 32 - max_code.leading_zeros();
        let extras = (1u64 << bit_count) - (max_code as u64) - 1;
        let extras = extras as u32;

        if self.bits < bit_count {
            self.refill();
        }
        let low_bits = bit_count - 1;
        let low_mask = (1u64 << low_bits) - 1;
        let code = (self.acc & low_mask) as u32;
        if code >= extras {
            if self.bits < bit_count {
                self.exhausted = true;
                let extra_bit = ((self.acc >> low_bits) & 1) as u32;
                self.acc = 0;
                self.bits = 0;
                return (code << 1).wrapping_sub(extras).wrapping_add(extra_bit);
            }
            let extra_bit = ((self.acc >> low_bits) & 1) as u32;
            self.acc >>= bit_count;
            self.bits -= bit_count;
            (code << 1).wrapping_sub(extras).wrapping_add(extra_bit)
        } else {
            if self.bits < low_bits {
                self.exhausted = true;
                self.acc = 0;
                self.bits = 0;
                return code;
            }
            self.acc >>= low_bits;
            self.bits -= low_bits;
            code
        }
    }
}
