//! MPEG transport stream reader: broadcast `.ts` / `.mts` files and Blu-ray `.m2ts`
//! (ISO/IEC 13818-1; 188, 192, or 204-byte packets).

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use dovo_base::io::{self, Source};
use crate::codec::access::{LeadingFilter, Picture, StartCodeVideo};
use crate::codec::audio_frames::{self, FrameHeader, FrameKind, FrameSplitter, Parse};
use crate::codec::latm::LatmFramer;
use crate::codec::nal::{self, NalCodec, ParameterSets};
use crate::codec::opus;
use crate::codec::signals::{self, StreamSignals};
use crate::codec::teletext::{self, PageAddress, TeletextDecoder};
use crate::codec::truehd::TrueHdMajorSync;
use crate::types::{Container, KeyframeScan, Packet, Reader, Track, TrackKind};

const CHUNK_PACKETS: i64 = 512;
const PTS_MASK: i64 = (1i64 << 33) - 1;
const WRAP_TICKS: i64 = 1i64 << 33;
const PROBE_START: i64 = 4 * 1024 * 1024;
const PROBE_WINDOW: i64 = 1024 * 1024;
const TELETEXT_SHOWN_NS: i64 = 12_000_000_000;
const PRIVATE_CODEC: &str = "A_PRIVATE";

#[derive(Clone)]
enum Payload {
    Video(NalCodec),
    OtherVideo(StartCodeVideo),
    Framed(FrameKind),
    Latm,
    TrueHd,
    BlurayPcm,
    Pgs,
    DvbSubtitle,
    Teletext(Vec<PageAddress>),
    Opus,
    Raw,
}

#[derive(Clone)]
struct Entry {
    pid: i64,
    payload: Payload,
    track: Track,
    extra_tracks: Vec<Track>,
}

struct Stream {
    pid: i64,
    payload: Payload,
    track: Track,
    extra_tracks: Vec<Track>,
    declared_codec: String,
    pes: Vec<u8>,
    synced: bool,
    header_parsed: bool,
    payload_start: usize,
    expected: usize,
    pts: Option<i64>,
    dts: Option<i64>,
    au: Vec<u8>,
    au_pts: Option<i64>,
    au_dts: Option<i64>,
    params: Option<ParameterSets>,
    signals: Option<StreamSignals>,
    last_video_ns: Option<i64>,
    latest_video_ns: Option<i64>,
    splitter: Option<FrameSplitter>,
    latm: Option<LatmFramer>,
    pgs_set: Vec<u8>,
    pgs_pts: Option<i64>,
    teletext: Option<TeletextDecoder>,
    seen: bool,
    probe_times: Vec<i64>,
    previous: Option<Track>,
    format: Option<Track>,
    changed_frames: i64,
    opus_next_ns: Option<i64>,
    opus_held: Vec<(Vec<u8>, i64, i64)>,
    /// Video pictures passed on since reading started or jumped.
    leading: LeadingFilter,
    /// VC-1: the INTERLACE flag of the last sequence header.
    interlace: bool,
}

impl Stream {
    fn new(entry: &Entry) -> Stream {
        let mut splitter = None;
        let mut params = None;
        let mut latm = None;
        let mut tt = None;
        match &entry.payload {
            Payload::Framed(kind) => splitter = Some(FrameSplitter::new(*kind)),
            Payload::Video(codec) => params = Some(ParameterSets::new(*codec)),
            Payload::Latm => latm = Some(LatmFramer::new()),
            Payload::Teletext(pages) => tt = Some(TeletextDecoder::new(pages.clone())),
            _ => {}
        }
        Stream {
            pid: entry.pid,
            payload: entry.payload.clone(),
            track: entry.track.clone(),
            extra_tracks: entry.extra_tracks.clone(),
            declared_codec: entry.track.codec_id.clone(),
            pes: Vec::new(),
            synced: false,
            header_parsed: false,
            payload_start: 0,
            expected: 0,
            pts: None,
            dts: None,
            au: Vec::new(),
            au_pts: None,
            au_dts: None,
            params,
            signals: None,
            last_video_ns: None,
            latest_video_ns: None,
            splitter,
            latm,
            pgs_set: Vec::new(),
            pgs_pts: None,
            teletext: tt,
            seen: false,
            probe_times: Vec::new(),
            previous: None,
            format: None,
            changed_frames: 0,
            opus_next_ns: None,
            opus_held: Vec::new(),
            leading: LeadingFilter::default(),
            interlace: false,
        }
    }

    fn reset(&mut self) {
        self.leading.jumped();
        self.opus_next_ns = None;
        self.opus_held.clear();
        self.pes.clear();
        self.synced = false;
        self.header_parsed = false;
        self.au.clear();
        self.au_pts = None;
        self.au_dts = None;
        self.last_video_ns = None;
        self.latest_video_ns = None;
        if let Some(sp) = &mut self.splitter {
            sp.reset();
        }
        if let Some(l) = &mut self.latm {
            l.reset();
        }
        self.pgs_set.clear();
        self.pgs_pts = None;
        if let Some(tt) = &mut self.teletext {
            tt.reset();
        }
        self.changed_frames = 0;
    }

    fn take_format(&mut self) -> Option<Box<Track>> {
        self.format.take().map(Box::new)
    }

    fn page_track(&self, index: usize) -> i64 {
        if index == 0 { self.track.number } else { self.extra_tracks[index - 1].number }
    }
}

struct TsHeader {
    pid: i64,
    start: bool,
    payload_start: usize,
    payload_end: usize,
}

impl TsHeader {
    fn has_payload(&self) -> bool {
        self.payload_start < self.payload_end
    }
}

pub struct MpegTsReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    packet_size: i64,
    sync_offset: usize,
    first_packet: i64,
    streams: BTreeMap<i64, Stream>,
    base: i64,
    probing: bool,
    pmt_pid: i64,
    pmt_identity: i64,
    sections: BTreeMap<i64, Vec<u8>>,
    programs: Vec<(i64, i64, Vec<Entry>)>,
    track_pids: BTreeMap<i64, BTreeSet<i64>>,
    pid_payloads: BTreeMap<i64, Payload>,
    position: i64,
    chunk: Vec<u8>,
    chunk_start: i64,
    pending: VecDeque<Packet>,
    flushed: bool,
    bytes_per_tick: f64,
    probe_first: Option<(i64, i64)>,
    probe_last: Option<(i64, i64)>,
    last_time: Option<(i64, i64)>,
    expected_ticks: Option<i64>,
}

impl MpegTsReader {
    /// The packet size and the offset of the first whole packet in `head`, or `None` when `head`
    /// isn't a transport stream.
    pub fn packet_layout(head: &[u8]) -> Option<(i64, i64)> {
        for size in [192usize, 188, 204] {
            for p in 0..size {
                if p + 3 * size >= head.len() {
                    break;
                }
                if (0..4).all(|k| head[p + k * size] == 0x47) {
                    let sync = if size == 192 { 4isize } else { 0isize };
                    let p_i = p as isize;
                    let s_i = size as isize;
                    return Some((s_i as i64, if p_i >= sync { p_i - sync } else { p_i - sync + s_i } as i64));
                }
            }
        }
        None
    }

    pub fn open(source: Source) -> Option<MpegTsReader> {
        let head_len = source.size().min(64 * 1024) as usize;
        let head = source.read(0, head_len)?;
        let (packet_size, first_packet) = Self::packet_layout(&head)?;
        let sync_offset = if packet_size == 192 { 4 } else { 0 };
        let mut r = MpegTsReader {
            source,
            tracks: Vec::new(),
            duration_ns: 0,
            packet_size,
            sync_offset,
            first_packet,
            streams: BTreeMap::new(),
            base: 0,
            probing: true,
            pmt_pid: -1,
            pmt_identity: -1,
            sections: BTreeMap::new(),
            programs: Vec::new(),
            track_pids: BTreeMap::new(),
            pid_payloads: BTreeMap::new(),
            position: first_packet,
            chunk: Vec::new(),
            chunk_start: 0,
            pending: VecDeque::new(),
            flushed: false,
            bytes_per_tick: 0.0,
            probe_first: None,
            probe_last: None,
            last_time: None,
            expected_ticks: None,
        };
        if !r.read_program() {
            return None;
        }
        r.probe();
        if r.tracks.is_empty() {
            return None;
        }
        r.probing = false;
        if let Some(first) = r.programs.first_mut() {
            for e in &mut first.2 {
                if let Some(s) = r.streams.get(&e.pid) {
                    e.track = s.track.clone();
                }
            }
        }
        r.read_duration();
        r.rewind(first_packet);
        Some(r)
    }

    pub fn start_pts_90k(&self) -> i64 {
        self.base
    }

    pub fn seek_byte_offset(&mut self, offset: i64) {
        let aligned = self.aligned(offset);
        self.rewind(aligned);
    }

    fn next_packet_raw(&mut self) -> Option<[u8; 188]> {
        loop {
            let chunk_end = self.chunk_start + self.chunk.len() as i64;
            if self.position < self.chunk_start || self.position + self.packet_size > chunk_end {
                let remaining = self.source.size() - self.position;
                if remaining < self.packet_size {
                    return None;
                }
                let count = (CHUNK_PACKETS * self.packet_size).min(remaining / self.packet_size * self.packet_size) as usize;
                let data = self.source.read(self.position, count)?;
                self.chunk = data;
                self.chunk_start = self.position;
            }
            let offset = (self.position - self.chunk_start) as usize + self.sync_offset;
            if offset + 188 <= self.chunk.len() && self.chunk[offset] == 0x47 {
                let mut pkt = [0u8; 188];
                pkt.copy_from_slice(&self.chunk[offset..offset + 188]);
                self.position += self.packet_size;
                return Some(pkt);
            }
            if !self.resync() {
                return None;
            }
        }
    }

    fn resync(&mut self) -> bool {
        let mut from = self.position + 1;
        let ps = self.packet_size as usize;
        let size = self.source.size();
        while from < size {
            let count = (256 * 1024i64).min(size - from) as usize;
            if count <= 3 * ps {
                return false;
            }
            let Some(data) = self.source.read(from, count) else { return false };
            for i in 0..(count - 3 * ps) {
                let s = i + self.sync_offset;
                if data[s] == 0x47 && data[s + ps] == 0x47 && data[s + 2 * ps] == 0x47 {
                    self.position = from + i as i64;
                    self.chunk.clear();
                    return true;
                }
            }
            from += (count - 3 * ps) as i64;
        }
        false
    }

    fn header(p: &[u8; 188]) -> TsHeader {
        let pid = (((p[1] & 0x1F) as i64) << 8) | p[2] as i64;
        let start = (p[1] & 0x40) != 0;
        let control = (p[3] >> 4) & 3;
        let mut at = 4usize;
        if control & 2 != 0 {
            at += 1 + p[4] as usize;
        }
        if control & 1 == 0 || at >= 188 {
            return TsHeader { pid, start, payload_start: 188, payload_end: 188 };
        }
        TsHeader { pid, start, payload_start: at, payload_end: 188 }
    }

    fn section(&mut self, h: &TsHeader, p: &[u8; 188]) -> Option<Vec<u8>> {
        let mut bytes = &p[h.payload_start..h.payload_end];
        if h.start {
            let pointer = *bytes.first()? as usize;
            if pointer + 1 >= bytes.len() {
                self.sections.remove(&h.pid);
                return None;
            }
            bytes = &bytes[1 + pointer..];
            self.sections.insert(h.pid, bytes.to_vec());
        } else {
            let existing = self.sections.get_mut(&h.pid)?;
            existing.extend_from_slice(bytes);
        }
        let s = self.sections.get(&h.pid)?;
        if s.len() < 3 {
            return None;
        }
        let length = 3 + ((((s[1] & 0x0F) as usize) << 8) | s[2] as usize);
        if s.len() < length {
            if s.len() > 4096 {
                self.sections.remove(&h.pid);
            }
            return None;
        }
        let s = self.sections.remove(&h.pid)?;
        Some(s[..length].to_vec())
    }

    fn read_program(&mut self) -> bool {
        let mut packets = 0;
        while packets < 50_000 {
            packets += 1;
            let Some(p) = self.next_packet_raw() else { return false };
            let h = Self::header(&p);
            if !(h.pid == 0 || h.pid == self.pmt_pid) || !h.has_payload() {
                continue;
            }
            let Some(table) = self.section(&h, &p) else { continue };
            if h.pid == 0 {
                if let Some(pid) = Self::parse_pat(&table) {
                    self.pmt_pid = pid;
                }
                continue;
            }
            let Some((identity, entries)) = self.pmt_entries(&table) else { continue };
            if entries.is_empty() {
                continue;
            }
            self.pmt_identity = identity;
            self.programs = vec![(self.first_packet, identity, entries.clone())];
            for e in &entries {
                self.streams.insert(e.pid, Stream::new(e));
            }
            self.note_tracks();
            return true;
        }
        false
    }

    fn parse_pat(s: &[u8]) -> Option<i64> {
        if s.len() < 12 || s[0] != 0x00 {
            return None;
        }
        let mut i = 8;
        while i + 4 <= s.len() - 4 {
            let program = ((s[i] as i64) << 8) | s[i + 1] as i64;
            let pid = (((s[i + 2] & 0x1F) as i64) << 8) | s[i + 3] as i64;
            if program != 0 {
                return Some(pid);
            }
            i += 4;
        }
        None
    }

    fn pmt_entries(&self, s: &[u8]) -> Option<(i64, Vec<Entry>)> {
        if s.len() < 16 || s[0] != 0x02 {
            return None;
        }
        let version = ((s[5] >> 1) & 0x1F) as i64;
        let program_info = (((s[10] & 0x0F) as usize) << 8) | s[11] as usize;
        let mut hdmv = self.packet_size == 192;
        let mut i = 12usize;
        let program_end = (12 + program_info).min(s.len() - 4);
        while i + 2 <= program_end {
            let tag = s[i];
            let len = s[i + 1] as usize;
            if tag == 0x05 && i + 6 <= s.len() && &s[i + 2..i + 6] == b"HDMV" {
                hdmv = true;
            }
            i += 2 + len;
        }
        i = 12 + program_info;
        let mut entries: Vec<Entry> = Vec::new();
        let mut audio_count = 0;
        while i + 5 <= s.len() - 4 {
            let ty = s[i] as i64;
            let pid = (((s[i + 1] & 0x1F) as i64) << 8) | s[i + 2] as i64;
            let info_length = (((s[i + 3] & 0x0F) as usize) << 8) | s[i + 4] as usize;
            let desc_end = (i + 5 + info_length).min(s.len() - 4);
            let descriptors = &s[i + 5..desc_end];
            i += 5 + info_length;
            if entries.iter().any(|e| e.pid == pid) {
                continue;
            }
            let Some((payload, kind, codec_id)) = Self::classify(ty, descriptors, hdmv) else { continue };
            let mut t = Track { number: pid, kind, codec_id: codec_id.to_string(), language: Self::language(descriptors), ..Default::default() };
            let mut extra = Vec::new();
            if kind == TrackKind::Audio {
                t.is_default = audio_count == 0;
                audio_count += 1;
            }
            match &payload {
                Payload::Video(NalCodec::Hevc) => {
                    t.dolby_vision = Self::dolby_vision(descriptors);
                }
                Payload::Opus => {
                    let Some(head) = Self::opus_head(descriptors) else { continue };
                    t.channels = head[9] as i64;
                    t.sample_rate = 48000.0;
                    t.codec_private = Some(head);
                }
                Payload::DvbSubtitle => {
                    if let Some((_, body)) = Self::descriptor_tags(descriptors).into_iter().find(|(tag, _)| *tag == 0x59)
                        && body.len() >= 8 {
                            if let Some(lang) = Self::language_code(&body[0..3]) {
                                t.language = Some(lang);
                            }
                            t.codec_private = Some(vec![body[4], body[5], body[6], body[7], body[3]]);
                        }
                    t.is_default = false;
                }
                Payload::Teletext(pages) => {
                    if pages.is_empty() {
                        continue;
                    }
                    t.is_default = false;
                    if pages[0].language.is_some() {
                        t.language = pages[0].language.clone();
                    }
                    t.name = if pages[0].hearing_impaired { Some("SDH".to_string()) } else { None };
                    for (k, page) in pages.iter().enumerate().skip(1) {
                        let mut ex = t.clone();
                        ex.number = pid | ((k as i64) << 13);
                        ex.language = page.language.clone();
                        ex.name = if page.hearing_impaired { Some("SDH".to_string()) } else { None };
                        extra.push(ex);
                    }
                }
                _ => {
                    if kind == TrackKind::Subtitle {
                        t.is_default = false;
                    }
                }
            }
            entries.push(Entry { pid, payload, track: t, extra_tracks: extra });
        }
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        let mix = |h: &mut u64, bytes: &[u8]| {
            for &b in bytes {
                *h = (*h ^ b as u64).wrapping_mul(0x0000_0100_0000_01b3);
            }
        };
        mix(&mut h, &version.to_le_bytes());
        for e in &entries {
            mix(&mut h, &e.pid.to_le_bytes());
            mix(&mut h, e.track.codec_id.as_bytes());
        }
        Some(((h & 0x7FFF_FFFF_FFFF_FFFF) as i64, entries))
    }

    fn descriptor_tags(d: &[u8]) -> Vec<(u8, &[u8])> {
        let mut out = Vec::new();
        let mut i = 0;
        while i + 2 <= d.len() {
            let len = d[i + 1] as usize;
            if i + 2 + len > d.len() {
                break;
            }
            out.push((d[i], &d[i + 2..i + 2 + len]));
            i += 2 + len;
        }
        out
    }

    fn language_code(bytes: &[u8]) -> Option<String> {
        if bytes.len() < 3 {
            return None;
        }
        let s = std::str::from_utf8(&bytes[..3]).ok()?;
        if s == "und" || !s.chars().all(|c| c.is_ascii_alphabetic()) {
            return None;
        }
        Some(s.to_ascii_lowercase())
    }

    fn language(d: &[u8]) -> Option<String> {
        Self::descriptor_tags(d).into_iter().find(|(tag, _)| *tag == 0x0A).and_then(|(_, b)| Self::language_code(b))
    }

    fn dolby_vision(d: &[u8]) -> Option<(String, Vec<u8>)> {
        let (_, b) = Self::descriptor_tags(d).into_iter().find(|(tag, _)| *tag == 0xB0)?;
        if b.len() < 4 {
            return None;
        }
        let bits = ((b[2] as i64) << 8) | b[3] as i64;
        let profile = bits >> 9;
        let level = (bits >> 3) & 0x3F;
        let rpu = bits & 4 != 0;
        let el = bits & 2 != 0;
        let bl = bits & 1 != 0;
        if !rpu || !bl || el {
            return None;
        }
        let compatibility = if b.len() >= 5 { (b[4] >> 4) as i64 } else { 0 };
        let kind = if profile > 7 { "dvvC" } else { "dvcC" };
        Some((kind.to_string(), signals::dolby_vision_record(profile, level, compatibility, false)))
    }

    fn teletext_pages(d: &[u8]) -> Vec<PageAddress> {
        let mut pages = Vec::new();
        for (tag, b) in Self::descriptor_tags(d) {
            if tag != 0x56 && tag != 0x46 {
                continue;
            }
            let mut i = 0;
            while i + 5 <= b.len() {
                let ty = b[i + 3] >> 3;
                let magazine = (b[i + 3] & 7) as i64;
                if ty == 2 || ty == 5 {
                    pages.push(PageAddress {
                        magazine: if magazine == 0 { 8 } else { magazine },
                        page: b[i + 4] as i64,
                        language: Self::language_code(&b[i..i + 3]),
                        hearing_impaired: ty == 5,
                    });
                }
                i += 5;
            }
        }
        pages
    }

    fn classify(ty: i64, d: &[u8], hdmv: bool) -> Option<(Payload, TrackKind, &'static str)> {
        match ty {
            0x1B => Some((Payload::Video(NalCodec::H264), TrackKind::Video, nal::H264_ID)),
            0x24 => Some((Payload::Video(NalCodec::Hevc), TrackKind::Video, nal::HEVC_ID)),
            0x01 => Some((Payload::OtherVideo(StartCodeVideo::Mpeg12), TrackKind::Video, "V_MPEG1")),
            0x02 => Some((Payload::OtherVideo(StartCodeVideo::Mpeg12), TrackKind::Video, "V_MPEG2")),
            0x10 => Some((Payload::OtherVideo(StartCodeVideo::Mpeg4), TrackKind::Video, "V_MPEG4/ISO/ASP")),
            0xEA => Some((Payload::OtherVideo(StartCodeVideo::Vc1), TrackKind::Video, "V_VC1")),
            0x33 => Some((Payload::OtherVideo(StartCodeVideo::Vvc), TrackKind::Video, "V_VVC")),
            0x03 | 0x04 => Some((Payload::Framed(FrameKind::Mpeg), TrackKind::Audio, "A_MPEG/L3")),
            0x0F => Some((Payload::Framed(FrameKind::Adts), TrackKind::Audio, "A_AAC")),
            0x11 => Some((Payload::Latm, TrackKind::Audio, "A_AAC")),
            0x81 => Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_AC3")),
            0x84 | 0x87 | 0xA1 => Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_EAC3")),
            0x82 | 0x85 | 0x86 | 0x8A | 0xA2 => Some((Payload::Framed(FrameKind::Dts), TrackKind::Audio, "A_DTS")),
            0x83 => Some((Payload::TrueHd, TrackKind::Audio, "A_TRUEHD")),
            0x80 if hdmv => Some((Payload::BlurayPcm, TrackKind::Audio, "A_PCM/INT/LIT")),
            0x90 => Some((Payload::Pgs, TrackKind::Subtitle, "S_HDMV/PGS")),
            0x92 => Some((Payload::Raw, TrackKind::Subtitle, "S_HDMV/TEXTST")),
            0x06 => {
                for (tag, body) in Self::descriptor_tags(d) {
                    match tag {
                        0x6A => return Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_AC3")),
                        0x7A => return Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_EAC3")),
                        0x7B => return Some((Payload::Framed(FrameKind::Dts), TrackKind::Audio, "A_DTS")),
                        0x7C => return Some((Payload::Framed(FrameKind::Adts), TrackKind::Audio, "A_AAC")),
                        0x59 => return Some((Payload::DvbSubtitle, TrackKind::Subtitle, "S_DVBSUB")),
                        0x56 | 0x46 => return Some((Payload::Teletext(Self::teletext_pages(d)), TrackKind::Subtitle, teletext::CODEC_ID)),
                        0x05 if body.len() >= 4 => match &body[..4] {
                            b"AC-3" => return Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_AC3")),
                            b"EAC3" => return Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, "A_EAC3")),
                            b"DTS1" | b"DTS2" | b"DTS3" => return Some((Payload::Framed(FrameKind::Dts), TrackKind::Audio, "A_DTS")),
                            b"Opus" => return Some((Payload::Opus, TrackKind::Audio, "A_OPUS")),
                            b"HEVC" => return Some((Payload::Video(NalCodec::Hevc), TrackKind::Video, nal::HEVC_ID)),
                            _ => {}
                        },
                        _ => {}
                    }
                }
                Some((Payload::Framed(FrameKind::Ac3), TrackKind::Audio, PRIVATE_CODEC))
            }
            _ => None,
        }
    }

    pub fn opus_head(d: &[u8]) -> Option<Vec<u8>> {
        let mut config = 2usize;
        for (tag, body) in Self::descriptor_tags(d) {
            if tag == 0x7F && body.len() >= 2 && body[0] == 0x80 {
                config = body[1] as usize;
            }
        }
        if config > 8 {
            return None;
        }
        let channels = if config == 0 { 2 } else { config };
        let mut head = b"OpusHead".to_vec();
        head.extend_from_slice(&[1, channels as u8, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0]);
        if config == 0 {
            head[18] = 255;
            head.extend_from_slice(&[2, 0, 0, 1]);
        } else if channels > 2 {
            let (streams, coupled, map): (u8, u8, &[u8]) = match channels {
                3 => (2, 1, &[0, 2, 1]),
                4 => (2, 2, &[0, 1, 2, 3]),
                5 => (3, 2, &[0, 4, 1, 2, 3]),
                6 => (4, 2, &[0, 4, 1, 2, 3, 5]),
                7 => (5, 2, &[0, 4, 1, 2, 3, 5, 6]),
                8 => (5, 3, &[0, 6, 1, 2, 3, 4, 5, 7]),
                _ => return None,
            };
            head[18] = 1;
            head.push(streams);
            head.push(coupled);
            head.extend_from_slice(map);
        }
        Some(head)
    }

    fn emit_opus(&mut self, s: &mut Stream, payload: &[u8]) {
        let pts = s.pts.map(|p| self.ns(p)).or(s.opus_next_ns);
        let mut at = 0usize;
        let mut offset_samples = 0i64;
        while at + 2 <= payload.len() && payload[at] == 0x7F && payload[at + 1] & 0xE0 == 0xE0 {
            let flags = payload[at + 1];
            at += 2;
            let mut size = 0usize;
            while at < payload.len() {
                let b = payload[at] as usize;
                at += 1;
                size += b;
                if b != 255 {
                    break;
                }
            }
            let mut start_trim = 0i64;
            let mut end_trim = 0i64;
            if flags & 0x10 != 0 && at + 2 <= payload.len() {
                start_trim = (((payload[at] & 0x1F) as i64) << 8) | payload[at + 1] as i64;
                at += 2;
            }
            if flags & 0x08 != 0 && at + 2 <= payload.len() {
                end_trim = (((payload[at] & 0x1F) as i64) << 8) | payload[at + 1] as i64;
                at += 2;
            }
            if flags & 0x04 != 0 && at < payload.len() {
                at += 1 + payload[at] as usize;
            }
            if size == 0 || at + size > payload.len() {
                return;
            }
            let unit = payload[at..at + size].to_vec();
            at += size;
            let samples = opus::parse_packet(&unit, false).map(|(smp, _)| smp).unwrap_or(0);
            if !s.seen {
                s.seen = true;
                if start_trim > 0 {
                    s.track.codec_delay_ns = start_trim * 1_000_000_000 / 48000;
                }
                if !self.probing {
                    Self::announce(s);
                }
            }
            let padding = end_trim * 1_000_000_000 / 48000;
            let Some(pts) = pts else {
                if s.opus_held.len() < 64 {
                    s.opus_held.push((unit, samples, padding));
                }
                continue;
            };
            let start = pts + offset_samples * 1_000_000_000 / 48000;
            if !s.opus_held.is_empty() {
                let held_samples: i64 = s.opus_held.iter().map(|h| h.1).sum();
                if self.probing && offset_samples == 0
                    && let (Some(raw), Some(&first)) = (s.pts, s.probe_times.first())
                        && first == raw {
                            s.probe_times[0] = raw - held_samples * 15 / 8;
                        }
                let mut t = start - held_samples * 1_000_000_000 / 48000;
                let held = std::mem::take(&mut s.opus_held);
                for h in held {
                    self.emit_opus_unit(s, h.0, t, h.1, h.2);
                    t += h.1 * 1_000_000_000 / 48000;
                }
            }
            self.emit_opus_unit(s, unit, start, samples, padding);
            offset_samples += samples;
        }
        if let Some(pts) = pts {
            s.opus_next_ns = Some(pts + offset_samples * 1_000_000_000 / 48000);
        }
    }

    fn emit_opus_unit(&mut self, s: &mut Stream, unit: Vec<u8>, pts_ns: i64, samples: i64, padding: i64) {
        let format = if self.probing { None } else { s.take_format() };
        self.emit(Packet {
            track: s.track.number,
            pts_ns,
            duration_ns: Some(samples * 1_000_000_000 / 48000),
            keyframe: true,
            data: unit,
            discard_padding_ns: padding,
            format,
            ..Default::default()
        });
    }

    fn note_tracks(&mut self) {
        for s in self.streams.values() {
            self.track_pids.entry(s.track.number).or_default().insert(s.pid);
            self.pid_payloads.insert(s.pid, s.payload.clone());
        }
    }

    fn program_table(&mut self, table: &[u8], pid: i64) {
        if pid == 0 {
            if let Some(pmt) = Self::parse_pat(table)
                && pmt != self.pmt_pid {
                    self.pmt_pid = pmt;
                    self.pmt_identity = -1;
                }
            return;
        }
        if self.probing {
            return;
        }
        let Some((identity, entries)) = self.pmt_entries(table) else { return };
        if identity == self.pmt_identity || entries.is_empty() {
            return;
        }
        self.pmt_identity = identity;
        let at = self.position - self.packet_size;
        if self.programs.last().is_some_and(|last| at > last.0) {
            self.programs.push((at, identity, entries.clone()));
        }
        self.switch_program(&entries, true);
    }

    fn switch_program(&mut self, entries: &[Entry], playing: bool) {
        let mut old = std::mem::take(&mut self.streams);
        let mut next: BTreeMap<i64, Stream> = BTreeMap::new();
        for e in entries {
            if let Some(s) = old.get(&e.pid)
                && s.declared_codec == e.track.codec_id
                    && let Some(taken) = old.remove(&e.pid) {
                        next.insert(e.pid, taken);
                    }
        }
        let mut freed: BTreeMap<TrackKind, VecDeque<Track>> = BTreeMap::new();
        for (_, mut s) in old {
            freed.entry(s.track.kind).or_default().push_back(s.track.clone());
            if playing {
                self.flush_stream(&mut s);
            }
        }
        for e in entries {
            if next.contains_key(&e.pid) {
                continue;
            }
            let mut e_copy = e.clone();
            let previous = freed.get_mut(&e_copy.track.kind).and_then(|q| q.pop_front());
            if let Some(ref prev) = previous {
                e_copy.track.number = prev.number;
                e_copy.track.is_default = prev.is_default;
            }
            let mut s = Stream::new(&e_copy);
            s.previous = previous;
            if matches!(s.payload, Payload::Video(_)) && s.track.codec_private.is_some() {
                Self::announce(&mut s);
            }
            next.insert(e.pid, s);
        }
        self.streams = next;
        self.note_tracks();
    }

    fn note_later_programme(&mut self, entries: &[Entry]) {
        let listed: BTreeSet<i64> = entries.iter().map(|e| e.pid).collect();
        let mut freed: BTreeMap<TrackKind, VecDeque<i64>> = BTreeMap::new();
        for s in self.streams.values() {
            if !listed.contains(&s.pid) {
                freed.entry(s.track.kind).or_default().push_back(s.track.number);
            }
        }
        for e in entries {
            if self.streams.contains_key(&e.pid) {
                continue;
            }
            let Some(number) = freed.get_mut(&e.track.kind).and_then(|q| q.pop_front()) else { continue };
            self.track_pids.entry(number).or_default().insert(e.pid);
            self.pid_payloads.insert(e.pid, e.payload.clone());
        }
    }

    fn announce(s: &mut Stream) {
        let Some(previous) = s.previous.take() else { return };
        let t = &s.track;
        if previous.codec_id != t.codec_id
            || previous.codec_private != t.codec_private
            || previous.sample_rate != t.sample_rate
            || previous.channels != t.channels
            || previous.width != t.width
            || previous.height != t.height
        {
            s.format = Some(t.clone());
        }
    }

    fn is_open(s: &Stream) -> bool {
        match s.payload {
            Payload::Video(_) => {
                s.track.codec_private.is_none()
                    || (s.track.default_duration_ns.is_none() && s.probe_times.len() < 12)
                    || (s.signals.as_ref().is_some_and(|sig| !sig.saw_keyframe) && s.probe_times.len() < 12)
            }
            Payload::Framed(_) | Payload::Latm | Payload::TrueHd | Payload::BlurayPcm => !s.seen && s.declared_codec != PRIVATE_CODEC,
            Payload::Opus => !s.seen || s.probe_times.is_empty(),
            _ => false,
        }
    }

    fn probe(&mut self) {
        for s in self.streams.values_mut() {
            if matches!(s.payload, Payload::Video(_)) {
                s.signals = Some(StreamSignals::default());
            }
        }
        self.position = self.first_packet;
        self.chunk.clear();
        self.scan(self.first_packet + PROBE_START, true);
        let mut offset = self.first_packet + 2 * PROBE_START;
        let size = self.source.size();
        while self.streams.values().any(Self::is_open) && offset < size {
            for s in self.streams.values_mut() {
                s.reset();
            }
            self.position = self.aligned(offset);
            self.chunk.clear();
            self.scan(self.position + PROBE_WINDOW, false);
            offset *= 2;
        }
        let firsts: Vec<i64> = self.streams.values().filter_map(|s| s.probe_times.first().copied()).collect();
        if let Some(&reference) = firsts.first() {
            self.base = firsts.iter().map(|&t| reference + Self::signed_delta(t, reference)).min().unwrap_or(reference);
        }
        if let (Some(a), Some(b)) = (self.probe_first, self.probe_last) {
            let ticks = Self::signed_delta(b.1, a.1);
            if ticks > 90_000 && b.0 > a.0 {
                self.bytes_per_tick = (b.0 - a.0) as f64 / ticks as f64;
            }
        }
        let mut list = Vec::new();
        for s in self.streams.values_mut() {
            let mut t = s.track.clone();
            match s.payload {
                Payload::Video(_) => {
                    if t.default_duration_ns.is_none() {
                        let mut sorted = s.probe_times.clone();
                        sorted.sort_unstable();
                        if let Some(step) = sorted.windows(2).map(|w| w[1] - w[0]).filter(|&d| d > 0).min() {
                            t.default_duration_ns = Some(step * 100_000 / 9);
                        }
                    }
                    if let Some(sig) = s.signals.take() {
                        sig.apply(&mut t);
                    }
                }
                Payload::Framed(_) | Payload::Latm | Payload::TrueHd | Payload::BlurayPcm
                    if !s.seen => {
                        continue;
                    }
                _ => {}
            }
            s.track = t.clone();
            list.push(t);
            list.extend(s.extra_tracks.clone());
        }
        let order = |k: TrackKind| match k {
            TrackKind::Video => 0,
            TrackKind::Audio => 1,
            TrackKind::Subtitle => 2,
            TrackKind::Other => 3,
        };
        list.sort_by_key(|t| (order(t.kind), t.number));
        if !list.iter().any(|t| t.kind == TrackKind::Audio && t.is_default)
            && let Some(first) = list.iter_mut().find(|t| t.kind == TrackKind::Audio) {
                first.is_default = true;
            }
        self.tracks = list;
    }

    fn scan(&mut self, limit: i64, including_private: bool) {
        let stop_at = limit.min(self.source.size());
        let needs_more = |s: &Stream| Self::is_open(s) || (including_private && !s.seen && s.declared_codec == PRIVATE_CODEC);
        while self.position < stop_at && self.streams.values().any(needs_more) {
            if !self.step() {
                break;
            }
            self.pending.clear();
        }
        let pids: Vec<i64> = self.streams.keys().copied().collect();
        for pid in pids {
            let unseen_framed = self.streams.get(&pid).is_some_and(|s| !s.seen && matches!(s.payload, Payload::Framed(_)));
            if !unseen_framed {
                continue;
            }
            if let Some(mut s) = self.streams.remove(&pid) {
                if s.synced {
                    self.finish_pes(&mut s);
                    s.synced = false;
                }
                self.drain_audio(&mut s, true);
                self.streams.insert(pid, s);
            }
        }
        self.pending.clear();
    }

    fn signed_delta(raw: i64, reference: i64) -> i64 {
        let d = (raw - reference) & PTS_MASK;
        if d >= (1i64 << 32) { d - (1i64 << 33) } else { d }
    }

    fn ns(&mut self, raw: i64) -> i64 {
        self.unwrap(raw) * 100_000 / 9
    }

    fn unwrap(&mut self, raw: i64) -> i64 {
        let ticks = if let Some(expected) = self.expected_ticks.take() {
            let near = Self::signed_delta(raw, self.base);
            let wraps = ((expected - near) as f64 / WRAP_TICKS as f64).round();
            near + io::int(wraps) * WRAP_TICKS
        } else if let Some(last) = self.last_time {
            last.1 + Self::signed_delta(raw, last.0)
        } else {
            Self::signed_delta(raw, self.base)
        };
        self.last_time = Some((raw, ticks));
        ticks
    }

    fn jumped(&mut self, offset: i64) {
        self.last_time = None;
        self.expected_ticks = if self.bytes_per_tick > 0.0 {
            Some(io::int(0i64.max(offset - self.first_packet) as f64 / self.bytes_per_tick))
        } else {
            None
        };
    }

    fn read_duration(&mut self) {
        let size = self.source.size();
        let mut last: Option<i64> = None;
        for window in [512 * 1024i64, 4 * 1024 * 1024] {
            let aligned = self.aligned(size - window);
            self.position = aligned;
            self.jumped(aligned);
            self.chunk.clear();
            self.sections.clear();
            let mut tail_pmt = self.pmt_pid;
            let mut times: BTreeMap<i64, i64> = BTreeMap::new();
            while let Some(p) = self.next_packet_raw() {
                let h = Self::header(&p);
                if !h.has_payload() {
                    continue;
                }
                if h.pid == 0 || h.pid == tail_pmt {
                    if let Some(table) = self.section(&h, &p) {
                        if h.pid == 0 {
                            if let Some(next) = Self::parse_pat(&table) {
                                tail_pmt = next;
                            }
                        } else if let Some((identity, entries)) = self.pmt_entries(&table)
                            && identity != self.pmt_identity {
                                self.note_later_programme(&entries);
                            }
                    }
                    continue;
                }
                if h.start
                    && let Some((pts, _)) = Self::pes_times(&p[h.payload_start..h.payload_end]) {
                        let t = self.ns(pts);
                        times.entry(h.pid).and_modify(|m| *m = (*m).max(t)).or_insert(t);
                    }
            }
            let pids: BTreeSet<i64> = self.track_pids.values().flat_map(|s| s.iter().copied()).collect();
            last = times.into_iter().filter(|(k, _)| pids.contains(k)).map(|(_, v)| v).max();
            if last.is_some() || window >= size {
                break;
            }
        }
        self.sections.clear();
        if let Some(last) = last.filter(|&v| v > 0) {
            let frame = self.tracks.iter().find(|t| t.kind == TrackKind::Video).and_then(|t| t.default_duration_ns).unwrap_or(0);
            self.duration_ns = last + frame;
        }
    }

    fn step(&mut self) -> bool {
        let Some(p) = self.next_packet_raw() else { return false };
        let h = Self::header(&p);
        if !h.has_payload() {
            return true;
        }
        if h.pid == 0 || h.pid == self.pmt_pid {
            if let Some(table) = self.section(&h, &p) {
                self.program_table(&table, h.pid);
            }
            return true;
        }
        if !self.streams.contains_key(&h.pid) {
            return true;
        }
        let mut s = self.streams.remove(&h.pid).unwrap();
        if h.start {
            if s.synced {
                self.finish_pes(&mut s);
            }
            s.synced = true;
            s.pes.clear();
            s.header_parsed = false;
        }
        if s.synced {
            s.pes.extend_from_slice(&p[h.payload_start..h.payload_end]);
            if !s.header_parsed {
                Self::parse_pes_header(&mut s);
            }
            if s.header_parsed && s.expected > 0 && s.pes.len() >= s.expected {
                self.finish_pes(&mut s);
                s.synced = false;
            }
        }
        self.streams.insert(h.pid, s);
        true
    }

    fn pes_times(b: &[u8]) -> Option<(i64, Option<i64>)> {
        if b.len() < 14 || b[0] != 0 || b[1] != 0 || b[2] != 1 || b[7] & 0x80 == 0 {
            return None;
        }
        let pts = Self::timestamp(b, 9);
        let dts = if b[7] & 0x40 != 0 && b.len() >= 19 { Some(Self::timestamp(b, 14)) } else { None };
        Some((pts, dts))
    }

    fn timestamp(b: &[u8], i: usize) -> i64 {
        (((b[i] >> 1) & 7) as i64) << 30
            | (b[i + 1] as i64) << 22
            | ((b[i + 2] >> 1) as i64) << 15
            | (b[i + 3] as i64) << 7
            | (b[i + 4] >> 1) as i64
    }

    fn parse_pes_header(s: &mut Stream) {
        let p = &s.pes;
        if p.len() < 9 {
            return;
        }
        if p[0] != 0 || p[1] != 0 || p[2] != 1 {
            s.synced = false;
            return;
        }
        let length = ((p[4] as usize) << 8) | p[5] as usize;
        let id = p[3];
        if matches!(id, 0xBC | 0xBE | 0xBF | 0xF0 | 0xF1 | 0xF2 | 0xF8 | 0xFF) {
            s.payload_start = 6;
            s.pts = None;
            s.dts = None;
        } else {
            let header_length = p[8] as usize;
            if p.len() < 9 + header_length {
                return;
            }
            s.payload_start = 9 + header_length;
            let times = Self::pes_times(p);
            s.pts = times.map(|t| t.0);
            s.dts = times.and_then(|t| t.1);
        }
        s.expected = if length > 0 { 6 + length } else { 0 };
        s.header_parsed = true;
    }

    fn emit(&mut self, packet: Packet) {
        if !self.probing {
            self.pending.push_back(packet);
        }
    }

    fn finish_pes(&mut self, s: &mut Stream) {
        if !s.header_parsed {
            Self::parse_pes_header(s);
        }
        if !s.header_parsed || s.payload_start > s.pes.len() {
            return;
        }
        let end = if s.expected > 0 { s.expected.min(s.pes.len()) } else { s.pes.len() };
        if end <= s.payload_start {
            return;
        }
        if self.probing
            && let Some(pts) = s.pts {
                if s.probe_times.len() < 24 {
                    s.probe_times.push(pts);
                }
                if self.probe_first.is_none() {
                    self.probe_first = Some((self.position, pts));
                }
                self.probe_last = Some((self.position, pts));
            }
        let payload = s.pes[s.payload_start..end].to_vec();
        match s.payload.clone() {
            Payload::Video(_) => {
                if s.pts.is_none() && !s.au.is_empty() {
                    s.au.extend_from_slice(&payload);
                } else {
                    self.emit_video(s);
                    s.au.clear();
                    s.au.extend_from_slice(&payload);
                    s.au_pts = s.pts;
                    s.au_dts = s.dts;
                }
            }
            Payload::Framed(kind) => {
                let mut switched_to_latm = false;
                if !s.seen && payload.len() >= 3 {
                    if kind == FrameKind::Mpeg && matches!(audio_frames::header(FrameKind::Ac3, &payload, 0), Parse::Frame(_)) {
                        s.payload = Payload::Framed(FrameKind::Ac3);
                        s.splitter = Some(FrameSplitter::new(FrameKind::Ac3));
                        self.pid_payloads.insert(s.pid, s.payload.clone());
                    } else if kind == FrameKind::Ac3 && matches!(audio_frames::header(FrameKind::Dts, &payload, 0), Parse::Frame(_)) {
                        s.payload = Payload::Framed(FrameKind::Dts);
                        s.splitter = Some(FrameSplitter::new(FrameKind::Dts));
                        self.pid_payloads.insert(s.pid, s.payload.clone());
                    } else if kind == FrameKind::Adts && payload[0] == 0x56 && payload[1] & 0xE0 == 0xE0 {
                        s.payload = Payload::Latm;
                        s.splitter = None;
                        s.latm = Some(LatmFramer::new());
                        self.pid_payloads.insert(s.pid, s.payload.clone());
                        let pts_ns = s.pts.map(|p| self.ns(p));
                        if let Some(l) = &mut s.latm {
                            l.push(&payload, pts_ns);
                        }
                        self.drain_latm(s);
                        switched_to_latm = true;
                    }
                }
                if !switched_to_latm {
                    let pts_ns = s.pts.map(|p| self.ns(p));
                    if let Some(sp) = &mut s.splitter {
                        sp.push(&payload, pts_ns);
                    }
                    self.drain_audio(s, false);
                }
            }
            Payload::Latm => {
                let pts_ns = s.pts.map(|p| self.ns(p));
                if let Some(l) = &mut s.latm {
                    l.push(&payload, pts_ns);
                }
                self.drain_latm(s);
            }
            Payload::TrueHd => self.emit_truehd(s, &payload),
            Payload::BlurayPcm => self.emit_bluray_pcm(s, &payload),
            Payload::Pgs => self.gather_pgs(s, &payload),
            Payload::DvbSubtitle => {
                if !self.probing
                    && let Some(pts) = s.pts {
                        let p = self.ns(pts);
                        self.emit(Packet { track: s.track.number, pts_ns: p, duration_ns: None, keyframe: true, data: payload, ..Default::default() });
                    }
            }
            Payload::Teletext(_) => {
                if !self.probing
                    && let Some(pts) = s.pts {
                        let p = self.ns(pts);
                        let pages = s.teletext.as_mut().map(|tt| tt.decode(&payload, p)).unwrap_or_default();
                        for page in pages {
                            self.emit(Packet {
                                track: s.page_track(page.index),
                                pts_ns: page.pts_ns,
                                duration_ns: Some(TELETEXT_SHOWN_NS),
                                keyframe: true,
                                data: page.text.into_bytes(),
                                ..Default::default()
                            });
                        }
                    }
            }
            Payload::OtherVideo(_) => {
                if !s.au.is_empty() && ((s.pts.is_none() && !Self::starts_picture(&payload)) || Self::awaits_second_field(&s.au, &payload)) {
                    s.au.extend_from_slice(&payload);
                } else {
                    let next_raw = s.dts.or(s.pts);
                    let next_ns = next_raw.map(|r| self.ns(r));
                    self.emit_other_video(s, next_ns);
                    if s.pts.is_none() && !Self::starts_picture(&payload) {
                        return;
                    }
                    s.au.clear();
                    s.au.extend_from_slice(&payload);
                    s.au_pts = s.pts;
                    s.au_dts = s.dts;
                    s.seen = true;
                }
            }
            Payload::Opus => self.emit_opus(s, &payload),
            Payload::Raw => {
                let Some(pts) = s.pts else { return };
                s.seen = true;
                if !self.probing {
                    Self::announce(s);
                }
                let pts_ns = self.ns(pts);
                let dts_ns = s.dts.map(|d| self.ns(d));
                let format = if self.probing { None } else { s.take_format() };
                self.emit(Packet { track: s.track.number, pts_ns, duration_ns: None, keyframe: true, data: payload, dts_ns, format, ..Default::default() });
            }
        }
    }

    fn emit_other_video(&mut self, s: &mut Stream, next_ns: Option<i64>) {
        if s.au.is_empty() {
            return;
        }
        let frame_ns = s.track.default_duration_ns.unwrap_or(40_000_000);
        let au_pts_ns = s.au_pts.map(|p| self.ns(p));
        let Some(pts) = au_pts_ns.or_else(|| next_ns.map(|n| n - frame_ns)).or_else(|| s.latest_video_ns.map(|l| l + frame_ns)) else {
            s.au.clear();
            return;
        };
        s.seen = true;
        s.last_video_ns = Some(pts);
        s.latest_video_ns = Some(s.latest_video_ns.map_or(pts, |l| l.max(pts)));
        if !self.probing {
            Self::announce(s);
        }
        let picture = match s.payload {
            Payload::OtherVideo(format) => format.picture(&s.au, &mut s.interlace),
            _ => Picture::Unknown,
        };
        let shown = !self.probing && s.leading.keep(picture, au_pts_ns);
        let dts_ns = if s.au_pts.is_none() { Some(pts) } else { s.au_dts.map(|d| self.ns(d)) };
        let format = if self.probing { None } else { s.take_format() };
        let data = std::mem::take(&mut s.au);
        s.au_pts = None;
        s.au_dts = None;
        if self.probing || shown {
            self.emit(Packet { track: s.track.number, pts_ns: pts, duration_ns: None, keyframe: picture.is_keyframe(), data, dts_ns, format, ..Default::default() });
        } else if format.is_some() {
            s.format = format.map(|f| *f);
        }
    }

    fn starts_picture(b: &[u8]) -> bool {
        b.len() >= 4 && b[0] == 0 && b[1] == 0 && b[2] == 1 && matches!(b[3], 0xB3 | 0xB8 | 0x00 | 0x0F | 0x0E | 0x0D)
    }

    fn awaits_second_field(au: &[u8], next: &[u8]) -> bool {
        if next.len() < 4 || next[0] != 0 || next[1] != 0 || next[2] != 1 || next[3] != 0x00 {
            return false;
        }
        let mut fields = 0usize;
        let mut i = 0usize;
        while i + 6 < au.len() {
            if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 {
                if au[i + 3] == 0xB5 && au[i + 4] >> 4 == 8 {
                    fields = if au[i + 6] & 3 == 3 { 0 } else { fields + 1 };
                }
                i += 4;
            } else {
                i += 1;
            }
        }
        fields % 2 == 1
    }

    fn emit_video(&mut self, s: &mut Stream) {
        if s.au.is_empty() {
            return;
        }
        let Payload::Video(codec) = s.payload else { return };
        let frame_ns = s.track.default_duration_ns.unwrap_or(41_708_333);
        let au = std::mem::take(&mut s.au);
        let all = nal::annexb_units(&au);
        if all.is_empty() {
            return;
        }
        let mut packets = Vec::new();
        for (index, group) in nal::access_units(&au, &all, codec).into_iter().enumerate() {
            if let Some(p) = self.video_packet(s, &au, &all[group], codec, index == 0, frame_ns) {
                packets.push(p);
            }
        }
        for p in packets {
            self.emit(p);
        }
    }

    fn video_packet(
        &mut self,
        s: &mut Stream,
        bytes: &[u8],
        units: &[std::ops::Range<usize>],
        codec: NalCodec,
        timed: bool,
        frame_ns: i64,
    ) -> Option<Packet> {
        let picture = nal::picture(bytes, units, codec);
        let keyframe = picture.is_keyframe();
        if s.track.codec_private.is_none() {
            if let Some(params) = &mut s.params
                && params.collect(bytes, units)
                    && let Some(record) = params.record() {
                        s.track.codec_private = Some(record);
                        if let Some(info) = params.info() {
                            info.apply(&mut s.track);
                        }
                        if !self.probing {
                            Self::announce(s);
                        }
                    }
            } else if !self.probing && keyframe
            && let Some((record, info)) = ParameterSets::change(bytes, units, codec, s.track.codec_private.as_deref()) {
                s.track = s.track.reconfigured(record, &info);
                s.format = Some(s.track.clone());
            }
        if self.probing
            && let Some(sig) = &mut s.signals
                && !sig.saw_keyframe {
                    sig.scan(bytes, units, codec, keyframe);
                }
        if self.probing || s.track.codec_private.is_none() {
            return None;
        }
        let own_pts = if timed { s.au_pts.map(|p| self.ns(p)) } else { None };
        if !s.leading.keep(picture, own_pts) {
            return None;
        }
        let pts = own_pts.unwrap_or_else(|| s.latest_video_ns.map_or(0, |l| l + frame_ns));
        s.last_video_ns = Some(pts);
        s.latest_video_ns = Some(s.latest_video_ns.map_or(pts, |l| l.max(pts)));
        let dts = if timed { s.au_dts.map(|d| self.ns(d)).unwrap_or(pts) } else { pts };
        Some(Packet {
            track: s.track.number,
            pts_ns: pts,
            duration_ns: s.track.default_duration_ns,
            keyframe,
            data: nal::length_prefixed(bytes, units, codec),
            dts_ns: Some(dts),
            format: s.take_format(),
            ..Default::default()
        })
    }

    fn drain_audio(&mut self, s: &mut Stream, final_frame: bool) {
        let mut out = Vec::new();
        while let Some(frame) = s.splitter.as_mut().and_then(|sp| sp.next(final_frame)) {
            let h = frame.header;
            if !s.seen {
                s.seen = true;
                Self::take_audio_header(s, &h);
                if !self.probing {
                    Self::announce(s);
                }
            } else if !self.probing {
                let t = &s.track;
                let changed = h.sample_rate != t.sample_rate
                    || h.channels != t.channels
                    || (t.codec_id != "A_EAC3" && h.codec_id != t.codec_id)
                    || (h.config.is_some() && h.config != t.codec_private);
                s.changed_frames = if changed { s.changed_frames + 1 } else { 0 };
                if s.changed_frames >= 2 {
                    s.changed_frames = 0;
                    Self::take_audio_header(s, &h);
                    s.format = Some(s.track.clone());
                }
            }
            if let Some(pts) = frame.pts_ns {
                let format = if self.probing { None } else { s.take_format() };
                out.push(Packet {
                    track: s.track.number,
                    pts_ns: pts,
                    duration_ns: Some(h.duration_ns()),
                    keyframe: true,
                    data: frame.data,
                    format,
                    ..Default::default()
                });
            }
        }
        for p in out {
            self.emit(p);
        }
    }

    fn drain_latm(&mut self, s: &mut Stream) {
        let mut out = Vec::new();
        while let Some(frame) = s.latm.as_mut().and_then(|l| l.next_frame()) {
            if !s.seen {
                s.seen = true;
                s.track.sample_rate = frame.sample_rate;
                s.track.channels = frame.channels;
                s.track.codec_private = Some(frame.config.clone());
                if !self.probing {
                    Self::announce(s);
                }
            }
            if let Some(pts) = frame.pts_ns {
                let dur = frame.duration_ns();
                let format = if self.probing { None } else { s.take_format() };
                out.push(Packet {
                    track: s.track.number,
                    pts_ns: pts,
                    duration_ns: Some(dur),
                    keyframe: true,
                    data: frame.data,
                    format,
                    ..Default::default()
                });
            }
        }
        for p in out {
            self.emit(p);
        }
    }

    fn take_audio_header(s: &mut Stream, h: &FrameHeader) {
        if s.track.codec_id != "A_EAC3" {
            s.track.codec_id = h.codec_id.clone();
        }
        s.track.sample_rate = h.sample_rate;
        s.track.channels = h.channels;
        s.track.codec_private = h.config.clone();
    }

    fn emit_truehd(&mut self, s: &mut Stream, payload: &[u8]) {
        let mut at = 0usize;
        while let Parse::Frame(h) = audio_frames::header(FrameKind::Ac3, payload, at) {
            if at + h.length > payload.len() {
                break;
            }
            at += h.length;
        }
        if at + 8 > payload.len() {
            return;
        }
        let rest = &payload[at..];
        if !s.seen {
            let prefix = &rest[..rest.len().min(64)];
            let Some(major) = TrueHdMajorSync::parse(prefix, 4) else { return };
            s.seen = true;
            s.track.sample_rate = major.sample_rate as f64;
            s.track.channels = major.best_channels().min(8);
            if !self.probing {
                Self::announce(s);
            }
        }
        let Some(pts) = s.pts else { return };
        let pts_ns = self.ns(pts);
        let format = if self.probing { None } else { s.take_format() };
        self.emit(Packet { track: s.track.number, pts_ns, duration_ns: None, keyframe: true, data: rest.to_vec(), format, ..Default::default() });
    }

    fn emit_bluray_pcm(&mut self, s: &mut Stream, payload: &[u8]) {
        if payload.len() <= 4 {
            return;
        }
        const CHANNEL_TABLE: [i64; 12] = [0, 1, 0, 2, 3, 3, 4, 4, 5, 6, 7, 8];
        let assignment = (payload[2] >> 4) as usize;
        let rate_code = payload[2] & 0x0F;
        let bits_code = payload[3] >> 6;
        if assignment >= CHANNEL_TABLE.len() || CHANNEL_TABLE[assignment] <= 0 || bits_code < 1 {
            return;
        }
        let channels = CHANNEL_TABLE[assignment] as usize;
        let coded = (channels + 1) & !1;
        let bytes = if bits_code == 1 { 2usize } else { 3usize };
        let rate = match rate_code {
            4 => 96000.0,
            5 => 192000.0,
            _ => 48000.0,
        };
        if !s.seen {
            s.seen = true;
            s.track.sample_rate = rate;
            s.track.channels = channels as i64;
            s.track.bit_depth = Some((bytes * 8) as i64);
            if !self.probing {
                Self::announce(s);
            }
        }
        let frames = (payload.len() - 4) / (coded * bytes);
        let Some(pts) = s.pts else { return };
        if frames == 0 {
            return;
        }
        let mut out = vec![0u8; frames * channels * bytes];
        let mut o = 0usize;
        for f in 0..frames {
            let frame = 4 + f * coded * bytes;
            for c in 0..channels {
                let sample = frame + c * bytes;
                for k in 0..bytes {
                    out[o + k] = payload[sample + bytes - 1 - k];
                }
                o += bytes;
            }
        }
        let duration = io::ns(frames as f64 / rate * 1_000_000_000.0);
        let pts_ns = self.ns(pts);
        let format = if self.probing { None } else { s.take_format() };
        self.emit(Packet { track: s.track.number, pts_ns, duration_ns: Some(duration), keyframe: true, data: out, format, ..Default::default() });
    }

    fn gather_pgs(&mut self, s: &mut Stream, payload: &[u8]) {
        let mut i = 0usize;
        while i + 3 <= payload.len() {
            let ty = payload[i];
            let size = ((payload[i + 1] as usize) << 8) | payload[i + 2] as usize;
            let end = (i + 3 + size).min(payload.len());
            if ty == 0x16 {
                s.pgs_set.clear();
                s.pgs_pts = s.pts;
            }
            if s.pgs_pts.is_some() {
                s.pgs_set.extend_from_slice(&payload[i..end]);
            }
            if ty == 0x80
                && let Some(pts) = s.pgs_pts {
                    let pts_ns = self.ns(pts);
                    let data = std::mem::take(&mut s.pgs_set);
                    s.pgs_pts = None;
                    self.emit(Packet { track: s.track.number, pts_ns, duration_ns: None, keyframe: true, data, ..Default::default() });
                }
            i = end;
        }
    }

    fn flush_stream(&mut self, s: &mut Stream) {
        if s.synced {
            self.finish_pes(s);
            s.synced = false;
        }
        if matches!(s.payload, Payload::Video(_)) {
            self.emit_video(s);
            s.au.clear();
        }
        if matches!(s.payload, Payload::OtherVideo(_)) {
            self.emit_other_video(s, None);
        }
        self.drain_audio(s, true);
    }

    fn rewind(&mut self, offset: i64) {
        self.position = offset;
        self.jumped(offset);
        self.chunk.clear();
        self.pending.clear();
        self.flushed = false;
        self.sections.clear();
        let mut program = self.programs.iter().rfind(|p| p.0 <= offset).cloned().or_else(|| self.programs.first().cloned());
        if offset > self.programs.last().map_or(0, |p| p.0)
            && let Some((id, entries)) = self.programme_ahead(offset) {
                program = Some((offset, id, entries));
            }
        if let Some((_, identity, entries)) = program
            && identity != self.pmt_identity {
                self.pmt_identity = identity;
                self.switch_program(&entries, false);
            }
        self.position = offset;
        self.chunk.clear();
        self.sections.clear();
        for s in self.streams.values_mut() {
            s.reset();
        }
    }

    fn programme_ahead(&mut self, offset: i64) -> Option<(i64, Vec<Entry>)> {
        if self.probing {
            return None;
        }
        self.position = offset;
        self.chunk.clear();
        let limit = offset + 512 * 1024;
        let mut pmt = self.pmt_pid;
        while self.position < limit {
            let p = self.next_packet_raw()?;
            let h = Self::header(&p);
            if !(h.pid == 0 || h.pid == pmt) || !h.has_payload() {
                continue;
            }
            let Some(table) = self.section(&h, &p) else { continue };
            if h.pid == 0 {
                if let Some(next) = Self::parse_pat(&table) {
                    pmt = next;
                }
                continue;
            }
            if let Some((id, entries)) = self.pmt_entries(&table)
                && !entries.is_empty() {
                    return Some((id, entries));
                }
        }
        None
    }

    fn aligned(&self, offset: i64) -> i64 {
        let clamped = offset.max(self.first_packet).min(self.source.size() - self.packet_size);
        self.first_packet + (clamped - self.first_packet) / self.packet_size * self.packet_size
    }

    fn first_time(&mut self, offset: i64, pids: &BTreeSet<i64>) -> Option<(i64, i64)> {
        let pos = self.aligned(offset);
        self.position = pos;
        self.jumped(pos);
        self.chunk.clear();
        let limit = self.position + 2 * 1024 * 1024;
        while self.position < limit {
            let at = self.position;
            let p = self.next_packet_raw()?;
            let h = Self::header(&p);
            if !pids.contains(&h.pid) || !h.start || !h.has_payload() {
                continue;
            }
            if let Some((pts, _)) = Self::pes_times(&p[h.payload_start..h.payload_end]) {
                return Some((self.ns(pts), at));
            }
        }
        None
    }

    /// The positions of the last random-access picture and of the last unsignalled intra picture
    /// at or before `target` from `from` on, for the video among `pids`.
    fn last_keyframe(&mut self, from: i64, target: i64, pids: &BTreeSet<i64>) -> (Option<i64>, Option<i64>) {
        let mut formats: BTreeMap<i64, (Payload, bool)> = BTreeMap::new();
        for &pid in pids {
            if let Some(p @ (Payload::Video(_) | Payload::OtherVideo(_))) = self.pid_payloads.get(&pid) {
                let interlace = self.streams.get(&pid).is_some_and(|s| s.interlace);
                formats.insert(pid, (p.clone(), interlace));
            }
        }
        if formats.is_empty() {
            return (None, None);
        }
        self.position = from;
        self.jumped(from);
        self.chunk.clear();
        let mut best: Option<i64> = None;
        let mut intra: Option<i64> = None;
        let mut candidate: Option<(i64, i64, i64)> = None;
        let mut prefix: Vec<u8> = Vec::new();
        let mut decided = true;
        let limit = from + 256 * 1024 * 1024;

        let decide = |formats: &mut BTreeMap<i64, (Payload, bool)>, candidate: &Option<(i64, i64, i64)>, decided: &mut bool, prefix: &[u8], best: &mut Option<i64>, intra: &mut Option<i64>| {
            let Some((at, t, pid)) = *candidate else { return };
            if *decided {
                return;
            }
            *decided = true;
            let start = if prefix.len() > 9 { 9 + prefix[8] as usize } else { prefix.len() };
            if start >= prefix.len() || t > target {
                return;
            }
            let body = &prefix[start..];
            let Some((payload, interlace)) = formats.get_mut(&pid) else { return };
            let picture = match payload {
                Payload::Video(codec) => nal::picture(body, &nal::annexb_units(body), *codec),
                Payload::OtherVideo(format) => format.picture(body, interlace),
                _ => Picture::Unknown,
            };
            match picture {
                Picture::RandomAccess { .. } => *best = Some(at),
                Picture::Intra => *intra = Some(at),
                _ => {}
            }
        };

        while self.position < limit {
            let at = self.position;
            let Some(p) = self.next_packet_raw() else { break };
            let h = Self::header(&p);
            if !formats.contains_key(&h.pid) || !h.has_payload() {
                continue;
            }
            let payload = &p[h.payload_start..h.payload_end];
            if h.start
                && let Some((pts, _)) = Self::pes_times(payload) {
                    decide(&mut formats, &candidate, &mut decided, &prefix, &mut best, &mut intra);
                    let t = self.ns(pts);
                    if t > target {
                        break;
                    }
                    candidate = Some((at, t, h.pid));
                    prefix.clear();
                    decided = false;
                }
            if !decided {
                prefix.extend_from_slice(payload);
                if prefix.len() >= 16 * 1024 {
                    decide(&mut formats, &candidate, &mut decided, &prefix, &mut best, &mut intra);
                }
            }
        }
        decide(&mut formats, &candidate, &mut decided, &prefix, &mut best, &mut intra);
        (best, intra)
    }

    fn keyframe_pass(
        &mut self,
        video_track: i64,
        use_flags: bool,
        progress: &mut dyn FnMut(i64, bool) -> bool,
    ) -> Option<(KeyframeScan, bool)> {
        let mut video_pid = -1i64;
        let mut codec: Option<Payload> = None;
        let mut interlace = false;
        let adopt = |entries: &[Entry], video_pid: &mut i64, codec: &mut Option<Payload>| {
            if let Some(e) = entries.iter().find(|e| e.track.kind == TrackKind::Video) {
                *video_pid = e.pid;
                *codec = Some(e.payload.clone());
            }
        };
        if let Some(first) = self.programs.first() {
            adopt(&first.2, &mut video_pid, &mut codec);
        }
        if video_pid < 0 {
            return None;
        }
        let mut pat_pmt = self.pmt_pid;
        let mut identity = self.pmt_identity;
        self.sections.clear();

        let mut keys: Vec<i64> = Vec::new();
        let mut changes: Vec<i64> = Vec::new();
        let mut pending_change = false;
        let mut last_params: Option<Vec<u8>> = None;
        let mut end_ns: i64 = 0;
        let mut unit: Option<(i64, Vec<u8>, bool)> = None;
        let mut flagged_keys = 0i64;
        let mut unflagged_keys = 0i64;
        let mut stop = false;
        let mut skipped = 0i64;
        let mut flags_lie = false;

        #[allow(clippy::too_many_arguments)]
        fn decide_unit(
            unit: &mut Option<(i64, Vec<u8>, bool)>,
            codec: &Option<Payload>,
            interlace: &mut bool,
            final_unit: bool,
            use_flags: bool,
            flagged_keys: &mut i64,
            unflagged_keys: &mut i64,
            flags_lie: &mut bool,
            stop: &mut bool,
            keys: &mut Vec<i64>,
            changes: &mut Vec<i64>,
            pending_change: &mut bool,
            last_params: &mut Option<Vec<u8>>,
            progress: &mut dyn FnMut(i64, bool) -> bool,
        ) {
            let Some(u) = unit.as_ref() else { return };
            let mut key = false;
            let mut params: Vec<u8> = Vec::new();
            let mut decided = final_unit;
            let bytes = &u.1;
            match codec {
                Some(Payload::Video(c)) => {
                    let c = *c;
                    let units = nal::annexb_units(bytes);
                    let vcl = units.iter().find(|r| {
                        let t = c.unit_type(bytes[r.start]);
                        if c == NalCodec::H264 { (1..=5).contains(&t) } else { t < 32 }
                    });
                    if vcl.is_some_and(|r| r.len() >= 16) || final_unit {
                        decided = true;
                    }
                    if !decided {
                        return;
                    }
                    key = nal::is_keyframe(bytes, &units, c);
                    for r in &units {
                        let t = c.unit_type(bytes[r.start]);
                        if (c == NalCodec::H264 && (t == 7 || t == 8)) || (c == NalCodec::Hevc && (32..=34).contains(&t)) {
                            params.extend_from_slice(&bytes[r.clone()]);
                        }
                    }
                }
                Some(Payload::OtherVideo(format)) => {
                    let picture = format.picture(bytes, interlace);
                    if picture == Picture::Unknown && !final_unit {
                        return;
                    }
                    key = picture.is_keyframe();
                    if let Some(header) = format.sequence_header(bytes) {
                        params = header.to_vec();
                    }
                }
                _ => {}
            }
            let u = unit.take().unwrap();
            if !key {
                return;
            }
            if !u.2 && use_flags && *flagged_keys >= 3 && *unflagged_keys == 0 {
                *flags_lie = true;
                *stop = true;
                return;
            }
            if u.2 {
                *flagged_keys += 1;
            } else {
                *unflagged_keys += 1;
            }
            if u.0 > keys.last().copied().unwrap_or(i64::MIN) {
                keys.push(u.0);
                if let Some(last) = last_params.as_ref()
                    && !params.is_empty() && &params != last {
                        *pending_change = true;
                    }
                let change = *pending_change && keys.len() > 1;
                if change {
                    changes.push(u.0);
                }
                *pending_change = false;
                if !params.is_empty() {
                    *last_params = Some(params);
                }
                if !progress(u.0, change) {
                    *stop = true;
                }
            }
        }

        let chunk_packets = 16_384i64;
        let mut offset = self.first_packet;
        let size = self.source.size();
        let step = self.packet_size as usize;
        while !stop && offset + self.packet_size <= size {
            let count = (chunk_packets * self.packet_size).min((size - offset) / self.packet_size * self.packet_size) as usize;
            if count == 0 {
                break;
            }
            let Some(data) = self.source.read(offset, count) else { break };
            let mut i = 0usize;
            while i + step <= data.len() {
                let p = i + self.sync_offset;
                if data[p] != 0x47 {
                    i += 1;
                    while i + 2 * step <= data.len() && !(data[i + self.sync_offset] == 0x47 && data[i + self.sync_offset + step] == 0x47) {
                        i += 1;
                    }
                    continue;
                }
                let pid = (((data[p + 1] & 0x1F) as i64) << 8) | data[p + 2] as i64;
                let mut pkt = [0u8; 188];
                pkt.copy_from_slice(&data[p..p + 188]);
                let h = Self::header(&pkt);
                if pid == video_pid {
                    if h.start {
                        decide_unit(
                            &mut unit,
                            &codec,
                            &mut interlace,
                            true,
                            use_flags,
                            &mut flagged_keys,
                            &mut unflagged_keys,
                            &mut flags_lie,
                            &mut stop,
                            &mut keys,
                            &mut changes,
                            &mut pending_change,
                            &mut last_params,
                            progress,
                        );
                        let control = (data[p + 3] >> 4) & 3;
                        let rai = control & 2 != 0 && data[p + 4] > 0 && data[p + 5] & 0x40 != 0;
                        let payload = &pkt[h.payload_start..h.payload_end];
                        if let Some((pts, _)) = Self::pes_times(payload) {
                            let t = self.ns(pts);
                            end_ns = end_ns.max(t);
                            let trusted = use_flags && flagged_keys >= 3 && unflagged_keys == 0;
                            let look = if !trusted || rai {
                                true
                            } else {
                                skipped += 1;
                                skipped % 8 == 0
                            };
                            if look {
                                let header_length = 9 + payload[8] as usize;
                                let prefix = if header_length < payload.len() { payload[header_length..].to_vec() } else { Vec::new() };
                                unit = Some((t, prefix, rai));
                                decide_unit(
                                    &mut unit,
                                    &codec,
                                    &mut interlace,
                                    false,
                                    use_flags,
                                    &mut flagged_keys,
                                    &mut unflagged_keys,
                                    &mut flags_lie,
                                    &mut stop,
                                    &mut keys,
                                    &mut changes,
                                    &mut pending_change,
                                    &mut last_params,
                                    progress,
                                );
                            }
                        }
                    } else if let Some(u) = &mut unit
                        && h.has_payload() {
                            u.1.extend_from_slice(&pkt[h.payload_start..h.payload_end]);
                            let full = u.1.len() >= 16 * 1024;
                            decide_unit(
                                &mut unit,
                                &codec,
                                &mut interlace,
                                full,
                                use_flags,
                                &mut flagged_keys,
                                &mut unflagged_keys,
                                &mut flags_lie,
                                &mut stop,
                                &mut keys,
                                &mut changes,
                                &mut pending_change,
                                &mut last_params,
                                progress,
                            );
                        }
                } else if (pid == 0 || pid == pat_pmt)
                    && h.has_payload()
                        && let Some(table) = self.section(&h, &pkt) {
                            if pid == 0 {
                                if let Some(next) = Self::parse_pat(&table) {
                                    pat_pmt = next;
                                }
                            } else if let Some((id, entries)) = self.pmt_entries(&table)
                                && !entries.is_empty() && id != identity {
                                    identity = id;
                                    adopt(&entries, &mut video_pid, &mut codec);
                                    unit = None;
                                    pending_change = true;
                                }
                        }
                i += step;
                if stop {
                    break;
                }
            }
            if i == 0 {
                break;
            }
            offset += i as i64;
        }
        if !stop {
            decide_unit(
                &mut unit,
                &codec,
                &mut interlace,
                true,
                use_flags,
                &mut flagged_keys,
                &mut unflagged_keys,
                &mut flags_lie,
                &mut stop,
                &mut keys,
                &mut changes,
                &mut pending_change,
                &mut last_params,
                progress,
            );
        }
        self.sections.clear();
        self.rewind(self.first_packet);
        if flags_lie {
            return Some((KeyframeScan::default(), true));
        }
        if stop {
            return None;
        }
        let frame = self.tracks.iter().find(|t| t.number == video_track).and_then(|t| t.default_duration_ns).unwrap_or(40_000_000);
        Some((KeyframeScan { keys, changes, end_ns: self.duration_ns.max(end_ns + frame) }, false))
    }
}

impl Reader for MpegTsReader {
    fn container(&self) -> Container {
        Container::MpegTs
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn capabilities(&self) -> u32 {
        crate::types::CAP_KEYFRAME_SCAN
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending.is_empty() {
            if !self.step() {
                if self.flushed {
                    return None;
                }
                self.flushed = true;
                let pids: Vec<i64> = self.streams.keys().copied().collect();
                for pid in pids {
                    if let Some(mut s) = self.streams.remove(&pid) {
                        self.flush_stream(&mut s);
                        self.streams.insert(pid, s);
                    }
                }
                if self.pending.is_empty() {
                    return None;
                }
            }
        }
        self.pending.pop_front()
    }

    fn seek(&mut self, target_ns: i64, video_track: Option<i64>) {
        let video = video_track.or_else(|| self.tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number));
        let number = video.or_else(|| self.tracks.first().map(|t| t.number)).unwrap_or(-1);
        let pids = self.track_pids.get(&number).cloned().unwrap_or_else(|| [number].into_iter().collect());
        if target_ns <= 0 || self.duration_ns <= 0 || number < 0 {
            self.rewind(self.first_packet);
            return;
        }
        let span = self.source.size() - self.first_packet;
        let mut lo = self.first_packet;
        let mut hi = self.source.size();
        let guess = self.aligned(self.first_packet + io::ns(span as f64 * target_ns as f64 / self.duration_ns as f64));
        if let Some(t) = self.first_time(guess, &pids) {
            if t.0 <= target_ns {
                lo = guess;
            } else {
                hi = guess;
            }
        }
        let mut steps = 0;
        while hi - lo > self.packet_size * 512 && steps < 40 {
            steps += 1;
            let mid = self.aligned(lo + (hi - lo) / 2);
            match self.first_time(mid, &pids) {
                Some(t) if t.1 < hi => {
                    if t.0 <= target_ns {
                        lo = mid;
                    } else {
                        hi = mid;
                    }
                }
                _ => hi = mid,
            }
        }
        if video.is_none() {
            let a = self.aligned(lo);
            self.rewind(a);
            return;
        }
        let bytes_per_second = span as f64 / (self.duration_ns as f64 / 1_000_000_000.0);
        let mut back = (bytes_per_second * 3.0).max(1_048_576.0) as i64;
        let mut intra = None;
        for _ in 0..5 {
            let from = self.aligned(lo - back);
            let (key, unsignalled) = self.last_keyframe(from, target_ns, &pids);
            if let Some(key) = key {
                self.rewind(key);
                return;
            }
            intra = intra.or(unsignalled);
            if from == self.first_packet {
                break;
            }
            back *= 2;
        }
        let a = intra.unwrap_or_else(|| self.aligned(lo));
        self.rewind(a);
    }

    fn scan_keyframes(&mut self, video_track: i64, progress: &mut dyn FnMut(i64, bool) -> bool) -> Option<KeyframeScan> {
        let (fast, flags_lie) = self.keyframe_pass(video_track, true, progress)?;
        if !flags_lie {
            return Some(fast);
        }
        let (full, _) = self.keyframe_pass(video_track, false, progress)?;
        Some(full)
    }
}
