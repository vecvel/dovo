//! Frame stores and half-sample motion-compensated prediction for MPEG-1 / MPEG-2
//! (ISO/IEC 13818-2 clause 7.6).

use crate::decoders::video::{ChromaSiting, VideoColour};
use crate::kernels::dovo_mpeg2_mc_u8;

/// A decoded picture: planar 8-bit Y'CbCr sized in whole macroblocks (frame lines; a field is
/// every other line).
pub(crate) struct Mpeg2Frame {
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) chroma_width: usize,
    pub(crate) chroma_height: usize,
    pub(crate) y: Vec<u8>,
    pub(crate) cb: Vec<u8>,
    pub(crate) cr: Vec<u8>,

    pub(crate) pts_ns: i64,
    pub(crate) duration_ns: i64,
    pub(crate) shown: bool,
    pub(crate) progressive: bool,
    pub(crate) top_first: bool,
    pub(crate) repeat_first_field: bool,
    pub(crate) colour: VideoColour,
    pub(crate) chroma_siting: ChromaSiting,
    pub(crate) sar: Option<(u32, u32)>,
}

impl Mpeg2Frame {
    pub(crate) fn new(width: usize, height: usize, chroma: i32) -> Self {
        let chroma_width = if chroma == 3 { width } else { width >> 1 };
        let chroma_height = if chroma == 1 { height >> 1 } else { height };
        Self {
            width,
            height,
            chroma_width,
            chroma_height,
            y: vec![16; width * height],
            cb: vec![128; chroma_width * chroma_height],
            cr: vec![128; chroma_width * chroma_height],
            pts_ns: 0,
            duration_ns: 0,
            shown: true,
            progressive: true,
            top_first: true,
            repeat_first_field: false,
            colour: VideoColour::default(),
            chroma_siting: ChromaSiting::Left,
            sar: None,
        }
    }

    #[inline]
    pub(crate) fn ptrs(&mut self) -> FramePtrs {
        FramePtrs {
            y: self.y.as_mut_ptr(),
            cb: self.cb.as_mut_ptr(),
            cr: self.cr.as_mut_ptr(),
            width: self.width,
            height: self.height,
            chroma_width: self.chroma_width,
            chroma_height: self.chroma_height,
        }
    }
}

/// Raw plane pointers into an `Mpeg2Frame` for picture decoding without borrow aliasing across
/// frame / field references.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct FramePtrs {
    pub(crate) y: *mut u8,
    pub(crate) cb: *mut u8,
    pub(crate) cr: *mut u8,
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) chroma_width: usize,
    pub(crate) chroma_height: usize,
}

/// Predicts a `w` x `h` luma block at `(x, y)` of `cur` (field coordinates when `dst_field >= 0`)
/// from `ref_frame` (`ref_field >= 0`, or the frame) displaced by the half-sample vector
/// `(mvx, mvy)`, and the matching chroma blocks.
#[allow(clippy::too_many_arguments)]
#[inline]
pub(crate) unsafe fn predict(
    ref_frame: FramePtrs,
    ref_field: i32,
    cur: FramePtrs,
    dst_field: i32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    mvx: i32,
    mvy: i32,
    chroma: i32,
    average: bool,
) {
    unsafe {
        plane(
            ref_frame.y,
            ref_frame.width,
            ref_frame.height,
            cur.y,
            cur.width,
            ref_field,
            dst_field,
            x,
            y,
            w,
            h,
            mvx,
            mvy,
            average,
        );
        let (cx, cy, cw, ch, cmx, cmy) = match chroma {
            1 => (x >> 1, y >> 1, w >> 1, h >> 1, mvx / 2, mvy / 2),
            2 => (x >> 1, y, w >> 1, h, mvx / 2, mvy),
            _ => (x, y, w, h, mvx, mvy),
        };
        plane(
            ref_frame.cb,
            ref_frame.chroma_width,
            ref_frame.chroma_height,
            cur.cb,
            cur.chroma_width,
            ref_field,
            dst_field,
            cx,
            cy,
            cw,
            ch,
            cmx,
            cmy,
            average,
        );
        plane(
            ref_frame.cr,
            ref_frame.chroma_width,
            ref_frame.chroma_height,
            cur.cr,
            cur.chroma_width,
            ref_field,
            dst_field,
            cx,
            cy,
            cw,
            ch,
            cmx,
            cmy,
            average,
        );
    }
}

#[allow(clippy::too_many_arguments)]
#[inline]
unsafe fn plane(
    src: *const u8,
    src_width: usize,
    src_height: usize,
    dst: *mut u8,
    dst_width: usize,
    ref_field: i32,
    dst_field: i32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    mvx: i32,
    mvy: i32,
    average: bool,
) {
    let s_stride = if ref_field < 0 {
        src_width
    } else {
        src_width * 2
    };
    let s_base = unsafe { src.add(if ref_field > 0 { src_width } else { 0 }) };
    let s_height = if ref_field < 0 {
        src_height
    } else {
        src_height >> 1
    };
    let d_stride = if dst_field < 0 {
        dst_width
    } else {
        dst_width * 2
    };
    let d_offset = (if dst_field > 0 { dst_width } else { 0 }) as isize
        + (y as isize) * (d_stride as isize)
        + (x as isize);
    let d = unsafe { dst.offset(d_offset) };
    unsafe {
        block(
            s_base,
            s_stride,
            src_width as i32,
            s_height as i32,
            x,
            y,
            mvx,
            mvy,
            d,
            d_stride,
            w,
            h,
            average,
        );
    }
}

#[allow(clippy::too_many_arguments)]
#[inline]
unsafe fn block(
    src: *const u8,
    stride: usize,
    width: i32,
    height: i32,
    x: i32,
    y: i32,
    mvx: i32,
    mvy: i32,
    dst: *mut u8,
    dst_stride: usize,
    w: i32,
    h: i32,
    average: bool,
) {
    if w <= 0 || h <= 0 {
        return;
    }
    let ix = x + (mvx >> 1);
    let iy = y + (mvy >> 1);
    let hx = mvx & 1;
    let hy = mvy & 1;
    if ix >= 0 && iy >= 0 && ix + w + hx <= width && iy + h + hy <= height {
        unsafe {
            dovo_mpeg2_mc_u8(
                src.add(iy as usize * stride + ix as usize),
                stride as isize,
                dst,
                dst_stride as isize,
                w,
                h,
                hx,
                hy,
                if average { 1 } else { 0 },
            );
        }
    } else {
        unsafe {
            clamped_block(
                src, stride, width, height, ix, iy, hx, hy, dst, dst_stride, w, h, average,
            );
        }
    }
}

/// Slow path for vectors reaching outside the reference: every sample clamped into it.
#[allow(clippy::too_many_arguments)]
unsafe fn clamped_block(
    src: *const u8,
    stride: usize,
    width: i32,
    height: i32,
    ix: i32,
    iy: i32,
    hx: i32,
    hy: i32,
    dst: *mut u8,
    dst_stride: usize,
    w: i32,
    h: i32,
    average: bool,
) {
    if width <= 0 || height <= 0 {
        return;
    }
    let sample = |sx: i32, sy: i32| -> u8 {
        let cx = sx.clamp(0, width - 1) as usize;
        let cy = sy.clamp(0, height - 1) as usize;
        unsafe { *src.add(cy * stride + cx) }
    };
    for row in 0..h {
        let d = unsafe { dst.add(row as usize * dst_stride) };
        let sy = iy + row;
        for i in 0..w {
            let sx = ix + i;
            let a = sample(sx, sy);
            let p = match (hx, hy) {
                (0, 0) => a,
                (1, 0) => avg2(a, sample(sx + 1, sy)),
                (0, 1) => avg2(a, sample(sx, sy + 1)),
                _ => avg4(
                    a,
                    sample(sx + 1, sy),
                    sample(sx, sy + 1),
                    sample(sx + 1, sy + 1),
                ),
            };
            unsafe {
                let slot = d.add(i as usize);
                *slot = if average { avg2(*slot, p) } else { p };
            }
        }
    }
}

#[inline]
fn avg2(a: u8, b: u8) -> u8 {
    ((a as u16 + b as u16 + 1) >> 1) as u8
}

#[inline]
fn avg4(a: u8, b: u8, c: u8, d: u8) -> u8 {
    ((a as u16 + b as u16 + c as u16 + d as u16 + 2) >> 2) as u8
}
