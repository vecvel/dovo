//! MPEG-4 Part 2, H.263, H.263+, I263, and Flash H.263 video decoder.

pub mod bits;
pub mod decoder;
pub mod dsp;
pub mod h263;
pub mod headers;
pub mod tables;

use dovo_base::io;
use crate::codec::riff;
use crate::decoders::video::mpeg4::decoder::{Mpeg4Core, Syntax};
use crate::decoders::video::{VideoDecoder, VideoPicture};
use crate::types::Track;

const VFW_CODEC_ID: &str = "V_MS/VFW/FOURCC";
const VFW_MAX_SIDE: i64 = 16384;

/// A parsed `BITMAPINFOHEADER` (40 bytes, little endian) and the codec data after it.
#[derive(Debug)]
struct VfwBitmapHeader<'a> {
    width: i64,
    height: i64,
    four_cc: String,
    _extra_data: &'a [u8],
}

impl<'a> VfwBitmapHeader<'a> {
    fn parse(data: &'a [u8]) -> Option<Self> {
        if data.len() < 40 {
            return None;
        }
        let declared = io::u32_le(data, 0) as usize;
        let header_size = if (declared == 108 || declared == 124) && declared <= data.len() {
            declared
        } else {
            40
        };
        let width = io::u32_le(data, 4) as i32 as i64;
        let height = io::u32_le(data, 8) as i32 as i64;
        let compression = io::u32_le(data, 16);
        Some(Self {
            width,
            height,
            four_cc: four_cc_string(compression),
            _extra_data: &data[header_size..],
        })
    }
}

fn four_cc_string(code: u32) -> String {
    let mut s = String::with_capacity(4);
    for shift in [0u32, 8, 16, 24] {
        let byte = ((code >> shift) & 0xFF) as u8;
        if (0x20..0x7F).contains(&byte) {
            s.push((byte as char).to_ascii_uppercase());
        } else {
            s.push('?');
        }
    }
    s
}

pub struct Mpeg4Decoder {
    core: Mpeg4Core,
}

impl Mpeg4Decoder {
    pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
        if track.unsupported_encoding {
            return None;
        }
        let core = match track.codec_id.as_str() {
            "V_MPEG4/ISO/ASP" | "V_MPEG4/ISO/SP" | "V_MPEG4/ISO/AP" => Mpeg4Core::new(
                Syntax::Mpeg4,
                track.codec_private.as_deref(),
                track.default_duration_ns,
                track.four_cc.as_deref(),
                None,
                &track.colour,
            ),
            "V_H263" => {
                let size = (track.width > 0 && track.height > 0)
                    .then_some((track.width as usize, track.height as usize));
                Mpeg4Core::new(
                    Syntax::H263,
                    None,
                    track.default_duration_ns,
                    track.four_cc.as_deref(),
                    size,
                    &track.colour,
                )
            }
            "V_FLV1" => Mpeg4Core::new(
                Syntax::Flash,
                None,
                track.default_duration_ns,
                None,
                None,
                &track.colour,
            ),
            VFW_CODEC_ID => {
                let data = track.codec_private.as_deref()?;
                let header = VfwBitmapHeader::parse(data)?;
                if header.width.abs() > VFW_MAX_SIDE
                    || header.height.abs() > VFW_MAX_SIDE
                    || track.width.abs() > VFW_MAX_SIDE
                    || track.height.abs() > VFW_MAX_SIDE
                {
                    return None;
                }
                let size = (
                    header.width.unsigned_abs() as usize,
                    header.height.unsigned_abs() as usize,
                );
                match header.four_cc.as_str() {
                    "I263" => Mpeg4Core::new(
                        Syntax::I263,
                        None,
                        track.default_duration_ns,
                        Some("I263"),
                        Some(size),
                        &track.colour,
                    ),
                    "H263" | "X263" | "T263" | "L263" | "M263" | "U263" | "S263" | "VX1K" => {
                        Mpeg4Core::new(
                            Syntax::H263,
                            None,
                            track.default_duration_ns,
                            Some(&header.four_cc),
                            Some(size),
                            &track.colour,
                        )
                    }
                    _ => {
                        let mut video = riff::riff_video(data)?;
                        if video.needs_sniff() && data.len() > 40 {
                            video = video.redetected(&data[40..]);
                        }
                        match video.track.codec_id.as_str() {
                            "V_MPEG4/ISO/ASP" => Mpeg4Core::new(
                                Syntax::Mpeg4,
                                video.track.codec_private.as_deref(),
                                track.default_duration_ns,
                                video.track.four_cc.as_deref(),
                                None,
                                &track.colour,
                            ),
                            id if id == "V_H263" || id.ends_with("/H263") => {
                                let w = if video.track.width > 0 {
                                    video.track.width
                                } else {
                                    track.width
                                };
                                let h = if video.track.height > 0 {
                                    video.track.height
                                } else {
                                    track.height
                                };
                                let s = (w > 0 && h > 0).then_some((w as usize, h as usize));
                                Mpeg4Core::new(
                                    Syntax::H263,
                                    None,
                                    track.default_duration_ns,
                                    video.track.four_cc.as_deref(),
                                    s,
                                    &track.colour,
                                )
                            }
                            _ => return None,
                        }
                    }
                }
            }
            _ => return None,
        };
        Some(Box::new(Self { core }))
    }
}

impl VideoDecoder for Mpeg4Decoder {
    fn width(&self) -> usize {
        self.core.width
    }

    fn height(&self) -> usize {
        self.core.height
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _dts_ns: Option<i64>,
        _keyframe: bool,
    ) -> Vec<VideoPicture> {
        self.core.decode(packet, pts_ns)
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        self.core.flush()
    }

    fn reset(&mut self) {
        self.core.reset();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::PicturePlanes;
    use crate::types::TrackKind;

    #[test]
    fn opens_vfw_i263_and_mpeg4_fourccs() {
        let i263_hdr = riff::vfw_header(b"I263", 352, 288, &[]);
        let track = Track {
            kind: TrackKind::Video,
            codec_id: VFW_CODEC_ID.to_string(),
            codec_private: Some(i263_hdr),
            width: 352,
            height: 288,
            ..Default::default()
        };
        let dec = Mpeg4Decoder::open(&track).expect("I263 track should open");
        assert_eq!(dec.width(), 352);
        assert_eq!(dec.height(), 288);

        // VFW MP4S with a minimal VOL extra data (320x240).
        let vol_bytes: &[u8] = &[
            0x00, 0x00, 0x01, 0x00, // visual_object_sequence_start / video_object_start
            0x00, 0x00, 0x01, 0x20, // VOL start code
            0x00, 0x84, 0x40, 0xFA, 0x28, 0x50, 0x20, 0xF0, 0xA3, 0x1F,
        ];
        let mp4s_hdr = riff::vfw_header(b"MP4S", 320, 240, vol_bytes);
        let mp4s_track = Track {
            kind: TrackKind::Video,
            codec_id: VFW_CODEC_ID.to_string(),
            codec_private: Some(mp4s_hdr),
            width: 320,
            height: 240,
            ..Default::default()
        };
        let mp4s_dec = Mpeg4Decoder::open(&mp4s_track);
        assert!(mp4s_dec.is_some());
    }

    #[test]
    fn opens_and_decodes_flash_h263_intra_frame() {
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_FLV1".to_string(),
            default_duration_ns: Some(33_333_333),
            ..Default::default()
        };
        let mut dec = Mpeg4Decoder::open(&track).expect("FLV1 should open");
        // Construct a minimal 16x16 Flash H.263 (version 0) intra frame with 1 MB (all 0 residual, DC=128).
        // Header: 17-bit start code (1), 5-bit version (0), 8-bit TR (0), 3-bit fmt (0 -> 8-bit w,h),
        // 8-bit w (16), 8-bit h (16), 2-bit type (0=I), 1-bit deblocking (0), 5-bit quant (8),
        // 1-bit extra (0) = 63 bits.
        // MB (I-frame): mcbpc_intra("1"=0, cbp=0), cbpy("0011"=0), 6 blocks * 8-bit DC (128).
        let mut bits: Vec<u8> = Vec::new();
        let mut acc: u64 = 0;
        let mut nbits: u32 = 0;
        let mut push = |val: u32, len: u32| {
            acc = (acc << len) | (val as u64 & ((1u64 << len) - 1));
            nbits += len;
            while nbits >= 8 {
                nbits -= 8;
                bits.push(((acc >> nbits) & 0xFF) as u8);
            }
        };
        push(1, 17);
        push(0, 5);
        push(0, 8);
        push(0, 3);
        push(16, 8);
        push(16, 8);
        push(0, 2);
        push(0, 1);
        push(8, 5);
        push(0, 1);
        push(1, 1); // mcbpc_intra = 0
        push(0b0011, 4); // cbpy = 0
        for _ in 0..6 {
            push(128, 8);
        }
        if nbits > 0 {
            bits.push(((acc << (8 - nbits)) & 0xFF) as u8);
        }
        let pics = dec.decode(&bits, 1000, None, true);
        assert_eq!(pics.len(), 1);
        assert_eq!(pics[0].width, 16);
        assert_eq!(pics[0].height, 16);
        assert_eq!(pics[0].pts_ns, 1000);
        assert_eq!(pics[0].duration_ns, Some(33_333_333));
        if let PicturePlanes::U8 {
            y,
            cb,
            cr,
            y_stride,
            c_stride,
        } = &pics[0].planes
        {
            assert_eq!(*y_stride, 16);
            assert_eq!(*c_stride, 8);
            assert_eq!(y.len(), 256);
            assert_eq!(cb.len(), 64);
            assert_eq!(cr.len(), 64);
        } else {
            panic!("expected U8 planes");
        }
    }
}
