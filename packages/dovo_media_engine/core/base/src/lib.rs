//! The parts of Dovo's media engine core that every kind of media shares: byte sources, bit
//! readers, inflate, the fault guard, worker threads and channel layouts. It depends on nothing;
//! the audio and video crate builds on it, and its C kernels (../../kernels/base) are built into
//! the same library.

pub mod bits;
pub mod compress;
pub mod faults;
pub mod io;
pub mod samples;
pub mod threads;
