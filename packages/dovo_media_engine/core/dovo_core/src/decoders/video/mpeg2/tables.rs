//! Variable-length code tables, scans, quantiser matrices, and bit reader for MPEG-1 / MPEG-2
//! video (ISO/IEC 13818-2 Annex B and ISO/IEC 11172-2).

use std::sync::LazyLock;

/// A big-endian bit reader over a buffer padded with at least 16 zero bytes past `limit`
/// (reads past the end return zeros, so corrupt streams never read out of bounds).
pub(crate) struct Mpeg2Bits<'a> {
    data: &'a [u8],
    /// Bytes of real data in the buffer.
    limit: usize,
    /// Current bit position.
    pub(crate) pos: usize,
}

impl<'a> Mpeg2Bits<'a> {
    #[inline]
    pub(crate) fn new(data: &'a [u8], limit: usize, byte_offset: usize) -> Self {
        Self {
            data,
            limit,
            pos: byte_offset << 3,
        }
    }

    /// Whether the reader ran past the end of the real data.
    #[inline]
    pub(crate) fn overrun(&self) -> bool {
        self.pos > (self.limit << 3)
    }

    /// The next 32 bits (zeros past the end).
    #[inline]
    pub(crate) fn peek32(&self) -> u32 {
        let byte = self.pos >> 3;
        if byte >= self.limit {
            return 0;
        }
        let word = u64::from_be_bytes(self.data[byte..byte + 8].try_into().unwrap());
        ((word << (self.pos & 7)) >> 32) as u32
    }

    /// The next `n` bits (1..=32) without consuming them.
    #[inline]
    pub(crate) fn peek(&self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        (self.peek32() >> (32 - n)) as i32
    }

    #[inline]
    pub(crate) fn skip(&mut self, n: usize) {
        self.pos += n;
    }

    #[inline]
    pub(crate) fn read(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        let value = self.peek(n);
        self.pos += n;
        value
    }

    #[inline]
    pub(crate) fn flag(&mut self) -> bool {
        self.read(1) == 1
    }
}

/// A prefix-code lookup table with up to two levels: `root_bits` index the root, longer codes
/// continue in sub-tables. Entries: `value << 8 | length` for a code,
/// `offset << 8 | 0x80 | bits` for a sub-table, `0` for an invalid code.
pub(crate) struct Mpeg2Vlc {
    entries: Vec<i32>,
    root_bits: usize,
}

impl Mpeg2Vlc {
    pub(crate) const INVALID: i32 = i32::MIN;

    fn new(codes: &[(&str, i32)], root_bits: usize) -> Self {
        let mut table = vec![0i32; 1usize << root_bits];
        let mut long: std::collections::BTreeMap<usize, Vec<(usize, usize, i32)>> =
            std::collections::BTreeMap::new();

        for &(code, value) in codes {
            let length = code.len();
            let Ok(bits) = usize::from_str_radix(code, 2) else {
                continue;
            };
            if length <= root_bits {
                let shift = root_bits - length;
                let start = bits << shift;
                for i in 0..(1usize << shift) {
                    table[start + i] = (value << 8) | (length as i32);
                }
            } else {
                let rest_len = length - root_bits;
                let prefix = bits >> rest_len;
                let rest = bits & ((1usize << rest_len) - 1);
                long.entry(prefix)
                    .or_default()
                    .push((rest, rest_len, value));
            }
        }

        for (prefix, group) in long {
            let sub = group.iter().map(|e| e.1).max().unwrap_or(1);
            let offset = table.len();
            table.resize(offset + (1usize << sub), 0);
            table[prefix] = ((offset as i32) << 8) | 0x80 | (sub as i32);
            for (rest, rest_len, value) in group {
                let shift = sub - rest_len;
                let start = offset + (rest << shift);
                let total_len = (root_bits + rest_len) as i32;
                for i in 0..(1usize << shift) {
                    table[start + i] = (value << 8) | total_len;
                }
            }
        }

        Self {
            entries: table,
            root_bits,
        }
    }

    /// Reads one code; `Self::INVALID` for a code not in the table.
    #[inline]
    pub(crate) fn read(&self, bits: &mut Mpeg2Bits<'_>) -> i32 {
        let word = bits.peek32();
        let mut entry = self.entries[(word >> (32 - self.root_bits)) as usize];
        if entry & 0x80 != 0 {
            let sub = (entry & 0x7F) as usize;
            let index = ((word << self.root_bits) >> (32 - sub)) as usize;
            entry = self.entries[((entry >> 8) as usize) + index];
        }
        let length = (entry & 0x7F) as usize;
        if length == 0 {
            return Self::INVALID;
        }
        bits.pos += length;
        entry >> 8
    }
}

// Macroblock layer constants (Tables B.1 - B.4, B.9 - B.13).
pub(crate) const INCREMENT_STUFFING: i32 = 34;
pub(crate) const INCREMENT_ESCAPE: i32 = 35;

pub(crate) const MB_QUANT: i32 = 1;
pub(crate) const MB_FORWARD: i32 = 2;
pub(crate) const MB_BACKWARD: i32 = 4;
pub(crate) const MB_PATTERN: i32 = 8;
pub(crate) const MB_INTRA: i32 = 16;

// DCT coefficient markers (Tables B.14 and B.15).
pub(crate) const END_OF_BLOCK: i32 = 63;
pub(crate) const ESCAPE: i32 = 62;

/// macroblock_address_increment (Table B.1), with the MPEG-1 stuffing code.
pub(crate) static ADDRESS_INCREMENT: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("1", 1),
            ("011", 2),
            ("010", 3),
            ("0011", 4),
            ("0010", 5),
            ("00011", 6),
            ("00010", 7),
            ("0000111", 8),
            ("0000110", 9),
            ("00001011", 10),
            ("00001010", 11),
            ("00001001", 12),
            ("00001000", 13),
            ("00000111", 14),
            ("00000110", 15),
            ("0000010111", 16),
            ("0000010110", 17),
            ("0000010101", 18),
            ("0000010100", 19),
            ("0000010011", 20),
            ("0000010010", 21),
            ("00000100011", 22),
            ("00000100010", 23),
            ("00000100001", 24),
            ("00000100000", 25),
            ("00000011111", 26),
            ("00000011110", 27),
            ("00000011101", 28),
            ("00000011100", 29),
            ("00000011011", 30),
            ("00000011010", 31),
            ("00000011001", 32),
            ("00000011000", 33),
            ("00000001111", INCREMENT_STUFFING),
            ("00000001000", INCREMENT_ESCAPE),
        ],
        11,
    )
});

/// macroblock_type in I pictures (Table B.2).
pub(crate) static TYPE_I: LazyLock<Mpeg2Vlc> =
    LazyLock::new(|| Mpeg2Vlc::new(&[("1", MB_INTRA), ("01", MB_INTRA | MB_QUANT)], 2));

/// macroblock_type in P pictures (Table B.3).
pub(crate) static TYPE_P: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("1", MB_FORWARD | MB_PATTERN),
            ("01", MB_PATTERN),
            ("001", MB_FORWARD),
            ("00011", MB_INTRA),
            ("00010", MB_QUANT | MB_FORWARD | MB_PATTERN),
            ("00001", MB_QUANT | MB_PATTERN),
            ("000001", MB_QUANT | MB_INTRA),
        ],
        6,
    )
});

/// macroblock_type in B pictures (Table B.4).
pub(crate) static TYPE_B: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("10", MB_FORWARD | MB_BACKWARD),
            ("11", MB_FORWARD | MB_BACKWARD | MB_PATTERN),
            ("010", MB_BACKWARD),
            ("011", MB_BACKWARD | MB_PATTERN),
            ("0010", MB_FORWARD),
            ("0011", MB_FORWARD | MB_PATTERN),
            ("00011", MB_INTRA),
            ("00010", MB_QUANT | MB_FORWARD | MB_BACKWARD | MB_PATTERN),
            ("000011", MB_QUANT | MB_FORWARD | MB_PATTERN),
            ("000010", MB_QUANT | MB_BACKWARD | MB_PATTERN),
            ("000001", MB_QUANT | MB_INTRA),
        ],
        6,
    )
});

/// coded_block_pattern_420 (Table B.9).
pub(crate) static CODED_BLOCK_PATTERN: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("111", 60),
            ("1101", 4),
            ("1100", 8),
            ("1011", 16),
            ("1010", 32),
            ("10011", 12),
            ("10010", 48),
            ("10001", 20),
            ("10000", 40),
            ("01111", 28),
            ("01110", 44),
            ("01101", 52),
            ("01100", 56),
            ("01011", 1),
            ("01010", 61),
            ("01001", 2),
            ("01000", 62),
            ("001111", 24),
            ("001110", 36),
            ("001101", 3),
            ("001100", 63),
            ("0010111", 5),
            ("0010110", 9),
            ("0010101", 17),
            ("0010100", 33),
            ("0010011", 6),
            ("0010010", 10),
            ("0010001", 18),
            ("0010000", 34),
            ("00011111", 7),
            ("00011110", 11),
            ("00011101", 19),
            ("00011100", 35),
            ("00011011", 13),
            ("00011010", 49),
            ("00011001", 21),
            ("00011000", 41),
            ("00010111", 14),
            ("00010110", 50),
            ("00010101", 22),
            ("00010100", 42),
            ("00010011", 15),
            ("00010010", 51),
            ("00010001", 23),
            ("00010000", 43),
            ("00001111", 25),
            ("00001110", 37),
            ("00001101", 26),
            ("00001100", 38),
            ("00001011", 29),
            ("00001010", 45),
            ("00001001", 53),
            ("00001000", 57),
            ("00000111", 30),
            ("00000110", 46),
            ("00000101", 54),
            ("00000100", 58),
            ("000000111", 31),
            ("000000110", 47),
            ("000000101", 55),
            ("000000100", 59),
            ("000000011", 27),
            ("000000010", 39),
            ("000000001", 0),
        ],
        9,
    )
});

/// motion_code with its sign bit (Table B.10).
pub(crate) static MOTION_CODE: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    let magnitudes = [
        "01",
        "001",
        "0001",
        "000011",
        "0000101",
        "0000100",
        "0000011",
        "000001011",
        "000001010",
        "000001001",
        "0000010001",
        "0000010000",
        "0000001111",
        "0000001110",
        "0000001101",
        "0000001100",
    ];
    let mut owned: Vec<(String, i32)> = Vec::with_capacity(33);
    owned.push(("1".to_string(), 0));
    for (i, code) in magnitudes.iter().enumerate() {
        let val = (i + 1) as i32;
        owned.push((format!("{code}0"), val));
        owned.push((format!("{code}1"), -val));
    }
    let refs: Vec<(&str, i32)> = owned.iter().map(|(s, v)| (s.as_str(), *v)).collect();
    Mpeg2Vlc::new(&refs, 11)
});

/// dmvector (Table B.11).
pub(crate) static DM_VECTOR: LazyLock<Mpeg2Vlc> =
    LazyLock::new(|| Mpeg2Vlc::new(&[("0", 0), ("10", 1), ("11", -1)], 2));

/// dct_dc_size_luminance (Table B.12).
pub(crate) static DC_SIZE_LUMA: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("100", 0),
            ("00", 1),
            ("01", 2),
            ("101", 3),
            ("110", 4),
            ("1110", 5),
            ("11110", 6),
            ("111110", 7),
            ("1111110", 8),
            ("11111110", 9),
            ("111111110", 10),
            ("111111111", 11),
        ],
        9,
    )
});

/// dct_dc_size_chrominance (Table B.13).
pub(crate) static DC_SIZE_CHROMA: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    Mpeg2Vlc::new(
        &[
            ("00", 0),
            ("01", 1),
            ("10", 2),
            ("110", 3),
            ("1110", 4),
            ("11110", 5),
            ("111110", 6),
            ("1111110", 7),
            ("11111110", 8),
            ("111111110", 9),
            ("1111111110", 10),
            ("1111111111", 11),
        ],
        10,
    )
});

/// Codes of 12 bits and more shared by Table B.14 and B.15: `(code, run, level)`.
const SHARED_LONG: &[(&str, i32, i32)] = &[
    ("000000011100", 3, 3),
    ("000000010010", 4, 3),
    ("000000011110", 6, 2),
    ("000000010101", 7, 2),
    ("000000010001", 8, 2),
    ("000000011111", 17, 1),
    ("000000011010", 18, 1),
    ("000000011001", 19, 1),
    ("000000010111", 20, 1),
    ("000000010110", 21, 1),
    ("0000000010110", 1, 6),
    ("0000000010101", 1, 7),
    ("0000000010100", 2, 5),
    ("0000000010011", 3, 4),
    ("0000000010010", 5, 3),
    ("0000000010001", 9, 2),
    ("0000000010000", 10, 2),
    ("0000000011111", 22, 1),
    ("0000000011110", 23, 1),
    ("0000000011101", 24, 1),
    ("0000000011100", 25, 1),
    ("0000000011011", 26, 1),
    ("00000000011111", 0, 16),
    ("00000000011110", 0, 17),
    ("00000000011101", 0, 18),
    ("00000000011100", 0, 19),
    ("00000000011011", 0, 20),
    ("00000000011010", 0, 21),
    ("00000000011001", 0, 22),
    ("00000000011000", 0, 23),
    ("00000000010111", 0, 24),
    ("00000000010110", 0, 25),
    ("00000000010101", 0, 26),
    ("00000000010100", 0, 27),
    ("00000000010011", 0, 28),
    ("00000000010010", 0, 29),
    ("00000000010001", 0, 30),
    ("00000000010000", 0, 31),
    ("000000000011000", 0, 32),
    ("000000000010111", 0, 33),
    ("000000000010110", 0, 34),
    ("000000000010101", 0, 35),
    ("000000000010100", 0, 36),
    ("000000000010011", 0, 37),
    ("000000000010010", 0, 38),
    ("000000000010001", 0, 39),
    ("000000000010000", 0, 40),
    ("000000000011111", 1, 8),
    ("000000000011110", 1, 9),
    ("000000000011101", 1, 10),
    ("000000000011100", 1, 11),
    ("000000000011011", 1, 12),
    ("000000000011010", 1, 13),
    ("000000000011001", 1, 14),
    ("0000000000010011", 1, 15),
    ("0000000000010010", 1, 16),
    ("0000000000010001", 1, 17),
    ("0000000000010000", 1, 18),
    ("0000000000010100", 6, 3),
    ("0000000000011010", 11, 2),
    ("0000000000011001", 12, 2),
    ("0000000000011000", 13, 2),
    ("0000000000010111", 14, 2),
    ("0000000000010110", 15, 2),
    ("0000000000010101", 16, 2),
    ("0000000000011111", 27, 1),
    ("0000000000011110", 28, 1),
    ("0000000000011101", 29, 1),
    ("0000000000011100", 30, 1),
    ("0000000000011011", 31, 1),
];

fn build_coefficient_table(eob: &str, entries: &[(&str, i32, i32)]) -> Mpeg2Vlc {
    let mut owned: Vec<(String, i32)> =
        Vec::with_capacity(2 + (entries.len() + SHARED_LONG.len()) * 2);
    owned.push((eob.to_string(), END_OF_BLOCK));
    owned.push(("000001".to_string(), ESCAPE));
    for &(code, run, level) in entries.iter().chain(SHARED_LONG.iter()) {
        owned.push((format!("{code}0"), level * 64 + run));
        owned.push((format!("{code}1"), -level * 64 + run));
    }
    let refs: Vec<(&str, i32)> = owned.iter().map(|(s, v)| (s.as_str(), *v)).collect();
    Mpeg2Vlc::new(&refs, 9)
}

/// Table B.14 (the "11s" code for run 0, level 1; first coeff "1s" is handled in block decoding).
pub(crate) static COEFFICIENTS_ZERO: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    build_coefficient_table(
        "10",
        &[
            ("11", 0, 1),
            ("011", 1, 1),
            ("0100", 0, 2),
            ("0101", 2, 1),
            ("00101", 0, 3),
            ("00111", 3, 1),
            ("00110", 4, 1),
            ("000110", 1, 2),
            ("000111", 5, 1),
            ("000101", 6, 1),
            ("000100", 7, 1),
            ("0000110", 0, 4),
            ("0000100", 2, 2),
            ("0000111", 8, 1),
            ("0000101", 9, 1),
            ("00100110", 0, 5),
            ("00100001", 0, 6),
            ("00100101", 1, 3),
            ("00100100", 3, 2),
            ("00100111", 10, 1),
            ("00100011", 11, 1),
            ("00100010", 12, 1),
            ("00100000", 13, 1),
            ("0000001010", 0, 7),
            ("0000001100", 1, 4),
            ("0000001011", 2, 3),
            ("0000001111", 4, 2),
            ("0000001001", 5, 2),
            ("0000001110", 14, 1),
            ("0000001101", 15, 1),
            ("0000001000", 16, 1),
            ("000000011101", 0, 8),
            ("000000011000", 0, 9),
            ("000000010011", 0, 10),
            ("000000010000", 0, 11),
            ("000000011011", 1, 5),
            ("000000010100", 2, 4),
            ("0000000011010", 0, 12),
            ("0000000011001", 0, 13),
            ("0000000011000", 0, 14),
            ("0000000010111", 0, 15),
        ],
    )
});

/// Table B.15 (intra blocks with `intra_vlc_format`).
pub(crate) static COEFFICIENTS_ONE: LazyLock<Mpeg2Vlc> = LazyLock::new(|| {
    build_coefficient_table(
        "0110",
        &[
            ("10", 0, 1),
            ("010", 1, 1),
            ("110", 0, 2),
            ("00101", 2, 1),
            ("0111", 0, 3),
            ("00111", 3, 1),
            ("000110", 4, 1),
            ("00110", 1, 2),
            ("000111", 5, 1),
            ("0000110", 6, 1),
            ("0000100", 7, 1),
            ("11100", 0, 4),
            ("0000111", 2, 2),
            ("0000101", 8, 1),
            ("1111000", 9, 1),
            ("11101", 0, 5),
            ("000101", 0, 6),
            ("1111001", 1, 3),
            ("00100110", 3, 2),
            ("1111010", 10, 1),
            ("00100001", 11, 1),
            ("00100101", 12, 1),
            ("00100100", 13, 1),
            ("000100", 0, 7),
            ("00100111", 1, 4),
            ("11111100", 2, 3),
            ("11111101", 4, 2),
            ("000000100", 5, 2),
            ("000000101", 14, 1),
            ("000000111", 15, 1),
            ("0000001101", 16, 1),
            ("1111011", 0, 8),
            ("1111100", 0, 9),
            ("00100011", 0, 10),
            ("00100010", 0, 11),
            ("00100000", 1, 5),
            ("0000001100", 2, 4),
            ("11111010", 0, 12),
            ("11111011", 0, 13),
            ("11111110", 0, 14),
            ("11111111", 0, 15),
        ],
    )
});

/// Raster position of the n-th coefficient: zigzag scan.
pub(crate) const ZIGZAG: [u8; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// Raster position of the n-th coefficient: alternate scan.
pub(crate) const ALTERNATE: [u8; 64] = [
    0, 8, 16, 24, 1, 9, 2, 10, 17, 25, 32, 40, 48, 56, 57, 49, 41, 33, 26, 18, 3, 11, 4, 12, 19,
    27, 34, 42, 50, 58, 35, 43, 51, 59, 20, 28, 5, 13, 6, 14, 21, 29, 36, 44, 52, 60, 37, 45, 53,
    61, 22, 30, 7, 15, 23, 31, 38, 46, 54, 62, 39, 47, 55, 63,
];

/// Default intra quantiser matrix in raster order.
pub(crate) const DEFAULT_INTRA: [u8; 64] = [
    8, 16, 19, 22, 26, 27, 29, 34, 16, 16, 22, 24, 27, 29, 34, 37, 19, 22, 26, 27, 29, 34, 34, 38,
    22, 22, 26, 27, 29, 34, 37, 40, 22, 26, 27, 29, 32, 35, 40, 48, 26, 27, 29, 32, 35, 40, 48, 58,
    26, 27, 29, 34, 38, 46, 56, 69, 27, 29, 35, 38, 46, 56, 69, 83,
];

/// `quantiser_scale` for `q_scale_type == 1` (Table 7-6).
pub(crate) const NON_LINEAR_SCALE: [i32; 32] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 18, 20, 22, 24, 28, 32, 36, 40, 44, 48, 52, 56, 64,
    72, 80, 88, 96, 104, 112,
];

/// Frame period in ns by `frame_rate_code` (0 when unknown).
pub(crate) const FRAME_PERIOD_NS: [i64; 9] = [
    0, 41_708_333, 41_666_667, 40_000_000, 33_366_667, 33_333_333, 20_000_000, 16_683_333,
    16_666_667,
];

/// MPEG-1 pel aspect ratio (`height / width * 10000`) by `aspect_ratio_information`.
pub(crate) const MPEG1_PEL_ASPECT: [u64; 15] = [
    0, 10000, 6735, 7031, 7615, 8055, 8437, 8935, 9157, 9815, 10255, 10695, 10950, 11575, 12015,
];
