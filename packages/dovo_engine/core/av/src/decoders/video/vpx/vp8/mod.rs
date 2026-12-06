//! Dovo's VP8 decoder (RFC 6386) for `V_VP8` tracks.

pub mod loop_filter;
pub mod modes;
pub mod reconstruction;
pub mod tables;

use std::cell::UnsafeCell;
use std::sync::Arc;

use dovo_base::threads::{VpxProgress, cores, pipeline};
use crate::decoders::video::{
    ChromaSiting, FieldOrder, VideoColour, VideoDecoder, VideoPicture,
};
use crate::decoders::video::vpx::bool_decoder::BoolDecoder;
use crate::decoders::video::vpx::override_colour;
use crate::decoders::video::vpx::picture::{VpxPicture, VpxPicturePool};
use crate::types::{Colour, Track};

use loop_filter::{Vp8EdgeParams, Vp8FilterView, prepare_loop_filter};
use modes::ModeContext;
use reconstruction::{Vp8FrameView, VpxPictureRef, filter_row, reconstruct_row};

/// A motion vector in eighth-pel units.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Vp8Mv {
    pub x: i16,
    pub y: i16,
}

impl Vp8Mv {
    #[inline(always)]
    pub fn is_zero(self) -> bool {
        self.x == 0 && self.y == 0
    }
}

/// Per-macroblock state kept across passes (and segment id across frames).
#[derive(Clone, Copy, Default)]
pub struct Vp8MacroblockInfo {
    pub y_mode: i8,
    pub uv_mode: i8,
    /// 0 intra, 1 last, 2 golden, 3 altref.
    pub ref_frame: u8,
    pub segment_id: u8,
    pub skip: bool,
    pub mv: Vp8Mv,
}

#[derive(Clone, Copy, Default)]
pub struct Vp8Dequant {
    pub y1: (i32, i32),
    pub y2: (i32, i32),
    pub uv: (i32, i32),
}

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

/// The largest picture decoded, in luma samples. The key frame header's 14-bit sizes allow
/// 16383 x 16383 (RFC 6386 9.2); the engine budgets for 8192 x 8192, the size of an 8K picture.
const MAX_PICTURE_SAMPLES: usize = 8192 * 8192;

pub struct Vp8Decoder {
    width: usize,
    height: usize,
    default_duration_ns: Option<i64>,
    track_colour: Colour,

    mb_cols: usize,
    mb_rows: usize,
    mb_stride: usize,
    have_key_frame: bool,

    // Frame header.
    key_frame: bool,
    version: usize,
    show_frame: bool,

    // Segmentation (9.3).
    segmentation_enabled: bool,
    update_segment_map: bool,
    segment_absolute: bool,
    segment_quant: [i32; 4],
    segment_filter_level: [i32; 4],
    segment_tree_probs: [u8; 3],

    // Loop filter (9.4).
    filter_simple: bool,
    filter_level: i32,
    filter_sharpness: i32,
    filter_delta_enabled: bool,
    filter_ref_deltas: [i32; 4],
    filter_mode_deltas: [i32; 4],

    // Quantizers (9.6).
    q_index: i32,
    q_deltas: [i32; 5],
    dequant: [Vp8Dequant; 4],

    // References (9.7, 9.8).
    refresh_golden: bool,
    refresh_altref: bool,
    copy_to_golden: i32,
    copy_to_altref: i32,
    sign_bias: [bool; 4],
    refresh_entropy: bool,
    refresh_last: bool,

    // Probabilities: coefficients [1056], mv [38], y modes [4], uv modes [3].
    coef_probs: [u8; 1056],
    mv_probs: [u8; 38],
    y_mode_probs: [u8; 4],
    uv_mode_probs: [u8; 3],
    saved_coef_probs: [u8; 1056],
    saved_mv_probs: [u8; 38],
    saved_y_mode_probs: [u8; 4],
    saved_uv_mode_probs: [u8; 3],

    skip_enabled: bool,
    skip_prob: u8,
    prob_intra: u8,
    prob_last: u8,
    prob_golden: u8,

    // Macroblock storage with a one-macroblock border on left and top.
    mb_info: Vec<Vp8MacroblockInfo>,
    mb_coded: Vec<u8>,
    b_modes: Vec<i8>,
    sub_mvs: Vec<Vp8Mv>,
    above_tokens: Vec<u8>,
    row_left_tokens: Vec<u8>,
    row_coefficients: Vec<i16>,
    progress: VpxProgress,

    filter_levels: [i32; 80],
    filter_params: [Vp8EdgeParams; 64],

    pool: VpxPicturePool<u8>,
    references: [Option<Arc<VpxPicture<u8>>>; 4],
    /// The last frame read past the end of a partition it decoded from.
    ran_out: bool,
}

impl Vp8Decoder {
    pub fn new(track: &Track) -> Option<Self> {
        Some(Self {
            width: track.width.max(0) as usize,
            height: track.height.max(0) as usize,
            default_duration_ns: track.default_duration_ns,
            track_colour: track.colour.clone(),
            mb_cols: 0,
            mb_rows: 0,
            mb_stride: 0,
            have_key_frame: false,
            key_frame: false,
            version: 0,
            show_frame: true,
            segmentation_enabled: false,
            update_segment_map: false,
            segment_absolute: false,
            segment_quant: [0; 4],
            segment_filter_level: [0; 4],
            segment_tree_probs: [255; 3],
            filter_simple: false,
            filter_level: 0,
            filter_sharpness: 0,
            filter_delta_enabled: false,
            filter_ref_deltas: [0; 4],
            filter_mode_deltas: [0; 4],
            q_index: 0,
            q_deltas: [0; 5],
            dequant: [Vp8Dequant::default(); 4],
            refresh_golden: false,
            refresh_altref: false,
            copy_to_golden: 0,
            copy_to_altref: 0,
            sign_bias: [false; 4],
            refresh_entropy: true,
            refresh_last: true,
            coef_probs: [0; 1056],
            mv_probs: [0; 38],
            y_mode_probs: [0; 4],
            uv_mode_probs: [0; 3],
            saved_coef_probs: [0; 1056],
            saved_mv_probs: [0; 38],
            saved_y_mode_probs: [0; 4],
            saved_uv_mode_probs: [0; 3],
            skip_enabled: false,
            skip_prob: 0,
            prob_intra: 0,
            prob_last: 0,
            prob_golden: 0,
            mb_info: Vec::new(),
            mb_coded: Vec::new(),
            b_modes: Vec::new(),
            sub_mvs: Vec::new(),
            above_tokens: Vec::new(),
            row_left_tokens: Vec::new(),
            row_coefficients: Vec::new(),
            progress: VpxProgress::new(64),
            filter_levels: [0; 80],
            filter_params: [Vp8EdgeParams::default(); 64],
            pool: VpxPicturePool::new(48),
            references: [None, None, None, None],
            ran_out: false,
        })
    }

    /// Decodes one frame. A frame that fails leaves the decoder waiting for the next key frame,
    /// which sets again everything a failed header may have changed (segmentation, loop filter
    /// deltas, probabilities); the picture size and references only change once the frame's
    /// partitions are known to be there.
    fn decode_frame(&mut self, data: &[u8]) -> Result<Option<Arc<VpxPicture<u8>>>, ()> {
        self.ran_out = false;
        let result = self.decode_frame_parts(data);
        if result.is_err() {
            self.have_key_frame = false;
        }
        result
    }

    fn decode_frame_parts(&mut self, data: &[u8]) -> Result<Option<Arc<VpxPicture<u8>>>, ()> {
        let count = data.len();
        if count < 3 {
            return Err(());
        }
        let tag = (data[0] as usize) | ((data[1] as usize) << 8) | ((data[2] as usize) << 16);
        let key_frame = (tag & 1) == 0;
        let version = (tag >> 1) & 7;
        let first_part_size = (tag >> 5) & 0x7FFFF;
        let mut offset = 3usize;
        let mut size = (self.width, self.height);
        if key_frame {
            if count < 10 || data[3] != 0x9D || data[4] != 0x01 || data[5] != 0x2A {
                return Err(());
            }
            let w = ((data[6] as usize) | ((data[7] as usize) << 8)) & 0x3FFF;
            let h = ((data[8] as usize) | ((data[9] as usize) << 8)) & 0x3FFF;
            if w == 0 || h == 0 || w * h > MAX_PICTURE_SAMPLES {
                return Err(());
            }
            offset = 10;
            size = (w, h);
        } else if !self.have_key_frame || self.mb_info.is_empty() {
            return Err(());
        }
        if version > 3 || count - offset < first_part_size {
            return Err(());
        }
        self.key_frame = key_frame;
        self.version = version;
        self.show_frame = ((tag >> 4) & 1) == 1;

        let mut bool = BoolDecoder::new(&data[offset..offset + first_part_size]);
        if self.key_frame {
            let _ = bool.bit();
            let _ = bool.bit();
        }
        self.parse_segmentation(&mut bool);
        self.parse_loop_filter(&mut bool);
        let (partitions, partition_count) =
            Self::setup_partitions(&mut bool, &data[offset + first_part_size..])?;
        if self.key_frame {
            (self.width, self.height) = size;
            self.setup_frame_size();
        }
        self.parse_quantizers(&mut bool);
        self.parse_reference_updates(&mut bool);
        if self.key_frame {
            self.coef_probs.copy_from_slice(&tables::DEFAULT_COEF_PROBS);
            self.mv_probs.copy_from_slice(&tables::DEFAULT_MV_PROBS);
            self.y_mode_probs.copy_from_slice(&tables::DEFAULT_Y_MODE_PROBS);
            self.uv_mode_probs.copy_from_slice(&tables::DEFAULT_UV_MODE_PROBS);
        }
        if !self.refresh_entropy {
            self.saved_coef_probs.copy_from_slice(&self.coef_probs);
            self.saved_mv_probs.copy_from_slice(&self.mv_probs);
            self.saved_y_mode_probs.copy_from_slice(&self.y_mode_probs);
            self.saved_uv_mode_probs.copy_from_slice(&self.uv_mode_probs);
        }
        self.parse_entropy_updates(&mut bool);
        self.compute_dequantizers();

        let mut picture = self.pool.acquire(self.mb_cols * 16, self.mb_rows * 16, 1, 1);
        picture.width = self.width;
        picture.height = self.height;
        picture.bit_depth = 8;
        Self::prepare_intra_borders(&picture);

        self.ran_out = self.decode_macroblocks(&picture, bool, partitions, partition_count);
        picture.extend_edges(self.mb_cols * 16, self.mb_rows * 16);

        if !self.refresh_entropy {
            self.coef_probs.copy_from_slice(&self.saved_coef_probs);
            self.mv_probs.copy_from_slice(&self.saved_mv_probs);
            self.y_mode_probs.copy_from_slice(&self.saved_y_mode_probs);
            self.uv_mode_probs.copy_from_slice(&self.saved_uv_mode_probs);
        }
        let arc = Arc::new(picture);
        self.pool.retain(Arc::clone(&arc));
        self.update_references(&arc);
        self.have_key_frame = true;
        Ok(if self.show_frame { Some(arc) } else { None })
    }

    fn setup_frame_size(&mut self) {
        let cols = (self.width + 15) >> 4;
        let rows = (self.height + 15) >> 4;
        if cols == self.mb_cols && rows == self.mb_rows && !self.mb_info.is_empty() {
            return;
        }
        self.mb_cols = cols;
        self.mb_rows = rows;
        self.mb_stride = cols + 1;
        let count = (cols + 1) * (rows + 1);
        self.mb_info.clear();
        self.mb_info.resize(count, Vp8MacroblockInfo::default());
        self.mb_coded.clear();
        self.mb_coded.resize(count, 0);
        self.b_modes.clear();
        self.b_modes.resize(count * 16, 0);
        self.sub_mvs.clear();
        self.sub_mvs.resize(count * 16, Vp8Mv::default());
        self.above_tokens.clear();
        self.above_tokens.resize(cols * 9, 0);
        self.row_left_tokens.clear();
        self.row_left_tokens.resize(rows * 9, 0);
        self.row_coefficients.clear();
        self.row_coefficients.resize(rows * 400, 0);
        self.references = [None, None, None, None];
        self.pool.clear();
    }

    /// Decodes the frame's macroblocks; returns whether the first partition or a token partition
    /// a macroblock row decoded from ran out of data, or the last partition is empty.
    fn decode_macroblocks<'a, 'b>(
        &'b mut self,
        picture: &'b VpxPicture<u8>,
        modes_reader: BoolDecoder<'a>,
        mut partitions: [BoolDecoder<'a>; 8],
        partition_count: usize,
    ) -> bool {
        let last_empty = partitions[partition_count - 1].is_empty();
        self.above_tokens.fill(0);
        let filter = self.filter_level > 0;
        if filter {
            let seg_base = [
                self.segment_filter_base(0),
                self.segment_filter_base(1),
                self.segment_filter_base(2),
                self.segment_filter_base(3),
            ];
            prepare_loop_filter(
                &mut self.filter_levels,
                &mut self.filter_params,
                &seg_base,
                self.filter_delta_enabled,
                &self.filter_ref_deltas,
                &self.filter_mode_deltas,
                self.filter_sharpness,
                self.key_frame,
            );
        }

        let refs = [
            self.references[0].as_ref().map(|p| VpxPictureRef { y: p.y(), u: p.u(), v: p.v() }),
            self.references[1].as_ref().map(|p| VpxPictureRef { y: p.y(), u: p.u(), v: p.v() }),
            self.references[2].as_ref().map(|p| VpxPictureRef { y: p.y(), u: p.u(), v: p.v() }),
            self.references[3].as_ref().map(|p| VpxPictureRef { y: p.y(), u: p.u(), v: p.v() }),
        ];

        let view = Vp8FrameView {
            mb_cols: self.mb_cols,
            mb_rows: self.mb_rows,
            mb_stride: self.mb_stride,
            info: self.mb_info.as_ptr(),
            coded: self.mb_coded.as_mut_ptr(),
            b_modes: self.b_modes.as_ptr(),
            sub_mvs: self.sub_mvs.as_ptr(),
            above_tokens: self.above_tokens.as_mut_ptr(),
            row_left_tokens: self.row_left_tokens.as_mut_ptr(),
            row_coefficients: self.row_coefficients.as_mut_ptr(),
            partitions: partitions.as_mut_ptr(),
            partition_count,
            coef_probs: &self.coef_probs,
            dequant: &self.dequant,
            picture,
            references: &refs,
            filters: if self.version == 0 {
                &tables::SIXTAP_FILTERS
            } else {
                &tables::BILINEAR_FILTERS
            },
            full_pixel: self.version == 3,
        };

        let filter_view = Vp8FilterView {
            picture,
            info: self.mb_info.as_ptr(),
            coded: self.mb_coded.as_ptr(),
            mb_stride: self.mb_stride,
            levels: &self.filter_levels,
            params: &self.filter_params,
            simple: self.filter_simple,
        };

        let has_ref = [
            self.references[0].is_some(),
            self.references[1].is_some(),
            self.references[2].is_some(),
            self.references[3].is_some(),
        ];
        let mode_ctx = SyncCell::new((
            modes_reader,
            ModeContext {
                mb_cols: self.mb_cols,
                mb_rows: self.mb_rows,
                mb_stride: self.mb_stride,
                key_frame: self.key_frame,
                update_segment_map: self.update_segment_map,
                segment_tree_probs: self.segment_tree_probs,
                skip_enabled: self.skip_enabled,
                skip_prob: self.skip_prob,
                prob_intra: self.prob_intra,
                prob_last: self.prob_last,
                prob_golden: self.prob_golden,
                sign_bias: self.sign_bias,
                has_ref,
                y_mode_probs: self.y_mode_probs,
                uv_mode_probs: self.uv_mode_probs,
                mv_probs: &self.mv_probs,
                mb_info: self.mb_info.as_mut_ptr(),
                b_modes: self.b_modes.as_mut_ptr(),
                sub_mvs: self.sub_mvs.as_mut_ptr(),
            },
        ));

        let rows = self.mb_rows;
        let cols = self.mb_cols;
        self.progress.reset(3 * rows);
        let parsed = 0usize;
        let built = rows;
        let filtered = 2 * rows;
        let per_row = if filter { 3 } else { 2 };
        let jobs = rows * per_row + if filter { 1 } else { 0 };
        // Rows of one token partition decode one after another, so a frame keeps about one
        // thread per partition busy, plus one for modes and filtering; more only wait (a
        // 48-megapixel single-partition frame on 8 cores: 2 threads 3% faster than 1, 3 threads
        // 24% slower).
        let threads = if rows <= 4 {
            1
        } else {
            cores().min(partition_count + 1)
        };

        pipeline(jobs, threads, |job, _| {
            let r = job / per_row;
            if r == rows {
                filter_row(&filter_view, &view, rows - 1, &self.progress, built, filtered);
                return;
            }
            match job % per_row {
                0 => {
                    if r > 0 {
                        self.progress.wait(parsed + r - 1, cols);
                    }
                    let (reader, ctx) = unsafe { mode_ctx.get_mut() };
                    ctx.parse_row(reader, r, |c| self.progress.publish(parsed + r, c));
                }
                1 => {
                    reconstruct_row(&view, r, &self.progress, parsed, built);
                }
                _ => {
                    if r > 0 {
                        filter_row(&filter_view, &view, r - 1, &self.progress, built, filtered);
                    }
                }
            }
        });
        let modes_ran_out = unsafe { mode_ctx.get_mut() }.0.ran_out();
        last_empty
            || modes_ran_out
            || partitions[..partition_count.min(rows)]
                .iter()
                .any(BoolDecoder::ran_out)
    }

    /// Whether the last frame decoded needed data past the end of a partition it read (or its
    /// last partition is empty). Such a frame decodes with zeros in place of the missing bits;
    /// a still-picture reader treats it as damaged, as the format's reference decoder does.
    pub fn ran_out(&self) -> bool {
        self.ran_out
    }

    // MARK: Header parts

    fn parse_segmentation(&mut self, bool: &mut BoolDecoder<'_>) {
        if self.key_frame {
            self.segmentation_enabled = false;
            self.segment_absolute = false;
            self.segment_quant = [0; 4];
            self.segment_filter_level = [0; 4];
            self.segment_tree_probs = [255; 3];
        }
        self.segmentation_enabled = bool.bit() == 1;
        if self.segmentation_enabled {
            self.update_segment_map = bool.bit() == 1;
            let update_data = bool.bit() == 1;
            if update_data {
                self.segment_absolute = bool.bit() == 1;
                for i in 0..4 {
                    self.segment_quant[i] = Self::optional_signed(bool, 7);
                }
                for i in 0..4 {
                    self.segment_filter_level[i] = Self::optional_signed(bool, 6);
                }
            }
            if self.update_segment_map {
                for i in 0..3 {
                    self.segment_tree_probs[i] = if bool.bit() == 1 {
                        bool.literal(8) as u8
                    } else {
                        255
                    };
                }
            }
        } else {
            self.update_segment_map = false;
        }
    }

    fn parse_loop_filter(&mut self, bool: &mut BoolDecoder<'_>) {
        if self.key_frame {
            self.filter_ref_deltas = [0; 4];
            self.filter_mode_deltas = [0; 4];
        }
        self.filter_simple = bool.bit() == 1;
        self.filter_level = bool.literal(6);
        self.filter_sharpness = bool.literal(3);
        self.filter_delta_enabled = bool.bit() == 1;
        if self.filter_delta_enabled && bool.bit() == 1 {
            for i in 0..4 {
                if bool.bit() == 1 {
                    self.filter_ref_deltas[i] = Self::signed_magnitude(bool, 6);
                }
            }
            for i in 0..4 {
                if bool.bit() == 1 {
                    self.filter_mode_deltas[i] = Self::signed_magnitude(bool, 6);
                }
            }
        }
    }

    fn setup_partitions<'a>(
        bool: &mut BoolDecoder<'_>,
        data: &'a [u8],
    ) -> Result<([BoolDecoder<'a>; 8], usize), ()> {
        let partition_count = 1usize << bool.literal(2);
        let sizes_length = 3 * (partition_count - 1);
        if data.len() < sizes_length {
            return Err(());
        }
        let mut partitions = [
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
            BoolDecoder::empty(),
        ];
        let mut p = sizes_length;
        let mut remaining = data.len() - sizes_length;
        for i in 0..partition_count {
            let mut size = remaining;
            if i < partition_count - 1 {
                let s = &data[3 * i..3 * i + 3];
                size = (s[0] as usize) | ((s[1] as usize) << 8) | ((s[2] as usize) << 16);
            }
            size = size.min(remaining);
            partitions[i] = BoolDecoder::new(&data[p..p + size]);
            p += size;
            remaining -= size;
        }
        Ok((partitions, partition_count))
    }

    fn parse_quantizers(&mut self, bool: &mut BoolDecoder<'_>) {
        self.q_index = bool.literal(7);
        for i in 0..5 {
            self.q_deltas[i] = Self::optional_signed(bool, 4);
        }
    }

    fn parse_reference_updates(&mut self, bool: &mut BoolDecoder<'_>) {
        if self.key_frame {
            self.refresh_golden = true;
            self.refresh_altref = true;
            self.copy_to_golden = 0;
            self.copy_to_altref = 0;
            self.sign_bias = [false; 4];
            self.refresh_entropy = bool.bit() == 1;
            self.refresh_last = true;
        } else {
            self.refresh_golden = bool.bit() == 1;
            self.refresh_altref = bool.bit() == 1;
            self.copy_to_golden = if self.refresh_golden { 0 } else { bool.literal(2) };
            self.copy_to_altref = if self.refresh_altref { 0 } else { bool.literal(2) };
            self.sign_bias[2] = bool.bit() == 1;
            self.sign_bias[3] = bool.bit() == 1;
            self.refresh_entropy = bool.bit() == 1;
            self.refresh_last = bool.bit() == 1;
        }
    }

    fn parse_entropy_updates(&mut self, bool: &mut BoolDecoder<'_>) {
        for i in 0..1056 {
            if bool.read(tables::COEF_UPDATE_PROBS[i]) {
                self.coef_probs[i] = bool.literal(8) as u8;
            }
        }
        self.skip_enabled = bool.bit() == 1;
        self.skip_prob = if self.skip_enabled { bool.literal(8) as u8 } else { 0 };
        if !self.key_frame {
            self.prob_intra = bool.literal(8) as u8;
            self.prob_last = bool.literal(8) as u8;
            self.prob_golden = bool.literal(8) as u8;
            if bool.bit() == 1 {
                for i in 0..4 {
                    self.y_mode_probs[i] = bool.literal(8) as u8;
                }
            }
            if bool.bit() == 1 {
                for i in 0..3 {
                    self.uv_mode_probs[i] = bool.literal(8) as u8;
                }
            }
            for i in 0..38 {
                if bool.read(tables::MV_UPDATE_PROBS[i]) {
                    let x = bool.literal(7);
                    self.mv_probs[i] = if x != 0 { (x << 1) as u8 } else { 1 };
                }
            }
        }
    }

    #[inline]
    fn optional_signed(bool: &mut BoolDecoder<'_>, bits: usize) -> i32 {
        if bool.bit() == 1 {
            Self::signed_magnitude(bool, bits)
        } else {
            0
        }
    }

    #[inline]
    fn signed_magnitude(bool: &mut BoolDecoder<'_>, bits: usize) -> i32 {
        let v = bool.literal(bits);
        if bool.bit() == 1 { -v } else { v }
    }

    fn compute_dequantizers(&mut self) {
        let dc = |q: i32| tables::DC_QUANT[q.clamp(0, 127) as usize];
        let ac = |q: i32| tables::AC_QUANT[q.clamp(0, 127) as usize];
        for s in 0..4 {
            let mut q = self.q_index;
            if self.segmentation_enabled {
                q = if self.segment_absolute {
                    self.segment_quant[s]
                } else {
                    self.q_index + self.segment_quant[s]
                };
                q = q.clamp(0, 127);
            }
            self.dequant[s] = Vp8Dequant {
                y1: (dc(q + self.q_deltas[0]), ac(q)),
                y2: (dc(q + self.q_deltas[1]) * 2, (ac(q + self.q_deltas[2]) * 155 / 100).max(8)),
                uv: (dc(q + self.q_deltas[3]).min(132), ac(q + self.q_deltas[4])),
            };
        }
    }

    fn segment_filter_base(&self, s: usize) -> i32 {
        let mut level = self.filter_level;
        if self.segmentation_enabled {
            level = if self.segment_absolute {
                self.segment_filter_level[s]
            } else {
                self.filter_level + self.segment_filter_level[s]
            };
        }
        level.clamp(0, 63)
    }

    fn update_references(&mut self, picture: &Arc<VpxPicture<u8>>) {
        if self.copy_to_altref == 1 {
            self.references[3] = self.references[1].clone();
        } else if self.copy_to_altref == 2 {
            self.references[3] = self.references[2].clone();
        }
        if self.copy_to_golden == 1 {
            self.references[2] = self.references[1].clone();
        } else if self.copy_to_golden == 2 {
            self.references[2] = self.references[3].clone();
        }
        if self.refresh_golden {
            self.references[2] = Some(Arc::clone(picture));
        }
        if self.refresh_altref {
            self.references[3] = Some(Arc::clone(picture));
        }
        if self.refresh_last {
            self.references[1] = Some(Arc::clone(picture));
        }
    }

    fn prepare_intra_borders(picture: &VpxPicture<u8>) {
        for plane in [picture.y(), picture.u(), picture.v()] {
            unsafe {
                let top = plane.row(-1).offset(-1);
                std::slice::from_raw_parts_mut(top, plane.width + plane.border).fill(127);
                for y in 0..plane.height as isize {
                    *plane.row(y).offset(-1) = 129;
                }
            }
        }
    }
}

impl VideoDecoder for Vp8Decoder {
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
        let Ok(Some(picture)) = self.decode_frame(packet) else {
            return Vec::new();
        };
        let colour = override_colour(
            VideoColour {
                primaries: Some(6),
                transfer: Some(6),
                matrix: Some(6),
                full_range: false,
            },
            &self.track_colour,
        );
        vec![VideoPicture {
            planes: picture.to_picture_planes(),
            width: picture.width,
            height: picture.height,
            bit_depth: 8,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            pts_ns,
            duration_ns: self.default_duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Left,
            sar: None,
        }]
    }

    fn reset(&mut self) {
        self.have_key_frame = false;
        self.references = [None, None, None, None];
    }
}
