//! VP9 intra and inter prediction (VP9 bitstream specification, section 8.5).

use crate::decoders::video::vpx::picture::{VpxPlane, VpxSample};
use super::constants as c;
use super::frame_state::{Vp9FrameState, Vp9Mv, Vp9Reference};
use super::tables;

#[inline(always)]
fn round_q2(v: isize) -> isize {
    (v + if v < 0 { -1 } else { 1 }) / 2
}

#[inline(always)]
fn round_q4(v: isize) -> isize {
    (v + if v < 0 { -2 } else { 2 }) / 4
}

/// # Safety
/// Caller must ensure `pl`, `sub_modes`, and `x`/`y` bounds fit within the allocated frame.
#[allow(clippy::too_many_arguments)]
pub unsafe fn predict_intra<P: VpxSample>(
    f: &Vp9FrameState,
    plane_idx: usize,
    pl: VpxPlane<P>,
    x: usize,
    y: usize,
    have_left: bool,
    have_above: bool,
    not_on_right: bool,
    tx_sz: usize,
    block_idx: usize,
    mi_size: usize,
    y_mode: u8,
    uv_mode: u8,
    sub_modes: *const u8,
    edges: &mut [P; 512],
) {
    let mode = if plane_idx > 0 {
        uv_mode
    } else if mi_size >= c::BLOCK_8X8 {
        y_mode
    } else {
        unsafe { *sub_modes.add(block_idx) }
    };
    let log2 = tx_sz + 2;
    let n = 1usize << log2;
    let sub_x = if plane_idx > 0 { f.subsampling_x } else { 0 };
    let sub_y = if plane_idx > 0 { f.subsampling_y } else { 0 };
    let max_x = ((f.mi_cols * 8) >> sub_x) - 1;
    let max_y = ((f.mi_rows * 8) >> sub_y) - 1;
    let stride = pl.stride;
    let dst = pl.ptr(x as isize, y as isize);
    let bit_depth = f.bit_depth as i32;
    let base = 1i32 << (bit_depth - 1);

    unsafe {
        let above = edges.as_mut_ptr().add(16);
        let left = edges.as_mut_ptr().add(96);

        if !have_above {
            std::slice::from_raw_parts_mut(above.offset(-1), 2 * n + 1).fill(P::from_i32(base - 1));
        } else {
            let row = dst.offset(-stride);
            let limit = max_x - x;
            let count = if not_on_right && tx_sz == 0 { 2 * n } else { n };
            if limit >= count - 1 {
                std::ptr::copy_nonoverlapping(row, above, count);
            } else {
                for i in 0..count {
                    *above.add(i) = *row.add(i.min(limit));
                }
            }
            if count == n {
                std::slice::from_raw_parts_mut(above.add(n), n).fill(*above.add(n - 1));
            }
            *above.offset(-1) = if have_left {
                *row.offset(-1)
            } else {
                P::from_i32(base + 1)
            };
        }
        if have_left {
            let limit = max_y - y;
            for i in 0..n {
                *left.add(i) = *dst.offset(i.min(limit) as isize * stride - 1);
            }
        } else {
            std::slice::from_raw_parts_mut(left, n).fill(P::from_i32(base + 1));
        }
        *left.add(n) = *left.add(n - 1);
        *left.add(n + 1) = *left.add(n - 1);

        intra_predict_block(
            mode,
            log2,
            dst,
            stride,
            above,
            left,
            have_left,
            have_above,
            base,
            (1i32 << bit_depth) - 1,
            edges.as_mut_ptr().add(160),
        );
    }
}

/// # Safety
/// Caller must ensure `pl`, `references`, `block_mvs`, and scratch slices cover the block.
#[allow(clippy::too_many_arguments)]
pub unsafe fn predict_inter<P: VpxSample>(
    f: &Vp9FrameState,
    references: &[Option<Vp9Reference<'_, P>>; 3],
    plane_idx: usize,
    pl: VpxPlane<P>,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    block_idx: usize,
    mi_row: usize,
    mi_col: usize,
    mi_size: usize,
    ref_frame0: i8,
    ref_frame1: i8,
    interp_filter: usize,
    block_mvs: *const Vp9Mv,
    inter_temp: &mut [P],
    pred_temp: &mut [P],
    fetch_temp: &mut [P],
    row_temp: &mut [P],
) {
    let is_compound = ref_frame1 > c::INTRA_FRAME;
    let sx = if plane_idx > 0 { f.subsampling_x } else { 0 };
    let sy = if plane_idx > 0 { f.subsampling_y } else { 0 };
    let max_value = (1i32 << f.bit_depth) - 1;
    let ref_lists = if is_compound { 2 } else { 1 };

    unsafe {
        for ref_list in 0..ref_lists {
            let mvs = block_mvs.add(4 * ref_list);
            let (mv_row, mv_col) = if plane_idx == 0 || mi_size >= c::BLOCK_8X8 || (sx == 0 && sy == 0) {
                let m = *mvs.add(block_idx);
                (m.row as isize, m.col as isize)
            } else if sx == 0 {
                let m0 = *mvs.add(block_idx);
                let m1 = *mvs.add(block_idx + 2);
                (
                    round_q2(m0.row as isize + m1.row as isize),
                    round_q2(m0.col as isize + m1.col as isize),
                )
            } else if sy == 0 {
                let m0 = *mvs.add(block_idx);
                let m1 = *mvs.add(block_idx + 1);
                (
                    round_q2(m0.row as isize + m1.row as isize),
                    round_q2(m0.col as isize + m1.col as isize),
                )
            } else {
                let m0 = *mvs.add(0);
                let m1 = *mvs.add(1);
                let m2 = *mvs.add(2);
                let m3 = *mvs.add(3);
                (
                    round_q4(m0.row as isize + m1.row as isize + m2.row as isize + m3.row as isize),
                    round_q4(m0.col as isize + m1.col as isize + m2.col as isize + m3.col as isize),
                )
            };

            let bh = c::NUM_8X8_HIGH[mi_size] as isize;
            let bw = c::NUM_8X8_WIDE[mi_size] as isize;
            let to_top = (-((mi_row as isize * 8) * 16)) >> sy;
            let to_bottom = (((f.mi_rows as isize - bh - mi_row as isize) * 8) * 16) >> sy;
            let to_left = (-((mi_col as isize * 8) * 16)) >> sx;
            let to_right = (((f.mi_cols as isize - bw - mi_col as isize) * 8) * 16) >> sx;
            let spel_left = (4 + ((bw * 8) >> sx)) << 4;
            let spel_right = spel_left - 16;
            let spel_top = (4 + ((bh * 8) >> sy)) << 4;
            let spel_bottom = spel_top - 16;
            let clamped_row = ((2 * mv_row) >> sy).clamp(to_top - spel_top, to_bottom + spel_bottom);
            let clamped_col = ((2 * mv_col) >> sx).clamp(to_left - spel_left, to_right + spel_right);

            let ref_index = (if ref_list == 0 { ref_frame0 } else { ref_frame1 }) as isize - 1;
            if !(0..3).contains(&ref_index) {
                return;
            }
            let Some(ref_pic) = &references[ref_index as usize] else {
                return;
            };
            let ref_plane = ref_pic.picture.plane(plane_idx);
            let last_x = (((ref_pic.width + sx) >> sx) as isize) - 1;
            let last_y = (((ref_pic.height + sy) >> sy) as isize) - 1;

            let (out, out_stride): (*mut P, isize) = if is_compound {
                (pred_temp.as_mut_ptr().add(ref_list * 4096), 64)
            } else {
                (pl.ptr(x as isize, y as isize), pl.stride)
            };

            if ref_pic.unscaled() {
                let start_x = ((x as isize) << 4) + clamped_col;
                let start_y = ((y as isize) << 4) + clamped_row;
                unscaled_filter(
                    ref_plane,
                    last_x,
                    last_y,
                    start_x,
                    start_y,
                    w,
                    h,
                    tables::SUBPEL_FILTERS.as_ptr().add(interp_filter * 128),
                    out,
                    out_stride,
                    max_value,
                    inter_temp.as_mut_ptr(),
                    fetch_temp.as_mut_ptr(),
                );
            } else {
                let x_scale = ref_pic.x_scale;
                let y_scale = ref_pic.y_scale;
                let base_x = (x as isize * x_scale) >> 14;
                let base_y = (y as isize * y_scale) >> 14;
                let luma_x = if plane_idx > 0 { x << sx } else { x } as isize;
                let luma_y = if plane_idx > 0 { y << sy } else { y } as isize;
                let frac_x = ((16 * luma_x * x_scale) >> 14) & 15;
                let frac_y = ((16 * luma_y * y_scale) >> 14) & 15;
                let d_x = ((clamped_col * x_scale) >> 14) + frac_x;
                let d_y = ((clamped_row * y_scale) >> 14) + frac_y;
                let step_x = (16 * x_scale) >> 14;
                let step_y = (16 * y_scale) >> 14;
                scaled_filter(
                    ref_plane,
                    last_x,
                    last_y,
                    (base_x << 4) + d_x,
                    (base_y << 4) + d_y,
                    step_x,
                    step_y,
                    w,
                    h,
                    interp_filter,
                    out,
                    out_stride,
                    max_value,
                    inter_temp.as_mut_ptr(),
                    row_temp.as_mut_ptr(),
                );
            }
        }
        if is_compound {
            let p0 = pred_temp.as_ptr();
            let p1 = pred_temp.as_ptr().add(4096);
            for i in 0..h {
                P::vp9_avg(
                    p0.add(i * 64),
                    p1.add(i * 64),
                    pl.ptr(x as isize, (y + i) as isize),
                    w as i32,
                );
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn intra_predict_block<P: VpxSample>(
    mode: u8,
    log2: usize,
    dst: *mut P,
    stride: isize,
    above: *const P,
    left: *const P,
    have_left: bool,
    have_above: bool,
    base: i32,
    max_value: i32,
    scratch: *mut P,
) {
    let n = 1usize << log2;
    #[inline(always)]
    fn r1<P: VpxSample>(a: P, b: P) -> P {
        P::from_i32((a.to_i32() + b.to_i32() + 1) >> 1)
    }
    #[inline(always)]
    fn r2<P: VpxSample>(a: P, b: P, c: P) -> P {
        P::from_i32((a.to_i32() + 2 * b.to_i32() + c.to_i32() + 2) >> 2)
    }
    unsafe {
        let row = |i: usize| dst.offset(i as isize * stride);
        match mode {
            c::V_PRED => {
                for i in 0..n {
                    std::ptr::copy_nonoverlapping(above, row(i), n);
                }
            }
            c::H_PRED => {
                for i in 0..n {
                    std::slice::from_raw_parts_mut(row(i), n).fill(*left.add(i));
                }
            }
            c::D45_PRED => {
                let line = scratch;
                avg3(above, 2 * n - 2, line);
                *line.add(2 * n - 2) = *above.add(2 * n - 1);
                for i in 0..n {
                    std::ptr::copy_nonoverlapping(line.add(i), row(i), n);
                }
            }
            c::D63_PRED => {
                let cnt = (n - 1) / 2 + n;
                let even = scratch;
                let odd = scratch.add(128);
                avg2(above, cnt, even);
                avg3(above, cnt, odd);
                for i in 0..n {
                    let src = if (i & 1) == 0 { even } else { odd };
                    std::ptr::copy_nonoverlapping(src.add(i >> 1), row(i), n);
                }
            }
            c::D207_PRED => {
                let line = scratch;
                for m in 0..n {
                    *line.add(2 * m) = r1(*left.add(m), *left.add(m + 1));
                    *line.add(2 * m + 1) = r2(*left.add(m), *left.add(m + 1), *left.add(m + 2));
                }
                std::slice::from_raw_parts_mut(line.add(2 * n), n).fill(*left.add(n - 1));
                for i in 0..n {
                    std::ptr::copy_nonoverlapping(line.add(2 * i), row(i), n);
                }
            }
            c::D135_PRED => {
                let edge = scratch;
                let line = scratch.add(96);
                for t in 0..n {
                    *edge.add(n - 1 - t) = *left.add(t);
                }
                std::ptr::copy_nonoverlapping(above.offset(-1), edge.add(n), n + 1);
                avg3(edge, 2 * n - 1, line);
                for i in 0..n {
                    std::ptr::copy_nonoverlapping(line.add(n - 1 - i), row(i), n);
                }
            }
            c::D117_PRED => {
                let even = scratch.add(n);
                let odd = scratch.add(96 + n);
                avg2(above.offset(-1), n, even);
                *odd = r2(*left, *above.offset(-1), *above);
                if n > 1 {
                    avg3(above.offset(-1), n - 1, odd.add(1));
                }
                let column0 = |i: usize| -> P {
                    if i == 2 {
                        r2(*above.offset(-1), *left, *left.add(1))
                    } else {
                        r2(*left.add(i - 3), *left.add(i - 2), *left.add(i - 1))
                    }
                };
                let mut t = 1usize;
                while 2 * t < n {
                    *even.offset(-(t as isize)) = column0(2 * t);
                    t += 1;
                }
                t = 1;
                while 2 * t + 1 < n {
                    *odd.offset(-(t as isize)) = column0(2 * t + 1);
                    t += 1;
                }
                for i in 0..n {
                    let src = if (i & 1) == 0 { even } else { odd };
                    std::ptr::copy_nonoverlapping(src.offset(-((i >> 1) as isize)), row(i), n);
                }
            }
            c::D153_PRED => {
                let line = scratch.add(2 * n);
                *line.add(0) = r1(*left, *above.offset(-1));
                *line.add(1) = r2(*left, *above.offset(-1), *above);
                if n > 2 {
                    avg3(above.offset(-1), n - 2, line.add(2));
                }
                for r in 1..n {
                    *line.offset(-((2 * r) as isize)) = r1(*left.add(r - 1), *left.add(r));
                    *line.offset(1 - (2 * r) as isize) = if r == 1 {
                        r2(*above.offset(-1), *left, *left.add(1))
                    } else {
                        r2(*left.add(r - 2), *left.add(r - 1), *left.add(r))
                    };
                }
                for i in 0..n {
                    std::ptr::copy_nonoverlapping(line.offset(-((2 * i) as isize)), row(i), n);
                }
            }
            c::TM_PRED => {
                let corner = (*above.offset(-1)).to_i32();
                for i in 0..n {
                    let l = (*left.add(i)).to_i32() - corner;
                    let out = row(i);
                    for j in 0..n {
                        *out.add(j) = P::from_i32(((*above.add(j)).to_i32() + l).clamp(0, max_value));
                    }
                }
            }
            _ => {
                let mut sum = 0i32;
                if have_left {
                    for i in 0..n {
                        sum += (*left.add(i)).to_i32();
                    }
                }
                if have_above {
                    for i in 0..n {
                        sum += (*above.add(i)).to_i32();
                    }
                }
                let value = if have_left && have_above {
                    (sum + n as i32) >> (log2 + 1)
                } else if have_left || have_above {
                    (sum + (1 << (log2 - 1))) >> log2
                } else {
                    base
                };
                let fill = P::from_i32(value);
                for i in 0..n {
                    std::slice::from_raw_parts_mut(row(i), n).fill(fill);
                }
            }
        }
    }
}

#[inline(always)]
unsafe fn avg2<P: VpxSample>(a: *const P, count: usize, out: *mut P) {
    unsafe {
        for k in 0..count {
            *out.add(k) = P::from_i32(((*a.add(k)).to_i32() + (*a.add(k + 1)).to_i32() + 1) >> 1);
        }
    }
}

#[inline(always)]
unsafe fn avg3<P: VpxSample>(a: *const P, count: usize, out: *mut P) {
    unsafe {
        for k in 0..count {
            *out.add(k) = P::from_i32(
                ((*a.add(k)).to_i32() + 2 * (*a.add(k + 1)).to_i32() + (*a.add(k + 2)).to_i32() + 2) >> 2,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn unscaled_filter<P: VpxSample>(
    ref_plane: VpxPlane<P>,
    last_x: isize,
    last_y: isize,
    start_x: isize,
    start_y: isize,
    w: usize,
    h: usize,
    taps: *const i16,
    dst: *mut P,
    dst_stride: isize,
    max_value: i32,
    temp: *mut P,
    fetch: *mut P,
) {
    let ix = start_x >> 4;
    let iy = start_y >> 4;
    let fx = (start_x & 15) as usize;
    let fy = (start_y & 15) as usize;
    let b = ref_plane.border as isize;
    unsafe {
        let (src, src_stride) = if ix - 3 >= -b
            && iy - 3 >= -b
            && ix + w as isize + 4 <= ref_plane.width as isize + b
            && iy + h as isize + 4 <= ref_plane.height as isize + b
        {
            (ref_plane.ptr(ix, iy) as *const P, ref_plane.stride)
        } else {
            let fw = w + 7;
            let fh = h + 7;
            for r in 0..fh {
                let sy = (iy - 3 + r as isize).clamp(0, last_y);
                let srow = ref_plane.row(sy);
                let drow = fetch.add(r * 160);
                for c in 0..fw {
                    let sx = (ix - 3 + c as isize).clamp(0, last_x);
                    *drow.add(c) = *srow.offset(sx);
                }
            }
            (fetch.add(3 * 160 + 3) as *const P, 160isize)
        };

        let h_taps = taps.add(fx * 8);
        let v_taps = taps.add(fy * 8);
        if fx == 0 && fy == 0 {
            for r in 0..h as isize {
                std::ptr::copy_nonoverlapping(src.offset(r * src_stride), dst.offset(r * dst_stride), w);
            }
        } else if fy == 0 {
            P::vp9_mc8(src.offset(-3), 1, src_stride, dst, dst_stride, w as i32, h as i32, h_taps, max_value);
        } else if fx == 0 {
            P::vp9_mc8(
                src.offset(-3 * src_stride),
                src_stride,
                src_stride,
                dst,
                dst_stride,
                w as i32,
                h as i32,
                v_taps,
                max_value,
            );
        } else {
            P::vp9_mc8(
                src.offset(-3 * src_stride - 3),
                1,
                src_stride,
                temp,
                64,
                w as i32,
                (h + 7) as i32,
                h_taps,
                max_value,
            );
            P::vp9_mc8(temp, 64, 64, dst, dst_stride, w as i32, h as i32, v_taps, max_value);
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn scaled_filter<P: VpxSample>(
    ref_plane: VpxPlane<P>,
    last_x: isize,
    last_y: isize,
    start_x: isize,
    start_y: isize,
    step_x: isize,
    step_y: isize,
    w: usize,
    h: usize,
    kind: usize,
    dst: *mut P,
    dst_stride: isize,
    max_value: i32,
    temp: *mut P,
    row: *mut P,
) {
    let intermediate_height = ((((h as isize - 1) * step_y + 15) >> 4) + 8).min(336) as usize;
    let first_x = (start_x >> 4) - 3;
    let last_read = ((start_x + step_x * (w as isize - 1)) >> 4) + 4;
    let b = ref_plane.border as isize;
    let in_place = first_x >= -b && last_read < ref_plane.width as isize + b && last_read - first_x < 504;
    let adj_start_x = (start_x - (first_x << 4)) as i32;
    unsafe {
        let kernels = tables::SUBPEL_FILTERS.as_ptr().add(kind * 128);
        for r in 0..intermediate_height {
            let source = ref_plane.row(((start_y >> 4) + r as isize - 3).clamp(0, last_y));
            let s: *const P = if in_place {
                source.offset(first_x)
            } else {
                let span = (last_read - first_x + 1).clamp(0, 504) as usize;
                for c in 0..span {
                    *row.add(c) = *source.offset((first_x + c as isize).clamp(0, last_x));
                }
                row
            };
            P::vp9_scaled_row(
                s,
                adj_start_x,
                step_x as i32,
                w as i32,
                kernels,
                temp.add(r * 64),
                max_value,
            );
        }
        for r in 0..h {
            let p = (start_y & 15) + step_y * r as isize;
            let row_idx = ((p >> 4) as usize).min(intermediate_height - 8);
            let base = temp.add(row_idx * 64);
            let k = kernels.add(((p & 15) as usize) * 8);
            P::vp9_mc8(
                base,
                64,
                64,
                dst.offset(r as isize * dst_stride),
                dst_stride,
                w as i32,
                1,
                k,
                max_value,
            );
        }
    }
}
