//! Shared VP8 / VP9 entropy, picture, and concurrency helpers plus the `vp8` and `vp9` decoders.

pub mod bool_decoder;
pub mod picture;
pub mod vp8;
pub mod vp9;

pub use vp8::Vp8Decoder;
pub use vp9::Vp9Decoder;

use crate::decoders::video::{VideoDecoder, VideoColour};
use crate::types::{Colour, Track};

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

    fn track(codec_id: &str) -> Track {
        Track { codec_id: codec_id.to_string(), ..Track::default() }
    }

    #[test]
    fn open_dispatches_codec_id() {
        assert!(open(&track("V_VP8")).is_some());
        assert!(open(&track("V_VP9")).is_some());
        assert!(open(&track("V_H264")).is_none());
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
    fn bool_decoder_runs_out_where_its_window_passes_the_data() {
        // Zeros decode as 0 bools at probability 128: the first read shifts by 0 bits, the others
        // by 1, so read k (from 2) starts k - 2 bits in. The window of 8 bits passes 16 bits of
        // data at the read that starts 9 bits in, the eleventh.
        let mut r = BoolDecoder::new(&[0, 0]);
        for _ in 0..10 {
            assert!(!r.read(128));
        }
        assert!(!r.ran_out());
        r.read(128);
        assert!(r.ran_out());
        assert!(BoolDecoder::new(&[]).ran_out());
        assert!(!BoolDecoder::new(&[0]).ran_out());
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
        let mut vp8 = open(&track("V_VP8")).unwrap();
        assert!(vp8.decode(&[], 0, None, true).is_empty());
        assert!(vp8.decode(&[0u8; 16], 0, None, true).is_empty());

        let mut vp9 = open(&track("V_VP9")).unwrap();
        assert!(vp9.decode(&[], 0, None, true).is_empty());
        assert!(vp9.decode(&[0u8; 16], 0, None, true).is_empty());
    }

    /// A VP8 key frame header: tag (key frame, version 0, shown, first partition size), start
    /// code, then the 14-bit sizes.
    fn vp8_key_frame(width: u16, height: u16, first_part: usize) -> Vec<u8> {
        let tag = (1 << 4) | (first_part << 5);
        let mut f = vec![tag as u8, (tag >> 8) as u8, (tag >> 16) as u8, 0x9D, 0x01, 0x2A];
        f.extend_from_slice(&width.to_le_bytes());
        f.extend_from_slice(&height.to_le_bytes());
        f.resize(10 + first_part + 16, 0);
        f
    }

    #[test]
    fn vp8_sizes_past_the_picture_budget_are_refused() {
        let mut vp8 = open(&track("V_VP8")).unwrap();
        assert!(vp8.decode(&vp8_key_frame(16383, 16383, 64), 0, None, true).is_empty());
        assert!(vp8.decode(&vp8_key_frame(8193, 8192, 64), 0, None, true).is_empty());
        // A small picture with a short first partition decodes (the partition reads as zeros).
        assert_eq!(vp8.decode(&vp8_key_frame(64, 48, 2), 0, None, true).len(), 1);
    }

    #[test]
    fn vp8_waits_for_a_key_frame_after_a_damaged_frame() {
        let mut vp8 = open(&track("V_VP8")).unwrap();
        assert_eq!(vp8.decode(&vp8_key_frame(64, 48, 2), 0, None, true).len(), 1);
        // An inter frame whose first partition is cut short fails...
        let mut inter = vp8_key_frame(64, 48, 40);
        inter[0] |= 1;
        assert!(vp8.decode(&inter[..8], 1, None, false).is_empty());
        // ...and the intact inter frames after it wait for the next key frame.
        assert!(vp8.decode(&inter, 2, None, false).is_empty());
        assert_eq!(vp8.decode(&vp8_key_frame(64, 48, 2), 3, None, true).len(), 1);
        assert_eq!(vp8.decode(&inter, 4, None, false).len(), 1);
    }
}
