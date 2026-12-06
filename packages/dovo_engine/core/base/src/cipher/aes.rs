//! AES (FIPS 197) with 128-, 192- and 256-bit keys, the CBC mode of NIST SP 800-38A and PKCS #7
//! padding.
//!
//! A round looks up 32-bit tables that combine SubBytes with MixColumns (section 5.1) or InvSubBytes
//! with InvMixColumns (the equivalent inverse cipher of section 5.3.5). The lookups depend on the
//! data, so timing is not constant: right for opening documents, not for guarding keys against an
//! observer of the cache.

/// x times `a` in GF(2^8), modulo x^8 + x^4 + x^3 + x + 1 (section 4.2.1).
const fn xtime(a: u8) -> u8 {
    (a << 1) ^ if a & 0x80 != 0 { 0x1b } else { 0 }
}

/// `a` times `b` in GF(2^8) (section 4.2).
const fn mul(mut a: u8, mut b: u8) -> u8 {
    let mut product = 0;
    while b != 0 {
        if b & 1 != 0 {
            product ^= a;
        }
        a = xtime(a);
        b >>= 1;
    }
    product
}

/// The S-box (section 5.1.1): the multiplicative inverse in GF(2^8), 0 for 0, then the affine map.
const fn sbox() -> [u8; 256] {
    let mut s = [0u8; 256];
    let mut x = 0;
    while x < 256 {
        // x^255 = 1 for every x but 0, so x^254 is the inverse (and 0 stays 0).
        let (mut inverse, mut power, mut e) = (1u8, x as u8, 254u32);
        while e > 0 {
            if e & 1 != 0 {
                inverse = mul(inverse, power);
            }
            power = mul(power, power);
            e >>= 1;
        }
        let b = inverse;
        s[x] = b ^ b.rotate_left(1) ^ b.rotate_left(2) ^ b.rotate_left(3) ^ b.rotate_left(4) ^ 0x63;
        x += 1;
    }
    s
}

const fn invert(s: &[u8; 256]) -> [u8; 256] {
    let mut inverse = [0u8; 256];
    let mut x = 0;
    while x < 256 {
        inverse[s[x] as usize] = x as u8;
        x += 1;
    }
    inverse
}

/// For each byte, its column of MixColumns(SubBytes) when it sits in row 0, first row in the high
/// byte; rows 1 to 3 are this rotated right by 8, 16 and 24 bits.
const fn encrypt_table() -> [u32; 256] {
    let mut t = [0u32; 256];
    let mut x = 0;
    while x < 256 {
        let s = S[x];
        t[x] = u32::from_be_bytes([mul(s, 2), s, s, mul(s, 3)]);
        x += 1;
    }
    t
}

/// The same for InvMixColumns(InvSubBytes).
const fn decrypt_table() -> [u32; 256] {
    let mut t = [0u32; 256];
    let mut x = 0;
    while x < 256 {
        let s = INV_S[x];
        t[x] = u32::from_be_bytes([mul(s, 14), mul(s, 9), mul(s, 13), mul(s, 11)]);
        x += 1;
    }
    t
}

static S: [u8; 256] = sbox();
static INV_S: [u8; 256] = invert(&S);
static TE: [u32; 256] = encrypt_table();
static TD: [u32; 256] = decrypt_table();

/// An AES key expanded into round keys for encrypting and for decrypting.
#[derive(Clone)]
pub struct Aes {
    /// Round keys, one column per word, first row in the high byte.
    encrypt: [[u32; 4]; 15],
    /// The equivalent inverse cipher's round keys, in the order they are used.
    decrypt: [[u32; 4]; 15],
    /// 10, 12 or 14.
    rounds: usize,
}

impl Aes {
    /// The cipher for a 16-, 24- or 32-byte key; `None` for any other length.
    pub fn new(key: &[u8]) -> Option<Aes> {
        let rounds = match key.len() {
            16 => 10,
            24 => 12,
            32 => 14,
            _ => return None,
        };
        // Key expansion (section 5.2).
        let nk = key.len() / 4;
        let mut w = [0u32; 60];
        for (w, k) in w.iter_mut().zip(key.as_chunks::<4>().0) {
            *w = u32::from_be_bytes(*k);
        }
        let mut rcon = 1u8;
        for i in nk..4 * (rounds + 1) {
            let mut t = w[i - 1];
            if i % nk == 0 {
                t = sub_word(t.rotate_left(8)) ^ (u32::from(rcon) << 24);
                rcon = xtime(rcon);
            } else if nk > 6 && i % nk == 4 {
                t = sub_word(t);
            }
            w[i] = w[i - nk] ^ t;
        }
        let mut encrypt = [[0u32; 4]; 15];
        for (k, w) in encrypt.iter_mut().zip(w.as_chunks::<4>().0) {
            *k = *w;
        }
        // Section 5.3.5: the round keys backwards, InvMixColumns applied to all but the outer two.
        let mut decrypt = [[0u32; 4]; 15];
        decrypt[0] = encrypt[rounds];
        for r in 1..rounds {
            decrypt[r] = encrypt[rounds - r].map(inv_mix_column);
        }
        decrypt[rounds] = encrypt[0];
        Some(Aes { encrypt, decrypt, rounds })
    }

    /// Encrypts one block in place.
    pub fn encrypt_block(&self, block: &mut [u8; 16]) {
        store(block, self.encrypt(load(block)));
    }

    /// Decrypts one block in place.
    pub fn decrypt_block(&self, block: &mut [u8; 16]) {
        store(block, self.decrypt(load(block)));
    }

    /// Encrypts `data` in place in CBC mode (SP 800-38A section 6.2) from `iv`. Only whole 16-byte
    /// blocks are encrypted: there is no padding, and a trailing partial block is left as it is.
    pub fn cbc_encrypt(&self, iv: &[u8; 16], data: &mut [u8]) {
        let mut previous = load(iv);
        for block in data.as_chunks_mut::<16>().0 {
            let mut s = load(block);
            for (s, p) in s.iter_mut().zip(previous) {
                *s ^= p;
            }
            previous = self.encrypt(s);
            store(block, previous);
        }
    }

    /// Decrypts `data` in place in CBC mode from `iv`. Only whole 16-byte blocks are decrypted: a
    /// trailing partial block is left as it is, and padding is left for [`unpad_pkcs7`].
    pub fn cbc_decrypt(&self, iv: &[u8; 16], data: &mut [u8]) {
        let mut previous = load(iv);
        for block in data.as_chunks_mut::<16>().0 {
            let cipher = load(block);
            let mut s = self.decrypt(cipher);
            for (s, p) in s.iter_mut().zip(previous) {
                *s ^= p;
            }
            store(block, s);
            previous = cipher;
        }
    }

    /// The cipher (section 5.1) on a block as four columns.
    #[inline]
    fn encrypt(&self, block: [u32; 4]) -> [u32; 4] {
        let keys = &self.encrypt[..=self.rounds];
        let mut s = xor(block, &keys[0]);
        for k in &keys[1..self.rounds] {
            let t = |a: u32, b: u32, c: u32, d: u32| {
                TE[byte(a, 24)] ^ TE[byte(b, 16)].rotate_right(8) ^ TE[byte(c, 8)].rotate_right(16) ^ TE[byte(d, 0)].rotate_right(24)
            };
            let [s0, s1, s2, s3] = s;
            s = [t(s0, s1, s2, s3) ^ k[0], t(s1, s2, s3, s0) ^ k[1], t(s2, s3, s0, s1) ^ k[2], t(s3, s0, s1, s2) ^ k[3]];
        }
        let t = |a: u32, b: u32, c: u32, d: u32| u32::from_be_bytes([S[byte(a, 24)], S[byte(b, 16)], S[byte(c, 8)], S[byte(d, 0)]]);
        let [s0, s1, s2, s3] = s;
        xor([t(s0, s1, s2, s3), t(s1, s2, s3, s0), t(s2, s3, s0, s1), t(s3, s0, s1, s2)], &keys[self.rounds])
    }

    /// The equivalent inverse cipher (section 5.3.5) on a block as four columns.
    #[inline]
    fn decrypt(&self, block: [u32; 4]) -> [u32; 4] {
        let keys = &self.decrypt[..=self.rounds];
        let mut s = xor(block, &keys[0]);
        for k in &keys[1..self.rounds] {
            let t = |a: u32, b: u32, c: u32, d: u32| {
                TD[byte(a, 24)] ^ TD[byte(b, 16)].rotate_right(8) ^ TD[byte(c, 8)].rotate_right(16) ^ TD[byte(d, 0)].rotate_right(24)
            };
            let [s0, s1, s2, s3] = s;
            s = [t(s0, s3, s2, s1) ^ k[0], t(s1, s0, s3, s2) ^ k[1], t(s2, s1, s0, s3) ^ k[2], t(s3, s2, s1, s0) ^ k[3]];
        }
        let t = |a: u32, b: u32, c: u32, d: u32| {
            u32::from_be_bytes([INV_S[byte(a, 24)], INV_S[byte(b, 16)], INV_S[byte(c, 8)], INV_S[byte(d, 0)]])
        };
        let [s0, s1, s2, s3] = s;
        xor([t(s0, s3, s2, s1), t(s1, s0, s3, s2), t(s2, s1, s0, s3), t(s3, s2, s1, s0)], &keys[self.rounds])
    }
}

/// Pads `data` to whole 16-byte blocks the PKCS #7 way: 1 to 16 bytes, each holding how many were
/// added.
pub fn pad_pkcs7(data: &mut Vec<u8>) {
    let n = 16 - data.len() % 16;
    data.resize(data.len() + n, n as u8);
}

/// The length of `data` without its PKCS #7 padding, or `None` when the padding is not valid: the
/// last byte must be 1 to 16 and no more than the length, and that many last bytes must all hold
/// it. Only the padding is checked; the length need not be a whole number of blocks.
pub fn unpad_pkcs7(data: &[u8]) -> Option<usize> {
    let n = usize::from(*data.last()?);
    if n == 0 || n > 16 || n > data.len() {
        return None;
    }
    let len = data.len() - n;
    data[len..].iter().all(|&b| usize::from(b) == n).then_some(len)
}

#[inline(always)]
fn byte(x: u32, shift: u32) -> usize {
    usize::from((x >> shift) as u8)
}

#[inline(always)]
fn xor(s: [u32; 4], k: &[u32; 4]) -> [u32; 4] {
    [s[0] ^ k[0], s[1] ^ k[1], s[2] ^ k[2], s[3] ^ k[3]]
}

#[inline(always)]
fn load(block: &[u8; 16]) -> [u32; 4] {
    let (columns, _) = block.as_chunks::<4>();
    [0, 1, 2, 3].map(|c| u32::from_be_bytes(columns[c]))
}

#[inline(always)]
fn store(block: &mut [u8; 16], s: [u32; 4]) {
    for (b, s) in block.as_chunks_mut::<4>().0.iter_mut().zip(s) {
        *b = s.to_be_bytes();
    }
}

/// SubWord (section 5.2).
fn sub_word(w: u32) -> u32 {
    u32::from_be_bytes(w.to_be_bytes().map(|b| S[usize::from(b)]))
}

/// InvMixColumns of one column (section 5.3.3), through the decryption table: TD of S[b] is b's
/// column of InvMixColumns alone.
fn inv_mix_column(w: u32) -> u32 {
    let t = |shift: u32| TD[usize::from(S[byte(w, shift)])];
    t(24) ^ t(16).rotate_right(8) ^ t(8).rotate_right(16) ^ t(0).rotate_right(24)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bytes(hex: &str) -> Vec<u8> {
        let digits: Vec<u8> = hex.bytes().filter(u8::is_ascii_hexdigit).collect();
        digits.chunks(2).map(|d| u8::from_str_radix(std::str::from_utf8(d).unwrap(), 16).unwrap()).collect()
    }

    fn block(hex: &str) -> [u8; 16] {
        bytes(hex).try_into().unwrap()
    }

    /// A few pseudo-random bytes for round trips (xorshift).
    fn noise(seed: &mut u64, len: usize) -> Vec<u8> {
        (0..len)
            .map(|_| {
                *seed ^= *seed << 13;
                *seed ^= *seed >> 7;
                *seed ^= *seed << 17;
                (*seed >> 32) as u8
            })
            .collect()
    }

    /// The S-boxes built from their definition match FIPS 197 figures 7 and 14, and invert each other.
    #[test]
    fn sboxes() {
        assert_eq!(S[..16], bytes("63 7c 77 7b f2 6b 6f c5 30 01 67 2b fe d7 ab 76"));
        assert_eq!(S[0xf0..], bytes("8c a1 89 0d bf e6 42 68 41 99 2d 0f b0 54 bb 16"));
        assert_eq!(INV_S[..16], bytes("52 09 6a d5 30 36 a5 38 bf 40 a3 9e 81 f3 d7 fb"));
        assert_eq!(INV_S[0xf0..], bytes("17 2b 04 7e ba 77 d6 26 e1 69 14 63 55 21 0c 7d"));
        for x in 0..=255u8 {
            assert_eq!(INV_S[usize::from(S[usize::from(x)])], x);
            assert_ne!(S[usize::from(x)], x, "fixed point {x:#04x}");
        }
    }

    /// The last round key of the expansion example in FIPS 197 appendix A.1.
    #[test]
    fn key_expansion() {
        let aes = Aes::new(&bytes("2b7e151628aed2a6abf7158809cf4f3c")).unwrap();
        assert_eq!(aes.encrypt[10], [0xd014f9a8, 0xc9ee2589, 0xe13f0cc8, 0xb6630ca6]);
        assert_eq!(aes.decrypt[0], aes.encrypt[10]);
        assert_eq!(aes.decrypt[10], aes.encrypt[0]);
    }

    /// The examples of FIPS 197 appendix C.
    #[test]
    fn fips_197_examples() {
        let plain = block("00112233445566778899aabbccddeeff");
        let cases = [
            ("000102030405060708090a0b0c0d0e0f", "69c4e0d86a7b0430d8cdb78070b4c55a"),
            ("000102030405060708090a0b0c0d0e0f1011121314151617", "dda97ca4864cdfe06eaf70a0ec0d7191"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "8ea2b7ca516745bfeafc49904b496089"),
        ];
        for (key, cipher) in cases {
            let aes = Aes::new(&bytes(key)).unwrap();
            let mut b = plain;
            aes.encrypt_block(&mut b);
            assert_eq!(b, block(cipher), "key {key}");
            aes.decrypt_block(&mut b);
            assert_eq!(b, plain, "key {key}");
        }
    }

    /// CBC-AES128 and CBC-AES256 of NIST SP 800-38A appendix F.2.
    #[test]
    fn sp_800_38a_cbc() {
        let iv = block("000102030405060708090a0b0c0d0e0f");
        let plain = bytes(
            "6bc1bee22e409f96e93d7e117393172a ae2d8a571e03ac9c9eb76fac45af8e51 \
             30c81c46a35ce411e5fbc1191a0a52ef f69f2445df4f9b17ad2b417be66c3710",
        );
        let cases = [
            (
                "2b7e151628aed2a6abf7158809cf4f3c",
                "7649abac8119b246cee98e9b12e9197d 5086cb9b507219ee95db113a917678b2 \
                 73bed6b8e3c1743b7116e69e22229516 3ff1caa1681fac09120eca307586e1a7",
            ),
            (
                "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4",
                "f58c4c04d6e5f1ba779eabfb5f7bfbd6 9cfc4e967edb808d679f777bc6702c7d \
                 39f23369a9d9bacfa530e26304231461 b2eb05e2c39be9fcda6c19078c6a9d1b",
            ),
        ];
        for (key, cipher) in cases {
            let aes = Aes::new(&bytes(key)).unwrap();
            let mut data = plain.clone();
            aes.cbc_encrypt(&iv, &mut data);
            assert_eq!(data, bytes(cipher), "key {key}");
            aes.cbc_decrypt(&iv, &mut data);
            assert_eq!(data, plain, "key {key}");
        }
    }

    /// Any key size and length comes back; a trailing partial block is untouched.
    #[test]
    fn cbc_round_trips() {
        let mut seed = 0x9e37_79b9_7f4a_7c15;
        for key_len in [16, 24, 32] {
            for _ in 0..40 {
                let key = noise(&mut seed, key_len);
                let iv: [u8; 16] = noise(&mut seed, 16).try_into().unwrap();
                let len = usize::from(noise(&mut seed, 1)[0]) * 5;
                let plain = noise(&mut seed, len);
                let aes = Aes::new(&key).unwrap();
                let mut data = plain.clone();
                aes.cbc_encrypt(&iv, &mut data);
                let whole = len / 16 * 16;
                assert_eq!(data[whole..], plain[whole..]);
                if whole > 0 {
                    assert_ne!(data[..whole], plain[..whole]);
                }
                aes.cbc_decrypt(&iv, &mut data);
                assert_eq!(data, plain);
            }
        }
    }

    #[test]
    fn key_lengths() {
        for len in [0, 1, 15, 17, 20, 23, 25, 31, 33, 64] {
            assert!(Aes::new(&vec![0; len]).is_none(), "{len}");
        }
    }

    #[test]
    fn pkcs7() {
        for len in 0..=48 {
            let mut data = vec![0xa5; len];
            pad_pkcs7(&mut data);
            assert_eq!(data.len() % 16, 0);
            assert!(data.len() > len && data.len() <= len + 16);
            assert_eq!(unpad_pkcs7(&data), Some(len));
        }
        // A whole block of padding.
        assert_eq!(unpad_pkcs7(&[16; 16]), Some(0));
        assert_eq!(unpad_pkcs7(&[16; 32]), Some(16));
        // Empty, zero, too large, longer than the data, and mismatched bytes.
        assert_eq!(unpad_pkcs7(&[]), None);
        assert_eq!(unpad_pkcs7(&[1, 2, 3, 0]), None);
        assert_eq!(unpad_pkcs7(&[17; 32]), None);
        assert_eq!(unpad_pkcs7(&[4, 4, 4]), None);
        assert_eq!(unpad_pkcs7(&[9, 3, 4, 3, 3]), None);
        assert_eq!(unpad_pkcs7(&[9, 3, 3, 3]), Some(1));
    }
}
