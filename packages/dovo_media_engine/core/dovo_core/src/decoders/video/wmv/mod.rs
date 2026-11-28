//! Portable software Windows Media Video 7/8 (WMV1/WMV2) and MS-MPEG-4 v1/v2/v3 decoder.

mod decoder;
mod dsp;
mod jframe;
#[allow(clippy::excessive_precision)]
mod tables;
mod vlc;

pub use decoder::WmvDecoder;

use crate::decoders::video::VideoDecoder;
use crate::media::Track;

/// Opens a WMV 7/8 or MS-MPEG-4 v1-v3 decoder for `track`, if its VFW FourCC matches.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    WmvDecoder::from_track(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
}
