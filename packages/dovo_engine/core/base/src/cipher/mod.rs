//! Ciphers: RC4 and AES (FIPS 197) with CBC (NIST SP 800-38A) and PKCS #7 padding, for the
//! formats that encrypt with them, such as PDF.

mod aes;
mod rc4;

pub use aes::{Aes, pad_pkcs7, unpad_pkcs7};
pub use rc4::{Rc4, rc4};
