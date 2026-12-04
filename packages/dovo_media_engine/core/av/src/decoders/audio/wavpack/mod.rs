//! WavPack (`A_WAVPACK4`) v4 & v5 lossless, hybrid-lossy, float32, and DSD software audio decoder.
//!
//! Accepts both standalone `.wv` frame packets (one or more concatenated `wvpk` blocks covering a
//! mono, stereo, or multichannel sequence) and Matroska `A_WAVPACK4` stripped packets (single-block
//! and multi-block multichannel framing).

mod bits;
mod decorr;
mod dsd;
mod entropy;
mod fixup;

use dovo_base::io;
use dovo_base::samples::speakers;
use crate::decoders::audio::AudioDecoder;
use crate::types::Track;

use dovo_base::bits::LsbBits;
use decorr::{DecorrPass, MAX_PASSES};
use dsd::DsdPcmStage;
use entropy::EntropyState;
use fixup::{FloatInfo, Int32Info, WvxStream};

// MARK: - WavPack Format Constants (shared with `containers::wavpack`)

pub(crate) const MIN_STREAM_VERSION: u16 = 0x0402;
pub(crate) const MAX_STREAM_VERSION: u16 = 0x0410;
pub(crate) const MAX_BLOCK_SAMPLES: u32 = 1 << 20;

/// Header `flags` bit masks.
pub(crate) const BYTES_STORED_MASK: u32 = 0x0000_0003;
pub(crate) const MONO_FLAG: u32 = 0x0000_0004;
pub(crate) const HYBRID_FLAG: u32 = 0x0000_0008;
pub(crate) const JOINT_STEREO: u32 = 0x0000_0010;
pub(crate) const FLOAT_DATA: u32 = 0x0000_0080;
pub(crate) const INT32_DATA: u32 = 0x0000_0100;
pub(crate) const HYBRID_BITRATE: u32 = 0x0000_0200;
pub(crate) const HYBRID_BALANCE: u32 = 0x0000_0400;
pub(crate) const INITIAL_BLOCK: u32 = 0x0000_0800;
pub(crate) const FINAL_BLOCK: u32 = 0x0000_1000;
pub(crate) const SHIFT_LSB: u32 = 13;
pub(crate) const SHIFT_MASK: u32 = 0x1f << SHIFT_LSB;
pub(crate) const SRATE_LSB: u32 = 23;
pub(crate) const SRATE_MASK: u32 = 0x0f << SRATE_LSB;
pub(crate) const FALSE_STEREO: u32 = 0x4000_0000;
pub(crate) const DSD_FLAG: u32 = 0x8000_0000;
pub(crate) const MONO_DATA: u32 = MONO_FLAG | FALSE_STEREO;

/// Sub-block metadata IDs.
pub(crate) const ID_UNIQUE_MASK: u8 = 0x3f;
pub(crate) const ID_OPTIONAL_DATA: u8 = 0x20;
pub(crate) const ID_ODD_SIZE: u8 = 0x40;
pub(crate) const ID_LARGE: u8 = 0x80;

pub(crate) const ID_DUMMY: u8 = 0x00;
pub(crate) const ID_DECORR_TERMS: u8 = 0x02;
pub(crate) const ID_DECORR_WEIGHTS: u8 = 0x03;
pub(crate) const ID_DECORR_SAMPLES: u8 = 0x04;
pub(crate) const ID_ENTROPY_VARS: u8 = 0x05;
pub(crate) const ID_HYBRID_PROFILE: u8 = 0x06;
pub(crate) const ID_SHAPING_WEIGHTS: u8 = 0x07;
pub(crate) const ID_FLOAT_INFO: u8 = 0x08;
pub(crate) const ID_INT32_INFO: u8 = 0x09;
pub(crate) const ID_WV_BITSTREAM: u8 = 0x0a;
pub(crate) const ID_WVC_BITSTREAM: u8 = 0x0b;
pub(crate) const ID_WVX_BITSTREAM: u8 = 0x0c;
pub(crate) const ID_CHANNEL_INFO: u8 = 0x0d;
pub(crate) const ID_DSD_BLOCK: u8 = 0x0e;
pub(crate) const ID_SAMPLE_RATE: u8 = ID_OPTIONAL_DATA | 0x07;
pub(crate) const ID_WVX_NEW_BITSTREAM: u8 = ID_OPTIONAL_DATA | ID_WVX_BITSTREAM;

/// Standard WavPack sampling rate table indexed by `(flags & SRATE_MASK) >> SRATE_LSB`.
pub(crate) const SAMPLE_RATES: [u32; 15] = [
    6_000, 8_000, 9_600, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 64_000,
    88_200, 96_000, 192_000,
];

/// Parsed 32-byte `wvpk` block header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct BlockHeader {
    pub ck_size: u32,
    pub version: u16,
    pub total_samples: Option<u64>,
    pub block_index: u64,
    pub block_samples: u32,
    pub flags: u32,
    pub crc: u32,
}

impl BlockHeader {
    /// Parses a 32-byte little-endian `wvpk` header.
    pub fn parse(b: &[u8]) -> Option<Self> {
        if b.len() < 32 || &b[0..4] != b"wvpk" {
            return None;
        }
        let ck_size = io::u32_le(b, 4);
        let version = io::u16_le(b, 8);
        if !(24..=(32 << 20)).contains(&ck_size) || !(MIN_STREAM_VERSION..=MAX_STREAM_VERSION).contains(&version) {
            return None;
        }
        let block_index_u8 = b[10] as u64;
        let total_samples_u8 = b[11] as u64;
        let total_lo = io::u32_le(b, 12);
        let total_samples = if total_lo == u32::MAX {
            None
        } else {
            Some((total_lo as u64) + (total_samples_u8 << 32) - total_samples_u8)
        };
        let block_index = (io::u32_le(b, 16) as u64) | (block_index_u8 << 32);
        let block_samples = io::u32_le(b, 20);
        let flags = io::u32_le(b, 24);
        let crc = io::u32_le(b, 28);
        if (flags & MONO_DATA) == MONO_DATA {
            return None;
        }
        Some(Self {
            ck_size,
            version,
            total_samples,
            block_index,
            block_samples,
            flags,
            crc,
        })
    }

    /// Total byte length of this block including the 8-byte chunk prefix (`ck_size + 8`).
    #[inline]
    pub fn total_bytes(&self) -> usize {
        self.ck_size as usize + 8
    }

    /// Sampling rate from the header's 4-bit table index, or `None` when custom (`15`).
    #[inline]
    pub fn header_sample_rate(&self) -> Option<u32> {
        let idx = ((self.flags & SRATE_MASK) >> SRATE_LSB) as usize;
        SAMPLE_RATES.get(idx).copied()
    }

    /// Output channels contributed by this block (`1` for mono, `2` for stereo/false-stereo).
    #[inline]
    pub fn block_channels(&self) -> usize {
        if (self.flags & MONO_FLAG) != 0 { 1 } else { 2 }
    }

    /// Effective bit depth per sample for PCM blocks.
    #[inline]
    pub fn bits_per_sample(&self) -> u32 {
        let bytes = (self.flags & BYTES_STORED_MASK) + 1;
        let shift = (self.flags & SHIFT_MASK) >> SHIFT_LSB;
        (bytes * 8).saturating_sub(shift).max(1)
    }
}

/// Iterator over WavPack metadata sub-blocks within a block payload.
pub(crate) struct SubBlockIter<'a> {
    data: &'a [u8],
    pos: usize,
    pub failed: bool,
}

impl<'a> SubBlockIter<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0, failed: false }
    }
}

impl<'a> Iterator for SubBlockIter<'a> {
    type Item = (u8, &'a [u8]);

    fn next(&mut self) -> Option<Self::Item> {
        if self.pos >= self.data.len() {
            return None;
        }
        if self.data.len() - self.pos < 2 {
            self.failed = true;
            self.pos = self.data.len();
            return None;
        }
        let raw_id = self.data[self.pos];
        let id = raw_id & ID_UNIQUE_MASK;
        let odd = (raw_id & ID_ODD_SIZE) != 0;
        let large = (raw_id & ID_LARGE) != 0;

        let words = if large {
            if self.data.len() - self.pos < 4 {
                self.failed = true;
                self.pos = self.data.len();
                return None;
            }
            let w = (self.data[self.pos + 1] as usize)
                | ((self.data[self.pos + 2] as usize) << 8)
                | ((self.data[self.pos + 3] as usize) << 16);
            self.pos += 4;
            w
        } else {
            let w = self.data[self.pos + 1] as usize;
            self.pos += 2;
            w
        };

        let Some(padded_len) = words.checked_mul(2) else {
            self.failed = true;
            self.pos = self.data.len();
            return None;
        };
        if padded_len > self.data.len() - self.pos || (odd && padded_len == 0) {
            self.failed = true;
            self.pos = self.data.len();
            return None;
        }
        let actual_len = if odd { padded_len - 1 } else { padded_len };
        let payload = &self.data[self.pos..self.pos + actual_len];
        self.pos += padded_len;
        Some((id, payload))
    }
}

/// Parses `ID_CHANNEL_INFO` -> `(num_channels, channel_mask)`.
pub(crate) fn parse_channel_info(data: &[u8]) -> Option<(usize, u32)> {
    let len = data.len();
    if len == 0 || len > 7 {
        return None;
    }
    let (channels, mask) = if len >= 6 {
        let ch = (data[0] as usize | (((data[2] & 0x0f) as usize) << 8)) + 1;
        let max_streams = (data[1] as usize | (((data[2] & 0xf0) as usize) << 4)) + 1;
        if ch < max_streams || ch > max_streams * 2 {
            return None;
        }
        let mut m = (data[3] as u32) | ((data[4] as u32) << 8) | ((data[5] as u32) << 16);
        if len == 7 {
            m |= (data[6] as u32) << 24;
        }
        (ch, m)
    } else {
        let ch = data[0] as usize;
        if ch == 0 {
            return None;
        }
        let mut m = 0u32;
        for (i, &b) in data[1..].iter().enumerate() {
            m |= (b as u32) << (i * 8);
        }
        (ch, m)
    };
    if (mask.count_ones() as usize) > channels {
        return None;
    }
    Some((channels, mask))
}

/// Parses optional `ID_SAMPLE_RATE` (3 or 4 bytes LE).
pub(crate) fn parse_custom_sample_rate(data: &[u8]) -> Option<u32> {
    match data.len() {
        3 => Some((data[0] as u32) | ((data[1] as u32) << 8) | ((data[2] as u32) << 16)),
        4 => Some(
            (data[0] as u32)
                | ((data[1] as u32) << 8)
                | ((data[2] as u32) << 16)
                | (((data[3] & 0x7f) as u32) << 24),
        ),
        _ => None,
    }
}

/// Encodes extended reader metadata into `Track::codec_private`, preserving the 2-byte Matroska
/// version prefix at `0..2`. Byte 4: bit 0 DSD, bit 1 float samples.
pub(crate) fn encode_codec_private(
    version: u16,
    is_dsd: bool,
    is_float: bool,
    dsd_shifter: u8,
    channel_mask: u32,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(10);
    out.extend_from_slice(&version.to_le_bytes());
    out.extend_from_slice(b"WV");
    out.push(u8::from(is_dsd) | u8::from(is_float) << 1);
    out.push(dsd_shifter);
    out.extend_from_slice(&channel_mask.to_le_bytes());
    out
}

/// Parsed configuration from `Track::codec_private`.
struct CodecConfig {
    version: u16,
    is_dsd: bool,
    /// The reader saw integer samples (its metadata says so; Matroska's doesn't).
    is_integer: bool,
    channel_mask: u32,
}

fn parse_codec_private(track: &Track) -> CodecConfig {
    let mut cfg = CodecConfig {
        version: 0x0407,
        is_dsd: track.bit_depth == Some(1),
        is_integer: false,
        channel_mask: 0,
    };
    if let Some(cp) = track.codec_private.as_deref() {
        if cp.len() >= 2 {
            let v = io::u16_le(cp, 0);
            if (MIN_STREAM_VERSION..=MAX_STREAM_VERSION).contains(&v) {
                cfg.version = v;
            }
        }
        if cp.len() >= 10 && &cp[2..4] == b"WV" {
            cfg.is_dsd = (cp[4] & 1) != 0;
            cfg.is_integer = (cp[4] & 3) == 0;
            cfg.channel_mask = io::u32_le(cp, 6);
        }
    }
    cfg
}

/// One WavPack sub-stream block extracted from either a `.wv` packet or a Matroska packet.
struct RawBlock<'a> {
    version: u16,
    block_samples: u32,
    flags: u32,
    crc: u32,
    subblocks: &'a [u8],
}

/// Extracts all sub-stream blocks from one compressed packet (standalone `.wv` or Matroska).
fn extract_blocks<'a>(packet: &'a [u8], default_version: u16, out: &mut Vec<RawBlock<'a>>) -> bool {
    out.clear();
    if packet.len() >= 32 && &packet[0..4] == b"wvpk" {
        let mut pos = 0usize;
        while pos + 32 <= packet.len() {
            let Some(hdr) = BlockHeader::parse(&packet[pos..]) else {
                return false;
            };
            let total = hdr.total_bytes();
            if total > packet.len() - pos {
                return false;
            }
            if hdr.block_samples > 0 {
                if hdr.block_samples > MAX_BLOCK_SAMPLES {
                    return false;
                }
                out.push(RawBlock {
                    version: hdr.version,
                    block_samples: hdr.block_samples,
                    flags: hdr.flags,
                    crc: hdr.crc,
                    subblocks: &packet[pos + 32..pos + total],
                });
            }
            pos += total;
            if hdr.block_samples > 0 && (hdr.flags & FINAL_BLOCK) != 0 {
                break;
            }
        }
        return !out.is_empty();
    }

    // Matroska `A_WAVPACK4` stripped packet format.
    if packet.len() < 12 {
        return false;
    }
    let block_samples = io::u32_le(packet, 0);
    if block_samples == 0 || block_samples > MAX_BLOCK_SAMPLES {
        return false;
    }
    let first_flags = io::u32_le(packet, 4);
    let first_crc = io::u32_le(packet, 8);
    if (first_flags & MONO_DATA) == MONO_DATA {
        return false;
    }

    if (first_flags & INITIAL_BLOCK) != 0 && (first_flags & FINAL_BLOCK) != 0 {
        // Single-block Matroska packet: [block_samples, flags, crc, subblocks...].
        out.push(RawBlock {
            version: default_version,
            block_samples,
            flags: first_flags,
            crc: first_crc,
            subblocks: &packet[12..],
        });
        return true;
    }

    // Multi-block multichannel Matroska packet:
    // [block_samples, (flags, crc, blocksize, subblocks...)...].
    let mut pos = 4usize;
    while pos + 12 <= packet.len() {
        let flags = io::u32_le(packet, pos);
        let crc = io::u32_le(packet, pos + 4);
        let sub_len = io::u32_le(packet, pos + 8) as usize;
        pos += 12;
        if (flags & MONO_DATA) == MONO_DATA || sub_len > packet.len() - pos {
            return false;
        }
        out.push(RawBlock {
            version: default_version,
            block_samples,
            flags,
            crc,
            subblocks: &packet[pos..pos + sub_len],
        });
        pos += sub_len;
        if (flags & FINAL_BLOCK) != 0 {
            break;
        }
    }
    !out.is_empty()
}

/// Resolves CoreAudio speaker labels from a WAVE channel mask or standard channel count.
fn resolve_speakers(mask: u32, channels: usize) -> Option<Vec<u32>> {
    if channels == 0 || channels > 256 {
        return None;
    }
    if mask != 0
        && let Some(sp) = speakers::wave(mask, channels)
    {
        return Some(sp);
    }
    if let Some(sp) = speakers::wave_default(channels) {
        return Some(sp);
    }
    Some(vec![0u32; channels])
}

/// WavPack (`A_WAVPACK4`) software audio decoder: interleaved `f32` PCM, or integers for
/// integer streams.
pub struct WavPackDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    default_version: u16,
    dsd_stage: Option<DsdPcmStage>,
    /// Scratch buffer for decoding one PCM sub-stream block (`block_samples * 1 or 2`).
    block_i32: Vec<i32>,
    /// Scratch buffer for decoding one DSD sub-stream block.
    block_dsd: Vec<u8>,
    /// Interleaved multi-channel DSD bytes before decimation.
    frame_dsd: Vec<u8>,
    /// Final interleaved `f32` PCM output returned to the caller.
    pcm: Vec<f32>,
    /// Interleaved raw samples of a PCM frame (`decode_i32`'s output).
    ints: Vec<i32>,
    /// The block flags of each output channel of the last PCM frame.
    channel_flags: Vec<u32>,
    /// The stored width of an integer stream (the reader's metadata says integer); None otherwise.
    integer_bits: Option<u32>,
}

impl WavPackDecoder {
    fn new(track: &Track) -> Option<Self> {
        if track.unsupported_encoding || track.codec_id != "A_WAVPACK4" {
            return None;
        }
        if !track.sample_rate.is_finite() || track.sample_rate <= 0.0 || track.sample_rate > 100_000_000.0 {
            return None;
        }
        let channels = usize::try_from(track.channels).ok()?;
        let cfg = parse_codec_private(track);
        let sp = resolve_speakers(cfg.channel_mask, channels)?;

        let (dsd_stage, output_rate) = if cfg.is_dsd {
            let stage = DsdPcmStage::new(track.sample_rate, channels)?;
            let rate = stage.output_rate();
            (Some(stage), rate)
        } else {
            (None, track.sample_rate)
        };

        Some(Self {
            sample_rate: output_rate,
            channels,
            speakers: sp,
            default_version: cfg.version,
            dsd_stage,
            block_i32: Vec::new(),
            block_dsd: Vec::new(),
            frame_dsd: Vec::new(),
            pcm: Vec::new(),
            ints: Vec::new(),
            channel_flags: Vec::new(),
            integer_bits: (cfg.is_integer && !cfg.is_dsd)
                .then(|| track.bit_depth.map(|b| (b.clamp(1, 32) as u32).div_ceil(8) * 8))
                .flatten(),
        })
    }

    /// Decodes a single PCM sub-stream block into `self.block_i32` (`block_samples * coded_ch`).
    fn decode_pcm_block(&mut self, blk: &RawBlock<'_>) -> Option<usize> {
        let mono_data = (blk.flags & MONO_DATA) != 0;
        let coded_ch = if mono_data { 1usize } else { 2usize };
        let samples = blk.block_samples as usize;
        let total = samples.checked_mul(coded_ch)?;

        let mut passes = [DecorrPass::default(); MAX_PASSES];
        let mut num_passes = 0usize;
        let mut entropy = EntropyState::default();
        let mut int32_info: Option<Int32Info> = None;
        let mut float_info: Option<FloatInfo> = None;
        let mut wv_data: Option<&[u8]> = None;
        let mut wvx_stream: Option<WvxStream<'_>> = None;

        let mut iter = SubBlockIter::new(blk.subblocks);
        for (id, payload) in &mut iter {
            match id {
                ID_DUMMY | ID_SHAPING_WEIGHTS | ID_CHANNEL_INFO => {}
                ID_DECORR_TERMS => {
                    num_passes = decorr::parse_terms(payload, mono_data, &mut passes)?;
                }
                ID_DECORR_WEIGHTS => {
                    if !decorr::parse_weights(payload, mono_data, &mut passes, num_passes) {
                        return None;
                    }
                }
                ID_DECORR_SAMPLES => {
                    let hybrid = (blk.flags & HYBRID_FLAG) != 0;
                    if !decorr::parse_samples(
                        payload,
                        blk.version,
                        hybrid,
                        mono_data,
                        &mut passes,
                        num_passes,
                    ) {
                        return None;
                    }
                }
                ID_ENTROPY_VARS => {
                    if !entropy.parse_vars(payload, mono_data) {
                        return None;
                    }
                }
                ID_HYBRID_PROFILE => {
                    if !entropy.parse_hybrid_profile(payload, blk.flags, mono_data) {
                        return None;
                    }
                }
                ID_FLOAT_INFO => {
                    float_info = Some(FloatInfo::parse(payload)?);
                }
                ID_INT32_INFO => {
                    int32_info = Some(Int32Info::parse(payload)?);
                }
                ID_WV_BITSTREAM => {
                    if payload.is_empty() || (payload.len() & 1) != 0 {
                        return None;
                    }
                    wv_data = Some(payload);
                }
                ID_WVC_BITSTREAM => {
                    // Correction-only block cannot be decoded standalone.
                    return None;
                }
                ID_WVX_BITSTREAM | ID_WVX_NEW_BITSTREAM => {
                    let is_new = id == ID_WVX_NEW_BITSTREAM;
                    let is_float = (blk.flags & FLOAT_DATA) != 0;
                    wvx_stream = Some(WvxStream::parse(payload, is_new, is_float)?);
                }
                _ => {
                    if (id & ID_OPTIONAL_DATA) == 0 {
                        return None;
                    }
                }
            }
        }
        if iter.failed {
            return None;
        }

        let wv_bytes = wv_data?;
        let mut bs = LsbBits::new(wv_bytes);
        self.block_i32.resize(total, 0);
        let buf = &mut self.block_i32[..total];

        let ok = if (blk.flags & HYBRID_FLAG) != 0 {
            entropy.decode_hybrid(&mut bs, buf, blk.flags, mono_data)
        } else {
            entropy.decode_lossless(&mut bs, buf, mono_data)
        };
        if !ok {
            return None;
        }

        let crc = if mono_data {
            decorr::run_mono_passes(&mut passes[..num_passes], buf);
            decorr::crc_mono(buf)
        } else {
            decorr::run_stereo_passes(&mut passes[..num_passes], buf);
            decorr::finalize_stereo_and_crc(buf, (blk.flags & JOINT_STEREO) != 0)
        };
        if crc != blk.crc {
            return None;
        }

        if (blk.flags & FLOAT_DATA) != 0 {
            let fi = float_info?;
            if !fixup::fixup_float_samples(buf, fi, wvx_stream) {
                return None;
            }
        } else if !fixup::fixup_int_samples(buf, blk.flags, int32_info, wvx_stream) {
            return None;
        }

        Some(coded_ch)
    }

    /// Decodes a PCM frame's blocks into `self.ints` (interleaved raw samples) and each output
    /// channel's block flags into `self.channel_flags`.
    fn decode_pcm_frame(&mut self, blocks: &[RawBlock<'_>], block_samples: usize) -> Option<()> {
        let stride = self.channels;
        self.ints.resize(block_samples.checked_mul(stride)?, 0);
        self.channel_flags.resize(stride, 0);
        let mut ch_offset = 0usize;
        for blk in blocks {
            if blk.block_samples as usize != block_samples || (blk.flags & DSD_FLAG) != 0 {
                return None;
            }
            let out_ch = if (blk.flags & MONO_FLAG) != 0 { 1usize } else { 2usize };
            if ch_offset + out_ch > stride {
                return None;
            }
            let coded_ch = self.decode_pcm_block(blk)?;
            let duplicate = (blk.flags & FALSE_STEREO) != 0 || coded_ch == 1;
            for k in 0..out_ch {
                self.channel_flags[ch_offset + k] = blk.flags;
                let source = if out_ch == 1 || duplicate { 0 } else { k };
                for s in 0..block_samples {
                    self.ints[s * stride + ch_offset + k] = self.block_i32[s * coded_ch + source];
                }
            }
            ch_offset += out_ch;
        }
        (ch_offset == stride).then_some(())
    }

    /// Decodes a single DSD sub-stream block into `self.block_dsd`.
    /// Returns `(coded_ch, rate_shifter, custom_rate)`.
    fn decode_dsd_subblock(&mut self, blk: &RawBlock<'_>) -> Option<(usize, u8, Option<u32>)> {
        let mono_data = (blk.flags & MONO_DATA) != 0;
        let coded_ch = if mono_data { 1usize } else { 2usize };
        let total = (blk.block_samples as usize).checked_mul(coded_ch)?;

        let mut dsd_payload: Option<&[u8]> = None;
        let mut custom_rate: Option<u32> = None;

        let mut iter = SubBlockIter::new(blk.subblocks);
        for (id, payload) in &mut iter {
            match id {
                ID_DUMMY | ID_CHANNEL_INFO => {}
                ID_DSD_BLOCK => dsd_payload = Some(payload),
                ID_SAMPLE_RATE => custom_rate = parse_custom_sample_rate(payload),
                _ => {
                    if (id & ID_OPTIONAL_DATA) == 0 {
                        return None;
                    }
                }
            }
        }
        if iter.failed {
            return None;
        }

        let payload = dsd_payload?;
        self.block_dsd.resize(total, 0);
        let rate_shifter = dsd::decode_dsd_block(payload, mono_data, blk.crc, &mut self.block_dsd[..total])?;
        Some((coded_ch, rate_shifter, custom_rate))
    }
}

impl AudioDecoder for WavPackDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn pre_roll_ns(&self) -> i64 {
        self.dsd_stage.as_ref().map_or(0, DsdPcmStage::pre_roll_ns)
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let mut blocks = Vec::with_capacity(4);
        if !extract_blocks(packet, self.default_version, &mut blocks) {
            return None;
        }

        let block_samples = blocks[0].block_samples as usize;
        let is_dsd = (blocks[0].flags & DSD_FLAG) != 0;
        let total_out = block_samples.checked_mul(self.channels)?;

        if is_dsd {
            self.frame_dsd.resize(total_out, 0x69);
            let mut ch_offset = 0usize;
            let mut first_shifter = 0u8;
            let mut first_rate = blocks[0]
                .flags
                .checked_shr(SRATE_LSB)
                .and_then(|v| SAMPLE_RATES.get((v & 0x0f) as usize).copied())
                .unwrap_or(44_100);

            for (bi, blk) in blocks.iter().enumerate() {
                if blk.block_samples as usize != block_samples || (blk.flags & DSD_FLAG) == 0 {
                    return None;
                }
                let out_ch = if (blk.flags & MONO_FLAG) != 0 { 1usize } else { 2usize };
                if ch_offset + out_ch > self.channels {
                    return None;
                }
                let (coded_ch, shifter, custom_rate) = self.decode_dsd_subblock(blk)?;
                if bi == 0 {
                    first_shifter = shifter;
                    if let Some(cr) = custom_rate {
                        first_rate = cr;
                    }
                }

                let false_stereo = (blk.flags & FALSE_STEREO) != 0;
                let stride = self.channels;
                if out_ch == 1 {
                    for s in 0..block_samples {
                        self.frame_dsd[s * stride + ch_offset] = self.block_dsd[s];
                    }
                } else if false_stereo || coded_ch == 1 {
                    for s in 0..block_samples {
                        let b = self.block_dsd[s];
                        self.frame_dsd[s * stride + ch_offset] = b;
                        self.frame_dsd[s * stride + ch_offset + 1] = b;
                    }
                } else {
                    for s in 0..block_samples {
                        self.frame_dsd[s * stride + ch_offset] = self.block_dsd[s * 2];
                        self.frame_dsd[s * stride + ch_offset + 1] = self.block_dsd[s * 2 + 1];
                    }
                }
                ch_offset += out_ch;
            }

            if ch_offset != self.channels {
                return None;
            }

            if self.dsd_stage.is_none() {
                let dsd_bit_rate = (first_rate as f64) * (1u64 << first_shifter) as f64 * 8.0;
                self.dsd_stage = DsdPcmStage::new(dsd_bit_rate, self.channels);
                if let Some(ref stage) = self.dsd_stage {
                    self.sample_rate = stage.output_rate();
                }
            }
            let stage = self.dsd_stage.as_mut()?;
            if !stage.decimate(&self.frame_dsd[..total_out], &mut self.pcm) {
                return None;
            }
            return Some(&self.pcm);
        }

        // PCM (integer or 32-bit IEEE float): raw samples first, then as floats.
        self.decode_pcm_frame(&blocks, block_samples)?;
        self.pcm.resize(total_out, 0.0);
        let stride = self.channels;
        for c in 0..stride {
            let flags = self.channel_flags[c];
            let scale = fixup::int_pcm_scale(flags);
            for s in 0..block_samples {
                self.pcm[s * stride + c] = fixup::sample_to_f32(self.ints[s * stride + c], flags, scale);
            }
        }
        Some(&self.pcm[..total_out])
    }

    fn integer_bits(&self) -> Option<u32> {
        self.integer_bits
    }

    /// Integer streams' samples right-justified at the stream's stored width.
    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        let bits = self.integer_bits?;
        let mut blocks = Vec::with_capacity(4);
        if !extract_blocks(packet, self.default_version, &mut blocks) {
            return None;
        }
        let block_samples = blocks[0].block_samples as usize;
        if blocks.iter().any(|b| b.flags & (DSD_FLAG | FLOAT_DATA) != 0) {
            return None;
        }
        self.decode_pcm_frame(&blocks, block_samples)?;
        let stride = self.channels;
        for c in 0..stride {
            let stored = ((self.channel_flags[c] & BYTES_STORED_MASK) + 1) * 8;
            if stored < bits {
                let shift = bits - stored;
                for s in 0..block_samples {
                    self.ints[s * stride + c] <<= shift;
                }
            }
        }
        Some(&self.ints[..block_samples * stride])
    }

    fn reset(&mut self) {
        if let Some(ref mut stage) = self.dsd_stage {
            stage.reset();
        }
    }
}

/// Opens a WavPack (`"A_WAVPACK4"`) audio decoder for `track`.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    WavPackDecoder::new(track).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

#[cfg(test)]
mod tests {
    use std::f64::consts::PI;

    use dovo_base::samples::speakers::speaker;
    use super::*;
    use crate::types::TrackKind;

    /// 64-sample mono 16-bit 44.1 kHz lossless WavPack block (`round(20000 * sin(2*pi*440*i/44100))`).
    const TINY_MONO16_WV: &[u8] = &[
        0x77, 0x76, 0x70, 0x6b, 0xda, 0x00, 0x00, 0x00, 0x10, 0x04, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x05, 0x18, 0xbc, 0x14, 0xd0, 0x41, 0x6e, 0xfb,
        0x68, 0x02, 0x77, 0x61, 0x76, 0x00, 0x21, 0x28, 0x52, 0x49, 0x46, 0x46, 0xc8, 0x00, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45, 0x6a, 0x75, 0x6e, 0x6b, 0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x6d, 0x74, 0x20, 0x10, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x01, 0x00, 0x44, 0xac, 0x00, 0x00, 0x88, 0x58, 0x01, 0x00, 0x02, 0x00, 0x10, 0x00,
        0x64, 0x61, 0x74, 0x61, 0x80, 0x00, 0x00, 0x00, 0x42, 0x03, 0x57, 0x57, 0x47, 0x56, 0x48, 0x00,
        0x43, 0x03, 0x79, 0x7d, 0x66, 0x54, 0x22, 0x00, 0x04, 0x02, 0xb6, 0xf5, 0x20, 0xf5, 0x05, 0x03,
        0x96, 0x08, 0xf1, 0x0c, 0x4e, 0x0e, 0x65, 0x02, 0x00, 0x00, 0x00, 0x00, 0x2a, 0x00, 0x8a, 0x1d,
        0x00, 0x00, 0xdf, 0x2e, 0x17, 0xe1, 0x97, 0xe4, 0x47, 0x49, 0x06, 0x0e, 0xcd, 0x7c, 0x74, 0xb2,
        0x55, 0x9d, 0x75, 0x60, 0x9a, 0x45, 0x26, 0x66, 0x04, 0x25, 0x48, 0x81, 0x28, 0xe7, 0x42, 0x35,
        0x4a, 0x59, 0x42, 0x0f, 0x4e, 0x43, 0x40, 0x03, 0x40, 0x31, 0x0a, 0x50, 0x84, 0xb0, 0x94, 0xa4,
        0x44, 0x09, 0x94, 0x04, 0x03, 0xfb, 0xe1, 0x86, 0x16, 0x7b, 0xc0, 0xff, 0x2f, 0x02, 0x19, 0xb3,
        0x23, 0x29,
    ];

    /// 64-sample stereo 16-bit 48 kHz lossless high-mode joint-stereo WavPack block.
    const TINY_STEREO16_WV: &[u8] = &[
        0x77, 0x76, 0x70, 0x6b, 0x1e, 0x01, 0x00, 0x00, 0x10, 0x04, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x31, 0x18, 0x3c, 0x15, 0x83, 0x48, 0x6e, 0x3c,
        0x68, 0x02, 0x77, 0x61, 0x76, 0x00, 0x21, 0x28, 0x52, 0x49, 0x46, 0x46, 0x48, 0x01, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45, 0x6a, 0x75, 0x6e, 0x6b, 0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x6d, 0x74, 0x20, 0x10, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x02, 0x00, 0x80, 0xbb, 0x00, 0x00, 0x00, 0xee, 0x02, 0x00, 0x04, 0x00, 0x10, 0x00,
        0x64, 0x61, 0x74, 0x61, 0x00, 0x01, 0x00, 0x00, 0x02, 0x05, 0x57, 0x57, 0x57, 0x43, 0x47, 0x48,
        0x4a, 0x44, 0x56, 0x49, 0x03, 0x0a, 0x7c, 0x7d, 0x79, 0x7d, 0x7a, 0x47, 0xe2, 0xff, 0x17, 0x3b,
        0x08, 0x47, 0xff, 0x00, 0x00, 0x00, 0xf4, 0xef, 0x07, 0x09, 0x04, 0x04, 0xcf, 0xf0, 0xc9, 0xf0,
        0x16, 0x0e, 0x10, 0x0e, 0x05, 0x06, 0x92, 0x08, 0x3b, 0x0c, 0xff, 0x0d, 0xcb, 0x07, 0x3c, 0x0c,
        0xaf, 0x0c, 0x65, 0x02, 0x08, 0x00, 0x00, 0x00, 0x2a, 0x00, 0x8a, 0x31, 0x00, 0x00, 0xdf, 0x01,
        0xa7, 0xef, 0x6a, 0x4a, 0xfe, 0xe7, 0xec, 0xf7, 0xff, 0x7b, 0xe0, 0x02, 0x22, 0xb8, 0x85, 0xf0,
        0x76, 0xac, 0x60, 0x89, 0x8f, 0xd1, 0xae, 0xb3, 0xa5, 0x36, 0xc7, 0xb2, 0x8e, 0x81, 0xf8, 0x1d,
        0x46, 0x57, 0x18, 0x53, 0x09, 0x50, 0xc3, 0x0c, 0x28, 0x00, 0xd8, 0x85, 0x02, 0x08, 0x38, 0x14,
        0xc0, 0xcd, 0x94, 0x1c, 0x00, 0xf0, 0x22, 0xc5, 0x02, 0x15, 0x1c, 0x41, 0x47, 0xbb, 0x2e, 0xe3,
        0xe4, 0x59, 0x24, 0x0e, 0x96, 0x98, 0x45, 0x04, 0x07, 0x04, 0x21, 0x28, 0x3d, 0x50, 0x01, 0xb5,
        0x06, 0xc9, 0x88, 0x0c, 0xa6, 0x43, 0x2c, 0x9b, 0x20, 0xa3, 0x35, 0x83, 0x04, 0x7b, 0x38, 0xff,
        0x2f, 0x02, 0xd6, 0xd5, 0xf1, 0xfd,
    ];

    /// 64-sample stereo 16-bit 48 kHz hybrid-lossy WavPack block.
    const TINY_HYBRID_WV: &[u8] = &[
        0x77, 0x76, 0x70, 0x6b, 0xf8, 0x00, 0x00, 0x00, 0x10, 0x04, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x59, 0x1e, 0x3c, 0x35, 0xd0, 0x1d, 0x94, 0x76,
        0x68, 0x02, 0x77, 0x61, 0x76, 0x00, 0x21, 0x28, 0x52, 0x49, 0x46, 0x46, 0x48, 0x01, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45, 0x6a, 0x75, 0x6e, 0x6b, 0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x6d, 0x74, 0x20, 0x10, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x02, 0x00, 0x80, 0xbb, 0x00, 0x00, 0x00, 0xee, 0x02, 0x00, 0x04, 0x00, 0x10, 0x00,
        0x64, 0x61, 0x74, 0x61, 0x00, 0x01, 0x00, 0x00, 0x42, 0x03, 0x57, 0x57, 0x47, 0x56, 0x48, 0x00,
        0x03, 0x05, 0x7c, 0x7d, 0x79, 0x7d, 0x6e, 0x61, 0x62, 0x09, 0x3f, 0x40, 0x04, 0x04, 0xcf, 0xf0,
        0xc9, 0xf0, 0x16, 0x0e, 0x10, 0x0e, 0x05, 0x06, 0x06, 0x0a, 0xd8, 0x0c, 0x62, 0x0e, 0xb3, 0x07,
        0xe6, 0x0a, 0x34, 0x0d, 0x06, 0x04, 0x29, 0x13, 0x6e, 0x12, 0x00, 0x00, 0x00, 0x01, 0x65, 0x02,
        0x60, 0x02, 0x00, 0x00, 0x2a, 0x00, 0x8a, 0x21, 0x00, 0x00, 0x27, 0xee, 0xe3, 0xfd, 0xc3, 0xbf,
        0xf9, 0x55, 0xdd, 0xcc, 0xa9, 0xda, 0xd3, 0x79, 0xb1, 0x7d, 0xd0, 0x63, 0x72, 0x45, 0x90, 0x99,
        0x07, 0xb2, 0xc3, 0x75, 0x10, 0x40, 0x88, 0xb6, 0x08, 0x42, 0x60, 0x71, 0x41, 0x0e, 0x0a, 0x19,
        0xe2, 0x84, 0x73, 0x66, 0x1d, 0x87, 0x01, 0x28, 0x81, 0x31, 0x60, 0xa0, 0xc1, 0xa9, 0x11, 0xcb,
        0x10, 0x18, 0x1b, 0xb0, 0x82, 0x43, 0xc8, 0x79, 0xa5, 0xa3, 0x10, 0xfa, 0x2f, 0x01, 0xdf, 0xc4,
    ];

    /// 64-sample stereo 32-bit IEEE float 48 kHz lossless WavPack block (with `FLOAT_INFO` + `WVX`).
    const TINY_F32_WV: &[u8] = &[
        0x77, 0x76, 0x70, 0x6b, 0xd0, 0x01, 0x00, 0x00, 0x10, 0x04, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0xb3, 0x18, 0x5c, 0x15, 0x1b, 0x79, 0x54, 0xe3,
        0x68, 0x02, 0x77, 0x61, 0x76, 0x00, 0x21, 0x28, 0x52, 0x49, 0x46, 0x46, 0x48, 0x02, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45, 0x6a, 0x75, 0x6e, 0x6b, 0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x6d, 0x74, 0x20, 0x10, 0x00, 0x00, 0x00,
        0x03, 0x00, 0x02, 0x00, 0x80, 0xbb, 0x00, 0x00, 0x00, 0xdc, 0x05, 0x00, 0x08, 0x00, 0x20, 0x00,
        0x64, 0x61, 0x74, 0x61, 0x00, 0x02, 0x00, 0x00, 0x42, 0x03, 0x57, 0x57, 0x47, 0x56, 0x48, 0x00,
        0x03, 0x05, 0x7e, 0x7c, 0x79, 0x79, 0x73, 0x75, 0x7d, 0x7c, 0x39, 0x0e, 0x04, 0x04, 0xa1, 0x17,
        0x9b, 0x17, 0x44, 0xe9, 0x3d, 0xe9, 0x05, 0x06, 0x15, 0x12, 0xae, 0x16, 0x33, 0x16, 0x99, 0x10,
        0x9b, 0x14, 0x75, 0x16, 0x08, 0x02, 0x04, 0x00, 0x7e, 0x7f, 0x65, 0x02, 0x00, 0x00, 0x00, 0x00,
        0x2a, 0x00, 0x8a, 0x7c, 0x00, 0x00, 0x27, 0xc2, 0x9f, 0xb2, 0x81, 0x7d, 0x83, 0x18, 0x96, 0x06,
        0xe7, 0xbe, 0x59, 0x7b, 0x6b, 0xed, 0xfd, 0xef, 0x06, 0x77, 0x17, 0x02, 0x9c, 0xb0, 0xfa, 0x78,
        0x4f, 0x2d, 0xdc, 0x21, 0xc4, 0x87, 0x96, 0x79, 0x70, 0xce, 0x1c, 0x2a, 0x0b, 0x7c, 0xe6, 0x01,
        0x5b, 0x6d, 0x84, 0x71, 0x61, 0x1c, 0x89, 0xd7, 0xdf, 0x5d, 0x44, 0x56, 0x58, 0x05, 0xf6, 0x28,
        0x68, 0x76, 0x37, 0x07, 0x45, 0x61, 0xc4, 0x02, 0x23, 0x59, 0x16, 0x7e, 0x80, 0x61, 0x09, 0x04,
        0x78, 0x8c, 0x48, 0x00, 0x3f, 0xe8, 0x03, 0x00, 0x01, 0x84, 0xc3, 0x15, 0x04, 0x06, 0x2c, 0x2b,
        0x07, 0x02, 0x21, 0xd2, 0x08, 0x3e, 0x26, 0x13, 0x60, 0x1a, 0x7d, 0x82, 0x23, 0xa8, 0x03, 0x48,
        0x03, 0x1b, 0x00, 0x05, 0x82, 0xc9, 0x32, 0x20, 0xe6, 0x0f, 0x00, 0xca, 0x34, 0x1a, 0x20, 0x9f,
        0x2c, 0x00, 0x1d, 0x38, 0xe5, 0x9a, 0xad, 0xef, 0x8d, 0xd3, 0x05, 0x6d, 0x09, 0x6d, 0x0b, 0xca,
        0x82, 0xb9, 0xf9, 0x47, 0x00, 0x10, 0xbb, 0xc0, 0x02, 0x26, 0x1b, 0x18, 0x00, 0x2a, 0x2d, 0x19,
        0x80, 0x00, 0x70, 0x00, 0x22, 0x80, 0x03, 0x40, 0x03, 0x54, 0x11, 0x0c, 0x20, 0x06, 0xf4, 0x00,
        0x28, 0xb2, 0x06, 0x70, 0x8b, 0x69, 0x00, 0x07, 0x90, 0x81, 0xb3, 0x41, 0x07, 0x58, 0x00, 0x1c,
        0x10, 0x00, 0x68, 0x00, 0x01, 0x2c, 0xcc, 0xf8, 0xfa, 0x62, 0x07, 0x0e, 0xf1, 0xd1, 0x5a, 0x07,
        0x85, 0x5e, 0x68, 0x9a, 0xeb, 0x28, 0xe2, 0x90, 0x99, 0xd0, 0x16, 0x84, 0xfa, 0xc5, 0x01, 0x7b,
        0x26, 0x31, 0x15, 0x75, 0x59, 0x07, 0xa0, 0x01, 0x60, 0x40, 0x22, 0x40, 0x03, 0x90, 0x00, 0x01,
        0x08, 0x02, 0x10, 0xa0, 0x08, 0x90, 0x00, 0x3c, 0xc0, 0x00, 0xca, 0x00, 0x00, 0xf0, 0x8c, 0x10,
        0x00, 0x00, 0x8c, 0xb5, 0x3d, 0xee, 0x85, 0x7d, 0xa7, 0x25, 0xa4, 0xcd, 0x4f, 0xfc, 0xd6, 0xed,
        0xf0, 0x41, 0x4b, 0xd3, 0x3d, 0xd6, 0x7a, 0xe1, 0x7d, 0xcb, 0x53, 0xe8, 0x89, 0x94, 0x5a, 0x00,
        0x8a, 0xff, 0x2f, 0x02, 0xf1, 0x68, 0x96, 0x7b,
    ];

    /// 4096-byte mono DSD64 (2.8224 MHz) high-mode (mode 3) WavPack block.
    const TINY_DSD_HIGH_WV: &[u8] = &[
        0x77, 0x76, 0x70, 0x6b, 0xb2, 0x04, 0x00, 0x00, 0x10, 0x04, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x04, 0x18, 0x1c, 0x96, 0x21, 0xa0, 0xca, 0xc5,
        0x68, 0x02, 0x64, 0x73, 0x66, 0x00, 0x23, 0x2e, 0x44, 0x53, 0x44, 0x20, 0x1c, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x5c, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x66, 0x6d, 0x74, 0x20, 0x34, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x11, 0x2b, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x64, 0x61, 0x74, 0x61, 0x0c, 0x10, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x65, 0x02, 0x08, 0x00, 0x00, 0x00, 0x2a, 0x01, 0x04, 0x50, 0xce, 0x11,
        0x02, 0x00, 0x02, 0x03, 0x06, 0x14, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00, 0x00, 0x01, 0xea, 0xfe,
        0x5e, 0x57, 0x0d, 0x44, 0x7c, 0xfd, 0x6c, 0x54, 0xd2, 0x5b, 0x62, 0x43, 0x20, 0xa0, 0x69, 0xa0,
        0x36, 0xab, 0x3f, 0x2e, 0xf7, 0x78, 0x74, 0xff, 0xca, 0xda, 0x05, 0xcb, 0x13, 0x56, 0x04, 0x34,
        0xaa, 0xa3, 0x4f, 0xf3, 0x9e, 0x33, 0x1f, 0x6c, 0x01, 0x99, 0x7b, 0xb1, 0x7d, 0xd8, 0x52, 0xd4,
        0x9e, 0x81, 0x04, 0x9a, 0xfe, 0x0c, 0x77, 0x73, 0x74, 0x14, 0xa0, 0x8c, 0x40, 0x92, 0x1b, 0xd1,
        0xec, 0xda, 0xe7, 0x08, 0xf1, 0x5a, 0x77, 0xbd, 0x13, 0x4c, 0x51, 0x97, 0xaa, 0x3d, 0x98, 0x5b,
        0x5b, 0x87, 0x4e, 0xeb, 0xd3, 0x8f, 0xde, 0x0f, 0x60, 0xc7, 0x49, 0x19, 0x91, 0xbc, 0x39, 0x1d,
        0xad, 0x69, 0xc1, 0xd4, 0x0d, 0x18, 0x3f, 0x46, 0xc3, 0xe2, 0xec, 0xaa, 0x1a, 0x6f, 0x60, 0x5a,
        0x98, 0xee, 0x24, 0xe2, 0x6a, 0x13, 0x04, 0x7b, 0xfe, 0xbb, 0x1f, 0x0c, 0xf5, 0xdd, 0x56, 0x5b,
        0x1f, 0xcf, 0x83, 0x0e, 0x59, 0xf9, 0x09, 0xd9, 0x59, 0x73, 0x3a, 0x96, 0x2c, 0xe5, 0x10, 0x97,
        0xea, 0x97, 0x06, 0x8d, 0x9a, 0xd0, 0x94, 0x1d, 0x92, 0x06, 0xa1, 0xbb, 0x63, 0x2f, 0x45, 0xa1,
        0xeb, 0x64, 0x11, 0xb6, 0xd4, 0x77, 0x13, 0xe0, 0xc6, 0x98, 0x61, 0x87, 0x81, 0x13, 0x4c, 0xbb,
        0x62, 0x45, 0x6a, 0x5e, 0x98, 0xe0, 0x46, 0xe2, 0x02, 0xf0, 0xb5, 0x71, 0xde, 0xbe, 0xf2, 0x0d,
        0xc1, 0x8e, 0x1c, 0x46, 0x4e, 0x8a, 0xf1, 0x91, 0x61, 0x88, 0xea, 0x65, 0xe1, 0xe2, 0xa7, 0x51,
        0xd4, 0xd2, 0x7c, 0x6b, 0x84, 0x58, 0x66, 0xd9, 0x1f, 0x9c, 0xa6, 0x2e, 0x9d, 0x9f, 0x42, 0x0d,
        0x86, 0x4d, 0x64, 0xe4, 0xe8, 0x28, 0xa1, 0x17, 0x4e, 0x84, 0xde, 0x08, 0x46, 0x31, 0x5e, 0x80,
        0x17, 0x61, 0xac, 0x68, 0x9d, 0x13, 0xe8, 0x0a, 0xa9, 0xb0, 0xed, 0xce, 0xa4, 0xda, 0xe6, 0x38,
        0xd4, 0x6b, 0x01, 0x0b, 0x29, 0xdd, 0x7e, 0xa1, 0x12, 0xf0, 0xf3, 0x9f, 0x95, 0xbf, 0x05, 0xe8,
        0xe7, 0x48, 0x6d, 0x7a, 0x9d, 0x18, 0x9d, 0xde, 0x61, 0x84, 0xb4, 0x87, 0xce, 0xbb, 0x1a, 0x64,
        0xef, 0xd1, 0x2a, 0xdd, 0xc6, 0xe2, 0xf8, 0xf8, 0xaf, 0xbb, 0x07, 0xd1, 0x70, 0x23, 0x1e, 0xd8,
        0x30, 0x4c, 0x9f, 0x0b, 0x8b, 0x74, 0x9f, 0x9a, 0x75, 0xa3, 0x74, 0x91, 0xcf, 0x93, 0x42, 0x41,
        0xcc, 0x6b, 0xae, 0x71, 0xcb, 0xc2, 0x17, 0xd3, 0xbc, 0xd8, 0x9b, 0xb6, 0xba, 0x9e, 0x02, 0x62,
        0x17, 0xf9, 0x4e, 0x6a, 0xbb, 0x3f, 0x37, 0x2b, 0xfd, 0x93, 0xd9, 0x03, 0x24, 0x43, 0x05, 0x5b,
        0xcd, 0xf2, 0x53, 0xe8, 0x77, 0x38, 0x21, 0x54, 0xd8, 0x03, 0x86, 0xad, 0x37, 0xbf, 0xe9, 0xeb,
        0xc8, 0x04, 0x2c, 0x04, 0x4f, 0xb5, 0x28, 0xc7, 0x0b, 0x54, 0x7b, 0xdf, 0x6e, 0x32, 0x6d, 0x3b,
        0xff, 0xb1, 0xe9, 0x37, 0x6b, 0x38, 0x0f, 0x1c, 0xdd, 0x09, 0xac, 0x54, 0xc3, 0x38, 0x83, 0x43,
        0xd8, 0xae, 0x7a, 0x1b, 0x33, 0xdd, 0x54, 0x09, 0x9a, 0x17, 0x77, 0xc7, 0x64, 0x41, 0xa2, 0xbe,
        0xf6, 0x79, 0x08, 0xc9, 0x5b, 0x1c, 0x77, 0x42, 0x6a, 0xb0, 0x5d, 0x38, 0x1e, 0x28, 0xa3, 0x23,
        0x9d, 0x2f, 0x43, 0x78, 0x60, 0x3d, 0xa9, 0x82, 0x53, 0x0e, 0xa0, 0xdb, 0x2e, 0x42, 0x58, 0x68,
        0x45, 0xbb, 0x5b, 0x5f, 0x93, 0x2c, 0x2d, 0x46, 0x95, 0x3d, 0xb4, 0xd3, 0x60, 0xd5, 0x85, 0xd9,
        0x2f, 0x89, 0x53, 0xe8, 0x6b, 0x2c, 0xba, 0x1a, 0x2a, 0x14, 0xdb, 0x08, 0x94, 0x7f, 0x55, 0xc2,
        0x31, 0xdf, 0x2c, 0x72, 0xd7, 0x62, 0xbe, 0xf9, 0x31, 0x43, 0x7a, 0x1b, 0x86, 0x4f, 0x73, 0x4a,
        0x2e, 0xfe, 0xeb, 0xa1, 0xbb, 0x7e, 0xc9, 0x61, 0xe7, 0xe0, 0x64, 0x0b, 0xea, 0x13, 0x09, 0xbf,
        0x49, 0x26, 0x69, 0x9b, 0x3f, 0x60, 0xe8, 0x31, 0xe7, 0xa5, 0xbb, 0x33, 0x50, 0xdd, 0xe1, 0x2e,
        0xe7, 0xd5, 0x44, 0x73, 0xfb, 0xa8, 0x1b, 0x1a, 0x36, 0x77, 0x58, 0x06, 0xcd, 0x07, 0x37, 0x93,
        0x6a, 0xb8, 0x10, 0x13, 0x64, 0x8c, 0x61, 0xbb, 0x80, 0x18, 0xb8, 0x99, 0x58, 0x3c, 0x67, 0x0d,
        0x1c, 0x47, 0xc9, 0xf3, 0x63, 0x33, 0x20, 0x65, 0x60, 0x6a, 0xdf, 0xf7, 0xec, 0x55, 0x77, 0xde,
        0x61, 0x16, 0xe4, 0x8e, 0x28, 0x52, 0x10, 0xce, 0xd8, 0xdf, 0xe0, 0x45, 0x3e, 0x8e, 0x13, 0xfb,
        0xaa, 0x03, 0x6e, 0x79, 0x9a, 0xee, 0x72, 0x79, 0xa2, 0x66, 0x2f, 0xa5, 0xd2, 0x9a, 0x87, 0x8d,
        0x9b, 0xe3, 0xc5, 0x1a, 0x37, 0xcf, 0x5e, 0xee, 0x50, 0x36, 0xc4, 0x55, 0xb5, 0xc8, 0x0f, 0x03,
        0x6b, 0x09, 0x0a, 0x99, 0xfa, 0x83, 0x6c, 0xa2, 0xe2, 0x4a, 0xcb, 0x62, 0x01, 0x31, 0xae, 0xe3,
        0xc3, 0xee, 0x67, 0xe1, 0x31, 0x8a, 0x26, 0x68, 0xfe, 0x38, 0x5c, 0xdd, 0xb4, 0xac, 0x72, 0x24,
        0xa7, 0xbe, 0x4a, 0x4d, 0xa3, 0x7b, 0x96, 0x06, 0x22, 0xd4, 0xe8, 0x82, 0xf0, 0x70, 0x23, 0x14,
        0x7f, 0x12, 0x05, 0x85, 0x78, 0x2c, 0xd6, 0x97, 0xbe, 0x4e, 0x92, 0x67, 0xfe, 0x29, 0xd3, 0xc2,
        0xa9, 0x8e, 0x56, 0xfd, 0xae, 0x6a, 0x9d, 0xdf, 0xa8, 0x9c, 0x94, 0x0a, 0x63, 0x0f, 0xfb, 0xed,
        0x95, 0x8c, 0x58, 0xe5, 0x10, 0x0c, 0x2f, 0x26, 0x7f, 0x84, 0xf6, 0x34, 0x7c, 0xc1, 0x5a, 0x3b,
        0x7e, 0x50, 0x22, 0xbb, 0x9a, 0xd4, 0xce, 0xf3, 0xf3, 0x5d, 0xdc, 0xcc, 0x10, 0xda, 0x40, 0x10,
        0xa9, 0x08, 0x50, 0x1c, 0x46, 0xdd, 0x5f, 0xf9, 0x76, 0x88, 0x61, 0x6d, 0xf5, 0xeb, 0x09, 0x07,
        0xac, 0xed, 0x57, 0x39, 0xe1, 0x41, 0x92, 0x7d, 0x9b, 0xeb, 0x3a, 0x48, 0xe0, 0xc9, 0x86, 0x54,
        0x49, 0xc9, 0xf0, 0x97, 0xb8, 0xba, 0x6f, 0xdd, 0xa1, 0x89, 0xca, 0xc0, 0xd0, 0xe0, 0x3d, 0x56,
        0xac, 0x33, 0x3b, 0xb6, 0xe2, 0xeb, 0x89, 0x84, 0xc7, 0xe2, 0x45, 0x35, 0x33, 0x91, 0x8a, 0x54,
        0xdc, 0xef, 0x69, 0x35, 0x17, 0xd3, 0x87, 0x84, 0x2e, 0xa2, 0xcf, 0x0d, 0x7f, 0xa9, 0xbb, 0xae,
        0x48, 0x5a, 0xb2, 0x21, 0x8c, 0x9d, 0x10, 0xbc, 0xd8, 0xe8, 0x6e, 0x3a, 0x28, 0x30, 0x94, 0x92,
        0x78, 0xec, 0xc1, 0x74, 0x30, 0x13, 0x00, 0xb4, 0x25, 0x7d, 0xe3, 0x11, 0x2d, 0xd4, 0xaf, 0x36,
        0xbc, 0x45, 0x0d, 0x99, 0x00, 0xe5, 0x1a, 0xec, 0xf9, 0x02, 0x74, 0xdf, 0x9e, 0x1b, 0xa5, 0x28,
        0x64, 0x2b, 0xa1, 0x01, 0xa8, 0xd1, 0x41, 0xe9, 0x61, 0xc6, 0x36, 0x21, 0xe8, 0x02, 0x71, 0xb3,
        0x11, 0x21, 0xc4, 0xa4, 0xd4, 0x83, 0xb2, 0x93, 0x8f, 0xb6, 0x04, 0x6f, 0x53, 0xa6, 0x63, 0xa7,
        0xfd, 0xbe, 0xbf, 0xc8, 0xf3, 0xf8, 0xee, 0x51, 0xb4, 0x9f, 0x35, 0x46, 0xd7, 0x00, 0xa7, 0xa9,
        0xb4, 0xae, 0xc8, 0xdc, 0x98, 0x99, 0x9d, 0xc8, 0x58, 0xd1, 0xf3, 0xa6, 0xa4, 0xa1, 0x5f, 0x95,
        0xf7, 0x72, 0xd8, 0x8c, 0x29, 0x67, 0x96, 0x81, 0x56, 0x17, 0x91, 0x68, 0x60, 0xc0, 0xda, 0x0d,
        0xbb, 0x39, 0x20, 0xde, 0x79, 0x00, 0xbc, 0xc5, 0x4f, 0x58, 0xb1, 0xca, 0xd4, 0x02, 0x15, 0x39,
        0x18, 0x09, 0x5a, 0xaf, 0x3f, 0xd9, 0x8c, 0x65, 0x6d, 0xe3, 0x0a, 0x73, 0xd1, 0x26, 0xff, 0xc5,
        0x75, 0x41, 0xd6, 0x21, 0x70, 0xee, 0x45, 0x76, 0xf7, 0x53, 0xf6, 0x0c, 0xc2, 0x19, 0xca, 0x5a,
        0xb7, 0xf9, 0x3b, 0xf1, 0x56, 0xf6, 0x13, 0xf8, 0x6c, 0x33, 0x12, 0x68, 0x77, 0x97, 0x96, 0x28,
        0x7a, 0x73, 0x9d, 0xd5, 0xe7, 0x55, 0x15, 0x3d, 0x5a, 0x4f, 0x66, 0x04, 0x87, 0x80, 0xc6, 0xa7,
        0xef, 0xf1, 0x0f, 0x70, 0xbc, 0x05, 0x4a, 0x50, 0xd8, 0xb1, 0x59, 0xb5, 0x5b, 0x9a, 0x2f, 0x5d,
        0x66, 0x45, 0x2c, 0x00, 0x2f, 0x02, 0x56, 0x63, 0xa7, 0x40,
    ];

    fn make_track(rate: f64, channels: i64, bits: Option<i64>, priv_data: Option<Vec<u8>>) -> Track {
        Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_WAVPACK4".to_string(),
            codec_private: priv_data,
            sample_rate: rate,
            channels,
            bit_depth: bits,
            ..Track::default()
        }
    }

    #[test]
    fn open_validates_tracks_and_speaker_layouts() {
        let t = make_track(48_000.0, 2, Some(16), Some(vec![0x10, 0x04]));
        let dec = open(&t).expect("valid stereo track should open");
        assert_eq!(dec.sample_rate(), 48_000.0);
        assert_eq!(dec.channels(), 2);
        assert_eq!(dec.speakers(), &[speaker::LEFT, speaker::RIGHT]);

        // Extended codec_private with explicit 5.1 WAVE mask (0x3F).
        let cp51 = encode_codec_private(0x0410, false, false, 0, 0x3f);
        let t51 = make_track(48_000.0, 6, Some(16), Some(cp51));
        let dec51 = open(&t51).expect("5.1 track should open");
        assert_eq!(
            dec51.speakers(),
            &[
                speaker::LEFT,
                speaker::RIGHT,
                speaker::CENTER,
                speaker::LFE,
                speaker::LEFT_SURROUND,
                speaker::RIGHT_SURROUND,
            ]
        );

        // DSD track configures 88.2 kHz decimated PCM rate and 2 ms pre-roll.
        let cp_dsd = encode_codec_private(0x0410, true, false, 2, 0x4);
        let t_dsd = make_track(2_822_400.0, 1, Some(1), Some(cp_dsd));
        let dec_dsd = open(&t_dsd).expect("DSD64 track should open");
        assert_eq!(dec_dsd.sample_rate(), 88_200.0);
        assert_eq!(dec_dsd.pre_roll_ns(), 2_000_000);

        // Invalid tracks rejected.
        let mut bad = t.clone();
        bad.codec_id = "A_FLAC".to_string();
        assert!(open(&bad).is_none());
        let mut enc = t;
        enc.unsupported_encoding = true;
        assert!(open(&enc).is_none());
        assert!(open(&make_track(0.0, 2, Some(16), None)).is_none());
        assert!(open(&make_track(48_000.0, 0, Some(16), None)).is_none());
    }

    #[test]
    fn decodes_lossless_mono_and_stereo_16bit_exact() {
        let mut mono_dec = open(&make_track(44_100.0, 1, Some(16), None)).unwrap();
        let mono_pcm = mono_dec.decode(TINY_MONO16_WV).expect("mono block should decode");
        assert_eq!(mono_pcm.len(), 64);
        for (i, &got) in mono_pcm.iter().enumerate() {
            let expected = (20_000.0 * (2.0 * PI * 440.0 * i as f64 / 44_100.0).sin()) as i32 as f32 / 32_768.0;
            assert!((got - expected).abs() < 1e-6, "mono sample {i}: got {got}, expected {expected}");
        }

        let mut stereo_dec = open(&make_track(48_000.0, 2, Some(16), None)).unwrap();
        let stereo_pcm = stereo_dec.decode(TINY_STEREO16_WV).expect("stereo block should decode");
        assert_eq!(stereo_pcm.len(), 128);
        for i in 0..64 {
            let exp_l = (22_000.0 * (2.0 * PI * 440.0 * i as f64 / 48_000.0).sin()) as i32 as f32 / 32_768.0;
            let exp_r = (18_000.0 * (2.0 * PI * 660.0 * i as f64 / 48_000.0).cos()) as i32 as f32 / 32_768.0;
            assert!((stereo_pcm[i * 2] - exp_l).abs() < 1e-6, "stereo L {i}");
            assert!((stereo_pcm[i * 2 + 1] - exp_r).abs() < 1e-6, "stereo R {i}");
        }
    }

    #[test]
    fn decodes_hybrid_lossy_and_float32_exact() {
        let mut hyb_dec = open(&make_track(48_000.0, 2, Some(16), None)).unwrap();
        let hyb_pcm = hyb_dec.decode(TINY_HYBRID_WV).expect("hybrid block should decode");
        assert_eq!(hyb_pcm.len(), 128);
        let expected_head: [f32; 12] = [
            0.0001221, 0.5493469, 0.0386047, 0.5471802, 0.0772095, 0.5411072,
            0.1155396, 0.5307007, 0.1532898, 0.5166016, 0.1907959, 0.4986877,
        ];
        for (i, (&got, &exp)) in hyb_pcm.iter().zip(&expected_head).enumerate() {
            assert!((got - exp).abs() < 1e-6, "hybrid sample {i}: got {got}, expected {exp}");
        }

        let mut f32_dec = open(&make_track(48_000.0, 2, Some(32), None)).unwrap();
        let f32_pcm = f32_dec.decode(TINY_F32_WV).expect("float32 block should decode");
        assert_eq!(f32_pcm.len(), 128);
        for i in 0..64 {
            let exp_l = (0.5 * (2.0 * PI * 440.0 * i as f64 / 48_000.0).sin()) as f32;
            let exp_r = (-0.4 * (2.0 * PI * 880.0 * i as f64 / 48_000.0).cos()) as f32;
            assert_eq!(f32_pcm[i * 2].to_bits(), exp_l.to_bits(), "float L {i}");
            assert_eq!(f32_pcm[i * 2 + 1].to_bits(), exp_r.to_bits(), "float R {i}");
        }
    }

    #[test]
    fn decodes_matroska_single_and_multiblock_packets() {
        // 1) Single-block Matroska stripped packet from TINY_STEREO16_WV.
        let hdr = BlockHeader::parse(TINY_STEREO16_WV).unwrap();
        let mut mkv_single = Vec::new();
        mkv_single.extend_from_slice(&hdr.block_samples.to_le_bytes());
        mkv_single.extend_from_slice(&hdr.flags.to_le_bytes());
        mkv_single.extend_from_slice(&hdr.crc.to_le_bytes());
        mkv_single.extend_from_slice(&TINY_STEREO16_WV[32..]);

        let mut dec2 = open(&make_track(48_000.0, 2, Some(16), Some(vec![0x10, 0x04]))).unwrap();
        let from_wv = dec2.decode(TINY_STEREO16_WV).unwrap().to_vec();
        let from_mkv = dec2.decode(&mkv_single).expect("single-block MKV should decode");
        assert_eq!(from_wv, from_mkv);

        // 2) Multi-block 5.1 (6ch) Matroska packet: stereo + mono + mono + stereo (all 64 samples).
        let sh = BlockHeader::parse(TINY_STEREO16_WV).unwrap();
        let mh = BlockHeader::parse(TINY_MONO16_WV).unwrap();
        let s_sub = &TINY_STEREO16_WV[32..];
        let m_sub = &TINY_MONO16_WV[32..];
        let mut mkv_51 = Vec::new();
        mkv_51.extend_from_slice(&64u32.to_le_bytes());
        // Block 0: stereo INITIAL_BLOCK (clear FINAL_BLOCK)
        mkv_51.extend_from_slice(&((sh.flags & !FINAL_BLOCK) | INITIAL_BLOCK).to_le_bytes());
        mkv_51.extend_from_slice(&sh.crc.to_le_bytes());
        mkv_51.extend_from_slice(&(s_sub.len() as u32).to_le_bytes());
        mkv_51.extend_from_slice(s_sub);
        // Block 1: mono (middle)
        mkv_51.extend_from_slice(&(mh.flags & !(INITIAL_BLOCK | FINAL_BLOCK)).to_le_bytes());
        mkv_51.extend_from_slice(&mh.crc.to_le_bytes());
        mkv_51.extend_from_slice(&(m_sub.len() as u32).to_le_bytes());
        mkv_51.extend_from_slice(m_sub);
        // Block 2: mono (middle)
        mkv_51.extend_from_slice(&(mh.flags & !(INITIAL_BLOCK | FINAL_BLOCK)).to_le_bytes());
        mkv_51.extend_from_slice(&mh.crc.to_le_bytes());
        mkv_51.extend_from_slice(&(m_sub.len() as u32).to_le_bytes());
        mkv_51.extend_from_slice(m_sub);
        // Block 3: stereo FINAL_BLOCK (clear INITIAL_BLOCK)
        mkv_51.extend_from_slice(&((sh.flags & !INITIAL_BLOCK) | FINAL_BLOCK).to_le_bytes());
        mkv_51.extend_from_slice(&sh.crc.to_le_bytes());
        mkv_51.extend_from_slice(&(s_sub.len() as u32).to_le_bytes());
        mkv_51.extend_from_slice(s_sub);

        let mut dec1 = open(&make_track(44_100.0, 1, Some(16), None)).unwrap();
        let mono_ref = dec1.decode(TINY_MONO16_WV).unwrap().to_vec();

        let mut dec6 = open(&make_track(48_000.0, 6, Some(16), Some(vec![0x10, 0x04]))).unwrap();
        let pcm51 = dec6.decode(&mkv_51).expect("6ch MKV multi-block should decode");
        assert_eq!(pcm51.len(), 64 * 6);
        for i in 0..64 {
            assert_eq!(pcm51[i * 6], from_wv[i * 2]);
            assert_eq!(pcm51[i * 6 + 1], from_wv[i * 2 + 1]);
            assert_eq!(pcm51[i * 6 + 2], mono_ref[i]);
            assert_eq!(pcm51[i * 6 + 3], mono_ref[i]);
            assert_eq!(pcm51[i * 6 + 4], from_wv[i * 2]);
            assert_eq!(pcm51[i * 6 + 5], from_wv[i * 2 + 1]);
        }
    }

    #[test]
    fn decodes_dsd_high_mode_and_raw_mode() {
        // 1) High mode (mode 3) compressed DSD64 mono block.
        let cp = encode_codec_private(0x0410, true, false, 2, 0x4);
        let mut dec = open(&make_track(2_822_400.0, 1, Some(1), Some(cp))).unwrap();
        assert_eq!(dec.sample_rate(), 88_200.0);
        let pcm = dec.decode(TINY_DSD_HIGH_WV).expect("DSD64 high-mode block should decode");
        assert!(!pcm.is_empty());
        assert!(pcm.iter().all(|s| s.is_finite() && s.abs() <= 1.0));
        assert!(pcm.iter().any(|s| s.abs() > 0.1), "expected audible sine energy from DSD");

        // Reset clears decimator state cleanly.
        dec.reset();
        let pcm2 = dec.decode(TINY_DSD_HIGH_WV).unwrap();
        assert_eq!(pcm2.len(), 1024);

        // 2) Synthetic raw DSD mode 0 block (DSD silence 0x69 bytes).
        let n = 1024usize;
        let raw_bytes = vec![0x69u8; n];
        let mut crc = 0xffff_ffffu32;
        for &b in &raw_bytes {
            crc = crc.wrapping_mul(3).wrapping_add(b as u32);
        }
        let mut sub = Vec::new();
        let payload_len = 2 + n; // shifter=3 (8x -> 352.8k byte rate), mode=0, raw_bytes
        let words = payload_len / 2;
        sub.push(ID_DSD_BLOCK | ID_LARGE);
        sub.push((words & 0xff) as u8);
        sub.push(((words >> 8) & 0xff) as u8);
        sub.push(((words >> 16) & 0xff) as u8);
        sub.push(3u8); // rate_shifter = 3 -> 44100 * 8 = 352800 bytes/s -> DSD64
        sub.push(0u8); // raw mode 0
        sub.extend_from_slice(&raw_bytes);

        let flags = MONO_FLAG | INITIAL_BLOCK | FINAL_BLOCK | (9 << SRATE_LSB) | DSD_FLAG;
        let mut blk = Vec::with_capacity(32 + sub.len());
        blk.extend_from_slice(b"wvpk");
        blk.extend_from_slice(&((24 + sub.len()) as u32).to_le_bytes());
        blk.extend_from_slice(&0x0410u16.to_le_bytes());
        blk.extend_from_slice(&[0u8, 0u8]);
        blk.extend_from_slice(&(n as u32).to_le_bytes());
        blk.extend_from_slice(&0u32.to_le_bytes());
        blk.extend_from_slice(&(n as u32).to_le_bytes());
        blk.extend_from_slice(&flags.to_le_bytes());
        blk.extend_from_slice(&crc.to_le_bytes());
        blk.extend_from_slice(&sub);

        dec.reset();
        let sil_pcm = dec.decode(&blk).expect("raw DSD mode 0 should decode");
        assert!(!sil_pcm.is_empty());
        assert!(sil_pcm.iter().all(|s| s.is_finite() && s.abs() < 1e-2));
    }

    #[test]
    fn corrupt_and_truncated_packets_fail_safely() {
        let mut dec = open(&make_track(48_000.0, 2, Some(16), None)).unwrap();
        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[0u8; 11]).is_none());
        assert!(dec.decode(&[0u8; 32]).is_none());

        // Truncated valid block.
        for cut in [4, 16, 31, 32, 48, TINY_STEREO16_WV.len() - 1] {
            assert!(dec.decode(&TINY_STEREO16_WV[..cut]).is_none(), "cut={cut}");
        }

        // Corrupted CRC.
        let mut bad_crc = TINY_STEREO16_WV.to_vec();
        bad_crc[28] ^= 0xff;
        assert!(dec.decode(&bad_crc).is_none());

        // Both MONO_FLAG and FALSE_STEREO set -> invalid.
        let mut bad_flags = TINY_STEREO16_WV.to_vec();
        let f = io::u32_le(&bad_flags, 24) | MONO_DATA;
        bad_flags[24..28].copy_from_slice(&f.to_le_bytes());
        assert!(dec.decode(&bad_flags).is_none());

        // Huge block_samples -> rejected without huge allocation.
        let mut huge = TINY_STEREO16_WV.to_vec();
        huge[20..24].copy_from_slice(&0x7fff_ffffu32.to_le_bytes());
        assert!(dec.decode(&huge).is_none());

        // Arbitrary fuzz payloads must never panic.
        let mut fuzz = [0u8; 96];
        for seed in 0..16u8 {
            for (i, b) in fuzz.iter_mut().enumerate() {
                *b = (i as u8).wrapping_mul(37).wrapping_add(seed.wrapping_mul(19));
            }
            let _ = dec.decode(&fuzz);
        }
    }
}
