//! Theora I and VP3.1 video decoder.

use crate::decoders::video::{VideoColour, VideoDecoder, VideoPicture};
use crate::media::Track;

use super::headers::{self, TheoraBitReader, TheoraInfo, TheoraSetup};
use super::layout::{TheoraFrame, TheoraLayout};
use super::tables::{
    MODE_ALPHABETS, MODE_GOLDEN_MV, MODE_INTER_MV, MODE_INTER_MV_FOUR, MODE_INTER_MV_LAST,
    MODE_INTER_MV_LAST2, MODE_INTER_NO_MV, MODE_INTRA, MOTION_CODE,
};

struct StreamState {
    decoder: TheoraFrameDecoder,
    colour: VideoColour,
    aspect: Option<(u32, u32)>,
}

/// Software Theora I / VP3.1 video decoder.
pub struct TheoraDecoder {
    track_colour: VideoColour,
    track_aspect: Option<(u32, u32)>,
    stream: TheoraFrameDecoder,
    stream_colour: VideoColour,
    stream_aspect: Option<(u32, u32)>,
    /// Header packets `stream` was made from, and new ones being collected.
    headers: Vec<Vec<u8>>,
    pending_headers: Vec<Vec<u8>>,
    /// VP3 streams have no header packets and use VP3's fixed setup.
    vp3: bool,
}

impl TheoraDecoder {
    /// Opens a Theora or VP3.1 decoder from `track`.
    pub fn open_track(track: &Track) -> Option<Self> {
        match track.codec_id.as_str() {
            "V_THEORA" => Self::new(track),
            "V_QUICKTIME/VP31" => Self::vp31(
                track,
                track.width.max(0) as usize,
                track.height.max(0) as usize,
            ),
            "V_MS/VFW/FOURCC" => {
                let (w, h, tag) = vfw_info(track)?;
                if tag == "VP31" {
                    Self::vp31(track, w, h)
                } else {
                    None
                }
            }
            _ => None,
        }
    }

    /// Creates a Theora decoder from a `"V_THEORA"` track with Xiph-laced `codec_private`.
    pub fn new(track: &Track) -> Option<Self> {
        if track.codec_id != "V_THEORA" {
            return None;
        }
        let config = track.codec_private.as_deref()?;
        let headers = headers::split_xiph_laced(config)?;
        Self::from_headers(&headers, track)
    }

    /// Creates a Theora decoder from pre-split header packets.
    pub fn from_headers(headers: &[Vec<u8>], track: &Track) -> Option<Self> {
        let state = Self::make_stream(headers, None)?;
        Some(Self {
            track_colour: track_colour(track),
            track_aspect: track_aspect(track),
            stream: state.decoder,
            stream_colour: state.colour,
            stream_aspect: state.aspect,
            headers: headers.to_vec(),
            pending_headers: Vec::new(),
            vp3: false,
        })
    }

    /// Creates a VP3.1 decoder for a track with FourCC `VP31` (AVI, QuickTime).
    pub fn vp31(track: &Track, width: usize, height: usize) -> Option<Self> {
        let (info, setup) = headers::vp3(width, height)?;
        let stream = TheoraFrameDecoder::new(info, setup, Some(1));
        Some(Self {
            track_colour: track_colour(track),
            track_aspect: track_aspect(track),
            stream,
            stream_colour: VideoColour::default(),
            stream_aspect: None,
            headers: Vec::new(),
            pending_headers: Vec::new(),
            vp3: true,
        })
    }

    fn take_header(&mut self, packet: &[u8]) {
        let Some(&first) = packet.first() else {
            return;
        };
        match first {
            0x80 => self.pending_headers = vec![packet.to_vec()],
            0x81 | 0x82 => {
                if self.pending_headers.is_empty() {
                    return;
                }
                self.pending_headers.push(packet.to_vec());
            }
            _ => return,
        }
        if first != 0x82 {
            return;
        }
        let set = std::mem::take(&mut self.pending_headers);
        if identity_headers(&set) == identity_headers(&self.headers) {
            return;
        }
        if let Some(state) = Self::make_stream(&set, None) {
            self.stream = state.decoder;
            self.stream_colour = state.colour;
            self.stream_aspect = state.aspect;
            self.headers = set;
        }
    }

    fn make_stream(headers: &[Vec<u8>], vp3_version: Option<i32>) -> Option<StreamState> {
        let (info, setup) = headers::parse_headers(headers)?;
        let colour = match info.color_space {
            1 => VideoColour {
                primaries: Some(6),
                transfer: None,
                matrix: Some(6),
                full_range: false,
            },
            2 => VideoColour {
                primaries: Some(5),
                transfer: None,
                matrix: Some(5),
                full_range: false,
            },
            _ => VideoColour::default(),
        };
        let aspect = reduced_sar(info.aspect_numerator as u64, info.aspect_denominator as u64);
        let decoder = TheoraFrameDecoder::new(info, setup, vp3_version);
        Some(StreamState {
            decoder,
            colour,
            aspect,
        })
    }

    fn effective_colour(&self) -> VideoColour {
        VideoColour {
            primaries: self.track_colour.primaries.or(self.stream_colour.primaries),
            transfer: self.track_colour.transfer.or(self.stream_colour.transfer),
            matrix: self.track_colour.matrix.or(self.stream_colour.matrix),
            full_range: self.track_colour.full_range,
        }
    }
}

impl VideoDecoder for TheoraDecoder {
    fn width(&self) -> usize {
        self.stream.info.picture_width
    }

    fn height(&self) -> usize {
        self.stream.info.picture_height
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _dts_ns: Option<i64>,
        _keyframe: bool,
    ) -> Vec<VideoPicture> {
        let colour = self.effective_colour();
        let sar = self.track_aspect.or(self.stream_aspect);
        let Some(&first) = packet.first() else {
            return self
                .stream
                .previous
                .map(|prev| vec![self.stream.output_picture(prev, pts_ns, colour, sar)])
                .unwrap_or_default();
        };
        if !self.vp3 && (first & 0x80) != 0 {
            self.take_header(packet);
            return Vec::new();
        }
        self.stream
            .decode(packet, pts_ns, colour, sar)
            .into_iter()
            .collect()
    }

    fn reset(&mut self) {
        self.stream.reset();
        self.pending_headers.clear();
    }
}

fn identity_headers(set: &[Vec<u8>]) -> Vec<&[u8]> {
    set.iter()
        .filter(|h| h.first().copied() != Some(0x81))
        .map(|h| h.as_slice())
        .collect()
}

fn track_colour(track: &Track) -> VideoColour {
    let clean = |v: Option<i64>| v.map(|x| x as i32).filter(|&x| x != 2);
    VideoColour {
        primaries: clean(track.colour.primaries),
        transfer: clean(track.colour.transfer),
        matrix: clean(track.colour.matrix),
        full_range: track.colour.full_range,
    }
}

fn track_aspect(track: &Track) -> Option<(u32, u32)> {
    match (track.display_width, track.display_height) {
        (Some(dw), Some(dh))
            if dw > 0
                && dh > 0
                && track.width > 0
                && track.height > 0
                && dw * track.height != dh * track.width =>
        {
            reduced_sar(
                (dw as u64) * (track.height as u64),
                (dh as u64) * (track.width as u64),
            )
        }
        _ => None,
    }
}

fn vfw_info(track: &Track) -> Option<(usize, usize, String)> {
    if let Some(data) = track.codec_private.as_deref().filter(|d| d.len() >= 40) {
        let w = i32::from_le_bytes(data[4..8].try_into().ok()?).unsigned_abs() as usize;
        let h = i32::from_le_bytes(data[8..12].try_into().ok()?).unsigned_abs() as usize;
        let tag_bytes = &data[16..20];
        let mut s = String::with_capacity(4);
        for &b in tag_bytes {
            let ch = if (0x20..0x7F).contains(&b) {
                b as char
            } else {
                '?'
            };
            s.push(ch.to_ascii_uppercase());
        }
        return Some((
            if w > 0 {
                w
            } else {
                track.width.max(0) as usize
            },
            if h > 0 {
                h
            } else {
                track.height.max(0) as usize
            },
            s,
        ));
    }
    let tag = track.four_cc.as_ref()?.to_ascii_uppercase();
    Some((
        track.width.max(0) as usize,
        track.height.max(0) as usize,
        tag,
    ))
}

fn reduced_sar(h: u64, v: u64) -> Option<(u32, u32)> {
    if h == 0 || v == 0 || h == v {
        return None;
    }
    let mut a = h;
    let mut b = v;
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    let g = a.max(1);
    let rh = u32::try_from(h / g).ok()?;
    let rv = u32::try_from(v / g).ok()?;
    Some((rh, rv))
}

#[cfg(test)]
mod tests {
    use super::TheoraDecoder;
    use crate::decoders::video::{ChromaSiting, PicturePlanes, VideoDecoder};
    use crate::media::{Track, TrackKind};

    #[test]
    fn vp31_constructs_and_decodes_intra_frame() {
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_QUICKTIME/VP31".to_string(),
            width: 16,
            height: 16,
            ..Default::default()
        };
        let mut dec = TheoraDecoder::vp31(&track, 16, 16).expect("vp31 init");
        assert_eq!(dec.width(), 16);
        assert_eq!(dec.height(), 16);
        // Intra VP3.1 frame: FTYPE=0, spare=0, qi=0 (6 bits), size/coded=0 (8 bits),
        // version=1 (5 bits), coding_type+reserved=0 (3 bits), tables + EOB run for 6 blocks.
        // Packet of zeros decodes an intra frame with DC=0, EOB on all blocks.
        let pkt = vec![0u8; 32];
        let pics = dec.decode(&pkt, 123_000, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!(pic.width, 16);
        assert_eq!(pic.height, 16);
        assert_eq!(pic.pts_ns, 123_000);
        assert_eq!(pic.chroma_siting, ChromaSiting::Center);
        match &pic.planes {
            PicturePlanes::U8 {
                y,
                cb,
                cr,
                y_stride,
                c_stride,
            } => {
                assert_eq!(*y_stride, 16);
                assert_eq!(*c_stride, 8);
                assert_eq!(y.len(), 256);
                assert_eq!(cb.len(), 64);
                assert_eq!(cr.len(), 64);
            }
            _ => panic!("expected U8 planes"),
        }
        // Empty packet repeats last frame with new pts.
        let rep = dec.decode(&[], 200_000, None, false);
        assert_eq!(rep.len(), 1);
        assert_eq!(rep[0].pts_ns, 200_000);
    }
}

/// Frame decoder for one set of headers: geometry, tables, reference frames, and per-frame state.
pub(crate) struct TheoraFrameDecoder {
    pub(crate) info: TheoraInfo,
    pub(crate) setup: TheoraSetup,
    pub(crate) layout: TheoraLayout,
    pub(crate) frames: Vec<TheoraFrame>,
    pub(crate) previous: Option<usize>,
    pub(crate) golden: Option<usize>,

    pub(crate) coded: Vec<u8>,
    pub(crate) coded_list: Vec<i32>,
    pub(crate) coded_count: usize,
    pub(crate) modes: Vec<u8>,
    pub(crate) mv_x: Vec<i8>,
    pub(crate) mv_y: Vec<i8>,
    pub(crate) qii: Vec<u8>,
    pub(crate) coefficients: Vec<i16>,
    pub(crate) coefficient_count: Vec<u8>,
    pub(crate) filter_response: [i16; 257],
    token_index: Vec<u8>,
    active: Vec<i32>,
    run_bits: Vec<u8>,
    superblock_flags: Vec<u8>,
    pub(crate) qis: [i32; 3],
    pub(crate) qi_count: usize,
    pub(crate) intra_frame: bool,
    vp3_version: Option<i32>,
}

impl TheoraFrameDecoder {
    pub(crate) fn new(info: TheoraInfo, setup: TheoraSetup, vp3_version: Option<i32>) -> Self {
        let layout = TheoraLayout::new(&info);
        let frames = (0..3).map(|_| TheoraFrame::new(&layout.planes)).collect();
        let blocks = layout.block_count;
        let run_len = blocks.max(layout.superblock_count);
        Self {
            info,
            setup,
            frames,
            previous: None,
            golden: None,
            coded: vec![0; blocks],
            coded_list: vec![0; blocks],
            coded_count: 0,
            modes: vec![0; layout.macroblock_count],
            mv_x: vec![0; blocks],
            mv_y: vec![0; blocks],
            qii: vec![0; blocks],
            coefficients: vec![0; blocks * 64],
            coefficient_count: vec![0; blocks],
            filter_response: [0; 257],
            token_index: vec![0; blocks],
            active: vec![0; blocks],
            run_bits: vec![0; run_len],
            superblock_flags: vec![0; layout.superblock_count],
            qis: [0; 3],
            qi_count: 1,
            intra_frame: true,
            vp3_version,
            layout,
        }
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        colour: VideoColour,
        sar: Option<(u32, u32)>,
    ) -> Option<VideoPicture> {
        let mut r = TheoraBitReader::new(packet);
        if !self.decode_frame(&mut r) {
            return None;
        }
        let prev = self.previous?;
        Some(self.output_picture(prev, pts_ns, colour, sar))
    }

    fn reset(&mut self) {
        self.previous = None;
        self.golden = None;
    }

    fn decode_frame(&mut self, r: &mut TheoraBitReader<'_>) -> bool {
        if let Some(version) = self.vp3_version {
            self.intra_frame = r.read(1) == 0;
            let _ = r.read(1);
            self.qis[0] = r.read(6);
            self.qi_count = 1;
            if self.intra_frame {
                let _ = r.read(8);
                if version != 0 {
                    let coded = r.read(5);
                    if coded >= 2 {
                        return false;
                    }
                    self.vp3_version = Some(coded);
                }
                if self.vp3_version != Some(0) {
                    let _ = r.read(3);
                }
            } else if self.previous.is_none() || self.golden.is_none() || version == 0 {
                return false;
            }
        } else {
            if r.read(1) != 0 {
                return false;
            }
            self.intra_frame = r.read(1) == 0;
            self.qis[0] = r.read(6);
            self.qi_count = 1;
            if r.read(1) == 1 {
                self.qis[1] = r.read(6);
                self.qi_count = 2;
                if r.read(1) == 1 {
                    self.qis[2] = r.read(6);
                    self.qi_count = 3;
                }
            }
            if self.intra_frame {
                let _ = r.read(3);
            } else if self.previous.is_none() || self.golden.is_none() {
                return false;
            }
        }

        if self.intra_frame {
            self.coded.fill(1);
            self.coded_list.copy_from_slice(&self.layout.coded_order);
            self.coded_count = self.layout.block_count;
            self.modes.fill(MODE_INTRA);
        } else {
            if !self.read_coded_blocks(r) {
                return false;
            }
            self.read_modes(r);
            self.read_motion_vectors(r);
        }
        if !self.read_block_qi(r) || !self.read_tokens(r) {
            return false;
        }
        self.reconstruct();
        true
    }

    fn read_long_run(
        r: &mut TheoraBitReader<'_>,
        out: &mut [u8],
        count: usize,
        restart: bool,
    ) -> bool {
        if count == 0 {
            return true;
        }
        let mut bit = r.read(1) as u8;
        let mut length = 0usize;
        loop {
            let mut ones = 0usize;
            while ones < 6 && r.read(1) == 1 {
                ones += 1;
            }
            let run: usize = match ones {
                0 => 1,
                1 => 2 + r.read(1) as usize,
                2 => 4 + r.read(1) as usize,
                3 => 6 + r.read(2) as usize,
                4 => 10 + r.read(3) as usize,
                5 => 18 + r.read(4) as usize,
                _ => 34 + r.read(12) as usize,
            };
            if length + run > count {
                return false;
            }
            out[length..length + run].fill(bit);
            length += run;
            if length == count {
                return true;
            }
            bit = if run == 4129 && restart {
                r.read(1) as u8
            } else {
                bit ^ 1
            };
        }
    }

    fn read_short_run(r: &mut TheoraBitReader<'_>, out: &mut [u8], count: usize) -> bool {
        if count == 0 {
            return true;
        }
        let mut bit = r.read(1) as u8;
        let mut length = 0usize;
        loop {
            let mut ones = 0usize;
            while ones < 5 && r.read(1) == 1 {
                ones += 1;
            }
            let run: usize = match ones {
                0 => 1 + r.read(1) as usize,
                1 => 3 + r.read(1) as usize,
                2 => 5 + r.read(1) as usize,
                3 => 7 + r.read(2) as usize,
                4 => 11 + r.read(2) as usize,
                _ => 15 + r.read(4) as usize,
            };
            if length + run > count {
                return false;
            }
            out[length..length + run].fill(bit);
            length += run;
            if length == count {
                return true;
            }
            bit ^= 1;
        }
    }

    fn read_coded_blocks(&mut self, r: &mut TheoraBitReader<'_>) -> bool {
        let sbs = self.layout.superblock_count;
        let restart = self.vp3_version.is_none();
        if !Self::read_long_run(r, &mut self.superblock_flags, sbs, restart) {
            return false;
        }
        let others = self.superblock_flags[..sbs]
            .iter()
            .filter(|&&v| v == 0)
            .count();
        if !Self::read_long_run(r, &mut self.run_bits, others, restart) {
            return false;
        }
        let mut k = 0usize;
        for flag in &mut self.superblock_flags[..sbs] {
            if *flag == 0 {
                *flag = if self.run_bits[k] == 1 { 2 } else { 0 };
                k += 1;
            }
        }
        let starts = &self.layout.superblock_start;
        let mut in_partial = 0usize;
        for i in 0..sbs {
            if self.superblock_flags[i] == 1 {
                in_partial += starts[i + 1] - starts[i];
            }
        }
        if !Self::read_short_run(r, &mut self.run_bits, in_partial) {
            return false;
        }
        let mut n = 0usize;
        k = 0;
        for i in 0..sbs {
            let state = self.superblock_flags[i];
            for j in starts[i]..starts[i + 1] {
                let b = self.layout.coded_order[j] as usize;
                let is_coded = match state {
                    1 => {
                        let v = self.run_bits[k];
                        k += 1;
                        v
                    }
                    2 => 1,
                    _ => 0,
                };
                self.coded[b] = is_coded;
                if is_coded == 1 {
                    self.coded_list[n] = b as i32;
                    n += 1;
                }
            }
        }
        self.coded_count = n;
        true
    }

    fn read_modes(&mut self, r: &mut TheoraBitReader<'_>) {
        let scheme = r.read(3) as usize;
        let mut alphabet = [0u8; 8];
        if scheme == 0 {
            for mode in 0..8u8 {
                let idx = r.read(3) as usize;
                alphabet[idx] = mode;
            }
        } else {
            alphabet = MODE_ALPHABETS[scheme - 1];
        }
        for mbi in 0..self.layout.macroblock_count {
            let base = mbi * 4;
            let l = &self.layout.macroblock_luma[base..base + 4];
            if (self.coded[l[0]] | self.coded[l[1]] | self.coded[l[2]] | self.coded[l[3]]) == 0 {
                self.modes[mbi] = MODE_INTER_NO_MV;
                continue;
            }
            let rank = if scheme == 7 {
                r.read(3) as usize
            } else {
                let mut rank = 0usize;
                while rank < 7 && r.read(1) == 1 {
                    rank += 1;
                }
                rank
            };
            self.modes[mbi] = alphabet[rank];
        }
    }

    #[inline]
    fn read_component(r: &mut TheoraBitReader<'_>, fixed: bool) -> i32 {
        if fixed {
            let magnitude = r.read(5);
            return if r.read(1) == 1 {
                -magnitude
            } else {
                magnitude
            };
        }
        let entry = MOTION_CODE[r.peek(8) as usize];
        r.skip((entry >> 8) as usize);
        (entry & 0xFF) as i32 - 32
    }

    fn read_motion_vectors(&mut self, r: &mut TheoraBitReader<'_>) {
        let fixed = r.read(1) == 1;
        let mut last1 = (0i32, 0i32);
        let mut last2 = (0i32, 0i32);
        let per = self.layout.chroma_per_macroblock;
        let sx = self.info.chroma_shift_x();
        let sy = self.info.chroma_shift_y();

        for mbi in 0..self.layout.macroblock_count {
            let mode = self.modes[mbi];
            let l_base = mbi * 4;
            let c_base = mbi * 2 * per;
            if mode == MODE_INTER_MV_FOUR {
                let mut bx = [0i32; 4];
                let mut by = [0i32; 4];
                let mut last_coded: Option<usize> = None;
                for i in 0..4 {
                    let b = self.layout.macroblock_luma[l_base + i];
                    if self.coded[b] == 1 {
                        bx[i] = Self::read_component(r, fixed);
                        by[i] = Self::read_component(r, fixed);
                        last_coded = Some(i);
                    }
                }
                if let Some(lc) = last_coded {
                    last2 = last1;
                    last1 = (bx[lc], by[lc]);
                }
                for i in 0..4 {
                    let b = self.layout.macroblock_luma[l_base + i];
                    self.mv_x[b] = bx[i] as i8;
                    self.mv_y[b] = by[i] as i8;
                }
                for i in 0..per {
                    let (cx, cy) = match (sx, sy) {
                        (1, 1) => (
                            Self::rounded_shift(bx[0] + bx[1] + bx[2] + bx[3], 2),
                            Self::rounded_shift(by[0] + by[1] + by[2] + by[3], 2),
                        ),
                        (1, 0) => {
                            let a = i * 2;
                            (
                                Self::rounded_shift(bx[a] + bx[a + 1], 1),
                                Self::rounded_shift(by[a] + by[a + 1], 1),
                            )
                        }
                        _ => (bx[i], by[i]),
                    };
                    for plane in 0..2 {
                        let b = self.layout.macroblock_chroma[c_base + plane * per + i];
                        self.mv_x[b] = cx as i8;
                        self.mv_y[b] = cy as i8;
                    }
                }
                continue;
            }

            let v = match mode {
                MODE_INTER_MV => {
                    let v = (
                        Self::read_component(r, fixed),
                        Self::read_component(r, fixed),
                    );
                    last2 = last1;
                    last1 = v;
                    v
                }
                MODE_INTER_MV_LAST => last1,
                MODE_INTER_MV_LAST2 => {
                    std::mem::swap(&mut last2, &mut last1);
                    last1
                }
                MODE_GOLDEN_MV => (
                    Self::read_component(r, fixed),
                    Self::read_component(r, fixed),
                ),
                _ => (0, 0),
            };
            let vx = v.0 as i8;
            let vy = v.1 as i8;
            for i in 0..4 {
                let b = self.layout.macroblock_luma[l_base + i];
                self.mv_x[b] = vx;
                self.mv_y[b] = vy;
            }
            for i in 0..(2 * per) {
                let b = self.layout.macroblock_chroma[c_base + i];
                self.mv_x[b] = vx;
                self.mv_y[b] = vy;
            }
        }
    }

    #[inline]
    fn rounded_shift(v: i32, shift: usize) -> i32 {
        (v + if v < 0 { -1 } else { 0 } + (1 << (shift - 1))) >> shift
    }

    fn read_block_qi(&mut self, r: &mut TheoraBitReader<'_>) -> bool {
        for i in 0..self.coded_count {
            self.qii[self.coded_list[i] as usize] = 0;
        }
        if self.qi_count <= 1 {
            return true;
        }
        for level in 0..(self.qi_count - 1) as u8 {
            let mut count = 0usize;
            for i in 0..self.coded_count {
                if self.qii[self.coded_list[i] as usize] == level {
                    count += 1;
                }
            }
            if !Self::read_long_run(r, &mut self.run_bits, count, true) {
                return false;
            }
            let mut k = 0usize;
            for i in 0..self.coded_count {
                let b = self.coded_list[i] as usize;
                if self.qii[b] != level {
                    continue;
                }
                self.qii[b] += self.run_bits[k];
                k += 1;
            }
        }
        true
    }

    #[inline]
    fn token(&self, r: &mut TheoraBitReader<'_>, table: usize) -> usize {
        let entries = &self.setup.huffman;
        let mut offset = self.setup.huffman_root[table];
        let mut bits = self.setup.huffman_root_bits[table];
        loop {
            let e = entries[offset + r.peek(bits) as usize];
            if (e & 0x8000_0000) == 0 {
                r.skip(((e >> 8) & 0xFF) as usize);
                return (e & 0xFF) as usize;
            }
            r.skip(bits);
            offset = ((e & 0x7FFF_FFFF) >> 4) as usize;
            bits = (e & 0xF) as usize;
        }
    }

    fn read_tokens(&mut self, r: &mut TheoraBitReader<'_>) -> bool {
        const CATEGORY_BASE: [i32; 6] = [7, 9, 13, 21, 37, 69];
        const CATEGORY_BITS: [usize; 6] = [1, 2, 3, 4, 5, 9];

        let luma_blocks = self.layout.planes[1].first_block;
        let mut active_count = self.coded_count;
        for i in 0..self.coded_count {
            let b32 = self.coded_list[i];
            let b = b32 as usize;
            self.active[i] = b32;
            self.token_index[b] = 0;
            self.coefficient_count[b] = 0;
            self.coefficients[b * 64..(b + 1) * 64].fill(0);
        }

        let mut eobs = 0usize;
        let mut luma_table = 0usize;
        let mut chroma_table = 0usize;
        for ti in 0..64usize {
            if ti <= 1 {
                luma_table = r.read(4) as usize;
                chroma_table = r.read(4) as usize;
            }
            if active_count == 0 {
                continue;
            }
            let group = if ti == 0 {
                0
            } else if ti <= 5 {
                1
            } else if ti <= 14 {
                2
            } else if ti <= 27 {
                3
            } else {
                4
            };
            let luma_hti = luma_table + 16 * group;
            let chroma_hti = chroma_table + 16 * group;
            let mut kept = 0usize;

            for i in 0..active_count {
                let b32 = self.active[i];
                let b = b32 as usize;
                if self.token_index[b] as usize != ti {
                    self.active[kept] = b32;
                    kept += 1;
                    continue;
                }
                self.coefficient_count[b] = ti as u8;
                if eobs > 0 {
                    eobs -= 1;
                    self.token_index[b] = 64;
                    continue;
                }
                let hti = if b < luma_blocks {
                    luma_hti
                } else {
                    chroma_hti
                };
                let tok = self.token(r, hti);
                let block_base = b * 64;
                let mut next = ti;
                match tok {
                    0..=2 => eobs = tok + 1,
                    3 => eobs = r.read(2) as usize + 4,
                    4 => eobs = r.read(3) as usize + 8,
                    5 => eobs = r.read(4) as usize + 16,
                    6 => {
                        eobs = r.read(12) as usize;
                        if eobs == 0 {
                            eobs = usize::MAX;
                        }
                    }
                    7 => next = ti + r.read(3) as usize + 1,
                    8 => next = ti + r.read(6) as usize + 1,
                    9..=12 => {
                        let mag = ((tok - 7) >> 1) as i16;
                        self.coefficients[block_base + ti] =
                            if ((tok - 9) & 1) == 1 { -mag } else { mag };
                        next = ti + 1;
                    }
                    13..=16 => {
                        let mag = (tok - 10) as i16;
                        self.coefficients[block_base + ti] =
                            if r.read(1) == 1 { -mag } else { mag };
                        next = ti + 1;
                    }
                    17..=22 => {
                        let sign = r.read(1);
                        let category = tok - 17;
                        let mag =
                            (CATEGORY_BASE[category] + r.read(CATEGORY_BITS[category])) as i16;
                        self.coefficients[block_base + ti] = if sign == 1 { -mag } else { mag };
                        next = ti + 1;
                    }
                    _ => {
                        let sign = r.read(1);
                        let (run, mag) = match tok {
                            23..=27 => (tok - 22, 1i16),
                            28 => (r.read(2) as usize + 6, 1i16),
                            29 => (r.read(3) as usize + 10, 1i16),
                            30 => (1, (r.read(1) + 2) as i16),
                            _ => {
                                let mag = (r.read(1) + 2) as i16;
                                let run = r.read(1) as usize + 2;
                                (run, mag)
                            }
                        };
                        let at = ti + run;
                        if at < 64 {
                            self.coefficients[block_base + at] = if sign == 1 { -mag } else { mag };
                        }
                        next = at + 1;
                    }
                }
                if tok <= 6 {
                    eobs -= 1;
                    self.token_index[b] = 64;
                    continue;
                }
                if next >= 64 {
                    self.token_index[b] = 64;
                    self.coefficient_count[b] = 64;
                    continue;
                }
                self.token_index[b] = next as u8;
                self.coefficient_count[b] = next as u8;
                self.active[kept] = b32;
                kept += 1;
            }
            active_count = kept;
        }
        true
    }
}
