//! Ogg reader (RFC 3533 pages, Opus / FLAC / Vorbis / Theora / VP8 mappings, and chained
//! logical bitstream links).

use std::collections::{BTreeMap, HashMap, VecDeque};

use crate::codec::vorbis::{self, VorbisIdentification};
use crate::io::{self, Cursor, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Codec {
    Opus,
    Flac,
    Vorbis,
    Theora,
    Vp8,
    Other,
}

impl Codec {
    fn is_video(self) -> bool {
        matches!(self, Codec::Theora | Codec::Vp8)
    }
}

struct Stream {
    serial: u32,
    codec: Codec,
    track: Track,
    headers_left: usize,
    headers: Vec<Vec<u8>>,
    partial: Vec<u8>,
    resync: bool,
    rate: f64,
    keyframe_shift: i64,
    frame_ns: i64,
    last_granule: i64,
    media_seen: bool,
    vorbis_blocks: (usize, usize),
    vorbis_mode_long: Vec<bool>,
    vorbis_mode_bits: usize,
    previous_block: usize,
    format: Option<Track>,
}

impl Stream {
    fn new(serial: u32) -> Stream {
        Stream {
            serial,
            codec: Codec::Other,
            track: Track::default(),
            headers_left: 0,
            headers: Vec::new(),
            partial: Vec::new(),
            resync: false,
            rate: 48000.0,
            keyframe_shift: 0,
            frame_ns: 0,
            last_granule: -1,
            media_seen: false,
            vorbis_blocks: (0, 0),
            vorbis_mode_long: Vec::new(),
            vorbis_mode_bits: 0,
            previous_block: 0,
            format: None,
        }
    }

    fn ns(&self, granule: i64) -> i64 {
        match self.codec {
            Codec::Theora => {
                let shift = self.keyframe_shift.clamp(0, 62);
                let frame = (granule >> shift) + (granule & ((1i64 << shift) - 1));
                io::mul(frame, self.frame_ns)
            }
            Codec::Vp8 => io::mul(((granule >> 32) - 1).max(0), self.frame_ns),
            _ => {
                if self.rate > 0.0 {
                    io::ns(granule as f64 / self.rate * 1_000_000_000.0)
                } else {
                    0
                }
            }
        }
    }

    fn length(&mut self, p: &[u8]) -> Option<i64> {
        let &first = p.first()?;
        match self.codec {
            Codec::Opus => opus_samples(p),
            Codec::Flac => flac_block_size(p),
            Codec::Theora => ((first & 0x80) == 0).then_some(1),
            Codec::Vp8 => Some(1),
            Codec::Vorbis => self.vorbis_length(p),
            Codec::Other => None,
        }
    }

    fn vorbis_length(&mut self, p: &[u8]) -> Option<i64> {
        if self.vorbis_mode_long.is_empty() {
            return None;
        }
        let &first = p.first()?;
        if (first & 1) != 0 {
            return None;
        }
        let mut mode = (first >> 1) as usize;
        if self.vorbis_mode_bits > 7 && p.len() > 1 {
            mode |= (p[1] as usize) << 7;
        }
        mode &= (1usize << self.vorbis_mode_bits) - 1;
        let &is_long = self.vorbis_mode_long.get(mode)?;
        let block = if is_long { self.vorbis_blocks.1 } else { self.vorbis_blocks.0 };
        let out = if self.previous_block == 0 { 0 } else { (self.previous_block / 4 + block / 4) as i64 };
        self.previous_block = block;
        Some(out)
    }

    fn read_vorbis_modes(&mut self) {
        if self.headers.len() != 3 {
            return;
        }
        let Some(id) = VorbisIdentification::parse(&self.headers[0]) else { return };
        let Some(modes) = vorbis::setup_mode_longs(&self.headers[2], &id) else { return };
        if modes.is_empty() {
            return;
        }
        self.vorbis_blocks = (id.blocksize0, id.blocksize1);
        self.vorbis_mode_bits = vorbis::ilog(modes.len() as i64 - 1) as usize;
        self.vorbis_mode_long = modes;
    }
}

struct Page {
    offset: i64,
    flags: u8,
    granule: i64,
    serial: u32,
    lacing: Vec<u8>,
    body_size: usize,
}

impl Page {
    fn end(&self) -> i64 {
        self.offset + 27 + self.lacing.len() as i64 + self.body_size as i64
    }
}

#[derive(Clone, Copy)]
struct Link {
    start: i64,
    end: i64,
    start_ns: i64,
    duration_ns: i64,
}

const WALK_LIMIT_FILE: i64 = 1 << 30;
const WALK_LIMIT_LINK: i64 = 64 << 20;

const CRC_TABLE: [u32; 256] = {
    let mut table = [0u32; 256];
    let mut i = 0usize;
    while i < 256 {
        let mut r = (i as u32) << 24;
        let mut bit = 0;
        while bit < 8 {
            r = if (r & 0x8000_0000) != 0 { (r << 1) ^ 0x04C1_1DB7 } else { r << 1 };
            bit += 1;
        }
        table[i] = r;
        i += 1;
    }
    table
};

pub struct OggReader {
    tracks: Vec<Track>,
    duration_ns: i64,
    cursor: Cursor,
    streams: BTreeMap<u32, Stream>,
    media_start: i64,
    pending: VecDeque<Packet>,
    search_page: bool,
    links: Vec<Link>,
    current_link: i64,
    link_offset_ns: i64,
    link_end: i64,
    last_end_ns: i64,
    kind_numbers: HashMap<TrackKind, Vec<i64>>,
    active_tracks: HashMap<i64, Track>,
}

impl OggReader {
    pub fn open(source: Source) -> Option<OggReader> {
        let is_local = source.is_local_file();
        let mut cursor = Cursor::new(source);
        if cursor.peek(4)?.as_slice() != b"OggS" {
            return None;
        }
        let size = cursor.size();
        let mut r = OggReader {
            tracks: Vec::new(),
            duration_ns: 0,
            cursor,
            streams: BTreeMap::new(),
            media_start: 0,
            pending: VecDeque::new(),
            search_page: false,
            links: Vec::new(),
            current_link: 0,
            link_offset_ns: 0,
            link_end: size,
            last_end_ns: 0,
            kind_numbers: HashMap::new(),
            active_tracks: HashMap::new(),
        };
        r.read_headers();
        r.tracks = r.streams.values().filter(|s| s.codec != Codec::Other).map(|s| s.track.clone()).collect();
        if r.tracks.is_empty() {
            return None;
        }
        for t in &r.tracks {
            r.kind_numbers.entry(t.kind).or_default().push(t.number);
            r.active_tracks.insert(t.number, t.clone());
        }
        let limit = if is_local { WALK_LIMIT_FILE } else { WALK_LIMIT_LINK };
        if r.is_chained() && r.cursor.size() <= limit {
            r.walk_links();
        }
        if r.links.len() > 1 {
            let last = *r.links.last().unwrap();
            r.duration_ns = io::add(last.start_ns, last.duration_ns);
            r.link_end = r.links[0].end;
        } else {
            r.links.clear();
            r.read_duration();
        }
        r.seek_to_start();
        Some(r)
    }

    // MARK: - Pages

    fn read_page(&mut self) -> Option<Page> {
        let offset = self.cursor.position();
        let h = self.cursor.read(27)?;
        if !h.starts_with(b"OggS") || h[4] != 0 {
            return None;
        }
        let count = h[26] as usize;
        let lacing = self.cursor.read(count)?;
        let granule = io::u64_le(&h, 6) as i64;
        let body_size: usize = lacing.iter().map(|&x| x as usize).sum();
        Some(Page { offset, flags: h[5], granule, serial: io::u32_le(&h, 14), lacing, body_size })
    }

    fn intact(&self, page: &Page) -> bool {
        let length = 27 + page.lacing.len() + page.body_size;
        let Some(data) = self.cursor.source.read(page.offset, length) else { return false };
        if data.len() != length {
            return false;
        }
        let stored = io::u32_le(&data, 22);
        let mut crc = 0u32;
        for (i, &b) in data.iter().enumerate() {
            let byte = if (22..26).contains(&i) { 0 } else { b };
            crc = (crc << 8) ^ CRC_TABLE[((crc >> 24) as u8 ^ byte) as usize];
        }
        crc == stored
    }

    fn find_page(&mut self, limit: i64) -> Option<Page> {
        let cap = limit.min(self.cursor.size());
        while self.cursor.position() < cap {
            let start = self.cursor.position();
            let count = 65536i64.min(self.cursor.size() - start) as usize;
            let window = self.cursor.peek(count)?;
            if window.len() < 27 {
                return None;
            }
            let Some(found) = window.windows(4).position(|w| w == b"OggS") else {
                self.cursor.seek(start + window.len() as i64 - 3);
                continue;
            };
            self.cursor.seek(start + found as i64);
            if let Some(page) = self.read_page() {
                return Some(page);
            }
            self.cursor.seek(start + found as i64 + 1);
        }
        None
    }

    fn packets(&mut self, page: &Page, serial: u32) -> Vec<Vec<u8>> {
        let Some(body) = self.cursor.read(page.body_size) else { return Vec::new() };
        let Some(s) = self.streams.get_mut(&serial) else { return Vec::new() };
        let mut out = Vec::new();
        let mut at = 0usize;
        let mut size = 0usize;
        let mut drop_first = (page.flags & 1) != 0 && s.resync;
        s.resync = false;
        if (page.flags & 1) == 0 || drop_first {
            s.partial.clear();
        }
        for &lace in &page.lacing {
            size += lace as usize;
            if lace < 255 {
                if !drop_first {
                    s.partial.extend_from_slice(&body[at..at + size]);
                    out.push(std::mem::take(&mut s.partial));
                }
                drop_first = false;
                at += size;
                size = 0;
            }
        }
        if size > 0 && !drop_first {
            s.partial.extend_from_slice(&body[at..at + size]);
        }
        out
    }

    // MARK: - Headers

    fn read_headers(&mut self) {
        let mut pages = 0usize;
        while pages < 500 {
            let Some(page) = self.read_page() else { break };
            pages += 1;
            if (page.flags & 2) == 0 && !self.streams.is_empty() && self.streams.values().all(|s| s.headers_left == 0) {
                self.media_start = page.offset;
                break;
            }
            if (page.flags & 2) != 0 && !self.streams.contains_key(&page.serial) {
                self.streams.insert(page.serial, Stream::new(page.serial));
            }
            if !self.streams.contains_key(&page.serial) {
                self.cursor.skip(page.body_size as i64);
                continue;
            }
            let pkts = self.packets(&page, page.serial);
            for p in pkts {
                let need_identify = self.streams.get(&page.serial).is_some_and(|s| s.headers.is_empty());
                if need_identify {
                    let has_audio = self
                        .streams
                        .values()
                        .any(|other| other.serial != page.serial && other.track.kind == TrackKind::Audio);
                    let s = self.streams.get_mut(&page.serial).unwrap();
                    Self::identify(s, &p, has_audio);
                } else {
                    let s = self.streams.get_mut(&page.serial).unwrap();
                    if s.headers_left > 0 {
                        s.headers.push(p);
                    }
                }
                let s = self.streams.get_mut(&page.serial).unwrap();
                if s.headers_left > 0 {
                    s.headers_left -= 1;
                }
            }
            if (page.flags & 2) == 0 && self.streams.values().all(|s| s.headers_left == 0) {
                self.media_start = page.end();
                break;
            }
        }
        for s in self.streams.values_mut() {
            if s.codec == Codec::Vorbis || s.codec == Codec::Theora {
                s.track.codec_private = Self::xiph_laced(&s.headers);
                if s.codec == Codec::Vorbis {
                    s.read_vorbis_modes();
                }
            }
        }
    }

    fn identify(s: &mut Stream, p: &[u8], other_audio_exists: bool) {
        let b = &p[..p.len().min(64)];
        s.headers = vec![p.to_vec()];
        let mut t = Track { number: s.serial as i64, ..Default::default() };
        if b.starts_with(b"OpusHead") && b.len() >= 19 {
            s.codec = Codec::Opus;
            s.headers_left = 2;
            t.kind = TrackKind::Audio;
            t.codec_id = "A_OPUS".to_string();
            t.codec_private = Some(p.to_vec());
            t.channels = b[9] as i64;
            t.sample_rate = 48000.0;
            t.codec_delay_ns = io::u16_le(b, 10) as i64 * 1_000_000_000 / 48000;
        } else if b.len() >= 51 && b[0] == 0x7F && &b[1..5] == b"FLAC" && &b[9..13] == b"fLaC" {
            s.codec = Codec::Flac;
            s.headers_left = 1 + io::u16_be(b, 7) as usize;
            t.kind = TrackKind::Audio;
            t.codec_id = "A_FLAC".to_string();
            t.codec_private = Some(p[9..51].to_vec());
            let info = &b[17..51];
            s.rate = ((info[10] as i64) << 12 | (info[11] as i64) << 4 | (info[12] as i64) >> 4) as f64;
            t.sample_rate = s.rate;
            t.channels = (((info[12] >> 1) & 7) + 1) as i64;
            t.bit_depth = Some((((info[12] & 1) << 4 | (info[13] >> 4)) + 1) as i64);
        } else if b.len() >= 30 && b[0] == 1 && &b[1..7] == b"vorbis" {
            s.codec = Codec::Vorbis;
            s.headers_left = 3;
            t.kind = TrackKind::Audio;
            t.codec_id = "A_VORBIS".to_string();
            t.channels = b[11] as i64;
            s.rate = io::u32_le(b, 12) as f64;
            t.sample_rate = s.rate;
        } else if b.len() >= 42 && b[0] == 0x80 && &b[1..7] == b"theora" {
            s.codec = Codec::Theora;
            s.headers_left = 3;
            t.kind = TrackKind::Video;
            t.codec_id = "V_THEORA".to_string();
            t.width = ((b[14] as i64) << 16) | ((b[15] as i64) << 8) | b[16] as i64;
            t.height = ((b[17] as i64) << 16) | ((b[18] as i64) << 8) | b[19] as i64;
            let num = io::u32_be(b, 22);
            let den = io::u32_be(b, 26);
            if num > 0 && den > 0 {
                s.frame_ns = io::ns(den as f64 / num as f64 * 1_000_000_000.0);
                t.default_duration_ns = Some(s.frame_ns);
            }
            s.keyframe_shift = (((b[40] & 3) << 3) | (b[41] >> 5)) as i64;
        } else if b.len() >= 26 && b[0] == 0x4F && &b[1..5] == b"VP80" && b[5] == 1 {
            s.codec = Codec::Vp8;
            s.headers_left = 1;
            t.kind = TrackKind::Video;
            t.codec_id = "V_VP8".to_string();
            t.width = io::u16_be(b, 8) as i64;
            t.height = io::u16_be(b, 10) as i64;
            let num = io::u32_be(b, 18);
            let den = io::u32_be(b, 22);
            if num > 0 && den > 0 {
                s.frame_ns = io::ns(den as f64 / num as f64 * 1_000_000_000.0);
                t.default_duration_ns = Some(s.frame_ns);
            }
        } else {
            s.codec = Codec::Other;
            s.headers_left = 0;
        }
        if t.kind == TrackKind::Audio && other_audio_exists {
            t.is_default = false;
        }
        s.track = t;
    }

    fn xiph_laced(headers: &[Vec<u8>]) -> Option<Vec<u8>> {
        if headers.len() != 3 {
            return None;
        }
        let mut out = vec![2u8];
        for h in &headers[..2] {
            let mut n = h.len();
            while n >= 255 {
                out.push(255);
                n -= 255;
            }
            out.push(n as u8);
        }
        for h in headers {
            out.extend_from_slice(h);
        }
        Some(out)
    }

    // MARK: - Reading

    fn seek_to_start(&mut self) {
        if self.current_link != 0 {
            self.enter_link(0);
        }
        self.reset_reading();
        self.cursor.seek(self.media_start);
    }

    fn reset_reading(&mut self) {
        self.pending.clear();
        for s in self.streams.values_mut() {
            s.partial.clear();
            s.resync = false;
            s.last_granule = -1;
            s.media_seen = false;
            s.previous_block = 0;
        }
        self.search_page = false;
        self.last_end_ns = self.link_offset_ns;
    }

    fn time_packets(&mut self, list: Vec<Vec<u8>>, page: &Page, serial: u32) {
        let Some(s) = self.streams.get_mut(&serial) else { return };
        let codec = s.codec;
        let media: Vec<Vec<u8>> = list
            .into_iter()
            .filter(|p| {
                let Some(&first) = p.first() else { return false };
                match codec {
                    Codec::Vorbis => (first & 1) == 0,
                    Codec::Theora => (first & 0x80) == 0,
                    Codec::Vp8 => !(first == 0x4F && p.starts_with(b"OVP80")),
                    Codec::Opus => !p.starts_with(b"Opus"),
                    Codec::Flac => first == 0xFF,
                    Codec::Other => false,
                }
            })
            .collect();
        if media.is_empty() {
            return;
        }
        let lengths: Vec<Option<i64>> = media.iter().map(|p| s.length(p)).collect();
        let mut times: Vec<Option<i64>> = vec![None; media.len()];
        let mut padding: Vec<i64> = vec![0; media.len()];
        let known = lengths.iter().all(|l| l.is_some());
        if page.granule >= 0 && known && (page.flags & 4) != 0 && !codec.is_video() {
            let total: i64 = lengths.iter().map(|l| l.unwrap_or(0)).sum();
            let mut start = if s.media_seen && s.last_granule >= 0 { s.last_granule } else { (page.granule - total).max(0) };
            for (i, &len) in lengths.iter().enumerate() {
                times[i] = Some(s.ns(start));
                start += len.unwrap_or(0);
            }
            let mut excess = start - page.granule;
            for i in (0..media.len()).rev() {
                if excess <= 0 {
                    break;
                }
                let cut = excess.min(lengths[i].unwrap_or(0));
                padding[i] = cut;
                excess -= cut;
            }
        } else if page.granule >= 0 && known {
            let mut end = page.granule;
            for i in (0..media.len()).rev() {
                end -= lengths[i].unwrap_or(0);
                times[i] = Some(if codec.is_video() {
                    io::add(s.ns(page.granule), -io::mul((media.len() - 1 - i) as i64, s.frame_ns))
                } else {
                    s.ns(end)
                });
            }
        } else if page.granule < 0 && known && s.last_granule >= 0 && !codec.is_video() {
            let mut start = s.last_granule;
            for (i, &len) in lengths.iter().enumerate() {
                times[i] = Some(s.ns(start));
                start = io::add(start, len.unwrap_or(0));
            }
            s.last_granule = start;
        } else if page.granule >= 0 && s.last_granule >= 0 {
            let start = s.ns(s.last_granule);
            let stop = s.ns(page.granule);
            let span = stop as f64 - start as f64;
            for (i, slot) in times.iter_mut().enumerate() {
                *slot = Some(io::add(start, io::ns(span * i as f64 / media.len() as f64)));
            }
        }
        if page.granule >= 0 {
            s.last_granule = page.granule;
        }
        s.media_seen = true;
        let rate = s.rate;
        let frame_ns = s.frame_ns;
        let track_number = s.track.number;
        for (i, p) in media.into_iter().enumerate() {
            let Some(pts) = times[i] else { continue };
            let duration = lengths[i].map(|l| if codec.is_video() { frame_ns } else { io::ns(l as f64 / rate * 1_000_000_000.0) });
            let keyframe = match codec {
                Codec::Theora => (p.first().copied().unwrap_or(0) & 0x40) == 0,
                Codec::Vp8 => (p.first().copied().unwrap_or(1) & 1) == 0,
                _ => true,
            };
            let at = io::add(self.link_offset_ns, pts.max(0));
            self.last_end_ns = self.last_end_ns.max(io::add(at, duration.unwrap_or(0)));
            let mut packet = Packet {
                track: track_number,
                pts_ns: at,
                duration_ns: duration,
                keyframe,
                data: p,
                format: s.format.take().map(Box::new),
                ..Default::default()
            };
            if padding[i] > 0 {
                packet.discard_padding_ns = io::ns(padding[i] as f64 / rate * 1_000_000_000.0);
            }
            if self.link_offset_ns > 0 && !codec.is_video() {
                packet.trim_before_ns = Some(self.link_offset_ns);
            }
            self.pending.push_back(packet);
        }
    }

    // MARK: - Chains

    fn is_chained(&mut self) -> bool {
        let size = self.cursor.size();
        self.cursor.seek((size - 65536).max(0));
        let mut last = None;
        while let Some(page) = self.find_page(size) {
            last = Some(page.serial);
            self.cursor.skip(page.body_size as i64);
        }
        last.is_some_and(|serial| !self.streams.contains_key(&serial))
    }

    fn walk_links(&mut self) {
        let mut list: Vec<Link> = Vec::new();
        let mut start = 0i64;
        let mut identified: BTreeMap<u32, Stream> = BTreeMap::new();
        let mut last: HashMap<u32, i64> = HashMap::new();
        let mut previous_bos = false;
        let size = self.cursor.size();
        let close = |list: &mut Vec<Link>, identified: &BTreeMap<u32, Stream>, last: &HashMap<u32, i64>, start: i64, end: i64| {
            let main = identified
                .values()
                .filter(|s| s.codec != Codec::Other)
                .min_by_key(|s| (if s.track.kind == TrackKind::Video { 0 } else { 1 }, s.serial));
            let mut length = 0i64;
            if let Some(main) = main {
                if let Some(&g) = last.get(&main.serial) {
                    let delay = if main.codec == Codec::Opus { main.track.codec_delay_ns } else { 0 };
                    length = io::add(main.ns(g), -delay).max(0);
                }
            }
            let start_ns = list.last().map_or(0, |l| io::add(l.start_ns, l.duration_ns));
            list.push(Link { start, end, start_ns, duration_ns: length });
        };
        self.cursor.seek(0);
        while list.len() < 4096 {
            let page = self.read_page().or_else(|| self.find_page(size));
            let Some(page) = page else { break };
            let bos = (page.flags & 2) != 0;
            if bos && !previous_bos && page.offset > start {
                close(&mut list, &identified, &last, start, page.offset);
                start = page.offset;
                identified.clear();
                last.clear();
            }
            if bos {
                if let Some(body) = self.cursor.read(page.body_size) {
                    let has_audio = identified.values().any(|other| other.track.kind == TrackKind::Audio);
                    let mut s = Stream::new(page.serial);
                    Self::identify(&mut s, &body, has_audio);
                    identified.insert(page.serial, s);
                }
            } else {
                self.cursor.skip(page.body_size as i64);
            }
            if page.granule >= 0 {
                last.insert(page.serial, page.granule);
            }
            previous_bos = bos;
        }
        close(&mut list, &identified, &last, start, size);
        self.links = list;
    }

    fn enter_link(&mut self, offset: i64) {
        if let Some(index) = self.links.iter().position(|l| l.start == offset) {
            self.current_link = index as i64;
            self.link_offset_ns = self.links[index].start_ns;
            self.link_end = self.links[index].end;
        } else if offset == 0 {
            self.current_link = 0;
            self.link_offset_ns = 0;
            self.link_end = self.cursor.size();
        } else {
            self.current_link = -1;
            self.link_offset_ns = self.last_end_ns;
            self.link_end = self.cursor.size();
        }
        self.streams.clear();
        self.cursor.seek(offset);
        self.read_headers();
        let mut free: HashMap<TrackKind, VecDeque<i64>> =
            self.kind_numbers.iter().map(|(&k, v)| (k, v.iter().copied().collect())).collect();
        for s in self.streams.values_mut() {
            if s.codec == Codec::Other {
                continue;
            }
            let Some(number) = free.get_mut(&s.track.kind).and_then(|q| q.pop_front()) else {
                s.codec = Codec::Other;
                continue;
            };
            let was_default = self.active_tracks.get(&number).map_or(s.track.is_default, |t| t.is_default);
            s.track.number = number;
            s.track.is_default = was_default;
            if let Some(active) = self.active_tracks.get(&number) {
                if Self::differs(active, &s.track) {
                    s.format = Some(s.track.clone());
                    self.active_tracks.insert(number, s.track.clone());
                }
            }
        }
    }

    fn differs(a: &Track, b: &Track) -> bool {
        a.codec_id != b.codec_id
            || a.codec_private != b.codec_private
            || a.sample_rate != b.sample_rate
            || a.channels != b.channels
            || a.width != b.width
            || a.height != b.height
    }

    // MARK: - Seeking and length

    fn main_serial(&self) -> Option<u32> {
        self.streams
            .values()
            .filter(|s| s.codec != Codec::Other)
            .min_by_key(|s| (if s.track.kind == TrackKind::Video { 0 } else { 1 }, s.serial))
            .map(|s| s.serial)
    }

    fn read_duration(&mut self) {
        let Some(main_serial) = self.main_serial() else { return };
        let size = self.cursor.size();
        let mut from = self.media_start.max(size - 65536);
        let floor = self.media_start.max(size - 16 * 1024 * 1024);
        while from >= floor {
            self.cursor.seek(from);
            let mut last: Option<i64> = None;
            while let Some(page) = self.find_page(size) {
                if page.serial == main_serial && page.granule >= 0 {
                    last = Some(page.granule);
                }
                self.cursor.skip(page.body_size as i64);
            }
            if let Some(last) = last {
                self.duration_ns = self.streams[&main_serial].ns(last).max(0);
                return;
            }
            if from == floor {
                return;
            }
            from = floor.max(from - 1_048_576);
        }
    }

    fn granule_after(&mut self, offset: i64, serial: u32) -> Option<(i64, i64)> {
        self.cursor.seek(offset);
        let limit = (offset + 4 * 1024 * 1024).min(self.link_end);
        while let Some(page) = self.find_page(limit) {
            self.cursor.skip(page.body_size as i64);
            if page.serial == serial && page.granule >= 0 {
                return Some((page.granule, page.offset));
            }
        }
        None
    }

    fn bisect(&mut self, target: i64, serial: u32) -> i64 {
        let mut lo = self.media_start;
        let mut hi = self.link_end;
        let mut best = self.media_start;
        let mut steps = 0;
        while hi - lo > 8192 && steps < 48 {
            steps += 1;
            let mid = lo + (hi - lo) / 2;
            let Some((granule, offset)) = self.granule_after(mid, serial) else {
                hi = mid;
                continue;
            };
            if offset >= hi {
                hi = mid;
                continue;
            }
            if self.streams[&serial].ns(granule) < target {
                lo = mid;
                best = offset;
            } else {
                hi = mid;
            }
        }
        best
    }
}

impl Reader for OggReader {
    fn container(&self) -> Container {
        Container::Ogg
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        if !self.links.is_empty() && ns > 0 {
            let index = self.links.iter().rposition(|l| l.start_ns <= ns).unwrap_or(0);
            if index as i64 != self.current_link {
                let start = self.links[index].start;
                self.enter_link(start);
            }
        } else if self.current_link != 0 {
            self.enter_link(0);
        }
        let Some(main_serial) = (if ns > 0 { self.main_serial() } else { None }) else {
            self.seek_to_start();
            return;
        };
        let (main_codec, keyframe_shift, frame_ns) = {
            let m = &self.streams[&main_serial];
            (m.codec, m.keyframe_shift, m.frame_ns)
        };
        let mut target = io::add(ns, -self.link_offset_ns);
        if main_codec == Codec::Opus {
            target -= 80_000_000;
        }
        let mut offset = self.bisect(target, main_serial);
        if main_codec == Codec::Theora && keyframe_shift > 0 {
            if let Some((granule, _)) = self.granule_after(offset, main_serial) {
                let keyframe = granule >> keyframe_shift.clamp(0, 62);
                offset = self.bisect(io::mul(keyframe, frame_ns), main_serial);
            }
        }
        self.reset_reading();
        self.cursor.seek(offset);
        self.search_page = true;
        for s in self.streams.values_mut() {
            s.resync = true;
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending.is_empty() {
            let before = self.cursor.position();
            let size = self.cursor.size();
            let mut page = if self.search_page { self.find_page(size) } else { self.read_page() };
            if page.is_none() && !self.search_page {
                self.cursor.seek(before + 1);
                page = self.find_page(size);
                if page.is_some() {
                    for s in self.streams.values_mut() {
                        s.resync = true;
                    }
                }
            }
            let page = page?;
            self.search_page = false;
            if (page.flags & 2) != 0 && !self.streams.contains_key(&page.serial) {
                self.enter_link(page.offset);
                let next_pos = if self.streams.contains_key(&page.serial) && self.media_start > page.offset {
                    self.media_start
                } else {
                    page.end()
                };
                self.cursor.seek(next_pos);
                continue;
            }
            let valid = self.streams.get(&page.serial).is_some_and(|s| s.codec != Codec::Other);
            if !valid {
                self.cursor.skip(page.body_size as i64);
                continue;
            }
            if !self.intact(&page) {
                self.cursor.skip(page.body_size as i64);
                if let Some(s) = self.streams.get_mut(&page.serial) {
                    s.partial.clear();
                    s.resync = true;
                }
                continue;
            }
            let pkts = self.packets(&page, page.serial);
            self.time_packets(pkts, &page, page.serial);
        }
        self.pending.pop_front()
    }
}

/// Samples (48 kHz) in an Opus packet from its TOC byte (RFC 6716 §3.1).
pub fn opus_samples(p: &[u8]) -> Option<i64> {
    let &toc = p.first()?;
    let config = (toc >> 3) as usize;
    let frame = match config {
        0..12 => [480, 960, 1920, 2880][config & 3],
        12..16 => [480, 960][config & 1],
        _ => [120, 240, 480, 960][config & 3],
    };
    let frames = match toc & 3 {
        0 => 1,
        1 | 2 => 2,
        _ => {
            if p.len() <= 1 {
                return None;
            }
            (p[1] & 0x3F) as i64
        }
    };
    Some(frame * frames)
}

/// Block size of a FLAC frame from its header.
pub fn flac_block_size(p: &[u8]) -> Option<i64> {
    let b = &p[..p.len().min(16)];
    if b.len() < 6 || b[0] != 0xFF || (b[1] & 0xFE) != 0xF8 {
        return None;
    }
    let code = b[2] >> 4;
    match code {
        1 => Some(192),
        2..=5 => Some(576i64 << (code - 2)),
        8..=15 => Some(256i64 << (code - 8)),
        6 | 7 => {
            let mut ones = 0usize;
            while ones < 8 && (b[4] & (0x80 >> ones)) != 0 {
                ones += 1;
            }
            let at = 4 + ones.max(1);
            let need = if code == 6 { 1 } else { 2 };
            if at + need > b.len() {
                return None;
            }
            Some(if code == 6 { b[at] as i64 + 1 } else { io::u16_be(b, at) as i64 + 1 })
        }
        _ => None,
    }
}
