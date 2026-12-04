//! Bit readers over a byte slice, most significant bit first.

/// Reads big-endian bit fields; a read past the end gives None (and the position stays where the
/// bits ran out).
#[derive(Clone)]
pub struct BitReader<'a> {
    bytes: &'a [u8],
    pub position: i64,
}

impl<'a> BitReader<'a> {
    pub fn new(bytes: &'a [u8]) -> BitReader<'a> {
        BitReader { bytes, position: 0 }
    }

    /// `n` bits as an unsigned value, or None when the bytes run out first.
    pub fn read(&mut self, n: i64) -> Option<i64> {
        assert!(n >= 0, "negative bit count");
        let mut value: i64 = 0;
        for _ in 0..n {
            let byte = (self.position / 8) as usize;
            if byte >= self.bytes.len() {
                return None;
            }
            value = value << 1 | ((self.bytes[byte] >> (7 - (self.position % 8) as u8)) & 1) as i64;
            self.position += 1;
        }
        Some(value)
    }

    /// An unsigned Exp-Golomb code.
    pub fn ue(&mut self) -> Option<i64> {
        let mut zeros = 0;
        loop {
            let bit = self.read(1)?;
            if bit == 1 {
                break;
            }
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        if zeros == 0 {
            return Some(0);
        }
        let rest = self.read(zeros)?;
        Some((1 << zeros) - 1 + rest)
    }

    /// A signed Exp-Golomb code.
    pub fn se(&mut self) -> Option<i64> {
        let k = self.ue()?;
        Some(if k & 1 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }

    pub fn skip(&mut self, n: i64) {
        let _ = self.read(n);
    }

    pub fn flag(&mut self) -> bool {
        self.read(1) == Some(1)
    }
}

/// Reads big-endian bit fields of up to 32 bits; past the end it reads zeros.
pub struct ZeroPadBits<'a> {
    bytes: &'a [u8],
    pub position: i64,
}

impl<'a> ZeroPadBits<'a> {
    pub fn new(bytes: &'a [u8]) -> ZeroPadBits<'a> {
        ZeroPadBits { bytes, position: 0 }
    }

    fn window(&self) -> u64 {
        let byte = (self.position >> 3) as usize;
        if byte >= self.bytes.len() {
            return 0;
        }
        let mut w: u64 = 0;
        for k in 0..8 {
            w = w << 8 | *self.bytes.get(byte + k).unwrap_or(&0) as u64;
        }
        w << (self.position & 7)
    }

    /// `n` bits (0–32) as an unsigned value.
    pub fn read(&mut self, n: i64) -> u32 {
        let v = if n == 0 { 0 } else { (self.window() >> (64 - n)) as u32 };
        self.position += n;
        v
    }

    pub fn bit(&mut self) -> bool {
        self.read(1) == 1
    }

    pub fn skip(&mut self, n: i64) {
        self.position += n;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exp_golomb() {
        // 1 | 010 | 011 | 00100 | 00101 -> 0, 1, 2, 3, 4 as ue; se of 00101 is -2.
        let bytes = [0b1010_0110, 0b0100_0010, 0b1000_0000];
        let mut b = BitReader::new(&bytes);
        assert_eq!(b.ue(), Some(0));
        assert_eq!(b.ue(), Some(1));
        assert_eq!(b.ue(), Some(2));
        assert_eq!(b.ue(), Some(3));
        assert_eq!(b.se(), Some(-2));
        assert_eq!(b.read(8), None);
    }

    #[test]
    fn zero_padding() {
        let mut b = ZeroPadBits::new(&[0xAB]);
        assert_eq!(b.read(4), 0xA);
        assert_eq!(b.read(12), 0xB00);
    }
}
