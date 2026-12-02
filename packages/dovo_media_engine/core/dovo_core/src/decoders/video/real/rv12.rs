//! RealVideo 1.0 and 2.0 (`V_REAL/RV10`, `V_REAL/RV20`) decoder.

use std::sync::OnceLock;

use crate::codec::real_audio::RealVideoHeader;
use crate::decoders::video::{VideoDecoder, VideoPicture};
use crate::kernels::{dovo_idct8_store, dovo_m4v_halfpel};
use crate::media::Track;

use super::tables::*;
use super::{BitReader, PaddedBuffer, PlanarFrame, Plane, VlcTable};

#[derive(Clone, Copy, PartialEq, Eq)]
enum PictureType {
    I,
    P,
    B,
}

#[derive(Clone, Copy)]
struct BKind {
    direct: bool,
    forward: bool,
    backward: bool,
    coded: bool,
    quant: bool,
    intra: bool,
}

const B_KINDS: [Option<BKind>; 15] = [
    Some(BKind { direct: true, forward: true, backward: true, coded: false, quant: false, intra: false }),
    Some(BKind { direct: true, forward: true, backward: true, coded: true, quant: false, intra: false }),
    Some(BKind { direct: true, forward: true, backward: true, coded: true, quant: true, intra: false }),
    Some(BKind { direct: false, forward: true, backward: false, coded: false, quant: false, intra: false }),
    Some(BKind { direct: false, forward: true, backward: false, coded: true, quant: false, intra: false }),
    Some(BKind { direct: false, forward: true, backward: false, coded: true, quant: true, intra: false }),
    Some(BKind { direct: false, forward: false, backward: true, coded: false, quant: false, intra: false }),
    Some(BKind { direct: false, forward: false, backward: true, coded: true, quant: false, intra: false }),
    Some(BKind { direct: false, forward: false, backward: true, coded: true, quant: true, intra: false }),
    Some(BKind { direct: false, forward: true, backward: true, coded: false, quant: false, intra: false }),
    Some(BKind { direct: false, forward: true, backward: true, coded: true, quant: false, intra: false }),
    Some(BKind { direct: false, forward: true, backward: true, coded: true, quant: true, intra: false }),
    None, // stuffing
    Some(BKind { direct: false, forward: false, backward: false, coded: true, quant: false, intra: true }),
    Some(BKind { direct: false, forward: false, backward: false, coded: true, quant: true, intra: true }),
];

const CHROMA_ROUNDING: [i32; 16] = [0, 0, 0, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1];

const ZIGZAG: [u8; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

const ALTERNATE_HORIZONTAL: [u8; 64] = [
    0, 1, 2, 3, 8, 9, 16, 17, 10, 11, 4, 5, 6, 7, 15, 14, 13, 12, 19, 18, 24, 25, 32, 33, 26, 27,
    20, 21, 22, 23, 28, 29, 30, 31, 34, 35, 40, 41, 48, 49, 42, 43, 36, 37, 38, 39, 44, 45, 46, 47,
    50, 51, 56, 57, 58, 59, 52, 53, 54, 55, 60, 61, 62, 63,
];

const ALTERNATE_VERTICAL: [u8; 64] = [
    0, 8, 16, 24, 1, 9, 2, 10, 17, 25, 32, 40, 48, 56, 57, 49, 41, 33, 26, 18, 3, 11, 4, 12, 19,
    27, 34, 42, 50, 58, 35, 43, 51, 59, 20, 28, 5, 13, 6, 14, 21, 29, 36, 44, 52, 60, 37, 45, 53,
    61, 22, 30, 7, 15, 23, 31, 38, 46, 54, 62, 39, 47, 55, 63,
];

const COEFF_ESCAPE: i32 = -1;

struct Rv12Vlcs {
    intra: VlcTable,
    b_type: VlcTable,
    b_chroma: VlcTable,
    dc_luma: VlcTable,
    dc_chroma: VlcTable,
    inter_types: VlcTable,
    mcbpc_intra: VlcTable,
    cbpy: VlcTable,
    motion_code: VlcTable,
    inter_coeff: VlcTable,
}

fn vlcs() -> &'static Rv12Vlcs {
    static CACHE: OnceLock<Rv12Vlcs> = OnceLock::new();
    CACHE.get_or_init(|| {
        let intra = VlcTable::from_codes(
            &RV12_INTRA_CODES
                .iter()
                .zip(RV12_INTRA_LENGTHS.iter())
                .enumerate()
                .filter(|(_, (_, l))| **l > 0)
                .map(|(i, (&c, &l))| (c, l as usize, i as i32))
                .collect::<Vec<_>>(),
        );
        let b_type = VlcTable::from_codes(
            &RV12_B_TYPE_CODES
                .iter()
                .zip(RV12_B_TYPE_LENGTHS.iter())
                .enumerate()
                .filter(|(_, (_, l))| **l > 0)
                .map(|(i, (&c, &l))| (c, l as usize, i as i32))
                .collect::<Vec<_>>(),
        );
        let b_chroma = VlcTable::from_codes(
            &RV12_B_CHROMA_CODES
                .iter()
                .zip(RV12_B_CHROMA_LENGTHS.iter())
                .enumerate()
                .filter(|(_, (_, l))| **l > 0)
                .map(|(i, (&c, &l))| (c, l as usize, i as i32))
                .collect::<Vec<_>>(),
        );
        let dc_luma = VlcTable::from_ordered_lengths(
            RV12_DC_LUMA_LENGTHS,
            &RV12_DC_LUMA_SYMBOLS.iter().map(|&s| s as i32).collect::<Vec<_>>(),
        );
        let dc_chroma = VlcTable::from_ordered_lengths(
            RV12_DC_CHROMA_LENGTHS,
            &RV12_DC_CHROMA_SYMBOLS.iter().map(|&s| s as i32).collect::<Vec<_>>(),
        );
        let inter_types = VlcTable::from_bitstrings(&[
            ("1", 0), ("0011", 1), ("0010", 2), ("000101", 3),
            ("00011", 4), ("00000100", 5), ("00000011", 6), ("0000011", 7),
            ("011", 8), ("0000111", 9), ("0000110", 10), ("000000101", 11),
            ("000100", 12), ("000000100", 13), ("000000011", 14), ("000000010", 15),
            ("010", 16), ("0000101", 17), ("0000100", 18), ("00000101", 19),
            ("000000001", 20),
            ("00000000010", 24), ("0000000001100", 25), ("0000000001110", 26), ("0000000001111", 27),
        ]);
        let mcbpc_intra = VlcTable::from_bitstrings(&[
            ("1", 0), ("001", 1), ("010", 2), ("011", 3),
            ("0001", 4), ("000001", 5), ("000010", 6), ("000011", 7),
            ("000000001", 8),
        ]);
        let cbpy = VlcTable::from_bitstrings(&[
            ("0011", 0), ("00101", 1), ("00100", 2), ("1001", 3),
            ("00011", 4), ("0111", 5), ("000010", 6), ("1011", 7),
            ("00010", 8), ("000011", 9), ("0101", 10), ("1010", 11),
            ("0100", 12), ("1000", 13), ("0110", 14), ("11", 15),
        ]);

        let magnitudes = [
            "1", "01", "001", "0001", "000011", "0000101", "0000100", "0000011",
            "000001011", "000001010", "000001001", "0000010001", "0000010000", "0000001111",
            "0000001110", "0000001101", "0000001100", "0000001011", "0000001010", "0000001001",
            "0000001000", "0000000111", "0000000110", "0000000101", "0000000100", "00000000111",
            "00000000110", "00000000101", "00000000100", "00000000011", "00000000010",
            "000000000011", "000000000010",
        ];
        let mut mv_codes = Vec::with_capacity(65);
        mv_codes.push((magnitudes[0].to_string(), 0));
        for (k, &pat) in magnitudes.iter().enumerate().skip(1) {
            mv_codes.push((format!("{pat}0"), k as i32));
            mv_codes.push((format!("{pat}1"), -(k as i32)));
        }
        let motion_code = VlcTable::from_bitstrings(
            &mv_codes.iter().map(|(s, v)| (s.as_str(), *v)).collect::<Vec<_>>(),
        );

        let coeff_entries: [(&str, i32, i32, i32); 102] = [
            ("10", 0, 0, 1), ("1111", 0, 0, 2), ("010101", 0, 0, 3), ("0010111", 0, 0, 4),
            ("00011111", 0, 0, 5), ("000100101", 0, 0, 6), ("000100100", 0, 0, 7),
            ("0000100001", 0, 0, 8), ("0000100000", 0, 0, 9), ("00000000111", 0, 0, 10),
            ("00000000110", 0, 0, 11), ("00000100000", 0, 0, 12),
            ("110", 0, 1, 1), ("010100", 0, 1, 2), ("00011110", 0, 1, 3), ("0000001111", 0, 1, 4),
            ("00000100001", 0, 1, 5), ("000001010000", 0, 1, 6),
            ("1110", 0, 2, 1), ("00011101", 0, 2, 2), ("0000001110", 0, 2, 3),
            ("000001010001", 0, 2, 4),
            ("01101", 0, 3, 1), ("000100011", 0, 3, 2), ("0000001101", 0, 3, 3),
            ("01100", 0, 4, 1), ("000100010", 0, 4, 2), ("000001010010", 0, 4, 3),
            ("01011", 0, 5, 1), ("0000001100", 0, 5, 2), ("000001010011", 0, 5, 3),
            ("010011", 0, 6, 1), ("0000001011", 0, 6, 2), ("000001010100", 0, 6, 3),
            ("010010", 0, 7, 1), ("0000001010", 0, 7, 2),
            ("010001", 0, 8, 1), ("0000001001", 0, 8, 2),
            ("010000", 0, 9, 1), ("0000001000", 0, 9, 2),
            ("0010110", 0, 10, 1), ("000001010101", 0, 10, 2),
            ("0010101", 0, 11, 1), ("0010100", 0, 12, 1), ("00011100", 0, 13, 1),
            ("00011011", 0, 14, 1), ("000100001", 0, 15, 1), ("000100000", 0, 16, 1),
            ("000011111", 0, 17, 1), ("000011110", 0, 18, 1), ("000011101", 0, 19, 1),
            ("000011100", 0, 20, 1), ("000011011", 0, 21, 1), ("000011010", 0, 22, 1),
            ("00000100010", 0, 23, 1), ("00000100011", 0, 24, 1),
            ("000001010110", 0, 25, 1), ("000001010111", 0, 26, 1),
            ("0111", 1, 0, 1), ("000011001", 1, 0, 2), ("00000000101", 1, 0, 3),
            ("001111", 1, 1, 1), ("00000000100", 1, 1, 2),
            ("001110", 1, 2, 1), ("001101", 1, 3, 1), ("001100", 1, 4, 1),
            ("0010011", 1, 5, 1), ("0010010", 1, 6, 1), ("0010001", 1, 7, 1),
            ("0010000", 1, 8, 1), ("00011010", 1, 9, 1), ("00011001", 1, 10, 1),
            ("00011000", 1, 11, 1), ("00010111", 1, 12, 1), ("00010110", 1, 13, 1),
            ("00010101", 1, 14, 1), ("00010100", 1, 15, 1), ("00010011", 1, 16, 1),
            ("000011000", 1, 17, 1), ("000010111", 1, 18, 1), ("000010110", 1, 19, 1),
            ("000010101", 1, 20, 1), ("000010100", 1, 21, 1), ("000010011", 1, 22, 1),
            ("000010010", 1, 23, 1), ("000010001", 1, 24, 1),
            ("0000000111", 1, 25, 1), ("0000000110", 1, 26, 1), ("0000000101", 1, 27, 1),
            ("0000000100", 1, 28, 1), ("00000100100", 1, 29, 1), ("00000100101", 1, 30, 1),
            ("00000100110", 1, 31, 1), ("00000100111", 1, 32, 1),
            ("000001011000", 1, 33, 1), ("000001011001", 1, 34, 1),
            ("000001011010", 1, 35, 1), ("000001011011", 1, 36, 1),
            ("000001011100", 1, 37, 1), ("000001011101", 1, 38, 1),
            ("000001011110", 1, 39, 1), ("000001011111", 1, 40, 1),
        ];
        let mut inter_list: Vec<(&str, i32)> = coeff_entries
            .iter()
            .map(|&(code, last, run, level)| (code, (last << 16) | (run << 8) | level))
            .collect();
        inter_list.push(("0000011", COEFF_ESCAPE));
        let inter_coeff = VlcTable::from_bitstrings(&inter_list);

        Rv12Vlcs {
            intra,
            b_type,
            b_chroma,
            dc_luma,
            dc_chroma,
            inter_types,
            mcbpc_intra,
            cbpy,
            motion_code,
            inter_coeff,
        }
    })
}

struct IntraPredictor {
    mb_h: usize,
    luma_stride: usize,
    chroma_stride: usize,
    dc: Vec<i32>,
    ac: Vec<i16>,
}

impl IntraPredictor {
    fn new(mb_w: usize, mb_h: usize) -> Self {
        let luma_stride = 2 * mb_w + 1;
        let chroma_stride = mb_w + 1;
        let blocks = luma_stride * (2 * mb_h + 1) + 2 * chroma_stride * (mb_h + 1);
        Self {
            mb_h,
            luma_stride,
            chroma_stride,
            dc: vec![1024; blocks],
            ac: vec![0; blocks * 16],
        }
    }

    fn reset(&mut self) {
        self.dc.fill(1024);
        self.ac.fill(0);
    }

    #[inline]
    fn index(&self, k: usize, mb_x: usize, mb_y: usize) -> usize {
        if k < 4 {
            (2 * mb_y + (k >> 1) + 1) * self.luma_stride + 2 * mb_x + (k & 1) + 1
        } else {
            self.luma_stride * (2 * self.mb_h + 1)
                + (k - 4) * self.chroma_stride * (self.mb_h + 1)
                + (mb_y + 1) * self.chroma_stride
                + mb_x
                + 1
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn predict(
        &mut self,
        block: &mut [i16; 64],
        k: usize,
        mb_x: usize,
        mb_y: usize,
        ac_prediction: bool,
        left: bool,
        scale: i32,
        first_slice_line: bool,
        resync_x: usize,
    ) {
        let i = self.index(k, mb_x, mb_y);
        let left_idx = i - 1;
        let top_idx = i - if k < 4 { self.luma_stride } else { self.chroma_stride };
        let mut a = self.dc[left_idx];
        let mut c = self.dc[top_idx];
        if first_slice_line && k != 3 {
            if k != 2 {
                c = 1024;
            }
            if k != 1 && mb_x == resync_x {
                a = 1024;
            }
        }
        let dc_prediction = if ac_prediction {
            if left {
                if a != 1024 {
                    for n in 1..8 {
                        block[n << 3] = block[n << 3].wrapping_add(self.ac[left_idx * 16 + n]);
                    }
                    a
                } else {
                    1024
                }
            } else if c != 1024 {
                for (n, b) in block[1..8].iter_mut().enumerate() {
                    *b = b.wrapping_add(self.ac[top_idx * 16 + 8 + n + 1]);
                }
                c
            } else {
                1024
            }
        } else if a != 1024 && c != 1024 {
            (a + c) >> 1
        } else if a != 1024 {
            a
        } else {
            c
        };
        let mut value = (block[0] as i32) * scale + dc_prediction;
        value = if value < 0 { 0 } else { value | 1 };
        block[0] = value as i16;
        self.dc[i] = value;
        for n in 1..8 {
            self.ac[i * 16 + n] = block[n << 3];
            self.ac[i * 16 + 8 + n] = block[n];
        }
    }
}

#[derive(Clone, Copy, Default)]
struct Mv {
    x: i32,
    y: i32,
}

impl Mv {
    const ZERO: Mv = Mv { x: 0, y: 0 };
}

/// RealVideo 1.0 and 2.0 software video decoder.
pub struct RealVideo12Decoder {
    width: usize,
    height: usize,
    is_version2: bool,
    sub_version: u32,
    long_vectors: bool,
    dc_differences: bool,
    has_b_pictures: bool,
    size_count: usize,
    sizes: Vec<(usize, usize)>,
    base_size: (usize, usize),
    default_duration_ns: Option<i64>,

    mb_w: usize,
    mb_h: usize,
    mb_count: usize,
    buffer: PaddedBuffer,

    work: Option<PlanarFrame>,
    next: Option<PlanarFrame>,
    past: Option<PlanarFrame>,
    ref_count: usize,
    pending_ns: Option<i64>,
    output: Vec<VideoPicture>,

    pic_type: PictureType,
    started: bool,
    decoded_mbs: usize,
    qscale: i32,
    no_rounding: bool,
    advanced_intra: bool,
    loop_filter: bool,
    mb_x: usize,
    mb_y: usize,
    first_slice_line: bool,
    resync_x: usize,
    last_dc: [i32; 3],
    dc_coded: [bool; 3],

    time: i32,
    last_reference_time: i32,
    reference_distance: i32,
    b_distance: i32,
    anchor: Option<(i32, i64)>,

    mb_quant: Vec<u8>,
    mb_skipped: Vec<bool>,
    forward: Vec<Mv>,
    backward: Vec<Mv>,
    grid_stride: usize,
    next_vectors: Vec<Mv>,
    next_four: Vec<bool>,
    current_four: Vec<bool>,

    intra_predictor: Option<IntraPredictor>,
    block: [i16; 64],
}

impl RealVideo12Decoder {
    pub fn new(track: &Track) -> Option<Self> {
        let header = super::parse_header(track)?;
        Self::from_header(&header, track.default_duration_ns)
    }

    pub fn from_header(header: &RealVideoHeader, default_duration_ns: Option<i64>) -> Option<Self> {
        let config = &header.config;
        if config.len() < 8
            || header.width <= 0
            || header.height <= 0
            || header.width > 4096
            || header.height > 4096
        {
            return None;
        }
        let is_version2 = header.four_cc != "RV10";
        let sub_version = u32::from_be_bytes([config[4], config[5], config[6], config[7]]);
        let long_vectors = (config[3] & 1) != 0;
        let major = (sub_version >> 28) as i32;
        let micro = ((sub_version >> 12) & 0xFF) as i32;
        let (dc_differences, has_b_pictures) = match major {
            1 => (micro != 0, false),
            2 => (false, ((sub_version >> 20) & 0xFF) >= 2),
            _ => return None,
        };
        let size_count = (config[1] & 7) as usize;
        let mut sizes = Vec::new();
        if size_count > 0 {
            for f in 1..=size_count {
                if 7 + 2 * f < config.len() {
                    sizes.push((4 * config[6 + 2 * f] as usize, 4 * config[7 + 2 * f] as usize));
                }
            }
        }
        let w = header.width as usize;
        let h = header.height as usize;
        let mut dec = Self {
            width: 0,
            height: 0,
            is_version2,
            sub_version,
            long_vectors,
            dc_differences,
            has_b_pictures,
            size_count,
            sizes,
            base_size: (w, h),
            default_duration_ns,
            mb_w: 0,
            mb_h: 0,
            mb_count: 0,
            buffer: PaddedBuffer::new(),
            work: None,
            next: None,
            past: None,
            ref_count: 0,
            pending_ns: None,
            output: Vec::new(),
            pic_type: PictureType::I,
            started: false,
            decoded_mbs: 0,
            qscale: 1,
            no_rounding: false,
            advanced_intra: false,
            loop_filter: false,
            mb_x: 0,
            mb_y: 0,
            first_slice_line: true,
            resync_x: 0,
            last_dc: [0; 3],
            dc_coded: [false; 3],
            time: 0,
            last_reference_time: 0,
            reference_distance: 0,
            b_distance: 0,
            anchor: None,
            mb_quant: Vec::new(),
            mb_skipped: Vec::new(),
            forward: Vec::new(),
            backward: Vec::new(),
            grid_stride: 0,
            next_vectors: Vec::new(),
            next_four: Vec::new(),
            current_four: Vec::new(),
            intra_predictor: None,
            block: [0; 64],
        };
        if !dec.configure(w, h) {
            return None;
        }
        Some(dec)
    }

    #[inline]
    fn minor_version(&self) -> u32 {
        (self.sub_version >> 20) & 0xFF
    }

    fn configure(&mut self, w: usize, h: usize) -> bool {
        if w == self.width && h == self.height && self.work.is_some() {
            return true;
        }
        if w == 0 || h == 0 || w > 4096 || h > 4096 {
            return false;
        }
        self.width = w;
        self.height = h;
        self.mb_w = w.div_ceil(16);
        self.mb_h = h.div_ceil(16);
        self.mb_count = self.mb_w * self.mb_h;
        self.work = Some(PlanarFrame::new(self.mb_w * 16, self.mb_h * 16));
        self.next = Some(PlanarFrame::new(self.mb_w * 16, self.mb_h * 16));
        self.past = Some(PlanarFrame::new(self.mb_w * 16, self.mb_h * 16));
        self.ref_count = 0;
        self.pending_ns = None;
        self.mb_quant = vec![0; self.mb_count];
        self.mb_skipped = vec![false; self.mb_count];
        self.current_four = vec![false; self.mb_count];
        self.next_four = vec![false; self.mb_count];
        self.grid_stride = 2 * self.mb_w + 2;
        let grid_size = self.grid_stride * (2 * self.mb_h + 1);
        self.forward = vec![Mv::ZERO; grid_size];
        self.backward = vec![Mv::ZERO; grid_size];
        self.next_vectors = vec![Mv::ZERO; grid_size];
        self.intra_predictor = Some(IntraPredictor::new(self.mb_w, self.mb_h));
        true
    }

    fn emit(&mut self, frame: &PlanarFrame, ns: i64) {
        self.output.push(frame.to_video_picture(
            self.width,
            self.height,
            ns,
            self.default_duration_ns,
        ));
    }

    fn presentation(&mut self, t: i32, packet_ns: i64) -> i64 {
        if !self.is_version2 {
            return packet_ns;
        }
        let ns = self.anchor.map(|(at, ans)| ans + (t - at) as i64 * 250_000);
        if let Some(ns_val) = ns
            && (ns_val - packet_ns).abs() < 1_000_000_000
        {
            return ns_val;
        }
        if self.pic_type != PictureType::B || self.anchor.is_none() {
            self.anchor = Some((t, packet_ns));
        }
        ns.unwrap_or(packet_ns)
    }

    fn start_picture(&mut self) {
        self.started = true;
        self.decoded_mbs = 0;
        self.mb_skipped.fill(false);
        self.current_four.fill(false);
        self.forward.fill(Mv::ZERO);
        self.backward.fill(Mv::ZERO);
        if let Some(pred) = &mut self.intra_predictor {
            pred.reset();
        }
    }

    fn finish_picture(&mut self, packet_ns: i64) {
        self.started = false;
        let Some(mut target) = self.work.take() else {
            return;
        };
        if self.decoded_mbs < self.mb_count
            && self.ref_count > 0
            && self.pic_type != PictureType::B
            && let Some(ref_frame) = self.next.as_ref()
        {
            for mb in 0..self.mb_count {
                if self.mb_quant[mb] == 0 {
                    conceal_mb(mb, self.mb_w, ref_frame, &mut target);
                }
            }
        }
        target.extend_edges(self.mb_w * 16, self.mb_h * 16);
        let ns = self.presentation(self.time, packet_ns);
        if self.pic_type == PictureType::B {
            self.emit(&target, ns);
            self.work = Some(target);
            return;
        }
        if !self.has_b_pictures {
            self.emit(&target, ns);
        } else {
            if let (Some(pending), Some(next_frame)) = (self.pending_ns, self.next.as_ref()) {
                let pic = next_frame.to_video_picture(
                    self.width,
                    self.height,
                    pending,
                    self.default_duration_ns,
                );
                self.output.push(pic);
            }
            self.pending_ns = Some(ns);
        }
        let freed = self.past.take();
        self.past = self.next.take();
        self.next = Some(target);
        self.work = freed;
        self.ref_count = (self.ref_count + 1).min(2);
        std::mem::swap(&mut self.next_vectors, &mut self.forward);
        std::mem::swap(&mut self.next_four, &mut self.current_four);
        if self.pic_type == PictureType::I {
            self.next_vectors.fill(Mv::ZERO);
            self.next_four.fill(false);
        }
    }

    fn decode_slice(&mut self, start: usize, end: usize, end2: usize, ns: i64) -> Option<usize> {
        let buf = std::mem::replace(&mut self.buffer, PaddedBuffer::new());
        let res = self.decode_slice_inner(&buf, start, end, end2, ns);
        self.buffer = buf;
        res
    }

    fn decode_slice_inner(
        &mut self,
        buf: &PaddedBuffer,
        start: usize,
        end: usize,
        end2: usize,
        ns: i64,
    ) -> Option<usize> {
        let mut r = BitReader::new(buf, start, end2);
        let origin = r.position;
        let count = if self.is_version2 {
            self.read_version2_header(&mut r)?
        } else {
            self.read_version1_header(&mut r)?
        };
        if self.mb_x >= self.mb_w || self.mb_y >= self.mb_h || self.work.is_none() {
            return None;
        }
        let position = self.mb_y * self.mb_w + self.mb_x;
        if count == 0 || count > self.mb_count - position {
            return None;
        }
        match self.pic_type {
            PictureType::P if self.ref_count < 1 => return None,
            PictureType::B if self.ref_count < 2 => return None,
            _ => {}
        }
        if !self.started || position == 0 {
            if self.started {
                self.finish_picture(ns);
            }
            self.start_picture();
            self.mb_quant.fill(0);
        }
        if self.is_version2 {
            self.first_slice_line = true;
            self.resync_x = self.mb_x;
        } else if self.mb_y == 0 {
            self.first_slice_line = true;
        }
        self.dc_coded = [false; 3];
        let mut active_end = end * 8;
        let mut left = count;
        while left > 0 {
            let mb = self.mb_y * self.mb_w + self.mb_x;
            let ok = match self.pic_type {
                PictureType::B => self.decode_b_macroblock(&mut r),
                _ => self.decode_macroblock(&mut r),
            };
            if !ok || r.position > r.end_bit {
                break;
            }
            self.mb_quant[mb] = self.qscale.max(1) as u8;
            self.decoded_mbs += 1;
            if self.loop_filter {
                self.deblock(mb);
            }
            left -= 1;
            self.mb_x += 1;
            if self.mb_x == self.mb_w {
                self.mb_x = 0;
                self.mb_y += 1;
            }
            if self.mb_x == self.resync_x {
                self.first_slice_line = false;
            }
            if self.mb_y >= self.mb_h {
                break;
            }
            if r.position <= active_end {
                let remaining = active_end - r.position;
                let mut probe = r.peek(16);
                if remaining < 16 {
                    probe = if remaining == 0 { 0 } else { probe >> (16 - remaining) };
                }
                if probe == 0 {
                    break;
                }
            } else if r.position <= end2 * 8 {
                active_end = end2 * 8;
            } else {
                break;
            }
        }
        Some(r.position - origin)
    }

    fn read_version1_header(&mut self, r: &mut BitReader<'_>) -> Option<usize> {
        r.skip(1);
        self.pic_type = if r.flag() { PictureType::P } else { PictureType::I };
        if r.flag() {
            return None; // PB pictures aren't used by RealVideo
        }
        self.qscale = r.read(5);
        if self.qscale <= 0 {
            return None;
        }
        if self.pic_type == PictureType::I && self.dc_differences {
            self.last_dc = [r.read(8), r.read(8), r.read(8)];
        }
        let position = if self.started { self.mb_y * self.mb_w + self.mb_x } else { 0 };
        let mut count = self.mb_count;
        if r.peek(12) == 0 || (position > 0 && position < self.mb_count) {
            self.mb_x = r.read(6) as usize;
            self.mb_y = r.read(6) as usize;
            count = r.read(12) as usize;
        } else {
            self.mb_x = 0;
            self.mb_y = 0;
        }
        r.skip(3);
        if !self.started || (self.mb_x == 0 && self.mb_y == 0) {
            self.resync_x = 0;
        }
        self.advanced_intra = false;
        self.loop_filter = false;
        self.no_rounding = false;
        (!r.overrun()).then_some(count)
    }

    fn read_version2_header(&mut self, r: &mut BitReader<'_>) -> Option<usize> {
        self.pic_type = match r.read(2) {
            0 | 1 => PictureType::I,
            2 => PictureType::P,
            _ => PictureType::B,
        };
        if self.pic_type == PictureType::B && !self.has_b_pictures {
            return None;
        }
        if r.flag() {
            return None;
        }
        self.qscale = r.read(5);
        if self.qscale <= 0 {
            return None;
        }
        if self.minor_version() >= 2 {
            r.skip(1);
        }
        let mut t = if self.minor_version() <= 1 {
            r.read(8) << 7
        } else {
            r.read(13) << 2
        };
        if self.size_count > 0 {
            let bits = (usize::BITS - self.size_count.leading_zeros()) as usize;
            let f = r.read(bits) as usize;
            let size = if f > 0 {
                *self.sizes.get(f - 1)?
            } else {
                self.base_size
            };
            if (size.0 != self.width || size.1 != self.height) && !self.configure(size.0, size.1) {
                return None;
            }
        }
        let mut index = 0usize;
        while index < RV12_ADDRESS_LIMIT.len() && self.mb_count - 1 > RV12_ADDRESS_LIMIT[index] as usize {
            index += 1;
        }
        let addr_bits = RV12_ADDRESS_BITS[index.min(RV12_ADDRESS_BITS.len() - 1)] as usize;
        let position = r.read(addr_bits) as usize;
        if position >= self.mb_count {
            return None;
        }
        self.mb_x = position % self.mb_w;
        self.mb_y = position / self.mb_w;
        t |= self.time & !0x7FFF;
        if t - self.time > 0x4000 {
            t -= 0x8000;
        }
        if t - self.time < -0x4000 {
            t += 0x8000;
        }
        if t != self.time {
            if self.pic_type != PictureType::B {
                self.time = t;
                self.reference_distance = self.time - self.last_reference_time;
                self.last_reference_time = self.time;
            } else {
                self.time = t;
                self.b_distance = self.reference_distance - (self.last_reference_time - self.time);
            }
        }
        if self.pic_type == PictureType::B
            && (self.reference_distance <= self.b_distance
                || self.b_distance <= 0
                || self.reference_distance <= 0)
        {
            return None;
        }
        self.no_rounding = r.flag();
        if self.minor_version() <= 1 && self.pic_type == PictureType::B {
            r.skip(5);
        }
        self.advanced_intra = self.pic_type == PictureType::I;
        self.loop_filter = true;
        (!r.overrun()).then_some(self.mb_count - position)
    }

    #[inline]
    fn grid_index(&self, mb_x: usize, mb_y: usize, k: usize) -> usize {
        (2 * mb_y + (k >> 1) + 1) * self.grid_stride + 2 * mb_x + (k & 1) + 1
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    fn predict_mv(&self, grid: &mut [Mv], k: usize) -> Mv {
        let i = self.grid_index(self.mb_x, self.mb_y, k);
        let a = grid[i - 1];
        let c_offset: isize = [2, 1, 1, -1][k];
        if self.first_slice_line && k < 3 {
            match k {
                0 => return if self.mb_x == self.resync_x { Mv::ZERO } else { a },
                1 => return a,
                _ => {
                    if self.mb_x == self.resync_x {
                        grid[i - 1] = Mv::ZERO;
                    }
                    let left = grid[i - 1];
                    let b = grid[i - self.grid_stride];
                    let c = grid[(i as isize - self.grid_stride as isize + c_offset) as usize];
                    return Mv {
                        x: Self::median(left.x, b.x, c.x),
                        y: Self::median(left.y, b.y, c.y),
                    };
                }
            }
        }
        let b = grid[i - self.grid_stride];
        let c = grid[(i as isize - self.grid_stride as isize + c_offset) as usize];
        Mv {
            x: Self::median(a.x, b.x, c.x),
            y: Self::median(a.y, b.y, c.y),
        }
    }

    fn read_component(&self, r: &mut BitReader<'_>, prediction: i32) -> Option<i32> {
        let code = r.vlc(&vlcs().motion_code)?;
        let mut v = prediction + code;
        if !self.long_vectors {
            v = ((v + 32) & 63) - 32;
        } else {
            if prediction < -31 && v < -63 {
                v += 64;
            }
            if prediction > 32 && v > 63 {
                v -= 64;
            }
        }
        Some(v)
    }

    fn read_vector(&self, r: &mut BitReader<'_>, prediction: Mv) -> Option<Mv> {
        let x = self.read_component(r, prediction.x)?;
        let y = self.read_component(r, prediction.y)?;
        Some(Mv { x, y })
    }

    fn change_quant(&mut self, r: &mut BitReader<'_>) {
        if self.is_version2 {
            if r.flag() {
                let table = if r.flag() { RV12_MODIFIED_QUANT_UP } else { RV12_MODIFIED_QUANT_DOWN };
                self.qscale = table[self.qscale as usize] as i32;
            } else {
                self.qscale = r.read(5);
            }
        } else {
            self.qscale += [-1, -2, 1, 2][r.read(2) as usize];
        }
        self.qscale = self.qscale.clamp(1, 31);
    }

    #[inline]
    fn chroma_quant(&self) -> i32 {
        if self.is_version2 {
            RV12_CHROMA_QUANT[self.qscale as usize] as i32
        } else {
            self.qscale
        }
    }

    fn set_vectors(&self, grid: &mut [Mv], v: Mv) {
        for k in 0..4 {
            grid[self.grid_index(self.mb_x, self.mb_y, k)] = v;
        }
    }

    fn decode_macroblock(&mut self, r: &mut BitReader<'_>) -> bool {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        let tables = vlcs();
        let (intra, quant, four, mut cbp);
        if self.pic_type == PictureType::P {
            let mut code = 20;
            while code == 20 {
                if r.flag() {
                    self.mb_skipped[mb] = true;
                    for k in 0..4 {
                        let idx = self.grid_index(self.mb_x, self.mb_y, k);
                        self.forward[idx] = Mv::ZERO;
                    }
                    self.predict_16_next(Mv::ZERO, false);
                    return !r.overrun();
                }
                let Some(c) = r.vlc(&tables.inter_types) else { return false };
                code = c;
            }
            intra = (code & 4) != 0;
            quant = (code & 8) != 0;
            four = (code & 16) != 0;
            cbp = code & 3;
        } else {
            let mut code = 8;
            while code == 8 {
                let Some(c) = r.vlc(&tables.mcbpc_intra) else { return false };
                code = c;
            }
            intra = true;
            quant = (code & 4) != 0;
            four = false;
            cbp = code & 3;
        }
        if intra {
            for k in 0..4 {
                let idx = self.grid_index(self.mb_x, self.mb_y, k);
                self.forward[idx] = Mv::ZERO;
            }
            return self.intra_macroblock(r, cbp, quant);
        }
        let Some(cbpy) = r.vlc(&tables.cbpy) else { return false };
        cbp |= (cbpy ^ 15) << 2;
        if quant {
            self.change_quant(r);
        }
        if four {
            self.current_four[mb] = true;
            let mut vecs = [Mv::ZERO; 4];
            for (k, slot) in vecs.iter_mut().enumerate() {
                let mut fwd = std::mem::take(&mut self.forward);
                let pred = self.predict_mv(&mut fwd, k);
                self.forward = fwd;
                let Some(v) = self.read_vector(r, pred) else { return false };
                let idx = self.grid_index(self.mb_x, self.mb_y, k);
                self.forward[idx] = v;
                *slot = v;
            }
            self.predict_8x8_next(vecs, false);
        } else {
            let mut fwd = std::mem::take(&mut self.forward);
            let pred = self.predict_mv(&mut fwd, 0);
            let Some(v) = self.read_vector(r, pred) else {
                self.forward = fwd;
                return false;
            };
            self.set_vectors(&mut fwd, v);
            self.forward = fwd;
            self.predict_16_next(v, false);
        }
        self.residual(r, cbp)
    }

    fn intra_macroblock(&mut self, r: &mut BitReader<'_>, cbpc: i32, quant: bool) -> bool {
        let mut ac_prediction = false;
        let mut left_prediction = false;
        if self.advanced_intra {
            ac_prediction = r.flag();
            if ac_prediction {
                left_prediction = r.flag();
            }
        }
        let tables = vlcs();
        let Some(cbpy) = r.vlc(&tables.cbpy) else { return false };
        let cbp = cbpc | (cbpy << 2);
        if quant {
            self.change_quant(r);
        }
        for k in 0..6 {
            let coded = (cbp & (32 >> k)) != 0;
            self.block.fill(0);
            let chroma = k >= 4;
            let q = if chroma { self.chroma_quant() } else { self.qscale };
            if self.advanced_intra {
                let scan = if ac_prediction {
                    if left_prediction { &ALTERNATE_VERTICAL } else { &ALTERNATE_HORIZONTAL }
                } else {
                    &ZIGZAG
                };
                if coded && !self.read_coefficients(r, 0, &tables.intra, true, scan) {
                    return false;
                }
                if let Some(pred) = &mut self.intra_predictor {
                    pred.predict(
                        &mut self.block,
                        k,
                        self.mb_x,
                        self.mb_y,
                        ac_prediction,
                        left_prediction,
                        2 * q,
                        self.first_slice_line,
                        self.resync_x,
                    );
                }
                for i in 1..64 {
                    if self.block[i] != 0 {
                        self.block[i] = ((self.block[i] as i32) * 2 * q).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                    }
                }
            } else {
                let dc = if !self.is_version2 && self.dc_differences && self.pic_type == PictureType::I {
                    let component = if chroma { k - 3 } else { 0 };
                    let mut dc_val = self.last_dc[component];
                    if self.dc_coded[component] {
                        let table = if chroma { &tables.dc_chroma } else { &tables.dc_luma };
                        let Some(diff) = r.vlc(table) else { return false };
                        dc_val = (dc_val + diff) & 0xFF;
                        self.last_dc[component] = dc_val;
                    } else {
                        self.dc_coded[component] = true;
                    }
                    dc_val
                } else {
                    let d = r.read(8);
                    if d == 255 { 128 } else { d }
                };
                if coded && !self.read_coefficients(r, 1, &tables.inter_coeff, false, &ZIGZAG) {
                    return false;
                }
                self.block[0] = (dc * 8) as i16;
                self.dequantise(1, q);
            }
            self.put(k, false);
        }
        !r.overrun()
    }

    fn read_coefficients(
        &mut self,
        r: &mut BitReader<'_>,
        start: usize,
        table: &VlcTable,
        advanced: bool,
        scan: &[u8; 64],
    ) -> bool {
        let mut i = start;
        loop {
            let Some(code) = r.vlc(table) else { return false };
            let (last, run, mut level);
            let escape = if advanced { code == 102 } else { code == COEFF_ESCAPE };
            if escape {
                last = r.flag();
                run = r.read(6) as usize;
                level = (r.read(8) as i8) as i32;
                if level == -128 {
                    if self.is_version2 {
                        let low = r.read(5);
                        let high = ((r.read(6)) << 26) >> 26;
                        level = low | (high << 5);
                    } else {
                        level = (r.read(12) << 20) >> 20;
                    }
                }
            } else if advanced {
                let idx = code as usize;
                last = idx >= RV12_INTRA_LAST_START;
                run = RV12_INTRA_RUN[idx] as usize;
                level = RV12_INTRA_LEVEL[idx] as i32;
                if r.flag() {
                    level = -level;
                }
            } else {
                last = (code >> 16) != 0;
                run = ((code >> 8) & 0xFF) as usize;
                level = code & 0xFF;
                if r.flag() {
                    level = -level;
                }
            }
            i += run;
            if i >= 64 || r.overrun() {
                return false;
            }
            self.block[scan[i] as usize] = level.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            i += 1;
            if last {
                return true;
            }
        }
    }

    fn dequantise(&mut self, from: usize, q: i32) {
        let mul = 2 * q;
        let add = (q - 1) | 1;
        for i in from..64 {
            let level = self.block[i] as i32;
            if level > 0 {
                self.block[i] = (level * mul + add).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            } else if level < 0 {
                self.block[i] = (level * mul - add).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            }
        }
    }

    fn residual(&mut self, r: &mut BitReader<'_>, cbp: i32) -> bool {
        let tables = vlcs();
        for k in 0..6 {
            if (cbp & (32 >> k)) != 0 {
                self.block.fill(0);
                if !self.read_coefficients(r, 0, &tables.inter_coeff, false, &ZIGZAG) {
                    return false;
                }
                let q = if k >= 4 { self.chroma_quant() } else { self.qscale };
                self.dequantise(0, q);
                self.put(k, true);
            }
        }
        !r.overrun()
    }

    fn put(&mut self, k: usize, add: bool) {
        let Some(frame) = self.work.as_mut() else { return };
        let (dst, stride) = match k {
            4 => (frame.cb.mut_ptr(self.mb_x as isize * 8, self.mb_y as isize * 8), frame.cb.stride),
            5 => (frame.cr.mut_ptr(self.mb_x as isize * 8, self.mb_y as isize * 8), frame.cr.stride),
            _ => (
                frame.y.mut_ptr(
                    (self.mb_x * 16 + (k & 1) * 8) as isize,
                    (self.mb_y * 16 + (k >> 1) * 8) as isize,
                ),
                frame.y.stride,
            ),
        };
        unsafe {
            dovo_idct8_store(self.block.as_mut_ptr(), dst, stride as isize, if add { 1 } else { 0 });
        }
    }

    fn decode_b_macroblock(&mut self, r: &mut BitReader<'_>) -> bool {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        for k in 0..4 {
            let idx = self.grid_index(self.mb_x, self.mb_y, k);
            self.forward[idx] = Mv::ZERO;
            self.backward[idx] = Mv::ZERO;
        }
        let tables = vlcs();
        let mut kind = None;
        while kind.is_none() {
            let Some(code) = r.vlc(&tables.b_type) else { return false };
            kind = B_KINDS.get(code as usize).copied().flatten();
        }
        let kind = kind.unwrap();
        let mut cbp = 0;
        if kind.coded {
            let Some(cbpc) = r.vlc(&tables.b_chroma) else { return false };
            if kind.intra {
                return self.intra_macroblock(r, cbpc, kind.quant);
            }
            let Some(cbpy) = r.vlc(&tables.cbpy) else { return false };
            cbp = cbpc | ((cbpy ^ 15) << 2);
        }
        if kind.quant {
            self.change_quant(r);
        }
        if kind.direct {
            let pp = self.reference_distance;
            let pb = self.b_distance;
            let mut fwd = [Mv::ZERO; 4];
            let mut bwd = [Mv::ZERO; 4];
            for k in 0..4 {
                let src_idx = self.grid_index(self.mb_x, self.mb_y, if self.next_four[mb] { k } else { 0 });
                let s = self.next_vectors[src_idx];
                fwd[k] = Mv { x: s.x.wrapping_mul(pb) / pp, y: s.y.wrapping_mul(pb) / pp };
                bwd[k] = Mv { x: s.x.wrapping_mul(pb - pp) / pp, y: s.y.wrapping_mul(pb - pp) / pp };
            }
            self.predict_8x8_past(fwd, false);
            self.predict_8x8_next(bwd, true);
        } else {
            let mut fwd_mv = None;
            let mut bwd_mv = None;
            if kind.forward {
                let mut fwd = std::mem::take(&mut self.forward);
                let pred = self.predict_mv(&mut fwd, 0);
                let Some(v) = self.read_vector(r, pred) else {
                    self.forward = fwd;
                    return false;
                };
                self.set_vectors(&mut fwd, v);
                self.forward = fwd;
                fwd_mv = Some(v);
            }
            if kind.backward {
                let mut bwd = std::mem::take(&mut self.backward);
                let pred = self.predict_mv(&mut bwd, 0);
                let Some(v) = self.read_vector(r, pred) else {
                    self.backward = bwd;
                    return false;
                };
                self.set_vectors(&mut bwd, v);
                self.backward = bwd;
                bwd_mv = Some(v);
            }
            if let Some(v) = fwd_mv {
                self.predict_16_past(v, false);
            }
            if let Some(v) = bwd_mv {
                self.predict_16_next(v, fwd_mv.is_some());
            }
        }
        self.residual(r, cbp)
    }

    #[inline]
    fn rounding(&self) -> i32 {
        if self.no_rounding { 1 } else { 0 }
    }

    #[inline]
    fn source(plane: &Plane, x: isize, y: isize, size: isize) -> *const u8 {
        let margin = plane.border as isize - 2;
        let cx = x.clamp(-margin, plane.width as isize + margin - size - 1);
        let cy = y.clamp(-margin, plane.height as isize + margin - size - 1);
        plane.ptr(cx, cy)
    }

    fn predict_16_next(&mut self, v: Mv, average: bool) {
        let rounding = self.rounding();
        let (Some(ref_f), Some(dst_f)) = (self.next.as_ref(), self.work.as_mut()) else { return };
        predict_16_impl(ref_f, dst_f, self.mb_x, self.mb_y, v, rounding, average);
    }

    fn predict_16_past(&mut self, v: Mv, average: bool) {
        let rounding = self.rounding();
        let (Some(ref_f), Some(dst_f)) = (self.past.as_ref(), self.work.as_mut()) else { return };
        predict_16_impl(ref_f, dst_f, self.mb_x, self.mb_y, v, rounding, average);
    }

    fn predict_8x8_next(&mut self, vectors: [Mv; 4], average: bool) {
        let rounding = self.rounding();
        let (Some(ref_f), Some(dst_f)) = (self.next.as_ref(), self.work.as_mut()) else { return };
        predict_8x8_impl(ref_f, dst_f, self.mb_x, self.mb_y, self.width, self.height, vectors, rounding, average);
    }

    fn predict_8x8_past(&mut self, vectors: [Mv; 4], average: bool) {
        let rounding = self.rounding();
        let (Some(ref_f), Some(dst_f)) = (self.past.as_ref(), self.work.as_mut()) else { return };
        predict_8x8_impl(ref_f, dst_f, self.mb_x, self.mb_y, self.width, self.height, vectors, rounding, average);
    }

    fn deblock(&mut self, mb: usize) {
        let Some(frame) = self.work.as_mut() else { return };
        let qc = if self.mb_skipped[mb] { 0 } else { self.qscale };
        let mb_x = self.mb_x;
        let mb_y = self.mb_y;
        let mb_w = self.mb_w;
        let mb_h = self.mb_h;
        let ys = frame.y.stride as isize;
        let cs = frame.cb.stride as isize;
        let y = frame.y.mut_ptr(mb_x as isize * 16, mb_y as isize * 16);
        let cb = frame.cb.mut_ptr(mb_x as isize * 8, mb_y as isize * 8);
        let cr = frame.cr.mut_ptr(mb_x as isize * 8, mb_y as isize * 8);

        let chroma = |q: i32| -> i32 { RV12_CHROMA_QUANT[q as usize] as i32 };
        let quant = |idx: usize| -> i32 { self.mb_quant[idx] as i32 };
        let skipped = |idx: usize| -> bool { self.mb_skipped[idx] };

        if qc > 0 {
            filter_horizontal_edge(unsafe { y.offset(8 * ys) }, ys, qc);
            filter_horizontal_edge(unsafe { y.offset(8 * ys + 8) }, ys, qc);
        }
        if mb_y > 0 {
            let qt = if skipped(mb - mb_w) { 0 } else { quant(mb - mb_w) };
            let qtc = if qc > 0 { qc } else { qt };
            if qtc > 0 {
                filter_horizontal_edge(y, ys, qtc);
                filter_horizontal_edge(unsafe { y.offset(8) }, ys, qtc);
                filter_horizontal_edge(cb, cs, chroma(qtc));
                filter_horizontal_edge(cr, cs, chroma(qtc));
            }
            if qt > 0 {
                filter_vertical_edge(unsafe { y.offset(-8 * ys + 8) }, ys, qt);
            }
            if mb_x > 0 {
                let qd = if qt > 0 || skipped(mb - 1 - mb_w) { qt } else { quant(mb - 1 - mb_w) };
                if qd > 0 {
                    filter_vertical_edge(unsafe { y.offset(-8 * ys) }, ys, qd);
                    filter_vertical_edge(unsafe { cb.offset(-8 * cs) }, cs, chroma(qd));
                    filter_vertical_edge(unsafe { cr.offset(-8 * cs) }, cs, chroma(qd));
                }
            }
        }
        if qc > 0 {
            filter_vertical_edge(unsafe { y.offset(8) }, ys, qc);
            if mb_y + 1 == mb_h {
                filter_vertical_edge(unsafe { y.offset(8 * ys + 8) }, ys, qc);
            }
        }
        if mb_x > 0 {
            let ql = if qc > 0 || skipped(mb - 1) { qc } else { quant(mb - 1) };
            if ql > 0 {
                filter_vertical_edge(y, ys, ql);
                if mb_y + 1 == mb_h {
                    filter_vertical_edge(unsafe { y.offset(8 * ys) }, ys, ql);
                    filter_vertical_edge(cb, cs, chroma(ql));
                    filter_vertical_edge(cr, cs, chroma(ql));
                }
            }
        }
    }
}

fn conceal_mb(mb: usize, mb_w: usize, ref_frame: &PlanarFrame, dst: &mut PlanarFrame) {
    let x = (mb % mb_w) as isize;
    let y = (mb / mb_w) as isize;
    for row in 0..16isize {
        let s = ref_frame.y.index(x * 16, y * 16 + row);
        let d = dst.y.index(x * 16, y * 16 + row);
        dst.y.storage[d..d + 16].copy_from_slice(&ref_frame.y.storage[s..s + 16]);
    }
    for row in 0..8isize {
        let s_cb = ref_frame.cb.index(x * 8, y * 8 + row);
        let d_cb = dst.cb.index(x * 8, y * 8 + row);
        dst.cb.storage[d_cb..d_cb + 8].copy_from_slice(&ref_frame.cb.storage[s_cb..s_cb + 8]);

        let s_cr = ref_frame.cr.index(x * 8, y * 8 + row);
        let d_cr = dst.cr.index(x * 8, y * 8 + row);
        dst.cr.storage[d_cr..d_cr + 8].copy_from_slice(&ref_frame.cr.storage[s_cr..s_cr + 8]);
    }
}

fn predict_16_impl(
    ref_frame: &PlanarFrame,
    dst_frame: &mut PlanarFrame,
    mb_x: usize,
    mb_y: usize,
    v: Mv,
    rounding: i32,
    average: bool,
) {
    let mx = v.x as isize;
    let my = v.y as isize;
    let x = mb_x as isize * 16 + (mx >> 1);
    let y = mb_y as isize * 16 + (my >> 1);
    let avg = if average { 1 } else { 0 };
    unsafe {
        dovo_m4v_halfpel(
            RealVideo12Decoder::source(&ref_frame.y, x, y, 16),
            ref_frame.y.stride as isize,
            dst_frame.y.mut_ptr(mb_x as isize * 16, mb_y as isize * 16),
            dst_frame.y.stride as isize,
            16,
            16,
            (mx & 1) as i32,
            (my & 1) as i32,
            rounding,
            avg,
        );
    }
    let cx = x >> 1;
    let cy = y >> 1;
    let dx = ((mx & 1) | ((mx & 2) >> 1)) as i32;
    let dy = ((my & 1) | ((my & 2) >> 1)) as i32;
    for (src, dst) in [(&ref_frame.cb, &mut dst_frame.cb), (&ref_frame.cr, &mut dst_frame.cr)] {
        unsafe {
            dovo_m4v_halfpel(
                RealVideo12Decoder::source(src, cx, cy, 8),
                src.stride as isize,
                dst.mut_ptr(mb_x as isize * 8, mb_y as isize * 8),
                dst.stride as isize,
                8,
                8,
                dx,
                dy,
                rounding,
                avg,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn predict_8x8_impl(
    ref_frame: &PlanarFrame,
    dst_frame: &mut PlanarFrame,
    mb_x: usize,
    mb_y: usize,
    width: usize,
    height: usize,
    vectors: [Mv; 4],
    rounding: i32,
    average: bool,
) {
    let avg = if average { 1 } else { 0 };
    let mut sx = 0i32;
    let mut sy = 0i32;
    for (k, mv) in vectors.iter().enumerate() {
        let mx = mv.x;
        let my = mv.y;
        sx += mx;
        sy += my;
        let x = mb_x as isize * 16 + ((k & 1) * 8) as isize + (mx >> 1) as isize;
        let y = mb_y as isize * 16 + ((k >> 1) * 8) as isize + (my >> 1) as isize;
        unsafe {
            dovo_m4v_halfpel(
                RealVideo12Decoder::source(&ref_frame.y, x, y, 8),
                ref_frame.y.stride as isize,
                dst_frame.y.mut_ptr(
                    (mb_x * 16 + (k & 1) * 8) as isize,
                    (mb_y * 16 + (k >> 1) * 8) as isize,
                ),
                dst_frame.y.stride as isize,
                8,
                8,
                mx & 1,
                my & 1,
                rounding,
                avg,
            );
        }
    }
    let round_chroma = |sum: i32| -> i32 { CHROMA_ROUNDING[(sum & 15) as usize] + (sum >> 3) };
    let cmx = round_chroma(sx);
    let cmy = round_chroma(sy);
    let mut dx = cmx & 1;
    let mut dy = cmy & 1;
    let mut cx = mb_x as isize * 8 + (cmx >> 1) as isize;
    let mut cy = mb_y as isize * 8 + (cmy >> 1) as isize;
    let half_w = (width >> 1) as isize;
    let half_h = (height >> 1) as isize;
    cx = cx.clamp(-8, half_w);
    if cx == half_w {
        dx = 0;
    }
    cy = cy.clamp(-8, half_h);
    if cy == half_h {
        dy = 0;
    }
    for (src, dst) in [(&ref_frame.cb, &mut dst_frame.cb), (&ref_frame.cr, &mut dst_frame.cr)] {
        unsafe {
            dovo_m4v_halfpel(
                RealVideo12Decoder::source(src, cx, cy, 8),
                src.stride as isize,
                dst.mut_ptr(mb_x as isize * 8, mb_y as isize * 8),
                dst.stride as isize,
                8,
                8,
                dx,
                dy,
                rounding,
                avg,
            );
        }
    }
}

#[inline]
fn filter_edge(p: *mut u8, step: isize, along: isize, qp: i32) {
    let strength = RV12_FILTER_STRENGTH[qp.clamp(0, 31) as usize] as i32;
    for n in 0..8isize {
        unsafe {
            let s = p.offset(n * along);
            let a = *s.offset(-2 * step) as i32;
            let b = *s.offset(-step) as i32;
            let c = *s as i32;
            let d = *s.offset(step) as i32;
            let delta = (a - d + 4 * (c - b)) / 8;
            let d1 = if delta < -2 * strength {
                0
            } else if delta < -strength {
                -2 * strength - delta
            } else if delta < strength {
                delta
            } else if delta < 2 * strength {
                2 * strength - delta
            } else {
                0
            };
            *s.offset(-step) = (b + d1).clamp(0, 255) as u8;
            *s = (c - d1).clamp(0, 255) as u8;
            let half = d1.abs() >> 1;
            let d2 = ((a - d) / 4).clamp(-half, half);
            *s.offset(-2 * step) = (a - d2) as u8;
            *s.offset(step) = (d + d2) as u8;
        }
    }
}

#[inline]
fn filter_horizontal_edge(p: *mut u8, stride: isize, qp: i32) {
    filter_edge(p, stride, 1, qp);
}

#[inline]
fn filter_vertical_edge(p: *mut u8, stride: isize, qp: i32) {
    filter_edge(p, 1, stride, qp);
}

impl VideoDecoder for RealVideo12Decoder {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn decode(&mut self, packet: &[u8], pts_ns: i64, _dts_ns: Option<i64>, _keyframe: bool) -> Vec<VideoPicture> {
        self.output.clear();
        if packet.len() <= 9 {
            return Vec::new();
        }
        let slices = packet[0] as usize + 1;
        let data_start = 1 + 8 * slices;
        if data_start >= packet.len() {
            return Vec::new();
        }
        let size = packet.len() - data_start;
        let offset = |k: usize| -> usize {
            let at = 1 + 8 * k + 4;
            u32::from_le_bytes([packet[at], packet[at + 1], packet[at + 2], packet[at + 3]]) as usize
        };
        self.buffer.load(&packet[data_start..]);
        self.started = false;
        self.decoded_mbs = 0;
        let mut k = 0usize;
        while k < slices {
            let start = offset(k);
            if start >= size {
                break;
            }
            let end = if k + 1 < slices {
                size.min(start.max(offset(k + 1)))
            } else {
                size
            };
            let end2 = if k + 2 < slices {
                size.min(end.max(offset(k + 2)))
            } else {
                size
            };
            if end <= start {
                k += 1;
                continue;
            }
            if let Some(used) = self.decode_slice(start, end, end2, pts_ns)
                && used > (end - start) * 8
            {
                k += 1;
            }
            k += 1;
        }
        if self.started {
            self.finish_picture(pts_ns);
        }
        std::mem::take(&mut self.output)
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        self.output.clear();
        if let (Some(ns), Some(next_frame)) = (self.pending_ns.take(), self.next.as_ref()) {
            let pic = next_frame.to_video_picture(
                self.width,
                self.height,
                ns,
                self.default_duration_ns,
            );
            self.output.push(pic);
        }
        std::mem::take(&mut self.output)
    }

    fn reset(&mut self) {
        self.ref_count = 0;
        self.pending_ns = None;
        self.anchor = None;
        self.started = false;
    }
}
