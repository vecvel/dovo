//! Opus range decoder (RFC 6716 section 4.1).

pub struct OpusRangeDecoder<'a> {
    buffer: &'a [u8],
    pub storage: usize,
    front_offset: usize,
    back_offset: usize,
    back_window: u32,
    back_bits: usize,
    pub total_bits: isize,
    pub range: u32,
    value: u32,
    remainder: u32,
    scale: u32,
    pub failed: bool,
}

impl<'a> OpusRangeDecoder<'a> {
    pub fn new(buffer: &'a [u8]) -> Self {
        let storage = buffer.len();
        let remainder = if storage > 0 { buffer[0] as u32 } else { 0 };
        let front_offset = usize::from(storage > 0);
        let mut rd = Self {
            buffer,
            storage,
            front_offset,
            back_offset: 0,
            back_window: 0,
            back_bits: 0,
            total_bits: 33 - 24,
            range: 128,
            value: 127 - (remainder >> 1),
            remainder,
            scale: 0,
            failed: false,
        };
        rd.normalize();
        rd
    }

    #[inline]
    fn next_byte(&mut self) -> u32 {
        if self.front_offset >= self.storage {
            return 0;
        }
        let b = self.buffer[self.front_offset] as u32;
        self.front_offset += 1;
        b
    }

    #[inline]
    fn next_back_byte(&mut self) -> u32 {
        if self.back_offset >= self.storage {
            return 0;
        }
        self.back_offset += 1;
        self.buffer[self.storage - self.back_offset] as u32
    }

    #[inline]
    fn normalize(&mut self) {
        while self.range <= (1 << 23) {
            self.total_bits += 8;
            self.range <<= 8;
            let symbol = self.remainder;
            self.remainder = self.next_byte();
            let bits = ((symbol << 8) | self.remainder) >> 1;
            self.value = ((self.value << 8).wrapping_add(255 & !bits)) & 0x7FFF_FFFF;
        }
    }

    #[inline]
    pub fn decode(&mut self, total: u32) -> u32 {
        self.scale = self.range / total;
        let s = self.value / self.scale;
        total - (s + 1).min(total)
    }

    #[inline]
    pub fn decode_binary(&mut self, bits: usize) -> u32 {
        self.scale = self.range >> bits;
        let s = self.value / self.scale;
        let total = 1u32 << bits;
        total - (s + 1).min(total)
    }

    #[inline]
    pub fn update(&mut self, low: u32, high: u32, total: u32) {
        let s = self.scale.wrapping_mul(total.wrapping_sub(high));
        self.value = self.value.wrapping_sub(s);
        self.range = if low > 0 {
            self.scale.wrapping_mul(high.wrapping_sub(low))
        } else {
            self.range.wrapping_sub(s)
        };
        self.normalize();
    }

    #[inline]
    pub fn bit(&mut self, logp: usize) -> bool {
        let s = self.range >> logp;
        let one = self.value < s;
        if !one {
            self.value -= s;
        }
        self.range = if one { s } else { self.range - s };
        self.normalize();
        one
    }

    #[inline]
    pub fn icdf(&mut self, table: &[u8], bits: usize) -> usize {
        let mut s = self.range;
        let d = self.value;
        let r = s >> bits;
        let mut symbol = 0usize;
        let mut t;
        loop {
            t = s;
            s = r.wrapping_mul(table[symbol] as u32);
            if d >= s {
                break;
            }
            symbol += 1;
        }
        self.value = d.wrapping_sub(s);
        self.range = t.wrapping_sub(s);
        self.normalize();
        symbol
    }

    #[inline]
    pub fn uniform(&mut self, total: u32) -> u32 {
        let top = total - 1;
        let mut bits = (32 - top.leading_zeros()) as usize;
        if bits > 8 {
            bits -= 8;
            let ft = (top >> bits) + 1;
            let s = self.decode(ft);
            self.update(s, s + 1, ft);
            let t = (s << bits) | self.raw_bits(bits);
            if t <= top {
                return t;
            }
            self.failed = true;
            return top;
        }
        let s = self.decode(total);
        self.update(s, s + 1, total);
        s
    }

    #[inline]
    pub fn raw_bits(&mut self, count: usize) -> u32 {
        let mut window = self.back_window;
        let mut available = self.back_bits;
        if available < count {
            loop {
                window |= self.next_back_byte().wrapping_shl(available as u32);
                available += 8;
                if available > 24 {
                    break;
                }
            }
        }
        let mask = 1u32.wrapping_shl(count as u32).wrapping_sub(1);
        let result = window & mask;
        self.back_window = window.wrapping_shr(count as u32);
        self.back_bits = available - count;
        self.total_bits += count as isize;
        result
    }

    #[inline]
    pub fn tell(&self) -> isize {
        self.total_bits - (32 - self.range.leading_zeros() as isize)
    }

    #[inline]
    pub fn tell_fraction(&self) -> isize {
        let mut lg = (32 - self.range.leading_zeros()) as isize;
        let mut r = self.range >> (lg - 16);
        for _ in 0..3 {
            r = (r.wrapping_mul(r)) >> 15;
            let b = r >> 16;
            lg = (lg << 1) | b as isize;
            r >>= b;
        }
        (self.total_bits << 3) - lg
    }

    #[inline]
    pub fn skip_to_end(&mut self, bits: isize) {
        self.total_bits += bits - self.tell();
    }
}
