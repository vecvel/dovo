//! RealMedia reader (.rm, .rmvb and stand-alone .ra).

use std::collections::{BTreeMap, HashMap, VecDeque};

use dovo_base::io::{self, Cursor, Source};
use crate::codec::real_audio::{RealAudioDeinterleaver, RealAudioHeader, RealVideoHeader};
use crate::types::{Container, Packet, Reader, Track, TrackKind};

struct Stream {
    track: Track,
    audio: Option<RealAudioHeader>,
    frame: Vec<u8>,
    frame_size: usize,
    slices: Vec<usize>,
    max_slices: usize,
    picture_number: i64,
    frame_time_ms: i64,
    frame_key: bool,
    interleave: Option<RealAudioDeinterleaver>,
}

impl Stream {
    fn new(track: Track, audio: Option<RealAudioHeader>) -> Stream {
        let interleave = audio.clone().and_then(RealAudioDeinterleaver::new);
        Stream {
            track,
            audio,
            frame: Vec::new(),
            frame_size: 0,
            slices: Vec::new(),
            max_slices: 0,
            picture_number: -1,
            frame_time_ms: 0,
            frame_key: false,
            interleave,
        }
    }

    fn reset(&mut self) {
        self.frame.clear();
        self.slices.clear();
        self.frame_size = 0;
        self.picture_number = -1;
        if let Some(i) = &mut self.interleave {
            i.reset();
        }
    }
}

struct PacketHeader {
    offset: i64,
    length: usize,
    header_length: usize,
    stream: i64,
    time_ms: i64,
    keyframe: bool,
}

pub struct RealMediaReader {
    tracks: Vec<Track>,
    duration_ns: i64,
    cursor: Cursor,
    data_start: i64,
    data_end: i64,
    standalone: Option<RealAudioHeader>,
    streams: HashMap<i64, Stream>,
    pending: VecDeque<Packet>,
    index_offset: i64,
    keyframes: BTreeMap<i64, Vec<(i64, i64)>>,
    keyframes_scanned: bool,
}

impl RealMediaReader {
    pub fn open(source: Source) -> Option<RealMediaReader> {
        let mut cursor = Cursor::new(source);
        let peek_len = cursor.size().min(4096) as usize;
        let head = cursor.peek(peek_len)?;
        if head.len() < 8 {
            return None;
        }
        let mut r = RealMediaReader {
            tracks: Vec::new(),
            duration_ns: 0,
            cursor,
            data_start: 0,
            data_end: 0,
            standalone: None,
            streams: HashMap::new(),
            pending: VecDeque::new(),
            index_offset: 0,
            keyframes: BTreeMap::new(),
            keyframes_scanned: false,
        };
        let magic = io::be(&head, 0, 4);
        if magic == 0x2E72_61FD {
            if !r.open_standalone(&head) {
                return None;
            }
        } else if (magic == 0x2E52_4D46 || magic == 0x2E52_4D50) && r.read_headers() {
        } else {
            return None;
        }
        (!r.tracks.is_empty()).then_some(r)
    }

    fn open_standalone(&mut self, head: &[u8]) -> bool {
        let Some(mut header) = RealAudioHeader::parse(head, true) else { return false };
        if header.version == 3 {
            header.interleaver = "Int0".to_string();
        }
        let mut t = Track {
            number: 0,
            kind: TrackKind::Audio,
            codec_id: header.codec_id(),
            codec_private: Some(head[..header.length].to_vec()),
            sample_rate: header.sample_rate as f64,
            channels: header.channels,
            bit_depth: Some(header.sample_bits),
            ..Default::default()
        };
        let _ = &mut t;
        self.data_start = header.length as i64;
        self.data_end = self.cursor.size();
        self.cursor.seek(self.data_start);
        let frame_bytes = header.codec_frame_size() as i64;
        let frame_ns = header.frame_duration_ns();
        if frame_bytes > 0 && frame_ns > 0 {
            self.duration_ns = (self.data_end - self.data_start) / frame_bytes * frame_ns;
        }
        self.tracks.push(t.clone());
        self.streams.insert(0, Stream::new(t, Some(header.clone())));
        self.standalone = Some(header);
        true
    }

    fn read_headers(&mut self) -> bool {
        let Some(file_header) = self.cursor.read(8) else { return false };
        let header_size = io::be(&file_header, 4, 4) as i64;
        self.cursor.seek(header_size.max(8));
        let mut duration_ms = 0i64;
        let mut data_offset = 0i64;
        let mut chunks = 0;
        while chunks < 4096 {
            let Some(h) = self.cursor.read(10) else { break };
            chunks += 1;
            let tag = io::be(&h, 0, 4);
            let size = io::be(&h, 4, 4) as i64;
            let version = io::be(&h, 8, 2);
            let start = self.cursor.position() - 10;
            if tag == 0x4441_5441 {
                data_offset = start;
                break;
            }
            if size < 10 || start + size > self.cursor.size() {
                return false;
            }
            let body = self.cursor.read((size - 10) as usize).unwrap_or_default();
            match tag {
                0x5052_4F50 => {
                    if body.len() >= 40 {
                        duration_ms = io::be(&body, 20, 4) as i64;
                        self.index_offset = if version == 2 && body.len() >= 44 {
                            ((io::be(&body, 28, 4) as i64) << 32) | io::be(&body, 32, 4) as i64
                        } else {
                            io::be(&body, 28, 4) as i64
                        };
                    }
                }
                0x4D44_5052 => self.read_stream_properties(&body),
                _ => {}
            }
            self.cursor.seek(start + size);
        }
        if data_offset <= 0 {
            return false;
        }
        self.cursor.seek(data_offset);
        let Some(data_header) = self.cursor.read(18) else { return false };
        let data_size = io::be(&data_header, 4, 4) as i64;
        let data_version = io::be(&data_header, 8, 2);
        self.data_start = data_offset + if data_version == 2 { 30 } else { 18 };
        self.data_end = if data_size >= 18 { self.cursor.size().min(data_offset + data_size) } else { self.cursor.size() };
        if self.data_end <= self.data_start {
            self.data_end = self.cursor.size();
        }
        self.duration_ns = duration_ms * 1_000_000;
        if self.index_offset > 0 && self.index_offset < self.cursor.size() {
            self.read_index();
        }
        self.cursor.seek(self.data_start);
        true
    }

    fn read_stream_properties(&mut self, d: &[u8]) {
        if d.len() < 32 {
            return;
        }
        let id = io::be(d, 0, 2) as i64;
        let mut i = 30usize;
        let mut string8 = || -> Option<String> {
            if i >= d.len() {
                return None;
            }
            let n = d[i] as usize;
            if i + 1 + n > d.len() {
                return None;
            }
            let s = crate::codec::real_audio::decode_text(&d[i + 1..i + 1 + n]);
            i += 1 + n;
            Some(s)
        };
        let _ = string8();
        let mime = string8().unwrap_or_default();
        if i + 4 > d.len() {
            return;
        }
        let size = io::be(d, i, 4) as usize;
        i += 4;
        if i + size > d.len() {
            return;
        }
        let type_data = &d[i..i + size];
        if mime == "logical-fileinfo" {
            return;
        }
        if type_data.len() >= 4 && io::be(type_data, 0, 4) == 0x4D4C_5449 {
            let mut j = 4usize;
            if j + 2 > type_data.len() {
                return;
            }
            let rules = io::be(type_data, j, 2) as usize;
            j += 2 + 2 * rules;
            if j + 2 > type_data.len() {
                return;
            }
            let count = io::be(type_data, j, 2) as usize;
            j += 2;
            for k in 0..count {
                if j + 4 > type_data.len() {
                    return;
                }
                let n = io::be(type_data, j, 4) as usize;
                j += 4;
                if j + n > type_data.len() {
                    return;
                }
                self.add_stream(id + ((k as i64) << 16), &type_data[j..j + n], k == 0);
                j += n;
            }
            return;
        }
        self.add_stream(id, type_data, true);
    }

    fn add_stream(&mut self, id: i64, type_data: &[u8], is_default: bool) {
        let mut t = Track { number: id, is_default, ..Default::default() };
        let mut audio = None;
        if let Some(video) = RealVideoHeader::parse(type_data) {
            t.kind = TrackKind::Video;
            t.codec_id = video.codec_id();
            t.codec_private = Some(type_data.to_vec());
            t.width = video.width;
            t.height = video.height;
            if video.fps > 0 {
                t.default_duration_ns = Some(65536 * 1_000_000_000 / video.fps);
            }
        } else if let Some(header) = RealAudioHeader::parse(type_data, false) {
            t.kind = TrackKind::Audio;
            t.codec_id = header.codec_id();
            t.sample_rate = header.sample_rate as f64;
            t.channels = header.channels;
            t.bit_depth = Some(header.sample_bits);
            t.codec_private = match t.codec_id.as_str() {
                "A_AAC" => (!header.config.is_empty()).then(|| header.config.clone()),
                "A_AC3" => None,
                _ => Some(type_data.to_vec()),
            };
            audio = Some(header);
        } else if type_data.len() >= 4 && io::be(type_data, 0, 4) == 0x4C53_443A {
            t.kind = TrackKind::Audio;
            t.codec_id = "A_REAL/RALF".to_string();
            t.codec_private = Some(type_data.to_vec());
        } else {
            return;
        }
        self.tracks.push(t.clone());
        self.streams.insert(id, Stream::new(t, audio));
    }

    fn read_index(&mut self) {
        let mut offset = self.index_offset;
        let mut chunks = 0;
        while offset > 0 && offset + 20 <= self.cursor.size() && chunks < 256 {
            chunks += 1;
            self.cursor.seek(offset);
            let Some(h) = self.cursor.read(20) else { return };
            if io::be(&h, 0, 4) != 0x494E_4458 {
                return;
            }
            let version = io::be(&h, 8, 2);
            if version != 0 && version != 2 {
                return;
            }
            let count = io::be(&h, 10, 4) as usize;
            let stream = io::be(&h, 14, 2) as i64;
            let next = io::be(&h, 16, 4) as i64;
            if version == 2 {
                self.cursor.skip(4);
            }
            let entry_size = if version == 0 { 14 } else { 18 };
            if self.streams.contains_key(&stream) && count > 0
                && let Some(bytes_needed) = count.checked_mul(entry_size)
                    && (bytes_needed as i64) <= self.cursor.remaining()
                        && let Some(body) = self.cursor.read(bytes_needed) {
                            let mut list: Vec<(i64, i64)> = Vec::with_capacity(count);
                            for k in 0..count {
                                let e = k * entry_size;
                                let ms = io::be(&body, e + 2, 4) as i64;
                                let at = if version == 0 {
                                    io::be(&body, e + 6, 4) as i64
                                } else {
                                    ((io::be(&body, e + 6, 4) as i64) << 32) | io::be(&body, e + 10, 4) as i64
                                };
                                if at < self.data_start - 30 || at >= self.cursor.size() {
                                    continue;
                                }
                                let ns = ms * 1_000_000;
                                if list.last().is_some_and(|&(last_ns, _)| last_ns > ns) {
                                    continue;
                                }
                                list.push((ns, at));
                            }
                            if !list.is_empty() {
                                self.keyframes.insert(stream, list);
                            }
                        }
            if next <= offset {
                return;
            }
            offset = next;
        }
    }

    // MARK: - Packets

    /// The packet header at the cursor. One running past the end of the file is taken only where
    /// the previous packet ended (`in_step`): a file cut inside its last packet; while resyncing it
    /// is more likely a false match.
    fn packet_header(&mut self, in_step: bool) -> Option<PacketHeader> {
        let at = self.cursor.position();
        let h = self.cursor.peek(13).or_else(|| self.cursor.peek(12))?;
        let version = io::be(&h, 0, 2);
        let length = io::be(&h, 2, 2) as usize;
        if version > 1 {
            return None;
        }
        let header_length = if version == 0 { 12 } else { 13 };
        let cut = at + length as i64 > self.cursor.size();
        if h.len() < header_length || length < header_length || (cut && !in_step) {
            return None;
        }
        let mut stream = io::be(&h, 4, 2) as i64;
        let time = io::be(&h, 6, 4) as i64;
        let flags = if version == 0 {
            let group = ((h[10] >> 1) as i64 - 1).max(0);
            stream += group << 16;
            h[11]
        } else {
            h[12]
        };
        if !self.streams.contains_key(&stream) && !self.streams.contains_key(&(stream & 0xFFFF)) {
            return None;
        }
        if !self.streams.contains_key(&stream) {
            stream &= 0xFFFF;
        }
        Some(PacketHeader { offset: at, length, header_length, stream, time_ms: time, keyframe: (flags & 2) != 0 })
    }

    fn next_header(&mut self) -> Option<PacketHeader> {
        let mut searched = 0i64;
        while self.cursor.position() + 12 <= self.cursor.size() {
            if let Some(tag) = self.cursor.peek(10) {
                match io::be(&tag, 0, 4) {
                    0x494E_4458 => return None,
                    0x4441_5441 => {
                        let version = io::be(&tag, 8, 2);
                        self.cursor.skip(if version == 2 { 30 } else { 18 });
                        continue;
                    }
                    _ => {}
                }
            }
            if let Some(h) = self.packet_header(searched == 0) {
                return Some(h);
            }
            searched += 1;
            if searched >= 4 * 1024 * 1024 {
                return None;
            }
            self.cursor.skip(1);
        }
        None
    }

    // MARK: - Video

    fn video(&mut self, b: &[u8], h: &PacketHeader) {
        let mut i = 0usize;
        while i < b.len() {
            let first = b[i];
            i += 1;
            let ptype = first >> 6;
            let mut sequence = 0usize;
            if ptype != 3 {
                if i >= b.len() {
                    return;
                }
                sequence = b[i] as usize;
                i += 1;
            }
            let mut total = 0usize;
            let mut position = 0usize;
            let mut picture = 0i64;
            if ptype != 1 {
                let Some(t) = Self::number(b, &mut i) else { return };
                let Some(p) = Self::number(b, &mut i) else { return };
                if i >= b.len() {
                    return;
                }
                total = t;
                position = p;
                picture = b[i] as i64;
                i += 1;
            }
            match ptype {
                1 => {
                    self.emit_frame(&[0], &b[i..], h.time_ms, h.keyframe, h.stream);
                    return;
                }
                3 => {
                    let n = total.min(b.len() - i);
                    if n == 0 {
                        return;
                    }
                    self.emit_frame(&[0], &b[i..i + n], position as i64, h.keyframe, h.stream);
                    i += n;
                }
                _ => {
                    let s = self.streams.get_mut(&h.stream).unwrap();
                    if (sequence & 0x7F) == 1 || s.picture_number != picture || s.frame_size == 0 {
                        s.frame.clear();
                        s.frame.reserve(total);
                        s.slices.clear();
                        s.frame_size = total;
                        s.max_slices = ((first & 0x3F) as usize) << 1 | 1;
                        s.picture_number = picture;
                        s.frame_time_ms = h.time_ms;
                        s.frame_key = h.keyframe;
                    }
                    let n = if ptype == 2 { position.min(b.len() - i) } else { b.len() - i };
                    if s.slices.len() >= s.max_slices || s.frame.len() + n > s.frame_size {
                        s.reset();
                        return;
                    }
                    let slice_offset = s.frame.len();
                    s.slices.push(slice_offset);
                    s.frame.extend_from_slice(&b[i..i + n]);
                    i += n;
                    if ptype == 2 || s.frame.len() == s.frame_size {
                        let slices = std::mem::take(&mut s.slices);
                        let payload = std::mem::take(&mut s.frame);
                        let tms = s.frame_time_ms;
                        let kf = s.frame_key;
                        s.frame_size = 0;
                        self.emit_frame(&slices, &payload, tms, kf, h.stream);
                    }
                }
            }
        }
    }

    fn number(b: &[u8], i: &mut usize) -> Option<usize> {
        if *i + 2 > b.len() {
            return None;
        }
        let high = ((b[*i] as usize) << 8) | b[*i + 1] as usize;
        *i += 2;
        let v = high & 0x7FFF;
        if v >= 0x4000 {
            return Some(v - 0x4000);
        }
        if *i + 2 > b.len() {
            return None;
        }
        let low = ((b[*i] as usize) << 8) | b[*i + 1] as usize;
        *i += 2;
        Some((v << 16) | low)
    }

    fn emit_frame(&mut self, slices: &[usize], payload: &[u8], time_ms: i64, keyframe: bool, stream_id: i64) {
        if payload.is_empty() || slices.is_empty() {
            return;
        }
        let mut out = Vec::with_capacity(1 + 8 * slices.len() + payload.len());
        out.push((slices.len() - 1) as u8);
        for &offset in slices {
            out.extend_from_slice(&1u32.to_le_bytes());
            out.extend_from_slice(&(offset as u32).to_le_bytes());
        }
        out.extend_from_slice(payload);
        let ns = time_ms * 1_000_000;
        let s = &self.streams[&stream_id];
        self.pending.push_back(Packet {
            track: s.track.number,
            pts_ns: ns,
            duration_ns: s.track.default_duration_ns,
            keyframe,
            data: out,
            dts_ns: Some(ns),
            ..Default::default()
        });
    }

    // MARK: - Audio

    /// One audio packet's payload; `cut`: the file ends inside it (only whole frames, or the rows'
    /// bytes present, are used).
    fn audio(&mut self, d: &[u8], time_ms: i64, keyframe: bool, stream_id: i64, a: &RealAudioHeader, cut: bool) {
        if a.is_block_interleaved() {
            let Some(s) = self.streams.get_mut(&stream_id) else { return };
            let Some(interleave) = s.interleave.as_mut() else { return };
            let frames = interleave.add(d, time_ms * 1_000_000, keyframe);
            self.push_frames(stream_id, frames);
            return;
        }
        if cut && !a.is_length_prefixed() {
            // Whole frames of a fixed size only; a cut frame of any other codec is dropped.
            let size = a.codec_frame_size();
            if size == 0 || d.len() < size {
                return;
            }
        }
        if a.is_length_prefixed() {
            if d.len() < 2 {
                return;
            }
            let count = ((((d[0] as usize) << 8) | d[1] as usize) >> 4) & 0xF;
            let mut i = 2 + 2 * count;
            let mut ns = time_ms * 1_000_000;
            if i > d.len() {
                return;
            }
            let track_num = self.streams[&stream_id].track.number;
            let frame_ns = a.frame_duration_ns();
            for k in 0..count {
                let n = ((d[2 + 2 * k] as usize) << 8) | d[3 + 2 * k] as usize;
                if n == 0 || i + n > d.len() {
                    return;
                }
                self.pending.push_back(Packet {
                    track: track_num,
                    pts_ns: ns,
                    duration_ns: None,
                    keyframe: true,
                    data: d[i..i + n].to_vec(),
                    ..Default::default()
                });
                i += n;
                ns = io::add(ns, frame_ns);
            }
            return;
        }
        if a.four_cc == "dnet" {
            let mut b = d.to_vec();
            let mut k = 0usize;
            while k + 1 < b.len() {
                b.swap(k, k + 1);
                k += 2;
            }
            let track_num = self.streams[&stream_id].track.number;
            self.pending.push_back(Packet {
                track: track_num,
                pts_ns: time_ms * 1_000_000,
                duration_ns: None,
                keyframe: true,
                data: b,
                ..Default::default()
            });
            return;
        }
        self.emit_frames(d, time_ms, stream_id, a);
    }

    /// A deinterleaver's frames (an empty one: lost) as packets of `stream_id`.
    fn push_frames(&mut self, stream_id: i64, frames: Vec<(Vec<u8>, i64)>) {
        let Some(s) = self.streams.get(&stream_id) else { return };
        let frame_ns = s.audio.as_ref().map_or(0, |a| a.frame_duration_ns());
        let track = s.track.number;
        self.pending.extend(frames.into_iter().map(|(data, pts_ns)| Packet {
            track,
            pts_ns,
            duration_ns: (frame_ns > 0).then_some(frame_ns),
            keyframe: true,
            data,
            ..Default::default()
        }));
    }

    /// At the end of the data: the frames of interleave blocks not completed, in stream order.
    fn flush_interleaved(&mut self) {
        let mut ids: Vec<i64> = self.streams.iter().filter(|(_, s)| s.interleave.is_some()).map(|(&id, _)| id).collect();
        ids.sort_unstable();
        for id in ids {
            let frames = self.streams.get_mut(&id).and_then(|s| s.interleave.as_mut()).map(|i| i.flush()).unwrap_or_default();
            self.push_frames(id, frames);
        }
    }

    fn emit_frames(&mut self, d: &[u8], time_ms: i64, stream_id: i64, a: &RealAudioHeader) {
        let size = a.codec_frame_size();
        let frame_ns = a.frame_duration_ns();
        let mut ns = time_ms * 1_000_000;
        let track_num = self.streams[&stream_id].track.number;
        if size == 0 || d.len() < size {
            self.pending.push_back(Packet {
                track: track_num,
                pts_ns: ns,
                duration_ns: None,
                keyframe: true,
                data: d.to_vec(),
                ..Default::default()
            });
            return;
        }
        let mut i = 0usize;
        while i + size <= d.len() {
            self.pending.push_back(Packet {
                track: track_num,
                pts_ns: ns,
                duration_ns: (frame_ns > 0).then_some(frame_ns),
                keyframe: true,
                data: d[i..i + size].to_vec(),
                ..Default::default()
            });
            i += size;
            ns = io::add(ns, frame_ns);
        }
    }

    /// Reads the next packet into `pending`; false at the end of the data.
    fn read_packet(&mut self) -> bool {
        let Some(h) = self.next_header() else { return false };
        let present = (h.length as i64).min(self.cursor.remaining()).max(0) as usize;
        let Some(data) = self.cursor.read(present) else { return false };
        let cut = present < h.length;
        let Some(s) = self.streams.get(&h.stream) else { return true };
        let payload = &data[h.header_length..];
        if s.track.kind == TrackKind::Video {
            if !cut {
                self.video(payload, &h);
            }
        } else if let Some(audio) = s.audio.clone() {
            self.audio(payload, h.time_ms, h.keyframe, h.stream, &audio, cut);
        } else if !cut {
            let track_num = s.track.number;
            self.pending.push_back(Packet {
                track: track_num,
                pts_ns: h.time_ms * 1_000_000,
                duration_ns: None,
                keyframe: true,
                data: payload.to_vec(),
                ..Default::default()
            });
        }
        true
    }

    // MARK: - Stand-alone .ra

    fn read_standalone(&mut self, a: &RealAudioHeader) -> bool {
        if !self.streams.contains_key(&0) {
            return false;
        }
        let position = self.cursor.position() - self.data_start;
        if a.is_block_interleaved() {
            let row_bytes = a.frame_size;
            // The last row may be cut with the file.
            let present = (row_bytes as i64).min(self.cursor.remaining());
            if present <= 0 {
                return false;
            }
            let Some(row) = self.cursor.read(present as usize) else { return false };
            let row_index = position / row_bytes as i64;
            let height = a.sub_packet_height.max(1) as i64;
            let block = row_index / height;
            let frame_size = a.codec_frame_size();
            let frames_per_block = (a.frame_size * a.sub_packet_height).checked_div(frame_size).unwrap_or(0) as i64;
            let first = (row_index % height) == 0;
            let time_ms = io::mul(block * frames_per_block, a.frame_duration_ns()) / 1_000_000;
            self.audio(&row, time_ms, first, 0, a, present < row_bytes as i64);
            return true;
        }
        let size = a.codec_frame_size().max(1);
        let run = size * (1000 / size).max(1);
        let n = ((run as i64).min(self.cursor.remaining()) as usize) / size * size;
        if n == 0 {
            return false;
        }
        let Some(d) = self.cursor.read(n) else { return false };
        let time_ms = (position / size as i64) * a.frame_duration_ns() / 1_000_000;
        self.emit_frames(&d, time_ms, 0, a);
        true
    }

    fn scan_keyframes(&mut self) {
        self.keyframes_scanned = true;
        self.cursor.seek(self.data_start);
        let mut found: BTreeMap<i64, Vec<(i64, i64)>> = BTreeMap::new();
        while let Some(h) = self.next_header() {
            if h.keyframe
                && let Some(s) = self.streams.get(&h.stream) {
                    let mut starts = true;
                    if s.track.kind == TrackKind::Video
                        && let Some(b) = self.cursor.peek(h.header_length + 2) {
                            let first = b[h.header_length];
                            if (first & 0x40) == 0 {
                                starts = (b[h.header_length + 1] & 0x7F) == 1;
                            }
                        }
                    if starts {
                        let ns = h.time_ms * 1_000_000;
                        let list = found.entry(h.stream).or_default();
                        if list.last().is_none_or(|&(last_ns, _)| last_ns <= ns) {
                            list.push((ns, h.offset));
                        }
                    }
                }
            self.cursor.seek(h.offset + h.length as i64);
        }
        for (stream, list) in found {
            self.keyframes.entry(stream).or_insert(list);
        }
    }
}

impl Reader for RealMediaReader {
    fn container(&self) -> Container {
        Container::RealMedia
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, video_track: Option<i64>) {
        self.pending.clear();
        for s in self.streams.values_mut() {
            s.reset();
        }
        if let Some(a) = self.standalone.as_ref() {
            let frame_ns = a.frame_duration_ns().max(1);
            if a.is_block_interleaved() {
                let frame_size = a.codec_frame_size();
                let frames_per_block = (a.frame_size * a.sub_packet_height).checked_div(frame_size).unwrap_or(1).max(1);
                let block = ns.max(0) / io::mul(frame_ns, frames_per_block as i64).max(1);
                let byte_offset = io::mul(block, (a.frame_size * a.sub_packet_height) as i64);
                self.cursor.seek(self.data_end.min(io::add(self.data_start, byte_offset)));
            } else {
                let byte_offset = io::mul(ns.max(0) / frame_ns, a.codec_frame_size().max(1) as i64);
                self.cursor.seek(self.data_end.min(io::add(self.data_start, byte_offset)));
            }
            return;
        }
        let stream = video_track
            .or_else(|| self.tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number))
            .or_else(|| self.tracks.first().map(|t| t.number))
            .unwrap_or(0);
        if !self.keyframes.contains_key(&stream) && !self.keyframes_scanned {
            self.scan_keyframes();
        }
        let offset = self
            .keyframes
            .get(&stream)
            .or_else(|| self.keyframes.values().next())
            .and_then(|list| list.iter().rfind(|&&(t, _)| t <= ns).map(|&(_, o)| o))
            .unwrap_or(self.data_start);
        self.cursor.seek(offset);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        loop {
            if let Some(p) = self.pending.pop_front() {
                return Some(p);
            }
            let more = match self.standalone.clone() {
                Some(header) => self.read_standalone(&header),
                None => self.read_packet(),
            };
            if !more {
                // A flushed deinterleaver holds nothing, so later calls end here too.
                self.flush_interleaved();
                return self.pending.pop_front();
            }
        }
    }
}
