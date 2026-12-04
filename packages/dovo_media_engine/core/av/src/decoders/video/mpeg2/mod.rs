//! Portable software MPEG-1 / MPEG-2 video decoder (ISO/IEC 11172-2 and ISO/IEC 13818-2).

mod concealment;
mod decoder;
mod idct;
mod motion;
mod slice;
mod tables;

pub use decoder::Mpeg2VideoDecoder;

use crate::decoders::video::VideoDecoder;
use crate::types::Track;

/// Opens an MPEG-1 or MPEG-2 software decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    Mpeg2VideoDecoder::new(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
}
