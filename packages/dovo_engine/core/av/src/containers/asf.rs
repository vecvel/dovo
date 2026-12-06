//! ASF reader for `.wmv`, `.wma`, `.asf` and `.dvr-ms` files.

use std::collections::BTreeMap;

use dovo_base::io::{self, Cursor, Source};
use crate::codec::audio_frames::FrameSplitter;
use crate::codec::directshow::{self, DirectShowStream, guid};
use crate::codec::nal;
use crate::codec::order::{PictureOrderCounter, PresentationReorder};
use crate::codec::riff::{self, NalFraming, RiffVideo};
use crate::codec::signals::StreamSignals;
use crate::types::{CAP_KEYFRAME_INDEX, Container, Packet, Reader, Track, TrackKind};

pub const HEADER_GUID: [u8; 16] = guid("75B22630-668E-11CF-A6D9-00AA0062CE6C");
const DATA_GUID: [u8; 16] = guid("75B22636-668E-11CF-A6D9-00AA0062CE6C");
const FILE_PROPERTIES_GUID: [u8; 16] = guid("8CABDCA1-A947-11CF-8EE4-00C00C205365");
const STREAM_PROPERTIES_GUID: [u8; 16] = guid("B7DC0791-A9B7-11CF-8EE6-00C00C205365");
const HEADER_EXTENSION_GUID: [u8; 16] = guid("5FBF03B5-A92E-11CF-8EE3-00C00C205365");
const EXTENDED_STREAM_GUID: [u8; 16] = guid("14E6A5CB-C672-4332-8399-A96952065B5A");
const LANGUAGE_LIST_GUID: [u8; 16] = guid("7C4346A9-EFE0-4BFC-B229-393EDE415C85");
const SIMPLE_INDEX_GUID: [u8; 16] = guid("33000890-E5B1-11CF-89F4-00A0C90349CB");
const AUDIO_MEDIA_GUID: [u8; 16] = guid("F8699E40-5B4D-11CF-A8FD-00805F5C442B");
const VIDEO_MEDIA_GUID: [u8; 16] = guid("BC19EFC0-5B4D-11CF-A8FD-00805F5C442B");
const ENCRYPTION_GUIDS: [[u8; 16]; 2] =
    [guid("2211B3FB-BD23-11D2-B4B7-00A0C955FC6E"), guid("298AE614-2622-4C17-B935-DAE07EE9289C")];
const BINARY_MEDIA_GUID: [u8; 16] = guid("3AFB65E2-47EF-40F2-AC2C-70A90D71D343");

const TIME_SLOTS: usize = 128;
/// How far past the preroll a seek looks back for audio sent ahead of its presentation time.
const SEND_AHEAD_MARGIN_MS: i64 = 10_000;

struct ProbeState {
    counter: PictureOrderCounter,
    pocs: Vec<i64>,
    times_ms: Vec<i64>,
    signals: StreamSignals,
}

#[derive(Default)]
struct HeldFrame {
    data: Vec<u8>,
    keyframe: bool,
    format: Option<Box<Track>>,
}

struct Stream {
    number: i64,
    track: Track,
    video: Option<RiffVideo>,
    splitter: Option<FrameSplitter>,
    object: Vec<u8>,
    object_number: i64,
    object_size: usize,
    object_time_ms: i64,
    object_key: bool,
    collecting: bool,
    counter: Option<PictureOrderCounter>,
    reorder: Option<PresentationReorder>,
    held: Vec<HeldFrame>,
    times: [i64; TIME_SLOTS],
    decoded: i64,
    await_keyframe: bool,
    /// Payloads in data packets before this one are skipped (set by a seek).
    first_packet: i64,
    format: Option<Box<Track>>,
    probe: Option<ProbeState>,
}

impl Stream {
    fn new(number: i64) -> Stream {
        Stream {
            number,
            track: Track { number, ..Default::default() },
            video: None,
            splitter: None,
            object: Vec::new(),
            object_number: -1,
            object_size: 0,
            object_time_ms: 0,
            object_key: false,
            collecting: false,
            counter: None,
            reorder: None,
            held: Vec::new(),
            times: [0; TIME_SLOTS],
            decoded: 0,
            await_keyframe: false,
            first_packet: 0,
            format: None,
            probe: None,
        }
    }

    fn reset(&mut self) {
        self.object.clear();
        self.collecting = false;
        if let Some(sp) = &mut self.splitter {
            sp.reset();
        }
        if let Some(c) = &mut self.counter {
            c.forget();
        }
        if let Some(r) = &mut self.reorder {
            r.reset();
        }
        self.held.clear();
        self.decoded = 0;
        self.await_keyframe = self.reorder.is_some();
        self.first_packet = 0;
    }

    fn time_for_display(&self, d: i64) -> i64 {
        let last = self.decoded - 1;
        if d <= last && last - d < TIME_SLOTS as i64 && d >= 0 {
            return self.times[(d as usize) % TIME_SLOTS];
        }
        let frame = self.track.default_duration_ns.unwrap_or(41_708_333);
        let last_time = if last >= 0 { self.times[(last as usize) % TIME_SLOTS] } else { 0 };
        io::add(last_time, io::mul(d - last, frame))
    }
}

struct PacketInfo {
    at: usize,
    length_flags: u8,
    property_flags: u8,
    end: usize,
    send_ms: i64,
}

struct SimpleIndex {
    interval_ns: i64,
    packets: Vec<u32>,
}

pub struct AsfReader {
    cursor: Cursor,
    streams: BTreeMap<i64, Stream>,
    tracks: Vec<Track>,
    duration_ns: i64,
    languages: Vec<String>,
    frame_ns: BTreeMap<i64, i64>,
    language_indexes: BTreeMap<i64, usize>,
    encrypted: bool,
    packet_size: usize,
    preroll_ms: i64,
    data_start: i64,
    packet_count: i64,
    next_packet_index: i64,
    simple_index: Option<SimpleIndex>,
    pending: Vec<Packet>,
    pending_head: usize,
    flushed: bool,
    collect_parameters: bool,
}

impl AsfReader {
    pub fn open(source: Source) -> Option<AsfReader> {
        let mut r = AsfReader {
            cursor: Cursor::new(source),
            streams: BTreeMap::new(),
            tracks: Vec::new(),
            duration_ns: 0,
            languages: Vec::new(),
            frame_ns: BTreeMap::new(),
            language_indexes: BTreeMap::new(),
            encrypted: false,
            packet_size: 0,
            preroll_ms: 0,
            data_start: 0,
            packet_count: 0,
            next_packet_index: 0,
            simple_index: None,
            pending: Vec::new(),
            pending_head: 0,
            flushed: false,
            collect_parameters: false,
        };
        let header = r.cursor.read(30)?;
        if header[0..16] != HEADER_GUID {
            return None;
        }
        let header_end = io::i64_le(&header, 16);
        if header_end <= 30 || header_end >= r.cursor.size() {
            return None;
        }
        r.read_objects(30, header_end);
        r.read_top_level(header_end);
        if r.packet_size == 0 || r.data_start <= 0 {
            return None;
        }
        for s in r.streams.values_mut() {
            if r.encrypted {
                s.track.unsupported_encoding = true;
            }
            if let Some(&idx) = r.language_indexes.get(&s.number)
                && let Some(lang) = r.languages.get(idx)
                    && !lang.is_empty() {
                        s.track.language = Some(lang.clone());
                    }
            if s.track.kind == TrackKind::Video && s.track.default_duration_ns.is_none()
                && let Some(&frame) = r.frame_ns.get(&s.number) {
                    s.track.default_duration_ns = Some(frame);
                }
        }
        r.find_parameter_sets();
        let mut audio_seen = false;
        let mut video_seen = false;
        for s in r.streams.values_mut() {
            s.track.number = s.number;
            match s.track.kind {
                TrackKind::Audio => {
                    s.track.is_default = !audio_seen;
                    audio_seen = true;
                }
                TrackKind::Video => {
                    s.track.is_default = !video_seen;
                    video_seen = true;
                }
                _ => {}
            }
        }
        r.tracks = r.streams.values().filter(|s| s.track.kind != TrackKind::Other).map(|s| s.track.clone()).collect();
        if r.tracks.is_empty() {
            return None;
        }
        r.restart();
        Some(r)
    }

    fn read_objects(&mut self, start: i64, end: i64) {
        let mut at = start;
        while at + 24 <= end {
            let Some(head) = self.cursor.source.read(at, 24) else { break };
            let id: [u8; 16] = head[0..16].try_into().unwrap();
            let size = io::i64_le(&head, 16);
            if size < 24 || size > end - at {
                break;
            }
            if id == HEADER_EXTENSION_GUID {
                if size >= 46 {
                    self.read_objects(at + 24 + 22, at + size);
                }
                at += size;
                continue;
            }
            let Some(body) = self.cursor.source.read(at + 24, (size - 24) as usize) else { break };
            if id == FILE_PROPERTIES_GUID && body.len() >= 80 {
                let play_duration = io::i64_le(&body, 40);
                self.preroll_ms = io::i64_le(&body, 56).min(1 << 32);
                let min_size = io::u32_le(&body, 68) as usize;
                let max_size = io::u32_le(&body, 72) as usize;
                self.packet_size = if min_size == max_size { min_size } else { 0 };
                self.packet_count = io::i64_le(&body, 32);
                self.duration_ns = (io::mul(play_duration, 100) - io::mul(self.preroll_ms, 1_000_000)).max(0);
            } else if id == STREAM_PROPERTIES_GUID {
                self.read_stream_properties(&body);
            } else if id == EXTENDED_STREAM_GUID {
                self.read_extended_stream(&body);
            } else if id == LANGUAGE_LIST_GUID {
                self.read_languages(&body);
            } else if ENCRYPTION_GUIDS.contains(&id) {
                self.encrypted = true;
            }
            at += size;
        }
    }

    fn read_stream_properties(&mut self, b: &[u8]) {
        if b.len() < 54 {
            return;
        }
        let kind: [u8; 16] = b[0..16].try_into().unwrap();
        let specific_len = io::u32_le(b, 40) as usize;
        let flags = io::u16_le(b, 48);
        let number = (flags & 0x7F) as i64;
        if number <= 0 || self.streams.contains_key(&number) || 54 + specific_len > b.len() {
            return;
        }
        let specific = &b[54..54 + specific_len];
        let mut s = Stream::new(number);
        if kind == AUDIO_MEDIA_GUID {
            let Some((track, framing)) = riff::riff_audio(specific) else { return };
            s.track = track;
            s.splitter = framing.map(FrameSplitter::new);
        } else if kind == VIDEO_MEDIA_GUID && specific.len() >= 11 {
            let format_size = io::u16_le(specific, 9) as usize;
            if 11 + format_size > specific.len() {
                return;
            }
            let Some(video) = riff::riff_video(&specific[11..11 + format_size]) else { return };
            s.track = video.track.clone();
            s.video = Some(video);
        } else if kind == BINARY_MEDIA_GUID {
            let Some(stream) = directshow::binary_media_stream(specific) else { return };
            match stream {
                DirectShowStream::Video(video) => {
                    s.track = video.track.clone();
                    s.video = Some(video);
                }
                DirectShowStream::Audio(track, framing) => {
                    s.track = track;
                    s.splitter = framing.map(FrameSplitter::new);
                }
                DirectShowStream::Subtitle(_) => return,
            }
        } else {
            return;
        }
        if flags & 0x8000 != 0 {
            s.track.unsupported_encoding = true;
        }
        self.streams.insert(number, s);
    }

    fn read_extended_stream(&mut self, b: &[u8]) {
        if b.len() < 64 {
            return;
        }
        let number = io::u16_le(b, 48) as i64;
        let language_index = io::u16_le(b, 50) as usize;
        let time_per_frame = io::i64_le(b, 52);
        let names = io::u16_le(b, 60) as usize;
        let systems = io::u16_le(b, 62) as usize;
        let mut i = 64usize;
        for _ in 0..names {
            if i + 4 > b.len() {
                return;
            }
            i += 4 + io::u16_le(b, i + 2) as usize;
        }
        for _ in 0..systems {
            if i + 22 > b.len() {
                return;
            }
            let ext = io::u32_le(b, i + 18) as usize;
            if ext > b.len() - (i + 22) {
                return;
            }
            i += 22 + ext;
        }
        if i + 24 <= b.len() && b[i..i + 16] == STREAM_PROPERTIES_GUID {
            let size = io::i64_le(b, i + 16) as usize;
            if size > 24 && size <= b.len() - i {
                self.read_stream_properties(&b[i + 24..i + size]);
            }
        }
        if time_per_frame > 0 {
            self.frame_ns.insert(number, io::mul(time_per_frame, 100));
        }
        self.language_indexes.insert(number, language_index);
    }

    fn read_languages(&mut self, b: &[u8]) {
        if b.len() < 2 {
            return;
        }
        let count = io::u16_le(b, 0) as usize;
        let mut i = 2usize;
        for _ in 0..count {
            if i >= b.len() {
                return;
            }
            let length = b[i] as usize;
            if i + 1 + length > b.len() {
                return;
            }
            let mut units = Vec::with_capacity(length / 2);
            let mut j = 0usize;
            while j + 1 < length {
                let u = u16::from_le_bytes([b[i + 1 + j], b[i + 2 + j]]);
                if u == 0 {
                    break;
                }
                units.push(u);
                j += 2;
            }
            let tag = String::from_utf16_lossy(&units);
            let primary = tag.split('-').next().unwrap_or("").to_ascii_lowercase();
            self.languages.push(primary);
            i += 1 + length;
        }
    }

    fn read_top_level(&mut self, start: i64) {
        let mut at = start;
        let file_size = self.cursor.size();
        while at + 24 <= file_size {
            let Some(head) = self.cursor.source.read(at, 24) else { break };
            let id: [u8; 16] = head[0..16].try_into().unwrap();
            let mut size = io::i64_le(&head, 16);
            if id == DATA_GUID {
                self.data_start = at + 50;
                if size < 50 || size > file_size - at {
                    size = file_size - at;
                }
                if self.packet_size > 0 {
                    let ps = self.packet_size as i64;
                    self.packet_count = (size - 50 + ps - 1) / ps;
                }
            } else if id == SIMPLE_INDEX_GUID && size >= 56 {
                let read_len = (size - 24).min(64 << 20).min(file_size - (at + 24)) as usize;
                if let Some(body) = self.cursor.source.read(at + 24, read_len)
                    && body.len() >= 32 {
                        let interval = io::mul(io::i64_le(&body, 16), 100);
                        let count = (io::u32_le(&body, 28) as usize).min((body.len() - 32) / 6);
                        let mut packets = Vec::with_capacity(count);
                        for e in 0..count {
                            packets.push(io::u32_le(&body, 32 + e * 6));
                        }
                        if interval > 0 && !packets.is_empty() && self.simple_index.is_none() {
                            self.simple_index = Some(SimpleIndex { interval_ns: interval, packets });
                        }
                    }
            }
            if size < 24 {
                break;
            }
            at += size;
        }
    }

    fn find_parameter_sets(&mut self) {
        let has_probed = self.streams.values().any(|s| s.video.as_ref().and_then(|v| v.framing.codec()).is_some());
        let needs_sniff = self.streams.values().any(|s| s.video.as_ref().is_some_and(|v| v.needs_sniff()));
        if !has_probed && !needs_sniff {
            return;
        }
        for s in self.streams.values_mut() {
            if let Some(codec) = s.video.as_ref().and_then(|v| v.framing.codec()) {
                s.probe = Some(ProbeState {
                    counter: PictureOrderCounter::with_record(codec, s.track.codec_private.as_deref()),
                    pocs: Vec::new(),
                    times_ms: Vec::new(),
                    signals: StreamSignals::default(),
                });
            }
        }
        fn waiting(s: &Stream) -> bool {
            let Some(v) = &s.video else { return false };
            if v.needs_sniff() {
                return true;
            }
            match v.framing {
                NalFraming::AnnexB(_) => !v.params.as_ref().is_none_or(|p| p.is_complete()),
                _ => false,
            }
        }
        fn probing(s: &Stream) -> bool {
            s.probe.as_ref().is_some_and(|p| p.pocs.len() < 48 || !p.signals.saw_keyframe)
        }
        self.collect_parameters = true;
        self.restart();
        let mut reads = 0usize;
        while self.streams.values().any(|s| waiting(s) || probing(s)) && reads < 2000 && self.read_packet() {
            reads += 1;
        }
        self.collect_parameters = false;
        for s in self.streams.values_mut() {
            let Some(mut video) = s.video.take() else { continue };
            video.finish();
            video.track.language = s.track.language.clone();
            video.track.unsupported_encoding = s.track.unsupported_encoding;
            if let (Some(probe), Some(codec)) = (s.probe.take(), video.framing.codec()) {
                probe.signals.apply(&mut video.track);
                let mut sorted = probe.times_ms.clone();
                sorted.sort_unstable();
                if video.track.default_duration_ns.is_none()
                    && let Some(step) = sorted.windows(2).map(|w| w[1] - w[0]).filter(|&d| d > 0).min() {
                        video.track.default_duration_ns = Some(io::mul(step, 1_000_000));
                    }
                let falls = probe.pocs.windows(2).any(|w| w[0] != i64::MIN && w[1] != i64::MIN && w[1] < w[0]);
                let rising = probe.times_ms.windows(2).all(|w| w[1] >= w[0]);
                if falls && rising {
                    s.counter = Some(PictureOrderCounter::with_record(codec, video.track.codec_private.as_deref()));
                    s.reorder = Some(PresentationReorder::new(codec));
                }
            }
            s.track = video.track.clone();
            s.video = Some(video);
        }
    }

    fn restart(&mut self) {
        self.next_packet_index = 0;
        self.pending.clear();
        self.pending_head = 0;
        self.flushed = false;
        for s in self.streams.values_mut() {
            s.reset();
        }
    }

    fn send_time(&self, index: i64) -> Option<i64> {
        let off = io::add(self.data_start, io::mul(index, self.packet_size as i64));
        let raw = self.cursor.source.read(off, self.packet_size.min(32))?;
        Self::parse_info(&raw, usize::MAX).map(|info| info.send_ms)
    }

    fn field(b: &[u8], i: &mut usize, kind: u8) -> Option<usize> {
        let width = match kind & 3 {
            0 => 0usize,
            1 => 1,
            2 => 2,
            _ => 4,
        };
        if *i + width > b.len() {
            return None;
        }
        let mut v = 0usize;
        for k in 0..width {
            v |= (b[*i + k] as usize) << (8 * k);
        }
        *i += width;
        Some(v)
    }

    fn parse_info(b: &[u8], packet_size: usize) -> Option<PacketInfo> {
        if b.len() < 2 {
            return None;
        }
        let mut i = 0usize;
        if b[0] & 0x80 != 0 {
            i = 1 + (b[0] & 0x0F) as usize;
        }
        if i + 2 > b.len() {
            return None;
        }
        let length_flags = b[i];
        let property_flags = b[i + 1];
        i += 2;
        let length = Self::field(b, &mut i, length_flags >> 5)?;
        Self::field(b, &mut i, length_flags >> 1)?;
        let padding = Self::field(b, &mut i, length_flags >> 3)?;
        if i + 6 > b.len() {
            return None;
        }
        let send_ms = io::u32_le(b, i) as i64;
        i += 6;
        // The padding sits at the end of the whole packet, so a packet cut short by the end of the
        // file loses its padding first: the payload ends at the packet's padded end or the cut.
        let total = if length > 0 { length.min(packet_size) } else { packet_size };
        let end = i.max(total.saturating_sub(padding)).min(b.len());
        Some(PacketInfo { at: i, length_flags, property_flags, end, send_ms })
    }

    /// The bytes of data packet `index` (shorter for a cut last packet), or None past the end.
    fn raw_packet(&self, index: i64) -> Option<Vec<u8>> {
        let at = io::add(self.data_start, io::mul(index, self.packet_size as i64));
        let file_size = self.cursor.size();
        if index < 0 || index >= self.packet_count || at >= file_size {
            return None;
        }
        let count = (self.packet_size as i64).min(file_size - at) as usize;
        self.cursor.source.read(at, count).filter(|raw| !raw.is_empty())
    }

    fn read_packet(&mut self) -> bool {
        let index = self.next_packet_index;
        let Some(raw) = self.raw_packet(index) else { return false };
        self.next_packet_index += 1;
        self.parse_payloads(&raw, index);
        true
    }

    fn parse_payloads(&mut self, b: &[u8], packet: i64) {
        let Some(mut info) = Self::parse_info(b, self.packet_size) else { return };
        let end = info.end.min(b.len());
        let p = &b[..end];
        let pf = info.property_flags;
        let mut count = 1usize;
        let mut length_type = 0u8;
        let multiple = info.length_flags & 1 != 0;
        if multiple {
            if info.at >= end {
                return;
            }
            count = (p[info.at] & 0x3F) as usize;
            length_type = p[info.at] >> 6;
            info.at += 1;
        }
        let mut i = info.at;
        for _ in 0..count {
            if i >= end {
                return;
            }
            let stream_byte = p[i];
            i += 1;
            let Some(object_number) = Self::field(p, &mut i, pf >> 4) else { return };
            let Some(offset) = Self::field(p, &mut i, pf >> 2) else { return };
            let Some(replicated) = Self::field(p, &mut i, pf) else { return };
            let mut object_size = 0usize;
            let mut time_ms = offset as i64;
            let mut delta = 0i64;
            if replicated == 1 {
                if i >= end {
                    return;
                }
                delta = p[i] as i64;
                i += 1;
            } else {
                if replicated > end - i {
                    return;
                }
                if replicated >= 8 {
                    object_size = io::u32_le(p, i) as usize;
                    time_ms = io::u32_le(p, i + 4) as i64;
                }
                i += replicated;
            }
            let mut length = if multiple {
                let Some(l) = Self::field(p, &mut i, length_type) else { return };
                l
            } else {
                end - i
            };
            if b.len() < self.packet_size && length > end - i {
                length = end - i;
            }
            if length > end - i {
                return;
            }
            let stream_num = (stream_byte & 0x7F) as i64;
            let key = stream_byte & 0x80 != 0;
            if self.streams.get(&stream_num).is_some_and(|s| packet >= s.first_packet) {
                if replicated == 1 {
                    let mut j = i;
                    let mut k = 0i64;
                    while j < i + length {
                        let size = p[j] as usize;
                        j += 1;
                        if size > i + length - j {
                            break;
                        }
                        self.deliver(stream_num, &p[j..j + size], time_ms + k * delta, key);
                        j += size;
                        k += 1;
                    }
                } else {
                    self.fragment(stream_num, &p[i..i + length], object_number as i64, offset, object_size, time_ms, key);
                }
            }
            i += length;
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn fragment(&mut self, stream_num: i64, data: &[u8], number: i64, offset: usize, size: usize, time_ms: i64, key: bool) {
        let complete = {
            let s = self.streams.get_mut(&stream_num).unwrap();
            if offset == 0 {
                s.object.clear();
                s.object_number = number;
                s.object_size = if size > 0 { size } else { data.len() };
                s.object_time_ms = time_ms;
                s.object_key = key;
                s.collecting = true;
            } else if !s.collecting || number != s.object_number || offset != s.object.len() {
                s.collecting = false;
                return;
            }
            s.object.extend_from_slice(data);
            if s.object.len() >= s.object_size {
                s.collecting = false;
                Some((std::mem::take(&mut s.object), s.object_time_ms, s.object_key))
            } else {
                None
            }
        };
        if let Some((buf, t_ms, k)) = complete {
            self.deliver(stream_num, &buf, t_ms, k);
            if let Some(s) = self.streams.get_mut(&stream_num) {
                let mut recycled = buf;
                recycled.clear();
                s.object = recycled;
            }
        }
    }

    fn deliver(&mut self, stream_num: i64, data: &[u8], time_ms: i64, key: bool) {
        if self.collect_parameters {
            let s = self.streams.get_mut(&stream_num).unwrap();
            if s.video.as_ref().is_some_and(|v| v.needs_sniff()) && !data.is_empty() {
                if let Some(v) = &s.video {
                    s.video = Some(v.redetected(data));
                }
                if s.probe.is_none()
                    && let Some(codec) = s.video.as_ref().and_then(|v| v.framing.codec()) {
                        s.probe = Some(ProbeState {
                            counter: PictureOrderCounter::with_record(codec, s.video.as_ref().and_then(|v| v.track.codec_private.as_deref())),
                            pocs: Vec::new(),
                            times_ms: Vec::new(),
                            signals: StreamSignals::default(),
                        });
                    }
            }
            let Some(v) = &mut s.video else { return };
            let framing = v.framing;
            let Some((codec, units)) = framing.units(data) else { return };
            if matches!(framing, NalFraming::AnnexB(_))
                && let Some(params) = &mut v.params {
                    params.collect(data, &units);
                }
            if let Some(probe) = &mut s.probe
                && (probe.pocs.len() < 48 || !probe.signals.saw_keyframe) {
                    let picture = probe.counter.picture(data, &units);
                    probe.pocs.push(picture.map_or(i64::MIN, |p| if p.restarts { i64::MIN } else { p.poc }));
                    probe.times_ms.push(time_ms);
                    probe.signals.scan(data, &units, codec, nal::is_keyframe(data, &units, codec));
                }
            return;
        }

        let pts_ns = io::mul(time_ms - self.preroll_ms, 1_000_000);
        let s = self.streams.get_mut(&stream_num).unwrap();
        if let Some(framing) = s.video.as_ref().map(|v| v.framing) {
            let (out, keyframe) = framing.frame(data.to_vec(), key);
            if out.is_empty() {
                return;
            }
            if s.await_keyframe {
                if !keyframe {
                    return;
                }
                s.await_keyframe = false;
            }
            if keyframe
                && let NalFraming::AnnexB(codec) = framing {
                    let units = nal::length_prefixed_units(&out, 4);
                    if let Some((record, info)) = nal::ParameterSets::change(&out, &units, codec, s.track.codec_private.as_deref()) {
                        s.track = s.track.reconfigured(record, &info);
                        if let Some(v) = &mut s.video {
                            v.track = s.track.clone();
                        }
                        s.format = Some(Box::new(s.track.clone()));
                    }
                }
            let format = s.format.take();
            if s.reorder.is_none() {
                self.pending.push(Packet {
                    track: s.number,
                    pts_ns,
                    duration_ns: s.track.default_duration_ns,
                    keyframe,
                    data: out,
                    format,
                    ..Default::default()
                });
                return;
            }
            let units = nal::length_prefixed_units(&out, framing.length_size());
            let picture = s.counter.as_mut().and_then(|c| c.picture(&out, &units));
            let index = s.decoded;
            s.times[(index as usize) % TIME_SLOTS] = pts_ns;
            s.decoded += 1;
            s.held.push(HeldFrame { data: out, keyframe, format });
            let indexes = s.reorder.as_mut().map(|r| r.push(picture, index)).unwrap_or_default();
            Self::release_stream(s, &indexes, &mut self.pending);
        } else if let Some(splitter) = &mut s.splitter {
            splitter.push(data, Some(pts_ns));
            Self::drain_stream(s, false, &mut self.pending);
        } else {
            self.pending.push(Packet { track: s.number, pts_ns, duration_ns: None, keyframe: true, data: data.to_vec(), ..Default::default() });
        }
    }

    fn release_stream(s: &mut Stream, indexes: &[i64], pending: &mut Vec<Packet>) {
        if indexes.is_empty() {
            return;
        }
        let take = indexes.len().min(s.held.len());
        for (i, &display) in indexes.iter().take(take).enumerate() {
            let held = std::mem::take(&mut s.held[i]);
            pending.push(Packet {
                track: s.number,
                pts_ns: s.time_for_display(display),
                duration_ns: s.track.default_duration_ns,
                keyframe: held.keyframe,
                data: held.data,
                format: held.format,
                ..Default::default()
            });
        }
        s.held.drain(..take);
    }

    fn drain_stream(s: &mut Stream, final_drain: bool, pending: &mut Vec<Packet>) {
        let Some(splitter) = &mut s.splitter else { return };
        while let Some(frame) = splitter.next(final_drain) {
            let Some(pts_ns) = frame.pts_ns else { continue };
            pending.push(Packet {
                track: s.number,
                pts_ns,
                duration_ns: Some(frame.header.duration_ns()),
                keyframe: true,
                data: frame.data,
                ..Default::default()
            });
        }
    }

    fn last_keyframe_packet(&self, target: i64, near: i64, stream: i64) -> Option<i64> {
        let per_second = if self.duration_ns > 0 { self.packet_count as f64 / (self.duration_ns as f64 / 1_000_000_000.0) } else { 50.0 };
        let mut back = (per_second * 4.0).max(64.0) as i64;
        let ahead = (per_second * 10.0) as i64 + 64;
        for _ in 0..4 {
            let from = (near - back).max(0);
            let mut best = None;
            let mut index = from;
            let mut passed = false;
            while !passed && index < near + ahead {
                let Some(raw) = self.raw_packet(index) else { break };
                Self::object_starts(&raw, self.packet_size, |s, key, time_ms| {
                    if s != stream || !key {
                        return;
                    }
                    let t = io::mul(time_ms - self.preroll_ms, 1_000_000);
                    if t <= target {
                        best = Some(index);
                    } else {
                        passed = true;
                    }
                });
                index += 1;
            }
            if best.is_some() {
                return best;
            }
            if from == 0 {
                return None;
            }
            back = io::mul(back, 2);
        }
        None
    }

    /// The data packet each audio stream is read from after a seek to `target_ms` (ASF time, with
    /// the preroll) whose video starts in packet `anchor`. Muxers send audio ahead of its
    /// presentation time, so the audio at the anchor may already lie past the target: such a
    /// stream starts at the last earlier packet where one of its objects starts at or before the
    /// target, so the first audio after the seek reaches it. Streams whose audio at the anchor
    /// already reaches the target start at the anchor.
    fn audio_starts(&self, anchor: i64, target_ms: i64) -> BTreeMap<i64, i64> {
        let mut out = BTreeMap::new();
        let mut unseen: Vec<i64> = self.streams.values().filter(|s| s.track.kind == TrackKind::Audio).map(|s| s.number).collect();
        let mut late = Vec::new();
        let mut index = anchor;
        // An object never presents before its packet is sent, so once the send time passes the
        // target, a stream not seen yet starts late too.
        while !unseen.is_empty() && let Some(raw) = self.raw_packet(index) {
            let Some(info) = Self::parse_info(&raw, self.packet_size) else { break };
            if info.send_ms > target_ms {
                break;
            }
            Self::object_starts(&raw, self.packet_size, |stream, _, time_ms| {
                if let Some(at) = unseen.iter().position(|&s| s == stream) {
                    unseen.swap_remove(at);
                    if time_ms > target_ms {
                        late.push(stream);
                    }
                }
            });
            index += 1;
        }
        late.extend(unseen);
        // Audio is sent at most about the preroll ahead (measured up to the preroll plus 4 s); past
        // that margin there is no audio of the stream at the target (a gap or its end).
        let floor_ms = target_ms - self.preroll_ms - SEND_AHEAD_MARGIN_MS;
        let mut index = anchor - 1;
        while !late.is_empty() && let Some(raw) = self.raw_packet(index) {
            let Some(info) = Self::parse_info(&raw, self.packet_size) else { break };
            if info.send_ms < floor_ms {
                break;
            }
            let mut reached = Vec::new();
            Self::object_starts(&raw, self.packet_size, |stream, _, time_ms| {
                if late.contains(&stream) {
                    out.insert(stream, index);
                    if time_ms <= target_ms {
                        reached.push(stream);
                    }
                }
            });
            late.retain(|s| !reached.contains(s));
            index -= 1;
        }
        out
    }

    /// Calls `found(stream, keyframe, time_ms)` for every media object that starts in packet `b`
    /// (a first fragment or a compressed payload).
    fn object_starts(b: &[u8], packet_size: usize, mut found: impl FnMut(i64, bool, i64)) {
        let Some(mut info) = Self::parse_info(b, packet_size) else { return };
        let end = info.end.min(b.len());
        let p = &b[..end];
        let pf = info.property_flags;
        let mut count = 1usize;
        let mut length_type = 0u8;
        let multiple = info.length_flags & 1 != 0;
        if multiple {
            if info.at >= end {
                return;
            }
            count = (p[info.at] & 0x3F) as usize;
            length_type = p[info.at] >> 6;
            info.at += 1;
        }
        let mut i = info.at;
        for _ in 0..count {
            if i >= end {
                return;
            }
            let stream_byte = p[i];
            i += 1;
            if Self::field(p, &mut i, pf >> 4).is_none() {
                return;
            }
            let Some(offset) = Self::field(p, &mut i, pf >> 2) else { return };
            let Some(replicated) = Self::field(p, &mut i, pf) else { return };
            let mut time_ms = offset as i64;
            if replicated == 1 {
                if i >= end {
                    return;
                }
                i += 1;
            } else {
                if replicated > end - i {
                    return;
                }
                if replicated >= 8 {
                    time_ms = io::u32_le(p, i + 4) as i64;
                }
                i += replicated;
            }
            let length = if multiple {
                let Some(l) = Self::field(p, &mut i, length_type) else { return };
                l
            } else {
                end - i
            };
            if replicated == 1 || offset == 0 {
                found((stream_byte & 0x7F) as i64, stream_byte & 0x80 != 0, time_ms);
            }
            i += length.min(end - i);
        }
    }
}


impl Reader for AsfReader {
    fn container(&self) -> Container {
        Container::Asf
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn capabilities(&self) -> u32 {
        CAP_KEYFRAME_INDEX
    }

    fn keyframe_times_ns(&mut self, track: i64) -> Option<Vec<i64>> {
        let Some(index) = &self.simple_index else { return Some(Vec::new()) };
        let Some(s) = self.streams.get(&track) else { return Some(Vec::new()) };
        if s.reorder.is_some() || s.track.kind != TrackKind::Video {
            return Some(Vec::new());
        }
        let mut out = Vec::new();
        let mut last = None;
        for &packet in &index.packets {
            if Some(packet) == last {
                continue;
            }
            last = Some(packet);
            let Some(raw) = self.raw_packet(packet as i64) else { continue };
            Self::object_starts(&raw, self.packet_size, |stream, key, time_ms| {
                let t = io::mul(time_ms - self.preroll_ms, 1_000_000);
                if stream == track && key && t >= 0 && t > out.last().copied().unwrap_or(i64::MIN) {
                    out.push(t);
                }
            });
        }
        Some(out)
    }

    fn seek(&mut self, ns: i64, video_track: Option<i64>) {
        self.restart();
        if ns <= 0 || self.packet_count <= 0 {
            return;
        }
        let video_num = video_track
            .and_then(|vt| self.streams.contains_key(&vt).then_some(vt))
            .or_else(|| self.streams.values().find(|s| s.track.kind == TrackKind::Video).map(|s| s.number));
        let target_ms = ns / 1_000_000 + self.preroll_ms;
        // An index entry is trusted only when its packet starts a keyframe at or before the
        // target: some muxers write entries a keyframe or two late.
        let indexed = match (&self.simple_index, video_num) {
            (Some(index), Some(video)) => {
                let target_idx = (io::add(ns, io::mul(self.preroll_ms, 1_000_000)) / index.interval_ns).max(0) as usize;
                let packet = (index.packets[target_idx.min(index.packets.len() - 1)] as i64).min(self.packet_count - 1);
                let mut first_key = None;
                if let Some(raw) = self.raw_packet(packet) {
                    Self::object_starts(&raw, self.packet_size, |stream, key, time_ms| {
                        if stream == video && key && first_key.is_none() {
                            first_key = Some(time_ms);
                        }
                    });
                }
                first_key.is_some_and(|t| t <= target_ms).then_some(packet)
            }
            _ => None,
        };
        let anchor = indexed.unwrap_or_else(|| {
            let (mut lo, mut hi) = (0i64, self.packet_count);
            while hi - lo > 1 {
                let mid = (lo + hi) / 2;
                match self.send_time(mid) {
                    Some(t) if t <= target_ms => lo = mid,
                    _ => hi = mid,
                }
            }
            video_num.and_then(|v| self.last_keyframe_packet(ns, lo, v)).unwrap_or(lo)
        });
        let audio = self.audio_starts(anchor, target_ms);
        self.next_packet_index = anchor;
        for s in self.streams.values_mut() {
            // Objects ahead of the keyframe in its packet don't decode on their own.
            s.await_keyframe = s.video.is_some();
            s.first_packet = audio.get(&s.number).copied().unwrap_or(anchor);
            self.next_packet_index = self.next_packet_index.min(s.first_packet);
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending_head >= self.pending.len() {
            self.pending.clear();
            self.pending_head = 0;
            if !self.read_packet() {
                if self.flushed {
                    return None;
                }
                self.flushed = true;
                let keys: Vec<i64> = self.streams.keys().copied().collect();
                for key in keys {
                    let cut = {
                        let s = self.streams.get_mut(&key).unwrap();
                        if s.collecting && !s.object.is_empty() {
                            s.collecting = false;
                            Some((std::mem::take(&mut s.object), s.object_time_ms, s.object_key))
                        } else {
                            None
                        }
                    };
                    if let Some((buf, t_ms, k)) = cut {
                        self.deliver(key, &buf, t_ms, k);
                    }
                    let s = self.streams.get_mut(&key).unwrap();
                    Self::drain_stream(s, true, &mut self.pending);
                    let indexes = s.reorder.as_mut().map(|r| r.flush()).unwrap_or_default();
                    Self::release_stream(s, &indexes, &mut self.pending);
                }
                if self.pending.is_empty() {
                    return None;
                }
            }
        }
        let p = std::mem::take(&mut self.pending[self.pending_head]);
        self.pending_head += 1;
        Some(p)
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};
    use std::sync::Arc;

    use dovo_base::io::FileSource;
    use super::*;

    fn open(path: &Path) -> AsfReader {
        let source: Source = Arc::new(FileSource::open(path).unwrap());
        AsfReader::open(source).unwrap()
    }

    fn media_files() -> Vec<PathBuf> {
        let root = PathBuf::from(std::env::var_os("DOVO_TEST_MEDIA").expect("DOVO_TEST_MEDIA must name the test-media folder"));
        let mut files = Vec::new();
        for dir in ["samples-ffmpeg/wmv2", "samples-ffmpeg/step3"] {
            for entry in std::fs::read_dir(root.join(dir)).unwrap().flatten() {
                let p = entry.path();
                let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
                if ext == "wmv" || ext == "asf" {
                    files.push(p);
                }
            }
        }
        files.sort();
        files
    }

    const PACKET: usize = 64;
    const PREROLL_MS: i64 = 2000;
    const VIDEO: u8 = 1;
    const AUDIO: u8 = 2;

    fn object(id: [u8; 16], body: &[u8]) -> Vec<u8> {
        let mut o = id.to_vec();
        o.extend_from_slice(&(24 + body.len() as u64).to_le_bytes());
        o.extend_from_slice(body);
        o
    }

    fn stream_properties(kind: [u8; 16], number: u8, specific: &[u8]) -> Vec<u8> {
        let mut b = kind.to_vec();
        b.extend_from_slice(&[0; 16 + 8]);
        b.extend_from_slice(&(specific.len() as u32).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&(number as u16).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(specific);
        object(STREAM_PROPERTIES_GUID, &b)
    }

    /// A 10 s file of one-packet objects every 100 ms on both streams, video keyframes every
    /// second, video sent 0.5 s and audio 2.5 s ahead of presentation (as muxers interleave).
    fn interleaved(with_index: bool) -> Vec<u8> {
        // (send ms, stream, object number, presentation ms with the preroll, keyframe)
        let mut objects = Vec::new();
        for n in 0..100i64 {
            let at = PREROLL_MS + n * 100;
            objects.push(((at - 500).max(0), VIDEO, n, at, n % 10 == 0));
            objects.push(((at - 2500).max(0), AUDIO, n, at, true));
        }
        objects.sort_by_key(|o| (o.0, o.1));
        let mut packets = Vec::new();
        let mut keyframe_packets = Vec::new();
        for (index, &(send, stream, number, at, key)) in objects.iter().enumerate() {
            let mut p = vec![0x00, 0x5D];
            p.extend_from_slice(&(send as u32).to_le_bytes());
            p.extend_from_slice(&0u16.to_le_bytes());
            p.push(stream | if key { 0x80 } else { 0 });
            p.push(number as u8);
            p.extend_from_slice(&0u32.to_le_bytes());
            p.push(8);
            let size = PACKET - p.len() - 8;
            p.extend_from_slice(&(size as u32).to_le_bytes());
            p.extend_from_slice(&(at as u32).to_le_bytes());
            p.extend((0..size).map(|k| (k as u8) ^ (number as u8) ^ (stream << 7)));
            if stream == VIDEO && key {
                keyframe_packets.push((at, index as u32));
            }
            packets.extend_from_slice(&p);
        }
        let count = objects.len() as u64;

        let mut file = [0u8; 80];
        file[32..40].copy_from_slice(&count.to_le_bytes());
        file[40..48].copy_from_slice(&((10_000 + PREROLL_MS as u64) * 10_000).to_le_bytes());
        file[56..64].copy_from_slice(&(PREROLL_MS as u64).to_le_bytes());
        file[68..72].copy_from_slice(&(PACKET as u32).to_le_bytes());
        file[72..76].copy_from_slice(&(PACKET as u32).to_le_bytes());
        let mut wave = vec![0u8; 28];
        wave[0..2].copy_from_slice(&0x0161u16.to_le_bytes());
        wave[2..4].copy_from_slice(&2u16.to_le_bytes());
        wave[4..8].copy_from_slice(&44_100u32.to_le_bytes());
        wave[14..16].copy_from_slice(&16u16.to_le_bytes());
        wave[16..18].copy_from_slice(&10u16.to_le_bytes());
        let mut picture = vec![0u8; 11 + 40];
        picture[0..4].copy_from_slice(&64u32.to_le_bytes());
        picture[4..8].copy_from_slice(&48u32.to_le_bytes());
        picture[9..11].copy_from_slice(&40u16.to_le_bytes());
        picture[11..15].copy_from_slice(&40u32.to_le_bytes());
        picture[15..19].copy_from_slice(&64u32.to_le_bytes());
        picture[19..23].copy_from_slice(&48u32.to_le_bytes());
        picture[27..31].copy_from_slice(b"WMV2");

        let mut children = object(FILE_PROPERTIES_GUID, &file);
        children.extend(stream_properties(VIDEO_MEDIA_GUID, VIDEO, &picture));
        children.extend(stream_properties(AUDIO_MEDIA_GUID, AUDIO, &wave));
        let mut out = HEADER_GUID.to_vec();
        out.extend_from_slice(&(30 + children.len() as u64).to_le_bytes());
        out.extend_from_slice(&3u32.to_le_bytes());
        out.extend_from_slice(&[1, 2]);
        out.extend(children);
        out.extend_from_slice(&DATA_GUID);
        out.extend_from_slice(&(50 + packets.len() as u64).to_le_bytes());
        out.extend_from_slice(&[0; 16]);
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&[1, 1]);
        out.extend(packets);
        if with_index {
            let entries: Vec<u32> = (0..13)
                .map(|e| keyframe_packets.iter().rev().find(|k| k.0 <= e * 1000).map_or(0, |k| k.1))
                .collect();
            let mut b = vec![0u8; 16];
            b.extend_from_slice(&10_000_000u64.to_le_bytes());
            b.extend_from_slice(&1u32.to_le_bytes());
            b.extend_from_slice(&(entries.len() as u32).to_le_bytes());
            for e in entries {
                b.extend_from_slice(&e.to_le_bytes());
                b.extend_from_slice(&1u16.to_le_bytes());
            }
            out.extend(object(SIMPLE_INDEX_GUID, &b));
        }
        out
    }

    #[test]
    fn seek_backs_up_to_audio_sent_ahead() {
        for with_index in [false, true] {
            let bytes = interleaved(with_index);
            let source: Source = Arc::new(dovo_base::io::MemorySource(bytes.into()));
            let mut r = AsfReader::open(source).unwrap();
            assert_eq!(r.simple_index.is_some(), with_index);
            let full = read_all(&mut r);
            for t_ms in [50i64, 300, 1000, 2050, 4570, 7000, 9950] {
                let t = t_ms * 1_000_000;
                r.seek(t, Some(VIDEO as i64));
                let after = read_all(&mut r);
                // Audio from the last object at or before the target, video from its keyframe,
                // each an unbroken run to the end.
                let audio_from = (t_ms / 100) as usize;
                let video_from = (t_ms / 1000 * 10) as usize;
                assert_eq!(after[&(AUDIO as i64)], full[&(AUDIO as i64)][audio_from..], "index {with_index} seek {t_ms} ms: audio");
                assert_eq!(after[&(VIDEO as i64)], full[&(VIDEO as i64)][video_from..], "index {with_index} seek {t_ms} ms: video");
                assert!(after[&(VIDEO as i64)][0].keyframe);
            }
        }
    }

    /// A packet as a full read gives it, for comparing what a seek delivers.
    #[derive(Clone, Copy, PartialEq, Debug)]
    struct Seen {
        pts_ns: i64,
        keyframe: bool,
        hash: u64,
    }

    fn seen(p: &Packet) -> Seen {
        use std::hash::{Hash, Hasher};
        let mut h = std::collections::hash_map::DefaultHasher::new();
        p.data.hash(&mut h);
        Seen { pts_ns: p.pts_ns, keyframe: p.keyframe, hash: h.finish() }
    }

    fn read_all(r: &mut AsfReader) -> BTreeMap<i64, Vec<Seen>> {
        let mut out: BTreeMap<i64, Vec<Seen>> = BTreeMap::new();
        while let Some(p) = r.next_packet() {
            out.entry(p.track).or_default().push(seen(&p));
        }
        out
    }

    /// After `seek(T)` every audio stream that has sound at T delivers it from a packet at or
    /// before T, video starts at its last keyframe at or before T, and each stream's packets
    /// are an unbroken run of what a read from the start gives.
    ///
    ///     DOVO_TEST_MEDIA=~/Desktop/vecvel/dovo-test-media cargo test --release -- --ignored asf::tests
    #[test]
    #[ignore]
    fn seek_delivers_audio_and_keyframe_at_target() {
        let mut checked = 0usize;
        for path in media_files() {
            let mut r = open(&path);
            let full = read_all(&mut r);
            let video = r.tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number);
            let audio: Vec<i64> = r.tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| t.number).collect();
            let keys: Vec<i64> = video
                .and_then(|v| full.get(&v))
                .map(|ps| ps.iter().filter(|p| p.keyframe).map(|p| p.pts_ns).collect())
                .unwrap_or_default();
            let mut targets: Vec<i64> = (1..10).map(|k| r.duration_ns * k / 10).collect();
            let step = (keys.len() / 12).max(1);
            for &k in keys.iter().step_by(step) {
                targets.extend([k, k + 300_000_000, k + 1_500_000_000]);
            }
            targets.retain(|&t| t > 0);
            for t in targets {
                r.seek(t, video);
                let mut after: BTreeMap<i64, Vec<Seen>> = BTreeMap::new();
                for _ in 0..6000 {
                    let Some(p) = r.next_packet() else { break };
                    after.entry(p.track).or_default().push(seen(&p));
                }
                let name = path.file_name().unwrap().to_string_lossy();
                for (track, got) in &after {
                    let all = &full[track];
                    let at = all.iter().position(|p| *p == got[0]);
                    let at = at.unwrap_or_else(|| panic!("{name} seek {t}: track {track} starts with a packet a full read never gives"));
                    let run = got.len().min(all.len() - at);
                    assert_eq!(&got[..run], &all[at..at + run], "{name} seek {t}: track {track} is not an unbroken run");
                }
                for &a in &audio {
                    let Some(all) = full.get(&a) else { continue };
                    let covers = all.first().is_some_and(|p| p.pts_ns <= t) && all.last().is_some_and(|p| p.pts_ns > t);
                    if covers {
                        let first = after.get(&a).map(|ps| ps[0].pts_ns);
                        assert!(first.is_some_and(|f| f <= t), "{name} seek {t}: audio {a} starts at {first:?}");
                    }
                }
                if let Some(v) = video
                    && keys.first().is_some_and(|&k| k <= t)
                {
                    let first = after.get(&v).map(|ps| ps[0]);
                    let first = first.unwrap_or_else(|| panic!("{name} seek {t}: no video"));
                    assert!(first.keyframe && first.pts_ns <= t, "{name} seek {t}: video starts at {first:?}");
                }
                checked += 1;
            }
        }
        assert!(checked > 0, "no ASF files under DOVO_TEST_MEDIA");
    }

    /// A data packet cut short by the end of the file keeps its whole payload: the padding the
    /// header declares ends the full packet, which is gone, so none of the bytes present are taken
    /// for it (a WMA Lossless file cut in its last packet lost 4 payload bytes this way).
    #[test]
    fn a_packet_cut_by_the_end_of_the_file_keeps_its_payload() {
        // Error correction (2 bytes), length flags (1-byte padding length), property flags,
        // padding 4, send time, duration; the file ends 20 bytes into a 13406-byte packet, so the
        // payload runs to the end of the bytes present.
        let mut packet = vec![0x82, 0x00, 0x00, 0x08, 0x5D, 0x04, 0x18, 0x26, 0x00, 0x00, 0x8B, 0x00];
        packet.resize(32, 0xAA);
        let info = AsfReader::parse_info(&packet, 13406).unwrap();
        assert_eq!(info.at, 12);
        assert_eq!(info.end, 32);
        // A whole packet still ends before its padding.
        let mut whole = packet.clone();
        whole.resize(13406, 0);
        assert_eq!(AsfReader::parse_info(&whole, 13406).unwrap().end, 13402);
    }
}
