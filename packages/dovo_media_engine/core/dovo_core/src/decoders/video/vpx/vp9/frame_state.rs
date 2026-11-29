//! Shared VP9 frame state: header parameters, per-8x8 mode info SoA, above contexts,
//! and the ring of parsed superblocks passed to reconstruction threads.

use crate::decoders::video::vpx::picture::{VpxPicture, VpxSample};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Vp9Mv {
    pub row: i16,
    pub col: i16,
}

impl Vp9Mv {
    pub const ZERO: Self = Self { row: 0, col: 0 };
}

pub struct Vp9Reference<'a, P: VpxSample> {
    pub picture: &'a VpxPicture<P>,
    pub width: usize,
    pub height: usize,
    /// `(RefFrameWidth << 14) / FrameWidth` and same for heights (8.5.2.3).
    pub x_scale: isize,
    pub y_scale: isize,
}

impl<'a, P: VpxSample> Vp9Reference<'a, P> {
    #[inline]
    pub fn unscaled(&self) -> bool {
        self.x_scale == (1 << 14) && self.y_scale == (1 << 14)
    }
}

#[derive(Clone, Copy, Default)]
pub struct Vp9BlockRecord {
    pub mi_row: i32,
    pub mi_col: i32,
    pub uv_mode: u8,
    pub flags: u8,
}

impl Vp9BlockRecord {
    pub const INTER: u8 = 1;
    pub const TOKENS: u8 = 2;
    pub const LEFT: u8 = 4;
    pub const ABOVE: u8 = 8;
}

#[derive(Clone, Copy, Default)]
pub struct Vp9TxRecord {
    pub coef_offset: i32,
    pub eob: i16,
    pub max_row: u8,
    pub tx_type: u8,
}

pub struct Vp9BlockStore {
    pub slots: usize,
    pub sb_cols: usize,
    pub coef_per_superblock: usize,
    pub tx_per_superblock: usize,
    pub coefficients: Vec<i32>,
    pub blocks: Vec<Vp9BlockRecord>,
    pub transforms: Vec<Vp9TxRecord>,
    pub block_counts: Vec<i32>,
}

impl Default for Vp9BlockStore {
    fn default() -> Self {
        Self::new()
    }
}

impl Vp9BlockStore {
    pub const BLOCKS_PER_SUPERBLOCK: usize = 64;

    pub fn new() -> Self {
        Self {
            slots: 0,
            sb_cols: 0,
            coef_per_superblock: 0,
            tx_per_superblock: 0,
            coefficients: Vec::new(),
            blocks: Vec::new(),
            transforms: Vec::new(),
            block_counts: Vec::new(),
        }
    }

    pub fn prepare(&mut self, slots: usize, sb_cols: usize, subsampling_x: usize, subsampling_y: usize) {
        let coef = 4096 + 2 * (4096 >> (subsampling_x + subsampling_y));
        let tx = 256 + 2 * (256 >> (subsampling_x + subsampling_y));
        let count = slots * sb_cols;
        if count > self.block_counts.len() {
            self.blocks.resize(count * Self::BLOCKS_PER_SUPERBLOCK, Vp9BlockRecord::default());
            self.block_counts.resize(count, 0);
        }
        if count * coef > self.coefficients.len() {
            self.coefficients.resize(count * coef, 0);
        }
        if count * tx > self.transforms.len() {
            self.transforms.resize(count * tx, Vp9TxRecord::default());
        }
        self.slots = slots;
        self.sb_cols = sb_cols;
        self.coef_per_superblock = coef;
        self.tx_per_superblock = tx;
    }

    pub fn clear_coefficients(&mut self) {
        self.coefficients.fill(0);
    }
}

pub struct Vp9FrameState {
    pub width: usize,
    pub height: usize,
    pub mi_cols: usize,
    pub mi_rows: usize,
    pub sb64_cols: usize,
    pub sb64_rows: usize,
    pub subsampling_x: usize,
    pub subsampling_y: usize,
    pub bit_depth: u8,
    pub frame_is_intra: bool,
    pub lossless: bool,
    pub tx_mode: usize,
    pub interp_filter: usize,
    pub allow_high_precision_mv: bool,
    pub reference_mode: usize,
    pub comp_fixed_ref: i8,
    pub comp_var_ref: (i8, i8),
    pub sign_bias: [bool; 4],
    pub use_prev_frame_mvs: bool,
    pub counts_enabled: bool,

    // Segmentation.
    pub segmentation_enabled: bool,
    pub segmentation_update_map: bool,
    pub segmentation_temporal_update: bool,
    pub segmentation_tree_probs: [u8; 7],
    pub segmentation_pred_probs: [u8; 3],
    pub feature_enabled: [bool; 32],
    pub feature_data: [i32; 32],

    /// Dequantizers by segment: y dc, y ac, uv dc, uv ac.
    pub dequant: [i32; 32],

    pub reference_available: [bool; 3],
    pub store: Vp9BlockStore,

    // Mode info SoA over mi_rows * mi_cols (kept at high-water `capacity`).
    pub capacity: usize,
    pub mi_sizes: Vec<u8>,
    pub tx_sizes: Vec<u8>,
    pub skips: Vec<u8>,
    pub y_modes: Vec<u8>,
    pub segment_ids: Vec<u8>,
    pub prev_segment_ids: Vec<u8>,
    pub interp_filters: Vec<u8>,
    pub ref_frames: Vec<i8>,
    pub sub_modes: Vec<u8>,
    pub sub_mvs: Vec<Vp9Mv>,
    pub prev_ref_frames: Vec<i8>,
    pub prev_mvs: Vec<Vp9Mv>,

    // Above contexts.
    pub above_nonzero: [Vec<u8>; 3],
    pub above_partition: Vec<u8>,
    pub above_seg_pred: Vec<u8>,
}

impl Default for Vp9FrameState {
    fn default() -> Self {
        Self::new()
    }
}

impl Vp9FrameState {
    pub fn new() -> Self {
        Self {
            width: 0,
            height: 0,
            mi_cols: 0,
            mi_rows: 0,
            sb64_cols: 0,
            sb64_rows: 0,
            subsampling_x: 1,
            subsampling_y: 1,
            bit_depth: 8,
            frame_is_intra: true,
            lossless: false,
            tx_mode: 0,
            interp_filter: 0,
            allow_high_precision_mv: false,
            reference_mode: 0,
            comp_fixed_ref: 3,
            comp_var_ref: (1, 2),
            sign_bias: [false; 4],
            use_prev_frame_mvs: false,
            counts_enabled: false,
            segmentation_enabled: false,
            segmentation_update_map: false,
            segmentation_temporal_update: false,
            segmentation_tree_probs: [255; 7],
            segmentation_pred_probs: [255; 3],
            feature_enabled: [false; 32],
            feature_data: [0; 32],
            dequant: [0; 32],
            reference_available: [false; 3],
            store: Vp9BlockStore::new(),
            capacity: 0,
            mi_sizes: Vec::new(),
            tx_sizes: Vec::new(),
            skips: Vec::new(),
            y_modes: Vec::new(),
            segment_ids: Vec::new(),
            prev_segment_ids: Vec::new(),
            interp_filters: Vec::new(),
            ref_frames: Vec::new(),
            sub_modes: Vec::new(),
            sub_mvs: Vec::new(),
            prev_ref_frames: Vec::new(),
            prev_mvs: Vec::new(),
            above_nonzero: [Vec::new(), Vec::new(), Vec::new()],
            above_partition: Vec::new(),
            above_seg_pred: Vec::new(),
        }
    }

    pub fn allocate(&mut self) {
        let count = self.mi_rows * self.mi_cols;
        if count > self.capacity {
            self.capacity = count;
            self.mi_sizes.resize(count, 0);
            self.tx_sizes.resize(count, 0);
            self.skips.resize(count, 0);
            self.y_modes.resize(count, 0);
            self.segment_ids.resize(count, 0);
            self.prev_segment_ids.resize(count, 0);
            self.interp_filters.resize(count, 0);
            self.ref_frames.resize(count * 2, 0);
            self.sub_modes.resize(count * 4, 0);
            self.sub_mvs.resize(count * 8, Vp9Mv::ZERO);
            self.prev_ref_frames.resize(count * 2, 0);
            self.prev_mvs.resize(count * 2, Vp9Mv::ZERO);
        }
        let above = self.sb64_cols * 16 + 32;
        if above > self.above_partition.len() {
            for p in &mut self.above_nonzero {
                p.resize(above, 0);
            }
            self.above_partition.resize(above, 0);
            self.above_seg_pred.resize(above, 0);
        }
    }

    pub fn clear_above_context(&mut self) {
        for p in &mut self.above_nonzero {
            p.fill(0);
        }
        self.above_partition.fill(0);
        self.above_seg_pred.fill(0);
    }

    pub fn clear_segmentation(&mut self, previous_only: bool) {
        if self.capacity == 0 {
            return;
        }
        self.prev_segment_ids.fill(0);
        if !previous_only {
            self.segment_ids.fill(0);
        }
    }

    pub fn save_motion_vectors(&mut self) {
        let count = self.mi_rows * self.mi_cols;
        self.prev_ref_frames[..count * 2].copy_from_slice(&self.ref_frames[..count * 2]);
        for i in 0..count {
            self.prev_mvs[2 * i] = self.sub_mvs[8 * i + 3];
            self.prev_mvs[2 * i + 1] = self.sub_mvs[8 * i + 7];
        }
    }

    pub fn save_segmentation(&mut self) {
        let count = self.mi_rows * self.mi_cols;
        self.prev_segment_ids[..count].copy_from_slice(&self.segment_ids[..count]);
    }

    #[inline(always)]
    pub fn seg_feature_active(&self, segment: usize, feature: usize) -> bool {
        self.segmentation_enabled && self.feature_enabled[segment * 4 + feature]
    }
}
