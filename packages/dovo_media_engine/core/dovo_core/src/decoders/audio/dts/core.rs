//! DTS core audio decoder (ETSI TS 102 114 V1.6.1 §5) with integer 24-bit fixed-point
//! reconstruction, 32/64-band QMF synthesis, and LFE interpolation.

use std::sync::OnceLock;

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::extensions::CoreExtensionPositions;
use crate::decoders::audio::dts::framing::{dts_speaker_mask, DtsCoreHeader};
use crate::decoders::audio::dts::substream::DtsExtensionAsset;
use crate::decoders::audio::dts::tables::{self, HuffEntry};
use crate::kernels::{dovo_dts_lfe_interpolate, dovo_dts_synthesis, DovoDtsTables};

/// Constant table pointers passed into `dovo_dts_synthesis`.
static DTS_KERNEL_TABLES: DtsKernelTables = DtsKernelTables(DovoDtsTables {
    dct_a: tables::DCT_A.as_ptr(),
    dct_b: tables::DCT_B.as_ptr(),
    mod32a: tables::MODULATION32A.as_ptr(),
    mod32b: tables::MODULATION32B.as_ptr(),
    mod32c: tables::MODULATION32C.as_ptr(),
    mod64a: tables::MODULATION64A.as_ptr(),
    mod64b: tables::MODULATION64B.as_ptr(),
    mod64c: tables::MODULATION64C.as_ptr(),
});

struct DtsKernelTables(DovoDtsTables);
unsafe impl Sync for DtsKernelTables {}

/// A DTS prefix code, decoded with one 16-bit peek and a walk down a flat binary tree.
pub(crate) struct DtsHuffman {
    /// Two slots per node: > 0 the next node, < 0 a leaf (-(index into values) - 1), 0 unused.
    child: Vec<i32>,
    values: Vec<i32>,
}

impl DtsHuffman {
    pub(crate) fn new(entries: &[HuffEntry]) -> Self {
        let mut child = vec![0i32, 0i32];
        let mut values = Vec::with_capacity(entries.len());
        for e in entries {
            values.push(e.value);
            if e.length == 0 {
                continue;
            }
            let mut node = 0usize;
            for i in (0..e.length as usize).rev() {
                let slot = node * 2 + (((e.code >> i) & 1) as usize);
                if i == 0 {
                    child[slot] = -(values.len() as i32);
                } else {
                    if child[slot] == 0 {
                        child.push(0);
                        child.push(0);
                        child[slot] = (child.len() / 2 - 1) as i32;
                    }
                    node = child[slot] as usize;
                }
            }
        }
        Self { child, values }
    }

    #[inline]
    pub(crate) fn decode(&self, b: &mut MsbBits<'_>) -> i32 {
        let bits = b.peek(16);
        let mut node = 0usize;
        for used in 1..=16 {
            let bit = ((bits >> (16 - used)) & 1) as usize;
            let c = self.child[node * 2 + bit];
            if c < 0 {
                b.skip(used);
                return self.values[(-c - 1) as usize];
            }
            if c == 0 {
                break;
            }
            node = c as usize;
        }
        b.skip(16);
        0
    }
}

/// The codebooks of ETSI TS 102 114 tables 5-23 to 5-26, built once.
pub(crate) struct DtsCodebooks {
    pub bit_allocation: Vec<DtsHuffman>,
    pub transient: Vec<DtsHuffman>,
    pub scale: Vec<DtsHuffman>,
    /// By ABITS 1..=10: the Huffman books (SEL 0..); next SEL is block code (ABITS <= 7) or raw.
    pub quant: Vec<Vec<DtsHuffman>>,
}

impl DtsCodebooks {
    pub const BLOCK_LEVELS: [i32; 8] = [0, 3, 5, 7, 9, 13, 17, 25];
    pub const BLOCK_BITS: [usize; 8] = [0, 7, 10, 12, 13, 15, 17, 19];
    /// Scale factor adjustments (Q22): 1, 1.125, 1.25, 1.4375.
    pub const ADJUSTMENT: [i64; 4] = [4_194_304, 4_718_592, 5_242_880, 6_029_312];
    /// Bits of each SEL field and the Huffman books it chooses from, by ABITS - 1.
    pub const SELECT_BITS: [usize; 10] = [1, 2, 2, 2, 2, 3, 3, 3, 3, 3];
    pub const HUFFMAN_BOOKS: [usize; 10] = [1, 3, 3, 3, 3, 7, 7, 7, 7, 7];

    pub(crate) fn get() -> &'static Self {
        static BOOKS: OnceLock<DtsCodebooks> = OnceLock::new();
        BOOKS.get_or_init(|| {
            let books = |names: &[&str]| -> Vec<DtsHuffman> {
                names
                    .iter()
                    .map(|name| DtsHuffman::new(tables::huffman_table(name).unwrap_or(&[])))
                    .collect()
            };
            let lettered = |letters: &str, levels: usize| -> Vec<DtsHuffman> {
                let names: Vec<String> = letters.chars().map(|c| format!("{c}{levels}")).collect();
                names
                    .iter()
                    .map(|name| DtsHuffman::new(tables::huffman_table(name).unwrap_or(&[])))
                    .collect()
            };
            Self {
                bit_allocation: lettered("ABCDE", 12),
                transient: lettered("ABCD", 4),
                scale: books(&["SA129", "SB129", "SC129", "SD129", "SE129"]),
                quant: vec![
                    Vec::new(),
                    lettered("A", 3),
                    lettered("ABC", 5),
                    lettered("ABC", 7),
                    lettered("ABC", 9),
                    lettered("ABC", 13),
                    lettered("ABCDEFG", 17),
                    lettered("ABCDEFG", 25),
                    lettered("ABCDEFG", 33),
                    lettered("ABCDEFG", 65),
                    lettered("ABCDEFG", 129),
                ],
            }
        })
    }
}

/// 24-bit fixed-point helpers of the integer reconstruction.
pub(crate) mod fixed {
    #[inline]
    pub fn clip23_64(v: i64) -> i32 {
        v.clamp(-8_388_608, 8_388_607) as i32
    }

    #[inline]
    pub fn clip23(v: i32) -> i32 {
        v.clamp(-8_388_608, 8_388_607)
    }

    /// `v / 2^bits`, rounded half up.
    #[inline]
    pub fn norm(v: i64, bits: isize) -> i64 {
        if bits > 0 && bits < 63 {
            (v + (1i64 << (bits - 1))) >> bits
        } else {
            v
        }
    }

    #[inline]
    pub fn mul(a: i32, b: i32, bits: usize) -> i32 {
        norm((a as i64) * (b as i64), bits as isize) as i32
    }
}

/// The integer synthesis filter bank of one channel: a half-length inverse DCT feeding a
/// windowed overlap-add (32 bands, or 64 for 96 kHz output).
#[derive(Clone)]
struct DtsSynthesis {
    bands: usize,
    history: Vec<i32>,
    overlap: Vec<i32>,
    offset: usize,
}

impl DtsSynthesis {
    fn new(bands: usize) -> Self {
        Self {
            bands,
            history: vec![0i32; bands * 32],
            overlap: vec![0i32; bands],
            offset: 0,
        }
    }

    fn reset(&mut self) {
        self.history.fill(0);
        self.overlap.fill(0);
        self.offset = 0;
    }

    /// One sample of each band in `input` -> `bands` PCM samples in `out`.
    fn run(&mut self, input: &[i32], window: &[i32], out: &mut [i32]) {
        let n = self.bands;
        let ring = n * 16;
        let start = self.offset;
        unsafe {
            dovo_dts_synthesis(
                n as i32,
                input.as_ptr(),
                self.history.as_mut_ptr(),
                start as i32,
                self.overlap.as_mut_ptr(),
                window.as_ptr(),
                out.as_mut_ptr(),
                &DTS_KERNEL_TABLES.0,
            );
        }
        self.offset = self.offset.wrapping_sub(n) & (ring - 1);
    }
}

/// Core extensions decoded in the last frame (bitflags).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Extensions(pub u8);

impl Extensions {
    pub const XCH: Self = Self(1);
    pub const CORE_XXCH: Self = Self(2);
    pub const CORE_X96: Self = Self(4);
    pub const XXCH: Self = Self(8);
    pub const XBR: Self = Self(16);
    pub const X96: Self = Self(32);

    pub const ANY_XXCH: u8 = Self::CORE_XXCH.0 | Self::XXCH.0;
    pub const ANY_X96: u8 = Self::CORE_X96.0 | Self::X96.0;
    pub const EXTRA_CHANNELS: u8 = Self::XCH.0 | Self::CORE_XXCH.0 | Self::XXCH.0;

    #[inline]
    pub fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    #[inline]
    pub fn any(self, mask: u8) -> bool {
        (self.0 & mask) != 0
    }

    #[inline]
    pub fn insert(&mut self, other: Self) {
        self.0 |= other.0;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum X96Synthesis {
    Auto,
    Wide,
    Off,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum HeaderKind {
    Core,
    Xch,
    Xxch,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct ExtraChannels {
    pub crc_present: bool,
    pub mask_bits: usize,
    pub core_mask: usize,
    pub speaker_mask: usize,
    pub downmix_embedded: bool,
    pub scale_inverse: i32,
    pub downmix_mask: [usize; 2],
    pub coefficients: Vec<i32>,
}

#[derive(Clone, Debug)]
pub(crate) struct HighBand {
    pub revision: usize,
    pub crc_present: bool,
    pub channels: usize,
    pub high_resolution: bool,
    pub first_band: usize,
    pub random: u32,
}

impl Default for HighBand {
    fn default() -> Self {
        Self {
            revision: 0,
            crc_present: false,
            channels: 0,
            high_resolution: false,
            first_band: 32,
            random: 1,
        }
    }
}

pub struct DtsCoreDecoder {
    pub sample_rate: f64,
    pub channels: usize,
    pub speakers: Vec<u32>,

    pub header: Option<DtsCoreHeader>,
    pub extensions: Extensions,
    pub mask: usize,
    /// Synthesized 24-bit PCM by speaker position (`dts_speaker_mask` bit).
    pub output: Vec<Vec<i32>>,
    pub frames: usize,
    pub output_rate: u32,
    pub pcm: Vec<f32>,

    // Primary audio coding header.
    pub primary_channels: usize,
    pub subframes: usize,
    pub(crate) subband_count: [usize; Self::MAX_CHANNELS],
    pub(crate) vq_start: [usize; Self::MAX_CHANNELS],
    pub(crate) joint_index: [usize; Self::MAX_CHANNELS],
    pub(crate) transition_book: [usize; Self::MAX_CHANNELS],
    pub(crate) scale_book: [usize; Self::MAX_CHANNELS],
    pub(crate) bit_allocation_book: [usize; Self::MAX_CHANNELS],
    pub(crate) quant_book: [usize; Self::MAX_CHANNELS * 10],
    pub(crate) scale_adjust: [i64; Self::MAX_CHANNELS * 10],

    // Side information, by channel * 64 bands.
    pub(crate) subsubframes: [usize; Self::MAX_SUBFRAMES],
    pub(crate) prediction_mode: Vec<bool>,
    pub(crate) prediction_vector: Vec<usize>,
    pub(crate) bit_allocation: Vec<usize>,
    pub(crate) transition_mode: Vec<usize>,
    pub(crate) scale_factors: Vec<i32>,
    pub(crate) joint_book: [usize; Self::MAX_CHANNELS],
    pub(crate) joint_scales: Vec<i32>,

    // Samples carried from frame to frame.
    pub(crate) subband: Vec<i32>,
    pub(crate) x96_subband: Vec<i32>,
    pub(crate) lfe_samples: Vec<i32>,
    synthesis: Vec<DtsSynthesis>,
    wide_filter: bool,
    lfe_upsample_last: i32,
    lfe_scratch: Vec<i32>,
    pub(crate) quantized: [i32; 8],

    pub(crate) xxch: ExtraChannels,
    pub(crate) x96: HighBand,
    pub(crate) source: Vec<u8>,
}

impl DtsCoreDecoder {
    pub const MAX_CHANNELS: usize = 7;
    pub const BANDS: usize = 32;
    pub const X96_BANDS: usize = 64;
    pub const HISTORY: usize = 4;
    pub const MAX_BLOCKS: usize = 128;
    pub const BAND_STRIDE: usize = Self::HISTORY + Self::MAX_BLOCKS;
    pub const MAX_SUBFRAMES: usize = 16;
    pub const LFE_HISTORY: usize = 8;

    pub fn new(sample_rate: f64, channels: usize) -> Option<Self> {
        let rate = if sample_rate > 0.0 { sample_rate } else { 48000.0 };
        let guess = if channels >= 6 {
            0x3F
        } else if channels == 5 {
            0x1F
        } else if channels == 1 {
            0x1
        } else {
            0x6
        };
        let speakers = dts_speaker_mask::speakers(guess);
        if speakers.is_empty() {
            return None;
        }
        Some(Self {
            sample_rate: rate,
            channels: speakers.len(),
            speakers,
            header: None,
            extensions: Extensions::default(),
            mask: guess,
            output: vec![Vec::new(); 32],
            frames: 0,
            output_rate: rate as u32,
            pcm: Vec::new(),
            primary_channels: 0,
            subframes: 1,
            subband_count: [0; Self::MAX_CHANNELS],
            vq_start: [0; Self::MAX_CHANNELS],
            joint_index: [0; Self::MAX_CHANNELS],
            transition_book: [0; Self::MAX_CHANNELS],
            scale_book: [0; Self::MAX_CHANNELS],
            bit_allocation_book: [0; Self::MAX_CHANNELS],
            quant_book: [0; Self::MAX_CHANNELS * 10],
            scale_adjust: [4_194_304; Self::MAX_CHANNELS * 10],
            subsubframes: [1; Self::MAX_SUBFRAMES],
            prediction_mode: vec![false; Self::MAX_CHANNELS * Self::X96_BANDS],
            prediction_vector: vec![0; Self::MAX_CHANNELS * Self::X96_BANDS],
            bit_allocation: vec![0; Self::MAX_CHANNELS * Self::X96_BANDS],
            transition_mode: vec![0; Self::MAX_SUBFRAMES * Self::MAX_CHANNELS * Self::BANDS],
            scale_factors: vec![0; Self::MAX_CHANNELS * Self::X96_BANDS],
            joint_book: [0; Self::MAX_CHANNELS],
            joint_scales: vec![0; Self::MAX_CHANNELS * Self::X96_BANDS],
            subband: vec![0; Self::MAX_CHANNELS * Self::BANDS * Self::BAND_STRIDE],
            x96_subband: vec![0; Self::MAX_CHANNELS * Self::X96_BANDS * Self::BAND_STRIDE],
            lfe_samples: vec![0; Self::LFE_HISTORY + Self::MAX_BLOCKS / 2],
            synthesis: (0..Self::MAX_CHANNELS)
                .map(|_| DtsSynthesis::new(32))
                .collect(),
            wide_filter: false,
            lfe_upsample_last: 0,
            lfe_scratch: vec![0; Self::MAX_BLOCKS * 32],
            quantized: [0; 8],
            xxch: ExtraChannels::default(),
            x96: HighBand::default(),
            source: Vec::new(),
        })
    }

    pub fn reset(&mut self) {
        self.erase_adpcm_history();
        self.erase_x96_history();
        self.lfe_samples.fill(0);
        for s in &mut self.synthesis {
            s.reset();
        }
        self.lfe_upsample_last = 0;
    }

    /// Position of the core output a lossless channel at `position` adds to.
    pub fn core_position(&self, position: isize) -> Option<usize> {
        if !(0..32).contains(&position) {
            return None;
        }
        let pos = position as usize;
        if ((self.mask >> pos) & 1) == 1 {
            return Some(pos);
        }
        if pos == dts_speaker_mask::LEFT_SIDE
            && ((self.mask >> dts_speaker_mask::LEFT_SURROUND) & 1) == 1
        {
            return Some(dts_speaker_mask::LEFT_SURROUND);
        }
        if pos == dts_speaker_mask::RIGHT_SIDE
            && ((self.mask >> dts_speaker_mask::RIGHT_SURROUND) & 1) == 1
        {
            return Some(dts_speaker_mask::RIGHT_SURROUND);
        }
        None
    }

    pub fn current_speakers(&self) -> Vec<u32> {
        dts_speaker_mask::speakers(self.mask)
    }

    pub fn configure_output(&mut self) {
        let wanted = self.current_speakers();
        if wanted.is_empty()
            || (wanted == self.speakers && (self.output_rate as f64 - self.sample_rate).abs() < f64::EPSILON)
        {
            return;
        }
        self.speakers = wanted;
        self.channels = self.speakers.len();
        self.sample_rate = self.output_rate as f64;
    }

    pub fn parse(
        &mut self,
        packet: &[u8],
        offset: usize,
        packet_asset: Option<&DtsExtensionAsset>,
        core_only: bool,
        lossless: bool,
    ) -> Option<DtsCoreHeader> {
        self.header = None;
        self.extensions = Extensions::default();
        if offset >= packet.len() {
            return None;
        }
        let frame = &packet[offset..];
        let shifted_asset = if offset == 0 {
            packet_asset.cloned()
        } else {
            packet_asset.map(|a| a.shifted(-(offset as isize)))
        };
        let h = DtsCoreHeader::parse(frame)?;
        if h.frame_size > frame.len()
            || h.blocks > Self::MAX_BLOCKS
            || h.amode >= 10
        {
            return None;
        }
        if !h.predictor_history {
            self.erase_adpcm_history();
        }
        let mut b = MsbBits::with_bounds(frame, None, h.header_bits);
        if !self.parse_frame_data(&h, HeaderKind::Core, 0, &mut b) {
            return None;
        }
        self.header = Some(h.clone());
        if core_only {
            return Some(h);
        }
        let found: CoreExtensionPositions = self.locate_extensions(&h, frame, &mut b);
        self.parse_extensions(&h, frame, shifted_asset.as_ref(), found, lossless);
        Some(h)
    }

    #[inline]
    pub(crate) fn seek(b: &mut MsbBits<'_>, position: usize) -> bool {
        if position >= b.position && position <= b.limit {
            b.seek_to_bit(position);
            true
        } else {
            false
        }
    }

    #[inline]
    pub(crate) fn index(ch: usize, band: usize) -> usize {
        (ch * Self::BANDS + band) * Self::BAND_STRIDE + Self::HISTORY
    }

    #[inline]
    pub(crate) fn x96_index(ch: usize, band: usize) -> usize {
        (ch * Self::X96_BANDS + band) * Self::BAND_STRIDE + Self::HISTORY
    }

    #[inline]
    pub(crate) fn transition_index(sf: usize, ch: usize, band: usize) -> usize {
        (sf * Self::MAX_CHANNELS + ch) * Self::BANDS + band
    }

    pub(crate) fn erase_adpcm_history(&mut self) {
        for ch in 0..Self::MAX_CHANNELS {
            for band in 0..Self::BANDS {
                let o = Self::index(ch, band);
                for k in 1..=Self::HISTORY {
                    self.subband[o - k] = 0;
                }
            }
        }
    }

    pub(crate) fn erase_x96_history(&mut self) {
        for ch in 0..Self::MAX_CHANNELS {
            for band in 0..Self::X96_BANDS {
                let o = Self::x96_index(ch, band);
                for k in 1..=Self::HISTORY {
                    self.x96_subband[o - k] = 0;
                }
            }
        }
    }

    pub(crate) fn parse_frame_data(
        &mut self,
        h: &DtsCoreHeader,
        kind: HeaderKind,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        if !self.parse_coding_header(h, kind, base, b) {
            return false;
        }
        let mut position = 0usize;
        let mut lfe_position = Self::LFE_HISTORY;
        for sf in 0..self.subframes {
            if !self.parse_subframe_header(h, sf, kind, base, b)
                || !self.parse_subframe_audio(h, sf, kind, base, &mut position, &mut lfe_position, b)
            {
                return false;
            }
        }
        for ch in base..self.primary_channels {
            let mut active = self.subband_count[ch];
            if self.joint_index[ch] > 0 {
                active = active.max(self.subband_count[self.joint_index[ch] - 1]);
            }
            for band in 0..Self::BANDS {
                let o = Self::index(ch, band);
                if band < active {
                    for k in 0..Self::HISTORY {
                        self.subband[o - Self::HISTORY + k] =
                            self.subband[o + h.blocks - Self::HISTORY + k];
                    }
                } else {
                    for k in -(Self::HISTORY as isize)..(h.blocks as isize) {
                        self.subband[(o as isize + k) as usize] = 0;
                    }
                }
            }
        }
        true
    }

    fn parse_coding_header(
        &mut self,
        h: &DtsCoreHeader,
        kind: HeaderKind,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        let start = b.position;
        let mut header_size = 0usize;
        let core_channels = DtsCoreHeader::AMODE_CHANNELS[h.amode];
        match kind {
            HeaderKind::Core => {
                self.subframes = b.int(4) + 1;
                self.primary_channels = b.int(3) + 1;
                if self.primary_channels != core_channels {
                    return false;
                }
                self.mask = dts_speaker_mask::core_mask(h.amode)
                    | if h.lfe { 1 << dts_speaker_mask::LFE } else { 0 };
            }
            HeaderKind::Xch => {
                self.primary_channels = core_channels + 1;
                self.mask |= 1 << dts_speaker_mask::CENTER_SURROUND;
            }
            HeaderKind::Xxch => {
                header_size = b.int(7) + 1;
                if self.xxch.crc_present
                    && !crate::decoders::audio::dts::framing::dts_crc::valid_bits(
                        &self.source,
                        start,
                        start + header_size * 8,
                    )
                {
                    return false;
                }
                let count = b.int(3) + 1;
                if count > 2 {
                    return false;
                }
                self.primary_channels = core_channels + count;
                let extra_bits = self.xxch.mask_bits.saturating_sub(dts_speaker_mask::CENTER_SURROUND);
                let speaker_mask =
                    b.int(extra_bits.min(32)) << dts_speaker_mask::CENTER_SURROUND;
                if speaker_mask.count_ones() as usize != count
                    || (speaker_mask & self.xxch.core_mask) != 0
                {
                    return false;
                }
                self.xxch.speaker_mask = speaker_mask;
                self.mask = self.xxch.core_mask | speaker_mask;
                self.xxch.downmix_embedded = false;
                if b.bit() {
                    self.xxch.downmix_embedded = b.bit();
                    let scale = b.int(6) as isize * 4 - 44;
                    if scale < 0 || scale as usize >= tables::INVERSE_DOWNMIX.len() {
                        return false;
                    }
                    self.xxch.scale_inverse = tables::INVERSE_DOWNMIX[scale as usize];
                    for ch in 0..count {
                        let m = b.int(self.xxch.mask_bits.min(32));
                        if (m & self.xxch.core_mask) != m {
                            return false;
                        }
                        self.xxch.downmix_mask[ch] = m;
                    }
                    self.xxch.coefficients.clear();
                    for ch in 0..count {
                        for n in 0..self.xxch.mask_bits {
                            if ((self.xxch.downmix_mask[ch] >> n) & 1) == 1 {
                                let code = b.int(7);
                                if (code & 63) == 0 {
                                    self.xxch.coefficients.push(0);
                                    continue;
                                }
                                let entry = (code & 63) * 4 - 4;
                                if entry >= tables::DOWNMIX.len() {
                                    return false;
                                }
                                let magnitude = tables::DOWNMIX[entry];
                                self.xxch
                                    .coefficients
                                    .push(if (code & 64) != 0 { magnitude } else { -magnitude });
                            }
                        }
                    }
                }
            }
        }

        if self.primary_channels > Self::MAX_CHANNELS {
            return false;
        }
        for ch in base..self.primary_channels {
            self.subband_count[ch] = b.int(5) + 2;
            if self.subband_count[ch] > Self::BANDS {
                return false;
            }
        }
        for ch in base..self.primary_channels {
            self.vq_start[ch] = b.int(5) + 1;
        }
        for ch in base..self.primary_channels {
            let mut n = b.int(3);
            if n > 0 && kind == HeaderKind::Xxch {
                n += base - 1;
            }
            if n > self.primary_channels {
                return false;
            }
            self.joint_index[ch] = n;
        }
        for ch in base..self.primary_channels {
            self.transition_book[ch] = b.int(2);
        }
        for ch in base..self.primary_channels {
            self.scale_book[ch] = b.int(3);
            if self.scale_book[ch] == 7 {
                return false;
            }
        }
        for ch in base..self.primary_channels {
            self.bit_allocation_book[ch] = b.int(3);
            if self.bit_allocation_book[ch] == 7 {
                return false;
            }
        }
        for n in 0..10 {
            for ch in base..self.primary_channels {
                self.quant_book[ch * 10 + n] = b.int(DtsCodebooks::SELECT_BITS[n]);
            }
        }
        for n in 0..10 {
            for ch in base..self.primary_channels {
                if self.quant_book[ch * 10 + n] < DtsCodebooks::HUFFMAN_BOOKS[n] {
                    self.scale_adjust[ch * 10 + n] = DtsCodebooks::ADJUSTMENT[b.int(2)];
                }
            }
        }
        if kind == HeaderKind::Xxch {
            return Self::seek(b, start + header_size * 8);
        }
        if h.crc_present {
            b.skip(16);
        }
        true
    }

    pub(crate) fn scale(index: &mut isize, book: usize, b: &mut MsbBits<'_>) -> Option<i32> {
        let books = DtsCodebooks::get();
        let table: &[i32] = if book > 5 {
            &tables::SCALE7
        } else {
            &tables::SCALE6
        };
        if book < 5 {
            *index += books.scale[book].decode(b) as isize;
        } else {
            *index = b.int(book + 1) as isize;
        }
        if *index >= 0 && (*index as usize) < table.len() {
            Some(table[*index as usize])
        } else {
            None
        }
    }

    pub(crate) fn joint_scale(book: usize, b: &mut MsbBits<'_>) -> Option<i32> {
        let books = DtsCodebooks::get();
        let idx = if book < 5 {
            books.scale[book].decode(b) as isize
        } else {
            b.int(book + 1) as isize
        } + 64;
        if idx >= 0 && (idx as usize) < tables::JOINT_SCALE.len() {
            Some(tables::JOINT_SCALE[idx as usize])
        } else {
            None
        }
    }

    pub(crate) fn parse_joint_scales(
        &mut self,
        channels: std::ops::Range<usize>,
        b: &mut MsbBits<'_>,
    ) -> bool {
        for ch in channels.clone() {
            if self.joint_index[ch] > 0 {
                self.joint_book[ch] = b.int(3);
                if self.joint_book[ch] == 7 {
                    return false;
                }
            }
        }
        for ch in channels {
            if self.joint_index[ch] > 0 {
                let source = self.joint_index[ch] - 1;
                let end = self.subband_count[ch].max(self.subband_count[source]);
                for band in self.subband_count[ch]..end {
                    let Some(s) = Self::joint_scale(self.joint_book[ch], b) else {
                        return false;
                    };
                    self.joint_scales[ch * Self::X96_BANDS + band] = s;
                }
            }
        }
        true
    }

    fn parse_subframe_header(
        &mut self,
        h: &DtsCoreHeader,
        sf: usize,
        kind: HeaderKind,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        if b.bits_left() < 0 {
            return false;
        }
        let books = DtsCodebooks::get();
        if kind == HeaderKind::Core {
            self.subsubframes[sf] = b.int(2) + 1;
            b.skip(3); // PSC
        }
        for ch in base..self.primary_channels {
            for band in 0..self.subband_count[ch] {
                self.prediction_mode[ch * Self::X96_BANDS + band] = b.bit();
            }
        }
        for ch in base..self.primary_channels {
            for band in 0..self.subband_count[ch] {
                if self.prediction_mode[ch * Self::X96_BANDS + band] {
                    self.prediction_vector[ch * Self::X96_BANDS + band] = b.int(12);
                }
            }
        }
        for ch in base..self.primary_channels {
            let book = self.bit_allocation_book[ch];
            for band in 0..self.vq_start[ch].min(Self::X96_BANDS) {
                let abits = if book < 5 {
                    books.bit_allocation[book].decode(b)
                } else {
                    b.read(book - 1) as i32
                };
                if !(0..=26).contains(&abits) {
                    return false;
                }
                self.bit_allocation[ch * Self::X96_BANDS + band] = abits as usize;
            }
        }
        for ch in base..self.primary_channels {
            let row = Self::transition_index(sf, ch, 0);
            for band in 0..Self::BANDS {
                self.transition_mode[row + band] = 0;
            }
            if self.subsubframes[sf] <= 1 {
                continue;
            }
            let book = &books.transient[self.transition_book[ch]];
            for band in 0..self.vq_start[ch].min(Self::BANDS) {
                if self.bit_allocation[ch * Self::X96_BANDS + band] > 0 {
                    self.transition_mode[row + band] = book.decode(b).max(0) as usize;
                }
            }
        }
        for ch in base..self.primary_channels {
            let book = self.scale_book[ch];
            let row = ch * Self::X96_BANDS;
            let mut index = 0isize;
            for band in 0..self.vq_start[ch] {
                if self.bit_allocation[row + band] == 0 {
                    self.scale_factors[row + band * 2] = 0;
                    continue;
                }
                let Some(s0) = Self::scale(&mut index, book, b) else {
                    return false;
                };
                self.scale_factors[row + band * 2] = s0;
                if self.transition_mode[Self::transition_index(sf, ch, band)] > 0 {
                    let Some(s1) = Self::scale(&mut index, book, b) else {
                        return false;
                    };
                    self.scale_factors[row + band * 2 + 1] = s1;
                }
            }
            let end_vq = self.vq_start[ch].max(self.subband_count[ch]);
            for band in self.vq_start[ch]..end_vq {
                let Some(s0) = Self::scale(&mut index, book, b) else {
                    return false;
                };
                self.scale_factors[row + band * 2] = s0;
            }
        }
        if !self.parse_joint_scales(base..self.primary_channels, b) {
            return false;
        }
        if h.dynamic_range && kind == HeaderKind::Core {
            b.skip(8);
        }
        if h.crc_present {
            b.skip(16);
        }
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn parse_subframe_audio(
        &mut self,
        h: &DtsCoreHeader,
        sf: usize,
        kind: HeaderKind,
        base: usize,
        position: &mut usize,
        lfe_position: &mut usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        let samples = self.subsubframes[sf] * 8;
        if *position + samples > h.blocks || b.bits_left() < 0 {
            return false;
        }

        // High-frequency VQ subbands.
        for ch in base..self.primary_channels {
            let end = self.vq_start[ch].max(self.subband_count[ch]);
            for band in self.vq_start[ch]..end {
                let vector = b.int(10) * 32;
                let scale = self.scale_factors[ch * Self::X96_BANDS + band * 2] as i64;
                let o = Self::index(ch, band) + *position;
                for j in 0..samples {
                    self.subband[o + j] = fixed::clip23_64(
                        ((tables::HIGH_FREQ_VQ[vector + j] as i64) * scale + 8) >> 4,
                    );
                }
            }
        }

        // LFE: decimated 8-bit samples and their scale (step 0.035 in Q27).
        if h.lfe_flag > 0 && kind == HeaderKind::Core {
            let count = 2 * h.lfe_flag * self.subsubframes[sf];
            if *lfe_position + count > self.lfe_samples.len() {
                return false;
            }
            for i in 0..count {
                self.lfe_samples[*lfe_position + i] = b.read_signed(8);
            }
            let scale_index = b.int(8);
            if scale_index >= tables::SCALE7.len() {
                return false;
            }
            let step = fixed::mul(4_697_620, tables::SCALE7[scale_index], 23) as i64;
            for i in *lfe_position..(*lfe_position + count) {
                self.lfe_samples[i] = fixed::clip23_64(((self.lfe_samples[i] as i64) * step) >> 4);
            }
            *lfe_position += count;
        }

        // Subsubframes: dequantized samples.
        let steps: &[i32] = if h.rate_index == 31 {
            &tables::STEP_LOSSLESS
        } else {
            &tables::STEP_LOSSY
        };
        let mut o = *position;
        for ssf in 0..self.subsubframes[sf] {
            for ch in base..self.primary_channels {
                if b.bits_left() < 0 {
                    return false;
                }
                let row = ch * Self::X96_BANDS;
                for band in 0..self.vq_start[ch] {
                    let abits = self.bit_allocation[row + band];
                    let Some(huffman) = self.extract(abits, ch, b) else {
                        return false;
                    };
                    let t = self.transition_mode[Self::transition_index(sf, ch, band)];
                    let mut scale =
                        self.scale_factors[row + band * 2 + usize::from(t != 0 && ssf >= t)];
                    if huffman {
                        scale = fixed::clip23_64(
                            (self.scale_adjust[ch * 10 + abits - 1] * scale as i64) >> 22,
                        );
                    }
                    let at = Self::index(ch, band) + o;
                    Self::dequantize(
                        &self.quantized,
                        steps[abits],
                        scale,
                        &mut self.subband,
                        at,
                        false,
                    );
                }
            }
            if (ssf == self.subsubframes[sf] - 1 || h.sync_every_subsubframe)
                && b.read(16) != 0xFFFF
            {
                return false;
            }
            o += 8;
        }

        // Inverse ADPCM, then joint subbands.
        for ch in base..self.primary_channels {
            for band in 0..self.subband_count[ch] {
                if self.prediction_mode[ch * Self::X96_BANDS + band] {
                    let at = Self::index(ch, band) + *position;
                    let vector = self.prediction_vector[ch * Self::X96_BANDS + band];
                    Self::inverse_adpcm(&mut self.subband, at, samples, vector);
                }
            }
        }
        for ch in base..self.primary_channels {
            if self.joint_index[ch] > 0 {
                let source = self.joint_index[ch] - 1;
                let end = self.subband_count[ch].max(self.subband_count[source]);
                for band in self.subband_count[ch]..end {
                    let to = Self::index(ch, band) + *position;
                    let from = Self::index(source, band) + *position;
                    let scale = self.joint_scales[ch * Self::X96_BANDS + band];
                    Self::joint(&mut self.subband, to, from, samples, scale);
                }
            }
        }
        *position = o;
        true
    }

    pub(crate) fn extract(&mut self, abits: usize, ch: usize, b: &mut MsbBits<'_>) -> Option<bool> {
        if abits == 0 {
            self.quantized.fill(0);
            return Some(false);
        }
        if abits <= 10 {
            let books = DtsCodebooks::get();
            let qbooks = &books.quant[abits];
            let select = self.quant_book[ch * 10 + abits - 1];
            if select < qbooks.len() {
                let book = &qbooks[select];
                for m in 0..8 {
                    self.quantized[m] = book.decode(b);
                }
                return Some(true);
            }
            if abits <= 7 {
                return if self.block_code(abits, b) {
                    Some(false)
                } else {
                    None
                };
            }
        }
        for m in 0..8 {
            self.quantized[m] = b.read_signed(abits - 3);
        }
        Some(false)
    }

    pub(crate) fn block_code(&mut self, abits: usize, b: &mut MsbBits<'_>) -> bool {
        let levels = DtsCodebooks::BLOCK_LEVELS[abits];
        let half = (levels - 1) / 2;
        let bits = DtsCodebooks::BLOCK_BITS[abits];
        let mut rest = 0i32;
        for block in 0..2 {
            let mut code = b.read(bits) as i32;
            for m in 0..4 {
                self.quantized[block * 4 + m] = code % levels - half;
                code /= levels;
            }
            rest |= code;
        }
        rest == 0
    }

    pub(crate) fn dequantize(
        quantized: &[i32; 8],
        step: i32,
        scale: i32,
        buffer: &mut [i32],
        at: usize,
        residual: bool,
    ) {
        let mut step_scale = (step as i64) * (scale as i64);
        let mut shift = 0isize;
        if step_scale > (1i64 << 23) {
            let shifted = (step_scale >> 23) as u64;
            shift = (64 - shifted.leading_zeros()) as isize;
            step_scale >>= shift;
        }
        for m in 0..8 {
            let v = fixed::clip23_64(fixed::norm((quantized[m] as i64) * step_scale, 22 - shift));
            if residual {
                buffer[at + m] = buffer[at + m].wrapping_add(v);
            } else {
                buffer[at + m] = v;
            }
        }
    }

    pub(crate) fn inverse_adpcm(buffer: &mut [i32], o: usize, count: usize, vector: usize) {
        let v = vector * 4;
        let k0 = tables::ADPCM_VQ[v] as i64;
        let k1 = tables::ADPCM_VQ[v + 1] as i64;
        let k2 = tables::ADPCM_VQ[v + 2] as i64;
        let k3 = tables::ADPCM_VQ[v + 3] as i64;
        for m in o..(o + count) {
            let p = k0 * buffer[m - 1] as i64
                + k1 * buffer[m - 2] as i64
                + k2 * buffer[m - 3] as i64
                + k3 * buffer[m - 4] as i64;
            let pred = fixed::clip23_64(fixed::norm(p, 13));
            buffer[m] = fixed::clip23(buffer[m].wrapping_add(pred));
        }
    }

    pub(crate) fn joint(buffer: &mut [i32], to: usize, from: usize, count: usize, scale: i32) {
        for m in 0..count {
            buffer[to + m] = fixed::clip23(fixed::mul(buffer[from + m], scale, 17));
        }
    }

    fn position_of_channel(&self, ch: usize) -> Option<usize> {
        let h = self.header.as_ref()?;
        let core = dts_speaker_mask::core(h.amode);
        if ch < core.len() {
            let position = core[ch];
            if !self.extensions.any(Extensions::ANY_XXCH) {
                return Some(position);
            }
            if ((self.xxch.core_mask >> position) & 1) == 1 {
                return Some(position);
            }
            if position == dts_speaker_mask::LEFT_SURROUND
                && ((self.xxch.core_mask >> dts_speaker_mask::LEFT_SIDE) & 1) == 1
            {
                return Some(dts_speaker_mask::LEFT_SIDE);
            }
            if position == dts_speaker_mask::RIGHT_SURROUND
                && ((self.xxch.core_mask >> dts_speaker_mask::RIGHT_SIDE) & 1) == 1
            {
                return Some(dts_speaker_mask::RIGHT_SIDE);
            }
            return None;
        }
        if self.extensions.contains(Extensions::XCH) && ch == core.len() {
            return Some(dts_speaker_mask::CENTER_SURROUND);
        }
        if self.extensions.any(Extensions::ANY_XXCH) {
            let mut k = core.len();
            let end = self.xxch.mask_bits.max(dts_speaker_mask::CENTER_SURROUND);
            for position in dts_speaker_mask::CENTER_SURROUND..end {
                if ((self.xxch.speaker_mask >> position) & 1) == 1 {
                    if k == ch {
                        return Some(position);
                    }
                    k += 1;
                }
            }
        }
        None
    }

    pub fn synthesize(&mut self, mode: X96Synthesis) -> Option<usize> {
        let h = self.header.as_ref()?.clone();
        let mut wide = mode == X96Synthesis::Wide;
        let mut x96_channels = 0usize;
        if mode == X96Synthesis::Auto && self.extensions.any(Extensions::ANY_X96) {
            wide = true;
            x96_channels = self.x96.channels;
        }
        if wide != self.wide_filter {
            self.wide_filter = wide;
            let bands = if wide { 64 } else { 32 };
            self.synthesis = (0..Self::MAX_CHANNELS)
                .map(|_| DtsSynthesis::new(bands))
                .collect();
            self.lfe_upsample_last = 0;
        }
        let count = h.samples() << usize::from(wide);
        for bit in 0..32 {
            if ((self.mask >> bit) & 1) == 1 && self.output[bit].len() != count {
                self.output[bit].resize(count, 0);
            }
        }
        let window: &[i32] = if wide {
            &tables::QMF64
        } else if h.perfect_filter {
            &tables::QMF_PERFECT
        } else {
            &tables::QMF_NON_PERFECT
        };
        for ch in 0..self.primary_channels {
            let pos = self.position_of_channel(ch)?;
            if ((self.mask >> pos) & 1) != 1 {
                return None;
            }
            self.synthesize_channel(ch, pos, h.blocks, ch < x96_channels, window);
        }
        if h.lfe {
            self.interpolate_lfe(&h, wide);
        }
        self.frames = count;
        self.output_rate = h.sample_rate << u32::from(wide);
        Some(count)
    }

    fn synthesize_channel(
        &mut self,
        ch: usize,
        position: usize,
        blocks: usize,
        high: bool,
        window: &[i32],
    ) {
        let n = self.synthesis[ch].bands;
        let mut input = [0i32; 64];
        for j in 0..blocks {
            for (i, slot) in input[..32].iter_mut().enumerate() {
                *slot = self.subband[Self::index(ch, i) + j];
            }
            if high {
                for (i, slot) in input[..32].iter_mut().enumerate() {
                    *slot = slot.wrapping_add(self.x96_subband[Self::x96_index(ch, i) + j]);
                }
                for (i, slot) in input[32..64].iter_mut().enumerate() {
                    *slot = self.x96_subband[Self::x96_index(ch, 32 + i) + j];
                }
            }
            self.synthesis[ch].run(&input, window, &mut self.output[position][j * n..(j + 1) * n]);
        }
    }

    fn interpolate_lfe(&mut self, h: &DtsCoreHeader, wide: bool) {
        let factor = if h.lfe_flag == 2 { 64 } else { 128 };
        let decimated = h.blocks * 32 / factor;
        let produced = h.samples();
        let history = Self::LFE_HISTORY;
        let f: &[i32] = if h.lfe_flag == 2 {
            &tables::LFE
        } else {
            &tables::LFE128
        };
        unsafe {
            dovo_dts_lfe_interpolate(
                self.lfe_samples.as_ptr(),
                history as i32,
                decimated as i32,
                f.as_ptr(),
                factor as i32,
                self.lfe_scratch.as_mut_ptr(),
            );
        }
        for k in (0..history).rev() {
            self.lfe_samples[k] = self.lfe_samples[decimated + k];
        }
        let bit = dts_speaker_mask::LFE;
        let out = &mut self.output[bit];
        if wide {
            let t0 = tables::LFE_UPSAMPLE[0] as i64;
            let t1 = tables::LFE_UPSAMPLE[1] as i64;
            let mut previous = self.lfe_upsample_last;
            let n = produced.min(out.len() / 2);
            for i in 0..n {
                let s = self.lfe_scratch[i];
                out[2 * i] = fixed::clip23_64(fixed::norm(t0 * s as i64 + t1 * previous as i64, 23));
                out[2 * i + 1] =
                    fixed::clip23_64(fixed::norm(t1 * s as i64 + t0 * previous as i64, 23));
                previous = s;
            }
            self.lfe_upsample_last = previous;
        } else {
            let n = produced.min(out.len());
            out[..n].copy_from_slice(&self.lfe_scratch[..n]);
        }
    }

    pub fn finish_playback(&mut self) {
        let Some(h) = self.header.as_ref().cloned() else {
            return;
        };
        let n = self.frames;
        if h.extended_surround && self.extensions.contains(Extensions::XCH) && h.amode >= 8 {
            let cs = dts_speaker_mask::CENTER_SURROUND;
            let ls = dts_speaker_mask::LEFT_SURROUND;
            let rs = dts_speaker_mask::RIGHT_SURROUND;
            for i in 0..n {
                let v = fixed::mul(self.output[cs][i], 5_931_520, 23);
                self.output[ls][i] = self.output[ls][i].wrapping_sub(v);
                self.output[rs][i] = self.output[rs][i].wrapping_sub(v);
            }
        }
        if self.extensions.any(Extensions::ANY_XXCH) && self.xxch.downmix_embedded {
            let inverse = self.xxch.scale_inverse;
            for bit in 0..self.xxch.mask_bits {
                if ((self.xxch.core_mask >> bit) & 1) == 1 {
                    for i in 0..n {
                        self.output[bit][i] = fixed::mul(self.output[bit][i], inverse, 16);
                    }
                }
            }
            let mut k = 0usize;
            let base = DtsCoreHeader::AMODE_CHANNELS[h.amode];
            for ch in base..self.primary_channels {
                let Some(source) = self.position_of_channel(ch) else {
                    return;
                };
                let feed = self.output[source].clone();
                for bit in 0..self.xxch.mask_bits {
                    if ((self.xxch.downmix_mask[ch - base] >> bit) & 1) == 1 {
                        if k >= self.xxch.coefficients.len() {
                            return;
                        }
                        let coefficient = fixed::mul(self.xxch.coefficients[k], inverse, 16);
                        k += 1;
                        if coefficient == 0 {
                            continue;
                        }
                        for (dst, &src) in self.output[bit][..n].iter_mut().zip(feed[..n].iter()) {
                            *dst = dst.wrapping_sub(fixed::mul(src, coefficient, 15));
                        }
                    }
                }
            }
        }
        if !self.extensions.any(Extensions::EXTRA_CHANNELS) {
            if (h.front_sum_difference && h.amode > 0) || h.amode == 3 {
                self.butterfly(dts_speaker_mask::LEFT, dts_speaker_mask::RIGHT);
            }
            if h.surround_sum_difference && h.amode >= 8 {
                self.butterfly(
                    dts_speaker_mask::LEFT_SURROUND,
                    dts_speaker_mask::RIGHT_SURROUND,
                );
            }
        }
    }

    fn butterfly(&mut self, x: usize, y: usize) {
        if ((self.mask >> x) & 1) != 1 || ((self.mask >> y) & 1) != 1 {
            return;
        }
        for i in 0..self.frames {
            let a = self.output[x][i];
            let b = self.output[y][i];
            self.output[x][i] = a.wrapping_add(b);
            self.output[y][i] = a.wrapping_sub(b);
        }
    }

    pub fn interleave(&mut self) {
        let positions = dts_speaker_mask::positions(self.mask);
        let width = positions.len();
        let needed = self.frames * width;
        if self.pcm.len() != needed {
            self.pcm.resize(needed, 0.0);
        }
        let scale = 1.0f32 / 8_388_608.0f32;
        for (c, &position) in positions.iter().enumerate() {
            let samples = &self.output[position];
            let count = self.frames.min(samples.len());
            for (i, &sample) in samples[..count].iter().enumerate() {
                self.pcm[i * width + c] = fixed::clip23(sample) as f32 * scale;
            }
        }
    }
}
