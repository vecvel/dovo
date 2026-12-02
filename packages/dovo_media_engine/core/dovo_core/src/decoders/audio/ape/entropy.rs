//! Monkey's Audio entropy decoding across all three generations:
//!
//! - before 3.86: adaptive Rice codes in an MSB-first bitstream with a running/sliding sum;
//! - 3.86 to 3.89: adaptive Rice codes with single-step `k` updates (and wide-prefix stepping from 3.89);
//! - from 3.90: a 32-bit range coder with a fixed 22-entry cumulative model and escape coding
//!   (`k - 1` raw bits for 3.90–3.98, pivot division for 3.99).

use super::tables::{CUMULATIVE_BEFORE_398, CUMULATIVE_FROM_398};

/// A frame's little-endian 32-bit words byte-swapped into coding order, with zero tail padding.
pub struct ApeFrameBytes {
    buf: Vec<u8>,
    count: usize,
}

impl ApeFrameBytes {
    pub const PADDING: usize = 32;

    pub fn new() -> Self {
        Self {
            buf: vec![0u8; (1 << 16) + Self::PADDING],
            count: 0,
        }
    }

    #[inline]
    pub fn count(&self) -> usize {
        self.count
    }

    /// Loads whole 32-bit words from `payload`, byte-swapped to big-endian coding order, followed
    /// by `tail` zero bytes that still count as coded data (pre-3.95 streams may read slightly
    /// past their last word) and `PADDING` guard zeros.
    pub fn load(&mut self, payload: &[u8], tail: usize) {
        let words = payload.len() / 4;
        let total = words * 4 + tail;
        let needed = total + Self::PADDING;
        if self.buf.len() < needed {
            let grown = needed.max(self.buf.len() * 2);
            self.buf.resize(grown, 0);
        }
        for w in 0..words {
            let o = w * 4;
            let b0 = payload[o];
            let b1 = payload[o + 1];
            let b2 = payload[o + 2];
            let b3 = payload[o + 3];
            self.buf[o] = b3;
            self.buf[o + 1] = b2;
            self.buf[o + 2] = b1;
            self.buf[o + 3] = b0;
        }
        self.buf[words * 4..needed].fill(0);
        self.count = total;
    }

    /// Reads one big-endian 32-bit word at `byte` from the swapped frame buffer.
    #[inline]
    pub fn word_be(&self, byte: usize) -> u32 {
        u32::from_be_bytes([
            self.buf[byte],
            self.buf[byte + 1],
            self.buf[byte + 2],
            self.buf[byte + 3],
        ])
    }

    #[inline]
    fn slice(&self) -> &[u8] {
        &self.buf[..self.count + Self::PADDING]
    }
}

impl Default for ApeFrameBytes {
    fn default() -> Self {
        Self::new()
    }
}

/// MSB-first bit reader over `ApeFrameBytes` (streams before 3.90).
pub struct ApeBitReader<'a> {
    buf: &'a [u8],
    limit: isize,
    last_load: usize,
    position: usize,
}

impl<'a> ApeBitReader<'a> {
    pub fn new(bytes: &'a ApeFrameBytes, bit: usize) -> Self {
        let count = bytes.count();
        Self {
            buf: bytes.slice(),
            limit: (count * 8) as isize,
            last_load: count + ApeFrameBytes::PADDING - 8,
            position: bit,
        }
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.limit - self.position as isize
    }

    /// The next 32 bits without advancing (zeros past the buffer).
    #[inline]
    pub fn peek32(&self) -> u32 {
        let byte = self.position >> 3;
        if byte > self.last_load {
            return 0;
        }
        let w = u64::from_be_bytes([
            self.buf[byte],
            self.buf[byte + 1],
            self.buf[byte + 2],
            self.buf[byte + 3],
            self.buf[byte + 4],
            self.buf[byte + 5],
            self.buf[byte + 6],
            self.buf[byte + 7],
        ]);
        ((w << (self.position & 7)) >> 32) as u32
    }

    /// Reads `n` bits (0..=32).
    #[inline]
    pub fn read(&mut self, n: usize) -> u32 {
        if n == 0 || n > 32 {
            return 0;
        }
        let v = self.peek32() >> (32 - n);
        self.position += n;
        v
    }

    /// Counts leading zeros up to and consuming a terminating 1 bit, bounded by the data end.
    #[inline]
    pub fn unary(&mut self) -> u32 {
        let room = self.bits_left();
        let mut count: isize = 0;
        while count < room {
            let zeros = self.peek32().leading_zeros() as isize;
            if count + zeros >= room {
                self.position += (room - count) as usize;
                return room as u32;
            }
            if zeros < 32 {
                self.position += (zeros + 1) as usize;
                return (count + zeros) as u32;
            }
            self.position += 32;
            count += 32;
        }
        count.max(0) as u32
    }
}

/// 32-bit range decoder used by Monkey's Audio streams from 3.90 onward.
pub struct ApeRangeReader<'a> {
    buf: &'a [u8],
    end: usize,
    position: usize,
    low: u32,
    range: u32,
    step: u32,
    window: u32,
    pub failed: bool,
}

impl<'a> ApeRangeReader<'a> {
    pub fn new(bytes: &'a ApeFrameBytes, at: usize) -> Self {
        Self {
            buf: bytes.slice(),
            end: bytes.count(),
            position: at,
            low: 0,
            range: 0,
            step: 1,
            window: 0,
            failed: false,
        }
    }

    /// Starts (or restarts) range decoding at the current byte position.
    pub fn begin(&mut self) {
        self.window = if self.position < self.buf.len() {
            self.buf[self.position] as u32
        } else {
            0
        };
        self.position += 1;
        self.low = self.window >> 1;
        self.range = 1 << 7;
    }

    /// Steps back one byte (3.90–3.92 channel restart).
    pub fn rewind(&mut self) {
        self.position = self.position.saturating_sub(1);
    }

    #[inline]
    pub fn refill(&mut self) {
        if self.range == 0 {
            self.failed = true;
            return;
        }
        while self.range <= (1 << 23) {
            self.window = self.window.wrapping_shl(8);
            if self.position < self.end {
                self.window |= self.buf[self.position] as u32;
                self.position += 1;
            } else {
                self.failed = true;
            }
            self.low = self.low.wrapping_shl(8) | ((self.window >> 1) & 0xFF);
            self.range = self.range.wrapping_shl(8);
        }
    }

    /// Locates the value among `2^shift` equal partitions.
    #[inline]
    fn part_shift(&mut self, shift: u32) -> u32 {
        self.refill();
        self.step = self.range >> shift;
        if self.step == 0 {
            self.failed = true;
            return 0;
        }
        self.low / self.step
    }

    /// Locates the value among `total` equal partitions.
    #[inline]
    fn part_of(&mut self, total: u32) -> u32 {
        self.refill();
        if total == 0 {
            self.failed = true;
            return 0;
        }
        self.step = self.range / total;
        if self.step == 0 {
            self.failed = true;
            return 0;
        }
        self.low / self.step
    }

    /// Narrows the interval to the symbol covering `width` parts starting at `below`.
    #[inline]
    fn take(&mut self, width: u32, below: u32) {
        self.low = self.low.wrapping_sub(self.step.wrapping_mul(below));
        self.range = self.step.wrapping_mul(width);
    }

    /// Reads `n` uniformly coded bits (`n <= 23`).
    #[inline]
    fn bits(&mut self, n: u32) -> u32 {
        let v = self.part_shift(n);
        self.take(1, v);
        v
    }

    /// Reads a quotient from a 22-entry cumulative model. Values at or above the model's top map
    /// one-to-one onto symbols up to the escape at 65535.
    #[inline]
    fn quotient(&mut self, cumulative: &[u32; MODEL_SIZE]) -> u32 {
        let f = self.part_shift(16);
        let top = cumulative[MODEL_SIZE - 1];
        if f >= top {
            self.take(1, f);
            if f > 0xFFFF {
                self.failed = true;
            }
            return f.wrapping_sub(top).wrapping_add((MODEL_SIZE - 1) as u32);
        }
        let mut s = 0usize;
        while cumulative[s + 1] <= f {
            s += 1;
        }
        self.take(cumulative[s + 1].wrapping_sub(cumulative[s]), cumulative[s]);
        s as u32
    }
}

/// Number of entries in each cumulative range-coder model.
pub const MODEL_SIZE: usize = 22;

/// Escape quotient signalling a wide remainder (mapped from 0xFFFF).
const ESCAPE: u32 = (MODEL_SIZE as u32 - 1) + 0xFFFF - CUMULATIVE_FROM_398[MODEL_SIZE - 1];

/// One channel's adaptive Rice state: parameter `k` and running sum.
#[derive(Clone, Copy)]
struct ApeRiceTracker {
    k: u32,
    sum: u32,
}

impl Default for ApeRiceTracker {
    fn default() -> Self {
        Self { k: 10, sum: 1 << 14 }
    }
}

/// Entropy state for one frame (retained across runs within a 3.93+ frame).
pub struct ApeEntropy<'a> {
    version: u16,
    bits: ApeBitReader<'a>,
    range: ApeRangeReader<'a>,
    first: ApeRiceTracker,
    second: ApeRiceTracker,
    pub failed: bool,
}

impl<'a> ApeEntropy<'a> {
    pub fn new(version: u16, bits: ApeBitReader<'a>, range: ApeRangeReader<'a>) -> Self {
        Self {
            version,
            bits,
            range,
            first: ApeRiceTracker::default(),
            second: ApeRiceTracker::default(),
            failed: false,
        }
    }

    #[inline]
    fn fold(x: u32) -> i32 {
        (((x >> 1) ^ (x & 1).wrapping_sub(1)).wrapping_add(1)) as i32
    }

    /// Bit length of `x` (0 for 0).
    #[inline]
    fn width(x: u32) -> u32 {
        32 - x.leading_zeros()
    }

    // --- Range-coded residuals (3.90+) ---

    /// 3.99 value: quotient times pivot plus remainder below pivot.
    #[inline]
    fn pivot_value(
        r: &mut ApeRangeReader<'_>,
        rice: &mut ApeRiceTracker,
        model: &[u32; MODEL_SIZE],
    ) -> i32 {
        let pivot = (rice.sum >> 5).max(1);
        let mut q = r.quotient(model);
        if q == ESCAPE {
            q = (r.bits(16) << 16) | r.bits(16);
        }
        let rest = if pivot < 0x10000 {
            let v = r.part_of(pivot);
            r.take(1, v);
            v
        } else {
            let mut high = pivot;
            let mut shift = 0u32;
            while (high & !0xFFFF) != 0 {
                high >>= 1;
                shift += 1;
            }
            let top = r.part_of(high + 1);
            r.take(1, top);
            let bottom = r.part_of(1u32 << shift);
            r.take(1, bottom);
            top.wrapping_shl(shift).wrapping_add(bottom)
        };
        let x = rest.wrapping_add(q.wrapping_mul(pivot));
        rice.sum = rice
            .sum
            .wrapping_add(x.wrapping_add(1) >> 1)
            .wrapping_sub(rice.sum.wrapping_add(16) >> 5);
        Self::fold(x)
    }

    /// 3.90–3.98 value: quotient plus `k - 1` raw bits (or an escaped bit width).
    #[inline]
    fn shift_value(
        r: &mut ApeRangeReader<'_>,
        rice: &mut ApeRiceTracker,
        model: &[u32; MODEL_SIZE],
        split_wide: bool,
    ) -> i32 {
        let mut q = r.quotient(model);
        let n = if q == ESCAPE {
            q = 0;
            r.bits(5)
        } else {
            rice.k.saturating_sub(1)
        };
        let mut x = if n <= 16 || !split_wide {
            if n > 23 {
                r.failed = true;
                return 0;
            }
            r.bits(n)
        } else {
            let lo = r.bits(16);
            let hi = r.bits(n - 16);
            lo | (hi << 16)
        };
        x = x.wrapping_add(q.wrapping_shl(n));
        rice.sum = rice
            .sum
            .wrapping_add(x.wrapping_add(1) >> 1)
            .wrapping_sub(rice.sum.wrapping_add(16) >> 5);
        if rice.sum < if rice.k != 0 { 1u32 << (rice.k + 4) } else { 0 } {
            rice.k -= 1;
        } else if rice.k < 24 && rice.sum >= (1u32 << (rice.k + 5)) {
            rice.k += 1;
        }
        Self::fold(x)
    }

    /// Decodes `a.len()` residuals per channel from a 3.90+ range-coded stream.
    pub fn decode_range(&mut self, a: &mut [i32], b: Option<&mut [i32]>) {
        if self.version >= 3990 {
            let model = &CUMULATIVE_FROM_398;
            if let Some(b) = b {
                for (ai, bi) in a.iter_mut().zip(b.iter_mut()) {
                    *ai = Self::pivot_value(&mut self.range, &mut self.first, model);
                    *bi = Self::pivot_value(&mut self.range, &mut self.second, model);
                }
            } else {
                for ai in a.iter_mut() {
                    *ai = Self::pivot_value(&mut self.range, &mut self.first, model);
                }
            }
        } else {
            let split = self.version >= 3910;
            let model = &CUMULATIVE_BEFORE_398;
            if let Some(b) = b {
                if self.version >= 3930 {
                    for (ai, bi) in a.iter_mut().zip(b.iter_mut()) {
                        *ai = Self::shift_value(&mut self.range, &mut self.first, model, split);
                        *bi = Self::shift_value(&mut self.range, &mut self.second, model, split);
                    }
                } else {
                    for ai in a.iter_mut() {
                        *ai = Self::shift_value(&mut self.range, &mut self.first, model, split);
                    }
                    // 3.90–3.92: the second channel restarts the coder one byte back.
                    self.range.refill();
                    self.range.rewind();
                    self.range.begin();
                    for bi in b.iter_mut() {
                        *bi = Self::shift_value(&mut self.range, &mut self.second, model, split);
                    }
                }
            } else {
                for ai in a.iter_mut() {
                    *ai = Self::shift_value(&mut self.range, &mut self.first, model, split);
                }
            }
        }
        if self.range.failed {
            self.failed = true;
        }
    }

    // --- Rice-coded residuals (before 3.90) ---

    /// Decodes `a.len()` residuals per channel, first channel then second.
    pub fn decode_rice(&mut self, a: &mut [i32], b: Option<&mut [i32]>) {
        if self.version < 3860 {
            if !self.run_from_sums(a) {
                self.failed = true;
                return;
            }
            if let Some(b) = b
                && !self.run_from_sums(b)
            {
                self.failed = true;
            }
        } else {
            let widen = self.version > 3880;
            for ai in a.iter_mut() {
                *ai = Self::step_value(&mut self.bits, &mut self.first, widen, &mut self.failed);
            }
            if let Some(b) = b {
                for bi in b.iter_mut() {
                    *bi = Self::step_value(
                        &mut self.bits,
                        &mut self.second,
                        widen,
                        &mut self.failed,
                    );
                }
            }
        }
    }

    /// 3.86–3.89 value: unary quotient, `k` raw bits, then single-step `k` update.
    #[inline]
    fn step_value(
        r: &mut ApeBitReader<'_>,
        rice: &mut ApeRiceTracker,
        widen: bool,
        failed: &mut bool,
    ) -> i32 {
        let mut q = r.unary();
        if widen && q >= 16 {
            rice.k = rice.k.wrapping_add(4 * (q / 16));
            q %= 16;
        }
        let x = if rice.k == 0 {
            q
        } else if rice.k <= 25 {
            q.wrapping_shl(rice.k).wrapping_add(r.read(rice.k as usize))
        } else {
            *failed = true;
            return 0;
        };
        rice.sum = rice
            .sum
            .wrapping_add(x)
            .wrapping_sub(rice.sum.wrapping_add(8) >> 4);
        if rice.sum < if rice.k != 0 { 1u32 << (rice.k + 4) } else { 0 } {
            rice.k -= 1;
        } else if rice.k < 24 && rice.sum >= (1u32 << (rice.k + 5)) {
            rice.k += 1;
        }
        Self::fold(x)
    }

    /// Pre-3.86 code: unary quotient and `k` raw bits.
    #[inline]
    fn code(r: &mut ApeBitReader<'_>, k: u32) -> u32 {
        let q = r.unary();
        if k > 0 {
            q.wrapping_shl(k) | r.read(k as usize)
        } else {
            q
        }
    }

    /// Decodes one channel's run of pre-3.86 values; returns `false` on a broken stream.
    fn run_from_sums(&mut self, out: &mut [i32]) -> bool {
        let n = out.len();
        let mut sum: u32 = 0;
        let mut i = 0usize;
        // First five values use a fixed 10-bit remainder.
        while i < n.min(5) {
            let v = Self::code(&mut self.bits, 10);
            out[i] = v as i32;
            sum = sum.wrapping_add(v);
            i += 1;
        }
        if n > 5 {
            // Up to 64: remainder width follows the running mean.
            let mut k = Self::width(sum / 10);
            if k >= 24 {
                return false;
            }
            while i < n.min(64) {
                let v = Self::code(&mut self.bits, k);
                out[i] = v as i32;
                sum = sum.wrapping_add(v);
                k = Self::width(sum / ((i + 1) * 2) as u32);
                if k >= 24 {
                    return false;
                }
                i += 1;
            }
            if n > 64 {
                // Sliding sum over the last 64 values with hysteresis bounds.
                k = Self::width(sum >> 7);
                if k > 24 {
                    return false;
                }
                let mut upper = 1u32 << (k + 7);
                let mut lower = if k != 0 { 1u32 << (k + 6) } else { 0 };
                while i < n {
                    if self.bits.bits_left() < 1 {
                        return false;
                    }
                    let v = Self::code(&mut self.bits, k);
                    out[i] = v as i32;
                    sum = sum.wrapping_add(v).wrapping_sub(out[i - 64] as u32);
                    while sum < lower {
                        k -= 1;
                        lower = if k != 0 { lower >> 1 } else { 0 };
                        upper >>= 1;
                    }
                    while sum >= upper {
                        k += 1;
                        if k > 24 {
                            return false;
                        }
                        upper <<= 1;
                        lower = if lower != 0 { lower << 1 } else { 128 };
                    }
                    i += 1;
                }
            }
        }
        for slot in out.iter_mut() {
            let v = *slot;
            *slot = ((v >> 1) ^ ((v & 1).wrapping_sub(1))).wrapping_add(1);
        }
        true
    }
}
