//! VP9 reconstruction (sections 8.5-8.6): per-superblock block records into pixels.

use crate::decoders::video::vpx::picture::{VpxPicture, VpxSample};
use super::constants as c;
use super::frame_state::{Vp9BlockRecord, Vp9BlockStore, Vp9FrameState, Vp9Mv, Vp9Reference, Vp9TxRecord};
use super::prediction::{predict_inter, predict_intra};
use super::residual::SCAN_SETS;
use super::transform::inverse_transform_add;

pub struct Vp9Reconstructor<P: VpxSample> {
    inter_temp: Vec<P>, // 336 * 64 + 16
    pred_temp: Vec<P>,  // 2 * 64 * 64
    fetch_temp: Vec<P>, // 160 * 160
    row_temp: Vec<P>,   // 512
    edges: [P; 512],
}

impl<P: VpxSample> Default for Vp9Reconstructor<P> {
    fn default() -> Self {
        Self::new()
    }
}

impl<P: VpxSample> Vp9Reconstructor<P> {
    pub fn new() -> Self {
        Self {
            inter_temp: vec![P::default(); 336 * 64 + 16],
            pred_temp: vec![P::default(); 2 * 64 * 64],
            fetch_temp: vec![P::default(); 160 * 160],
            row_temp: vec![P::default(); 512],
            edges: [P::default(); 512],
        }
    }

    pub fn superblock(
        &mut self,
        f: &Vp9FrameState,
        picture: &VpxPicture<P>,
        references: &[Option<Vp9Reference<'_, P>>; 3],
        slot: usize,
        sb_col: usize,
    ) {
        let store = &f.store;
        let sb = slot * store.sb_cols + sb_col;
        let count = store.block_counts[sb] as usize;
        if count == 0 {
            return;
        }
        unsafe {
            let blocks = store.blocks.as_ptr().add(sb * Vp9BlockStore::BLOCKS_PER_SUPERBLOCK);
            let mut transforms = store.transforms.as_ptr().add(sb * store.tx_per_superblock);
            let coefficients = store.coefficients.as_ptr().add(sb * store.coef_per_superblock) as *mut i32;
            let cols = f.mi_cols;

            for b in 0..count {
                let record = *blocks.add(b);
                let mi_row = record.mi_row as usize;
                let mi_col = record.mi_col as usize;
                let pos = mi_row * cols + mi_col;
                let mi_size = f.mi_sizes[pos] as usize;
                let tx_size = f.tx_sizes[pos] as usize;
                let y_mode = f.y_modes[pos];
                let uv_mode = record.uv_mode;
                let ref_frame0 = f.ref_frames[2 * pos];
                let ref_frame1 = f.ref_frames[2 * pos + 1];
                let interp_filter = f.interp_filters[pos] as usize;
                let sub_modes = f.sub_modes.as_ptr().add(4 * pos);
                let block_mvs = f.sub_mvs.as_ptr().add(8 * pos);
                let is_inter = (record.flags & Vp9BlockRecord::INTER) != 0;
                let has_tokens = (record.flags & Vp9BlockRecord::TOKENS) != 0;
                let avail_l = (record.flags & Vp9BlockRecord::LEFT) != 0;
                let avail_u = (record.flags & Vp9BlockRecord::ABOVE) != 0;

                self.block(
                    f,
                    picture,
                    references,
                    mi_row,
                    mi_col,
                    mi_size,
                    tx_size,
                    y_mode,
                    uv_mode,
                    ref_frame0,
                    ref_frame1,
                    interp_filter,
                    sub_modes,
                    block_mvs,
                    is_inter,
                    has_tokens,
                    avail_l,
                    avail_u,
                    &mut transforms,
                    coefficients,
                );
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    unsafe fn block(
        &mut self,
        f: &Vp9FrameState,
        picture: &VpxPicture<P>,
        references: &[Option<Vp9Reference<'_, P>>; 3],
        mi_row: usize,
        mi_col: usize,
        mi_size: usize,
        tx_size: usize,
        y_mode: u8,
        uv_mode: u8,
        ref_frame0: i8,
        ref_frame1: i8,
        interp_filter: usize,
        sub_modes: *const u8,
        block_mvs: *const Vp9Mv,
        is_inter: bool,
        has_tokens: bool,
        avail_l: bool,
        avail_u: bool,
        transforms: &mut *const Vp9TxRecord,
        coefficients: *mut i32,
    ) {
        let bsize = mi_size.max(c::BLOCK_8X8);
        unsafe {
            for plane_idx in 0..3 {
                let sub_x = if plane_idx > 0 { f.subsampling_x } else { 0 };
                let sub_y = if plane_idx > 0 { f.subsampling_y } else { 0 };
                let tx_sz = if plane_idx > 0 {
                    uv_tx_size(f, mi_size, tx_size)
                } else {
                    tx_size
                };
                let step = 1usize << tx_sz;
                let plane_sz = c::SS_SIZE[bsize * 4 + sub_x * 2 + sub_y];
                if plane_sz == c::BLOCK_INVALID {
                    return;
                }
                let num4x4_w = c::NUM_4X4_WIDE[plane_sz];
                let num4x4_h = c::NUM_4X4_HIGH[plane_sz];
                let base_x = (mi_col * 8) >> sub_x;
                let base_y = (mi_row * 8) >> sub_y;
                let pl = picture.plane(plane_idx);

                if is_inter {
                    if mi_size < c::BLOCK_8X8 {
                        for y in 0..num4x4_h {
                            for x in 0..num4x4_w {
                                predict_inter(
                                    f,
                                    references,
                                    plane_idx,
                                    pl,
                                    base_x + 4 * x,
                                    base_y + 4 * y,
                                    4,
                                    4,
                                    y * num4x4_w + x,
                                    mi_row,
                                    mi_col,
                                    mi_size,
                                    ref_frame0,
                                    ref_frame1,
                                    interp_filter,
                                    block_mvs,
                                    &mut self.inter_temp,
                                    &mut self.pred_temp,
                                    &mut self.fetch_temp,
                                    &mut self.row_temp,
                                );
                            }
                        }
                    } else {
                        predict_inter(
                            f,
                            references,
                            plane_idx,
                            pl,
                            base_x,
                            base_y,
                            num4x4_w * 4,
                            num4x4_h * 4,
                            0,
                            mi_row,
                            mi_col,
                            mi_size,
                            ref_frame0,
                            ref_frame1,
                            interp_filter,
                            block_mvs,
                            &mut self.inter_temp,
                            &mut self.pred_temp,
                            &mut self.fetch_temp,
                            &mut self.row_temp,
                        );
                    }
                    if !has_tokens {
                        continue;
                    }
                }

                let max_x = (f.mi_cols * 8) >> sub_x;
                let max_y = (f.mi_rows * 8) >> sub_y;
                let mut block_idx = 0usize;
                let mut y = 0usize;
                while y < num4x4_h {
                    let mut x = 0usize;
                    while x < num4x4_w {
                        let start_x = base_x + 4 * x;
                        let start_y = base_y + 4 * y;
                        if start_x < max_x && start_y < max_y {
                            if !is_inter {
                                predict_intra(
                                    f,
                                    plane_idx,
                                    pl,
                                    start_x,
                                    start_y,
                                    avail_l || x > 0,
                                    avail_u || y > 0,
                                    x + step < num4x4_w,
                                    tx_sz,
                                    block_idx,
                                    mi_size,
                                    y_mode,
                                    uv_mode,
                                    sub_modes,
                                    &mut self.edges,
                                );
                            }
                            if has_tokens {
                                let record = **transforms;
                                *transforms = (*transforms).add(1);
                                if record.eob > 0 {
                                    reconstruct_tx(
                                        f,
                                        pl,
                                        start_x,
                                        start_y,
                                        tx_sz,
                                        record,
                                        coefficients.add(record.coef_offset as usize),
                                    );
                                }
                            }
                        }
                        block_idx += 1;
                        x += step;
                    }
                    y += step;
                }
            }
        }
    }
}

#[inline(always)]
fn uv_tx_size(f: &Vp9FrameState, mi_size: usize, tx_size: usize) -> usize {
    if mi_size < c::BLOCK_8X8 {
        return c::TX_4X4;
    }
    let uv_size = c::SS_SIZE[mi_size * 4 + f.subsampling_x * 2 + f.subsampling_y];
    if uv_size == c::BLOCK_INVALID {
        return c::TX_4X4;
    }
    tx_size.min(c::MAX_TX_SIZE[uv_size])
}

unsafe fn reconstruct_tx<P: VpxSample>(
    f: &Vp9FrameState,
    pl: crate::decoders::video::vpx::picture::VpxPlane<P>,
    x: usize,
    y: usize,
    tx_sz: usize,
    record: Vp9TxRecord,
    coefficients: *mut i32,
) {
    let tx_type = record.tx_type as usize;
    let eob = record.eob as usize;
    unsafe {
        inverse_transform_add(
            coefficients,
            tx_sz,
            tx_type,
            eob,
            record.max_row as usize,
            f.lossless,
            f.bit_depth,
            pl.ptr(x as isize, y as isize),
            pl.stride,
        );
    }
    let area = 16usize << (tx_sz << 1);
    unsafe {
        if eob * 4 >= area {
            std::slice::from_raw_parts_mut(coefficients, area).fill(0);
        } else {
            let scan_index = if tx_sz == c::TX_32X32 {
                9
            } else {
                tx_sz * 3 + if tx_type == c::DCT_ADST { 1 } else if tx_type == c::ADST_DCT { 2 } else { 0 }
            };
            let transposed = &SCAN_SETS[scan_index].transposed;
            for &t_idx in &transposed[..eob] {
                *coefficients.add(t_idx as usize) = 0;
            }
        }
    }
}
