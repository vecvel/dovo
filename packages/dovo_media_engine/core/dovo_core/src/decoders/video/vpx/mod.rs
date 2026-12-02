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
    match track.codec_id.as_str() {
        "V_VP8" => Vp8Decoder::new(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>),
        "V_VP9" => Vp9Decoder::new(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>),
        _ => None,
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use bool_decoder::{BitReader, BoolDecoder};

    #[test]
    fn open_dispatches_codec_id() {
        let mut t = Track { codec_id: "V_VP8".to_string(), ..Default::default() };
        assert!(open(&t).is_some());
        t.codec_id = "V_VP9".to_string();
        assert!(open(&t).is_some());
        t.codec_id = "V_H264".to_string();
        assert!(open(&t).is_none());
    }

    #[test]
    fn bit_reader_and_bool_decoder_basics() {
        let mut br = BitReader::new(&[0b1011_0100, 0xA5]);
        assert_eq!(br.f(2), 2);
        assert!(br.flag());
        assert_eq!(br.s(2), -2);
        br.byte_align();
        assert_eq!(br.byte_position(), 1);
        assert_eq!(br.f(8), 0xA5);
        assert!(!br.overrun());
        let _ = br.f(1);
        assert!(br.overrun());

        assert!(BoolDecoder::vp9(&[]).is_none());
        assert!(BoolDecoder::vp9(&[0x80]).is_none());
        assert!(BoolDecoder::vp9(&[0x00, 0x00]).is_some());
    }

    #[test]
    fn superframe_splitting() {
        let plain = [1u8, 2, 3, 4];
        assert_eq!(Vp9Decoder::superframe_frames(&plain), vec![(0, 4)]);
        assert!(Vp9Decoder::superframe_frames(&[]).is_empty());
        // 2 frames, 1-byte lengths (0xC1 = 0b11_00_0001: marker 0xC0, size_bytes=1, frames=2)
        let pkt = [0xAA, 0xBB, 0xCC, 0xC1, 1, 2, 0xC1];
        assert_eq!(Vp9Decoder::superframe_frames(&pkt), vec![(0, 1), (1, 2)]);
    }

    #[test]
    fn colour_override_respects_unspecified() {
        let base = VideoColour {
            primaries: Some(1),
            transfer: Some(1),
            matrix: Some(1),
            full_range: false,
        };
        let track = Colour {
            matrix: Some(2),
            primaries: Some(9),
            transfer: None,
            full_range: true,
            ..Colour::default()
        };
        let merged = override_colour(base, &track);
        assert_eq!(merged.matrix, Some(1));
        assert_eq!(merged.primaries, Some(9));
        assert_eq!(merged.transfer, Some(1));
        assert!(merged.full_range);
    }

    #[test]
    fn damaged_packets_return_empty() {
        let mut t = Track { codec_id: "V_VP8".to_string(), ..Default::default() };
        let mut vp8 = open(&t).unwrap();
        assert!(vp8.decode(&[], 0, None, true).is_empty());
        assert!(vp8.decode(&[0u8; 16], 0, None, true).is_empty());

        t.codec_id = "V_VP9".to_string();
        let mut vp9 = open(&t).unwrap();
        assert!(vp9.decode(&[], 0, None, true).is_empty());
        assert!(vp9.decode(&[0u8; 16], 0, None, true).is_empty());
    }
}
