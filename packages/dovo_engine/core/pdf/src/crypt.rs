//! The standard security handler (ISO 32000-2 section 7.6): revisions 2 to 6 for reading
//! (RC4 40 to 128 bits, AES-128 and AES-256, user and owner passwords, permissions, crypt
//! filters, `/Identity`, metadata left unencrypted), and AES-256 revision 6 for writing.
//!
//! Randomness (salts, the file key, initialisation vectors) comes from a seed the caller gives,
//! so the same document, operations and seed always give the same bytes. The platform layer
//! passes bytes from the system's secure random source.

use std::collections::HashMap;

use dovo_base::cipher::{Aes, Rc4, pad_pkcs7, unpad_pkcs7};
use dovo_base::digest::{Md5, Sha256, md5, sha256, sha384, sha512};

use crate::error::{Error, Result};
use crate::object::{Dict, Object, Ref, name};
use crate::text;

/// The 32 bytes a password is padded with (Algorithm 2, step a).
const PAD: [u8; 32] = [
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08, 0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68,
    0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
];

/// How a crypt filter encrypts.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    /// Not at all (`/Identity`, `/None`).
    None,
    /// RC4 (`/V2`).
    Rc4,
    /// AES-128 in CBC mode (`/AESV2`).
    Aes128,
    /// AES-256 in CBC mode (`/AESV3`).
    Aes256,
}

/// What a document's encryption allows (Table 22), as the `/P` bits.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Permissions(pub u32);

impl Permissions {
    pub const PRINT: u32 = 1 << 2;
    pub const MODIFY: u32 = 1 << 3;
    pub const COPY: u32 = 1 << 4;
    pub const ANNOTATE: u32 = 1 << 5;
    pub const FILL_FORMS: u32 = 1 << 8;
    pub const EXTRACT_FOR_ACCESSIBILITY: u32 = 1 << 9;
    pub const ASSEMBLE: u32 = 1 << 10;
    pub const PRINT_HIGH_QUALITY: u32 = 1 << 11;
    /// Every permission.
    pub const ALL: Permissions = Permissions(0xF3C);

    pub fn allows(self, bit: u32) -> bool {
        self.0 & bit != 0
    }

    /// The `/P` value: the permission bits with the reserved bits set as revision 3 and later
    /// require (bits 7, 8 and 13 to 32).
    pub fn to_p(self) -> i32 {
        ((self.0 & 0xF3C) | 0xFFFF_F0C0) as i32
    }
}

/// Deterministic random bytes from a seed: SHA-256 of the seed and a counter.
#[derive(Clone)]
pub struct Rng {
    seed: [u8; 32],
    counter: u64,
}

impl Rng {
    pub fn new(seed: &[u8]) -> Rng {
        Rng { seed: sha256(seed), counter: 0 }
    }

    pub fn fill(&mut self, out: &mut [u8]) {
        for chunk in out.chunks_mut(32) {
            let mut h = Sha256::new();
            h.update(&self.seed);
            h.update(&self.counter.to_le_bytes());
            self.counter += 1;
            chunk.copy_from_slice(&h.finish()[..chunk.len()]);
        }
    }

    fn bytes<const N: usize>(&mut self) -> [u8; N] {
        let mut b = [0u8; N];
        self.fill(&mut b);
        b
    }
}

/// An opened standard security handler: the file key and what each kind of data uses.
#[derive(Clone, Debug)]
pub struct Security {
    /// `/V`: the algorithm.
    pub version: u8,
    /// `/R`: the handler's revision.
    pub revision: u8,
    key: Vec<u8>,
    /// What the document allows, from `/P`.
    pub permissions: Permissions,
    /// Whether the password given was the owner password (everything is allowed).
    pub owner: bool,
    /// Whether metadata streams are encrypted.
    pub encrypt_metadata: bool,
    /// Methods for streams, strings and embedded files.
    pub streams: Method,
    pub strings: Method,
    pub embedded_files: Method,
    /// Named crypt filters, for streams that pick one with a `/Crypt` filter.
    filters: HashMap<Vec<u8>, Method>,
}

/// Bytes worth trying for `password` with this revision: PDFDocEncoding (revisions 2 to 4)
/// and UTF-8 (writers in the field use it with old revisions too); for revisions 5 and 6 the
/// UTF-8 of the password prepared as SASLprep maps it (spaces and characters mapped to
/// nothing), up to 127 bytes. Normalisation (NFKC) is the platform layer's.
fn password_candidates(revision: u8, password: &str) -> Vec<Vec<u8>> {
    if revision >= 5 {
        let prepared: String = password
            .chars()
            .filter(|c| !matches!(c, '\u{AD}' | '\u{34F}' | '\u{1806}' | '\u{180B}'..='\u{180D}' | '\u{200B}'..='\u{200D}' | '\u{2060}' | '\u{FE00}'..='\u{FE0F}' | '\u{FEFF}'))
            .map(|c| if c != ' ' && (c == '\u{A0}' || c == '\u{1680}' || ('\u{2000}'..='\u{200A}').contains(&c) || matches!(c, '\u{202F}' | '\u{205F}' | '\u{3000}')) { ' ' } else { c })
            .collect();
        let mut bytes = prepared.into_bytes();
        let mut cut = bytes.len().min(127);
        while cut < bytes.len() && cut > 0 && bytes[cut] & 0xC0 == 0x80 {
            cut -= 1;
        }
        bytes.truncate(cut);
        return vec![bytes];
    }
    let mut out = Vec::new();
    if let Some(doc) = password.chars().map(text::pdf_doc_byte).collect::<Option<Vec<u8>>>() {
        out.push(doc);
    }
    if !out.contains(&password.as_bytes().to_vec()) {
        out.push(password.as_bytes().to_vec());
    }
    out
}

fn padded(password: &[u8]) -> [u8; 32] {
    let mut p = PAD;
    let n = password.len().min(32);
    p[..n].copy_from_slice(&password[..n]);
    p[n..].copy_from_slice(&PAD[..32 - n]);
    p
}

fn string_field<'a>(d: &'a Dict, key: &[u8]) -> Result<&'a [u8]> {
    d.get(key).and_then(Object::as_string).ok_or(Error::Malformed("encryption dictionary"))
}

/// Algorithm 2: the file key from a password (revisions 2 to 4).
fn key_r4(password: &[u8], o: &[u8], p: i32, id0: &[u8], revision: u8, length: usize, encrypt_metadata: bool) -> Vec<u8> {
    let mut h = Md5::new();
    h.update(&padded(password));
    h.update(&o[..o.len().min(32)]);
    h.update(&(p as u32).to_le_bytes());
    h.update(id0);
    if revision >= 4 && !encrypt_metadata {
        h.update(&[0xFF; 4]);
    }
    let mut digest = h.finish();
    if revision >= 3 {
        for _ in 0..50 {
            digest = md5(&digest[..length]);
        }
    }
    digest[..length].to_vec()
}

/// Algorithms 4 and 5: the `/U` value a key gives (the first 16 bytes count from revision 3).
fn u_r4(key: &[u8], id0: &[u8], revision: u8) -> Vec<u8> {
    if revision == 2 {
        return dovo_base::cipher::rc4(key, &PAD);
    }
    let mut h = Md5::new();
    h.update(&PAD);
    h.update(id0);
    let mut x = h.finish().to_vec();
    rc4_rounds(key, &mut x, 0..=19);
    x
}

/// RC4 with the key XORed with each round number in turn (Algorithms 3, 5 and 7).
fn rc4_rounds(key: &[u8], data: &mut [u8], rounds: impl Iterator<Item = u8>) {
    for i in rounds {
        let k: Vec<u8> = key.iter().map(|b| b ^ i).collect();
        Rc4::new(&k).apply(data);
    }
}

/// The owner key of Algorithms 3 and 7: MD5 of the padded owner password, hashed 50 more
/// times from revision 3.
fn owner_key_r4(owner: &[u8], revision: u8, length: usize) -> Vec<u8> {
    let mut digest = md5(&padded(owner));
    if revision >= 3 {
        for _ in 0..50 {
            digest = md5(&digest);
        }
    }
    digest[..length].to_vec()
}

/// Algorithm 2.B: the hash of revision 6 (revision 5 hashes once with SHA-256).
fn hash_r6(password: &[u8], salt: &[u8], udata: &[u8], revision: u8) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(password);
    h.update(salt);
    h.update(udata);
    let mut k: Vec<u8> = h.finish().to_vec();
    if revision == 5 {
        return k[..32].try_into().unwrap();
    }
    let mut round = 0u32;
    loop {
        let mut k1 = Vec::with_capacity(64 * (password.len() + k.len() + udata.len()));
        for _ in 0..64 {
            k1.extend_from_slice(password);
            k1.extend_from_slice(&k);
            k1.extend_from_slice(udata);
        }
        let aes = Aes::new(&k[..16]).expect("16-byte key");
        let iv: [u8; 16] = k[16..32].try_into().unwrap();
        aes.cbc_encrypt(&iv, &mut k1);
        let e = k1;
        let sum: u32 = e[..16].iter().map(|&b| b as u32).sum();
        k = match sum % 3 {
            0 => sha256(&e).to_vec(),
            1 => sha384(&e).to_vec(),
            _ => sha512(&e).to_vec(),
        };
        round += 1;
        if round >= 64 && (*e.last().unwrap() as u32) + 32 <= round {
            break;
        }
    }
    k[..32].try_into().unwrap()
}

/// AES-256 in CBC mode with a zero vector and no padding, as `/UE`, `/OE` use.
fn aes256_zero_iv(key: &[u8; 32], data: &mut [u8], encrypt: bool) {
    let aes = Aes::new(key).expect("32-byte key");
    if encrypt {
        aes.cbc_encrypt(&[0; 16], data);
    } else {
        aes.cbc_decrypt(&[0; 16], data);
    }
}

fn method_of(cf: Option<&Dict>, name: &[u8]) -> Method {
    if name == b"Identity" {
        return Method::None;
    }
    match cf.and_then(|cf| cf.get_dict(name)).and_then(|d| d.get_name(b"CFM")) {
        Some(b"V2") => Method::Rc4,
        Some(b"AESV2") => Method::Aes128,
        Some(b"AESV3") => Method::Aes256,
        _ => Method::None,
    }
}

impl Security {
    /// Opens the handler described by `encrypt` (the `/Encrypt` dictionary) with `password`,
    /// tried as the user password and then as the owner password. `id0` is the first string of
    /// the trailer's `/ID`.
    pub fn open(encrypt: &Dict, id0: &[u8], password: &str) -> Result<Security> {
        if encrypt.get_name(b"Filter") != Some(b"Standard") {
            return Err(Error::Unsupported("security handler other than the standard one"));
        }
        let version = encrypt.get_int(b"V").unwrap_or(0);
        let revision = encrypt.get_int(b"R").ok_or(Error::Malformed("encryption /R"))?;
        if !(2..=6).contains(&revision) || !(1..=5).contains(&version) {
            return Err(Error::Unsupported("encryption revision"));
        }
        let (version, revision) = (version as u8, revision as u8);
        let p = encrypt.get_int(b"P").unwrap_or(-1) as i32;
        let encrypt_metadata = encrypt.get(b"EncryptMetadata").and_then(Object::as_bool).unwrap_or(true);
        let o = string_field(encrypt, b"O")?;
        let u = string_field(encrypt, b"U")?;
        let cf = encrypt.get_dict(b"CF");
        // A key length in bits, or in bytes as some writers give it.
        let length_of = |d: &Dict| match d.get_int(b"Length") {
            Some(bits @ 40..=128) if bits % 8 == 0 => Some(bits as usize / 8),
            Some(bytes @ 5..=16) => Some(bytes as usize),
            _ => None,
        };
        let mut filter_length = None;
        let (streams, strings, embedded_files, filters) = if version >= 4 {
            let stmf = encrypt.get_name(b"StmF").unwrap_or(b"Identity");
            filter_length = cf.and_then(|cf| cf.get_dict(stmf)).and_then(length_of);
            let strf = encrypt.get_name(b"StrF").unwrap_or(b"Identity");
            let eff = encrypt.get_name(b"EFF").unwrap_or(stmf);
            let filters = cf
                .map(|cf| cf.iter().map(|(k, _)| (k.as_bytes().to_vec(), method_of(Some(cf), k.as_bytes()))).collect())
                .unwrap_or_default();
            (method_of(cf, stmf), method_of(cf, strf), method_of(cf, eff), filters)
        } else {
            (Method::Rc4, Method::Rc4, Method::Rc4, HashMap::new())
        };
        let base = Security {
            version,
            revision,
            key: Vec::new(),
            permissions: Permissions(p as u32),
            owner: false,
            encrypt_metadata,
            streams,
            strings,
            embedded_files,
            filters,
        };
        let candidates = password_candidates(revision, password);
        if revision >= 5 {
            let (oe, ue) = (string_field(encrypt, b"OE")?, string_field(encrypt, b"UE")?);
            if o.len() < 48 || u.len() < 48 || oe.len() < 32 || ue.len() < 32 {
                return Err(Error::Malformed("encryption /O /U /OE /UE lengths"));
            }
            for pw in &candidates {
                // Algorithm 2.A: the owner password first (it unlocks everything), then the user.
                for owner in [true, false] {
                    let (hash, salts, udata, wrapped) =
                        if owner { (&o[..32], &o[32..48], &u[..48], oe) } else { (&u[..32], &u[32..48], &[][..], ue) };
                    if hash_r6(pw, &salts[..8], udata, revision) != hash {
                        continue;
                    }
                    let inter = hash_r6(pw, &salts[8..16], udata, revision);
                    let mut key = wrapped[..32].to_vec();
                    aes256_zero_iv(&inter, &mut key, false);
                    return Ok(Security { key, owner, ..base });
                }
            }
            return Err(Error::Password);
        }
        // The key length: 40 bits for revision 2, 128 for AES-128, otherwise the crypt filter's
        // `/Length` (V4) or the handler's (V2, V3). That one is tried first and then every other
        // length the handler allows, so a missing or damaged `/Length` still opens with the right
        // password (only the right key length reproduces /U).
        let lengths: Vec<usize> = if version == 1 || revision == 2 {
            vec![5]
        } else {
            let first = if streams == Method::Aes128 || strings == Method::Aes128 {
                16
            } else {
                let declared = if version >= 4 { filter_length.or_else(|| length_of(encrypt)) } else { length_of(encrypt) };
                declared.unwrap_or(if version >= 4 { 16 } else { 5 })
            };
            std::iter::once(first).chain((5..=16).rev().filter(|&n| n != first)).collect()
        };
        for &length in &lengths {
            for pw in &candidates {
                let key = key_r4(pw, o, p, id0, revision, length, encrypt_metadata);
                if Self::user_matches(&key, u, id0, revision) {
                    return Ok(Security { key, ..base });
                }
                // Algorithm 7: decrypt /O with the owner key to get the user password.
                let okey = owner_key_r4(pw, revision, length);
                let mut user = o[..o.len().min(32)].to_vec();
                if revision == 2 {
                    Rc4::new(&okey).apply(&mut user);
                } else {
                    rc4_rounds(&okey, &mut user, (0..=19).rev());
                }
                let key = key_r4(&user, o, p, id0, revision, length, encrypt_metadata);
                if Self::user_matches(&key, u, id0, revision) {
                    return Ok(Security { key, owner: true, ..base });
                }
            }
        }
        Err(Error::Password)
    }

    fn user_matches(key: &[u8], u: &[u8], id0: &[u8], revision: u8) -> bool {
        let want = u_r4(key, id0, revision);
        let n = if revision == 2 { 32 } else { 16 };
        u.len() >= n && want[..n] == u[..n]
    }

    /// A new AES-256 (revision 6) handler for writing, and its `/Encrypt` dictionary. An empty
    /// owner password takes the user password. All randomness comes from `rng`.
    pub fn new_aes256(user: &str, owner: &str, permissions: Permissions, encrypt_metadata: bool, rng: &mut Rng) -> (Security, Dict) {
        let user = password_candidates(6, user).remove(0);
        let owner = if owner.is_empty() { user.clone() } else { password_candidates(6, owner).remove(0) };
        let key: [u8; 32] = rng.bytes();
        // Algorithm 8: /U and /UE.
        let salts: [u8; 16] = rng.bytes();
        let mut u = hash_r6(&user, &salts[..8], &[], 6).to_vec();
        u.extend_from_slice(&salts);
        let mut ue = key;
        aes256_zero_iv(&hash_r6(&user, &salts[8..], &[], 6), &mut ue, true);
        // Algorithm 9: /O and /OE, over the 48 bytes of /U.
        let salts: [u8; 16] = rng.bytes();
        let mut o = hash_r6(&owner, &salts[..8], &u, 6).to_vec();
        o.extend_from_slice(&salts);
        let mut oe = key;
        aes256_zero_iv(&hash_r6(&owner, &salts[8..], &u, 6), &mut oe, true);
        // Algorithm 10: /Perms.
        let p = permissions.to_p();
        let mut perms = [0u8; 16];
        perms[..4].copy_from_slice(&(p as u32).to_le_bytes());
        perms[4..8].fill(0xFF);
        perms[8] = if encrypt_metadata { b'T' } else { b'F' };
        perms[9..12].copy_from_slice(b"adb");
        rng.fill(&mut perms[12..]);
        Aes::new(&key).expect("32-byte key").encrypt_block(&mut perms);

        let mut std_cf = Dict::new();
        std_cf.set(b"AuthEvent", name(b"DocOpen"));
        std_cf.set(b"CFM", name(b"AESV3"));
        std_cf.set(b"Length", 32);
        let mut cf = Dict::new();
        cf.set(b"StdCF", std_cf);
        let mut d = Dict::new();
        d.set(b"Filter", name(b"Standard"));
        d.set(b"V", 5);
        d.set(b"R", 6);
        d.set(b"Length", 256);
        d.set(b"CF", cf);
        d.set(b"StmF", name(b"StdCF"));
        d.set(b"StrF", name(b"StdCF"));
        d.set(b"O", Object::String(o));
        d.set(b"U", Object::String(u));
        d.set(b"OE", Object::String(oe.to_vec()));
        d.set(b"UE", Object::String(ue.to_vec()));
        d.set(b"P", p as i64);
        d.set(b"Perms", Object::String(perms.to_vec()));
        if !encrypt_metadata {
            d.set(b"EncryptMetadata", false);
        }
        let mut filters = HashMap::new();
        filters.insert(b"StdCF".to_vec(), Method::Aes256);
        let s = Security {
            version: 5,
            revision: 6,
            key: key.to_vec(),
            permissions: Permissions(p as u32),
            owner: true,
            encrypt_metadata,
            streams: Method::Aes256,
            strings: Method::Aes256,
            embedded_files: Method::Aes256,
            filters,
        };
        (s, d)
    }

    /// Algorithm 1: the key for one object (the file key itself for AES-256).
    fn object_key(&self, id: Ref, method: Method) -> Vec<u8> {
        if method == Method::Aes256 {
            return self.key.clone();
        }
        let mut h = Md5::new();
        h.update(&self.key);
        h.update(&id.num.to_le_bytes()[..3]);
        h.update(&id.generation.to_le_bytes());
        if method == Method::Aes128 {
            h.update(b"sAlT");
        }
        h.finish()[..(self.key.len() + 5).min(16)].to_vec()
    }

    /// The method a named crypt filter uses (`/Identity` and unknown names: none).
    pub fn filter_method(&self, filter: &[u8]) -> Method {
        if filter == b"Identity" {
            return Method::None;
        }
        self.filters.get(filter).copied().unwrap_or(Method::None)
    }

    /// Decrypts data of object `id` with `method`. AES data whose padding is damaged is kept
    /// whole; a trailing partial block is dropped.
    pub fn decrypt(&self, id: Ref, method: Method, data: &[u8]) -> Vec<u8> {
        match method {
            Method::None => data.to_vec(),
            Method::Rc4 => dovo_base::cipher::rc4(&self.object_key(id, method), data),
            Method::Aes128 | Method::Aes256 => {
                if data.len() < 16 {
                    return Vec::new();
                }
                let iv: [u8; 16] = data[..16].try_into().unwrap();
                let mut out = data[16..16 + (data.len() - 16) / 16 * 16].to_vec();
                let key = self.object_key(id, method);
                Aes::new(&key).expect("AES key").cbc_decrypt(&iv, &mut out);
                if let Some(n) = unpad_pkcs7(&out) {
                    out.truncate(n);
                }
                out
            }
        }
    }

    /// Encrypts data of object `id` with `method`; AES takes its vector from `rng`.
    pub fn encrypt(&self, id: Ref, method: Method, data: &[u8], rng: &mut Rng) -> Vec<u8> {
        match method {
            Method::None => data.to_vec(),
            Method::Rc4 => dovo_base::cipher::rc4(&self.object_key(id, method), data),
            Method::Aes128 | Method::Aes256 => {
                let iv: [u8; 16] = rng.bytes();
                let mut body = data.to_vec();
                pad_pkcs7(&mut body);
                Aes::new(&self.object_key(id, method)).expect("AES key").cbc_encrypt(&iv, &mut body);
                let mut out = iv.to_vec();
                out.extend_from_slice(&body);
                out
            }
        }
    }

    /// A seed for initialisation vectors of an incremental update to this document: from the
    /// file key and something that differs between updates (the original's length).
    pub fn update_seed(&self, salt: u64) -> Vec<u8> {
        let mut s = self.key.clone();
        s.extend_from_slice(&salt.to_le_bytes());
        s
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(b: &[u8]) -> Object {
        Object::String(b.to_vec())
    }

    /// Builds a revision 2 to 4 encryption dictionary the way a writer does (Algorithms 3 and
    /// 5), for both passwords.
    fn r4_dict(user: &[u8], owner: &[u8], revision: u8, bits: usize, id0: &[u8], aes: bool, metadata: bool) -> (Dict, Vec<u8>) {
        let length = bits / 8;
        let okey = owner_key_r4(owner, revision, length);
        let mut o = padded(user).to_vec();
        if revision == 2 {
            Rc4::new(&okey).apply(&mut o);
        } else {
            rc4_rounds(&okey, &mut o, 0..=19);
        }
        let p = Permissions(Permissions::PRINT | Permissions::COPY).to_p();
        let key = key_r4(user, &o, p, id0, revision, length, metadata);
        let mut u = u_r4(&key, id0, revision);
        u.resize(32, 0);
        let mut d = Dict::new();
        d.set(b"Filter", name(b"Standard"));
        d.set(
            b"V",
            if revision == 4 {
                4
            } else if revision == 3 {
                2
            } else {
                1
            },
        );
        d.set(b"R", revision as i64);
        d.set(b"Length", bits as i64);
        d.set(b"O", s(&o));
        d.set(b"U", s(&u));
        d.set(b"P", p as i64);
        if revision == 4 {
            let mut cf = Dict::new();
            let mut std_cf = Dict::new();
            std_cf.set(b"CFM", name(if aes { b"AESV2" } else { b"V2" }));
            std_cf.set(b"Length", bits as i64);
            cf.set(b"StdCF", std_cf);
            d.set(b"CF", cf);
            d.set(b"StmF", name(b"StdCF"));
            d.set(b"StrF", name(b"StdCF"));
            if !metadata {
                d.set(b"EncryptMetadata", false);
            }
        }
        (d, key)
    }

    #[test]
    fn revisions_2_to_4_both_passwords() {
        let id0 = b"0123456789abcdef";
        for (revision, bits, aes, metadata) in [
            (2u8, 40usize, false, true),
            (3, 128, false, true),
            (3, 56, false, true),
            (4, 128, false, true),
            (4, 128, true, true),
            (4, 128, true, false),
        ] {
            let (d, key) = r4_dict(b"user", b"owner", revision, bits, id0, aes, metadata);
            let u = Security::open(&d, id0, "user").unwrap();
            assert!(!u.owner && u.key == key, "R{revision}");
            let o = Security::open(&d, id0, "owner").unwrap();
            assert!(o.owner && o.key == key, "R{revision} owner");
            assert_eq!(Security::open(&d, id0, "wrong").unwrap_err(), Error::Password);
            assert!(u.permissions.allows(Permissions::PRINT) && !u.permissions.allows(Permissions::MODIFY));
            assert_eq!(u.encrypt_metadata, metadata);
            let method = if aes { Method::Aes128 } else { Method::Rc4 };
            assert_eq!(u.streams, method);
            let mut rng = Rng::new(b"seed");
            let id = Ref::new(12, 0);
            let c = u.encrypt(id, method, b"secret text", &mut rng);
            assert_ne!(&c[..], b"secret text");
            assert_eq!(o.decrypt(id, method, &c), b"secret text");
            // Another object's key doesn't decrypt it.
            assert_ne!(o.decrypt(Ref::new(13, 0), method, &c), b"secret text");
        }
        // An empty user password opens with the empty string.
        let (d, _) = r4_dict(b"", b"owner", 3, 128, id0, false, true);
        assert!(!Security::open(&d, id0, "").unwrap().owner);
    }

    /// The example in Algorithm 2's derivation is checked against a known key: the 40-bit RC4
    /// key of an empty user password, MD5 of the padding, /O, /P and the ID, cut to 5 bytes.
    #[test]
    fn algorithm_2_by_hand() {
        let o = [7u8; 32];
        let mut h = Md5::new();
        h.update(&PAD);
        h.update(&o);
        h.update(&(-4i32 as u32).to_le_bytes());
        h.update(b"id");
        assert_eq!(key_r4(b"", &o, -4, b"id", 2, 5, true), h.finish()[..5]);
        assert_eq!(padded(b"abc")[..5], [b'a', b'b', b'c', 0x28, 0xBF]);
        assert_eq!(padded(&[1; 40]), [1; 32]);
    }

    #[test]
    fn revision_6_write_and_open() {
        let mut rng = Rng::new(b"fixed seed");
        let perms = Permissions(Permissions::PRINT | Permissions::FILL_FORMS);
        let (w, d) = Security::new_aes256("pässword", "boss", perms, false, &mut rng);
        let id0 = b"ignored by revision 6";
        let u = Security::open(&d, id0, "pässword").unwrap();
        assert!(!u.owner && u.key == w.key && !u.encrypt_metadata);
        assert_eq!(u.permissions.to_p(), perms.to_p());
        let o = Security::open(&d, id0, "boss").unwrap();
        assert!(o.owner && o.key == w.key);
        assert_eq!(Security::open(&d, id0, "Boss").unwrap_err(), Error::Password);
        // /Perms decrypts to the permissions and the marker.
        let mut perms_block: [u8; 16] = d.get(b"Perms").unwrap().as_string().unwrap().try_into().unwrap();
        Aes::new(&w.key).unwrap().decrypt_block(&mut perms_block);
        assert_eq!(&perms_block[9..12], b"adb");
        assert_eq!(i32::from_le_bytes(perms_block[..4].try_into().unwrap()), perms.to_p());
        assert_eq!(perms_block[8], b'F');
        let c = w.encrypt(Ref::new(3, 0), Method::Aes256, b"hello", &mut rng);
        assert_eq!(c.len(), 32);
        assert_eq!(o.decrypt(Ref::new(9, 9), Method::Aes256, &c), b"hello");
        // The same seed gives the same dictionary.
        let (_, again) = Security::new_aes256("pässword", "boss", perms, false, &mut Rng::new(b"fixed seed"));
        assert_eq!(again, d);
        // An empty owner password takes the user password.
        let (_, d) = Security::new_aes256("u", "", Permissions::ALL, true, &mut rng);
        assert!(Security::open(&d, b"", "u").unwrap().owner);
    }

    /// Revision 5 (the deprecated extension): one SHA-256 per hash.
    #[test]
    fn revision_5() {
        let key = [9u8; 32];
        let (vs, ks) = ([1u8; 8], [2u8; 8]);
        let mut u = hash_r6(b"pw", &vs, &[], 5).to_vec();
        u.extend_from_slice(&vs);
        u.extend_from_slice(&ks);
        let mut ue = key;
        aes256_zero_iv(&hash_r6(b"pw", &ks, &[], 5), &mut ue, true);
        let mut o = hash_r6(b"own", &vs, &u, 5).to_vec();
        o.extend_from_slice(&vs);
        o.extend_from_slice(&ks);
        let mut oe = key;
        aes256_zero_iv(&hash_r6(b"own", &ks, &u, 5), &mut oe, true);
        let mut d = Dict::new();
        d.set(b"Filter", name(b"Standard"));
        d.set(b"V", 5);
        d.set(b"R", 5);
        for (k, v) in [(&b"O"[..], o), (b"U", u), (b"OE", oe.to_vec()), (b"UE", ue.to_vec())] {
            d.set(k, s(&v));
        }
        d.set(b"P", -1);
        assert_eq!(Security::open(&d, b"", "pw").unwrap().key, key);
        assert!(Security::open(&d, b"", "own").unwrap().owner);
        // No /CF: strings and streams aren't encrypted (/Identity).
        assert_eq!(Security::open(&d, b"", "pw").unwrap().streams, Method::None);
        d.set(b"OE", s(b"short"));
        assert!(Security::open(&d, b"", "pw").is_err());
    }

    #[test]
    fn crypt_filters_and_odd_dictionaries() {
        let (mut d, _) = r4_dict(b"", b"x", 4, 128, b"id", true, true);
        let mut cf = d.get_dict(b"CF").unwrap().clone();
        let mut other = Dict::new();
        other.set(b"CFM", name(b"V2"));
        cf.set(b"Other", other);
        d.set(b"CF", cf);
        d.set(b"StrF", name(b"Identity"));
        d.set(b"EFF", name(b"Other"));
        let s = Security::open(&d, b"id", "").unwrap();
        assert_eq!((s.streams, s.strings, s.embedded_files), (Method::Aes128, Method::None, Method::Rc4));
        assert_eq!(s.filter_method(b"Other"), Method::Rc4);
        assert_eq!(s.filter_method(b"Identity"), Method::None);
        assert_eq!(s.filter_method(b"Missing"), Method::None);
        // Damaged AES data: short data is empty, bad padding keeps everything.
        assert!(s.decrypt(Ref::new(1, 0), Method::Aes128, b"short").is_empty());
        let mut rng = Rng::new(b"x");
        let mut c = s.encrypt(Ref::new(1, 0), Method::Aes128, &[0x20; 16], &mut rng);
        c.truncate(32); // the padding block is gone
        assert_eq!(s.decrypt(Ref::new(1, 0), Method::Aes128, &c), [0x20; 16]);
        assert!(!s.update_seed(5).is_empty());

        let mut bad = d.clone();
        bad.set(b"Filter", name(b"Other"));
        assert!(matches!(Security::open(&bad, b"id", ""), Err(Error::Unsupported(_))));
        bad = d.clone();
        bad.set(b"R", 7);
        assert!(Security::open(&bad, b"id", "").is_err());
        bad = d;
        bad.remove(b"U");
        assert!(Security::open(&bad, b"id", "").is_err());

        // A 128-bit RC4 handler whose /Length is missing or isn't a length still opens.
        let (good, _) = r4_dict(b"user", b"owner", 3, 128, b"id", true, false);
        let key = Security::open(&good, b"id", "user").unwrap().key;
        for length in [None, Some(Object::Int(3)), Some(name(b"x"))] {
            let mut d = good.clone();
            match length {
                Some(v) => d.set(b"Length", v),
                None => {
                    d.remove(b"Length");
                }
            }
            assert_eq!(Security::open(&d, b"id", "user").unwrap().key, key);
            assert!(Security::open(&d, b"id", "owner").unwrap().owner);
            assert!(Security::open(&d, b"id", "wrong").is_err());
        }
        // A damaged `/Length` doesn't lock out the right password: AES-128 keys are always 128
        // bits, a V4 RC4 key takes its crypt filter's length, and other lengths are tried next.
        for (revision, bits, aes) in [(4, 128, true), (4, 96, false), (3, 128, false), (3, 56, false)] {
            let (good, _) = r4_dict(b"user", b"owner", revision, bits, b"id", aes, true);
            let key = Security::open(&good, b"id", "user").unwrap().key;
            assert_eq!(key.len(), bits / 8);
            let mut d = good.clone();
            d.set(b"Length", 64);
            assert_eq!(Security::open(&d, b"id", "user").unwrap().key, key);
            assert!(Security::open(&d, b"id", "owner").unwrap().owner);
            assert!(Security::open(&d, b"id", "wrong").is_err());
        }
    }

    #[test]
    fn passwords_and_permissions() {
        assert_eq!(password_candidates(4, "abc"), [b"abc".to_vec()]);
        assert_eq!(password_candidates(3, "é"), [vec![0xE9], "é".as_bytes().to_vec()]);
        assert_eq!(password_candidates(3, "日"), ["日".as_bytes().to_vec()]);
        assert_eq!(password_candidates(6, "a\u{A0}b\u{AD}c"), [b"a bc".to_vec()]);
        let long = "é".repeat(100);
        let c = &password_candidates(6, &long)[0];
        assert_eq!(c.len(), 126);
        assert!(std::str::from_utf8(c).is_ok());
        assert_eq!(Permissions(0).to_p(), 0xFFFF_F0C0u32 as i32);
        assert_eq!(Permissions::ALL.to_p(), -4);
        let mut a = [0u8; 40];
        let mut r = Rng::new(b"s");
        r.fill(&mut a);
        let mut b = [0u8; 40];
        Rng::new(b"s").fill(&mut b);
        assert_eq!(a, b);
        assert_ne!(a[..32], a[8..40]);
    }
}
