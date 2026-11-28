//! Shared VP8 / VP9 entropy, picture, and concurrency helpers plus the `vp8` and `vp9` decoders.

pub mod bool_decoder;
pub mod parallel;
pub mod picture;
pub mod vp8;
pub mod vp9;

pub use vp8::Vp8Decoder;
pub use vp9::Vp9Decoder;

use crate::decoders::video::{VideoDecoder, VideoColour};
use crate::media::{Colour, Track};

/// Opens a VP8 or VP9 software decoder for `track`, or `None` when the codec is not handled here.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    if let Some(d) = Vp8Decoder::new(track) {
        return Some(Box::new(d));
    }
    if let Some(d) = Vp9Decoder::new(track) {
        return Some(Box::new(d));
    }
    None
}

/// Merges container `Colour` metadata over bitstream colour values (`2` means unspecified in Matroska).
#[inline]
pub(crate) fn override_colour(mut base: VideoColour, track: &Colour) -> VideoColour {
    if let Some(m) = track.matrix.filter(|&v| v != 2) {
        base.matrix = Some(m as i32);
    }
    if let Some(p) = track.primaries.filter(|&v| v != 2) {
        base.primaries = Some(p as i32);
    }
    if let Some(t) = track.transfer.filter(|&v| v != 2) {
        base.transfer = Some(t as i32);
    }
    if track.full_range {
        base.full_range = true;
    }
    base
}
