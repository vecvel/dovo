//! Matroska and WebM reader: EBML header, Info, Tracks (colour, Dolby Vision mappings),
//! Attachments (fonts), Cues and Clusters. Handles Xiph/EBML/fixed lacing, header-stripping,
//! zlib and LZO compression, interleaved RealAudio tracks, and WebVTT cue conversion.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::OnceLock;

use dovo_base::compress::inflate;
use dovo_base::io::{self, Source};
use crate::codec::{audio_frames, lzo, order, real_audio::RealAudioDeinterleaver, real_audio::RealAudioHeader, webvtt};
use crate::types::{Attachment, CAP_KEYFRAME_INDEX, CAP_MATROSKA_CUES, CAP_TRACK_FILTER, Colour, Container, Packet, Reader, Track, TrackKind};

mod id {
    pub const EBML: u32 = 0x1A45_DFA3;
    pub const DOC_TYPE: u32 = 0x4282;
    pub const SEGMENT: u32 = 0x1853_8067;
    pub const SEEK_HEAD: u32 = 0x114D_9B74;
    pub const SEEK: u32 = 0x4DBB;
    pub const SEEK_ID: u32 = 0x53AB;
    pub const SEEK_POSITION: u32 = 0x53AC;
    pub const INFO: u32 = 0x1549_A966;
    pub const TIMESTAMP_SCALE: u32 = 0x2AD7B1;
    pub const DURATION: u32 = 0x4489;
    pub const TRACKS: u32 = 0x1654_AE6B;
    pub const TRACK_ENTRY: u32 = 0xAE;
    pub const TRACK_NUMBER: u32 = 0xD7;
    pub const TRACK_TYPE: u32 = 0x83;
    pub const FLAG_ENABLED: u32 = 0xB9;
    pub const FLAG_DEFAULT: u32 = 0x88;
    pub const FLAG_FORCED: u32 = 0x55AA;
    pub const CODEC_ID: u32 = 0x86;
    pub const CODEC_PRIVATE: u32 = 0x63A2;
    pub const LANGUAGE: u32 = 0x22B59C;
    pub const LANGUAGE_BCP47: u32 = 0x22B59D;
    pub const NAME: u32 = 0x536E;
    pub const DEFAULT_DURATION: u32 = 0x23E383;
    pub const VIDEO: u32 = 0xE0;
    pub const PIXEL_WIDTH: u32 = 0xB0;
    pub const PIXEL_HEIGHT: u32 = 0xBA;
    pub const DISPLAY_WIDTH: u32 = 0x54B0;
    pub const DISPLAY_HEIGHT: u32 = 0x54BA;
    pub const FLAG_INTERLACED: u32 = 0x9A;
    pub const FIELD_ORDER: u32 = 0x9D;
    pub const AUDIO: u32 = 0xE1;
    pub const SAMPLING_FREQUENCY: u32 = 0xB5;
    pub const OUTPUT_SAMPLING_FREQUENCY: u32 = 0x78B5;
    pub const CHANNELS: u32 = 0x9F;
    pub const BIT_DEPTH: u32 = 0x6264;
    pub const CONTENT_ENCODINGS: u32 = 0x6D80;
    pub const CONTENT_ENCODING: u32 = 0x6240;
    pub const CONTENT_ENCODING_SCOPE: u32 = 0x5032;
    pub const CONTENT_COMPRESSION: u32 = 0x5034;
    pub const CONTENT_COMP_ALGO: u32 = 0x4254;
    pub const CONTENT_COMP_SETTINGS: u32 = 0x4255;
    pub const CONTENT_ENCRYPTION: u32 = 0x5035;
    pub const CLUSTER: u32 = 0x1F43_B675;
    pub const CLUSTER_TIMESTAMP: u32 = 0xE7;
    pub const SIMPLE_BLOCK: u32 = 0xA3;
    pub const BLOCK_GROUP: u32 = 0xA0;
    pub const BLOCK: u32 = 0xA1;
    pub const BLOCK_DURATION: u32 = 0x9B;
    pub const REFERENCE_BLOCK: u32 = 0xFB;
    pub const DISCARD_PADDING: u32 = 0x75A2;
    pub const BLOCK_ADDITIONS: u32 = 0x75A1;
    pub const BLOCK_MORE: u32 = 0xA6;
    pub const BLOCK_ADDITIONAL: u32 = 0xA5;
    pub const CODEC_DELAY: u32 = 0x56AA;
    pub const COLOUR: u32 = 0x55B0;
    pub const MATRIX_COEFFICIENTS: u32 = 0x55B1;
    pub const RANGE: u32 = 0x55B9;
    pub const TRANSFER_CHARACTERISTICS: u32 = 0x55BA;
    pub const PRIMARIES: u32 = 0x55BB;
    pub const MAX_CLL: u32 = 0x55BC;
    pub const MAX_FALL: u32 = 0x55BD;
    pub const MASTERING_METADATA: u32 = 0x55D0;
    pub const BLOCK_ADDITION_MAPPING: u32 = 0x41E4;
    pub const BLOCK_ADD_ID_TYPE: u32 = 0x41E7;
    pub const BLOCK_ADD_ID_EXTRA_DATA: u32 = 0x41ED;
    pub const ATTACHMENTS: u32 = 0x1941_A469;
    pub const ATTACHED_FILE: u32 = 0x61A7;
    pub const FILE_NAME: u32 = 0x466E;
    pub const FILE_MIME_TYPE: u32 = 0x4660;
    pub const FILE_DATA: u32 = 0x465C;
    pub const CUES: u32 = 0x1C53_BB6B;
    pub const CUE_POINT: u32 = 0xBB;
    pub const CUE_TIME: u32 = 0xB3;
    pub const CUE_TRACK_POSITIONS: u32 = 0xB7;
    pub const CUE_TRACK: u32 = 0xF7;
    pub const CUE_CLUSTER_POSITION: u32 = 0xF1;
}

#[derive(Clone, Copy)]
struct Element {
    id: u32,
    header_start: i64,
    data_start: i64,
    size: Option<i64>,
}

impl Element {
    fn end(&self) -> Option<i64> {
        self.size.map(|s| self.data_start + s)
    }
}

#[derive(Clone, Copy)]
struct CuePoint {
    time_ns: i64,
    track: i64,
    cluster_offset: i64,
}

const STREAM_IDS: [u32; 16] = [
    id::CLUSTER,
    id::CLUSTER_TIMESTAMP,
    id::SIMPLE_BLOCK,
    id::BLOCK_GROUP,
    id::CUES,
    id::SEEK_HEAD,
    id::INFO,
    id::TRACKS,
    id::ATTACHMENTS,
    0xA7,
    0xAB,
    0xEC,
    0xBF,
    0xAF,
    0x5854,
    0x1254_C367,
];

const EXTRA_STREAM_ID: u32 = 0x1043_A770;

pub struct MatroskaReader {
    source: Source,
    doc_type: String,
    tracks: Vec<Track>,
    duration_ns: i64,
    timestamp_scale: i64,
    segment_start: i64,
    segment_end: i64,
    first_cluster: Option<i64>,
    cues_offset: Option<i64>,
    tracks_offset: Option<i64>,
    cues: Vec<CuePoint>,
    cues_loaded: bool,
    attachments_offset: Option<i64>,
    attachments_cell: OnceLock<Vec<Attachment>>,

    position: i64,
    cluster_timestamp: i64,
    cluster_end: Option<i64>,
    pending: VecDeque<Packet>,
    track_index: HashMap<i64, usize>,
    deflated: HashSet<i64>,
    lzo_compressed: HashSet<i64>,
    real_audio: HashMap<i64, RealAudioDeinterleaver>,
    track_filter: Option<HashSet<i64>>,
    pre_skip_from_head: HashSet<i64>,

    pending_deflate_scope: Option<u64>,
    pending_lzo: bool,
}

impl MatroskaReader {
    pub fn open(source: Source) -> Option<MatroskaReader> {
        let mut r = MatroskaReader {
            source,
            doc_type: String::new(),
            tracks: Vec::new(),
            duration_ns: 0,
            timestamp_scale: 1_000_000,
            segment_start: 0,
            segment_end: 0,
            first_cluster: None,
            cues_offset: None,
            tracks_offset: None,
            cues: Vec::new(),
            cues_loaded: false,
            attachments_offset: None,
            attachments_cell: OnceLock::new(),
            position: 0,
            cluster_timestamp: 0,
            cluster_end: None,
            pending: VecDeque::new(),
            track_index: HashMap::new(),
            deflated: HashSet::new(),
            lzo_compressed: HashSet::new(),
            real_audio: HashMap::new(),
            track_filter: None,
            pre_skip_from_head: HashSet::new(),
            pending_deflate_scope: None,
            pending_lzo: false,
        };
        if !r.parse_header() {
            return None;
        }
        r.complete_config_records();
        Some(r)
    }

    fn complete_config_records(&mut self) {
        let mut left: HashSet<i64> = self.tracks.iter().filter(|t| order::lacks_parameter_sets(t)).map(|t| t.number).collect();
        if left.is_empty() {
            return;
        }
        let saved = (self.position, self.cluster_timestamp, self.cluster_end);
        let mut read = 0;
        while !left.is_empty() && read < 2000 {
            let Some(p) = self.next_packet() else { break };
            read += 1;
            if !left.contains(&p.track) || !p.keyframe {
                continue;
            }
            let Some(&index) = self.track_index.get(&p.track) else { continue };
            let Some(record) = order::completed_record(&self.tracks[index], &p.data) else { continue };
            self.tracks[index].codec_private = Some(record);
            left.remove(&p.track);
        }
        self.pending.clear();
        for interleave in self.real_audio.values_mut() {
            interleave.reset();
        }
        (self.position, self.cluster_timestamp, self.cluster_end) = saved;
    }

    // MARK: - EBML primitives

    fn read_id(&self, offset: i64) -> Option<(u32, usize)> {
        let first = *self.source.read(offset, 1)?.first()?;
        if first == 0 {
            return None;
        }
        let mut length = 1usize;
        let mut mask = 0x80u8;
        while (first & mask) == 0 && length < 4 {
            mask >>= 1;
            length += 1;
        }
        if (first & mask) == 0 {
            return None;
        }
        let bytes = self.source.read(offset, length)?;
        let mut value = 0u32;
        for b in bytes {
            value = (value << 8) | b as u32;
        }
        Some((value, length))
    }

    fn read_size(&self, offset: i64) -> Option<(Option<i64>, usize)> {
        let first = *self.source.read(offset, 1)?.first()?;
        if first == 0 {
            return None;
        }
        let mut length = 1usize;
        let mut mask = 0x80u8;
        while (first & mask) == 0 {
            mask >>= 1;
            length += 1;
        }
        let bytes = self.source.read(offset, length)?;
        let mut value = (first & mask.wrapping_sub(1)) as u64;
        let mut all_ones = value == mask.wrapping_sub(1) as u64;
        for &b in &bytes[1..] {
            value = (value << 8) | b as u64;
            if b != 0xFF {
                all_ones = false;
            }
        }
        Some((if all_ones { None } else { Some(value as i64) }, length))
    }

    fn element(&self, offset: i64) -> Option<Element> {
        let (id, id_len) = self.read_id(offset)?;
        let (size, size_len) = self.read_size(offset + id_len as i64)?;
        Some(Element { id, header_start: offset, data_start: offset + (id_len + size_len) as i64, size })
    }

    fn children(&self, start: i64, end: i64) -> Vec<Element> {
        let mut out = Vec::new();
        let mut offset = start;
        while offset < end {
            let Some(child) = self.element(offset) else { break };
            let Some(child_end) = child.end() else { break };
            if child_end > end {
                break;
            }
            out.push(child);
            offset = child_end;
        }
        out
    }

    fn uint(&self, e: Element) -> u64 {
        let Some(size) = e.size else { return 0 };
        if !(1..=8).contains(&size) {
            return 0;
        }
        let Some(bytes) = self.source.read(e.data_start, size as usize) else { return 0 };
        bytes.into_iter().fold(0u64, |acc, b| (acc << 8) | b as u64).min(1 << 60)
    }

    fn int(&self, e: Element) -> i64 {
        let Some(size) = e.size else { return 0 };
        if !(1..=8).contains(&size) {
            return 0;
        }
        let Some(bytes) = self.source.read(e.data_start, size as usize) else { return 0 };
        let raw = bytes.into_iter().fold(0u64, |acc, b| (acc << 8) | b as u64);
        let shift = (64 - 8 * size) as u32;
        ((raw.wrapping_shl(shift)) as i64) >> shift
    }

    fn float(&self, e: Element) -> f64 {
        let Some(size) = e.size else { return 0.0 };
        if size != 4 && size != 8 {
            return 0.0;
        }
        let Some(bytes) = self.source.read(e.data_start, size as usize) else { return 0.0 };
        let bits = bytes.into_iter().fold(0u64, |acc, b| (acc << 8) | b as u64);
        match size {
            4 => f32::from_bits(bits as u32) as f64,
            8 => f64::from_bits(bits),
            _ => 0.0,
        }
    }

    fn string(&self, e: Element) -> String {
        let Some(size) = e.size else { return String::new() };
        if !(0..4096).contains(&size) {
            return String::new();
        }
        let Some(bytes) = self.source.read(e.data_start, size as usize) else { return String::new() };
        let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        String::from_utf8_lossy(&bytes[..end]).into_owned()
    }

    fn binary(&self, e: Element) -> Option<Vec<u8>> {
        let size = e.size?;
        if !(0..16 * 1024 * 1024).contains(&size) {
            return None;
        }
        self.source.read(e.data_start, size as usize)
    }

    // MARK: - Header

    fn parse_header(&mut self) -> bool {
        let Some(ebml) = self.element(0) else { return false };
        if ebml.id != id::EBML {
            return false;
        }
        let Some(ebml_end) = ebml.end() else { return false };
        for c in self.children(ebml.data_start, ebml_end) {
            if c.id == id::DOC_TYPE {
                self.doc_type = self.string(c);
            }
        }
        if self.doc_type != "matroska" && self.doc_type != "webm" {
            return false;
        }
        let mut offset = ebml_end;
        let mut segment = None;
        while offset < self.source.size() {
            let Some(e) = self.element(offset) else { break };
            if e.id == id::SEGMENT {
                segment = Some(e);
                break;
            }
            let Some(end) = e.end() else { return false };
            offset = end;
        }
        let Some(segment) = segment else { return false };
        self.segment_start = segment.data_start;
        self.segment_end = segment.end().unwrap_or(self.source.size()).min(self.source.size());
        offset = segment.data_start;
        while offset < self.segment_end {
            let Some(e) = self.element(offset) else {
                self.first_cluster = self.next_cluster(offset);
                break;
            };
            let end = if e.id == id::CLUSTER { Some(e.data_start) } else { e.end() };
            let Some(end) = end.filter(|&x| x <= self.segment_end) else {
                self.first_cluster = self.next_cluster(offset);
                break;
            };
            if e.id == id::CLUSTER {
                self.first_cluster = Some(e.header_start);
                break;
            }
            match e.id {
                id::INFO => self.parse_info(e),
                id::TRACKS => self.parse_tracks(e),
                id::SEEK_HEAD => self.parse_seek_head(e),
                id::CUES => self.parse_cues(e),
                id::ATTACHMENTS => {
                    let parsed = self.parse_attachments(e);
                    let _ = self.attachments_cell.set(parsed);
                }
                _ => {}
            }
            offset = end;
        }
        if self.tracks.is_empty()
            && let Some(fc) = self.first_cluster
                && let Some(at) = self.tracks_offset.or_else(|| self.find_tracks(fc))
                    && let Some(e) = self.element(at)
                        && e.id == id::TRACKS {
                            self.parse_tracks(e);
                        }
        if self.first_cluster.is_none() || self.tracks.is_empty() {
            return false;
        }
        self.position = self.first_cluster.unwrap_or(self.segment_start);
        self.align_pre_skip();
        true
    }

    fn align_pre_skip(&mut self) {
        if self.pre_skip_from_head.is_empty() {
            return;
        }
        let mut first: HashMap<i64, i64> = HashMap::new();
        let mut read = 0;
        while read < 500 && first.len() < self.pre_skip_from_head.len() {
            let Some(p) = self.next_packet() else { break };
            read += 1;
            if self.pre_skip_from_head.contains(&p.track) {
                first.entry(p.track).or_insert(p.pts_ns);
            }
        }
        for t in &mut self.tracks {
            if let Some(&start) = first.get(&t.number)
                && start > 0 && start <= t.codec_delay_ns + 1_000_000 {
                    t.codec_delay_ns += start;
                }
        }
        self.pending.clear();
        for interleave in self.real_audio.values_mut() {
            interleave.reset();
        }
        self.cluster_timestamp = 0;
        self.cluster_end = None;
        self.position = self.first_cluster.unwrap_or(self.segment_start);
    }

    fn parse_info(&mut self, e: Element) {
        let Some(end) = e.end() else { return };
        let mut raw_duration = 0.0f64;
        for child in self.children(e.data_start, end) {
            match child.id {
                id::TIMESTAMP_SCALE => self.timestamp_scale = self.uint(child).clamp(1, 1_000_000_000_000) as i64,
                id::DURATION => raw_duration = self.float(child),
                _ => {}
            }
        }
        if raw_duration > 0.0 {
            self.duration_ns = io::ns(raw_duration * self.timestamp_scale as f64);
        }
    }

    fn parse_seek_head(&mut self, e: Element) {
        let Some(end) = e.end() else { return };
        for seek in self.children(e.data_start, end) {
            if seek.id != id::SEEK {
                continue;
            }
            let Some(seek_end) = seek.end() else { continue };
            let mut seek_id = 0u32;
            let mut pos: Option<i64> = None;
            for child in self.children(seek.data_start, seek_end) {
                if child.id == id::SEEK_ID {
                    if let Some(raw) = self.binary(child) {
                        seek_id = raw.into_iter().fold(0u32, |acc, b| (acc << 8) | b as u32);
                    }
                } else if child.id == id::SEEK_POSITION {
                    pos = Some(self.uint(child) as i64);
                }
            }
            if let Some(where_) = pos {
                if seek_id == id::CUES {
                    self.cues_offset = Some(io::add(self.segment_start, where_));
                } else if seek_id == id::TRACKS {
                    self.tracks_offset = Some(io::add(self.segment_start, where_));
                } else if seek_id == id::ATTACHMENTS {
                    self.attachments_offset = Some(io::add(self.segment_start, where_));
                }
            }
        }
    }

    fn parse_tracks(&mut self, e: Element) {
        let Some(end) = e.end() else { return };
        for entry in self.children(e.data_start, end) {
            if entry.id != id::TRACK_ENTRY {
                continue;
            }
            let Some(entry_end) = entry.end() else { continue };
            let mut t = Track {
                // Matroska spec default: TrackEntry omits Language (0x22B59C) when it is English.
                language: Some("eng".to_string()),
                ..Track::default()
            };
            let mut bcp47: Option<String> = None;
            for c in self.children(entry.data_start, entry_end) {
                match c.id {
                    id::TRACK_NUMBER => t.number = self.uint(c) as i64,
                    id::TRACK_TYPE => {
                        t.kind = match self.uint(c) {
                            1 => TrackKind::Video,
                            2 => TrackKind::Audio,
                            17 => TrackKind::Subtitle,
                            _ => TrackKind::Other,
                        };
                    }
                    id::FLAG_ENABLED => t.is_enabled = self.uint(c) != 0,
                    id::FLAG_DEFAULT => t.is_default = self.uint(c) != 0,
                    id::FLAG_FORCED => t.is_forced = self.uint(c) != 0,
                    id::CODEC_ID => t.codec_id = self.string(c),
                    id::CODEC_PRIVATE => t.codec_private = self.binary(c),
                    id::LANGUAGE => t.language = Some(self.string(c)),
                    id::LANGUAGE_BCP47 => bcp47 = Some(self.string(c)),
                    id::NAME => t.name = Some(self.string(c)),
                    id::DEFAULT_DURATION => t.default_duration_ns = Some(self.uint(c).min(3_600_000_000_000) as i64),
                    id::VIDEO => self.parse_video(c, &mut t),
                    id::AUDIO => self.parse_audio(c, &mut t),
                    id::CONTENT_ENCODINGS => self.parse_encodings(c, &mut t),
                    id::CODEC_DELAY => t.codec_delay_ns = self.uint(c) as i64,
                    id::BLOCK_ADDITION_MAPPING => self.parse_block_addition(c, &mut t),
                    _ => {}
                }
            }
            if let Some(bcp) = bcp47
                && !bcp.is_empty() {
                    t.language = Some(bcp);
                }
            if let Some(primary) = t
                .language
                .as_deref()
                .and_then(|s| s.split(['-', '_']).next())
                .map(str::to_ascii_lowercase)
                && matches!(primary.as_str(), "und" | "mul" | "zxx" | "mis") {
                    t.language = None;
                }
            if t.codec_id == "A_OPUS" && t.codec_delay_ns == 0
                && let Some(head) = t.codec_private.as_deref()
                    && head.len() >= 19 && head.starts_with(b"OpusHead") {
                        let pre_skip = io::u16_le(head, 10) as i64;
                        if pre_skip > 0 {
                            t.codec_delay_ns = pre_skip * 1_000_000_000 / 48000;
                            self.pre_skip_from_head.insert(t.number);
                        }
                    }
            if let Some(scope) = self.pending_deflate_scope.take() {
                if (scope & 1) != 0 {
                    if self.pending_lzo {
                        self.lzo_compressed.insert(t.number);
                    } else {
                        self.deflated.insert(t.number);
                    }
                }
                if (scope & 2) != 0
                    && let Some(config) = t.codec_private.as_deref() {
                        let plain = if self.pending_lzo {
                            lzo::decompress(config, 64 << 20)
                        } else {
                            inflate::inflate_zlib(config, 32 << 20)
                        };
                        if let Some(plain) = plain {
                            t.codec_private = Some(plain);
                        } else {
                            t.unsupported_encoding = true;
                        }
                    }
            }
            if t.kind == TrackKind::Audio && matches!(t.codec_id.as_str(), "A_REAL/COOK" | "A_REAL/ATRC" | "A_REAL/SIPR" | "A_REAL/28_8")
            {
                if let Some(interleave) = RealAudioHeader::matroska(&t.codec_id, t.codec_private.as_deref()).and_then(RealAudioDeinterleaver::new)
                {
                    self.real_audio.insert(t.number, interleave);
                } else {
                    t.unsupported_encoding = true;
                }
            }
            if t.number > 0 && t.kind != TrackKind::Other {
                self.track_index.insert(t.number, self.tracks.len());
                self.tracks.push(t);
            }
        }
    }

    fn parse_video(&self, e: Element, t: &mut Track) {
        let Some(end) = e.end() else { return };
        for c in self.children(e.data_start, end) {
            match c.id {
                id::PIXEL_WIDTH => t.width = self.uint(c) as i64,
                id::PIXEL_HEIGHT => t.height = self.uint(c) as i64,
                id::DISPLAY_WIDTH => t.display_width = Some(self.uint(c) as i64),
                id::DISPLAY_HEIGHT => t.display_height = Some(self.uint(c) as i64),
                id::FLAG_INTERLACED => t.interlaced = self.uint(c) as i64,
                id::FIELD_ORDER => t.field_order = self.uint(c) as i64,
                id::COLOUR => self.parse_colour(c, &mut t.colour),
                _ => {}
            }
        }
    }

    fn parse_colour(&self, e: Element, colour: &mut Colour) {
        let Some(end) = e.end() else { return };
        for c in self.children(e.data_start, end) {
            match c.id {
                id::MATRIX_COEFFICIENTS => colour.matrix = Some(self.uint(c) as i64),
                id::TRANSFER_CHARACTERISTICS => colour.transfer = Some(self.uint(c) as i64),
                id::PRIMARIES => colour.primaries = Some(self.uint(c) as i64),
                id::RANGE => colour.full_range = self.uint(c) == 2,
                id::MAX_CLL => colour.max_cll = Some(self.uint(c) as i64),
                id::MAX_FALL => colour.max_fall = Some(self.uint(c) as i64),
                id::MASTERING_METADATA => {
                    let Some(m_end) = c.end() else { return };
                    let mut values = vec![0.0f64; 10];
                    for m in self.children(c.data_start, m_end) {
                        let idx = m.id as i64 - 0x55D1;
                        if (0..10).contains(&idx) {
                            values[idx as usize] = self.float(m);
                        }
                    }
                    if values[0] > 0.0 {
                        colour.mastering = Some(values);
                    }
                }
                _ => {}
            }
        }
    }

    fn parse_block_addition(&self, e: Element, t: &mut Track) {
        let Some(end) = e.end() else { return };
        let mut kind = 0u64;
        let mut extra: Option<Vec<u8>> = None;
        for c in self.children(e.data_start, end) {
            if c.id == id::BLOCK_ADD_ID_TYPE {
                kind = self.uint(c);
            } else if c.id == id::BLOCK_ADD_ID_EXTRA_DATA {
                extra = self.binary(c);
            }
        }
        let bytes: [u8; 4] = [
            ((kind >> 24) & 0xFF) as u8,
            ((kind >> 16) & 0xFF) as u8,
            ((kind >> 8) & 0xFF) as u8,
            (kind & 0xFF) as u8,
        ];
        if bytes.iter().all(|b| b.is_ascii()) {
            let four_cc: String = bytes.iter().map(|&b| b as char).collect();
            if (four_cc == "dvcC" || four_cc == "dvvC")
                && let Some(extra) = extra
                    && extra.len() >= 4 {
                        t.dolby_vision = Some((four_cc, extra));
                    }
        }
    }

    fn parse_attachments(&self, e: Element) -> Vec<Attachment> {
        let Some(end) = e.end() else { return Vec::new() };
        let mut out = Vec::new();
        for file in self.children(e.data_start, end) {
            if file.id != id::ATTACHED_FILE {
                continue;
            }
            let Some(file_end) = file.end() else { continue };
            let mut name = String::new();
            let mut mime = String::new();
            let mut data = None;
            for c in self.children(file.data_start, file_end) {
                match c.id {
                    id::FILE_NAME => name = self.string(c),
                    id::FILE_MIME_TYPE => mime = self.string(c),
                    id::FILE_DATA => {
                        if let Some(size) = c.size
                            && (0..32 * 1024 * 1024).contains(&size) {
                                data = self.source.read(c.data_start, size as usize);
                            }
                    }
                    _ => {}
                }
            }
            if let Some(data) = data
                && Self::is_font(&name, &mime) {
                    out.push(Attachment { name, mime, data });
                }
        }
        out
    }

    fn is_font(name: &str, mime: &str) -> bool {
        let ext = name.rsplit('.').next().filter(|_| name.contains('.')).unwrap_or("").to_ascii_lowercase();
        mime.contains("font") || mime.contains("opentype") || mime.contains("truetype") || matches!(ext.as_str(), "ttf" | "otf" | "ttc")
    }

    fn parse_audio(&self, e: Element, t: &mut Track) {
        let Some(end) = e.end() else { return };
        t.sample_rate = 8000.0;
        t.channels = 1;
        for c in self.children(e.data_start, end) {
            match c.id {
                id::SAMPLING_FREQUENCY => t.sample_rate = self.float(c),
                id::OUTPUT_SAMPLING_FREQUENCY => t.output_sample_rate = Some(self.float(c)),
                id::CHANNELS => t.channels = self.uint(c) as i64,
                id::BIT_DEPTH => t.bit_depth = Some(self.uint(c) as i64),
                _ => {}
            }
        }
    }

    fn parse_encodings(&mut self, e: Element, t: &mut Track) {
        let Some(end) = e.end() else { return };
        for enc in self.children(e.data_start, end) {
            if enc.id != id::CONTENT_ENCODING {
                continue;
            }
            let Some(enc_end) = enc.end() else { continue };
            let mut scope = 1u64;
            let enc_children = self.children(enc.data_start, enc_end);
            for &c in &enc_children {
                if c.id == id::CONTENT_ENCODING_SCOPE {
                    scope = self.uint(c);
                }
            }
            for c in enc_children {
                if c.id == id::CONTENT_ENCRYPTION {
                    t.unsupported_encoding = true;
                } else if c.id == id::CONTENT_COMPRESSION {
                    let Some(comp_end) = c.end() else { continue };
                    let mut algo = 0u64;
                    let mut settings = None;
                    for s in self.children(c.data_start, comp_end) {
                        if s.id == id::CONTENT_COMP_ALGO {
                            algo = self.uint(s);
                        } else if s.id == id::CONTENT_COMP_SETTINGS {
                            settings = self.binary(s);
                        }
                    }
                    if algo == 3 {
                        t.stripped_header = settings;
                    } else if algo == 0 || algo == 2 {
                        self.pending_deflate_scope = Some(scope);
                        self.pending_lzo = algo == 2;
                    } else {
                        t.unsupported_encoding = true;
                    }
                }
            }
        }
    }

    // MARK: - Cues & cluster lookup

    fn parse_cues(&mut self, e: Element) {
        let Some(end) = e.end() else { return };
        let mut points = Vec::new();
        for point in self.children(e.data_start, end) {
            if point.id != id::CUE_POINT {
                continue;
            }
            let Some(point_end) = point.end() else { continue };
            let mut time = 0i64;
            let mut positions = Vec::new();
            for c in self.children(point.data_start, point_end) {
                if c.id == id::CUE_TIME {
                    time = self.uint(c) as i64;
                } else if c.id == id::CUE_TRACK_POSITIONS {
                    let Some(pos_end) = c.end() else { continue };
                    let mut track = 0i64;
                    let mut cluster = -1i64;
                    for p in self.children(c.data_start, pos_end) {
                        if p.id == id::CUE_TRACK {
                            track = self.uint(p) as i64;
                        } else if p.id == id::CUE_CLUSTER_POSITION {
                            cluster = self.uint(p) as i64;
                        }
                    }
                    if cluster >= 0 {
                        positions.push((track, cluster));
                    }
                }
            }
            for (track, cluster) in positions {
                points.push(CuePoint {
                    time_ns: io::mul(time, self.timestamp_scale),
                    track,
                    cluster_offset: io::add(self.segment_start, cluster),
                });
            }
        }
        points.sort_by_key(|p| p.time_ns);
        self.cues = points;
        self.cues_loaded = true;
    }

    fn load_cues_if_needed(&mut self) {
        if self.cues_loaded {
            return;
        }
        self.cues_loaded = true;
        if let Some(cues_offset) = self.cues_offset
            && let Some(e) = self.element(cues_offset)
                && e.id == id::CUES {
                    self.parse_cues(e);
                    return;
                }
        let mut offset = self.first_cluster.unwrap_or(self.segment_start);
        let mut steps = 0usize;
        while offset < self.segment_end && steps < 200_000 {
            let Some(e) = self.element(offset) else { break };
            let Some(end) = e.end() else { break };
            if e.id == id::CUES {
                self.parse_cues(e);
                return;
            }
            offset = end;
            steps += 1;
        }
    }

    pub fn cue_times_ns(&mut self, track: i64) -> Vec<i64> {
        self.load_cues_if_needed();
        let mut out = Vec::new();
        for cue in &self.cues {
            if cue.track == track && out.last() != Some(&cue.time_ns) {
                out.push(cue.time_ns);
            }
        }
        out
    }

    pub fn cue_clusters(&mut self, track: i64, from_ns: i64, to_ns: i64) -> Vec<(i64, i64)> {
        self.load_cues_if_needed();
        let mut seen = HashSet::new();
        let mut out: Vec<(i64, i64)> = self
            .cues
            .iter()
            .filter(|c| c.track == track && c.time_ns >= from_ns && c.time_ns <= to_ns)
            .filter(|c| seen.insert(c.cluster_offset))
            .map(|c| (c.time_ns, c.cluster_offset))
            .collect();
        out.sort_by_key(|x| x.0);
        out
    }

    pub fn cue_cluster_offsets(&mut self, track: i64) -> Vec<i64> {
        self.load_cues_if_needed();
        let mut seen = HashSet::new();
        let mut out: Vec<i64> =
            self.cues.iter().filter(|c| c.track == track).map(|c| c.cluster_offset).filter(|o| seen.insert(*o)).collect();
        out.sort();
        out
    }

    pub fn set_track_filter(&mut self, tracks: Option<HashSet<i64>>) {
        self.track_filter = tracks;
    }

    pub fn packets_in_cluster(&mut self, offset: i64) -> Vec<Packet> {
        let Some(cluster) = self.element(offset) else { return Vec::new() };
        if cluster.id != id::CLUSTER {
            return Vec::new();
        }
        let saved_position = self.position;
        let saved_ts = self.cluster_timestamp;
        let saved_pending = std::mem::take(&mut self.pending);
        let saved_real = self.real_audio.clone();

        self.cluster_timestamp = 0;
        let end = cluster.end().unwrap_or(self.segment_end);
        let mut at = cluster.data_start;
        let mut out = Vec::new();
        while at < end {
            let Some(e) = self.element(at) else { break };
            if e.id == id::CLUSTER || e.id == id::CUES {
                break;
            }
            match e.id {
                id::CLUSTER_TIMESTAMP => self.cluster_timestamp = self.uint(e) as i64,
                id::SIMPLE_BLOCK => {
                    if let Some(size) = e.size {
                        self.read_block(e.data_start, size, true, None, None, 0, None);
                    }
                }
                id::BLOCK_GROUP => self.read_block_group(e),
                _ => {}
            }
            out.extend(self.pending.drain(..));
            let Some(next) = e.end() else { break };
            at = next;
        }

        self.position = saved_position;
        self.cluster_timestamp = saved_ts;
        self.pending = saved_pending;
        self.real_audio = saved_real;
        out
    }

    // MARK: - Reading

    fn is_plausible(&self, e: Element) -> bool {
        if e.id == id::CLUSTER {
            return true;
        }
        let Some(end) = e.end() else { return false };
        if end > self.source.size() {
            return false;
        }
        if let Some(cluster_end) = self.cluster_end {
            return end <= cluster_end;
        }
        STREAM_IDS.contains(&e.id) || e.id == EXTRA_STREAM_ID || e.size.unwrap_or(0) <= 64 * 1024
    }

    fn find_tracks(&self, offset: i64) -> Option<i64> {
        let count = (4i64 << 20).min(self.source.size() - offset);
        if count < 4 {
            return None;
        }
        let chunk = self.source.read(offset, count as usize)?;
        chunk.windows(4).position(|w| w == [0x16, 0x54, 0xAE, 0x6B]).map(|i| offset + i as i64)
    }

    fn next_cluster(&self, offset: i64) -> Option<i64> {
        const MARKER: [u8; 4] = [0x1F, 0x43, 0xB6, 0x75];
        let mut at = (offset + 1).max(0);
        let limit = self.source.size().min(at + (64 << 20));
        while at + 5 <= limit {
            let count = (256i64 * 1024).min(self.source.size() - at) as usize;
            let chunk = self.source.read(at, count)?;
            if chunk.len() < 4 {
                return None;
            }
            if let Some(found) = chunk.windows(4).position(|w| w == MARKER) {
                let candidate = at + found as i64;
                if let Some(e) = self.element(candidate)
                    && e.size.is_none_or(|s| s > 0) {
                        return Some(candidate);
                    }
                at = candidate + 1;
            } else {
                at += (count.saturating_sub(3)).max(1) as i64;
            }
        }
        None
    }

    fn read_block_group(&mut self, group: Element) {
        let Some(end) = group.end() else { return };
        let mut block = None;
        let mut duration_ticks = None;
        let mut discard_padding_ns = 0i64;
        let mut referenced = false;
        let mut additional = None;
        for c in self.children(group.data_start, end) {
            match c.id {
                id::BLOCK => block = Some(c),
                id::BLOCK_DURATION => duration_ticks = Some(self.uint(c) as i64),
                id::DISCARD_PADDING => discard_padding_ns = self.int(c),
                id::REFERENCE_BLOCK => referenced = true,
                id::BLOCK_ADDITIONS => {
                    if let Some(c_end) = c.end() {
                        for more in self.children(c.data_start, c_end) {
                            if more.id != id::BLOCK_MORE {
                                continue;
                            }
                            if let Some(more_end) = more.end() {
                                for m in self.children(more.data_start, more_end) {
                                    if m.id == id::BLOCK_ADDITIONAL {
                                        additional = self.binary(m);
                                    }
                                }
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        if let Some(block) = block
            && let Some(size) = block.size {
                self.read_block(block.data_start, size, false, Some(!referenced), duration_ticks, discard_padding_ns, additional);
            }
    }

    #[allow(clippy::too_many_arguments)]
    fn read_block(
        &mut self,
        start: i64,
        size: i64,
        simple: bool,
        keyframe_hint: Option<bool>,
        duration_ticks: Option<i64>,
        discard_padding_ns: i64,
        additional: Option<Vec<u8>>,
    ) {
        if let Some(filter) = &self.track_filter {
            let Some(head) = self.source.read(start, size.clamp(0, 8) as usize) else { return };
            let Some(&first) = head.first() else { return };
            let mut length = 1usize;
            let mut mask = 0x80u8;
            while (first & mask) == 0 && length < 8 {
                mask >>= 1;
                length += 1;
            }
            if head.len() < length {
                return;
            }
            let mut number = (first & mask.wrapping_sub(1)) as i64;
            for &b in &head[1..length] {
                number = (number << 8) | b as i64;
            }
            if !filter.contains(&number) {
                return;
            }
        }
        if size <= 4 || size >= 64 * 1024 * 1024 {
            return;
        }
        let Some(bytes) = self.source.read(start, size as usize) else { return };
        let first = bytes[0];
        let mut length = 1usize;
        let mut mask = 0x80u8;
        while (first & mask) == 0 && length < 8 {
            mask >>= 1;
            length += 1;
        }
        if bytes.len() <= length + 3 {
            return;
        }
        let mut number = (first & mask.wrapping_sub(1)) as i64;
        for &b in &bytes[1..length] {
            number = (number << 8) | b as i64;
        }
        let Some(&index) = self.track_index.get(&number) else { return };
        let track = &self.tracks[index];
        let relative = i16::from_be_bytes([bytes[length], bytes[length + 1]]) as i64;
        let flags = bytes[length + 2];
        let keyframe = if simple { (flags & 0x80) != 0 } else { keyframe_hint.unwrap_or(true) };
        let lacing = (flags >> 1) & 0x03;
        let mut offset = length + 3;
        let mut sizes: Vec<usize> = Vec::new();
        if lacing == 0 {
            sizes.push(bytes.len() - offset);
        } else {
            if offset >= bytes.len() {
                return;
            }
            let count = bytes[offset] as usize + 1;
            offset += 1;
            match lacing {
                1 => {
                    for _ in 0..(count - 1) {
                        let mut frame = 0usize;
                        while offset < bytes.len() {
                            let b = bytes[offset] as usize;
                            offset += 1;
                            frame += b;
                            if b != 255 {
                                break;
                            }
                        }
                        sizes.push(frame);
                    }
                }
                3 => {
                    let Some((first_size, used)) = Self::vint(&bytes, offset) else { return };
                    offset += used;
                    if first_size < 0 || first_size > bytes.len() as i64 {
                        return;
                    }
                    sizes.push(first_size as usize);
                    if count > 2 {
                        for _ in 1..(count - 1) {
                            let Some((raw, used)) = Self::vint(&bytes, offset) else { return };
                            offset += used;
                            let bias = (1i64 << (7 * used - 1)) - 1;
                            let next = sizes[sizes.len() - 1] as i64 + (raw - bias);
                            if next < 0 || next > bytes.len() as i64 {
                                return;
                            }
                            sizes.push(next as usize);
                        }
                    }
                }
                _ => {
                    let each = (bytes.len() - offset) / count;
                    sizes.resize(count - 1, each);
                }
            }
            let used: usize = sizes.iter().sum();
            if used > bytes.len() - offset {
                return;
            }
            sizes.push(bytes.len() - offset - used);
        }
        let base_pts = io::mul(self.cluster_timestamp + relative, self.timestamp_scale);
        let frame_ns = track.default_duration_ns.or_else(|| audio_frames::frame_duration_ns(track));
        let block_duration_ns = duration_ticks.map(|d| io::mul(d, self.timestamp_scale));
        let is_deflated = self.deflated.contains(&number);
        let is_lzo = self.lzo_compressed.contains(&number);
        let is_webvtt = track.codec_id == "S_TEXT/WEBVTT" || track.codec_id.starts_with("D_WEBVTT/");
        let stripped_header = track.stripped_header.clone();
        let track_kind = track.kind;
        let frame_count = sizes.len();

        for (i, frame_size) in sizes.into_iter().enumerate() {
            if offset + frame_size > bytes.len() {
                return;
            }
            let mut data = bytes[offset..offset + frame_size].to_vec();
            offset += frame_size;
            if is_deflated {
                let Some(plain) = inflate::inflate_zlib(&data, 32 << 20) else { continue };
                data = plain;
            } else if is_lzo {
                let Some(plain) = lzo::decompress(&data, 64 << 20) else { continue };
                data = plain;
            }
            if let Some(stripped) = stripped_header.as_deref() {
                let mut combined = Vec::with_capacity(stripped.len() + data.len());
                combined.extend_from_slice(stripped);
                combined.extend_from_slice(&data);
                data = combined;
            }
            if is_webvtt {
                data = webvtt::matroska_webvtt(&data, additional.as_deref());
            }
            let pts = io::add(base_pts, io::mul(i as i64, frame_ns.unwrap_or(0)));
            if let Some(interleave) = self.real_audio.get_mut(&number) {
                let frames = interleave.add(&data, pts, false);
                self.pending.extend(real_audio_packets(number, interleave, frames));
                continue;
            }
            let duration = if frame_count == 1 { block_duration_ns.or(frame_ns) } else { frame_ns };
            let mut packet = Packet { track: number, pts_ns: pts, duration_ns: duration, keyframe, data, ..Default::default() };
            if track_kind == TrackKind::Audio && i == frame_count - 1 {
                if discard_padding_ns > 0 {
                    packet.discard_padding_ns = discard_padding_ns;
                }
                if frame_count == 1
                    && let Some(stated) = block_duration_ns {
                        packet.stated_duration = Some((stated, 2 * self.timestamp_scale));
                    }
            }
            self.pending.push_back(packet);
        }
    }

    fn vint(bytes: &[u8], offset: usize) -> Option<(i64, usize)> {
        if offset >= bytes.len() {
            return None;
        }
        let first = bytes[offset];
        if first == 0 {
            return None;
        }
        let mut length = 1usize;
        let mut mask = 0x80u8;
        while (first & mask) == 0 {
            mask >>= 1;
            length += 1;
        }
        if offset + length > bytes.len() {
            return None;
        }
        let mut value = (first & mask.wrapping_sub(1)) as i64;
        for &b in &bytes[offset + 1..offset + length] {
            value = (value << 8) | b as i64;
        }
        Some((value, length))
    }

    /// The next packet read from the clusters; None at the end of the data.
    fn read_packet(&mut self) -> Option<Packet> {
        if let Some(p) = self.pending.pop_front() {
            return Some(p);
        }
        while self.position < self.segment_end {
            if let Some(end) = self.cluster_end
                && self.position >= end {
                    self.cluster_end = None;
                }
            let e = match self.element(self.position) {
                Some(e) if self.is_plausible(e) => e,
                _ => {
                    let next = self.next_cluster(self.position)?;
                    self.segment_end = self.source.size();
                    self.cluster_end = None;
                    self.position = next;
                    continue;
                }
            };
            match e.id {
                id::CLUSTER => {
                    self.cluster_timestamp = 0;
                    self.cluster_end = e.end().map(|x| x.min(self.source.size()));
                    self.position = e.data_start;
                    continue;
                }
                id::CLUSTER_TIMESTAMP => self.cluster_timestamp = self.uint(e) as i64,
                id::SIMPLE_BLOCK => {
                    if let Some(size) = e.size {
                        self.read_block(e.data_start, size, true, None, None, 0, None);
                    }
                }
                id::BLOCK_GROUP => self.read_block_group(e),
                _ => {}
            }
            let end = e.end()?;
            self.position = end;
            if let Some(p) = self.pending.pop_front() {
                return Some(p);
            }
        }
        None
    }
}

/// A RealAudio deinterleaver's frames (an empty one: lost) as packets of track `number`.
fn real_audio_packets(
    number: i64,
    interleave: &RealAudioDeinterleaver,
    frames: Vec<(Vec<u8>, i64)>,
) -> impl Iterator<Item = Packet> + use<> {
    let ns = interleave.header.frame_duration_ns();
    frames.into_iter().map(move |(data, pts_ns)| Packet {
        track: number,
        pts_ns,
        duration_ns: (ns > 0).then_some(ns),
        keyframe: true,
        data,
        ..Default::default()
    })
}

impl Reader for MatroskaReader {
    fn container(&self) -> Container {
        Container::Matroska
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn attachments(&self) -> &[Attachment] {
        self.attachments_cell.get_or_init(|| {
            if let Some(offset) = self.attachments_offset
                && let Some(e) = self.element(offset)
                    && e.id == id::ATTACHMENTS {
                        return self.parse_attachments(e);
                    }
            Vec::new()
        })
    }

    fn seek(&mut self, ns: i64, video_track: Option<i64>) {
        self.pending.clear();
        for interleave in self.real_audio.values_mut() {
            interleave.reset();
        }
        self.cluster_timestamp = 0;
        self.cluster_end = None;
        self.load_cues_if_needed();
        let has_video = video_track.is_some_and(|v| self.cues.iter().any(|c| c.track == v));
        let chosen = if has_video {
            let v = video_track.unwrap();
            self.cues.iter().rfind(|c| c.track == v && c.time_ns <= ns)
        } else {
            self.cues.iter().rfind(|c| c.time_ns <= ns)
        };
        self.position = chosen.map_or(self.first_cluster.unwrap_or(self.segment_start), |c| c.cluster_offset);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        self.read_packet().or_else(|| {
            // At the end: RealAudio interleave blocks left incomplete (a flushed deinterleaver
            // holds nothing, so later calls end here too).
            let mut numbers: Vec<i64> = self.real_audio.keys().copied().collect();
            numbers.sort_unstable();
            for number in numbers {
                if let Some(interleave) = self.real_audio.get_mut(&number) {
                    let frames = interleave.flush();
                    self.pending.extend(real_audio_packets(number, interleave, frames));
                }
            }
            self.pending.pop_front()
        })
    }

    fn capabilities(&self) -> u32 {
        CAP_KEYFRAME_INDEX | CAP_TRACK_FILTER | CAP_MATROSKA_CUES
    }

    fn keyframe_times_ns(&mut self, track: i64) -> Option<Vec<i64>> {
        Some(self.cue_times_ns(track))
    }

    fn set_track_filter(&mut self, tracks: Option<HashSet<i64>>) {
        MatroskaReader::set_track_filter(self, tracks);
    }

    fn cue_clusters(&mut self, track: i64, from_ns: i64, to_ns: i64) -> Option<(Vec<i64>, Vec<i64>)> {
        let clusters = MatroskaReader::cue_clusters(self, track, from_ns, to_ns);
        let (times, offsets) = clusters.into_iter().unzip();
        Some((times, offsets))
    }

    fn cue_cluster_offsets(&mut self, track: i64) -> Option<Vec<i64>> {
        Some(MatroskaReader::cue_cluster_offsets(self, track))
    }

    fn packets_in_cluster(&mut self, offset: i64) -> Option<Vec<Packet>> {
        Some(MatroskaReader::packets_in_cluster(self, offset))
    }
}
