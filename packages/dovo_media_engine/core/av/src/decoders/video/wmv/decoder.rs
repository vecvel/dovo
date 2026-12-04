//! Windows Media Video 7 and 8 (WMV1 / WMV2) and MS-MPEG-4 v1, v2, v3 decoder.

use std::sync::OnceLock;

use dovo_base::io;
use crate::decoders::video::intrax8::{IntraX8, X8Plane, X8Quant};
use crate::decoders::video::vc1::tables::{SCAN8X8, SIMPLE4X8, SIMPLE8X4};
use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};
use crate::types::Track;

use super::dsp::{WmvDsp, WmvFrame};
use super::tables;
use super::vlc::{ShortVlc, WmvBitReader, WmvPacketBuffer, WmvVlc};

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum WmvVersion {
    Mpeg4v1 = 1,
    Mpeg4v2 = 2,
    Mpeg4v3 = 3,
    Wmv1 = 4,
    Wmv2 = 5,
}

enum HeaderResult {
    Picture,
    RepeatPicture,
    Invalid,
}

enum CoeffVlc {
    Wmv(WmvVlc),
    Short(ShortVlc),
}

impl CoeffVlc {
    #[inline]
    fn read(&self, r: &mut WmvBitReader<'_>) -> Option<i32> {
        match self {
            CoeffVlc::Wmv(v) => v.read(r),
            CoeffVlc::Short(v) => v.read(r),
        }
    }
}

struct RunLevelTable {
    vlc: CoeffVlc,
    max_level: [[i32; 64]; 2],
    max_run: [[i32; 64]; 2],
}

impl RunLevelTable {
    fn from_wmv(codes: &[u32], lengths: &[u8], run: &[u8], level: &[u8], last: usize) -> Self {
        let mut symbols = Vec::with_capacity(run.len() + 1);
        let mut max_level = [[0i32; 64]; 2];
        let mut max_run = [[0i32; 64]; 2];
        for (i, (&r, &l)) in run.iter().zip(level.iter()).enumerate() {
            let is_last = usize::from(i >= last);
            symbols.push(((is_last as i32) << 16) | ((r as i32) << 8) | (l as i32));
            max_level[is_last][r as usize] = max_level[is_last][r as usize].max(l as i32);
            max_run[is_last][l as usize] = max_run[is_last][l as usize].max(r as i32);
        }
        symbols.push(-1);
        let vlc = WmvVlc::from_codes(codes, lengths, Some(&symbols), 9);
        Self { vlc: CoeffVlc::Wmv(vlc), max_level, max_run }
    }

    fn from_mpeg4(intra: bool) -> Self {
        let mut codes = Vec::with_capacity(M4V_COEFF_CODES.len() + 1);
        let mut max_level = [[0i32; 64]; 2];
        let mut max_run = [[0i32; 64]; 2];
        for &(pattern, inter_m, intra_m) in &M4V_COEFF_CODES {
            let (last, run, level) = if intra { intra_m } else { inter_m };
            codes.push((pattern, (last << 16) | (run << 8) | level));
            max_level[last as usize][run as usize] = max_level[last as usize][run as usize].max(level);
            max_run[last as usize][level as usize] = max_run[last as usize][level as usize].max(run);
        }
        codes.push(("0000011", -1));
        Self { vlc: CoeffVlc::Short(ShortVlc::new(&codes)), max_level, max_run }
    }

    #[inline]
    fn read(&self, r: &mut WmvBitReader<'_>) -> Option<i32> {
        self.vlc.read(r)
    }
}

struct WmvCodes {
    intra_cbp: WmvVlc,
    inter_cbp: [WmvVlc; 4],
    inter_intra: WmvVlc,
    rl: [RunLevelTable; 6],
    mv: [WmvVlc; 2],
    dc: [[WmvVlc; 2]; 2],
    abt_scan_8x4: [u8; 64],
    abt_scan_4x8: [u8; 64],
    v2_mb_type: ShortVlc,
    v2_intra_cbpc: ShortVlc,
    v2_dc_size_luma: ShortVlc,
    v2_dc_size_chroma: ShortVlc,
    mcbpc_intra: ShortVlc,
    mcbpc_inter: ShortVlc,
    cbpy: ShortVlc,
    motion_code: ShortVlc,
}

fn wmv_codes() -> &'static WmvCodes {
    static INSTANCE: OnceLock<WmvCodes> = OnceLock::new();
    INSTANCE.get_or_init(|| {
        let intra_cbp = WmvVlc::from_codes(&tables::INTRA_CBP_CODES, &tables::INTRA_CBP_LENGTHS, None, 9);
        let inter_cbp = [
            WmvVlc::from_codes(&tables::INTER_CBP0_CODES, &tables::INTER_CBP0_LENGTHS, None, 9),
            WmvVlc::from_codes(&tables::INTER_CBP1_CODES, &tables::INTER_CBP1_LENGTHS, None, 9),
            WmvVlc::from_codes(&tables::INTER_CBP2_CODES, &tables::INTER_CBP2_LENGTHS, None, 9),
            WmvVlc::from_codes(&tables::INTER_CBP3_CODES, &tables::INTER_CBP3_LENGTHS, None, 9),
        ];
        let inter_intra = WmvVlc::from_codes(&tables::INTER_INTRA_CODES, &tables::INTER_INTRA_LENGTHS, None, 9);
        let rl = [
            RunLevelTable::from_wmv(
                &tables::LOW_INTRA_CODES,
                &tables::LOW_INTRA_LENGTHS,
                &tables::LOW_INTRA_RUN,
                &tables::LOW_INTRA_LEVEL,
                tables::LOW_INTRA_LAST,
            ),
            RunLevelTable::from_wmv(
                &tables::HIGH_INTRA_CODES,
                &tables::HIGH_INTRA_LENGTHS,
                &tables::HIGH_INTRA_RUN,
                &tables::HIGH_INTRA_LEVEL,
                tables::HIGH_INTRA_LAST,
            ),
            RunLevelTable::from_mpeg4(true),
            RunLevelTable::from_wmv(
                &tables::LOW_INTER_CODES,
                &tables::LOW_INTER_LENGTHS,
                &tables::LOW_INTER_RUN,
                &tables::LOW_INTER_LEVEL,
                tables::LOW_INTER_LAST,
            ),
            RunLevelTable::from_wmv(
                &tables::HIGH_INTER_CODES,
                &tables::HIGH_INTER_LENGTHS,
                &tables::HIGH_INTER_RUN,
                &tables::HIGH_INTER_LEVEL,
                tables::HIGH_INTER_LAST,
            ),
            RunLevelTable::from_mpeg4(false),
        ];
        let mv0_syms: Vec<i32> = tables::MV0_SYMBOLS.iter().map(|&v| v as i32).collect();
        let mv1_syms: Vec<i32> = tables::MV1_SYMBOLS.iter().map(|&v| v as i32).collect();
        let mv = [
            WmvVlc::from_lengths(&mv0_syms, &tables::MV0_LENGTHS, 9),
            WmvVlc::from_lengths(&mv1_syms, &tables::MV1_LENGTHS, 9),
        ];
        let dc = [
            [
                WmvVlc::from_codes(&tables::DC_LUMA0_CODES, &tables::DC_LUMA0_LENGTHS, None, 9),
                WmvVlc::from_codes(&tables::DC_CHROMA0_CODES, &tables::DC_CHROMA0_LENGTHS, None, 9),
            ],
            [
                WmvVlc::from_codes(&tables::DC_LUMA1_CODES, &tables::DC_LUMA1_LENGTHS, None, 9),
                WmvVlc::from_codes(&tables::DC_CHROMA1_CODES, &tables::DC_CHROMA1_LENGTHS, None, 9),
            ],
        ];
        let mut abt_scan_8x4 = [63u8; 64];
        abt_scan_8x4[..32].copy_from_slice(&SIMPLE8X4);
        let mut abt_scan_4x8 = [63u8; 64];
        abt_scan_4x8[..32].copy_from_slice(&SIMPLE4X8);

        let v2_mb_type = ShortVlc::new(&[
            ("1", 0), ("00", 1), ("011", 2), ("01001", 3), ("0101", 4), ("0100001", 5), ("0100000", 6), ("010001", 7),
        ]);
        let v2_intra_cbpc = ShortVlc::new(&[("1", 0), ("000", 1), ("001", 2), ("01", 3)]);

        let invert = |list: &[&str]| -> ShortVlc {
            let owned: Vec<(String, i32)> = list
                .iter()
                .enumerate()
                .map(|(i, s)| (s.chars().map(|c| if c == '0' { '1' } else { '0' }).collect(), i as i32))
                .collect();
            let refs: Vec<(&str, i32)> = owned.iter().map(|(s, v)| (s.as_str(), *v)).collect();
            ShortVlc::new(&refs)
        };
        let v2_dc_size_luma = invert(&[
            "011", "11", "10", "010", "001", "0001", "00001", "000001", "0000001", "00000001",
        ]);
        let v2_dc_size_chroma = invert(&[
            "11", "10", "01", "001", "0001", "00001", "000001", "0000001", "00000001", "000000001",
        ]);

        let mcbpc_intra = ShortVlc::new(&[
            ("1", 0), ("001", 1), ("010", 2), ("011", 3),
            ("0001", 4), ("000001", 5), ("000010", 6), ("000011", 7),
            ("000000001", 8),
        ]);
        let mcbpc_inter = ShortVlc::new(&[
            ("1", 0), ("0011", 1), ("0010", 2), ("000101", 3),
            ("011", 4), ("0000111", 5), ("0000110", 6), ("000000101", 7),
            ("010", 8), ("0000101", 9), ("0000100", 10), ("00000101", 11),
            ("00011", 12), ("00000100", 13), ("00000011", 14), ("0000011", 15),
            ("000100", 16), ("000000100", 17), ("000000011", 18), ("000000010", 19),
            ("000000001", 20),
        ]);
        let cbpy = ShortVlc::new(&[
            ("0011", 0), ("00101", 1), ("00100", 2), ("1001", 3),
            ("00011", 4), ("0111", 5), ("000010", 6), ("1011", 7),
            ("00010", 8), ("000011", 9), ("0101", 10), ("1010", 11),
            ("0100", 12), ("1000", 13), ("0110", 14), ("11", 15),
        ]);
        let motion_mags = [
            "1", "01", "001", "0001", "000011", "0000101", "0000100", "0000011",
            "000001011", "000001010", "000001001", "0000010001", "0000010000", "0000001111",
            "0000001110", "0000001101", "0000001100", "0000001011", "0000001010", "0000001001",
            "0000001000", "0000000111", "0000000110", "0000000101", "0000000100", "00000000111",
            "00000000110", "00000000101", "00000000100", "00000000011", "00000000010",
            "000000000011", "000000000010",
        ];
        let mut mv_owned: Vec<(String, i32)> = vec![(motion_mags[0].to_string(), 0)];
        for (k, &m) in motion_mags.iter().enumerate().skip(1) {
            mv_owned.push((format!("{m}0"), k as i32));
            mv_owned.push((format!("{m}1"), -(k as i32)));
        }
        let mv_refs: Vec<(&str, i32)> = mv_owned.iter().map(|(s, v)| (s.as_str(), *v)).collect();
        let motion_code = ShortVlc::new(&mv_refs);

        WmvCodes {
            intra_cbp,
            inter_cbp,
            inter_intra,
            rl,
            mv,
            dc,
            abt_scan_8x4,
            abt_scan_4x8,
            v2_mb_type,
            v2_intra_cbpc,
            v2_dc_size_luma,
            v2_dc_size_chroma,
            mcbpc_intra,
            mcbpc_inter,
            cbpy,
            motion_code,
        }
    })
}

pub struct WmvDecoder {
    version: WmvVersion,
    width: usize,
    height: usize,
    duration_ns: Option<i64>,
    colour: VideoColour,
    sar: Option<(u32, u32)>,
    mb_w: usize,
    mb_h: usize,
    mb_count: usize,

    buffer: WmvPacketBuffer,
    reference: WmvFrame,
    work: WmvFrame,
    have_reference: bool,

    // Stream settings.
    bit_rate: i32,
    flipflop_rounding: bool,
    slice_height: usize,
    mspel_bit: bool,
    loop_filter: bool,
    abt_flag: bool,
    j_type_bit: bool,
    top_left_mv_flag: bool,
    per_mb_rl_bit: bool,

    // Picture state.
    is_intra_picture: bool,
    j_type: bool,
    qscale: i32,
    rl_index: usize,
    rl_chroma_index: usize,
    dc_index: usize,
    mv_index: usize,
    per_mb_rl: bool,
    use_skip_code: bool,
    inter_intra_pred: bool,
    no_rounding: i32,
    esc3_level: usize,
    esc3_run: usize,
    last_dc: [i32; 3],
    mspel: bool,
    cbp_table: usize,
    per_mb_abt: bool,
    abt_type: i32,
    per_block_abt: bool,
    hshift: i32,
    picture_serial: i32,

    // Per-MB / per-block state.
    intra_serial: Vec<i32>,
    skipped: Vec<bool>,
    skip_marks: Vec<bool>,
    mvs: Vec<[i32; 2]>,
    coded_block: Vec<u8>,
    pred: Vec<i32>,
    blocks: [i16; 64 * 12],
    scans: [&'static [u8; 64]; 4],
}

impl WmvDecoder {
    pub fn version_for_fourcc(four_cc: &str) -> Option<WmvVersion> {
        match four_cc {
            "MPG4" | "MP41" => Some(WmvVersion::Mpeg4v1),
            "MP42" | "DIV2" => Some(WmvVersion::Mpeg4v2),
            "MP43" | "DIV3" | "MPG3" | "DIV4" | "DIV5" | "DIV6" | "DVX3" | "AP41" | "COL0" | "COL1" => {
                Some(WmvVersion::Mpeg4v3)
            }
            "WMV1" => Some(WmvVersion::Wmv1),
            "WMV2" | "GXVE" => Some(WmvVersion::Wmv2),
            _ => None,
        }
    }

    pub fn from_track(track: &Track) -> Option<Self> {
        if track.codec_id != "V_MS/VFW/FOURCC" {
            return None;
        }
        let header = track.codec_private.as_deref()?;
        if header.len() < 40 {
            return None;
        }
        let four_cc = io::four_cc(io::u32_le(header, 16)).to_ascii_uppercase();
        let version = Self::version_for_fourcc(&four_cc)?;
        let w = io::u32_le(header, 4) as i32 as i64;
        let h = (io::u32_le(header, 8) as i32).unsigned_abs() as i64;
        let width = if w > 0 { w } else { track.width };
        let height = if h > 0 { h } else { track.height };
        let extra = &header[40..];
        let mut dec = Self::new(version, width, height, extra, track.default_duration_ns)?;
        dec.colour = VideoColour {
            primaries: track.colour.primaries.map(|v| v as i32),
            transfer: track.colour.transfer.map(|v| v as i32),
            matrix: track.colour.matrix.map(|v| v as i32),
            full_range: track.colour.full_range,
        };
        if let (Some(dw), Some(dh)) = (track.display_width, track.display_height)
            && dw > 0
            && dh > 0
            && dw * height != dh * width
        {
            dec.sar = reduced_sar((dw * height) as u64, (dh * width) as u64);
        }
        Some(dec)
    }

    pub fn new(
        version: WmvVersion,
        width: i64,
        height: i64,
        extra: &[u8],
        duration_ns: Option<i64>,
    ) -> Option<Self> {
        if width <= 0 || height <= 0 || width > 4096 || height > 4096 {
            return None;
        }
        let width = width as usize;
        let height = height as usize;
        let mb_w = width.div_ceil(16);
        let mb_h = height.div_ceil(16);
        let mb_count = mb_w * mb_h;

        let mut slice_height = mb_h;
        let mut bit_rate = 0;
        let mut mspel_bit = false;
        let mut loop_filter = false;
        let mut abt_flag = false;
        let mut j_type_bit = false;
        let mut top_left_mv_flag = false;
        let mut per_mb_rl_bit = false;

        if version == WmvVersion::Wmv2 {
            if extra.len() < 4 {
                return None;
            }
            let mut r = WmvBitReader::new(&extra[..4], 4);
            r.skip(5);
            bit_rate = r.read(11) * 1024;
            mspel_bit = r.flag();
            loop_filter = r.flag();
            abt_flag = r.flag();
            j_type_bit = r.flag();
            top_left_mv_flag = r.flag();
            per_mb_rl_bit = r.flag();
            let code = r.read(3) as usize;
            if code == 0 {
                return None;
            }
            slice_height = (mb_h / code).max(1);
        }

        let scans = if version <= WmvVersion::Mpeg4v3 {
            [&ZIGZAG, &ZIGZAG, &ALTERNATE_HORIZONTAL, &ALTERNATE_VERTICAL]
        } else {
            [&SCAN8X8[0], &SCAN8X8[1], &SCAN8X8[2], &SCAN8X8[3]]
        };

        Some(Self {
            version,
            width,
            height,
            duration_ns,
            colour: VideoColour::default(),
            sar: None,
            mb_w,
            mb_h,
            mb_count,
            buffer: WmvPacketBuffer::new(),
            reference: WmvFrame::new(mb_w * 16, mb_h * 16),
            work: WmvFrame::new(mb_w * 16, mb_h * 16),
            have_reference: false,
            bit_rate,
            flipflop_rounding: false,
            slice_height,
            mspel_bit,
            loop_filter,
            abt_flag,
            j_type_bit,
            top_left_mv_flag,
            per_mb_rl_bit,
            is_intra_picture: true,
            j_type: false,
            qscale: 1,
            rl_index: 0,
            rl_chroma_index: 0,
            dc_index: 0,
            mv_index: 0,
            per_mb_rl: false,
            use_skip_code: false,
            inter_intra_pred: false,
            no_rounding: 0,
            esc3_level: 0,
            esc3_run: 0,
            last_dc: [128, 128, 128],
            mspel: false,
            cbp_table: 3,
            per_mb_abt: false,
            abt_type: 0,
            per_block_abt: false,
            hshift: 0,
            picture_serial: 0,
            intra_serial: vec![-1; mb_count],
            skipped: vec![false; mb_count],
            skip_marks: Vec::new(),
            mvs: vec![[0, 0]; mb_count],
            coded_block: vec![0; 4 * mb_count],
            pred: vec![0; 6 * mb_count * 16],
            blocks: [0; 64 * 12],
            scans,
        })
    }

    fn emit(&self, frame: &WmvFrame, pts_ns: i64) -> Vec<VideoPicture> {
        let cw = self.width.div_ceil(2);
        let ch = self.height.div_ceil(2);
        let y = frame.y.crop_tight(self.width, self.height);
        let cb = frame.cb.crop_tight(cw, ch);
        let cr = frame.cr.crop_tight(cw, ch);
        vec![VideoPicture {
            planes: PicturePlanes::U8 { y, cb, cr, y_stride: self.width, c_stride: cw },
            width: self.width,
            height: self.height,
            bit_depth: 8,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            pts_ns,
            duration_ns: self.duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: self.colour,
            chroma_siting: ChromaSiting::Center,
            sar: self.sar,
        }]
    }

    #[inline]
    fn decode_012(r: &mut WmvBitReader<'_>) -> usize {
        if r.flag() { 1 + r.read(1) as usize } else { 0 }
    }

    fn read_header(&mut self, r: &mut WmvBitReader<'_>) -> HeaderResult {
        const MBAC: i32 = 50 * 1024;
        const INTER_INTRA_RATE: i32 = 128 * 1024;
        self.j_type = false;

        if self.version == WmvVersion::Wmv2 {
            self.is_intra_picture = r.read(1) == 0;
            if self.is_intra_picture {
                r.skip(7);
            }
            self.qscale = r.read(5);
            if self.qscale <= 0 {
                return HeaderResult::Invalid;
            }
            if !self.is_intra_picture && r.peek(1) == 1 && self.all_skipped_picture(*r) {
                return HeaderResult::RepeatPicture;
            }
            if self.is_intra_picture {
                self.j_type = self.j_type_bit && r.flag();
                if !self.j_type {
                    self.per_mb_rl = self.per_mb_rl_bit && r.flag();
                    if !self.per_mb_rl {
                        self.rl_chroma_index = Self::decode_012(r);
                        self.rl_index = Self::decode_012(r);
                    }
                    self.dc_index = r.read(1) as usize;
                }
                self.inter_intra_pred = false;
                self.no_rounding = 1;
            } else {
                self.read_skip_map(r);
                const MAP: [[usize; 3]; 3] = [[0, 2, 1], [1, 0, 2], [2, 1, 0]];
                let q_bucket = usize::from(self.qscale > 10) + usize::from(self.qscale > 20);
                self.cbp_table = MAP[q_bucket][Self::decode_012(r)];
                self.mspel = self.mspel_bit && r.flag();
                if self.abt_flag {
                    self.per_mb_abt = !r.flag();
                    if !self.per_mb_abt {
                        self.abt_type = Self::decode_012(r) as i32;
                    }
                }
                self.per_mb_rl = self.per_mb_rl_bit && r.flag();
                if !self.per_mb_rl {
                    self.rl_index = Self::decode_012(r);
                    self.rl_chroma_index = self.rl_index;
                }
                self.dc_index = r.read(1) as usize;
                self.mv_index = r.read(1) as usize;
                self.inter_intra_pred = false;
                self.no_rounding ^= 1;
            }
        } else if self.version <= WmvVersion::Mpeg4v2 {
            if self.version == WmvVersion::Mpeg4v1 {
                if r.read_u32(32) != 0x100 {
                    return HeaderResult::Invalid;
                }
                r.skip(5);
            }
            let ptype = r.read(2) + 1;
            if ptype != 1 && ptype != 2 {
                return HeaderResult::Invalid;
            }
            self.is_intra_picture = ptype == 1;
            self.qscale = r.read(5);
            if self.qscale <= 0 {
                return HeaderResult::Invalid;
            }
            if self.is_intra_picture {
                let code = r.read(5) as usize;
                if self.version == WmvVersion::Mpeg4v1 {
                    if code == 0 || code > self.mb_h {
                        return HeaderResult::Invalid;
                    }
                    self.slice_height = code;
                } else {
                    if code < 0x17 {
                        return HeaderResult::Invalid;
                    }
                    self.slice_height = (self.mb_h / (code - 0x16)).max(1);
                }
                self.no_rounding = 1;
            } else {
                self.use_skip_code = self.version == WmvVersion::Mpeg4v1 || r.flag();
                self.no_rounding = 0;
            }
            self.rl_index = 2;
            self.rl_chroma_index = 2;
            self.per_mb_rl = false;
            self.inter_intra_pred = false;
        } else {
            let ptype = r.read(2) + 1;
            if ptype != 1 && ptype != 2 {
                return HeaderResult::Invalid;
            }
            self.is_intra_picture = ptype == 1;
            self.qscale = r.read(5);
            if self.qscale <= 0 {
                return HeaderResult::Invalid;
            }
            if self.is_intra_picture {
                let code = r.read(5) as usize;
                if code < 0x17 {
                    return HeaderResult::Invalid;
                }
                self.slice_height = (self.mb_h / (code - 0x16)).max(1);
                if self.version == WmvVersion::Mpeg4v3 {
                    self.rl_chroma_index = Self::decode_012(r);
                    self.rl_index = Self::decode_012(r);
                    self.dc_index = r.read(1) as usize;
                } else {
                    r.skip(5);
                    self.bit_rate = r.read(11) * 1024;
                    self.flipflop_rounding = r.flag();
                    self.per_mb_rl = self.bit_rate > MBAC && r.flag();
                    if !self.per_mb_rl {
                        self.rl_chroma_index = Self::decode_012(r);
                        self.rl_index = Self::decode_012(r);
                    }
                    self.dc_index = r.read(1) as usize;
                }
                self.inter_intra_pred = false;
                self.no_rounding = 1;
            } else {
                self.use_skip_code = r.flag();
                if self.version == WmvVersion::Mpeg4v3 {
                    self.rl_index = Self::decode_012(r);
                    self.per_mb_rl = false;
                } else {
                    self.per_mb_rl = self.bit_rate > MBAC && r.flag();
                    if !self.per_mb_rl {
                        self.rl_index = Self::decode_012(r);
                    }
                }
                self.rl_chroma_index = self.rl_index;
                self.dc_index = r.read(1) as usize;
                self.mv_index = r.read(1) as usize;
                self.inter_intra_pred = self.version == WmvVersion::Wmv1
                    && self.width * self.height < 320 * 240
                    && self.bit_rate <= INTER_INTRA_RATE;
                self.no_rounding = if self.flipflop_rounding { self.no_rounding ^ 1 } else { 0 };
            }
        }
        self.esc3_level = 0;
        self.esc3_run = 0;
        if r.overrun() { HeaderResult::Invalid } else { HeaderResult::Picture }
    }

    fn read_trailing_extension(&mut self, r: &mut WmvBitReader<'_>) {
        let left = r.bits_left();
        if !(17..25).contains(&left) {
            return;
        }
        r.skip(5);
        self.bit_rate = r.read(11) * 1024;
        self.flipflop_rounding = r.flag();
    }

    fn all_skipped_picture(&self, mut probe: WmvBitReader<'_>) -> bool {
        let map_type = probe.read(2);
        let mut run = if map_type == 3 { self.mb_w } else { self.mb_h };
        while run > 0 {
            let block = run.min(25);
            if probe.read(block) + 1 != (1i32 << block) {
                return false;
            }
            run -= block;
        }
        true
    }

    fn read_skip_map(&mut self, r: &mut WmvBitReader<'_>) {
        match r.read(2) {
            0 => self.skipped.fill(false),
            1 => {
                for s in &mut self.skipped {
                    *s = r.flag();
                }
            }
            2 => {
                for y in 0..self.mb_h {
                    if r.flag() {
                        self.skipped[y * self.mb_w..(y + 1) * self.mb_w].fill(true);
                    } else {
                        for x in 0..self.mb_w {
                            self.skipped[y * self.mb_w + x] = r.flag();
                        }
                    }
                }
            }
            _ => {
                for x in 0..self.mb_w {
                    if r.flag() {
                        for y in 0..self.mb_h {
                            self.skipped[y * self.mb_w + x] = true;
                        }
                    } else {
                        for y in 0..self.mb_h {
                            self.skipped[y * self.mb_w + x] = r.flag();
                        }
                    }
                }
            }
        }
    }

    fn decode_macroblocks(&mut self, r: &mut WmvBitReader<'_>) {
        let mut failed = false;
        for mby in 0..self.mb_h {
            let slice_top = (mby / self.slice_height) * self.slice_height;
            if self.version == WmvVersion::Mpeg4v1 {
                self.last_dc = [128, 128, 128];
            }
            for mbx in 0..self.mb_w {
                let mb = mby * self.mb_w + mbx;
                if failed
                    || (r.bits_left() <= 0
                        && !(self.version == WmvVersion::Wmv2 && !self.is_intra_picture && self.skipped[mb]))
                {
                    failed = true;
                    self.conceal(mbx, mby);
                    continue;
                }
                if !self.decode_macroblock(r, mbx, mby, slice_top) {
                    failed = true;
                    self.conceal(mbx, mby);
                    continue;
                }
                if self.version == WmvVersion::Wmv2 && self.loop_filter {
                    self.deblock(mbx, mby);
                }
            }
        }
    }

    fn conceal(&mut self, mbx: usize, mby: usize) {
        let mb = mby * self.mb_w + mbx;
        self.mvs[mb] = [0, 0];
        self.intra_serial[mb] = -1;
        for k in 0..4 {
            let idx = self.luma_index(mbx, mby, k);
            self.coded_block[idx] = 0;
        }
        if self.have_reference {
            self.hshift = 0;
            self.predict(mbx, mby, [0, 0]);
        } else {
            unsafe {
                for row in 0..16 {
                    let p = self.work.y.ptr_mut((mbx * 16) as isize, (mby * 16 + row) as isize);
                    std::slice::from_raw_parts_mut(p, 16).fill(128);
                }
                for row in 0..8 {
                    let cb = self.work.cb.ptr_mut((mbx * 8) as isize, (mby * 8 + row) as isize);
                    let cr = self.work.cr.ptr_mut((mbx * 8) as isize, (mby * 8 + row) as isize);
                    std::slice::from_raw_parts_mut(cb, 8).fill(128);
                    std::slice::from_raw_parts_mut(cr, 8).fill(128);
                }
            }
        }
    }

    #[inline]
    fn luma_index(&self, mbx: usize, mby: usize, k: usize) -> usize {
        (mby * 2 + (k >> 1)) * self.mb_w * 2 + mbx * 2 + (k & 1)
    }

    fn decode_macroblock(
        &mut self,
        r: &mut WmvBitReader<'_>,
        mbx: usize,
        mby: usize,
        slice_top: usize,
    ) -> bool {
        if self.version <= WmvVersion::Mpeg4v2 {
            return self.decode_macroblock_v12(r, mbx, mby, slice_top);
        }
        let codes = wmv_codes();
        let mb = mby * self.mb_w + mbx;
        let mut intra = self.is_intra_picture;
        let mut cbp = 0i32;

        if !self.is_intra_picture {
            let skip = if self.version == WmvVersion::Wmv2 {
                self.skipped[mb]
            } else {
                self.use_skip_code && r.flag()
            };
            if skip {
                self.mvs[mb] = [0, 0];
                self.intra_serial[mb] = -1;
                for k in 0..4 {
                    let idx = self.luma_index(mbx, mby, k);
                    self.coded_block[idx] = 0;
                }
                self.hshift = 0;
                self.predict(mbx, mby, [0, 0]);
                if self.version == WmvVersion::Wmv2 {
                    self.skipped_this_picture(mb, true);
                }
                return true;
            }
            if self.version == WmvVersion::Wmv2 {
                self.skipped_this_picture(mb, false);
            }
            let tbl = if self.version == WmvVersion::Wmv2 { self.cbp_table } else { 3 };
            let Some(code) = codes.inter_cbp[tbl].read(r) else { return false };
            intra = (code & 0x40) == 0;
            cbp = code & 0x3F;
        } else {
            let Some(code) = codes.intra_cbp.read(r) else { return false };
            for i in 0..6 {
                let mut bit = (code >> (5 - i)) & 1;
                if i < 4 {
                    let bx = (mbx * 2 + (i & 1)) as isize;
                    let by = (mby * 2 + (i >> 1)) as isize;
                    let coded = |x: isize, y: isize| -> u8 {
                        if x >= 0 && y >= 0 {
                            self.coded_block[(y as usize) * self.mb_w * 2 + (x as usize)]
                        } else {
                            0
                        }
                    };
                    let a = coded(bx - 1, by);
                    let b = coded(bx - 1, by - 1);
                    let c = coded(bx, by - 1);
                    bit ^= i32::from(if b == c { a } else { c });
                    self.coded_block[(by as usize) * self.mb_w * 2 + (bx as usize)] = bit as u8;
                }
                cbp |= bit << (5 - i);
            }
        }

        if !intra {
            self.intra_serial[mb] = -1;
            for k in 0..4 {
                let idx = self.luma_index(mbx, mby, k);
                self.coded_block[idx] = 0;
            }
            let predicted = if self.version == WmvVersion::Wmv2 {
                self.wmv2_predictor(r, mbx, mby, slice_top)
            } else {
                self.median_predictor(mbx, mby, slice_top)
            };
            if cbp != 0 {
                if self.per_mb_rl {
                    self.rl_index = Self::decode_012(r);
                    self.rl_chroma_index = self.rl_index;
                }
                if self.version == WmvVersion::Wmv2 && self.abt_flag && self.per_mb_abt {
                    self.per_block_abt = r.flag();
                    if !self.per_block_abt {
                        self.abt_type = Self::decode_012(r) as i32;
                    }
                } else {
                    self.per_block_abt = false;
                }
            }
            let Some(mv) = self.read_motion(r, predicted) else { return false };
            self.hshift = if self.version == WmvVersion::Wmv2 && self.mspel && ((mv[0] | mv[1]) & 1) != 0 {
                r.read(1)
            } else {
                0
            };
            self.mvs[mb] = mv;
            self.predict(mbx, mby, mv);
            for k in 0..6 {
                if (cbp & (32 >> k)) != 0 && !self.inter_block(r, k, mbx, mby) {
                    return false;
                }
            }
            return !r.overrun();
        }

        self.mvs[mb] = [0, 0];
        self.intra_serial[mb] = self.picture_serial;
        let ac_pred = r.flag();
        let aic_dir = if self.inter_intra_pred && !self.is_intra_picture {
            codes.inter_intra.read(r).unwrap_or(0)
        } else {
            0
        };
        if self.per_mb_rl && cbp != 0 {
            self.rl_index = Self::decode_012(r);
            self.rl_chroma_index = self.rl_index;
        }
        for k in 0..6 {
            if !self.intra_block(
                r,
                k,
                mbx,
                mby,
                slice_top,
                (cbp & (32 >> k)) != 0,
                ac_pred,
                aic_dir,
            ) {
                return false;
            }
        }
        !r.overrun()
    }

    fn decode_macroblock_v12(
        &mut self,
        r: &mut WmvBitReader<'_>,
        mbx: usize,
        mby: usize,
        slice_top: usize,
    ) -> bool {
        let codes = wmv_codes();
        let mb = mby * self.mb_w + mbx;
        let intra;
        let mut cbp;

        if !self.is_intra_picture {
            if self.use_skip_code && r.flag() {
                self.mvs[mb] = [0, 0];
                self.intra_serial[mb] = -1;
                self.hshift = 0;
                self.predict(mbx, mby, [0, 0]);
                return true;
            }
            if self.version == WmvVersion::Mpeg4v2 {
                let Some(code) = codes.v2_mb_type.read(r) else { return false };
                intra = (code >> 2) == 1;
                cbp = code & 3;
            } else {
                let Some(code) = codes.mcbpc_inter.read(r) else { return false };
                if (code >> 2) != 0 && (code >> 2) != 3 {
                    return false;
                }
                intra = (code >> 2) == 3;
                cbp = code & 3;
            }
        } else {
            let Some(code) = (if self.version == WmvVersion::Mpeg4v2 {
                codes.v2_intra_cbpc.read(r)
            } else {
                codes.mcbpc_intra.read(r)
            }) else {
                return false;
            };
            if code > 3 {
                return false;
            }
            intra = true;
            cbp = code;
        }

        if !intra {
            let Some(cbpy) = codes.cbpy.read(r) else { return false };
            cbp |= cbpy << 2;
            if self.version == WmvVersion::Mpeg4v1 || (cbp & 3) != 3 {
                cbp ^= 0x3C;
            }
            let predicted = self.median_predictor(mbx, mby, slice_top);
            let mut component = |p: i32| -> Option<i32> {
                let code = codes.motion_code.read(r)?;
                let v = p + code;
                Some(if v <= -64 { v + 64 } else if v >= 64 { v - 64 } else { v })
            };
            let Some(x) = component(predicted[0]) else { return false };
            let Some(y) = component(predicted[1]) else { return false };
            let mv = [x, y];
            self.mvs[mb] = mv;
            self.intra_serial[mb] = -1;
            self.hshift = 0;
            self.predict(mbx, mby, mv);
            for k in 0..6 {
                if (cbp & (32 >> k)) != 0 && !self.inter_block(r, k, mbx, mby) {
                    return false;
                }
            }
            return !r.overrun();
        }

        let ac_pred = self.version == WmvVersion::Mpeg4v2 && r.flag();
        let Some(cbpy) = codes.cbpy.read(r) else { return false };
        cbp |= cbpy << 2;
        if self.version == WmvVersion::Mpeg4v1 && !self.is_intra_picture {
            cbp ^= 0x3C;
        }
        self.mvs[mb] = [0, 0];
        self.intra_serial[mb] = self.picture_serial;
        for k in 0..6 {
            if !self.intra_block(r, k, mbx, mby, slice_top, (cbp & (32 >> k)) != 0, ac_pred, 0) {
                return false;
            }
        }
        !r.overrun()
    }

    fn skipped_this_picture(&mut self, mb: usize, value: bool) {
        if self.skip_marks.len() != self.mb_count {
            self.skip_marks = vec![false; self.mb_count];
        }
        self.skip_marks[mb] = value;
    }

    fn mv(&self, x: isize, y: isize) -> [i32; 2] {
        if x >= 0 && x < self.mb_w as isize && y >= 0 && y < self.mb_h as isize {
            self.mvs[y as usize * self.mb_w + x as usize]
        } else {
            [0, 0]
        }
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    fn median_predictor(&self, mbx: usize, mby: usize, slice_top: usize) -> [i32; 2] {
        let x = mbx as isize;
        let y = mby as isize;
        let a = self.mv(x - 1, y);
        if mby == slice_top {
            return a;
        }
        let b = self.mv(x, y - 1);
        let c = self.mv(x + 1, y - 1);
        [Self::median(a[0], b[0], c[0]), Self::median(a[1], b[1], c[1])]
    }

    fn wmv2_predictor(
        &self,
        r: &mut WmvBitReader<'_>,
        mbx: usize,
        mby: usize,
        slice_top: usize,
    ) -> [i32; 2] {
        let a = self.mv(mbx as isize - 1, mby as isize);
        let b = self.mv(mbx as isize, mby as isize - 1);
        let diff = if mbx > 0 && mby != slice_top && !self.mspel && self.top_left_mv_flag {
            (a[0] - b[0]).abs().max((a[1] - b[1]).abs())
        } else {
            0
        };
        if diff >= 8 {
            if r.flag() { b } else { a }
        } else {
            self.median_predictor(mbx, mby, slice_top)
        }
    }

    fn read_motion(&self, r: &mut WmvBitReader<'_>, predicted: [i32; 2]) -> Option<[i32; 2]> {
        let symbol = wmv_codes().mv[self.mv_index].read(r)?;
        let (x, y) = if symbol != 0 {
            (symbol >> 8, symbol & 0xFF)
        } else {
            (r.read(6), r.read(6))
        };
        let wrap = |v: i32| -> i32 {
            if v <= -64 { v + 64 } else if v >= 64 { v - 64 } else { v }
        };
        Some([wrap(x + predicted[0] - 32), wrap(y + predicted[1] - 32)])
    }

    fn predict(&mut self, mbx: usize, mby: usize, mv: [i32; 2]) {
        let x = (mbx * 16) as isize;
        let y = (mby * 16) as isize;
        let ref_y_stride = self.reference.y.stride;
        let work_y_stride = self.work.y.stride;
        if self.version == WmvVersion::Wmv2 && self.mspel {
            let mut dxy = 2 * (((mv[1] & 1) << 1) | (mv[0] & 1)) + self.hshift;
            let sx = (x + (mv[0] >> 1) as isize).clamp(-16, self.width as isize);
            let sy = (y + (mv[1] >> 1) as isize).clamp(-16, self.height as isize);
            if sx <= -16 || sx >= self.width as isize {
                dxy &= !3;
            }
            if sy <= -16 || sy >= self.height as isize {
                dxy &= !4;
            }
            for k in 0..4 {
                let ox = ((k & 1) * 8) as isize;
                let oy = ((k >> 1) * 8) as isize;
                WmvDsp::mspel_block(
                    dxy,
                    self.work.y.ptr_mut(x + ox, y + oy),
                    self.reference.y.ptr(sx + ox, sy + oy),
                    ref_y_stride,
                );
            }
        } else {
            let ix = (x + (mv[0] >> 1) as isize).clamp(-32, self.reference.y.width as isize + 14);
            let iy = (y + (mv[1] >> 1) as isize).clamp(-32, self.reference.y.height as isize + 14);
            WmvDsp::half_pel(
                self.reference.y.ptr(ix, iy),
                ref_y_stride,
                self.work.y.ptr_mut(x, y),
                work_y_stride,
                16,
                16,
                mv[0] & 1,
                mv[1] & 1,
                self.no_rounding,
                false,
            );
        }

        let cx = (mv[0] >> 1) | (mv[0] & 1);
        let cy = (mv[1] >> 1) | (mv[1] & 1);
        let mut ix = x / 2 + (cx >> 1) as isize;
        let mut iy = y / 2 + (cy >> 1) as isize;
        let mut dx = cx & 1;
        let mut dy = cy & 1;
        if self.version == WmvVersion::Wmv2 && self.mspel {
            let hw = (self.width >> 1) as isize;
            let hh = (self.height >> 1) as isize;
            ix = ix.clamp(-8, hw);
            iy = iy.clamp(-8, hh);
            if ix == hw {
                dx = 0;
            }
            if iy == hh {
                dy = 0;
            }
        } else {
            ix = ix.clamp(-16, self.reference.cb.width as isize + 6);
            iy = iy.clamp(-16, self.reference.cb.height as isize + 6);
        }
        WmvDsp::half_pel(
            self.reference.cb.ptr(ix, iy),
            self.reference.cb.stride,
            self.work.cb.ptr_mut(x / 2, y / 2),
            self.work.cb.stride,
            8,
            8,
            dx,
            dy,
            self.no_rounding,
            false,
        );
        WmvDsp::half_pel(
            self.reference.cr.ptr(ix, iy),
            self.reference.cr.stride,
            self.work.cr.ptr_mut(x / 2, y / 2),
            self.work.cr.stride,
            8,
            8,
            dx,
            dy,
            self.no_rounding,
            false,
        );
    }

    #[inline]
    fn target(&mut self, mbx: usize, mby: usize, k: usize) -> (*mut u8, usize) {
        match k {
            4 => (self.work.cb.ptr_mut((mbx * 8) as isize, (mby * 8) as isize), self.work.cb.stride),
            5 => (self.work.cr.ptr_mut((mbx * 8) as isize, (mby * 8) as isize), self.work.cr.stride),
            _ => (
                self.work
                    .y
                    .ptr_mut((mbx * 16 + (k & 1) * 8) as isize, (mby * 16 + (k >> 1) * 8) as isize),
                self.work.y.stride,
            ),
        }
    }

    #[inline]
    fn dequant(&self, level: i32) -> i16 {
        if level == 0 {
            return 0;
        }
        let q = self.qscale * 2 * level.abs() + ((self.qscale - 1) | 1);
        let v = if level < 0 { -q } else { q };
        v.clamp(i16::MIN as i32, i16::MAX as i32) as i16
    }

    fn inverse(&mut self, k: usize, dst: *mut u8, stride: usize, intra: bool) {
        let blk: &mut [i16; 64] = (&mut self.blocks[k * 64..(k + 1) * 64]).try_into().unwrap();
        if self.version == WmvVersion::Wmv2 {
            WmvDsp::wmv2_idct8x8(blk);
            WmvDsp::store_8x8(blk, dst, stride, !intra);
        } else {
            WmvDsp::idct8_store(blk, dst, stride, !intra);
        }
    }

    fn inter_block(&mut self, r: &mut WmvBitReader<'_>, k: usize, mbx: usize, mby: usize) -> bool {
        self.blocks[k * 64..(k + 1) * 64].fill(0);
        let (dst, stride) = self.target(mbx, mby, k);
        let table = 3 + self.rl_index;
        if self.version == WmvVersion::Wmv2 && self.abt_flag {
            if self.per_block_abt {
                self.abt_type = Self::decode_012(r) as i32;
            }
            if self.abt_type != 0 {
                let codes = wmv_codes();
                let scan = if self.abt_type == 1 { &codes.abt_scan_8x4 } else { &codes.abt_scan_4x8 };
                let parts = [2, 3, 1][Self::decode_012(r)];
                self.blocks[(6 + k) * 64..(7 + k) * 64].fill(0);
                if (parts & 1) != 0 && !self.coefficients(r, k, 0, table, false, scan) {
                    return false;
                }
                if (parts & 2) != 0 && !self.coefficients(r, 6 + k, 0, table, false, scan) {
                    return false;
                }
                let first: &mut [i16; 64] = (&mut self.blocks[k * 64..(k + 1) * 64]).try_into().unwrap();
                if self.abt_type == 1 {
                    WmvDsp::add8x4(first, dst, stride);
                    let second: &mut [i16; 64] =
                        (&mut self.blocks[(6 + k) * 64..(7 + k) * 64]).try_into().unwrap();
                    WmvDsp::add8x4(second, unsafe { dst.add(4 * stride) }, stride);
                } else {
                    WmvDsp::add4x8(first, dst, stride);
                    let second: &mut [i16; 64] =
                        (&mut self.blocks[(6 + k) * 64..(7 + k) * 64]).try_into().unwrap();
                    WmvDsp::add4x8(second, unsafe { dst.add(4) }, stride);
                }
                return true;
            }
        }
        let scan = self.scans[0];
        if !self.coefficients(r, k, 0, table, false, scan) {
            return false;
        }
        self.inverse(k, dst, stride, false);
        true
    }

    fn coefficients(
        &mut self,
        r: &mut WmvBitReader<'_>,
        blk_idx: usize,
        start: usize,
        table: usize,
        intra: bool,
        scan: &[u8; 64],
    ) -> bool {
        let rl = &wmv_codes().rl[table];
        let run_diff = if intra {
            i32::from(self.version >= WmvVersion::Wmv1)
        } else {
            i32::from(self.version != WmvVersion::Mpeg4v2)
        };
        let mut pos = start as i32;
        loop {
            let Some(symbol) = rl.read(r) else { return false };
            let (last, run, mut level);
            if symbol >= 0 {
                last = symbol >> 16;
                run = (symbol >> 8) & 0xFF;
                level = symbol & 0xFF;
                if r.flag() {
                    level = -level;
                }
            } else if self.version == WmvVersion::Mpeg4v1 {
                last = r.read(1);
                run = r.read(6);
                level = r.read(8);
                if level >= 128 {
                    level -= 256;
                }
            } else if r.flag() {
                let Some(s) = rl.read(r) else { return false };
                if s < 0 {
                    return false;
                }
                last = s >> 16;
                run = (s >> 8) & 0xFF;
                level = (s & 0xFF) + rl.max_level[last as usize][run as usize];
                if r.flag() {
                    level = -level;
                }
            } else if r.flag() {
                let Some(s) = rl.read(r) else { return false };
                if s < 0 {
                    return false;
                }
                last = s >> 16;
                level = s & 0xFF;
                run = ((s >> 8) & 0xFF) + rl.max_run[last as usize][level.min(63) as usize] + run_diff;
                if r.flag() {
                    level = -level;
                }
            } else if self.version <= WmvVersion::Mpeg4v3 {
                last = r.read(1);
                run = r.read(6);
                level = r.read(8);
                if level >= 128 {
                    level -= 256;
                }
            } else {
                last = r.read(1);
                if self.esc3_level == 0 {
                    let length = if self.qscale < 8 {
                        let l = r.read(3) as usize;
                        if l == 0 { 8 + r.read(1) as usize } else { l }
                    } else {
                        let mut l = 2usize;
                        while l < 8 && r.peek(1) == 0 {
                            l += 1;
                            r.skip(1);
                        }
                        if l < 8 {
                            r.skip(1);
                        }
                        l
                    };
                    self.esc3_level = length;
                    self.esc3_run = r.read(2) as usize + 3;
                }
                run = r.read(self.esc3_run);
                let negative = r.flag();
                level = r.read(self.esc3_level);
                if negative {
                    level = -level;
                }
            }

            pos += run;
            if pos > 63 || (pos == 63 && last == 0) {
                return true;
            }
            let val = if intra {
                level.clamp(i16::MIN as i32, i16::MAX as i32) as i16
            } else {
                self.dequant(level)
            };
            self.blocks[blk_idx * 64 + scan[pos as usize] as usize] = val;
            pos += 1;
            if last == 1 {
                return true;
            }
            if r.overrun() {
                return false;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn intra_block(
        &mut self,
        r: &mut WmvBitReader<'_>,
        k: usize,
        mbx: usize,
        mby: usize,
        slice_top: usize,
        coded: bool,
        ac_pred: bool,
        aic_dir: i32,
    ) -> bool {
        let blk_base = k * 64;
        self.blocks[blk_base..blk_base + 64].fill(0);
        let codes = wmv_codes();
        let chroma = k >= 4;

        let mut level: i32;
        if self.version <= WmvVersion::Mpeg4v2 {
            let vlc = if chroma { &codes.v2_dc_size_chroma } else { &codes.v2_dc_size_luma };
            let Some(size) = vlc.read(r) else { return false };
            level = 0;
            if size > 0 {
                let s = size as usize;
                let code = r.read(s);
                level = if (code >> (s - 1)) == 0 { code - (1 << s) + 1 } else { code };
                if s > 8 {
                    r.skip(1);
                }
            }
        } else {
            let Some(symbol) = codes.dc[self.dc_index][usize::from(chroma)].read(r) else {
                return false;
            };
            level = symbol;
            if symbol == 119 {
                level = r.read(8);
                if r.flag() {
                    level = -level;
                }
            } else if symbol != 0 && r.flag() {
                level = -level;
            }
        }

        let q = self.qscale as usize;
        let scale = match self.version {
            WmvVersion::Mpeg4v1 | WmvVersion::Mpeg4v2 => 8,
            WmvVersion::Mpeg4v3 => {
                (if chroma { tables::DC_SCALE_CHROMA[q] } else { tables::DC_SCALE_LUMA_V3[q] }) as i32
            }
            _ => {
                (if chroma { tables::DC_SCALE_CHROMA[q] } else { tables::DC_SCALE_LUMA[q] }) as i32
            }
        };

        let (bx, by, grid_w, base) = if chroma {
            (mbx as isize, mby as isize, self.mb_w, (4 + k - 4) * self.mb_count)
        } else {
            ((mbx * 2 + (k & 1)) as isize, (mby * 2 + (k >> 1)) as isize, self.mb_w * 2, 0)
        };
        let pred_index = |x: isize, y: isize| -> Option<usize> {
            if x < 0 || y < 0 {
                return None;
            }
            let mx = if chroma { x as usize } else { (x as usize) / 2 };
            let my = if chroma { y as usize } else { (y as usize) / 2 };
            if self.version <= WmvVersion::Mpeg4v3 && my < slice_top {
                return None;
            }
            if self.intra_serial[my * self.mb_w + mx] != self.picture_serial {
                return None;
            }
            Some(base + (y as usize) * grid_w + (x as usize))
        };

        let ia = pred_index(bx - 1, by);
        let ib = pred_index(bx - 1, by - 1);
        let ic = pred_index(bx, by - 1);
        let dc_val = |idx: Option<usize>| -> i32 { idx.map_or(1024, |i| self.pred[i * 16]) };
        let mut a = (dc_val(ia) + scale / 2) / scale;
        let mut c = (dc_val(ic) + scale / 2) / scale;
        let b = (dc_val(ib) + scale / 2) / scale;

        let from_top = if self.inter_intra_pred && !self.is_intra_picture {
            if k == 1 {
                false
            } else if k == 2 {
                true
            } else if k == 3 {
                (a - b).abs() < (b - c).abs()
            } else {
                let (dst, stride) = self.target(mbx, mby, k);
                let mean = |p: *const u8| -> i32 {
                    let mut sum = 0i32;
                    unsafe {
                        for row in 0..8 {
                            for col in 0..8 {
                                sum += *p.add(row * stride + col) as i32;
                            }
                        }
                    }
                    (sum + (scale * 8) / 2) / (scale * 8)
                };
                a = if mbx == 0 { (1024 + scale / 2) / scale } else { mean(unsafe { dst.sub(8) }) };
                c = if mby == 0 {
                    (1024 + scale / 2) / scale
                } else {
                    mean(unsafe { dst.sub(8 * stride) })
                };
                match aic_dir {
                    0 => false,
                    1 => k == 0,
                    2 => k != 0,
                    _ => true,
                }
            }
        } else if self.version <= WmvVersion::Mpeg4v3 {
            (a - b).abs() <= (b - c).abs()
        } else {
            (a - b).abs() < (b - c).abs()
        };

        if self.version == WmvVersion::Mpeg4v1 {
            let component = if chroma { k - 3 } else { 0 };
            level += self.last_dc[component];
            self.last_dc[component] = level;
        } else {
            level += if from_top { c } else { a };
        }

        let own = (base + (by as usize) * grid_w + (bx as usize)) * 16;
        self.pred[own] = level * scale;

        if coded {
            let scan = if ac_pred {
                if from_top { self.scans[2] } else { self.scans[3] }
            } else {
                self.scans[1]
            };
            let table = if chroma { 3 + self.rl_chroma_index } else { self.rl_index };
            if !self.coefficients(r, k, 1, table, true, scan) {
                return false;
            }
        }

        if ac_pred
            && let Some(source) = if from_top { ic } else { ia }
        {
            let p = source * 16;
            for i in 1..8 {
                let at = if from_top { i } else { i * 8 };
                let p_idx = p + if from_top { i } else { 7 + i };
                let sum = self.blocks[blk_base + at] as i32 + self.pred[p_idx];
                self.blocks[blk_base + at] = sum.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            }
        }
        for i in 1..8 {
            self.pred[own + i] = self.blocks[blk_base + i] as i32;
            self.pred[own + 7 + i] = self.blocks[blk_base + i * 8] as i32;
        }
        for i in 1..64 {
            let v = self.blocks[blk_base + i];
            if v != 0 {
                self.blocks[blk_base + i] = self.dequant(v as i32);
            }
        }
        self.blocks[blk_base] = (level * scale).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
        let (dst, stride) = self.target(mbx, mby, k);
        self.inverse(k, dst, stride, true);
        true
    }

    fn deblock(&mut self, mbx: usize, mby: usize) {
        let mb = mby * self.mb_w + mbx;
        let skip = |m: usize| -> bool {
            !self.is_intra_picture && m < self.skip_marks.len() && self.skip_marks[m]
        };
        let ys = self.work.y.stride;
        let cs = self.work.cb.stride;
        let y = self.work.y.ptr_mut((mbx * 16) as isize, (mby * 16) as isize);
        let cb = self.work.cb.ptr_mut((mbx * 8) as isize, (mby * 8) as isize);
        let cr = self.work.cr.ptr_mut((mbx * 8) as isize, (mby * 8) as isize);
        let qc = if skip(mb) { 0 } else { self.qscale };

        unsafe {
            if qc > 0 {
                WmvDsp::loop_filter_h_edge(y.add(8 * ys), ys, qc);
                WmvDsp::loop_filter_h_edge(y.add(8 * ys + 8), ys, qc);
            }
            if mby > 0 {
                let qtt = if skip(mb - self.mb_w) { 0 } else { self.qscale };
                let qtc = if qc > 0 { qc } else { qtt };
                if qtc > 0 {
                    WmvDsp::loop_filter_h_edge(y, ys, qtc);
                    WmvDsp::loop_filter_h_edge(y.add(8), ys, qtc);
                    WmvDsp::loop_filter_h_edge(cb, cs, qtc);
                    WmvDsp::loop_filter_h_edge(cr, cs, qtc);
                }
                if qtt > 0 {
                    WmvDsp::loop_filter_v_edge(y.sub(8 * ys).add(8), ys, qtt);
                }
                if mbx > 0 {
                    let qdt = if qtt > 0 || skip(mb - 1 - self.mb_w) { qtt } else { self.qscale };
                    if qdt > 0 {
                        WmvDsp::loop_filter_v_edge(y.sub(8 * ys), ys, qdt);
                        WmvDsp::loop_filter_v_edge(cb.sub(8 * cs), cs, qdt);
                        WmvDsp::loop_filter_v_edge(cr.sub(8 * cs), cs, qdt);
                    }
                }
            }
            if qc > 0 {
                WmvDsp::loop_filter_v_edge(y.add(8), ys, qc);
                if mby + 1 == self.mb_h {
                    WmvDsp::loop_filter_v_edge(y.add(8 * ys + 8), ys, qc);
                }
            }
            if mbx > 0 {
                let qlc = if qc > 0 || skip(mb - 1) { qc } else { self.qscale };
                if qlc > 0 {
                    WmvDsp::loop_filter_v_edge(y, ys, qlc);
                    if mby + 1 == self.mb_h {
                        WmvDsp::loop_filter_v_edge(y.add(8 * ys), ys, qlc);
                        WmvDsp::loop_filter_v_edge(cb, cs, qlc);
                        WmvDsp::loop_filter_v_edge(cr, cs, qlc);
                    }
                }
            }
        }
    }
}

impl VideoDecoder for WmvDecoder {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _dts_ns: Option<i64>,
        _keyframe: bool,
    ) -> Vec<VideoPicture> {
        if packet.is_empty() {
            return if self.have_reference { self.emit(&self.reference, pts_ns) } else { Vec::new() };
        }
        let mut buf = std::mem::replace(&mut self.buffer, WmvPacketBuffer::new());
        buf.load(packet);
        let mut r = buf.reader();
        let hdr = self.read_header(&mut r);
        match hdr {
            HeaderResult::Invalid => {
                self.buffer = buf;
                return Vec::new();
            }
            HeaderResult::RepeatPicture => {
                self.buffer = buf;
                return if self.have_reference {
                    self.emit(&self.reference, pts_ns)
                } else {
                    Vec::new()
                };
            }
            HeaderResult::Picture => {}
        }
        if !self.is_intra_picture && !self.have_reference {
            self.buffer = buf;
            return Vec::new();
        }
        self.picture_serial = self.picture_serial.wrapping_add(1);
        if self.is_intra_picture && self.version == WmvVersion::Wmv2 && self.j_type {
            let planes = [
                X8Plane { origin: self.work.y.ptr_mut(0, 0), stride: self.work.y.stride },
                X8Plane { origin: self.work.cb.ptr_mut(0, 0), stride: self.work.cb.stride },
                X8Plane { origin: self.work.cr.ptr_mut(0, 0), stride: self.work.cr.stride },
            ];
            let quant = X8Quant { dquant: 2 * self.qscale, qsum: (self.qscale - 1) | 1 };
            // A damaged J-frame keeps the blocks decoded before the damage, as other pictures do.
            let _ = IntraX8::default().decode(&mut r, planes, self.mb_w, self.mb_h, quant, self.loop_filter);
        } else {
            self.decode_macroblocks(&mut r);
        }
        if self.version == WmvVersion::Mpeg4v3 && self.is_intra_picture {
            self.read_trailing_extension(&mut r);
        }
        self.buffer = buf;
        self.work.extend_edges(self.mb_w * 16, self.mb_h * 16);
        std::mem::swap(&mut self.work, &mut self.reference);
        self.have_reference = true;
        self.emit(&self.reference, pts_ns)
    }

    fn reset(&mut self) {
        self.have_reference = false;
    }
}

fn reduced_sar(h: u64, v: u64) -> Option<(u32, u32)> {
    if h == 0 || v == 0 || h == v {
        return None;
    }
    let (mut a, mut b) = (h, v);
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    let g = a.max(1);
    Some((u32::try_from(h / g).ok()?, u32::try_from(v / g).ok()?))
}

const ZIGZAG: [u8; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47,
    55, 62, 63,
];

const ALTERNATE_HORIZONTAL: [u8; 64] = [
    0, 1, 2, 3, 8, 9, 16, 17, 10, 11, 4, 5, 6, 7, 15, 14, 13, 12, 19, 18, 24, 25, 32, 33, 26, 27, 20, 21, 22, 23, 28, 29,
    30, 31, 34, 35, 40, 41, 48, 49, 42, 43, 36, 37, 38, 39, 44, 45, 46, 47, 50, 51, 56, 57, 58, 59, 52, 53, 54, 55, 60,
    61, 62, 63,
];

const ALTERNATE_VERTICAL: [u8; 64] = [
    0, 8, 16, 24, 1, 9, 2, 10, 17, 25, 32, 40, 48, 56, 57, 49, 41, 33, 26, 18, 3, 11, 4, 12, 19, 27, 34, 42, 50, 58, 35,
    43, 51, 59, 20, 28, 5, 13, 6, 14, 21, 29, 36, 44, 52, 60, 37, 45, 53, 61, 22, 30, 7, 15, 23, 31, 38, 46, 54, 62, 39,
    47, 55, 63,
];

#[allow(clippy::type_complexity)]
const M4V_COEFF_CODES: [(&str, (i32, i32, i32), (i32, i32, i32)); 102] = [
    ("10", (0, 0, 1), (0, 0, 1)), ("1111", (0, 0, 2), (0, 0, 3)), ("010101", (0, 0, 3), (0, 0, 6)),
    ("0010111", (0, 0, 4), (0, 0, 9)), ("00011111", (0, 0, 5), (0, 0, 10)), ("000100101", (0, 0, 6), (0, 0, 13)),
    ("000100100", (0, 0, 7), (0, 0, 14)), ("0000100001", (0, 0, 8), (0, 0, 17)), ("0000100000", (0, 0, 9), (0, 0, 18)),
    ("00000000111", (0, 0, 10), (0, 0, 21)), ("00000000110", (0, 0, 11), (0, 0, 22)),
    ("00000100000", (0, 0, 12), (0, 0, 23)),
    ("110", (0, 1, 1), (0, 0, 2)), ("010100", (0, 1, 2), (0, 1, 2)), ("00011110", (0, 1, 3), (0, 0, 11)),
    ("0000001111", (0, 1, 4), (0, 0, 19)), ("00000100001", (0, 1, 5), (0, 0, 24)),
    ("000001010000", (0, 1, 6), (0, 0, 25)),
    ("1110", (0, 2, 1), (0, 1, 1)), ("00011101", (0, 2, 2), (0, 0, 12)), ("0000001110", (0, 2, 3), (0, 0, 20)),
    ("000001010001", (0, 2, 4), (0, 0, 26)),
    ("01101", (0, 3, 1), (0, 0, 4)), ("000100011", (0, 3, 2), (0, 0, 15)), ("0000001101", (0, 3, 3), (0, 1, 7)),
    ("01100", (0, 4, 1), (0, 0, 5)), ("000100010", (0, 4, 2), (0, 4, 2)), ("000001010010", (0, 4, 3), (0, 0, 27)),
    ("01011", (0, 5, 1), (0, 2, 1)), ("0000001100", (0, 5, 2), (0, 2, 4)), ("000001010011", (0, 5, 3), (0, 1, 9)),
    ("010011", (0, 6, 1), (0, 0, 7)), ("0000001011", (0, 6, 2), (0, 3, 4)), ("000001010100", (0, 6, 3), (0, 6, 3)),
    ("010010", (0, 7, 1), (0, 0, 8)), ("0000001010", (0, 7, 2), (0, 4, 3)),
    ("010001", (0, 8, 1), (0, 3, 1)), ("0000001001", (0, 8, 2), (0, 8, 2)),
    ("010000", (0, 9, 1), (0, 4, 1)), ("0000001000", (0, 9, 2), (0, 5, 3)),
    ("0010110", (0, 10, 1), (0, 1, 3)), ("000001010101", (0, 10, 2), (0, 1, 10)),
    ("0010101", (0, 11, 1), (0, 2, 2)), ("0010100", (0, 12, 1), (0, 7, 1)), ("00011100", (0, 13, 1), (0, 1, 4)),
    ("00011011", (0, 14, 1), (0, 3, 2)), ("000100001", (0, 15, 1), (0, 0, 16)), ("000100000", (0, 16, 1), (0, 1, 5)),
    ("000011111", (0, 17, 1), (0, 1, 6)), ("000011110", (0, 18, 1), (0, 2, 3)), ("000011101", (0, 19, 1), (0, 3, 3)),
    ("000011100", (0, 20, 1), (0, 5, 2)), ("000011011", (0, 21, 1), (0, 6, 2)), ("000011010", (0, 22, 1), (0, 7, 2)),
    ("00000100010", (0, 23, 1), (0, 1, 8)), ("00000100011", (0, 24, 1), (0, 9, 2)),
    ("000001010110", (0, 25, 1), (0, 2, 5)), ("000001010111", (0, 26, 1), (0, 7, 3)),
    ("0111", (1, 0, 1), (1, 0, 1)), ("000011001", (1, 0, 2), (0, 11, 1)), ("00000000101", (1, 0, 3), (1, 0, 6)),
    ("001111", (1, 1, 1), (1, 1, 1)), ("00000000100", (1, 1, 2), (1, 0, 7)),
    ("001110", (1, 2, 1), (1, 2, 1)), ("001101", (1, 3, 1), (0, 5, 1)), ("001100", (1, 4, 1), (1, 0, 2)),
    ("0010011", (1, 5, 1), (1, 5, 1)), ("0010010", (1, 6, 1), (0, 6, 1)), ("0010001", (1, 7, 1), (1, 3, 1)),
    ("0010000", (1, 8, 1), (1, 4, 1)), ("00011010", (1, 9, 1), (1, 9, 1)), ("00011001", (1, 10, 1), (0, 8, 1)),
    ("00011000", (1, 11, 1), (0, 9, 1)), ("00010111", (1, 12, 1), (0, 10, 1)), ("00010110", (1, 13, 1), (1, 0, 3)),
    ("00010101", (1, 14, 1), (1, 6, 1)), ("00010100", (1, 15, 1), (1, 7, 1)), ("00010011", (1, 16, 1), (1, 8, 1)),
    ("000011000", (1, 17, 1), (0, 12, 1)), ("000010111", (1, 18, 1), (1, 0, 4)), ("000010110", (1, 19, 1), (1, 1, 2)),
    ("000010101", (1, 20, 1), (1, 10, 1)), ("000010100", (1, 21, 1), (1, 11, 1)), ("000010011", (1, 22, 1), (1, 12, 1)),
    ("000010010", (1, 23, 1), (1, 13, 1)), ("000010001", (1, 24, 1), (1, 14, 1)),
    ("0000000111", (1, 25, 1), (0, 13, 1)), ("0000000110", (1, 26, 1), (1, 0, 5)), ("0000000101", (1, 27, 1), (1, 1, 3)),
    ("0000000100", (1, 28, 1), (1, 2, 2)), ("00000100100", (1, 29, 1), (1, 3, 2)), ("00000100101", (1, 30, 1), (1, 4, 2)),
    ("00000100110", (1, 31, 1), (1, 15, 1)), ("00000100111", (1, 32, 1), (1, 16, 1)),
    ("000001011000", (1, 33, 1), (0, 14, 1)), ("000001011001", (1, 34, 1), (1, 0, 8)),
    ("000001011010", (1, 35, 1), (1, 5, 2)), ("000001011011", (1, 36, 1), (1, 6, 2)),
    ("000001011100", (1, 37, 1), (1, 17, 1)), ("000001011101", (1, 38, 1), (1, 18, 1)),
    ("000001011110", (1, 39, 1), (1, 19, 1)), ("000001011111", (1, 40, 1), (1, 20, 1)),
];

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::riff;

    fn vfw_track(tag: &[u8; 4], w: i64, h: i64, extra: &[u8]) -> Track {
        Track {
            codec_id: riff::VFW_CODEC_ID.to_string(),
            codec_private: Some(riff::vfw_header(tag, w, h, extra)),
            ..Track::default()
        }
    }

    #[test]
    fn opens_all_wmv_and_msmpeg4_fourccs() {
        for tag in [
            b"MPG4", b"MP41", b"MP42", b"DIV2", b"MP43", b"DIV3", b"MPG3", b"DIV4", b"DIV5",
            b"DIV6", b"DVX3", b"AP41", b"COL0", b"COL1", b"WMV1", b"WMV2", b"GXVE",
        ] {
            let extra = if tag == b"WMV2" || tag == b"GXVE" { vec![0x01, 0x02, 0x03, 0x01] } else { vec![] };
            let t = vfw_track(tag, 320, 240, &extra);
            let dec = WmvDecoder::from_track(&t).expect("should open");
            assert_eq!(dec.width(), 320);
            assert_eq!(dec.height(), 240);
        }
    }

    #[test]
    fn rejects_invalid_wmv2_extra_and_oversized() {
        let mut t = vfw_track(b"WMV2", 320, 240, &[0; 2]);
        assert!(WmvDecoder::from_track(&t).is_none());

        t.codec_private = Some(riff::vfw_header(b"WMV1", 8192, 8192, &[]));
        assert!(WmvDecoder::from_track(&t).is_none());
    }

    #[test]
    fn empty_and_invalid_packets_before_keyframe_are_safe() {
        let t = vfw_track(b"WMV2", 64, 64, &[0x00, 0x00, 0x01, 0x00]);
        let mut dec = WmvDecoder::from_track(&t).unwrap();
        assert!(dec.decode(&[], 0, None, false).is_empty());
        assert!(dec.decode(&[0xFF, 0x00], 40_000_000, None, false).is_empty());
        assert!(dec.flush().is_empty());
        dec.reset();
    }
}
