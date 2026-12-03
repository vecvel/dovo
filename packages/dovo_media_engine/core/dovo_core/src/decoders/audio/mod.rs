//! Portable software audio decoders outputting interleaved `f32` PCM with CoreAudio-compatible
//! speaker labels.

pub mod amr;
pub mod ape;
pub mod bink;
pub mod bits;
pub mod dsd;
pub mod dts;
#[cfg(test)]
mod float_exact;
pub mod mdct;
pub mod mpeg;
pub mod musepack;
pub mod opus;
pub mod pcm;
pub mod real;
#[cfg(test)]
mod reftest;
pub mod smacker;
pub mod speakers;
pub mod truehd;
pub mod tta;
pub mod vorbis;
pub mod wavpack;
pub mod wma;

use crate::media::Track;

/// How strongly a stream's dynamic range metadata compresses the output (the stream's low,
/// medium and high compression profiles).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DynamicRange {
    Low = 0,
    Medium = 1,
    High = 2,
}

/// Common interface implemented by all Rust software audio decoders.
pub trait AudioDecoder: Send {
    fn sample_rate(&self) -> f64;
    fn channels(&self) -> usize;
    /// Speaker positions (`speakers::*`, matching Apple `NativeSpeaker.rawValue`) of the interleaved output.
    fn speakers(&self) -> &[u32];
    fn frames_per_packet(&self) -> usize {
        0
    }
    fn pre_roll_ns(&self) -> i64 {
        0
    }
    /// The time of the output the last `decode` returned (`frames` per channel), given that
    /// packet's time: differs where packets are laced or frames are buffered across packets.
    fn output_pts_ns(&mut self, input_pts_ns: i64, _frames: usize) -> i64 {
        input_pts_ns
    }
    /// Decodes one compressed packet, returning interleaved `f32` samples (`frames * channels`).
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]>;
    /// Flushes any trailing buffered frames at stream end.
    fn drain(&mut self) -> Option<&[f32]> {
        None
    }
    /// Bits per sample of `decode_i32`'s output, for lossless codecs that compute integer PCM
    /// (their samples bit-exact at the interface); None for decoders with `f32` output only.
    fn integer_bits(&self) -> Option<u32> {
        None
    }
    /// Decodes one compressed packet to interleaved integer samples (`frames * channels`),
    /// right-justified to `integer_bits`. A stream is decoded through one of `decode` and
    /// `decode_i32`, not both.
    fn decode_i32(&mut self, _packet: &[u8]) -> Option<&[i32]> {
        None
    }
    /// `drain` for `decode_i32`.
    fn drain_i32(&mut self) -> Option<&[i32]> {
        None
    }
    /// Clears decoder state across a seek.
    fn reset(&mut self);
    /// The programme loudness the stream's metadata states (LKFS), once decoding has read it.
    fn stated_loudness_lkfs(&self) -> Option<f32> {
        None
    }
    /// Loudness normalisation to `target_lkfs` and dynamic range compression with `profile`,
    /// driven by the stream's loudness and dynamics metadata, for codecs that carry it; None turns
    /// each off (the default: the output is the stream as mastered).
    fn set_loudness(&mut self, _target_lkfs: Option<f32>, _profile: Option<DynamicRange>) {}
}

/// Opens a Rust software audio decoder for `track`, or `None` when handled elsewhere (e.g. hardware AudioToolbox).
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.unsupported_encoding {
        return None;
    }
    match track.codec_id.as_str() {
        "A_PCM/INT/LIT" | "A_PCM/INT/BIG" | "A_PCM/FLOAT/IEEE" | "A_PCM/FLOAT/IEEE/BE" => {
            let big = track.codec_id.ends_with("/BIG") || track.codec_id.ends_with("/BE");
            let is_float = track.codec_id.starts_with("A_PCM/FLOAT");
            let bits = track.bit_depth.unwrap_or(16);
            pcm::LinearPcmDecoder::new(track.sample_rate, track.channels, bits, big, is_float)
                .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        "A_PCM/ALAW" | "A_PCM/MULAW" => {
            let a_law = track.codec_id == "A_PCM/ALAW";
            pcm::G711Decoder::new(track.sample_rate, track.channels, a_law)
                .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        "A_MPEG/L1" | "A_MPEG/L2" => {
            let ch = if track.channels > 0 { track.channels } else { 2 };
            mpeg::MpegAudioLayer12Decoder::new(track.sample_rate, ch)
                .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        id if id.starts_with("A_REAL/") => real::open(track),
        "A_VORBIS" => track
            .codec_private
            .as_deref()
            .and_then(vorbis::VorbisDecoder::from_codec_private)
            .map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_MS/ACM" => track.codec_private.as_deref().and_then(open_wave_format),
        "A_OPUS" => opus::OpusMultistreamDecoder::from_track(
            track.codec_private.as_deref(),
            track.channels.max(0) as usize,
        )
        .map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_TRUEHD" | "A_MLP" => {
            truehd::TrueHdDecoder::new(track.sample_rate, track.channels.max(0) as usize)
                .map(|d| Box::new(d) as Box<dyn AudioDecoder>)
        }
        "A_DTS" => dts::DtsDecoder::new(track.sample_rate, track.channels.max(0) as usize)
            .map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_DTS/UHD" => track
            .codec_private
            .as_deref()
            .and_then(dts::uhd::DtsUhdDecoder::from_config)
            .or_else(|| {
                dts::uhd::DtsUhdDecoder::new(track.sample_rate, track.channels.max(0) as usize)
            })
            .map(|d| Box::new(d) as Box<dyn AudioDecoder>),
        "A_AMR/NB" | "A_AMR/WB" | "A_QUICKTIME/samr" | "A_QUICKTIME/sawb" => amr::open(track),
        "A_APE" => ape::open(track),
        "A_TTA1" => tta::open(track),
        "A_WAVPACK4" => wavpack::open(track),
        "A_MPC" | "A_MPC8" => musepack::open(track),
        "A_DSD/LSBF" | "A_DSD/MSBF" | "A_DSD/MSBF/INTERLEAVED" | "A_DST" => dsd::open(track),
        "A_BINK" => bink::open(track),
        "A_SMACKER" => smacker::open(track),
        _ => None,
    }
}

/// An `A_MS/ACM` track's decoder, chosen by its WAVEFORMATEX's format tag.
fn open_wave_format(fmt: &[u8]) -> Option<Box<dyn AudioDecoder>> {
    if fmt.len() >= 2 && crate::io::u16_le(fmt, 0) as u32 == crate::codec::riff::WAVE_FORMAT_ATRAC3 {
        return real::atrac3::Atrac3Decoder::from_wave_format(fmt).map(|d| Box::new(d) as Box<dyn AudioDecoder>);
    }
    wma::open_wave_format(fmt)
}
