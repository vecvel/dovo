//! DirectShow media types (AM_MEDIA_TYPE: major type, subtype, format type and format block)
//! as the engine's tracks: WTV stream descriptor chunks and DVR-MS binary media streams in ASF.

use crate::codec::audio_frames::FrameKind;
use crate::codec::riff::{self, RiffVideo};
use crate::codec::sniff;
use crate::io;
use crate::media::{Track, TrackKind};

/// GUID bytes as they appear in Microsoft files (the first three fields little-endian).
pub const fn guid(text: &str) -> [u8; 16] {
    const fn nibble(b: u8) -> u8 {
        match b {
            b'0'..=b'9' => b - b'0',
            b'a'..=b'f' => b - b'a' + 10,
            b'A'..=b'F' => b - b'A' + 10,
            _ => 0,
        }
    }
    let src = text.as_bytes();
    let mut hex = [0u8; 32];
    let mut n = 0usize;
    let mut i = 0usize;
    while i < src.len() && n < 32 {
        if src[i] != b'-' {
            hex[n] = src[i];
            n += 1;
        }
        i += 1;
    }
    let mut raw = [0u8; 16];
    let mut k = 0usize;
    while k < 16 {
        raw[k] = (nibble(hex[k * 2]) << 4) | nibble(hex[k * 2 + 1]);
        k += 1;
    }
    [
        raw[3], raw[2], raw[1], raw[0], raw[5], raw[4], raw[7], raw[6], raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14],
        raw[15],
    ]
}

#[derive(Clone, Debug)]
pub enum DirectShowStream {
    Video(RiffVideo),
    Audio(Track, Option<FrameKind>),
    Subtitle(Track),
}

pub const VIDEO_TYPE: [u8; 16] = guid("73646976-0000-0010-8000-00AA00389B71");
pub const AUDIO_TYPE: [u8; 16] = guid("73647561-0000-0010-8000-00AA00389B71");
pub const MPEG2_PES_TYPE: [u8; 16] = guid("E06D8020-DB46-11CF-B4D1-00805F6CBBEA");
pub const CAPTION_TYPE: [u8; 16] = guid("B88B8A89-B049-4C80-ADCF-5898985E22C1");
pub const MPEG2_VIDEO_SUBTYPE: [u8; 16] = guid("E06D8026-DB46-11CF-B4D1-00805F6CBBEA");
pub const MPEG1_PAYLOAD_SUBTYPE: [u8; 16] = guid("E436EB81-524F-11CE-9F53-0020AF0BA770");
pub const MPEG2_AUDIO_SUBTYPE: [u8; 16] = guid("E06D802B-DB46-11CF-B4D1-00805F6CBBEA");
pub const AC3_SUBTYPE: [u8; 16] = guid("E06D802C-DB46-11CF-B4D1-00805F6CBBEA");
pub const EAC3_SUBTYPE: [u8; 16] = guid("A7FB87AF-2D02-42FB-A4D4-05CD93843BDD");
pub const DVB_SUBTITLE_SUBTYPE: [u8; 16] = guid("34FFCBC3-D5B3-4171-9002-D4C60301697F");
pub const TELETEXT_SUBTYPE: [u8; 16] = guid("F72A76E3-EB0A-11D0-ACE4-0000C0CC16BA");
pub const CC_SUBTYPE: [u8; 16] = guid("F52ADDAA-36F0-43F5-95EA-6D866484262A");
pub const PROTECTED_SUBTYPE: [u8; 16] = guid("46ADBD28-6FD0-4796-93B2-155C51DC048D");
pub const WAVE_FORMAT: [u8; 16] = guid("05589F81-C356-11CE-BF01-00AA0055595A");
pub const VIDEO_INFO: [u8; 16] = guid("05589F80-C356-11CE-BF01-00AA0055595A");
pub const VIDEO_INFO2: [u8; 16] = guid("F72A76A0-EB0A-11D0-ACE4-0000C0CC16BA");
pub const MPEG2_VIDEO_FORMAT: [u8; 16] = guid("E06D80E3-DB46-11CF-B4D1-00805F6CBBEA");
pub const MPEG1_VIDEO_FORMAT: [u8; 16] = guid("05589F82-C356-11CE-BF01-00AA0055595A");
pub const PROTECTED_FORMAT: [u8; 16] = guid("6739B36F-1D5F-4AC2-8192-28BB0E73D16A");

/// The stream an AM_MEDIA_TYPE describes, or None for one the engine doesn't use.
pub fn stream(major: &[u8], subtype: &[u8], format_type: &[u8], format: &[u8]) -> Option<DirectShowStream> {
    if major.len() != 16 || subtype.len() != 16 || format_type.len() != 16 {
        return None;
    }
    let mut sub = [0u8; 16];
    let mut fmt_type = [0u8; 16];
    sub.copy_from_slice(subtype);
    fmt_type.copy_from_slice(format_type);
    let mut fmt = format;
    if sub == PROTECTED_SUBTYPE && fmt_type == PROTECTED_FORMAT && fmt.len() >= 32 {
        let split = fmt.len() - 32;
        sub.copy_from_slice(&fmt[split..split + 16]);
        fmt_type.copy_from_slice(&fmt[split + 16..split + 32]);
        fmt = &fmt[..split];
    }
    let four_cc_subtype = sub[4..16] == VIDEO_TYPE[4..16];
    if major == AUDIO_TYPE {
        let mut wave = if fmt_type == WAVE_FORMAT && fmt.len() >= 16 { fmt.to_vec() } else { vec![0u8; 18] };
        if four_cc_subtype {
            wave[0] = sub[0];
            wave[1] = sub[1];
        } else if sub == AC3_SUBTYPE {
            set_tag(&mut wave, 0x2000);
        } else if sub == EAC3_SUBTYPE {
            let (mut track, _) = riff::riff_audio(&wave)?;
            track.codec_id = "A_EAC3".to_string();
            return Some(DirectShowStream::Audio(track, Some(FrameKind::Ac3)));
        } else if sub == MPEG1_PAYLOAD_SUBTYPE || sub == MPEG2_AUDIO_SUBTYPE {
            let layer = if wave.len() >= 20 { io::u16_le(&wave, 18) } else { 2 };
            set_tag(&mut wave, 0x0050);
            let (mut track, _) = riff::riff_audio(&wave)?;
            track.codec_id = match layer {
                4 => "A_MPEG/L3",
                1 => "A_MPEG/L1",
                _ => "A_MPEG/L2",
            }
            .to_string();
            return Some(DirectShowStream::Audio(track, Some(FrameKind::Mpeg)));
        }
        let (track, framing) = riff::riff_audio(&wave)?;
        return Some(DirectShowStream::Audio(track, framing));
    }
    if major == VIDEO_TYPE {
        let mut header: Option<&[u8]> = None;
        let mut sequence: Option<&[u8]> = None;
        if fmt_type == VIDEO_INFO && fmt.len() >= 88 {
            header = Some(&fmt[48..]);
        } else if (fmt_type == VIDEO_INFO2 || fmt_type == MPEG2_VIDEO_FORMAT || fmt_type == MPEG1_VIDEO_FORMAT) && fmt.len() >= 112 {
            let at = if fmt_type == MPEG1_VIDEO_FORMAT { 48 } else { 72 };
            header = Some(&fmt[at..at + 40]);
            if fmt_type == MPEG2_VIDEO_FORMAT && fmt.len() >= 132 {
                let length = io::u32_le(fmt, 116) as usize;
                if length > 0 && 132 + length <= fmt.len() {
                    sequence = Some(&fmt[132..132 + length]);
                }
            }
        }
        let mut bitmap = header.map_or_else(|| vec![0u8; 40], |h| h.to_vec());
        if bitmap.len() < 40 {
            bitmap.resize(40, 0);
        }
        if four_cc_subtype {
            bitmap[16..20].copy_from_slice(&sub[0..4]);
        } else if sub == MPEG2_VIDEO_SUBTYPE {
            bitmap[16..20].copy_from_slice(b"MPG2");
        }
        let mut video = riff::riff_video(&bitmap)?;
        if header.is_some() && fmt.len() >= 48 {
            let per_frame = io::u64_le(fmt, 40) as i64;
            if per_frame > 10_000 && per_frame < 10_000_000 {
                video.track.default_duration_ns = Some(per_frame * 100);
            }
        }
        if video.track.codec_id == "V_MPEG2" {
            if let Some(seq) = sequence.filter(|s| s.len() > 12) {
                if sniff::mpeg_sequence(seq).is_some_and(|s| s.mpeg2) {
                    video.track.codec_private = Some(seq.to_vec());
                }
            }
        }
        return Some(DirectShowStream::Video(video));
    }
    if major == MPEG2_PES_TYPE && sub == DVB_SUBTITLE_SUBTYPE {
        return Some(DirectShowStream::Subtitle(Track {
            kind: TrackKind::Subtitle,
            codec_id: "S_DVBSUB".to_string(),
            ..Default::default()
        }));
    }
    if major == CAPTION_TYPE && (sub == TELETEXT_SUBTYPE || sub == CC_SUBTYPE) {
        return Some(DirectShowStream::Subtitle(Track {
            kind: TrackKind::Subtitle,
            codec_id: if sub == TELETEXT_SUBTYPE { "S_DVBTELETEXT" } else { "S_EIA608" }.to_string(),
            ..Default::default()
        }));
    }
    None
}

fn set_tag(wave: &mut [u8], tag: u16) {
    wave[0] = (tag & 0xFF) as u8;
    wave[1] = (tag >> 8) as u8;
}

/// An AM_MEDIA_TYPE as ASF's binary media streams store it: major type, subtype, fixed size,
/// temporal compression, sample size, format type, format size, format block.
pub fn binary_media_stream(b: &[u8]) -> Option<DirectShowStream> {
    if b.len() < 64 {
        return None;
    }
    let length = io::u32_le(b, 60) as usize;
    if 64 + length > b.len() {
        return None;
    }
    stream(&b[0..16], &b[16..32], &b[44..60], &b[64..64 + length])
}
