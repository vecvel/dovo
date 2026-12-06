//! The container readers, and the one entry point that opens the right one.

pub mod asf;
pub mod avi;
pub mod bink;
pub mod disc;
pub mod dv;
pub mod elementary;
pub mod flv;
pub mod matroska;
pub mod mp4;
pub mod mpeg_ps;
pub mod mpeg_ts;
pub mod musepack;
pub mod mxf;
pub mod ogg;
pub mod real_media;
pub mod smacker;
pub mod wavpack;
pub mod wtv;

use dovo_base::io::Source;
use crate::types::{Container, Reader};

/// The reader of `container` over `source`, or None when the bytes are not that container (or
/// that container is still read by the platform layer). `ext` (lower case) breaks ties.
pub fn open(source: Source, container: Container, ext: &str) -> Option<Box<dyn Reader>> {
    match container {
        Container::Matroska => matroska::MatroskaReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Mp4 => mp4::Mp4Reader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::MpegTs => mpeg_ts::MpegTsReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::MpegPs => mpeg_ps::MpegPsReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Avi => avi::AviReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Flv => flv::FlvReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Ogg => ogg::OggReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Asf => asf::AsfReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Mxf => mxf::MxfReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Wtv => wtv::WtvReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::RealMedia => real_media::RealMediaReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Elementary | Container::AudioFile => elementary::open(source, ext),
    }
}
