//! Codec-level parsing the readers share (and, as they move, the decoders): bit readers, H.264 /
//! HEVC parameter sets, in-stream HDR signalling, audio frame headers and stream framing.

pub mod aac;
pub mod access;
pub mod audio_frames;
pub mod bits;
pub mod directshow;
pub mod inflate;
pub mod latm;
pub mod lzo;
pub mod m4v;
pub mod mp4_text;
pub mod nal;
pub mod opus;
pub mod order;
pub mod real_audio;
pub mod riff;
pub mod signals;
pub mod sniff;
pub mod teletext;
pub mod truehd;
pub mod vorbis;
pub mod webvtt;
