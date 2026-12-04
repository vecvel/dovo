//! Fixed tables of the JPEG standard: the zigzag order and the example quantisation and Huffman
//! tables of its annex K (the ones every encoder's quality scale starts from, and the ones a
//! decoder assumes when a motion-JPEG frame leaves its Huffman tables out).

/// Natural (row-major) position of each zigzag index. Sixteen extra entries point at the last
/// coefficient, so a run in damaged data that overshoots the block lands there harmlessly.
pub const ZIGZAG: [usize; 80] = {
    let mut t = [63usize; 80];
    let (mut x, mut y, mut i) = (0usize, 0usize, 0usize);
    while i < 64 {
        t[i] = y * 8 + x;
        i += 1;
        // Up-right on even diagonals, down-left on odd ones.
        if (x + y) % 2 == 0 {
            if x == 7 {
                y += 1;
            } else if y == 0 {
                x += 1;
            } else {
                x += 1;
                y -= 1;
            }
        } else if y == 7 {
            x += 1;
        } else if x == 0 {
            y += 1;
        } else {
            x -= 1;
            y += 1;
        }
    }
    t
};

/// Annex K.1: luminance quantisation, natural order.
pub const LUMA_QUANT: [u16; 64] = [
    16, 11, 10, 16, 24, 40, 51, 61, //
    12, 12, 14, 19, 26, 58, 60, 55, //
    14, 13, 16, 24, 40, 57, 69, 56, //
    14, 17, 22, 29, 51, 87, 80, 62, //
    18, 22, 37, 56, 68, 109, 103, 77, //
    24, 35, 55, 64, 81, 104, 113, 92, //
    49, 64, 78, 87, 103, 121, 120, 101, //
    72, 92, 95, 98, 112, 100, 103, 99,
];

/// Annex K.1: chrominance quantisation, natural order.
pub const CHROMA_QUANT: [u16; 64] = [
    17, 18, 24, 47, 99, 99, 99, 99, //
    18, 21, 26, 66, 99, 99, 99, 99, //
    24, 26, 56, 99, 99, 99, 99, 99, //
    47, 66, 99, 99, 99, 99, 99, 99, //
    99, 99, 99, 99, 99, 99, 99, 99, //
    99, 99, 99, 99, 99, 99, 99, 99, //
    99, 99, 99, 99, 99, 99, 99, 99, //
    99, 99, 99, 99, 99, 99, 99, 99,
];

/// A Huffman table as a DHT segment gives it: codes of each length 1..=16, then the symbols.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HuffmanSpec {
    pub counts: [u8; 16],
    pub values: Vec<u8>,
}

/// Annex K.3 tables: luminance DC, chrominance DC, luminance AC, chrominance AC.
pub fn standard(class_ac: bool, chroma: bool) -> HuffmanSpec {
    let dc_values: Vec<u8> = (0..12).collect();
    match (class_ac, chroma) {
        (false, false) => HuffmanSpec { counts: [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], values: dc_values },
        (false, true) => HuffmanSpec { counts: [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], values: dc_values },
        // The AC tables list their short codes' symbols; every other symbol has a 16-bit code,
        // in increasing order.
        (true, false) => ac_table(
            [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d],
            &[
                0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08,
                0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72, 0x82,
            ],
        ),
        (true, true) => ac_table(
            [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77],
            &[
                0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91,
                0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1,
            ],
        ),
    }
}

fn ac_table(counts: [u8; 16], short: &[u8]) -> HuffmanSpec {
    let all = (0..16u8).flat_map(|run| (1..=10u8).map(move |size| run << 4 | size)).chain([0x00, 0xf0]);
    let mut rest: Vec<u8> = all.filter(|s| !short.contains(s)).collect();
    rest.sort_unstable();
    let values = short.iter().copied().chain(rest).collect();
    HuffmanSpec { counts, values }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zigzag_and_standard_tables() {
        assert_eq!(&ZIGZAG[..10], &[0, 1, 8, 16, 9, 2, 3, 10, 17, 24]);
        assert_eq!(&ZIGZAG[58..66], &[61, 54, 47, 55, 62, 63, 63, 63]);
        let mut seen = [false; 64];
        ZIGZAG[..64].iter().for_each(|&p| seen[p] = true);
        assert!(seen.iter().all(|&s| s));
        for (ac, chroma) in [(false, false), (false, true), (true, false), (true, true)] {
            let t = standard(ac, chroma);
            let n: usize = t.counts.iter().map(|&c| c as usize).sum();
            assert_eq!(n, t.values.len());
            assert_eq!(n, if ac { 162 } else { 12 });
        }
    }
}
