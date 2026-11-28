//! The container readers, and the one entry point that opens the right one.

pub mod flv;
pub mod matroska;
pub mod ogg;
pub mod real_media;

use crate::io::Source;
use crate::media::{Container, Reader};

/// The reader of `container` over `source`, or None when the bytes are not that container (or
/// that container is still read by the platform layer). `ext` (lower case) breaks ties.
pub fn open(source: Source, container: Container, ext: &str) -> Option<Box<dyn Reader>> {
    let _ = ext;
    match container {
        Container::Matroska => matroska::MatroskaReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Flv => flv::FlvReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::Ogg => ogg::OggReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        Container::RealMedia => real_media::RealMediaReader::open(source).map(|r| Box::new(r) as Box<dyn Reader>),
        _ => None,
    }
}
