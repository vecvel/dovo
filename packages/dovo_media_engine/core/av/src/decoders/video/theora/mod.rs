//! Portable software Theora I and VP3.1 video decoder.

mod decoder;
mod headers;
mod layout;
mod reconstruction;
mod tables;
mod vp3_tables;

pub use decoder::TheoraDecoder;

use crate::decoders::video::VideoDecoder;
use crate::types::Track;

/// Opens a Theora or VP3.1 software decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    TheoraDecoder::open_track(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
}
