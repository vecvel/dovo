//! Checksums of compressed formats: Adler-32 (zlib streams) and CRC-32 (PNG chunks, gzip, zip).

const ADLER_MOD: u32 = 65521;
/// Bytes summed before the sums must be reduced (the largest n with 255·n(n+1)/2 + (n+1)(65520)
/// below 2^32).
const ADLER_RUN: usize = 5552;

/// `adler` (1 to start) continued over `data`.
pub fn adler32(adler: u32, data: &[u8]) -> u32 {
    let (mut a, mut b) = (adler & 0xFFFF, adler >> 16);
    for run in data.chunks(ADLER_RUN) {
        let (blocks, rest) = run.as_chunks::<16>();
        for block in blocks {
            // a after each byte, summed into b: b gains 16·a plus the bytes weighted 16 down to 1.
            let mut sum = 0u32;
            let mut weighted = 0u32;
            for (i, &v) in block.iter().enumerate() {
                sum += v as u32;
                weighted += (16 - i as u32) * v as u32;
            }
            b += 16 * a + weighted;
            a += sum;
        }
        for &v in rest {
            a += v as u32;
            b += a;
        }
        a %= ADLER_MOD;
        b %= ADLER_MOD;
    }
    (b << 16) | a
}

unsafe extern "C" {
    fn dovo_crc32(crc: u32, data: *const u8, length: usize) -> u32;
}

/// `crc` (0 to start) continued over `data`: the reflected 0x04C11DB7 polynomial (the C kernel:
/// the CPU's CRC instructions where it has them).
pub fn crc32(crc: u32, data: &[u8]) -> u32 {
    // SAFETY: the kernel reads exactly `data.len()` bytes from `data`.
    unsafe { dovo_crc32(crc, data.as_ptr(), data.len()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_values() {
        assert_eq!(adler32(1, b""), 1);
        assert_eq!(adler32(1, b"Wikipedia"), 0x11E6_0398);
        assert_eq!(crc32(0, b"123456789"), 0xCBF4_3926);
        // Long runs of 0xFF reach the reduction bound.
        let ff = vec![0xFFu8; 100_000];
        let slow = ff.iter().fold((1u32, 0u32), |(a, b), &v| {
            let a = (a + v as u32) % ADLER_MOD;
            (a, (b + a) % ADLER_MOD)
        });
        assert_eq!(adler32(1, &ff), (slow.1 << 16) | slow.0);
        let (x, y) = ff.split_at(3333);
        assert_eq!(adler32(adler32(1, x), y), adler32(1, &ff));
        assert_eq!(crc32(crc32(0, x), y), crc32(0, &ff));
    }
}
