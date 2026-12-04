//! H.264 and HEVC bitstream helpers for the readers: Annex B start-code streams become
//! length-prefixed frames, configuration records (ISO/IEC 14496-15) are read and built from the
//! stream's parameter sets, and the sequence parameter sets give the picture size, sample aspect,
//! frame rate and colour (ITU-T H.264 §7.3.2.1 and Annex E; ITU-T H.265 §7.3.2.2 and Annex E).

use std::ops::Range;

use super::access::Picture;
use super::bits::BitReader;
use crate::types::{Colour, Track};

pub const H264_ID: &str = "V_MPEG4/ISO/AVC";
pub const HEVC_ID: &str = "V_MPEGH/ISO/HEVC";

/// The video codecs whose bitstreams the readers rewrite.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NalCodec {
    H264,
    Hevc,
}

impl NalCodec {
    pub fn codec_id(self) -> &'static str {
        match self {
            NalCodec::H264 => H264_ID,
            NalCodec::Hevc => HEVC_ID,
        }
    }

    /// The codec a Matroska codec id names, if it is one of these.
    pub fn of(codec_id: &str) -> Option<NalCodec> {
        match codec_id {
            H264_ID => Some(NalCodec::H264),
            HEVC_ID => Some(NalCodec::Hevc),
            _ => None,
        }
    }

    #[inline]
    pub fn unit_type(self, header: u8) -> i64 {
        match self {
            NalCodec::H264 => (header & 0x1F) as i64,
            NalCodec::Hevc => ((header >> 1) & 0x3F) as i64,
        }
    }

    /// Whether the NAL unit `u` of `bytes` belongs to the base layer (HEVC's other layers share the
    /// base's access units and set ids).
    pub fn is_base_layer(self, bytes: &[u8], u: &Range<usize>) -> bool {
        self == NalCodec::H264 || u.len() < 2 || ((bytes[u.start] & 1) << 5 | bytes[u.start + 1] >> 3) == 0
    }

    /// Access unit delimiters and filler data: dropped from rewritten frames.
    pub fn is_droppable(self, t: i64) -> bool {
        match self {
            NalCodec::H264 => t == 9 || t == 12,
            NalCodec::Hevc => t == 35 || t == 38,
        }
    }
}

/// The NAL units of a start-code stream, as ranges of `bytes` (start codes and trailing zero
/// bytes excluded).
pub fn annexb_units(bytes: &[u8]) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let n = bytes.len();
    let mut i = 0usize;
    let mut start: Option<usize> = None;
    while i + 2 < n {
        if bytes[i + 2] > 1 {
            i += 3;
            continue;
        }
        if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
            if let Some(s) = start {
                out.push(s..trimmed(bytes, s, i));
            }
            start = Some(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    if let Some(s) = start
        && s < n {
            out.push(s..trimmed(bytes, s, n));
        }
    out.retain(|r| !r.is_empty());
    out
}

fn trimmed(bytes: &[u8], start: usize, end: usize) -> usize {
    let mut e = end;
    while e > start && bytes[e - 1] == 0 {
        e -= 1;
    }
    e
}

/// `units` split into access units (index ranges into `units`): an access unit starts at a
/// delimiter, at a parameter set, SEI or other leading unit that follows a picture's slices, or at
/// the first slice of a new picture after slices. Units of other layers stay with their picture.
pub fn access_units(bytes: &[u8], units: &[Range<usize>], codec: NalCodec) -> Vec<Range<usize>> {
    let mut groups = Vec::new();
    let mut start = 0usize;
    let mut slices = false;
    let min = if codec == NalCodec::H264 { 2 } else { 3 };
    for (i, r) in units.iter().enumerate() {
        if r.len() < min {
            continue;
        }
        let first = bytes[r.start];
        let t = codec.unit_type(first);
        
        let begins = match codec {
            NalCodec::H264 => {
                match t {
                    9 => i > start,
                    6 | 7 | 8 | 14..=18 => slices,
                    1 | 5 => slices && bytes[r.start + 1] & 0x80 != 0,
                    _ => false,
                }
            }
            NalCodec::Hevc => {
                let layer = ((first & 1) as i64) << 5 | (bytes[r.start + 1] >> 3) as i64;
                if layer != 0 {
                    continue;
                }
                match t {
                    35 => i > start,
                    32 | 33 | 34 | 39 | 41..=44 | 48..=55 => slices,
                    0..=31 => slices && bytes[r.start + 2] & 0x80 != 0,
                    _ => false,
                }
            }
        };
        if begins && i > start {
            groups.push(start..i);
            start = i;
            slices = false;
        }
        let is_slice = if codec == NalCodec::H264 { t == 1 || t == 5 } else { t <= 31 };
        if is_slice {
            slices = true;
        }
    }
    if start < units.len() {
        groups.push(start..units.len());
    }
    groups
}

/// `units` of `bytes` as 4-byte length-prefixed NAL units, without delimiters and filler.
pub fn length_prefixed(bytes: &[u8], units: &[Range<usize>], codec: NalCodec) -> Vec<u8> {
    let keep = |u: &&Range<usize>| !codec.is_droppable(codec.unit_type(bytes[u.start]));
    let total: usize = units.iter().filter(keep).map(|u| 4 + u.len()).sum();
    let mut out = Vec::with_capacity(total);
    for u in units.iter().filter(keep) {
        out.extend_from_slice(&(u.len() as u32).to_be_bytes());
        out.extend_from_slice(&bytes[u.clone()]);
    }
    out
}

/// The NAL units of a length-prefixed frame (`length_size` bytes per length); a unit cut short by
/// the end of `bytes` ends there.
pub fn length_prefixed_units(bytes: &[u8], length_size: usize) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i + length_size < bytes.len() {
        let mut n = 0usize;
        for k in 0..length_size {
            n = n << 8 | bytes[i + k] as usize;
        }
        i += length_size;
        if n == 0 {
            break;
        }
        out.push(i..(i + n).min(bytes.len()));
        i += n;
    }
    out
}

/// `bytes` without emulation prevention bytes (00 00 03 → 00 00).
pub fn rbsp(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut zeros = 0;
    for &b in bytes {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        out.push(b);
        zeros = if b == 0 { zeros + 1 } else { 0 };
    }
    out
}

/// The parameter sets of an avcC / hvcC record, in record order.
pub fn record_parameter_sets(r: &[u8], codec: NalCodec) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    fn take(r: &[u8], i: &mut usize, out: &mut Vec<Vec<u8>>) -> bool {
        if *i + 2 > r.len() {
            return false;
        }
        let length = (r[*i] as usize) << 8 | r[*i + 1] as usize;
        *i += 2;
        if length == 0 || *i + length > r.len() {
            return false;
        }
        out.push(r[*i..*i + length].to_vec());
        *i += length;
        true
    }
    match codec {
        NalCodec::H264 => {
            if r.len() <= 6 || r[0] != 1 {
                return out;
            }
            let mut i = 6;
            for _ in 0..(r[5] & 0x1F) {
                if !take(r, &mut i, &mut out) {
                    return out;
                }
            }
            if i >= r.len() {
                return out;
            }
            let pps = r[i];
            i += 1;
            for _ in 0..pps {
                if !take(r, &mut i, &mut out) {
                    return out;
                }
            }
        }
        NalCodec::Hevc => {
            if r.len() <= 23 || r[0] != 1 {
                return out;
            }
            let mut i = 23;
            for _ in 0..r[22] {
                if i + 3 > r.len() {
                    return out;
                }
                let count = (r[i + 1] as usize) << 8 | r[i + 2] as usize;
                i += 3;
                for _ in 0..count {
                    if !take(r, &mut i, &mut out) {
                        return out;
                    }
                }
            }
        }
    }
    out
}

/// What a sequence parameter set says about the picture.
#[derive(Clone, Debug)]
pub struct SequenceInfo {
    /// seq_parameter_set_id.
    pub id: i64,
    pub width: i64,
    pub height: i64,
    pub sar_width: i64,
    pub sar_height: i64,
    /// Frames per second from the timing information, when present.
    pub frame_rate: Option<f64>,
    pub colour: Colour,
    pub chroma_format: i64,
    pub bit_depth_luma: i64,
    pub bit_depth_chroma: i64,
    pub profile: i64,
    pub frame_mbs_only: bool,
    pub separate_colour_plane: bool,
    pub log2_max_frame_num: i64,
    pub poc_type: i64,
    pub log2_max_poc_lsb: i64,
    pub max_sub_layers: i64,
    pub temporal_id_nesting: bool,
    /// profile_space … general_level_idc: 12 bytes, as hvcC stores them.
    pub hevc_profile_tier_level: Vec<u8>,
}

impl Default for SequenceInfo {
    fn default() -> SequenceInfo {
        SequenceInfo {
            id: 0,
            width: 0,
            height: 0,
            sar_width: 1,
            sar_height: 1,
            frame_rate: None,
            colour: Colour::default(),
            chroma_format: 1,
            bit_depth_luma: 8,
            bit_depth_chroma: 8,
            profile: 0,
            frame_mbs_only: true,
            separate_colour_plane: false,
            log2_max_frame_num: 4,
            poc_type: 0,
            log2_max_poc_lsb: 4,
            max_sub_layers: 1,
            temporal_id_nesting: false,
            hevc_profile_tier_level: Vec::new(),
        }
    }
}

const SAR_TABLE: [(i64, i64); 17] = [
    (0, 0),
    (1, 1),
    (12, 11),
    (10, 11),
    (16, 11),
    (40, 33),
    (24, 11),
    (20, 11),
    (32, 11),
    (80, 33),
    (18, 11),
    (15, 11),
    (64, 33),
    (160, 99),
    (4, 3),
    (3, 2),
    (2, 1),
];

impl SequenceInfo {
    /// Applies the size, sample aspect (display size), frame rate (frame length) and colour to
    /// `track`.
    pub fn apply(&self, track: &mut Track) {
        track.width = self.width;
        track.height = self.height;
        if self.sar_width > 0 && self.sar_height > 0 && self.sar_width != self.sar_height {
            track.display_width = Some((self.width as f64 * self.sar_width as f64 / self.sar_height as f64).round() as i64);
            track.display_height = Some(self.height);
        }
        if let Some(rate) = self.frame_rate
            && rate > 1.0 && rate < 300.0 && track.default_duration_ns.is_none() {
                track.default_duration_ns = Some((1_000_000_000.0 / rate) as i64);
            }
        let c = &self.colour;
        if c.primaries.is_some() || c.transfer.is_some() || c.matrix.is_some() || c.full_range {
            track.colour.primaries = c.primaries;
            track.colour.transfer = c.transfer;
            track.colour.matrix = c.matrix;
            track.colour.full_range = c.full_range;
        }
    }

    /// An H.264 SPS NAL unit (header byte included).
    pub fn h264(nal: &[u8]) -> Option<SequenceInfo> {
        if nal.len() <= 4 {
            return None;
        }
        let data = rbsp(&nal[1..]);
        let mut b = BitReader::new(&data);
        let mut s = SequenceInfo::default();
        let profile = b.read(8)?;
        s.profile = profile;
        b.skip(16);
        s.id = b.ue()?;
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
            let chroma = b.ue()?;
            s.chroma_format = chroma;
            if chroma == 3 {
                s.separate_colour_plane = b.flag();
            }
            s.bit_depth_luma = b.ue().unwrap_or(0) + 8;
            s.bit_depth_chroma = b.ue().unwrap_or(0) + 8;
            b.skip(1);
            if b.flag() {
                for i in 0..(if chroma != 3 { 8 } else { 12 }) {
                    if !b.flag() {
                        continue;
                    }
                    let (mut last, mut next) = (8i64, 8i64);
                    for _ in 0..(if i < 6 { 16 } else { 64 }) {
                        if next != 0 {
                            let delta = b.se()?;
                            next = (last + delta + 256) % 256;
                        }
                        last = if next == 0 { last } else { next };
                    }
                }
            }
        }
        let max_frame_num = b.ue()?;
        let poc_type = b.ue()?;
        s.log2_max_frame_num = max_frame_num + 4;
        s.poc_type = poc_type;
        if poc_type == 0 {
            s.log2_max_poc_lsb = b.ue().unwrap_or(0) + 4;
        } else if poc_type == 1 {
            b.skip(1);
            let _ = b.se();
            let _ = b.se();
            for _ in 0..b.ue().unwrap_or(0).min(255) {
                let _ = b.se();
            }
        }
        let _ = b.ue();
        b.skip(1);
        let w_mbs = b.ue()?;
        let h_maps = b.ue()?;
        s.frame_mbs_only = b.flag();
        if !s.frame_mbs_only {
            b.skip(1);
        }
        b.skip(1);
        let mut crop = (0, 0, 0, 0);
        if b.flag() {
            let c0 = b.ue().unwrap_or(0);
            let c1 = b.ue().unwrap_or(0);
            let c2 = b.ue().unwrap_or(0);
            let c3 = b.ue().unwrap_or(0);
            crop = (c0, c1, c2, c3);
        }
        let array_type = if s.separate_colour_plane { 0 } else { s.chroma_format };
        let crop_x = if array_type == 0 || array_type == 3 { 1 } else { 2 };
        let crop_y = (if array_type == 0 { 1 } else if array_type == 1 { 2 } else { 1 }) * if s.frame_mbs_only { 1 } else { 2 };
        s.width = (w_mbs + 1) * 16 - crop_x * (crop.0 + crop.1);
        s.height = (if s.frame_mbs_only { 1 } else { 2 }) * (h_maps + 1) * 16 - crop_y * (crop.2 + crop.3);
        if b.flag() {
            s.vui(&mut b, false);
        }
        (s.width > 0 && s.height > 0).then_some(s)
    }

    /// The VUI fields both codecs share up to the timing information (Annex E).
    fn vui(&mut self, b: &mut BitReader, hevc: bool) {
        if b.flag()
            && let Some(idc) = b.read(8) {
                if idc == 255 {
                    self.sar_width = b.read(16).unwrap_or(1);
                    self.sar_height = b.read(16).unwrap_or(1);
                } else if idc < SAR_TABLE.len() as i64 && idc > 0 {
                    (self.sar_width, self.sar_height) = SAR_TABLE[idc as usize];
                }
            }
        if b.flag() {
            b.skip(1);
        }
        if b.flag() {
            b.skip(3);
            self.colour.full_range = b.flag();
            if b.flag() {
                self.colour.primaries = b.read(8);
                self.colour.transfer = b.read(8);
                self.colour.matrix = b.read(8);
            }
        }
        if b.flag() {
            let _ = b.ue();
            let _ = b.ue();
        }
        if hevc {
            b.skip(3);
            if b.flag() {
                for _ in 0..4 {
                    let _ = b.ue();
                }
            }
        }
        if !b.flag() {
            return;
        }
        let (Some(units), Some(scale)) = (b.read(32), b.read(32)) else { return };
        if units <= 0 {
            return;
        }
        self.frame_rate = Some(scale as f64 / units as f64 / if hevc { 1.0 } else { 2.0 });
    }

    /// What the first SPS in an avcC or hvcC record says; None for other codecs or a record
    /// without one.
    pub fn from_record(codec_id: &str, record: Option<&[u8]>) -> Option<SequenceInfo> {
        let record = record?;
        match codec_id {
            H264_ID => record_parameter_sets(record, NalCodec::H264)
                .into_iter()
                .find(|s| s.first().map(|b| b & 0x1F) == Some(7))
                .and_then(|s| SequenceInfo::h264(&s)),
            HEVC_ID => record_parameter_sets(record, NalCodec::Hevc)
                .into_iter()
                .find(|s| s.first().map(|b| (b >> 1) & 0x3F) == Some(33))
                .and_then(|s| SequenceInfo::hevc(&s)),
            _ => None,
        }
    }

    /// An HEVC SPS NAL unit (2-byte header included).
    pub fn hevc(nal: &[u8]) -> Option<SequenceInfo> {
        if nal.len() <= 15 {
            return None;
        }
        let data = rbsp(&nal[2..]);
        if data.len() <= 13 {
            return None;
        }
        let mut b = BitReader::new(&data);
        let mut s = SequenceInfo::default();
        b.skip(4);
        s.max_sub_layers = b.read(3).unwrap_or(0) + 1;
        s.temporal_id_nesting = b.flag();
        s.hevc_profile_tier_level = data[1..13].to_vec();
        b.skip(96);
        let sub = s.max_sub_layers - 1;
        let mut profile_present = Vec::new();
        let mut level_present = Vec::new();
        for _ in 0..sub {
            profile_present.push(b.flag());
            level_present.push(b.flag());
        }
        if sub > 0 {
            b.skip(2 * (8 - sub));
        }
        for i in 0..sub as usize {
            if profile_present[i] {
                b.skip(88);
            }
            if level_present[i] {
                b.skip(8);
            }
        }
        let id = b.ue()?;
        let chroma = b.ue()?;
        s.id = id;
        s.chroma_format = chroma;
        if chroma == 3 {
            s.separate_colour_plane = b.flag();
        }
        let w = b.ue()?;
        let h = b.ue()?;
        let mut crop = (0, 0, 0, 0);
        if b.flag() {
            let c0 = b.ue().unwrap_or(0);
            let c1 = b.ue().unwrap_or(0);
            let c2 = b.ue().unwrap_or(0);
            let c3 = b.ue().unwrap_or(0);
            crop = (c0, c1, c2, c3);
        }
        let array_type = if s.separate_colour_plane { 0 } else { chroma };
        let sub_w = if array_type == 1 || array_type == 2 { 2 } else { 1 };
        let sub_h = if array_type == 1 { 2 } else { 1 };
        s.width = w - sub_w * (crop.0 + crop.1);
        s.height = h - sub_h * (crop.2 + crop.3);
        s.bit_depth_luma = b.ue().unwrap_or(0) + 8;
        s.bit_depth_chroma = b.ue().unwrap_or(0) + 8;
        if s.width <= 0 || s.height <= 0 {
            return None;
        }
        // The rest only matters for the VUI: a parse that runs out of bits keeps what was read.
        s.log2_max_poc_lsb = b.ue().unwrap_or(0) + 4;
        let ordering = b.flag();
        for _ in (if ordering { 0 } else { sub })..=sub {
            let _ = b.ue();
            let _ = b.ue();
            let _ = b.ue();
        }
        for _ in 0..6 {
            let _ = b.ue();
        }
        if b.flag() && b.flag() {
            skip_scaling_lists(&mut b);
        }
        b.skip(2);
        if b.flag() {
            b.skip(8);
            let _ = b.ue();
            let _ = b.ue();
            b.skip(1);
        }
        let Some(sets) = b.ue() else { return Some(s) };
        if sets > 64 {
            return Some(s);
        }
        let mut delta_pocs = vec![0i64; sets as usize];
        for i in 0..sets as usize {
            let Some(count) = short_term_ref_pic_set(&mut b, i, &delta_pocs) else { return Some(s) };
            delta_pocs[i] = count;
        }
        if b.flag() {
            for _ in 0..b.ue().unwrap_or(0).min(32) {
                b.skip(s.log2_max_poc_lsb + 1);
            }
        }
        b.skip(2);
        if b.flag() {
            s.vui(&mut b, true);
        }
        Some(s)
    }
}

fn skip_scaling_lists(b: &mut BitReader) {
    for size in 0..4i64 {
        for _ in (0..6).step_by(if size == 3 { 3 } else { 1 }) {
            if !b.flag() {
                let _ = b.ue();
            } else {
                let coefficients = 64.min(1 << (4 + (size << 1)));
                if size > 1 {
                    let _ = b.se();
                }
                for _ in 0..coefficients {
                    let _ = b.se();
                }
            }
        }
    }
}

/// One st_ref_pic_set of an SPS; its NumDeltaPocs.
fn short_term_ref_pic_set(b: &mut BitReader, index: usize, counts: &[i64]) -> Option<i64> {
    if index > 0 && b.flag() {
        b.skip(1);
        b.ue()?;
        let mut count = 0;
        for _ in 0..=counts[index - 1] {
            let used = b.flag();
            if used || b.flag() {
                count += 1;
            }
        }
        return Some(count);
    }
    let negative = b.ue()?;
    let positive = b.ue()?;
    if negative + positive > 32 {
        return None;
    }
    for _ in 0..(negative + positive) {
        let _ = b.ue();
        b.skip(1);
    }
    Some(negative + positive)
}

/// Collects a stream's parameter sets and builds its configuration record.
#[derive(Clone, Debug)]
pub struct ParameterSets {
    pub codec: NalCodec,
    pub vps: Vec<Vec<u8>>,
    pub sps: Vec<Vec<u8>>,
    pub pps: Vec<Vec<u8>>,
}

impl ParameterSets {
    pub fn new(codec: NalCodec) -> ParameterSets {
        ParameterSets { codec, vps: Vec::new(), sps: Vec::new(), pps: Vec::new() }
    }

    pub fn is_complete(&self) -> bool {
        !self.sps.is_empty() && !self.pps.is_empty() && (self.codec == NalCodec::H264 || !self.vps.is_empty())
    }

    /// Takes the parameter sets among `units` of `bytes`; true when something new arrived.
    pub fn collect(&mut self, bytes: &[u8], units: &[Range<usize>]) -> bool {
        let mut changed = false;
        for u in units {
            if !self.codec.is_base_layer(bytes, u) {
                continue;
            }
            let t = self.codec.unit_type(bytes[u.start]);
            let nal = &bytes[u.clone()];
            let list = match (self.codec, t) {
                (NalCodec::H264, 7) | (NalCodec::Hevc, 33) => &mut self.sps,
                (NalCodec::H264, 8) | (NalCodec::Hevc, 34) => &mut self.pps,
                (NalCodec::Hevc, 32) => &mut self.vps,
                _ => continue,
            };
            changed = add_set(nal, list) || changed;
        }
        changed
    }

    /// What the first SPS says.
    pub fn info(&self) -> Option<SequenceInfo> {
        let first = self.sps.first()?;
        match self.codec {
            NalCodec::H264 => SequenceInfo::h264(first),
            NalCodec::Hevc => SequenceInfo::hevc(first),
        }
    }

    /// A new configuration when the access unit made of `units` carries a sequence parameter set
    /// that `current` (the track's avcC / hvcC) doesn't hold, with its own complete parameter
    /// sets: the record and what its SPS says.
    pub fn change(bytes: &[u8], units: &[Range<usize>], codec: NalCodec, current: Option<&[u8]>) -> Option<(Vec<u8>, SequenceInfo)> {
        let sps_type = if codec == NalCodec::H264 { 7 } else { 33 };
        let sps = units.iter().find(|u| codec.unit_type(bytes[u.start]) == sps_type && codec.is_base_layer(bytes, u))?;
        let known = current.map(|c| record_parameter_sets(c, codec)).unwrap_or_default();
        let nal = &bytes[sps.clone()];
        if known.iter().any(|k| k.as_slice() == nal) {
            return None;
        }
        let mut fresh = ParameterSets::new(codec);
        fresh.collect(bytes, units);
        let record = fresh.record()?;
        let info = fresh.info()?;
        Some((record, info))
    }

    /// The avcC or hvcC record for the collected sets.
    pub fn record(&self) -> Option<Vec<u8>> {
        if !self.is_complete() {
            return None;
        }
        let info = self.info()?;
        match self.codec {
            NalCodec::H264 => Some(self.avcc(&info)),
            NalCodec::Hevc => self.hvcc(&info),
        }
    }

    fn avcc(&self, info: &SequenceInfo) -> Vec<u8> {
        let first = &self.sps[0];
        let mut out = vec![1, first[1], first[2], first[3], 0xFF, 0xE0 | self.sps.len() as u8];
        for s in &self.sps {
            out.extend_from_slice(&[(s.len() >> 8) as u8, (s.len() & 0xFF) as u8]);
            out.extend_from_slice(s);
        }
        out.push(self.pps.len() as u8);
        for p in &self.pps {
            out.extend_from_slice(&[(p.len() >> 8) as u8, (p.len() & 0xFF) as u8]);
            out.extend_from_slice(p);
        }
        if [100, 110, 122, 144].contains(&info.profile) {
            out.extend_from_slice(&[
                0xFC | (info.chroma_format & 3) as u8,
                0xF8 | ((info.bit_depth_luma - 8) & 7) as u8,
                0xF8 | ((info.bit_depth_chroma - 8) & 7) as u8,
                0,
            ]);
        }
        out
    }

    fn hvcc(&self, info: &SequenceInfo) -> Option<Vec<u8>> {
        if info.hevc_profile_tier_level.len() != 12 {
            return None;
        }
        let mut out = vec![1u8];
        out.extend_from_slice(&info.hevc_profile_tier_level);
        out.extend_from_slice(&[
            0xF0,
            0x00,
            0xFC,
            0xFC | (info.chroma_format & 3) as u8,
            0xF8 | ((info.bit_depth_luma - 8) & 7) as u8,
            0xF8 | ((info.bit_depth_chroma - 8) & 7) as u8,
            0,
            0,
        ]);
        out.push(((info.max_sub_layers & 7) << 3) as u8 | if info.temporal_id_nesting { 0x04 } else { 0 } | 0x03);
        out.push(3);
        for (t, list) in [(32u8, &self.vps), (33, &self.sps), (34, &self.pps)] {
            out.push(0x80 | t);
            out.extend_from_slice(&[(list.len() >> 8) as u8, (list.len() & 0xFF) as u8]);
            for nal in list {
                out.extend_from_slice(&[(nal.len() >> 8) as u8, (nal.len() & 0xFF) as u8]);
                out.extend_from_slice(nal);
            }
        }
        Some(out)
    }
}

fn add_set(nal: &[u8], list: &mut Vec<Vec<u8>>) -> bool {
    if nal.len() >= 65536 || list.iter().any(|n| n.as_slice() == nal) || list.len() >= 16 {
        return false;
    }
    list.push(nal.to_vec());
    true
}

/// Field pictures of H.264 (PAFF): a slice header's field_pic_flag, bottom_field_flag and
/// frame_num, read with the sequence parameter set.
#[derive(Clone, Debug, Default)]
pub struct H264Fields {
    log2_max_frame_num: i64,
    frame_mbs_only: bool,
    separate_colour_plane: bool,
    known: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Field {
    pub frame_num: i64,
    pub bottom: bool,
}

impl Field {
    /// Whether this field completes the frame `first` began.
    pub fn pairs(&self, first: &Field) -> bool {
        self.frame_num == first.frame_num && self.bottom != first.bottom
    }
}

impl H264Fields {
    pub fn new(record: Option<&[u8]>) -> H264Fields {
        let mut f = H264Fields { log2_max_frame_num: 0, frame_mbs_only: true, separate_colour_plane: false, known: false };
        if let Some(record) = record {
            for nal in record_parameter_sets(record, NalCodec::H264) {
                if nal.first().map(|b| b & 0x1F) == Some(7) {
                    f.add_sps(&nal);
                }
            }
        }
        f
    }

    /// Takes a sequence parameter set (NAL header byte first).
    pub fn add_sps(&mut self, nal: &[u8]) {
        let Some(info) = SequenceInfo::h264(nal) else { return };
        self.log2_max_frame_num = info.log2_max_frame_num;
        self.frame_mbs_only = info.frame_mbs_only;
        self.separate_colour_plane = info.separate_colour_plane;
        self.known = true;
    }

    /// The field a slice (NAL header byte first) belongs to; None for a frame picture or before a
    /// sequence parameter set.
    pub fn field(&self, slice: &[u8]) -> Option<Field> {
        if !self.known || self.frame_mbs_only || slice.len() <= 1 {
            return None;
        }
        let body = &slice[1..];
        let data = rbsp(&body[..body.len().min(32)]);
        let mut b = BitReader::new(&data);
        b.ue()?;
        b.ue()?;
        b.ue()?;
        if self.separate_colour_plane {
            b.skip(2);
        }
        let frame_num = b.read(self.log2_max_frame_num)?;
        if b.read(1) != Some(1) {
            return None;
        }
        let bottom = b.read(1)?;
        Some(Field { frame_num, bottom: bottom == 1 })
    }
}

/// Whether decoding can start at the frame made of these NAL units: an H.264 IDR picture or an
/// intra picture with a recovery point SEI that recovers there exactly (§D.2.8), or an HEVC IRAP
/// picture.
pub fn is_keyframe(bytes: &[u8], units: &[Range<usize>], codec: NalCodec) -> bool {
    picture(bytes, units, codec).is_keyframe()
}

/// What the frame made of these NAL units means to a reader starting somewhere other than the
/// first frame. H.264: IDR pictures are closed random-access points, an intra picture with a
/// recovery point SEI (recovery_frame_cnt 0, exact_match_flag 1) an open one with its
/// broken_link_flag; other pictures are read by their first slice's type. HEVC (§7.4.2.2): IDR
/// pictures are closed random-access points, CRA open ones and BLA ones with a broken link;
/// RASL pictures lead and predict from before, RADL pictures lead and decode.
pub fn picture(bytes: &[u8], units: &[Range<usize>], codec: NalCodec) -> Picture {
    let mut recovered: Option<bool> = None;
    for u in units {
        if !codec.is_base_layer(bytes, u) {
            continue;
        }
        let t = codec.unit_type(bytes[u.start]);
        match codec {
            NalCodec::H264 => match t {
                5 => return Picture::RandomAccess { closed: true, broken_link: false },
                6 if u.len() > 1 => {
                    if let Some(broken_link) = recovery_point(&rbsp(&bytes[u.start + 1..u.end])) {
                        recovered = Some(broken_link);
                    }
                }
                1 | 2 if u.len() > 1 => {
                    let data = rbsp(&bytes[u.start + 1..u.end.min(u.start + 16)]);
                    let mut b = BitReader::new(&data);
                    let _ = b.ue();
                    return match b.ue().map(|t| t % 5) {
                        Some(2 | 4) => match recovered {
                            Some(broken_link) => Picture::RandomAccess { closed: false, broken_link },
                            None => Picture::Intra,
                        },
                        Some(1) => Picture::Bidirectional,
                        Some(_) => Picture::Inter,
                        None => Picture::Unknown,
                    };
                }
                _ => {}
            },
            NalCodec::Hevc => match t {
                16..=18 => return Picture::RandomAccess { closed: false, broken_link: true },
                19 | 20 => return Picture::RandomAccess { closed: true, broken_link: false },
                21..=23 => return Picture::RandomAccess { closed: false, broken_link: false },
                8 | 9 => return Picture::Bidirectional,
                6 | 7 => return Picture::Contained,
                0..=15 => return Picture::Inter,
                _ => {}
            },
        }
    }
    Picture::Unknown
}

/// The broken_link_flag of an H.264 recovery point SEI message in the SEI payload `p` that makes
/// its picture an exact random-access point (recovery_frame_cnt 0, exact_match_flag 1).
fn recovery_point(p: &[u8]) -> Option<bool> {
    let mut i = 0usize;
    while i + 1 < p.len() {
        let mut kind = 0usize;
        while i < p.len() && p[i] == 0xFF {
            kind += 255;
            i += 1;
        }
        kind += *p.get(i)? as usize;
        i += 1;
        let mut size = 0usize;
        while i < p.len() && p[i] == 0xFF {
            size += 255;
            i += 1;
        }
        size += *p.get(i)? as usize;
        i += 1;
        let body = p.get(i..i + size)?;
        if kind == 6 {
            let mut b = BitReader::new(body);
            let count = b.ue()?;
            let exact = b.read(1)? == 1;
            let broken_link = b.read(1)? == 1;
            return (count == 0 && exact).then_some(broken_link);
        }
        i += size;
    }
    None
}

/// The length-size of an avcC / hvcC record (1, 2 or 4).
pub fn length_size(record: &[u8], codec: NalCodec) -> usize {
    let index = if codec == NalCodec::H264 { 4 } else { 21 };
    if record.len() <= index {
        return 4;
    }
    (record[index] & 3) as usize + 1
}

impl Track {
    /// This video track with a new avcC / hvcC configuration and the picture its SPS describes.
    pub fn reconfigured(&self, record: Vec<u8>, info: &SequenceInfo) -> Track {
        let mut t = self.clone();
        t.codec_private = Some(record);
        t.display_width = None;
        t.display_height = None;
        info.apply(&mut t);
        t
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn picture_of(nals: &[&[u8]], codec: NalCodec) -> Picture {
        let bytes: Vec<u8> = nals.iter().flat_map(|n| [&[0u8, 0, 1][..], n].concat()).collect();
        picture(&bytes, &annexb_units(&bytes), codec)
    }

    // first_mb_in_slice 0, then slice_type 7 (I), 5 (P) or 6 (B).
    const I_SLICE: &[u8] = &[0x21, 0x88, 0x80];
    const P_SLICE: &[u8] = &[0x21, 0x98, 0x80];
    const B_SLICE: &[u8] = &[0x01, 0x9C, 0x80];

    /// A recovery point SEI: recovery_frame_cnt (0 or 1), exact_match_flag, broken_link_flag.
    fn recovery_sei(count_one: bool, exact: bool, broken: bool) -> Vec<u8> {
        // ue(0) is "1", ue(1) is "010"; then the two flags, changing_slice_group_idc 00, stop bit.
        let mut bits: Vec<u8> = if count_one { vec![0, 1, 0] } else { vec![1] };
        bits.extend([exact as u8, broken as u8, 0, 0, 1]);
        bits.resize(bits.len().div_ceil(8) * 8, 0);
        let body: Vec<u8> = bits.chunks(8).map(|c| c.iter().fold(0u8, |a, &b| a << 1 | b)).collect();
        [vec![0x06, 0x06, body.len() as u8], body, vec![0x80]].concat()
    }

    #[test]
    fn h264_keyframes_are_idr_or_exact_recovery_points() {
        assert_eq!(picture_of(&[&[0x65, 0x88, 0x80]], NalCodec::H264), Picture::RandomAccess { closed: true, broken_link: false });
        // An I slice alone is no keyframe (the old rule called it one).
        assert_eq!(picture_of(&[I_SLICE], NalCodec::H264), Picture::Intra);
        let bytes = [0, 0, 1, 0x21, 0x88, 0x80];
        assert!(!is_keyframe(&bytes, &annexb_units(&bytes), NalCodec::H264));
        let sei = recovery_sei(false, true, false);
        assert_eq!(picture_of(&[&sei, I_SLICE], NalCodec::H264), Picture::RandomAccess { closed: false, broken_link: false });
        let sei = recovery_sei(false, true, true);
        assert_eq!(picture_of(&[&sei, I_SLICE], NalCodec::H264), Picture::RandomAccess { closed: false, broken_link: true });
        // Recovery later, or only approximately: not a point to start from.
        assert_eq!(picture_of(&[&recovery_sei(true, true, false), I_SLICE], NalCodec::H264), Picture::Intra);
        assert_eq!(picture_of(&[&recovery_sei(false, false, false), I_SLICE], NalCodec::H264), Picture::Intra);
        assert_eq!(picture_of(&[P_SLICE], NalCodec::H264), Picture::Inter);
        assert_eq!(picture_of(&[B_SLICE], NalCodec::H264), Picture::Bidirectional);
    }

    #[test]
    fn hevc_pictures_follow_their_nal_types() {
        let nal = |t: u8| vec![t << 1, 0x01, 0x80];
        assert_eq!(picture_of(&[&nal(19)], NalCodec::Hevc), Picture::RandomAccess { closed: true, broken_link: false });
        assert_eq!(picture_of(&[&nal(21)], NalCodec::Hevc), Picture::RandomAccess { closed: false, broken_link: false });
        assert_eq!(picture_of(&[&nal(16)], NalCodec::Hevc), Picture::RandomAccess { closed: false, broken_link: true });
        assert_eq!(picture_of(&[&nal(8)], NalCodec::Hevc), Picture::Bidirectional);
        assert_eq!(picture_of(&[&nal(7)], NalCodec::Hevc), Picture::Contained);
        assert_eq!(picture_of(&[&nal(32), &nal(1)], NalCodec::Hevc), Picture::Inter);
    }
}
