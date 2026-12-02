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

#[cfg(test)]
mod tests {
    use super::open_wave_format;

    /// A channel mask with a bit past the defined speaker positions (bit 24 here, 3 bits for 3
    /// channels) used to label only two of the three channels; it now falls back to the default
    /// layout (fuzz regression).
    #[test]
    fn mask_bits_past_the_speaker_table_fall_back_to_the_default_layout() {
        let wave_format: [u8; 36] = [
            0x63, 0x01, 0x02, 0x00, 0x80, 0xbb, 0x00, 0x00, 0x80, 0x32, 0x02, 0x00, 0x00, 0x30, 0x18, 0x00,
            0x12, 0x00, 0x18, 0x00, 0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ];
        let decoder = open_wave_format(&wave_format).expect("lossless decoder");
        assert_eq!(decoder.channels(), 3);
        assert_eq!(decoder.speakers().len(), 3);
    }
}
