//! MP4 / ISO BMFF / QuickTime reader (`mp4`, `m4v`, `m4a`, `mov`, `3gp`, fragmented `fmp4`).
//!
//! Reads `moov` (including zlib-compressed `cmov` atoms), edit lists (`elst`), chunked and
//! sample-grouped tables (`stbl` + QuickTime v1 framed audio/PCM runs), fragmented movies
//! (`mvex`/`moof`/`traf`/`trun`), segment indexes (`sidx`, `mfra`/`tfra`), timed text
//! (`tx3g`, `wvtt`, `stpp`), inline parameter set recovery (`avc3`/`hev1`), SEI/Dolby Vision
//! stream signals, and table-derived configuration changes (`stsd` multi-description switches).

use std::collections::{HashMap, HashSet};

use crate::codec::audio_frames::{self, FrameKind};
use crate::codec::inflate::inflate_zlib;
use crate::codec::mp4_text::{self, Tx3gDefaults};
use crate::codec::nal::{self, NalCodec, ParameterSets, SequenceInfo};
use crate::codec::riff::riff_audio;
use crate::codec::signals::{self, StreamSignals};
use crate::codec::truehd::TrueHdMajorSync;
use crate::io::{self, ByteSource, Source};
use crate::media::{
    CAP_FORMAT_CHANGE_INDEX, CAP_KEYFRAME_INDEX, CAP_TRACK_FILTER, Container, FormatChange, Packet,
    Reader, Track, TrackKind,
};

const MAX_SAMPLES: usize = 16 << 20;
const MAX_CHUNKS: usize = 4_000_000;
const MAX_ATOM_BYTES: usize = 512 << 20;

const FOURCC_FTYP: u32 = u32::from_be_bytes(*b"ftyp");
const FOURCC_MOOV: u32 = u32::from_be_bytes(*b"moov");
const FOURCC_CMOV: u32 = u32::from_be_bytes(*b"cmov");
const FOURCC_DCOM: u32 = u32::from_be_bytes(*b"dcom");
const FOURCC_CMVD: u32 = u32::from_be_bytes(*b"cmvd");
const FOURCC_ZLIB: u32 = u32::from_be_bytes(*b"zlib");
const FOURCC_MVHD: u32 = u32::from_be_bytes(*b"mvhd");
const FOURCC_TRAK: u32 = u32::from_be_bytes(*b"trak");
const FOURCC_TKHD: u32 = u32::from_be_bytes(*b"tkhd");
const FOURCC_EDTS: u32 = u32::from_be_bytes(*b"edts");
const FOURCC_ELST: u32 = u32::from_be_bytes(*b"elst");
const FOURCC_MDIA: u32 = u32::from_be_bytes(*b"mdia");
const FOURCC_MDHD: u32 = u32::from_be_bytes(*b"mdhd");
const FOURCC_HDLR: u32 = u32::from_be_bytes(*b"hdlr");
const FOURCC_MINF: u32 = u32::from_be_bytes(*b"minf");
const FOURCC_STBL: u32 = u32::from_be_bytes(*b"stbl");
const FOURCC_STSD: u32 = u32::from_be_bytes(*b"stsd");
const FOURCC_STTS: u32 = u32::from_be_bytes(*b"stts");
const FOURCC_CTTS: u32 = u32::from_be_bytes(*b"ctts");
const FOURCC_STSC: u32 = u32::from_be_bytes(*b"stsc");
const FOURCC_STSZ: u32 = u32::from_be_bytes(*b"stsz");
const FOURCC_STZ2: u32 = u32::from_be_bytes(*b"stz2");
const FOURCC_STCO: u32 = u32::from_be_bytes(*b"stco");
const FOURCC_CO64: u32 = u32::from_be_bytes(*b"co64");
const FOURCC_STSS: u32 = u32::from_be_bytes(*b"stss");
const FOURCC_SGPD: u32 = u32::from_be_bytes(*b"sgpd");
const FOURCC_MVEX: u32 = u32::from_be_bytes(*b"mvex");
const FOURCC_MEHD: u32 = u32::from_be_bytes(*b"mehd");
const FOURCC_TREX: u32 = u32::from_be_bytes(*b"trex");
const FOURCC_SIDX: u32 = u32::from_be_bytes(*b"sidx");
const FOURCC_MOOF: u32 = u32::from_be_bytes(*b"moof");
const FOURCC_TRAF: u32 = u32::from_be_bytes(*b"traf");
const FOURCC_TFHD: u32 = u32::from_be_bytes(*b"tfhd");
const FOURCC_TFDT: u32 = u32::from_be_bytes(*b"tfdt");
const FOURCC_TRUN: u32 = u32::from_be_bytes(*b"trun");
const FOURCC_MFRA: u32 = u32::from_be_bytes(*b"mfra");
const FOURCC_TFRA: u32 = u32::from_be_bytes(*b"tfra");

#[inline]
fn ticks_ns(ticks: i64, timescale: i64) -> i64 {
    let s = timescale.max(1);
    (ticks / s)
        .saturating_mul(1_000_000_000)
        .saturating_add((ticks % s).saturating_mul(1_000_000_000) / s)
}

#[inline]
fn ns_to_ticks(ns: i64, timescale: i64) -> i64 {
    let s = timescale.max(1);
    (ns / 1_000_000_000)
        .saturating_mul(s)
        .saturating_add((ns % 1_000_000_000).saturating_mul(s) / 1_000_000_000)
}

#[inline]
fn mul_div_i64(a: i64, b: i64, c: i64) -> i64 {
    let d = c.max(1) as i128;
    ((a as i128 * b as i128) / d).clamp(i64::MIN as i128, i64::MAX as i128) as i64
}

#[inline]
fn u64_clamped(b: &[u8], i: usize) -> i64 {
    let raw = u64::from_be_bytes(b[i..i + 8].try_into().unwrap_or([0; 8])) as i64;
    raw.clamp(-(1i64 << 48), 1i64 << 48)
}

#[inline]
fn box_fits(b: &[u8]) -> bool {
    if b.len() < 8 {
        return b.is_empty();
    }
    let size = io::u32_be(b, 0) as usize;
    size >= 8 && size <= b.len() && b[4..8].iter().all(|&c| (0x20..0x7F).contains(&c))
}

fn fourcc_string(fourcc: [u8; 4]) -> String {
    fourcc
        .iter()
        .map(|&b| if b == 0 { ' ' } else { b as char })
        .collect()
}

struct BoxHeader {
    kind: u32,
    start: i64,
    payload: i64,
    end: i64,
}

fn read_box_from_source(source: &dyn ByteSource, at: i64, limit: i64) -> Option<BoxHeader> {
    if at < 0 || limit - at < 8 {
        return None;
    }
    let h = source.read(at, (limit - at).min(16) as usize)?;
    if h.len() < 8 {
        return None;
    }
    let size32 = io::u32_be(&h, 0) as i64;
    let kind = io::u32_be(&h, 4);
    let (size, hdr_len) = if size32 == 1 {
        if h.len() < 16 {
            return None;
        }
        let s = u64_clamped(&h, 8);
        (s, 16i64)
    } else if size32 == 0 {
        (limit - at, 8i64)
    } else {
        (size32, 8i64)
    };
    if size < hdr_len {
        return None;
    }
    let end = at.saturating_add(size);
    if end > limit {
        return None;
    }
    Some(BoxHeader { kind, start: at, payload: at + hdr_len, end })
}

#[derive(Clone, Copy)]
struct MemBox<'a> {
    kind: u32,
    body: &'a [u8],
}

struct BoxIter<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> BoxIter<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }
}

impl<'a> Iterator for BoxIter<'a> {
    type Item = MemBox<'a>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.pos + 8 > self.data.len() {
            return None;
        }
        let rem = self.data.len() - self.pos;
        let size32 = io::u32_be(self.data, self.pos) as usize;
        let kind = io::u32_be(self.data, self.pos + 4);
        let (size, hdr) = if size32 == 1 {
            if rem < 16 || io::u32_be(self.data, self.pos + 8) != 0 {
                return None;
            }
            (io::u32_be(self.data, self.pos + 12) as usize, 16usize)
        } else if size32 == 0 {
            (rem, 8usize)
        } else {
            (size32, 8usize)
        };
        if size < hdr || size > rem {
            return None;
        }
        let body = &self.data[self.pos + hdr..self.pos + size];
        self.pos += size;
        Some(MemBox { kind, body })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TextFormat {
    None,
    Tx3g,
    Wvtt,
    Ttml,
}

#[derive(Clone)]
struct SampleDesc {
    track: Track,
    text_format: TextFormat,
    tx3g_defaults: Option<Tx3gDefaults>,
}

#[derive(Clone, Copy)]
struct EditEntry {
    duration: i64,
    media_time: i64,
}

#[derive(Clone)]
struct MovieTableBackup {
    offsets: Vec<i64>,
    sizes: Vec<u32>,
    dts: Vec<i64>,
    cts: Vec<i32>,
    syncs: Vec<usize>,
    all_sync: bool,
    last_duration: i64,
    desc_index: Vec<u8>,
}

struct TrackState {
    id: i64,
    enabled: bool,
    timescale: i64,
    kind: TrackKind,
    media_time: i64,
    empty_ns: i64,
    is_pcm: bool,
    framed_sound: Option<(usize, usize)>, // (frames_per_packet, bytes_per_frame)
    roll: usize,
    descriptions: Vec<SampleDesc>,
    desc_index: Vec<u8>, // 0-based index when descriptions.len() > 1
    last_desc: usize,
    edits: Vec<EditEntry>,
    // Compact parallel sample arrays.
    offsets: Vec<i64>,
    sizes: Vec<u32>,
    dts: Vec<i64>,
    cts: Vec<i32>,
    syncs: Vec<usize>, // sorted ascending when !all_sync
    all_sync: bool,
    decode_only: Vec<bool>,
    kept_ns: HashMap<usize, i64>,
    last_duration: i64,
    next: usize,
    // Fragmented support (`trex` + `moof` accumulation).
    default_desc: usize, // 1-based from trex
    default_duration: u32,
    default_size: u32,
    default_flags: u32,
    decode_end: i64,
    movie_table: Option<MovieTableBackup>,
}

impl TrackState {
    fn new(id: i64, enabled: bool) -> Self {
        Self {
            id,
            enabled,
            timescale: 1,
            kind: TrackKind::Other,
            media_time: 0,
            empty_ns: 0,
            is_pcm: false,
            framed_sound: None,
            roll: 0,
            descriptions: Vec::new(),
            desc_index: Vec::new(),
            last_desc: 0,
            edits: Vec::new(),
            offsets: Vec::new(),
            sizes: Vec::new(),
            dts: Vec::new(),
            cts: Vec::new(),
            syncs: Vec::new(),
            all_sync: true,
            decode_only: Vec::new(),
            kept_ns: HashMap::new(),
            last_duration: 0,
            next: 0,
            default_desc: 1,
            default_duration: 0,
            default_size: 0,
            default_flags: 0,
            decode_end: 0,
            movie_table: None,
        }
    }

    #[inline]
    fn count(&self) -> usize {
        self.offsets.len()
    }

    #[inline]
    fn ns(&self, t: i64) -> i64 {
        ticks_ns(t, self.timescale)
    }

    #[inline]
    fn units(&self, ns: i64) -> i64 {
        ns_to_ticks(ns, self.timescale)
    }

    #[inline]
    fn pts_ticks(&self, i: usize) -> i64 {
        let c = self.cts.get(i).copied().unwrap_or(0) as i64;
        self.dts[i].saturating_add(c)
    }

    #[inline]
    fn pts_ns(&self, i: usize) -> i64 {
        let t = self.pts_ticks(i).saturating_sub(self.media_time);
        io::add(self.ns(t), self.empty_ns)
    }

    #[inline]
    fn dts_ns(&self, i: usize) -> i64 {
        let t = self.dts[i].saturating_sub(self.media_time);
        io::add(self.ns(t), self.empty_ns)
    }

    #[inline]
    fn timeline_ns(&self, t: i64) -> i64 {
        io::add(self.ns(t.saturating_sub(self.media_time)), self.empty_ns)
    }

    #[inline]
    fn sample_duration(&self, i: usize) -> i64 {
        if i + 1 < self.dts.len() {
            self.dts[i + 1].saturating_sub(self.dts[i])
        } else {
            self.last_duration
        }
    }

    fn is_sync(&self, i: usize) -> bool {
        self.all_sync || self.syncs.binary_search(&i).is_ok()
    }

    fn sync_at_or_before(&self, i: usize) -> usize {
        if self.all_sync {
            return i;
        }
        let pos = self.syncs.partition_point(|&s| s <= i);
        if pos > 0 { self.syncs[pos - 1] } else { 0 }
    }

    /// Index of last sample whose decode time is `<= t`, or `None` if all are greater.
    fn last_sample_at_or_before(&self, t: i64) -> Option<usize> {
        let pos = self.dts.partition_point(|&d| d <= t);
        pos.checked_sub(1)
    }

    fn clear_samples(&mut self) {
        self.offsets.clear();
        self.sizes.clear();
        self.dts.clear();
        self.cts.clear();
        self.syncs.clear();
        self.desc_index.clear();
        self.decode_only.clear();
        self.kept_ns.clear();
        self.all_sync = true;
        self.next = 0;
    }

    fn restore_movie_table(&mut self) -> bool {
        let Some(m) = self.movie_table.clone() else {
            return false;
        };
        self.offsets = m.offsets;
        self.sizes = m.sizes;
        self.dts = m.dts;
        self.cts = m.cts;
        self.syncs = m.syncs;
        self.all_sync = m.all_sync;
        self.last_duration = m.last_duration;
        self.desc_index = m.desc_index;
        self.decode_only.clear();
        self.kept_ns.clear();
        self.next = 0;
        self.decode_end = self.dts.last().copied().unwrap_or(0).saturating_add(self.last_duration);
        true
    }
}

pub struct Mp4Reader {
    source: Source,
    tracks: Vec<Track>,
    reading: Vec<TrackState>,
    duration_ns: i64,
    is_quicktime: bool,
    filter: Option<HashSet<i64>>,
    pending: Vec<Packet>,
    pending_head: usize,
    // Fragmented state:
    fragmented: bool,
    file_size: i64,
    first_fragment: i64,
    next_box: i64,
    fragment_index: Vec<(i64, i64)>, // (moof_offset, time_ns)
    seek_video_offset: Option<i64>,
    seek_others_ns: Option<i64>,
    await_video_sync: bool,
}

impl Mp4Reader {
    pub fn open(source: Source) -> Option<Self> {
        let size = source.size();
        if size < 8 {
            return None;
        }
        let head = source.read(0, size.min(64) as usize)?;
        if head.len() < 8 {
            return None;
        }
        let first_kind = &head[4..8];
        let known_first = matches!(
            first_kind,
            b"ftyp" | b"moov" | b"mdat" | b"free" | b"skip" | b"wide" | b"pnot" | b"uuid" | b"styp"
                | b"sidx" | b"moof" | b"junk" | b"pict"
        );
        if !known_first {
            return None;
        }

        let mut at = 0i64;
        let mut boxes = 0usize;
        let mut saw_ftyp = false;
        let mut is_quicktime = false;
        let mut moov_data: Option<Vec<u8>> = None;
        let mut first_fragment = 0i64;
        let mut fragment_index: Vec<(i64, i64)> = Vec::new();
        let mut duration_ns = 0i64;

        while at + 8 <= size && boxes < 100_000 {
            boxes += 1;
            let Some(h) = read_box_from_source(source.as_ref(), at, size) else {
                break;
            };
            let body_len = (h.end - h.payload).max(0) as usize;
            let full_len = (h.end - h.start).max(0) as usize;
            match h.kind {
                FOURCC_FTYP => {
                    saw_ftyp = true;
                    if let Some(brand) = source.read(h.payload, 4) {
                        is_quicktime = brand.as_slice() == b"qt  ";
                    }
                }
                FOURCC_MOOV if moov_data.is_none() => {
                    if body_len < MAX_ATOM_BYTES {
                        if let Some(full) = source.read(h.start, full_len) {
                            moov_data = unpack_moov(&full);
                        }
                    } else {
                        return None;
                    }
                }
                FOURCC_MOOF => {
                    if first_fragment == 0 {
                        first_fragment = h.start;
                    }
                }
                FOURCC_SIDX => {
                    if fragment_index.is_empty() && full_len < (16 << 20) {
                        if let Some(full) = source.read(h.start, full_len) {
                            read_sidx(source.as_ref(), &full, h.end, 0, &mut fragment_index, &mut duration_ns);
                        }
                    }
                }
                _ => {}
            }
            if moov_data.is_some() && (first_fragment != 0 || h.end >= size) {
                if h.end > at {
                    at = h.end;
                }
                break;
            }
            if moov_data.is_some()
                && !matches!(
                    &h.kind.to_be_bytes(),
                    b"moov" | b"free" | b"skip" | b"sidx" | b"moof" | b"uuid" | b"udta" | b"meta"
                )
            {
                break;
            }
            if h.end <= at {
                break;
            }
            at = h.end;
        }
        if !saw_ftyp {
            is_quicktime = true;
        }
        let moov_body = moov_data?;
        if first_fragment == 0 {
            first_fragment = at;
        }

        let mut reader = Mp4Reader {
            source,
            tracks: Vec::new(),
            reading: Vec::new(),
            duration_ns,
            is_quicktime,
            filter: None,
            pending: Vec::new(),
            pending_head: 0,
            fragmented: false,
            file_size: size,
            first_fragment,
            next_box: first_fragment,
            fragment_index,
            seek_video_offset: None,
            seek_others_ns: None,
            await_video_sync: false,
        };

        reader.parse_moov(&moov_body)?;
        reader.reading.retain(|t| t.kind != TrackKind::Other && !t.descriptions.is_empty());
        if reader.reading.is_empty() {
            return None;
        }

        if reader.fragmented {
            for t in &mut reader.reading {
                if t.count() > 0 {
                    t.movie_table = Some(MovieTableBackup {
                        offsets: t.offsets.clone(),
                        sizes: t.sizes.clone(),
                        dts: t.dts.clone(),
                        cts: t.cts.clone(),
                        syncs: t.syncs.clone(),
                        all_sync: t.all_sync,
                        last_duration: t.last_duration,
                        desc_index: t.desc_index.clone(),
                    });
                    t.decode_end = t.dts.last().copied().unwrap_or(0).saturating_add(t.last_duration);
                }
            }
            reader.build_fragment_index();
            reader.next_box = reader.first_fragment;
            if !reader.reading.iter().any(|t| t.movie_table.is_some()) {
                let _ = reader.load_fragment();
            }
        }

        reader.finish_tracks();
        reader.assign_default_tracks();
        reader.reading.sort_by_key(|t| t.id);
        reader.tracks = reader
            .reading
            .iter()
            .filter_map(|t| t.descriptions.first().map(|d| d.track.clone()))
            .collect();

        if reader.fragmented {
            reader.seek(0, None);
        } else {
            for t in &mut reader.reading {
                t.next = 0;
                if t.count() > 0 {
                    let end = io::add(t.pts_ns(t.count() - 1), t.ns(t.last_duration));
                    reader.duration_ns = reader.duration_ns.max(end);
                }
            }
        }

        Some(reader)
    }

    fn parse_moov(&mut self, moov_body: &[u8]) -> Option<()> {
        let mut movie_scale = 1i64;
        let mut trex_defaults: HashMap<i64, (usize, u32, u32, u32)> = HashMap::new();
        let mut mehd_ns = 0i64;

        for b in BoxIter::new(moov_body) {
            if b.kind == FOURCC_MVHD && b.body.len() >= 20 {
                let v = b.body[0];
                let scale = if v == 1 {
                    if b.body.len() < 32 { continue; }
                    io::u32_be(b.body, 20) as i64
                } else {
                    io::u32_be(b.body, 12) as i64
                };
                movie_scale = scale.max(1);
                let dur = if v == 1 {
                    u64_clamped(b.body, 24)
                } else {
                    io::u32_be(b.body, 16) as i64
                };
                if dur > 0 && (v == 1 || (dur as u32) != u32::MAX) {
                    self.duration_ns = self.duration_ns.max(mul_div_i64(dur, 1_000_000_000, movie_scale));
                }
            } else if b.kind == FOURCC_MVEX {
                self.fragmented = true;
                for mb in BoxIter::new(b.body) {
                    if mb.kind == FOURCC_MEHD && mb.body.len() >= 8 {
                        let d = if mb.body[0] == 1 && mb.body.len() >= 12 {
                            u64_clamped(mb.body, 4)
                        } else {
                            io::u32_be(mb.body, 4) as i64
                        };
                        if d > 0 {
                            mehd_ns = mehd_ns.max(mul_div_i64(d, 1_000_000_000, movie_scale));
                        }
                    } else if mb.kind == FOURCC_TREX && mb.body.len() >= 24 {
                        let tid = io::u32_be(mb.body, 4) as i64;
                        let desc = io::u32_be(mb.body, 8).max(1) as usize;
                        let d_dur = io::u32_be(mb.body, 12);
                        let d_sz = io::u32_be(mb.body, 16);
                        let d_flags = io::u32_be(mb.body, 20);
                        trex_defaults.insert(tid, (desc, d_dur, d_sz, d_flags));
                    }
                }
            }
        }
        if mehd_ns > 0 {
            self.duration_ns = self.duration_ns.max(mehd_ns);
        }

        for b in BoxIter::new(moov_body) {
            if b.kind == FOURCC_TRAK {
                if let Some(mut t) = parse_track(b.body, movie_scale, self.is_quicktime, self.source.as_ref()) {
                    if let Some(&(desc, dd, ds, df)) = trex_defaults.get(&t.id) {
                        t.default_desc = desc;
                        t.default_duration = dd;
                        t.default_size = ds;
                        t.default_flags = df;
                    }
                    self.reading.push(t);
                }
            }
        }

        (!self.reading.is_empty()).then_some(())
    }

    fn finish_tracks(&mut self) {
        for t in &mut self.reading {
            if t.count() == 0 {
                continue;
            }
            let Some(d0) = t.descriptions.first() else { continue };
            let mut m = d0.track.clone();
            match m.codec_id.as_str() {
                "A_DTS" | "A_AC3" | "A_EAC3" | "A_MPEG/L3" => {
                    let kind = match m.codec_id.as_str() {
                        "A_DTS" => FrameKind::Dts,
                        "A_MPEG/L3" => FrameKind::Mpeg,
                        _ => FrameKind::Ac3,
                    };
                    let lim = (t.sizes[0] as usize).min(1 << 20);
                    if lim > 0 {
                        if let Some(data) = self.source.read(t.offsets[0], lim) {
                            if let Some(h) = audio_frames::frame_header(kind, &data) {
                                m.sample_rate = h.sample_rate;
                                m.channels = h.channels;
                                if kind == FrameKind::Mpeg {
                                    m.codec_id = h.codec_id;
                                }
                            }
                        }
                    }
                }
                "A_TRUEHD" => {
                    for k in 0..t.count().min(64) {
                        let lim = (t.sizes[k] as usize).min(64);
                        if lim < 32 {
                            continue;
                        }
                        if let Some(data) = self.source.read(t.offsets[k], lim) {
                            if let Some(major) = TrueHdMajorSync::parse(&data, 4) {
                                m.sample_rate = major.sample_rate as f64;
                                m.channels = major.best_channels().min(8);
                                break;
                            }
                        }
                    }
                }
                nal::H264_ID | nal::HEVC_ID => {
                    let codec = if m.codec_id == nal::H264_ID { NalCodec::H264 } else { NalCodec::Hevc };
                    let key_idx = if t.all_sync { 0 } else { t.syncs.first().copied().unwrap_or(0) };
                    if key_idx < t.count() {
                        let lim = (t.sizes[key_idx] as usize).min(4 << 20);
                        if let Some(data) = self.source.read(t.offsets[key_idx], lim) {
                            let length_size = m
                                .codec_private
                                .as_deref()
                                .map(|r| nal::length_size(r, codec))
                                .unwrap_or(4);
                            let has_psets = m
                                .codec_private
                                .as_deref()
                                .is_some_and(|r| !nal::record_parameter_sets(r, codec).is_empty());
                            if !has_psets {
                                let units = nal::length_prefixed_units(&data, length_size);
                                let mut sets = ParameterSets::new(codec);
                                sets.collect(&data, &units);
                                if let Some(mut record) = sets.record() {
                                    let at = if codec == NalCodec::H264 { 4 } else { 21 };
                                    if at < record.len() {
                                        record[at] = (record[at] & 0xFC) | ((length_size as u8).saturating_sub(1) & 3);
                                    }
                                    m.codec_private = Some(record);
                                    if let Some(info) = sets.info() {
                                        apply_seq_info_preserving_colour(&mut m, &info);
                                    }
                                }
                            }
                            if m.colour.primaries.is_none() {
                                if let Some(info) = SequenceInfo::from_record(&m.codec_id, m.codec_private.as_deref()) {
                                    let mut shaped = m.clone();
                                    info.apply(&mut shaped);
                                    m.colour = shaped.colour;
                                    if m.display_width.is_none() {
                                        m.display_width = shaped.display_width;
                                        m.display_height = shaped.display_height;
                                    }
                                }
                            }
                            let mut sigs = StreamSignals::default();
                            sigs.scan_frame(&data, length_size, codec, true);
                            sigs.apply(&mut m);
                        }
                    }
                }
                _ => {}
            }

            if m.kind == TrackKind::Video && m.default_duration_ns.is_none() && t.count() > 1 {
                let mut counts: HashMap<i64, usize> = HashMap::new();
                for k in 0..(t.count() - 1).min(500) {
                    let delta = t.dts[k + 1] - t.dts[k];
                    *counts.entry(delta).or_insert(0) += 1;
                }
                if let Some((&delta, _)) = counts.iter().max_by_key(|&(_, &c)| c) {
                    if delta > 0 {
                        m.default_duration_ns = Some(t.ns(delta));
                    }
                }
            }

            t.descriptions[0].track = m;
        }
    }

    fn assign_default_tracks(&mut self) {
        self.reading.sort_by_key(|t| t.id);
        let mut video_seen = false;
        let mut audio_seen = false;
        for t in &mut self.reading {
            let def = match t.kind {
                TrackKind::Video => {
                    let d = !video_seen && t.enabled;
                    video_seen = video_seen || d;
                    d
                }
                TrackKind::Audio => {
                    let d = !audio_seen && t.enabled;
                    audio_seen = audio_seen || d;
                    d
                }
                TrackKind::Subtitle | TrackKind::Other => false,
            };
            for d in &mut t.descriptions {
                d.track.is_default = def;
            }
        }
        if !video_seen {
            if let Some(t) = self.reading.iter_mut().find(|t| t.kind == TrackKind::Video) {
                for d in &mut t.descriptions {
                    d.track.is_default = true;
                }
            }
        }
        if !audio_seen {
            if let Some(t) = self.reading.iter_mut().find(|t| t.kind == TrackKind::Audio) {
                for d in &mut t.descriptions {
                    d.track.is_default = true;
                }
            }
        }
    }

    fn load_fragment(&mut self) -> bool {
        let mut at = self.next_box;
        let mut hops = 0usize;
        while at + 8 <= self.file_size && hops < 10_000 {
            hops += 1;
            let Some(h) = read_box_from_source(self.source.as_ref(), at, self.file_size) else {
                break;
            };
            let full_len = (h.end - h.start).max(0) as usize;
            if h.kind == FOURCC_MOOF {
                if full_len < (64 << 20) {
                    if let Some(data) = self.source.read(at, full_len) {
                        for t in &mut self.reading {
                            t.clear_samples();
                        }
                        parse_fragment(&data, at, true, &mut self.reading);
                        self.next_box = h.end;
                        return true;
                    }
                }
                return false;
            }
            if h.end <= at {
                break;
            }
            at = h.end;
        }
        self.next_box = self.file_size;
        false
    }

    fn build_fragment_index(&mut self) {
        let main_idx = self
            .reading
            .iter()
            .position(|t| t.kind == TrackKind::Video)
            .or_else(|| (!self.reading.is_empty()).then_some(0));
        let Some(main_i) = main_idx else { return };
        let main_id = self.reading[main_i].id;

        if self.fragment_index.is_empty() {
            read_mfra(self.source.as_ref(), self.file_size, &self.reading[main_i], &mut self.fragment_index);
        }
        if self.fragment_index.is_empty() {
            let mut at = self.first_fragment;
            let mut hops = 0usize;
            while at + 8 <= self.file_size && hops < 200_000 {
                hops += 1;
                let Some(h) = read_box_from_source(self.source.as_ref(), at, self.file_size) else {
                    break;
                };
                let full_len = (h.end - h.start).max(0) as usize;
                if h.kind == FOURCC_MOOF && full_len < (64 << 20) {
                    if let Some(data) = self.source.read(at, full_len) {
                        let spans = parse_fragment(&data, at, false, &mut self.reading);
                        if let Some(&(first_dec, last_dec)) = spans.get(&main_id) {
                            let t = &self.reading[main_i];
                            self.fragment_index.push((at, t.timeline_ns(first_dec)));
                            self.duration_ns = self.duration_ns.max(t.timeline_ns(last_dec));
                        }
                    }
                }
                if h.end <= at {
                    break;
                }
                at = h.end;
            }
        }
        self.fragment_index.sort_by_key(|x| x.1);

        if self.duration_ns == 0 {
            if let Some(&(last_off, _)) = self.fragment_index.last() {
                if let Some(h) = read_box_from_source(self.source.as_ref(), last_off, self.file_size) {
                    let full_len = (h.end - h.start).max(0) as usize;
                    if h.kind == FOURCC_MOOF && full_len < (64 << 20) {
                        if let Some(data) = self.source.read(last_off, full_len) {
                            let spans = parse_fragment(&data, last_off, false, &mut self.reading);
                            if let Some(&(_, last_dec)) = spans.get(&main_id) {
                                self.duration_ns = self.reading[main_i].timeline_ns(last_dec);
                            }
                        }
                    }
                }
            }
        }
    }

    fn skip_after_seek(&mut self, track_idx: usize, i: usize) -> bool {
        let t = &self.reading[track_idx];
        let is_def_vid = t.kind == TrackKind::Video
            && t.descriptions.first().is_some_and(|d| d.track.is_default);
        if is_def_vid {
            if let Some(floor) = self.seek_video_offset {
                if t.offsets[i] < floor {
                    return true;
                }
            }
            if self.await_video_sync {
                if !t.is_sync(i) {
                    return true;
                }
                self.await_video_sync = false;
            }
            return false;
        }
        if let Some(floor) = self.seek_others_ns {
            return t.dts_ns(i) < floor;
        }
        false
    }

    fn read_track_next(&mut self, ti: usize) {
        let i = self.reading[ti].next;
        let mut count = 1usize;
        let mut size = self.reading[ti].sizes[i] as i64;
        if self.reading[ti].is_pcm {
            let n = self.reading[ti].count();
            while i + count < n
                && count < 4096
                && size < 32_768
                && self.reading[ti].offsets[i + count] == self.reading[ti].offsets[i] + size
            {
                size += self.reading[ti].sizes[i + count] as i64;
                count += 1;
            }
        }
        self.reading[ti].next += count;

        if self.fragmented && self.skip_after_seek(ti, i) {
            return;
        }
        if size <= 0 || size >= (256 << 20) {
            return;
        }
        let offset = self.reading[ti].offsets[i];
        let Some(data) = self.source.read(offset, size as usize) else {
            return;
        };

        let t = &mut self.reading[ti];
        let mut dur_ticks = 0i64;
        for k in i..(i + count) {
            dur_ticks = dur_ticks.saturating_add(t.sample_duration(k));
        }
        let pts_ns = t.pts_ns(i);
        let dts_ns = t.dts_ns(i);
        let duration_ns = t.ns(dur_ticks);
        let is_text = t
            .descriptions
            .first()
            .is_some_and(|d| d.text_format != TextFormat::None);

        let desc_idx = if !t.desc_index.is_empty() && i < t.desc_index.len() {
            t.desc_index[i] as usize
        } else {
            0
        };
        let format = if desc_idx != t.last_desc && desc_idx < t.descriptions.len() {
            t.last_desc = desc_idx;
            Some(Box::new(t.descriptions[desc_idx].track.clone()))
        } else {
            None
        };

        if is_text {
            let fmt = t.descriptions[0].text_format;
            let tx3g_def = t.descriptions[0].tx3g_defaults.clone();
            let tid = t.id;
            match fmt {
                TextFormat::Tx3g => {
                    let s = mp4_text::tx3g(&data, tx3g_def.as_ref());
                    if !s.is_empty() {
                        self.pending.push(Packet {
                            track: tid,
                            pts_ns,
                            duration_ns: (duration_ns > 0).then_some(duration_ns),
                            dts_ns: None,
                            discard_padding_ns: 0,
                            trim_before_ns: None,
                            stated_duration: None,
                            keyframe: true,
                            decode_only: false,
                            data: s.into_bytes(),
                            format: None,
                        });
                    }
                }
                TextFormat::Wvtt => {
                    for s in mp4_text::wvtt(&data) {
                        if !s.is_empty() {
                            self.pending.push(Packet {
                                track: tid,
                                pts_ns,
                                duration_ns: (duration_ns > 0).then_some(duration_ns),
                                dts_ns: None,
                                discard_padding_ns: 0,
                                trim_before_ns: None,
                                stated_duration: None,
                                keyframe: true,
                                decode_only: false,
                                data: s.into_bytes(),
                                format: None,
                            });
                        }
                    }
                }
                TextFormat::Ttml => {
                    let xml = String::from_utf8_lossy(&data);
                    for (start, end, line) in mp4_text::ttml_sample(&xml, pts_ns, io::add(pts_ns, duration_ns)) {
                        if !line.is_empty() {
                            let d = end - start;
                            self.pending.push(Packet {
                                track: tid,
                                pts_ns: start,
                                duration_ns: (d > 0).then_some(d),
                                dts_ns: None,
                                discard_padding_ns: 0,
                                trim_before_ns: None,
                                stated_duration: None,
                                keyframe: true,
                                decode_only: false,
                                data: line.into_bytes(),
                                format: None,
                            });
                        }
                    }
                }
                TextFormat::None => {}
            }
            return;
        }

        let mut key = t.is_sync(i);
        if key && t.all_sync && t.descriptions.first().is_some_and(|d| d.track.codec_id == "V_VC1") {
            key = vc1_random_access(&data);
        }
        let decode_only = i < t.decode_only.len() && t.decode_only[i];
        let stated_duration = t.kept_ns.get(&i).map(|&kept| (kept, 0));

        self.pending.push(Packet {
            track: t.id,
            pts_ns,
            duration_ns: Some(duration_ns),
            dts_ns: Some(dts_ns),
            discard_padding_ns: 0,
            trim_before_ns: None,
            stated_duration,
            keyframe: key,
            decode_only,
            data,
            format,
        });
    }

    fn seek_fragmented(&mut self, ns: i64, anchor_idx: Option<usize>) {
        self.seek_video_offset = None;
        self.seek_others_ns = None;
        self.await_video_sync = anchor_idx.is_some_and(|idx| self.reading[idx].kind == TrackKind::Video);
        let before_fragments = self.fragment_index.first().is_none_or(|f| ns < f.1);
        let has_movie_table = self.reading.iter().any(|t| t.movie_table.is_some());
        if ns <= 0 || self.fragment_index.is_empty() || (before_fragments && has_movie_table) {
            self.next_box = self.first_fragment;
            for t in &mut self.reading {
                t.clear_samples();
                if !t.restore_movie_table() {
                    t.decode_end = 0;
                }
            }
            return;
        }
        let k = self
            .fragment_index
            .iter()
            .rposition(|&(_, fns)| fns <= ns)
            .unwrap_or(0);
        self.next_box = self.fragment_index[k.saturating_sub(1)].0;
        self.seek_video_offset = Some(self.fragment_index[k].0);
        self.seek_others_ns = Some(self.fragment_index[k].1 - 500_000_000);
        for t in &mut self.reading {
            t.clear_samples();
        }
    }
}

impl Reader for Mp4Reader {
    fn container(&self) -> Container {
        Container::Mp4
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn capabilities(&self) -> u32 {
        CAP_KEYFRAME_INDEX | CAP_TRACK_FILTER | CAP_FORMAT_CHANGE_INDEX
    }

    fn set_track_filter(&mut self, tracks: Option<HashSet<i64>>) {
        self.filter = tracks;
    }

    fn keyframe_times_ns(&mut self, track: i64) -> Option<Vec<i64>> {
        if self.fragmented {
            return Some(Vec::new());
        }
        let Some(t) = self.reading.iter().find(|t| t.id == track) else {
            return Some(Vec::new());
        };
        if t.kind != TrackKind::Video || t.count() == 0 {
            return Some(Vec::new());
        }
        let mut out: Vec<i64> = if t.all_sync {
            (0..t.count()).map(|i| t.pts_ns(i)).filter(|&ns| ns >= 0).collect()
        } else {
            t.syncs
                .iter()
                .filter(|&&i| i < t.count())
                .map(|&i| t.pts_ns(i))
                .filter(|&ns| ns >= 0)
                .collect()
        };
        out.sort_unstable();
        out.dedup();
        Some(out)
    }

    fn format_changes(&mut self, video_track: i64, audio_tracks: &[i64]) -> Vec<FormatChange> {
        if self.fragmented {
            return Vec::new();
        }
        let Some(v) = self.reading.iter().find(|t| t.id == video_track) else {
            return Vec::new();
        };
        if v.count() == 0 {
            return Vec::new();
        }

        let keyframe_at_or_after = |ns: i64| -> Option<i64> {
            let mut best: Option<i64> = None;
            if v.all_sync {
                for i in 0..v.count() {
                    let t = v.pts_ns(i);
                    if t >= ns && best.is_none_or(|b| t < b) {
                        best = Some(t);
                    }
                }
            } else {
                for &i in &v.syncs {
                    if i < v.count() {
                        let t = v.pts_ns(i);
                        if t >= ns && best.is_none_or(|b| t < b) {
                            best = Some(t);
                        }
                    }
                }
            }
            best
        };

        let mut starts: HashMap<i64, (Option<Track>, Vec<(i64, Track)>)> = HashMap::new();
        if !v.desc_index.is_empty() {
            let mut last = v.desc_index[0] as usize;
            let limit = v.desc_index.len().min(v.count());
            for i in 1..limit {
                let d = v.desc_index[i] as usize;
                if d != last && d < v.descriptions.len() {
                    if let Some(at) = keyframe_at_or_after(v.pts_ns(i)) {
                        let entry = starts.entry(at).or_insert_with(|| (None, Vec::new()));
                        entry.0 = Some(v.descriptions[d].track.clone());
                    }
                }
                last = d;
            }
        }
        for &aid in audio_tracks {
            let Some(a) = self.reading.iter().find(|t| t.id == aid) else { continue };
            if a.desc_index.is_empty() {
                continue;
            }
            let mut last = a.desc_index[0] as usize;
            let limit = a.desc_index.len().min(a.count());
            for i in 1..limit {
                let d = a.desc_index[i] as usize;
                if d != last && d < a.descriptions.len() {
                    if let Some(at) = keyframe_at_or_after(a.pts_ns(i)) {
                        let entry = starts.entry(at).or_insert_with(|| (None, Vec::new()));
                        entry.1.push((aid, a.descriptions[d].track.clone()));
                    }
                }
                last = d;
            }
        }

        let mut out: Vec<FormatChange> = starts
            .into_iter()
            .filter(|&(ns, _)| ns > 0)
            .map(|(ns, (video, audio))| FormatChange { ns, video, audio })
            .collect();
        out.sort_by_key(|c| c.ns);
        out
    }

    fn seek(&mut self, ns: i64, video_track: Option<i64>) {
        self.pending.clear();
        self.pending_head = 0;

        let anchor_idx = video_track
            .and_then(|vid| self.reading.iter().position(|t| t.id == vid))
            .or_else(|| {
                self.reading
                    .iter()
                    .position(|t| t.kind == TrackKind::Video && t.descriptions.first().is_some_and(|d| d.track.is_default))
            })
            .or_else(|| self.reading.iter().position(|t| t.kind == TrackKind::Audio));

        if self.fragmented {
            self.seek_fragmented(ns, anchor_idx);
            return;
        }
        let Some(a_idx) = anchor_idx else {
            for t in &mut self.reading {
                t.next = 0;
            }
            return;
        };
        if ns <= 0 || self.reading[a_idx].count() == 0 {
            for t in &mut self.reading {
                t.next = 0;
            }
            return;
        }

        let from_ns = {
            let anchor = &mut self.reading[a_idx];
            let target = anchor
                .units((ns - anchor.empty_ns).max(0))
                .saturating_add(anchor.media_time);
            let mut idx = anchor.last_sample_at_or_before(target).unwrap_or(0);
            idx = anchor.sync_at_or_before(idx);
            if anchor.kind == TrackKind::Audio {
                idx = idx.saturating_sub(anchor.roll);
            }
            anchor.next = idx;
            anchor.dts_ns(idx) - if anchor.kind == TrackKind::Video { 500_000_000 } else { 0 }
        };

        for (ti, t) in self.reading.iter_mut().enumerate() {
            if ti == a_idx {
                continue;
            }
            let at = t
                .units((from_ns - t.empty_ns).max(0))
                .saturating_add(t.media_time);
            t.next = t
                .last_sample_at_or_before(at)
                .map_or(0, |s| s.saturating_sub(t.roll));
        }
    }

    fn next_packet(&mut self) -> Option<Packet> {
        loop {
            if self.pending_head < self.pending.len() {
                let p = std::mem::take(&mut self.pending[self.pending_head]);
                self.pending_head += 1;
                return Some(p);
            }
            self.pending.clear();
            self.pending_head = 0;

            let mut best: Option<usize> = None;
            let mut best_offset = i64::MAX;
            for (ti, t) in self.reading.iter().enumerate() {
                if let Some(f) = &self.filter {
                    if !f.contains(&t.id) {
                        continue;
                    }
                }
                if t.next < t.count() && t.offsets[t.next] < best_offset {
                    best_offset = t.offsets[t.next];
                    best = Some(ti);
                }
            }
            let Some(ti) = best else {
                if !self.fragmented || !self.load_fragment() {
                    return None;
                }
                continue;
            };
            self.read_track_next(ti);
        }
    }
}

// MARK: - Helpers

fn unpack_moov(raw_full_or_body: &[u8]) -> Option<Vec<u8>> {
    // Expect full `moov` box (starts with `[size][moov]`); handle both for safety.
    let body = if raw_full_or_body.len() >= 8 && &raw_full_or_body[4..8] == b"moov" {
        &raw_full_or_body[8..]
    } else {
        raw_full_or_body
    };
    for b in BoxIter::new(body) {
        if b.kind == FOURCC_CMOV {
            let mut dcom_codec = 0u32;
            let mut cmvd_body: Option<&[u8]> = None;
            for cb in BoxIter::new(b.body) {
                if cb.kind == FOURCC_DCOM && cb.body.len() >= 4 {
                    dcom_codec = io::u32_be(cb.body, 0);
                } else if cb.kind == FOURCC_CMVD && cb.body.len() > 4 {
                    cmvd_body = Some(cb.body);
                }
            }
            if dcom_codec != FOURCC_ZLIB {
                return None;
            }
            let cmvd = cmvd_body?;
            let stated = io::u32_be(cmvd, 0) as usize;
            if stated < 8 || stated >= (64 << 20) || cmvd.len() <= 10 {
                return None;
            }
            let out = inflate_zlib(&cmvd[4..], stated)?;
            if out.len() < 8 || &out[4..8] != b"moov" || adler32(&out) != io::u32_be(cmvd, cmvd.len() - 4) {
                return None;
            }
            return Some(out[8..].to_vec());
        }
    }
    Some(body.to_vec())
}

fn adler32(data: &[u8]) -> u32 {
    let mut a = 1u32;
    let mut b = 0u32;
    for chunk in data.chunks(5552) {
        for &byte in chunk {
            a += byte as u32;
            b += a;
        }
        a %= 65521;
        b %= 65521;
    }
    (b << 16) | a
}

fn vc1_random_access(data: &[u8]) -> bool {
    let limit = data.len().min(128);
    let mut i = 0usize;
    while i + 3 < limit {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            if data[i + 3] == 0x0E || data[i + 3] == 0x0F {
                return true;
            }
            if data[i + 3] == 0x0D {
                return false;
            }
        }
        i += 1;
    }
    false
}

fn apply_seq_info_preserving_colour(track: &mut Track, seq: &SequenceInfo) {
    let saved_colour = track.colour.clone();
    seq.apply(track);
    if saved_colour.primaries.is_some() {
        track.colour = saved_colour;
    }
}

fn read_sidx(
    source: &dyn ByteSource,
    b: &[u8],
    box_end: i64,
    depth: usize,
    fragment_index: &mut Vec<(i64, i64)>,
    duration_ns: &mut i64,
) {
    if b.len() < 32 || depth >= 4 {
        return;
    }
    let v = b[8];
    let timescale = (io::u32_be(b, 16) as i64).max(1);
    let mut i = 20usize;
    let earliest = if v == 0 {
        io::u32_be(b, i) as i64
    } else {
        u64_clamped(b, i)
    };
    i += if v == 0 { 4 } else { 8 };
    if i + (if v == 0 { 4 } else { 8 }) + 4 > b.len() {
        return;
    }
    let first_offset = if v == 0 {
        io::u32_be(b, i) as i64
    } else {
        u64_clamped(b, i)
    };
    i += if v == 0 { 4 } else { 8 };
    if i + 4 > b.len() {
        return;
    }
    let count = io::u16_be(b, i + 2) as usize;
    i += 4;
    let mut offset = box_end.saturating_add(first_offset);
    let mut time = earliest;
    for _ in 0..count {
        if i + 12 > b.len() {
            return;
        }
        let r = io::u32_be(b, i);
        let ref_size = (r & 0x7FFF_FFFF) as i64;
        let dur = io::u32_be(b, i + 4) as i64;
        if (r & 0x8000_0000) != 0 {
            if ref_size > 0 && ref_size < (16 << 20) {
                if let Some(sub) = source.read(offset, ref_size as usize) {
                    read_sidx(source, &sub, offset + ref_size, depth + 1, fragment_index, duration_ns);
                }
            }
        } else {
            fragment_index.push((offset, mul_div_i64(time, 1_000_000_000, timescale)));
        }
        offset += ref_size;
        time += dur;
        i += 12;
    }
    *duration_ns = (*duration_ns).max(mul_div_i64(time, 1_000_000_000, timescale));
}

fn read_mfra(source: &dyn ByteSource, file_size: i64, main: &TrackState, fragment_index: &mut Vec<(i64, i64)>) {
    if file_size <= 16 {
        return;
    }
    let Some(tail) = source.read(file_size - 16, 16) else { return };
    if &tail[4..8] != b"mfro" {
        return;
    }
    let sz = io::u32_be(&tail, 12) as i64;
    if sz <= 16 || sz >= (64 << 20) || sz > file_size {
        return;
    }
    let Some(data) = source.read(file_size - sz, sz as usize) else { return };
    let Some(mfra) = BoxIter::new(&data).find(|b| b.kind == FOURCC_MFRA) else { return };
    for tfra in BoxIter::new(mfra.body).filter(|b| b.kind == FOURCC_TFRA) {
        let d = tfra.body;
        if d.len() < 16 || io::u32_be(d, 4) as i64 != main.id {
            continue;
        }
        let v = d[0];
        let lengths = io::u32_be(d, 8);
        let extra = ((lengths >> 4) & 3) as usize + 1 + ((lengths >> 2) & 3) as usize + 1 + (lengths & 3) as usize + 1;
        let count = io::u32_be(d, 12) as usize;
        let entry = (if v == 1 { 16 } else { 8 }) + extra;
        let mut at = 16usize;
        for _ in 0..count {
            if at + entry > d.len() {
                break;
            }
            let (time, offset) = if v == 1 {
                (u64_clamped(d, at), u64_clamped(d, at + 8))
            } else {
                (io::u32_be(d, at) as i64, io::u32_be(d, at + 4) as i64)
            };
            fragment_index.push((offset, main.timeline_ns(time)));
            at += entry;
        }
    }
}

// MARK: - Track & Edits Parsing

fn parse_track(trak_body: &[u8], movie_scale: i64, is_quicktime: bool, source: &dyn ByteSource) -> Option<TrackState> {
    let tkhd = BoxIter::new(trak_body).find(|b| b.kind == FOURCC_TKHD)?;
    if tkhd.body.len() < 84 {
        return None;
    }
    let tb = tkhd.body;
    let tv = tb[0];
    if tv == 1 && tb.len() < 96 {
        return None;
    }
    let id = io::u32_be(tb, if tv == 1 { 20 } else { 12 }) as i64;
    let mut t = TrackState::new(id, (tb[3] & 1) != 0);
    let size_at = if tv == 1 { 88 } else { 76 };
    let tkhd_w = (io::u32_be(tb, size_at) >> 16) as i64;
    let tkhd_h = (io::u32_be(tb, size_at + 4) >> 16) as i64;

    let mdia = BoxIter::new(trak_body).find(|b| b.kind == FOURCC_MDIA)?;
    let mdhd = BoxIter::new(mdia.body).find(|b| b.kind == FOURCC_MDHD)?;
    let mv = mdhd.body.first().copied()?;
    let mb = if mv == 1 { 20 } else { 12 };
    let need = if mv == 1 { 14 } else { 10 };
    if mb + need > mdhd.body.len() {
        return None;
    }
    t.timescale = (io::u32_be(mdhd.body, mb) as i64).max(1);
    let lang_bits = io::u16_be(mdhd.body, mb + if mv == 1 { 12 } else { 8 });
    let mut track_lang: Option<String> = None;
    if lang_bits >= 0x400 && lang_bits != 0x55C4 {
        let c1 = (((lang_bits >> 10) & 31) + 0x60) as u8;
        let c2 = (((lang_bits >> 5) & 31) + 0x60) as u8;
        let c3 = ((lang_bits & 31) + 0x60) as u8;
        if c1.is_ascii_alphabetic() && c2.is_ascii_alphabetic() && c3.is_ascii_alphabetic() {
            track_lang = Some(String::from_utf8(vec![c1, c2, c3]).unwrap_or_default());
        }
    }

    if let Some(hdlr) = BoxIter::new(mdia.body).find(|b| b.kind == FOURCC_HDLR) {
        if hdlr.body.len() >= 12 {
            t.kind = match &hdlr.body[8..12] {
                b"vide" => TrackKind::Video,
                b"soun" => TrackKind::Audio,
                b"subt" | b"text" | b"sbtl" | b"clcp" => TrackKind::Subtitle,
                _ => TrackKind::Other,
            };
        }
    }

    parse_edits(trak_body, &mut t, movie_scale);

    let minf = BoxIter::new(mdia.body).find(|b| b.kind == FOURCC_MINF)?;
    let stbl = BoxIter::new(minf.body).find(|b| b.kind == FOURCC_STBL)?;

    if let Some(stsd) = BoxIter::new(stbl.body).find(|b| b.kind == FOURCC_STSD) {
        if stsd.body.len() >= 8 {
            for entry in BoxIter::new(&stsd.body[8..]) {
                let mut m = Track {
                    number: t.id,
                    kind: t.kind,
                    is_enabled: t.enabled,
                    language: track_lang.clone(),
                    ..Default::default()
                };
                let mut text_format = TextFormat::None;
                let mut tx3g_defaults = None;
                let fcc: [u8; 4] = entry.kind.to_be_bytes();
                if matches!(&fcc, b"encv" | b"enca" | b"enct" | b"encs") {
                    m.unsupported_encoding = true;
                }
                match t.kind {
                    TrackKind::Video => {
                        parse_video_entry(fcc, entry.body, &mut m, tkhd_w, tkhd_h);
                    }
                    TrackKind::Audio => {
                        parse_audio_entry(fcc, entry.body, &mut m, &mut t, is_quicktime);
                    }
                    TrackKind::Subtitle => {
                        m.codec_id = "S_TEXT/UTF8".to_string();
                        match &fcc {
                            b"tx3g" | b"text" => {
                                text_format = TextFormat::Tx3g;
                                if &fcc == b"tx3g" {
                                    tx3g_defaults = mp4_text::tx3g_defaults(entry.body);
                                }
                            }
                            b"wvtt" => text_format = TextFormat::Wvtt,
                            b"stpp" => text_format = TextFormat::Ttml,
                            _ => {
                                let trimmed = fourcc_string(fcc).trim().to_string();
                                m.codec_id = format!("S_MP4/{trimmed}");
                            }
                        }
                    }
                    TrackKind::Other => {}
                }
                t.descriptions.push(SampleDesc { track: m, text_format, tx3g_defaults });
            }
        }
    }

    if t.descriptions.is_empty() {
        return Some(t);
    }

    parse_sample_table(stbl.body, &mut t, source);
    apply_edits(&mut t, movie_scale);
    Some(t)
}

fn parse_edits(trak_body: &[u8], t: &mut TrackState, movie_scale: i64) {
    let Some(edts) = BoxIter::new(trak_body).find(|b| b.kind == FOURCC_EDTS) else { return };
    let Some(elst) = BoxIter::new(edts.body).find(|b| b.kind == FOURCC_ELST) else { return };
    if elst.body.len() < 8 {
        return;
    }
    let v = elst.body[0];
    let count = (io::u32_be(elst.body, 4) as usize).min(4096);
    let entry_size = if v == 1 { 20 } else { 12 };
    let mut i = 8usize;
    for _ in 0..count {
        if i + entry_size > elst.body.len() {
            return;
        }
        let duration = if v == 1 {
            u64_clamped(elst.body, i)
        } else {
            io::u32_be(elst.body, i) as i64
        };
        let media_time = if v == 1 {
            u64_clamped(elst.body, i + 8)
        } else {
            i32::from_be_bytes(elst.body[i + 4..i + 8].try_into().unwrap_or([0; 4])) as i64
        };
        i += entry_size;
        t.edits.push(EditEntry {
            duration,
            media_time: if media_time == -1 { -1 } else { media_time.max(0) },
        });
    }
    let scale = movie_scale.max(1);
    for &e in &t.edits {
        if e.media_time == -1 {
            t.empty_ns = io::add(t.empty_ns, mul_div_i64(e.duration, 1_000_000_000, scale));
            continue;
        }
        t.media_time = e.media_time;
        return;
    }
}

fn apply_edits(t: &mut TrackState, movie_scale: i64) {
    let has_pos_edit = t.edits.len() > 1 || t.edits.first().is_some_and(|e| e.media_time >= 0 && e.duration > 0);
    let is_text = t
        .descriptions
        .first()
        .is_some_and(|d| d.text_format != TextFormat::None);
    if !has_pos_edit
        || t.is_pcm
        || is_text
        || t.count() == 0
        || (t.kind != TrackKind::Video && t.kind != TrackKind::Audio)
    {
        return;
    }

    let scale = movie_scale.max(1);
    let mut media_end = 0i64;
    let start_tail = t.count().saturating_sub(64);
    for i in start_tail..t.count() {
        let end = t.pts_ticks(i).saturating_add(t.sample_duration(i));
        media_end = media_end.max(end);
    }

    // (presentation start, media start, media end) in this track's timescale.
    let mut windows: Vec<(i64, i64, i64)> = Vec::new();
    let mut at = 0i64;
    for (k, &e) in t.edits.iter().enumerate() {
        let length = if e.duration == 0 && k + 1 == t.edits.len() {
            i64::MAX / 4
        } else {
            mul_div_i64(e.duration, t.timescale, scale)
        };
        let next_at = at.saturating_add(length);
        if e.media_time >= 0 && length > 0 {
            let to = e.media_time.saturating_add(length).min(media_end);
            if to > e.media_time {
                let slack = (t.timescale / scale).max(1);
                if let Some(last) = windows.last_mut() {
                    if (e.media_time - last.2).abs() <= slack
                        && (at - (last.0 + last.2 - last.1)).abs() <= slack
                    {
                        last.2 = to;
                        at = next_at;
                        continue;
                    }
                }
                windows.push((at, e.media_time, to));
            }
        }
        at = next_at;
    }

    let Some(&first) = windows.first() else { return };
    if !(windows.len() > 1 || first.2 < media_end || (t.kind == TrackKind::Audio && first.1 > t.timescale)) {
        return;
    }

    let is_video = t.kind == TrackKind::Video;
    let n = t.count();
    let mut order: Vec<usize> = Vec::with_capacity(n);
    let mut new_dts: Vec<i64> = Vec::with_capacity(n);
    let mut new_cts: Vec<i32> = Vec::with_capacity(n);
    let mut hidden: Vec<bool> = Vec::with_capacity(n);
    let mut padding: HashMap<usize, i64> = HashMap::new();

    for (w, &(w_start, w_from, w_to)) in windows.iter().enumerate() {
        let shift = w_start.saturating_sub(w_from);
        if is_video {
            let mut lo = usize::MAX;
            let mut hi = None;
            for i in 0..n {
                let c = t.pts_ticks(i);
                if c < w_to && c.saturating_add(t.sample_duration(i)) > w_from {
                    lo = lo.min(i);
                    hi = Some(hi.map_or(i, |h: usize| h.max(i)));
                }
            }
            let Some(hi) = hi else { continue };
            let sync_lo = t.sync_at_or_before(lo);
            for i in sync_lo..=hi {
                let c = t.pts_ticks(i);
                let shown = c < w_to && c.saturating_add(t.sample_duration(i)) > w_from;
                let mapped_dts = t.dts[i].saturating_add(shift);
                let d = mapped_dts.max(new_dts.last().copied().unwrap_or(i64::MIN / 2) + 1);
                let presentation = c.saturating_add(shift);
                order.push(i);
                new_dts.push(d);
                new_cts.push((presentation - d).clamp(i32::MIN as i64, i32::MAX as i64) as i32);
                hidden.push(!shown);
            }
        } else {
            let Some(first_in) = (0..n).find(|&i| t.dts[i].saturating_add(t.sample_duration(i)) > w_from) else {
                continue;
            };
            if t.dts[first_in] >= w_to {
                continue;
            }
            let last_in = (first_in..n).rfind(|&i| t.dts[i] < w_to).unwrap_or(first_in);
            let prime_start = w_from.saturating_sub(t.timescale);
            let roll_back = first_in.saturating_sub(t.roll.max(1));
            let prime_pos = (0..first_in).rfind(|&i| t.dts[i] <= prime_start).unwrap_or(0);
            let prime_from = roll_back.min(prime_pos);
            let end = t.dts[last_in].saturating_add(t.sample_duration(last_in));
            if end > w_to {
                padding.insert(order.len() + (last_in - prime_from), t.ns(w_to - t.dts[last_in]));
            }
            for i in prime_from..=last_in {
                let shown = w == 0 || i >= first_in;
                let mapped_dts = t.dts[i].saturating_add(shift);
                let d = mapped_dts.max(new_dts.last().copied().unwrap_or(i64::MIN / 2) + 1);
                let presentation = t.pts_ticks(i).saturating_add(shift);
                order.push(i);
                new_dts.push(d);
                new_cts.push((presentation - d).clamp(i32::MIN as i64, i32::MAX as i64) as i32);
                hidden.push(!shown);
            }
        }
    }

    if order.is_empty() {
        return;
    }
    let last_source = *order.last().unwrap();
    t.last_duration = t.sample_duration(last_source);
    t.offsets = order.iter().map(|&i| t.offsets[i]).collect();
    t.sizes = order.iter().map(|&i| t.sizes[i]).collect();
    if !t.desc_index.is_empty() {
        t.desc_index = order
            .iter()
            .map(|&i| t.desc_index.get(i).copied().unwrap_or(0))
            .collect();
    }
    if !t.all_sync {
        t.syncs = order
            .iter()
            .enumerate()
            .filter_map(|(pos, &orig)| t.is_sync(orig).then_some(pos))
            .collect();
    }
    t.dts = new_dts;
    t.cts = new_cts;
    t.decode_only = if hidden.iter().any(|&b| b) { hidden } else { Vec::new() };
    t.kept_ns = padding;
    t.media_time = 0;
    t.empty_ns = 0;
}

// MARK: - Sample Table (`stbl`)

fn parse_sample_table(stbl_body: &[u8], t: &mut TrackState, source: &dyn ByteSource) {
    let mut fixed_sz: Option<(usize, usize)> = None;
    let mut sizes: Vec<u32> = Vec::new();
    let mut chunk_offsets: Vec<i64> = Vec::new();
    let mut stsc: Vec<(usize, usize, usize)> = Vec::new();
    let mut stts: Vec<(usize, i64)> = Vec::new();
    let mut ctts: Vec<(usize, i32)> = Vec::new();
    let mut sync_numbers: Option<Vec<usize>> = None;
    let file_size = source.size();

    for b in BoxIter::new(stbl_body) {
        let d = b.body;
        if d.len() < 8 {
            continue;
        }
        match b.kind {
            FOURCC_STSZ => {
                if d.len() < 12 {
                    continue;
                }
                let fixed = io::u32_be(d, 4) as usize;
                let n = io::u32_be(d, 8) as usize;
                if fixed != 0 && (t.is_pcm || (fixed == 1 && t.framed_sound.is_some())) {
                    fixed_sz = Some((fixed, n));
                } else if fixed != 0 {
                    let cap = (file_size / fixed as i64).saturating_add(1).clamp(0, MAX_SAMPLES as i64) as usize;
                    let cnt = n.min(cap).min(MAX_SAMPLES);
                    fixed_sz = Some((fixed, cnt));
                } else {
                    let entries = n.min((d.len() - 12) / 4).min(MAX_SAMPLES);
                    sizes.reserve_exact(entries);
                    for k in 0..entries {
                        sizes.push(io::u32_be(d, 12 + 4 * k));
                    }
                }
            }
            FOURCC_STZ2 => {
                if d.len() < 12 {
                    continue;
                }
                let field = d[7];
                let n = (io::u32_be(d, 8) as usize).min(2 * (d.len() - 12)).min(MAX_SAMPLES);
                sizes.reserve_exact(n);
                for k in 0..n {
                    match field {
                        4 => {
                            let byte = 12 + k / 2;
                            if byte >= d.len() { break; }
                            let v = if k % 2 == 0 { d[byte] >> 4 } else { d[byte] & 0x0F };
                            sizes.push(v as u32);
                        }
                        8 => {
                            if 12 + k >= d.len() { break; }
                            sizes.push(d[12 + k] as u32);
                        }
                        _ => {
                            if 12 + 2 * k + 2 > d.len() { break; }
                            sizes.push(io::u16_be(d, 12 + 2 * k) as u32);
                        }
                    }
                }
            }
            FOURCC_STCO => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 4).min(MAX_CHUNKS);
                chunk_offsets.reserve_exact(n);
                for k in 0..n {
                    chunk_offsets.push(io::u32_be(d, 8 + 4 * k) as i64);
                }
            }
            FOURCC_CO64 => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 8).min(MAX_CHUNKS);
                chunk_offsets.reserve_exact(n);
                for k in 0..n {
                    chunk_offsets.push(u64_clamped(d, 8 + 8 * k));
                }
            }
            FOURCC_STSC => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 12).min(MAX_CHUNKS);
                stsc.reserve_exact(n);
                for k in 0..n {
                    let p = 8 + 12 * k;
                    stsc.push((
                        io::u32_be(d, p) as usize,
                        io::u32_be(d, p + 4) as usize,
                        io::u32_be(d, p + 8) as usize,
                    ));
                }
            }
            FOURCC_STTS => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 8).min(MAX_SAMPLES);
                stts.reserve_exact(n);
                for k in 0..n {
                    let p = 8 + 8 * k;
                    stts.push((io::u32_be(d, p) as usize, io::u32_be(d, p + 4) as i64));
                }
            }
            FOURCC_CTTS => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 8).min(MAX_SAMPLES);
                ctts.reserve_exact(n);
                for k in 0..n {
                    let p = 8 + 8 * k;
                    let off = i32::from_be_bytes(d[p + 4..p + 8].try_into().unwrap_or([0; 4]));
                    ctts.push((io::u32_be(d, p) as usize, off));
                }
            }
            FOURCC_STSS => {
                let n = (io::u32_be(d, 4) as usize).min((d.len() - 8) / 4).min(MAX_SAMPLES);
                let mut sy = Vec::with_capacity(n);
                for k in 0..n {
                    if let Some(idx) = (io::u32_be(d, 8 + 4 * k) as usize).checked_sub(1) {
                        sy.push(idx);
                    }
                }
                sync_numbers = Some(sy);
            }
            FOURCC_SGPD => {
                if let Some(roll) = parse_roll_distance(d) {
                    t.roll = roll;
                }
            }
            _ => {}
        }
    }

    if chunk_offsets.is_empty() || stsc.is_empty() {
        return;
    }

    if let Some((fixed, frames)) = fixed_sz {
        if !t.is_pcm && fixed == 1 {
            if let Some(packet) = t.framed_sound {
                let delta = stts.first().map_or(1, |x| x.1).max(1);
                group_packets(t, frames, packet, &chunk_offsets, &stsc, delta, file_size);
                return;
            }
        }
        if t.is_pcm {
            let delta = stts.first().map_or(1, |x| x.1).max(1);
            group_pcm(t, frames, fixed, &chunk_offsets, &stsc, delta, file_size);
            return;
        }
    }

    let n = if let Some((fixed, count)) = fixed_sz {
        sizes = vec![fixed as u32; count];
        count
    } else {
        sizes.len()
    };
    if n == 0 {
        return;
    }

    // Build DTS table.
    t.dts.reserve_exact(n);
    let mut time = 0i64;
    for &(cnt, delta) in &stts {
        let take = cnt.min(n.saturating_sub(t.dts.len()));
        for _ in 0..take {
            t.dts.push(time);
            time = time.saturating_add(delta);
        }
    }
    let last_delta = stts.last().map_or(0, |x| x.1);
    while t.dts.len() < n {
        t.dts.push(time);
        time = time.saturating_add(last_delta);
    }
    t.last_duration = last_delta;

    // Build CTS table only if present.
    if !ctts.is_empty() {
        t.cts.reserve_exact(n);
        for &(cnt, offset) in &ctts {
            let take = cnt.min(n.saturating_sub(t.cts.len()));
            for _ in 0..take {
                t.cts.push(offset);
            }
        }
        t.cts.resize(n, 0);
    }

    // Build offsets (+ desc_index when multi-description).
    t.offsets.reserve_exact(n);
    let multiple = t.descriptions.len() > 1;
    if multiple {
        t.desc_index.reserve_exact(n);
    }
    let mut sample = 0usize;
    for (r, &(first, per_chunk, desc)) in stsc.iter().enumerate() {
        let last_chunk = if r + 1 < stsc.len() { stsc[r + 1].0.saturating_sub(1) } else { chunk_offsets.len() };
        let last = last_chunk.min(chunk_offsets.len());
        if first < 1 || first > last {
            continue;
        }
        if sample >= n {
            break;
        }
        let d_byte = (desc.saturating_sub(1)).min(255) as u8;
        for chunk in first..=last {
            if sample >= n {
                break;
            }
            let mut offset = chunk_offsets[chunk - 1];
            let take = per_chunk.min(n.saturating_sub(sample));
            for _ in 0..take {
                t.offsets.push(offset);
                if multiple {
                    t.desc_index.push(d_byte);
                }
                offset = io::add(offset, sizes[sample] as i64);
                sample += 1;
            }
        }
    }

    let count = t.offsets.len();
    sizes.truncate(count);
    t.sizes = sizes;
    t.dts.truncate(count);
    if !t.cts.is_empty() {
        t.cts.truncate(count);
    }
    if let Some(mut sy) = sync_numbers {
        t.all_sync = false;
        sy.retain(|&idx| idx < count);
        sy.sort_unstable();
        sy.dedup();
        t.syncs = sy;
    }
}

fn group_pcm(
    t: &mut TrackState,
    frames: usize,
    stsz_size: usize,
    chunk_offsets: &[i64],
    stsc: &[(usize, usize, usize)],
    delta: i64,
    file_size: i64,
) {
    if frames == 0 || chunk_offsets.is_empty() || stsc.is_empty() {
        return;
    }
    let m = t.descriptions.first();
    let ch = m.map_or(1, |d| d.track.channels).max(1);
    let bd = m.and_then(|d| d.track.bit_depth).unwrap_or(16);
    let described = ch * (bd / 8).max(1);
    let frame_size = if stsz_size == 1 { described } else { stsz_size.min(1 << 16) as i64 }.max(1);
    let most = MAX_SAMPLES.min(((file_size / frame_size) + 1).clamp(0, MAX_SAMPLES as i64) as usize);
    let frames = frames.min(most.saturating_mul(1024));
    let mut frame = 0usize;
    let mut last_run = 1usize;
    for (r, &(first, per_chunk, _)) in stsc.iter().enumerate() {
        let last_chunk = if r + 1 < stsc.len() { stsc[r + 1].0.saturating_sub(1) } else { chunk_offsets.len() };
        if first < 1 || first > last_chunk || per_chunk == 0 {
            continue;
        }
        for chunk in first..=last_chunk.min(chunk_offsets.len()) {
            let mut offset = chunk_offsets[chunk - 1];
            let mut left = per_chunk.min(frames.saturating_sub(frame));
            while left > 0 && t.offsets.len() < most {
                let take = left.min(1024);
                t.offsets.push(offset);
                t.sizes.push((take as i64 * frame_size) as u32);
                t.dts.push((frame as i64).wrapping_mul(delta));
                offset = offset.wrapping_add(take as i64 * frame_size);
                frame += take;
                left -= take;
                last_run = take;
            }
            if frame >= frames || t.offsets.len() >= most {
                break;
            }
        }
        if frame >= frames || t.offsets.len() >= most {
            break;
        }
    }
    t.last_duration = (last_run as i64).wrapping_mul(delta);
}

fn group_packets(
    t: &mut TrackState,
    frames: usize,
    packet: (usize, usize),
    chunk_offsets: &[i64],
    stsc: &[(usize, usize, usize)],
    delta: i64,
    file_size: i64,
) {
    if frames == 0 || chunk_offsets.is_empty() || stsc.is_empty() {
        return;
    }
    let most = MAX_SAMPLES.min(((file_size / packet.1.max(1) as i64) + 1).max(0) as usize);
    let mut frame = 0usize;
    for (r, &(first, per_chunk, _)) in stsc.iter().enumerate() {
        let last_chunk = if r + 1 < stsc.len() { stsc[r + 1].0.saturating_sub(1) } else { chunk_offsets.len() };
        if first < 1 || first > last_chunk || per_chunk == 0 {
            continue;
        }
        for chunk in first..=last_chunk.min(chunk_offsets.len()) {
            let mut offset = chunk_offsets[chunk - 1];
            let mut left = per_chunk.min(frames.saturating_sub(frame));
            while left > 0 && t.offsets.len() < most {
                t.offsets.push(offset);
                t.sizes.push(packet.1 as u32);
                t.dts.push((frame as i64).wrapping_mul(delta));
                offset = offset.wrapping_add(packet.1 as i64);
                let step = left.min(packet.0);
                frame += step;
                left -= step;
            }
            if frame >= frames || t.offsets.len() >= most {
                break;
            }
        }
        if frame >= frames || t.offsets.len() >= most {
            break;
        }
    }
    t.last_duration = (packet.0 as i64).wrapping_mul(delta);
}

fn parse_roll_distance(d: &[u8]) -> Option<usize> {
    if d.len() < 12 || &d[4..8] != b"roll" {
        return None;
    }
    let version = d[0];
    let mut at = 8usize;
    let mut length = 2usize;
    if version >= 1 {
        length = io::u32_be(d, at) as usize;
        at += 4;
    }
    if version >= 2 {
        at += 4;
    }
    if at + 4 > d.len() || io::u32_be(d, at) == 0 {
        return None;
    }
    at += 4;
    if version >= 1 && length == 0 {
        at += 4;
    }
    if at + 2 > d.len() {
        return None;
    }
    let distance = i16::from_be_bytes([d[at], d[at + 1]]) as i32;
    (distance < 0).then_some((-distance) as usize)
}

// MARK: - Sample Entries (`stsd`)

fn parse_video_entry(fourcc: [u8; 4], entry: &[u8], m: &mut Track, tkhd_w: i64, tkhd_h: i64) {
    if entry.len() < 78 {
        return;
    }
    let w = io::u16_be(entry, 24) as i64;
    let h = io::u16_be(entry, 26) as i64;
    m.width = if w > 0 { w } else { tkhd_w };
    m.height = if h > 0 { h } else { tkhd_h };

    let boxes: Vec<MemBox<'_>> = BoxIter::new(&entry[78..]).collect();
    let body_of = |name: &[u8; 4]| -> Option<Vec<u8>> {
        let k = u32::from_be_bytes(*name);
        boxes.iter().find(|b| b.kind == k).map(|b| b.body.to_vec())
    };

    match &fourcc {
        b"avc1" | b"avc3" | b"dvav" | b"dva1" => {
            m.codec_id = nal::H264_ID.to_string();
            m.codec_private = body_of(b"avcC");
        }
        b"hvc1" | b"hev1" | b"dvh1" | b"dvhe" => {
            m.codec_id = nal::HEVC_ID.to_string();
            m.codec_private = body_of(b"hvcC");
        }
        b"vvc1" | b"vvi1" => {
            m.codec_id = "V_MPEGI/ISO/VVC".to_string();
            m.codec_private = body_of(b"vvcC");
        }
        b"vp09" => m.codec_id = "V_VP9".to_string(),
        b"vp08" => m.codec_id = "V_VP8".to_string(),
        b"av01" => {
            m.codec_id = "V_AV1".to_string();
            m.codec_private = body_of(b"av1C");
        }
        b"mp4v" => {
            let (oti, info) = parse_esds_in(&boxes);
            m.codec_id = match oti {
                0x60..=0x65 => "V_MPEG2",
                0x6A => "V_MPEG1",
                0x6C => "V_MJPEG",
                0x21 => nal::H264_ID,
                _ => "V_MPEG4/ISO/ASP",
            }
            .to_string();
            m.codec_private = info;
        }
        b"mjpa" | b"mjpb" | b"jpeg" | b"AVDJ" | b"dmb1" => m.codec_id = "V_MJPEG".to_string(),
        b"mjp2" | b"MJ2C" => m.codec_id = "V_JPEG2000".to_string(),
        b"mp2v" | b"m2v1" | b"mx3p" | b"mx4p" | b"mx5p" | b"mx3n" | b"mx4n" | b"mx5n" | b"xdhd"
        | b"xdh2" | b"xdv1" | b"xdv2" | b"xdv3" | b"xdv4" | b"xdv5" | b"xdv6" | b"xdv7"
        | b"xdv8" | b"xdv9" | b"xdva" | b"xdvb" | b"xdvc" | b"xdvd" | b"xdve" | b"xdvf"
        | b"xd5a" | b"xd5b" | b"xd5c" | b"xd5d" | b"xd5e" | b"xd5f" | b"xd59" | b"xd54"
        | b"xd55" | b"hdv1" | b"hdv2" | b"hdv3" | b"hdv4" | b"hdv5" | b"hdv6" | b"hdv7"
        | b"hdv8" | b"hdv9" => m.codec_id = "V_MPEG2".to_string(),
        b"mp1v" => m.codec_id = "V_MPEG1".to_string(),
        b"apch" | b"apcn" | b"apcs" | b"apco" | b"ap4h" | b"ap4x" => {
            m.codec_id = "V_PRORES".to_string();
        }
        b"s263" | b"h263" | b"H263" => m.codec_id = "V_H263".to_string(),
        b"vc-1" | b"VC-1" | b"WVC1" => {
            m.codec_id = "V_VC1".to_string();
            m.codec_private = body_of(b"dvc1");
        }
        _ => m.codec_id = format!("V_QUICKTIME/{}", fourcc_string(fourcc)),
    }

    for bx in boxes {
        match &bx.kind.to_be_bytes() {
            b"colr" if bx.body.len() >= 10 => {
                let kind = &bx.body[0..4];
                if kind == b"nclx" || kind == b"nclc" {
                    m.colour.primaries = Some(io::u16_be(bx.body, 4) as i64);
                    m.colour.transfer = Some(io::u16_be(bx.body, 6) as i64);
                    m.colour.matrix = Some(io::u16_be(bx.body, 8) as i64);
                    if kind == b"nclx" && bx.body.len() >= 11 {
                        m.colour.full_range = (bx.body[10] & 0x80) != 0;
                    }
                }
            }
            b"pasp" if bx.body.len() >= 8 => {
                let hs = io::u32_be(bx.body, 0) as i64;
                let vs = io::u32_be(bx.body, 4) as i64;
                if hs > 0 && vs > 0 && hs != vs && m.width > 0 {
                    m.display_width = Some((m.width as f64 * hs as f64 / vs as f64).round() as i64);
                    m.display_height = Some(m.height);
                }
            }
            b"mdcv" if bx.body.len() >= 24 => {
                m.colour.mastering = signals::mastering(bx.body);
            }
            b"clli" if bx.body.len() >= 4 => {
                m.colour.max_cll = Some(io::u16_be(bx.body, 0) as i64);
                m.colour.max_fall = Some(io::u16_be(bx.body, 2) as i64);
            }
            b"dvcC" | b"dvvC" | b"dvwC" if bx.body.len() >= 4 && m.codec_id == nal::HEVC_ID => {
                let bits = io::u16_be(bx.body, 2);
                if (bits & 2) == 0 {
                    let raw = bx.kind.to_be_bytes();
                    let name = if &raw == b"dvwC" {
                        "dvvC"
                    } else {
                        std::str::from_utf8(&raw).unwrap_or("dvvC")
                    };
                    m.dolby_vision = Some((name.to_string(), bx.body.to_vec()));
                }
            }
            b"vpcC" if bx.body.len() >= 12 => {
                m.colour.full_range = (bx.body[6] & 1) != 0;
                m.colour.primaries = Some(bx.body[7] as i64);
                m.colour.transfer = Some(bx.body[8] as i64);
                m.colour.matrix = Some(bx.body[9] as i64);
            }
            _ => {}
        }
    }
}

fn parse_audio_entry(fourcc: [u8; 4], entry: &[u8], m: &mut Track, t: &mut TrackState, is_quicktime: bool) {
    if entry.len() < 28 {
        return;
    }
    let version = io::u16_be(entry, 8);
    m.channels = io::u16_be(entry, 16) as i64;
    let sample_bits = io::u16_be(entry, 18) as i64;
    m.sample_rate = (io::u32_be(entry, 24) >> 16) as f64;
    let mut child_start = 28usize;
    let mut lpcm_flags = 0u32;

    if version == 1 && entry.len() >= 44 && (is_quicktime || !box_fits(&entry[28..])) {
        child_start = 44;
        let frames_per_packet = io::u32_be(entry, 28) as usize;
        let bytes_per_frame = io::u32_be(entry, 36) as usize;
        if frames_per_packet > 0 && frames_per_packet <= (1 << 16) && bytes_per_frame > 0 && bytes_per_frame <= (1 << 20) {
            t.framed_sound = Some((frames_per_packet, bytes_per_frame));
        }
    } else if version == 2 && entry.len() >= 64 {
        let bits = u64::from_be_bytes(entry[32..40].try_into().unwrap_or([0; 8]));
        let sr = f64::from_bits(bits);
        if sr.is_finite() {
            m.sample_rate = sr;
        }
        m.channels = io::u32_be(entry, 40) as i64;
        m.bit_depth = Some(io::u32_be(entry, 48) as i64);
        lpcm_flags = io::u32_be(entry, 52);
        let struct_size = (io::u32_be(entry, 28) as usize).max(64);
        child_start = if struct_size <= entry.len() && box_fits(&entry[struct_size..]) {
            struct_size
        } else {
            64
        };
    }
    if m.bit_depth.is_none() && sample_bits > 0 {
        m.bit_depth = Some(sample_bits);
    }

    let boxes: Vec<MemBox<'_>> = if child_start < entry.len() {
        BoxIter::new(&entry[child_start..]).collect()
    } else {
        Vec::new()
    };
    let wave_body = boxes
        .iter()
        .find(|b| &b.kind.to_be_bytes() == b"wave")
        .map(|b| b.body);
    let box_of = |name: &[u8; 4]| -> Option<&[u8]> {
        let k = u32::from_be_bytes(*name);
        if let Some(b) = boxes.iter().find(|b| b.kind == k) {
            return Some(b.body);
        }
        if let Some(wb) = wave_body {
            if let Some(b) = BoxIter::new(wb).find(|b| b.kind == k) {
                return Some(b.body);
            }
        }
        None
    };

    match &fourcc {
        b"mp4a" => {
            let mut all_boxes = boxes.clone();
            if let Some(wb) = wave_body {
                all_boxes.extend(BoxIter::new(wb));
            }
            let (oti, info) = parse_esds_in(&all_boxes);
            match oti {
                0x69 | 0x6B => m.codec_id = "A_MPEG/L3".to_string(),
                0xA5 => m.codec_id = "A_AC3".to_string(),
                0xA6 => m.codec_id = "A_EAC3".to_string(),
                0xA9 => m.codec_id = "A_DTS".to_string(),
                0xAD => {
                    m.codec_id = "A_OPUS".to_string();
                    m.codec_private = info;
                }
                0xDD => {
                    m.codec_id = "A_VORBIS".to_string();
                    m.codec_private = info;
                }
                _ => {
                    m.codec_id = "A_AAC".to_string();
                    m.codec_private = info;
                }
            }
        }
        b".mp3" | b"ms\x00\x55" | b"mp3 " => m.codec_id = "A_MPEG/L3".to_string(),
        b"ac-3" => {
            m.codec_id = "A_AC3".to_string();
            if let Some(d) = box_of(b"dac3") {
                if d.len() >= 3 {
                    let v = ((d[0] as u32) << 16) | ((d[1] as u32) << 8) | d[2] as u32;
                    let acmod = ((v >> 11) & 7) as usize;
                    let lfe = ((v >> 10) & 1) as i64;
                    m.channels = [2i64, 1, 2, 3, 3, 4, 4, 5][acmod] + lfe;
                }
            }
        }
        b"ec-3" => m.codec_id = "A_EAC3".to_string(),
        b"dtsc" | b"dtsh" | b"dtsl" | b"dtse" => m.codec_id = "A_DTS".to_string(),
        b"dtsx" | b"dtsy" => {
            m.codec_id = "A_DTS/UHD".to_string();
            if let Some(u) = box_of(b"udts") {
                m.codec_private = Some(u.to_vec());
            }
        }
        b"mlpa" => m.codec_id = "A_TRUEHD".to_string(),
        b"fLaC" => {
            m.codec_id = "A_FLAC".to_string();
            if let Some(dfla) = box_of(b"dfLa") {
                if dfla.len() > 4 {
                    let mut p = Vec::with_capacity(dfla.len());
                    p.extend_from_slice(b"fLaC");
                    p.extend_from_slice(&dfla[4..]);
                    m.codec_private = Some(p);
                }
            }
        }
        b"Opus" => {
            m.codec_id = "A_OPUS".to_string();
            m.sample_rate = 48_000.0;
            if let Some(d) = box_of(b"dOps") {
                if d.len() >= 11 {
                    let mut head = Vec::with_capacity(8 + d.len());
                    head.extend_from_slice(b"OpusHead");
                    head.push(1);
                    head.push(d[1]);
                    head.extend_from_slice(&[d[3], d[2], d[7], d[6], d[5], d[4], d[9], d[8], d[10]]);
                    if d.len() > 11 {
                        head.extend_from_slice(&d[11..]);
                    }
                    m.codec_private = Some(head);
                    m.channels = d[1] as i64;
                    if t.media_time == 0 {
                        let pre_skip = ((d[2] as i64) << 8) | d[3] as i64;
                        m.codec_delay_ns = pre_skip * 1_000_000_000 / 48_000;
                    }
                }
            }
        }
        b"alac" => {
            m.codec_id = "A_ALAC".to_string();
            if let Some(alac) = box_of(b"alac") {
                let mut wrapped = Vec::with_capacity(8 + alac.len());
                wrapped.extend_from_slice(&((8 + alac.len()) as u32).to_be_bytes());
                wrapped.extend_from_slice(b"alac");
                wrapped.extend_from_slice(alac);
                m.codec_private = Some(wrapped);
            } else if let Some(wb) = wave_body {
                if wb.len() >= 24 && matches!(wb[5], 16 | 20 | 24 | 32) && io::u32_be(wb, 0) > 0 {
                    let mut wrapped = Vec::with_capacity(36);
                    wrapped.extend_from_slice(&[0, 0, 0, 36]);
                    wrapped.extend_from_slice(b"alac");
                    wrapped.extend_from_slice(&[0, 0, 0, 0]);
                    wrapped.extend_from_slice(&wb[..24]);
                    m.codec_private = Some(wrapped);
                }
            }
        }
        b"ipcm" | b"fpcm" => {
            t.is_pcm = true;
            let mut little = false;
            if let Some(pcm_c) = box_of(b"pcmC") {
                if pcm_c.len() >= 6 {
                    little = (pcm_c[4] & 1) != 0;
                    m.bit_depth = Some(pcm_c[5] as i64);
                }
            }
            m.codec_id = if &fourcc == b"fpcm" {
                if little { "A_PCM/FLOAT/IEEE" } else { "A_PCM/FLOAT/IEEE/BE" }
            } else if little {
                "A_PCM/INT/LIT"
            } else {
                "A_PCM/INT/BIG"
            }
            .to_string();
        }
        b"lpcm" => {
            t.is_pcm = true;
            let is_float = (lpcm_flags & 1) != 0;
            let is_big = (lpcm_flags & 2) != 0;
            m.codec_id = if is_float {
                if is_big { "A_PCM/FLOAT/IEEE/BE" } else { "A_PCM/FLOAT/IEEE" }
            } else if is_big {
                "A_PCM/INT/BIG"
            } else {
                "A_PCM/INT/LIT"
            }
            .to_string();
        }
        b"sowt" | b"twos" | b"in24" | b"in32" | b"raw " | b"fl32" | b"fl64" | b"NONE" => {
            t.is_pcm = true;
            let little = &fourcc == b"sowt"
                || &fourcc == b"raw "
                || box_of(b"enda").is_some_and(|e| e.len() >= 2 && (e[1] & 1) != 0);
            m.bit_depth = match &fourcc {
                b"in24" => Some(24),
                b"in32" | b"fl32" => Some(32),
                b"fl64" => Some(64),
                b"raw " => Some(8),
                _ => m.bit_depth.or(Some(16)),
            };
            let is_float = fourcc.starts_with(b"fl");
            m.codec_id = if is_float {
                if little { "A_PCM/FLOAT/IEEE" } else { "A_PCM/FLOAT/IEEE/BE" }
            } else if little {
                "A_PCM/INT/LIT"
            } else {
                "A_PCM/INT/BIG"
            }
            .to_string();
        }
        b"alaw" | b"ulaw" => {
            t.is_pcm = true;
            m.bit_depth = Some(8);
            m.codec_id = if &fourcc == b"alaw" { "A_PCM/ALAW" } else { "A_PCM/MULAW" }.to_string();
        }
        b"samr" | b"sawb" => {
            m.codec_id = if &fourcc == b"samr" { "A_AMR/NB" } else { "A_AMR/WB" }.to_string();
            m.sample_rate = if &fourcc == b"samr" { 8000.0 } else { 16_000.0 };
            m.channels = 1;
        }
        b"msVo" => {
            m.codec_id = "A_VORBIS".to_string();
            if let Some(glbl) = box_of(b"glbl") {
                m.codec_private = Some(glbl.to_vec());
            }
        }
        b"wma " | b"owma" => {
            if let Some(wfex) = box_of(b"wfex").and_then(|w| riff_audio(w)).map(|(t, _)| t) {
                m.codec_id = wfex.codec_id;
                m.codec_private = wfex.codec_private;
                m.sample_rate = wfex.sample_rate;
                m.channels = wfex.channels;
                m.bit_depth = wfex.bit_depth;
            } else {
                m.codec_id = format!("A_QUICKTIME/{}", fourcc_string(fourcc));
            }
        }
        b"sevc" => {
            m.codec_id = "A_EVRC".to_string();
            m.sample_rate = 8000.0;
            m.channels = 1;
        }
        b"sqcp" => {
            m.codec_id = "A_QCELP".to_string();
            m.sample_rate = 8000.0;
            m.channels = 1;
        }
        b"ssmv" => {
            m.codec_id = "A_SMV".to_string();
            m.sample_rate = 8000.0;
            m.channels = 1;
        }
        b"secb" => {
            m.codec_id = "A_EVRC/B".to_string();
            m.sample_rate = 8000.0;
            m.channels = 1;
        }
        _ => {
            m.codec_id = format!("A_QUICKTIME/{}", fourcc_string(fourcc));
        }
    }
}

fn parse_esds_in(boxes: &[MemBox<'_>]) -> (u8, Option<Vec<u8>>) {
    let k = u32::from_be_bytes(*b"esds");
    let Some(esds) = boxes.iter().find(|b| b.kind == k) else {
        return (0, None);
    };
    if esds.body.len() <= 4 {
        return (0, None);
    }
    let d = &esds.body[4..];
    let mut i = 0usize;
    let desc = |pos: &mut usize| -> Option<(u8, usize)> {
        if *pos >= d.len() {
            return None;
        }
        let tag = d[*pos];
        *pos += 1;
        let mut sz = 0usize;
        for _ in 0..4 {
            if *pos >= d.len() {
                return None;
            }
            let b = d[*pos];
            *pos += 1;
            sz = (sz << 7) | (b & 0x7F) as usize;
            if (b & 0x80) == 0 {
                return Some((tag, sz));
            }
        }
        Some((tag, sz))
    };

    let Some((tag3, _)) = desc(&mut i) else { return (0, None) };
    if tag3 != 3 || i + 3 > d.len() {
        return (0, None);
    }
    let flags = d[i + 2];
    i += 3;
    if (flags & 0x80) != 0 {
        i = i.saturating_add(2);
    }
    if (flags & 0x40) != 0 && i < d.len() {
        i = i.saturating_add(1 + d[i] as usize);
    }
    if (flags & 0x20) != 0 {
        i = i.saturating_add(2);
    }
    let Some((tag4, sz4)) = desc(&mut i) else { return (0, None) };
    if tag4 != 4 || i + 13 > d.len() {
        return (0, None);
    }
    let oti = d[i];
    let config_end = (i + sz4).min(d.len());
    i += 13;
    if i >= config_end {
        return (oti, None);
    }
    let Some((tag5, sz5)) = desc(&mut i) else { return (oti, None) };
    if tag5 != 5 || i + sz5 > d.len() {
        return (oti, None);
    }
    (oti, Some(d[i..i + sz5].to_vec()))
}

// MARK: - Fragment Parsing (`moof` / `traf` / `tfhd` / `tfdt` / `trun`)

fn parse_fragment(b: &[u8], start: i64, fill: bool, reading: &mut [TrackState]) -> HashMap<i64, (i64, i64)> {
    let mut spans: HashMap<i64, (i64, i64)> = HashMap::new();
    let Some(moof) = BoxIter::new(b).find(|x| x.kind == FOURCC_MOOF) else {
        return spans;
    };
    let mut previous_data_end = start;

    for (index, traf) in BoxIter::new(moof.body).filter(|x| x.kind == FOURCC_TRAF).enumerate() {
        let Some(tfhd) = BoxIter::new(traf.body).find(|x| x.kind == FOURCC_TFHD) else { continue };
        let h = tfhd.body;
        if h.len() < 8 {
            continue;
        }
        let flags = io::u32_be(h, 0) & 0xFF_FFFF;
        let need_fields = (if (flags & 0x01) != 0 { 8 } else { 0 })
            + [0x02u32, 0x08, 0x10, 0x20]
                .into_iter()
                .filter(|&f| (flags & f) != 0)
                .count()
                * 4;
        if 8 + need_fields > h.len() {
            continue;
        }
        let tid = io::u32_be(h, 4) as i64;
        let Some(ti) = reading.iter().position(|t| t.id == tid) else { continue };

        let mut at = 8usize;
        let mut base = if (flags & 0x20000) != 0 || index == 0 {
            start
        } else {
            previous_data_end
        };
        if (flags & 0x01) != 0 {
            base = u64_clamped(h, at);
            at += 8;
        }
        if (flags & 0x02) != 0 {
            at += 4;
        }
        let mut default_dur = reading[ti].default_duration;
        let mut default_size = reading[ti].default_size;
        let mut default_flags = reading[ti].default_flags;
        if (flags & 0x08) != 0 {
            default_dur = io::u32_be(h, at);
            at += 4;
        }
        if (flags & 0x10) != 0 {
            default_size = io::u32_be(h, at);
            at += 4;
        }
        if (flags & 0x20) != 0 {
            default_flags = io::u32_be(h, at);
        }

        let mut decode = reading[ti].decode_end;
        if let Some(tfdt) = BoxIter::new(traf.body).find(|x| x.kind == FOURCC_TFDT) {
            if tfdt.body.len() >= 8 {
                if tfdt.body[0] == 1 && tfdt.body.len() >= 12 {
                    decode = u64_clamped(tfdt.body, 4);
                } else {
                    decode = io::u32_be(tfdt.body, 4) as i64;
                }
            }
        }
        let first_decode = decode;
        let mut data_offset = base;

        for trun in BoxIter::new(traf.body).filter(|x| x.kind == FOURCC_TRUN) {
            let td = trun.body;
            if td.len() < 8 {
                continue;
            }
            let rf = io::u32_be(td, 0) & 0xFF_FFFF;
            let mut p = 8usize;
            let need_trun = (if (rf & 0x001) != 0 { 4 } else { 0 }) + (if (rf & 0x004) != 0 { 4 } else { 0 });
            if p + need_trun > td.len() {
                continue;
            }
            if (rf & 0x001) != 0 {
                let d_off = i32::from_be_bytes(td[p..p + 4].try_into().unwrap_or([0; 4])) as i64;
                data_offset = base.saturating_add(d_off);
                p += 4;
            }
            let mut first_flags: Option<u32> = None;
            if (rf & 0x004) != 0 {
                first_flags = Some(io::u32_be(td, p));
                p += 4;
            }
            let entry_sz = [0x100u32, 0x200, 0x400, 0x800]
                .into_iter()
                .filter(|&f| (rf & f) != 0)
                .count()
                * 4;
            let stated = io::u32_be(td, 4) as usize;
            let count = if entry_sz == 0 {
                stated.min(1 << 20)
            } else {
                stated.min((td.len() - p) / entry_sz)
            };

            let t = &mut reading[ti];
            for k in 0..count {
                let mut duration = default_dur;
                let mut size = default_size;
                let mut sflags = if k == 0 { first_flags.unwrap_or(default_flags) } else { default_flags };
                let mut comp = 0i32;

                if (rf & 0x100) != 0 {
                    duration = io::u32_be(td, p);
                    p += 4;
                }
                if (rf & 0x200) != 0 {
                    size = io::u32_be(td, p);
                    p += 4;
                }
                if (rf & 0x400) != 0 {
                    sflags = io::u32_be(td, p);
                    p += 4;
                }
                if (rf & 0x800) != 0 {
                    comp = i32::from_be_bytes(td[p..p + 4].try_into().unwrap_or([0; 4]));
                    p += 4;
                }

                if fill {
                    let sync = (sflags & 0x0001_0000) == 0 || ((sflags >> 24) & 3) == 2;
                    let idx = t.offsets.len();
                    t.offsets.push(data_offset);
                    t.sizes.push(size);
                    t.dts.push(decode);
                    if !t.cts.is_empty() || comp != 0 {
                        if t.cts.is_empty() {
                            t.cts.resize(idx, 0);
                        }
                        t.cts.push(comp);
                    }
                    if sync {
                        t.syncs.push(idx);
                    } else {
                        t.all_sync = false;
                    }
                    t.last_duration = duration as i64;
                }

                data_offset = io::add(data_offset, size as i64);
                decode = io::add(decode, duration as i64);
            }
        }

        previous_data_end = data_offset;
        if fill {
            reading[ti].decode_end = decode;
        }
        spans.insert(tid, (first_decode, decode));
    }

    if fill {
        for t in reading {
            if t.all_sync {
                t.syncs.clear();
            }
        }
    }
    spans
}
