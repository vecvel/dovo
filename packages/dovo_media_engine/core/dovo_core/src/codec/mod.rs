//! Codec-level parsing the readers share (and, as they move, the decoders): bit readers, H.264 /
//! HEVC parameter sets, in-stream HDR signalling, audio frame headers and stream framing.

pub mod aac;
pub mod audio_frames;
pub mod bits;
pub mod m4v;
pub mod nal;
pub mod order;
pub mod signals;
pub mod sniff;
