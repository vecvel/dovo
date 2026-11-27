//! HDR signalling carried inside H.264 / HEVC bitstreams, for containers that have no place for
//! it: SEI mastering display colour volume (payload 137, SMPTE ST 2086) and content light level
//! (payload 144, CTA-861.3), and Dolby Vision RPUs (NAL type 62; type 63 is an enhancement layer,
//! whose base layer plays).

use std::ops::Range;

use super::nal::{self, NalCodec};
use crate::media::Track;

#[derive(Clone, Debug, Default)]
pub struct StreamSignals {
    /// Primaries R, G, B and the white point as CIE xy, then max and min luminance (cd/m²).
    pub mastering: Option<Vec<f64>>,
    pub max_cll: Option<i64>,
    pub max_fall: Option<i64>,
    pub dolby_vision_rpu: bool,
    pub dolby_vision_enhancement: bool,
    /// Whether a keyframe was scanned: the SEI HDR messages ride on IRAP access units.
    pub saw_keyframe: bool,
}

impl StreamSignals {
    /// Reads the SEI and Dolby Vision units among `units` of `bytes`.
    pub fn scan(&mut self, bytes: &[u8], units: &[Range<usize>], codec: NalCodec, keyframe: bool) {
        if keyframe {
            self.saw_keyframe = true;
        }
        for u in units {
            if u.len() <= 2 {
                continue;
            }
            match (codec, codec.unit_type(bytes[u.start])) {
                (NalCodec::H264, 6) => self.sei(&nal::rbsp(&bytes[u.start + 1..u.end])),
                (NalCodec::Hevc, 39) => self.sei(&nal::rbsp(&bytes[u.start + 2..u.end])),
                (NalCodec::Hevc, 62) => {
                    if bytes[u.start + 2] == 0x19 {
                        self.dolby_vision_rpu = true;
                    }
                }
                (NalCodec::Hevc, 63) => self.dolby_vision_enhancement = true,
                _ => {}
            }
        }
    }

    /// Reads a length-prefixed frame (`length_size` bytes per NAL length).
    pub fn scan_frame(&mut self, frame: &[u8], length_size: usize, codec: NalCodec, keyframe: bool) {
        let units = nal::length_prefixed_units(frame, length_size);
        self.scan(frame, &units, codec, keyframe);
    }

    fn sei(&mut self, p: &[u8]) {
        let mut i = 0usize;
        while i + 2 <= p.len() {
            let (mut kind, mut size) = (0usize, 0usize);
            while i < p.len() && p[i] == 0xFF {
                kind += 255;
                i += 1;
            }
            if i >= p.len() {
                return;
            }
            kind += p[i] as usize;
            i += 1;
            while i < p.len() && p[i] == 0xFF {
                size += 255;
                i += 1;
            }
            if i >= p.len() {
                return;
            }
            size += p[i] as usize;
            i += 1;
            if i + size > p.len() {
                return;
            }
            let body = &p[i..i + size];
            match kind {
                137 if size >= 24 => {
                    if let Some(m) = mastering(body) {
                        self.mastering = Some(m);
                    }
                }
                144 if size >= 4 => {
                    self.max_cll = Some((body[0] as i64) << 8 | body[1] as i64);
                    self.max_fall = Some((body[2] as i64) << 8 | body[3] as i64);
                }
                _ => {}
            }
            i += size;
            // rbsp_trailing_bits: a lone 0x80 ends the message list.
            if i < p.len() && p[i] == 0x80 && i + 1 >= p.len() {
                return;
            }
        }
    }

    /// Fills what the container left out of `track`: mastering display, light levels and, for an
    /// HEVC stream with an RPU and no Dolby Vision record, a record made from what the stream shows.
    pub fn apply(&self, track: &mut Track) {
        if track.colour.mastering.is_none() {
            if let Some(m) = &self.mastering {
                track.colour.mastering = Some(m.clone());
            }
        }
        if track.colour.max_cll.is_none() && track.colour.max_fall.is_none() {
            if let (Some(cll), Some(fall)) = (self.max_cll, self.max_fall) {
                track.colour.max_cll = Some(cll);
                track.colour.max_fall = Some(fall);
            }
        }
        if track.dolby_vision.is_none() && self.dolby_vision_rpu && !self.dolby_vision_enhancement && track.codec_id == nal::HEVC_ID {
            track.dolby_vision = Some(dolby_vision_record_for(track));
        }
    }
}

/// A SMPTE ST 2086 mastering display colour volume as SEI payload 137 and the MP4 `mdcv` box carry
/// it (24 bytes, big-endian), in the track colour's order and units.
pub fn mastering(b: &[u8]) -> Option<Vec<f64>> {
    if b.len() < 24 {
        return None;
    }
    let u16 = |i: usize| ((b[i] as i64) << 8 | b[i + 1] as i64) as f64;
    let u32 = |i: usize| ((b[i] as i64) << 24 | (b[i + 1] as i64) << 16 | (b[i + 2] as i64) << 8 | b[i + 3] as i64) as f64;
    // Three primaries in the stream's order: red has the largest x and green the largest y, so any
    // muxer's order reads right.
    let mut primaries: Vec<(f64, f64)> = (0..3).map(|k| (u16(k * 4) * 0.00002, u16(k * 4 + 2) * 0.00002)).collect();
    if !primaries.iter().all(|p| p.0 > 0.0 && p.1 > 0.0) {
        return None;
    }
    let red = max_index(&primaries, |p| p.0);
    let r = primaries.remove(red);
    let green = max_index(&primaries, |p| p.1);
    let g = primaries.remove(green);
    let blue = primaries[0];
    Some(vec![r.0, r.1, g.0, g.1, blue.0, blue.1, u16(12) * 0.00002, u16(14) * 0.00002, u32(16) * 0.0001, u32(20) * 0.0001])
}

/// The index of the largest value (the first of equal largest ones).
fn max_index(v: &[(f64, f64)], key: impl Fn(&(f64, f64)) -> f64) -> usize {
    let mut best = 0;
    for i in 1..v.len() {
        if key(&v[best]) < key(&v[i]) {
            best = i;
        }
    }
    best
}

/// The Dolby Vision record for a single-layer HEVC stream with RPUs: profile 8 when the base
/// layer signals HDR10 (compatibility 1), HLG (4) or SDR (2), else profile 5; the level from the
/// picture size and frame rate.
pub fn dolby_vision_record_for(t: &Track) -> (String, Vec<u8>) {
    let (profile, compatibility) = match (t.colour.transfer, t.colour.primaries) {
        (Some(16), Some(9)) => (8, 1),
        (Some(18), _) => (8, 4),
        (Some(1), Some(1)) | (Some(6), Some(1)) | (Some(14), Some(1)) => (8, 2),
        _ => (5, 0),
    };
    let fps = t.default_duration_ns.map_or(24.0, |d| 1_000_000_000.0 / d.max(1) as f64);
    let kind = if profile > 7 { "dvvC" } else { "dvcC" };
    (kind.to_string(), dolby_vision_record(profile, dolby_vision_level(t.width, t.height, fps), compatibility, false))
}

/// A 24-byte record: version 1.0, profile, level, RPU and base layer present.
pub fn dolby_vision_record(profile: i64, level: i64, compatibility: i64, enhancement_layer: bool) -> Vec<u8> {
    let mut out = vec![0u8; 24];
    out[0] = 1;
    let bits = (profile & 0x7F) << 9 | (level & 0x3F) << 3 | 1 << 2 | if enhancement_layer { 1 << 1 } else { 0 } | 1;
    out[2] = (bits >> 8) as u8;
    out[3] = (bits & 0xFF) as u8;
    out[4] = ((compatibility & 0x0F) << 4) as u8;
    out
}

/// The lowest level whose width and pixel rate cover the stream.
pub fn dolby_vision_level(width: i64, height: i64, fps: f64) -> i64 {
    const LEVELS: [(i64, f64); 13] = [
        (1280, 22_118_400.0),
        (1280, 27_648_000.0),
        (1920, 49_766_400.0),
        (1920, 62_208_000.0),
        (1920, 124_416_000.0),
        (3840, 199_065_600.0),
        (3840, 248_832_000.0),
        (3840, 398_131_200.0),
        (3840, 497_664_000.0),
        (3840, 995_328_000.0),
        (7680, 995_328_000.0),
        (7680, 1_990_656_000.0),
        (7680, 3_981_312_000.0),
    ];
    let rate = (width * height) as f64 * fps;
    for (i, l) in LEVELS.iter().enumerate() {
        if width <= l.0 && rate <= l.1 * 1.001 {
            return i as i64 + 1;
        }
    }
    LEVELS.len() as i64
}
