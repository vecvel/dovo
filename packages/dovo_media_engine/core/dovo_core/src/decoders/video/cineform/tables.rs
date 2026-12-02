//! Variable-length codebooks, fast prefix lookup tables, bit reader, and
//! non-linear decompanding curves for CineForm (SMPTE ST 2073).

use std::sync::OnceLock;

/// Number of bits indexed directly by the root VLC lookup table.
const ROOT_BITS: usize = 9;
const ROOT_SIZE: usize = 1 << ROOT_BITS;

/// Raw run-length / magnitude symbol entry in Kraft-sequential code order.
#[derive(Clone, Copy)]
struct RawSymbol {
    run: u16,
    level: u8,
    len: u8,
}

/// Codebook 0 (legacy 64-level magnitude + zero-run table, max 26 bits).
const CODEBOOK_0_SYMBOLS: [RawSymbol; 74] = [
    RawSymbol { run: 1, level: 0, len: 1 },
    RawSymbol { run: 1, level: 1, len: 2 },
    RawSymbol { run: 1, level: 2, len: 4 },
    RawSymbol { run: 1, level: 3, len: 5 },
    RawSymbol { run: 1, level: 6, len: 7 },
    RawSymbol { run: 1, level: 15, len: 11 },
    RawSymbol { run: 1, level: 26, len: 14 },
    RawSymbol { run: 1, level: 27, len: 14 },
    RawSymbol { run: 1, level: 23, len: 13 },
    RawSymbol { run: 1, level: 36, len: 16 },
    RawSymbol { run: 1, level: 40, len: 17 },
    RawSymbol { run: 1, level: 41, len: 17 },
    RawSymbol { run: 1, level: 32, len: 15 },
    RawSymbol { run: 1, level: 48, len: 19 },
    RawSymbol { run: 1, level: 49, len: 19 },
    RawSymbol { run: 1, level: 51, len: 20 },
    RawSymbol { run: 1, level: 52, len: 20 },
    RawSymbol { run: 1, level: 50, len: 19 },
    RawSymbol { run: 1, level: 42, len: 17 },
    RawSymbol { run: 1, level: 37, len: 16 },
    RawSymbol { run: 1, level: 33, len: 15 },
    RawSymbol { run: 1, level: 24, len: 13 },
    RawSymbol { run: 1, level: 13, len: 10 },
    RawSymbol { run: 1, level: 10, len: 9 },
    RawSymbol { run: 1, level: 8, len: 8 },
    RawSymbol { run: 1, level: 5, len: 6 },
    RawSymbol { run: 80, level: 0, len: 8 },
    RawSymbol { run: 1, level: 16, len: 11 },
    RawSymbol { run: 1, level: 19, len: 12 },
    RawSymbol { run: 1, level: 20, len: 12 },
    RawSymbol { run: 1, level: 14, len: 10 },
    RawSymbol { run: 120, level: 0, len: 9 },
    RawSymbol { run: 320, level: 0, len: 8 },
    RawSymbol { run: 1, level: 11, len: 9 },
    RawSymbol { run: 1, level: 28, len: 14 },
    RawSymbol { run: 1, level: 29, len: 14 },
    RawSymbol { run: 1, level: 25, len: 13 },
    RawSymbol { run: 1, level: 21, len: 12 },
    RawSymbol { run: 1, level: 17, len: 11 },
    RawSymbol { run: 1, level: 34, len: 15 },
    RawSymbol { run: 1, level: 45, len: 18 },
    RawSymbol { run: 1, level: 46, len: 18 },
    RawSymbol { run: 1, level: 47, len: 18 },
    RawSymbol { run: 1, level: 57, len: 23 },
    RawSymbol { run: 1, level: 58, len: 23 },
    RawSymbol { run: 1, level: 59, len: 23 },
    RawSymbol { run: 1, level: 62, len: 24 },
    RawSymbol { run: 1, level: 63, len: 24 },
    RawSymbol { run: 1, level: 56, len: 22 },
    RawSymbol { run: 1, level: 60, len: 23 },
    RawSymbol { run: 1, level: 61, len: 24 },
    RawSymbol { run: 1, level: 64, len: 25 },
    RawSymbol { run: 0, level: 64, len: 26 },
    RawSymbol { run: 1, level: 64, len: 26 },
    RawSymbol { run: 1, level: 53, len: 20 },
    RawSymbol { run: 1, level: 54, len: 20 },
    RawSymbol { run: 1, level: 55, len: 20 },
    RawSymbol { run: 1, level: 38, len: 16 },
    RawSymbol { run: 1, level: 30, len: 14 },
    RawSymbol { run: 1, level: 31, len: 14 },
    RawSymbol { run: 1, level: 43, len: 17 },
    RawSymbol { run: 1, level: 44, len: 17 },
    RawSymbol { run: 1, level: 39, len: 16 },
    RawSymbol { run: 1, level: 35, len: 15 },
    RawSymbol { run: 1, level: 22, len: 12 },
    RawSymbol { run: 1, level: 18, len: 11 },
    RawSymbol { run: 32, level: 0, len: 6 },
    RawSymbol { run: 12, level: 0, len: 5 },
    RawSymbol { run: 1, level: 4, len: 5 },
    RawSymbol { run: 160, level: 0, len: 6 },
    RawSymbol { run: 1, level: 7, len: 7 },
    RawSymbol { run: 1, level: 9, len: 8 },
    RawSymbol { run: 100, level: 0, len: 9 },
    RawSymbol { run: 1, level: 12, len: 9 },
];

/// Codebook 1 (standard 255-level magnitude + zero-run table, max 26 bits).
const CODEBOOK_1_SYMBOLS: [RawSymbol; 264] = [
    RawSymbol { run: 1, level: 0, len: 1 },
    RawSymbol { run: 1, level: 1, len: 2 },
    RawSymbol { run: 1, level: 4, len: 6 },
    RawSymbol { run: 1, level: 14, len: 10 },
    RawSymbol { run: 1, level: 23, len: 12 },
    RawSymbol { run: 1, level: 41, len: 15 },
    RawSymbol { run: 1, level: 54, len: 17 },
    RawSymbol { run: 1, level: 69, len: 19 },
    RawSymbol { run: 1, level: 77, len: 20 },
    RawSymbol { run: 1, level: 85, len: 21 },
    RawSymbol { run: 1, level: 108, len: 24 },
    RawSymbol { run: 1, level: 237, len: 25 },
    RawSymbol { run: 1, level: 238, len: 25 },
    RawSymbol { run: 1, level: 101, len: 23 },
    RawSymbol { run: 1, level: 172, len: 25 },
    RawSymbol { run: 1, level: 173, len: 25 },
    RawSymbol { run: 1, level: 170, len: 25 },
    RawSymbol { run: 1, level: 171, len: 25 },
    RawSymbol { run: 1, level: 227, len: 25 },
    RawSymbol { run: 1, level: 162, len: 25 },
    RawSymbol { run: 1, level: 156, len: 25 },
    RawSymbol { run: 1, level: 157, len: 25 },
    RawSymbol { run: 1, level: 243, len: 25 },
    RawSymbol { run: 1, level: 134, len: 25 },
    RawSymbol { run: 1, level: 135, len: 25 },
    RawSymbol { run: 1, level: 136, len: 25 },
    RawSymbol { run: 1, level: 128, len: 25 },
    RawSymbol { run: 1, level: 129, len: 25 },
    RawSymbol { run: 1, level: 247, len: 25 },
    RawSymbol { run: 1, level: 127, len: 25 },
    RawSymbol { run: 1, level: 178, len: 25 },
    RawSymbol { run: 1, level: 179, len: 25 },
    RawSymbol { run: 1, level: 214, len: 25 },
    RawSymbol { run: 1, level: 118, len: 25 },
    RawSymbol { run: 1, level: 204, len: 25 },
    RawSymbol { run: 1, level: 205, len: 25 },
    RawSymbol { run: 1, level: 198, len: 25 },
    RawSymbol { run: 1, level: 199, len: 25 },
    RawSymbol { run: 1, level: 245, len: 25 },
    RawSymbol { run: 1, level: 246, len: 25 },
    RawSymbol { run: 1, level: 242, len: 25 },
    RawSymbol { run: 1, level: 244, len: 25 },
    RawSymbol { run: 1, level: 230, len: 25 },
    RawSymbol { run: 1, level: 119, len: 25 },
    RawSymbol { run: 1, level: 193, len: 25 },
    RawSymbol { run: 1, level: 194, len: 25 },
    RawSymbol { run: 1, level: 186, len: 25 },
    RawSymbol { run: 1, level: 187, len: 25 },
    RawSymbol { run: 1, level: 211, len: 25 },
    RawSymbol { run: 1, level: 190, len: 25 },
    RawSymbol { run: 1, level: 163, len: 25 },
    RawSymbol { run: 1, level: 164, len: 25 },
    RawSymbol { run: 1, level: 220, len: 25 },
    RawSymbol { run: 1, level: 221, len: 25 },
    RawSymbol { run: 1, level: 216, len: 25 },
    RawSymbol { run: 1, level: 217, len: 25 },
    RawSymbol { run: 1, level: 212, len: 25 },
    RawSymbol { run: 1, level: 213, len: 25 },
    RawSymbol { run: 1, level: 206, len: 25 },
    RawSymbol { run: 1, level: 208, len: 25 },
    RawSymbol { run: 1, level: 209, len: 25 },
    RawSymbol { run: 1, level: 210, len: 25 },
    RawSymbol { run: 1, level: 122, len: 25 },
    RawSymbol { run: 1, level: 248, len: 25 },
    RawSymbol { run: 1, level: 235, len: 25 },
    RawSymbol { run: 1, level: 148, len: 25 },
    RawSymbol { run: 1, level: 253, len: 25 },
    RawSymbol { run: 1, level: 254, len: 25 },
    RawSymbol { run: 1, level: 123, len: 25 },
    RawSymbol { run: 1, level: 124, len: 25 },
    RawSymbol { run: 1, level: 215, len: 25 },
    RawSymbol { run: 1, level: 117, len: 25 },
    RawSymbol { run: 1, level: 234, len: 25 },
    RawSymbol { run: 1, level: 236, len: 25 },
    RawSymbol { run: 1, level: 142, len: 25 },
    RawSymbol { run: 1, level: 143, len: 25 },
    RawSymbol { run: 1, level: 153, len: 25 },
    RawSymbol { run: 1, level: 154, len: 25 },
    RawSymbol { run: 1, level: 176, len: 25 },
    RawSymbol { run: 1, level: 177, len: 25 },
    RawSymbol { run: 1, level: 174, len: 25 },
    RawSymbol { run: 1, level: 175, len: 25 },
    RawSymbol { run: 1, level: 184, len: 25 },
    RawSymbol { run: 1, level: 185, len: 25 },
    RawSymbol { run: 1, level: 240, len: 25 },
    RawSymbol { run: 1, level: 241, len: 25 },
    RawSymbol { run: 1, level: 239, len: 25 },
    RawSymbol { run: 1, level: 141, len: 25 },
    RawSymbol { run: 1, level: 139, len: 25 },
    RawSymbol { run: 1, level: 140, len: 25 },
    RawSymbol { run: 1, level: 125, len: 25 },
    RawSymbol { run: 1, level: 126, len: 25 },
    RawSymbol { run: 1, level: 130, len: 25 },
    RawSymbol { run: 1, level: 131, len: 25 },
    RawSymbol { run: 1, level: 228, len: 25 },
    RawSymbol { run: 1, level: 229, len: 25 },
    RawSymbol { run: 1, level: 232, len: 25 },
    RawSymbol { run: 1, level: 233, len: 25 },
    RawSymbol { run: 1, level: 132, len: 25 },
    RawSymbol { run: 1, level: 133, len: 25 },
    RawSymbol { run: 1, level: 137, len: 25 },
    RawSymbol { run: 1, level: 138, len: 25 },
    RawSymbol { run: 1, level: 255, len: 25 },
    RawSymbol { run: 1, level: 116, len: 26 },
    RawSymbol { run: 0, level: 255, len: 26 },
    RawSymbol { run: 1, level: 249, len: 25 },
    RawSymbol { run: 1, level: 250, len: 25 },
    RawSymbol { run: 1, level: 251, len: 25 },
    RawSymbol { run: 1, level: 252, len: 25 },
    RawSymbol { run: 1, level: 120, len: 25 },
    RawSymbol { run: 1, level: 121, len: 25 },
    RawSymbol { run: 1, level: 222, len: 25 },
    RawSymbol { run: 1, level: 224, len: 25 },
    RawSymbol { run: 1, level: 218, len: 25 },
    RawSymbol { run: 1, level: 219, len: 25 },
    RawSymbol { run: 1, level: 200, len: 25 },
    RawSymbol { run: 1, level: 201, len: 25 },
    RawSymbol { run: 1, level: 191, len: 25 },
    RawSymbol { run: 1, level: 192, len: 25 },
    RawSymbol { run: 1, level: 149, len: 25 },
    RawSymbol { run: 1, level: 150, len: 25 },
    RawSymbol { run: 1, level: 151, len: 25 },
    RawSymbol { run: 1, level: 152, len: 25 },
    RawSymbol { run: 1, level: 146, len: 25 },
    RawSymbol { run: 1, level: 147, len: 25 },
    RawSymbol { run: 1, level: 144, len: 25 },
    RawSymbol { run: 1, level: 145, len: 25 },
    RawSymbol { run: 1, level: 165, len: 25 },
    RawSymbol { run: 1, level: 166, len: 25 },
    RawSymbol { run: 1, level: 167, len: 25 },
    RawSymbol { run: 1, level: 168, len: 25 },
    RawSymbol { run: 1, level: 158, len: 25 },
    RawSymbol { run: 1, level: 159, len: 25 },
    RawSymbol { run: 1, level: 223, len: 25 },
    RawSymbol { run: 1, level: 169, len: 25 },
    RawSymbol { run: 1, level: 207, len: 25 },
    RawSymbol { run: 1, level: 197, len: 25 },
    RawSymbol { run: 1, level: 202, len: 25 },
    RawSymbol { run: 1, level: 203, len: 25 },
    RawSymbol { run: 1, level: 188, len: 25 },
    RawSymbol { run: 1, level: 189, len: 25 },
    RawSymbol { run: 1, level: 225, len: 25 },
    RawSymbol { run: 1, level: 226, len: 25 },
    RawSymbol { run: 1, level: 195, len: 25 },
    RawSymbol { run: 1, level: 196, len: 25 },
    RawSymbol { run: 1, level: 182, len: 25 },
    RawSymbol { run: 1, level: 183, len: 25 },
    RawSymbol { run: 1, level: 231, len: 25 },
    RawSymbol { run: 1, level: 155, len: 25 },
    RawSymbol { run: 1, level: 160, len: 25 },
    RawSymbol { run: 1, level: 161, len: 25 },
    RawSymbol { run: 1, level: 48, len: 16 },
    RawSymbol { run: 1, level: 36, len: 14 },
    RawSymbol { run: 1, level: 30, len: 13 },
    RawSymbol { run: 1, level: 19, len: 11 },
    RawSymbol { run: 1, level: 11, len: 9 },
    RawSymbol { run: 32, level: 0, len: 9 },
    RawSymbol { run: 1, level: 15, len: 10 },
    RawSymbol { run: 1, level: 24, len: 12 },
    RawSymbol { run: 1, level: 42, len: 15 },
    RawSymbol { run: 1, level: 62, len: 18 },
    RawSymbol { run: 1, level: 70, len: 19 },
    RawSymbol { run: 1, level: 94, len: 22 },
    RawSymbol { run: 1, level: 180, len: 25 },
    RawSymbol { run: 1, level: 181, len: 25 },
    RawSymbol { run: 1, level: 109, len: 24 },
    RawSymbol { run: 1, level: 102, len: 23 },
    RawSymbol { run: 1, level: 86, len: 21 },
    RawSymbol { run: 1, level: 78, len: 20 },
    RawSymbol { run: 1, level: 55, len: 17 },
    RawSymbol { run: 1, level: 49, len: 16 },
    RawSymbol { run: 1, level: 37, len: 14 },
    RawSymbol { run: 1, level: 31, len: 13 },
    RawSymbol { run: 1, level: 25, len: 12 },
    RawSymbol { run: 1, level: 43, len: 15 },
    RawSymbol { run: 1, level: 63, len: 18 },
    RawSymbol { run: 1, level: 71, len: 19 },
    RawSymbol { run: 1, level: 79, len: 20 },
    RawSymbol { run: 1, level: 87, len: 21 },
    RawSymbol { run: 1, level: 88, len: 21 },
    RawSymbol { run: 1, level: 56, len: 17 },
    RawSymbol { run: 1, level: 50, len: 16 },
    RawSymbol { run: 1, level: 38, len: 14 },
    RawSymbol { run: 180, level: 0, len: 13 },
    RawSymbol { run: 1, level: 6, len: 7 },
    RawSymbol { run: 1, level: 3, len: 5 },
    RawSymbol { run: 1, level: 12, len: 9 },
    RawSymbol { run: 1, level: 20, len: 11 },
    RawSymbol { run: 100, level: 0, len: 11 },
    RawSymbol { run: 60, level: 0, len: 10 },
    RawSymbol { run: 20, level: 0, len: 8 },
    RawSymbol { run: 12, level: 0, len: 7 },
    RawSymbol { run: 1, level: 9, len: 8 },
    RawSymbol { run: 1, level: 16, len: 10 },
    RawSymbol { run: 1, level: 32, len: 13 },
    RawSymbol { run: 1, level: 44, len: 15 },
    RawSymbol { run: 1, level: 64, len: 18 },
    RawSymbol { run: 1, level: 72, len: 19 },
    RawSymbol { run: 1, level: 80, len: 20 },
    RawSymbol { run: 1, level: 95, len: 22 },
    RawSymbol { run: 1, level: 96, len: 22 },
    RawSymbol { run: 1, level: 110, len: 24 },
    RawSymbol { run: 1, level: 111, len: 24 },
    RawSymbol { run: 1, level: 103, len: 23 },
    RawSymbol { run: 1, level: 104, len: 23 },
    RawSymbol { run: 1, level: 105, len: 23 },
    RawSymbol { run: 1, level: 57, len: 17 },
    RawSymbol { run: 1, level: 65, len: 18 },
    RawSymbol { run: 1, level: 73, len: 19 },
    RawSymbol { run: 1, level: 81, len: 20 },
    RawSymbol { run: 1, level: 89, len: 21 },
    RawSymbol { run: 1, level: 97, len: 22 },
    RawSymbol { run: 1, level: 98, len: 22 },
    RawSymbol { run: 1, level: 58, len: 17 },
    RawSymbol { run: 1, level: 39, len: 14 },
    RawSymbol { run: 1, level: 26, len: 12 },
    RawSymbol { run: 1, level: 21, len: 11 },
    RawSymbol { run: 1, level: 13, len: 9 },
    RawSymbol { run: 1, level: 7, len: 7 },
    RawSymbol { run: 1, level: 5, len: 6 },
    RawSymbol { run: 1, level: 10, len: 8 },
    RawSymbol { run: 1, level: 33, len: 13 },
    RawSymbol { run: 1, level: 51, len: 16 },
    RawSymbol { run: 1, level: 66, len: 18 },
    RawSymbol { run: 1, level: 74, len: 19 },
    RawSymbol { run: 1, level: 82, len: 20 },
    RawSymbol { run: 1, level: 90, len: 21 },
    RawSymbol { run: 1, level: 91, len: 21 },
    RawSymbol { run: 1, level: 59, len: 17 },
    RawSymbol { run: 1, level: 45, len: 15 },
    RawSymbol { run: 1, level: 52, len: 16 },
    RawSymbol { run: 1, level: 67, len: 18 },
    RawSymbol { run: 1, level: 75, len: 19 },
    RawSymbol { run: 1, level: 83, len: 20 },
    RawSymbol { run: 1, level: 112, len: 24 },
    RawSymbol { run: 1, level: 113, len: 24 },
    RawSymbol { run: 1, level: 106, len: 23 },
    RawSymbol { run: 1, level: 99, len: 22 },
    RawSymbol { run: 1, level: 92, len: 21 },
    RawSymbol { run: 1, level: 68, len: 18 },
    RawSymbol { run: 1, level: 76, len: 19 },
    RawSymbol { run: 1, level: 84, len: 20 },
    RawSymbol { run: 1, level: 107, len: 23 },
    RawSymbol { run: 1, level: 114, len: 24 },
    RawSymbol { run: 1, level: 115, len: 24 },
    RawSymbol { run: 1, level: 100, len: 22 },
    RawSymbol { run: 1, level: 93, len: 21 },
    RawSymbol { run: 1, level: 46, len: 15 },
    RawSymbol { run: 1, level: 27, len: 12 },
    RawSymbol { run: 1, level: 34, len: 13 },
    RawSymbol { run: 320, level: 0, len: 13 },
    RawSymbol { run: 1, level: 28, len: 12 },
    RawSymbol { run: 1, level: 17, len: 10 },
    RawSymbol { run: 1, level: 22, len: 11 },
    RawSymbol { run: 1, level: 40, len: 14 },
    RawSymbol { run: 1, level: 53, len: 16 },
    RawSymbol { run: 1, level: 60, len: 17 },
    RawSymbol { run: 1, level: 61, len: 17 },
    RawSymbol { run: 1, level: 47, len: 15 },
    RawSymbol { run: 1, level: 35, len: 13 },
    RawSymbol { run: 1, level: 29, len: 12 },
    RawSymbol { run: 1, level: 18, len: 10 },
    RawSymbol { run: 1, level: 8, len: 7 },
    RawSymbol { run: 1, level: 2, len: 3 },
];

/// Non-linear decompanding curve for codebook 0.
pub const COMPAND_LUT_0: [i32; 256] = {
    let mut lut = [0i32; 256];
    let mut i = 0usize;
    while i < 64 {
        let mut v = i as i32;
        if v >= 40 {
            if v >= 54 {
                v = ((v - 54) << 2) + 54;
            }
            v = ((v - 40) << 2) + 40;
        }
        lut[i] = v;
        i += 1;
    }
    lut
};

/// Cubic non-linear decompanding curve for codebook 1: `i + floor(768 * i^3 / 256^3)`.
pub const COMPAND_LUT_1: [i32; 256] = {
    let mut lut = [0i32; 256];
    let mut i = 0usize;
    while i < 256 {
        let x = i as i64;
        lut[i] = (x + (768 * x * x * x) / (256 * 256 * 256)) as i32;
        i += 1;
    }
    lut
};

/// Decompands and dequantizes a decoded coefficient level.
#[inline(always)]
pub fn dequant_decompand(level: i16, quant: i32, codebook: u8) -> i32 {
    let mag = level.unsigned_abs() as usize;
    let sign = if level > 0 {
        1
    } else if level < 0 {
        -1
    } else {
        0
    };
    let expanded = match codebook {
        0 => COMPAND_LUT_0[mag.min(255)],
        1 => COMPAND_LUT_1[mag.min(255)],
        _ => mag as i32,
    };
    expanded * sign * quant
}

/// One node in the flat multi-level VLC lookup table.
///
/// - `bits > 0`: leaf symbol; consume `bits` from the stream and emit `(run, level)`.
/// - `bits < 0`: internal branch; consume parent step bits and index into subtable at
///   `subtable_offset` (`level` reinterpreted as `u16` via `offset`) using `-bits` bits.
/// - `bits == 0`: invalid / unused slot.
#[derive(Clone, Copy, Default)]
pub struct VlcEntry {
    /// Decoded signed level (leaf) or subtable base index (branch).
    pub value: i32,
    /// Decoded run length (`0` = band-end escape marker).
    pub run: u16,
    /// Positive = leaf bit length; negative = next subtable bit width; zero = invalid.
    pub bits: i8,
}

/// Flat multi-level prefix lookup table for fast O(1) average VLC decoding.
pub struct VlcTable {
    entries: Vec<VlcEntry>,
}

/// Expanded signed symbol with MSB-aligned 32-bit prefix code.
#[derive(Clone, Copy)]
struct CodeItem {
    /// MSB-aligned prefix in bits `[31 .. 32 - len]`.
    prefix_msb: u32,
    len: u8,
    run: u16,
    level: i16,
}

impl VlcTable {
    /// Builds a flat multi-level lookup table from Kraft-sequential symbol lengths.
    ///
    /// Returns the built table and verifies the Kraft sum equals `2^32`.
    fn build(raw: &[RawSymbol]) -> Self {
        let mut items = Vec::with_capacity(raw.len() * 2);
        let mut acc: u64 = 0;

        for &sym in raw {
            if sym.level != 0 && sym.run != 0 {
                // Non-zero magnitude carries a trailing 1-bit sign (0 = positive, 1 = negative).
                let total_len = sym.len + 1;
                let step = 1u64 << (32 - total_len as u32);
                items.push(CodeItem {
                    prefix_msb: acc as u32,
                    len: total_len,
                    run: sym.run,
                    level: sym.level as i16,
                });
                acc += step;
                items.push(CodeItem {
                    prefix_msb: acc as u32,
                    len: total_len,
                    run: sym.run,
                    level: -(sym.level as i16),
                });
                acc += step;
            } else {
                // Zero-run or band-end escape marker has no sign bit.
                let step = 1u64 << (32 - sym.len as u32);
                items.push(CodeItem {
                    prefix_msb: acc as u32,
                    len: sym.len,
                    run: sym.run,
                    level: sym.level as i16,
                });
                acc += step;
            }
        }
        debug_assert_eq!(acc, 1u64 << 32, "VLC codebook must partition 100% of code space");

        let mut entries = Vec::with_capacity(4096);
        Self::populate_level(&mut entries, &items, 0, ROOT_BITS);
        Self { entries }
    }

    /// Recursively populates a subtable for symbols sharing the first `depth` bits.
    fn populate_level(
        entries: &mut Vec<VlcEntry>,
        items: &[CodeItem],
        depth: usize,
        table_bits: usize,
    ) -> usize {
        let base = entries.len();
        let size = 1usize << table_bits;
        entries.resize(base + size, VlcEntry::default());

        // Partition items by their `table_bits`-wide slice starting at bit `depth`.
        let shift = 32 - depth - table_bits;
        let mask = size - 1;

        // First fill all leaves that terminate within `depth + table_bits`.
        for item in items {
            let rem = item.len as usize - depth;
            if rem <= table_bits {
                let idx_start = ((item.prefix_msb >> shift) as usize) & mask;
                let fill_count = 1usize << (table_bits - rem);
                let leaf = VlcEntry {
                    value: item.level as i32,
                    run: item.run,
                    bits: rem as i8,
                };
                for slot in &mut entries[base + idx_start..base + idx_start + fill_count] {
                    *slot = leaf;
                }
            }
        }

        // Now create child subtables for buckets with longer codes.
        let mut sub_items: Vec<CodeItem> = Vec::new();
        for bucket in 0..size {
            if entries[base + bucket].bits != 0 {
                continue;
            }
            sub_items.clear();
            let mut max_rem = 0usize;
            for &item in items {
                if item.len as usize > depth + table_bits {
                    let b = ((item.prefix_msb >> shift) as usize) & mask;
                    if b == bucket {
                        let rem = item.len as usize - (depth + table_bits);
                        if rem > max_rem {
                            max_rem = rem;
                        }
                        sub_items.push(item);
                    }
                }
            }
            if !sub_items.is_empty() {
                let child_bits = max_rem.min(ROOT_BITS);
                let child_base = Self::populate_level(
                    entries,
                    &sub_items,
                    depth + table_bits,
                    child_bits,
                );
                entries[base + bucket] = VlcEntry {
                    value: child_base as i32,
                    run: 0,
                    bits: -(child_bits as i8),
                };
            }
        }

        base
    }

    /// Decodes one `(run, level)` pair from `br`, returning `None` on invalid code or
    /// unexpected end of stream.
    #[inline(always)]
    pub fn decode(&self, br: &mut BitReader<'_>) -> Option<(u16, i16)> {
        br.refill();
        let idx = (br.peek_top(ROOT_BITS) as usize) & (ROOT_SIZE - 1);
        // SAFETY: root table always has ROOT_SIZE entries.
        let mut entry = self.entries[idx];
        if entry.bits > 0 {
            br.consume(entry.bits as u32);
            return Some((entry.run, entry.value as i16));
        }
        if entry.bits == 0 {
            return None;
        }

        br.consume(ROOT_BITS as u32);
        loop {
            br.refill();
            let sub_bits = (-entry.bits) as usize;
            let sub_idx = (entry.value as usize) + (br.peek_top(sub_bits) as usize);
            entry = *self.entries.get(sub_idx)?;
            if entry.bits > 0 {
                br.consume(entry.bits as u32);
                return Some((entry.run, entry.value as i16));
            }
            if entry.bits == 0 {
                return None;
            }
            br.consume(sub_bits as u32);
        }
    }
}

/// Pair of shared immutable VLC lookup tables initialized lazily once per process.
pub struct Codebooks {
    pub table0: VlcTable,
    pub table1: VlcTable,
}

static CODEBOOKS: OnceLock<Codebooks> = OnceLock::new();

/// Returns the shared process-wide CineForm VLC lookup tables.
pub fn codebooks() -> &'static Codebooks {
    CODEBOOKS.get_or_init(|| Codebooks {
        table0: VlcTable::build(&CODEBOOK_0_SYMBOLS),
        table1: VlcTable::build(&CODEBOOK_1_SYMBOLS),
    })
}

/// Fast MSB-first buffered bit reader for highpass subband VLC decoding.
///
/// Automatically zero-pads reads past the slice boundary while accurately tracking
/// total bits consumed so the caller can detect overreads and advance to the next
/// 32-bit word boundary.
pub struct BitReader<'a> {
    data: &'a [u8],
    byte_pos: usize,
    /// Bits left-aligned in the top of the 64-bit accumulator.
    buf: u64,
    /// Number of valid bits currently buffered in `buf` (`0..=64`).
    valid: u32,
    /// Total bits consumed since creation (may exceed `data.len() * 8` on overread).
    consumed: usize,
}

impl<'a> BitReader<'a> {
    #[inline]
    pub fn new(data: &'a [u8]) -> Self {
        let mut br = Self {
            data,
            byte_pos: 0,
            buf: 0,
            valid: 0,
            consumed: 0,
        };
        br.refill();
        br
    }

    /// Ensures at least 32 bits are buffered whenever source bytes remain.
    #[inline(always)]
    pub fn refill(&mut self) {
        if self.valid >= 32 {
            return;
        }
        let rem = self.data.len().saturating_sub(self.byte_pos);
        if rem >= 4 {
            let word = u32::from_be_bytes([
                self.data[self.byte_pos],
                self.data[self.byte_pos + 1],
                self.data[self.byte_pos + 2],
                self.data[self.byte_pos + 3],
            ]);
            self.buf |= (word as u64) << (32 - self.valid);
            self.byte_pos += 4;
            self.valid += 32;
        } else {
            while self.valid <= 56 && self.byte_pos < self.data.len() {
                let b = self.data[self.byte_pos] as u64;
                self.buf |= b << (56 - self.valid);
                self.byte_pos += 1;
                self.valid += 8;
            }
        }
    }

    /// Peeks the top `n` bits (`1..=32`) without advancing.
    #[inline(always)]
    pub fn peek_top(&self, n: usize) -> u32 {
        (self.buf >> (64 - n)) as u32
    }

    /// Advances by `n` bits (`0..=32`).
    #[inline(always)]
    pub fn consume(&mut self, n: u32) {
        self.buf <<= n;
        self.valid = self.valid.saturating_sub(n);
        self.consumed += n as usize;
    }

    /// Total bits consumed from the start of the subband bitstream.
    #[inline]
    pub fn bits_consumed(&self) -> usize {
        self.consumed
    }

    /// Returns true if more bits were consumed than exist in the underlying slice.
    #[inline]
    pub fn overread(&self) -> bool {
        self.consumed > self.data.len().saturating_mul(8)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codebooks_partition_full_code_space() {
        let cb = codebooks();
        // Verify root entries are all populated (no dead holes).
        for i in 0..ROOT_SIZE {
            assert_ne!(cb.table0.entries[i].bits, 0, "table0 root slot {i} empty");
            assert_ne!(cb.table1.entries[i].bits, 0, "table1 root slot {i} empty");
        }
    }

    #[test]
    fn codebook1_decodes_known_symbols() {
        let cb = codebooks();
        // 0b0 -> (run=1, level=0)
        // 0b10_0 -> (run=1, level=+1)
        // 0b10_1 -> (run=1, level=-1)
        // 0b111_0 -> (run=1, level=+2)
        // 0b111_1 -> (run=1, level=-2)
        // Packed: 0_100_101_1 110_1111_0 = 0x4B, 0xDE
        let data = [0x4Bu8, 0xDE, 0x00, 0x00];
        let mut br = BitReader::new(&data);
        assert_eq!(cb.table1.decode(&mut br), Some((1, 0)));
        assert_eq!(cb.table1.decode(&mut br), Some((1, 1)));
        assert_eq!(cb.table1.decode(&mut br), Some((1, -1)));
        assert_eq!(cb.table1.decode(&mut br), Some((1, 2)));
        assert_eq!(cb.table1.decode(&mut br), Some((1, -2)));
        assert_eq!(br.bits_consumed(), 1 + 3 + 3 + 4 + 4);
    }

    #[test]
    fn companding_curves_match_spec() {
        assert_eq!(COMPAND_LUT_0[0], 0);
        assert_eq!(COMPAND_LUT_0[39], 39);
        assert_eq!(COMPAND_LUT_0[40], 40);
        assert_eq!(COMPAND_LUT_0[41], 44);
        assert_eq!(COMPAND_LUT_0[54], 96);
        assert_eq!(COMPAND_LUT_0[55], 112);

        assert_eq!(COMPAND_LUT_1[0], 0);
        assert_eq!(COMPAND_LUT_1[1], 1);
        assert_eq!(COMPAND_LUT_1[128], 128 + 96);
        assert_eq!(COMPAND_LUT_1[255], 255 + 759);
    }
}
