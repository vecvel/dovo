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

#[derive(Clone, Debug)]
pub enum PicturePlanes {
    U8 {
        y: Vec<u8>,
        cb: Vec<u8>,
        cr: Vec<u8>,
        y_stride: usize,
        c_stride: usize,
    },
    U16 {
        y: Vec<u16>,
        cb: Vec<u16>,
        cr: Vec<u16>,
        y_stride: usize,
        c_stride: usize,
    },
}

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
pub fn open(track: &crate::media::Track) -> Option<Box<dyn VideoDecoder>> {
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
        "V_MS/VFW/FOURCC" => vc1::open(track)
            .or_else(|| wmv::open(track))
            .or_else(|| theora::open(track))
            .or_else(|| cineform::open(track))
            .or_else(|| classic::open(track))
            .or_else(|| mpeg4::Mpeg4Decoder::open(track)),
        _ => classic::open(track).or_else(|| cineform::open(track)),
    }
}
