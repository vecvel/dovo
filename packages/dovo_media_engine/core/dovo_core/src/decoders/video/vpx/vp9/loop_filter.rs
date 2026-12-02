//! VP9 loop filter (VP9 bitstream specification, 8.8).

use crate::decoders::video::vpx::picture::{VpxPicture, VpxPlane, VpxSample};
use super::constants as c;
use super::frame_state::Vp9FrameState;

#[derive(Clone)]
pub struct Vp9LoopFilterLevels {
    pub levels: [u8; 64],
    pub sharpness: usize,
}

impl Default for Vp9LoopFilterLevels {
    fn default() -> Self {
        Self {
            levels: [0; 64],
            sharpness: 0,
        }
    }
}

pub struct Vp9LoopFilter {
    levels: [u8; 64],
    /// `(limit, blimit, thresh)` by level (8.8.4).
    limits: [(i32, i32, i32); 64],
}

impl Default for Vp9LoopFilter {
    fn default() -> Self {
        Self::new()
    }
}

impl Vp9LoopFilter {
    pub fn new() -> Self {
        Self {
            levels: [0; 64],
            limits: [(0, 0, 0); 64],
        }
    }

    pub fn prepare(&mut self, params: &Vp9LoopFilterLevels) {
        self.levels.copy_from_slice(&params.levels);
        let sharp = params.sharpness as i32;
        let shift = if sharp > 4 { 2 } else if sharp > 0 { 1 } else { 0 };
        for lvl in 0..64i32 {
            let limit = if sharp > 0 {
                (lvl >> shift).max(1).min(9 - sharp)
            } else {
                (lvl >> shift).max(1)
            };
            self.limits[lvl as usize] = (limit, 2 * (lvl + 2) + limit, lvl >> 4);
        }
    }

    /// Filters the superblock at superblock `(row, col)`.
    pub fn superblock<P: VpxSample>(&self, f: &Vp9FrameState, picture: &VpxPicture<P>, row: usize, col: usize) {
        for plane in 0..3 {
            let pl = picture.plane(plane);
            self.filter(f, pl, plane, 0, row * 8, col * 8);
            self.filter(f, pl, plane, 1, row * 8, col * 8);
        }
    }

    fn filter<P: VpxSample>(
        &self,
        f: &Vp9FrameState,
        pl: VpxPlane<P>,
        plane: usize,
        pass: usize,
        row: usize,
        col: usize,
    ) {
        let sub_x = if plane > 0 { f.subsampling_x } else { 0 };
        let sub_y = if plane > 0 { f.subsampling_y } else { 0 };
        let frame_sub_x = f.subsampling_x;
        let frame_sub_y = f.subsampling_y;
        let sub = if pass == 0 { sub_x } else { sub_y };
        let edge_len = 64 >> if pass == 0 { sub_y } else { sub_x };
        let mi_rows = f.mi_rows;
        let mi_cols = f.mi_cols;
        let bit_depth = f.bit_depth as i32;

        for edge in 0..(16 >> sub) {
            let mut i = 0usize;
            while i < edge_len {
                let cur_i = i;
                i += 4;
                let x = if pass == 0 {
                    col * 8 + edge * (4 << sub_x)
                } else {
                    col * 8 + (cur_i << sub_x)
                };
                let y = if pass == 0 {
                    row * 8 + (cur_i << sub_y)
                } else {
                    row * 8 + edge * (4 << sub_y)
                };
                if x >= 8 * mi_cols || y >= 8 * mi_rows {
                    continue;
                }
                if pass == 0 && x == 0 {
                    continue;
                }
                if pass == 1 && y == 0 {
                    continue;
                }
                let loop_col = ((x >> 3) >> sub_x) << sub_x;
                let loop_row = ((y >> 3) >> sub_y) << sub_y;
                let pos = loop_row * mi_cols + loop_col;
                let mi_size = f.mi_sizes[pos] as usize;
                let tx_size = f.tx_sizes[pos] as usize;
                let tx_sz = if plane > 0 {
                    if mi_size < c::BLOCK_8X8 {
                        c::TX_4X4
                    } else {
                        let uv = c::SS_SIZE[mi_size * 4 + frame_sub_x * 2 + frame_sub_y];
                        if uv == c::BLOCK_INVALID {
                            c::TX_4X4
                        } else {
                            tx_size.min(c::MAX_TX_SIZE[uv])
                        }
                    }
                } else {
                    tx_size
                };
                let sb_size = if sub == 0 {
                    mi_size
                } else {
                    mi_size.max(c::BLOCK_16X16)
                };
                let skip = f.skips[pos] != 0;
                let is_intra = f.ref_frames[2 * pos] <= c::INTRA_FRAME;
                let is_block_edge = if pass == 0 {
                    x % (8 * c::NUM_8X8_WIDE[sb_size]) == 0
                } else {
                    y % (8 * c::NUM_8X8_HIGH[sb_size]) == 0
                };
                let is_tx_edge = if pass == 1
                    && sub_x == 1
                    && (mi_cols & 1) == 1
                    && (edge & 1) == 1
                    && (x + 8) >= mi_cols * 8
                {
                    false
                } else {
                    edge % (1 << tx_sz) == 0
                };
                let is_32_edge = edge % 8 == 0;
                if !(is_block_edge || (is_tx_edge && (is_intra || !skip))) {
                    continue;
                }
                let base_size = if tx_sz == c::TX_4X4 && is_32_edge {
                    c::TX_8X8
                } else {
                    tx_sz.min(c::TX_16X16)
                };
                let mut filter_size = base_size;
                if base_size == c::TX_16X16 {
                    if pass == 0 && sub_x == 1 && (x >> 3) == mi_cols - 1 {
                        filter_size = c::TX_8X8;
                    }
                    if pass == 1 && sub_y == 1 && (y >> 3) == mi_rows - 1 {
                        filter_size = c::TX_8X8;
                    }
                }
                let segment = f.segment_ids[pos] as usize;
                let r = f.ref_frames[2 * pos].max(0) as usize;
                let mode = f.y_modes[pos];
                let mode_type = if mode == c::NEAREST_MV || mode == c::NEAR_MV || mode == c::NEW_MV {
                    1
                } else {
                    0
                };
                let lvl = self.levels[(segment * 4 + r) * 2 + mode_type] as usize;
                if lvl == 0 {
                    continue;
                }
                let (limit, blimit, thresh) = self.limits[lvl];
                let q0 = pl.ptr((x >> sub_x) as isize, (y >> sub_y) as isize);
                unsafe {
                    if pass == 0 {
                        P::vp9_lf_edge(
                            q0,
                            1,
                            pl.stride,
                            filter_size as i32,
                            limit,
                            blimit,
                            thresh,
                            bit_depth,
                        );
                    } else {
                        P::vp9_lf_edge(
                            q0,
                            pl.stride,
                            1,
                            filter_size as i32,
                            limit,
                            blimit,
                            thresh,
                            bit_depth,
                        );
                    }
                }
            }
        }
    }
}
