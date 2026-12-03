//! Entropy readers shared by VP8 and VP9: boolean arithmetic decoder (`BoolDecoder`) and
//! MSB-first uncompressed header bit reader (`BitReader`).

/// Binary arithmetic decoder (RFC 6386 section 7 / VP9 section 9.2).
/// Reading past the end of the data yields zero bits.
#[derive(Clone)]
pub struct BoolDecoder<'a> {
    value: u64,
    /// Number of valid stream bits at the top of `value` (or `>= 1 << 29` once EOF was hit).
    bits: i32,
    range: u32,
    data: &'a [u8],
    pos: usize,
    /// Stream bits still in the window when the data ran out.
    spare: i32,
}

impl<'a> BoolDecoder<'a> {
    /// Creates a reader over `data` (VP8 initialisation: no marker bit).
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        let mut r = Self {
            value: 0,
            bits: 0,
            range: 255,
            data,
            pos: 0,
            spare: 0,
        };
        r.refill();
        r
    }

    /// VP9 `init_bool(sz)`: initialises and consumes the marker bit.
    /// Returns `None` when empty or when the marker bit is set (corrupt partition).
    #[inline]
    pub fn vp9(data: &'a [u8]) -> Option<Self> {
        if data.is_empty() {
            return None;
        }
        let mut reader = Self::new(data);
        if reader.read(128) {
            None
        } else {
            Some(reader)
        }
    }

    /// An empty reader yielding only zero bits.
    #[inline]
    pub fn empty() -> Self {
        Self::new(&[])
    }

    #[inline(always)]
    fn refill(&mut self) {
        let rem = self.data.len() - self.pos;
        if rem >= 8 {
            let raw = u64::from_be_bytes(self.data[self.pos..self.pos + 8].try_into().unwrap());
            self.value |= raw >> (self.bits as u32);
            let take = ((64 - self.bits) >> 3) as usize;
            self.pos += take;
            self.bits += (take as i32) << 3;
        } else {
            while self.bits <= 56 {
                if self.pos < self.data.len() {
                    self.value |= (self.data[self.pos] as u64) << ((56 - self.bits) as u32);
                    self.pos += 1;
                    self.bits += 8;
                } else {
                    // Past the end: only zero bits follow, so never refill again.
                    self.spare = self.bits;
                    self.bits = 1 << 30;
                    return;
                }
            }
        }
    }

    /// How many bits the reads so far took beyond the end of the data.
    #[inline]
    pub fn overrun_bits(&self) -> i32 {
        if self.bits >= (1 << 29) {
            ((1 << 30) - self.bits - self.spare).max(0)
        } else {
            0
        }
    }

    /// Whether reads ran clearly past the end of the data (damage).
    #[inline]
    pub fn overran(&self) -> bool {
        self.overrun_bits() > 64
    }

    /// `read_bool(p)`: one bool whose probability of being 0 is `prob / 256`.
    #[inline(always)]
    pub fn read(&mut self, prob: u8) -> bool {
        if self.bits < 16 {
            self.refill();
        }
        let split = 1u32.wrapping_add(((self.range.wrapping_sub(1)).wrapping_mul(prob as u32)) >> 8);
        let big_split = (split as u64) << 56;
        let bit = if self.value >= big_split {
            self.range = self.range.wrapping_sub(split);
            self.value = self.value.wrapping_sub(big_split);
            true
        } else {
            self.range = split;
            false
        };
        let shift = self.range.leading_zeros() as i32 - 24;
        self.range <<= shift as u32;
        self.value <<= shift as u32;
        self.bits = self.bits.wrapping_sub(shift);
        bit
    }

    /// An equiprobable bit.
    #[inline(always)]
    pub fn bit(&mut self) -> i32 {
        if self.read(128) { 1 } else { 0 }
    }

    /// `L(n)`: an n-bit unsigned literal, most significant bit first.
    #[inline(always)]
    pub fn literal(&mut self, n: usize) -> i32 {
        let mut v = 0i32;
        for _ in 0..n {
            v = (v << 1) | self.bit();
        }
        v
    }

    /// A tree-coded value: `tree` holds pairs of entries, positive ones index the next pair and
    /// non-positive ones are negated leaf values; `probs[i >> 1]` is the probability at node `i`.
    #[inline(always)]
    pub fn tree(&mut self, tree: &[i8], probs: &[u8]) -> i32 {
        self.tree_from(tree, probs, 0)
    }

    /// Like `tree`, starting at node index `start`.
    #[inline(always)]
    pub fn tree_from(&mut self, tree: &[i8], probs: &[u8], start: usize) -> i32 {
        let mut i = start as i32;
        loop {
            let idx = (i as usize) >> 1;
            let branch = if self.read(probs[idx]) { 1 } else { 0 };
            i = tree[(i as usize) + branch] as i32;
            if i <= 0 {
                return -i;
            }
        }
    }
}

/// MSB-first bit reader (VP9 `f(n)` and `s(n)` descriptors).
pub struct BitReader<'a> {
    data: &'a [u8],
    /// Current bit offset.
    pub position: usize,
}

impl<'a> BitReader<'a> {
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, position: 0 }
    }

    /// True when a read went past the end of the data.
    #[inline]
    pub fn overrun(&self) -> bool {
        self.position > self.data.len() * 8
    }

    #[inline]
    pub fn byte_position(&self) -> usize {
        (self.position + 7) >> 3
    }

    #[inline]
    pub fn f(&mut self, n: usize) -> i32 {
        let mut v = 0i32;
        for _ in 0..n {
            let byte = self.position >> 3;
            let b = if byte < self.data.len() {
                ((self.data[byte] >> (7 - (self.position & 7))) & 1) as i32
            } else {
                0
            };
            v = (v << 1) | b;
            self.position += 1;
        }
        v
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.f(1) == 1
    }

    /// `s(n)`: n bits of magnitude followed by a sign bit.
    #[inline]
    pub fn s(&mut self, n: usize) -> i32 {
        let v = self.f(n);
        if self.f(1) == 1 { -v } else { v }
    }

    #[inline]
    pub fn byte_align(&mut self) {
        self.position = (self.position + 7) & !7;
    }
}
