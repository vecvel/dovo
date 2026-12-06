//! SHA-512 and SHA-384 (FIPS 180-4): one compression on 1024-bit blocks, two initial states.

use super::Blocks;

/// The first 64 bits of the fractional parts of the cube roots of the first 80 primes.
#[rustfmt::skip]
const K: [u64; 80] = [
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
];

/// SHA-512's initial state: the first 64 bits of the fractional parts of the square roots of the
/// first 8 primes.
#[rustfmt::skip]
const H512: [u64; 8] = [
    0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
    0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
];

/// SHA-384's initial state: the same for the ninth to sixteenth primes.
#[rustfmt::skip]
const H384: [u64; 8] = [
    0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
    0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4,
];

/// SHA-512 of a message given in pieces.
#[derive(Clone)]
pub struct Sha512(Wide);

/// SHA-384 of a message given in pieces: SHA-512 from another initial state, cut to 384 bits.
#[derive(Clone)]
pub struct Sha384(Wide);

impl Default for Sha512 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha512 {
    pub fn new() -> Self {
        Self(Wide::new(H512))
    }

    /// Adds `data` to the message.
    pub fn update(&mut self, data: &[u8]) {
        self.0.update(data);
    }

    /// The digest of the whole message.
    pub fn finish(self) -> [u8; 64] {
        self.0.finish()
    }
}

impl Default for Sha384 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha384 {
    pub fn new() -> Self {
        Self(Wide::new(H384))
    }

    /// Adds `data` to the message.
    pub fn update(&mut self, data: &[u8]) {
        self.0.update(data);
    }

    /// The digest of the whole message.
    pub fn finish(self) -> [u8; 48] {
        let mut out = [0u8; 48];
        out.copy_from_slice(&self.0.finish()[..48]);
        out
    }
}

/// SHA-512 of `data`.
pub fn sha512(data: &[u8]) -> [u8; 64] {
    let mut h = Sha512::new();
    h.update(data);
    h.finish()
}

/// SHA-384 of `data`.
pub fn sha384(data: &[u8]) -> [u8; 48] {
    let mut h = Sha384::new();
    h.update(data);
    h.finish()
}

/// The state both digests share.
#[derive(Clone)]
struct Wide {
    state: [u64; 8],
    blocks: Blocks<128>,
    /// Message bytes so far.
    length: u64,
}

impl Wide {
    fn new(h0: [u64; 8]) -> Self {
        Self { state: h0, blocks: Blocks::new(), length: 0 }
    }

    fn update(&mut self, data: &[u8]) {
        self.length = self.length.wrapping_add(data.len() as u64);
        self.blocks.update(data, |block| compress(&mut self.state, block));
    }

    fn finish(mut self) -> [u8; 64] {
        let bits = (u128::from(self.length) * 8).to_be_bytes();
        self.blocks.finish(&bits, |block| compress(&mut self.state, block));
        let mut out = [0u8; 64];
        for (o, s) in out.as_chunks_mut::<8>().0.iter_mut().zip(self.state) {
            o.copy_from_slice(&s.to_be_bytes());
        }
        out
    }
}

/// One block into the state (FIPS 180-4 section 6.4.2).
#[inline]
fn compress(state: &mut [u64; 8], block: &[u8; 128]) {
    let mut w = [0u64; 80];
    for (w, b) in w.iter_mut().zip(block.as_chunks::<8>().0) {
        *w = u64::from_be_bytes(*b);
    }
    for t in 16..80 {
        let s0 = w[t - 15].rotate_right(1) ^ w[t - 15].rotate_right(8) ^ (w[t - 15] >> 7);
        let s1 = w[t - 2].rotate_right(19) ^ w[t - 2].rotate_right(61) ^ (w[t - 2] >> 6);
        w[t] = w[t - 16].wrapping_add(s0).wrapping_add(w[t - 7]).wrapping_add(s1);
    }
    let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
    for t in 0..80 {
        let s1 = e.rotate_right(14) ^ e.rotate_right(18) ^ e.rotate_right(41);
        let ch = (e & f) ^ (!e & g);
        let t1 = h.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[t]).wrapping_add(w[t]);
        let s0 = a.rotate_right(28) ^ a.rotate_right(34) ^ a.rotate_right(39);
        let maj = (a & b) ^ (a & c) ^ (b & c);
        let t2 = s0.wrapping_add(maj);
        h = g;
        g = f;
        f = e;
        e = d.wrapping_add(t1);
        d = c;
        c = b;
        b = a;
        a = t1.wrapping_add(t2);
    }
    for (s, v) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
        *s = s.wrapping_add(v);
    }
}

#[cfg(test)]
mod tests {
    use super::super::hex;
    use super::*;

    /// The first 64 bits of the fractional part of the `k`th root of `p`, exactly: the integer
    /// `k`th root of p * 2^(64k), found bit by bit with 256-bit integers.
    fn root_fraction(p: u64, k: usize) -> u64 {
        /// The product of two numbers below 2^256 (four 64-bit limbs, least significant first),
        /// when it is below 2^256 too.
        fn mul(a: [u64; 4], b: [u64; 4]) -> [u64; 4] {
            let mut out = [0u64; 4];
            for i in 0..4 {
                let mut carry = 0u128;
                for j in 0..4 - i {
                    let t = u128::from(out[i + j]) + u128::from(a[i]) * u128::from(b[j]) + carry;
                    out[i + j] = t as u64;
                    carry = t >> 64;
                }
            }
            out
        }
        let mut target = [0u64; 4];
        target[k] = p;
        // The roots of primes below 512 are below 8, so the root of p * 2^(64k) is below 2^67.
        let mut root = 0u128;
        for bit in (0..67).rev() {
            let candidate = root | 1 << bit;
            let limbs = [candidate as u64, (candidate >> 64) as u64, 0, 0];
            let power = (0..k).fold([1, 0, 0, 0], |power, _| mul(power, limbs));
            if power.iter().rev().le(target.iter().rev()) {
                root = candidate;
            }
        }
        root as u64
    }

    /// The constants are what sections 4.2.3, 5.3.4 and 5.3.5 define them to be.
    #[test]
    fn constants_from_their_definition() {
        let primes: Vec<u64> = (2u64..).filter(|&n| (2..n).take_while(|d| d * d <= n).all(|d| n % d != 0)).take(80).collect();
        for (i, &p) in primes.iter().enumerate() {
            assert_eq!(K[i], root_fraction(p, 3), "K[{i}]");
        }
        for i in 0..8 {
            assert_eq!(H512[i], root_fraction(primes[i], 2), "H512[{i}]");
            assert_eq!(H384[i], root_fraction(primes[8 + i], 2), "H384[{i}]");
        }
    }

    const ABC: &[u8] = b"abc";
    /// The two-block example of FIPS 180-4 for these digests.
    const LONG: &[u8] = b"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu";

    /// The examples of FIPS 180-4 and the NIST test vectors.
    #[test]
    fn known_sha512_digests() {
        let cases: [(&[u8], &str); 3] = [
            (
                b"",
                "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e",
            ),
            (
                ABC,
                "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
            ),
            (
                LONG,
                "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909",
            ),
        ];
        for (message, digest) in cases {
            assert_eq!(hex(&sha512(message)), digest, "{:?}", std::str::from_utf8(message));
        }
        let million = vec![b'a'; 1_000_000];
        assert_eq!(
            hex(&sha512(&million)),
            "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973ebde0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b"
        );
    }

    #[test]
    fn known_sha384_digests() {
        let cases: [(&[u8], &str); 3] = [
            (b"", "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da274edebfe76f65fbd51ad2f14898b95b"),
            (ABC, "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"),
            (LONG, "09330c33f71147e83d192fc782cd1b4753111b173b3b05d22fa08086e3b0f712fcc7c71a557e2db966c3e9fa91746039"),
        ];
        for (message, digest) in cases {
            assert_eq!(hex(&sha384(message)), digest, "{:?}", std::str::from_utf8(message));
        }
        let million = vec![b'a'; 1_000_000];
        assert_eq!(
            hex(&sha384(&million)),
            "9d0e1809716474cb086e834e310a4a1ced149e9c00f248527972cec5704c2a5b07b8b3dc38ecc4ebae97ddd87f3d8985"
        );
    }

    /// Pieces of any size give the digest of the whole.
    #[test]
    fn incremental_updates() {
        let message: Vec<u8> = (0..300u32).map(|i| (i * 31 + 7) as u8).collect();
        for len in 0..=message.len() {
            let whole = sha512(&message[..len]);
            let whole384 = sha384(&message[..len]);
            for split in (0..=len).step_by(3) {
                let mut h = Sha512::new();
                h.update(&message[..split]);
                h.update(&[]);
                h.update(&message[split..len]);
                assert_eq!(h.finish(), whole, "{len} bytes split at {split}");
                let mut h = Sha384::new();
                h.update(&message[..split]);
                h.update(&message[split..len]);
                assert_eq!(h.finish(), whole384, "{len} bytes split at {split}");
            }
        }
        let mut h = Sha512::default();
        let mut h384 = Sha384::default();
        for b in &message {
            h.update(std::slice::from_ref(b));
            h384.update(std::slice::from_ref(b));
        }
        assert_eq!(h.clone().finish(), sha512(&message));
        assert_eq!(h384.clone().finish(), sha384(&message));
    }
}
