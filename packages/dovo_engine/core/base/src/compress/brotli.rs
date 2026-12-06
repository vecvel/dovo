//! Brotli decompression (RFC 7932) of whole buffers.
//!
//! Prefix codes decode through two-level tables (8 bits at the first level, the rest of a code of
//! up to 15 bits at the second) from a 64-bit bit buffer. The output is one buffer, so the sliding
//! window is the bytes already written; a compressed meta-block's length is known from its header,
//! so its room is made once (after the limit check) and filled by index. The static dictionary
//! (Appendix A) is `brotli_dictionary.bin`, written from the RFC text by
//! `tool/compress/gen_brotli_dictionary.py`; the word transforms (Appendix B) are [`TRANSFORMS`].

use std::fmt;

/// Why a stream was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BrotliError {
    /// The input ended before the last meta-block did.
    Truncated,
    /// Bits that no valid stream holds (a bad header, code, distance, length or padding).
    Invalid,
    /// The output would grow past the limit.
    TooLarge,
    /// Bytes follow the end of the stream.
    TrailingData,
}

impl fmt::Display for BrotliError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Truncated => "brotli stream truncated",
            Self::Invalid => "invalid brotli stream",
            Self::TooLarge => "brotli output past the size limit",
            Self::TrailingData => "data after the end of the brotli stream",
        })
    }
}

impl std::error::Error for BrotliError {}

/// Decompresses the whole stream `data`, which must end exactly at its last byte. Output past
/// `limit` bytes is refused before room for it is made.
pub fn decompress(data: &[u8], limit: usize) -> Result<Vec<u8>, BrotliError> {
    let mut d = Decoder {
        bits: Bits { src: data, pos: 0, buf: 0, count: 0, padded: 0 },
        out: Vec::new(),
        limit,
        window: 0,
        last: [4, 11, 15, 16],
        blocks: Default::default(),
        modes: [0; 256],
        lit_map: Vec::new(),
        dist_map: Vec::new(),
        lit: Group::default(),
        cmd: Group::default(),
        dist: Group::default(),
    };
    d.run()?;
    Ok(d.out)
}

/// Bits looked up at once in a table's first level.
const ROOT: u32 = 8;
/// The largest alphabet (insert-and-copy lengths).
const MAX_ALPHABET: usize = 704;

/// The static dictionary: words of 4 to 24 bytes, `1 << NDBITS[n]` words of length n.
static DICTIONARY: &[u8; 122_784] = include_bytes!("brotli_dictionary.bin");
const NDBITS: [u8; 25] = [0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5];
/// Where the words of each length start.
const DOFFSET: [u32; 25] = {
    let mut offsets = [0u32; 25];
    let mut n = 4;
    while n < 24 {
        offsets[n + 1] = offsets[n] + ((n as u32) << NDBITS[n]);
        n += 1;
    }
    offsets
};

// Elementary word transforms, numbered as in Appendix B: OMIT_FIRST + k drops the first k bytes,
// OMIT_LAST + k the last k.
const IDENTITY: u8 = 0;
const FERMENT_FIRST: u8 = 1;
const FERMENT_ALL: u8 = 2;
const OMIT_FIRST: u8 = 2;
const OMIT_LAST: u8 = 11;

/// The 121 word transforms: prefix, elementary transform, suffix.
#[rustfmt::skip]
const TRANSFORMS: [(&[u8], u8, &[u8]); 121] = [
    (b"", IDENTITY, b""),
    (b"", IDENTITY, b" "),
    (b" ", IDENTITY, b" "),
    (b"", OMIT_FIRST + 1, b""),
    (b"", FERMENT_FIRST, b" "),
    (b"", IDENTITY, b" the "),
    (b" ", IDENTITY, b""),
    (b"s ", IDENTITY, b" "),
    (b"", IDENTITY, b" of "),
    (b"", FERMENT_FIRST, b""),
    (b"", IDENTITY, b" and "),
    (b"", OMIT_FIRST + 2, b""),
    (b"", OMIT_LAST + 1, b""),
    (b", ", IDENTITY, b" "),
    (b"", IDENTITY, b", "),
    (b" ", FERMENT_FIRST, b" "),
    (b"", IDENTITY, b" in "),
    (b"", IDENTITY, b" to "),
    (b"e ", IDENTITY, b" "),
    (b"", IDENTITY, b"\""),
    (b"", IDENTITY, b"."),
    (b"", IDENTITY, b"\">"),
    (b"", IDENTITY, b"\n"),
    (b"", OMIT_LAST + 3, b""),
    (b"", IDENTITY, b"]"),
    (b"", IDENTITY, b" for "),
    (b"", OMIT_FIRST + 3, b""),
    (b"", OMIT_LAST + 2, b""),
    (b"", IDENTITY, b" a "),
    (b"", IDENTITY, b" that "),
    (b" ", FERMENT_FIRST, b""),
    (b"", IDENTITY, b". "),
    (b".", IDENTITY, b""),
    (b" ", IDENTITY, b", "),
    (b"", OMIT_FIRST + 4, b""),
    (b"", IDENTITY, b" with "),
    (b"", IDENTITY, b"'"),
    (b"", IDENTITY, b" from "),
    (b"", IDENTITY, b" by "),
    (b"", OMIT_FIRST + 5, b""),
    (b"", OMIT_FIRST + 6, b""),
    (b" the ", IDENTITY, b""),
    (b"", OMIT_LAST + 4, b""),
    (b"", IDENTITY, b". The "),
    (b"", FERMENT_ALL, b""),
    (b"", IDENTITY, b" on "),
    (b"", IDENTITY, b" as "),
    (b"", IDENTITY, b" is "),
    (b"", OMIT_LAST + 7, b""),
    (b"", OMIT_LAST + 1, b"ing "),
    (b"", IDENTITY, b"\n\t"),
    (b"", IDENTITY, b":"),
    (b" ", IDENTITY, b". "),
    (b"", IDENTITY, b"ed "),
    (b"", OMIT_FIRST + 9, b""),
    (b"", OMIT_FIRST + 7, b""),
    (b"", OMIT_LAST + 6, b""),
    (b"", IDENTITY, b"("),
    (b"", FERMENT_FIRST, b", "),
    (b"", OMIT_LAST + 8, b""),
    (b"", IDENTITY, b" at "),
    (b"", IDENTITY, b"ly "),
    (b" the ", IDENTITY, b" of "),
    (b"", OMIT_LAST + 5, b""),
    (b"", OMIT_LAST + 9, b""),
    (b" ", FERMENT_FIRST, b", "),
    (b"", FERMENT_FIRST, b"\""),
    (b".", IDENTITY, b"("),
    (b"", FERMENT_ALL, b" "),
    (b"", FERMENT_FIRST, b"\">"),
    (b"", IDENTITY, b"=\""),
    (b" ", IDENTITY, b"."),
    (b".com/", IDENTITY, b""),
    (b" the ", IDENTITY, b" of the "),
    (b"", FERMENT_FIRST, b"'"),
    (b"", IDENTITY, b". This "),
    (b"", IDENTITY, b","),
    (b".", IDENTITY, b" "),
    (b"", FERMENT_FIRST, b"("),
    (b"", FERMENT_FIRST, b"."),
    (b"", IDENTITY, b" not "),
    (b" ", IDENTITY, b"=\""),
    (b"", IDENTITY, b"er "),
    (b" ", FERMENT_ALL, b" "),
    (b"", IDENTITY, b"al "),
    (b" ", FERMENT_ALL, b""),
    (b"", IDENTITY, b"='"),
    (b"", FERMENT_ALL, b"\""),
    (b"", FERMENT_FIRST, b". "),
    (b" ", IDENTITY, b"("),
    (b"", IDENTITY, b"ful "),
    (b" ", FERMENT_FIRST, b". "),
    (b"", IDENTITY, b"ive "),
    (b"", IDENTITY, b"less "),
    (b"", FERMENT_ALL, b"'"),
    (b"", IDENTITY, b"est "),
    (b" ", FERMENT_FIRST, b"."),
    (b"", FERMENT_ALL, b"\">"),
    (b" ", IDENTITY, b"='"),
    (b"", FERMENT_FIRST, b","),
    (b"", IDENTITY, b"ize "),
    (b"", FERMENT_ALL, b"."),
    (b"\xc2\xa0", IDENTITY, b""),
    (b" ", IDENTITY, b","),
    (b"", FERMENT_FIRST, b"=\""),
    (b"", FERMENT_ALL, b"=\""),
    (b"", IDENTITY, b"ous "),
    (b"", FERMENT_ALL, b", "),
    (b"", FERMENT_FIRST, b"='"),
    (b" ", FERMENT_FIRST, b","),
    (b" ", FERMENT_ALL, b"=\""),
    (b" ", FERMENT_ALL, b", "),
    (b"", FERMENT_ALL, b","),
    (b"", FERMENT_ALL, b"("),
    (b"", FERMENT_ALL, b". "),
    (b" ", FERMENT_ALL, b"."),
    (b"", FERMENT_ALL, b"='"),
    (b" ", FERMENT_ALL, b". "),
    (b" ", FERMENT_FIRST, b"=\""),
    (b" ", FERMENT_ALL, b"='"),
    (b" ", FERMENT_FIRST, b"='"),
];

/// Literal context lookups (Section 7.1), the last two bytes' parts for each context mode: the
/// context ID is `CONTEXT[mode][p1] | CONTEXT[mode][256 + p2]`.
static CONTEXT: [[u8; 512]; 4] = {
    // The first half of Lut0 and Lut1; their second halves and Lut2 follow simple ranges.
    #[rustfmt::skip]
    const LUT0_LOW: [u8; 128] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        8, 12, 16, 12, 12, 20, 12, 16, 24, 28, 12, 12, 32, 12, 36, 12, 44, 44, 44, 44, 44, 44, 44, 44, 44, 44, 32, 32, 24, 40, 28, 12,
        12, 48, 52, 52, 52, 48, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 24, 12, 28, 12, 12,
        12, 56, 60, 60, 60, 56, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 24, 12, 28, 12, 0,
    ];
    #[rustfmt::skip]
    const LUT1_LOW: [u8; 128] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1,
        1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1,
        1, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 1, 1, 1, 1, 0,
    ];
    let mut t = [[0u8; 512]; 4];
    let mut i = 0;
    while i < 256 {
        let b = i as u8;
        // LSB6 and MSB6: the last byte alone.
        t[0][i] = b & 0x3F;
        t[1][i] = b >> 2;
        // UTF8: continuation bytes give their parity (0x80..0xC0) or lead-byte class (0xC0..).
        t[2][i] = if i < 128 { LUT0_LOW[i] } else { (i >= 192) as u8 * 2 + (b & 1) };
        t[2][256 + i] = if i < 128 { LUT1_LOW[i] } else { (i >= 224) as u8 * 2 };
        // Signed: the magnitude class of each byte as a two's-complement number.
        let class = match b {
            0 => 0,
            1..=15 => 1,
            16..=63 => 2,
            64..=127 => 3,
            128..=191 => 4,
            192..=239 => 5,
            240..=254 => 6,
            255 => 7,
        };
        t[3][i] = class << 3;
        t[3][256 + i] = class;
        i += 1;
    }
    t
};

/// What an insert-and-copy length symbol stands for (Section 5).
#[derive(Clone, Copy)]
struct Command {
    insert_base: u32,
    copy_base: u32,
    insert_extra: u8,
    copy_extra: u8,
    /// The distance is the last one, with no distance symbol.
    reuse_distance: bool,
}

#[rustfmt::skip]
const INSERT_BASE: [u32; 24] = [0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594];
#[rustfmt::skip]
const INSERT_EXTRA: [u8; 24] = [0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24];
#[rustfmt::skip]
const COPY_BASE: [u32; 24] = [2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118];
#[rustfmt::skip]
const COPY_EXTRA: [u8; 24] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24];

static COMMANDS: [Command; MAX_ALPHABET] = {
    // Each 64-symbol cell: the first insert and copy length codes of its 8 × 8 square.
    const CELL_INSERT: [usize; 11] = [0, 0, 0, 0, 8, 8, 0, 16, 8, 16, 16];
    const CELL_COPY: [usize; 11] = [0, 8, 0, 8, 0, 8, 16, 0, 16, 8, 16];
    let mut t = [Command { insert_base: 0, copy_base: 0, insert_extra: 0, copy_extra: 0, reuse_distance: false }; MAX_ALPHABET];
    let mut sym = 0;
    while sym < MAX_ALPHABET {
        let cell = sym >> 6;
        let insert = CELL_INSERT[cell] + ((sym >> 3) & 7);
        let copy = CELL_COPY[cell] + (sym & 7);
        t[sym] = Command {
            insert_base: INSERT_BASE[insert],
            copy_base: COPY_BASE[copy],
            insert_extra: INSERT_EXTRA[insert],
            copy_extra: COPY_EXTRA[copy],
            reuse_distance: cell < 2,
        };
        sym += 1;
    }
    t
};

#[rustfmt::skip]
const BLOCK_COUNT_BASE: [u32; 26] = [
    1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625,
];
#[rustfmt::skip]
const BLOCK_COUNT_EXTRA: [u8; 26] = [2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24];

/// The order in which the code length code's lengths are stored.
const CODE_LENGTH_ORDER: [usize; 18] = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15];
/// The fixed code for those lengths, by the next 4 bits: (bits used, length).
const CODE_LENGTH_CODE: [(u8, u8); 16] = {
    let mut t = [(0u8, 0u8); 16];
    let mut p = 0;
    while p < 16 {
        t[p] = match (p & 3, p & 4 != 0, p & 8 != 0) {
            (0, ..) => (2, 0),
            (2, ..) => (2, 3),
            (1, ..) => (2, 4),
            (_, false, _) => (3, 2),
            (_, true, false) => (4, 1),
            (_, true, true) => (4, 5),
        };
        p += 1;
    }
    t
};

/// Distance symbols 0..16: which of the last distances (0 the last) and the change to it.
const SHORT_DISTANCES: [(usize, i32); 16] =
    [(0, 0), (1, 0), (2, 0), (3, 0), (0, -1), (0, 1), (0, -2), (0, 2), (0, -3), (0, 3), (1, -1), (1, 1), (1, -2), (1, 2), (1, -3), (1, 3)];

/// Least-significant-bit-first reader; reading past the end gives zeros and counts them, so a
/// stream that needed them is reported truncated.
struct Bits<'a> {
    src: &'a [u8],
    pos: usize,
    buf: u64,
    count: u32,
    /// Zero bytes put in past the end.
    padded: u32,
}

impl<'a> Bits<'a> {
    /// Makes at least 57 bits available.
    #[inline(always)]
    fn refill(&mut self) {
        if self.count > 56 {
            return;
        }
        if let Some(w) = self.src.get(self.pos..self.pos + 8) {
            self.buf |= u64::from_le_bytes(w.try_into().unwrap()) << self.count;
            let taken = (63 - self.count) >> 3;
            self.pos += taken as usize;
            self.count += taken << 3;
        } else {
            self.refill_slow();
        }
    }

    #[cold]
    fn refill_slow(&mut self) {
        while self.count <= 56 {
            if let Some(&b) = self.src.get(self.pos) {
                self.buf |= (b as u64) << self.count;
                self.pos += 1;
            } else {
                self.padded += 1;
            }
            self.count += 8;
        }
    }

    #[inline(always)]
    fn consume(&mut self, n: u32) {
        self.buf >>= n;
        self.count -= n;
    }

    /// The next `n` (up to 24) bits.
    #[inline(always)]
    fn take(&mut self, n: u32) -> u32 {
        self.refill();
        let v = (self.buf & ((1u64 << n) - 1)) as u32;
        self.consume(n);
        v
    }

    /// Whether bits past the end of the input were used.
    #[inline]
    fn overran(&self) -> bool {
        self.count < 8 * self.padded
    }

    /// Drops the bits up to the next byte boundary: whether they were all zero.
    fn align(&mut self) -> bool {
        self.take(self.count & 7) == 0
    }

    /// The next byte's position (the reader is at a byte boundary).
    fn byte_pos(&self) -> usize {
        (self.pos + self.padded as usize).saturating_sub((self.count / 8) as usize)
    }

    /// The next `n` whole bytes (the reader is at a byte boundary), read past; None if the input
    /// ends first.
    fn bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        let start = self.byte_pos();
        let bytes = self.src.get(start..start.checked_add(n)?)?;
        self.pos = start + n;
        self.buf = 0;
        self.count = 0;
        self.padded = 0;
        Some(bytes)
    }
}

/// The next symbol of the code whose table starts `table`.
#[inline(always)]
fn read_symbol(table: &[u32], bits: &mut Bits) -> usize {
    bits.refill();
    let mut e = table[(bits.buf & 0xFF) as usize];
    if e & 0xFF > ROOT {
        let sub = (e & 0xFF) - ROOT;
        bits.consume(ROOT);
        e = table[(e >> 16) as usize + (bits.buf & ((1 << sub) - 1)) as usize];
    }
    bits.consume(e & 0xFF);
    (e >> 16) as usize
}

/// Appends to `table` the decoding table of the code of `lengths`: a complete canonical code, or
/// one symbol whose code is empty. A first-level entry is the code's length and symbol << 16, or
/// for codes longer than [`ROOT`], ROOT + the second level's index bits and its offset << 16; a
/// second-level entry is the length past ROOT and the symbol << 16.
fn build_table(table: &mut Vec<u32>, lengths: &[u8]) {
    let start = table.len();
    let mut counts = [0u16; 16];
    let mut last = 0;
    for (sym, &len) in lengths.iter().enumerate() {
        counts[len as usize] += 1;
        if len != 0 {
            last = sym;
        }
    }
    counts[0] = 0;
    let size = 1usize << ROOT;
    if counts.iter().sum::<u16>() == 1 {
        table.resize(start + size, (last as u32) << 16);
        return;
    }
    let mut next = [0u32; 16];
    let mut code = 0u32;
    for len in 1..16 {
        code = (code + counts[len - 1] as u32) << 1;
        next[len] = code;
    }
    // Codes bit-reversed (the stream holds them first bit first), and for each first-level prefix
    // the longest code under it.
    let mut codes = [0u16; MAX_ALPHABET];
    let mut longest = [0u8; 1 << ROOT];
    for (sym, &len) in lengths.iter().enumerate() {
        if len == 0 {
            continue;
        }
        let c = next[len as usize];
        next[len as usize] += 1;
        let rev = c.reverse_bits() >> (32 - len as u32);
        codes[sym] = rev as u16;
        if len as u32 > ROOT {
            let prefix = rev as usize & (size - 1);
            longest[prefix] = longest[prefix].max(len);
        }
    }
    table.resize(start + size, 0);
    for (prefix, &long) in longest.iter().enumerate() {
        if long != 0 {
            let bits = long as u32 - ROOT;
            table[start + prefix] = (ROOT + bits) | (((table.len() - start) as u32) << 16);
            table.resize(table.len() + (1 << bits), 0);
        }
    }
    for (sym, &len) in lengths.iter().enumerate() {
        if len == 0 {
            continue;
        }
        let (len, rev) = (len as u32, codes[sym] as usize);
        if len <= ROOT {
            for i in (rev..size).step_by(1 << len) {
                table[start + i] = len | ((sym as u32) << 16);
            }
        } else {
            let link = table[start + (rev & (size - 1))];
            let (sub_bits, offset) = ((link & 0xFF) - ROOT, start + (link >> 16) as usize);
            for i in ((rev >> ROOT)..1 << sub_bits).step_by(1 << (len - ROOT)) {
                table[offset + i] = (len - ROOT) | ((sym as u32) << 16);
            }
        }
    }
}

/// Reads a prefix code over `alphabet` symbols (Section 3) and appends its table to `table`.
fn read_prefix_code(bits: &mut Bits, alphabet: usize, table: &mut Vec<u32>) -> Result<(), BrotliError> {
    let mut lengths = [0u8; MAX_ALPHABET];
    let kind = bits.take(2);
    if kind == 1 {
        // Simple: up to four symbols.
        let count = bits.take(2) as usize + 1;
        let width = usize::BITS - (alphabet - 1).leading_zeros();
        let mut symbols = [0usize; 4];
        for i in 0..count {
            let s = bits.take(width) as usize;
            if s >= alphabet || symbols[..i].contains(&s) {
                return Err(BrotliError::Invalid);
            }
            symbols[i] = s;
        }
        let shape: &[u8] = match count {
            1 => &[1],
            2 => &[1, 1],
            3 => &[1, 2, 2],
            _ if bits.take(1) == 0 => &[2, 2, 2, 2],
            _ => &[1, 2, 3, 3],
        };
        for (&s, &len) in symbols.iter().zip(shape) {
            lengths[s] = len;
        }
        build_table(table, &lengths[..alphabet]);
        return Ok(());
    }

    // Complex: the code lengths, themselves coded. First that code's lengths, skipping `kind`.
    let mut cl_lengths = [0u8; 18];
    let mut space = 32i32;
    let mut used = 0;
    for &sym in &CODE_LENGTH_ORDER[kind as usize..] {
        bits.refill();
        let (n, len) = CODE_LENGTH_CODE[(bits.buf & 15) as usize];
        bits.consume(n as u32);
        cl_lengths[sym] = len;
        if len != 0 {
            space -= 32 >> len;
            used += 1;
            if space <= 0 {
                break;
            }
        }
    }
    if used != 1 && space != 0 {
        return Err(BrotliError::Invalid);
    }
    // Its table goes after the others for now.
    let cl_start = table.len();
    build_table(table, &cl_lengths);

    let mut space = 32768i32;
    let mut sym = 0;
    let mut prev_len = 8u8;
    let (mut repeat, mut repeat_len) = (0usize, 0u8);
    while sym < alphabet && space > 0 {
        let c = read_symbol(&table[cl_start..], bits) as u8;
        if c < 16 {
            repeat = 0;
            lengths[sym] = c;
            sym += 1;
            if c != 0 {
                prev_len = c;
                space -= 32768 >> c;
            }
            continue;
        }
        // 16 repeats the last non-zero length, 17 zero; a run of the same code extends the count.
        let (extra, len) = if c == 16 { (2, prev_len) } else { (3, 0) };
        if repeat_len != len {
            repeat = 0;
            repeat_len = len;
        }
        let old = repeat;
        if repeat > 0 {
            repeat = (repeat - 2) << extra;
        }
        repeat += bits.take(extra) as usize + 3;
        let added = repeat - old;
        if added > alphabet - sym {
            return Err(BrotliError::Invalid);
        }
        lengths[sym..sym + added].fill(len);
        sym += added;
        if len != 0 {
            space -= (added as i32) * (32768 >> len);
        }
    }
    if space != 0 {
        return Err(BrotliError::Invalid);
    }
    table.truncate(cl_start);
    build_table(table, &lengths[..alphabet]);
    Ok(())
}

/// The 1..=256 count of block types and prefix trees (Section 9.2).
fn read_count(bits: &mut Bits) -> usize {
    if bits.take(1) == 0 {
        return 1;
    }
    match bits.take(3) {
        0 => 2,
        n => (1 << n) + bits.take(n) as usize + 1,
    }
}

/// A block count (Section 6).
fn read_block_count(table: &[u32], bits: &mut Bits) -> u32 {
    let code = read_symbol(table, bits);
    BLOCK_COUNT_BASE[code] + bits.take(BLOCK_COUNT_EXTRA[code] as u32)
}

/// Reads a context map of `size` entries over `trees` prefix trees (Section 7.3) into `map`,
/// using `scratch` for its code's table.
fn read_context_map(bits: &mut Bits, size: usize, trees: usize, map: &mut Vec<u8>, scratch: &mut Vec<u32>) -> Result<(), BrotliError> {
    map.clear();
    map.resize(size, 0);
    if trees < 2 {
        return Ok(());
    }
    let max_run = if bits.take(1) == 1 { bits.take(4) as usize + 1 } else { 0 };
    scratch.clear();
    read_prefix_code(bits, trees + max_run, scratch)?;
    let mut i = 0;
    while i < size {
        match read_symbol(scratch, bits) {
            0 => i += 1,
            run if run <= max_run => {
                // Runs of zeros: the map is zero already.
                let n = (1 << run) + bits.take(run as u32) as usize;
                if n > size - i {
                    return Err(BrotliError::Invalid);
                }
                i += n;
            }
            v => {
                map[i] = (v - max_run) as u8;
                i += 1;
            }
        }
    }
    if bits.take(1) == 1 {
        // Inverse move-to-front.
        let mut order: [u8; 256] = std::array::from_fn(|i| i as u8);
        for v in map.iter_mut() {
            let index = *v as usize;
            let value = order[index];
            order.copy_within(0..index, 1);
            order[0] = value;
            *v = value;
        }
    }
    Ok(())
}

/// The prefix codes of one kind in a meta-block, their tables one after another.
#[derive(Default)]
struct Group {
    table: Vec<u32>,
    starts: Vec<usize>,
}

impl Group {
    fn read(&mut self, bits: &mut Bits, count: usize, alphabet: usize) -> Result<(), BrotliError> {
        self.table.clear();
        self.starts.clear();
        for _ in 0..count {
            self.starts.push(self.table.len());
            read_prefix_code(bits, alphabet, &mut self.table)?;
        }
        Ok(())
    }

    #[inline(always)]
    fn tree(&self, i: usize) -> &[u32] {
        &self.table[self.starts[i]..]
    }
}

/// One block category's types and counts (Section 6).
#[derive(Default)]
struct Blocks {
    types: usize,
    current: usize,
    previous: usize,
    /// Symbols left in the current block.
    left: u32,
    type_table: Vec<u32>,
    count_table: Vec<u32>,
}

impl Blocks {
    fn read_header(&mut self, bits: &mut Bits) -> Result<(), BrotliError> {
        self.types = read_count(bits);
        self.current = 0;
        self.previous = 1;
        if self.types < 2 {
            // One block for the whole meta-block (at most 2^24 symbols).
            self.left = u32::MAX;
            return Ok(());
        }
        self.type_table.clear();
        read_prefix_code(bits, self.types + 2, &mut self.type_table)?;
        self.count_table.clear();
        read_prefix_code(bits, 26, &mut self.count_table)?;
        self.left = read_block_count(&self.count_table, bits);
        Ok(())
    }

    /// Reads the next block's type and count.
    #[cold]
    fn switch(&mut self, bits: &mut Bits) {
        let next = match read_symbol(&self.type_table, bits) {
            0 => self.previous,
            1 => (self.current + 1) % self.types,
            sym => sym - 2,
        };
        self.previous = self.current;
        self.current = next;
        self.left = read_block_count(&self.count_table, bits);
    }
}

struct Decoder<'a> {
    bits: Bits<'a>,
    out: Vec<u8>,
    limit: usize,
    /// The largest backward distance: (1 << WBITS) - 16.
    window: usize,
    /// The last four distances, the latest first.
    last: [usize; 4],
    /// Literals, insert-and-copy lengths, distances.
    blocks: [Blocks; 3],
    /// The context mode of each literal block type.
    modes: [u8; 256],
    lit_map: Vec<u8>,
    dist_map: Vec<u8>,
    lit: Group,
    cmd: Group,
    dist: Group,
}

impl<'a> Decoder<'a> {
    fn run(&mut self) -> Result<(), BrotliError> {
        let wbits = self.read_window_bits()?;
        self.window = (1 << wbits) - 16;
        loop {
            let last = self.bits.take(1) == 1;
            if last && self.bits.take(1) == 1 {
                break;
            }
            let nibbles = self.bits.take(2);
            if nibbles == 3 {
                // Metadata: skipped.
                if self.bits.take(1) != 0 {
                    return Err(BrotliError::Invalid);
                }
                let count = self.bits.take(2);
                let mut len = 0usize;
                for i in 0..count {
                    let b = self.bits.take(8) as usize;
                    if i + 1 == count && count > 1 && b == 0 {
                        return Err(BrotliError::Invalid);
                    }
                    len |= b << (8 * i);
                }
                if count > 0 {
                    len += 1;
                }
                self.skip_to_bytes(len)?;
            } else {
                let nibbles = nibbles + 4;
                let mut len = 0usize;
                for i in 0..nibbles {
                    let v = self.bits.take(4) as usize;
                    if i + 1 == nibbles && nibbles > 4 && v == 0 {
                        return Err(BrotliError::Invalid);
                    }
                    len |= v << (4 * i);
                }
                let len = len + 1;
                let uncompressed = !last && self.bits.take(1) == 1;
                if self.bits.overran() {
                    return Err(BrotliError::Truncated);
                }
                if len > self.limit - self.out.len() {
                    return Err(BrotliError::TooLarge);
                }
                if uncompressed {
                    let bytes = self.skip_to_bytes(len)?;
                    self.out.extend_from_slice(bytes);
                } else {
                    self.compressed(len)?;
                }
            }
            if self.bits.overran() {
                return Err(BrotliError::Truncated);
            }
            if last {
                break;
            }
        }
        if self.bits.overran() {
            return Err(BrotliError::Truncated);
        }
        if !self.bits.align() {
            return Err(BrotliError::Invalid);
        }
        if self.bits.byte_pos() != self.bits.src.len() {
            return Err(BrotliError::TrailingData);
        }
        Ok(())
    }

    /// WBITS, 10..=24 (Section 9.1); the large-window extension is refused.
    fn read_window_bits(&mut self) -> Result<u32, BrotliError> {
        if self.bits.take(1) == 0 {
            return Ok(16);
        }
        match self.bits.take(3) {
            0 => match self.bits.take(3) {
                0 => Ok(17),
                1 => Err(BrotliError::Invalid),
                n => Ok(8 + n),
            },
            n => Ok(17 + n),
        }
    }

    /// Checks the bits up to the byte boundary are zero, then reads past `n` whole bytes.
    fn skip_to_bytes(&mut self, n: usize) -> Result<&'a [u8], BrotliError> {
        if self.bits.overran() {
            return Err(BrotliError::Truncated);
        }
        if !self.bits.align() {
            return Err(BrotliError::Invalid);
        }
        self.bits.bytes(n).ok_or(BrotliError::Truncated)
    }

    /// A compressed meta-block of `len` bytes: its header (Section 9.2), then its commands.
    fn compressed(&mut self, len: usize) -> Result<(), BrotliError> {
        let Self { bits, out, window, last, blocks, modes, lit_map, dist_map, lit, cmd, dist, .. } = self;
        for b in blocks.iter_mut() {
            b.read_header(bits)?;
        }
        let postfix = bits.take(2);
        let direct = (bits.take(4) << postfix) as usize;
        for m in &mut modes[..blocks[0].types] {
            *m = bits.take(2) as u8;
        }
        let lit_trees = read_count(bits);
        // The literal code group's table is free until the codes are read.
        read_context_map(bits, 64 * blocks[0].types, lit_trees, lit_map, &mut lit.table)?;
        let dist_trees = read_count(bits);
        read_context_map(bits, 4 * blocks[2].types, dist_trees, dist_map, &mut lit.table)?;
        lit.read(bits, lit_trees, 256)?;
        cmd.read(bits, blocks[1].types, MAX_ALPHABET)?;
        dist.read(bits, dist_trees, 16 + direct + (48 << postfix))?;
        if bits.overran() {
            return Err(BrotliError::Truncated);
        }

        let [lit_blocks, cmd_blocks, dist_blocks] = blocks;
        let start = out.len();
        let end = start + len;
        out.resize(end, 0);
        let buf = &mut out[..];
        let mut pos = start;
        let mut p1 = if pos > 0 { buf[pos - 1] } else { 0 };
        let mut p2 = if pos > 1 { buf[pos - 2] } else { 0 };
        loop {
            if bits.overran() {
                return Err(BrotliError::Truncated);
            }
            if cmd_blocks.left == 0 {
                cmd_blocks.switch(bits);
            }
            cmd_blocks.left -= 1;
            let c = COMMANDS[read_symbol(cmd.tree(cmd_blocks.current), bits)];
            let insert = (c.insert_base + bits.take(c.insert_extra as u32)) as usize;
            let copy = (c.copy_base + bits.take(c.copy_extra as u32)) as usize;
            if insert > end - pos {
                return Err(BrotliError::Invalid);
            }

            let mut context = &CONTEXT[modes[lit_blocks.current] as usize];
            let mut map = &lit_map[64 * lit_blocks.current..][..64];
            for out_byte in &mut buf[pos..pos + insert] {
                if lit_blocks.left == 0 {
                    lit_blocks.switch(bits);
                    context = &CONTEXT[modes[lit_blocks.current] as usize];
                    map = &lit_map[64 * lit_blocks.current..][..64];
                }
                lit_blocks.left -= 1;
                let id = context[p1 as usize] | context[256 + p2 as usize];
                let b = read_symbol(lit.tree(map[id as usize] as usize), bits) as u8;
                *out_byte = b;
                p2 = p1;
                p1 = b;
            }
            pos += insert;
            if pos == end {
                break;
            }

            let (distance, reused) = if c.reuse_distance {
                (last[0], true)
            } else {
                if dist_blocks.left == 0 {
                    dist_blocks.switch(bits);
                }
                dist_blocks.left -= 1;
                let id = copy.min(5) - 2;
                let code = read_symbol(dist.tree(dist_map[4 * dist_blocks.current + id] as usize), bits);
                let distance = if code < 16 {
                    let (which, delta) = SHORT_DISTANCES[code];
                    let d = last[which] as i64 + delta as i64;
                    if d <= 0 {
                        return Err(BrotliError::Invalid);
                    }
                    d as usize
                } else if code < 16 + direct {
                    code - 15
                } else {
                    let code = code - direct - 16;
                    let extra = 1 + (code as u32 >> (postfix + 1));
                    let high = code >> postfix;
                    let offset = ((2 + (high & 1)) << extra) - 4;
                    ((offset + bits.take(extra) as usize) << postfix) + (code & ((1 << postfix) - 1)) + direct + 1
                };
                (distance, code == 0)
            };

            let reach = (*window).min(pos);
            let written = if distance > reach {
                // A static dictionary word (Section 8).
                if !(4..=24).contains(&copy) {
                    return Err(BrotliError::Invalid);
                }
                let word_id = distance - reach - 1;
                let index_bits = NDBITS[copy] as u32;
                let transform = word_id >> index_bits;
                if transform >= TRANSFORMS.len() {
                    return Err(BrotliError::Invalid);
                }
                let at = DOFFSET[copy] as usize + (word_id & ((1 << index_bits) - 1)) * copy;
                let mut word = [0u8; 38];
                let n = transform_word(&DICTIONARY[at..at + copy], transform, &mut word);
                if n > end - pos {
                    return Err(BrotliError::Invalid);
                }
                buf[pos..pos + n].copy_from_slice(&word[..n]);
                n
            } else {
                if !reused {
                    *last = [distance, last[0], last[1], last[2]];
                }
                if copy > end - pos {
                    return Err(BrotliError::Invalid);
                }
                copy_match(buf, pos, distance, copy);
                copy
            };
            // A command may write nothing (a word its transform empties), but such a word's ID is
            // at least 34 · 1024, which only distance codes with extra bits reach (the last
            // distances were within the output), so every command reads input.
            pos += written;
            if pos == end {
                break;
            }
            p1 = if pos > 0 { buf[pos - 1] } else { 0 };
            p2 = if pos > 1 { buf[pos - 2] } else { 0 };
        }
        Ok(())
    }
}

/// Copies `len` bytes from `distance` back to `pos` (the source may overlap what is written).
#[inline]
fn copy_match(buf: &mut [u8], pos: usize, distance: usize, len: usize) {
    if distance >= 16 && len <= 64 && buf.len() - pos >= len.next_multiple_of(16) {
        // Short copies in 16-byte pieces, which may write past `len` into bytes written later;
        // each piece reads only bytes before the piece it writes.
        for i in (0..len).step_by(16) {
            let piece: [u8; 16] = buf[pos - distance + i..][..16].try_into().unwrap();
            buf[pos + i..][..16].copy_from_slice(&piece);
        }
    } else if distance >= len {
        buf.copy_within(pos - distance..pos - distance + len, pos);
    } else if distance == 1 {
        let b = buf[pos - 1];
        buf[pos..pos + len].fill(b);
    } else {
        // The pattern repeats every `distance` bytes; copy it in doubling pieces.
        let (mut at, mut step) = (pos, distance);
        let end = pos + len;
        while at < end {
            let n = step.min(end - at);
            buf.copy_within(at - step..at - step + n, at);
            at += n;
            step *= 2;
        }
    }
}

/// Writes transform `id` of `word` to `out`: the length written.
fn transform_word(word: &[u8], id: usize, out: &mut [u8; 38]) -> usize {
    let (prefix, kind, suffix) = TRANSFORMS[id];
    out[..prefix.len()].copy_from_slice(prefix);
    let mut n = prefix.len();
    let body = match kind {
        k if k > OMIT_LAST => &word[..word.len().saturating_sub((k - OMIT_LAST) as usize)],
        k if k > OMIT_FIRST => &word[((k - OMIT_FIRST) as usize).min(word.len())..],
        _ => word,
    };
    let body_out = &mut out[n..n + body.len()];
    body_out.copy_from_slice(body);
    match kind {
        FERMENT_FIRST if !body.is_empty() => {
            ferment(body_out, 0);
        }
        FERMENT_ALL => {
            let mut i = 0;
            while i < body_out.len() {
                i += ferment(body_out, i);
            }
        }
        _ => {}
    }
    n += body.len();
    out[n..n + suffix.len()].copy_from_slice(suffix);
    n + suffix.len()
}

/// Upper-cases the character at `i` of `word` the way Section 8 defines: an ASCII letter's case,
/// or a bit of a 2- or 3-byte UTF-8 sequence's next bytes. The character's length in bytes.
fn ferment(word: &mut [u8], i: usize) -> usize {
    match word[i] {
        b @ 0..=191 => {
            if b.is_ascii_lowercase() {
                word[i] ^= 32;
            }
            1
        }
        192..=223 => {
            if let Some(b) = word.get_mut(i + 1) {
                *b ^= 32;
            }
            2
        }
        _ => {
            if let Some(b) = word.get_mut(i + 2) {
                *b ^= 5;
            }
            3
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::compress::checksum::crc32;

    /// The tables written out from the RFC hold what it says they hold: the CRC-32 checks it gives
    /// for the dictionary, the transforms (each as prefix, 0, elementary transform, suffix, 0) and
    /// the context lookups.
    #[test]
    fn tables_match_the_rfc_checks() {
        assert_eq!(crc32(0, DICTIONARY), 0x5136_CB04);
        assert_eq!(DOFFSET[24] as usize + (24 << NDBITS[24]), DICTIONARY.len());
        let mut serial = Vec::new();
        for (prefix, kind, suffix) in TRANSFORMS {
            serial.extend_from_slice(prefix);
            serial.extend_from_slice(&[0, kind]);
            serial.extend_from_slice(suffix);
            serial.push(0);
        }
        assert_eq!((serial.len(), crc32(0, &serial)), (648, 0x3D96_5F81));
        let lut0: Vec<u8> = CONTEXT[2][..256].to_vec();
        let lut1: Vec<u8> = CONTEXT[2][256..].to_vec();
        let lut2: Vec<u8> = CONTEXT[3][256..].to_vec();
        assert_eq!(crc32(0, &lut0), 0x8E91_EFB7);
        assert_eq!(crc32(0, &lut1), 0xD01A_32F4);
        assert_eq!(crc32(0, &lut2), 0x0DD7_A0D6);
        assert!(CONTEXT[3][..256].iter().zip(&lut2).all(|(&a, &b)| a == b << 3));
    }

    fn data(name: &str) -> Vec<u8> {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/data/brotli/");
        std::fs::read(format!("{path}{name}")).unwrap()
    }

    /// Streams the reference encoder made from our own inputs, and what they decode to: every
    /// quality, windows of 2^10 and 2^24, an empty input, an incompressible one (uncompressed
    /// meta-blocks), 16-bit samples and a stream carrying a comment (a metadata block).
    const STREAMS: &[(&str, &str)] = &[
        ("text.q0.br", "text.txt"),
        ("text.q1.br", "text.txt"),
        ("text.q2.br", "text.txt"),
        ("text.q3.br", "text.txt"),
        ("text.q4.br", "text.txt"),
        ("text.q5.br", "text.txt"),
        ("text.q6.br", "text.txt"),
        ("text.q7.br", "text.txt"),
        ("text.q8.br", "text.txt"),
        ("text.q9.br", "text.txt"),
        ("text.q10.br", "text.txt"),
        ("text.q11.br", "text.txt"),
        ("text.w10.br", "text.txt"),
        ("text.w24.br", "text.txt"),
        ("text.comment.br", "text.txt"),
        ("samples.q11.br", "samples.bin"),
        ("random.q9.br", "random.bin"),
        ("empty.q0.br", ""),
        ("empty.q11.br", ""),
    ];

    #[test]
    fn decodes_reference_streams() {
        for &(stream, source) in STREAMS {
            let stream = data(stream);
            let want = if source.is_empty() { Vec::new() } else { data(source) };
            assert_eq!(decompress(&stream, want.len()).as_deref(), Ok(&want[..]), "{source}");
            if !want.is_empty() {
                assert_eq!(decompress(&stream, want.len() - 1), Err(BrotliError::TooLarge));
            }
        }
        // The large-window extension isn't RFC 7932.
        assert_eq!(decompress(&data("text.large-window.br"), 1 << 20), Err(BrotliError::Invalid));
    }

    #[test]
    fn word_transforms() {
        let mut out = [0u8; 38];
        let mut word = |w: &[u8], id| {
            let n = transform_word(w, id, &mut out);
            out[..n].to_vec()
        };
        assert_eq!(word(b"time", 0), b"time");
        assert_eq!(word(b"time", 9), b"Time");
        assert_eq!(word(b"time", 44), b"TIME");
        assert_eq!(word(b"time", 73), b" the time of the ");
        assert_eq!(word(b"time", 49), b"timing ");
        assert_eq!(word(b"time", 54), b"");
        assert_eq!(word(b"times", 3), b"imes");
        assert_eq!(word(b"times", 64), b"");
        assert_eq!(word(b"time", 102), b"\xc2\xa0time");
        // Two- and three-byte UTF-8 characters change a bit of a following byte.
        assert_eq!(word("été".as_bytes(), 9), "Été".as_bytes());
        assert_eq!(word("été".as_bytes(), 44), "ÉTÉ".as_bytes());
        assert_eq!(word(&[0xE0, 0xA4, 0xAA, b'a'], 44), [0xE0, 0xA4, 0xAF, b'A']);
        assert_eq!(word(&[b'a', 0xC3], 44), [b'A', 0xC3]);
    }

    /// Writes bits first bit first, as the stream holds them.
    #[derive(Default)]
    struct Writer {
        bytes: Vec<u8>,
        bits: u32,
    }

    impl Writer {
        fn put(&mut self, value: u32, n: u32) -> &mut Self {
            for i in 0..n {
                if self.bits.is_multiple_of(8) {
                    self.bytes.push(0);
                }
                *self.bytes.last_mut().unwrap() |= ((value >> i & 1) as u8) << (self.bits % 8);
                self.bits += 1;
            }
            self
        }

        fn align(&mut self) -> &mut Self {
            self.bits = self.bits.next_multiple_of(8);
            self
        }

        fn bytes(&mut self, b: &[u8]) -> &mut Self {
            self.align();
            self.bytes.extend_from_slice(b);
            self.bits += 8 * b.len() as u32;
            self
        }
    }

    #[test]
    fn stream_framing() {
        // WBITS 16, then a last, empty meta-block.
        assert_eq!(decompress(&[0b110], 0), Ok(vec![]));
        assert_eq!(decompress(&[0b110 | 0x80], 0), Err(BrotliError::Invalid), "padding must be zero");
        assert_eq!(decompress(&[0b110, 0], 0), Err(BrotliError::TrailingData));
        assert_eq!(decompress(&[], 0), Err(BrotliError::Truncated));
        assert_eq!(decompress(&[0b0010_0011], 0), Err(BrotliError::Invalid), "the large-window marker");

        // Metadata (skipped), an uncompressed meta-block, metadata as the last meta-block.
        let stream = |meta_bytes: u32, fill: u32| {
            let mut w = Writer::default();
            w.put(0, 1).put(0, 1).put(3, 2).put(0, 1).put(meta_bytes, 2).put(4, 8);
            if meta_bytes == 2 {
                w.put(0, 8);
            }
            let pad = w.bits.next_multiple_of(8) - w.bits;
            w.put(fill, pad).bytes(b"skip!");
            w.put(0, 1).put(0, 2).put(5, 16).put(1, 1).bytes(b"hello!");
            w.put(1, 1).put(0, 1).put(3, 2).put(0, 1).put(0, 2);
            w.bytes.clone()
        };
        assert_eq!(decompress(&stream(1, 0), 6).as_deref(), Ok(&b"hello!"[..]));
        assert_eq!(decompress(&stream(1, 1), 6), Err(BrotliError::Invalid), "metadata fill bits");
        assert_eq!(decompress(&stream(2, 0), 6), Err(BrotliError::Invalid), "a zero last length byte");
        assert_eq!(decompress(&stream(1, 0), 5), Err(BrotliError::TooLarge));
        let s = stream(1, 0);
        for n in 0..s.len() {
            assert_eq!(decompress(&s[..n], 6), Err(BrotliError::Truncated), "cut at {n}");
        }

        // A five-nibble length whose last nibble is zero.
        let mut w = Writer::default();
        w.put(0, 1).put(0, 1).put(1, 2).put(0, 20);
        assert_eq!(decompress(&w.bytes, 1 << 20), Err(BrotliError::Invalid));
    }

    /// A compressed meta-block written by hand: simple prefix codes of one, two and three symbols,
    /// literal block switches, a context map with runs of zeros and move-to-front, a dictionary
    /// word with a transform, and a copy at the last distance.
    #[test]
    fn hand_written_meta_block() {
        let mut w = Writer::default();
        // WBITS 16; the last meta-block, 27 bytes.
        w.put(0, 1).put(1, 1).put(0, 1).put(0, 2).put(26, 16);
        // Two literal block types: the type code is the one symbol 1 (the next type), the count
        // code the one symbol 0 (1..4 by 2 bits); the first block is 3 long.
        w.put(1, 1).put(0, 3);
        w.put(1, 2).put(0, 2).put(1, 2);
        w.put(1, 2).put(0, 2).put(0, 5);
        w.put(2, 2);
        // One insert-and-copy and one distance block type; NPOSTFIX 0, NDIRECT 0; LSB6 for both
        // literal block types.
        w.put(0, 1).put(0, 1).put(0, 2).put(0, 4).put(0, 2).put(0, 2);
        // Two literal trees; the map (type 0 → tree 0, type 1 → tree 1) after move-to-front is 64
        // zeros, a 1 and 63 zeros. RLEMAX 6; the code: 6 (64.. zeros) "0", 5 (32.. zeros) "10",
        // 7 (value 1) "11".
        w.put(1, 1).put(0, 3).put(1, 1).put(5, 4);
        w.put(1, 2).put(2, 2).put(6, 3).put(7, 3).put(5, 3);
        w.put(0, 1).put(0, 6);
        w.put(1, 1).put(1, 1);
        w.put(1, 1).put(0, 1).put(31, 5);
        w.put(1, 1);
        // One distance tree.
        w.put(0, 1);
        // Literal trees: 'a' and 'b'. Commands: symbol 178 (insert 6 or 7, copy 4, a distance
        // code). Distances: symbols 0 (the last distance) "0" and 38 (12 extra bits, 8189..) "1".
        w.put(1, 2).put(0, 2).put(b'a' as u32, 8);
        w.put(1, 2).put(0, 2).put(b'b' as u32, 8);
        w.put(1, 2).put(0, 2).put(178, 10);
        w.put(1, 2).put(1, 2).put(0, 6).put(38, 6);

        // Insert 6: "aaa", switch to type 1 (4 long), "bbb"; distance 8189 + 1034 = 9223, past the
        // 6 bytes written: word 9216 = transform 9 (first letter upper-cased) of "time".
        w.put(0, 1).put(3, 2).put(1, 1).put(1034, 12);
        // Insert 7: "b", type 0 (4 long) "aaaa", type 1 (2 long) "bb"; copy 4 from the last
        // distance, 4 (the dictionary word didn't change it).
        w.put(1, 1).put(3, 2).put(1, 2).put(0, 1);
        // Insert 6: "aaaa", "bb", which ends the meta-block (the copy is ignored).
        w.put(0, 1).put(3, 2).put(1, 2);
        let stream = w.bytes.clone();
        assert_eq!(decompress(&stream, 27).as_deref(), Ok(&b"aaabbbTimebaaaabbaabbaaaabb"[..]));
    }

    /// Damaged streams: every cut and many bit flips must give an error or some output within the
    /// limit, never a panic.
    #[test]
    fn damaged_streams() {
        for name in ["text.q11.br", "text.q1.br", "samples.q11.br", "random.q9.br", "text.comment.br"] {
            let stream = data(name);
            for n in 0..stream.len() {
                assert!(decompress(&stream[..n], 1 << 20).is_err(), "{name} cut at {n}");
            }
            let mut damaged = stream.clone();
            let step = if cfg!(debug_assertions) { 7 } else { 1 };
            for bit in (0..stream.len() * 8).step_by(step) {
                damaged[bit / 8] ^= 1 << (bit % 8);
                if let Ok(out) = decompress(&damaged, 20_000) {
                    assert!(out.len() <= 20_000);
                }
                damaged[bit / 8] ^= 1 << (bit % 8);
            }
        }
        // Noise.
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        for len in 0..3000 {
            let noise: Vec<u8> = (0..len % 300)
                .map(|_| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    seed as u8
                })
                .collect();
            if let Ok(out) = decompress(&noise, 1 << 16) {
                assert!(out.len() <= 1 << 16);
            }
        }
    }

    /// Every `name.br` under `$DOVO_TEST_MEDIA/brotli` decodes to `name`; prints the best of three
    /// decode times.
    #[test]
    #[ignore]
    fn test_media_streams() {
        let Ok(root) = std::env::var("DOVO_TEST_MEDIA") else { return };
        let dir = std::path::Path::new(&root).join("brotli");
        let mut checked = 0;
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_none_or(|e| e != "br") {
                continue;
            }
            let want = std::fs::read(path.with_extension("")).unwrap();
            let stream = std::fs::read(&path).unwrap();
            let got = decompress(&stream, want.len());
            assert!(got.as_deref() == Ok(&want[..]), "{}: {:?}", path.display(), got.map(|g| g.len()));
            let time = (0..3)
                .map(|_| {
                    let start = std::time::Instant::now();
                    let _ = decompress(&stream, want.len());
                    start.elapsed()
                })
                .min()
                .unwrap();
            eprintln!(
                "{}: {} bytes in {:.2?} ({:.0} MB/s)",
                path.display(),
                want.len(),
                time,
                want.len() as f64 / time.as_secs_f64() / 1e6
            );
            checked += 1;
        }
        assert!(checked > 0, "no streams in {}", dir.display());
    }
}
