//! The Windows media format structures AVI, ASF and WTV share: BITMAPINFOHEADER for video
//! and WAVEFORMATEX / WAVEFORMATEXTENSIBLE for audio, turned into the engine's tracks, plus how
//! such a track's video frames are stored (Annex B or length-prefixed H.264 / HEVC, or opaque).

use std::ops::Range;

use crate::codec::audio_frames::FrameKind;
use crate::codec::m4v;
use crate::codec::nal::{self, NalCodec, ParameterSets, SequenceInfo};
use crate::codec::sniff::{self, Sniffed};
use crate::io;
use crate::media::{Track, TrackKind};

pub const VFW_CODEC_ID: &str = "V_MS/VFW/FOURCC";

/// A 40-byte `BITMAPINFOHEADER` with `extra` appended, for raw VFW tracks (`RCV`, ...).
pub fn vfw_header(four_cc: &[u8; 4], width: i64, height: i64, extra: &[u8]) -> Vec<u8> {
    let total = 40 + extra.len();
    let mut b = vec![0u8; total];
    let put32 = |buf: &mut [u8], at: usize, v: u32| {
        buf[at..at + 4].copy_from_slice(&v.to_le_bytes());
    };
    put32(&mut b, 0, total as u32);
    put32(&mut b, 4, width as u32);
    put32(&mut b, 8, height as u32);
    b[12] = 1;
    b[14] = 24;
    b[16..20].copy_from_slice(four_cc);
    b[40..].copy_from_slice(extra);
    b
}

/// How a video track's frames are stored.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NalFraming {
    AnnexB(NalCodec),
    LengthPrefixed(NalCodec, usize),
    Opaque,
}

impl NalFraming {
    pub fn codec(self) -> Option<NalCodec> {
        match self {
            NalFraming::AnnexB(c) | NalFraming::LengthPrefixed(c, _) => Some(c),
            NalFraming::Opaque => None,
        }
    }

    /// The NAL length size of the frames handed out (Annex B is rewritten with 4-byte lengths).
    pub fn length_size(self) -> usize {
        match self {
            NalFraming::LengthPrefixed(_, size) => size,
            _ => 4,
        }
    }

    /// The codec and NAL units of a frame (None for opaque codecs).
    pub fn units(self, bytes: &[u8]) -> Option<(NalCodec, Vec<Range<usize>>)> {
        match self {
            NalFraming::AnnexB(codec) => Some((codec, nal::annexb_units(bytes))),
            NalFraming::LengthPrefixed(codec, size) => Some((codec, nal::length_prefixed_units(bytes, size))),
            NalFraming::Opaque => None,
        }
    }

    /// `data` as the decoder takes it (Annex B rewritten to length prefixes) and whether it is a
    /// keyframe (`opaque_keyframe` for codecs whose bitstream isn't read).
    pub fn frame(self, data: Vec<u8>, opaque_keyframe: bool) -> (Vec<u8>, bool) {
        match self {
            NalFraming::AnnexB(codec) => {
                let units = nal::annexb_units(&data);
                let kf = nal::is_keyframe(&data, &units, codec);
                (nal::length_prefixed(&data, &units, codec), kf)
            }
            NalFraming::LengthPrefixed(codec, size) => {
                let units = nal::length_prefixed_units(&data, size);
                let kf = nal::is_keyframe(&data, &units, codec);
                (data, kf)
            }
            NalFraming::Opaque => (data, opaque_keyframe),
        }
    }

    /// Whether a frame's first bytes show a keyframe (None for opaque codecs).
    pub fn is_keyframe(self, head: &[u8]) -> Option<bool> {
        self.units(head).map(|(codec, units)| nal::is_keyframe(head, &units, codec))
    }
}

/// A video track read from a BITMAPINFOHEADER.
#[derive(Clone, Debug)]
pub struct RiffVideo {
    pub track: Track,
    pub framing: NalFraming,
    /// Annex B streams: the parameter sets gathered so far (the header's extra data, then frames).
    pub params: Option<ParameterSets>,
    /// The codec has been read from the first frame.
    pub sniffed: bool,
}

impl RiffVideo {
    /// Fills the track's configuration from the parameter sets once they are complete.
    pub fn finish(&mut self) {
        if !matches!(self.framing, NalFraming::AnnexB(_)) {
            return;
        }
        let Some(params) = &self.params else { return };
        let Some(record) = params.record() else { return };
        self.track.codec_private = Some(record);
        if let Some(info) = params.info() {
            info.apply(&mut self.track);
        }
    }

    /// Whether the track's codec should come from its first frame: a tag the reader doesn't know,
    /// or MPEG-4 Part 2 without its configuration.
    pub fn needs_sniff(&self) -> bool {
        if !matches!(self.framing, NalFraming::Opaque) || self.sniffed {
            return false;
        }
        if self.track.codec_id == VFW_CODEC_ID {
            return false;
        }
        self.track.codec_id.starts_with("V_MS/VFW/") || (self.track.codec_id == "V_MPEG4/ISO/ASP" && self.track.codec_private.is_none())
    }

    /// The track as `frame` shows it (unchanged but marked when the frame tells nothing).
    pub fn redetected(&self, frame: &[u8]) -> RiffVideo {
        let mut t = self.track.clone();
        let mut result = match sniff::detect(frame) {
            Some(Sniffed::H264) => {
                let codec = NalCodec::H264;
                t.codec_id = codec.codec_id().to_string();
                t.codec_private = None;
                let mut params = ParameterSets::new(codec);
                params.collect(frame, &nal::annexb_units(frame));
                RiffVideo { track: t, framing: NalFraming::AnnexB(codec), params: Some(params), sniffed: true }
            }
            Some(Sniffed::Hevc) => {
                let codec = NalCodec::Hevc;
                t.codec_id = codec.codec_id().to_string();
                t.codec_private = None;
                let mut params = ParameterSets::new(codec);
                params.collect(frame, &nal::annexb_units(frame));
                RiffVideo { track: t, framing: NalFraming::AnnexB(codec), params: Some(params), sniffed: true }
            }
            Some(Sniffed::Mpeg4 { config }) => {
                t.codec_id = "V_MPEG4/ISO/ASP".to_string();
                if let Some(config) = config
                    && let Some(vol) = m4v::Vol::first_in(&config) {
                        t.codec_private = Some(config);
                        if vol.width > 0 && vol.height > 0 {
                            t.width = vol.width;
                            t.height = vol.height;
                        }
                        if vol.par_width != vol.par_height {
                            t.display_width = Some(t.width * vol.par_width / vol.par_height.max(1));
                            t.display_height = Some(t.height);
                        }
                    }
                RiffVideo { track: t, framing: NalFraming::Opaque, params: None, sniffed: true }
            }
            Some(Sniffed::H263) => {
                t.codec_id = "V_H263".to_string();
                RiffVideo { track: t, framing: NalFraming::Opaque, params: None, sniffed: true }
            }
            Some(Sniffed::Jpeg) => {
                t.codec_id = "V_MJPEG".to_string();
                RiffVideo { track: t, framing: NalFraming::Opaque, params: None, sniffed: true }
            }
            Some(Sniffed::MpegVideo { mpeg2 }) => {
                t.codec_id = if mpeg2 { "V_MPEG2" } else { "V_MPEG1" }.to_string();
                RiffVideo { track: t, framing: NalFraming::Opaque, params: None, sniffed: true }
            }
            None => {
                let mut copy = self.clone();
                copy.sniffed = true;
                return copy;
            }
        };
        result.sniffed = true;
        result
    }
}

fn is_vfw_decoder_tag(tag: &str) -> bool {
    matches!(
        tag,
        "WMV3"
            | "WMVP"
            | "WVC1"
            | "WMVA"
            | "WVP2"
            | "VP31"
            | "I263"
            | "H263"
            | "X263"
            | "T263"
            | "L263"
            | "M263"
            | "U263"
            | "S263"
            | "VX1K"
            | "MPG4"
            | "MP41"
            | "MP42"
            | "DIV2"
            | "MP43"
            | "DIV3"
            | "MPG3"
            | "DIV4"
            | "DIV5"
            | "DIV6"
            | "DVX3"
            | "AP41"
            | "COL0"
            | "COL1"
            | "WMV1"
            | "WMV2"
            | "GXVE"
    )
}

/// The video track a BITMAPINFOHEADER (with its extra data) describes.
pub fn riff_video(d: &[u8]) -> Option<RiffVideo> {
    if d.len() < 40 {
        return None;
    }
    let mut t = Track {
        kind: TrackKind::Video,
        width: io::u32_le(d, 4) as i32 as i64,
        height: (io::u32_le(d, 8) as i32).unsigned_abs() as i64,
        ..Default::default()
    };
    let compression = io::u32_le(d, 16);
    let four_cc = io::four_cc(compression);
    let upper = four_cc.to_ascii_uppercase();
    t.four_cc = Some(upper.clone());
    let extra = &d[40..];
    let codec = match upper.as_str() {
        "H264" | "AVC1" | "V264" => Some(NalCodec::H264),
        "HEVC" | "HEV1" | "HVC1" | "H265" => Some(NalCodec::Hevc),
        tag if is_vfw_decoder_tag(tag)
            || crate::decoders::video::classic::handles_vfw_compression(compression) =>
        {
            t.codec_id = VFW_CODEC_ID.to_string();
            t.codec_private = Some(d.to_vec());
            None
        }
        _ => {
            t.codec_id = match upper.as_str() {
                "FMP4" | "MP4V" | "M4S2" | "MP4S" => "V_MPEG4/ISO/ASP".to_string(),
                "MPG2" | "MPEG" | "MPG1" => "V_MPEG2".to_string(),
                "MJPG" => "V_MJPEG".to_string(),
                "VP80" => "V_VP8".to_string(),
                "VP90" => "V_VP9".to_string(),
                _ => format!("V_MS/VFW/{four_cc}"),
            };
            if t.codec_id == "V_MPEG4/ISO/ASP" && extra.len() >= 4 && extra.starts_with(&[0, 0, 1]) {
                t.codec_private = Some(extra.to_vec());
            }
            None
        }
    };
    let Some(codec) = codec else {
        return Some(RiffVideo { track: t, framing: NalFraming::Opaque, params: None, sniffed: false });
    };
    t.codec_id = codec.codec_id().to_string();
    if extra.first() == Some(&1) && extra.len() > 6 {
        t.codec_private = Some(extra.to_vec());
        if let Some(info) = SequenceInfo::from_record(codec.codec_id(), Some(extra)) {
            info.apply(&mut t);
        }
        let len_size = nal::length_size(extra, codec);
        return Some(RiffVideo { track: t, framing: NalFraming::LengthPrefixed(codec, len_size), params: None, sniffed: false });
    }
    let mut params = ParameterSets::new(codec);
    params.collect(extra, &nal::annexb_units(extra));
    let mut video = RiffVideo { track: t, framing: NalFraming::AnnexB(codec), params: Some(params), sniffed: false };
    video.finish();
    Some(video)
}

/// WAVE format tag of ATRAC3.
pub const ATRAC3_TAG: u16 = 0x0270;

/// An ATRAC3 WAVEFORMATEX (format tag 0x0270) and its 14-byte extension: little-endian
/// words, the coding mode at 6 (non-zero: joint stereo, repeated at 8) and the frames per
/// block at 10. Each frame is 96, 152 or 192 bytes per channel and decodes to 1024 samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Atrac3Format {
    pub sample_rate: u32,
    pub channels: usize,
    pub joint_stereo: bool,
    pub frames_per_block: usize,
    /// Bytes of one frame (all channels).
    pub frame_bytes: usize,
}

impl Atrac3Format {
    pub const SAMPLES_PER_FRAME: usize = 1024;

    pub fn parse(d: &[u8]) -> Option<Atrac3Format> {
        if d.len() < 18 + 14 || io::u16_le(d, 0) != ATRAC3_TAG || io::u16_le(d, 16) < 14 {
            return None;
        }
        let channels = io::u16_le(d, 2) as usize;
        let sample_rate = io::u32_le(d, 4);
        let block_align = io::u16_le(d, 12) as usize;
        let mode = io::u16_le(d, 18 + 6);
        let frames_per_block = io::u16_le(d, 18 + 10) as usize;
        if !(1..=2).contains(&channels) || sample_rate == 0 || mode > 1 || frames_per_block == 0 {
            return None;
        }
        let joint_stereo = mode == 1;
        if joint_stereo && channels != 2 {
            return None;
        }
        let frame_bytes = block_align / frames_per_block;
        let unit = frame_bytes / channels;
        if frame_bytes * frames_per_block != block_align || unit * channels != frame_bytes || ![96, 152, 192].contains(&unit) {
            return None;
        }
        Some(Atrac3Format { sample_rate, channels, joint_stereo, frames_per_block, frame_bytes })
    }

    /// The WAVEFORMATEX that states this setup, for wrappings that describe it another way (OMA):
    /// [Self::parse] reads it back unchanged.
    pub fn format(&self) -> Vec<u8> {
        let block = (self.frame_bytes * self.frames_per_block) as u32;
        let samples = (self.frames_per_block * Self::SAMPLES_PER_FRAME) as u64;
        let mode = self.joint_stereo as u32;
        let mut d = Vec::with_capacity(18 + 14);
        for (value, bytes) in [
            (ATRAC3_TAG as u32, 2),
            (self.channels as u32, 2),
            (self.sample_rate, 4),
            ((block as u64 * self.sample_rate as u64 / samples) as u32, 4),
            (block, 2),
            (0, 2),
            (14, 2),
            // The extension: version 1, samples per frame, the coding mode twice, frames per block.
            (1, 2),
            (Self::SAMPLES_PER_FRAME as u32, 4),
            (mode, 2),
            (mode, 2),
            (self.frames_per_block as u32, 2),
            (0, 2),
        ] {
            d.extend_from_slice(&value.to_le_bytes()[..bytes]);
        }
        d
    }
}

/// Samples per channel in one `block_align` block, for codecs whose WAVEFORMATEX fixes it
/// (block-coded formats the bit depth says nothing about).
pub fn samples_per_block(d: &[u8]) -> Option<i64> {
    Atrac3Format::parse(d).map(|f| (f.frames_per_block * Atrac3Format::SAMPLES_PER_FRAME) as i64)
}

/// The audio track a WAVEFORMATEX describes, and the framing its byte stream needs (None when
/// each chunk or payload is one packet).
pub fn riff_audio(d: &[u8]) -> Option<(Track, Option<FrameKind>)> {
    if d.len() < 16 {
        return None;
    }
    let mut t = Track {
        kind: TrackKind::Audio,
        channels: io::u16_le(d, 2) as i64,
        sample_rate: io::u32_le(d, 4) as f64,
        ..Default::default()
    };
    let mut tag = io::u16_le(d, 0) as u32;
    let bits = io::u16_le(d, 14) as i64;
    t.bit_depth = if bits > 0 { Some(bits) } else { None };
    let mut extra: &[u8] = &[];
    if d.len() >= 18 {
        let cb = io::u16_le(d, 16) as usize;
        if cb > 0 && 18 + cb <= d.len() {
            extra = &d[18..18 + cb];
        }
    }
    if tag == 0xFFFE && extra.len() >= 22 {
        tag = io::u16_le(extra, 6) as u32;
    }
    let mut framing = None;
    match tag {
        0x0001 => t.codec_id = "A_PCM/INT/LIT".to_string(),
        0x0003 => t.codec_id = "A_PCM/FLOAT/IEEE".to_string(),
        0x0006 => t.codec_id = "A_PCM/ALAW".to_string(),
        0x0007 => t.codec_id = "A_PCM/MULAW".to_string(),
        0x0055 => {
            t.codec_id = "A_MPEG/L3".to_string();
            framing = Some(FrameKind::Mpeg);
        }
        0x0050 => {
            t.codec_id = "A_MPEG/L2".to_string();
            framing = Some(FrameKind::Mpeg);
        }
        0x2000 => {
            t.codec_id = "A_AC3".to_string();
            framing = Some(FrameKind::Ac3);
        }
        0x2001 => {
            t.codec_id = "A_DTS".to_string();
            framing = Some(FrameKind::Dts);
        }
        0x1600 => {
            t.codec_id = "A_AAC".to_string();
            framing = Some(FrameKind::Adts);
        }
        0x00FF | 0x706D | 0x4143 | 0xA106 | 0x1602 => {
            t.codec_id = "A_AAC".to_string();
            if !extra.is_empty() {
                t.codec_private = Some(extra.to_vec());
            }
        }
        0x674F | 0x6750 | 0x6751 | 0x676F | 0x6770 | 0x6771 => t.codec_id = "A_VORBIS".to_string(),
        0x0160 | 0x0161 | 0x0162 | 0x0163 | 0x000A | 0x0270 => {
            t.codec_id = "A_MS/ACM".to_string();
            t.codec_private = Some(d.to_vec());
        }
        _ => t.codec_id = format!("A_MS/ACM/{tag:04X}"),
    }
    Some((t, framing))
}
