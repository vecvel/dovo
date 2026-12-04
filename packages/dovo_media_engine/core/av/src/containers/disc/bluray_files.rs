//! Blu-ray navigation files (`index.bdmv`, `MovieObject.bdmv`, `PLAYLIST/*.mpls`, `CLIPINF/*.clpi`).

use std::collections::BTreeMap;

struct BigEndianBytes<'a> {
    b: &'a [u8],
    failed: bool,
}

impl<'a> BigEndianBytes<'a> {
    fn new(b: &'a [u8]) -> Self {
        Self { b, failed: false }
    }

    fn u8(&mut self, i: usize) -> i64 {
        if let Some(&v) = self.b.get(i) {
            v as i64
        } else {
            self.failed = true;
            0
        }
    }

    fn u16(&mut self, i: usize) -> i64 {
        (self.u8(i) << 8) | self.u8(i + 1)
    }

    fn u32(&mut self, i: usize) -> i64 {
        (self.u16(i) << 16) | self.u16(i + 2)
    }

    fn text(&mut self, i: usize, n: usize) -> String {
        if i + n <= self.b.len() {
            String::from_utf8_lossy(&self.b[i..i + n]).into_owned()
        } else {
            self.failed = true;
            String::new()
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BdObjectKind {
    Hdmv(i64),
    Bdj(String),
    None,
}

pub struct BdIndex {
    pub first_play: BdObjectKind,
    pub top_menu: BdObjectKind,
    pub titles: Vec<BdObjectKind>,
}

impl BdIndex {
    pub fn parse(data: &[u8]) -> Option<BdIndex> {
        let mut r = BigEndianBytes::new(data);
        if r.text(0, 4) != "INDX" {
            return None;
        }
        let start = r.u32(8) as usize;
        fn object(r: &mut BigEndianBytes, at: usize) -> BdObjectKind {
            let ty = r.u8(at) >> 6;
            match ty {
                1 => BdObjectKind::Hdmv(r.u16(at + 6)),
                2 => BdObjectKind::Bdj(r.text(at + 6, 5)),
                _ => BdObjectKind::None,
            }
        }
        let first_play = object(&mut r, start + 4);
        let top_menu = object(&mut r, start + 16);
        let count = r.u16(start + 28) as usize;
        let titles = (0..count).map(|i| object(&mut r, start + 30 + i * 12)).collect();
        if r.failed { None } else { Some(BdIndex { first_play, top_menu, titles }) }
    }
}

pub struct BdMovieObjects {
    pub playlists: Vec<Vec<i64>>,
}

impl BdMovieObjects {
    pub fn parse(data: &[u8]) -> Option<BdMovieObjects> {
        let mut r = BigEndianBytes::new(data);
        if r.text(0, 4) != "MOBJ" {
            return None;
        }
        let count = r.u16(40 + 8) as usize;
        let mut at = 40 + 10;
        let mut all = Vec::new();
        for _ in 0..count {
            let commands = r.u16(at + 2) as usize;
            at += 4;
            let mut played = Vec::new();
            for c in 0..commands {
                let op = at + c * 12;
                let group = (r.u8(op) >> 3) & 3;
                let sub_group = r.u8(op) & 7;
                let immediate = r.u8(op + 1) & 0x80 != 0;
                let branch = r.u8(op + 1) & 0x0F;
                if group == 0 && sub_group == 2 && branch <= 2 && immediate {
                    played.push(r.u32(op + 4));
                }
            }
            at += commands * 12;
            all.push(played);
            if r.failed {
                break;
            }
        }
        if r.failed && all.is_empty() { None } else { Some(BdMovieObjects { playlists: all }) }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BdStreamKind {
    Video,
    Audio,
    Subtitle,
    TextSubtitle,
    Interactive,
    SecondaryAudio,
    SecondaryVideo,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BdStream {
    pub kind: BdStreamKind,
    pub pid: Option<i64>,
    pub coding_type: i64,
    pub language: Option<String>,
}

#[derive(Clone, Debug)]
pub struct BdPlaylistItem {
    pub clips: Vec<String>,
    pub in_time: i64,
    pub out_time: i64,
    pub connection: i64,
    pub stc_id: i64,
}

impl BdPlaylistItem {
    pub fn clip(&self) -> &str {
        &self.clips[0]
    }

    pub fn length_45k(&self) -> i64 {
        (self.out_time - self.in_time).max(0)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct BdMark {
    pub ty: i64,
    pub item: usize,
    pub time: i64,
}

#[derive(Clone, Debug)]
pub struct BdPlaylist {
    pub items: Vec<BdPlaylistItem>,
    pub marks: Vec<BdMark>,
    pub streams: Vec<BdStream>,
}

impl BdPlaylist {
    pub fn length_45k(&self) -> i64 {
        self.items.iter().map(|i| i.length_45k()).sum()
    }

    pub fn angles(&self) -> i64 {
        self.items.iter().map(|i| i.clips.len() as i64).max().unwrap_or(1)
    }

    pub fn chapters(&self) -> Vec<BdMark> {
        self.marks.iter().copied().filter(|m| m.ty == 1).collect()
    }

    pub fn parse(data: &[u8]) -> Option<BdPlaylist> {
        let mut r = BigEndianBytes::new(data);
        if r.text(0, 4) != "MPLS" {
            return None;
        }
        let list_start = r.u32(8) as usize;
        let mark_start = r.u32(12) as usize;
        let item_count = r.u16(list_start + 6) as usize;
        let mut at = list_start + 10;
        let mut items = Vec::new();
        let mut streams = Vec::new();
        for index in 0..item_count {
            let length = r.u16(at) as usize;
            let body = at + 2;
            let mut clips = vec![r.text(body, 5)];
            let multi_angle = r.u8(body + 10) & 0x10 != 0;
            let connection = r.u8(body + 10) & 0x0F;
            let stc = r.u8(body + 11);
            let in_time = r.u32(body + 12);
            let out_time = r.u32(body + 16);
            let mut next = body + 32;
            if multi_angle {
                let angles = r.u8(next);
                next += 2;
                for _ in 1..angles.max(1) {
                    clips.push(r.text(next, 5));
                    next += 10;
                }
            }
            if index == 0 {
                streams = Self::stn(&mut r, next);
            }
            if r.failed {
                return None;
            }
            items.push(BdPlaylistItem { clips, in_time, out_time, connection, stc_id: stc });
            at = body + length;
        }
        let mut marks = Vec::new();
        if mark_start > 0 {
            let count = r.u16(mark_start + 4) as usize;
            for i in 0..count {
                let m = mark_start + 6 + i * 14;
                marks.push(BdMark { ty: r.u8(m + 1), item: r.u16(m + 2) as usize, time: r.u32(m + 4) });
            }
        }
        if r.failed || items.is_empty() { None } else { Some(BdPlaylist { items, marks, streams }) }
    }

    fn stn(r: &mut BigEndianBytes, at: usize) -> Vec<BdStream> {
        let video = r.u8(at + 4);
        let audio = r.u8(at + 5);
        let pg = r.u8(at + 6);
        let ig = r.u8(at + 7);
        let sec_audio = r.u8(at + 8);
        let sec_video = r.u8(at + 9);
        let mut i = at + 16;
        let mut out = Vec::new();
        fn read_entry(r: &mut BigEndianBytes, i: &mut usize, kind: BdStreamKind, out: &mut Vec<BdStream>) {
            let entry_length = r.u8(*i) as usize;
            let ty = r.u8(*i + 1);
            let pid = match ty {
                1 => Some(r.u16(*i + 2)),
                3 => Some(r.u16(*i + 3)),
                _ => None,
            };
            *i += 1 + entry_length;
            let attr_len = r.u8(*i) as usize;
            let coding = r.u8(*i + 1);
            let language = match coding {
                0x03 | 0x04 | 0x80..=0x86 | 0xA1 | 0xA2 => Some(r.text(*i + 3, 3)),
                0x90 | 0x91 => Some(r.text(*i + 2, 3)),
                0x92 => Some(r.text(*i + 3, 3)),
                _ => None,
            };
            *i += 1 + attr_len;
            let resolved = if kind == BdStreamKind::Subtitle && coding == 0x92 { BdStreamKind::TextSubtitle } else { kind };
            out.push(BdStream { kind: resolved, pid, coding_type: coding, language: language.and_then(|c| BdPlaylist::language(&c)) });
        }
        for _ in 0..video {
            read_entry(r, &mut i, BdStreamKind::Video, &mut out);
        }
        for _ in 0..audio {
            read_entry(r, &mut i, BdStreamKind::Audio, &mut out);
        }
        for _ in 0..pg {
            read_entry(r, &mut i, BdStreamKind::Subtitle, &mut out);
        }
        for _ in 0..ig {
            read_entry(r, &mut i, BdStreamKind::Interactive, &mut out);
        }
        for _ in 0..sec_audio {
            read_entry(r, &mut i, BdStreamKind::SecondaryAudio, &mut out);
            let n = r.u8(i) as usize;
            i += 2 + n + (n & 1);
        }
        for _ in 0..sec_video {
            read_entry(r, &mut i, BdStreamKind::SecondaryVideo, &mut out);
            let a = r.u8(i) as usize;
            i += 2 + a + (a & 1);
            let p = r.u8(i) as usize;
            i += 2 + p + (p & 1);
        }
        if r.failed {
            out.into_iter().filter(|s| matches!(s.kind, BdStreamKind::Video | BdStreamKind::Audio | BdStreamKind::Subtitle)).collect()
        } else {
            out
        }
    }

    fn language(code: &str) -> Option<String> {
        let c = code.to_ascii_lowercase();
        if c.len() == 3 && c.chars().all(|ch| ch.is_ascii_alphabetic()) && c != "und" { Some(c) } else { None }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct BdEntryPoint {
    pub pts: i64,
    pub packet: i64,
}

#[derive(Clone)]
pub struct BdClipInfo {
    pub streams: Vec<(i64, i64)>,
    pub entry_points: BTreeMap<i64, Vec<BdEntryPoint>>,
    pub presentation: Option<(i64, i64)>,
}

impl BdClipInfo {
    pub fn parse(data: &[u8]) -> Option<BdClipInfo> {
        let mut r = BigEndianBytes::new(data);
        if r.text(0, 4) != "HDMV" {
            return None;
        }
        let seq_start = r.u32(8) as usize;
        let prog_start = r.u32(12) as usize;
        let cpi_start = r.u32(16) as usize;

        let mut pres = None;
        if seq_start > 0 && r.u8(seq_start + 5) > 0 && r.u8(seq_start + 10) > 0 {
            let stc = seq_start + 12;
            pres = Some((r.u32(stc + 6), r.u32(stc + 10)));
        }
        let presentation = if r.failed { None } else { pres };

        let mut streams = Vec::new();
        if prog_start > 0 && r.u8(prog_start + 5) > 0 {
            let count = r.u8(prog_start + 6 + 6) as usize;
            let mut i = prog_start + 6 + 8;
            for _ in 0..count {
                let pid = r.u16(i);
                let length = r.u8(i + 2) as usize;
                streams.push((pid, r.u8(i + 3)));
                i += 3 + length;
            }
        }

        let mut entry_points = BTreeMap::new();
        if cpi_start > 0 && r.u32(cpi_start) > 0 && (r.u16(cpi_start + 4) & 0x0F) == 1 {
            let map = cpi_start + 6;
            let pids = r.u8(map + 1) as usize;
            for p in 0..pids {
                let e = map + 2 + p * 12;
                let pid = r.u16(e);
                let coarse_count = (((r.u8(e + 3) & 0x03) << 14) | (r.u16(e + 4) >> 2)) as usize;
                let fine_count = (((r.u8(e + 5) & 0x03) << 16) | r.u16(e + 6)) as usize;
                let table = map + r.u32(e + 8) as usize;
                let fine_table = table + r.u32(table) as usize;
                let mut coarse = Vec::with_capacity(coarse_count);
                for c in 0..coarse_count {
                    let at = table + 4 + c * 8;
                    let word = r.u32(at);
                    coarse.push(((word >> 14) as usize, word & 0x3FFF, r.u32(at + 4)));
                }
                let mut list = Vec::with_capacity(fine_count);
                for (ci, &(fine, pts_hi, pkt_hi)) in coarse.iter().enumerate() {
                    let end = if ci + 1 < coarse.len() { coarse[ci + 1].0 } else { fine_count };
                    if fine > end || end > fine_count {
                        break;
                    }
                    for f in fine..end {
                        let word = r.u32(fine_table + f * 4);
                        let pts_fine = (word >> 17) & 0x7FF;
                        let packet_fine = word & 0x1_FFFF;
                        let pts = ((pts_hi & !1) << 19) | (pts_fine << 9);
                        let packet = (pkt_hi & !0x1_FFFF) | packet_fine;
                        list.push(BdEntryPoint { pts, packet });
                    }
                }
                if !r.failed {
                    entry_points.insert(pid, list);
                }
            }
        }
        Some(BdClipInfo { streams, entry_points, presentation })
    }
}
