//! FLV (version 10.1) and its enhanced extension for HEVC, AV1, VP9, Opus, FLAC, AC-3 and E-AC-3.
//!
//! - Tags: audio (8), video (9) and script data (18) with 24+8-bit millisecond decode times.
//! - Enhanced multitrack tags (one tag carrying several tracks, each with its own id and maybe its
//!   own codec): every track id is its own track; id 0 and legacy tags are the default track of
//!   their kind. Modifier extensions (timestamp offsets) are skipped.
//! - Video: H.264 / HEVC arrive length-prefixed; the sequence header is the avcC / hvcC record,
//!   and each frame's composition offset turns its decode time into its presentation time. The
//!   first keyframe's HDR SEI messages and Dolby Vision RPUs fill the track's colour.
//! - Audio: AAC (the sequence header is the AudioSpecificConfig), MP3, PCM, the enhanced codecs.
//! - A sequence header mid-stream that differs from the track's becomes a new format handed out
//!   with the next frame.
//! - onMetaData (AMF0): the duration, and a keyframe index (times and file positions) when the
//!   muxer wrote one; without it the first seek walks the tag headers once and keeps the index.

use std::collections::{BTreeMap, HashMap, VecDeque};

use crate::codec::aac;
use crate::codec::audio_frames::{self, FrameHeader, FrameKind};
use crate::codec::nal::{self, NalCodec, SequenceInfo};
use crate::codec::signals::StreamSignals;
use crate::io::{self, Cursor, Source};
use crate::media::{CAP_KEYFRAME_INDEX, Container, Packet, Reader, Track, TrackKind};

/// Track numbers: the default track of each kind keeps the tag type as its number; other
/// multitrack ids are numbered above them.
const VIDEO_TRACK: i64 = 9;
const AUDIO_TRACK: i64 = 8;

fn number(video: bool, id: i64) -> i64 {
    if id == 0 {
        if video { VIDEO_TRACK } else { AUDIO_TRACK }
    } else {
        (if video { 0x100 } else { 0x200 }) + id
    }
}

/// What each track's tags need while reading.
struct TrackState {
    /// AAC: frames wait for the AudioSpecificConfig.
    aac: bool,
    /// A configuration changed by a sequence header mid-stream, handed out with the next frame.
    pending: Option<Track>,
}

struct Tag {
    kind: u8,
    offset: i64,
    data_offset: i64,
    size: usize,
    time_ms: i64,
}

/// One track's part of a tag: a legacy tag is one unit of track 0; an enhanced multitrack tag
/// holds one unit per track.
struct Unit {
    track_id: i64,
    /// The enhanced FourCC (None for legacy tags).
    four_cc: Option<String>,
    /// Enhanced packet type (video: 0 sequence start, 1 coded frames, 3 frames without composition
    /// offset; audio: 0 sequence start, 1 coded frames); legacy tags: -1.
    packet_type: i64,
    frame_type: i64,
    /// The unit's bytes after its headers (for legacy tags: the whole tag body).
    payload: std::ops::Range<usize>,
}

enum VideoTag {
    /// A sequence header: the avcC / hvcC record (or the enhanced codec's configuration).
    Config(Vec<u8>),
    Frame { start: usize, cts: i64, frame_type: i64 },
    Other,
}

pub struct FlvReader {
    tracks: Vec<Track>,
    duration_ns: i64,
    cursor: Cursor,
    first_tag: i64,
    /// Keyframes as (time ns, tag offset), in time order.
    keyframes: Vec<(i64, i64)>,
    keyframes_scanned: bool,
    states: HashMap<i64, TrackState>,
    metadata_size: Option<(i64, i64)>,
    metadata_frame_rate: Option<f64>,
    /// Packets of a multitrack tag beyond the first, handed out before the next tag is read.
    queued: VecDeque<Packet>,
}

fn latin1(b: &[u8]) -> String {
    b.iter().map(|&c| c as char).collect()
}

fn signed24(d: &[u8], i: usize) -> i64 {
    if i + 3 > d.len() {
        return 0;
    }
    let v = (d[i] as i64) << 16 | (d[i + 1] as i64) << 8 | d[i + 2] as i64;
    if v & 0x80_0000 != 0 { v - 0x100_0000 } else { v }
}

fn needs_config(codec_id: &str) -> bool {
    codec_id == nal::H264_ID || codec_id == nal::HEVC_ID
}

/// The units of an audio (8) or video (9) tag body `d`.
fn units(d: &[u8], video: bool) -> Vec<Unit> {
    let Some(&first) = d.first() else { return Vec::new() };
    let enhanced = if video { first & 0x80 != 0 } else { first >> 4 == 9 };
    if !enhanced {
        return vec![Unit { track_id: 0, four_cc: None, packet_type: -1, frame_type: (first >> 4) as i64, payload: 0..d.len() }];
    }
    let n = d.len() as i64;
    let frame_type = if video { ((first >> 4) & 7) as i64 } else { 1 };
    let mut packet_type = (first & 0x0F) as i64;
    let mut at: i64 = 1;
    // Modifier extensions (timestamp offsets): skipped, each names the packet type after it.
    while packet_type == 7 {
        if at >= n {
            return Vec::new();
        }
        let mut size = d[at as usize] as i64 + 1;
        at += 1;
        if size == 256 {
            if at + 2 > n {
                return Vec::new();
            }
            size = io::u16_be(d, at as usize) as i64 + 1;
            at += 2;
        }
        at += size;
        if at >= n {
            return Vec::new();
        }
        packet_type = (d[at as usize] & 0x0F) as i64;
        at += 1;
    }
    let four_cc = |i: i64| -> Option<String> { (i >= 0 && i + 4 <= n).then(|| latin1(&d[i as usize..i as usize + 4])) };
    let multitrack = if video { 6 } else { 5 };
    if packet_type != multitrack {
        let Some(code) = four_cc(at) else { return Vec::new() };
        return vec![Unit { track_id: 0, four_cc: Some(code), packet_type, frame_type, payload: (at + 4) as usize..d.len() }];
    }
    // Multitrack: one track with one codec, several tracks of one codec, or several codecs.
    if at >= n {
        return Vec::new();
    }
    let kind = (d[at as usize] >> 4) as i64;
    let inner = (d[at as usize] & 0x0F) as i64;
    at += 1;
    let mut shared = None;
    if kind != 2 {
        shared = four_cc(at);
        at += 4;
    }
    let mut out = Vec::new();
    while at < n && out.len() < 64 {
        let id = d[at as usize] as i64;
        at += 1;
        let mut code = shared.clone();
        if kind == 2 {
            code = four_cc(at);
            at += 4;
        }
        let mut size = n - at;
        if kind != 0 {
            if at + 3 > n {
                break;
            }
            let a = at as usize;
            size = (d[a] as i64) << 16 | (d[a + 1] as i64) << 8 | d[a + 2] as i64;
            at += 3;
        }
        let Some(code) = code else { break };
        if size < 0 || at + size > n {
            break;
        }
        out.push(Unit { track_id: id, four_cc: Some(code), packet_type: inner, frame_type, payload: at as usize..(at + size) as usize });
        at += size;
        if kind == 0 {
            break;
        }
    }
    out
}

/// The SPS of an avcC / hvcC record.
pub fn record_sequence_info(r: &[u8], codec: NalCodec) -> Option<SequenceInfo> {
    match codec {
        NalCodec::H264 => {
            if r.len() <= 8 || r[5] & 0x1F == 0 {
                return None;
            }
            let length = (r[6] as usize) << 8 | r[7] as usize;
            if 8 + length > r.len() {
                return None;
            }
            SequenceInfo::h264(&r[8..8 + length])
        }
        NalCodec::Hevc => {
            if r.len() <= 23 {
                return None;
            }
            let mut i = 23;
            for _ in 0..r[22] {
                if i + 3 > r.len() {
                    return None;
                }
                let kind = r[i] & 0x3F;
                let count = (r[i + 1] as usize) << 8 | r[i + 2] as usize;
                i += 3;
                for _ in 0..count {
                    if i + 2 > r.len() {
                        return None;
                    }
                    let length = (r[i] as usize) << 8 | r[i + 1] as usize;
                    i += 2;
                    if i + length > r.len() {
                        return None;
                    }
                    if kind == 33 {
                        return SequenceInfo::hevc(&r[i..i + length]);
                    }
                    i += length;
                }
            }
            None
        }
    }
}

fn parse_video(d: &[u8], unit: &Unit, codec_id: &str) -> VideoTag {
    let p = &unit.payload;
    if unit.four_cc.is_some() {
        return match unit.packet_type {
            0 => {
                if p.is_empty() {
                    VideoTag::Other
                } else {
                    VideoTag::Config(d[p.clone()].to_vec())
                }
            }
            1 if needs_config(codec_id) => {
                if p.len() > 3 && unit.frame_type != 5 {
                    VideoTag::Frame { start: p.start + 3, cts: signed24(d, p.start), frame_type: unit.frame_type }
                } else {
                    VideoTag::Other
                }
            }
            1 | 3 => {
                if !p.is_empty() && unit.frame_type != 5 {
                    VideoTag::Frame { start: p.start, cts: 0, frame_type: unit.frame_type }
                } else {
                    VideoTag::Other
                }
            }
            _ => VideoTag::Other,
        };
    }
    let frame_type = unit.frame_type;
    let codec = d[0] & 0x0F;
    if codec == 7 || codec == 12 {
        if d.len() <= 5 {
            return VideoTag::Other;
        }
        return match d[1] {
            0 => VideoTag::Config(d[5..].to_vec()),
            1 => {
                if frame_type == 5 {
                    VideoTag::Other
                } else {
                    VideoTag::Frame { start: 5, cts: signed24(d, 2), frame_type }
                }
            }
            _ => VideoTag::Other,
        };
    }
    let start = if codec == 4 || codec == 5 { 2 } else { 1 };
    if d.len() > start && frame_type != 5 { VideoTag::Frame { start, cts: 0, frame_type } } else { VideoTag::Other }
}

fn audio_header(kind: FrameKind, bytes: &[u8]) -> Option<FrameHeader> {
    audio_frames::frame_header(kind, bytes)
}

impl FlvReader {
    pub fn open(source: Source) -> Option<FlvReader> {
        let mut cursor = Cursor::new(source);
        let header = cursor.read(9)?;
        if !header.starts_with(b"FLV") {
            return None;
        }
        let first_tag = io::be(&header, 5, 4) as i64 + 4;
        cursor.seek(first_tag);
        let mut r = FlvReader {
            tracks: Vec::new(),
            duration_ns: 0,
            cursor,
            first_tag,
            keyframes: Vec::new(),
            keyframes_scanned: false,
            states: HashMap::new(),
            metadata_size: None,
            metadata_frame_rate: None,
            queued: VecDeque::new(),
        };
        r.read_header_tags();
        if r.tracks.is_empty() {
            return None;
        }
        if r.duration_ns == 0 {
            r.duration_ns = r.last_tag_time_ns();
        }
        r.cursor.seek(first_tag);
        Some(r)
    }

    fn read_tag(&mut self) -> Option<Tag> {
        let offset = self.cursor.position();
        let h = self.cursor.read(11)?;
        let size = io::be(&h, 1, 3) as usize;
        let time = io::be(&h, 4, 3) as i64 | (h[7] as i64) << 24;
        let tag = Tag { kind: h[0] & 0x1F, offset, data_offset: offset + 11, size, time_ms: time };
        if tag.data_offset + size as i64 > self.cursor.size() {
            return None;
        }
        Some(tag)
    }

    fn skip_past(&mut self, tag: &Tag) {
        self.cursor.seek(tag.data_offset + tag.size as i64 + 4);
    }

    /// The tags before the media starts: metadata and every track's sequence header (or first frame).
    fn read_header_tags(&mut self) {
        let mut found: BTreeMap<i64, Track> = BTreeMap::new();
        // H.264 / HEVC: each track's first keyframe's SEI messages and Dolby Vision units.
        let mut signals: HashMap<i64, StreamSignals> = HashMap::new();
        let mut count = 0;
        let mut quiet_tags = 0;
        while count < 400 && self.cursor.position() < self.first_tag + 8 * 1024 * 1024 {
            let Some(tag) = self.read_tag() else { break };
            count += 1;
            let stop = self.header_tag(&tag, &mut found, &mut signals, &mut quiet_tags);
            self.skip_past(&tag);
            if stop {
                break;
            }
        }
        for (n, s) in &signals {
            if let Some(t) = found.get_mut(n) {
                s.apply(t);
            }
        }
        let mut video: Vec<Track> = found.values().filter(|t| t.kind == TrackKind::Video).cloned().collect();
        let mut audio: Vec<Track> = found.values().filter(|t| t.kind == TrackKind::Audio).cloned().collect();
        for (i, t) in video.iter_mut().enumerate() {
            t.is_default = i == 0;
        }
        for (i, t) in audio.iter_mut().enumerate() {
            t.is_default = i == 0;
        }
        self.tracks = video;
        self.tracks.extend(audio);
    }

    /// One tag of the header walk; true when the walk is done.
    fn header_tag(
        &mut self,
        tag: &Tag,
        found: &mut BTreeMap<i64, Track>,
        signals: &mut HashMap<i64, StreamSignals>,
        quiet_tags: &mut i64,
    ) -> bool {
        if tag.size == 0 {
            return false;
        }
        let Some(data) = self.cursor.read(tag.size.min(4 * 1024 * 1024)) else { return false };
        if tag.kind == 18 {
            self.read_metadata(&data);
            return false;
        }
        if tag.kind != 8 && tag.kind != 9 {
            return false;
        }
        let video = tag.kind == 9;
        let mut discovered = false;
        for unit in units(&data, video) {
            let n = number(video, unit.track_id);
            let known = found.get(&n).cloned();
            if video {
                let unconfigured = known.as_ref().is_none_or(|k| k.codec_private.is_none());
                let made = if unconfigured { self.video_track(&data, &unit, n) } else { None };
                if let Some(t) = made {
                    discovered = discovered || known.is_none();
                    if t.codec_private.is_some() && NalCodec::of(&t.codec_id).is_some() {
                        signals.insert(n, StreamSignals::default());
                    }
                    found.insert(n, t);
                } else if signals.contains_key(&n) {
                    let Some(t) = known else { continue };
                    let Some(codec) = NalCodec::of(&t.codec_id) else { continue };
                    let Some(record) = &t.codec_private else { continue };
                    if let VideoTag::Frame { start, frame_type, .. } = parse_video(&data, &unit, &t.codec_id) {
                        let size = nal::length_size(record, codec);
                        let frame = &data[start..unit.payload.end];
                        signals.get_mut(&n).unwrap().scan_frame(frame, size, codec, frame_type == 1);
                    }
                }
            } else {
                let needs = match &known {
                    None => true,
                    Some(k) => (self.states.get(&n).is_some_and(|s| s.aac) && k.codec_private.is_none()) || k.sample_rate == 0.0,
                };
                if needs {
                    if let Some(t) = self.audio_track(&data, &unit, n) {
                        discovered = discovered || known.is_none();
                        found.insert(n, t);
                    }
                }
            }
        }
        *quiet_tags = if discovered { 0 } else { *quiet_tags + 1 };
        let ready = !found.is_empty()
            && found.iter().all(|(n, t)| {
                if t.kind == TrackKind::Video {
                    (t.codec_private.is_some() || !needs_config(&t.codec_id)) && signals.get(n).map(|s| s.saw_keyframe) != Some(false)
                } else {
                    (!self.states.get(n).is_some_and(|s| s.aac) || t.codec_private.is_some()) && t.sample_rate > 0.0
                }
            });
        // Every track known and ready, and a while without new ones (multitrack streams announce
        // their tracks at the start).
        ready && (*quiet_tags >= 32 || (found.contains_key(&VIDEO_TRACK) && found.contains_key(&AUDIO_TRACK) && found.len() == 2))
    }

    /// The video track a unit describes (its sequence header, or a frame for codecs without one).
    fn video_track(&mut self, d: &[u8], unit: &Unit, n: i64) -> Option<Track> {
        let &first = d.first()?;
        let mut t = Track { number: n, kind: TrackKind::Video, ..Default::default() };
        if let Some(four_cc) = &unit.four_cc {
            t.codec_id = match four_cc.as_str() {
                "avc1" => nal::H264_ID.to_string(),
                "hvc1" => nal::HEVC_ID.to_string(),
                "av01" => "V_AV1".to_string(),
                "vp09" => "V_VP9".to_string(),
                _ => format!("V_FLV/{four_cc}"),
            };
            // Metadata, sequence end and the like don't describe the track.
            if ![0, 1, 3].contains(&unit.packet_type) {
                return None;
            }
            if unit.packet_type == 0 && !unit.payload.is_empty() {
                t.codec_private = Some(d[unit.payload.clone()].to_vec());
            }
        } else {
            let codec = first & 0x0F;
            match codec {
                7 | 12 => {
                    t.codec_id = if codec == 7 { nal::H264_ID } else { nal::HEVC_ID }.to_string();
                    if d.len() > 5 && d[1] == 0 {
                        t.codec_private = Some(d[5..].to_vec());
                    }
                }
                2 => t.codec_id = "V_FLV1".to_string(),
                4 | 5 => t.codec_id = "V_VP6".to_string(),
                _ => t.codec_id = format!("V_FLV/{codec}"),
            }
        }
        self.states.insert(n, TrackState { aac: false, pending: None });
        if let Some(record) = &t.codec_private {
            if let Some(codec) = NalCodec::of(&t.codec_id) {
                if let Some(info) = record_sequence_info(record, codec) {
                    info.apply(&mut t);
                }
            }
        }
        if t.width == 0 && n == VIDEO_TRACK {
            if let Some(size) = self.metadata_size {
                (t.width, t.height) = size;
            }
        }
        if let Some(rate) = self.metadata_frame_rate {
            if rate > 0.0 && t.default_duration_ns.is_none() {
                t.default_duration_ns = Some(io::ns(1_000_000_000.0 / rate));
            }
        }
        Some(t)
    }

    fn audio_track(&mut self, d: &[u8], unit: &Unit, n: i64) -> Option<Track> {
        let &first = d.first()?;
        let mut t = Track { number: n, kind: TrackKind::Audio, ..Default::default() };
        let mut aac = false;
        if let Some(four_cc) = &unit.four_cc {
            if ![0, 1].contains(&unit.packet_type) {
                return None;
            }
            let start = (unit.packet_type == 0 && !unit.payload.is_empty()).then(|| d[unit.payload.clone()].to_vec());
            match four_cc.as_str() {
                "mp4a" => {
                    aac = true;
                    t.codec_id = "A_AAC".into();
                    t.codec_private = start.clone();
                    if let Some(info) = start.as_deref().and_then(aac::asc_info) {
                        // Explicit SBR (HE-AAC v1 / v2) plays at twice the core rate the config names first.
                        t.sample_rate = (info.sample_rate * if [5, 29].contains(&info.object_type) { 2 } else { 1 }) as f64;
                        t.channels = if info.channels > 0 { info.channels } else { 2 };
                    }
                }
                "Opus" => {
                    t.codec_id = "A_OPUS".into();
                    t.codec_private = start.clone();
                    if let Some(head) = &start {
                        if head.len() >= 19 {
                            t.channels = head[9] as i64;
                            t.sample_rate = 48000.0;
                            t.codec_delay_ns = io::u16_le(head, 10) as i64 * 1_000_000_000 / 48000;
                        }
                    }
                }
                "fLaC" => {
                    t.codec_id = "A_FLAC".into();
                    // The sequence start is the STREAMINFO block's body (or the signature and the
                    // block): the track keeps the signature and the block, as Matroska does.
                    let mut config = start.clone();
                    if let Some(s) = &start {
                        if s.len() == 34 {
                            let mut c = b"fLaC".to_vec();
                            c.extend_from_slice(&[0x80, 0, 0, 34]);
                            c.extend_from_slice(s);
                            config = Some(c);
                        }
                    }
                    t.codec_private = config.clone();
                    if let Some(s) = &config {
                        if s.len() >= 42 && s.starts_with(b"fLaC") {
                            let info = &s[8..42];
                            t.sample_rate = ((info[10] as i64) << 12 | (info[11] as i64) << 4 | (info[12] >> 4) as i64) as f64;
                            t.channels = ((info[12] >> 1) & 7) as i64 + 1;
                            t.bit_depth = Some(((info[12] & 1) << 4 | info[13] >> 4) as i64 + 1);
                        }
                    }
                }
                "ac-3" | "ec-3" => {
                    t.codec_id = if four_cc == "ac-3" { "A_AC3" } else { "A_EAC3" }.into();
                    if unit.packet_type == 1 {
                        if let Some(h) = audio_header(FrameKind::Ac3, &d[unit.payload.clone()]) {
                            t.sample_rate = h.sample_rate;
                            t.channels = h.channels;
                        }
                    }
                }
                ".mp3" => {
                    t.codec_id = "A_MPEG/L3".into();
                    if unit.packet_type == 1 {
                        if let Some(h) = audio_header(FrameKind::Mpeg, &d[unit.payload.clone()]) {
                            t.sample_rate = h.sample_rate;
                            t.channels = h.channels;
                        }
                    }
                }
                _ => t.codec_id = format!("A_FLV/{four_cc}"),
            }
            if start.is_none() && ["A_OPUS", "A_FLAC", "A_AAC"].contains(&t.codec_id.as_str()) {
                return None;
            }
        } else {
            let format = first >> 4;
            t.sample_rate = [5512.5, 11025.0, 22050.0, 44100.0][((first >> 2) & 3) as usize];
            t.channels = if first & 1 == 1 { 2 } else { 1 };
            t.bit_depth = Some(if first & 2 != 0 { 16 } else { 8 });
            match format {
                10 => {
                    aac = true;
                    t.codec_id = "A_AAC".into();
                    if d.len() > 2 && d[1] == 0 {
                        t.codec_private = Some(d[2..].to_vec());
                        // The tag's channel flag is fixed for AAC (stereo): the config tells.
                        if let Some(info) = aac::asc_info(&d[2..]) {
                            if info.channels > 0 {
                                t.channels = info.channels;
                            }
                        }
                    }
                }
                2 | 14 => {
                    t.codec_id = "A_MPEG/L3".into();
                    if format == 14 {
                        t.sample_rate = 8000.0;
                    }
                    if let Some(h) = audio_header(FrameKind::Mpeg, &d[1..]) {
                        t.sample_rate = h.sample_rate;
                        t.channels = h.channels;
                    }
                }
                // Linear PCM, little-endian (8-bit is unsigned).
                0 | 3 => t.codec_id = "A_PCM/INT/LIT".into(),
                11 => t.codec_id = "A_SPEEX".into(),
                7 | 8 => t.codec_id = "A_G711".into(),
                _ => t.codec_id = format!("A_FLV/{format}"),
            }
        }
        self.states.insert(n, TrackState { aac, pending: None });
        Some(t)
    }

    fn read_metadata(&mut self, d: &[u8]) {
        let mut r = Amf0Reader::new(d);
        let Some(Amf0::String(name)) = r.value() else { return };
        if name != "onMetaData" {
            return;
        }
        let Some(Amf0::Object(fields)) = r.value() else { return };
        if let Some(Amf0::Number(seconds)) = fields.get("duration") {
            if *seconds > 0.0 {
                self.duration_ns = io::ns(seconds * 1_000_000_000.0);
            }
        }
        if let (Some(Amf0::Number(w)), Some(Amf0::Number(h))) = (fields.get("width"), fields.get("height")) {
            if *w > 0.0 && *h > 0.0 {
                self.metadata_size = Some((io::int(*w), io::int(*h)));
            }
        }
        if let Some(Amf0::Number(rate)) = fields.get("framerate") {
            self.metadata_frame_rate = Some(*rate);
        }
        if let Some(Amf0::Object(index)) = fields.get("keyframes") {
            if let (Some(Amf0::Array(times)), Some(Amf0::Array(positions))) = (index.get("times"), index.get("filepositions")) {
                for (t, p) in times.iter().zip(positions.iter()) {
                    let (Amf0::Number(seconds), Amf0::Number(offset)) = (t, p) else { continue };
                    if *offset <= 0.0 {
                        continue;
                    }
                    self.keyframes.push((io::ns(seconds * 1_000_000_000.0), io::ns(*offset)));
                }
                self.keyframes.sort_by_key(|k| k.0);
                self.keyframes_scanned = !self.keyframes.is_empty();
            }
        }
    }

    /// The last tag's time, found through the trailing PreviousTagSize.
    fn last_tag_time_ns(&mut self) -> i64 {
        let size = self.cursor.size();
        if size <= self.first_tag + 15 {
            return 0;
        }
        let Some(raw) = self.cursor.source.read(size - 4, 4) else { return 0 };
        let previous = io::be(&raw, 0, 4) as i64;
        let start = size - 4 - previous;
        if previous < 11 || start < self.first_tag {
            return 0;
        }
        let Some(h) = self.cursor.source.read(start, 11) else { return 0 };
        (io::be(&h, 4, 3) as i64 | (h[7] as i64) << 24) * 1_000_000
    }

    fn track_index(&self, n: i64) -> Option<usize> {
        self.tracks.iter().position(|t| t.number == n)
    }

    fn take_pending(&mut self, n: i64) -> Option<Box<Track>> {
        self.states.get_mut(&n).and_then(|s| s.pending.take()).map(Box::new)
    }

    fn video_packet(&mut self, d: &[u8], unit: &Unit, n: i64, tag: &Tag) -> Option<Packet> {
        let index = self.track_index(n)?;
        match parse_video(d, unit, &self.tracks[index].codec_id) {
            VideoTag::Config(record) => {
                // A new sequence header mid-stream: a new format from the next frame. Repeated
                // identical headers change nothing.
                let current = &self.tracks[index];
                let codec = NalCodec::of(&current.codec_id)?;
                if current.codec_private.as_deref() == Some(record.as_slice()) {
                    return None;
                }
                let info = record_sequence_info(&record, codec)?;
                let fresh = current.reconfigured(record, &info);
                self.tracks[index] = fresh.clone();
                if let Some(s) = self.states.get_mut(&n) {
                    s.pending = Some(fresh);
                }
                None
            }
            VideoTag::Frame { start, cts, frame_type } => {
                let dts = tag.time_ms * 1_000_000;
                let format = self.take_pending(n);
                let end = if unit.four_cc.is_none() { d.len() } else { unit.payload.end };
                if end <= start {
                    return None;
                }
                Some(Packet {
                    track: n,
                    pts_ns: dts + cts * 1_000_000,
                    duration_ns: self.tracks[index].default_duration_ns,
                    keyframe: frame_type == 1,
                    data: d[start..end].to_vec(),
                    dts_ns: Some(dts),
                    format,
                    ..Default::default()
                })
            }
            VideoTag::Other => None,
        }
    }

    fn audio_packet(&mut self, d: &[u8], unit: &Unit, n: i64, tag: &Tag) -> Option<Packet> {
        let index = self.track_index(n)?;
        let mut range = 1..d.len();
        if unit.four_cc.is_some() {
            match unit.packet_type {
                0 => {
                    if !unit.payload.is_empty() {
                        self.audio_config(d[unit.payload.clone()].to_vec(), index);
                    }
                    return None;
                }
                1 => range = unit.payload.clone(),
                _ => return None,
            }
        } else if d[0] >> 4 == 10 {
            if d.len() <= 2 {
                return None;
            }
            if d[1] == 0 {
                self.audio_config(d[2..].to_vec(), index);
                return None;
            }
            if d[1] != 1 {
                return None;
            }
            range = 2..d.len();
        }
        if range.is_empty() {
            return None;
        }
        let format = self.take_pending(n);
        Some(Packet { track: n, pts_ns: tag.time_ms * 1_000_000, keyframe: true, data: d[range].to_vec(), format, ..Default::default() })
    }

    /// An audio sequence header mid-stream: when it differs, the track's new configuration goes
    /// with the next frame.
    fn audio_config(&mut self, config: Vec<u8>, index: usize) {
        let mut t = self.tracks[index].clone();
        if !["A_AAC", "A_OPUS", "A_FLAC"].contains(&t.codec_id.as_str())
            || config.is_empty()
            || t.codec_private.as_deref() == Some(config.as_slice())
        {
            return;
        }
        if t.codec_id == "A_OPUS" && config.len() >= 19 {
            t.channels = config[9] as i64;
            t.codec_delay_ns = io::u16_le(&config, 10) as i64 * 1_000_000_000 / 48000;
        }
        t.codec_private = Some(config);
        self.tracks[index] = t.clone();
        if let Some(s) = self.states.get_mut(&t.number) {
            s.pending = Some(t);
        }
    }

    /// Walks every tag header once, keeping where the video keyframes are.
    fn scan_keyframes(&mut self) {
        self.keyframes_scanned = true;
        let has_video = self.tracks.iter().any(|t| t.kind == TrackKind::Video);
        self.cursor.seek(self.first_tag);
        while let Some(tag) = self.read_tag() {
            if tag.kind == 9 || (!has_video && tag.kind == 8) {
                if let Some(first) = self.cursor.peek(1).map(|b| b[0]) {
                    let frame = if first & 0x80 != 0 { (first >> 4) & 7 } else { first >> 4 };
                    if tag.kind == 8 || frame == 1 {
                        self.keyframes.push((tag.time_ms * 1_000_000, tag.offset));
                    }
                }
            }
            self.skip_past(&tag);
        }
    }

    /// The keyframes of the onMetaData index (or of one walk over the tag headers). Each
    /// keyframe's time is read from its own tag: the decode time plus the composition offset of
    /// AVC / HEVC, as the reader gives the frame.
    fn index_times(&mut self, track: i64) -> Vec<i64> {
        if track != VIDEO_TRACK {
            return Vec::new();
        }
        if !self.keyframes_scanned {
            self.scan_keyframes();
        }
        let saved = self.cursor.position();
        let mut out: Vec<i64> = Vec::new();
        for k in self.keyframes.clone() {
            self.cursor.seek(k.1);
            let Some(tag) = self.read_tag() else { continue };
            if tag.kind != 9 {
                continue;
            }
            let Some(bytes) = self.cursor.read(tag.size.min(64)) else { continue };
            // The metadata index may list tags that aren't keyframes (or aren't video at all); only
            // coded pictures of the default track count.
            let all = units(&bytes, true);
            let Some(unit) = all.iter().find(|u| u.track_id == 0) else { continue };
            if unit.frame_type != 1 {
                continue;
            }
            let mut cts = 0;
            if let Some(four_cc) = &unit.four_cc {
                if unit.packet_type != 1 && unit.packet_type != 3 {
                    continue;
                }
                if unit.packet_type == 1 && (four_cc == "avc1" || four_cc == "hvc1") {
                    cts = signed24(&bytes, unit.payload.start);
                }
            } else {
                let codec = bytes[0] & 0x0F;
                if codec == 7 || codec == 12 {
                    if bytes.len() < 5 || bytes[1] != 1 {
                        continue;
                    }
                    cts = signed24(&bytes, 2);
                }
            }
            let t = tag.time_ms * 1_000_000 + cts * 1_000_000;
            if t > *out.last().unwrap_or(&i64::MIN) {
                out.push(t);
            }
        }
        self.cursor.seek(saved);
        out
    }
}

impl Reader for FlvReader {
    fn container(&self) -> Container {
        Container::Flv
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        self.queued.clear();
        if !self.keyframes_scanned {
            self.scan_keyframes();
        }
        let target = self.keyframes.iter().rev().find(|k| k.0 <= ns).map(|k| k.1);
        self.cursor.seek(target.unwrap_or(self.first_tag));
    }

    fn next_packet(&mut self) -> Option<Packet> {
        if let Some(p) = self.queued.pop_front() {
            return Some(p);
        }
        while let Some(tag) = self.read_tag() {
            if tag.size > 0 && (tag.kind == 8 || tag.kind == 9) {
                if let Some(data) = self.cursor.read(tag.size) {
                    let video = tag.kind == 9;
                    for unit in units(&data, video) {
                        let n = number(video, unit.track_id);
                        let packet =
                            if video { self.video_packet(&data, &unit, n, &tag) } else { self.audio_packet(&data, &unit, n, &tag) };
                        if let Some(p) = packet {
                            self.queued.push_back(p);
                        }
                    }
                }
            }
            self.skip_past(&tag);
            if let Some(p) = self.queued.pop_front() {
                return Some(p);
            }
        }
        None
    }

    fn capabilities(&self) -> u32 {
        CAP_KEYFRAME_INDEX
    }

    fn keyframe_times_ns(&mut self, track: i64) -> Option<Vec<i64>> {
        Some(self.index_times(track))
    }
}

/// An AMF0 value (the script data of FLV metadata).
#[derive(Clone, Debug)]
enum Amf0 {
    Number(f64),
    Bool(#[allow(dead_code)] bool),
    String(String),
    Object(HashMap<String, Amf0>),
    Array(Vec<Amf0>),
    Null,
}

/// Reads AMF0 values; anything it doesn't know stops the read.
struct Amf0Reader<'a> {
    b: &'a [u8],
    i: usize,
    depth: usize,
}

impl<'a> Amf0Reader<'a> {
    fn new(b: &'a [u8]) -> Amf0Reader<'a> {
        Amf0Reader { b, i: 0, depth: 0 }
    }

    fn u16(&mut self) -> Option<usize> {
        if self.i + 2 > self.b.len() {
            return None;
        }
        let v = io::u16_be(self.b, self.i) as usize;
        self.i += 2;
        Some(v)
    }

    fn u32(&mut self) -> Option<usize> {
        if self.i + 4 > self.b.len() {
            return None;
        }
        let v = io::u32_be(self.b, self.i) as usize;
        self.i += 4;
        Some(v)
    }

    fn text(&mut self, length: usize) -> Option<String> {
        if self.i + length > self.b.len() {
            return None;
        }
        let s = String::from_utf8_lossy(&self.b[self.i..self.i + length]).into_owned();
        self.i += length;
        Some(s)
    }

    fn properties(&mut self) -> HashMap<String, Amf0> {
        let mut out = HashMap::new();
        loop {
            let Some(length) = self.u16() else { return out };
            if length == 0 && self.i < self.b.len() && self.b[self.i] == 9 {
                self.i += 1;
                return out;
            }
            let Some(key) = self.text(length) else { return out };
            let Some(value) = self.value() else { return out };
            out.insert(key, value);
        }
    }

    fn value(&mut self) -> Option<Amf0> {
        if self.i >= self.b.len() || self.depth >= 16 {
            return None;
        }
        let kind = self.b[self.i];
        self.i += 1;
        self.depth += 1;
        let v = self.value_of(kind);
        self.depth -= 1;
        v
    }

    fn value_of(&mut self, kind: u8) -> Option<Amf0> {
        match kind {
            0 => {
                if self.i + 8 > self.b.len() {
                    return None;
                }
                let bits = io::u64_be(self.b, self.i);
                self.i += 8;
                Some(Amf0::Number(f64::from_bits(bits)))
            }
            1 => {
                if self.i >= self.b.len() {
                    return None;
                }
                self.i += 1;
                Some(Amf0::Bool(self.b[self.i - 1] != 0))
            }
            2 => {
                let length = self.u16()?;
                self.text(length).map(Amf0::String)
            }
            3 => Some(Amf0::Object(self.properties())),
            8 => {
                if self.i + 4 > self.b.len() {
                    return None;
                }
                self.i += 4;
                Some(Amf0::Object(self.properties()))
            }
            10 => {
                let count = self.u32()?.min(1_000_000);
                let mut out = Vec::new();
                for _ in 0..count {
                    let Some(v) = self.value() else { break };
                    out.push(v);
                }
                Some(Amf0::Array(out))
            }
            5 | 6 => Some(Amf0::Null),
            11 => {
                if self.i + 10 > self.b.len() {
                    return None;
                }
                self.i += 10;
                Some(Amf0::Null)
            }
            12 => {
                let length = self.u32()?;
                self.text(length).map(Amf0::String)
            }
            _ => None,
        }
    }
}
