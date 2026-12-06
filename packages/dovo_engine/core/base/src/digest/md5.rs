//! MD5 (RFC 1321). Broken for collision resistance; kept for the formats that still name it, such as
//! the standard security handler of PDF.

use super::Blocks;

/// The integer parts of 2^32 times the absolute sines of 1 to 64 (radians), section 3.4.
#[rustfmt::skip]
const T: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

/// The left rotations of each round's four steps.
const SHIFTS: [[u32; 4]; 4] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]];

/// The initial state, section 3.3.
const H0: [u32; 4] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476];

/// MD5 of a message given in pieces.
#[derive(Clone)]
pub struct Md5 {
    state: [u32; 4],
    blocks: Blocks<64>,
    /// Message bytes so far.
    length: u64,
}

impl Default for Md5 {
    fn default() -> Self {
        Self::new()
    }
}

impl Md5 {
    pub fn new() -> Self {
        Self { state: H0, blocks: Blocks::new(), length: 0 }
    }

    /// Adds `data` to the message.
    pub fn update(&mut self, data: &[u8]) {
        self.length = self.length.wrapping_add(data.len() as u64);
        self.blocks.update(data, |block| compress(&mut self.state, block));
    }

    /// The digest of the whole message.
    pub fn finish(mut self) -> [u8; 16] {
        // Section 3.2: the length in bits modulo 2^64, low-order byte first.
        let bits = self.length.wrapping_mul(8).to_le_bytes();
        self.blocks.finish(&bits, |block| compress(&mut self.state, block));
        let mut out = [0u8; 16];
        for (o, s) in out.as_chunks_mut::<4>().0.iter_mut().zip(self.state) {
            o.copy_from_slice(&s.to_le_bytes());
        }
        out
    }
}

/// MD5 of `data`.
pub fn md5(data: &[u8]) -> [u8; 16] {
    let mut h = Md5::new();
    h.update(data);
    h.finish()
}

/// One block into the state (section 3.4). Each round is written out in steps of four so the
/// registers rotate by renaming rather than by moving values.
#[inline]
fn compress(state: &mut [u32; 4], block: &[u8; 64]) {
    let mut x = [0u32; 16];
    for (x, b) in x.iter_mut().zip(block.as_chunks::<4>().0) {
        *x = u32::from_le_bytes(*b);
    }
    let [mut a, mut b, mut c, mut d] = *state;
    // One step: `a` becomes b + ((a + F(b, c, d) + X[k] + T[i]) <<< s).
    macro_rules! round {
        ($r:expr, $f:expr, $k:expr) => {
            for j in 0..4 {
                let i = $r * 16 + j * 4;
                let s = SHIFTS[$r];
                let step = |a: u32, b: u32, c: u32, d: u32, i: usize, s: u32| {
                    b.wrapping_add(a.wrapping_add($f(b, c, d)).wrapping_add(x[$k(i)]).wrapping_add(T[i]).rotate_left(s))
                };
                a = step(a, b, c, d, i, s[0]);
                d = step(d, a, b, c, i + 1, s[1]);
                c = step(c, d, a, b, i + 2, s[2]);
                b = step(b, c, d, a, i + 3, s[3]);
            }
        };
    }
    round!(0, |b: u32, c: u32, d: u32| (b & c) | (!b & d), |i: usize| i);
    round!(1, |b: u32, c: u32, d: u32| (b & d) | (c & !d), |i: usize| (5 * i + 1) % 16);
    round!(2, |b: u32, c: u32, d: u32| b ^ c ^ d, |i: usize| (3 * i + 5) % 16);
    round!(3, |b: u32, c: u32, d: u32| c ^ (b | !d), |i: usize| (7 * i) % 16);
    for (s, v) in state.iter_mut().zip([a, b, c, d]) {
        *s = s.wrapping_add(v);
    }
}

#[cfg(test)]
mod tests {
    use super::super::hex;
    use super::*;

    /// T is what section 3.4 defines it to be.
    #[test]
    fn sine_table_from_its_definition() {
        for (i, &t) in T.iter().enumerate() {
            let expected = (4_294_967_296.0 * ((i + 1) as f64).sin().abs()).floor() as u32;
            assert_eq!(t, expected, "T[{}]", i + 1);
        }
    }

    /// The test suite of RFC 1321 appendix A.5.
    #[test]
    fn known_digests() {
        let cases: [(&[u8], &str); 7] = [
            (b"", "d41d8cd98f00b204e9800998ecf8427e"),
            (b"a", "0cc175b9c0f1b6a831c399e269772661"),
            (b"abc", "900150983cd24fb0d6963f7d28e17f72"),
            (b"message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            (b"abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            (b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            (b"12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57edf4a22be3c955ac49da2e2107b67a"),
        ];
        for (message, digest) in cases {
            assert_eq!(hex(&md5(message)), digest, "{:?}", std::str::from_utf8(message));
        }
    }

    /// Pieces of any size give the digest of the whole.
    #[test]
    fn incremental_updates() {
        let message: Vec<u8> = (0..200u32).map(|i| (i * 31 + 7) as u8).collect();
        for len in 0..=message.len() {
            let whole = md5(&message[..len]);
            for split in 0..=len {
                let mut h = Md5::new();
                h.update(&message[..split]);
                h.update(&[]);
                h.update(&message[split..len]);
                assert_eq!(h.finish(), whole, "{len} bytes split at {split}");
            }
        }
        let mut h = Md5::default();
        for b in &message {
            h.update(std::slice::from_ref(b));
        }
        assert_eq!(h.clone().finish(), md5(&message));
    }
}
