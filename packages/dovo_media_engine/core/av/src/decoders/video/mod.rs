//! Portable software video decoders outputting top-down planar YCbCr or RGB pictures.

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
#[repr(u8)]
pub enum FieldOrder {
    #[default]
    Progressive = 0,
    TopFirst = 1,
    BottomFirst = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
#[repr(u8)]
pub enum ChromaSiting {
    #[default]
    Left = 0,
    Center = 1,
    TopLeft = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct VideoColour {
    pub primaries: Option<i32>,
    pub transfer: Option<i32>,
    pub matrix: Option<i32>,
    pub full_range: bool,
}

/// The decoders' plane storage lives with the shared picture types.
pub use dovo_base::pixels::PicturePlanes;
use dovo_base::pixels::{Matrix, PictureRef, Range, YuvSpec};

#[derive(Clone, Debug)]
pub struct VideoPicture {
    pub planes: PicturePlanes,
    pub width: usize,
    pub height: usize,
    pub bit_depth: u8,
    pub chroma_shift_x: u8,
    pub chroma_shift_y: u8,
    pub is_rgb: bool,
    pub pts_ns: i64,
    pub duration_ns: Option<i64>,
    pub field_order: FieldOrder,
    pub repeat_first_field: bool,
    pub colour: VideoColour,
    pub chroma_siting: ChromaSiting,
    pub sar: Option<(u32, u32)>,
}

impl VideoPicture {
    /// The picture's samples as a shared Y'CbCr picture (its matrix from the colour metadata,
    /// BT.601 when unsignalled), or None for RGB pictures and planes that don't hold the size.
    pub fn picture(&self) -> Option<PictureRef<'_>> {
        if self.is_rgb {
            return None;
        }
        let matrix = match self.colour.matrix {
            Some(1) => Matrix::Bt709,
            Some(9) | Some(10) => Matrix::Bt2020,
            _ => Matrix::Bt601,
        };
        let range = if self.colour.full_range { Range::Full } else { Range::Limited };
        self.planes.view(self.width, self.height, self.chroma_shift_x, self.chroma_shift_y, self.bit_depth, YuvSpec { matrix, range })
    }
}

pub trait VideoDecoder: Send {
    fn width(&self) -> usize;
    fn height(&self) -> usize;
    fn decode(&mut self, packet: &[u8], pts_ns: i64, dts_ns: Option<i64>, keyframe: bool) -> Vec<VideoPicture>;
    fn flush(&mut self) -> Vec<VideoPicture> {
        Vec::new()
    }
    fn reset(&mut self);
}

pub mod cineform;
pub mod classic;
#[cfg(test)]
pub(crate) mod conformance;
pub mod indeo45;
pub mod intrax8;
pub mod mjpeg;
pub mod mpeg2;
pub mod mpeg4;
pub mod msb;
pub mod real;
pub mod svq3;
pub mod theora;
pub mod vc1;
pub mod vpx;
pub mod wmv;

/// Opens a Rust software video decoder for `track`, or `None` when handled elsewhere.
pub fn open(track: &crate::types::Track) -> Option<Box<dyn VideoDecoder>> {
    if track.unsupported_encoding {
        return None;
    }
    match track.codec_id.as_str() {
        "V_MPEG2" | "V_MPEG1" => mpeg2::open(track),
        "V_THEORA" | "V_QUICKTIME/VP31" => theora::open(track),
        "V_VP8" | "V_VP9" => vpx::open(track),
        "V_MPEG4/ISO/ASP" | "V_MPEG4/ISO/SP" | "V_MPEG4/ISO/AP" | "V_H263" | "V_FLV1" => {
            mpeg4::Mpeg4Decoder::open(track)
        }
        "V_MJPEG" => Some(Box::new(mjpeg::MjpegDecoder::new(track))),
        "V_VC1" => vc1::open(track),
        "V_REAL/RV10" | "V_REAL/RV20" | "V_REAL/RVTR" | "V_REAL/RV30" | "V_REAL/RV40" => {
            real::open(track)
        }
        "V_CINEFORM" | "V_CFHD" | "V_QUICKTIME/CFHD" => cineform::open(track),
        "V_MS/VFW/FOURCC" => {
            if !vfw_sides_sane(track) {
                return None;
            }
            vc1::open(track)
                .or_else(|| wmv::open(track))
                .or_else(|| theora::open(track))
                .or_else(|| cineform::open(track))
                .or_else(|| classic::open(track))
                .or_else(|| mpeg4::Mpeg4Decoder::open(track))
                .or_else(|| vfw_mjpeg(track))
        }
        _ => classic::open(track).or_else(|| cineform::open(track)),
    }
}

/// Whether a VFW track has its BITMAPINFOHEADER and picture sides a decoder may allocate for (a
/// damaged header can ask for gigabytes).
fn vfw_sides_sane(track: &crate::types::Track) -> bool {
    const MAX_SIDE: i64 = 16384;
    let Some(header) = track.codec_private.as_deref().filter(|h| h.len() >= 40) else { return false };
    let width = dovo_base::io::u32_le(header, 4) as i32 as i64;
    let height = dovo_base::io::u32_le(header, 8) as i32 as i64;
    [width, height, track.width, track.height].iter().all(|side| side.abs() <= MAX_SIDE)
}

/// Motion JPEG in a VFW track: its FourCC, or its first frame when the FourCC is unknown.
fn vfw_mjpeg(track: &crate::types::Track) -> Option<Box<dyn VideoDecoder>> {
    let header = track.codec_private.as_deref()?;
    let mut video = crate::codec::riff::riff_video(header)?;
    if video.needs_sniff() && header.len() > 40 {
        video = video.redetected(&header[40..]);
    }
    if video.track.codec_id != "V_MJPEG" {
        return None;
    }
    let mut t = video.track;
    t.default_duration_ns = track.default_duration_ns;
    t.field_order = track.field_order;
    if t.width == 0 {
        t.width = track.width;
    }
    if t.height == 0 {
        t.height = track.height;
    }
    Some(Box::new(mjpeg::MjpegDecoder::new(&t)))
}

#[cfg(test)]
mod tests {
    use crate::codec::riff::{VFW_CODEC_ID, vfw_header};
    use crate::types::{Track, TrackKind};

    fn vfw_track(four_cc: &[u8; 4], width: i64, height: i64) -> Track {
        Track {
            kind: TrackKind::Video,
            codec_id: VFW_CODEC_ID.to_string(),
            codec_private: Some(vfw_header(four_cc, width, height, &[])),
            width,
            height,
            ..Default::default()
        }
    }

    #[test]
    fn vfw_motion_jpeg_opens() {
        let decoder = super::open(&vfw_track(b"MJPG", 320, 240)).expect("decoder");
        assert_eq!((decoder.width(), decoder.height()), (320, 240));
    }

    #[test]
    fn vfw_headers_asking_for_huge_pictures_open_nothing() {
        assert!(super::open(&vfw_track(b"MJPG", 40000, 240)).is_none());
        assert!(super::open(&vfw_track(b"WMV3", 320, -40000)).is_none());
        let mut bare = vfw_track(b"MJPG", 320, 240);
        bare.codec_private = None;
        assert!(super::open(&bare).is_none());
    }
}
