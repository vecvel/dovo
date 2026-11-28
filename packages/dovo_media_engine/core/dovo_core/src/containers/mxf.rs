//! MXF reader (SMPTE ST 377-1 and its essence mappings): partitions, RIP, primer + local sets,
//! essence codecs (MPEG-2, MPEG-4, H.264, DNxHD, JPEG 2000, ProRes, DV, VC-1, BWF, D-10 AES3),
//! index tables, clip/frame wrapping, and background scanner for indexless files.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ops::Range;
use std::sync::Arc;

use crate::codec::nal::{self, Field, H264Fields, NalCodec, ParameterSets};
use crate::codec::riff::NalFraming;
use crate::codec::sniff;
use crate::io::{self, Source};
use crate::media::{Container, Packet, Reader, Track, TrackKind};

use super::elementary::{ForwardBytes, Frame, Framer, SeekIndex, SeekPoint, clamped_i64, SMALL_FILE};

const PARTITION_PREFIX: [u8; 14] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02];
const MPEG4_CONFIG_LABEL: [u8; 16] = [0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01, 0x01, 0x0E, 0x06, 0x06, 0x02, 0x02, 0x01, 0x00, 0x00];

#[derive(Clone, Copy, PartialEq, Eq)]
enum MxfCodec {
    Mpeg2,
    Mpeg4,
    H264,
    Other,
}

struct MpegPictureClock {
    gop_base: Option<i64>,
}

impl MpegPictureClock {
    fn new() -> MpegPictureClock {
        MpegPictureClock { gop_base: None }
    }

    fn presentation(&mut self, data: &[u8], decode_index: i64) -> Option<i64> {
        let mut i = 0usize;
        while i + 5 < data.len() {
            if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
                if data[i + 3] == 0xB8 {
                    self.gop_base = Some(decode_index);
                }
                if data[i + 3] == 0x00 {
                    let reference = (((data[i + 4] as i64) << 2) | ((data[i + 5] >> 6) as i64)) as i64;
                    return self.gop_base.map(|base| base + reference);
                }
                i += 3;
            } else {
                i += 1;
            }
        }
        None
    }
}

struct MxfTrack {
    media: Track,
    number: u32,
    edit_rate: f64,
    codec: MxfCodec,
    block_align: i64,
    aes3: bool,
    aes3_bits: i64,
    count: i64,
    clock: MpegPictureClock,
    saw_first: bool,
}

impl MxfTrack {
    fn is_video(&self) -> bool {
        self.media.kind == TrackKind::Video
    }

    fn frame_ns(&self) -> i64 {
        clamped_i64(1e9 / self.edit_rate.max(0.001))
    }
}

#[derive(Clone, Copy)]
struct Partition {
    offset: i64,
    body_sid: u32,
    body_offset: i64,
    essence_start: i64,
}

#[derive(Clone, Copy)]
struct IndexEntry {
    temporal_offset: i8,
    key_frame_offset: i8,
    flags: u8,
    stream_offset: i64,
}

struct Klv {
    key: [u8; 16],
    offset: i64,
    value_start: i64,
    length: i64,
}

impl Klv {
    fn end(&self) -> i64 {
        io::add(self.value_start, self.length)
    }
}

struct LocalSet {
    key: [u8; 16],
    items: BTreeMap<u16, Vec<u8>>,
    dynamic: HashMap<[u8; 16], Vec<u8>>,
}

impl LocalSet {
    fn kind(&self) -> u8 {
        self.key[14]
    }
}

pub struct MxfReader {
    source: Source,
    bytes: ForwardBytes,
    all: Vec<MxfTrack>,
    by_number: HashMap<u32, usize>,
    tracks: Vec<Track>,
    duration_ns: i64,
    anchor: Option<usize>,
    position: i64,
    first_essence: i64,
    pending: Vec<Packet>,
    pending_head: usize,
    partitions: Vec<Partition>,
    entries: Vec<IndexEntry>,
    presentation: Vec<i64>,
    edit_unit_bytes: i64,
    index_body_sid: u32,
    seek_index: Option<Arc<SeekIndex>>,
    resume_inside: Option<i64>,
}

impl MxfReader {
    pub fn open(source: Source) -> Option<MxfReader> {
        let mut r = MxfReader {
            bytes: ForwardBytes::with_chunk(source.clone(), 256 * 1024),
            source,
            all: Vec::new(),
            by_number: HashMap::new(),
            tracks: Vec::new(),
            duration_ns: 0,
            anchor: None,
            position: 0,
            first_essence: 0,
            pending: Vec::new(),
            pending_head: 0,
            partitions: Vec::new(),
            entries: Vec::new(),
            presentation: Vec::new(),
            edit_unit_bytes: 0,
            index_body_sid: 0,
            seek_index: None,
            resume_inside: None,
        };
        let header = r.find_header()?;
        r.read_partitions(header);
        let mut sets = r.read_metadata(header);
        let other_offsets: Vec<i64> = r.partitions.iter().map(|p| p.offset).filter(|&off| off != header).collect();
        for off in other_offsets {
            for (k, v) in r.read_metadata(off) {
                sets.insert(k, v);
            }
        }
        r.build_tracks(&sets);
        if r.all.is_empty() {
            return None;
        }
        r.read_index(&sets);
        r.anchor = r.all.iter().position(|t| t.is_video()).or(Some(0));
        r.finish_tracks();
        r.tracks = r.all.iter().map(|t| t.media.clone()).collect();
        if r.entries.is_empty() && r.edit_unit_bytes == 0 {
            let index = Arc::new(SeekIndex::new(400_000_000));
            let anchor = r.anchor.unwrap_or(0);
            let scanner = Box::new(MxfScanner {
                bytes: ForwardBytes::with_chunk(r.source.clone(), 64 * 1024),
                start: r.first_essence,
                anchor: r.all[anchor].number,
                frame_ns: r.all[anchor].frame_ns(),
                offset: r.first_essence,
                package_start: r.first_essence,
                index: 0,
            });
            if r.source.size() <= SMALL_FILE * 4 {
                let _ = index.build_now(scanner);
            } else {
                index.build_background(scanner);
            }
            r.seek_index = Some(index);
        }
        if r.duration_ns == 0 {
            if let Some(a_idx) = r.anchor {
                let fns = r.all[a_idx].frame_ns();
                if !r.entries.is_empty() {
                    r.duration_ns = io::mul(r.entries.len() as i64, fns);
                } else if r.edit_unit_bytes > 0 {
                    r.duration_ns = io::mul((r.source.size() - r.first_essence) / r.edit_unit_bytes, fns);
                } else if let Some(end) = r.seek_index.as_ref().and_then(|s| s.final_ns()) {
                    r.duration_ns = end;
                }
            }
        }
        r.position = r.first_essence;
        Some(r)
    }

    fn klv(&mut self, at: i64) -> Option<Klv> {
        let h = self.bytes.bytes(at, 25);
        if h.len() < 17 || h[0] != 0x06 || h[1] != 0x0E || h[2] != 0x2B || h[3] != 0x34 {
            return None;
        }
        let first = h[16];
        let (length, used) = if first < 0x80 {
            (first as i64, 1i64)
        } else {
            let n = (first & 0x7F) as usize;
            if !(1..=8).contains(&n) || 17 + n > h.len() {
                return None;
            }
            let mut len = 0u64;
            for k in 0..n {
                len = (len << 8) | h[17 + k] as u64;
            }
            if len > (1u64 << 48) {
                return None;
            }
            (len as i64, 1 + n as i64)
        };
        if !(0..=1 << 48).contains(&length) {
            return None;
        }
        Some(Klv { key: h[0..16].try_into().unwrap(), offset: at, value_start: io::add(at, 16 + used), length })
    }

    fn is_fill(key: &[u8; 16]) -> bool {
        key[4] == 0x01 && key[8] == 0x03 && key[9] == 0x01 && key[10] == 0x02 && key[11] == 0x10
    }

    fn find_header(&mut self) -> Option<i64> {
        let head = self.bytes.bytes(0, 65536 + 16);
        let mut i = 0usize;
        while i + 16 <= head.len() {
            if head[i] == 0x06 && head[i..i + 14] == PARTITION_PREFIX {
                return Some(i as i64);
            }
            i += 1;
        }
        None
    }

    fn partition(&mut self, at: i64) -> Option<(Partition, i64)> {
        let k = self.klv(at)?;
        if k.key[4] != 0x02 || k.key[5] != 0x05 || !(2..=4).contains(&k.key[13]) || k.length < 88 {
            return None;
        }
        let v = self.bytes.bytes(k.value_start, 88);
        if v.len() != 88 {
            return None;
        }
        let u64_cap = |i: usize| -> i64 { (io::u64_be(v, i).min(1 << 48)) as i64 };
        let header_bytes = u64_cap(32);
        let index_bytes = u64_cap(40);
        let footer = u64_cap(24);
        let body_offset = u64_cap(52);
        let body_sid = io::u32_be(v, 60);
        let mut metadata = k.end();
        while let Some(f) = self.klv(metadata) {
            if !Self::is_fill(&f.key) {
                break;
            }
            metadata = f.end();
        }
        Some((Partition { offset: at, body_sid, body_offset, essence_start: io::add(io::add(metadata, header_bytes), index_bytes) }, footer))
    }

    fn read_partitions(&mut self, header: i64) {
        let mut offsets = Vec::new();
        let run_in = header;
        let file_size = self.source.size();
        if file_size > 20 {
            if let Some(tail) = self.source.read(file_size - 4, 4) {
                let length = io::u32_be(&tail, 0) as i64;
                if length > 20 && length < file_size {
                    if let Some(k) = self.klv(file_size - length) {
                        if k.key[13] == 0x11 {
                            let body = self.bytes.bytes(k.value_start, k.length.min(1 << 20) as usize);
                            let mut i = 0usize;
                            while i + 16 <= body.len() {
                                let off = io::u64_be(body, i + 4).min(1 << 48) as i64;
                                offsets.push(io::add(run_in, off));
                                i += 12;
                            }
                        }
                    }
                }
            }
        }
        if offsets.is_empty() {
            if let Some((_, footer)) = self.partition(header) {
                offsets.push(header);
                let mut at = if footer > 0 { io::add(run_in, footer) } else { 0 };
                let mut hops = 0usize;
                while at > header && hops < 100_000 {
                    let Some((p, _)) = self.partition(at) else { break };
                    offsets.push(at);
                    hops += 1;
                    let Some(k) = self.klv(at) else { break };
                    let prev_bytes = self.bytes.bytes(k.value_start + 16, 8);
                    if prev_bytes.len() != 8 {
                        break;
                    }
                    let previous = io::u64_be(prev_bytes, 0).min(1 << 48) as i64;
                    let next = io::add(run_in, previous);
                    if next >= at || p.offset == next {
                        break;
                    }
                    at = next;
                }
            }
        }
        if offsets.is_empty() {
            offsets.push(header);
        }
        let sorted: BTreeSet<i64> = offsets.into_iter().collect();
        self.partitions = sorted.into_iter().filter_map(|off| self.partition(off).map(|p| p.0)).collect();
        self.first_essence = self.klv(header).map_or(header, |k| k.end());
    }

    fn primer(v: &[u8]) -> HashMap<u16, [u8; 16]> {
        if v.len() < 8 {
            return HashMap::new();
        }
        let count = io::u32_be(v, 0) as usize;
        let size = io::u32_be(v, 4) as usize;
        if size < 18 {
            return HashMap::new();
        }
        let mut out = HashMap::new();
        for e in 0..count.min((v.len() - 8) / size) {
            let at = 8 + e * size;
            let tag = io::u16_be(v, at);
            if tag >= 0x8000 {
                out.insert(tag, v[at + 2..at + 18].try_into().unwrap());
            }
        }
        out
    }

    fn read_metadata(&mut self, at: i64) -> BTreeMap<[u8; 16], LocalSet> {
        let Some(pack) = self.klv(at) else { return BTreeMap::new() };
        let Some((p, _)) = self.partition(at) else { return BTreeMap::new() };
        let mut start = pack.end();
        while let Some(f) = self.klv(start) {
            if !Self::is_fill(&f.key) {
                break;
            }
            start = f.end();
        }
        if p.essence_start <= start {
            return BTreeMap::new();
        }
        let mut sets = BTreeMap::new();
        let mut cursor = start;
        let end = p.essence_start.min(self.source.size());
        let mut count = 0usize;
        let mut labels: HashMap<u16, [u8; 16]> = HashMap::new();
        while cursor < end && count < 1_000_000 {
            let Some(k) = self.klv(cursor).or_else(|| self.sync(cursor, end)) else { break };
            count += 1;
            if k.key[4] == 0x02 && k.key[5] == 0x05 && k.key[13] == 0x05 && k.length < (1 << 20) {
                if let Some(value) = self.source.read(k.value_start, k.length as usize) {
                    labels = Self::primer(&value);
                }
            } else if k.key[4] == 0x02 && k.key[5] == 0x53 && k.length < (16 << 20) {
                if let Some(v) = self.source.read(k.value_start, k.length as usize) {
                    let mut items = BTreeMap::new();
                    let mut dynamic = HashMap::new();
                    let mut i = 0usize;
                    while i + 4 <= v.len() {
                        let tag = io::u16_be(&v, i);
                        let length = io::u16_be(&v, i + 2) as usize;
                        if length > v.len() - (i + 4) {
                            break;
                        }
                        let val = v[i + 4..i + 4 + length].to_vec();
                        if tag >= 0x8000 {
                            if let Some(&label) = labels.get(&tag) {
                                dynamic.insert(label, val.clone());
                            }
                        }
                        items.insert(tag, val);
                        i += 4 + length;
                    }
                    if let Some(uid) = items.get(&0x3C0A).filter(|u| u.len() == 16) {
                        let id: [u8; 16] = uid.as_slice().try_into().unwrap();
                        sets.insert(id, LocalSet { key: k.key, items, dynamic });
                    } else if k.key[13] == 0x10 {
                        let mut id = [0xFFu8; 16];
                        id[8..16].copy_from_slice(&k.offset.to_be_bytes());
                        sets.insert(id, LocalSet { key: k.key, items, dynamic: HashMap::new() });
                    }
                }
            }
            cursor = k.end();
        }
        sets
    }

    fn refs(v: Option<&Vec<u8>>) -> Vec<[u8; 16]> {
        let Some(v) = v else { return Vec::new() };
        if v.len() < 8 {
            return Vec::new();
        }
        let count = io::u32_be(v, 0) as usize;
        let size = io::u32_be(v, 4) as usize;
        if size != 16 {
            return Vec::new();
        }
        let max_count = (v.len() - 8) / 16;
        (0..count.min(max_count)).map(|k| v[8 + k * 16..8 + k * 16 + 16].try_into().unwrap()).collect()
    }

    fn u32_val(v: Option<&Vec<u8>>) -> Option<u32> {
        v.filter(|b| b.len() >= 4).map(|b| io::u32_be(b, 0))
    }

    fn u64_val(v: Option<&Vec<u8>>) -> Option<i64> {
        v.filter(|b| b.len() >= 8).map(|b| (io::u64_be(b, 0).min(1 << 48)) as i64)
    }

    fn rational(v: Option<&Vec<u8>>) -> Option<f64> {
        let v = v?;
        if v.len() < 8 {
            return None;
        }
        let num = io::u32_be(v, 0) as i32;
        let den = io::u32_be(v, 4) as i32;
        (den != 0).then(|| num as f64 / den as f64)
    }

    fn matches(ul: Option<&Vec<u8>>, prefix: &[u8]) -> bool {
        let Some(ul) = ul else { return false };
        if ul.len() != 16 || prefix.len() > 8 {
            return false;
        }
        &ul[8..8 + prefix.len()] == prefix
    }

    fn build_tracks(&mut self, sets: &BTreeMap<[u8; 16], LocalSet>) {
        let mut used: HashSet<Vec<u8>> = HashSet::new();
        let mut number = 0i64;
        let mut packages: Vec<&LocalSet> = sets.values().filter(|s| s.kind() == 0x37 && s.items.contains_key(&0x4701)).collect();
        packages.sort_by(|a, b| a.items.get(&0x4401).unwrap_or(&Vec::new()).cmp(b.items.get(&0x4401).unwrap_or(&Vec::new())));
        for package in packages {
            let Some(desc_ref) = package.items.get(&0x4701).filter(|r| r.len() == 16) else { continue };
            let desc_key: [u8; 16] = desc_ref.as_slice().try_into().unwrap();
            let Some(descriptor) = sets.get(&desc_key) else { continue };
            let subs: Vec<&LocalSet> = Self::refs(descriptor.items.get(&0x3F01)).into_iter().filter_map(|id| sets.get(&id)).collect();
            for track_ref in Self::refs(package.items.get(&0x4403)) {
                let Some(t) = sets.get(&track_ref) else { continue };
                let Some(track_number) = Self::u32_val(t.items.get(&0x4804)) else { continue };
                if track_number == 0 {
                    continue;
                }
                let Some(edit_rate) = Self::rational(t.items.get(&0x4B01)) else { continue };
                if !(0.001..=1_000_000.0).contains(&edit_rate) {
                    continue;
                }
                let track_id = Self::u32_val(t.items.get(&0x4801)).unwrap_or(0);
                let duration = t
                    .items
                    .get(&0x4803)
                    .filter(|r| r.len() == 16)
                    .and_then(|r| <[u8; 16]>::try_from(r.as_slice()).ok().and_then(|k| sets.get(&k)))
                    .and_then(|seq| Self::u64_val(seq.items.get(&0x0202)));
                let mut d: Option<&LocalSet> = if subs.is_empty() {
                    Some(descriptor)
                } else {
                    subs.iter().copied().find(|s| Self::u32_val(s.items.get(&0x3006)) == Some(track_id))
                };
                if d.is_none() {
                    let top = (track_number >> 24) as u8;
                    let sound_key = top == 0x16 || top == 0x06;
                    d = subs.iter().copied().find(|s| {
                        let uid = s.items.get(&0x3C0A).map(Vec::as_slice).unwrap_or(&[]);
                        !used.contains(uid) && if sound_key { s.items.contains_key(&0x3D03) } else { !s.items.contains_key(&0x3D03) }
                    });
                }
                let Some(desc) = d else { continue };
                used.insert(desc.items.get(&0x3C0A).cloned().unwrap_or_default());
                number += 1;
                if let Some(track) = self.make_track(desc, number, edit_rate, track_number, duration) {
                    let idx = self.all.len();
                    self.by_number.insert(track.number, idx);
                    self.all.push(track);
                }
            }
        }
    }

    fn make_track(&mut self, d: &LocalSet, number: i64, edit_rate: f64, track_number: u32, duration: Option<i64>) -> Option<MxfTrack> {
        let mut m = Track { number, ..Default::default() };
        let container = d.items.get(&0x3004);
        let picture = d.items.get(&0x3201);
        let sound = d.items.get(&0x3D06);
        let is_sound = d.items.contains_key(&0x3D03) || d.items.contains_key(&0x3D07);
        let mut codec = MxfCodec::Other;
        if !is_sound {
            if picture.is_none() && !d.items.contains_key(&0x3203) && !d.items.contains_key(&0x3202) {
                return None;
            }
            m.kind = TrackKind::Video;
            m.width = Self::u32_val(d.items.get(&0x3203)).unwrap_or(0) as i64;
            m.height = Self::u32_val(d.items.get(&0x3202)).unwrap_or(0) as i64;
            if let Some(&layout) = d.items.get(&0x320C).and_then(|v| v.first()) {
                if layout == 1 || layout == 4 {
                    m.height *= 2;
                }
            }
            if let Some(aspect) = Self::rational(d.items.get(&0x320E)) {
                if aspect > 0.0 && m.height > 0 {
                    let dw = (m.height as f64 * aspect).round() as i64;
                    if (dw - m.width).abs() > 2 {
                        m.display_width = Some(dw);
                        m.display_height = Some(m.height);
                    }
                }
            }
            if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x01, 0x20]) {
                m.codec_id = "V_MPEG4/ISO/ASP".to_string();
                codec = MxfCodec::Mpeg4;
                if let Some(config) = d.dynamic.get(&MPEG4_CONFIG_LABEL) {
                    if !config.is_empty() {
                        m.codec_private = Some(config.clone());
                    }
                }
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x01, 0x31])
                || Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x01, 0x32])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x10])
            {
                m.codec_id = nal::H264_ID.to_string();
                codec = MxfCodec::H264;
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x01])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x01])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x04, 0x60])
                || (d.kind() == 0x51 && picture.is_none())
            {
                m.codec_id = "V_MPEG2".to_string();
                codec = MxfCodec::Mpeg2;
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x03, 0x01])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x0C])
            {
                m.codec_id = "V_JPEG2000".to_string();
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x71])
                || Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x03, 0x02])
                || Self::matches(picture, &[0x0E, 0x04, 0x02, 0x01, 0x02, 0x04])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x11])
            {
                m.codec_id = "V_QUICKTIME/AVdn".to_string();
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x03, 0x06])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x1C])
                || Self::matches(picture, &[0x0E, 0x04, 0x02, 0x01, 0x02, 0x11])
            {
                m.codec_id = "V_PRORES".to_string();
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x02])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x02])
            {
                m.codec_id = "V_DV".to_string();
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x02, 0x04])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x12])
            {
                m.codec_id = "V_VC1".to_string();
            } else if Self::matches(picture, &[0x04, 0x01, 0x02, 0x01])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x05])
            {
                m.codec_id = "V_UNCOMPRESSED".to_string();
            } else {
                let tail: String = picture
                    .or(container)
                    .map(|v| v[v.len().saturating_sub(8)..].iter().map(|b| format!("{b:02x}")).collect())
                    .unwrap_or_default();
                m.codec_id = format!("V_MXF/{tail}");
            }
            m.default_duration_ns = Some(clamped_i64(1e9 / edit_rate));
        } else {
            m.kind = TrackKind::Audio;
            m.sample_rate = Self::rational(d.items.get(&0x3D03)).filter(|&r| (1.0..=1_536_000.0).contains(&r)).unwrap_or(48000.0);
            m.channels = Self::u32_val(d.items.get(&0x3D07)).unwrap_or(1) as i64;
            let bits = Self::u32_val(d.items.get(&0x3D01)).unwrap_or(16) as i64;
            m.bit_depth = Some(bits);
            if Self::matches(sound, &[0x04, 0x02, 0x02, 0x02, 0x03, 0x01]) {
                m.codec_id = "A_PCM/ALAW".to_string();
                m.bit_depth = Some(8);
            } else if Self::matches(sound, &[0x04, 0x02, 0x02, 0x02, 0x03, 0x02, 0x01]) {
                m.codec_id = "A_AC3".to_string();
            } else if Self::matches(sound, &[0x04, 0x02, 0x02, 0x02, 0x03, 0x02, 0x05])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x04, 0x40])
            {
                m.codec_id = "A_MPEG/L2".to_string();
            } else if Self::matches(sound, &[0x04, 0x02, 0x02, 0x02, 0x03, 0x03])
                || Self::matches(sound, &[0x04, 0x02, 0x02, 0x02, 0x04])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x16])
                || Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x17])
            {
                m.codec_id = "A_AAC".to_string();
            } else if Self::matches(sound, &[0x04, 0x02, 0x02, 0x01, 0x7E]) {
                m.codec_id = "A_PCM/INT/BIG".to_string();
            } else {
                m.codec_id = "A_PCM/INT/LIT".to_string();
            }
        }
        if let Some(dur) = Self::u64_val(d.items.get(&0x3002)).filter(|&v| v > 0 && v < (1 << 40)).or(duration) {
            if dur > 0 && dur < (1 << 40) {
                self.duration_ns = self.duration_ns.max(clamped_i64(dur as f64 * 1e9 / edit_rate));
            }
        }
        let mut t = MxfTrack {
            media: m,
            number: track_number,
            edit_rate,
            codec,
            block_align: 0,
            aes3: false,
            aes3_bits: 24,
            count: 0,
            clock: MpegPictureClock::new(),
            saw_first: false,
        };
        if t.media.kind == TrackKind::Audio {
            let computed = io::mul(t.media.channels, (t.media.bit_depth.unwrap_or(16) + 7) / 8);
            let block_align = Self::u32_val(d.items.get(&0x3D0A)).unwrap_or(0) as i64;
            t.block_align = if block_align > 0 && (!d.items.contains_key(&0x3D01) || block_align == computed) && t.media.bit_depth != Some(8) {
                block_align
            } else {
                computed
            };
            if Self::matches(container, &[0x0D, 0x01, 0x03, 0x01, 0x02, 0x01]) {
                t.aes3 = true;
                t.aes3_bits = t.media.bit_depth.unwrap_or(24);
                t.block_align = io::mul(t.media.channels, if t.aes3_bits > 16 { 3 } else { 2 });
                t.media.bit_depth = Some(if t.aes3_bits > 16 { 24 } else { 16 });
            }
        }
        Some(t)
    }

    fn finish_tracks(&mut self) {
        let mut at = self.first_essence;
        let mut hops = 0usize;
        let mut waiting: HashSet<u32> = self.all.iter().filter(|t| t.is_video() && t.codec != MxfCodec::Other).map(|t| t.number).collect();
        while !waiting.is_empty() && hops < 4096 {
            let Some(k) = self.klv(at) else { break };
            hops += 1;
            if Self::is_essence(&k.key) {
                let num = Self::track_number(&k.key);
                if waiting.contains(&num) {
                    if let Some(&idx) = self.by_number.get(&num) {
                        if let Some(b) = self.source.read(k.value_start, k.length.min(8 << 20) as usize) {
                            waiting.remove(&num);
                            let t = &mut self.all[idx];
                            match t.codec {
                                MxfCodec::Mpeg2 => {
                                    if let Some(seq) = sniff::mpeg_sequence(&b) {
                                        t.media.codec_private = Some(seq.header);
                                        t.media.width = seq.width;
                                        t.media.height = seq.height;
                                        if !seq.mpeg2 {
                                            t.media.codec_id = "V_MPEG1".to_string();
                                        }
                                        if let Some(dw) = seq.display_width {
                                            t.media.display_width = Some(dw);
                                            t.media.display_height = Some(seq.height);
                                        }
                                    }
                                }
                                MxfCodec::Mpeg4 => {
                                    let mut i = 0usize;
                                    let mut vol = false;
                                    while i + 3 < b.len() && !(b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && b[i + 3] == 0xB6) {
                                        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && (0x20..=0x2F).contains(&b[i + 3]) {
                                            vol = true;
                                        }
                                        i += 1;
                                    }
                                    if i > 0 && (vol || t.media.codec_private.is_none()) {
                                        t.media.codec_private = Some(b[..i].to_vec());
                                    }
                                }
                                MxfCodec::H264 => {
                                    let mut sets = ParameterSets::new(NalCodec::H264);
                                    sets.collect(&b, &nal::annexb_units(&b));
                                    if let (Some(record), Some(info)) = (sets.record(), sets.info()) {
                                        t.media.codec_private = Some(record);
                                        let rate = t.media.default_duration_ns;
                                        info.apply(&mut t.media);
                                        t.media.default_duration_ns = rate;
                                    }
                                }
                                MxfCodec::Other => {}
                            }
                        }
                    }
                }
            }
            at = k.end();
        }
    }

    fn read_index(&mut self, sets: &BTreeMap<[u8; 16], LocalSet>) {
        let Some(anchor_track) = self.all.iter().find(|t| t.is_video()).or_else(|| self.all.first()) else { return };
        let anchor_codec = anchor_track.codec;
        let mut segments: Vec<(i64, &LocalSet)> = sets
            .values()
            .filter(|s| s.key[10] == 0x02 && s.key[13] == 0x10 && s.key[14] == 0x01)
            .map(|s| (Self::u64_val(s.items.get(&0x3F0C)).unwrap_or(0), s))
            .collect();
        segments.sort_by_key(|s| s.0);
        let mut seen = HashSet::new();
        for &(start, s) in &segments {
            let body = Self::u32_val(s.items.get(&0x3F07)).unwrap_or(0);
            if self.index_body_sid == 0 {
                self.index_body_sid = body;
            }
            if body != self.index_body_sid {
                continue;
            }
            if let Some(unit) = Self::u32_val(s.items.get(&0x3F05)).filter(|&u| u > 0) {
                self.edit_unit_bytes = unit as i64;
            }
            let Some(array) = s.items.get(&0x3F0A).filter(|a| a.len() >= 8) else { continue };
            if !seen.insert(start) {
                continue;
            }
            let count = io::u32_be(array, 0) as usize;
            let length = io::u32_be(array, 4) as usize;
            if length < 11 {
                continue;
            }
            let skip = (self.entries.len() as i64 - start).max(0) as usize;
            let max_entries = (array.len() - 8).saturating_sub(11 - length.min(11));
            let fit = if array.len() >= 19 { (array.len() - 19) / length + 1 } else { 0 };
            let _ = max_entries;
            for k in skip..count.min(fit) {
                let e = 8 + k * length;
                if e + 11 > array.len() {
                    break;
                }
                let offset = io::u64_be(array, e + 3).min(1 << 48) as i64;
                self.entries.push(IndexEntry {
                    temporal_offset: array[e] as i8,
                    key_frame_offset: array[e + 1] as i8,
                    flags: array[e + 2],
                    stream_offset: offset,
                });
            }
        }
        if let Some(d) = segments.first().and_then(|s| Self::u64_val(s.1.items.get(&0x3F0D))).filter(|&v| v > 0) {
            if self.entries.len() == d as usize + 1 {
                self.entries.pop();
            }
        }
        if self.entries.is_empty() {
            return;
        }
        self.presentation = (0..self.entries.len() as i64).collect();
        if matches!(anchor_codec, MxfCodec::Mpeg2 | MxfCodec::H264 | MxfCodec::Mpeg4) {
            for (x, e) in self.entries.iter().enumerate() {
                let stored = x as isize + e.temporal_offset as isize;
                if stored >= 0 && (stored as usize) < self.presentation.len() {
                    self.presentation[stored as usize] = x as i64;
                }
            }
        }
    }

    fn file_offset(&self, stream_offset: i64) -> Option<i64> {
        let p = self
            .partitions
            .iter()
            .filter(|p| p.body_sid == self.index_body_sid && p.body_offset <= stream_offset)
            .max_by_key(|p| p.body_offset)?;
        Some(io::add(p.essence_start, stream_offset - p.body_offset))
    }

    fn is_essence(key: &[u8; 16]) -> bool {
        key[4] == 0x01 && key[5] == 0x02 && key[6] == 0x01 && (key[8] == 0x0D || key[8] == 0x0E) && key[10] == 0x03 && key[11] == 0x01
    }

    fn track_number(key: &[u8; 16]) -> u32 {
        io::u32_be(key, 12)
    }

    fn sync(&mut self, from: i64, limit: i64) -> Option<Klv> {
        let mut at = from + 1;
        while at + 17 < limit {
            let win_len = (limit - at).min(64 * 1024) as usize;
            let candidates = {
                let w = self.bytes.bytes(at, win_len);
                if w.len() < 4 {
                    return None;
                }
                let mut found = Vec::new();
                for i in 0..=w.len() - 4 {
                    if w[i] == 0x06 && w[i + 1] == 0x0E && w[i + 2] == 0x2B && w[i + 3] == 0x34 {
                        found.push(at + i as i64);
                    }
                }
                (found, w.len())
            };
            for off in candidates.0 {
                if let Some(k) = self.klv(off) {
                    return Some(k);
                }
            }
            at += (candidates.1.saturating_sub(3)).max(1) as i64;
        }
        None
    }

    fn read_element(&mut self, t_idx: usize, k: Klv) {
        let is_video = self.all[t_idx].is_video();
        if is_video {
            let units = self.picture_units(t_idx, &k);
            let file_size = self.source.size();
            let codec = self.all[t_idx].codec;
            let record = self.all[t_idx].media.codec_private.clone();
            for (offset, whole) in units {
                let length = (whole as i64).min(file_size - offset);
                if length <= 0 || length >= (256 << 20) {
                    continue;
                }
                let Some(data) = self.source.read(offset, length as usize) else { continue };
                let ranges = Self::pictures(&data, codec, record.as_deref());
                for range in ranges {
                    let slice = if range.len() == data.len() { data.clone() } else { data[range].to_vec() };
                    self.emit_picture(t_idx, slice);
                }
            }
            return;
        }
        let (rate, edit_rate, block_align, aes3, aes3_bits, channels, track_num) = {
            let t = &self.all[t_idx];
            (t.media.sample_rate, t.edit_rate, t.block_align, t.aes3, t.aes3_bits, t.media.channels, t.media.number)
        };
        let samples_per_unit = ((rate / edit_rate).ceil() as i64).max(1);
        let mut start = k.value_start;
        if let Some(resume) = self.resume_inside {
            if resume > k.value_start && resume < k.end() && block_align > 0 {
                start = k.value_start + ((resume - k.value_start) / block_align) * block_align;
            }
        }
        let unit_bytes = block_align.max(1).saturating_mul(samples_per_unit);
        let ten_seconds = block_align.max(1).saturating_mul(rate.clamp(0.0, 1e8) as i64).saturating_mul(10);
        let chunk = if aes3 || k.length <= ten_seconds { k.length } else { unit_bytes };
        let mut at = start;
        let k_end = k.end();
        while at < k_end {
            let length = chunk.min(k_end - at).min(256 << 20);
            if length <= 0 {
                return;
            }
            let Some(raw) = self.source.read(at, length as usize) else { return };
            at += length;
            let data = if aes3 { Self::unpack_aes3(&raw, channels, aes3_bits) } else { raw };
            let frames = if block_align > 0 { data.len() as i64 / block_align } else { 0 };
            let t = &mut self.all[t_idx];
            let ns = clamped_i64(t.count as f64 * 1e9 / rate);
            let duration = clamped_i64(frames as f64 * 1e9 / rate);
            t.count += frames;
            self.pending.push(Packet { track: track_num, pts_ns: ns, duration_ns: Some(duration), keyframe: true, data, ..Default::default() });
        }
    }

    fn picture_units(&self, t_idx: usize, k: &Klv) -> Vec<(i64, usize)> {
        let is_anchor = self.anchor == Some(t_idx);
        let unit = if self.edit_unit_bytes > 0 {
            self.edit_unit_bytes
        } else if self.entries.len() > 1 {
            self.entries.windows(2).map(|w| w[1].stream_offset - w[0].stream_offset).max().unwrap_or(0)
        } else {
            0
        };
        let is_clip = is_anchor && unit > 0 && k.length > 2 * unit;
        if !is_clip {
            return vec![(k.value_start, k.length.max(0) as usize)];
        }
        let t_count = self.all[t_idx].count;
        if !self.entries.is_empty() {
            let base = if self.entries[0].stream_offset == 0 { k.value_start } else { k.offset };
            let k_end = k.end();
            let mut out = Vec::new();
            for (i, e) in self.entries.iter().enumerate().skip(t_count.max(0) as usize) {
                let next = if i + 1 < self.entries.len() { self.entries[i + 1].stream_offset } else { k_end - base };
                let sz = (next - e.stream_offset).max(0) as usize;
                out.push((io::add(base, e.stream_offset), sz));
            }
            return out;
        }
        if self.edit_unit_bytes > 0 {
            let mut out = Vec::new();
            let mut at = io::add(k.value_start, io::mul(t_count, self.edit_unit_bytes));
            let k_end = k.end();
            while io::add(at, self.edit_unit_bytes) <= k_end {
                out.push((at, self.edit_unit_bytes as usize));
                at += self.edit_unit_bytes;
            }
            return out;
        }
        vec![(k.value_start, k.length.max(0) as usize)]
    }

    fn emit_picture(&mut self, t_idx: usize, data: Vec<u8>) {
        let is_anchor = self.anchor == Some(t_idx);
        let t = &mut self.all[t_idx];
        let stored = t.count;
        t.count += 1;
        let fns = t.frame_ns();
        let mut payload = data;
        let mut key = true;
        let mut pts = io::mul(stored, fns);
        match t.codec {
            MxfCodec::Mpeg2 => {
                key = Self::mpeg_key(&payload);
                if !self.presentation.is_empty() && is_anchor && (stored as usize) < self.presentation.len() {
                    pts = io::mul(self.presentation[stored as usize], fns);
                } else if let Some(shown) = t.clock.presentation(&payload, stored) {
                    pts = io::mul(shown, fns);
                }
                if !t.saw_first {
                    if let Some(hdr) = sniff::mpeg_sequence_header(&t.media) {
                        payload = sniff::with_mpeg_sequence_header(payload, &hdr);
                    }
                }
            }
            MxfCodec::Mpeg4 => {
                key = false;
                let mut i = 0usize;
                while i + 4 < payload.len() {
                    if payload[i] == 0 && payload[i + 1] == 0 && payload[i + 2] == 1 && payload[i + 3] == 0xB6 {
                        key = (payload[i + 4] >> 6) == 0;
                        break;
                    }
                    i += 1;
                }
                if !self.presentation.is_empty() && is_anchor && (stored as usize) < self.presentation.len() {
                    pts = io::mul(self.presentation[stored as usize], fns);
                }
            }
            MxfCodec::H264 => {
                let (out, k) = NalFraming::AnnexB(NalCodec::H264).frame(payload, true);
                payload = out;
                key = k;
                if !self.presentation.is_empty() && is_anchor && (stored as usize) < self.presentation.len() {
                    pts = io::mul(self.presentation[stored as usize], fns);
                }
            }
            MxfCodec::Other => {}
        }
        if !self.entries.is_empty() && is_anchor && (stored as usize) < self.entries.len() {
            let fl = self.entries[stored as usize].flags;
            key = fl & 0x80 != 0 || fl & 0x30 == 0;
        }
        t.saw_first = true;
        self.pending.push(Packet {
            track: t.media.number,
            pts_ns: pts,
            duration_ns: Some(fns),
            keyframe: key,
            data: payload,
            dts_ns: Some(io::mul(stored, fns)),
            ..Default::default()
        });
    }

    fn pictures(data: &[u8], codec: MxfCodec, record: Option<&[u8]>) -> Vec<Range<usize>> {
        if codec == MxfCodec::Other {
            return vec![0..data.len()];
        }
        let mut fields = H264Fields::new(if codec == MxfCodec::H264 { record } else { None });
        let mut cuts = vec![0usize];
        let mut saw_picture = false;
        let mut last_field: Option<Field> = None;
        let mut cut_before_field: Option<usize> = None;
        let mut i = 0usize;
        while i + 4 < data.len() {
            if data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 1 {
                i += 1;
                continue;
            }
            let c = data[i + 3];
            let mut header = false;
            let mut picture = false;
            match codec {
                MxfCodec::Mpeg2 => {
                    picture = c == 0x00;
                    header = c == 0xB3 || c == 0xB8;
                }
                MxfCodec::Mpeg4 => {
                    picture = c == 0xB6;
                    header = matches!(c, 0xB0 | 0xB5 | 0xB3) || c <= 0x2F;
                }
                MxfCodec::H264 => {
                    let ty = c & 0x1F;
                    if ty == 7 {
                        fields.add_sps(&data[i + 3..data.len().min(i + 259)]);
                    }
                    if (ty == 1 || ty == 5) && data[i + 4] & 0x80 != 0 {
                        picture = true;
                        let field = fields.field(&data[i + 3..data.len().min(i + 35)]);
                        if let (Some(fld), Some(last)) = (field, last_field) {
                            if fld.pairs(&last) {
                                picture = false;
                                saw_picture = true;
                                if let Some(pending) = cut_before_field {
                                    cuts.retain(|&x| x != pending);
                                }
                                last_field = None;
                            } else {
                                last_field = Some(fld);
                            }
                        } else {
                            last_field = field;
                        }
                        cut_before_field = None;
                    }
                    header = matches!(ty, 6..=9);
                    if header && saw_picture {
                        cut_before_field = Some(if i > 0 && data[i - 1] == 0 { i - 1 } else { i });
                    }
                }
                MxfCodec::Other => {}
            }
            if saw_picture && (header || picture) {
                let cut = if codec == MxfCodec::H264 && i > 0 && data[i - 1] == 0 { i - 1 } else { i };
                if cut > *cuts.last().unwrap() {
                    cuts.push(cut);
                }
                saw_picture = false;
            }
            if picture {
                saw_picture = true;
            }
            i += 3;
        }
        cuts.push(data.len());
        cuts.windows(2).map(|w| w[0]..w[1]).collect()
    }

    fn mpeg_key(data: &[u8]) -> bool {
        let mut i = 0usize;
        while i + 5 < data.len() {
            if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 && data[i + 3] == 0 {
                return ((data[i + 5] >> 3) & 7) == 1;
            }
            i += 1;
        }
        false
    }

    fn unpack_aes3(b: &[u8], channels: i64, bits: i64) -> Vec<u8> {
        if b.len() <= 4 {
            return Vec::new();
        }
        let frames = (b.len() - 4) / 32;
        let wide = bits > 16;
        let ch = (channels.max(0) as usize).min(8);
        let mut out = Vec::with_capacity(frames * ch * if wide { 3 } else { 2 });
        for f in 0..frames {
            for c in 0..ch {
                let at = 4 + f * 32 + c * 4;
                let word = io::u32_le(b, at);
                let sample = (word >> 4) & 0xFF_FFFF;
                if wide {
                    out.push((sample & 0xFF) as u8);
                    out.push(((sample >> 8) & 0xFF) as u8);
                    out.push(((sample >> 16) & 0xFF) as u8);
                } else {
                    out.push(((sample >> 8) & 0xFF) as u8);
                    out.push(((sample >> 16) & 0xFF) as u8);
                }
            }
        }
        out
    }
}

impl Drop for MxfReader {
    fn drop(&mut self) {
        if let Some(idx) = &self.seek_index {
            idx.cancel();
        }
    }
}

impl Reader for MxfReader {
    fn container(&self) -> Container {
        Container::Mxf
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        self.pending.clear();
        self.pending_head = 0;
        self.resume_inside = None;
        for t in &mut self.all {
            t.count = 0;
            t.clock = MpegPictureClock::new();
            t.saw_first = false;
        }
        let Some(a_idx) = self.anchor else {
            self.position = self.first_essence;
            return;
        };
        if ns <= 0 {
            self.position = self.first_essence;
            return;
        }
        let anchor_edit_rate = self.all[a_idx].edit_rate;
        let mut unit: Option<i64> = None;
        let mut offset: Option<i64> = None;
        let target = clamped_i64(ns as f64 / 1e9 * anchor_edit_rate);
        if !self.entries.is_empty() {
            let max_i = self.entries.len() - 1;
            let shown = target.clamp(0, max_i as i64) as usize;
            let mut stored = (shown as isize + self.entries[shown].temporal_offset as isize).clamp(0, max_i as isize) as usize;
            stored = (stored as isize + self.entries[stored].key_frame_offset as isize).clamp(0, max_i as isize) as usize;
            while stored > 0 && self.entries[stored].flags & 0x80 == 0 && self.entries[stored].flags & 0x30 != 0 {
                stored -= 1;
            }
            if let Some(o) = self.file_offset(self.entries[stored].stream_offset) {
                unit = Some(stored as i64);
                offset = Some(o);
            }
        } else if self.edit_unit_bytes > 0 {
            if let Some(o) = self.file_offset(io::mul(target, self.edit_unit_bytes)) {
                unit = Some(target);
                offset = Some(o);
            }
        } else if let Some(point) = self.seek_index.as_ref().and_then(|s| s.point_at_or_before(ns)) {
            unit = Some(point.index);
            offset = Some(point.offset);
        }
        let (Some(unit), Some(offset)) = (unit, offset) else {
            self.position = self.first_essence;
            return;
        };
        if offset >= self.source.size() {
            self.position = self.first_essence;
            return;
        }
        self.position = offset;
        self.resume_inside = None;
        if self.klv(offset).is_none() {
            let mut at = self.first_essence;
            let mut hops = 0usize;
            let file_size = self.source.size();
            while hops < 1_000_000 {
                let Some(k) = self.klv(at).or_else(|| self.sync(at, file_size.min(io::add(at, 1 << 20)))) else { break };
                if k.offset > offset {
                    break;
                }
                hops += 1;
                if k.end() > offset {
                    self.position = k.offset;
                    self.resume_inside = Some(offset);
                    break;
                }
                at = k.end();
            }
        }
        let start_ns = clamped_i64(unit as f64 * 1e9 / anchor_edit_rate);
        for t in &mut self.all {
            t.count = if t.is_video() {
                clamped_i64((start_ns as f64 / 1e9 * t.edit_rate).round())
            } else {
                clamped_i64((start_ns as f64 / 1e9 * t.media.sample_rate).round())
            };
            t.clock = MpegPictureClock::new();
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        let size = self.source.size();
        while self.pending_head >= self.pending.len() {
            self.pending.clear();
            self.pending_head = 0;
            if self.position >= size {
                return None;
            }
            let pos = self.position;
            let k = self.klv(pos).or_else(|| self.sync(pos, size.min(io::add(pos, 1 << 20))))?;
            self.position = k.end();
            if Self::is_essence(&k.key) && k.length > 0 {
                let num = Self::track_number(&k.key);
                if let Some(&idx) = self.by_number.get(&num) {
                    self.read_element(idx, k);
                }
            }
        }
        let p = std::mem::take(&mut self.pending[self.pending_head]);
        self.pending_head += 1;
        Some(p)
    }
}

struct MxfScanner {
    bytes: ForwardBytes,
    start: i64,
    anchor: u32,
    frame_ns: i64,
    offset: i64,
    package_start: i64,
    index: i64,
}

impl MxfScanner {
    fn is_key(b: &[u8]) -> bool {
        let mut i = 0usize;
        while i + 5 < b.len() {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                let c = b[i + 3];
                if c == 0x00 {
                    return ((b[i + 5] >> 3) & 7) == 1;
                }
                if c == 0xB6 {
                    return (b[i + 4] >> 6) == 0;
                }
                if c & 0x80 == 0 && c & 0x1F == 5 {
                    return true;
                }
                if c & 0x80 == 0 && c & 0x1F == 1 {
                    return false;
                }
                i += 3;
            } else {
                i += 1;
            }
        }
        true
    }
}

impl Framer for MxfScanner {
    fn restart(&mut self, point: SeekPoint) {
        self.offset = if point.offset < 0 { self.start } else { point.offset };
        self.package_start = self.offset;
        self.index = if point.offset < 0 { 0 } else { point.index };
    }

    fn next_frame(&mut self) -> Option<Frame> {
        let file_size = self.bytes.size();
        while self.offset + 17 <= file_size {
            let h = self.bytes.bytes(self.offset, 25);
            if h.len() < 17 || h[0] != 0x06 || h[1] != 0x0E {
                return None;
            }
            let (length, used) = if h[16] < 0x80 {
                (h[16] as i64, 1i64)
            } else {
                let n = (h[16] & 0x7F) as usize;
                if !(1..=8).contains(&n) || h.len() < 17 + n {
                    return None;
                }
                let raw = io::be(h, 17, n.min(4));
                let len = if n <= 4 {
                    raw as i64
                } else {
                    let mut v = 0u64;
                    for k in 0..n {
                        v = (v << 8) | h[17 + k] as u64;
                    }
                    v.min(1 << 48) as i64
                };
                (len, 1 + n as i64)
            };
            let here = self.offset;
            let value_start = io::add(here, 16 + used);
            self.offset = io::add(value_start, length);
            let essence = h[4] == 0x01 && h[5] == 0x02 && h[10] == 0x03 && h[11] == 0x01;
            let number = io::u32_be(h, 12);
            if !essence || number != self.anchor {
                continue;
            }
            let head = self.bytes.bytes(value_start, length.clamp(0, 4096) as usize);
            let key = Self::is_key(head);
            let ns = io::mul(self.index, self.frame_ns);
            let point = SeekPoint { offset: self.package_start, ns, index: self.index, aux: 0 };
            self.package_start = self.offset;
            self.index += 1;
            return Some(Frame {
                offset: here,
                size: length.clamp(0, i32::MAX as i64) as usize,
                ns,
                duration_ns: self.frame_ns,
                key,
                point,
                strip: 0,
            });
        }
        None
    }
}
