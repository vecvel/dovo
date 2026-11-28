//! Dovo's media engine core: container readers (and, area by area, the decoders, subtitles and
//! packaging) in portable Rust, behind the C interface in include/dovo_core.h. The platform layers
//! (Swift on Apple, Kotlin on Android) keep only what talks to the system: hardware decoders, audio
//! output, views, networking.

pub mod codec;
pub mod containers;
pub mod decoders;
pub mod ffi;
pub mod io;
pub mod kernels;
pub mod media;
