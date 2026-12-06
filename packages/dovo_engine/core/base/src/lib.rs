//! The parts of Dovo's media engine core that every kind of media shares: byte sources, bit
//! readers, compression, digests (SHA-2, MD5), ciphers (AES, RC4), outlines, the fault guard,
//! worker threads, pictures and channel layouts. It depends on nothing; the audio and video crate
//! and the image crate build on it, and its C kernels (../../kernels/base) are built into the same
//! library.

pub mod bits;
pub mod cipher;
pub mod compress;
pub mod digest;
pub mod faults;
pub mod io;
pub mod outline;
pub mod pixels;
pub mod samples;
pub mod threads;
