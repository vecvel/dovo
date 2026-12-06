//! SVQ3 intra spatial prediction (`4x4` luma, `16x16` luma, and `8x8` chroma).

use super::tables::SCAN8;

pub(crate) const VERT_PRED: i8 = 0;
pub(crate) const HOR_PRED: i8 = 1;
pub(crate) const DC_PRED: i8 = 2;
pub(crate) const DIAG_DOWN_LEFT_PRED: i8 = 3;
pub(crate) const DIAG_DOWN_RIGHT_PRED: i8 = 4;
pub(crate) const VERT_RIGHT_PRED: i8 = 5;
pub(crate) const HOR_DOWN_PRED: i8 = 6;
pub(crate) const VERT_LEFT_PRED: i8 = 7;
pub(crate) const HOR_UP_PRED: i8 = 8;
pub(crate) const LEFT_DC_PRED: i8 = 9;
pub(crate) const TOP_DC_PRED: i8 = 10;
pub(crate) const DC_128_PRED: i8 = 11;

pub(crate) const DC_PRED8X8: i8 = 0;
pub(crate) const HOR_PRED8X8: i8 = 1;
pub(crate) const VERT_PRED8X8: i8 = 2;
pub(crate) const PLANE_PRED8X8: i8 = 3;
pub(crate) const LEFT_DC_PRED8X8: i8 = 4;
pub(crate) const TOP_DC_PRED8X8: i8 = 5;
pub(crate) const DC_128_PRED8X8: i8 = 6;
pub(crate) const MAD_COW_DC_L0T_PRED8X8: i8 = 7;
pub(crate) const MAD_COW_DC_0LT_PRED8X8: i8 = 8;
pub(crate) const MAD_COW_DC_L00_PRED8X8: i8 = 9;
pub(crate) const MAD_COW_DC_0L0_PRED8X8: i8 = 10;

/// Validates and remaps `4x4` intra modes according to top and left sample availability.
pub(crate) fn check_intra4x4_pred_mode(
    cache: &mut [i8; 5 * 8],
    top_avail: u32,
    left_avail: u32,
) -> bool {
    const TOP_MAP: [i8; 12] = [-1, 0, LEFT_DC_PRED, -1, -1, -1, -1, -1, 0, 0, 0, 0];
    const LEFT_MAP: [i8; 12] = [0, -1, TOP_DC_PRED, 0, -1, -1, -1, 0, -1, DC_128_PRED, 0, 0];
    const LEFT_MASKS: [u32; 4] = [0x8000, 0x2000, 0x80, 0x20];

    if (top_avail & 0x8000) == 0 {
        for i in 0..4 {
            let mode = cache[SCAN8[0] + i];
            if !(0..12).contains(&mode) {
                return false;
            }
            let mapped = TOP_MAP[mode as usize];
            if mapped < 0 {
                return false;
            }
            if mapped > 0 {
                cache[SCAN8[0] + i] = mapped;
            }
        }
    }

    if (left_avail & 0x8888) != 0x8888 {
        for (i, &mask) in LEFT_MASKS.iter().enumerate() {
            if (left_avail & mask) == 0 {
                let mode = cache[SCAN8[0] + 8 * i];
                if !(0..12).contains(&mode) {
                    return false;
                }
                let mapped = LEFT_MAP[mode as usize];
                if mapped < 0 {
                    return false;
                }
                if mapped > 0 {
                    cache[SCAN8[0] + 8 * i] = mapped;
                }
            }
        }
    }

    true
}

/// Validates and remaps `16x16` or `8x8` intra DC/directional modes according to neighbor
/// availability.
pub(crate) fn check_intra_pred_mode(
    top_avail: u32,
    left_avail: u32,
    mut mode: i8,
    is_chroma: bool,
) -> Option<i8> {
    const TOP_MAP: [i8; 4] = [LEFT_DC_PRED8X8, 1, -1, -1];
    const LEFT_MAP: [i8; 5] = [TOP_DC_PRED8X8, -1, 2, -1, DC_128_PRED8X8];

    if !(0..=3).contains(&mode) {
        return None;
    }
    if (top_avail & 0x8000) == 0 {
        mode = TOP_MAP[mode as usize];
        if mode < 0 {
            return None;
        }
    }
    if (left_avail & 0x8080) != 0x8080 {
        mode = LEFT_MAP[mode as usize];
        if mode < 0 {
            return None;
        }
        if is_chroma && (left_avail & 0x8080) != 0 {
            mode = MAD_COW_DC_L0T_PRED8X8
                + i8::from((left_avail & 0x8000) == 0)
                + 2 * i8::from(mode == DC_128_PRED8X8);
        }
    }
    Some(mode)
}

#[inline]
fn fill_4x4(plane: &mut [u8], base: usize, stride: usize, val: u8) {
    for r in 0..4 {
        plane[base + r * stride..base + r * stride + 4].fill(val);
    }
}

/// Runs `4x4` intra luma prediction (including SVQ3's diagonal down-left mode).
pub(crate) fn pred4x4(plane: &mut [u8], base: usize, stride: usize, mode: i8) {
    match mode {
        VERT_PRED => {
            let t = [
                plane[base - stride],
                plane[base - stride + 1],
                plane[base - stride + 2],
                plane[base - stride + 3],
            ];
            for r in 0..4 {
                plane[base + r * stride..base + r * stride + 4].copy_from_slice(&t);
            }
        }
        HOR_PRED => {
            for r in 0..4 {
                let l = plane[base + r * stride - 1];
                plane[base + r * stride..base + r * stride + 4].fill(l);
            }
        }
        DC_PRED => {
            let sum = plane[base - stride] as u32
                + plane[base - stride + 1] as u32
                + plane[base - stride + 2] as u32
                + plane[base - stride + 3] as u32
                + plane[base - 1] as u32
                + plane[base + stride - 1] as u32
                + plane[base + 2 * stride - 1] as u32
                + plane[base + 3 * stride - 1] as u32;
            fill_4x4(plane, base, stride, ((sum + 4) >> 3) as u8);
        }
        LEFT_DC_PRED => {
            let sum = plane[base - 1] as u32
                + plane[base + stride - 1] as u32
                + plane[base + 2 * stride - 1] as u32
                + plane[base + 3 * stride - 1] as u32;
            fill_4x4(plane, base, stride, ((sum + 2) >> 2) as u8);
        }
        TOP_DC_PRED => {
            let sum = plane[base - stride] as u32
                + plane[base - stride + 1] as u32
                + plane[base - stride + 2] as u32
                + plane[base - stride + 3] as u32;
            fill_4x4(plane, base, stride, ((sum + 2) >> 2) as u8);
        }
        DC_128_PRED => fill_4x4(plane, base, stride, 128),
        DIAG_DOWN_LEFT_PRED => {
            let t1 = plane[base - stride + 1] as u32;
            let t2 = plane[base - stride + 2] as u32;
            let t3 = plane[base - stride + 3] as u32;
            let l1 = plane[base + stride - 1] as u32;
            let l2 = plane[base + 2 * stride - 1] as u32;
            let l3 = plane[base + 3 * stride - 1] as u32;

            let d0 = ((l1 + t1) >> 1) as u8;
            let d1 = ((l2 + t2) >> 1) as u8;
            let d2 = ((l3 + t3) >> 1) as u8;

            fill_4x4(plane, base, stride, d2);
            plane[base] = d0;
            plane[base + 1] = d1;
            plane[base + stride] = d1;
        }
        DIAG_DOWN_RIGHT_PRED => {
            let lt = plane[base - stride - 1] as u32;
            let t0 = plane[base - stride] as u32;
            let t1 = plane[base - stride + 1] as u32;
            let t2 = plane[base - stride + 2] as u32;
            let t3 = plane[base - stride + 3] as u32;
            let l0 = plane[base - 1] as u32;
            let l1 = plane[base + stride - 1] as u32;
            let l2 = plane[base + 2 * stride - 1] as u32;
            let l3 = plane[base + 3 * stride - 1] as u32;

            let m3 = ((l3 + 2 * l2 + l1 + 2) >> 2) as u8;
            let m2 = ((l2 + 2 * l1 + l0 + 2) >> 2) as u8;
            let m1 = ((l1 + 2 * l0 + lt + 2) >> 2) as u8;
            let d0 = ((l0 + 2 * lt + t0 + 2) >> 2) as u8;
            let p1 = ((lt + 2 * t0 + t1 + 2) >> 2) as u8;
            let p2 = ((t0 + 2 * t1 + t2 + 2) >> 2) as u8;
            let p3 = ((t1 + 2 * t2 + t3 + 2) >> 2) as u8;

            plane[base + 3 * stride] = m3;
            plane[base + 2 * stride] = m2;
            plane[base + 3 * stride + 1] = m2;
            plane[base + stride] = m1;
            plane[base + 2 * stride + 1] = m1;
            plane[base + 3 * stride + 2] = m1;
            plane[base] = d0;
            plane[base + stride + 1] = d0;
            plane[base + 2 * stride + 2] = d0;
            plane[base + 3 * stride + 3] = d0;
            plane[base + 1] = p1;
            plane[base + stride + 2] = p1;
            plane[base + 2 * stride + 3] = p1;
            plane[base + 2] = p2;
            plane[base + stride + 3] = p2;
            plane[base + 3] = p3;
        }
        VERT_RIGHT_PRED => {
            let lt = plane[base - stride - 1] as u32;
            let t0 = plane[base - stride] as u32;
            let t1 = plane[base - stride + 1] as u32;
            let t2 = plane[base - stride + 2] as u32;
            let t3 = plane[base - stride + 3] as u32;
            let l0 = plane[base - 1] as u32;
            let l1 = plane[base + stride - 1] as u32;
            let l2 = plane[base + 2 * stride - 1] as u32;

            plane[base] = ((lt + t0 + 1) >> 1) as u8;
            plane[base + 2 * stride + 1] = plane[base];
            plane[base + 1] = ((t0 + t1 + 1) >> 1) as u8;
            plane[base + 2 * stride + 2] = plane[base + 1];
            plane[base + 2] = ((t1 + t2 + 1) >> 1) as u8;
            plane[base + 2 * stride + 3] = plane[base + 2];
            plane[base + 3] = ((t2 + t3 + 1) >> 1) as u8;

            plane[base + stride] = ((l0 + 2 * lt + t0 + 2) >> 2) as u8;
            plane[base + 3 * stride + 1] = plane[base + stride];
            plane[base + stride + 1] = ((lt + 2 * t0 + t1 + 2) >> 2) as u8;
            plane[base + 3 * stride + 2] = plane[base + stride + 1];
            plane[base + stride + 2] = ((t0 + 2 * t1 + t2 + 2) >> 2) as u8;
            plane[base + 3 * stride + 3] = plane[base + stride + 2];
            plane[base + stride + 3] = ((t1 + 2 * t2 + t3 + 2) >> 2) as u8;

            plane[base + 2 * stride] = ((lt + 2 * l0 + l1 + 2) >> 2) as u8;
            plane[base + 3 * stride] = ((l0 + 2 * l1 + l2 + 2) >> 2) as u8;
        }
        HOR_DOWN_PRED => {
            let lt = plane[base - stride - 1] as u32;
            let t0 = plane[base - stride] as u32;
            let t1 = plane[base - stride + 1] as u32;
            let t2 = plane[base - stride + 2] as u32;
            let l0 = plane[base - 1] as u32;
            let l1 = plane[base + stride - 1] as u32;
            let l2 = plane[base + 2 * stride - 1] as u32;
            let l3 = plane[base + 3 * stride - 1] as u32;

            plane[base] = ((lt + l0 + 1) >> 1) as u8;
            plane[base + stride + 2] = plane[base];
            plane[base + 1] = ((l0 + 2 * lt + t0 + 2) >> 2) as u8;
            plane[base + stride + 3] = plane[base + 1];
            plane[base + 2] = ((lt + 2 * t0 + t1 + 2) >> 2) as u8;
            plane[base + 3] = ((t0 + 2 * t1 + t2 + 2) >> 2) as u8;

            plane[base + stride] = ((l0 + l1 + 1) >> 1) as u8;
            plane[base + 2 * stride + 2] = plane[base + stride];
            plane[base + stride + 1] = ((lt + 2 * l0 + l1 + 2) >> 2) as u8;
            plane[base + 2 * stride + 3] = plane[base + stride + 1];

            plane[base + 2 * stride] = ((l1 + l2 + 1) >> 1) as u8;
            plane[base + 3 * stride + 2] = plane[base + 2 * stride];
            plane[base + 2 * stride + 1] = ((l0 + 2 * l1 + l2 + 2) >> 2) as u8;
            plane[base + 3 * stride + 3] = plane[base + 2 * stride + 1];

            plane[base + 3 * stride] = ((l2 + l3 + 1) >> 1) as u8;
            plane[base + 3 * stride + 1] = ((l1 + 2 * l2 + l3 + 2) >> 2) as u8;
        }
        VERT_LEFT_PRED => {
            let t0 = plane[base - stride] as u32;
            let t1 = plane[base - stride + 1] as u32;
            let t2 = plane[base - stride + 2] as u32;
            let t3 = plane[base - stride + 3] as u32;
            let t4 = plane[base - stride + 4] as u32;
            let t5 = plane[base - stride + 5] as u32;
            let t6 = plane[base - stride + 6] as u32;

            plane[base] = ((t0 + t1 + 1) >> 1) as u8;
            plane[base + 1] = ((t1 + t2 + 1) >> 1) as u8;
            plane[base + 2 * stride] = plane[base + 1];
            plane[base + 2] = ((t2 + t3 + 1) >> 1) as u8;
            plane[base + 2 * stride + 1] = plane[base + 2];
            plane[base + 3] = ((t3 + t4 + 1) >> 1) as u8;
            plane[base + 2 * stride + 2] = plane[base + 3];
            plane[base + 2 * stride + 3] = ((t4 + t5 + 1) >> 1) as u8;

            plane[base + stride] = ((t0 + 2 * t1 + t2 + 2) >> 2) as u8;
            plane[base + stride + 1] = ((t1 + 2 * t2 + t3 + 2) >> 2) as u8;
            plane[base + 3 * stride] = plane[base + stride + 1];
            plane[base + stride + 2] = ((t2 + 2 * t3 + t4 + 2) >> 2) as u8;
            plane[base + 3 * stride + 1] = plane[base + stride + 2];
            plane[base + stride + 3] = ((t3 + 2 * t4 + t5 + 2) >> 2) as u8;
            plane[base + 3 * stride + 2] = plane[base + stride + 3];
            plane[base + 3 * stride + 3] = ((t4 + 2 * t5 + t6 + 2) >> 2) as u8;
        }
        HOR_UP_PRED => {
            let l0 = plane[base - 1] as u32;
            let l1 = plane[base + stride - 1] as u32;
            let l2 = plane[base + 2 * stride - 1] as u32;
            let l3 = plane[base + 3 * stride - 1] as u32;

            plane[base] = ((l0 + l1 + 1) >> 1) as u8;
            plane[base + 1] = ((l0 + 2 * l1 + l2 + 2) >> 2) as u8;
            plane[base + 2] = ((l1 + l2 + 1) >> 1) as u8;
            plane[base + stride] = plane[base + 2];
            plane[base + 3] = ((l1 + 2 * l2 + l3 + 2) >> 2) as u8;
            plane[base + stride + 1] = plane[base + 3];
            plane[base + stride + 2] = ((l2 + l3 + 1) >> 1) as u8;
            plane[base + 2 * stride] = plane[base + stride + 2];
            plane[base + stride + 3] = ((l2 + 3 * l3 + 2) >> 2) as u8;
            plane[base + 2 * stride + 1] = plane[base + stride + 3];

            let v3 = l3 as u8;
            plane[base + 2 * stride + 2] = v3;
            plane[base + 2 * stride + 3] = v3;
            plane[base + 3 * stride..base + 3 * stride + 4].fill(v3);
        }
        _ => {}
    }
}

#[inline]
fn fill_16x16(plane: &mut [u8], base: usize, stride: usize, val: u8) {
    for r in 0..16 {
        plane[base + r * stride..base + r * stride + 16].fill(val);
    }
}

/// Runs `16x16` intra luma prediction (including SVQ3's plane predictor).
pub(crate) fn pred16x16(plane: &mut [u8], base: usize, stride: usize, mode: i8) {
    match mode {
        DC_PRED8X8 => {
            let mut sum = 0u32;
            for r in 0..16 {
                sum += plane[base + r * stride - 1] as u32;
            }
            for c in 0..16 {
                sum += plane[base - stride + c] as u32;
            }
            fill_16x16(plane, base, stride, ((sum + 16) >> 5) as u8);
        }
        HOR_PRED8X8 => {
            for r in 0..16 {
                let l = plane[base + r * stride - 1];
                plane[base + r * stride..base + r * stride + 16].fill(l);
            }
        }
        VERT_PRED8X8 => {
            let mut top = [0u8; 16];
            top.copy_from_slice(&plane[base - stride..base - stride + 16]);
            for r in 0..16 {
                plane[base + r * stride..base + r * stride + 16].copy_from_slice(&top);
            }
        }
        PLANE_PRED8X8 => {
            let top_center = base + 7 - stride;
            let mut h = plane[top_center + 1] as i32 - plane[top_center - 1] as i32;
            let mut y1 = base + 8 * stride - 1;
            let mut y2 = y1 - 2 * stride;
            let mut v = plane[y1] as i32 - plane[y2] as i32;
            for k in 2..=8 {
                y1 += stride;
                y2 -= stride;
                h += k as i32 * (plane[top_center + k] as i32 - plane[top_center - k] as i32);
                v += k as i32 * (plane[y1] as i32 - plane[y2] as i32);
            }
            let h_svq3 = (5 * (v / 4)) / 16;
            let v_svq3 = (5 * (h / 4)) / 16;
            let mut a = 16 * (plane[y1] as i32 + plane[y2 + 16] as i32 + 1) - 7 * (v_svq3 + h_svq3);
            for r in 0..16 {
                let mut b = a;
                a += v_svq3;
                let row = base + r * stride;
                for c in 0..16 {
                    plane[row + c] = (b >> 5).clamp(0, 255) as u8;
                    b += h_svq3;
                }
            }
        }
        LEFT_DC_PRED8X8 => {
            let mut sum = 0u32;
            for r in 0..16 {
                sum += plane[base + r * stride - 1] as u32;
            }
            fill_16x16(plane, base, stride, ((sum + 8) >> 4) as u8);
        }
        TOP_DC_PRED8X8 => {
            let mut sum = 0u32;
            for c in 0..16 {
                sum += plane[base - stride + c] as u32;
            }
            fill_16x16(plane, base, stride, ((sum + 8) >> 4) as u8);
        }
        DC_128_PRED8X8 => fill_16x16(plane, base, stride, 128),
        _ => {}
    }
}

#[inline]
fn fill_4x4_pair(plane: &mut [u8], base: usize, stride: usize, left: u8, right: u8) {
    for r in 0..4 {
        let row = base + r * stride;
        plane[row..row + 4].fill(left);
        plane[row + 4..row + 8].fill(right);
    }
}

/// Runs `8x8` intra chroma DC prediction.
pub(crate) fn pred8x8(plane: &mut [u8], base: usize, stride: usize, mode: i8) {
    match mode {
        DC_PRED8X8 => {
            let mut dc0 = 0u32;
            let mut dc1 = 0u32;
            let mut dc2 = 0u32;
            for i in 0..4 {
                dc0 += plane[base + i * stride - 1] as u32 + plane[base - stride + i] as u32;
                dc1 += plane[base - stride + 4 + i] as u32;
                dc2 += plane[base + (i + 4) * stride - 1] as u32;
            }
            fill_4x4_pair(plane, base, stride, ((dc0 + 4) >> 3) as u8, ((dc1 + 2) >> 2) as u8);
            fill_4x4_pair(
                plane,
                base + 4 * stride,
                stride,
                ((dc2 + 2) >> 2) as u8,
                ((dc1 + dc2 + 4) >> 3) as u8,
            );
        }
        LEFT_DC_PRED8X8 => {
            let mut dc0 = 0u32;
            let mut dc2 = 0u32;
            for i in 0..4 {
                dc0 += plane[base + i * stride - 1] as u32;
                dc2 += plane[base + (i + 4) * stride - 1] as u32;
            }
            let top_v = ((dc0 + 2) >> 2) as u8;
            let bot_v = ((dc2 + 2) >> 2) as u8;
            fill_4x4_pair(plane, base, stride, top_v, top_v);
            fill_4x4_pair(plane, base + 4 * stride, stride, bot_v, bot_v);
        }
        TOP_DC_PRED8X8 => {
            let mut dc0 = 0u32;
            let mut dc1 = 0u32;
            for i in 0..4 {
                dc0 += plane[base - stride + i] as u32;
                dc1 += plane[base - stride + 4 + i] as u32;
            }
            let left_v = ((dc0 + 2) >> 2) as u8;
            let right_v = ((dc1 + 2) >> 2) as u8;
            fill_4x4_pair(plane, base, stride, left_v, right_v);
            fill_4x4_pair(plane, base + 4 * stride, stride, left_v, right_v);
        }
        DC_128_PRED8X8 => {
            fill_4x4_pair(plane, base, stride, 128, 128);
            fill_4x4_pair(plane, base + 4 * stride, stride, 128, 128);
        }
        MAD_COW_DC_L0T_PRED8X8 => {
            pred8x8(plane, base, stride, TOP_DC_PRED8X8);
            pred4x4(plane, base, stride, DC_PRED);
        }
        MAD_COW_DC_0LT_PRED8X8 => {
            pred8x8(plane, base, stride, DC_PRED8X8);
            pred4x4(plane, base, stride, TOP_DC_PRED);
        }
        MAD_COW_DC_L00_PRED8X8 => {
            pred8x8(plane, base, stride, LEFT_DC_PRED8X8);
            fill_4x4(plane, base + 4 * stride, stride, 128);
            fill_4x4(plane, base + 4 * stride + 4, stride, 128);
        }
        MAD_COW_DC_0L0_PRED8X8 => {
            pred8x8(plane, base, stride, LEFT_DC_PRED8X8);
            fill_4x4(plane, base, stride, 128);
            fill_4x4(plane, base + 4, stride, 128);
        }
        _ => {}
    }
}
