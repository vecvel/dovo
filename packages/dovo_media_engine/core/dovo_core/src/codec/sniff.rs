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
