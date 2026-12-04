//! VP9 tile parser (sections 6.4 and 6.5): partition trees, mode info, reference frames,
//! motion vector decoding and prediction.

use crate::decoders::video::vpx::bool_decoder::BoolDecoder;
use super::constants as c;
use super::frame_state::{Vp9BlockRecord, Vp9BlockStore, Vp9Mv, Vp9TxRecord};
use super::probabilities::{count, prob};
use super::tables as t;

/// Raw shared pointers into `Vp9FrameState` for disjoint-column tile workers and read-only reconstruction.
#[derive(Clone, Copy)]
pub struct Vp9FrameRaw {
    pub mi_cols: usize,
    pub mi_rows: usize,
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
    pub segmentation_enabled: bool,
    pub segmentation_update_map: bool,
    pub segmentation_temporal_update: bool,
    pub segmentation_tree_probs: [u8; 7],
    pub segmentation_pred_probs: [u8; 3],
    pub feature_enabled: [bool; 32],
    pub feature_data: [i32; 32],
    pub dequant: [i32; 32],
    pub reference_available: [bool; 3],

    pub mi_sizes: *mut u8,
    pub tx_sizes: *mut u8,
    pub skips: *mut u8,
    pub y_modes: *mut u8,
    pub segment_ids: *mut u8,
    pub prev_segment_ids: *const u8,
    pub interp_filters: *mut u8,
    pub ref_frames: *mut i8,
    pub sub_modes: *mut u8,
    pub sub_mvs: *mut Vp9Mv,
    pub prev_ref_frames: *const i8,
    pub prev_mvs: *const Vp9Mv,

    pub above_nonzero: [*mut u8; 3],
    pub above_partition: *mut u8,
    pub above_seg_pred: *mut u8,

    pub store_sb_cols: usize,
    pub store_coef_per_sb: usize,
    pub store_tx_per_sb: usize,
    pub store_coefficients: *mut i32,
    pub store_blocks: *mut Vp9BlockRecord,
    pub store_transforms: *mut Vp9TxRecord,
    pub store_block_counts: *mut i32,
}

unsafe impl Send for Vp9FrameRaw {}
unsafe impl Sync for Vp9FrameRaw {}

impl Vp9FrameRaw {
    #[inline(always)]
    pub fn seg_feature_active(&self, segment: usize, feature: usize) -> bool {
        self.segmentation_enabled && self.feature_enabled[segment * 4 + feature]
    }
}

/// Persistent per-tile-column scratch allocations kept on `Vp9Decoder`.
pub struct Vp9TileParserState {
    pub counts: Vec<u32>,
    pub left_nonzero: [u8; 48],
    pub left_partition: [u8; 8],
    pub left_seg_pred: [u8; 8],
    pub token_cache: [u8; 1024],
}

impl Default for Vp9TileParserState {
    fn default() -> Self {
        Self::new()
    }
}

impl Vp9TileParserState {
    pub fn new() -> Self {
        Self {
            counts: vec![0; count::SIZE],
            left_nonzero: [0; 48],
            left_partition: [0; 8],
            left_seg_pred: [0; 8],
            token_cache: [0; 1024],
        }
    }
}

pub struct Vp9TileWorker<'a> {
    pub f: &'a Vp9FrameRaw,
    pub p: &'a [u8; prob::SIZE],
    pub state: &'a mut Vp9TileParserState,
    pub bool: BoolDecoder<'a>,
    pub counts_on: bool,
    pub corrupt: bool,

    pub mi_row_start: usize,
    pub mi_row_end: usize,
    pub mi_col_start: usize,
    pub mi_col_end: usize,

    pub mi_row: usize,
    pub mi_col: usize,
    pub mi_size: usize,
    pub avail_u: bool,
    pub avail_l: bool,
    pub segment_id: usize,
    pub skip: bool,
    pub tx_size: usize,
    pub is_inter: bool,
    pub y_mode: u8,
    pub uv_mode: u8,
    pub interp_filter: usize,
    pub sub_modes: [u8; 4],
    pub ref_frame0: i8,
    pub ref_frame1: i8,
    pub block_mvs: [Vp9Mv; 8],
    pub left_ref0: i8,
    pub left_ref1: i8,
    pub above_ref0: i8,
    pub above_ref1: i8,
    pub left_intra: bool,
    pub above_intra: bool,
    pub left_single: bool,
    pub above_single: bool,
    pub eob_total: usize,

    pub ref_list_mv: [Vp9Mv; 2],
    pub ref_mv_count: usize,
    pub nearest_mv: [Vp9Mv; 2],
    pub near_mv: [Vp9Mv; 2],
    pub best_mv: [Vp9Mv; 2],
    pub mv: [Vp9Mv; 2],
    pub mode_context: [usize; 4],

    pub sb_blocks: *mut Vp9BlockRecord,
    pub sb_transforms: *mut Vp9TxRecord,
    pub sb_coefficients: *mut i32,
    pub block_count: usize,
    pub tx_count: usize,
    pub coef_used: usize,
}

unsafe impl<'a> Send for Vp9TileWorker<'a> {}

impl<'a> Vp9TileWorker<'a> {
    pub fn new(
        f: &'a Vp9FrameRaw,
        p: &'a [u8; prob::SIZE],
        state: &'a mut Vp9TileParserState,
        counts_on: bool,
    ) -> Self {
        if counts_on {
            state.counts.fill(0);
        }
        Self {
            f,
            p,
            state,
            bool: BoolDecoder::empty(),
            counts_on,
            corrupt: false,
            mi_row_start: 0,
            mi_row_end: 0,
            mi_col_start: 0,
            mi_col_end: 0,
            mi_row: 0,
            mi_col: 0,
            mi_size: 0,
            avail_u: false,
            avail_l: false,
            segment_id: 0,
            skip: false,
            tx_size: 0,
            is_inter: false,
            y_mode: 0,
            uv_mode: 0,
            interp_filter: 0,
            sub_modes: [0; 4],
            ref_frame0: 0,
            ref_frame1: -1,
            block_mvs: [Vp9Mv::ZERO; 8],
            left_ref0: 0,
            left_ref1: -1,
            above_ref0: 0,
            above_ref1: -1,
            left_intra: true,
            above_intra: true,
            left_single: true,
            above_single: true,
            eob_total: 0,
            ref_list_mv: [Vp9Mv::ZERO; 2],
            ref_mv_count: 0,
            nearest_mv: [Vp9Mv::ZERO; 2],
            near_mv: [Vp9Mv::ZERO; 2],
            best_mv: [Vp9Mv::ZERO; 2],
            mv: [Vp9Mv::ZERO; 2],
            mode_context: [0; 4],
            sb_blocks: std::ptr::null_mut(),
            sb_transforms: std::ptr::null_mut(),
            sb_coefficients: std::ptr::null_mut(),
            block_count: 0,
            tx_count: 0,
            coef_used: 0,
        }
    }

    #[inline(always)]
    fn count(&mut self, index: usize) {
        if self.counts_on {
            self.state.counts[index] = self.state.counts[index].wrapping_add(1);
        }
    }

    pub fn parse_superblock_row<F>(&mut self, r: usize, slot: usize, mut done: F)
    where
        F: FnMut(usize),
    {
        self.state.left_nonzero.fill(0);
        self.state.left_partition.fill(0);
        self.state.left_seg_pred.fill(0);
        let mut col = self.mi_col_start;
        let mut finished = 0usize;
        while col < self.mi_col_end {
            let sb = slot * self.f.store_sb_cols + (col >> 3);
            unsafe {
                self.sb_blocks = self.f.store_blocks.add(sb * Vp9BlockStore::BLOCKS_PER_SUPERBLOCK);
                self.sb_transforms = self.f.store_transforms.add(sb * self.f.store_tx_per_sb);
                self.sb_coefficients = self.f.store_coefficients.add(sb * self.f.store_coef_per_sb);
                self.block_count = 0;
                self.tx_count = 0;
                self.coef_used = 0;
                if !self.corrupt {
                    self.decode_partition(r, col, c::BLOCK_64X64);
                }
                *self.f.store_block_counts.add(sb) = self.block_count as i32;
            }
            finished += 1;
            done(finished);
            col += 8;
        }
    }

    unsafe fn decode_partition(&mut self, r: usize, col: usize, bsize: usize) {
        if r >= self.f.mi_rows || col >= self.f.mi_cols || self.corrupt {
            return;
        }
        let num8x8 = c::NUM_8X8_WIDE[bsize];
        let half = num8x8 >> 1;
        let has_rows = r + half < self.f.mi_rows;
        let has_cols = col + half < self.f.mi_cols;
        let bsl = c::MI_WIDTH_LOG2[bsize];
        let boffset = 3 - bsl;
        let mut above = 0usize;
        let mut left = 0usize;
        unsafe {
            for i in 0..num8x8 {
                above |= *self.f.above_partition.add(col + i) as usize;
                left |= self.state.left_partition[(r + i) & 7] as usize;
            }
        }
        let ctx = bsl * 4 + ((left >> boffset) & 1) * 2 + ((above >> boffset) & 1);
        let probs: &[u8] = if self.f.frame_is_intra {
            &t::KF_PARTITION_PROBS[ctx * 3..ctx * 3 + 3]
        } else {
            &self.p[prob::PARTITION + ctx * 3..prob::PARTITION + ctx * 3 + 3]
        };
        let partition = if has_rows && has_cols {
            self.bool.tree(&c::PARTITION_TREE, probs) as usize
        } else if has_cols {
            if self.bool.read(probs[1]) {
                c::PARTITION_SPLIT
            } else {
                c::PARTITION_HORZ
            }
        } else if has_rows {
            if self.bool.read(probs[2]) {
                c::PARTITION_SPLIT
            } else {
                c::PARTITION_VERT
            }
        } else {
            c::PARTITION_SPLIT
        };
        self.count(count::PARTITION + ctx * 4 + partition);
        let subsize = c::SUBSIZE[partition * 13 + bsize];
        if subsize == c::BLOCK_INVALID {
            self.corrupt = true;
            return;
        }
        unsafe {
            if subsize < c::BLOCK_8X8 || partition == c::PARTITION_NONE {
                self.decode_block(r, col, subsize);
            } else if partition == c::PARTITION_HORZ {
                self.decode_block(r, col, subsize);
                if has_rows {
                    self.decode_block(r + half, col, subsize);
                }
            } else if partition == c::PARTITION_VERT {
                self.decode_block(r, col, subsize);
                if has_cols {
                    self.decode_block(r, col + half, subsize);
                }
            } else {
                self.decode_partition(r, col, subsize);
                self.decode_partition(r, col + half, subsize);
                self.decode_partition(r + half, col, subsize);
                self.decode_partition(r + half, col + half, subsize);
            }
            if bsize == c::BLOCK_8X8 || partition != c::PARTITION_SPLIT {
                let a = (15 >> c::B_WIDTH_LOG2[subsize]) as u8;
                let l = (15 >> c::B_HEIGHT_LOG2[subsize]) as u8;
                for i in 0..num8x8 {
                    *self.f.above_partition.add(col + i) = a;
                    self.state.left_partition[(r + i) & 7] = l;
                }
            }
        }
    }

    unsafe fn decode_block(&mut self, r: usize, col: usize, subsize: usize) {
        if self.corrupt {
            return;
        }
        self.mi_row = r;
        self.mi_col = col;
        self.mi_size = subsize;
        self.avail_u = r > 0;
        self.avail_l = col > self.mi_col_start;
        unsafe {
            if self.f.frame_is_intra {
                self.intra_frame_mode_info();
            } else {
                self.inter_frame_mode_info();
            }
            if self.corrupt {
                return;
            }
            self.eob_total = 0;
            self.parse_residual();
            if self.corrupt {
                return;
            }
            if self.is_inter && subsize >= c::BLOCK_8X8 && self.eob_total == 0 {
                self.skip = true;
            }
            self.store_mode_info();
        }
    }

    unsafe fn store_mode_info(&self) {
        let bh = c::NUM_8X8_HIGH[self.mi_size].min(self.f.mi_rows - self.mi_row);
        let bw = c::NUM_8X8_WIDE[self.mi_size].min(self.f.mi_cols - self.mi_col);
        let cols = self.f.mi_cols;
        let skip_val = if self.skip { 1u8 } else { 0u8 };
        unsafe {
            for y in 0..bh {
                let base = (self.mi_row + y) * cols + self.mi_col;
                for x in 0..bw {
                    let i = base + x;
                    *self.f.skips.add(i) = skip_val;
                    *self.f.tx_sizes.add(i) = self.tx_size as u8;
                    *self.f.mi_sizes.add(i) = self.mi_size as u8;
                    *self.f.y_modes.add(i) = self.y_mode;
                    *self.f.segment_ids.add(i) = self.segment_id as u8;
                    *self.f.ref_frames.add(2 * i) = self.ref_frame0;
                    *self.f.ref_frames.add(2 * i + 1) = self.ref_frame1;
                    if self.is_inter {
                        *self.f.interp_filters.add(i) = self.interp_filter as u8;
                        std::ptr::copy_nonoverlapping(self.block_mvs.as_ptr(), self.f.sub_mvs.add(8 * i), 8);
                    } else {
                        std::ptr::copy_nonoverlapping(self.sub_modes.as_ptr(), self.f.sub_modes.add(4 * i), 4);
                    }
                }
            }
        }
    }

    unsafe fn intra_frame_mode_info(&mut self) {
        self.segment_id = if self.f.segmentation_enabled && self.f.segmentation_update_map {
            self.read_segment_id_tree()
        } else {
            0
        };
        unsafe { self.read_skip() };
        unsafe { self.read_tx_size(true) };
        self.ref_frame0 = c::INTRA_FRAME;
        self.ref_frame1 = c::NONE;
        self.is_inter = false;
        let cols = self.f.mi_cols;
        let above_base = if self.avail_u {
            Some(((self.mi_row - 1) * cols + self.mi_col) * 4)
        } else {
            None
        };
        let left_base = if self.avail_l {
            Some((self.mi_row * cols + self.mi_col - 1) * 4)
        } else {
            None
        };
        unsafe {
            if self.mi_size >= c::BLOCK_8X8 {
                let above = above_base.map(|b| *self.f.sub_modes.add(b + 2) as usize).unwrap_or(0);
                let left = left_base.map(|b| *self.f.sub_modes.add(b + 1) as usize).unwrap_or(0);
                let off = (above * 10 + left) * 9;
                let mode = self
                    .bool
                    .tree(&c::INTRA_MODE_TREE, &t::KF_Y_MODE_PROBS[off..off + 9]) as u8;
                self.y_mode = mode;
                self.sub_modes.fill(mode);
            } else {
                let w4 = c::NUM_4X4_WIDE[self.mi_size];
                let h4 = c::NUM_4X4_HIGH[self.mi_size];
                let mut mode = 0u8;
                let mut idy = 0usize;
                while idy < 2 {
                    let mut idx = 0usize;
                    while idx < 2 {
                        let above = if idy > 0 {
                            self.sub_modes[idx] as usize
                        } else {
                            above_base
                                .map(|b| *self.f.sub_modes.add(b + 2 + idx) as usize)
                                .unwrap_or(0)
                        };
                        let left = if idx > 0 {
                            self.sub_modes[idy * 2] as usize
                        } else {
                            left_base
                                .map(|b| *self.f.sub_modes.add(b + 1 + idy * 2) as usize)
                                .unwrap_or(0)
                        };
                        let off = (above * 10 + left) * 9;
                        mode = self
                            .bool
                            .tree(&c::INTRA_MODE_TREE, &t::KF_Y_MODE_PROBS[off..off + 9]) as u8;
                        for y2 in 0..h4 {
                            for x2 in 0..w4 {
                                self.sub_modes[(idy + y2) * 2 + idx + x2] = mode;
                            }
                        }
                        idx += w4;
                    }
                    idy += h4;
                }
                self.y_mode = mode;
            }
        }
        let uv_off = (self.y_mode as usize) * 9;
        self.uv_mode = self
            .bool
            .tree(&c::INTRA_MODE_TREE, &t::KF_UV_MODE_PROBS[uv_off..uv_off + 9]) as u8;
    }

    #[inline]
    fn read_segment_id_tree(&mut self) -> usize {
        self.bool.tree(&c::SEGMENT_TREE, &self.f.segmentation_tree_probs) as usize
    }

    unsafe fn read_skip(&mut self) {
        if self.f.seg_feature_active(self.segment_id, c::SEG_LVL_SKIP) {
            self.skip = true;
        } else {
            let mut ctx = 0usize;
            unsafe {
                if self.avail_u {
                    ctx += *self.f.skips.add((self.mi_row - 1) * self.f.mi_cols + self.mi_col) as usize;
                }
                if self.avail_l {
                    ctx += *self.f.skips.add(self.mi_row * self.f.mi_cols + self.mi_col - 1) as usize;
                }
            }
            self.skip = self.bool.read(self.p[prob::SKIP + ctx]);
            self.count(count::SKIP + ctx * 2 + if self.skip { 1 } else { 0 });
        }
    }

    unsafe fn read_tx_size(&mut self, allow_select: bool) {
        let max_tx = c::MAX_TX_SIZE[self.mi_size];
        if allow_select && self.f.tx_mode == c::TX_MODE_SELECT && self.mi_size >= c::BLOCK_8X8 {
            let mut above = max_tx;
            let mut left = max_tx;
            let cols = self.f.mi_cols;
            unsafe {
                if self.avail_u && *self.f.skips.add((self.mi_row - 1) * cols + self.mi_col) == 0 {
                    above = *self.f.tx_sizes.add((self.mi_row - 1) * cols + self.mi_col) as usize;
                }
                if self.avail_l && *self.f.skips.add(self.mi_row * cols + self.mi_col - 1) == 0 {
                    left = *self.f.tx_sizes.add(self.mi_row * cols + self.mi_col - 1) as usize;
                }
            }
            if !self.avail_l {
                left = above;
            }
            if !self.avail_u {
                above = left;
            }
            let ctx = if above + left > max_tx { 1 } else { 0 };
            match max_tx {
                c::TX_32X32 => {
                    self.tx_size = self
                        .bool
                        .tree(&c::TX_SIZE_32_TREE, &self.p[prob::TX32 + ctx * 3..]) as usize;
                    self.count(count::TX32 + ctx * 4 + self.tx_size);
                }
                c::TX_16X16 => {
                    self.tx_size = self
                        .bool
                        .tree(&c::TX_SIZE_16_TREE, &self.p[prob::TX16 + ctx * 2..]) as usize;
                    self.count(count::TX16 + ctx * 3 + self.tx_size);
                }
                _ => {
                    self.tx_size = self
                        .bool
                        .tree(&c::TX_SIZE_8_TREE, &self.p[prob::TX8 + ctx..]) as usize;
                    self.count(count::TX8 + ctx * 2 + self.tx_size);
                }
            }
        } else {
            self.tx_size = max_tx.min(c::TX_MODE_TO_BIGGEST_TX_SIZE[self.f.tx_mode]);
        }
    }

    unsafe fn inter_frame_mode_info(&mut self) {
        let cols = self.f.mi_cols;
        unsafe {
            if self.avail_l {
                let i = self.mi_row * cols + self.mi_col - 1;
                self.left_ref0 = *self.f.ref_frames.add(2 * i);
                self.left_ref1 = *self.f.ref_frames.add(2 * i + 1);
            } else {
                self.left_ref0 = c::INTRA_FRAME;
                self.left_ref1 = c::NONE;
            }
            if self.avail_u {
                let i = (self.mi_row - 1) * cols + self.mi_col;
                self.above_ref0 = *self.f.ref_frames.add(2 * i);
                self.above_ref1 = *self.f.ref_frames.add(2 * i + 1);
            } else {
                self.above_ref0 = c::INTRA_FRAME;
                self.above_ref1 = c::NONE;
            }
        }
        self.left_intra = self.left_ref0 <= c::INTRA_FRAME;
        self.above_intra = self.above_ref0 <= c::INTRA_FRAME;
        self.left_single = self.left_ref1 <= c::NONE;
        self.above_single = self.above_ref1 <= c::NONE;

        unsafe { self.inter_segment_id() };
        unsafe { self.read_skip() };
        self.read_is_inter();
        unsafe { self.read_tx_size(!self.skip || !self.is_inter) };
        if self.is_inter {
            unsafe { self.inter_block_mode_info() };
        } else {
            self.intra_block_mode_info();
        }
    }

    unsafe fn inter_segment_id(&mut self) {
        if !self.f.segmentation_enabled {
            self.segment_id = 0;
            return;
        }
        let bw = c::NUM_8X8_WIDE[self.mi_size];
        let bh = c::NUM_8X8_HIGH[self.mi_size];
        let xmis = (self.f.mi_cols - self.mi_col).min(bw);
        let ymis = (self.f.mi_rows - self.mi_row).min(bh);
        let mut predicted = 7usize;
        unsafe {
            for y in 0..ymis {
                let base = (self.mi_row + y) * self.f.mi_cols + self.mi_col;
                for x in 0..xmis {
                    predicted = predicted.min(*self.f.prev_segment_ids.add(base + x) as usize);
                }
            }
        }
        if self.f.segmentation_update_map {
            if self.f.segmentation_temporal_update {
                let ctx = self.state.left_seg_pred[self.mi_row & 7] as usize
                    + unsafe { *self.f.above_seg_pred.add(self.mi_col) } as usize;
                let is_predicted = self.bool.read(self.f.segmentation_pred_probs[ctx]);
                self.segment_id = if is_predicted {
                    predicted
                } else {
                    self.read_segment_id_tree()
                };
                let v = if is_predicted { 1u8 } else { 0u8 };
                unsafe {
                    for i in 0..bw {
                        *self.f.above_seg_pred.add(self.mi_col + i) = v;
                    }
                }
                for i in 0..bh {
                    self.state.left_seg_pred[(self.mi_row + i) & 7] = v;
                }
            } else {
                self.segment_id = self.read_segment_id_tree();
            }
        } else {
            self.segment_id = predicted;
        }
    }

    fn read_is_inter(&mut self) {
        if self.f.seg_feature_active(self.segment_id, c::SEG_LVL_REF_FRAME) {
            self.is_inter =
                self.f.feature_data[self.segment_id * 4 + c::SEG_LVL_REF_FRAME] != c::INTRA_FRAME as i32;
            return;
        }
        let ctx = if self.avail_u && self.avail_l {
            if self.left_intra && self.above_intra {
                3
            } else if self.left_intra || self.above_intra {
                1
            } else {
                0
            }
        } else if self.avail_u || self.avail_l {
            2 * if if self.avail_u { self.above_intra } else { self.left_intra } {
                1
            } else {
                0
            }
        } else {
            0
        };
        self.is_inter = self.bool.read(self.p[prob::IS_INTER + ctx]);
        self.count(count::IS_INTER + ctx * 2 + if self.is_inter { 1 } else { 0 });
    }

    fn intra_block_mode_info(&mut self) {
        self.ref_frame0 = c::INTRA_FRAME;
        self.ref_frame1 = c::NONE;
        if self.mi_size >= c::BLOCK_8X8 {
            let ctx = c::SIZE_GROUP[self.mi_size];
            let mode = self
                .bool
                .tree(&c::INTRA_MODE_TREE, &self.p[prob::Y_MODE + ctx * 9..]);
            self.count(count::Y_MODE + ctx * 10 + mode as usize);
            self.y_mode = mode as u8;
            self.sub_modes.fill(self.y_mode);
        } else {
            let w4 = c::NUM_4X4_WIDE[self.mi_size];
            let h4 = c::NUM_4X4_HIGH[self.mi_size];
            let mut mode = 0i32;
            let mut idy = 0usize;
            while idy < 2 {
                let mut idx = 0usize;
                while idx < 2 {
                    mode = self.bool.tree(&c::INTRA_MODE_TREE, &self.p[prob::Y_MODE..]);
                    self.count(count::Y_MODE + mode as usize);
                    for y2 in 0..h4 {
                        for x2 in 0..w4 {
                            self.sub_modes[(idy + y2) * 2 + idx + x2] = mode as u8;
                        }
                    }
                    idx += w4;
                }
                idy += h4;
            }
            self.y_mode = mode as u8;
        }
        let uv = self
            .bool
            .tree(&c::INTRA_MODE_TREE, &self.p[prob::UV_MODE + (self.y_mode as usize) * 9..]);
        self.count(count::UV_MODE + (self.y_mode as usize) * 10 + uv as usize);
        self.uv_mode = uv as u8;
    }

    unsafe fn inter_block_mode_info(&mut self) {
        self.read_ref_frames();
        if self.corrupt {
            return;
        }
        unsafe {
            for j in 0..2 {
                let r = if j == 0 { self.ref_frame0 } else { self.ref_frame1 };
                if r > c::INTRA_FRAME {
                    self.find_mv_refs(r, -1);
                    self.find_best_ref_mvs(j);
                }
            }
        }
        let is_compound = self.ref_frame1 > c::INTRA_FRAME;
        if self.f.seg_feature_active(self.segment_id, c::SEG_LVL_SKIP) {
            self.y_mode = c::ZERO_MV;
        } else if self.mi_size >= c::BLOCK_8X8 {
            self.y_mode = c::NEAREST_MV + self.read_inter_mode() as u8;
        }
        if self.f.interp_filter == c::SWITCHABLE {
            let cols = self.f.mi_cols;
            unsafe {
                let left_interp = if self.avail_l && self.left_ref0 > c::INTRA_FRAME {
                    *self.f.interp_filters.add(self.mi_row * cols + self.mi_col - 1) as usize
                } else {
                    3
                };
                let above_interp = if self.avail_u && self.above_ref0 > c::INTRA_FRAME {
                    *self.f.interp_filters.add((self.mi_row - 1) * cols + self.mi_col) as usize
                } else {
                    3
                };
                let ctx = if left_interp == above_interp {
                    left_interp
                } else if left_interp == 3 {
                    above_interp
                } else if above_interp == 3 {
                    left_interp
                } else {
                    3
                };
                self.interp_filter = self
                    .bool
                    .tree(&c::INTERP_FILTER_TREE, &self.p[prob::INTERP_FILTER + ctx * 2..]) as usize;
                self.count(count::INTERP_FILTER + ctx * 3 + self.interp_filter);
            }
        } else {
            self.interp_filter = self.f.interp_filter;
        }

        if self.mi_size < c::BLOCK_8X8 {
            let w4 = c::NUM_4X4_WIDE[self.mi_size];
            let h4 = c::NUM_4X4_HIGH[self.mi_size];
            let mut idy = 0usize;
            while idy < 2 {
                let mut idx = 0usize;
                while idx < 2 {
                    self.y_mode = c::NEAREST_MV + self.read_inter_mode() as u8;
                    if self.y_mode == c::NEAREST_MV || self.y_mode == c::NEAR_MV {
                        for j in 0..if is_compound { 2 } else { 1 } {
                            unsafe { self.append_sub8x8_mvs(idy * 2 + idx, j) };
                        }
                    }
                    self.assign_mv(is_compound);
                    for y2 in 0..h4 {
                        for x2 in 0..w4 {
                            let blk = (idy + y2) * 2 + idx + x2;
                            self.block_mvs[blk] = self.mv[0];
                            if is_compound {
                                self.block_mvs[4 + blk] = self.mv[1];
                            }
                        }
                    }
                    idx += w4;
                }
                idy += h4;
            }
        } else {
            self.assign_mv(is_compound);
            for b in 0..4 {
                self.block_mvs[b] = self.mv[0];
                if is_compound {
                    self.block_mvs[4 + b] = self.mv[1];
                }
            }
        }
    }

    fn read_inter_mode(&mut self) -> i32 {
        let ctx = self.mode_context[self.ref_frame0 as usize].min(6);
        let mode = self
            .bool
            .tree(&c::INTER_MODE_TREE, &self.p[prob::INTER_MODE + ctx * 3..]);
        self.count(count::INTER_MODE + ctx * 4 + mode as usize);
        mode
    }

    fn read_ref_frames(&mut self) {
        if self.f.seg_feature_active(self.segment_id, c::SEG_LVL_REF_FRAME) {
            let r = self.f.feature_data[self.segment_id * 4 + c::SEG_LVL_REF_FRAME];
            if !(1..=3).contains(&r) || !self.f.reference_available[(r - 1) as usize] {
                self.corrupt = true;
                return;
            }
            self.ref_frame0 = r as i8;
            self.ref_frame1 = c::NONE;
            return;
        }
        let mut comp_mode = self.f.reference_mode;
        if self.f.reference_mode == c::REFERENCE_MODE_SELECT {
            let ctx = self.comp_mode_context();
            comp_mode = if self.bool.read(self.p[prob::COMP_MODE + ctx]) {
                1
            } else {
                0
            };
            self.count(count::COMP_MODE + ctx * 2 + comp_mode);
        }
        if comp_mode == c::COMPOUND_REFERENCE {
            let idx = if self.f.sign_bias[self.f.comp_fixed_ref as usize] {
                1
            } else {
                0
            };
            let ctx = self.comp_ref_context();
            let comp_ref = if self.bool.read(self.p[prob::COMP_REF + ctx]) {
                1
            } else {
                0
            };
            self.count(count::COMP_REF + ctx * 2 + comp_ref);
            let variable = if comp_ref == 0 {
                self.f.comp_var_ref.0
            } else {
                self.f.comp_var_ref.1
            };
            if idx == 0 {
                self.ref_frame0 = self.f.comp_fixed_ref;
                self.ref_frame1 = variable;
            } else {
                self.ref_frame1 = self.f.comp_fixed_ref;
                self.ref_frame0 = variable;
            }
        } else {
            let ctx1 = self.single_ref_p1_context();
            let p1 = self.bool.read(self.p[prob::SINGLE_REF + ctx1 * 2]);
            self.count(count::SINGLE_REF + ctx1 * 4 + if p1 { 1 } else { 0 });
            if p1 {
                let ctx2 = self.single_ref_p2_context();
                let p2 = self.bool.read(self.p[prob::SINGLE_REF + ctx2 * 2 + 1]);
                self.count(count::SINGLE_REF + ctx2 * 4 + 2 + if p2 { 1 } else { 0 });
                self.ref_frame0 = if p2 { c::ALTREF_FRAME } else { c::GOLDEN_FRAME };
            } else {
                self.ref_frame0 = c::LAST_FRAME;
            }
            self.ref_frame1 = c::NONE;
        }
        if !self.f.reference_available[(self.ref_frame0 - 1) as usize]
            || (self.ref_frame1 > c::INTRA_FRAME && !self.f.reference_available[(self.ref_frame1 - 1) as usize])
        {
            self.corrupt = true;
        }
    }

    fn comp_mode_context(&self) -> usize {
        let fixed = self.f.comp_fixed_ref;
        if self.avail_u && self.avail_l {
            if self.above_single && self.left_single {
                (if self.above_ref0 == fixed { 1 } else { 0 })
                    ^ (if self.left_ref0 == fixed { 1 } else { 0 })
            } else if self.above_single {
                2 + if self.above_ref0 == fixed || self.above_intra { 1 } else { 0 }
            } else if self.left_single {
                2 + if self.left_ref0 == fixed || self.left_intra { 1 } else { 0 }
            } else {
                4
            }
        } else if self.avail_u {
            if self.above_single {
                if self.above_ref0 == fixed { 1 } else { 0 }
            } else {
                3
            }
        } else if self.avail_l {
            if self.left_single {
                if self.left_ref0 == fixed { 1 } else { 0 }
            } else {
                3
            }
        } else {
            1
        }
    }

    fn comp_ref_context(&self) -> usize {
        let fix_ref_idx = if self.f.sign_bias[self.f.comp_fixed_ref as usize] {
            1
        } else {
            0
        };
        let var_ref_idx = 1 - fix_ref_idx;
        let var0 = self.f.comp_var_ref.0;
        let var1 = self.f.comp_var_ref.1;
        let above_ref = |i: usize| if i == 0 { self.above_ref0 } else { self.above_ref1 };
        let left_ref = |i: usize| if i == 0 { self.left_ref0 } else { self.left_ref1 };

        if self.avail_u && self.avail_l {
            if self.above_intra && self.left_intra {
                return 2;
            }
            if self.left_intra {
                return if self.above_single {
                    1 + 2 * if self.above_ref0 != var1 { 1 } else { 0 }
                } else {
                    1 + 2 * if above_ref(var_ref_idx) != var1 { 1 } else { 0 }
                };
            }
            if self.above_intra {
                return if self.left_single {
                    1 + 2 * if self.left_ref0 != var1 { 1 } else { 0 }
                } else {
                    1 + 2 * if left_ref(var_ref_idx) != var1 { 1 } else { 0 }
                };
            }
            let vrfa = if self.above_single {
                self.above_ref0
            } else {
                above_ref(var_ref_idx)
            };
            let vrfl = if self.left_single {
                self.left_ref0
            } else {
                left_ref(var_ref_idx)
            };
            if vrfa == vrfl && var1 == vrfa {
                return 0;
            }
            if self.left_single && self.above_single {
                if (vrfa == self.f.comp_fixed_ref && vrfl == var0)
                    || (vrfl == self.f.comp_fixed_ref && vrfa == var0)
                {
                    return 4;
                }
                return if vrfa == vrfl { 3 } else { 1 };
            }
            if self.left_single || self.above_single {
                let vrfc = if self.left_single { vrfa } else { vrfl };
                let rfs = if self.above_single { vrfa } else { vrfl };
                if vrfc == var1 && rfs != var1 {
                    return 1;
                }
                if rfs == var1 && vrfc != var1 {
                    return 2;
                }
                return 4;
            }
            if vrfa == vrfl { 4 } else { 2 }
        } else if self.avail_u {
            if self.above_intra {
                return 2;
            }
            if self.above_single {
                3 * if self.above_ref0 != var1 { 1 } else { 0 }
            } else {
                4 * if above_ref(var_ref_idx) != var1 { 1 } else { 0 }
            }
        } else if self.avail_l {
            if self.left_intra {
                return 2;
            }
            if self.left_single {
                3 * if self.left_ref0 != var1 { 1 } else { 0 }
            } else {
                4 * if left_ref(var_ref_idx) != var1 { 1 } else { 0 }
            }
        } else {
            2
        }
    }

    fn single_ref_p1_context(&self) -> usize {
        let last = c::LAST_FRAME;
        let b = |v: bool| if v { 1usize } else { 0usize };
        if self.avail_u && self.avail_l {
            if self.above_intra && self.left_intra {
                return 2;
            }
            if self.left_intra {
                return if self.above_single {
                    4 * b(self.above_ref0 == last)
                } else {
                    1 + b(self.above_ref0 == last || self.above_ref1 == last)
                };
            }
            if self.above_intra {
                return if self.left_single {
                    4 * b(self.left_ref0 == last)
                } else {
                    1 + b(self.left_ref0 == last || self.left_ref1 == last)
                };
            }
            if self.above_single && self.left_single {
                return 2 * b(self.above_ref0 == last) + 2 * b(self.left_ref0 == last);
            }
            if !self.above_single && !self.left_single {
                return 1
                    + b(self.above_ref0 == last
                        || self.above_ref1 == last
                        || self.left_ref0 == last
                        || self.left_ref1 == last);
            }
            let rfs = if self.above_single {
                self.above_ref0
            } else {
                self.left_ref0
            };
            let crf1 = if self.above_single {
                self.left_ref0
            } else {
                self.above_ref0
            };
            let crf2 = if self.above_single {
                self.left_ref1
            } else {
                self.above_ref1
            };
            if rfs == last {
                3 + b(crf1 == last || crf2 == last)
            } else {
                b(crf1 == last || crf2 == last)
            }
        } else if self.avail_u {
            if self.above_intra {
                return 2;
            }
            if self.above_single {
                4 * b(self.above_ref0 == last)
            } else {
                1 + b(self.above_ref0 == last || self.above_ref1 == last)
            }
        } else if self.avail_l {
            if self.left_intra {
                return 2;
            }
            if self.left_single {
                4 * b(self.left_ref0 == last)
            } else {
                1 + b(self.left_ref0 == last || self.left_ref1 == last)
            }
        } else {
            2
        }
    }

    fn single_ref_p2_context(&self) -> usize {
        let last = c::LAST_FRAME;
        let golden = c::GOLDEN_FRAME;
        let altref = c::ALTREF_FRAME;
        let b = |v: bool| if v { 1usize } else { 0usize };
        if self.avail_u && self.avail_l {
            if self.above_intra && self.left_intra {
                return 2;
            }
            if self.left_intra {
                if self.above_single {
                    return if self.above_ref0 == last {
                        3
                    } else {
                        4 * b(self.above_ref0 == golden)
                    };
                }
                return 1 + 2 * b(self.above_ref0 == golden || self.above_ref1 == golden);
            }
            if self.above_intra {
                if self.left_single {
                    return if self.left_ref0 == last {
                        3
                    } else {
                        4 * b(self.left_ref0 == golden)
                    };
                }
                return 1 + 2 * b(self.left_ref0 == golden || self.left_ref1 == golden);
            }
            if self.above_single && self.left_single {
                if self.above_ref0 == last && self.left_ref0 == last {
                    return 3;
                }
                if self.above_ref0 == last {
                    return 4 * b(self.left_ref0 == golden);
                }
                if self.left_ref0 == last {
                    return 4 * b(self.above_ref0 == golden);
                }
                return 2 * b(self.above_ref0 == golden) + 2 * b(self.left_ref0 == golden);
            }
            if !self.above_single && !self.left_single {
                if self.above_ref0 == self.left_ref0 && self.above_ref1 == self.left_ref1 {
                    return 3 * b(self.above_ref0 == golden || self.above_ref1 == golden);
                }
                return 2;
            }
            let rfs = if self.above_single {
                self.above_ref0
            } else {
                self.left_ref0
            };
            let crf1 = if self.above_single {
                self.left_ref0
            } else {
                self.above_ref0
            };
            let crf2 = if self.above_single {
                self.left_ref1
            } else {
                self.above_ref1
            };
            if rfs == golden {
                return 3 + b(crf1 == golden || crf2 == golden);
            }
            if rfs == altref {
                return b(crf1 == golden || crf2 == golden);
            }
            1 + 2 * b(crf1 == golden || crf2 == golden)
        } else if self.avail_u {
            if self.above_intra || (self.above_ref0 == last && self.above_single) {
                return 2;
            }
            if self.above_single {
                return 4 * b(self.above_ref0 == golden);
            }
            3 * b(self.above_ref0 == golden || self.above_ref1 == golden)
        } else if self.avail_l {
            if self.left_intra || (self.left_ref0 == last && self.left_single) {
                return 2;
            }
            if self.left_single {
                return 4 * b(self.left_ref0 == golden);
            }
            3 * b(self.left_ref0 == golden || self.left_ref1 == golden)
        } else {
            2
        }
    }

    // MARK: Motion vectors (6.4.18-6.4.20)

    fn assign_mv(&mut self, is_compound: bool) {
        self.mv[1] = Vp9Mv::ZERO;
        let cnt = if is_compound { 2 } else { 1 };
        for i in 0..cnt {
            match self.y_mode {
                c::NEW_MV => self.read_mv(i),
                c::NEAREST_MV => self.mv[i] = self.nearest_mv[i],
                c::NEAR_MV => self.mv[i] = self.near_mv[i],
                _ => self.mv[i] = Vp9Mv::ZERO,
            }
        }
    }

    #[inline(always)]
    fn use_mv_hp(m: Vp9Mv) -> bool {
        ((m.row as i32).abs() >> 3) < 8 && ((m.col as i32).abs() >> 3) < 8
    }

    fn read_mv(&mut self, ref_idx: usize) {
        let use_hp = self.f.allow_high_precision_mv && Self::use_mv_hp(self.best_mv[ref_idx]);
        let joint = self.bool.tree(&c::MV_JOINT_TREE, &self.p[prob::MV_JOINT..]);
        self.count(count::MV_JOINT + joint as usize);
        let mut diff_row = 0i32;
        let mut diff_col = 0i32;
        if joint == 2 || joint == 3 {
            diff_row = self.read_mv_component(0, use_hp);
        }
        if joint == 1 || joint == 3 {
            diff_col = self.read_mv_component(1, use_hp);
        }
        self.mv[ref_idx] = Vp9Mv {
            row: (self.best_mv[ref_idx].row as i32 + diff_row) as i16,
            col: (self.best_mv[ref_idx].col as i32 + diff_col) as i16,
        };
    }

    fn read_mv_component(&mut self, comp: usize, use_hp: bool) -> i32 {
        let sign = self.bool.read(self.p[prob::MV_SIGN + comp]);
        self.count(count::MV_SIGN + comp * 2 + if sign { 1 } else { 0 });
        let mv_class = self
            .bool
            .tree(&c::MV_CLASS_TREE, &self.p[prob::MV_CLASS + comp * 10..]) as usize;
        self.count(count::MV_CLASS + comp * 11 + mv_class);
        let mag = if mv_class == 0 {
            let bit = if self.bool.read(self.p[prob::MV_CLASS0_BIT + comp]) {
                1
            } else {
                0
            };
            self.count(count::MV_CLASS0_BIT + comp * 2 + bit);
            let fr = self.bool.tree(
                &c::MV_FR_TREE,
                &self.p[prob::MV_CLASS0_FR + (comp * 2 + bit) * 3..],
            ) as usize;
            self.count(count::MV_CLASS0_FR + (comp * 2 + bit) * 4 + fr);
            let hp = if use_hp {
                if self.bool.read(self.p[prob::MV_CLASS0_HP + comp]) {
                    1
                } else {
                    0
                }
            } else {
                1
            };
            self.count(count::MV_CLASS0_HP + comp * 2 + hp);
            ((bit << 3) | (fr << 1) | hp) + 1
        } else {
            let mut d = 0usize;
            for i in 0..mv_class {
                let bit = if self.bool.read(self.p[prob::MV_BITS + comp * 10 + i]) {
                    1
                } else {
                    0
                };
                self.count(count::MV_BITS + (comp * 10 + i) * 2 + bit);
                d |= bit << i;
            }
            let fr = self
                .bool
                .tree(&c::MV_FR_TREE, &self.p[prob::MV_FR + comp * 3..]) as usize;
            self.count(count::MV_FR + comp * 4 + fr);
            let hp = if use_hp {
                if self.bool.read(self.p[prob::MV_HP + comp]) {
                    1
                } else {
                    0
                }
            } else {
                1
            };
            self.count(count::MV_HP + comp * 2 + hp);
            (2usize << (mv_class + 2)) + ((d << 3) | (fr << 1) | hp) + 1
        };
        if sign { -(mag as i32) } else { mag as i32 }
    }

    // MARK: Motion vector prediction (6.5)

    #[inline(always)]
    fn is_inside(&self, r: isize, col: isize) -> bool {
        r >= 0
            && r < self.f.mi_rows as isize
            && col >= self.mi_col_start as isize
            && col < self.mi_col_end as isize
    }

    #[inline(always)]
    fn add_mv_ref_list(&mut self, candidate: Vp9Mv) {
        if self.ref_mv_count >= 2 {
            return;
        }
        if self.ref_mv_count > 0 && candidate == self.ref_list_mv[0] {
            return;
        }
        self.ref_list_mv[self.ref_mv_count] = candidate;
        self.ref_mv_count += 1;
    }

    #[inline(always)]
    fn scaled(&self, m: Vp9Mv, from_frame: i8, to_frame: i8) -> Vp9Mv {
        if self.f.sign_bias[from_frame as usize] != self.f.sign_bias[to_frame as usize] {
            Vp9Mv {
                row: 0i16.wrapping_sub(m.row),
                col: 0i16.wrapping_sub(m.col),
            }
        } else {
            m
        }
    }

    #[inline(always)]
    unsafe fn add_same(&mut self, frames: *const i8, mvs0: Vp9Mv, mvs1: Vp9Mv, ref_frame: i8) {
        unsafe {
            if *frames.add(0) == ref_frame {
                self.add_mv_ref_list(mvs0);
            } else if *frames.add(1) == ref_frame {
                self.add_mv_ref_list(mvs1);
            }
        }
    }

    #[inline(always)]
    unsafe fn add_different(&mut self, frames: *const i8, mvs0: Vp9Mv, mvs1: Vp9Mv, ref_frame: i8) {
        let same = mvs0 == mvs1;
        unsafe {
            let f0 = *frames.add(0);
            let f1 = *frames.add(1);
            if f0 > c::INTRA_FRAME && f0 != ref_frame {
                self.add_mv_ref_list(self.scaled(mvs0, f0, ref_frame));
            }
            if f1 > c::INTRA_FRAME && f1 != ref_frame && !same {
                self.add_mv_ref_list(self.scaled(mvs1, f1, ref_frame));
            }
        }
    }

    unsafe fn find_mv_refs(&mut self, ref_frame: i8, block: isize) {
        self.ref_mv_count = 0;
        self.ref_list_mv = [Vp9Mv::ZERO; 2];
        let mut different_ref_found = false;
        let mut context_counter = 0usize;
        let search = &t::MV_REF_BLOCKS[self.mi_size * 16..self.mi_size * 16 + 16];
        let cols = self.f.mi_cols;

        unsafe {
            for i in 0..2 {
                let cr = self.mi_row as isize + search[2 * i] as isize;
                let cc = self.mi_col as isize + search[2 * i + 1] as isize;
                if self.is_inside(cr, cc) {
                    let pos = cr as usize * cols + cc as usize;
                    different_ref_found = true;
                    context_counter += c::MODE_2_COUNTER[*self.f.y_modes.add(pos) as usize];
                    for j in 0..2 {
                        if *self.f.ref_frames.add(2 * pos + j) == ref_frame {
                            let idx = if block >= 0 {
                                c::IDX_N_COLUMN_TO_SUBBLOCK
                                    [block as usize * 2 + if search[2 * i + 1] == 0 { 1 } else { 0 }]
                            } else {
                                3
                            };
                            self.add_mv_ref_list(*self.f.sub_mvs.add(8 * pos + 4 * j + idx));
                            break;
                        }
                    }
                }
            }
            for i in 2..8 {
                let cr = self.mi_row as isize + search[2 * i] as isize;
                let cc = self.mi_col as isize + search[2 * i + 1] as isize;
                if self.is_inside(cr, cc) {
                    let pos = cr as usize * cols + cc as usize;
                    different_ref_found = true;
                    self.add_same(
                        self.f.ref_frames.add(2 * pos),
                        *self.f.sub_mvs.add(8 * pos + 3),
                        *self.f.sub_mvs.add(8 * pos + 7),
                        ref_frame,
                    );
                }
            }
            let here = self.mi_row * cols + self.mi_col;
            if self.f.use_prev_frame_mvs {
                self.add_same(
                    self.f.prev_ref_frames.add(2 * here),
                    *self.f.prev_mvs.add(2 * here),
                    *self.f.prev_mvs.add(2 * here + 1),
                    ref_frame,
                );
            }
            if different_ref_found {
                for i in 0..8 {
                    let cr = self.mi_row as isize + search[2 * i] as isize;
                    let cc = self.mi_col as isize + search[2 * i + 1] as isize;
                    if self.is_inside(cr, cc) {
                        let pos = cr as usize * cols + cc as usize;
                        self.add_different(
                            self.f.ref_frames.add(2 * pos),
                            *self.f.sub_mvs.add(8 * pos + 3),
                            *self.f.sub_mvs.add(8 * pos + 7),
                            ref_frame,
                        );
                    }
                }
            }
            if self.f.use_prev_frame_mvs {
                self.add_different(
                    self.f.prev_ref_frames.add(2 * here),
                    *self.f.prev_mvs.add(2 * here),
                    *self.f.prev_mvs.add(2 * here + 1),
                    ref_frame,
                );
            }
        }
        self.mode_context[ref_frame as usize] = c::COUNTER_TO_CONTEXT[context_counter.min(18)];
        for i in 0..2 {
            self.ref_list_mv[i] = Vp9Mv {
                row: self.clamp_mv_row(self.ref_list_mv[i].row as i32, 128) as i16,
                col: self.clamp_mv_col(self.ref_list_mv[i].col as i32, 128) as i16,
            };
        }
    }

    #[inline(always)]
    fn clamp_mv_row(&self, v: i32, border: i32) -> i32 {
        let bh = c::NUM_8X8_HIGH[self.mi_size] as i32;
        let to_top = -((self.mi_row as i32 * 8) * 8);
        let to_bottom = ((self.f.mi_rows as i32 - bh - self.mi_row as i32) * 8) * 8;
        v.clamp(to_top - border, to_bottom + border)
    }

    #[inline(always)]
    fn clamp_mv_col(&self, v: i32, border: i32) -> i32 {
        let bw = c::NUM_8X8_WIDE[self.mi_size] as i32;
        let to_left = -((self.mi_col as i32 * 8) * 8);
        let to_right = ((self.f.mi_cols as i32 - bw - self.mi_col as i32) * 8) * 8;
        v.clamp(to_left - border, to_right + border)
    }

    fn find_best_ref_mvs(&mut self, ref_list: usize) {
        let border = (160 - 4) << 3;
        for i in 0..2 {
            let mut dr = self.ref_list_mv[i].row as i32;
            let mut dc = self.ref_list_mv[i].col as i32;
            if !self.f.allow_high_precision_mv || !Self::use_mv_hp(self.ref_list_mv[i]) {
                if (dr & 1) != 0 {
                    dr += if dr > 0 { -1 } else { 1 };
                }
                if (dc & 1) != 0 {
                    dc += if dc > 0 { -1 } else { 1 };
                }
            }
            self.ref_list_mv[i] = Vp9Mv {
                row: self.clamp_mv_row(dr, border) as i16,
                col: self.clamp_mv_col(dc, border) as i16,
            };
        }
        self.nearest_mv[ref_list] = self.ref_list_mv[0];
        self.near_mv[ref_list] = self.ref_list_mv[1];
        self.best_mv[ref_list] = self.ref_list_mv[0];
    }

    unsafe fn append_sub8x8_mvs(&mut self, block: usize, ref_list: usize) {
        let r = if ref_list == 0 {
            self.ref_frame0
        } else {
            self.ref_frame1
        };
        unsafe { self.find_mv_refs(r, block as isize) };
        let mut list = [Vp9Mv::ZERO; 2];
        let mut dst;
        let mvs = &self.block_mvs[4 * ref_list..4 * ref_list + 4];
        if block == 0 {
            list[0] = self.ref_list_mv[0];
            list[1] = self.ref_list_mv[1];
            dst = 2;
        } else if block <= 2 {
            list[0] = mvs[0];
            dst = 1;
        } else {
            list[0] = mvs[2];
            dst = 1;
            let mut idx = 1isize;
            while idx >= 0 && dst < 2 {
                if mvs[idx as usize] != list[0] {
                    list[dst] = mvs[idx as usize];
                    dst += 1;
                }
                idx -= 1;
            }
        }
        let mut n = 0usize;
        while n < 2 && dst < 2 {
            if self.ref_list_mv[n] != list[0] {
                list[dst] = self.ref_list_mv[n];
                dst += 1;
            }
            n += 1;
        }
        if dst < 2 {
            list[dst] = Vp9Mv::ZERO;
        }
        self.nearest_mv[ref_list] = list[0];
        self.near_mv[ref_list] = list[1];
    }
}
