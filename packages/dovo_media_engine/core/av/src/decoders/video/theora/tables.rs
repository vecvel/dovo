//! Constant tables of the Theora I specification: zig-zag scan order, Hilbert superblock order,
//! macroblock mode alphabets, and motion vector codes.

use std::sync::LazyLock;

/// Natural (raster) coefficient index for each zig-zag index.
pub(crate) const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// Blocks of a superblock in coded order (Hilbert curve), as `(x, y)` with `y` counted up.
pub(crate) const SUPERBLOCK_ORDER: [(usize, usize); 16] = [
    (0, 0),
    (1, 0),
    (1, 1),
    (0, 1),
    (0, 2),
    (0, 3),
    (1, 3),
    (1, 2),
    (2, 2),
    (2, 3),
    (3, 3),
    (3, 2),
    (3, 1),
    (2, 1),
    (2, 0),
    (3, 0),
];

/// Macroblocks of a superblock in coded order, as `(x, y)` with `y` counted up.
pub(crate) const MACROBLOCK_ORDER: [(usize, usize); 4] = [(0, 0), (0, 1), (1, 1), (1, 0)];

// Macroblock coding modes.
pub(crate) const MODE_INTER_NO_MV: u8 = 0;
pub(crate) const MODE_INTRA: u8 = 1;
pub(crate) const MODE_INTER_MV: u8 = 2;
pub(crate) const MODE_INTER_MV_LAST: u8 = 3;
pub(crate) const MODE_INTER_MV_LAST2: u8 = 4;
pub(crate) const MODE_GOLDEN_MV: u8 = 6;
pub(crate) const MODE_INTER_MV_FOUR: u8 = 7;

/// Mode for each rank, for mode schemes 1 to 7 (scheme 0 sends its own alphabet).
pub(crate) const MODE_ALPHABETS: [[u8; 8]; 7] = [
    [3, 4, 2, 0, 1, 5, 6, 7],
    [3, 4, 0, 2, 1, 5, 6, 7],
    [3, 2, 4, 0, 1, 5, 6, 7],
    [3, 2, 0, 4, 1, 5, 6, 7],
    [0, 3, 4, 2, 1, 5, 6, 7],
    [0, 5, 3, 4, 2, 1, 6, 7],
    [0, 1, 2, 3, 4, 5, 6, 7],
];

/// Reference frame of each mode: `0` none (intra), `1` previous frame, `2` golden frame.
pub(crate) const MODE_REFERENCE: [u8; 8] = [1, 0, 1, 1, 1, 2, 2, 1];

/// Motion vector component code, indexed by the next 8 bits: `(value + 32) | (length << 8)`.
pub(crate) static MOTION_CODE: LazyLock<[u16; 256]> = LazyLock::new(|| {
    let mut table = [0u16; 256];
    let mut put = |code: usize, length: usize, value: i32| {
        let shift = 8 - length;
        let entry = ((value + 32) as u16) | ((length as u16) << 8);
        for i in 0..(1usize << shift) {
            table[(code << shift) | i] = entry;
        }
    };
    put(0b000, 3, 0);
    put(0b001, 3, 1);
    put(0b010, 3, -1);
    put(0b0110, 4, 2);
    put(0b0111, 4, -2);
    put(0b1000, 4, 3);
    put(0b1001, 4, -3);
    for m in 0..4usize {
        put(0b101000 | (m << 1), 6, 4 + m as i32);
        put(0b101001 | (m << 1), 6, -(4 + m as i32));
    }
    for m in 0..8usize {
        put(0b1100000 | (m << 1), 7, 8 + m as i32);
        put(0b1100001 | (m << 1), 7, -(8 + m as i32));
    }
    for m in 0..16usize {
        put(0b1110_0000 | (m << 1), 8, 16 + m as i32);
        put(0b1110_0001 | (m << 1), 8, -(16 + m as i32));
    }
    table
});
