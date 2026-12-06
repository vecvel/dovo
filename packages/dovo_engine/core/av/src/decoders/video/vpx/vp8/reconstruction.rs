//! VP8 macroblock reconstruction (RFC 6386 sections 12-14, 18): coefficient tokens,
//! dequantization, inverse WHT/DCT, intra prediction, and inter six-tap/bilinear prediction.

use dovo_base::threads::VpxProgress;
use crate::decoders::video::vpx::bool_decoder::BoolDecoder;
use crate::decoders::video::vpx::picture::{VpxPicture, VpxPlane};
use super::loop_filter::Vp8FilterView;
use super::tables::{self, bmode, mode};
use super::{Vp8Dequant, Vp8MacroblockInfo, Vp8Mv};

pub struct Vp8FrameView<'a, 'b> {
    pub mb_cols: usize,
    pub mb_rows: usize,
    pub mb_stride: usize,
    pub info: *const Vp8MacroblockInfo,
    pub coded: *mut u8,
    pub b_modes: *const i8,
    pub sub_mvs: *const Vp8Mv,
    pub above_tokens: *mut u8,
    pub row_left_tokens: *mut u8,
    pub row_coefficients: *mut i16,
    pub partitions: *mut BoolDecoder<'a>,
    pub partition_count: usize,
    pub coef_probs: &'b [u8; 1056],
    pub dequant: &'b [Vp8Dequant; 4],
    pub picture: &'b VpxPicture<u8>,
    pub references: &'b [Option<VpxPictureRef>; 4],
    pub filters: &'b [[i16; 6]; 8],
    pub full_pixel: bool,
}

#[derive(Clone, Copy)]
pub struct VpxPictureRef {
    pub y: VpxPlane<u8>,
    pub u: VpxPlane<u8>,
    pub v: VpxPlane<u8>,
}

unsafe impl<'a, 'b> Send for Vp8FrameView<'a, 'b> {}
unsafe impl<'a, 'b> Sync for Vp8FrameView<'a, 'b> {}

pub fn reconstruct_row(
    view: &Vp8FrameView<'_, '_>,
    row: usize,
    progress: &VpxProgress,
    parsed: usize,
    built: usize,
) {
    let cols = view.mb_cols;
    let rows = view.mb_rows;
    let partitions = view.partition_count;
    if row >= partitions {
        progress.wait(built + row - partitions, cols);
    }
    unsafe {
        std::slice::from_raw_parts_mut(view.row_left_tokens.add(row * 9), 9).fill(0);
    }
    for col in 0..cols {
        progress.wait(parsed + row, col + 1);
        if row > 0 {
            progress.wait(built + row - 1, (col + 2).min(cols));
        }
        unsafe { macroblock(view, row, col) };
        if col == cols - 1 && row < rows - 1 {
            unsafe {
                let y = view.picture.y().row((row * 16 + 15) as isize);
                let x = cols * 16;
                let last = *y.add(x - 1);
                *y.add(x) = last;
                *y.add(x + 1) = last;
                *y.add(x + 2) = last;
                *y.add(x + 3) = last;
            }
        }
        progress.publish(built + row, col + 1);
    }
}

pub fn filter_row(
    filter: &Vp8FilterView<'_>,
    view: &Vp8FrameView<'_, '_>,
    row: usize,
    progress: &VpxProgress,
    built: usize,
    filtered: usize,
) {
    let cols = view.mb_cols;
    let reader = if row + 1 < view.mb_rows { row + 1 } else { row };
    for col in 0..cols {
        progress.wait(built + reader, (col + 2).min(cols));
        if row > 0 {
            progress.wait(filtered + row - 1, (col + 2).min(cols));
        }
        filter.macroblock(row, col);
        progress.publish(filtered + row, col + 1);
    }
}

unsafe fn macroblock(view: &Vp8FrameView<'_, '_>, row: usize, col: usize) {
    let index = (row + 1) * view.mb_stride + col + 1;
    let mb = unsafe { *view.info.add(index) };
    let coeffs = unsafe { std::slice::from_raw_parts_mut(view.row_coefficients.add(row * 400), 400) };
    let has_y2 = mb.y_mode != mode::B_PRED && mb.y_mode != mode::SPLIT_MV;
    let left = unsafe { std::slice::from_raw_parts_mut(view.row_left_tokens.add(row * 9), 9) };
    let above = unsafe { std::slice::from_raw_parts_mut(view.above_tokens.add(col * 9), 9) };
    let mut nonzero_mask = 0u32;
    let mut ac_mask = 0u32;

    if mb.skip {
        left[..8].fill(0);
        above[..8].fill(0);
        if has_y2 {
            left[8] = 0;
            above[8] = 0;
        }
    } else {
        let dq = view.dequant[mb.segment_id as usize];
        let bool = unsafe { &mut *view.partitions.add(row % view.partition_count) };
        if !bool.overran() {
            decode_tokens(
                bool,
                left,
                above,
                coeffs,
                has_y2,
                view.coef_probs,
                dq,
                &mut nonzero_mask,
                &mut ac_mask,
            );
        }
        if bool.overran() {
            if nonzero_mask != 0 {
                coeffs.fill(0);
            }
            nonzero_mask = 0;
            ac_mask = 0;
            left.fill(0);
            above.fill(0);
        }
    }
    unsafe { *view.coded.add(index) = if nonzero_mask != 0 { 1 } else { 0 } };

    let y_plane = view.picture.y();
    let u_plane = view.picture.u();
    let v_plane = view.picture.v();
    let y_dst = y_plane.ptr((col * 16) as isize, (row * 16) as isize);
    let u_dst = u_plane.ptr((col * 8) as isize, (row * 8) as isize);
    let v_dst = v_plane.ptr((col * 8) as isize, (row * 8) as isize);

    if has_y2 && (nonzero_mask & (1 << 24)) != 0 {
        inverse_walsh(coeffs);
        nonzero_mask |= 0xFFFF;
    } else if has_y2 {
        for b in 0..16 {
            coeffs[b * 16] = 0;
        }
    }

    unsafe {
        if mb.ref_frame == 0 {
            if mb.y_mode == mode::B_PRED {
                let modes = std::slice::from_raw_parts(view.b_modes.add(index * 16), 16);
                let above_right = y_dst.offset(-y_plane.stride + 16);
                for b in 0..16 {
                    let bx = ((b & 3) * 4) as isize;
                    let by = ((b >> 2) * 4) as isize;
                    let dst = y_dst.offset(by * y_plane.stride + bx);
                    let ar = if (b & 3) == 3 {
                        above_right
                    } else {
                        dst.offset(-y_plane.stride + 4)
                    };
                    intra_subblock(dst, y_plane.stride, modes[b], ar);
                    add_block(dst, y_plane.stride, &coeffs[b * 16..], nonzero_mask, ac_mask, b);
                }
            } else {
                intra_block(y_dst, y_plane.stride, 16, mb.y_mode, row > 0, col > 0);
                for b in 0..16 {
                    let dst = y_dst.offset(((b >> 2) * 4) as isize * y_plane.stride + ((b & 3) * 4) as isize);
                    add_block(dst, y_plane.stride, &coeffs[b * 16..], nonzero_mask, ac_mask, b);
                }
            }
            intra_block(u_dst, u_plane.stride, 8, mb.uv_mode, row > 0, col > 0);
            intra_block(v_dst, v_plane.stride, 8, mb.uv_mode, row > 0, col > 0);
        } else {
            predict_inter(view, &mb, index, row, col, y_dst, u_dst, v_dst);
            for b in 0..16 {
                let dst = y_dst.offset(((b >> 2) * 4) as isize * y_plane.stride + ((b & 3) * 4) as isize);
                add_block(dst, y_plane.stride, &coeffs[b * 16..], nonzero_mask, ac_mask, b);
            }
        }
        for b in 16..24 {
            let k = b & 3;
            let plane = if b < 20 { u_dst } else { v_dst };
            let stride = u_plane.stride;
            let dst = plane.offset(((k >> 1) * 4) as isize * stride + ((k & 1) * 4) as isize);
            add_block(dst, stride, &coeffs[b * 16..], nonzero_mask, ac_mask, b);
        }
    }
    if nonzero_mask != 0 {
        coeffs.fill(0);
    }
}

#[inline(always)]
unsafe fn add_block(
    dst: *mut u8,
    stride: isize,
    coeffs: &[i16],
    nonzero_mask: u32,
    ac_mask: u32,
    b: usize,
) {
    if (nonzero_mask & (1u32 << b)) == 0 {
        return;
    }
    unsafe {
        if (ac_mask & (1u32 << b)) != 0 {
            inverse_dct_add(coeffs, dst, stride);
        } else {
            dc_only_add(coeffs[0] as i32, dst, stride);
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn predict_inter(
    view: &Vp8FrameView<'_, '_>,
    mb: &Vp8MacroblockInfo,
    index: usize,
    row: usize,
    col: usize,
    y_dst: *mut u8,
    u_dst: *mut u8,
    v_dst: *mut u8,
) {
    let ref_pic = match view.references[mb.ref_frame as usize].or(view.references[1]) {
        Some(r) => r,
        None => {
            unsafe {
                let ys = view.picture.y().stride;
                let cs = view.picture.u().stride;
                for y in 0..16isize {
                    std::slice::from_raw_parts_mut(y_dst.offset(y * ys), 16).fill(128);
                }
                for y in 0..8isize {
                    std::slice::from_raw_parts_mut(u_dst.offset(y * cs), 8).fill(128);
                    std::slice::from_raw_parts_mut(v_dst.offset(y * cs), 8).fill(128);
                }
            }
            return;
        }
    };
    let filters = view.filters;
    let x0 = (col * 16) as isize;
    let y0 = (row * 16) as isize;
    unsafe {
        if mb.y_mode != mode::SPLIT_MV {
            let mv = mb.mv;
            inter_predict(y_dst, view.picture.y().stride, ref_pic.y, x0, y0, 16, 16, mv, filters);
            let mut cx = mv.x as i32;
            let mut cy = mv.y as i32;
            cx = (cx + if cx < 0 { -1 } else { 1 }) / 2;
            cy = (cy + if cy < 0 { -1 } else { 1 }) / 2;
            if view.full_pixel {
                cx &= !7;
                cy &= !7;
            }
            let cmv = Vp8Mv { x: cx as i16, y: cy as i16 };
            inter_predict(u_dst, view.picture.u().stride, ref_pic.u, x0 >> 1, y0 >> 1, 8, 8, cmv, filters);
            inter_predict(v_dst, view.picture.v().stride, ref_pic.v, x0 >> 1, y0 >> 1, 8, 8, cmv, filters);
        } else {
            let mvs = std::slice::from_raw_parts(view.sub_mvs.add(index * 16), 16);
            for (b, &mv) in mvs.iter().enumerate() {
                let bx = ((b & 3) * 4) as isize;
                let by = ((b >> 2) * 4) as isize;
                inter_predict(
                    y_dst.offset(by * view.picture.y().stride + bx),
                    view.picture.y().stride,
                    ref_pic.y,
                    x0 + bx,
                    y0 + by,
                    4,
                    4,
                    mv,
                    filters,
                );
            }
            for b in 0..4 {
                let k = (b >> 1) * 8 + (b & 1) * 2;
                let mut sx = mvs[k].x as i32 + mvs[k + 1].x as i32 + mvs[k + 4].x as i32 + mvs[k + 5].x as i32;
                let mut sy = mvs[k].y as i32 + mvs[k + 1].y as i32 + mvs[k + 4].y as i32 + mvs[k + 5].y as i32;
                sx = (sx + if sx < 0 { -4 } else { 4 }) / 8;
                sy = (sy + if sy < 0 { -4 } else { 4 }) / 8;
                if view.full_pixel {
                    sx &= !7;
                    sy &= !7;
                }
                let cmv = Vp8Mv { x: sx as i16, y: sy as i16 };
                let bx = ((b & 1) * 4) as isize;
                let by = ((b >> 1) * 4) as isize;
                inter_predict(
                    u_dst.offset(by * view.picture.u().stride + bx),
                    view.picture.u().stride,
                    ref_pic.u,
                    (x0 >> 1) + bx,
                    (y0 >> 1) + by,
                    4,
                    4,
                    cmv,
                    filters,
                );
                inter_predict(
                    v_dst.offset(by * view.picture.v().stride + bx),
                    view.picture.v().stride,
                    ref_pic.v,
                    (x0 >> 1) + bx,
                    (y0 >> 1) + by,
                    4,
                    4,
                    cmv,
                    filters,
                );
            }
        }
    }
}

// MARK: Tokens (13)

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn decode_tokens(
    bool: &mut BoolDecoder<'_>,
    left: &mut [u8],
    above: &mut [u8],
    coeffs: &mut [i16],
    has_y2: bool,
    probs: &[u8; 1056],
    dequant: Vp8Dequant,
    nonzero_mask: &mut u32,
    ac_mask: &mut u32,
) {
    if has_y2 {
        let n = decode_block(
            bool,
            (left[8] + above[8]) as usize,
            &mut coeffs[384..400],
            &probs[264..528],
            0,
            dequant.y2.0,
            dequant.y2.1,
        );
        let t = if n > 0 { 1 } else { 0 };
        left[8] = t;
        above[8] = t;
        if n > 0 {
            *nonzero_mask |= 1 << 24;
        }
    }
    let y_probs = if has_y2 {
        &probs[0..264]
    } else {
        &probs[3 * 264..4 * 264]
    };
    let first = if has_y2 { 1 } else { 0 };
    for b in 0..16 {
        let l = b >> 2;
        let a = b & 3;
        let n = decode_block(
            bool,
            (left[l] + above[a]) as usize,
            &mut coeffs[b * 16..(b + 1) * 16],
            y_probs,
            first,
            dequant.y1.0,
            dequant.y1.1,
        );
        let t = if n > first { 1 } else { 0 };
        left[l] = t;
        above[a] = t;
        if n > first {
            *nonzero_mask |= 1 << b;
        }
        if n > 1 {
            *ac_mask |= 1 << b;
        }
    }
    let uv_probs = &probs[2 * 264..3 * 264];
    for b in 16..24 {
        let k = b & 3;
        let base = if b < 20 { 4 } else { 6 };
        let l = base + (k >> 1);
        let a = base + (k & 1);
        let n = decode_block(
            bool,
            (left[l] + above[a]) as usize,
            &mut coeffs[b * 16..(b + 1) * 16],
            uv_probs,
            0,
            dequant.uv.0,
            dequant.uv.1,
        );
        let t = if n > 0 { 1 } else { 0 };
        left[l] = t;
        above[a] = t;
        if n > 0 {
            *nonzero_mask |= 1 << b;
        }
        if n > 1 {
            *ac_mask |= 1 << b;
        }
    }
}

/// One block type's token probabilities: band, context (the neighbours' and the previous
/// token's), tree node.
type BlockProbs = [[[u8; 11]; 3]; 8];

/// Each coefficient position's band, and a 17th entry for the position after the last.
const BANDS: [usize; 17] = {
    let mut b = [0usize; 17];
    let mut c = 0;
    while c < 16 {
        b[c] = tables::COEF_BANDS[c] as usize;
        c += 1;
    }
    b
};

/// Decodes one block's tokens from coefficient `first` into `coeffs` (dequantized, in raster
/// order) and returns the position after the last token (`first` when the block is empty).
#[inline(always)]
fn decode_block(
    bool: &mut BoolDecoder<'_>,
    start_ctx: usize,
    coeffs: &mut [i16],
    probs: &[u8],
    first: usize,
    dc: i32,
    ac: i32,
) -> usize {
    let (by_context, _) = probs.as_chunks::<11>();
    let (by_band, _) = by_context.as_chunks::<3>();
    let probs: &BlockProbs = by_band[..8].try_into().expect("8 bands");
    let coeffs: &mut [i16; 16] = (&mut coeffs[..16]).try_into().expect("16 coefficients");
    // A copy of the reader, so its state stays in registers for the block.
    let mut r = bool.clone();
    let mut c = first;
    let mut p = &probs[BANDS[c]][start_ctx];
    while c < 16 {
        if !r.read(p[0]) {
            break; // end of block
        }
        // Zeros, after which no end of block comes before a non-zero token.
        while !r.read(p[1]) {
            c += 1;
            if c == 16 {
                *bool = r;
                return 16;
            }
            p = &probs[BANDS[c]][0];
        }
        let (v, ctx) = if !r.read(p[2]) {
            (1, 1)
        } else {
            let v = if !r.read(p[3]) {
                if !r.read(p[4]) {
                    2
                } else {
                    3 + r.read(p[5]) as i32
                }
            } else if !r.read(p[6]) {
                if !r.read(p[7]) {
                    5 + r.read(159) as i32
                } else {
                    7 + 2 * r.read(165) as i32 + r.read(145) as i32
                }
            } else if !r.read(p[8]) {
                if !r.read(p[9]) {
                    11 + extra(&mut r, &tables::CAT3_PROBS)
                } else {
                    19 + extra(&mut r, &tables::CAT4_PROBS)
                }
            } else if !r.read(p[10]) {
                35 + extra(&mut r, &tables::CAT5_PROBS)
            } else {
                67 + extra(&mut r, &tables::CAT6_PROBS)
            };
            (v, 2)
        };
        let v = if r.read(128) { -v } else { v };
        coeffs[tables::ZIGZAG[c] as usize & 15] = (v * if c == 0 { dc } else { ac }) as i16;
        c += 1;
        p = &probs[BANDS[c]][ctx];
    }
    *bool = r;
    c
}

#[inline(always)]
fn extra(bool: &mut BoolDecoder<'_>, probs: &[u8]) -> i32 {
    let mut v = 0i32;
    for &pr in probs {
        v = (v << 1) | if bool.read(pr) { 1 } else { 0 };
    }
    v
}

// MARK: Transforms (14.3, 14.4)

fn inverse_walsh(coeffs: &mut [i16]) {
    let mut t = [0i32; 16];
    for k in 0..4 {
        let i0 = coeffs[384 + k] as i32;
        let i1 = coeffs[384 + 4 + k] as i32;
        let i2 = coeffs[384 + 8 + k] as i32;
        let i3 = coeffs[384 + 12 + k] as i32;
        let a1 = i0.wrapping_add(i3);
        let b1 = i1.wrapping_add(i2);
        let c1 = i1.wrapping_sub(i2);
        let d1 = i0.wrapping_sub(i3);
        t[k] = a1.wrapping_add(b1);
        t[4 + k] = c1.wrapping_add(d1);
        t[8 + k] = a1.wrapping_sub(b1);
        t[12 + k] = d1.wrapping_sub(c1);
    }
    for i in 0..4 {
        let k0 = t[i * 4];
        let k1 = t[i * 4 + 1];
        let k2 = t[i * 4 + 2];
        let k3 = t[i * 4 + 3];
        let a2 = k0.wrapping_add(k3);
        let b2 = k1.wrapping_add(k2);
        let c2 = k1.wrapping_sub(k2);
        let d2 = k0.wrapping_sub(k3);
        coeffs[(4 * i) * 16] = (a2.wrapping_add(b2).wrapping_add(3) >> 3) as i16;
        coeffs[(4 * i + 1) * 16] = (c2.wrapping_add(d2).wrapping_add(3) >> 3) as i16;
        coeffs[(4 * i + 2) * 16] = (a2.wrapping_sub(b2).wrapping_add(3) >> 3) as i16;
        coeffs[(4 * i + 3) * 16] = (d2.wrapping_sub(c2).wrapping_add(3) >> 3) as i16;
    }
    coeffs[384..400].fill(0);
}

#[inline(always)]
unsafe fn dc_only_add(dc: i32, dst: *mut u8, stride: isize) {
    let delta = (dc + 4) >> 3;
    unsafe {
        for y in 0..4isize {
            let row = dst.offset(y * stride);
            for x in 0..4 {
                let p = row.add(x);
                *p = (*p as i32 + delta).clamp(0, 255) as u8;
            }
        }
    }
}

#[inline(always)]
unsafe fn inverse_dct_add(input: &[i16], dst: *mut u8, stride: isize) {
    const C1: i32 = 20091;
    const S1: i32 = 35468;
    #[inline(always)]
    fn butterfly(x0: i32, x1: i32, x2: i32, x3: i32) -> (i32, i32, i32, i32) {
        let a1 = x0.wrapping_add(x2);
        let b1 = x0.wrapping_sub(x2);
        let c1 = (x1.wrapping_mul(S1) >> 16).wrapping_sub(x3.wrapping_add(x3.wrapping_mul(C1) >> 16));
        let d1 = x1.wrapping_add(x1.wrapping_mul(C1) >> 16).wrapping_add(x3.wrapping_mul(S1) >> 16);
        (a1.wrapping_add(d1), b1.wrapping_add(c1), b1.wrapping_sub(c1), a1.wrapping_sub(d1))
    }
    let mut temp = [0i32; 16];
    for c in 0..4 {
        let (v0, v1, v2, v3) = butterfly(
            input[c] as i32,
            input[4 + c] as i32,
            input[8 + c] as i32,
            input[12 + c] as i32,
        );
        temp[c] = (v0 as i16) as i32;
        temp[4 + c] = (v1 as i16) as i32;
        temp[8 + c] = (v2 as i16) as i32;
        temp[12 + c] = (v3 as i16) as i32;
    }
    unsafe {
        for i in 0..4 {
            let (h0, h1, h2, h3) = butterfly(temp[i * 4], temp[i * 4 + 1], temp[i * 4 + 2], temp[i * 4 + 3]);
            let r0 = h0.wrapping_add(4) >> 3;
            let r1 = h1.wrapping_add(4) >> 3;
            let r2 = h2.wrapping_add(4) >> 3;
            let r3 = h3.wrapping_add(4) >> 3;
            let out = dst.offset(i as isize * stride);
            *out.add(0) = (*out.add(0) as i32 + r0).clamp(0, 255) as u8;
            *out.add(1) = (*out.add(1) as i32 + r1).clamp(0, 255) as u8;
            *out.add(2) = (*out.add(2) as i32 + r2).clamp(0, 255) as u8;
            *out.add(3) = (*out.add(3) as i32 + r3).clamp(0, 255) as u8;
        }
    }
}

// MARK: Intra prediction (12)

unsafe fn intra_block(
    dst: *mut u8,
    stride: isize,
    size: usize,
    mb_mode: i8,
    have_above: bool,
    have_left: bool,
) {
    unsafe {
        let above = dst.offset(-stride);
        match mb_mode {
            mode::V => {
                for y in 0..size as isize {
                    std::ptr::copy_nonoverlapping(above, dst.offset(y * stride), size);
                }
            }
            mode::H => {
                for y in 0..size as isize {
                    let v = *dst.offset(y * stride - 1);
                    std::slice::from_raw_parts_mut(dst.offset(y * stride), size).fill(v);
                }
            }
            mode::TM => {
                let corner = *above.offset(-1) as i32;
                for y in 0..size as isize {
                    let row = dst.offset(y * stride);
                    let l = *row.offset(-1) as i32 - corner;
                    for x in 0..size {
                        *row.add(x) = (*above.add(x) as i32 + l).clamp(0, 255) as u8;
                    }
                }
            }
            _ => {
                let shift = if size == 16 { 3 } else { 2 };
                let mut sum = 0i32;
                let mut count = 0usize;
                if have_above {
                    for x in 0..size {
                        sum += *above.add(x) as i32;
                    }
                    count += 1;
                }
                if have_left {
                    for y in 0..size as isize {
                        sum += *dst.offset(y * stride - 1) as i32;
                    }
                    count += 1;
                }
                let dc = if count == 0 {
                    128u8
                } else {
                    let s = shift + count;
                    ((sum + (1 << (s - 1))) >> s) as u8
                };
                for y in 0..size as isize {
                    std::slice::from_raw_parts_mut(dst.offset(y * stride), size).fill(dc);
                }
            }
        }
    }
}

unsafe fn intra_subblock(dst: *mut u8, stride: isize, sub_mode: i8, above_right: *const u8) {
    unsafe {
        let a = dst.offset(-stride);
        let e = *a.offset(-1) as i32;
        let a0 = *a.add(0) as i32;
        let a1 = *a.add(1) as i32;
        let a2 = *a.add(2) as i32;
        let a3 = *a.add(3) as i32;
        let r0 = *above_right.add(0) as i32;
        let r1 = *above_right.add(1) as i32;
        let r2 = *above_right.add(2) as i32;
        let r3 = *above_right.add(3) as i32;
        let l0 = *dst.offset(-1) as i32;
        let l1 = *dst.offset(stride - 1) as i32;
        let l2 = *dst.offset(2 * stride - 1) as i32;
        let l3 = *dst.offset(3 * stride - 1) as i32;

        let put = |x: isize, y: isize, v: i32| {
            *dst.offset(y * stride + x) = v as u8;
        };
        #[inline(always)]
        fn avg3(x: i32, y: i32, z: i32) -> i32 {
            (x + 2 * y + z + 2) >> 2
        }
        #[inline(always)]
        fn avg2(x: i32, y: i32) -> i32 {
            (x + y + 1) >> 1
        }

        match sub_mode {
            bmode::DC => {
                let v = ((a0 + a1 + a2 + a3 + l0 + l1 + l2 + l3 + 4) >> 3) as u8;
                for y in 0..4isize {
                    std::slice::from_raw_parts_mut(dst.offset(y * stride), 4).fill(v);
                }
            }
            bmode::TM => {
                for y in 0..4isize {
                    let row = dst.offset(y * stride);
                    let l = *row.offset(-1) as i32 - e;
                    for x in 0..4 {
                        *row.add(x) = (*a.add(x) as i32 + l).clamp(0, 255) as u8;
                    }
                }
            }
            bmode::VE => {
                let v0 = avg3(e, a0, a1);
                let v1 = avg3(a0, a1, a2);
                let v2 = avg3(a1, a2, a3);
                let v3 = avg3(a2, a3, r0);
                for y in 0..4 {
                    put(0, y, v0);
                    put(1, y, v1);
                    put(2, y, v2);
                    put(3, y, v3);
                }
            }
            bmode::HE => {
                let h0 = avg3(e, l0, l1);
                let h1 = avg3(l0, l1, l2);
                let h2 = avg3(l1, l2, l3);
                let h3 = avg3(l2, l3, l3);
                for x in 0..4 {
                    put(x, 0, h0);
                    put(x, 1, h1);
                    put(x, 2, h2);
                    put(x, 3, h3);
                }
            }
            bmode::LD => {
                let d0 = avg3(a0, a1, a2);
                let d1 = avg3(a1, a2, a3);
                let d2 = avg3(a2, a3, r0);
                let d3 = avg3(a3, r0, r1);
                let d4 = avg3(r0, r1, r2);
                let d5 = avg3(r1, r2, r3);
                let d6 = avg3(r2, r3, r3);
                put(0, 0, d0); put(1, 0, d1); put(2, 0, d2); put(3, 0, d3);
                put(0, 1, d1); put(1, 1, d2); put(2, 1, d3); put(3, 1, d4);
                put(0, 2, d2); put(1, 2, d3); put(2, 2, d4); put(3, 2, d5);
                put(0, 3, d3); put(1, 3, d4); put(2, 3, d5); put(3, 3, d6);
            }
            bmode::RD => {
                let d0 = avg3(l3, l2, l1);
                let d1 = avg3(l2, l1, l0);
                let d2 = avg3(l1, l0, e);
                let d3 = avg3(l0, e, a0);
                let d4 = avg3(e, a0, a1);
                let d5 = avg3(a0, a1, a2);
                let d6 = avg3(a1, a2, a3);
                put(0, 0, d3); put(1, 0, d4); put(2, 0, d5); put(3, 0, d6);
                put(0, 1, d2); put(1, 1, d3); put(2, 1, d4); put(3, 1, d5);
                put(0, 2, d1); put(1, 2, d2); put(2, 2, d3); put(3, 2, d4);
                put(0, 3, d0); put(1, 3, d1); put(2, 3, d2); put(3, 3, d3);
            }
            bmode::VR => {
                put(0, 0, avg2(e, a0)); put(1, 0, avg2(a0, a1)); put(2, 0, avg2(a1, a2)); put(3, 0, avg2(a2, a3));
                put(0, 1, avg3(l0, e, a0)); put(1, 1, avg3(e, a0, a1)); put(2, 1, avg3(a0, a1, a2)); put(3, 1, avg3(a1, a2, a3));
                put(0, 2, avg3(l1, l0, e)); put(1, 2, avg2(e, a0)); put(2, 2, avg2(a0, a1)); put(3, 2, avg2(a1, a2));
                put(0, 3, avg3(l2, l1, l0)); put(1, 3, avg3(l0, e, a0)); put(2, 3, avg3(e, a0, a1)); put(3, 3, avg3(a0, a1, a2));
            }
            bmode::VL => {
                put(0, 0, avg2(a0, a1)); put(1, 0, avg2(a1, a2)); put(2, 0, avg2(a2, a3)); put(3, 0, avg2(a3, r0));
                put(0, 1, avg3(a0, a1, a2)); put(1, 1, avg3(a1, a2, a3)); put(2, 1, avg3(a2, a3, r0)); put(3, 1, avg3(a3, r0, r1));
                put(0, 2, avg2(a1, a2)); put(1, 2, avg2(a2, a3)); put(2, 2, avg2(a3, r0)); put(3, 2, avg3(r0, r1, r2));
                put(0, 3, avg3(a1, a2, a3)); put(1, 3, avg3(a2, a3, r0)); put(2, 3, avg3(a3, r0, r1)); put(3, 3, avg3(r1, r2, r3));
            }
            bmode::HD => {
                put(0, 0, avg2(l0, e)); put(1, 0, avg3(l0, e, a0)); put(2, 0, avg3(e, a0, a1)); put(3, 0, avg3(a0, a1, a2));
                put(0, 1, avg2(l1, l0)); put(1, 1, avg3(l1, l0, e)); put(2, 1, avg2(l0, e)); put(3, 1, avg3(l0, e, a0));
                put(0, 2, avg2(l2, l1)); put(1, 2, avg3(l2, l1, l0)); put(2, 2, avg2(l1, l0)); put(3, 2, avg3(l1, l0, e));
                put(0, 3, avg2(l3, l2)); put(1, 3, avg3(l3, l2, l1)); put(2, 3, avg2(l2, l1)); put(3, 3, avg3(l2, l1, l0));
            }
            _ => {
                put(0, 0, avg2(l0, l1)); put(1, 0, avg3(l0, l1, l2)); put(2, 0, avg2(l1, l2)); put(3, 0, avg3(l1, l2, l3));
                put(0, 1, avg2(l1, l2)); put(1, 1, avg3(l1, l2, l3)); put(2, 1, avg2(l2, l3)); put(3, 1, avg3(l2, l3, l3));
                put(0, 2, avg2(l2, l3)); put(1, 2, avg3(l2, l3, l3)); put(2, 2, l3); put(3, 2, l3);
                put(0, 3, l3); put(1, 3, l3); put(2, 3, l3); put(3, 3, l3);
            }
        }
    }
}

// MARK: Inter prediction (18.3)

#[allow(clippy::too_many_arguments)]
unsafe fn inter_predict(
    dst: *mut u8,
    dst_stride: isize,
    ref_plane: VpxPlane<u8>,
    x: isize,
    y: isize,
    w: usize,
    h: usize,
    mv: Vp8Mv,
    filters: &[[i16; 6]; 8],
) {
    let mx = (mv.x & 7) as usize;
    let my = (mv.y & 7) as usize;
    let rx = x + ((mv.x as isize) >> 3);
    let ry = y + ((mv.y as isize) >> 3);
    let b = ref_plane.border as isize;
    let inside = rx - 2 >= -b
        && ry - 2 >= -b
        && rx + w as isize + 3 <= ref_plane.width as isize + b
        && ry + h as isize + 3 <= ref_plane.height as isize + b;
    unsafe {
        if inside {
            inter_filter(dst, dst_stride, ref_plane.ptr(rx, ry), ref_plane.stride, w, h, mx, my, filters);
            return;
        }
        let mut buf = [0u8; 21 * 32];
        let max_x = ref_plane.width as isize - 1;
        let max_y = ref_plane.height as isize - 1;
        for j in 0..(h + 5) {
            let sy = (ry - 2 + j as isize).clamp(0, max_y);
            let src = ref_plane.row(sy);
            for i in 0..(w + 5) {
                let sx = (rx - 2 + i as isize).clamp(0, max_x);
                buf[j * 32 + i] = *src.offset(sx);
            }
        }
        inter_filter(
            dst,
            dst_stride,
            buf.as_ptr().add(2 * 32 + 2),
            32,
            w,
            h,
            mx,
            my,
            filters,
        );
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
unsafe fn inter_filter(
    dst: *mut u8,
    dst_stride: isize,
    src: *const u8,
    src_stride: isize,
    w: usize,
    h: usize,
    mx: usize,
    my: usize,
    filters: &[[i16; 6]; 8],
) {
    unsafe {
        if mx == 0 && my == 0 {
            for j in 0..h as isize {
                std::ptr::copy_nonoverlapping(src.offset(j * src_stride), dst.offset(j * dst_stride), w);
            }
            return;
        }
        if my == 0 {
            sixtap_pass(dst, dst_stride, src, src_stride, 1, w, h, &filters[mx]);
            return;
        }
        if mx == 0 {
            sixtap_pass(dst, dst_stride, src, src_stride, src_stride, w, h, &filters[my]);
            return;
        }
        let mut tmp = [0u8; 16 * 21];
        sixtap_pass(
            tmp.as_mut_ptr(),
            16,
            src.offset(-2 * src_stride),
            src_stride,
            1,
            w,
            h + 5,
            &filters[mx],
        );
        sixtap_pass(
            dst,
            dst_stride,
            tmp.as_ptr().add(2 * 16),
            16,
            16,
            w,
            h,
            &filters[my],
        );
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
unsafe fn sixtap_pass(
    dst: *mut u8,
    dst_stride: isize,
    src: *const u8,
    src_stride: isize,
    step: isize,
    w: usize,
    h: usize,
    taps: &[i16; 6],
) {
    let k0 = taps[0] as i32;
    let k1 = taps[1] as i32;
    let k2 = taps[2] as i32;
    let k3 = taps[3] as i32;
    let k4 = taps[4] as i32;
    let k5 = taps[5] as i32;
    unsafe {
        for j in 0..h as isize {
            let s = src.offset(j * src_stride);
            let d = dst.offset(j * dst_stride);
            for i in 0..w as isize {
                let p = s.offset(i);
                let acc = *p.offset(-2 * step) as i32 * k0
                    + *p.offset(-step) as i32 * k1
                    + *p as i32 * k2
                    + *p.offset(step) as i32 * k3
                    + *p.offset(2 * step) as i32 * k4
                    + *p.offset(3 * step) as i32 * k5;
                *d.offset(i) = ((acc + 64) >> 7).clamp(0, 255) as u8;
            }
        }
    }
}
