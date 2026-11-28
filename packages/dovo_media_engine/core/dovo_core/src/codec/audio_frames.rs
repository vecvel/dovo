//! Audio elementary-stream framing for the readers. Transport streams, AVI and ASF carry audio as a
//! byte stream whose packets need not line up with codec frames; the splitter finds each frame by
//! its header and hands out one frame per packet with its time:
//!
//! - AAC in ADTS (ISO/IEC 13818-7 / 14496-3): headers dropped, the AudioSpecificConfig built;
//! - AC-3 and E-AC-3 (ETSI TS 102 366): an independent frame plus its dependent frames is one packet;
//! - MPEG-1/2 audio layers I–III (ISO/IEC 11172-3, 13818-3);
//! - DTS (ETSI TS 102 114): the core frame plus its DTS-HD extension substream.
//!
//! A frame's time is the time of the chunk it starts in, if that time is still unused; later
//! frames of the same chunk count on by their length.

use std::collections::VecDeque;

use super::bits::{BitReader, ZeroPadBits};

/// What one frame header says.
#[derive(Clone, Debug, PartialEq)]
pub struct FrameHeader {
    pub length: usize,
    pub sample_rate: f64,
    pub channels: i64,
    /// Samples per channel in the frame.
    pub samples: i64,
    pub codec_id: String,
    /// The codec configuration (an AudioSpecificConfig for ADTS).
    pub config: Option<Vec<u8>>,
    /// E-AC-3: false for a dependent substream frame (it joins the frame before it).
    pub independent: bool,
    /// The header bytes that precede the payload a packet keeps (ADTS: 7 or 9).
    pub strip: usize,
}

impl FrameHeader {
    fn new(length: usize, sample_rate: f64, channels: i64, samples: i64, codec_id: &str) -> FrameHeader {
        FrameHeader { length, sample_rate, channels, samples, codec_id: codec_id.to_string(), config: None, independent: true, strip: 0 }
    }

    pub fn duration_ns(&self) -> i64 {
        if self.sample_rate > 0.0 { (self.samples as f64 / self.sample_rate * 1_000_000_000.0) as i64 } else { 0 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FrameKind {
    Adts,
    Ac3,
    Mpeg,
    Dts,
    /// DTS-HD extension substreams with no core frame before them (a lossless-only DTS-HD file):
    /// the format comes from the file's audio presentation header.
    DtsSubstream { sample_rate: f64, channels: i64, samples: i64 },
}

pub enum Parse {
    Frame(FrameHeader),
    NeedMore,
    Invalid,
}

pub const AAC_RATES: [f64; 13] =
    [96000.0, 88200.0, 64000.0, 48000.0, 44100.0, 32000.0, 24000.0, 22050.0, 16000.0, 12000.0, 11025.0, 8000.0, 7350.0];

/// The frame header at `i` of `b`.
pub fn header(kind: FrameKind, b: &[u8], i: usize) -> Parse {
    match kind {
        FrameKind::Adts => adts(b, i),
        FrameKind::Ac3 => ac3(b, i),
        FrameKind::Mpeg => mpeg(b, i),
        FrameKind::Dts => dts(b, i),
        FrameKind::DtsSubstream { sample_rate, channels, samples } => dts_substream(b, i, sample_rate, channels, samples),
    }
}

/// The header at the start of `b` when it is a whole valid one.
pub fn frame_header(kind: FrameKind, b: &[u8]) -> Option<FrameHeader> {
    match header(kind, b, 0) {
        Parse::Frame(h) => Some(h),
        _ => None,
    }
}

fn adts(b: &[u8], i: usize) -> Parse {
    if i + 7 > b.len() {
        return Parse::NeedMore;
    }
    if b[i] != 0xFF || b[i + 1] & 0xF6 != 0xF0 {
        return Parse::Invalid;
    }
    let protection_absent = b[i + 1] & 1 == 1;
    let profile = (b[i + 2] >> 6) as usize;
    let rate_index = ((b[i + 2] >> 2) & 0x0F) as usize;
    let channel_config = ((b[i + 2] & 1) << 2 | b[i + 3] >> 6) as i64;
    let length = ((b[i + 3] & 3) as usize) << 11 | (b[i + 4] as usize) << 3 | (b[i + 5] >> 5) as usize;
    let blocks = (b[i + 6] & 3) as i64 + 1;
    let header_length = if protection_absent { 7 } else { 9 };
    if rate_index >= 13 || length <= header_length {
        return Parse::Invalid;
    }
    let object_type = profile + 1;
    let asc = (object_type << 11 | rate_index << 7 | (channel_config as usize) << 3) as u16;
    let mut h = FrameHeader::new(
        length,
        AAC_RATES[rate_index],
        if channel_config == 7 { 8 } else { channel_config.max(1) },
        1024 * blocks,
        "A_AAC",
    );
    h.config = Some(vec![(asc >> 8) as u8, (asc & 0xFF) as u8]);
    h.strip = header_length;
    Parse::Frame(h)
}

const AC3_WORDS48: [usize; 19] = [64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 640, 768, 896, 1024, 1152, 1280];
const AC3_WORDS44: [usize; 19] = [69, 87, 104, 121, 139, 174, 208, 243, 278, 348, 417, 487, 557, 696, 835, 975, 1114, 1253, 1393];
pub const ACMOD_CHANNELS: [i64; 8] = [2, 1, 2, 3, 3, 4, 4, 5];

fn ac3(b: &[u8], i: usize) -> Parse {
    if i + 8 > b.len() {
        return Parse::NeedMore;
    }
    if b[i] != 0x0B || b[i + 1] != 0x77 {
        return Parse::Invalid;
    }
    let bsid = b[i + 5] >> 3;
    if bsid <= 10 {
        let fscod = (b[i + 4] >> 6) as usize;
        let code = (b[i + 4] & 0x3F) as usize;
        if fscod >= 3 || code >= 38 {
            return Parse::Invalid;
        }
        let words = match fscod {
            0 => AC3_WORDS48[code / 2],
            1 => AC3_WORDS44[code / 2] + (code & 1),
            _ => AC3_WORDS48[code / 2] * 3 / 2,
        };
        let pair = [b[i + 6], b[i + 7]];
        let mut bits = BitReader::new(&pair);
        let acmod = bits.read(3).unwrap_or(0);
        if acmod & 1 == 1 && acmod != 1 {
            bits.skip(2);
        }
        if acmod & 4 != 0 {
            bits.skip(2);
        }
        if acmod == 2 {
            bits.skip(2);
        }
        let lfe = bits.read(1).unwrap_or(0);
        return Parse::Frame(FrameHeader::new(
            words * 2,
            [48000.0, 44100.0, 32000.0][fscod],
            ACMOD_CHANNELS[acmod as usize] + lfe,
            1536,
            "A_AC3",
        ));
    }
    if bsid > 16 {
        return Parse::Invalid;
    }
    let strmtyp = b[i + 2] >> 6;
    // Swift precedence: `x << 8 | y + 1` is `((x << 8) | y) + 1`.
    let size = ((((b[i + 2] & 7) as usize) << 8 | b[i + 3] as usize) + 1) * 2;
    let fscod = (b[i + 4] >> 6) as usize;
    let (rate, blocks) = if fscod == 3 {
        let fscod2 = ((b[i + 4] >> 4) & 3) as usize;
        if fscod2 >= 3 {
            return Parse::Invalid;
        }
        ([24000.0, 22050.0, 16000.0][fscod2], 6)
    } else {
        ([48000.0, 44100.0, 32000.0][fscod], [1, 2, 3, 6][((b[i + 4] >> 4) & 3) as usize])
    };
    let acmod = ((b[i + 4] >> 1) & 7) as usize;
    let lfe = (b[i + 4] & 1) as i64;
    if size < 8 || strmtyp >= 3 {
        return Parse::Invalid;
    }
    let mut h = FrameHeader::new(size, rate, ACMOD_CHANNELS[acmod] + lfe, 256 * blocks, "A_EAC3");
    h.independent = strmtyp != 1;
    Parse::Frame(h)
}

const BITRATES: [[i64; 15]; 5] = [
    [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
    [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
];

fn mpeg(b: &[u8], i: usize) -> Parse {
    if i + 4 > b.len() {
        return Parse::NeedMore;
    }
    if b[i] != 0xFF || b[i + 1] & 0xE0 != 0xE0 {
        return Parse::Invalid;
    }
    let version = ((b[i + 1] >> 3) & 3) as i64;
    let layer = 4 - ((b[i + 1] >> 1) & 3) as i64;
    let bitrate_index = (b[i + 2] >> 4) as usize;
    let rate_index = ((b[i + 2] >> 2) & 3) as usize;
    let padding = ((b[i + 2] >> 1) & 1) as i64;
    let mono = b[i + 3] >> 6 == 3;
    if version == 1 || layer >= 4 || bitrate_index >= 15 || rate_index >= 3 {
        return Parse::Invalid;
    }
    let v1 = version == 3;
    let table = if v1 { (layer - 1) as usize } else if layer == 1 { 3 } else { 4 };
    let bitrate = BITRATES[table][bitrate_index] * 1000;
    let rate = [44100i64, 48000, 32000][rate_index] >> if v1 { 0 } else if version == 2 { 1 } else { 2 };
    let (mut length, samples) = match layer {
        1 => ((12 * bitrate / rate + padding) * 4, 384),
        2 => (144 * bitrate / rate + padding, 1152),
        _ => ((if v1 { 144 } else { 72 }) * bitrate / rate + padding, if v1 { 1152 } else { 576 }),
    };
    if bitrate_index == 0 {
        // Free format exists for layers II and III in practice; layer I "frames" are chance bytes.
        if layer <= 1 {
            return Parse::Invalid;
        }
        // The frame runs to the next header of the same stream (at most 640 kbit/s).
        let span = 2 * (if layer == 1 { 48 } else if v1 { 144 } else { 72 }) * 640_000 / rate + 8;
        let limit = b.len().min(i + span as usize);
        let mut k = i + 4;
        while k + 3 < limit
            && !(b[k] == b[i] && b[k + 1] == b[i + 1] && b[k + 2] & 0xFC == b[i + 2] & 0xFC && b[k + 3] & 0xC0 == b[i + 3] & 0xC0)
        {
            k += 1;
        }
        if k + 3 >= limit {
            return if limit == b.len() { Parse::NeedMore } else { Parse::Invalid };
        }
        length = (k - i) as i64;
    }
    if length <= 4 {
        return Parse::Invalid;
    }
    Parse::Frame(FrameHeader::new(length as usize, rate as f64, if mono { 1 } else { 2 }, samples, &format!("A_MPEG/L{layer}")))
}

/// What a DTS core frame header says (ETSI TS 102 114 §5.3).
#[derive(Clone, Debug, PartialEq)]
pub struct DtsCoreHeader {
    /// 32-sample blocks in the frame (NBLKS + 1).
    pub blocks: i64,
    /// Bytes in the core frame (FSIZE + 1).
    pub frame_size: usize,
    pub amode: usize,
    pub sample_rate: i64,
    pub lfe: bool,
}

impl DtsCoreHeader {
    /// Main channels per AMODE (ETSI TS 102 114 table 5-4).
    pub const AMODE_CHANNELS: [i64; 16] = [1, 2, 2, 2, 2, 3, 3, 4, 4, 5, 6, 6, 6, 7, 8, 8];
    const RATES: [i64; 16] = [0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 0, 0];

    pub fn samples(&self) -> i64 {
        self.blocks * 32
    }

    /// The header at the start of `data`, or None when there is no valid core frame there.
    pub fn parse(data: &[u8]) -> Option<DtsCoreHeader> {
        if data.len() < 16 {
            return None;
        }
        let mut b = ZeroPadBits::new(data);
        if b.read(32) != 0x7FFE_8001 {
            return None;
        }
        b.skip(6);
        let cpf = b.bit();
        let nblks = b.read(7) as i64;
        let fsize = b.read(14) as usize;
        let amode = b.read(6) as usize;
        let sfreq = b.read(4) as usize;
        b.skip(5 + 1 + 1 + 1 + 1 + 1 + 3 + 1 + 1);
        let lff = b.read(2);
        let _ = cpf;
        if nblks < 5 || fsize < 95 || sfreq >= Self::RATES.len() || Self::RATES[sfreq] <= 0 || amode >= Self::AMODE_CHANNELS.len() {
            return None;
        }
        Some(DtsCoreHeader { blocks: nblks + 1, frame_size: fsize + 1, amode, sample_rate: Self::RATES[sfreq], lfe: lff == 1 || lff == 2 })
    }
}

/// The size of the DTS-HD extension substream frame at `e` (sync 64 58 20 25).
fn substream_length(b: &[u8], e: usize) -> usize {
    let six = [b[e + 4], b[e + 5], b[e + 6], b[e + 7], b[e + 8], b[e + 9]];
    let mut bits = BitReader::new(&six);
    bits.skip(10);
    let wide = bits.flag();
    bits.skip(if wide { 12 } else { 8 });
    (bits.read(if wide { 20 } else { 16 }).unwrap_or(0) + 1) as usize
}

fn is_substream(b: &[u8], e: usize) -> bool {
    b[e] == 0x64 && b[e + 1] == 0x58 && b[e + 2] == 0x20 && b[e + 3] == 0x25
}

fn dts(b: &[u8], i: usize) -> Parse {
    if i + 16 > b.len() {
        return Parse::NeedMore;
    }
    if b[i] != 0x7F || b[i + 1] != 0xFE || b[i + 2] != 0x80 || b[i + 3] != 0x01 {
        return Parse::Invalid;
    }
    let Some(core) = DtsCoreHeader::parse(&b[i..i + 16]) else { return Parse::Invalid };
    let mut length = core.frame_size;
    // A DTS-HD extension substream right after the core belongs to the same frame.
    let e = i + length;
    if e + 12 > b.len() {
        return Parse::NeedMore;
    }
    if is_substream(b, e) {
        length += substream_length(b, e);
    }
    Parse::Frame(FrameHeader::new(
        length,
        core.sample_rate as f64,
        DtsCoreHeader::AMODE_CHANNELS[core.amode] + if core.lfe { 1 } else { 0 },
        core.samples(),
        "A_DTS",
    ))
}

fn dts_substream(b: &[u8], i: usize, rate: f64, channels: i64, samples: i64) -> Parse {
    if i + 12 > b.len() {
        return Parse::NeedMore;
    }
    if !is_substream(b, i) {
        return Parse::Invalid;
    }
    Parse::Frame(FrameHeader::new(substream_length(b, i), rate, channels, samples, "A_DTS"))
}

/// One frame the splitter found: its payload, time and header.
pub struct SplitFrame {
    pub data: Vec<u8>,
    pub pts_ns: Option<i64>,
    pub header: FrameHeader,
}

/// Splits an audio byte stream into timed frames.
pub struct FrameSplitter {
    pub kind: FrameKind,
    /// The first frame's header (the track's format).
    pub format: Option<FrameHeader>,
    buffer: Vec<u8>,
    start: usize,
    /// The stream offset of buffer[0].
    base: i64,
    marks: VecDeque<(i64, i64)>,
    next_pts_ns: Option<i64>,
    /// Bytes per second when each pushed time is that of the chunk's first byte (constant bit
    /// rate AVI audio): a frame starting inside a chunk is timed by its place in it. 0: each time
    /// is the time of the first frame that starts in the chunk (MPEG PES).
    pub byte_rate: f64,
}

impl FrameSplitter {
    pub fn new(kind: FrameKind) -> FrameSplitter {
        FrameSplitter { kind, format: None, buffer: Vec::new(), start: 0, base: 0, marks: VecDeque::new(), next_pts_ns: None, byte_rate: 0.0 }
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.start = 0;
        self.base = 0;
        self.marks.clear();
        self.next_pts_ns = None;
    }

    /// Appends a chunk whose first byte has `pts_ns`.
    pub fn push(&mut self, bytes: &[u8], pts_ns: Option<i64>) {
        // Times of chunks already passed by are spent (only the one the read position is in may
        // still apply), so a stream without valid frames doesn't pile them up.
        while self.marks.len() >= 2 && self.marks[1].0 <= self.base + self.start as i64 {
            self.marks.pop_front();
        }
        if let Some(pts) = pts_ns {
            self.marks.push_back((self.base + self.buffer.len() as i64, pts));
        }
        if self.start > 65536 && self.start * 2 > self.buffer.len() {
            self.buffer.drain(..self.start);
            self.base += self.start as i64;
            self.start = 0;
        }
        self.buffer.extend_from_slice(bytes);
    }

    /// The next whole frame. With `last`, the stream's last frame is handed out without waiting
    /// to see what follows it.
    pub fn next(&mut self, last: bool) -> Option<SplitFrame> {
        let kind = self.kind;
        while self.start < self.buffer.len() {
            let all = &self.buffer;
            let h = match header(kind, all, self.start) {
                Parse::NeedMore => return None,
                Parse::Invalid => {
                    self.start += 1;
                    continue;
                }
                Parse::Frame(h) => h,
            };
            // The stream's last frame cut short goes out as it is (the decoder makes what it can).
            if !(self.start + h.length <= all.len() || last && h.independent && all.len() - self.start > 4) {
                return None;
            }
            let mut end = (self.start + h.length).min(all.len());
            if kind == FrameKind::Ac3 && h.independent {
                // Dependent E-AC-3 frames after this one join it.
                loop {
                    match header(kind, all, end) {
                        Parse::Frame(d) if !d.independent => {
                            if end + d.length > all.len() {
                                return None;
                            }
                            end += d.length;
                            continue;
                        }
                        Parse::NeedMore if !last => return None,
                        _ => break,
                    }
                }
            } else if !h.independent {
                self.start = end;
                continue;
            }
            let offset = self.base + self.start as i64;
            let mut pts: Option<i64> = None;
            let mut mark_offset = offset;
            while let Some(&(at, time)) = self.marks.front() {
                if at > offset {
                    break;
                }
                pts = Some(time);
                mark_offset = at;
                self.marks.pop_front();
            }
            if let Some(at) = pts {
                if self.byte_rate > 0.0 {
                    pts = Some(at + ((offset - mark_offset) as f64 * 1e9 / self.byte_rate).round() as i64);
                }
            }
            let frame_start = self.start + h.strip;
            let data = all[frame_start..end].to_vec();
            self.start = end;
            if self.format.is_none() {
                self.format = Some(h.clone());
            }
            let time = pts.or(self.next_pts_ns);
            if let Some(t) = time {
                self.next_pts_ns = Some(t + h.duration_ns());
            }
            return Some(SplitFrame { data, pts_ns: time, header: h });
        }
        None
    }
}

/// A frame's length in nanoseconds when the track gives none (laced audio, packets without a duration).
pub fn frame_duration_ns(t: &crate::media::Track) -> Option<i64> {
    if t.kind != crate::media::TrackKind::Audio || t.sample_rate <= 0.0 {
        return None;
    }
    let frames = match t.codec_id.as_str() {
        id if id == "A_AAC" || id.starts_with("A_AAC/") => 1024.0,
        "A_AC3" | "A_EAC3" => 1536.0,
        "A_MPEG/L3" => {
            if t.sample_rate < 32000.0 {
                576.0
            } else {
                1152.0
            }
        }
        "A_MPEG/L2" => 1152.0,
        "A_MPEG/L1" => 384.0,
        "A_OPUS" => return Some(20_000_000),
        _ => return None,
    };
    Some(crate::io::ns(frames / t.sample_rate * 1_000_000_000.0))
}
