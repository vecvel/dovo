//! Dovo's VP9 decoder (VP9 bitstream specification v0.6) for `V_VP9` tracks.
//! Profiles 0-3: 8/10/12-bit, 4:2:0 / 4:2:2 / 4:4:0 / 4:4:4, YUV or RGB, superframes,
//! invisible/altref frames, tile decoding, and loop filter.

pub mod constants;
pub mod frame_state;
pub mod loop_filter;
pub mod prediction;
pub mod probabilities;
pub mod reconstruction;
pub mod residual;
pub mod tables;
pub mod tile;
pub mod transform;

use std::cell::UnsafeCell;
use std::sync::Arc;

use dovo_base::threads::{VpxProgress, cores, pipeline};
use crate::decoders::video::{
    ChromaSiting, FieldOrder, VideoColour, VideoDecoder, VideoPicture,
};
use crate::decoders::video::vpx::bool_decoder::{BitReader, BoolDecoder};
use crate::decoders::video::vpx::override_colour;
use crate::decoders::video::vpx::picture::{VpxAnyPicture, VpxPicture, VpxPicturePool, VpxSample};
use crate::types::{Colour, Track};

use constants as c;
use frame_state::{Vp9FrameState, Vp9Reference};
use loop_filter::{Vp9LoopFilter, Vp9LoopFilterLevels};
use probabilities::{DEFAULT_PROBS, adapt_coefficients, adapt_non_coefficients, count, prob};
use reconstruction::Vp9Reconstructor;
use tile::{Vp9FrameRaw, Vp9TileParserState, Vp9TileWorker};

struct SyncCell<T>(UnsafeCell<T>);
unsafe impl<T: Send> Sync for SyncCell<T> {}

impl<T> SyncCell<T> {
    fn new(v: T) -> Self {
        Self(UnsafeCell::new(v))
    }
    #[allow(clippy::mut_from_ref)]
    unsafe fn get_mut(&self) -> &mut T {
        unsafe { &mut *self.0.get() }
    }
}

#[derive(Default)]
struct Header {
    show_existing: bool,
    show_index: usize,
    show_frame: bool,
    error_resilient: bool,
    intra_only: bool,
    reset_frame_context: i32,
    refresh_flags: i32,
    ref_idx: [usize; 3],
    refresh_frame_context: bool,
    frame_parallel: bool,
    context_idx: usize,
    filter_level: i32,
    sharpness: usize,
    base_q: i32,
    delta_q_y_dc: i32,
    delta_q_uv_dc: i32,
    delta_q_uv_ac: i32,
    tile_cols_log2: usize,
    tile_rows_log2: usize,
    header_size: usize,
    /// The saved probability contexts this frame resets to the defaults (setup_past_independence),
    /// applied once the frame has decoded: all four, or the one numbered.
    reset_contexts: ContextReset,
}

#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum ContextReset {
    #[default]
    None,
    All,
    One(usize),
}

struct Vp9SamplePath<P: VpxSample> {
    pool: VpxPicturePool<P>,
    reconstructors: Vec<Vp9Reconstructor<P>>,
}

impl<P: VpxSample> Vp9SamplePath<P> {
    fn new() -> Self {
        Self {
            pool: VpxPicturePool::new(96),
            reconstructors: Vec::new(),
        }
    }

    fn ensure_reconstructors(&mut self, count: usize) {
        while self.reconstructors.len() < count {
            self.reconstructors.push(Vp9Reconstructor::new());
        }
    }
}

pub struct Vp9Decoder {
    width: usize,
    height: usize,
    default_duration_ns: Option<i64>,
    track_colour: Colour,

    ref_slots: [Option<VpxAnyPicture>; 8],
    frame_contexts: [[u8; prob::SIZE]; 4],
    probs: [u8; prob::SIZE],
    counts: [u32; count::SIZE],
    f: Vp9FrameState,
    parsers: Vec<Vp9TileParserState>,
    loop_filter: Vp9LoopFilter,
    progress: VpxProgress,
    low_depth: Vp9SamplePath<u8>,
    high_depth: Vp9SamplePath<u16>,
    needs_key_frame: bool,

    // Colour configuration (kept for inter frames).
    profile: i32,
    bit_depth: u8,
    color_space: i32,
    color_range: i32,
    subsampling_x: usize,
    subsampling_y: usize,

    // compute_image_size history (7.2.6).
    size_initialized: bool,
    last_width: usize,
    last_height: usize,
    last_show_frame: bool,
    frame_type: i32,
    last_frame_type: i32,

    // Loop filter deltas and segmentation persist across frames.
    lf_delta_enabled: bool,
    lf_ref_deltas: [i32; 4],
    lf_mode_deltas: [i32; 2],
    seg_abs_or_delta: bool,
}

impl Vp9Decoder {
    pub fn new(track: &Track) -> Option<Self> {
        let defaults = *DEFAULT_PROBS;
        Some(Self {
            width: track.width.max(0) as usize,
            height: track.height.max(0) as usize,
            default_duration_ns: track.default_duration_ns,
            track_colour: track.colour.clone(),
            ref_slots: std::array::from_fn(|_| None),
            frame_contexts: [defaults; 4],
            probs: [0; prob::SIZE],
            counts: [0; count::SIZE],
            f: Vp9FrameState::new(),
            parsers: Vec::new(),
            loop_filter: Vp9LoopFilter::new(),
            progress: VpxProgress::new(64),
            low_depth: Vp9SamplePath::new(),
            high_depth: Vp9SamplePath::new(),
            needs_key_frame: true,
            profile: 0,
            bit_depth: 8,
            color_space: 0,
            color_range: 0,
            subsampling_x: 1,
            subsampling_y: 1,
            size_initialized: false,
            last_width: 0,
            last_height: 0,
            last_show_frame: false,
            frame_type: 0,
            last_frame_type: 0,
            lf_delta_enabled: false,
            lf_ref_deltas: [1, 0, -1, -1],
            lf_mode_deltas: [0, 0],
            seg_abs_or_delta: false,
        })
    }

    fn make_picture(&self, picture: &VpxAnyPicture) -> VideoPicture {
        let is_rgb = self.color_space == 7;
        let bit_depth = picture.bit_depth();
        let mut color = match self.color_space {
            1 | 3 => VideoColour {
                matrix: Some(6),
                primaries: Some(6),
                transfer: Some(6),
                full_range: false,
            },
            2 => VideoColour {
                matrix: Some(1),
                primaries: Some(1),
                transfer: Some(1),
                full_range: false,
            },
            4 => VideoColour {
                matrix: Some(7),
                primaries: Some(7),
                transfer: Some(7),
                full_range: false,
            },
            5 => VideoColour {
                matrix: Some(9),
                primaries: Some(9),
                transfer: Some(if bit_depth > 8 { 14 } else { 1 }),
                full_range: false,
            },
            7 => VideoColour {
                matrix: None,
                primaries: Some(1),
                transfer: Some(13),
                full_range: false,
            },
            _ => VideoColour::default(),
        };
        color.full_range = self.color_range == 1;
        color = override_colour(color, &self.track_colour);
        if is_rgb {
            color.matrix = None;
        }
        let planes = match picture {
            VpxAnyPicture::U8(p) => p.to_picture_planes(),
            VpxAnyPicture::U16(p) => p.to_picture_planes(),
        };
        VideoPicture {
            planes,
            width: picture.width(),
            height: picture.height(),
            bit_depth,
            chroma_shift_x: picture.chroma_shift_x(),
            chroma_shift_y: picture.chroma_shift_y(),
            is_rgb,
            pts_ns: 0,
            duration_ns: self.default_duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: color,
            chroma_siting: ChromaSiting::Left,
            sar: None,
        }
    }

    /// Splits a packet into its frames (Annex B); a packet without a superframe index is one frame.
    pub fn superframe_frames(data: &[u8]) -> Vec<(usize, usize)> {
        let count = data.len();
        if count == 0 {
            return Vec::new();
        }
        let last = data[count - 1];
        if (last & 0xE0) == 0xC0 {
            let frames = (last & 7) as usize + 1;
            let size_bytes = ((last >> 3) & 3) as usize + 1;
            let index_size = 2 + frames * size_bytes;
            if count >= index_size && data[count - index_size] == last {
                let mut result = Vec::with_capacity(frames);
                let mut p = count - index_size + 1;
                let mut offset = 0usize;
                for _ in 0..frames {
                    let mut size = 0usize;
                    for j in 0..size_bytes {
                        size |= (data[p + j] as usize) << (8 * j);
                    }
                    p += size_bytes;
                    if offset + size > count - index_size {
                        break;
                    }
                    if size > 0 {
                        result.push((offset, size));
                    }
                    offset += size;
                }
                return result;
            }
        }
        vec![(0, count)]
    }

    // MARK: Frame (6.1)

    fn decode_frame(&mut self, data: &[u8]) -> Result<Option<VpxAnyPicture>, ()> {
        let mut r = BitReader::new(data);
        let mut h = Header::default();
        self.parse_uncompressed_header(&mut r, &mut h)?;
        if h.show_existing {
            if self.needs_key_frame {
                return Ok(None);
            }
            return Ok(self.ref_slots[h.show_index].clone());
        }
        r.byte_align();
        let compressed_start = r.byte_position();
        if h.header_size == 0 || compressed_start + h.header_size > data.len() || r.overrun() {
            return Err(());
        }

        let reset = match h.reset_contexts {
            ContextReset::None => false,
            ContextReset::All => true,
            ContextReset::One(i) => i == h.context_idx,
        };
        if reset {
            self.probs.copy_from_slice(&*DEFAULT_PROBS);
        } else {
            self.probs.copy_from_slice(&self.frame_contexts[h.context_idx]);
        }
        let adapt = !h.error_resilient && !h.frame_parallel;
        self.f.counts_enabled = adapt;
        if adapt {
            self.counts.fill(0);
        }

        let mut bool = BoolDecoder::vp9(&data[compressed_start..compressed_start + h.header_size]).ok_or(())?;
        self.parse_compressed_header(&mut bool);

        if h.filter_level > 0 {
            let levels = self.loop_filter_levels(&h);
            self.loop_filter.prepare(&levels);
        }
        let tiles = &data[compressed_start + h.header_size..];
        let picture = if self.bit_depth == 8 {
            let mut path = std::mem::replace(&mut self.low_depth, Vp9SamplePath::new());
            let res = self.decode_picture(&mut path, tiles, &h);
            self.low_depth = path;
            let pic = res?;
            VpxAnyPicture::U8(pic)
        } else {
            let mut path = std::mem::replace(&mut self.high_depth, Vp9SamplePath::new());
            let res = self.decode_picture(&mut path, tiles, &h);
            self.high_depth = path;
            let pic = res?;
            VpxAnyPicture::U16(pic)
        };

        match h.reset_contexts {
            ContextReset::None => {}
            ContextReset::All => self.frame_contexts.fill(*DEFAULT_PROBS),
            ContextReset::One(i) => self.frame_contexts[i].copy_from_slice(&*DEFAULT_PROBS),
        }
        if adapt {
            let saved = &self.frame_contexts[h.context_idx];
            for range in prob::LOAD_RANGES {
                self.probs[range.clone()].copy_from_slice(&saved[range]);
            }
            let update_factor = if self.f.frame_is_intra {
                112
            } else if self.last_frame_type == 0 {
                128
            } else {
                112
            };
            adapt_coefficients(&mut self.probs, &self.counts, update_factor);
            if !self.f.frame_is_intra {
                for range in prob::LOAD2_RANGES {
                    self.probs[range.clone()].copy_from_slice(&saved[range]);
                }
                adapt_non_coefficients(
                    &mut self.probs,
                    &self.counts,
                    self.f.interp_filter == c::SWITCHABLE,
                    self.f.tx_mode == c::TX_MODE_SELECT,
                    self.f.allow_high_precision_mv,
                );
            }
        }
        if h.refresh_frame_context {
            self.frame_contexts[h.context_idx].copy_from_slice(&self.probs);
        }

        if self.f.segmentation_enabled && self.f.segmentation_update_map {
            self.f.save_segmentation();
        }
        for i in 0..8 {
            if ((h.refresh_flags >> i) & 1) == 1 {
                self.ref_slots[i] = Some(picture.clone());
            }
        }
        self.f.save_motion_vectors();
        if self.f.frame_is_intra {
            self.needs_key_frame = false;
        }
        Ok(if h.show_frame { Some(picture) } else { None })
    }

    // MARK: Uncompressed header (6.2)

    fn parse_uncompressed_header(&mut self, r: &mut BitReader<'_>, h: &mut Header) -> Result<(), ()> {
        if r.f(2) != 2 {
            return Err(());
        }
        let low = r.f(1);
        let high = r.f(1);
        self.profile = (high << 1) + low;
        if self.profile == 3 {
            let _ = r.f(1);
        }
        h.show_existing = r.flag();
        if h.show_existing {
            h.show_index = r.f(3) as usize;
            return Ok(());
        }
        self.last_frame_type = self.frame_type;
        self.frame_type = r.f(1);
        h.show_frame = r.flag();
        h.error_resilient = r.flag();
        let (width, height): (usize, usize);
        if self.frame_type == 0 {
            Self::frame_sync_code(r)?;
            self.color_config(r)?;
            (width, height) = Self::frame_size(r);
            Self::render_size(r);
            h.refresh_flags = 0xFF;
            self.f.frame_is_intra = true;
        } else {
            h.intra_only = if h.show_frame { false } else { r.flag() };
            self.f.frame_is_intra = h.intra_only;
            h.reset_frame_context = if h.error_resilient { 0 } else { r.f(2) };
            if h.intra_only {
                Self::frame_sync_code(r)?;
                if self.profile > 0 {
                    self.color_config(r)?;
                } else {
                    self.color_space = 1;
                    self.subsampling_x = 1;
                    self.subsampling_y = 1;
                    self.bit_depth = 8;
                }
                h.refresh_flags = r.f(8);
                (width, height) = Self::frame_size(r);
                Self::render_size(r);
            } else {
                if self.needs_key_frame {
                    return Err(());
                }
                h.refresh_flags = r.f(8);
                for i in 0..3 {
                    h.ref_idx[i] = r.f(3) as usize;
                    self.f.sign_bias[1 + i] = r.flag();
                }
                let mut found_ref = false;
                let mut size = (0usize, 0usize);
                for i in 0..3 {
                    if r.flag() {
                        let Some(ref_pic) = &self.ref_slots[h.ref_idx[i]] else {
                            return Err(());
                        };
                        size = (ref_pic.width(), ref_pic.height());
                        found_ref = true;
                        break;
                    }
                }
                (width, height) = if found_ref { size } else { Self::frame_size(r) };
                Self::render_size(r);
                self.f.allow_high_precision_mv = r.flag();
                self.f.interp_filter = if r.flag() {
                    c::SWITCHABLE
                } else {
                    c::LITERAL_TO_TYPE[r.f(2) as usize]
                };
            }
        }
        if width == 0 || height == 0 || width > 8192 || height > 8192 {
            return Err(());
        }
        self.compute_image_size(width, height, h);

        if !h.error_resilient {
            h.refresh_frame_context = r.flag();
            h.frame_parallel = r.flag();
        } else {
            h.refresh_frame_context = false;
            h.frame_parallel = true;
        }
        h.context_idx = r.f(2) as usize;
        if self.f.frame_is_intra || h.error_resilient {
            self.setup_past_independence();
            if self.frame_type == 0 || h.error_resilient || h.reset_frame_context == 3 {
                h.reset_contexts = ContextReset::All;
            } else if h.reset_frame_context == 2 {
                h.reset_contexts = ContextReset::One(h.context_idx);
            }
            h.context_idx = 0;
        }

        h.filter_level = r.f(6);
        h.sharpness = r.f(3) as usize;
        self.lf_delta_enabled = r.flag();
        if self.lf_delta_enabled && r.flag() {
            for i in 0..4 {
                if r.flag() {
                    self.lf_ref_deltas[i] = r.s(6);
                }
            }
            for i in 0..2 {
                if r.flag() {
                    self.lf_mode_deltas[i] = r.s(6);
                }
            }
        }

        h.base_q = r.f(8);
        h.delta_q_y_dc = if r.flag() { r.s(4) } else { 0 };
        h.delta_q_uv_dc = if r.flag() { r.s(4) } else { 0 };
        h.delta_q_uv_ac = if r.flag() { r.s(4) } else { 0 };
        self.f.lossless =
            h.base_q == 0 && h.delta_q_y_dc == 0 && h.delta_q_uv_dc == 0 && h.delta_q_uv_ac == 0;
        self.parse_segmentation(r);
        self.compute_dequantizers(h);

        let mut min_log2 = 0usize;
        while (64usize << min_log2) < self.f.sb64_cols {
            min_log2 += 1;
        }
        let mut max_log2 = 1usize;
        while (self.f.sb64_cols >> max_log2) >= 4 {
            max_log2 += 1;
        }
        max_log2 -= 1;
        h.tile_cols_log2 = min_log2;
        while h.tile_cols_log2 < max_log2 {
            if r.flag() {
                h.tile_cols_log2 += 1;
            } else {
                break;
            }
        }
        h.tile_rows_log2 = r.f(1) as usize;
        if h.tile_rows_log2 == 1 {
            h.tile_rows_log2 += r.f(1) as usize;
        }
        h.header_size = r.f(16) as usize;
        if r.overrun() {
            return Err(());
        }
        Ok(())
    }

    fn frame_sync_code(r: &mut BitReader<'_>) -> Result<(), ()> {
        if r.f(8) != 0x49 || r.f(8) != 0x83 || r.f(8) != 0x42 {
            Err(())
        } else {
            Ok(())
        }
    }

    fn color_config(&mut self, r: &mut BitReader<'_>) -> Result<(), ()> {
        self.bit_depth = if self.profile >= 2 {
            if r.flag() { 12 } else { 10 }
        } else {
            8
        };
        self.color_space = r.f(3);
        if self.color_space != 7 {
            self.color_range = r.f(1);
            if self.profile == 1 || self.profile == 3 {
                self.subsampling_x = r.f(1) as usize;
                self.subsampling_y = r.f(1) as usize;
                let _ = r.f(1);
            } else {
                self.subsampling_x = 1;
                self.subsampling_y = 1;
            }
        } else {
            self.color_range = 1;
            if self.profile == 1 || self.profile == 3 {
                self.subsampling_x = 0;
                self.subsampling_y = 0;
                let _ = r.f(1);
            } else {
                return Err(());
            }
        }
        Ok(())
    }

    fn frame_size(r: &mut BitReader<'_>) -> (usize, usize) {
        let w = r.f(16) as usize + 1;
        let h = r.f(16) as usize + 1;
        (w, h)
    }

    fn render_size(r: &mut BitReader<'_>) {
        if r.flag() {
            let _ = r.f(16);
            let _ = r.f(16);
        }
    }

    fn compute_image_size(&mut self, width: usize, height: usize, h: &Header) {
        let changed = !self.size_initialized || width != self.last_width || height != self.last_height;
        self.f.width = width;
        self.f.height = height;
        self.f.mi_cols = (width + 7) >> 3;
        self.f.mi_rows = (height + 7) >> 3;
        self.f.sb64_cols = (self.f.mi_cols + 7) >> 3;
        self.f.sb64_rows = (self.f.mi_rows + 7) >> 3;
        self.f.subsampling_x = self.subsampling_x;
        self.f.subsampling_y = self.subsampling_y;
        self.f.bit_depth = self.bit_depth;
        self.f.allocate();
        if changed {
            self.f.clear_segmentation(false);
        }
        self.f.use_prev_frame_mvs = self.size_initialized
            && !changed
            && self.last_show_frame
            && !h.error_resilient
            && !self.f.frame_is_intra;
        self.size_initialized = true;
        self.last_width = width;
        self.last_height = height;
        self.last_show_frame = h.show_frame;
        self.width = width;
        self.height = height;
    }

    fn setup_past_independence(&mut self) {
        self.f.feature_data.fill(0);
        self.f.feature_enabled.fill(false);
        self.seg_abs_or_delta = false;
        self.f.clear_segmentation(true);
        self.lf_delta_enabled = true;
        self.lf_ref_deltas = [1, 0, -1, -1];
        self.lf_mode_deltas = [0, 0];
        self.f.sign_bias = [false; 4];
    }

    fn parse_segmentation(&mut self, r: &mut BitReader<'_>) {
        self.f.segmentation_enabled = r.flag();
        self.f.segmentation_update_map = false;
        self.f.segmentation_temporal_update = false;
        if !self.f.segmentation_enabled {
            return;
        }
        self.f.segmentation_update_map = r.flag();
        if self.f.segmentation_update_map {
            for i in 0..7 {
                self.f.segmentation_tree_probs[i] = if r.flag() { r.f(8) as u8 } else { 255 };
            }
            self.f.segmentation_temporal_update = r.flag();
            for i in 0..3 {
                self.f.segmentation_pred_probs[i] = if self.f.segmentation_temporal_update {
                    if r.flag() { r.f(8) as u8 } else { 255 }
                } else {
                    255
                };
            }
        }
        if r.flag() {
            self.seg_abs_or_delta = r.flag();
            for i in 0..8 {
                for j in 0..4 {
                    let mut value = 0i32;
                    let enabled = r.flag();
                    self.f.feature_enabled[i * 4 + j] = enabled;
                    if enabled {
                        value = r.f(c::SEGMENTATION_FEATURE_BITS[j]);
                        if c::SEGMENTATION_FEATURE_SIGNED[j] && r.flag() {
                            value = -value;
                        }
                    }
                    self.f.feature_data[i * 4 + j] = value;
                }
            }
        }
    }

    fn compute_dequantizers(&mut self, h: &Header) {
        let table = ((self.bit_depth as usize - 8) >> 1) * 256;
        let dc = |q: i32| tables::DC_Q_LOOKUP[table + q.clamp(0, 255) as usize];
        let ac = |q: i32| tables::AC_Q_LOOKUP[table + q.clamp(0, 255) as usize];
        for s in 0..8 {
            let mut q = h.base_q;
            if self.f.seg_feature_active(s, c::SEG_LVL_ALT_Q) {
                let data = self.f.feature_data[s * 4 + c::SEG_LVL_ALT_Q];
                q = (if self.seg_abs_or_delta { data } else { h.base_q + data }).clamp(0, 255);
            }
            self.f.dequant[s * 4] = dc(q + h.delta_q_y_dc);
            self.f.dequant[s * 4 + 1] = ac(q);
            self.f.dequant[s * 4 + 2] = dc(q + h.delta_q_uv_dc);
            self.f.dequant[s * 4 + 3] = ac(q + h.delta_q_uv_ac);
        }
    }

    fn loop_filter_levels(&self, h: &Header) -> Vp9LoopFilterLevels {
        let mut out = Vp9LoopFilterLevels {
            levels: [0; 64],
            sharpness: h.sharpness,
        };
        let shift = h.filter_level >> 5;
        for s in 0..8 {
            let mut lvl_seg = h.filter_level;
            if self.f.seg_feature_active(s, c::SEG_LVL_ALT_L) {
                let data = self.f.feature_data[s * 4 + c::SEG_LVL_ALT_L];
                lvl_seg = (if self.seg_abs_or_delta {
                    data
                } else {
                    h.filter_level + data
                })
                .clamp(0, 63);
            }
            if !self.lf_delta_enabled {
                for i in 0..8 {
                    out.levels[s * 8 + i] = lvl_seg as u8;
                }
            } else {
                let intra = (lvl_seg + (self.lf_ref_deltas[0] << shift)).clamp(0, 63) as u8;
                out.levels[s * 8] = intra;
                out.levels[s * 8 + 1] = intra;
                for r in 1..4 {
                    for m in 0..2 {
                        let level =
                            (lvl_seg + (self.lf_ref_deltas[r] << shift) + (self.lf_mode_deltas[m] << shift))
                                .clamp(0, 63) as u8;
                        out.levels[s * 8 + r * 2 + m] = level;
                    }
                }
            }
        }
        out
    }

    // MARK: Compressed header (6.3)

    fn parse_compressed_header(&mut self, b: &mut BoolDecoder<'_>) {
        if self.f.lossless {
            self.f.tx_mode = 0;
        } else {
            self.f.tx_mode = b.literal(2) as usize;
            if self.f.tx_mode == 3 {
                self.f.tx_mode += b.literal(1) as usize;
            }
        }
        if self.f.tx_mode == c::TX_MODE_SELECT {
            for i in 0..2 {
                self.diff_update(b, prob::TX8 + i);
            }
            for i in 0..2 {
                for j in 0..2 {
                    self.diff_update(b, prob::TX16 + i * 2 + j);
                }
            }
            for i in 0..2 {
                for j in 0..3 {
                    self.diff_update(b, prob::TX32 + i * 3 + j);
                }
            }
        }
        let max_tx = c::TX_MODE_TO_BIGGEST_TX_SIZE[self.f.tx_mode];
        for tx_sz in 0..=max_tx {
            if b.literal(1) == 1 {
                for i in 0..2 {
                    for j in 0..2 {
                        for k in 0..6 {
                            let l_limit = if k == 0 { 3 } else { 6 };
                            for l in 0..l_limit {
                                for m in 0..3 {
                                    self.diff_update(
                                        b,
                                        prob::COEF + ((((tx_sz * 2 + i) * 2 + j) * 6 + k) * 6 + l) * 3 + m,
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
        for i in 0..3 {
            self.diff_update(b, prob::SKIP + i);
        }
        if self.f.frame_is_intra {
            self.f.reference_mode = c::SINGLE_REFERENCE;
            return;
        }
        for i in 0..21 {
            self.diff_update(b, prob::INTER_MODE + i);
        }
        if self.f.interp_filter == c::SWITCHABLE {
            for i in 0..8 {
                self.diff_update(b, prob::INTERP_FILTER + i);
            }
        }
        for i in 0..4 {
            self.diff_update(b, prob::IS_INTER + i);
        }
        let mut compound_allowed = false;
        for i in 1..3 {
            if self.f.sign_bias[i + 1] != self.f.sign_bias[1] {
                compound_allowed = true;
            }
        }
        self.f.reference_mode = c::SINGLE_REFERENCE;
        if compound_allowed {
            if b.literal(1) == 1 {
                self.f.reference_mode = if b.literal(1) == 1 {
                    c::REFERENCE_MODE_SELECT
                } else {
                    c::COMPOUND_REFERENCE
                };
            }
            if self.f.sign_bias[1] == self.f.sign_bias[2] {
                self.f.comp_fixed_ref = c::ALTREF_FRAME;
                self.f.comp_var_ref = (c::LAST_FRAME, c::GOLDEN_FRAME);
            } else if self.f.sign_bias[1] == self.f.sign_bias[3] {
                self.f.comp_fixed_ref = c::GOLDEN_FRAME;
                self.f.comp_var_ref = (c::LAST_FRAME, c::ALTREF_FRAME);
            } else {
                self.f.comp_fixed_ref = c::LAST_FRAME;
                self.f.comp_var_ref = (c::GOLDEN_FRAME, c::ALTREF_FRAME);
            }
        }
        if self.f.reference_mode == c::REFERENCE_MODE_SELECT {
            for i in 0..5 {
                self.diff_update(b, prob::COMP_MODE + i);
            }
        }
        if self.f.reference_mode != c::COMPOUND_REFERENCE {
            for i in 0..5 {
                self.diff_update(b, prob::SINGLE_REF + i * 2);
                self.diff_update(b, prob::SINGLE_REF + i * 2 + 1);
            }
        }
        if self.f.reference_mode != c::SINGLE_REFERENCE {
            for i in 0..5 {
                self.diff_update(b, prob::COMP_REF + i);
            }
        }
        for i in 0..36 {
            self.diff_update(b, prob::Y_MODE + i);
        }
        for i in 0..48 {
            self.diff_update(b, prob::PARTITION + i);
        }
        for j in 0..3 {
            self.mv_update(b, prob::MV_JOINT + j);
        }
        for i in 0..2 {
            self.mv_update(b, prob::MV_SIGN + i);
            for j in 0..10 {
                self.mv_update(b, prob::MV_CLASS + i * 10 + j);
            }
            self.mv_update(b, prob::MV_CLASS0_BIT + i);
            for j in 0..10 {
                self.mv_update(b, prob::MV_BITS + i * 10 + j);
            }
        }
        for i in 0..2 {
            for j in 0..2 {
                for k in 0..3 {
                    self.mv_update(b, prob::MV_CLASS0_FR + (i * 2 + j) * 3 + k);
                }
            }
            for k in 0..3 {
                self.mv_update(b, prob::MV_FR + i * 3 + k);
            }
        }
        if self.f.allow_high_precision_mv {
            for i in 0..2 {
                self.mv_update(b, prob::MV_CLASS0_HP + i);
                self.mv_update(b, prob::MV_HP + i);
            }
        }
    }

    fn diff_update(&mut self, b: &mut BoolDecoder<'_>, index: usize) {
        if !b.read(252) {
            return;
        }
        let delta = if b.literal(1) == 0 {
            b.literal(4)
        } else if b.literal(1) == 0 {
            b.literal(4) + 16
        } else if b.literal(1) == 0 {
            b.literal(5) + 32
        } else {
            let v = b.literal(7);
            if v < 65 {
                v + 64
            } else {
                (v << 1) - 1 + b.literal(1)
            }
        };
        if delta >= 255 {
            return;
        }
        let v = tables::INV_MAP_TABLE[delta as usize] as i32;
        let mut m = self.probs[index] as i32 - 1;
        if (m << 1) <= 255 {
            m = 1 + Self::inv_recenter_nonneg(v, m);
        } else {
            m = 255 - Self::inv_recenter_nonneg(v, 255 - 1 - m);
        }
        self.probs[index] = m.clamp(1, 255) as u8;
    }

    #[inline(always)]
    fn inv_recenter_nonneg(v: i32, m: i32) -> i32 {
        if v > 2 * m {
            v
        } else if (v & 1) == 1 {
            m - ((v + 1) >> 1)
        } else {
            m + (v >> 1)
        }
    }

    #[inline]
    fn mv_update(&mut self, b: &mut BoolDecoder<'_>, index: usize) {
        if b.read(252) {
            self.probs[index] = ((b.literal(7) << 1) | 1) as u8;
        }
    }

    // MARK: Pictures and tiles (6.4)

    fn decode_picture<P: VpxSample>(
        &mut self,
        path: &mut Vp9SamplePath<P>,
        data: &[u8],
        h: &Header,
    ) -> Result<Arc<VpxPicture<P>>, ()>
    where
        VpxAnyPicture: TryAsPicture<P>,
    {
        let mut picture = path.pool.acquire(
            self.f.sb64_cols * 64,
            self.f.sb64_rows * 64,
            self.subsampling_x as u8,
            self.subsampling_y as u8,
        );
        picture.width = self.f.width;
        picture.height = self.f.height;
        picture.bit_depth = self.bit_depth;

        let mut references: [Option<Vp9Reference<'_, P>>; 3] = [None, None, None];
        self.f.reference_available = [false; 3];
        if !self.f.frame_is_intra {
            for (i, ref_out) in references.iter_mut().enumerate() {
                let Some(slot) = &self.ref_slots[h.ref_idx[i]] else {
                    continue;
                };
                let Some(ref_pic) = slot.try_as_picture() else {
                    continue;
                };
                if ref_pic.chroma_shift_x as usize != self.subsampling_x
                    || ref_pic.chroma_shift_y as usize != self.subsampling_y
                    || ref_pic.bit_depth != self.bit_depth
                    || 2 * self.f.width < ref_pic.width
                    || 2 * self.f.height < ref_pic.height
                    || self.f.width > 16 * ref_pic.width
                    || self.f.height > 16 * ref_pic.height
                {
                    continue;
                }
                *ref_out = Some(Vp9Reference {
                    picture: ref_pic,
                    width: ref_pic.width,
                    height: ref_pic.height,
                    x_scale: ((ref_pic.width << 14) / self.f.width) as isize,
                    y_scale: ((ref_pic.height << 14) / self.f.height) as isize,
                });
                self.f.reference_available[i] = true;
            }
        }

        let threads = if self.f.sb64_rows <= 2 { 1 } else { cores() };
        path.ensure_reconstructors(threads);
        let mut rec_cells: Vec<SyncCell<&mut Vp9Reconstructor<P>>> = path
            .reconstructors
            .iter_mut()
            .take(threads)
            .map(SyncCell::new)
            .collect();

        let res = Self::decode_tiles(
            &mut self.f,
            &self.probs,
            &mut self.counts,
            &mut self.parsers,
            &self.loop_filter,
            &mut self.progress,
            data,
            h,
            threads,
            &picture,
            &references,
            &mut rec_cells,
        );
        match res {
            Ok(()) => {
                picture.extend_edges(self.f.width, self.f.height);
                let arc = Arc::new(picture);
                path.pool.retain(Arc::clone(&arc));
                Ok(arc)
            }
            Err(()) => {
                path.pool.retain(Arc::new(picture));
                Err(())
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_tiles<P: VpxSample>(
        f: &mut Vp9FrameState,
        probs: &[u8; prob::SIZE],
        counts: &mut [u32; count::SIZE],
        parsers: &mut Vec<Vp9TileParserState>,
        loop_filter: &Vp9LoopFilter,
        progress: &mut VpxProgress,
        data: &[u8],
        h: &Header,
        threads: usize,
        picture: &VpxPicture<P>,
        references: &[Option<Vp9Reference<'_, P>>; 3],
        rec_cells: &mut [SyncCell<&mut Vp9Reconstructor<P>>],
    ) -> Result<(), ()> {
        let tile_cols = 1usize << h.tile_cols_log2;
        let tile_rows = 1usize << h.tile_rows_log2;
        f.clear_above_context();
        while parsers.len() < tile_cols {
            parsers.push(Vp9TileParserState::new());
        }

        let mut tiles = Vec::with_capacity(tile_rows * tile_cols);
        let mut p = 0usize;
        let mut remaining = data.len();
        for row in 0..tile_rows {
            for col in 0..tile_cols {
                let last_tile = row == tile_rows - 1 && col == tile_cols - 1;
                let mut size = remaining;
                if !last_tile {
                    if remaining < 4 {
                        return Err(());
                    }
                    size = ((data[p] as usize) << 24)
                        | ((data[p + 1] as usize) << 16)
                        | ((data[p + 2] as usize) << 8)
                        | (data[p + 3] as usize);
                    p += 4;
                    remaining -= 4;
                    if size > remaining {
                        return Err(());
                    }
                }
                tiles.push((p, size));
                p += size;
                remaining -= size;
            }
        }

        let offset = |n: usize, mis: usize, log2: usize| -> usize {
            let sbs = (mis + 7) >> 3;
            (((n * sbs) >> log2) << 3).min(mis)
        };
        let sb_cols = f.sb64_cols;
        let sb_rows = f.sb64_rows;
        let col_start: Vec<usize> = (0..=tile_cols).map(|i| offset(i, f.mi_cols, h.tile_cols_log2)).collect();
        let row_start: Vec<usize> = (0..=tile_rows).map(|i| offset(i, f.mi_rows, h.tile_rows_log2)).collect();
        let mut tile_of_column = vec![0usize; sb_cols];
        for t in 0..tile_cols {
            let start = col_start[t] >> 3;
            let end = ((col_start[t + 1] + 7) >> 3).min(sb_cols);
            for item in &mut tile_of_column[start..end] {
                *item = t;
            }
        }
        let mut tile_row_of_row = vec![0usize; sb_rows];
        for t in 0..tile_rows {
            let start = row_start[t] >> 3;
            let end = ((row_start[t + 1] + 7) >> 3).min(sb_rows);
            for item in &mut tile_row_of_row[start..end] {
                *item = t;
            }
        }

        let slots = sb_rows.min(threads + 1);
        f.store.prepare(slots, sb_cols, f.subsampling_x, f.subsampling_y);

        let f_raw = Vp9FrameRaw {
            mi_cols: f.mi_cols,
            mi_rows: f.mi_rows,
            subsampling_x: f.subsampling_x,
            subsampling_y: f.subsampling_y,
            bit_depth: f.bit_depth,
            frame_is_intra: f.frame_is_intra,
            lossless: f.lossless,
            tx_mode: f.tx_mode,
            interp_filter: f.interp_filter,
            allow_high_precision_mv: f.allow_high_precision_mv,
            reference_mode: f.reference_mode,
            comp_fixed_ref: f.comp_fixed_ref,
            comp_var_ref: f.comp_var_ref,
            sign_bias: f.sign_bias,
            use_prev_frame_mvs: f.use_prev_frame_mvs,
            segmentation_enabled: f.segmentation_enabled,
            segmentation_update_map: f.segmentation_update_map,
            segmentation_temporal_update: f.segmentation_temporal_update,
            segmentation_tree_probs: f.segmentation_tree_probs,
            segmentation_pred_probs: f.segmentation_pred_probs,
            feature_enabled: f.feature_enabled,
            feature_data: f.feature_data,
            dequant: f.dequant,
            reference_available: f.reference_available,
            mi_sizes: f.mi_sizes.as_mut_ptr(),
            tx_sizes: f.tx_sizes.as_mut_ptr(),
            skips: f.skips.as_mut_ptr(),
            y_modes: f.y_modes.as_mut_ptr(),
            segment_ids: f.segment_ids.as_mut_ptr(),
            prev_segment_ids: f.prev_segment_ids.as_ptr(),
            interp_filters: f.interp_filters.as_mut_ptr(),
            ref_frames: f.ref_frames.as_mut_ptr(),
            sub_modes: f.sub_modes.as_mut_ptr(),
            sub_mvs: f.sub_mvs.as_mut_ptr(),
            prev_ref_frames: f.prev_ref_frames.as_ptr(),
            prev_mvs: f.prev_mvs.as_ptr(),
            above_nonzero: [
                f.above_nonzero[0].as_mut_ptr(),
                f.above_nonzero[1].as_mut_ptr(),
                f.above_nonzero[2].as_mut_ptr(),
            ],
            above_partition: f.above_partition.as_mut_ptr(),
            above_seg_pred: f.above_seg_pred.as_mut_ptr(),
            store_sb_cols: f.store.sb_cols,
            store_coef_per_sb: f.store.coef_per_superblock,
            store_tx_per_sb: f.store.tx_per_superblock,
            store_coefficients: f.store.coefficients.as_mut_ptr(),
            store_blocks: f.store.blocks.as_mut_ptr(),
            store_transforms: f.store.transforms.as_mut_ptr(),
            store_block_counts: f.store.block_counts.as_mut_ptr(),
        };

        let active: Vec<SyncCell<Vp9TileWorker<'_>>> = parsers
            .iter_mut()
            .take(tile_cols)
            .map(|st| SyncCell::new(Vp9TileWorker::new(&f_raw, probs, st, f.counts_enabled)))
            .collect();

        let parsed = 0usize;
        let built = sb_rows * tile_cols;
        let filtered = built + sb_rows;
        progress.reset(filtered + sb_rows);
        let progress = &*progress;
        let do_filter = h.filter_level > 0;

        let filter_row = |r: usize| {
            let reader = if r + 1 < sb_rows { r + 1 } else { r };
            for col in 0..sb_cols {
                progress.wait(built + reader, (col + 2).min(sb_cols));
                if r > 0 {
                    progress.wait(filtered + r - 1, (col + 2).min(sb_cols));
                }
                loop_filter.superblock(f, picture, r, col);
                progress.publish(filtered + r, col + 1);
            }
        };

        let per_row = tile_cols + 1 + if do_filter { 1 } else { 0 };
        let jobs = sb_rows * per_row + if do_filter { 1 } else { 0 };

        pipeline(jobs, threads, |job, thread| {
            let g = job / per_row;
            let k = job % per_row;
            if g == sb_rows {
                if do_filter {
                    filter_row(sb_rows - 1);
                }
                return;
            }
            if k < tile_cols {
                let parser = unsafe { active[k].get_mut() };
                let tile_sbs = (col_start[k + 1] - col_start[k] + 7) >> 3;
                if g > 0 {
                    progress.wait(parsed + (g - 1) * tile_cols + k, tile_sbs);
                }
                if g >= slots {
                    progress.wait(built + g - slots, sb_cols);
                }
                let tile_row = tile_row_of_row[g];
                if g * 8 == row_start[tile_row] {
                    parser.mi_row_start = row_start[tile_row];
                    parser.mi_row_end = row_start[tile_row + 1];
                    parser.mi_col_start = col_start[k];
                    parser.mi_col_end = col_start[k + 1];
                    let (t_off, t_size) = tiles[tile_row * tile_cols + k];
                    if let Some(reader) = BoolDecoder::vp9(&data[t_off..t_off + t_size]) {
                        parser.bool = reader;
                    } else {
                        parser.bool = BoolDecoder::empty();
                        if parser.mi_col_end > parser.mi_col_start {
                            parser.corrupt = true;
                        }
                    }
                }
                parser.parse_superblock_row(g * 8, g % slots, |done| {
                    progress.publish(parsed + g * tile_cols + k, done);
                });
                if parser.bool.overran() {
                    parser.corrupt = true;
                }
            } else if k == tile_cols {
                let rec = unsafe { rec_cells[thread].get_mut() };
                for (col, &t) in tile_of_column.iter().enumerate() {
                    progress.wait(parsed + g * tile_cols + t, col - (col_start[t] >> 3) + 1);
                    if g > 0 {
                        progress.wait(built + g - 1, (col + 2).min(sb_cols));
                    }
                    rec.superblock(f, picture, references, g % slots, col);
                    progress.publish(built + g, col + 1);
                }
            } else if g > 0 && do_filter {
                filter_row(g - 1);
            }
        });

        let mut any_corrupt = false;
        for w_cell in active {
            let w = w_cell.0.into_inner();
            if w.corrupt {
                any_corrupt = true;
            }
            if f.counts_enabled {
                for (dst, &src) in counts.iter_mut().zip(w.state.counts.iter()) {
                    *dst = dst.wrapping_add(src);
                }
            }
        }
        if any_corrupt {
            f.store.clear_coefficients();
            return Err(());
        }
        Ok(())
    }
}

trait TryAsPicture<P: VpxSample> {
    fn try_as_picture(&self) -> Option<&VpxPicture<P>>;
}

impl TryAsPicture<u8> for VpxAnyPicture {
    fn try_as_picture(&self) -> Option<&VpxPicture<u8>> {
        match self {
            Self::U8(p) => Some(p),
            Self::U16(_) => None,
        }
    }
}

impl TryAsPicture<u16> for VpxAnyPicture {
    fn try_as_picture(&self) -> Option<&VpxPicture<u16>> {
        match self {
            Self::U8(_) => None,
            Self::U16(p) => Some(p),
        }
    }
}

impl VideoDecoder for Vp9Decoder {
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
            return Vec::new();
        }
        let mut shown = Vec::new();
        for (offset, size) in Self::superframe_frames(packet) {
            match self.decode_frame(&packet[offset..offset + size]) {
                Ok(Some(pic)) => shown.push(pic),
                Ok(None) => {}
                Err(()) => {
                    // The saved probability contexts and references are as before the frame; the
                    // rest of its header state is set again by the next key or intra-only frame,
                    // where decoding resumes.
                    self.needs_key_frame = true;
                    break;
                }
            }
        }
        let mut out = Vec::with_capacity(shown.len());
        let step = self.default_duration_ns.unwrap_or(0);
        for (i, picture) in shown.iter().enumerate() {
            let mut vp = self.make_picture(picture);
            vp.pts_ns = pts_ns + (i as i64) * step;
            out.push(vp);
        }
        out
    }

    fn reset(&mut self) {
        self.needs_key_frame = true;
        self.ref_slots = std::array::from_fn(|_| None);
        self.f.reference_available = [false; 3];
    }
}
