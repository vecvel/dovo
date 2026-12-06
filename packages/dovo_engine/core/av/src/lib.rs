//! Dovo's media engine core for time-based media (audio, video and subtitles): container readers
//! and, area by area, the decoders, subtitles and packaging in portable Rust, reached through the C
//! interface in include/dovo_core.h (the ffi crate). The platform layers (Swift on Apple, Kotlin on
//! Android) keep only what talks to the system: hardware decoders, audio output, views, networking.

pub mod codec;
pub mod containers;
pub mod decoders;
pub mod kernels;
pub mod types;
