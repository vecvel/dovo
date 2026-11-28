//! WMA family software decoders (`A_MS/ACM` `WAVEFORMATEX`).

pub mod format;
pub mod lossless;
pub mod pro;
#[allow(clippy::excessive_precision)]
pub mod tables;
pub mod v12;
pub mod voice;

use self::format::{WmaCodec, WmaFormat};
use self::lossless::WmaLosslessDecoder;
use self::pro::WmaProDecoder;
use self::v12::WmaDecoder;
use self::voice::WmaVoiceDecoder;
use crate::decoders::audio::AudioDecoder;

pub fn open_wave_format(codec_private: &[u8]) -> Option<Box<dyn AudioDecoder>> {
    let f = WmaFormat::parse_wave_format(codec_private)?;
    match f.codec {
        WmaCodec::V1 | WmaCodec::V2 => WmaDecoder::new(&f).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        WmaCodec::Pro => WmaProDecoder::new(&f, false).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        WmaCodec::Lossless => {
            WmaLosslessDecoder::new(&f).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        WmaCodec::Voice => WmaVoiceDecoder::new(&f).map(|d| Box::new(d) as Box<dyn AudioDecoder>),
    }
}
