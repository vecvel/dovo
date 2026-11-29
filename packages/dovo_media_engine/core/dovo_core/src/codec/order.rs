//! Presentation order of H.264 / HEVC frames handed over in decode order, for containers that
//! store no presentation times (AVI, ASF, raw streams): each frame's picture order count, and the
//! display index that count gives it within its sequence. Also the configuration-record helpers
//! for streams whose parameter sets come in-band.

use std::collections::HashMap;
use std::ops::Range;

use super::bits::BitReader;
use super::nal::{self, NalCodec, ParameterSets, SequenceInfo, record_parameter_sets};
use crate::media::{Track, TrackKind};

/// The NAL codec of an AVC / HEVC track, None for other codecs.
pub fn codec_of(track: &Track) -> Option<NalCodec> {
    NalCodec::of(&track.codec_id)
}

/// Whether `track` is AVC / HEVC whose record is missing or carries no parameter sets (the
/// encoder put them in the stream, at its keyframes).
pub fn lacks_parameter_sets(track: &Track) -> bool {
    if track.kind != TrackKind::Video {
        return false;
    }
    let Some(codec) = codec_of(track) else { return false };
    match &track.codec_private {
        None => true,
        Some(record) => record_parameter_sets(record, codec).is_empty(),
    }
}

/// A complete record for `track` from the parameter sets in `frame` (length-prefixed NAL units, as
/// its record's length size says), None when the frame doesn't carry all of them.
pub fn completed_record(track: &Track, frame: &[u8]) -> Option<Vec<u8>> {
    let codec = codec_of(track)?;
    let r: &[u8] = track.codec_private.as_deref().unwrap_or(&[]);
    let length_size = match codec {
        NalCodec::H264 => {
            if r.len() > 4 {
                (r[4] & 3) as usize + 1
            } else {
                4
            }
        }
        NalCodec::Hevc => {
            if r.len() > 21 {
                (r[21] & 3) as usize + 1
            } else {
                4
            }
        }
    };
    let mut sets = ParameterSets::new(codec);
    sets.collect(frame, &nal::length_prefixed_units(frame, length_size));
    if !sets.is_complete() {
        return None;
    }
    let mut record = sets.record()?;
    // The new record keeps the stream's own NAL length size.
    match codec {
        NalCodec::H264 if record.len() > 4 => record[4] = 0xFC | (length_size - 1) as u8,
        NalCodec::Hevc if record.len() > 21 => record[21] = record[21] & 0xFC | (length_size - 1) as u8,
        _ => {}
    }
    Some(record)
}

/// One frame's place in presentation order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Picture {
    /// The full picture order count.
    pub poc: i64,
    /// The count restarts here (IDR, BLA, or a CRA that starts decoding).
    pub restarts: bool,
}

#[derive(Clone, Copy, Debug)]
struct H264Sps {
    log2_max_frame_num: i64,
    poc_type: i64,
    log2_max_poc_lsb: i64,
    frame_mbs_only: bool,
    separate_colour_plane: bool,
}

#[derive(Clone, Copy, Debug)]
struct HevcSps {
    log2_max_poc_lsb: i64,
    separate_colour_plane: bool,
}

#[derive(Clone, Copy, Debug)]
struct HevcPps {
    sps: i64,
    output_flag_present: bool,
    extra_slice_header_bits: i64,
}

/// Picture order counts of H.264 / HEVC frames in decode order.
#[derive(Clone, Debug)]
pub struct PictureOrderCounter {
    pub codec: NalCodec,
    h264_sps: HashMap<i64, H264Sps>,
    h264_pps: HashMap<i64, i64>,
    hevc_sps: HashMap<i64, HevcSps>,
    hevc_pps: HashMap<i64, HevcPps>,
    // H.264: prevPicOrderCntMsb / Lsb of the last reference picture; HEVC: of prevTid0Pic.
    prev_msb: i64,
    prev_lsb: i64,
    /// Whether a picture was counted since the start or the last `forget`.
    started: bool,
}

impl PictureOrderCounter {
    pub fn new(codec: NalCodec) -> PictureOrderCounter {
        PictureOrderCounter {
            codec,
            h264_sps: HashMap::new(),
            h264_pps: HashMap::new(),
            hevc_sps: HashMap::new(),
            hevc_pps: HashMap::new(),
            prev_msb: 0,
            prev_lsb: 0,
            started: false,
        }
    }

    pub fn with_record(codec: NalCodec, record: Option<&[u8]>) -> PictureOrderCounter {
        let mut c = PictureOrderCounter::new(codec);
        if let Some(record) = record {
            c.add_sets(&record_parameter_sets(record, codec));
        }
        c
    }

    /// After a seek: the next IRAP starts decoding (a CRA then restarts the count).
    pub fn forget(&mut self) {
        self.started = false;
    }

    pub fn add_sets(&mut self, nals: &[Vec<u8>]) {
        for nal in nals {
            if !nal.is_empty() {
                self.add_set(nal);
            }
        }
    }

    /// Takes the parameter sets among `units` of `bytes`.
    pub fn add_unit_sets(&mut self, bytes: &[u8], units: &[Range<usize>]) {
        for u in units {
            if !self.codec.is_base_layer(bytes, u) {
                continue;
            }
            let t = self.codec.unit_type(bytes[u.start]);
            let is_set = if self.codec == NalCodec::H264 { t == 7 || t == 8 } else { t == 33 || t == 34 };
            if is_set {
                self.add_set(&bytes[u.clone()]);
            }
        }
    }

    fn add_set(&mut self, nal: &[u8]) {
        match (self.codec, self.codec.unit_type(nal[0])) {
            (NalCodec::H264, 7) => {
                // Both widths are 4 to 16 bits; a damaged set beyond that gives counts in the trillions.
                let Some(info) = SequenceInfo::h264(nal) else { return };
                if !(4..=16).contains(&info.log2_max_poc_lsb) || !(4..=16).contains(&info.log2_max_frame_num) {
                    return;
                }
                self.h264_sps.insert(
                    info.id,
                    H264Sps {
                        log2_max_frame_num: info.log2_max_frame_num,
                        poc_type: info.poc_type,
                        log2_max_poc_lsb: info.log2_max_poc_lsb,
                        frame_mbs_only: info.frame_mbs_only,
                        separate_colour_plane: info.separate_colour_plane,
                    },
                );
            }
            (NalCodec::H264, 8) => {
                let body = &nal[1..];
                let data = nal::rbsp(&body[..body.len().min(8)]);
                let mut b = BitReader::new(&data);
                let (Some(pps), Some(sps)) = (b.ue(), b.ue()) else { return };
                self.h264_pps.insert(pps, sps);
            }
            (NalCodec::Hevc, 33) => {
                let Some(info) = SequenceInfo::hevc(nal) else { return };
                if !(4..=16).contains(&info.log2_max_poc_lsb) {
                    return;
                }
                self.hevc_sps
                    .insert(info.id, HevcSps { log2_max_poc_lsb: info.log2_max_poc_lsb, separate_colour_plane: info.separate_colour_plane });
            }
            (NalCodec::Hevc, 34) => {
                let body = if nal.len() > 2 { &nal[2..] } else { &[][..] };
                let data = nal::rbsp(&body[..body.len().min(12)]);
                let mut b = BitReader::new(&data);
                let Some(pps) = b.ue() else { return };
                let Some(sps) = b.ue() else { return };
                b.skip(1);
                let output = b.flag();
                let Some(extra) = b.read(3) else { return };
                self.hevc_pps.insert(pps, HevcPps { sps, output_flag_present: output, extra_slice_header_bits: extra });
            }
            _ => {}
        }
    }

    /// The order count of the frame made of `units` (in-band parameter sets are taken first), or
    /// None when it has no readable slice or its codec settings don't order pictures by count.
    pub fn picture(&mut self, bytes: &[u8], units: &[Range<usize>]) -> Option<Picture> {
        self.add_unit_sets(bytes, units);
        for u in units {
            if !self.codec.is_base_layer(bytes, u) {
                continue;
            }
            let header = bytes[u.start];
            match self.codec {
                NalCodec::H264 => {
                    let t = (header & 0x1F) as i64;
                    // Slices and data partition A (which carries the slice header).
                    if t != 1 && t != 2 && t != 5 {
                        continue;
                    }
                    return self.h264_picture(bytes, u, t, header & 0x60 != 0);
                }
                NalCodec::Hevc => {
                    let t = ((header >> 1) & 0x3F) as i64;
                    if !(t <= 21 && !(10..16).contains(&t) && u.len() > 3) {
                        continue;
                    }
                    // A later slice segment of the picture: the first one carries the count.
                    if bytes[u.start + 2] & 0x80 == 0 {
                        continue;
                    }
                    let temporal_id = (bytes[u.start + 1] & 7) as i64 - 1;
                    return self.hevc_picture(bytes, u, t, temporal_id);
                }
            }
        }
        None
    }

    fn h264_picture(&mut self, bytes: &[u8], u: &Range<usize>, t: i64, reference: bool) -> Option<Picture> {
        let data = nal::rbsp(&bytes[u.start + 1..u.end.min(u.start + 40)]);
        let mut b = BitReader::new(&data);
        b.ue()?;
        b.ue()?;
        let pps_id = b.ue()?;
        let sps_id = *self.h264_pps.get(&pps_id)?;
        let sps = *self.h264_sps.get(&sps_id)?;
        if sps.poc_type != 0 {
            return None;
        }
        if sps.separate_colour_plane {
            b.skip(2);
        }
        b.skip(sps.log2_max_frame_num);
        if !sps.frame_mbs_only && b.flag() {
            b.skip(1);
        }
        if t == 5 {
            let _ = b.ue();
        }
        let lsb = b.read(sps.log2_max_poc_lsb)?;
        let restarts = t == 5;
        let msb = if restarts { 0 } else { msb(lsb, self.prev_lsb, self.prev_msb, 1 << sps.log2_max_poc_lsb) };
        if restarts {
            self.prev_msb = 0;
            self.prev_lsb = 0;
        }
        if reference {
            self.prev_msb = msb;
            self.prev_lsb = lsb;
        }
        self.started = true;
        Some(Picture { poc: msb + lsb, restarts })
    }

    fn hevc_picture(&mut self, bytes: &[u8], u: &Range<usize>, t: i64, temporal_id: i64) -> Option<Picture> {
        let data = nal::rbsp(&bytes[u.start + 2..u.end.min(u.start + 40)]);
        let mut b = BitReader::new(&data);
        b.skip(1);
        let irap = t >= 16;
        if irap {
            b.skip(1);
        }
        let pps_id = b.ue()?;
        let pps = *self.hevc_pps.get(&pps_id)?;
        let sps = *self.hevc_sps.get(&pps.sps)?;
        b.skip(pps.extra_slice_header_bits);
        b.ue()?;
        if pps.output_flag_present {
            b.skip(1);
        }
        if sps.separate_colour_plane {
            b.skip(2);
        }
        let idr = t == 19 || t == 20;
        let mut lsb = 0;
        if !idr {
            lsb = b.read(sps.log2_max_poc_lsb)?;
        }
        // NoRaslOutputFlag: IDR, BLA, and a CRA where decoding starts.
        let restarts = idr || (16..=18).contains(&t) || (t == 21 && !self.started);
        let msb = if restarts { 0 } else { msb(lsb, self.prev_lsb, self.prev_msb, 1 << sps.log2_max_poc_lsb) };
        // prevTid0Pic: temporal layer 0, not a leading or sub-layer non-reference picture.
        let leading = (6..=9).contains(&t);
        let sub_layer_non_reference = t <= 14 && t % 2 == 0;
        if temporal_id == 0 && !leading && !sub_layer_non_reference {
            self.prev_msb = msb;
            self.prev_lsb = lsb;
        }
        self.started = true;
        Some(Picture { poc: msb + lsb, restarts })
    }
}

/// PicOrderCntMsb from the coded lsb and the previous picture's (both codecs share the rule).
fn msb(lsb: i64, prev_lsb: i64, prev_msb: i64, max_lsb: i64) -> i64 {
    if lsb < prev_lsb && prev_lsb - lsb >= max_lsb / 2 {
        return prev_msb + max_lsb;
    }
    if lsb > prev_lsb && lsb - prev_lsb > max_lsb / 2 {
        return prev_msb - max_lsb;
    }
    prev_msb
}

#[derive(Clone, Copy, Debug)]
struct Held {
    poc: i64,
    /// Fed while priming after a seek: its index is not handed out.
    primed: bool,
}

/// Display indexes for frames handed over in decode order: a sequence (from one restart to the
/// next) is held until its head ends (the first picture after the anchor in display order), then
/// every frame's index is its count's distance from the sequence's smallest count, in steps.
#[derive(Clone, Debug)]
pub struct PresentationReorder {
    /// The order count step between consecutive frames (H.264 frames step by 2, HEVC by 1); a
    /// step that doesn't divide the counts seen shrinks to their common divisor.
    step: i64,
    held: Vec<Held>,
    in_head: bool,
    started: bool,
    base: i64,
    min_poc: i64,
    anchor_poc: i64,
    last_poc: i64,
    /// One past the highest display index handed out.
    next_display: i64,
    handed_out: bool,
}

impl PresentationReorder {
    pub fn new(codec: NalCodec) -> PresentationReorder {
        PresentationReorder {
            step: if codec == NalCodec::H264 { 2 } else { 1 },
            held: Vec::new(),
            in_head: false,
            started: false,
            base: 0,
            min_poc: 0,
            anchor_poc: 0,
            last_poc: 0,
            next_display: 0,
            handed_out: false,
        }
    }

    /// Frames waiting for their sequence's head to end.
    pub fn held_count(&self) -> usize {
        self.held.iter().filter(|h| !h.primed).count()
    }

    /// Starts over (after a seek): the next frame begins a sequence.
    pub fn reset(&mut self) {
        self.held.clear();
        self.in_head = false;
        self.started = false;
        self.handed_out = false;
    }

    /// Takes the frame at `decode_index` in decode order (`picture` None: no readable count, it
    /// follows the one before); the display indexes of the frames this releases, oldest first.
    pub fn push(&mut self, picture: Option<Picture>, decode_index: i64) -> Vec<i64> {
        self.add(picture, decode_index, false)
    }

    /// A frame before the seek target, fed only to rebuild the order (its index is never returned).
    pub fn prime(&mut self, picture: Option<Picture>, decode_index: i64) {
        let _ = self.add(picture, decode_index, true);
    }

    /// Hands out every held frame (the end of the stream).
    pub fn flush(&mut self) -> Vec<i64> {
        if self.in_head { self.finish_head() } else { Vec::new() }
    }

    fn add(&mut self, picture: Option<Picture>, decode_index: i64, primed: bool) -> Vec<i64> {
        let poc = picture.map_or(self.last_poc + self.step, |p| p.poc);
        self.last_poc = poc;
        if picture.is_some_and(|p| p.restarts) || !self.started {
            let out = if self.in_head { self.finish_head() } else { Vec::new() };
            self.base = if self.handed_out { self.next_display.max(decode_index) } else { decode_index };
            self.started = true;
            self.min_poc = poc;
            self.anchor_poc = poc;
            self.in_head = true;
            self.held.push(Held { poc, primed });
            return out;
        }
        if self.in_head {
            self.held.push(Held { poc, primed });
            self.min_poc = self.min_poc.min(poc);
            // The first trailing picture ends the head; a head this long has no leading pictures left.
            return if poc > self.anchor_poc || self.held.len() >= 34 { self.finish_head() } else { Vec::new() };
        }
        let index = self.place(poc);
        if primed { Vec::new() } else { vec![index] }
    }

    fn finish_head(&mut self) -> Vec<i64> {
        self.in_head = false;
        for i in 0..self.held.len() {
            let d = self.held[i].poc - self.min_poc;
            if d % self.step != 0 {
                self.step = gcd(self.step, d.abs());
            }
        }
        let held = std::mem::take(&mut self.held);
        let mut out = Vec::with_capacity(held.len());
        for h in &held {
            let index = self.place(h.poc);
            if !h.primed {
                out.push(index);
            }
        }
        self.held = held;
        self.held.clear();
        out
    }

    fn place(&mut self, poc: i64) -> i64 {
        let delta = poc - self.min_poc;
        if delta % self.step != 0 {
            self.step = gcd(self.step, delta.abs());
        }
        let index = self.base + delta.max(0) / self.step;
        self.next_display = self.next_display.max(index + 1);
        self.handed_out = true;
        index
    }
}

fn gcd(a: i64, b: i64) -> i64 {
    if b == 0 { a.max(1) } else { gcd(b, a % b) }
}
