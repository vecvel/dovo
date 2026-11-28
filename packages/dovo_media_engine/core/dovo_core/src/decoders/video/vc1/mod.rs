pub mod bits;
pub mod blocks;
pub mod codes;
pub mod coeff_tables;
pub mod context;
pub mod decoder;
pub mod filters;
pub mod headers;
pub mod interlaced;
pub mod interpolation;
pub mod macroblocks;
pub mod motion;
pub mod picture;
pub mod picture_header;
pub mod post_filter;
pub mod prediction;
pub mod sprites;
pub mod tables;
pub mod transform;
pub mod x8;
pub mod x8_tables;

pub use decoder::Vc1Decoder;

use crate::decoders::video::VideoDecoder;
use crate::media::Track;

/// Opens a VC-1 / WMV3 / WMVP / WVP2 / WMVA / WVC1 decoder for `track`, if supported.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    Vc1Decoder::from_track(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
}
