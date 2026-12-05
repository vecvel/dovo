//! VP8 loop filters (RFC 6386 section 15): normal (macroblock 27/18/9 taps, subblock common)
//! across Y/U/V, and simple filter on luma only.

use crate::decoders::video::vpx::picture::{VpxPicture, VpxPlane};
use super::tables::mode;
use super::Vp8MacroblockInfo;

#[derive(Clone, Copy, Default)]
pub struct Vp8EdgeParams {
    pub level: i32,
    pub interior: i32,
    pub hev_threshold: i32,
}

#[allow(clippy::too_many_arguments)]
pub fn prepare_loop_filter(
    filter_levels: &mut [i32; 80],
    filter_params: &mut [Vp8EdgeParams; 64],
    seg_filter_base: &[i32; 4],
    filter_delta_enabled: bool,
    filter_ref_deltas: &[i32; 4],
    filter_mode_deltas: &[i32; 4],
    filter_sharpness: i32,
    key_frame: bool,
) {
    for s in 0..4 {
        let base = seg_filter_base[s];
        for r in 0..4 {
            for mode_class in 0..5 {
                let mut level = base;
                if filter_delta_enabled {
                    level += filter_ref_deltas[r];
                    if r == 0 {
                        if mode_class == 0 {
                            level += filter_mode_deltas[0];
                        }
                    } else if mode_class == 2 {
                        level += filter_mode_deltas[1];
                    } else if mode_class == 4 {
                        level += filter_mode_deltas[3];
                    } else {
                        level += filter_mode_deltas[2];
                    }
                }
                filter_levels[(s * 4 + r) * 5 + mode_class] = level.clamp(0, 63);
            }
        }
    }
    let sharpness = filter_sharpness;
    for level in 0..64i32 {
        let mut interior = level;
        if sharpness > 0 {
            interior >>= if sharpness > 4 { 2 } else { 1 };
            interior = interior.min(9 - sharpness);
        }
        interior = interior.max(1);
        let mut hev = if level >= 15 { 1 } else { 0 };
        if level >= 40 {
            hev += 1;
        }
        if level >= 20 && !key_frame {
            hev += 1;
        }
        filter_params[level as usize] = Vp8EdgeParams {
            level,
            interior,
            hev_threshold: hev,
        };
    }
}

pub struct Vp8FilterView<'a> {
    pub picture: &'a VpxPicture<u8>,
    pub info: *const Vp8MacroblockInfo,
    pub coded: *const u8,
    pub mb_stride: usize,
    pub levels: &'a [i32; 80],
    pub params: &'a [Vp8EdgeParams; 64],
    pub simple: bool,
}

unsafe impl<'a> Send for Vp8FilterView<'a> {}
unsafe impl<'a> Sync for Vp8FilterView<'a> {}

impl<'a> Vp8FilterView<'a> {
    pub fn macroblock(&self, row: usize, col: usize) {
        let index = (row + 1) * self.mb_stride + col + 1;
        let (mb, is_coded) = unsafe { (*self.info.add(index), *self.coded.add(index) != 0) };
        let mode_class = match mb.y_mode {
            mode::B_PRED => 0,
            mode::ZERO_MV => 2,
            mode::SPLIT_MV => 4,
            mode::NEAREST_MV | mode::NEAR_MV | mode::NEW_MV => 3,
            _ => 1,
        };
        let level = self.levels[(mb.segment_id as usize * 4 + mb.ref_frame as usize) * 5 + mode_class];
        if level <= 0 {
            return;
        }
        let p = self.params[level as usize];
        let inner = is_coded || mb.y_mode == mode::B_PRED || mb.y_mode == mode::SPLIT_MV;
        if self.simple {
            simple_macroblock(self.picture.y(), row, col, p, inner);
        } else {
            normal_macroblock(self.picture, row, col, p, inner);
        }
    }
}

#[derive(Default)]
struct EdgeLanes {
    p3: [i16; 16],
    p2: [i16; 16],
    p1: [i16; 16],
    p0: [i16; 16],
    q0: [i16; 16],
    q1: [i16; 16],
    q2: [i16; 16],
    q3: [i16; 16],
}

impl EdgeLanes {
    #[inline(always)]
    unsafe fn from_rows(q: *mut u8, second: Option<*mut u8>, stride: isize) -> Self {
        let mut e = Self::default();
        unsafe {
            let load = |k: isize, dst: &mut [i16; 16]| {
                if let Some(s2) = second {
                    let a = q.offset(k * stride);
                    let b = s2.offset(k * stride);
                    for i in 0..8 {
                        dst[i] = *a.add(i) as i16;
                        dst[8 + i] = *b.add(i) as i16;
                    }
                } else {
                    let a = q.offset(k * stride);
                    for (i, d) in dst.iter_mut().enumerate() {
                        *d = *a.add(i) as i16;
                    }
                }
            };
            load(-4, &mut e.p3);
            load(-3, &mut e.p2);
            load(-2, &mut e.p1);
            load(-1, &mut e.p0);
            load(0, &mut e.q0);
            load(1, &mut e.q1);
            load(2, &mut e.q2);
            load(3, &mut e.q3);
        }
        e
    }

    /// The 16 row starts of a vertical edge: 16 rows of one plane, or 8 of each of two.
    #[inline(always)]
    fn lane_rows(q: *mut u8, second: Option<*mut u8>, stride: isize) -> [*mut u8; 16] {
        std::array::from_fn(|lane| match second {
            Some(s2) if lane >= 8 => s2.wrapping_offset((lane - 8) as isize * stride),
            _ => q.wrapping_offset(lane as isize * stride),
        })
    }

    #[inline(always)]
    unsafe fn from_columns(q: *mut u8, second: Option<*mut u8>, stride: isize) -> Self {
        let mut e = Self::default();
        unsafe {
            for (lane, row) in Self::lane_rows(q, second, stride).into_iter().enumerate() {
                let px = std::ptr::read_unaligned(row.offset(-4) as *const [u8; 8]);
                e.p3[lane] = px[0] as i16;
                e.p2[lane] = px[1] as i16;
                e.p1[lane] = px[2] as i16;
                e.p0[lane] = px[3] as i16;
                e.q0[lane] = px[4] as i16;
                e.q1[lane] = px[5] as i16;
                e.q2[lane] = px[6] as i16;
                e.q3[lane] = px[7] as i16;
            }
        }
        e
    }

    #[inline(always)]
    unsafe fn store_rows(&self, q: *mut u8, second: Option<*mut u8>, stride: isize, reach: usize) {
        unsafe {
            let store = |k: isize, src: &[i16; 16]| {
                if let Some(s2) = second {
                    let a = q.offset(k * stride);
                    let b = s2.offset(k * stride);
                    for i in 0..8 {
                        *a.add(i) = src[i] as u8;
                        *b.add(i) = src[8 + i] as u8;
                    }
                } else {
                    let a = q.offset(k * stride);
                    for (i, &s) in src.iter().enumerate() {
                        *a.add(i) = s as u8;
                    }
                }
            };
            if reach == 3 {
                store(-3, &self.p2);
                store(2, &self.q2);
            }
            store(-2, &self.p1);
            store(-1, &self.p0);
            store(0, &self.q0);
            store(1, &self.q1);
        }
    }

    #[inline(always)]
    unsafe fn store_columns(&self, q: *mut u8, second: Option<*mut u8>, stride: isize, reach: usize) {
        unsafe {
            for (lane, row) in Self::lane_rows(q, second, stride).into_iter().enumerate() {
                if reach == 3 {
                    *row.offset(-3) = self.p2[lane] as u8;
                    *row.offset(2) = self.q2[lane] as u8;
                }
                *row.offset(-2) = self.p1[lane] as u8;
                *row.offset(-1) = self.p0[lane] as u8;
                *row = self.q0[lane] as u8;
                *row.offset(1) = self.q1[lane] as u8;
            }
        }
    }
}

#[inline(always)]
fn s8(v: i16) -> i16 {
    v.clamp(-128, 127)
}

#[inline(always)]
fn u8c(v: i16) -> i16 {
    v.clamp(0, 255)
}

// The edge filters work on all 16 lanes and keep a lane's old values where its masks say so,
// without branches, so the lanes go through the vector unit together.

#[inline(always)]
fn normal_mask_lane(e: &EdgeLanes, i: usize, limit: i16, interior: i16) -> bool {
    let d0 = (e.p0[i] - e.q0[i]).abs();
    let d1 = (e.p1[i] - e.q1[i]).abs();
    ((d0 * 2 + (d1 >> 1)) <= limit)
        & ((e.p3[i] - e.p2[i]).abs() <= interior)
        & ((e.p2[i] - e.p1[i]).abs() <= interior)
        & ((e.p1[i] - e.p0[i]).abs() <= interior)
        & ((e.q3[i] - e.q2[i]).abs() <= interior)
        & ((e.q2[i] - e.q1[i]).abs() <= interior)
        & ((e.q1[i] - e.q0[i]).abs() <= interior)
}

#[inline(always)]
fn hev_lane(e: &EdgeLanes, i: usize, threshold: i16) -> bool {
    ((e.p1[i] - e.p0[i]).abs() > threshold) | ((e.q1[i] - e.q0[i]).abs() > threshold)
}

#[inline(always)]
fn pick(keep: bool, old: i16, new: i16) -> i16 {
    if keep { old } else { new }
}

#[inline(always)]
fn macroblock_edge(e: &mut EdgeLanes, limit: i32, p: Vp8EdgeParams) {
    let limit = limit as i16;
    let interior = p.interior as i16;
    let thresh = p.hev_threshold as i16;
    for i in 0..16 {
        let skip = !normal_mask_lane(e, i, limit, interior);
        let hev = hev_lane(e, i, thresh);
        let w = s8(s8(e.p1[i] - e.q1[i]) + 3 * (e.q0[i] - e.p0[i]));
        // High edge variance: only p0 and q0 move, by the common adjustment.
        let f1 = (w + 4).min(127) >> 3;
        let f2 = (w + 3).min(127) >> 3;
        // Otherwise three pixels a side move by 27, 18 and 9 / 128 of the step.
        let a27 = (27 * w + 63) >> 7;
        let a18 = (18 * w + 63) >> 7;
        let a9 = (9 * w + 63) >> 7;
        let (p0, q0) = (e.p0[i], e.q0[i]);
        e.p0[i] = pick(skip, p0, u8c(p0 + if hev { f2 } else { a27 }));
        e.q0[i] = pick(skip, q0, u8c(q0 - if hev { f1 } else { a27 }));
        let wide = skip | hev;
        e.p1[i] = pick(wide, e.p1[i], u8c(e.p1[i] + a18));
        e.q1[i] = pick(wide, e.q1[i], u8c(e.q1[i] - a18));
        e.p2[i] = pick(wide, e.p2[i], u8c(e.p2[i] + a9));
        e.q2[i] = pick(wide, e.q2[i], u8c(e.q2[i] - a9));
    }
}

#[inline(always)]
fn subblock_edge(e: &mut EdgeLanes, limit: i32, p: Vp8EdgeParams) {
    let limit = limit as i16;
    let interior = p.interior as i16;
    let thresh = p.hev_threshold as i16;
    for i in 0..16 {
        let skip = !normal_mask_lane(e, i, limit, interior);
        let hev = hev_lane(e, i, thresh);
        let outer = if hev { s8(e.p1[i] - e.q1[i]) } else { 0 };
        let a = s8(3 * (e.q0[i] - e.p0[i]) + outer);
        let f1 = (a + 4).min(127) >> 3;
        let f2 = (a + 3).min(127) >> 3;
        e.p0[i] = pick(skip, e.p0[i], u8c(e.p0[i] + f2));
        e.q0[i] = pick(skip, e.q0[i], u8c(e.q0[i] - f1));
        let b = (f1 + 1) >> 1;
        let wide = skip | hev;
        e.p1[i] = pick(wide, e.p1[i], u8c(e.p1[i] + b));
        e.q1[i] = pick(wide, e.q1[i], u8c(e.q1[i] - b));
    }
}

#[inline(always)]
fn simple_edge(e: &mut EdgeLanes, limit: i32) {
    let limit = limit as i16;
    for i in 0..16 {
        let d0 = (e.p0[i] - e.q0[i]).abs();
        let d1 = (e.p1[i] - e.q1[i]).abs();
        let skip = (d0 * 2 + (d1 >> 1)) > limit;
        let a = s8(s8(e.p1[i] - e.q1[i]) + 3 * (e.q0[i] - e.p0[i]));
        let f1 = (a + 4).min(127) >> 3;
        let f2 = (a + 3).min(127) >> 3;
        e.p0[i] = pick(skip, e.p0[i], u8c(e.p0[i] + f2));
        e.q0[i] = pick(skip, e.q0[i], u8c(e.q0[i] - f1));
    }
}

#[inline(always)]
unsafe fn vertical(
    q: *mut u8,
    q2: Option<*mut u8>,
    stride: isize,
    limit: i32,
    p: Vp8EdgeParams,
    macroblock: bool,
) {
    unsafe {
        let mut e = EdgeLanes::from_columns(q, q2, stride);
        if macroblock {
            macroblock_edge(&mut e, limit, p);
        } else {
            subblock_edge(&mut e, limit, p);
        }
        e.store_columns(q, q2, stride, if macroblock { 3 } else { 2 });
    }
}

#[inline(always)]
unsafe fn horizontal(
    q: *mut u8,
    q2: Option<*mut u8>,
    stride: isize,
    limit: i32,
    p: Vp8EdgeParams,
    macroblock: bool,
) {
    unsafe {
        let mut e = EdgeLanes::from_rows(q, q2, stride);
        if macroblock {
            macroblock_edge(&mut e, limit, p);
        } else {
            subblock_edge(&mut e, limit, p);
        }
        e.store_rows(q, q2, stride, if macroblock { 3 } else { 2 });
    }
}

fn normal_macroblock(picture: &VpxPicture<u8>, row: usize, col: usize, p: Vp8EdgeParams, inner: bool) {
    let mb_limit = (p.level + 2) * 2 + p.interior;
    let sub_limit = p.level * 2 + p.interior;
    let ys = picture.y().stride;
    let cs = picture.u().stride;
    let y = picture.y().ptr((col * 16) as isize, (row * 16) as isize);
    let u = picture.u().ptr((col * 8) as isize, (row * 8) as isize);
    let v = picture.v().ptr((col * 8) as isize, (row * 8) as isize);
    unsafe {
        if col > 0 {
            vertical(y, None, ys, mb_limit, p, true);
            vertical(u, Some(v), cs, mb_limit, p, true);
        }
        if inner {
            vertical(y.add(4), None, ys, sub_limit, p, false);
            vertical(y.add(8), None, ys, sub_limit, p, false);
            vertical(y.add(12), None, ys, sub_limit, p, false);
            vertical(u.add(4), Some(v.add(4)), cs, sub_limit, p, false);
        }
        if row > 0 {
            horizontal(y, None, ys, mb_limit, p, true);
            horizontal(u, Some(v), cs, mb_limit, p, true);
        }
        if inner {
            horizontal(y.offset(4 * ys), None, ys, sub_limit, p, false);
            horizontal(y.offset(8 * ys), None, ys, sub_limit, p, false);
            horizontal(y.offset(12 * ys), None, ys, sub_limit, p, false);
            horizontal(u.offset(4 * cs), Some(v.offset(4 * cs)), cs, sub_limit, p, false);
        }
    }
}

fn simple_macroblock(plane: VpxPlane<u8>, row: usize, col: usize, p: Vp8EdgeParams, inner: bool) {
    let mb_limit = (p.level + 2) * 2 + p.interior;
    let sub_limit = p.level * 2 + p.interior;
    let s = plane.stride;
    let origin = plane.ptr((col * 16) as isize, (row * 16) as isize);
    unsafe {
        let columns = |q: *mut u8, limit: i32| {
            let mut e = EdgeLanes::from_columns(q, None, s);
            simple_edge(&mut e, limit);
            e.store_columns(q, None, s, 2);
        };
        let rows = |q: *mut u8, limit: i32| {
            let mut e = EdgeLanes::from_rows(q, None, s);
            simple_edge(&mut e, limit);
            e.store_rows(q, None, s, 2);
        };
        if col > 0 {
            columns(origin, mb_limit);
        }
        if inner {
            columns(origin.add(4), sub_limit);
            columns(origin.add(8), sub_limit);
            columns(origin.add(12), sub_limit);
        }
        if row > 0 {
            rows(origin, mb_limit);
        }
        if inner {
            rows(origin.offset(4 * s), sub_limit);
            rows(origin.offset(8 * s), sub_limit);
            rows(origin.offset(12 * s), sub_limit);
        }
    }
}
