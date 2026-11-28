//! Video codec detection from stream data: AVI, ASF and program streams name their codec with a
//! free-form tag (or not at all), so the readers look at the first frame instead:
//!
//! - JPEG: the frame starts with SOI (FF D8 FF);
//! - H.263: the frame starts with the 22-bit picture start code;
//! - MPEG-4 Part 2: a VOP start code (00 00 01 B6), with the headers in front of it kept as the
//!   decoder configuration;
//! - MPEG-1/2 video: a sequence header (00 00 01 B3) and pictures without any VOP start code;
//! - H.264: an Annex B sequence parameter set; HEVC: an Annex B video parameter set.

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Sniffed {
    H264,
    Hevc,
    H263,
    Jpeg,
    Mpeg4 { config: Option<Vec<u8>> },
    MpegVideo { mpeg2: bool },
}

/// What `frame` holds, or None when its first bytes match no known bitstream.
pub fn detect(frame: &[u8]) -> Option<Sniffed> {
    let b = &frame[..frame.len().min(64 * 1024)];
    if b.len() < 4 {
        return None;
    }
    if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF {
        return Some(Sniffed::Jpeg);
    }
    if b[0] == 0 && b[1] == 0 && b[2] & 0xFC == 0x80 {
        return Some(Sniffed::H263);
    }
    // Start codes (00 00 01 xx) in the frame's first bytes.
    let mut codes: Vec<(usize, u8)> = Vec::new();
    let mut i = 0;
    while i + 3 < b.len() && codes.len() < 4096 {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            codes.push((i, b[i + 3]));
            i += 3;
        } else {
            i += 1;
        }
    }
    if codes.is_empty() {
        return None;
    }
    if let Some(&(vop, _)) = codes.iter().find(|c| c.1 == 0xB6) {
        let headers = codes.iter().any(|c| (0x20..=0x2F).contains(&c.1) && c.0 < vop);
        if !headers {
            return Some(Sniffed::Mpeg4 { config: None });
        }
        let start = codes[0].0;
        let end = codes.iter().find(|c| c.1 == 0xB3 && c.0 > start).map_or(vop, |c| c.0);
        return Some(Sniffed::Mpeg4 { config: Some(b[start..end.min(vop)].to_vec()) });
    }
    if codes.iter().any(|c| c.1 == 0xB3) && codes.iter().any(|c| c.1 == 0x00) && codes.iter().any(|c| (0x01..=0xAF).contains(&c.1)) {
        let mpeg2 = codes.iter().any(|c| c.1 == 0xB5 && c.0 + 4 < b.len() && b[c.0 + 4] >> 4 == 1);
        return Some(Sniffed::MpegVideo { mpeg2 });
    }
    for c in &codes {
        if c.0 + 5 < b.len() {
            let h = b[c.0 + 3];
            if (h >> 1) & 0x3F == 32 && h & 0x81 == 0 && b[c.0 + 4] == 0x01 {
                return Some(Sniffed::Hevc);
            }
        }
    }
    for c in &codes {
        let h = c.1;
        if h & 0x80 == 0 && h & 0x1F == 7 && h & 0x60 != 0 {
            return Some(Sniffed::H264);
        }
    }
    None
}

/// Metadata and configuration extracted from an MPEG-1/2 video sequence header.
#[derive(Clone, Debug, PartialEq)]
pub struct MpegSequence {
    pub width: i64,
    pub height: i64,
    pub rate: Option<f64>,
    pub mpeg2: bool,
    pub display_width: Option<i64>,
    pub header: Vec<u8>,
}

/// The first MPEG-1/2 sequence header of `b`.
pub fn mpeg_sequence(b: &[u8]) -> Option<MpegSequence> {
    let mut at = None;
    let mut i = 0usize;
    while i + 3 < b.len() {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && b[i + 3] == 0xB3 {
            at = Some(i + 3);
            break;
        }
        i += 1;
    }
    let at = at?;
    if at + 8 > b.len() {
        return None;
    }
    let width = ((b[at + 1] as i64) << 4) | ((b[at + 2] as i64) >> 4);
    let height = (((b[at + 2] & 0x0F) as i64) << 8) | (b[at + 3] as i64);
    let aspect = (b[at + 4] >> 4) as usize;
    let rate_code = (b[at + 4] & 0x0F) as usize;
    const RATES: [f64; 9] = [0.0, 24000.0 / 1001.0, 24.0, 25.0, 30000.0 / 1001.0, 30.0, 50.0, 60000.0 / 1001.0, 60.0];
    let mut end = b.len();
    let mut mpeg2 = false;
    let mut j = at + 8;
    while j + 3 < b.len() {
        if b[j] == 0 && b[j + 1] == 0 && b[j + 2] == 1 {
            let c = b[j + 3];
            if c == 0xB5 && j + 4 < b.len() && (b[j + 4] >> 4) == 1 {
                mpeg2 = true;
            }
            if c == 0xB8 || c == 0x00 {
                end = j;
                break;
            }
            j += 3;
        } else {
            j += 1;
        }
    }
    if width <= 0 || height <= 0 {
        return None;
    }
    let mut display_width = None;
    if mpeg2 {
        let ratio = match aspect {
            2 => Some(4.0 / 3.0),
            3 => Some(16.0 / 9.0),
            4 => Some(2.21),
            _ => None,
        };
        if let Some(ratio) = ratio {
            display_width = Some((height as f64 * ratio).round() as i64);
        }
    }
    if display_width == Some(width) {
        display_width = None;
    }
    let rate = if rate_code > 0 && rate_code < RATES.len() { Some(RATES[rate_code]) } else { None };
    Some(MpegSequence { width, height, rate, mpeg2, display_width, header: b[at - 3..end].to_vec() })
}

/// The sequence header (with its extensions) of an MPEG-1/2 track's `codec_private`, for
/// keyframes that carry none.
pub fn mpeg_sequence_header(track: &crate::media::Track) -> Option<Vec<u8>> {
    if !matches!(track.codec_id.as_str(), "V_MPEG1" | "V_MPEG2") {
        return None;
    }
    let config = track.codec_private.as_deref()?;
    let mut start: Option<usize> = None;
    let mut i = 0usize;
    while i + 3 < config.len() {
        if config[i] == 0 && config[i + 1] == 0 && config[i + 2] == 1 {
            let code = config[i + 3];
            if start.is_none() && code == 0xB3 {
                start = Some(i);
            } else if let Some(s) = start {
                if code == 0x00 || code == 0xB8 {
                    return Some(config[s..i].to_vec());
                }
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    start.map(|s| config[s..].to_vec())
}

/// `data` with `header` prepended unless its first start code is already a sequence header.
pub fn with_mpeg_sequence_header(data: Vec<u8>, header: &[u8]) -> Vec<u8> {
    let mut carries = false;
    let mut i = 0usize;
    while i + 3 < data.len().min(64) {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            carries = data[i + 3] == 0xB3;
            break;
        }
        i += 1;
    }
    if carries {
        return data;
    }
    let mut out = Vec::with_capacity(header.len() + data.len());
    out.extend_from_slice(header);
    out.extend_from_slice(&data);
    out
}
