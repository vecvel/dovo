//! Dolby TrueHD (and DVD-Audio MLP) lossless audio decoder.
//!
//! Decodes each substream up to the fullest bed presentation it outputs (up to 7.1, 8 channels;
//! Atmos object substreams beyond the 7.1 bed are skipped) and outputs interleaved `f32` PCM.

use dovo_base::bits::MsbBits;
use dovo_base::samples::speakers::speaker::*;
use super::AudioDecoder;
use crate::codec::truehd::{MLP_SYNC, TRUEHD_SYNC};
use crate::kernels::{dovo_truehd_filter_channels, DovoTrueHdChannel};

const MAX_CHANNELS: usize = 16;
const MAX_BLOCK_SIZE: usize = 160 * 16;

/// Type-1 matrix noise lookup table (256 entries).
const NOISE_TABLE: [i8; 256] = [
    30, 51, 22, 54, 3, 7, -4, 38, 14, 55, 46, 81, 22, 58, -3, 2,
    52, 31, -7, 51, 15, 44, 74, 30, 85, -17, 10, 33, 18, 80, 28, 62,
    10, 32, 23, 69, 72, 26, 35, 17, 73, 60, 8, 56, 2, 6, -2, -5,
    51, 4, 11, 50, 66, 76, 21, 44, 33, 47, 1, 26, 64, 48, 57, 40,
    38, 16, -10, -28, 92, 22, -18, 29, -10, 5, -13, 49, 19, 24, 70, 34,
    61, 48, 30, 14, -6, 25, 58, 33, 42, 60, 67, 17, 54, 17, 22, 30,
    67, 44, -9, 50, -11, 43, 40, 32, 59, 82, 13, 49, -14, 55, 60, 36,
    48, 49, 31, 47, 15, 12, 4, 65, 1, 23, 29, 39, 45, -2, 84, 69,
    0, 72, 37, 57, 27, 41, -15, -16, 35, 31, 14, 61, 24, 0, 27, 24,
    16, 41, 55, 34, 53, 9, 56, 12, 25, 29, 53, 5, 20, -20, -8, 20,
    13, 28, -3, 78, 38, 16, 11, 62, 46, 29, 21, 24, 46, 65, 43, -23,
    89, 18, 74, 21, 38, -12, 19, 12, -19, 8, 15, 33, 4, 57, 9, -8,
    36, 35, 26, 28, 7, 83, 63, 79, 75, 11, 3, 87, 37, 47, 34, 40,
    39, 19, 20, 42, 27, 34, 39, 77, 13, 42, 59, 64, 45, -1, 32, 37,
    45, -5, 53, -6, 7, 36, 50, 23, 6, 32, 9, -21, 18, 71, 27, 52,
    -25, 31, 35, 42, -1, 68, 63, 52, 26, 43, 66, 37, 41, 25, 40, 70,
];

const MLP_ASSIGNMENTS: &[&[u32]] = &[
    &[CENTER],
    &[LEFT, RIGHT],
    &[LEFT, RIGHT, CENTER_SURROUND],
    &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, LFE],
    &[LEFT, RIGHT, LFE, CENTER_SURROUND],
    &[LEFT, RIGHT, LFE, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, CENTER],
    &[LEFT, RIGHT, CENTER, CENTER_SURROUND],
    &[LEFT, RIGHT, CENTER, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, CENTER, LFE],
    &[LEFT, RIGHT, CENTER, LFE, CENTER_SURROUND],
    &[LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, CENTER, CENTER_SURROUND],
    &[LEFT, RIGHT, CENTER, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, CENTER, LFE],
    &[LEFT, RIGHT, CENTER, LFE, CENTER_SURROUND],
    &[LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND],
    &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, LFE],
    &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, CENTER],
    &[LEFT, RIGHT, LEFT_SURROUND, RIGHT_SURROUND, CENTER, LFE],
];

const ARRANGEMENT_GROUPS: &[&[u32]] = &[
    &[LEFT, RIGHT],
    &[CENTER],
    &[LFE],
    &[LEFT_SURROUND, RIGHT_SURROUND],
    &[VERTICAL_HEIGHT_LEFT, VERTICAL_HEIGHT_RIGHT],
    &[LEFT_CENTER, RIGHT_CENTER],
    &[REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT],
    &[CENTER_SURROUND],
    &[TOP_CENTER_SURROUND],
    &[LEFT_SURROUND_DIRECT, RIGHT_SURROUND_DIRECT],
    &[LEFT_WIDE, RIGHT_WIDE],
    &[VERTICAL_HEIGHT_CENTER],
    &[LFE2],
];

/// MSB-first CRC-8 table for `poly`.
const fn crc8_table(poly: u8) -> [u8; 256] {
    let mut table = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = i as u8;
        let mut k = 0;
        while k < 8 {
            c = if c & 0x80 != 0 { (c << 1) ^ poly } else { c << 1 };
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
}

/// MSB-first CRC-16 table for `poly`.
const fn crc16_table(poly: u16) -> [u16; 256] {
    let mut table = [0u16; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = (i as u16) << 8;
        let mut k = 0;
        while k < 8 {
            c = if c & 0x8000 != 0 { (c << 1) ^ poly } else { c << 1 };
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
}

/// The stream's integrity codes: the substream check byte (polynomial 0x63), the restart header
/// check (0x1D) and the major sync check (0x2D).
const CRC_63: [u8; 256] = crc8_table(0x63);
const CRC_1D: [u8; 256] = crc8_table(0x1D);
const CRC_2D: [u16; 256] = crc16_table(0x2D);

fn crc8(table: &[u8; 256], init: u8, bytes: &[u8]) -> u8 {
    bytes.iter().fold(init, |c, &b| table[(c ^ b) as usize])
}

fn xor_bytes(bytes: &[u8]) -> u8 {
    bytes.iter().fold(0, |p, &b| p ^ b)
}

/// Whether the major sync's check word (its last two bytes) matches the CRC-16 of the bytes
/// before the last four, folded with the two in between.
fn major_sync_intact(sync: &[u8]) -> bool {
    let n = sync.len();
    let crc = sync[..n - 4].iter().fold(0u16, |c, &b| (c << 8) ^ CRC_2D[((c >> 8) as u8 ^ b) as usize]);
    crc ^ u16::from_be_bytes([sync[n - 4], sync[n - 3]]) == u16::from_be_bytes([sync[n - 2], sync[n - 1]])
}

/// Whether a substream segment that ends with its parity and check bytes is intact.
fn substream_intact(segment: &[u8]) -> bool {
    let Some(data_len) = segment.len().checked_sub(2) else { return false };
    if data_len == 0 {
        return false;
    }
    let data = &segment[..data_len];
    let check = crc8(&CRC_63, 0x3C, &data[..data_len - 1]) ^ data[data_len - 1];
    (segment[data_len] ^ xor_bytes(data)) == 0xA9 && segment[data_len + 1] == check
}

/// The restart header check over its `bits` bits, which start two bits into `payload`.
fn restart_check(payload: &[u8], bits: usize) -> Option<u8> {
    let whole = (bits + 2) / 8;
    if whole == 0 || whole >= payload.len() {
        return None;
    }
    let mut crc = crc8(&CRC_1D, CRC_1D[(payload[0] & 0x3F) as usize], &payload[1..whole - 1]) as u16;
    crc ^= payload[whole - 1] as u16;
    for i in 0..((bits + 2) & 7) {
        crc <<= 1;
        if crc & 0x100 != 0 {
            crc ^= 0x11D;
        }
        crc ^= ((payload[whole] >> (7 - i)) & 1) as u16;
    }
    Some(crc as u8)
}

fn fold_xor(v: u32) -> u8 {
    let v = v ^ (v >> 16);
    (v ^ (v >> 8)) as u8
}

fn arrangement_speakers(arrangement: usize, bits: usize) -> Vec<u32> {
    let mut out = Vec::new();
    for (i, group) in ARRANGEMENT_GROUPS.iter().enumerate().take(bits) {
        if (arrangement & (1 << i)) != 0 {
            out.extend_from_slice(group);
        }
    }
    out
}

#[derive(Clone, Debug)]
struct MajorSync {
    sample_rate: usize,
    rate_code: usize,
    speakers6: Vec<u32>,
    speakers8: Vec<u32>,
    substreams: usize,
    substream_info: usize,
    length: usize,
}

impl MajorSync {
    fn best_speakers(&self) -> &[u32] {
        if self.speakers8.is_empty() {
            &self.speakers6
        } else {
            &self.speakers8
        }
    }

    fn rate(bits: usize) -> usize {
        match bits {
            0..=2 => 48000 << bits,
            8..=10 => 44100 << (bits - 8),
            _ => 0,
        }
    }

    fn parse(data: &[u8], offset: usize) -> Option<Self> {
        if offset + 28 > data.len() {
            return None;
        }
        let mut b = MsbBits::new(&data[offset..]);
        let word = b.read(32);
        if word != TRUEHD_SYNC && word != MLP_SYNC {
            return None;
        }
        let rate_code: usize;
        let speakers6: Vec<u32>;
        let mut speakers8 = Vec::new();
        if word == TRUEHD_SYNC {
            rate_code = b.int(4);
            b.skip(4);
            b.skip(2);
            b.skip(2);
            speakers6 = arrangement_speakers(b.int(5), 5);
            b.skip(2);
            speakers8 = arrangement_speakers(b.int(13), 13);
        } else {
            b.skip(8);
            rate_code = b.int(4);
            let rate2 = b.int(4);
            if rate2 != rate_code && rate2 != 15 {
                return None;
            }
            b.skip(11);
            let assignment = b.int(5);
            speakers6 = MLP_ASSIGNMENTS.get(assignment)?.to_vec();
        }
        let rate = Self::rate(rate_code);
        if b.read(16) != 0xB752 || rate == 0 {
            return None;
        }
        b.skip(16); // flags
        b.skip(16); // reserved
        b.skip(1); // variable rate
        b.skip(15); // peak data rate
        let substreams = b.int(4);
        b.skip(2); // reserved
        b.skip(2); // extended substream info
        let substream_info = b.int(8);
        b.seek_to_bit(25 * 8);
        let has_extension = (b.read(8) & 1) == 1;
        let extensions = (b.read(8) >> 4) as usize;
        let length = 28 + if word == TRUEHD_SYNC && has_extension { 2 + extensions * 2 } else { 0 };
        if offset + length > data.len() {
            return None;
        }
        if !major_sync_intact(&data[offset..offset + length]) {
            return None;
        }
        Some(Self {
            sample_rate: rate,
            rate_code,
            speakers6,
            speakers8,
            substreams: substreams.max(1),
            substream_info,
            length,
        })
    }
}

/// One access unit's header: its length, its major sync, and where each substream ends.
struct AccessUnit {
    length: usize,
    major: Option<MajorSync>,
    /// Each substream's end in the payload, and whether it ends with parity and check bytes.
    substreams: Vec<(usize, bool)>,
    data_offset: usize,
    /// The check nibble, folded over the unit header and the substream directory, came out right.
    intact: bool,
}

impl AccessUnit {
    /// The unit at `offset`, or None when its length can't be trusted (no unit there, or it runs
    /// past the packet). A major sync that fails its check counts as absent.
    fn parse(data: &[u8], offset: usize, known_substreams: usize) -> Option<Self> {
        if offset + 4 > data.len() {
            return None;
        }
        let mut b = MsbBits::new(&data[offset..]);
        b.skip(4); // check nibble
        let length = b.int(12) * 2;
        b.skip(16); // input timing
        if length < 4 || offset + length > data.len() {
            return None;
        }
        let major = MajorSync::parse(data, offset + 4);
        let sync_word = b.peek(32);
        if major.is_none() && (sync_word == TRUEHD_SYNC || sync_word == MLP_SYNC) {
            // A major sync that fails its check: the unit's layout can't be trusted.
            return Some(Self { length, major, substreams: Vec::new(), data_offset: length, intact: false });
        }
        let count = major.as_ref().map_or(known_substreams, |m| m.substreams);
        if count == 0 {
            return None;
        }
        if let Some(ref m) = major {
            b.skip(m.length * 8);
        }
        let directory = b.position / 8;
        let mut substreams = Vec::with_capacity(count);
        for _ in 0..count {
            let extra = b.bit();
            b.skip(1); // restart nonexistent
            let crc = b.bit();
            b.skip(1); // reserved
            substreams.push((b.int(12) * 2, crc));
            if extra {
                b.skip(16);
            }
        }
        let data_offset = b.position / 8;
        if data_offset > length {
            return None;
        }
        let unit = &data[offset..offset + length];
        let parity = xor_bytes(&unit[..4]) ^ xor_bytes(&unit[directory..data_offset]);
        let intact = ((parity >> 4) ^ parity) & 0xF == 0xF;
        Some(Self { length, major, substreams, data_offset, intact })
    }
}

#[derive(Clone, Copy, Default)]
struct Filter {
    order: usize,
    shift: usize,
    coeff: [i32; 8],
    state: [i32; 8],
}

#[derive(Clone, Copy)]
struct Channel {
    fir: Filter,
    iir: Filter,
    huff_offset: i32,
    sign_huff_offset: i32,
    codebook: usize,
    huff_lsbs: usize,
}

impl Default for Channel {
    fn default() -> Self {
        Self {
            fir: Filter::default(),
            iir: Filter::default(),
            huff_offset: 0,
            sign_huff_offset: -(1 << 23),
            codebook: 0,
            huff_lsbs: 24,
        }
    }
}

#[derive(Clone)]
struct Substream {
    restart_seen: bool,
    min_channel: usize,
    max_channel: usize,
    coded_channels: u32,
    max_matrix_channel: usize,
    noise_type: bool,
    noise_shift: usize,
    noise_seed: u32,
    ch_assign: [usize; 16],
    param_presence: u32,
    block_size: usize,
    matrices: usize,
    matrix_out: [usize; 16],
    lsb_bypass: [bool; 16],
    matrix_coeff: [[i32; 18]; 16],
    matrix_noise_shift: [usize; 16],
    quant_step: [usize; 16],
    output_shift: [isize; 16],
    channels: [Channel; 16],
    /// Running XOR of the output since the last restart header, which carries its folded value;
    /// None until a restart starts the run.
    lossless_check: Option<u32>,
}

impl Default for Substream {
    fn default() -> Self {
        Self {
            lossless_check: None,
            restart_seen: false,
            min_channel: 0,
            max_channel: 0,
            coded_channels: 0,
            max_matrix_channel: 0,
            noise_type: false,
            noise_shift: 0,
            noise_seed: 0,
            ch_assign: [0; 16],
            param_presence: 0xFF,
            block_size: 8,
            matrices: 0,
            matrix_out: [0; 16],
            lsb_bypass: [false; 16],
            matrix_coeff: [[0; 18]; 16],
            matrix_noise_shift: [0; 16],
            quant_step: [0; 16],
            output_shift: [0; 16],
            channels: [Channel::default(); 16],
        }
    }
}

#[derive(Clone, Copy)]
struct HuffEntry {
    symbol: i16,
    length: i8,
}

const fn build_huff_lookups() -> [[HuffEntry; 512]; 3] {
    const BOOKS: [&[(u32, usize)]; 3] = [
        &[
            (0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
            (0x04, 3), (0x05, 3), (0x06, 3), (0x07, 3),
            (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9),
        ],
        &[
            (0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
            (0x02, 2), (0x03, 2),
            (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9),
        ],
        &[
            (0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
            (0x01, 1),
            (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9),
        ],
    ];
    let mut out = [[HuffEntry { symbol: -1, length: 0 }; 512]; 3];
    let mut bi = 0;
    while bi < 3 {
        let book = BOOKS[bi];
        let mut sym = 0;
        while sym < book.len() {
            let (code, length) = book[sym];
            let shift = 9 - length;
            let base = (code as usize) << shift;
            let count = 1usize << shift;
            let mut k = 0;
            while k < count {
                out[bi][base + k] = HuffEntry { symbol: sym as i16, length: length as i8 };
                k += 1;
            }
            sym += 1;
        }
        bi += 1;
    }
    out
}

const HUFF_LOOKUPS: [[HuffEntry; 512]; 3] = build_huff_lookups();

pub struct TrueHdDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    substreams: [Substream; 4],
    substream_count: usize,
    substream_info: usize,
    output_substream: usize,
    samples: Vec<[i32; 18]>,
    bypassed: Vec<[u8; 16]>,
    block_pos: usize,
    noise: Vec<i8>,
    noise_length: usize,
    filter_planes: Vec<i32>,
    /// The packet's output, interleaved, as 24-bit integers.
    ints: Vec<i32>,
    pcm: Vec<f32>,
    /// Samples per access unit (40 at 44.1 / 48 kHz, more at the higher rates), 0 before the
    /// first major sync.
    unit_samples: usize,
    lossless_failures: u64,
}

impl TrueHdDecoder {
    pub fn new(sample_rate: f64, channels: usize) -> Option<Self> {
        if sample_rate <= 0.0 || channels == 0 {
            return None;
        }
        let sp = Self::default_speakers(channels);
        if sp.is_empty() {
            return None;
        }
        let count = sp.len();
        Some(Self {
            sample_rate,
            channels: count,
            speakers: sp,
            substreams: std::array::from_fn(|_| Substream::default()),
            substream_count: 0,
            substream_info: 0,
            output_substream: if count > 6 { 2 } else if count > 2 { 1 } else { 0 },
            samples: vec![[0; 18]; MAX_BLOCK_SIZE],
            bypassed: vec![[0; 16]; MAX_BLOCK_SIZE],
            block_pos: 0,
            noise: vec![0; 64 << 7],
            noise_length: 64,
            filter_planes: vec![0; MAX_CHANNELS * MAX_BLOCK_SIZE],
            ints: Vec::new(),
            pcm: Vec::new(),
            unit_samples: 0,
            lossless_failures: 0,
        })
    }

    fn default_speakers(channels: usize) -> Vec<u32> {
        const ALL: [u32; 8] = [
            LEFT, RIGHT, CENTER, LFE, LEFT_SURROUND, RIGHT_SURROUND, REAR_SURROUND_LEFT, REAR_SURROUND_RIGHT,
        ];
        match channels {
            1 => vec![CENTER],
            2..=8 => ALL[..channels].to_vec(),
            _ => Vec::new(),
        }
    }

    fn configure(&mut self, major: &MajorSync) {
        self.substream_count = major.substreams;
        self.substream_info = major.substream_info;
        self.noise_length = 64 << (major.rate_code & 7);
        self.unit_samples = 40 << (major.rate_code & 7);
        self.output_substream = if !major.speakers8.is_empty()
            && major.speakers8.len() > major.speakers6.len()
            && major.substreams >= 3
        {
            2
        } else {
            1usize.min(major.substreams.saturating_sub(1))
        };
        let wanted: Vec<u32> = major.best_speakers().iter().copied().take(8).collect();
        if !wanted.is_empty() {
            self.speakers = wanted;
            self.channels = self.speakers.len();
            self.sample_rate = major.sample_rate as f64;
        }
    }

    fn skips_blocks(&self, index: usize, s: &Substream) -> bool {
        let last = self.output_substream;
        if index == last {
            return false;
        }
        if index > 0 && index < last && s.min_channel <= self.substreams[index - 1].max_channel {
            let shared6 = ((self.substream_info >> 2) & 0x3) == 0x3;
            let s8 = (self.substream_info >> 4) & 0x7;
            let shared8 = matches!(s8, 0x7 | 0x6 | 0x3);
            if (self.channels == 6 && !shared6) || (self.channels == 8 && !shared8) {
                return true;
            }
        }
        (s.coded_channels & self.substreams[last].coded_channels) != 0
    }

    /// Reads a restart header, which starts two bits into `payload` (`b` is there), and checks it.
    /// Returns whether the header is intact; `lossless_failures` counts a run of output whose
    /// check the header disproves (the decoded output it summarises was wrong).
    fn read_restart(s: &mut Substream, b: &mut MsbBits<'_>, payload: &[u8], checked: bool, failures: &mut u64) -> bool {
        s.restart_seen = false;
        let start = b.position;
        if start != 2 || b.read(13) != (0x31EA >> 1) {
            return false;
        }
        let noise_type = b.bit();
        b.skip(16); // output timestamp
        let min_channel = b.int(4);
        let max_channel = b.int(4);
        let max_matrix_channel = b.int(4);
        if min_channel > max_channel + 1 || max_channel >= MAX_CHANNELS || max_matrix_channel >= MAX_CHANNELS {
            return false;
        }
        s.noise_type = noise_type;
        s.min_channel = min_channel;
        s.max_channel = max_channel;
        s.max_matrix_channel = max_matrix_channel;
        s.coded_channels = ((1u32 << (max_channel + 1 - min_channel)) - 1) << min_channel;
        s.noise_shift = b.int(4);
        s.noise_seed = b.read(23);
        b.skip(19);
        b.skip(1); // data check present
        let lossless = b.read(8) as u8;
        b.skip(16);
        for ch in 0..=s.max_matrix_channel {
            let assign = b.int(6);
            if assign > s.max_matrix_channel {
                return false;
            }
            s.ch_assign[assign] = ch;
        }
        if restart_check(payload, b.position - start) != Some(b.read(8) as u8) {
            return false;
        }
        if checked && s.lossless_check.is_some_and(|run| fold_xor(run) != lossless) {
            *failures += 1;
        }
        s.lossless_check = Some(0);
        s.param_presence = 0xFF;
        s.block_size = 8;
        s.matrices = 0;
        s.quant_step.fill(0);
        s.output_shift.fill(0);
        s.lsb_bypass.fill(false);
        s.matrix_noise_shift.fill(0);
        for ch in s.min_channel..=s.max_channel {
            s.channels[ch] = Channel::default();
        }
        s.restart_seen = true;
        true
    }

    fn read_filter(f: &mut Filter, b: &mut MsbBits<'_>, max_order: usize, iir: bool) -> bool {
        let order = b.int(4);
        if order > max_order {
            return false;
        }
        f.order = order;
        if order == 0 {
            return true;
        }
        f.shift = b.int(4);
        let coeff_bits = b.int(5);
        let coeff_shift = b.int(3);
        if coeff_bits == 0 || coeff_bits > 16 || coeff_bits + coeff_shift > 16 {
            return false;
        }
        for i in 0..order {
            f.coeff[i] = b.read_signed(coeff_bits) * (1 << coeff_shift);
        }
        if b.bit() {
            if !iir {
                return false;
            }
            let state_bits = b.int(4);
            let state_shift = b.int(4);
            for i in 0..order {
                f.state[i] = if state_bits > 0 {
                    b.read_signed(state_bits).wrapping_shl(state_shift as u32)
                } else {
                    0
                };
            }
        }
        true
    }

    fn read_params(s: &mut Substream, b: &mut MsbBits<'_>) -> bool {
        if (s.param_presence & 1) != 0 && b.bit() {
            s.param_presence = b.read(8);
        }
        if (s.param_presence & 0x80) != 0 && b.bit() {
            s.block_size = b.int(9);
            if s.block_size == 0 || s.block_size > 160 {
                return false;
            }
        }
        if (s.param_presence & 0x40) != 0 && b.bit() {
            s.matrices = b.int(4);
            let max_chan = s.max_matrix_channel + if s.noise_type { 0 } else { 2 };
            for m in 0..s.matrices {
                s.matrix_out[m] = b.int(4);
                let frac = b.int(4);
                s.lsb_bypass[m] = b.bit();
                if s.matrix_out[m] > s.max_matrix_channel || frac > 14 {
                    return false;
                }
                for ch in 0..=max_chan {
                    let coeff = if b.bit() { b.read_signed(frac + 2) } else { 0 };
                    s.matrix_coeff[m][ch] = coeff * (1 << (14 - frac));
                }
                s.matrix_noise_shift[m] = if s.noise_type { b.int(4) } else { 0 };
            }
        }
        if (s.param_presence & 0x20) != 0 && b.bit() {
            for ch in 0..=s.max_matrix_channel {
                s.output_shift[ch] = b.read_signed(4) as isize;
            }
        }
        if (s.param_presence & 0x10) != 0 && b.bit() {
            for ch in 0..=s.max_channel {
                s.quant_step[ch] = b.int(4);
            }
        }
        for ch in s.min_channel..=s.max_channel {
            if !b.bit() {
                continue;
            }
            let c = &mut s.channels[ch];
            if (s.param_presence & 0x08) != 0
                && b.bit()
                && !Self::read_filter(&mut c.fir, b, 8, false)
            {
                return false;
            }
            if (s.param_presence & 0x04) != 0
                && b.bit()
                && !Self::read_filter(&mut c.iir, b, 4, true)
            {
                return false;
            }
            if c.fir.order + c.iir.order > 8 {
                return false;
            }
            if c.fir.order > 0 && c.iir.order > 0 && c.fir.shift != c.iir.shift {
                return false;
            }
            if (s.param_presence & 0x02) != 0 && b.bit() {
                c.huff_offset = b.read_signed(15);
            }
            c.codebook = b.int(2);
            c.huff_lsbs = b.int(5);
            if c.huff_lsbs > 24 {
                return false;
            }
        }
        for ch in s.min_channel..=s.max_channel {
            let c = &mut s.channels[ch];
            let lsb_bits = c.huff_lsbs as isize - s.quant_step[ch] as isize;
            let sign_shift = lsb_bits + if c.codebook > 0 { 2 - c.codebook as isize } else { -1 };
            let mut offset = c.huff_offset;
            if c.codebook > 0 && lsb_bits >= 0 {
                offset = offset.wrapping_sub(7i32.wrapping_shl(lsb_bits as u32));
            }
            if sign_shift >= 0 {
                offset = offset.wrapping_sub(1i32.wrapping_shl(sign_shift as u32));
            }
            c.sign_huff_offset = offset;
        }
        true
    }

    fn read_block(&mut self, sub_idx: usize, b: &mut MsbBits<'_>) -> bool {
        let s = &mut self.substreams[sub_idx];
        let count = s.block_size;
        if self.block_pos + count > self.samples.len() {
            return false;
        }
        for i in 0..count {
            let pos = self.block_pos + i;
            for m in 0..s.matrices {
                self.bypassed[pos][m] = if s.lsb_bypass[m] && b.bit() { 1 } else { 0 };
            }
            for ch in s.min_channel..=s.max_channel {
                let c = &s.channels[ch];
                let quant = s.quant_step[ch];
                if c.huff_lsbs < quant {
                    return false;
                }
                let lsb_bits = c.huff_lsbs - quant;
                let mut value = 0i32;
                if c.codebook > 0 {
                    let entry = HUFF_LOOKUPS[c.codebook - 1][b.peek(9) as usize];
                    if entry.symbol < 0 {
                        return false;
                    }
                    b.skip(entry.length as usize);
                    value = entry.symbol as i32;
                }
                if lsb_bits > 0 {
                    value = value
                        .wrapping_shl(lsb_bits as u32)
                        .wrapping_add(b.read(lsb_bits) as i32);
                }
                value = value.wrapping_add(c.sign_huff_offset).wrapping_shl(quant as u32);
                self.samples[pos][ch] = value;
            }
        }
        self.filter_channels(sub_idx, count);
        self.block_pos += count;
        true
    }

    fn filter_channels(&mut self, sub_idx: usize, count: usize) {
        let s = &mut self.substreams[sub_idx];
        if s.min_channel > s.max_channel || count == 0 {
            return;
        }
        let first = s.min_channel;
        let n = s.max_channel - first + 1;
        for i in 0..count {
            let row = &self.samples[self.block_pos + i];
            for j in 0..n {
                self.filter_planes[j * count + i] = row[first + j];
            }
        }
        let mut coeffs_fir = [[0i32; 8]; MAX_CHANNELS];
        let mut coeffs_iir = [[0i32; 8]; MAX_CHANNELS];
        let mut fir_orders = [0i32; MAX_CHANNELS];
        let mut iir_orders = [0i32; MAX_CHANNELS];
        let mut shifts = [0i32; MAX_CHANNELS];
        let mut masks = [0i32; MAX_CHANNELS];
        for j in 0..n {
            let c = &s.channels[first + j];
            coeffs_fir[j] = c.fir.coeff;
            coeffs_iir[j] = c.iir.coeff;
            fir_orders[j] = c.fir.order as i32;
            iir_orders[j] = c.iir.order as i32;
            shifts[j] = if c.fir.order > 0 { c.fir.shift } else { c.iir.shift } as i32;
            masks[j] = !((1i32.wrapping_shl(s.quant_step[first + j] as u32)) - 1);
        }
        let planes_ptr = self.filter_planes.as_mut_ptr();
        let mut descs = [const {
            DovoTrueHdChannel {
                samples: std::ptr::null_mut(),
                fir_state: std::ptr::null_mut(),
                fir_coeff: std::ptr::null(),
                fir_order: 0,
                iir_state: std::ptr::null_mut(),
                iir_coeff: std::ptr::null(),
                iir_order: 0,
                shift: 0,
                mask: 0,
            }
        }; MAX_CHANNELS];
        let ch_slice = &mut s.channels[first..first + n];
        for (j, ch_state) in ch_slice.iter_mut().enumerate() {
            descs[j] = DovoTrueHdChannel {
                samples: unsafe { planes_ptr.add(j * count) },
                fir_state: ch_state.fir.state.as_mut_ptr(),
                fir_coeff: coeffs_fir[j].as_ptr(),
                fir_order: fir_orders[j],
                iir_state: ch_state.iir.state.as_mut_ptr(),
                iir_coeff: coeffs_iir[j].as_ptr(),
                iir_order: iir_orders[j],
                shift: shifts[j],
                mask: masks[j],
            };
        }
        unsafe {
            dovo_truehd_filter_channels(descs.as_ptr(), n as i32, count as i32);
        }
        for i in 0..count {
            let row = &mut self.samples[self.block_pos + i];
            for j in 0..n {
                row[first + j] = self.filter_planes[j * count + i];
            }
        }
    }

    /// Decodes one substream's blocks from `segment` (its data, without parity and check bytes).
    fn decode_substream(&mut self, index: usize, segment: &[u8]) -> bool {
        let b = &mut MsbBits::new(segment);
        let end_bits = segment.len() * 8;
        let checked = index == self.output_substream;
        self.block_pos = 0;
        loop {
            if b.bit() {
                if b.bit()
                    && !Self::read_restart(&mut self.substreams[index], b, segment, checked, &mut self.lossless_failures)
                {
                    return false;
                }
                if !self.substreams[index].restart_seen {
                    return true;
                }
                if !Self::read_params(&mut self.substreams[index], b) {
                    return false;
                }
            }
            if !self.substreams[index].restart_seen {
                return true;
            }
            if self.skips_blocks(index, &self.substreams[index]) {
                return true;
            }
            if !self.read_block(index, b) || b.position > end_bits {
                return false;
            }
            if b.bit() {
                break;
            }
        }
        true
    }

    fn fill_noise(&mut self, index: usize) {
        let mut seed = self.substreams[index].noise_seed;
        for i in 0..self.noise_length {
            let top = ((seed >> 15) & 0xFF) as usize;
            self.noise[i] = NOISE_TABLE[top];
            seed = ((seed << 8) ^ (top as u32) ^ ((top as u32) << 5)) & 0x7F_FFFF;
        }
        self.substreams[index].noise_seed = seed;
    }

    fn generate_noise(&mut self, index: usize) {
        let mut seed = self.substreams[index].noise_seed;
        let shift = self.substreams[index].noise_shift as u32;
        let first = self.substreams[index].max_matrix_channel + 1;
        for i in 0..self.block_pos {
            let high = seed >> 7;
            self.samples[i][first] = (((seed >> 15) as u8 as i8) as i32).wrapping_shl(shift);
            self.samples[i][first + 1] = ((high as u8 as i8) as i32).wrapping_shl(shift);
            seed = ((seed << 16) ^ (high & 0xFFFF) ^ ((high & 0xFFFF) << 5)) & 0x7F_FFFF;
        }
        self.substreams[index].noise_seed = seed;
    }

    fn rematrix(&mut self, index: usize) {
        if self.substreams[index].noise_type {
            self.fill_noise(index);
        } else {
            self.generate_noise(index);
        }
        let s = &self.substreams[index];
        let max_chan = s.max_matrix_channel + if s.noise_type { 0 } else { 2 };
        for m in 0..s.matrices {
            let dest = s.matrix_out[m];
            let mask = !((1i32.wrapping_shl(s.quant_step[dest] as u32)) - 1);
            let coeffs = &s.matrix_coeff[m];
            let noise_shift = s.matrix_noise_shift[m];
            let mut position = s.matrices - m;
            let stride = 2 * position + 1;
            for i in 0..self.block_pos {
                let mut accum = 0i64;
                for (src, &coeff) in coeffs.iter().enumerate().take(max_chan + 1) {
                    accum += (self.samples[i][src] as i64) * (coeff as i64);
                }
                if noise_shift > 0 {
                    position &= self.noise_length - 1;
                    accum += (self.noise[position] as i64) << (noise_shift + 7);
                    position += stride;
                }
                self.samples[i][dest] =
                    (((accum >> 14) as i32) & mask).wrapping_add(self.bypassed[i][m] as i32);
            }
        }
    }

    fn output(&mut self, index: usize) {
        let s = &mut self.substreams[index];
        if let Some(run) = s.lossless_check.as_mut() {
            for row in &self.samples[..self.block_pos] {
                for &ch in &s.ch_assign[..=s.max_matrix_channel] {
                    let sh = s.output_shift[ch];
                    let value = if sh >= 0 { row[ch].wrapping_shl(sh as u32) } else { row[ch] >> ((-sh) as u32) };
                    *run ^= ((value & 0xFF_FFFF) as u32) << ch;
                }
            }
        }
        let s = &self.substreams[index];
        let n = self.channels;
        self.ints.reserve(self.block_pos * n);
        for i in 0..self.block_pos {
            for out in 0..n {
                let ch = if out <= s.max_matrix_channel {
                    s.ch_assign[out]
                } else {
                    out
                };
                let sh = s.output_shift[ch];
                let raw = self.samples[i][ch];
                let value = if sh >= 0 {
                    raw.wrapping_shl(sh as u32)
                } else {
                    raw >> ((-sh) as u32)
                };
                self.ints.push(value);
            }
        }
    }

    /// Decodes one access unit into `ints`. A damaged unit (a failed check, a substream that doesn't
    /// parse) clears the restart of the substream it hit and plays as silence, as do the units
    /// after it until the next restart header: the timeline keeps its length.
    fn decode_unit(&mut self, unit_bytes: &[u8], unit: &AccessUnit) {
        if self.unit_samples == 0 {
            return; // no major sync yet: nothing to play, nothing to keep time for
        }
        match self.decode_unit_data(unit_bytes, unit) {
            Ok(()) => {
                let last = self.output_substream;
                self.rematrix(last);
                self.output(last);
            }
            Err(Some(failed)) => {
                self.substreams[failed].restart_seen = false;
                self.silence();
            }
            Err(None) => self.silence(),
        }
    }

    /// One unit of silence (the restart it needs hasn't come yet, or the unit is damaged).
    fn silence(&mut self) {
        self.ints.resize(self.ints.len() + self.unit_samples * self.channels, 0);
    }

    /// Decodes the substreams up to the output one; on failure, the substream that failed (None
    /// when the unit as a whole is damaged or the output substream awaits a restart).
    fn decode_unit_data(&mut self, unit_bytes: &[u8], unit: &AccessUnit) -> Result<(), Option<usize>> {
        if !unit.intact || unit.substreams.len() <= self.output_substream {
            return Err(None);
        }
        let payload = &unit_bytes[unit.data_offset..unit.length];
        let mut start = 0usize;
        self.block_pos = 0;
        for (s, &(end, crc)) in unit.substreams.iter().enumerate().take(self.output_substream + 1) {
            if end <= start || end > payload.len() {
                return Err(Some(s));
            }
            let mut segment = &payload[start..end];
            if crc {
                if !substream_intact(segment) {
                    return Err(Some(s));
                }
                segment = &segment[..segment.len() - 2];
            }
            if !self.decode_substream(s, segment) {
                return Err(Some(s));
            }
            start = end;
        }
        if !self.substreams[self.output_substream].restart_seen || self.block_pos == 0 {
            return Err(None);
        }
        Ok(())
    }

    /// Output runs whose lossless check the next restart header disproved.
    pub fn lossless_check_failures(&self) -> u64 {
        self.lossless_failures
    }
}

impl AudioDecoder for TrueHdDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let scale = 1.0f32 / ((1u32 << 23) as f32);
        let count = self.decode_i32(packet)?.len();
        self.pcm.clear();
        self.pcm.extend(self.ints[..count].iter().map(|&v| v as f32 * scale));
        Some(&self.pcm)
    }

    fn integer_bits(&self) -> Option<u32> {
        Some(24)
    }

    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        self.ints.clear();
        let mut offset = 0usize;
        while offset + 4 <= packet.len() {
            let Some(unit) = AccessUnit::parse(packet, offset, self.substream_count) else {
                break;
            };
            if let Some(ref major) = unit.major {
                self.configure(major);
            }
            self.decode_unit(&packet[offset..offset + unit.length], &unit);
            offset += unit.length;
        }
        if self.ints.is_empty() {
            None
        } else {
            Some(&self.ints)
        }
    }

    fn reset(&mut self) {
        for s in &mut self.substreams {
            s.restart_seen = false;
            s.lossless_check = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opens_and_handles_short_packet_safely() {
        let mut dec = TrueHdDecoder::new(48000.0, 6).unwrap();
        assert_eq!(dec.channels(), 6);
        assert_eq!(dec.speakers().len(), 6);
        assert!(dec.decode(&[0u8; 8]).is_none());
        dec.reset();
    }

    /// The first access units of `bytes`: each one's checks, as (nibble, major sync, substreams).
    fn unit_checks(bytes: &[u8], units: usize) -> Vec<(bool, bool, Vec<bool>)> {
        let mut out = Vec::new();
        let (mut offset, mut known) = (0usize, 0usize);
        while out.len() < units {
            let Some(unit) = AccessUnit::parse(bytes, offset, known) else { break };
            if let Some(m) = &unit.major {
                known = m.substreams;
            }
            let payload = &bytes[offset + unit.data_offset..offset + unit.length];
            let mut start = 0;
            let mut subs = Vec::new();
            for &(end, crc) in &unit.substreams {
                subs.push(!crc || (end > start && end <= payload.len() && substream_intact(&payload[start..end])));
                start = end;
            }
            out.push((unit.intact, unit.major.is_some(), subs));
            offset += unit.length;
        }
        out
    }

    #[test]
    fn stream_checks_pass_and_damage_plays_silence_in_time() {
        let Some(path) = crate::decoders::audio::reftest::media("fate-suite/truehd/atmos.thd") else { return };
        let bytes = std::fs::read(path).unwrap();
        let checks = unit_checks(&bytes, 64);
        assert!(!checks.is_empty() && checks[0].1, "first unit carries a major sync");
        for (i, c) in checks.iter().enumerate() {
            assert!(c.0 && c.2.iter().all(|&ok| ok), "unit {i}: {c:?}");
        }

        let mut dec = TrueHdDecoder::new(48000.0, 8).unwrap();
        let clean = dec.decode(&bytes).unwrap().to_vec();
        assert_eq!(dec.lossless_check_failures(), 0);
        assert!(!clean.is_empty());

        // A flipped bit in the second unit's data: that unit plays as silence of its length, the
        // stream keeps its length, and decoding resyncs at the next restart header.
        let first = AccessUnit::parse(&bytes, 0, 0).unwrap();
        let second = AccessUnit::parse(&bytes, first.length, first.major.as_ref().unwrap().substreams).unwrap();
        let mut damaged = bytes.clone();
        damaged[first.length + second.data_offset + 4] ^= 0x10;
        let mut dec = TrueHdDecoder::new(48000.0, 8).unwrap();
        let out = dec.decode(&damaged).unwrap().to_vec();
        assert_eq!(out.len(), clean.len());
        let channels = dec.channels();
        let unit = 40 * channels;
        assert!(out[unit..2 * unit].iter().all(|&v| v == 0.0));
        if let Some(restart) = checks.iter().skip(2).position(|c| c.1) {
            let from = (restart + 2) * unit;
            assert_eq!(&out[from..], &clean[from..], "resyncs at the next major sync");
        }
    }
}
