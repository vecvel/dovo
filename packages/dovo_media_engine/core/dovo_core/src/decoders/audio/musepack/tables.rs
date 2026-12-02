//! Bitstream reader, Huffman codebooks, combinadic/truncated-binary coders, and requantization
//! tables for Musepack SV7 and SV8.

use std::sync::OnceLock;

/// Number of bits used for first-level Huffman lookup tables.
const LUT_BITS: usize = 8;
const LUT_SIZE: usize = 1 << LUT_BITS;

/// MSB-first bounds-checked bit reader over a byte slice.
///
/// Reading past the end yields zero bits and sets `exhausted` without panicking.
#[derive(Clone, Copy)]
pub struct BitCursor<'a> {
    data: &'a [u8],
    bit_pos: usize,
    bit_limit: usize,
}

impl<'a> BitCursor<'a> {
    #[inline]
    pub fn new(data: &'a [u8], bit_offset: usize) -> Self {
        let bit_limit = data.len() * 8;
        Self { data, bit_pos: bit_offset.min(bit_limit), bit_limit }
    }

    #[inline]
    pub fn bit_pos(&self) -> usize {
        self.bit_pos
    }

    #[inline]
    pub fn bits_remaining(&self) -> usize {
        self.bit_limit.saturating_sub(self.bit_pos)
    }

    #[inline]
    pub fn overrun(&self) -> bool {
        self.bit_pos > self.bit_limit
    }

    /// Peeks the next 16 bits MSB-first (zero-padded past end of buffer).
    #[inline]
    pub fn peek16(&self) -> u16 {
        let byte_idx = self.bit_pos >> 3;
        let bit_in_byte = self.bit_pos & 7;
        let b0 = self.data.get(byte_idx).copied().unwrap_or(0) as u32;
        let b1 = self.data.get(byte_idx + 1).copied().unwrap_or(0) as u32;
        let b2 = self.data.get(byte_idx + 2).copied().unwrap_or(0) as u32;
        let combined = (b0 << 16) | (b1 << 8) | b2;
        ((combined >> (8 - bit_in_byte)) & 0xFFFF) as u16
    }

    /// Peeks `n` bits (`0..=32`) MSB-first without advancing.
    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let byte_idx = self.bit_pos >> 3;
        let shift = self.bit_pos & 7;
        let w = if byte_idx + 8 <= self.data.len() {
            let mut buf = [0u8; 8];
            buf.copy_from_slice(&self.data[byte_idx..byte_idx + 8]);
            u64::from_be_bytes(buf)
        } else {
            let mut acc = 0u64;
            for i in 0..8 {
                let b = self.data.get(byte_idx + i).copied().unwrap_or(0);
                acc = (acc << 8) | b as u64;
            }
            acc
        };
        ((w << shift) >> (64 - n)) as u32
    }

    /// Reads `n` bits (`0..=32`) MSB-first.
    #[inline]
    pub fn read(&mut self, n: usize) -> u32 {
        let v = self.peek(n);
        self.bit_pos = self.bit_pos.saturating_add(n);
        v
    }

    #[inline]
    pub fn read_bit(&mut self) -> bool {
        self.read(1) != 0
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        self.bit_pos = self.bit_pos.saturating_add(n);
    }

    /// Decodes a Golomb-Rice unsigned integer with parameter `k` (`0..=24`):
    /// unary leading zeros terminated by a `1` bit, followed by `k` raw bits.
    pub fn read_golomb(&mut self, k: usize) -> Option<u32> {
        let mut q = 0u32;
        while self.bit_pos < self.bit_limit {
            if self.read_bit() {
                let rem = if k > 0 { self.read(k) } else { 0 };
                return q.checked_shl(k as u32).map(|hi| hi | rem);
            }
            q = q.checked_add(1)?;
            if q > 65_536 {
                return None;
            }
        }
        None
    }

    /// Decodes a truncated binary integer in `0..=max_val` (`max_val <= 32`).
    #[inline]
    pub fn read_log(&mut self, max_val: usize) -> usize {
        if max_val == 0 {
            return 0;
        }
        let outcomes = (max_val + 1) as u32;
        let bits = (32 - (outcomes - 1).leading_zeros()) as usize;
        let cutoff = ((1u32 << bits) - outcomes) as usize;
        let mut val = if bits > 1 { self.read(bits - 1) as usize } else { 0 };
        if val >= cutoff {
            val = ((val << 1) | self.read(1) as usize) - cutoff;
        }
        val
    }

    /// Decodes a `k`-of-`n` combinadic bitmask (`1 <= k <= n/2`, `n <= 32`).
    #[inline]
    pub fn read_enum(&mut self, mut k: usize, mut n: usize) -> u32 {
        if k == 0 || n == 0 || k > 16 || n > 32 || k > n {
            return 0;
        }
        let ct = comb_tables();
        let bits = ct.bits[k - 1][n - 1] as usize;
        let cutoff = ct.lost[k - 1][n - 1];
        let mut code = if bits > 1 { self.read(bits - 1) } else { 0 };
        if code >= cutoff {
            code = ((code << 1) | self.read(1)).wrapping_sub(cutoff);
        }
        let mut mask = 0u32;
        while k > 0 && n > 0 {
            n -= 1;
            let c = ct.cnk[k - 1][n];
            if code >= c {
                mask |= 1u32 << n;
                code -= c;
                k -= 1;
            }
        }
        mask
    }
}

/// Binomial coefficients and truncated binary coding parameters for combinadic decoding.
struct CombTables {
    /// `cnk[k - 1][n] = C(n, k)` for `k in 1..=16`, `n in 0..32`.
    cnk: [[u32; 32]; 16],
    /// `bits[k - 1][n - 1] = ceil(log2(C(n, k)))` for `n in 1..=32`.
    bits: [[u8; 32]; 16],
    /// `lost[k - 1][n - 1] = 2^bits - C(n, k)`.
    lost: [[u32; 32]; 16],
}

fn comb_tables() -> &'static CombTables {
    static COMB: OnceLock<CombTables> = OnceLock::new();
    COMB.get_or_init(|| {
        // Build Pascal's triangle up to n = 32, k = 16.
        let mut p = [[0u64; 17]; 33];
        for n in 0..=32 {
            p[n][0] = 1;
            for k in 1..=n.min(16) {
                p[n][k] = p[n - 1][k - 1] + p[n - 1][k];
            }
        }
        let mut cnk = [[0u32; 32]; 16];
        let mut bits = [[0u8; 32]; 16];
        let mut lost = [[0u32; 32]; 16];
        for k in 1..=16 {
            for n in 0..32 {
                cnk[k - 1][n] = p[n][k] as u32;
            }
            for n in k..=32 {
                let m = p[n][k];
                if m <= 1 {
                    bits[k - 1][n - 1] = 0;
                    lost[k - 1][n - 1] = 0;
                } else {
                    let b = (64 - (m - 1).leading_zeros()) as u8;
                    bits[k - 1][n - 1] = b;
                    lost[k - 1][n - 1] = ((1u64 << b) - m) as u32;
                }
            }
        }
        CombTables { cnk, bits, lost }
    })
}

/// One sorted prefix entry: left-aligned 16-bit code threshold, bit length, and value/base.
#[derive(Clone, Copy)]
struct HuffEntry {
    code: u16,
    len: u8,
    val: i8,
}

const fn he(code: u16, len: u8, val: i8) -> HuffEntry {
    HuffEntry { code, len, val }
}

/// First-level 8-bit lookup slot: `len > 0` hits directly; `len == 0` starts linear scan at `val as u8`.
#[derive(Clone, Copy, Default)]
struct LutSlot {
    len: u8,
    val: i8,
}

/// Direct (non-canonical) Huffman decoder table used by SV7.
pub struct DirectHuff {
    entries: &'static [HuffEntry],
    lut: [LutSlot; LUT_SIZE],
}

impl DirectHuff {
    fn build(entries: &'static [HuffEntry]) -> Self {
        let mut lut = [LutSlot::default(); LUT_SIZE];
        for (p, slot) in lut.iter_mut().enumerate() {
            let hi = ((p as u16) << (16 - LUT_BITS)) | ((1u16 << (16 - LUT_BITS)) - 1);
            let mut idx = 0usize;
            while idx + 1 < entries.len() && hi < entries[idx].code {
                idx += 1;
            }
            let e = entries[idx];
            if (e.len as usize) <= LUT_BITS {
                *slot = LutSlot { len: e.len, val: e.val };
            } else {
                *slot = LutSlot { len: 0, val: idx as i8 };
            }
        }
        Self { entries, lut }
    }

    #[inline]
    pub fn decode(&self, bits: &mut BitCursor<'_>) -> i32 {
        let code = bits.peek16();
        let slot = self.lut[(code >> (16 - LUT_BITS)) as usize];
        if slot.len != 0 {
            bits.skip(slot.len as usize);
            return slot.val as i32;
        }
        let mut idx = slot.val as u8 as usize;
        while idx + 1 < self.entries.len() && code < self.entries[idx].code {
            idx += 1;
        }
        let e = self.entries[idx];
        bits.skip(e.len as usize);
        e.val as i32
    }
}

/// Canonical Huffman decoder table used by SV8.
pub struct CanonicalHuff {
    entries: &'static [HuffEntry],
    symbols: &'static [i8],
    lut: [LutSlot; LUT_SIZE],
}

impl CanonicalHuff {
    fn build(entries: &'static [HuffEntry], symbols: &'static [i8]) -> Self {
        let mut lut = [LutSlot::default(); LUT_SIZE];
        for (p, slot) in lut.iter_mut().enumerate() {
            let hi = ((p as u16) << (16 - LUT_BITS)) | ((1u16 << (16 - LUT_BITS)) - 1);
            let mut idx = 0usize;
            while idx + 1 < entries.len() && hi < entries[idx].code {
                idx += 1;
            }
            let e = entries[idx];
            if (e.len as usize) <= LUT_BITS {
                let sym_idx = (e.val as u8).wrapping_sub((p >> (LUT_BITS - e.len as usize)) as u8) as usize;
                let sym = symbols.get(sym_idx).copied().unwrap_or(0);
                *slot = LutSlot { len: e.len, val: sym };
            } else {
                *slot = LutSlot { len: 0, val: idx as i8 };
            }
        }
        Self { entries, symbols, lut }
    }

    #[inline]
    pub fn decode(&self, bits: &mut BitCursor<'_>) -> i8 {
        let code = bits.peek16();
        let slot = self.lut[(code >> (16 - LUT_BITS)) as usize];
        if slot.len != 0 {
            bits.skip(slot.len as usize);
            return slot.val;
        }
        let mut idx = slot.val as u8 as usize;
        while idx + 1 < self.entries.len() && code < self.entries[idx].code {
            idx += 1;
        }
        let e = self.entries[idx];
        bits.skip(e.len as usize);
        let sym_idx = (e.val as u8).wrapping_sub((code >> (16 - e.len as usize)) as u8) as usize;
        self.symbols.get(sym_idx).copied().unwrap_or(0)
    }
}

// ============================================================================
// SV7 Huffman Tables
// ============================================================================

static SV7_HDR_ENTRIES: [HuffEntry; 10] = [
    he(0x8000, 1, 0), he(0x6000, 3, 1), he(0x5E00, 7, -4), he(0x5D80, 9, 3), he(0x5D00, 9, 4),
    he(0x5C00, 8, -5), he(0x5800, 6, 2), he(0x5000, 5, -3), he(0x4000, 4, -2), he(0x0000, 2, -1),
];

static SV7_SCFI_ENTRIES: [HuffEntry; 4] = [
    he(0x8000, 1, 1), he(0x6000, 3, 2), he(0x4000, 3, 0), he(0x0000, 2, 3),
];

static SV7_DSCF_ENTRIES: [HuffEntry; 16] = [
    he(0xF800, 5, 5), he(0xF000, 5, -4), he(0xE000, 4, 3), he(0xD000, 4, -3),
    he(0xC000, 4, 8), he(0xA000, 3, 1), he(0x9000, 4, 0), he(0x8800, 5, -5),
    he(0x8400, 6, 7), he(0x8000, 6, -7), he(0x6000, 3, -1), he(0x4000, 3, 2),
    he(0x3000, 4, 4), he(0x2800, 5, 6), he(0x2000, 5, -6), he(0x0000, 3, -2),
];

static SV7_Q1_0: [HuffEntry; 27] = [
    he(0xE000, 3, 13), he(0xDC00, 6, 26), he(0xD800, 6, 0), he(0xD400, 6, 20), he(0xD000, 6, 6),
    he(0xC000, 4, 14), he(0xB000, 4, 12), he(0xA000, 4, 4), he(0x9000, 4, 22), he(0x8C00, 6, 8),
    he(0x8800, 6, 18), he(0x8400, 6, 24), he(0x8000, 6, 2), he(0x7000, 4, 16), he(0x6000, 4, 10),
    he(0x5800, 5, 17), he(0x5000, 5, 9), he(0x4800, 5, 1), he(0x4000, 5, 25), he(0x3800, 5, 5),
    he(0x3000, 5, 21), he(0x2800, 5, 3), he(0x2000, 5, 11), he(0x1800, 5, 15), he(0x1000, 5, 23),
    he(0x0800, 5, 19), he(0x0000, 5, 7),
];

static SV7_Q1_1: [HuffEntry; 27] = [
    he(0x8000, 1, 13), he(0x7E00, 7, 15), he(0x7C00, 7, 1), he(0x7A00, 7, 11), he(0x7800, 7, 7),
    he(0x7600, 7, 17), he(0x7400, 7, 25), he(0x7200, 7, 19), he(0x7180, 9, 8), he(0x7100, 9, 18),
    he(0x7080, 9, 2), he(0x7000, 9, 24), he(0x6E00, 7, 3), he(0x6C00, 7, 23), he(0x6A00, 7, 21),
    he(0x6800, 7, 5), he(0x6700, 8, 0), he(0x6600, 8, 26), he(0x6500, 8, 6), he(0x6400, 8, 20),
    he(0x6000, 6, 9), he(0x5000, 4, 14), he(0x4000, 4, 12), he(0x3000, 4, 4), he(0x2000, 4, 22),
    he(0x1000, 4, 16), he(0x0000, 4, 10),
];

static SV7_Q2_0: [HuffEntry; 25] = [
    he(0xF000, 4, 13), he(0xE000, 4, 17), he(0xD000, 4, 7), he(0xC000, 4, 11), he(0xBC00, 6, 1),
    he(0xB800, 6, 23), he(0xB600, 7, 4), he(0xB400, 7, 20), he(0xB200, 7, 0), he(0xB000, 7, 24),
    he(0xA800, 5, 22), he(0xA000, 5, 10), he(0x8000, 3, 12), he(0x7800, 5, 2), he(0x7000, 5, 14),
    he(0x6000, 4, 6), he(0x5000, 4, 18), he(0x4000, 4, 8), he(0x3000, 4, 16), he(0x2800, 5, 9),
    he(0x2000, 5, 5), he(0x1800, 5, 15), he(0x1000, 5, 21), he(0x0800, 5, 19), he(0x0000, 5, 3),
];

static SV7_Q2_1: [HuffEntry; 25] = [
    he(0xF800, 5, 18), he(0xF000, 5, 6), he(0xE800, 5, 8), he(0xE700, 8, 3), he(0xE6C0, 10, 24),
    he(0xE680, 10, 4), he(0xE640, 10, 0), he(0xE600, 10, 20), he(0xE400, 7, 23), he(0xE200, 7, 1),
    he(0xE000, 7, 19), he(0xD800, 5, 16), he(0xD600, 7, 15), he(0xD400, 7, 21), he(0xD200, 7, 9),
    he(0xD000, 7, 5), he(0xCC00, 6, 2), he(0xC800, 6, 10), he(0xC400, 6, 14), he(0xC000, 6, 22),
    he(0x8000, 2, 12), he(0x6000, 3, 13), he(0x4000, 3, 17), he(0x2000, 3, 11), he(0x0000, 3, 7),
];

static SV7_Q3_0: [HuffEntry; 7] = [
    he(0xE000, 3, 1), he(0xD000, 4, 3), he(0xC000, 4, -3), he(0xA000, 3, 2),
    he(0x8000, 3, -2), he(0x4000, 2, 0), he(0x0000, 2, -1),
];

static SV7_Q3_1: [HuffEntry; 7] = [
    he(0xC000, 2, 0), he(0x8000, 2, -1), he(0x4000, 2, 1), he(0x3000, 4, -2),
    he(0x2800, 5, 3), he(0x2000, 5, -3), he(0x0000, 3, 2),
];

static SV7_Q4_0: [HuffEntry; 9] = [
    he(0xE000, 3, 0), he(0xC000, 3, -1), he(0xA000, 3, 1), he(0x8000, 3, -2),
    he(0x6000, 3, 2), he(0x5000, 4, -4), he(0x4000, 4, 4), he(0x2000, 3, 3), he(0x0000, 3, -3),
];

static SV7_Q4_1: [HuffEntry; 9] = [
    he(0xE000, 3, 1), he(0xD000, 4, 2), he(0xC000, 4, -3), he(0x8000, 2, 0),
    he(0x6000, 3, -2), he(0x5000, 4, 3), he(0x4800, 5, -4), he(0x4000, 5, 4), he(0x0000, 2, -1),
];

static SV7_Q5_0: [HuffEntry; 15] = [
    he(0xF000, 4, 2), he(0xE800, 5, 5), he(0xE400, 6, -7), he(0xE000, 6, 7), he(0xD000, 4, -3),
    he(0xC000, 4, 3), he(0xB800, 5, -6), he(0xB000, 5, 6), he(0xA000, 4, -4), he(0x9000, 4, 4),
    he(0x8000, 4, -5), he(0x6000, 3, 0), he(0x4000, 3, -1), he(0x2000, 3, 1), he(0x0000, 3, -2),
];

static SV7_Q5_1: [HuffEntry; 15] = [
    he(0xF000, 4, 3), he(0xE800, 5, 4), he(0xE600, 7, 6), he(0xE500, 8, -7), he(0xE400, 8, 7),
    he(0xE000, 6, -6), he(0xC000, 3, 0), he(0xA000, 3, -1), he(0x8000, 3, 1), he(0x6000, 3, -2),
    he(0x4000, 3, 2), he(0x3800, 5, -5), he(0x3000, 5, 5), he(0x2000, 4, -4), he(0x0000, 3, -3),
];

static SV7_Q6_0: [HuffEntry; 31] = [
    he(0xF800, 5, 3), he(0xF000, 5, -4), he(0xEC00, 6, -11), he(0xE800, 6, 12), he(0xE000, 5, 4),
    he(0xD800, 5, 6), he(0xD000, 5, -5), he(0xC800, 5, 5), he(0xC000, 5, 7), he(0xB800, 5, -7),
    he(0xB400, 6, -12), he(0xB000, 6, -13), he(0xA800, 5, -6), he(0xA000, 5, 8), he(0x9800, 5, -8),
    he(0x9000, 5, 9), he(0x8800, 5, -9), he(0x8400, 6, 13), he(0x8200, 7, -15), he(0x8000, 7, 15),
    he(0x7000, 4, 0), he(0x6800, 5, -10), he(0x6000, 5, 10), he(0x5000, 4, -1), he(0x4000, 4, 2),
    he(0x3000, 4, 1), he(0x2000, 4, -2), he(0x1C00, 6, 14), he(0x1800, 6, -14), he(0x1000, 5, 11),
    he(0x0000, 4, -3),
];

static SV7_Q6_1: [HuffEntry; 31] = [
    he(0xF800, 5, -6), he(0xF000, 5, 6), he(0xE000, 4, 1), he(0xD000, 4, -1), he(0xCE00, 7, 10),
    he(0xCC00, 7, -10), he(0xCB00, 8, -11), he(0xCA80, 9, -12), he(0xCA60, 11, 13), he(0xCA58, 13, 15),
    he(0xCA50, 13, -14), he(0xCA48, 13, 14), he(0xCA40, 13, -15), he(0xCA00, 10, -13), he(0xC900, 8, 11),
    he(0xC800, 8, 12), he(0xC400, 6, -9), he(0xC000, 6, 9), he(0xB000, 4, -2), he(0xA000, 4, 2),
    he(0x9000, 4, 3), he(0x8000, 4, -3), he(0x7800, 5, -7), he(0x7000, 5, 7), he(0x6000, 4, -4),
    he(0x5000, 4, 4), he(0x4800, 5, -8), he(0x4000, 5, 8), he(0x3000, 4, 5), he(0x2000, 4, -5),
    he(0x0000, 3, 0),
];

static SV7_Q7_0: [HuffEntry; 63] = [
    he(0xFC00, 6, 7), he(0xF800, 6, 8), he(0xF400, 6, 9), he(0xF000, 6, -8), he(0xEC00, 6, 11),
    he(0xEA00, 7, 21), he(0xE900, 8, -28), he(0xE800, 8, 28), he(0xE400, 6, -9), he(0xE200, 7, -22),
    he(0xE000, 7, -21), he(0xDC00, 6, -10), he(0xD800, 6, -11), he(0xD400, 6, 10), he(0xD000, 6, 12),
    he(0xCC00, 6, -13), he(0xCA00, 7, 22), he(0xC800, 7, 23), he(0xC400, 6, -12), he(0xC000, 6, 13),
    he(0xBC00, 6, 14), he(0xB800, 6, -14), he(0xB600, 7, -23), he(0xB500, 8, -29), he(0xB400, 8, 29),
    he(0xB000, 6, -15), he(0xAC00, 6, 15), he(0xA800, 6, 16), he(0xA400, 6, -16), he(0xA200, 7, -24),
    he(0xA000, 7, 24), he(0x9C00, 6, 17), he(0x9A00, 7, -25), he(0x9900, 8, -30), he(0x9800, 8, 30),
    he(0x9400, 6, -17), he(0x9000, 6, 18), he(0x8C00, 6, -18), he(0x8A00, 7, 25), he(0x8800, 7, 26),
    he(0x8400, 6, 19), he(0x8200, 7, -26), he(0x8000, 7, -27), he(0x7800, 5, 2), he(0x7400, 6, -19),
    he(0x7000, 6, 20), he(0x6800, 5, -1), he(0x6700, 8, -31), he(0x6600, 8, 31), he(0x6400, 7, 27),
    he(0x6000, 6, -20), he(0x5800, 5, 1), he(0x5000, 5, -5), he(0x4800, 5, -3), he(0x4000, 5, 3),
    he(0x3800, 5, 0), he(0x3000, 5, -2), he(0x2800, 5, -4), he(0x2000, 5, 4), he(0x1800, 5, 5),
    he(0x1000, 5, -6), he(0x0800, 5, 6), he(0x0000, 5, -7),
];

static SV7_Q7_1: [HuffEntry; 63] = [
    he(0xF800, 5, -1), he(0xF000, 5, 2), he(0xE800, 5, -2), he(0xE000, 5, 3), he(0xDF00, 8, -20),
    he(0xDEC0, 10, 24), he(0xDEBC, 14, 28), he(0xDEB8, 14, -28), he(0xDEB4, 14, -30), he(0xDEB0, 14, 30),
    he(0xDEA0, 12, -27), he(0xDE9C, 14, 29), he(0xDE98, 14, -29), he(0xDE94, 14, 31), he(0xDE90, 14, -31),
    he(0xDE80, 12, 27), he(0xDE00, 9, -22), he(0xDC00, 7, -17), he(0xD800, 6, -11), he(0xD000, 5, -3),
    he(0xC800, 5, 4), he(0xC000, 5, -4), he(0xBE00, 7, 17), he(0xBD00, 8, 20), he(0xBC80, 9, 22),
    he(0xBC40, 10, -25), he(0xBC00, 10, -26), he(0xB800, 6, 12), he(0xB000, 5, 5), he(0xA800, 5, -5),
    he(0xA000, 5, 6), he(0x9800, 5, -6), he(0x9400, 6, -12), he(0x9200, 7, -18), he(0x9000, 7, 18),
    he(0x8C00, 6, 13), he(0x8800, 6, -13), he(0x8000, 5, -7), he(0x7C00, 6, 14), he(0x7B00, 8, 21),
    he(0x7A00, 8, -21), he(0x7800, 7, -19), he(0x7000, 5, 7), he(0x6800, 5, 8), he(0x6400, 6, -14),
    he(0x6000, 6, -15), he(0x5800, 5, -8), he(0x5400, 6, 15), he(0x5200, 7, 19), he(0x51C0, 10, 25),
    he(0x5180, 10, 26), he(0x5100, 9, -23), he(0x5080, 9, 23), he(0x5000, 9, -24), he(0x4800, 5, -9),
    he(0x4000, 5, 9), he(0x3C00, 6, 16), he(0x3800, 6, -16), he(0x3000, 5, 10), he(0x2000, 4, 0),
    he(0x1800, 5, -10), he(0x1000, 5, 11), he(0x0000, 4, 1),
];

// ============================================================================
// SV8 Canonical Huffman Tables
// ============================================================================

static SV8_SCFI_1_E: [HuffEntry; 3] = [he(0x8000, 1, 1), he(0x4000, 2, 2), he(0x0000, 3, 3)];
static SV8_SCFI_1_S: [i8; 4] = [2, 3, 1, 0];

static SV8_SCFI_2_E: [HuffEntry; 5] = [
    he(0x8000, 2, 3), he(0x4000, 3, 5), he(0x1800, 5, 11), he(0x0400, 6, 14), he(0x0000, 7, 15),
];
static SV8_SCFI_2_S: [i8; 16] = [15, 10, 14, 11, 13, 9, 7, 6, 5, 12, 8, 3, 2, 0, 4, 1];

static SV8_DSCF_1_E: [HuffEntry; 12] = [
    he(0xA000, 3, 7), he(0x4000, 4, 12), he(0x2800, 5, 16), he(0x1800, 6, 21),
    he(0x0E00, 7, 27), he(0x0700, 8, 34), he(0x0380, 9, 41), he(0x0140, 10, 48),
    he(0x0080, 11, 53), he(0x0030, 12, 57), he(0x0018, 13, 60), he(0x0000, 14, 63),
];
static SV8_DSCF_1_S: [i8; 64] = [
    35, 34, 33, 36, 32, 30, 29, 27, 26, 37, 28, 25, 39, 38, 24, 23,
    40, 22, 21, 20, 19, 43, 42, 41, 18, 17, 16, 15, 46, 45, 44, 14,
    13, 12, 11, 49, 48, 47, 31, 10, 9, 8, 7, 6, 52, 51, 50, 5,
    4, 3, 54, 53, 2, 1, 0, 57, 56, 55, 63, 62, 61, 60, 59, 58,
];

static SV8_DSCF_2_E: [HuffEntry; 13] = [
    he(0x6000, 3, 7), he(0x3000, 4, 10), he(0x1800, 5, 13), he(0x1000, 6, 16),
    he(0x0A00, 7, 20), he(0x0600, 8, 25), he(0x0380, 9, 31), he(0x01C0, 10, 38),
    he(0x00E0, 11, 45), he(0x0050, 12, 52), he(0x0020, 13, 57), he(0x000C, 14, 61),
    he(0x0000, 15, 64),
];
static SV8_DSCF_2_S: [i8; 65] = [
    33, 32, 31, 30, 29, 34, 28, 27, 36, 35, 26, 37, 25, 38, 24, 23,
    40, 39, 22, 21, 42, 41, 20, 19, 18, 45, 44, 43, 17, 16, 15, 14,
    48, 47, 46, 13, 12, 11, 10, 64, 52, 51, 50, 49, 9, 8, 7, 6,
    55, 54, 53, 5, 4, 3, 58, 57, 56, 2, 1, 63, 62, 61, 60, 59, 0,
];

static SV8_BANDS_E: [HuffEntry; 12] = [
    he(0x8000, 1, 1), he(0x4000, 2, 2), he(0x2000, 3, 3), he(0x1000, 5, 6),
    he(0x0800, 6, 8), he(0x0600, 7, 10), he(0x0300, 8, 13), he(0x0200, 9, 16),
    he(0x0140, 10, 20), he(0x00C0, 11, 25), he(0x0010, 12, 31), he(0x0000, 13, 32),
];
static SV8_BANDS_S: [i8; 33] = [
    0, 32, 1, 31, 2, 30, 3, 4, 29, 6, 5, 28, 7, 27, 26, 8, 25,
    24, 23, 9, 22, 21, 20, 18, 17, 16, 15, 14, 12, 11, 10, 19, 13,
];

static SV8_RES_1_E: [HuffEntry; 16] = [
    he(0x8000, 1, 1), he(0x4000, 2, 2), he(0x2000, 3, 3), he(0x1000, 4, 4),
    he(0x0800, 5, 5), he(0x0400, 6, 6), he(0x0200, 7, 7), he(0x0100, 8, 8),
    he(0x0080, 9, 9), he(0x0040, 10, 10), he(0x0020, 11, 11), he(0x0010, 12, 12),
    he(0x0008, 13, 13), he(0x0004, 14, 14), he(0x0002, 15, 15), he(0x0000, 16, 16),
];
static SV8_RES_1_S: [i8; 17] = [0, 1, 16, 2, 3, 4, 5, 15, 6, 7, 8, 9, 10, 11, 12, 14, 13];

static SV8_RES_2_E: [HuffEntry; 12] = [
    he(0x4000, 2, 3), he(0x2000, 3, 4), he(0x1000, 4, 5), he(0x0800, 5, 6),
    he(0x0400, 6, 7), he(0x0200, 7, 8), he(0x0100, 8, 9), he(0x0080, 9, 10),
    he(0x0040, 10, 11), he(0x0020, 11, 12), he(0x0010, 12, 13), he(0x0000, 14, 16),
];
static SV8_RES_2_S: [i8; 17] = [16, 1, 0, 2, 15, 3, 14, 4, 5, 13, 6, 12, 7, 11, 10, 9, 8];

static SV8_Q1_E: [HuffEntry; 10] = [
    he(0x6000, 3, 7), he(0x1000, 4, 10), he(0x0800, 5, 11), he(0x0400, 6, 12),
    he(0x0200, 7, 13), he(0x0100, 8, 14), he(0x0080, 9, 15), he(0x0040, 10, 16),
    he(0x0020, 11, 17), he(0x0000, 12, 18),
];
static SV8_Q1_S: [i8; 19] = [7, 6, 5, 4, 3, 10, 9, 8, 2, 1, 11, 0, 12, 13, 14, 15, 16, 18, 17];

static SV8_Q2_1_E: [HuffEntry; 10] = [
    he(0xE000, 3, 7), he(0x8000, 4, 14), he(0x3C00, 6, 38), he(0x2A00, 7, 53),
    he(0x1200, 8, 74), he(0x0600, 9, 92), he(0x03C0, 10, 104), he(0x0060, 11, 119),
    he(0x0020, 12, 122), he(0x0000, 13, 124),
];
static SV8_Q2_1_S: [i8; 125] = [
    62, 87, 67, 63, 61, 57, 37, 93, 92, 88, 86, 83, 82, 81, 68, 66, 58, 56, 42, 41,
    38, 36, 32, 31, 112, 91, 72, 64, 60, 52, 43, 33, 12, 117, 113, 111, 107, 97, 89, 85,
    77, 73, 71, 69, 65, 59, 55, 53, 51, 47, 39, 35, 27, 17, 13, 11, 7, 118, 116, 108,
    106, 98, 96, 94, 90, 84, 80, 78, 76, 48, 46, 44, 40, 34, 30, 28, 26, 18, 16, 8,
    6, 122, 110, 102, 74, 70, 54, 50, 22, 2, 123, 121, 119, 115, 114, 109, 105, 103, 101, 99,
    95, 79, 75, 49, 45, 29, 25, 23, 21, 19, 15, 14, 10, 9, 5, 3, 1, 124, 104, 20,
    0, 120, 100, 24, 4,
];

static SV8_Q2_2_E: [HuffEntry; 9] = [
    he(0xF000, 4, 15), he(0x7000, 5, 30), he(0x4800, 6, 44), he(0x3C00, 7, 62),
    he(0x0C00, 8, 92), he(0x0780, 9, 104), he(0x00C0, 10, 119), he(0x0040, 11, 122),
    he(0x0000, 12, 124),
];
static SV8_Q2_2_S: [i8; 125] = [
    62, 92, 87, 86, 82, 68, 67, 66, 63, 61, 58, 57, 56, 42, 38, 37, 32, 93, 91, 88,
    83, 81, 43, 41, 36, 33, 31, 112, 72, 64, 60, 52, 12, 118, 117, 116, 113, 111, 108, 107,
    106, 98, 97, 96, 94, 90, 89, 85, 84, 80, 78, 77, 76, 73, 71, 69, 65, 59, 55, 53,
    51, 48, 47, 46, 44, 40, 39, 35, 34, 30, 28, 27, 26, 18, 17, 16, 13, 11, 8, 7,
    6, 122, 110, 74, 70, 54, 50, 22, 14, 2, 123, 121, 119, 115, 114, 109, 105, 103, 102, 101,
    99, 95, 79, 75, 49, 45, 29, 25, 23, 21, 19, 15, 10, 9, 5, 3, 1, 124, 104, 20,
    0, 120, 100, 24, 4,
];

static SV8_Q3_E: [HuffEntry; 7] = [
    he(0xE000, 3, 7), he(0x8000, 4, 14), he(0x5000, 5, 22), he(0x2400, 6, 32),
    he(0x0A00, 7, 41), he(0x0200, 8, 46), he(0x0000, 9, 48),
];
static SV8_Q3_S: [i8; 49] = [
    0, 17, 16, 1, 15, -16, -1, 32, 31, 2, 14, -15, -32, 34, 33, 47, 46, 18, 30, -14,
    -2, -31, -17, -18, 49, 48, 63, 19, 29, 3, 13, -13, -3, -30, -47, -48, -33, 50, 62, 35,
    45, -29, -19, -46, -34, 51, 61, -45, -35,
];

static SV8_Q4_E: [HuffEntry; 7] = [
    he(0xF000, 4, 15), he(0x9000, 5, 30), he(0x3400, 6, 48), he(0x1800, 7, 61),
    he(0x0500, 8, 73), he(0x0100, 9, 78), he(0x0000, 10, 80),
];
static SV8_Q4_S: [i8; 81] = [
    0, 32, 17, 16, 31, 2, 1, 15, 14, -15, -16, -1, -32, 49, 48, 34, 33, 47, 46, 19,
    18, 30, 29, 3, 13, -13, -14, -2, -3, -30, -31, -17, -18, -47, -48, -33, 64, 50, 63, 62,
    35, 45, 4, 12, -29, -19, -46, -34, -64, -49, 66, 65, 79, 78, 51, 61, 36, 44, 20, 28,
    -12, -4, -28, -20, -45, -35, -62, -63, -50, 67, 77, 52, 60, -44, -36, -61, -51, 68, 76, -60,
    -52,
];

static SV8_Q5_1_E: [HuffEntry; 6] = [
    he(0xC000, 2, 3), he(0x4000, 3, 6), he(0x2000, 4, 8),
    he(0x1000, 5, 10), he(0x0800, 6, 12), he(0x0000, 7, 14),
];
static SV8_Q5_1_S: [i8; 15] = [0, 2, 1, -1, -2, 3, -3, 4, -4, 5, -5, 7, 6, -6, -7];

static SV8_Q5_2_E: [HuffEntry; 4] = [
    he(0x6000, 3, 7), he(0x2000, 4, 10), he(0x1000, 5, 12), he(0x0000, 6, 14),
];
static SV8_Q5_2_S: [i8; 15] = [2, 1, 0, -1, -2, 4, 3, -3, -4, 5, -5, 7, 6, -6, -7];

static SV8_Q6_1_E: [HuffEntry; 8] = [
    he(0xC000, 2, 3), he(0x8000, 3, 6), he(0x4000, 4, 10), he(0x2800, 5, 14),
    he(0x0C00, 6, 19), he(0x0800, 7, 22), he(0x0400, 8, 26), he(0x0000, 9, 30),
];
static SV8_Q6_1_S: [i8; 31] = [
    0, 1, -1, 3, 2, -2, -3, 4, -4, -5, 8, 7, 6, 5, -6, -7,
    -8, 9, -9, 11, 10, -10, -11, 15, 14, 13, 12, -12, -13, -14, -15,
];

static SV8_Q6_2_E: [HuffEntry; 5] = [
    he(0x5000, 4, 15), he(0x2000, 5, 20), he(0x1000, 6, 24), he(0x0400, 7, 28), he(0x0000, 8, 30),
];
static SV8_Q6_2_S: [i8; 31] = [
    5, 4, 3, 2, 1, 0, -1, -2, -3, -4, -5, 8, 7, 6, -6, -7,
    -8, 10, 9, -9, -10, 13, 12, 11, -11, -12, -13, 15, 14, -14, -15,
];

static SV8_Q7_1_E: [HuffEntry; 9] = [
    he(0xC000, 2, 3), he(0x8000, 3, 6), he(0x6000, 4, 10), he(0x4000, 5, 16),
    he(0x2800, 6, 24), he(0x1400, 7, 34), he(0x0A00, 8, 44), he(0x0400, 9, 54),
    he(0x0000, 10, 62),
];
static SV8_Q7_1_S: [i8; 63] = [
    0, 1, -1, 2, -2, 4, 3, -3, -4, 7, 6, 5, -5, -6, -7, 13, 11, 10, 9, 8, -8, -9, -10, -11,
    -12, 17, 16, 15, 14, 12, -13, -14, -15, -16, -17, 28, 27, 21, 20, 19, 18, -18, -19, -20,
    -21, -27, -28, 31, 30, 29, 26, 25, 24, 23, 22, -22, -23, -24, -25, -26, -29, -30, -31,
];

static SV8_Q7_2_E: [HuffEntry; 5] = [
    he(0x6000, 5, 31), he(0x2400, 6, 43), he(0x1000, 7, 52), he(0x0200, 8, 60), he(0x0000, 9, 62),
];
static SV8_Q7_2_S: [i8; 63] = [
    10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, -1, -2, -3, -4, -5, -6, -7, -8, -9, 17, 16, 15, 14,
    13, 12, 11, -10, -11, -12, -13, -14, -15, -16, -17, 22, 21, 20, 19, 18, -18, -19, -20,
    -21, -22, 29, 28, 27, 26, 25, 24, 23, -23, -24, -25, -26, -27, -28, -29, 31, 30, -30, -31,
];

static SV8_Q8_1_E: [HuffEntry; 11] = [
    he(0xC000, 2, 3), he(0x8000, 3, 6), he(0x7000, 4, 10), he(0x5800, 5, 17),
    he(0x3800, 6, 28), he(0x2800, 7, 42), he(0x1900, 8, 62), he(0x0D00, 9, 87),
    he(0x0280, 10, 113), he(0x0060, 11, 123), he(0x0000, 12, 126),
];
static SV8_Q8_1_S: [i8; 127] = [
    0, 1, -1, -2, 3, 2, -3, 7, 6, 5, 4, -4, -5, -6, -7, 11, 10, 9, 8, -8, -9, -10, -11, 19,
    18, 17, 16, 15, 14, 13, 12, -12, -13, -14, -15, -16, -17, -19, 56, 55, 31, 28, 27, 26, 25,
    24, 23, 22, 21, 20, -18, -20, -21, -22, -23, -24, -25, -26, -27, -33, -54, -56, 63, 62, 61,
    60, 59, 58, 57, 54, 53, 43, 40, 39, 38, 37, 36, 35, 34, 33, 32, 30, 29, -28, -29, -30, -31,
    -32, -34, -35, -36, -37, -38, -39, -40, -41, -43, -53, -55, -57, -58, -59, -60, -61, 49, 47,
    46, 45, 44, 42, 41, -42, -44, -45, -46, -47, -48, -49, -50, -62, -63, 52, 51, 50, 48, -51, -52,
];

static SV8_Q8_2_E: [HuffEntry; 4] = [
    he(0x9800, 6, 63), he(0x2A00, 7, 101), he(0x0400, 8, 122), he(0x0000, 9, 126),
];
static SV8_Q8_2_S: [i8; 127] = [
    13, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, -1, -2, -3, -4, -5, -6, -7, -8, -9, -10, -11,
    -12, -13, 39, 38, 37, 36, 35, 34, 33, 32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20,
    19, 18, 17, 16, 15, 14, 12, -14, -15, -16, -17, -18, -19, -20, -21, -22, -23, -24, -25, -26,
    -27, -28, -29, -30, -31, -32, -33, -34, -35, -36, -37, -38, -39, -40, -41, 59, 58, 57, 56,
    55, 54, 53, 52, 51, 50, 49, 48, 47, 46, 45, 44, 43, 42, 41, 40, -42, -43, -44, -45, -46,
    -47, -48, -49, -50, -51, -52, -53, -54, -55, -56, -57, -58, -59, 63, 62, 61, 60, -60, -61, -62, -63,
];

static SV8_Q9UP_E: [HuffEntry; 6] = [
    he(0xF800, 6, 63), he(0xAC00, 7, 125), he(0x2600, 8, -45),
    he(0x0280, 9, -7), he(0x0040, 10, -2), he(0x0000, 11, -1),
];
static SV8_Q9UP_S: [i8; 256] = [
    -128, 127, -108, -110, -111, -112, -113, -114, -115, -116, -117, -118, -119, -120, -121, -122,
    -123, -124, -125, -126, -127, 126, 125, 124, 123, 122, 121, 120, 119, 118, 117, 116,
    115, 114, 113, 112, 111, 110, 109, 108, -44, -45, -46, -47, -48, -49, -50, -51,
    -52, -53, -54, -55, -56, -57, -58, -59, -60, -61, -62, -63, -64, -65, -66, -67,
    -68, -69, -70, -71, -72, -73, -74, -75, -76, -77, -78, -79, -80, -81, -82, -83,
    -84, -85, -86, -87, -88, -89, -90, -91, -92, -93, -94, -95, -96, -97, -98, -99,
    -100, -101, -102, -103, -104, -105, -106, -107, -109, 107, 106, 105, 104, 103, 102, 101,
    100, 99, 98, 97, 96, 95, 94, 93, 92, 91, 90, 89, 88, 87, 86, 85,
    84, 83, 82, 81, 80, 79, 78, 77, 76, 75, 74, 73, 72, 71, 70, 69,
    68, 67, 66, 65, 64, 63, 62, 61, 60, 59, 58, 57, 56, 55, 54, 53,
    52, 51, 50, 49, 48, 47, 46, 45, 44, 43, 42, 40, 20, 19, -7, -8,
    -9, -10, -11, -12, -13, -14, -15, -16, -17, -18, -19, -20, -21, -22, -23, -24,
    -25, -26, -27, -28, -29, -30, -31, -32, -33, -34, -35, -36, -37, -38, -39, -40,
    -41, -42, -43, 41, 39, 38, 37, 36, 35, 34, 33, 32, 31, 30, 29, 28,
    27, 26, 25, 24, 23, 22, 21, 18, 17, 16, 15, 14, 13, 12, 11, 10,
    9, 8, 7, 6, 5, -3, -4, -5, -6, 4, 3, 2, 1, 0, -1, -2,
];

/// Cached SV7 Huffman lookup tables.
pub struct Sv7Tables {
    pub hdr: DirectHuff,
    pub scfi: DirectHuff,
    pub dscf: DirectHuff,
    pub q: [[DirectHuff; 2]; 7],
}

pub fn sv7_tables() -> &'static Sv7Tables {
    static T: OnceLock<Sv7Tables> = OnceLock::new();
    T.get_or_init(|| Sv7Tables {
        hdr: DirectHuff::build(&SV7_HDR_ENTRIES),
        scfi: DirectHuff::build(&SV7_SCFI_ENTRIES),
        dscf: DirectHuff::build(&SV7_DSCF_ENTRIES),
        q: [
            [DirectHuff::build(&SV7_Q1_0), DirectHuff::build(&SV7_Q1_1)],
            [DirectHuff::build(&SV7_Q2_0), DirectHuff::build(&SV7_Q2_1)],
            [DirectHuff::build(&SV7_Q3_0), DirectHuff::build(&SV7_Q3_1)],
            [DirectHuff::build(&SV7_Q4_0), DirectHuff::build(&SV7_Q4_1)],
            [DirectHuff::build(&SV7_Q5_0), DirectHuff::build(&SV7_Q5_1)],
            [DirectHuff::build(&SV7_Q6_0), DirectHuff::build(&SV7_Q6_1)],
            [DirectHuff::build(&SV7_Q7_0), DirectHuff::build(&SV7_Q7_1)],
        ],
    })
}

/// Cached SV8 canonical Huffman lookup tables.
pub struct Sv8Tables {
    pub bands: CanonicalHuff,
    pub scfi: [CanonicalHuff; 2],
    pub dscf: [CanonicalHuff; 2],
    pub res: [CanonicalHuff; 2],
    pub q1: CanonicalHuff,
    pub q2: [CanonicalHuff; 2],
    pub q3: CanonicalHuff,
    pub q4: CanonicalHuff,
    pub q5: [CanonicalHuff; 2],
    pub q6: [CanonicalHuff; 2],
    pub q7: [CanonicalHuff; 2],
    pub q8: [CanonicalHuff; 2],
    pub q9up: CanonicalHuff,
}

pub fn sv8_tables() -> &'static Sv8Tables {
    static T: OnceLock<Sv8Tables> = OnceLock::new();
    T.get_or_init(|| Sv8Tables {
        bands: CanonicalHuff::build(&SV8_BANDS_E, &SV8_BANDS_S),
        scfi: [
            CanonicalHuff::build(&SV8_SCFI_1_E, &SV8_SCFI_1_S),
            CanonicalHuff::build(&SV8_SCFI_2_E, &SV8_SCFI_2_S),
        ],
        dscf: [
            CanonicalHuff::build(&SV8_DSCF_1_E, &SV8_DSCF_1_S),
            CanonicalHuff::build(&SV8_DSCF_2_E, &SV8_DSCF_2_S),
        ],
        res: [
            CanonicalHuff::build(&SV8_RES_1_E, &SV8_RES_1_S),
            CanonicalHuff::build(&SV8_RES_2_E, &SV8_RES_2_S),
        ],
        q1: CanonicalHuff::build(&SV8_Q1_E, &SV8_Q1_S),
        q2: [
            CanonicalHuff::build(&SV8_Q2_1_E, &SV8_Q2_1_S),
            CanonicalHuff::build(&SV8_Q2_2_E, &SV8_Q2_2_S),
        ],
        q3: CanonicalHuff::build(&SV8_Q3_E, &SV8_Q3_S),
        q4: CanonicalHuff::build(&SV8_Q4_E, &SV8_Q4_S),
        q5: [
            CanonicalHuff::build(&SV8_Q5_1_E, &SV8_Q5_1_S),
            CanonicalHuff::build(&SV8_Q5_2_E, &SV8_Q5_2_S),
        ],
        q6: [
            CanonicalHuff::build(&SV8_Q6_1_E, &SV8_Q6_1_S),
            CanonicalHuff::build(&SV8_Q6_2_E, &SV8_Q6_2_S),
        ],
        q7: [
            CanonicalHuff::build(&SV8_Q7_1_E, &SV8_Q7_1_S),
            CanonicalHuff::build(&SV8_Q7_2_E, &SV8_Q7_2_S),
        ],
        q8: [
            CanonicalHuff::build(&SV8_Q8_1_E, &SV8_Q8_1_S),
            CanonicalHuff::build(&SV8_Q8_2_E, &SV8_Q8_2_S),
        ],
        q9up: CanonicalHuff::build(&SV8_Q9UP_E, &SV8_Q9UP_S),
    })
}

/// Raw bits per sample for SV7 uncoded quantizers (`res` in `8..=17`).
pub const SV7_RAW_BITS: [usize; 18] = [0, 0, 0, 0, 0, 0, 0, 0, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];

/// Mid-tread quantizer offset `D` (`2*D + 1` levels), indexed by `(res + 1)` for `res in -1..=17`.
pub const QUANT_OFFSET: [i32; 19] = [
    2, 0, 1, 2, 3, 4, 7, 15, 31, 63, 127, 255, 511, 1023, 2047, 4095, 8191, 16383, 32767,
];

/// Requantization and scalefactor lookup tables.
pub struct QuantTables {
    /// Requantization coefficient `Cc[res + 1]` for `res in -1..=17`.
    pub cc: [f32; 19],
    /// Floating-point scalefactors indexed by `scf_index as u8`.
    pub scf: [f32; 256],
}

pub fn quant_tables() -> &'static QuantTables {
    static Q: OnceLock<QuantTables> = OnceLock::new();
    Q.get_or_init(|| {
        let mut cc = [0.0f32; 19];
        cc[0] = (32768.0 / 2.0 / 255.0 * 3.0f64.sqrt()) as f32;
        cc[1] = 65536.0;
        for res in 1..=17 {
            cc[res + 1] = (65536.0 / (2 * QUANT_OFFSET[res + 1] + 1) as f64) as f32;
        }

        const SCF_STEP: f64 = 0.832_980_664_765_826_8;
        let base = 1.0f64 / 32768.0;
        let mut scf = [0.0f32; 256];
        scf[1] = base as f32;
        let mut down = base * SCF_STEP;
        let mut up = base / SCF_STEP;
        for n in 1..=128i32 {
            scf[(1 + n) as u8 as usize] = down as f32;
            scf[(1 - n) as u8 as usize] = up as f32;
            down *= SCF_STEP;
            up /= SCF_STEP;
        }
        QuantTables { cc, scf }
    })
}

/// Requantizes one subband (36 samples) for a stereo pair into `y_l[0..36][band]` and `y_r[0..36][band]`.
#[allow(clippy::too_many_arguments)]
pub fn requantize_pair(
    band: usize,
    res_l: i32,
    res_r: i32,
    ms: bool,
    scf_l: &[i32; 3],
    scf_r: &[i32; 3],
    q_l: &[i32; 36],
    q_r: &[i32; 36],
    y_l: &mut [[f32; 32]; 36],
    y_r: &mut [[f32; 32]; 36],
) {
    let qt = quant_tables();
    let active_l = res_l != 0 && (-1..=17).contains(&res_l);
    let active_r = res_r != 0 && (-1..=17).contains(&res_r);

    if !active_l && !active_r {
        for s in 0..36 {
            y_l[s][band] = 0.0;
            y_r[s][band] = 0.0;
        }
        return;
    }

    let cc_l = if active_l { qt.cc[(res_l + 1) as usize] } else { 0.0 };
    let cc_r = if active_r { qt.cc[(res_r + 1) as usize] } else { 0.0 };

    for part in 0..3 {
        let start = part * 12;
        let end = start + 12;
        let fac_l = if active_l { cc_l * qt.scf[(scf_l[part] & 0xFF) as usize] } else { 0.0 };
        let fac_r = if active_r { cc_r * qt.scf[(scf_r[part] & 0xFF) as usize] } else { 0.0 };

        if ms {
            match (active_l, active_r) {
                (true, true) => {
                    for s in start..end {
                        let m = fac_l * q_l[s] as f32;
                        let d = fac_r * q_r[s] as f32;
                        y_l[s][band] = m + d;
                        y_r[s][band] = m - d;
                    }
                }
                (true, false) => {
                    for s in start..end {
                        let m = fac_l * q_l[s] as f32;
                        y_l[s][band] = m;
                        y_r[s][band] = m;
                    }
                }
                (false, true) => {
                    for s in start..end {
                        let d = fac_r * q_r[s] as f32;
                        y_l[s][band] = d;
                        y_r[s][band] = -d;
                    }
                }
                (false, false) => unreachable!(),
            }
        } else {
            for s in start..end {
                y_l[s][band] = if active_l { fac_l * q_l[s] as f32 } else { 0.0 };
                y_r[s][band] = if active_r { fac_r * q_r[s] as f32 } else { 0.0 };
            }
        }
    }
}
