//! Classic, archival, pro, and game video decoders.
//!
//! Translates container-specific track descriptions (VFW `BITMAPINFOHEADER`, QuickTime sample
//! descriptions, Matroska `V_FFV1` / `V_QUICKTIME`, and native DV / Bink / Smacker track IDs)
//! into a uniform `ClassicVideoConfig`.

pub mod apple;
pub mod bink;
pub mod cinepak;
pub mod dv;
pub mod ffv1;
pub mod frame;
pub mod huffyuv;
pub mod idct;
pub mod indeo3;
pub mod magicyuv;
pub mod microsoft;
pub mod smacker;
pub mod support;
pub mod svq1;
pub mod tables;
pub mod utvideo;
pub mod vc3;

use dovo_base::io;
use crate::codec::riff::VFW_CODEC_ID;
use crate::decoders::video::{FieldOrder, VideoColour, VideoDecoder};
use crate::types::{Track, TrackKind};

use support::{QuickTimeImageDescription, vfw_palette};

pub const BINK_CODEC_ID: &str = "V_BINK";
pub const SMACKER_CODEC_ID: &str = "V_SMACKER";
pub const DV_CODEC_ID: &str = "V_DV";

/// Video codecs routed through the classic/pro/game decoder family.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ClassicVideoCodec {
    Cinepak,
    Indeo3,
    Indeo4,
    Indeo5,
    MsVideo1,
    MsRle,
    QtRle,
    Smc,
    Rpza,
    Svq1,
    Svq3,
    Dv,
    Dnxhd,
    Ffv1,
    Huffyuv,
    Ffvhuff,
    UtVideo,
    MagicYuv,
    Bink,
    Smacker,
}

/// Container metadata parsed for a classic/pro/game video track.
#[derive(Clone, Debug)]
pub struct ClassicVideoConfig {
    pub codec: ClassicVideoCodec,
    pub tag: String,
    pub width: usize,
    pub height: usize,
    pub bit_count: usize,
    pub extra: Vec<u8>,
    pub palette: Option<Vec<u32>>,
    pub default_duration_ns: Option<i64>,
    pub colour: VideoColour,
    pub sar: Option<(u32, u32)>,
    pub field_order: FieldOrder,
}

/// Maps a FourCC or QuickTime sample entry type (case-insensitive) to a `ClassicVideoCodec`.
pub fn codec_for_tag(tag: &str) -> Option<ClassicVideoCodec> {
    match tag.to_ascii_uppercase().as_str() {
        "CVID" => Some(ClassicVideoCodec::Cinepak),
        "IV31" | "IV32" => Some(ClassicVideoCodec::Indeo3),
        "IV41" => Some(ClassicVideoCodec::Indeo4),
        "IV50" => Some(ClassicVideoCodec::Indeo5),
        "MSVC" | "CRAM" | "WHAM" => Some(ClassicVideoCodec::MsVideo1),
        "MRLE" | "WRLE" => Some(ClassicVideoCodec::MsRle),
        "RLE " => Some(ClassicVideoCodec::QtRle),
        "SMC " => Some(ClassicVideoCodec::Smc),
        "RPZA" | "AZPR" => Some(ClassicVideoCodec::Rpza),
        "SVQ1" | "SVQI" => Some(ClassicVideoCodec::Svq1),
        "SVQ3" => Some(ClassicVideoCodec::Svq3),
        "DVSD" | "DVHD" | "DVSL" | "DV25" | "DV50" | "DVH1" | "CDVC" | "CDVH" | "CDV5"
        | "DVC " | "DVCS" | "DVIS" | "PDVC" | "SL25" | "SLDV" | "DVCP" | "DVPP" | "DV5N"
        | "DV5P" | "DVH2" | "DVH3" | "DVH4" | "DVH5" | "DVH6" | "DVHQ" | "DVHP" | "DV1N"
        | "DV1P" | "AVDV" | "AVD1" => Some(ClassicVideoCodec::Dv),
        "AVDN" | "AVDH" => Some(ClassicVideoCodec::Dnxhd),
        "FFV1" => Some(ClassicVideoCodec::Ffv1),
        "HFYU" => Some(ClassicVideoCodec::Huffyuv),
        "FFVH" => Some(ClassicVideoCodec::Ffvhuff),
        "ULRA" | "ULRG" | "ULY0" | "ULY2" | "ULY4" | "ULH0" | "ULH2" | "ULH4" | "UQY0"
        | "UQY2" | "UQY4" | "UQRG" | "UQRA" | "UMY2" | "UMH2" | "UMY4" | "UMH4" | "UMRG"
        | "UMRA" => Some(ClassicVideoCodec::UtVideo),
        "MAGY" | "M8RG" | "M8RA" | "M8G0" | "M8Y0" | "M8Y2" | "M8Y4" | "M8YA" | "M0RG"
        | "M0RA" | "M0G0" | "M0Y0" | "M0Y2" | "M0Y4" | "M2RG" | "M2RA" => {
            Some(ClassicVideoCodec::MagicYuv)
        }
        _ => None,
    }
}

/// Whether a `BITMAPINFOHEADER.biCompression` code belongs to this decoder family.
pub fn handles_vfw_compression(compression: u32) -> bool {
    compression == 1 || compression == 2 || codec_for_tag(&io::four_cc(compression)).is_some()
}

/// Parses `track` into a `ClassicVideoConfig`, or `None` if this family does not handle it.
pub fn parse_config(track: &Track) -> Option<ClassicVideoConfig> {
    if track.unsupported_encoding
        || (track.kind != TrackKind::Video && track.kind != TrackKind::Other)
    {
        return None;
    }

    let colour = VideoColour {
        primaries: track.colour.primaries.and_then(|v| i32::try_from(v).ok()),
        transfer: track.colour.transfer.and_then(|v| i32::try_from(v).ok()),
        matrix: track.colour.matrix.and_then(|v| i32::try_from(v).ok()),
        full_range: track.colour.full_range,
    };
    let field_order = match track.field_order {
        1 | 14 => FieldOrder::TopFirst,
        6 | 9 => FieldOrder::BottomFirst,
        _ => FieldOrder::Progressive,
    };
    let track_w = track.width.max(0) as usize;
    let track_h = track.height.unsigned_abs() as usize;

    let build = |codec: ClassicVideoCodec,
                 tag: String,
                 width: usize,
                 height: usize,
                 bit_count: usize,
                 extra: Vec<u8>,
                 palette: Option<Vec<u32>>| {
        let sar = compute_sar(track, width, height);
        let mut frame_colour = colour;
        if codec == ClassicVideoCodec::Svq3
            && track.colour.primaries.is_none()
            && track.colour.transfer.is_none()
            && track.colour.matrix.is_none()
        {
            frame_colour.full_range = true;
        }
        ClassicVideoConfig {
            codec,
            tag,
            width,
            height,
            bit_count,
            extra,
            palette,
            default_duration_ns: track.default_duration_ns,
            colour: frame_colour,
            sar,
            field_order,
        }
    };

    let id = track.codec_id.as_str();
    if id == "V_FFV1" {
        return Some(build(
            ClassicVideoCodec::Ffv1,
            "FFV1".to_string(),
            track_w,
            track_h,
            0,
            track.codec_private.clone().unwrap_or_default(),
            None,
        ));
    }
    if id == DV_CODEC_ID {
        return Some(build(
            ClassicVideoCodec::Dv,
            "DVSD".to_string(),
            track_w,
            track_h,
            0,
            Vec::new(),
            None,
        ));
    }
    if id == BINK_CODEC_ID || id == SMACKER_CODEC_ID {
        let codec = if id == BINK_CODEC_ID {
            ClassicVideoCodec::Bink
        } else {
            ClassicVideoCodec::Smacker
        };
        return Some(build(
            codec,
            id.to_string(),
            track_w,
            track_h,
            0,
            track.codec_private.clone().unwrap_or_default(),
            None,
        ));
    }
    if id == VFW_CODEC_ID {
        let raw = track.codec_private.as_deref()?;
        if raw.len() < 40 {
            return None;
        }
        let width = (io::u32_le(raw, 4) as i32).max(0) as usize;
        let height = (io::u32_le(raw, 8) as i32).unsigned_abs() as usize;
        let bit_count = io::u16_le(raw, 14) as usize;
        let compression = io::u32_le(raw, 16);
        let tag = io::four_cc(compression);
        let codec = if compression == 1 || compression == 2 {
            ClassicVideoCodec::MsRle
        } else {
            codec_for_tag(&tag)?
        };
        // Everything after the 40-byte BITMAPINFOHEADER is codec extra data / palette
        // (muxers disagree on whether biSize includes it).
        let extra = raw[40..].to_vec();
        let palette = vfw_palette(&extra, bit_count);
        return Some(build(codec, tag, width, height, bit_count, extra, palette));
    }

    let (tag, entry): (String, Option<&[u8]>) = if let Some(rest) = id.strip_prefix("V_QUICKTIME/") {
        (rest.to_string(), track.codec_private.as_deref())
    } else if id == "V_QUICKTIME" {
        let p = track.codec_private.as_deref()?;
        if p.len() < 8 {
            return None;
        }
        (io::four_cc(io::u32_le(p, 4)), Some(&p[8..]))
    } else {
        return None;
    };

    let codec = codec_for_tag(&tag)?;
    let qt = entry.and_then(QuickTimeImageDescription::parse);
    let (width, height, bit_count, extra, palette) = match qt {
        Some(desc) => (desc.width, desc.height, desc.depth, desc.atoms, desc.palette),
        None => (track_w, track_h, 0, Vec::new(), None),
    };
    Some(build(codec, tag, width, height, bit_count, extra, palette))
}

/// Opens a classic/pro/game video decoder for `track`.
/// Opens a classic, archival, pro, or game video decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    let config = parse_config(track)?;
    let codec: Box<dyn frame::FrameCodec> = match config.codec {
        ClassicVideoCodec::Cinepak => Box::new(cinepak::CinepakDecoder::new(&config)?),
        ClassicVideoCodec::Indeo3 => Box::new(indeo3::Indeo3Decoder::new(&config)?),
        ClassicVideoCodec::MsVideo1 => Box::new(microsoft::MsVideo1Decoder::new(&config)?),
        ClassicVideoCodec::MsRle => Box::new(microsoft::MsRleDecoder::new(&config)?),
        ClassicVideoCodec::QtRle => Box::new(apple::QtRleDecoder::new(&config)?),
        ClassicVideoCodec::Smc => Box::new(apple::SmcDecoder::new(&config)?),
        ClassicVideoCodec::Rpza => Box::new(apple::RpzaDecoder::new(&config)?),
        ClassicVideoCodec::Svq1 => Box::new(svq1::Svq1Decoder::new(&config)?),
        ClassicVideoCodec::Dv => Box::new(dv::DvDecoder::new(&config)?),
        ClassicVideoCodec::Dnxhd => Box::new(vc3::Vc3Decoder::new(&config)?),
        ClassicVideoCodec::Ffv1 => Box::new(ffv1::Ffv1Decoder::new(&config)?),
        ClassicVideoCodec::Huffyuv => Box::new(huffyuv::HuffYuvDecoder::new(&config, false)?),
        ClassicVideoCodec::Ffvhuff => Box::new(huffyuv::HuffYuvDecoder::new(&config, true)?),
        ClassicVideoCodec::UtVideo => Box::new(utvideo::UtVideoDecoder::new(&config)?),
        ClassicVideoCodec::MagicYuv => Box::new(magicyuv::MagicYuvDecoder::new(&config)?),
        ClassicVideoCodec::Bink => Box::new(bink::BinkVideoDecoder::new(&config)?),
        ClassicVideoCodec::Smacker => Box::new(smacker::SmackerVideoDecoder::new(&config)?),
        ClassicVideoCodec::Indeo4 => Box::new(crate::decoders::video::indeo45::Indeo4Decoder::new(&config)?),
        ClassicVideoCodec::Indeo5 => Box::new(crate::decoders::video::indeo45::Indeo5Decoder::new(&config)?),
        ClassicVideoCodec::Svq3 => Box::new(crate::decoders::video::svq3::Svq3Decoder::new(&config)?),
    };
    Some(Box::new(frame::FrameCodecDecoder::new(
        codec,
        config.width,
        config.height,
        config.default_duration_ns,
        config.colour,
        config.sar,
        config.field_order,
    )))
}

fn compute_sar(track: &Track, width: usize, height: usize) -> Option<(u32, u32)> {
    let dw = track.display_width.filter(|&v| v > 0)? as u64;
    let dh = track.display_height.filter(|&v| v > 0)? as u64;
    let w = if track.width > 0 { track.width as u64 } else { width as u64 };
    let h = if track.height > 0 { track.height as u64 } else { height as u64 };
    if w == 0 || h == 0 || dw * h == dh * w {
        return None;
    }
    let num = dw * h;
    let den = dh * w;
    let g = gcd(num, den).max(1);
    let sh = u32::try_from(num / g).ok()?;
    let sv = u32::try_from(den / g).ok()?;
    (sh > 0 && sv > 0 && sh != sv).then_some((sh, sv))
}

fn gcd(mut a: u64, mut b: u64) -> u64 {
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    a
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_and_vfw_routing() {
        assert_eq!(codec_for_tag("cvid"), Some(ClassicVideoCodec::Cinepak));
        assert_eq!(codec_for_tag("RLE "), Some(ClassicVideoCodec::QtRle));
        assert_eq!(codec_for_tag("AVdn"), Some(ClassicVideoCodec::Dnxhd));
        assert_eq!(codec_for_tag("ULY2"), Some(ClassicVideoCodec::UtVideo));
        assert_eq!(codec_for_tag("MAGY"), Some(ClassicVideoCodec::MagicYuv));
        assert!(handles_vfw_compression(1));
        assert!(handles_vfw_compression(2));
        assert!(handles_vfw_compression(u32::from_le_bytes(*b"cvid")));
        assert!(!handles_vfw_compression(u32::from_le_bytes(*b"H264")));
    }

    #[test]
    fn parse_vfw_rle_with_palette() {
        let mut hdr = vec![0u8; 48];
        hdr[0..4].copy_from_slice(&40u32.to_le_bytes());
        hdr[4..8].copy_from_slice(&320u32.to_le_bytes());
        hdr[8..12].copy_from_slice(&(-240i32).to_le_bytes());
        hdr[14..16].copy_from_slice(&1u16.to_le_bytes());
        hdr[16..20].copy_from_slice(&1u32.to_le_bytes());
        hdr[40..44].copy_from_slice(&[0x10, 0x20, 0x30, 0x00]);
        hdr[44..48].copy_from_slice(&[0xFF, 0xFE, 0xFD, 0x00]);
        let track = Track {
            kind: TrackKind::Video,
            codec_id: VFW_CODEC_ID.to_string(),
            codec_private: Some(hdr),
            ..Default::default()
        };
        let cfg = parse_config(&track).unwrap();
        assert_eq!(cfg.codec, ClassicVideoCodec::MsRle);
        assert_eq!((cfg.width, cfg.height, cfg.bit_count), (320, 240, 1));
        assert_eq!(cfg.palette.unwrap(), vec![0xFF30_2010, 0xFFFD_FEFF]);
    }
}
