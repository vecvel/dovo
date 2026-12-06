//! RC4: a byte permutation that a key shuffles, then steps to give a keystream. Broken as a cipher;
//! kept for the formats that still use it.

/// An RC4 keystream, XORed onto data in place.
#[derive(Clone)]
pub struct Rc4 {
    s: [u8; 256],
    i: u8,
    j: u8,
}

impl Rc4 {
    /// The stream for `key`. Only its first 256 bytes take part; an empty key is taken as one zero
    /// byte.
    pub fn new(key: &[u8]) -> Rc4 {
        let key = if key.is_empty() { &[0u8][..] } else { key };
        let mut s = [0u8; 256];
        for (i, s) in s.iter_mut().enumerate() {
            *s = i as u8;
        }
        let mut j = 0u8;
        for (i, &k) in (0..256).zip(key.iter().cycle()) {
            j = j.wrapping_add(s[i]).wrapping_add(k);
            s.swap(i, usize::from(j));
        }
        Rc4 { s, i: 0, j: 0 }
    }

    /// XORs the next `data.len()` bytes of the keystream onto `data`; encrypts and decrypts alike.
    pub fn apply(&mut self, data: &mut [u8]) {
        let s = &mut self.s;
        let (mut i, mut j) = (self.i, self.j);
        for d in data {
            i = i.wrapping_add(1);
            j = j.wrapping_add(s[usize::from(i)]);
            s.swap(usize::from(i), usize::from(j));
            *d ^= s[usize::from(s[usize::from(i)].wrapping_add(s[usize::from(j)]))];
        }
        self.i = i;
        self.j = j;
    }
}

/// `data` encrypted (or decrypted) with `key`.
pub fn rc4(key: &[u8], data: &[u8]) -> Vec<u8> {
    let mut out = data.to_vec();
    Rc4::new(key).apply(&mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bytes(hex: &str) -> Vec<u8> {
        let digits: Vec<u8> = hex.bytes().filter(u8::is_ascii_hexdigit).collect();
        digits.chunks(2).map(|d| u8::from_str_radix(std::str::from_utf8(d).unwrap(), 16).unwrap()).collect()
    }

    /// Keystream at the offsets RFC 6229 section 2 gives.
    #[test]
    fn rfc_6229_keystreams() {
        let cases: [(&str, &[(usize, &str)]); 2] = [
            (
                "0102030405",
                &[
                    (0, "b2 39 63 05 f0 3d c0 27 cc c3 52 4a 0a 11 18 a8"),
                    (16, "69 82 94 4f 18 fc 82 d5 89 c4 03 a4 7a 0d 09 19"),
                    (240, "28 cb 11 32 c9 6c e2 86 42 1d ca ad b8 b6 9e ae"),
                    (256, "1c fc f6 2b 03 ed db 64 1d 77 df cf 7f 8d 8c 93"),
                    (496, "42 b7 d0 cd d9 18 a8 a3 3d d5 17 81 c8 1f 40 41"),
                    (1024, "30 ab bc c7 c2 0b 01 60 9f 23 ee 2d 5f 6b b7 df"),
                    (3072, "ec 0e 11 c4 79 dc 32 9d c8 da 79 68 fe 96 56 81"),
                    (4096, "ff 25 b5 89 95 99 67 07 e5 1f bd f0 8b 34 d8 75"),
                ],
            ),
            (
                "0102030405060708090a0b0c0d0e0f10",
                &[
                    (0, "9a c7 cc 9a 60 9d 1e f7 b2 93 28 99 cd e4 1b 97"),
                    (16, "52 48 c4 95 90 14 12 6a 6e 8a 84 f1 1d 1a 9e 1c"),
                    (240, "06 59 02 e4 b6 20 f6 cc 36 c8 58 9f 66 43 2f 2b"),
                    (256, "d3 9d 56 6b c6 bc e3 01 07 68 15 15 49 f3 87 3f"),
                    (496, "b6 d1 e6 c4 a5 e4 77 1c ad 79 53 8d f2 95 fb 11"),
                    (1024, "bd f0 32 4e 60 83 dc c6 d3 ce dd 3c a8 c5 3c 16"),
                    (3072, "c0 5d 88 ab d5 03 57 f9 35 a6 3c 59 ee 53 76 23"),
                    (4096, "a3 6a 4c 30 1a e8 ac 13 61 0c cb c1 22 56 ca cc"),
                ],
            ),
        ];
        for (key, expected) in cases {
            let key = bytes(key);
            let stream = rc4(&key, &[0; 4112]);
            for &(offset, hex) in expected {
                assert_eq!(stream[offset..offset + 16], bytes(hex), "key {key:02x?} offset {offset}");
            }
            // The stream continues across calls of any size.
            let mut rc = Rc4::new(&key);
            let mut pieces = vec![0u8; stream.len()];
            let mut at = 0;
            for n in (0usize..).map(|k| k % 37) {
                let end = (at + n).min(pieces.len());
                rc.apply(&mut pieces[at..end]);
                at = end;
                if at == pieces.len() {
                    break;
                }
            }
            assert_eq!(pieces, stream);
        }
    }

    #[test]
    fn round_trip_and_odd_keys() {
        let message: Vec<u8> = (0..1000u32).map(|i| (i * 7 + 3) as u8).collect();
        let sealed = rc4(b"Key", &message);
        assert_ne!(sealed, message);
        assert_eq!(rc4(b"Key", &sealed), message);
        // An empty key is one zero byte; bytes after the 256th change nothing.
        assert_eq!(rc4(&[], &message), rc4(&[0], &message));
        let long: Vec<u8> = (0..300u32).map(|i| i as u8).collect();
        let mut longer = long.clone();
        longer[280] ^= 0xff;
        assert_eq!(rc4(&long, &message), rc4(&longer, &message));
        assert_eq!(rc4(&long, &message), rc4(&long[..256], &message));
    }
}
