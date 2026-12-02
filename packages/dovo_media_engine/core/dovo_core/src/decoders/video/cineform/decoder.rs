//! SMPTE ST 2073 (CineForm / `CFHD`) bitstream parser, subband VLC decoder,
//! and 2D/3D wavelet synthesis engine.

use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoPicture,
};

use super::tables::{BitReader, codebooks, dequant_decompand};
use super::wavelet::{
    decompand_alpha, demosaic_bayer_to_gbr, horiz_synth, horiz_synth_to_u16,
    interlaced_vert_synth_to_u16, inverse_temporal_pass, vert_synth,
};

// SMPTE ST 2073 / CFHD 16-bit tag identifiers.
const TAG_SAMPLE_TYPE: i16 = 1;
const TAG_SAMPLE_INDEX_TABLE: i16 = 2;
const TAG_BITSTREAM_MARKER: i16 = 4;
const TAG_VERSION_MAJOR: u16 = 5;
const TAG_VERSION_MINOR: u16 = 6;
const TAG_VERSION_REVISION: u16 = 7;
const TAG_VERSION_EDIT: u16 = 8;
const TAG_TRANSFORM_TYPE: i16 = 10;
const TAG_CHANNEL_COUNT: i16 = 12;
const TAG_SUBBAND_COUNT: i16 = 14;
const TAG_FRAME_TYPE: i16 = 19;
const TAG_IMAGE_WIDTH: i16 = 20;
const TAG_IMAGE_HEIGHT: i16 = 21;
const TAG_FRAME_INDEX: i16 = 23;
const TAG_LOWPASS_WIDTH: i16 = 27;
const TAG_LOWPASS_HEIGHT: i16 = 28;
const TAG_LOWPASS_PRECISION: i16 = 35;
const TAG_HIGHPASS_WIDTH: i16 = 41;
const TAG_HIGHPASS_HEIGHT: i16 = 42;
const TAG_SUBBAND_NUMBER: i16 = 48;
const TAG_BAND_WIDTH: i16 = 49;
const TAG_BAND_HEIGHT: i16 = 50;
const TAG_SUBBAND_BAND: i16 = 51;
const TAG_BAND_ENCODING: i16 = 52;
const TAG_QUANTIZATION: i16 = 53;
const TAG_BAND_HEADER: i16 = 55;
const TAG_CHANNEL_NUMBER: i16 = 62;
const TAG_PICTURE_ASPECT_X: i16 = 65;
const TAG_PICTURE_ASPECT_Y: i16 = 66;
const TAG_SAMPLE_FLAGS: i16 = 68;
const TAG_PRECISION: i16 = 70;
const TAG_INPUT_FORMAT: i16 = 71;
const TAG_BAND_CODING_FLAGS: i16 = 72;
const TAG_PEAK_LEVEL: i16 = 74;
const TAG_PEAK_OFFSET_LOW: i16 = 75;
const TAG_PEAK_OFFSET_HIGH: i16 = 76;
const TAG_VERSION: u16 = 79;
const TAG_BAND_SECOND_PASS: i16 = 82;
const TAG_PRESCALE_TABLE: i16 = 83;
const TAG_ENCODED_FORMAT: i16 = 84;
const TAG_DISPLAY_HEIGHT: i16 = 85;
const TAG_DISPLAY_WIDTH: i16 = 86;

const MARKER_COEFFICIENT_SEGMENT: u16 = 0x0F0F;

const SUBBAND_COUNT_2D: usize = 10;
const SUBBAND_COUNT_3D: usize = 17;
const DWT_LEVELS_2D: usize = 3;
const DWT_LEVELS_3D: usize = 6;

const MAX_DIM: usize = 16384;
const MAX_PIXELS: usize = 64 * 1024 * 1024;

#[inline]
fn align_up(v: usize, align: usize) -> usize {
    (v + align - 1) & !(align - 1)
}

/// Encoded pixel format signalled in the CineForm sample header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EncodedFormat {
    Yuv422,
    Bayer,
    Rgb444,
    Rgba4444,
}

impl EncodedFormat {
    fn plane_count(self) -> usize {
        match self {
            EncodedFormat::Yuv422 | EncodedFormat::Rgb444 => 3,
            EncodedFormat::Bayer | EncodedFormat::Rgba4444 => 4,
        }
    }

    fn chroma_shifts(self) -> (u8, u8) {
        match self {
            EncodedFormat::Yuv422 => (1, 0),
            EncodedFormat::Bayer => (1, 1),
            EncodedFormat::Rgb444 | EncodedFormat::Rgba4444 => (0, 0),
        }
    }

    fn is_bayer(self) -> bool {
        matches!(self, EncodedFormat::Bayer)
    }
}

/// Decoded plane set before wrapping into `VideoPicture` (also inspectable by tests).
#[derive(Clone, Debug)]
pub struct DecodedCineForm {
    pub format: EncodedFormat,
    pub width: usize,
    pub height: usize,
    pub bit_depth: u8,
    pub field_order: FieldOrder,
    pub sar: Option<(u32, u32)>,
    /// Output planes in display order:
    /// - YUV 4:2:2: `[Y, Cb, Cr]`
    /// - RGB 4:4:4 / Bayer demosaiced: `[G, B, R]`
    /// - RGBA 4:4:4:4: `[G, B, R, A]`
    pub planes: Vec<Vec<u16>>,
    pub y_stride: usize,
    pub c_stride: usize,
}

impl DecodedCineForm {
    pub fn into_video_picture(
        mut self,
        pts_ns: i64,
        duration_ns: Option<i64>,
        mut colour: VideoColour,
        container_sar: Option<(u32, u32)>,
    ) -> VideoPicture {
        let is_rgb = !matches!(self.format, EncodedFormat::Yuv422);
        let (chroma_shift_x, chroma_shift_y) = if is_rgb { (0, 0) } else { (1, 0) };
        if is_rgb {
            colour.matrix = None;
        }
        let mut iter = self.planes.drain(..);
        let y = iter.next().unwrap_or_default();
        let cb = iter.next().unwrap_or_default();
        let cr = iter.next().unwrap_or_default();
        VideoPicture {
            planes: PicturePlanes::U16 {
                y,
                cb,
                cr,
                y_stride: self.y_stride,
                c_stride: self.c_stride,
            },
            width: self.width,
            height: self.height,
            bit_depth: self.bit_depth,
            chroma_shift_x,
            chroma_shift_y,
            is_rgb,
            pts_ns,
            duration_ns,
            field_order: self.field_order,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Left,
            sar: self.sar.or(container_sar),
        }
    }
}

#[derive(Clone, Copy, Default)]
struct SubbandMeta {
    width: usize,
    height: usize,
    stride: usize,
    read_ok: bool,
}

/// Reusable per-channel wavelet subbands and synthesis scratch buffers.
struct ChannelState {
    width: usize,
    height: usize,
    bands: [[SubbandMeta; 4]; DWT_LEVELS_3D],
    subband: Vec<Vec<i16>>,
    /// Scratch buffers for progressive/interlaced synthesis.
    tmp_l: Vec<i16>,
    tmp_h: Vec<i16>,
    ll_buf: Vec<i16>,
    /// Cached second-frame buffers for 3D temporal wavelet (`transform_type == 2`).
    frame2_l: Vec<i16>,
    frame2_h: Vec<i16>,
    frame2_w: usize,
    frame2_h_rows: usize,
    frame2_stride: usize,
}

impl Default for ChannelState {
    fn default() -> Self {
        Self {
            width: 0,
            height: 0,
            bands: [[SubbandMeta::default(); 4]; DWT_LEVELS_3D],
            subband: (0..SUBBAND_COUNT_3D).map(|_| Vec::new()).collect(),
            tmp_l: Vec::new(),
            tmp_h: Vec::new(),
            ll_buf: Vec::new(),
            frame2_l: Vec::new(),
            frame2_h: Vec::new(),
            frame2_w: 0,
            frame2_h_rows: 0,
            frame2_stride: 0,
        }
    }
}

impl ChannelState {
    fn reset_read_flags(&mut self) {
        for level in &mut self.bands {
            for b in level {
                b.read_ok = false;
            }
        }
    }

    fn clear_all(&mut self) {
        self.width = 0;
        self.height = 0;
        self.bands = [[SubbandMeta::default(); 4]; DWT_LEVELS_3D];
        for sb in &mut self.subband {
            sb.clear();
        }
        self.frame2_l.clear();
        self.frame2_h.clear();
        self.frame2_w = 0;
        self.frame2_h_rows = 0;
        self.frame2_stride = 0;
    }
}

#[derive(Default)]
struct PeakState {
    level: i32,
    offset: i32,
    base_pos: usize,
    read_pos: usize,
}

/// Core CineForm decoding engine (reuses channel buffers across frames).
pub struct CineFormEngine {
    /// Cached dimensions / format across frames (for 3D temporal frame pairs).
    alloc_width: usize,
    alloc_height: usize,
    alloc_format: Option<EncodedFormat>,
    alloc_transform: Option<u16>,
    alloc_bpc: u8,
    alloc_progressive: bool,
    alloc_disp_width: usize,
    alloc_disp_height: usize,
    channels: [ChannelState; 4],
}

impl CineFormEngine {
    pub fn new() -> Self {
        // Eagerly ensure shared VLC codebooks are initialized.
        let _ = codebooks();
        Self {
            alloc_width: 0,
            alloc_height: 0,
            alloc_format: None,
            alloc_transform: None,
            alloc_bpc: 10,
            alloc_progressive: true,
            alloc_disp_width: 0,
            alloc_disp_height: 0,
            channels: std::array::from_fn(|_| ChannelState::default()),
        }
    }

    pub fn reset(&mut self) {
        self.alloc_width = 0;
        self.alloc_height = 0;
        self.alloc_format = None;
        self.alloc_transform = None;
        self.alloc_bpc = 10;
        self.alloc_progressive = true;
        self.alloc_disp_width = 0;
        self.alloc_disp_height = 0;
        for ch in &mut self.channels {
            ch.clear_all();
        }
    }

    /// Decodes a single CineForm frame packet. Returns `None` on malformed or truncated data.
    pub fn decode_packet(
        &mut self,
        packet: &[u8],
        default_interlaced_order: FieldOrder,
    ) -> Option<DecodedCineForm> {
        if packet.len() < 8 {
            return None;
        }

        let mut coded_width: usize = 0;
        let mut coded_height: usize = 0;
        let mut display_width: usize = 0;
        let mut display_height: usize = 0;
        let mut coded_format: Option<EncodedFormat> = Some(EncodedFormat::Yuv422);
        let mut format_explicit = false;
        let mut bpc: u8 = 10;
        let mut planes: usize = 3;
        let mut channel_num: usize = 0;
        let mut subband_num: usize = 0;
        let mut level: usize = 0;
        let mut subband_actual: usize = 0;
        let mut band_encoding: u16 = 3;
        let mut quant: i32 = 1;
        let mut codebook: u8 = 0;
        let mut difference_coding = false;
        let mut sample_type: u16 = 0;
        let mut frame_type: u16 = 0;
        let mut frame_index: u16 = 0;
        let mut progressive = true;
        let mut sample_flags_seen = false;
        let mut transform_type: Option<u16> = if self.alloc_transform == Some(2) {
            Some(2)
        } else {
            None
        };
        let mut prescale = [0u8; 8];
        let mut prescale_seen = false;
        let mut sar_x: u32 = 0;
        let mut sar_y: u32 = 0;
        let mut pending_hp_w: usize = 0;
        let mut pending_hp_h: usize = 0;
        let mut peak = PeakState::default();
        let mut header_finalized = false;
        let mut temporal_second_frame = false;

        for ch in &mut self.channels {
            ch.reset_read_flags();
        }

        let cb = codebooks();
        let mut pos = 0usize;

        while pos + 4 <= packet.len() {
            let tagu = u16::from_be_bytes([packet[pos], packet[pos + 1]]);
            let data = u16::from_be_bytes([packet[pos + 2], packet[pos + 3]]);
            pos += 4;

            let tag = tagu as i16;
            let abstag = tag.unsigned_abs();
            let abs_tag8 = ((tagu >> 8) as i8).unsigned_abs();

            if (0x60..=0x6F).contains(&abs_tag8) {
                // Large 24-bit container chunk length: inner tags follow immediately.
                continue;
            }

            if (0x4000..=0x40FF).contains(&abstag) {
                // Opaque small chunk payload of `data * 4` bytes.
                if abstag == 0x4001 {
                    peak.level = 0;
                }
                let skip = (data as usize).checked_mul(4)?;
                if pos.checked_add(skip)? > packet.len() {
                    return None;
                }
                pos += skip;
                continue;
            }

            match tag {
                TAG_SAMPLE_FLAGS => {
                    progressive = (data & 0x0001) != 0;
                    sample_flags_seen = true;
                }
                TAG_FRAME_TYPE => frame_type = data,
                TAG_IMAGE_WIDTH => coded_width = data as usize,
                TAG_IMAGE_HEIGHT => coded_height = data as usize,
                TAG_CHANNEL_COUNT => {
                    if data == 0 || data > 4 {
                        return None;
                    }
                }
                TAG_SUBBAND_COUNT => {
                    let sc = data as usize;
                    if sc != SUBBAND_COUNT_2D && sc != SUBBAND_COUNT_3D {
                        return None;
                    }
                }
                TAG_CHANNEL_NUMBER => {
                    channel_num = data as usize;
                    subband_num = 0;
                    level = 0;
                    subband_actual = 0;
                    pending_hp_w = 0;
                    pending_hp_h = 0;
                }
                TAG_SUBBAND_NUMBER => {
                    let t = transform_type.unwrap_or(0);
                    if subband_num != 0 && data == 1 && (t == 0 || t == 2) {
                        level += 1;
                    }
                    subband_num = data as usize;
                    let max_levels = if t == 2 { DWT_LEVELS_3D } else { DWT_LEVELS_2D };
                    if level >= max_levels || subband_num > 3 {
                        return None;
                    }
                    if channel_num >= planes {
                        return None;
                    }
                    if pending_hp_w >= 3 && pending_hp_h >= 3 {
                        let b = &mut self.channels[channel_num].bands[level][subband_num];
                        b.width = pending_hp_w;
                        b.stride = align_up(pending_hp_w, 8);
                        b.height = pending_hp_h;
                    }
                }
                TAG_SUBBAND_BAND => {
                    let t = transform_type.unwrap_or(0);
                    let idx = data as usize;
                    if (t == 0 && idx >= SUBBAND_COUNT_2D)
                        || (t == 2 && idx >= SUBBAND_COUNT_3D && idx != 255)
                    {
                        return None;
                    }
                    subband_actual = idx;
                }
                TAG_QUANTIZATION => quant = data as i32,
                TAG_PRESCALE_TABLE => {
                    for (i, slot) in prescale.iter_mut().enumerate() {
                        *slot = ((data >> (14 - i * 2)) & 0x3) as u8;
                    }
                    prescale_seen = true;
                }
                TAG_BAND_ENCODING => {
                    if data == 0 || data > 5 {
                        return None;
                    }
                    band_encoding = data;
                }
                TAG_LOWPASS_WIDTH => {
                    if channel_num >= planes {
                        return None;
                    }
                    let w = data as usize;
                    self.channels[channel_num].bands[0][0].width = w;
                    self.channels[channel_num].bands[0][0].stride = w;
                }
                TAG_LOWPASS_HEIGHT => {
                    if channel_num >= planes {
                        return None;
                    }
                    self.channels[channel_num].bands[0][0].height = data as usize;
                }
                TAG_SAMPLE_TYPE => sample_type = data,
                TAG_TRANSFORM_TYPE => {
                    if data > 2 || data == 1 {
                        return None;
                    }
                    if transform_type.is_none() {
                        transform_type = Some(data);
                    }
                }
                TAG_FRAME_INDEX => frame_index = data,
                TAG_SAMPLE_INDEX_TABLE => {
                    let skip = (data as usize).checked_mul(4)?;
                    if pos.checked_add(skip)? > packet.len() {
                        return None;
                    }
                    pos += skip;
                }
                TAG_HIGHPASS_WIDTH => {
                    if data < 3 || channel_num >= planes {
                        return None;
                    }
                    let w = data as usize;
                    pending_hp_w = w;
                    let b = &mut self.channels[channel_num].bands[level][subband_num];
                    b.width = w;
                    b.stride = align_up(w, 8);
                }
                TAG_HIGHPASS_HEIGHT => {
                    if data < 3 || channel_num >= planes {
                        return None;
                    }
                    let h = data as usize;
                    pending_hp_h = h;
                    self.channels[channel_num].bands[level][subband_num].height = h;
                }
                TAG_BAND_WIDTH => {
                    if data < 3 || channel_num >= planes {
                        return None;
                    }
                    let w = data as usize;
                    let b = &mut self.channels[channel_num].bands[level][subband_num];
                    b.width = w;
                    b.stride = align_up(w, 8);
                }
                TAG_BAND_HEIGHT => {
                    if data < 3 || channel_num >= planes {
                        return None;
                    }
                    self.channels[channel_num].bands[level][subband_num].height = data as usize;
                }
                TAG_INPUT_FORMAT => {
                    if !format_explicit {
                        let fmt = match data {
                            100..=105 => EncodedFormat::Bayer,
                            122..=128 => EncodedFormat::Rgb444,
                            30 => EncodedFormat::Rgba4444,
                            _ => EncodedFormat::Yuv422,
                        };
                        coded_format = Some(fmt);
                        planes = fmt.plane_count();
                    }
                }
                TAG_BAND_CODING_FLAGS => {
                    codebook = (data & 0x0F) as u8;
                    difference_coding = ((data >> 4) & 1) != 0;
                }
                TAG_PRECISION => {
                    if data != 10 && data != 12 {
                        return None;
                    }
                    bpc = data as u8;
                }
                TAG_ENCODED_FORMAT => {
                    let fmt = match data {
                        1 => EncodedFormat::Yuv422,
                        2 => EncodedFormat::Bayer,
                        3 => EncodedFormat::Rgb444,
                        4 => EncodedFormat::Rgba4444,
                        _ => return None,
                    };
                    coded_format = Some(fmt);
                    format_explicit = true;
                    planes = fmt.plane_count();
                }
                TAG_PICTURE_ASPECT_X => sar_x = data as u32,
                TAG_PICTURE_ASPECT_Y => sar_y = data as u32,
                TAG_LOWPASS_PRECISION => {}
                t if t == -TAG_DISPLAY_HEIGHT => display_height = data as usize,
                t if t == -TAG_DISPLAY_WIDTH => display_width = data as usize,
                t if t == -TAG_PEAK_OFFSET_LOW => {
                    peak.offset = (peak.offset & !0xFFFF) | (data as i32 & 0xFFFF);
                    peak.base_pos = pos;
                    peak.level = 0;
                }
                t if t == -TAG_PEAK_OFFSET_HIGH => {
                    peak.offset = (peak.offset & 0xFFFF) | ((data as i32 & 0xFFFF) << 16);
                    peak.base_pos = pos;
                    peak.level = 0;
                }
                t if t == -TAG_PEAK_LEVEL => {
                    if peak.offset != 0 {
                        let target = (peak.base_pos as isize)
                            .checked_add(peak.offset as isize)?
                            .checked_sub(4)?;
                        if target < 0 || (target as usize) > packet.len() {
                            return None;
                        }
                        peak.read_pos = target as usize;
                        peak.level = data as i32;
                    }
                }
                _ => {
                    let _ = (
                        abstag == TAG_VERSION_MAJOR
                            || abstag == TAG_VERSION_MINOR
                            || abstag == TAG_VERSION_REVISION
                            || abstag == TAG_VERSION_EDIT
                            || abstag == TAG_VERSION,
                    );
                }
            }

            if channel_num >= planes {
                return None;
            }

            // Reject header tags reappearing after coefficient decoding started.
            if header_finalized && (coded_width != 0 || coded_height != 0 || coded_format.is_some())
            {
                return None;
            }

            // Finalize frame header on the first lowpass CoefficientSegment.
            if tag == TAG_BITSTREAM_MARKER
                && data == MARKER_COEFFICIENT_SEGMENT
                && !header_finalized
            {
                let fmt = coded_format?;
                let t = transform_type.unwrap_or(0);
                transform_type = Some(t);
                let factor = if fmt.is_bayer() { 2 } else { 1 };
                let lp = self.channels[channel_num].bands[0][0];

                let mut w = coded_width.checked_mul(factor)?;
                let mut h = coded_height.checked_mul(factor)?;
                if w == 0 {
                    w = if self.alloc_width != 0 {
                        self.alloc_width
                    } else {
                        lp.width.checked_mul(factor)?.checked_mul(8)?
                    };
                }
                if h == 0 {
                    h = if self.alloc_height != 0 {
                        self.alloc_height
                    } else {
                        lp.height.checked_mul(factor)?.checked_mul(8)?
                    };
                }
                if w == 0
                    || h == 0
                    || w > MAX_DIM
                    || h > MAX_DIM
                    || w.saturating_mul(h) > MAX_PIXELS
                {
                    return None;
                }

                let eff_disp_h = if display_height > 0 {
                    let dh = display_height.checked_mul(factor)?;
                    if dh > h {
                        return None;
                    }
                    dh
                } else {
                    h
                };
                let eff_disp_w = if display_width > 0 {
                    let dw = display_width.checked_mul(factor)?;
                    if dw > w {
                        return None;
                    }
                    dw
                } else {
                    w
                };

                self.configure_planes(w, h, fmt, t);
                self.alloc_bpc = bpc;
                self.alloc_progressive = if fmt.is_bayer() {
                    true
                } else if sample_flags_seen {
                    progressive
                } else {
                    true
                };
                self.alloc_disp_width = eff_disp_w;
                self.alloc_disp_height = eff_disp_h;

                coded_width = 0;
                coded_height = 0;
                coded_format = None;
                header_finalized = true;
            } else if tag == TAG_FRAME_INDEX
                && data == 1
                && sample_type == 1
                && frame_type == 2
                && self.alloc_transform == Some(2)
                && self.alloc_width > 0
                && self.alloc_height > 0
            {
                // Second frame of a 3D temporal pair reuses cached temporal buffers.
                coded_width = 0;
                coded_height = 0;
                coded_format = None;
                header_finalized = true;
                temporal_second_frame = true;
            }

            if subband_actual == 255 {
                continue;
            }

            // Decode uncompressed lowpass subband (subband 0).
            if tag == TAG_BITSTREAM_MARKER && data == MARKER_COEFFICIENT_SEGMENT {
                if !header_finalized || self.alloc_width == 0 || self.alloc_height == 0 {
                    return None;
                }
                let meta = self.channels[channel_num].bands[0][0];
                if meta.width < 3 || meta.height < 3 {
                    return None;
                }
                let max_w = align_up(self.channels[channel_num].width, 8) / 8 + 8;
                let max_h = align_up(self.channels[channel_num].height, 8) / 8 + 8;
                if meta.width > max_w || meta.height > max_h {
                    return None;
                }
                let count = meta.width.checked_mul(meta.height)?;
                let byte_len = count.checked_mul(2)?;
                if pos.checked_add(byte_len)? > packet.len() {
                    return None;
                }

                let dst = &mut self.channels[channel_num].subband[subband_actual];
                dst.resize(count, 0);
                for (k, chunk) in packet[pos..pos + byte_len].as_chunks::<2>().0.iter().enumerate() {
                    dst[k] = i16::from_be_bytes([chunk[0], chunk[1]]);
                }
                pos += byte_len;

                // Align to 4-byte tag boundary.
                let pad = (4 - (pos & 3)) & 3;
                if pos.checked_add(pad)? > packet.len() {
                    return None;
                }
                pos += pad;

                self.channels[channel_num].bands[0][0].read_ok = true;
            } else if tag == TAG_BAND_HEADER || tag == TAG_BAND_SECOND_PASS {
                if !header_finalized || self.alloc_width == 0 || self.alloc_height == 0 {
                    return None;
                }
                let meta = self.channels[channel_num].bands[level][subband_num];
                if meta.width < 3 || meta.height < 3 || meta.stride < meta.width {
                    return None;
                }
                let max_dim = self.channels[channel_num]
                    .width
                    .max(self.channels[channel_num].height)
                    + 64;
                if meta.stride > max_dim || meta.height > max_dim {
                    return None;
                }
                let expected = meta.height.checked_mul(meta.stride)?;
                let is_second_pass = tag == TAG_BAND_SECOND_PASS;

                let dst = &mut self.channels[channel_num].subband[subband_actual];
                if is_second_pass {
                    if dst.len() < expected {
                        dst.resize(expected, 0);
                    }
                } else {
                    dst.clear();
                    dst.resize(expected, 0);
                }

                let t = transform_type.unwrap_or(0);
                let eff_cb = if codebook == 0 && t == 2 && subband_actual == 7 {
                    1
                } else {
                    codebook
                };
                let table = if eff_cb == 0 { &cb.table0 } else { &cb.table1 };
                let lossless = band_encoding == 5;

                let mut br = BitReader::new(&packet[pos..]);
                let mut count = 0usize;

                loop {
                    let (run, raw_level) = table.decode(&mut br)?;
                    if run == 0 {
                        // Band-end escape marker.
                        break;
                    }
                    let run_usize = run as usize;
                    let next = count.checked_add(run_usize)?;
                    if next > expected {
                        return None;
                    }
                    let coeff = if lossless {
                        raw_level as i32
                    } else {
                        dequant_decompand(raw_level, quant, eff_cb)
                    };
                    if is_second_pass {
                        let q = quant as u16;
                        let hi = (coeff as u16).wrapping_mul(256);
                        for slot in &mut dst[count..next] {
                            let combined = (*slot as u16) | hi;
                            *slot = combined.wrapping_mul(q) as i16;
                        }
                    } else if coeff == 0 {
                        // Buffer is already zero-initialized.
                    } else {
                        let val = coeff as i16;
                        dst[count..next].fill(val);
                    }
                    count = next;
                }

                if br.overread() {
                    return None;
                }

                // Apply optional peak table replacement.
                if peak.level > 0 {
                    for slot in &mut dst[..count] {
                        if (slot.unsigned_abs() as i32) > peak.level {
                            if peak.read_pos + 2 > packet.len() {
                                return None;
                            }
                            *slot = i16::from_le_bytes([
                                packet[peak.read_pos],
                                packet[peak.read_pos + 1],
                            ]);
                            peak.read_pos += 2;
                        }
                    }
                }

                // Apply optional horizontal differential decoding.
                if difference_coding {
                    let row_w = meta.width;
                    let total_diff = meta.height.checked_mul(row_w)?;
                    if total_diff <= dst.len() {
                        for row in 0..meta.height {
                            let base = row * row_w;
                            for x in 1..row_w {
                                dst[base + x] = dst[base + x].wrapping_add(dst[base + x - 1]);
                            }
                        }
                    }
                }

                let bytes_used = align_up((br.bits_consumed() + 7) >> 3, 4);
                if pos.checked_add(bytes_used)? > packet.len() {
                    return None;
                }
                pos += bytes_used;

                self.channels[channel_num].bands[level][subband_num].read_ok = true;
                codebook = 0;
            }
        }

        if !header_finalized || self.alloc_width == 0 || self.alloc_height == 0 {
            return None;
        }
        let fmt = self.alloc_format?;
        let t = self.alloc_transform?;
        let plane_count = fmt.plane_count();
        let bpc = self.alloc_bpc;
        let max_val = (1i32 << bpc) - 1;
        let is_prog = if fmt.is_bayer() {
            true
        } else {
            self.alloc_progressive
        };

        let shift_l0 = if prescale_seen {
            prescale[2]
        } else if bpc == 12 {
            2
        } else {
            0
        };
        let shift_l1 = if prescale_seen { prescale[1] } else { 2 };

        let disp_w = self.alloc_disp_width;
        let disp_h = self.alloc_disp_height;

        if !temporal_second_frame {
            // Verify every required subband was present in the bitstream.
            let max_levels = if t == 2 { DWT_LEVELS_3D } else { DWT_LEVELS_2D };
            for p in 0..plane_count {
                for lv in 0..max_levels {
                    if t == 2 && (lv == 2 || lv == 5) {
                        continue;
                    }
                    let start_o = usize::from(lv > 0);
                    for o in start_o..4 {
                        if !self.channels[p].bands[lv][o].read_ok {
                            return None;
                        }
                    }
                }
            }
        }

        let sar = if sar_x > 0 && sar_y > 0 && sar_x != sar_y {
            Some((sar_x, sar_y))
        } else {
            None
        };

        let field_order = if is_prog {
            FieldOrder::Progressive
        } else if default_interlaced_order == FieldOrder::BottomFirst {
            FieldOrder::BottomFirst
        } else {
            FieldOrder::TopFirst
        };

        let (chroma_sx, _) = fmt.chroma_shifts();

        if fmt.is_bayer() {
            let sub_w = self.alloc_width / 2;
            let sub_h = self.alloc_height / 2;
            let mut sub_planes = Vec::with_capacity(4);
            for p in 0..4 {
                let plane_out = if temporal_second_frame {
                    self.synthesize_temporal_second(p, sub_w, sub_h, is_prog, max_val)?
                } else if t == 2 {
                    self.synthesize_3d(
                        p,
                        sub_w,
                        sub_h,
                        is_prog,
                        shift_l0,
                        shift_l1,
                        max_val,
                        sample_type == 1,
                    )?
                } else {
                    self.synthesize_2d(p, sub_w, sub_h, is_prog, shift_l0, shift_l1, max_val)?
                };
                sub_planes.push(plane_out);
            }
            let (g, b, r) = demosaic_bayer_to_gbr(
                &sub_planes[0],
                &sub_planes[1],
                &sub_planes[2],
                &sub_planes[3],
                sub_w,
                sub_h,
                disp_w,
                disp_h,
                bpc,
            );
            return Some(DecodedCineForm {
                format: fmt,
                width: disp_w,
                height: disp_h,
                bit_depth: bpc,
                field_order: FieldOrder::Progressive,
                sar,
                planes: vec![g, b, r],
                y_stride: disp_w,
                c_stride: disp_w,
            });
        }

        // YUV 4:2:2 (3 planes), RGB 4:4:4 (3 planes), or RGBA 4:4:4:4 (4 planes).
        let disp_cw = if matches!(fmt, EncodedFormat::Yuv422) {
            (disp_w + 1) >> chroma_sx
        } else {
            disp_w
        };

        let mut out_planes: Vec<Vec<u16>> = vec![Vec::new(); plane_count];
        for p in 0..plane_count {
            let act_plane = match p {
                1 => 2,
                2 => 1,
                other => other,
            };
            let out_w = if act_plane == 0 || !matches!(fmt, EncodedFormat::Yuv422) {
                disp_w
            } else {
                disp_cw
            };
            let out_h = disp_h;

            let mut plane_buf = if temporal_second_frame {
                self.synthesize_temporal_second(p, out_w, out_h, is_prog, max_val)?
            } else if t == 2 {
                self.synthesize_3d(
                    p,
                    out_w,
                    out_h,
                    is_prog,
                    shift_l0,
                    shift_l1,
                    max_val,
                    sample_type == 1 && frame_index == 0,
                )?
            } else {
                self.synthesize_2d(p, out_w, out_h, is_prog, shift_l0, shift_l1, max_val)?
            };

            if fmt == EncodedFormat::Rgba4444 && act_plane == 3 {
                decompand_alpha(&mut plane_buf);
            }
            out_planes[act_plane] = plane_buf;
        }

        Some(DecodedCineForm {
            format: fmt,
            width: disp_w,
            height: disp_h,
            bit_depth: bpc,
            field_order,
            sar,
            planes: out_planes,
            y_stride: disp_w,
            c_stride: disp_cw,
        })
    }

    fn configure_planes(&mut self, w: usize, h: usize, fmt: EncodedFormat, transform: u16) {
        if self.alloc_width == w
            && self.alloc_height == h
            && self.alloc_format == Some(fmt)
            && self.alloc_transform == Some(transform)
        {
            return;
        }
        let (sx, sy) = fmt.chroma_shifts();
        let bayer = fmt.is_bayer();
        for i in 0..fmt.plane_count() {
            let pw = if i > 0 || bayer { w >> sx } else { w };
            let ph = if i > 0 || bayer { h >> sy } else { h };
            self.channels[i].width = pw;
            self.channels[i].height = ph;
        }
        self.alloc_width = w;
        self.alloc_height = h;
        self.alloc_format = Some(fmt);
        self.alloc_transform = Some(transform);
    }

    /// Runs the 3-level 2D inverse wavelet synthesis on channel `p`.
    #[allow(clippy::too_many_arguments)]
    fn synthesize_2d(
        &mut self,
        p: usize,
        out_w: usize,
        out_h: usize,
        progressive: bool,
        shift_l0: u8,
        shift_l1: u8,
        max_val: i32,
    ) -> Option<Vec<u16>> {
        let ch = &mut self.channels[p];

        // Level 0 (coarsest -> mid)
        let b0_lp = ch.bands[0][0];
        let b0_hp = ch.bands[0][1];
        let w0 = b0_lp.width;
        let h0 = b0_lp.height;
        let s0 = b0_hp.stride;
        if w0 < 3 || h0 < 3 || s0 < w0 {
            return None;
        }
        validate_band(&ch.subband[0], w0, h0, w0)?;
        validate_band(&ch.subband[1], w0, h0, s0)?;
        validate_band(&ch.subband[2], w0, h0, s0)?;
        validate_band(&ch.subband[3], w0, h0, s0)?;

        let l0_v_len = w0.checked_mul(h0 * 2)?;
        ch.tmp_l.resize(l0_v_len, 0);
        ch.tmp_h.resize(l0_v_len, 0);
        vert_synth(&ch.subband[0], w0, &ch.subband[2], s0, &mut ch.tmp_l, w0, w0, h0);
        vert_synth(&ch.subband[1], s0, &ch.subband[3], s0, &mut ch.tmp_h, w0, w0, h0);

        let ll1_w = w0 * 2;
        let ll1_h = h0 * 2;
        ch.ll_buf.resize(ll1_w.checked_mul(ll1_h)?, 0);
        horiz_synth(
            &ch.tmp_l,
            w0,
            &ch.tmp_h,
            w0,
            &mut ch.ll_buf,
            ll1_w,
            w0,
            ll1_h,
            shift_l0,
        );

        // Level 1 (mid -> fine)
        let b1 = ch.bands[1][1];
        let w1 = b1.width;
        let h1 = b1.height;
        let s1 = b1.stride;
        if w1 < 3 || h1 < 3 || s1 < w1 || w1 > ll1_w || h1 > ll1_h {
            return None;
        }
        validate_band(&ch.subband[4], w1, h1, s1)?;
        validate_band(&ch.subband[5], w1, h1, s1)?;
        validate_band(&ch.subband[6], w1, h1, s1)?;

        let l1_v_len = w1.checked_mul(h1 * 2)?;
        ch.tmp_l.resize(l1_v_len, 0);
        ch.tmp_h.resize(l1_v_len, 0);
        vert_synth(&ch.ll_buf, ll1_w, &ch.subband[5], s1, &mut ch.tmp_l, w1, w1, h1);
        vert_synth(&ch.subband[4], s1, &ch.subband[6], s1, &mut ch.tmp_h, w1, w1, h1);

        let ll2_w = w1 * 2;
        let ll2_h = h1 * 2;
        ch.ll_buf.resize(ll2_w.checked_mul(ll2_h)?, 0);
        horiz_synth(
            &ch.tmp_l,
            w1,
            &ch.tmp_h,
            w1,
            &mut ch.ll_buf,
            ll2_w,
            w1,
            ll2_h,
            shift_l1,
        );

        // Level 2 (fine -> output)
        let b2 = ch.bands[2][1];
        let w2 = b2.width;
        let h2 = b2.height;
        let s2 = b2.stride;
        if w2 < 3 || h2 < 3 || s2 < w2 || w2 > ll2_w || h2 > ll2_h {
            return None;
        }
        if out_w > w2 * 2 || out_h > h2 * 2 {
            return None;
        }
        validate_band(&ch.subband[7], w2, h2, s2)?;
        validate_band(&ch.subband[8], w2, h2, s2)?;
        validate_band(&ch.subband[9], w2, h2, s2)?;

        let mut out = vec![0u16; out_w.checked_mul(out_h)?];
        if progressive {
            let l2_v_len = w2.checked_mul(h2 * 2)?;
            ch.tmp_l.resize(l2_v_len, 0);
            ch.tmp_h.resize(l2_v_len, 0);
            vert_synth(&ch.ll_buf, ll2_w, &ch.subband[8], s2, &mut ch.tmp_l, w2, w2, h2);
            vert_synth(&ch.subband[7], s2, &ch.subband[9], s2, &mut ch.tmp_h, w2, w2, h2);
            horiz_synth_to_u16(
                &ch.tmp_l,
                w2,
                &ch.tmp_h,
                w2,
                &mut out,
                out_w,
                out_w,
                out_h,
                w2,
                max_val,
            );
        } else {
            let row_w = w2 * 2;
            let l2_h_len = row_w.checked_mul(h2)?;
            ch.tmp_l.resize(l2_h_len, 0);
            ch.tmp_h.resize(l2_h_len, 0);
            horiz_synth(&ch.ll_buf, ll2_w, &ch.subband[7], s2, &mut ch.tmp_l, row_w, w2, h2, 0);
            horiz_synth(
                &ch.subband[8],
                s2,
                &ch.subband[9],
                s2,
                &mut ch.tmp_h,
                row_w,
                w2,
                h2,
                0,
            );
            interlaced_vert_synth_to_u16(
                &ch.tmp_l,
                row_w,
                &ch.tmp_h,
                row_w,
                &mut out,
                out_w,
                out_w,
                out_h,
                max_val,
            );
        }

        Some(out)
    }

    /// Runs 3D temporal + spatial wavelet synthesis (`transform_type == 2`).
    #[allow(clippy::too_many_arguments)]
    fn synthesize_3d(
        &mut self,
        p: usize,
        out_w: usize,
        out_h: usize,
        progressive: bool,
        shift_l0: u8,
        shift_l1: u8,
        max_val: i32,
        return_second_now: bool,
    ) -> Option<Vec<u16>> {
        let ch = &mut self.channels[p];

        // Level 0 (coarsest -> mid)
        let b0_lp = ch.bands[0][0];
        let b0_hp = ch.bands[0][1];
        let w0 = b0_lp.width;
        let h0 = b0_lp.height;
        let s0 = b0_hp.stride;
        if w0 < 3 || h0 < 3 || s0 < w0 {
            return None;
        }
        validate_band(&ch.subband[0], w0, h0, w0)?;
        validate_band(&ch.subband[1], w0, h0, s0)?;
        validate_band(&ch.subband[2], w0, h0, s0)?;
        validate_band(&ch.subband[3], w0, h0, s0)?;

        let l0_v_len = w0.checked_mul(h0 * 2)?;
        ch.tmp_l.resize(l0_v_len, 0);
        ch.tmp_h.resize(l0_v_len, 0);
        vert_synth(&ch.subband[0], w0, &ch.subband[2], s0, &mut ch.tmp_l, w0, w0, h0);
        vert_synth(&ch.subband[1], s0, &ch.subband[3], s0, &mut ch.tmp_h, w0, w0, h0);

        let ll1_w = w0 * 2;
        let ll1_h = h0 * 2;
        ch.ll_buf.resize(ll1_w.checked_mul(ll1_h)?, 0);
        horiz_synth(
            &ch.tmp_l,
            w0,
            &ch.tmp_h,
            w0,
            &mut ch.ll_buf,
            ll1_w,
            w0,
            ll1_h,
            shift_l0,
        );

        // Level 1 low-temporal branch (subbands 4, 5, 6)
        let b1 = ch.bands[1][1];
        let w1 = b1.width;
        let h1 = b1.height;
        let s1 = b1.stride;
        if w1 < 3 || h1 < 3 || s1 < w1 || w1 > ll1_w || h1 > ll1_h {
            return None;
        }
        validate_band(&ch.subband[4], w1, h1, s1)?;
        validate_band(&ch.subband[5], w1, h1, s1)?;
        validate_band(&ch.subband[6], w1, h1, s1)?;
        validate_band(&ch.subband[7], w1, h1, s1)?;
        validate_band(&ch.subband[8], w1, h1, s1)?;
        validate_band(&ch.subband[9], w1, h1, s1)?;
        validate_band(&ch.subband[10], w1, h1, s1)?;

        let l1_v_len = w1.checked_mul(h1 * 2)?;
        ch.tmp_l.resize(l1_v_len, 0);
        ch.tmp_h.resize(l1_v_len, 0);
        vert_synth(&ch.ll_buf, ll1_w, &ch.subband[5], s1, &mut ch.tmp_l, w1, w1, h1);
        vert_synth(&ch.subband[4], s1, &ch.subband[6], s1, &mut ch.tmp_h, w1, w1, h1);

        let ll2_w = w1 * 2;
        let ll2_h = h1 * 2;
        let ll2_len = ll2_w.checked_mul(ll2_h)?;
        ch.ll_buf.resize(ll2_len, 0);
        horiz_synth(
            &ch.tmp_l,
            w1,
            &ch.tmp_h,
            w1,
            &mut ch.ll_buf,
            ll2_w,
            w1,
            ll2_h,
            shift_l1,
        );

        // Level 1 high-temporal branch (subbands 7, 8, 9, 10)
        vert_synth(&ch.subband[7], s1, &ch.subband[9], s1, &mut ch.tmp_l, w1, w1, h1);
        vert_synth(&ch.subband[8], s1, &ch.subband[10], s1, &mut ch.tmp_h, w1, w1, h1);
        let mut temp_hi = vec![0i16; ll2_len];
        horiz_synth(&ch.tmp_l, w1, &ch.tmp_h, w1, &mut temp_hi, ll2_w, w1, ll2_h, 0);

        // Temporal inverse Haar pass
        let b4 = ch.bands[4][1];
        let w2 = b4.width;
        let h2 = b4.height;
        let s2 = b4.stride;
        if w2 < 3 || h2 < 3 || s2 < w2 || w2 > ll2_w || h2 > ll2_h {
            return None;
        }
        if out_w > w2 * 2 || out_h > h2 * 2 {
            return None;
        }
        for sb_idx in 11..=16 {
            validate_band(&ch.subband[sb_idx], w2, h2, s2)?;
        }

        inverse_temporal_pass(&mut ch.ll_buf, &mut temp_hi, ll2_w, w2, h2);

        if progressive {
            let l2_v_len = w2.checked_mul(h2 * 2)?;
            ch.tmp_l.resize(l2_v_len, 0);
            ch.tmp_h.resize(l2_v_len, 0);
            vert_synth(&ch.ll_buf, ll2_w, &ch.subband[15], s2, &mut ch.tmp_l, w2, w2, h2);
            vert_synth(&ch.subband[14], s2, &ch.subband[16], s2, &mut ch.tmp_h, w2, w2, h2);

            ch.frame2_l.resize(l2_v_len, 0);
            ch.frame2_h.resize(l2_v_len, 0);
            vert_synth(&temp_hi, ll2_w, &ch.subband[12], s2, &mut ch.frame2_l, w2, w2, h2);
            vert_synth(&ch.subband[11], s2, &ch.subband[13], s2, &mut ch.frame2_h, w2, w2, h2);
            ch.frame2_w = w2;
            ch.frame2_h_rows = h2 * 2;
            ch.frame2_stride = w2;

            let (src_l, src_h) = if return_second_now {
                (&ch.frame2_l[..], &ch.frame2_h[..])
            } else {
                (&ch.tmp_l[..], &ch.tmp_h[..])
            };
            let mut out = vec![0u16; out_w.checked_mul(out_h)?];
            horiz_synth_to_u16(src_l, w2, src_h, w2, &mut out, out_w, out_w, out_h, w2, max_val);
            Some(out)
        } else {
            let row_w = w2 * 2;
            let l2_h_len = row_w.checked_mul(h2)?;
            ch.tmp_l.resize(l2_h_len, 0);
            ch.tmp_h.resize(l2_h_len, 0);
            horiz_synth(&ch.ll_buf, ll2_w, &ch.subband[14], s2, &mut ch.tmp_l, row_w, w2, h2, 0);
            horiz_synth(&ch.subband[15], s2, &ch.subband[16], s2, &mut ch.tmp_h, row_w, w2, h2, 0);

            ch.frame2_l.resize(l2_h_len, 0);
            ch.frame2_h.resize(l2_h_len, 0);
            horiz_synth(&temp_hi, ll2_w, &ch.subband[11], s2, &mut ch.frame2_l, row_w, w2, h2, 0);
            horiz_synth(&ch.subband[12], s2, &ch.subband[13], s2, &mut ch.frame2_h, row_w, w2, h2, 0);
            ch.frame2_w = w2;
            ch.frame2_h_rows = h2;
            ch.frame2_stride = row_w;

            let (src_l, src_h) = if return_second_now {
                (&ch.frame2_l[..], &ch.frame2_h[..])
            } else {
                (&ch.tmp_l[..], &ch.tmp_h[..])
            };
            let mut out = vec![0u16; out_w.checked_mul(out_h)?];
            interlaced_vert_synth_to_u16(
                src_l, row_w, src_h, row_w, &mut out, out_w, out_w, out_h, max_val,
            );
            Some(out)
        }
    }

    fn synthesize_temporal_second(
        &self,
        p: usize,
        out_w: usize,
        out_h: usize,
        progressive: bool,
        max_val: i32,
    ) -> Option<Vec<u16>> {
        let ch = &self.channels[p];
        if ch.frame2_w < 3 || ch.frame2_stride == 0 {
            return None;
        }
        let mut out = vec![0u16; out_w.checked_mul(out_h)?];
        if progressive {
            if ch.frame2_l.len() < ch.frame2_stride.checked_mul(out_h)?
                || ch.frame2_h.len() < ch.frame2_stride.checked_mul(out_h)?
                || out_w > ch.frame2_w * 2
            {
                return None;
            }
            horiz_synth_to_u16(
                &ch.frame2_l,
                ch.frame2_stride,
                &ch.frame2_h,
                ch.frame2_stride,
                &mut out,
                out_w,
                out_w,
                out_h,
                ch.frame2_w,
                max_val,
            );
        } else {
            let pairs = out_h.div_ceil(2);
            if ch.frame2_l.len() < ch.frame2_stride.checked_mul(pairs)?
                || ch.frame2_h.len() < ch.frame2_stride.checked_mul(pairs)?
                || out_w > ch.frame2_stride
            {
                return None;
            }
            interlaced_vert_synth_to_u16(
                &ch.frame2_l,
                ch.frame2_stride,
                &ch.frame2_h,
                ch.frame2_stride,
                &mut out,
                out_w,
                out_w,
                out_h,
                max_val,
            );
        }
        Some(out)
    }
}

#[inline]
fn validate_band(buf: &[i16], width: usize, height: usize, stride: usize) -> Option<()> {
    if stride < width || height == 0 {
        return None;
    }
    let needed = (height - 1).checked_mul(stride)?.checked_add(width)?;
    if buf.len() < needed {
        return None;
    }
    Some(())
}
