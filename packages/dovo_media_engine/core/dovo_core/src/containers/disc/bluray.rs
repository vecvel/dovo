//! Blu-ray disc title selection, obfuscation handling, AACS/BD+ encryption check, and
//! playlist playback (`BluRayDisc`, `BluRayPlaylistReader`).

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::containers::mpeg_ts::MpegTsReader;
use crate::io::Source;
use crate::media::{
    CAP_CHAPTERS, CAP_DISC_INFO, CAP_KEYFRAME_SCAN, Chapter, Container, KeyframeScan, Packet, Reader, Track, TrackKind,
};

use super::bluray_files::{BdClipInfo, BdIndex, BdMovieObjects, BdObjectKind, BdPlaylist, BdStream, BdStreamKind};
use super::fs::{DiscEntry, DiscError, DiscFileSystem, DiscLocation, exists_ci, read_small, resolve_ci};

#[derive(Clone, Debug)]
pub struct BluRayTitle {
    pub playlist: String,
    pub duration_ns: i64,
    pub chapters: usize,
    pub clips: Vec<String>,
    pub angles: i64,
    pub streams: Vec<BdStream>,
}

#[derive(Clone)]
struct Names {
    playlist: &'static str,
    clip_info: &'static str,
    stream: &'static str,
}

impl Default for Names {
    fn default() -> Self {
        Self { playlist: "mpls", clip_info: "clpi", stream: "m2ts" }
    }
}

pub const MINIMUM_NS: i64 = 60_000_000_000;

pub fn ns45k(ticks: i64) -> i64 {
    ticks * 200_000 / 9
}

pub struct BluRayDisc {
    pub location: DiscLocation,
    pub titles: Vec<BluRayTitle>,
    pub duplicates: BTreeMap<String, String>,
    playlists: BTreeMap<String, BdPlaylist>,
    names: Names,
    clip_infos: Mutex<BTreeMap<String, Option<BdClipInfo>>>,
}

static DISC_CACHE: Mutex<Vec<(String, Arc<BluRayDisc>, Instant)>> = Mutex::new(Vec::new());

impl BluRayDisc {
    pub fn main_title(&self) -> &BluRayTitle {
        &self.titles[0]
    }

    pub fn open(location: &DiscLocation) -> Result<Arc<BluRayDisc>, DiscError> {
        let now = Instant::now();
        if let Ok(mut guard) = DISC_CACHE.lock() {
            guard.retain(|(_, _, at)| now.duration_since(*at) <= Duration::from_secs(60));
            if let Some((_, disc, _)) = guard.iter().find(|(k, _, _)| k == &location.key) {
                return Ok(disc.clone());
            }
        }
        let disc = Arc::new(Self::open_uncached(location)?);
        if let Ok(mut guard) = DISC_CACHE.lock() {
            guard.push((location.key.clone(), disc.clone(), now));
            if guard.len() > 2 {
                let drop = guard.len() - 2;
                guard.drain(..drop);
            }
        }
        Ok(disc)
    }

    fn open_uncached(location: &DiscLocation) -> Result<BluRayDisc, DiscError> {
        let files = location.files.as_ref();
        let mut names = Names::default();
        let playlist_dir = resolve_ci(files, "BDMV/PLAYLIST");
        let listed: Vec<DiscEntry> = playlist_dir.as_deref().and_then(|d| files.entries(d)).unwrap_or_default();
        if !listed.iter().any(|e| e.name.to_ascii_lowercase().ends_with(".mpls"))
            && listed.iter().any(|e| e.name.to_ascii_lowercase().ends_with(".mpl"))
        {
            names = Names { playlist: "mpl", clip_info: "cpi", stream: "mts" };
        }
        let suffix = format!(".{}", names.playlist);
        let mut playlists = BTreeMap::new();
        if let Some(dir) = playlist_dir {
            for e in &listed {
                if e.is_directory || e.size >= (4 << 20) || !e.name.to_ascii_lowercase().ends_with(&suffix) {
                    continue;
                }
                let name: String = e.name.chars().take(5).collect();
                if let Some(data) = read_small(files, &format!("{dir}/{}", e.name)) {
                    if let Some(p) = BdPlaylist::parse(&data) {
                        playlists.insert(name, p);
                    }
                }
            }
        }

        let mut hinted = BTreeSet::new();
        if let (Some(idx_data), Some(obj_data)) = (read_small(files, "BDMV/index.bdmv"), read_small(files, "BDMV/MovieObject.bdmv")) {
            if let (Some(idx), Some(objs)) = (BdIndex::parse(&idx_data), BdMovieObjects::parse(&obj_data)) {
                for obj in std::iter::once(&idx.first_play).chain(idx.titles.iter()) {
                    if let BdObjectKind::Hdmv(id) = obj {
                        if let Some(pls) = objs.playlists.get(*id as usize) {
                            for &number in pls {
                                hinted.insert(format!("{number:05}"));
                            }
                        }
                    }
                }
            }
        }

        let (order, duplicates) = Self::choose(&playlists, &hinted);
        let titles: Vec<BluRayTitle> = order
            .into_iter()
            .filter_map(|name| {
                let p = playlists.get(&name)?;
                Some(BluRayTitle {
                    playlist: name,
                    duration_ns: ns45k(p.length_45k()),
                    chapters: p.chapters().len(),
                    clips: p.items.iter().map(|i| i.clip().to_string()).collect(),
                    angles: p.angles(),
                    streams: p.streams.clone(),
                })
            })
            .collect();

        if titles.is_empty() {
            return Err(if Self::any_encrypted(files) { DiscError::Encrypted } else { DiscError::NoTitle });
        }
        let disc = BluRayDisc {
            location: location.clone(),
            titles,
            duplicates,
            playlists,
            names,
            clip_infos: Mutex::new(BTreeMap::new()),
        };
        if let Some(first_clip) = disc.playlists.get(&disc.titles[0].playlist).and_then(|p| p.items.first()).map(|i| i.clip()) {
            if disc.is_encrypted(first_clip) {
                return Err(DiscError::Encrypted);
            }
        }
        Ok(disc)
    }

    pub fn choose(playlists: &BTreeMap<String, BdPlaylist>, hinted: &BTreeSet<String>) -> (Vec<String>, BTreeMap<String, String>) {
        let long: Vec<(&String, &BdPlaylist)> = playlists.iter().filter(|(_, p)| ns45k(p.length_45k()) >= MINIMUM_NS).collect();
        let mut kept: Vec<(String, &BdPlaylist)> = Vec::new();
        let mut duplicates = BTreeMap::new();
        let mut seen: BTreeMap<String, String> = BTreeMap::new();
        for (name, p) in long {
            let sig: Vec<String> = p.items.iter().map(|i| format!("{}:{}:{}", i.clip(), i.in_time, i.out_time)).collect();
            let signature = sig.join(",");
            if let Some(first) = seen.get(&signature) {
                duplicates.insert(name.clone(), first.clone());
                continue;
            }
            seen.insert(signature, name.clone());
            kept.push((name.clone(), p));
        }
        let Some(longest) = kept.iter().map(|(_, p)| p.length_45k()).max() else { return (Vec::new(), duplicates) };
        let near: Vec<&(String, &BdPlaylist)> = kept.iter().filter(|(_, p)| p.length_45k() as f64 >= longest as f64 * 0.9).collect();
        let main = if near.len() >= 8 {
            near.iter()
                .max_by(|a, b| {
                    let sa = Self::sequential(a.1);
                    let sb = Self::sequential(b.1);
                    if (sa - sb).abs() > 0.001 {
                        return sa.partial_cmp(&sb).unwrap_or(Ordering::Equal);
                    }
                    let ca = a.1.chapters().len();
                    let cb = b.1.chapters().len();
                    if ca != cb {
                        return ca.cmp(&cb);
                    }
                    let ha = hinted.contains(&a.0);
                    let hb = hinted.contains(&b.0);
                    if ha != hb {
                        return ha.cmp(&hb);
                    }
                    b.0.cmp(&a.0)
                })
                .unwrap()
                .0
                .clone()
        } else {
            let second = 45_000i64;
            kept.iter()
                .max_by(|a, b| {
                    let la = a.1.length_45k();
                    let lb = b.1.length_45k();
                    if (la - lb).abs() > second {
                        return la.cmp(&lb);
                    }
                    let ha = hinted.contains(&a.0);
                    let hb = hinted.contains(&b.0);
                    if ha != hb {
                        return ha.cmp(&hb);
                    }
                    let ca = a.1.chapters().len();
                    let cb = b.1.chapters().len();
                    if ca != cb {
                        return ca.cmp(&cb);
                    }
                    b.0.cmp(&a.0)
                })
                .unwrap()
                .0
                .clone()
        };
        let mut rest: Vec<(String, &BdPlaylist)> = kept.into_iter().filter(|(n, _)| n != &main).collect();
        rest.sort_by(|a, b| b.1.length_45k().cmp(&a.1.length_45k()).then_with(|| a.0.cmp(&b.0)));
        let mut order = Vec::with_capacity(1 + rest.len());
        order.push(main);
        order.extend(rest.into_iter().map(|(n, _)| n));
        (order, duplicates)
    }

    pub fn sequential(p: &BdPlaylist) -> f64 {
        let numbers: Vec<i64> = p.items.iter().map(|i| i.clip().parse::<i64>().unwrap_or(0)).collect();
        if numbers.len() <= 1 {
            return 1.0;
        }
        let up = numbers.windows(2).filter(|w| w[1] > w[0]).count();
        up as f64 / (numbers.len() - 1) as f64
    }

    pub fn playlist(&self, name: &str) -> Option<&BdPlaylist> {
        self.playlists.get(name)
    }

    pub fn clip_source(&self, clip: &str) -> Option<Source> {
        self.location.files.open(&format!("BDMV/STREAM/{clip}.{}", self.names.stream))
    }

    pub fn clip_info(&self, clip: &str) -> Option<BdClipInfo> {
        if let Some(hit) = self.clip_infos.lock().ok()?.get(clip).cloned() {
            return hit;
        }
        let info = read_small(self.location.files.as_ref(), &format!("BDMV/CLIPINF/{clip}.{}", self.names.clip_info))
            .and_then(|d| BdClipInfo::parse(&d));
        if let Ok(mut guard) = self.clip_infos.lock() {
            guard.insert(clip.to_string(), info.clone());
        }
        info
    }

    pub fn is_encrypted(&self, clip: &str) -> bool {
        let Some(source) = self.clip_source(clip) else { return false };
        Self::encrypted_units(source.as_ref())
    }

    pub fn encrypted_units(source: &dyn crate::io::ByteSource) -> bool {
        let unit = 6144i64;
        let units = source.size() / unit;
        if units <= 0 {
            return false;
        }
        let mut encrypted = 0;
        let mut sampled = 0;
        for fraction in [0.0f64, 0.25, 0.5, 0.75] {
            let first = (units as f64 * fraction) as i64;
            for u in first..units.min(first + 4) {
                let Some(b) = source.read(u * unit, unit as usize) else { continue };
                sampled += 1;
                let copy_bits = b[0] >> 6;
                let broken = (0..32).filter(|&k| b[k * 192 + 4] != 0x47).count();
                if (broken > 4 && copy_bits != 0) || broken > 24 {
                    encrypted += 1;
                }
            }
        }
        sampled > 0 && encrypted * 2 >= sampled
    }

    fn any_encrypted(files: &dyn DiscFileSystem) -> bool {
        if exists_ci(files, "AACS") || exists_ci(files, "BDSVM") {
            return true;
        }
        let Some(stream) = resolve_ci(files, "BDMV/STREAM") else { return false };
        let Some(first) = files.entries(&stream).and_then(|v| v.into_iter().filter(|e| !e.is_directory).max_by_key(|e| e.size)) else {
            return false;
        };
        let Some(source) = files.open(&format!("{stream}/{}", first.name)) else { return false };
        Self::encrypted_units(source.as_ref())
    }
}

pub struct BluRayPlaylistReader {
    tracks: Vec<Track>,
    duration_ns: i64,
    chapters: Vec<Chapter>,
    disc: Arc<BluRayDisc>,
    playlist: BdPlaylist,
    starts: Vec<i64>,
    lengths: Vec<i64>,
    offered: BTreeMap<i64, Track>,
    index: usize,
    demuxers: VecDeque<(String, MpegTsReader)>,
    has_active: bool,
    shift_ns: i64,
    from_seek: bool,
    passed: BTreeSet<i64>,
    seen: BTreeSet<i64>,
    current: BTreeMap<i64, Track>,
    announce: BTreeSet<i64>,
}

impl BluRayPlaylistReader {
    pub fn open(disc: Arc<BluRayDisc>, playlist_name: Option<&str>) -> Result<BluRayPlaylistReader, DiscError> {
        let chosen = playlist_name
            .and_then(|n| disc.titles.iter().find(|t| t.playlist == n))
            .unwrap_or_else(|| disc.main_title())
            .clone();
        let playlist = disc.playlist(&chosen.playlist).ok_or(DiscError::NoTitle)?.clone();
        let mut starts = Vec::with_capacity(playlist.items.len());
        let mut lengths = Vec::with_capacity(playlist.items.len());
        let mut at = 0i64;
        for item in &playlist.items {
            starts.push(at);
            let length = ns45k(item.length_45k());
            lengths.push(length);
            at += length;
        }
        let duration_ns = at;
        let mut marks: Vec<i64> = Vec::new();
        for m in playlist.chapters() {
            if m.item >= playlist.items.len() {
                continue;
            }
            let item = &playlist.items[m.item];
            let ns = starts[m.item] + ns45k((m.time - item.in_time).max(0));
            if ns < at && (marks.is_empty() || ns >= *marks.last().unwrap() + 1_000_000_000) {
                marks.push(ns);
            }
        }
        if let Some(&first) = marks.first() {
            if first > 0 && first < 1_000_000_000 {
                marks[0] = 0;
            }
        }
        let chapters: Vec<Chapter> = marks.into_iter().map(|start_ns| Chapter { start_ns, title: None }).collect();

        let mut reader = BluRayPlaylistReader {
            tracks: Vec::new(),
            duration_ns,
            chapters,
            disc,
            playlist,
            starts,
            lengths,
            offered: BTreeMap::new(),
            index: 0,
            demuxers: VecDeque::new(),
            has_active: false,
            shift_ns: 0,
            from_seek: false,
            passed: BTreeSet::new(),
            seen: BTreeSet::new(),
            current: BTreeMap::new(),
            announce: BTreeSet::new(),
        };
        let first_tracks = reader.open_item(0).ok_or(DiscError::NoTitle)?.tracks().to_vec();
        let (tracks, offered) = Self::offered_tracks(&first_tracks, &reader.playlist.streams);
        reader.tracks = tracks;
        reader.offered = offered;
        for t in &reader.tracks {
            reader.current.insert(t.number, t.clone());
        }
        reader.enter(0, None);
        Ok(reader)
    }

    fn offered_tracks(clip_tracks: &[Track], streams: &[BdStream]) -> (Vec<Track>, BTreeMap<i64, Track>) {
        let listed: Vec<&BdStream> = streams
            .iter()
            .filter(|s| s.pid.is_some() && matches!(s.kind, BdStreamKind::Video | BdStreamKind::Audio | BdStreamKind::Subtitle))
            .collect();
        if listed.is_empty() {
            return (clip_tracks.to_vec(), BTreeMap::new());
        }
        let mut out: Vec<Track> = Vec::new();
        let mut offered = BTreeMap::new();
        let mut audio_seen = false;
        for kind in [BdStreamKind::Video, BdStreamKind::Audio, BdStreamKind::Subtitle] {
            for s in &listed {
                if s.kind != kind {
                    continue;
                }
                let Some(pid) = s.pid else { continue };
                let Some(mut t) = clip_tracks.iter().find(|c| c.number == pid).cloned() else { continue };
                if out.iter().any(|c| c.number == t.number) {
                    continue;
                }
                if let Some(ref lang) = s.language {
                    t.language = Some(lang.clone());
                }
                match kind {
                    BdStreamKind::Audio => {
                        t.is_default = !audio_seen;
                        audio_seen = true;
                    }
                    BdStreamKind::Subtitle => {
                        t.is_default = false;
                        t.is_forced = false;
                    }
                    _ => {}
                }
                offered.insert(t.number, t.clone());
                out.push(t);
            }
        }
        if out.is_empty() { (clip_tracks.to_vec(), BTreeMap::new()) } else { (out, offered) }
    }

    fn dressed(&self, t: Track) -> Track {
        let Some(o) = self.offered.get(&t.number) else { return t };
        let mut d = t;
        d.language = o.language.clone();
        d.is_default = o.is_default;
        d.is_forced = o.is_forced;
        d
    }

    fn same_configuration(a: &Track, b: &Track) -> bool {
        a.codec_id == b.codec_id
            && a.codec_private == b.codec_private
            && a.sample_rate == b.sample_rate
            && a.channels == b.channels
            && a.width == b.width
            && a.height == b.height
    }

    fn open_item(&mut self, i: usize) -> Option<&mut MpegTsReader> {
        let clip = self.playlist.items[i].clip().to_string();
        if let Some(pos) = self.demuxers.iter().position(|(c, _)| c == &clip) {
            let item = self.demuxers.remove(pos).unwrap();
            self.demuxers.push_back(item);
            return self.demuxers.back_mut().map(|(_, r)| r);
        }
        let source = self.disc.clip_source(&clip)?;
        let reader = MpegTsReader::open(source)?;
        self.demuxers.push_back((clip, reader));
        if self.demuxers.len() > 3 {
            self.demuxers.pop_front();
        }
        self.demuxers.back_mut().map(|(_, r)| r)
    }

    fn clip_target_90k(&self, i: usize, offset_ns: i64) -> i64 {
        self.playlist.items[i].in_time * 2 + offset_ns * 9 / 100_000
    }

    fn enter(&mut self, i: usize, offset_ns: Option<i64>) -> bool {
        if i >= self.playlist.items.len() {
            return false;
        }
        let prev_clip = if self.has_active { self.demuxers.back().map(|(c, _)| c.clone()) } else { None };
        let item_clip = self.playlist.items[i].clip().to_string();
        let item_in_time = self.playlist.items[i].in_time;
        let ep_map_points = self.disc.clip_info(&item_clip);
        let delta90 = {
            let Some(reader) = self.open_item(i) else { return false };
            Self::signed_delta(reader.start_pts_90k(), item_in_time * 2)
        };
        let target = self.clip_target_90k(i, offset_ns.unwrap_or(0));
        let Some(reader) = self.open_item(i) else { return false };
        let start_pts = reader.start_pts_90k();
        if Self::signed_delta(target, start_pts) <= 0 {
            reader.seek(0, None);
        } else {
            let seeked = {
                let video = reader.tracks().iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number);
                if let (Some(video), Some(info)) = (video, ep_map_points.as_ref()) {
                    if let Some(points) = info.entry_points.get(&video).filter(|v| !v.is_empty()) {
                        let pkt = if Self::signed_delta(points[0].pts, target) > 0 {
                            points[0].packet
                        } else {
                            let mut lo = 0usize;
                            let mut hi = points.len() - 1;
                            while lo < hi {
                                let mid = (lo + hi + 1) / 2;
                                if Self::signed_delta(points[mid].pts, target) <= 0 {
                                    lo = mid;
                                } else {
                                    hi = mid - 1;
                                }
                            }
                            points[lo].packet
                        };
                        reader.seek_byte_offset(pkt * 192);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                }
            };
            if !seeked {
                reader.seek(Self::signed_delta(target, start_pts) * 100_000 / 9, None);
            }
        }
        let r_tracks = reader.tracks().to_vec();
        self.shift_ns = delta90 * 100_000 / 9;
        self.index = i;
        self.has_active = true;
        self.passed.clear();
        self.seen.clear();
        self.from_seek = offset_ns.is_some();
        if prev_clip.as_deref() != Some(item_clip.as_str()) || offset_ns.is_some() {
            for t in r_tracks {
                if self.offered.contains_key(&t.number) || self.offered.is_empty() {
                    if let Some(c) = self.current.get(&t.number) {
                        if !Self::same_configuration(c, &t) {
                            self.announce.insert(t.number);
                            let d = self.dressed(t.clone());
                            self.current.insert(t.number, d);
                        }
                    }
                }
            }
        }
        true
    }

    fn signed_delta(a: i64, b: i64) -> i64 {
        let d = (a - b) & ((1i64 << 33) - 1);
        if d >= (1i64 << 32) { d - (1i64 << 33) } else { d }
    }
}

impl Reader for BluRayPlaylistReader {
    fn container(&self) -> Container {
        Container::MpegTs
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn chapters(&self) -> &[Chapter] {
        &self.chapters
    }

    fn disc_info(&self) -> Option<(&'static str, i64)> {
        Some(("Blu-ray", self.disc.location.files.total_bytes()))
    }

    fn capabilities(&self) -> u32 {
        CAP_CHAPTERS | CAP_DISC_INFO | CAP_KEYFRAME_SCAN
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.has_active {
            let p_opt = self.demuxers.back_mut().and_then(|(_, r)| r.next_packet());
            let Some(mut p) = p_opt else {
                if self.index + 1 < self.playlist.items.len() && self.enter(self.index + 1, None) {
                    continue;
                }
                self.has_active = false;
                return None;
            };
            if !self.offered.is_empty() && !self.offered.contains_key(&p.track) {
                continue;
            }
            let in_item = p.pts_ns + self.shift_ns;
            let kind = self.current.get(&p.track).map(|t| t.kind).unwrap_or(TrackKind::Other);
            let tracked = kind == TrackKind::Video || kind == TrackKind::Audio;
            if tracked {
                self.seen.insert(p.track);
            }
            if in_item >= self.lengths[self.index] {
                if tracked && in_item >= self.lengths[self.index] + 500_000_000 {
                    self.passed.insert(p.track);
                }
                if !self.seen.is_empty() && self.seen.is_subset(&self.passed) {
                    if !(self.index + 1 < self.playlist.items.len() && self.enter(self.index + 1, None)) {
                        self.has_active = false;
                        return None;
                    }
                }
                continue;
            }
            if in_item < 0 && !(self.from_seek && kind == TrackKind::Video) {
                continue;
            }
            let base = self.starts[self.index] + self.shift_ns;
            let mut format = p.format.take().map(|f| self.dressed(*f));
            if format.is_some() {
                self.announce.remove(&p.track);
            } else if self.announce.remove(&p.track) {
                format = self.current.get(&p.track).cloned();
            }
            if let Some(ref f) = format {
                self.current.insert(p.track, f.clone());
            }
            p.pts_ns += base;
            p.dts_ns = p.dts_ns.map(|d| d + base);
            p.format = format.map(Box::new);
            return Some(p);
        }
        None
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        let target = ns.clamp(0, (self.duration_ns - 1).max(0));
        let i = self.starts.iter().rposition(|&s| s <= target).unwrap_or(0);
        let offset = target - self.starts[i];
        self.enter(i, Some(offset));
    }

    fn scan_keyframes(&mut self, video_track: i64, progress: &mut dyn FnMut(i64, bool) -> bool) -> Option<KeyframeScan> {
        let mut keys = Vec::new();
        let mut changes = Vec::new();
        for (i, item) in self.playlist.items.iter().enumerate() {
            let source = self.disc.clip_source(item.clip())?;
            let mut reader = MpegTsReader::open(source)?;
            let shift = Self::signed_delta(reader.start_pts_90k(), item.in_time * 2) * 100_000 / 9;
            let mut noop = |_, _| true;
            let scanned = reader.scan_keyframes(video_track, &mut noop)?;
            let mut sorted_keys = scanned.keys;
            sorted_keys.sort_unstable();
            let mut first = true;
            for k in sorted_keys {
                let in_item = k + shift;
                if in_item < 0 || in_item >= self.lengths[i] {
                    continue;
                }
                let ns = self.starts[i] + in_item;
                if ns <= keys.last().copied().unwrap_or(-1) {
                    continue;
                }
                keys.push(ns);
                let change = first && i > 0;
                if change {
                    changes.push(ns);
                }
                first = false;
                if !progress(ns, change) {
                    return None;
                }
            }
        }
        Some(KeyframeScan { keys, changes, end_ns: self.duration_ns })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::containers::disc::bluray_files::{BdMark, BdPlaylistItem};

    #[test]
    fn obfuscation_prefers_sequential_and_longer_cuts() {
        let mut playlists = BTreeMap::new();
        let mut rng: u64 = 42;
        for n in 0..12usize {
            let mut order: Vec<usize> = (20..30).collect();
            let real = n == 5;
            if !real {
                for i in (1..order.len()).rev() {
                    rng = rng.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
                    let j = ((rng >> 33) as usize) % (i + 1);
                    order.swap(i, j);
                }
                let mut sorted = order.clone();
                sorted.sort();
                if order == sorted {
                    order.swap(0, 1);
                }
            }
            let items: Vec<BdPlaylistItem> = order
                .into_iter()
                .map(|c| BdPlaylistItem { clips: vec![format!("{c:05}")], in_time: 0, out_time: 10 * 45_000, connection: 1, stc_id: 0 })
                .collect();
            let marks: Vec<BdMark> = (0..(if real { 10 } else { 3 })).map(|m| BdMark { ty: 1, item: m, time: 0 }).collect();
            playlists.insert(format!("{:05}", 100 + n), BdPlaylist { items, marks, streams: Vec::new() });
        }
        let mut hinted = BTreeSet::new();
        hinted.insert("00107".to_string());
        let choice = BluRayDisc::choose(&playlists, &hinted);
        assert_eq!(choice.0.first().map(String::as_str), Some("00105"));
        assert_eq!(choice.0.len(), 12);

        let mut cuts = BTreeMap::new();
        cuts.insert(
            "00001".to_string(),
            BdPlaylist {
                items: (20..30)
                    .map(|c| BdPlaylistItem { clips: vec![format!("{c:05}")], in_time: 0, out_time: 600 * 45_000, connection: 1, stc_id: 0 })
                    .collect(),
                marks: Vec::new(),
                streams: Vec::new(),
            },
        );
        cuts.insert(
            "00002".to_string(),
            BdPlaylist {
                items: [21, 20, 22, 23, 24, 25, 26, 27, 28, 29, 31]
                    .into_iter()
                    .map(|c| BdPlaylistItem { clips: vec![format!("{c:05}")], in_time: 0, out_time: 600 * 45_000, connection: 1, stc_id: 0 })
                    .collect(),
                marks: Vec::new(),
                streams: Vec::new(),
            },
        );
        let empty = BTreeSet::new();
        assert_eq!(BluRayDisc::choose(&cuts, &empty).0, vec!["00002".to_string(), "00001".to_string()]);
    }
}
