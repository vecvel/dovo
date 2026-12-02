//! LSB-first bitstream reader and Indeo Huffman codebook tables.

use std::sync::{Arc, LazyLock};

/// Maximum code length (in bits) supported by Indeo 4/5 Huffman codebooks.
pub const MAX_VLC_BITS: usize = 13;
const TABLE_LEN: usize = 1 << MAX_VLC_BITS;
const INVALID_ENTRY: u16 = 0xFFFF;

/// LSB-first bitstream reader over a byte slice.
pub struct LsbBitReader<'a> {
    bytes: &'a [u8],
    bit_pos: usize,
    total_bits: usize,
}

impl<'a> LsbBitReader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            bit_pos: 0,
            total_bits: bytes.len().saturating_mul(8),
        }
    }

    #[inline]
    pub fn bit_pos(&self) -> usize {
        self.bit_pos
    }

    #[inline]
    pub fn bits_left(&self) -> usize {
        self.total_bits.saturating_sub(self.bit_pos)
    }

    #[inline]
    pub fn byte_offset(&self) -> usize {
        self.bit_pos >> 3
    }

    #[inline]
    pub fn align_byte(&mut self) {
        self.bit_pos = (self.bit_pos + 7) & !7;
        if self.bit_pos > self.total_bits {
            self.bit_pos = self.total_bits;
        }
    }

    #[inline]
    pub fn skip_bits(&mut self, n: usize) -> bool {
        if self.bits_left() < n {
            return false;
        }
        self.bit_pos += n;
        true
    }

    /// Reads `n` bits (`0..=32`) in LSB-first order, returning `None` if fewer than `n` bits remain.
    #[inline]
    pub fn read_bits(&mut self, n: u8) -> Option<u32> {
        let count = n as usize;
        if self.bits_left() < count {
            return None;
        }
        if count == 0 {
            return Some(0);
        }
        let val = self.peek_bits_raw(n);
        self.bit_pos += count;
        Some(val)
    }

    #[inline]
    pub fn read_bit(&mut self) -> Option<u8> {
        self.read_bits(1).map(|v| v as u8)
    }

    /// Peeks `n` bits (`0..=32`) without advancing, zero-padding past end of input.
    #[inline]
    pub fn peek_bits_raw(&self, n: u8) -> u32 {
        if n == 0 || self.bit_pos >= self.total_bits {
            return 0;
        }
        let byte_idx = self.bit_pos >> 3;
        let bit_off = (self.bit_pos & 7) as u32;
        let end = (byte_idx + 8).min(self.bytes.len());
        let mut word = 0u64;
        for (i, &b) in self.bytes[byte_idx..end].iter().enumerate() {
            word |= (b as u64) << (i * 8);
        }
        let shifted = word >> bit_off;
        if n == 32 {
            shifted as u32
        } else {
            (shifted & ((1u64 << n) - 1)) as u32
        }
    }

    /// Peeks `n` bits (`0..=32`) without advancing, returning `None` if fewer than `n` bits remain.
    #[inline]
    pub fn peek_bits(&self, n: u8) -> Option<u32> {
        if self.bits_left() < n as usize {
            return None;
        }
        Some(self.peek_bits_raw(n))
    }

    #[inline]
    pub fn read_vlc(&mut self, table: &HuffTable) -> Option<u8> {
        let idx = self.peek_bits_raw(MAX_VLC_BITS as u8) as usize;
        let entry = table.entries[idx];
        if entry == INVALID_ENTRY {
            return None;
        }
        let len = (entry >> 8) as usize;
        if self.bits_left() < len {
            return None;
        }
        self.bit_pos += len;
        Some((entry & 0xFF) as u8)
    }
}

/// Compact Huffman codebook descriptor (row count and bit widths per row).
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct HuffDesc {
    pub num_rows: usize,
    pub xbits: [u8; 16],
}

/// Pre-expanded 13-bit LSB-first VLC lookup table.
#[derive(Clone)]
pub struct HuffTable {
    /// Packed `(bit_len << 8) | symbol`, or `INVALID_ENTRY`.
    entries: Box<[u16; TABLE_LEN]>,
}

impl HuffTable {
    /// Builds an LSB-first lookup table from an Indeo codebook descriptor.
    pub fn from_desc(desc: &HuffDesc) -> Option<Self> {
        if desc.num_rows == 0 || desc.num_rows > 16 {
            return None;
        }
        let mut entries = Box::new([INVALID_ENTRY; TABLE_LEN]);
        let mut pos = 0usize;

        for i in 0..desc.num_rows {
            let xbits = desc.xbits[i] as usize;
            if xbits > MAX_VLC_BITS {
                return None;
            }
            let codes_per_row = 1usize << xbits;
            let not_last_row = usize::from(i != desc.num_rows - 1);
            let prefix = ((1u32 << i) - 1) << (xbits + not_last_row);

            for j in 0..codes_per_row {
                if pos >= 256 {
                    break;
                }
                let mut len = i + xbits + not_last_row;
                if len > MAX_VLC_BITS {
                    return None;
                }
                let cw = prefix | (j as u32);
                if len == 0 {
                    len = 1;
                }
                // Reverse `len` bits so LSB-first peek directly indexes the table.
                let rev = reverse_low_bits(cw, len) as usize;
                let packed = ((len as u16) << 8) | (pos as u16);
                let step = 1usize << len;
                let mut idx = rev;
                while idx < TABLE_LEN {
                    if entries[idx] != INVALID_ENTRY {
                        return None;
                    }
                    entries[idx] = packed;
                    idx += step;
                }
                pos += 1;
            }
        }

        Some(Self { entries })
    }
}

#[inline]
fn reverse_low_bits(val: u32, len: usize) -> u32 {
    if len == 0 {
        0
    } else {
        val.reverse_bits() >> (32 - len)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum HuffKind {
    Mb,
    Block,
}

#[derive(Clone)]
pub enum HuffRef {
    StaticMb(usize),
    StaticBlock(usize),
    Custom(Arc<HuffTable>),
}

impl Default for HuffRef {
    fn default() -> Self {
        Self::StaticBlock(7)
    }
}

impl HuffRef {
    #[inline]
    pub fn table(&self) -> &HuffTable {
        match self {
            Self::StaticMb(idx) => &STATIC_MB_TABLES[*idx],
            Self::StaticBlock(idx) => &STATIC_BLK_TABLES[*idx],
            Self::Custom(tab) => tab.as_ref(),
        }
    }
}

/// Slot holding the currently active Huffman table and cached custom codebook.
#[derive(Clone, Default)]
pub struct HuffSlot {
    pub active: HuffRef,
    cust_desc: Option<HuffDesc>,
    cust_tab: Option<Arc<HuffTable>>,
}

impl HuffSlot {
    pub fn new(kind: HuffKind) -> Self {
        Self {
            active: match kind {
                HuffKind::Mb => HuffRef::StaticMb(7),
                HuffKind::Block => HuffRef::StaticBlock(7),
            },
            cust_desc: None,
            cust_tab: None,
        }
    }

    pub fn reset(&mut self, kind: HuffKind) {
        self.active = match kind {
            HuffKind::Mb => HuffRef::StaticMb(7),
            HuffKind::Block => HuffRef::StaticBlock(7),
        };
        self.cust_desc = None;
        self.cust_tab = None;
    }

    pub fn decode_desc(
        &mut self,
        bits: &mut LsbBitReader<'_>,
        desc_coded: bool,
        kind: HuffKind,
    ) -> bool {
        if !desc_coded {
            self.active = match kind {
                HuffKind::Mb => HuffRef::StaticMb(7),
                HuffKind::Block => HuffRef::StaticBlock(7),
            };
            return true;
        }
        let Some(sel) = bits.read_bits(3) else {
            return false;
        };
        let sel = sel as usize;
        if sel == 7 {
            let Some(num_rows) = bits.read_bits(4) else {
                return false;
            };
            let num_rows = num_rows as usize;
            if num_rows == 0 {
                return false;
            }
            let mut desc = HuffDesc {
                num_rows,
                xbits: [0u8; 16],
            };
            for i in 0..num_rows {
                let Some(v) = bits.read_bits(4) else {
                    return false;
                };
                desc.xbits[i] = v as u8;
            }
            let need_rebuild = match (&self.cust_desc, &self.cust_tab) {
                (Some(prev), Some(_)) => prev != &desc,
                _ => true,
            };
            if need_rebuild {
                let Some(table) = HuffTable::from_desc(&desc) else {
                    self.cust_desc = None;
                    self.cust_tab = None;
                    return false;
                };
                let arc = Arc::new(table);
                self.cust_desc = Some(desc);
                self.cust_tab = Some(arc.clone());
                self.active = HuffRef::Custom(arc);
            } else if let Some(arc) = &self.cust_tab {
                self.active = HuffRef::Custom(arc.clone());
            }
        } else {
            self.active = match kind {
                HuffKind::Mb => HuffRef::StaticMb(sel),
                HuffKind::Block => HuffRef::StaticBlock(sel),
            };
        }
        true
    }
}

const MB_HUFF_DESCS: [HuffDesc; 8] = [
    HuffDesc { num_rows: 8,  xbits: [0, 4, 5, 4, 4, 4, 6, 6, 0, 0, 0, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 12, xbits: [0, 2, 2, 3, 3, 3, 3, 5, 3, 2, 2, 2, 0, 0, 0, 0] },
    HuffDesc { num_rows: 12, xbits: [0, 2, 3, 4, 3, 3, 3, 3, 4, 3, 2, 2, 0, 0, 0, 0] },
    HuffDesc { num_rows: 12, xbits: [0, 3, 4, 4, 3, 3, 3, 3, 3, 2, 2, 2, 0, 0, 0, 0] },
    HuffDesc { num_rows: 13, xbits: [0, 4, 4, 3, 3, 3, 3, 2, 3, 3, 2, 1, 1, 0, 0, 0] },
    HuffDesc { num_rows: 9,  xbits: [0, 4, 4, 4, 4, 3, 3, 3, 2, 0, 0, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 10, xbits: [0, 4, 4, 4, 4, 3, 3, 2, 2, 2, 0, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 12, xbits: [0, 4, 4, 4, 3, 3, 2, 3, 2, 2, 2, 2, 0, 0, 0, 0] },
];

const BLK_HUFF_DESCS: [HuffDesc; 8] = [
    HuffDesc { num_rows: 10, xbits: [1, 2, 3, 4, 4, 7, 5, 5, 4, 1, 0, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 11, xbits: [2, 3, 4, 4, 4, 7, 5, 4, 3, 3, 2, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 12, xbits: [2, 4, 5, 5, 5, 5, 6, 4, 4, 3, 1, 1, 0, 0, 0, 0] },
    HuffDesc { num_rows: 13, xbits: [3, 3, 4, 4, 5, 6, 6, 4, 4, 3, 2, 1, 1, 0, 0, 0] },
    HuffDesc { num_rows: 11, xbits: [3, 4, 4, 5, 5, 5, 6, 5, 4, 2, 2, 0, 0, 0, 0, 0] },
    HuffDesc { num_rows: 13, xbits: [3, 4, 5, 5, 5, 5, 6, 4, 3, 3, 2, 1, 1, 0, 0, 0] },
    HuffDesc { num_rows: 13, xbits: [3, 4, 5, 5, 5, 6, 5, 4, 3, 3, 2, 1, 1, 0, 0, 0] },
    HuffDesc { num_rows: 9,  xbits: [3, 4, 4, 5, 5, 5, 6, 5, 5, 0, 0, 0, 0, 0, 0, 0] },
];

static STATIC_MB_TABLES: LazyLock<[HuffTable; 8]> = LazyLock::new(|| {
    std::array::from_fn(|i| {
        HuffTable::from_desc(&MB_HUFF_DESCS[i]).expect("predefined MB Huffman table must be valid")
    })
});

static STATIC_BLK_TABLES: LazyLock<[HuffTable; 8]> = LazyLock::new(|| {
    std::array::from_fn(|i| {
        HuffTable::from_desc(&BLK_HUFF_DESCS[i])
            .expect("predefined block Huffman table must be valid")
    })
});

/// Converts an unsigned zigzag-mapped symbol index to a signed value (LSB is sign).
#[inline]
pub fn to_signed(val: u32) -> i32 {
    let v = val as i32;
    -((v >> 1) ^ -(v & 1))
}
