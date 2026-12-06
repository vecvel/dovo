//! SVQ3 motion vector prediction, edge emulation, and half-pel / third-pel motion compensation.

use super::tables::SCAN8;

pub(crate) const PART_NOT_AVAILABLE: i8 = -2;

// The chroma blocks (plane, x, y, height; 2 samples wide) predicted as the average of a second
// direction with a diagonal half-sample position, which the reference decoder writes without
// averaging: the oracle test allows its differences there and only there.
#[cfg(test)]
thread_local! {
    pub(crate) static TWO_WIDE_DIAGONAL_AVERAGES: std::cell::RefCell<Vec<(usize, usize, usize, usize)>> =
        const { std::cell::RefCell::new(Vec::new()) };
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum McMode {
    Fullpel,
    Halfpel,
    Thirdpel,
    Predict,
}

#[inline]
fn mid_pred(a: i16, b: i16, c: i16) -> i32 {
    let (a, b, c) = (a as i32, b as i32, c as i32);
    a + b + c - a.min(b).min(c) - a.max(b).max(c)
}

/// Computes the predicted motion vector (in 1/6th-pel units) for 4x4 block index `n` with
/// partition width `part_width_blocks` (`1`, `2`, or `4` 4x4 blocks).
pub(crate) fn pred_motion(
    mv_cache: &[[[i16; 2]; 5 * 8]; 2],
    ref_cache: &[[i8; 5 * 8]; 2],
    n: usize,
    part_width_blocks: usize,
    list: usize,
) -> (i32, i32) {
    let idx8 = SCAN8[n];
    let top_ref = ref_cache[list][idx8 - 8];
    let left_ref = ref_cache[list][idx8 - 1];
    let a = mv_cache[list][idx8 - 1];
    let b = mv_cache[list][idx8 - 8];

    let topright_ref = ref_cache[list][idx8 - 8 + part_width_blocks];
    let (diag_ref, c) = if topright_ref != PART_NOT_AVAILABLE {
        (topright_ref, mv_cache[list][idx8 - 8 + part_width_blocks])
    } else {
        (ref_cache[list][idx8 - 8 - 1], mv_cache[list][idx8 - 8 - 1])
    };

    let match_count = i32::from(diag_ref == 1) + i32::from(top_ref == 1) + i32::from(left_ref == 1);
    if match_count > 1 {
        (mid_pred(a[0], b[0], c[0]), mid_pred(a[1], b[1], c[1]))
    } else if match_count == 1 {
        if left_ref == 1 {
            (a[0] as i32, a[1] as i32)
        } else if top_ref == 1 {
            (b[0] as i32, b[1] as i32)
        } else {
            (c[0] as i32, c[1] as i32)
        }
    } else if top_ref == PART_NOT_AVAILABLE
        && diag_ref == PART_NOT_AVAILABLE
        && left_ref != PART_NOT_AVAILABLE
    {
        (a[0] as i32, a[1] as i32)
    } else {
        (mid_pred(a[0], b[0], c[0]), mid_pred(a[1], b[1], c[1]))
    }
}

#[allow(clippy::too_many_arguments)]
fn emulate_edge(
    src: &[u8],
    src_stride: usize,
    edge_w: i32,
    edge_h: i32,
    mx: i32,
    my: i32,
    w: usize,
    h: usize,
    buf: &mut [u8; 17 * 17],
) {
    for r in 0..h {
        let sy = (my + r as i32).clamp(0, edge_h - 1) as usize;
        let src_row = &src[sy * src_stride..];
        let dst_row = &mut buf[r * 17..r * 17 + w];
        for (c, dst) in dst_row.iter_mut().enumerate() {
            let sx = (mx + c as i32).clamp(0, edge_w - 1) as usize;
            *dst = src_row[sx];
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn mc_plane_part(
    dst: &mut [u8],
    dst_stride: usize,
    src: &[u8],
    src_stride: usize,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    mx: i32,
    my: i32,
    edge_w: i32,
    edge_h: i32,
    dxy: usize,
    thirdpel: bool,
    avg: bool,
    emu: bool,
) {
    let mut emu_buf = [0u8; 17 * 17];
    let (s_slice, s_base, s_str) = if emu {
        emulate_edge(
            src,
            src_stride,
            edge_w,
            edge_h,
            mx,
            my,
            width + 1,
            height + 1,
            &mut emu_buf,
        );
        (&emu_buf[..], 0usize, 17usize)
    } else {
        let base = (my as usize) * src_stride + (mx as usize);
        (src, base, src_stride)
    };

    let d_base = y * dst_stride + x;
    if thirdpel {
        apply_tpel(dst, d_base, dst_stride, s_slice, s_base, s_str, width, height, dxy, avg);
    } else {
        apply_hpel(dst, d_base, dst_stride, s_slice, s_base, s_str, width, height, dxy, avg);
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn apply_hpel(
    dst: &mut [u8],
    d_base: usize,
    d_stride: usize,
    src: &[u8],
    s_base: usize,
    s_stride: usize,
    width: usize,
    height: usize,
    dxy: usize,
    avg: bool,
) {
    for r in 0..height {
        let dr = d_base + r * d_stride;
        let sr = s_base + r * s_stride;
        let sr1 = sr + s_stride;
        for c in 0..width {
            let p = match dxy {
                0 => src[sr + c] as u32,
                1 => (src[sr + c] as u32 + src[sr + c + 1] as u32 + 1) >> 1,
                2 => (src[sr + c] as u32 + src[sr1 + c] as u32 + 1) >> 1,
                _ => {
                    (src[sr + c] as u32
                        + src[sr + c + 1] as u32
                        + src[sr1 + c] as u32
                        + src[sr1 + c + 1] as u32
                        + 2)
                        >> 2
                }
            };
            dst[dr + c] = if avg {
                ((dst[dr + c] as u32 + p + 1) >> 1) as u8
            } else {
                p as u8
            };
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn apply_tpel(
    dst: &mut [u8],
    d_base: usize,
    d_stride: usize,
    src: &[u8],
    s_base: usize,
    s_stride: usize,
    width: usize,
    height: usize,
    dxy: usize,
    avg: bool,
) {
    for r in 0..height {
        let dr = d_base + r * d_stride;
        let sr = s_base + r * s_stride;
        let sr1 = sr + s_stride;
        for c in 0..width {
            let a = src[sr + c] as u32;
            let b = src[sr + c + 1] as u32;
            let c0 = src[sr1 + c] as u32;
            let d = src[sr1 + c + 1] as u32;
            let p = match dxy {
                0 => a,
                1 => ((2 * a + b + 1) * 683) >> 11,
                2 => ((a + 2 * b + 1) * 683) >> 11,
                4 => ((2 * a + c0 + 1) * 683) >> 11,
                8 => ((a + 2 * c0 + 1) * 683) >> 11,
                5 => ((4 * a + 3 * b + 3 * c0 + 2 * d + 6) * 2731) >> 15,
                9 => ((3 * a + 2 * b + 4 * c0 + 3 * d + 6) * 2731) >> 15,
                6 => ((3 * a + 4 * b + 2 * c0 + 3 * d + 6) * 2731) >> 15,
                10 => ((2 * a + 3 * b + 3 * c0 + 4 * d + 6) * 2731) >> 15,
                _ => a,
            };
            dst[dr + c] = if avg {
                ((dst[dr + c] as u32 + p + 1) >> 1) as u8
            } else {
                p as u8
            };
        }
    }
}

/// Motion-compensates one luma+chroma partition (`width` x `height` luma samples) from `ref_planes`
/// into `cur_planes`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn mc_dir_part(
    cur_planes: &mut [Vec<u8>; 3],
    ref_planes: &[Vec<u8>; 3],
    y_stride: usize,
    c_stride: usize,
    h_edge_pos: usize,
    v_edge_pos: usize,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    mx_rel: i32,
    my_rel: i32,
    dxy: usize,
    thirdpel: bool,
    avg: bool,
) {
    let mut mx = mx_rel + x as i32;
    let mut my = my_rel + y as i32;
    let h_edge = h_edge_pos as i32;
    let v_edge = v_edge_pos as i32;
    let w_i = width as i32;
    let h_i = height as i32;

    let emu = mx < 0 || mx >= h_edge - w_i - 1 || my < 0 || my >= v_edge - h_i - 1;
    if emu {
        mx = mx.clamp(-16, h_edge - w_i + 15);
        my = my.clamp(-16, v_edge - h_i + 15);
    }

    mc_plane_part(
        &mut cur_planes[0],
        y_stride,
        &ref_planes[0],
        y_stride,
        x,
        y,
        width,
        height,
        mx,
        my,
        h_edge,
        v_edge,
        dxy,
        thirdpel,
        avg,
        emu,
    );

    let cmx = (mx + i32::from(mx < x as i32)) >> 1;
    let cmy = (my + i32::from(my < y as i32)) >> 1;
    let cw = width >> 1;
    let ch = height >> 1;
    let ch_edge = h_edge >> 1;
    let cv_edge = v_edge >> 1;

    for plane in 1..3 {
        #[cfg(test)]
        if avg && !thirdpel && dxy == 3 && cw == 2 {
            TWO_WIDE_DIAGONAL_AVERAGES.with(|r| r.borrow_mut().push((plane, x >> 1, y >> 1, ch)));
        }
        mc_plane_part(
            &mut cur_planes[plane],
            c_stride,
            &ref_planes[plane],
            c_stride,
            x >> 1,
            y >> 1,
            cw,
            ch,
            cmx,
            cmy,
            ch_edge,
            cv_edge,
            dxy,
            thirdpel,
            avg,
            emu,
        );
    }
}
