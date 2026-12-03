//! WavPack's unary and escaped counts over the shared LSB-first reader.

use crate::decoders::audio::bits::LsbBits;

/// Maximum consecutive 1-bits before escaping to a length-prefixed value.
pub const MAX_UNARY_ONES: u32 = 16;

/// Reads a run of 1-bits ended by a 0-bit; `None` when the run reaches `limit` or the data ends first.
#[inline(always)]
pub fn read_unary_ones(b: &mut LsbBits<'_>, limit: u32) -> Option<u32> {
    let mut count = 0u32;
    loop {
        let left = b.bits_left();
        if left <= 0 {
            return None;
        }
        let avail = left.min(32) as u32;
        let ones = b.peek(32).trailing_ones();
        if ones < avail {
            let total = count + ones;
            if total >= limit {
                return None;
            }
            b.skip(ones as usize + 1);
            return Some(total);
        }
        count += avail;
        b.skip(avail as usize);
        if count >= limit {
            return None;
        }
    }
}

/// Reads an escaped count (zero-run lengths and `ones_count >= 16`).
#[inline]
pub fn read_escaped_count(b: &mut LsbBits<'_>) -> Option<u32> {
    let width = read_unary_ones(b, 33)?;
    if width < 2 {
        Some(width)
    } else {
        Some(b.read(width as usize - 1) | (1u32 << (width - 1)))
    }
}
