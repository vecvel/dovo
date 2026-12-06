//! Compression: deflate and inflate (zlib framing too) and their checksums, and Brotli decompression.

pub mod brotli;
pub mod checksum;
pub mod deflate;
pub mod inflate;
