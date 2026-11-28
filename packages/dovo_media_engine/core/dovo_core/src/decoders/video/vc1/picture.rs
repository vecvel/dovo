use std::collections::VecDeque;

use super::context::{Vc1FrameCoding, Vc1PictureType};
use super::headers::Vc1PanScanWindow;

/// A single planar 8-bit image plane with edge borders so motion vectors can read past the active frame.
#[derive(Clone)]
pub struct Vc1Plane {
    pub width: usize,
    pub height: usize,
    pub border: usize,
    pub stride: usize,
    pub storage: Vec<u8>,
    pub origin: usize,
}

impl Vc1Plane {
    pub fn new(width: usize, height: usize, border: usize) -> Self {
        let stride = (width + 2 * border + 31) & !31;
        let total = stride * (height + 2 * border);
        Self {
            width,
            height,
            border,
            stride,
            storage: vec![128; total],
            origin: border * stride + border,
        }
    }

    #[inline]
    pub fn row_offset(&self, y: isize) -> usize {
        (self.origin as isize + y * (self.stride as isize)) as usize
    }

    #[inline]
    pub fn ptr(&self, x: isize, y: isize) -> *const u8 {
        let idx = (self.origin as isize + y * (self.stride as isize) + x) as usize;
        unsafe { self.storage.as_ptr().add(idx) }
    }

    #[inline]
    pub fn ptr_mut(&mut self, x: isize, y: isize) -> *mut u8 {
        let idx = (self.origin as isize + y * (self.stride as isize) + x) as usize;
        unsafe { self.storage.as_mut_ptr().add(idx) }
    }

    pub fn extend_edges(&mut self, interlaced: bool) {
        if self.width == 0 || self.height == 0 {
            return;
        }
        let b = self.border;
        let w = self.width;
        let h = self.height;
        let s = self.stride;
        for y in 0..h {
            let off = self.origin + y * s;
            let left = self.storage[off];
            let right = self.storage[off + w - 1];
            self.storage[off - b..off].fill(left);
            self.storage[off + w..off + w + b].fill(right);
        }
        if interlaced && h >= 2 {
            let top0 = self.origin - b;
            let top1 = self.origin + s - b;
            let bot0 = self.origin + (h - 2) * s - b;
            let bot1 = self.origin + (h - 1) * s - b;
            let span = w + 2 * b;
            for k in 1..=b {
                let dst_top = self.origin - k * s - b;
                let src_top = if (k & 1) == 0 { top0 } else { top1 };
                self.storage.copy_within(src_top..src_top + span, dst_top);

                let dst_bot = self.origin + (h - 1 + k) * s - b;
                let src_bot = if (k & 1) == 1 { bot0 } else { bot1 };
                self.storage.copy_within(src_bot..src_bot + span, dst_bot);
            }
        } else {
            let top = self.origin - b;
            let bot = self.origin + (h - 1) * s - b;
            let span = w + 2 * b;
            for k in 1..=b {
                let dst_top = self.origin - k * s - b;
                self.storage.copy_within(top..top + span, dst_top);
                let dst_bot = self.origin + (h - 1 + k) * s - b;
                self.storage.copy_within(bot..bot + span, dst_bot);
            }
        }
    }

    pub fn fill(&mut self, value: u8) {
        self.storage.fill(value);
    }

    pub fn copy_from(&mut self, src: &Vc1Plane) {
        debug_assert_eq!(self.width, src.width);
        debug_assert_eq!(self.height, src.height);
        for y in 0..self.height {
            let s0 = src.origin + y * src.stride;
            let d0 = self.origin + y * self.stride;
            self.storage[d0..d0 + self.width].copy_from_slice(&src.storage[s0..s0 + self.width]);
        }
    }

    pub fn resize_clear(&mut self, width: usize, height: usize, fill: u8) {
        *self = Self::new(width, height, self.border);
        self.storage.fill(fill);
    }
}

/// 4:2:0 YCbCr frame buffer with wide motion borders (48 luma, 24 chroma).
#[derive(Clone)]
pub struct Vc1Frame {
    pub y: Vc1Plane,
    pub cb: Vc1Plane,
    pub cr: Vc1Plane,
    pub width: usize,
    pub height: usize,
}

impl Vc1Frame {
    pub fn new(width: usize, height: usize) -> Self {
        let cw = (width + 1) >> 1;
        let ch = (height + 1) >> 1;
        Self {
            y: Vc1Plane::new(width, height, 48),
            cb: Vc1Plane::new(cw, ch, 24),
            cr: Vc1Plane::new(cw, ch, 24),
            width,
            height,
        }
    }

    pub fn plane(&self, index: usize) -> &Vc1Plane {
        match index {
            0 => &self.y,
            1 => &self.cb,
            _ => &self.cr,
        }
    }

    pub fn plane_mut(&mut self, index: usize) -> &mut Vc1Plane {
        match index {
            0 => &mut self.y,
            1 => &mut self.cb,
            _ => &mut self.cr,
        }
    }

    pub fn resize_clear(&mut self, width: usize, height: usize) {
        let cw = (width + 1) >> 1;
        let ch = (height + 1) >> 1;
        self.width = width;
        self.height = height;
        self.y.resize_clear(width, height, 128);
        self.cb.resize_clear(cw, ch, 128);
        self.cr.resize_clear(cw, ch, 128);
    }

    pub fn extend_edges(&mut self, interlaced: bool) {
        self.y.extend_edges(interlaced);
        self.cb.extend_edges(interlaced);
        self.cr.extend_edges(interlaced);
    }

    pub fn copy_from(&mut self, src: &Vc1Frame) {
        self.y.copy_from(&src.y);
        self.cb.copy_from(&src.cb);
        self.cr.copy_from(&src.cr);
    }

    /// Multiresolution 2x upsampling `(3 * s[i] + s[j] + 2) >> 2`.
    pub fn upsample_from(&mut self, src: &Vc1Frame, horizontal: bool, vertical: bool) {
        fn upsample_plane(dst: &mut Vc1Plane, src: &Vc1Plane, h_scale: bool, v_scale: bool) {
            let sw = src.width;
            let sh = src.height;
            let dw = dst.width;
            let dh = dst.height;
            if sw == 0 || sh == 0 || dw == 0 || dh == 0 {
                return;
            }
            if !h_scale && !v_scale {
                let cw = dw.min(sw);
                let ch = dh.min(sh);
                for y in 0..ch {
                    let s0 = src.origin + y * src.stride;
                    let d0 = dst.origin + y * dst.stride;
                    dst.storage[d0..d0 + cw].copy_from_slice(&src.storage[s0..s0 + cw]);
                }
                return;
            }
            let h_stride = dw;
            let mut tmp = vec![0u8; sh * h_stride];
            for y in 0..sh {
                let sr = src.origin + y * src.stride;
                let dr = y * h_stride;
                if !h_scale {
                    let cw = dw.min(sw);
                    tmp[dr..dr + cw].copy_from_slice(&src.storage[sr..sr + cw]);
                } else {
                    tmp[dr] = src.storage[sr];
                    for x in 0..sw {
                        let a = src.storage[sr + x] as u32;
                        let b = src.storage[sr + (x + 1).min(sw - 1)] as u32;
                        let c = src.storage[sr + x.saturating_sub(1)] as u32;
                        let out_l = 2 * x;
                        let out_r = 2 * x + 1;
                        if out_l < dw {
                            tmp[dr + out_l] = ((3 * a + c + 2) >> 2) as u8;
                        }
                        if out_r < dw {
                            tmp[dr + out_r] = ((3 * a + b + 2) >> 2) as u8;
                        }
                    }
                    tmp[dr] = src.storage[sr];
                }
            }
            for y in 0..dh {
                let d0 = dst.origin + y * dst.stride;
                if !v_scale {
                    let sy = y.min(sh - 1);
                    let s0 = sy * h_stride;
                    dst.storage[d0..d0 + dw].copy_from_slice(&tmp[s0..s0 + dw]);
                } else if y == 0 {
                    dst.storage[d0..d0 + dw].copy_from_slice(&tmp[..dw]);
                } else {
                    let sy_main = (y >> 1).min(sh - 1);
                    let sy_nbr = if (y & 1) == 0 {
                        sy_main.saturating_sub(1)
                    } else {
                        (sy_main + 1).min(sh - 1)
                    };
                    let r0 = sy_main * h_stride;
                    let r1 = sy_nbr * h_stride;
                    for x in 0..dw {
                        let a = tmp[r0 + x] as u32;
                        let b = tmp[r1 + x] as u32;
                        dst.storage[d0 + x] = ((3 * a + b + 2) >> 2) as u8;
                    }
                }
            }
        }

        upsample_plane(&mut self.y, &src.y, horizontal, vertical);
        upsample_plane(&mut self.cb, &src.cb, horizontal, vertical);
        upsample_plane(&mut self.cr, &src.cr, horizontal, vertical);
    }
}

#[derive(Clone)]
pub struct Vc1Picture {
    pub frame: Vc1Frame,
    pub mb_width: usize,
    pub mb_height: usize,
    pub pic_type: Vc1PictureType,
    pub fcm: Vc1FrameCoding,
    pub tff: bool,
    pub range_reduced: bool,
    pub range_map_y: Option<i32>,
    pub range_map_uv: Option<i32>,
    pub pts_ns: i64,
    /// [field * mb_count + mb] * 2 blocks (block 0 and block 2).
    pub direct_mv: Vec<[i16; 2]>,
    pub direct_flags: Vec<u8>,
    /// Four 256-entry lookup tables: index = parity * 2 + plane (0 luma, 1 chroma).
    pub intensity_maps: [[u8; 256]; 4],
    pub intensity_in_use: [bool; 2],
    pub repeat_frames: i32,
    pub repeat_field: bool,
    pub pan_scan: Vec<Vc1PanScanWindow>,
    pub coded_width: usize,
    pub coded_height: usize,
    pub multires: i32,
}

impl Vc1Picture {
    pub fn new(width: usize, height: usize, mb_width: usize, mb_height: usize) -> Self {
        let n = mb_width * mb_height;
        let mut pic = Self {
            frame: Vc1Frame::new(width, height),
            mb_width,
            mb_height,
            pic_type: Vc1PictureType::I,
            fcm: Vc1FrameCoding::Progressive,
            tff: true,
            range_reduced: false,
            range_map_y: None,
            range_map_uv: None,
            pts_ns: 0,
            direct_mv: vec![[0, 0]; 4 * n],
            direct_flags: vec![1; 2 * n],
            intensity_maps: [[0; 256]; 4],
            intensity_in_use: [false, false],
            repeat_frames: 0,
            repeat_field: false,
            pan_scan: Vec::new(),
            coded_width: width,
            coded_height: height,
            multires: 0,
        };
        pic.reset_intensity();
        pic
    }

    pub fn resize_mb(&mut self, width: usize, height: usize, mb_width: usize, mb_height: usize) {
        self.mb_width = mb_width;
        self.mb_height = mb_height;
        if self.frame.width != width || self.frame.height != height {
            self.frame.resize_clear(width, height);
        }
        let n = mb_width * mb_height;
        self.direct_mv.resize(4 * n, [0, 0]);
        self.direct_flags.resize(2 * n, 1);
    }

    pub fn reset_intensity(&mut self) {
        for table in &mut self.intensity_maps {
            for (i, v) in table.iter_mut().enumerate() {
                *v = i as u8;
            }
        }
        self.intensity_in_use = [false, false];
    }

    pub fn apply_intensity(&mut self, lumscale: i32, lumshift: i32, parity: usize) {
        let (scale, shift) = if lumscale == 0 {
            let mut s = (255 - lumshift * 2) * 64;
            if lumshift > 31 {
                s += 128 << 6;
            }
            (-64, s)
        } else {
            (
                lumscale + 32,
                if lumshift > 31 {
                    (lumshift - 64) * 64
                } else {
                    lumshift << 6
                },
            )
        };
        let luma_idx = parity * 2;
        let chroma_idx = parity * 2 + 1;
        for i in 0..256 {
            let l = ((scale * (self.intensity_maps[luma_idx][i] as i32) + shift + 32) >> 6)
                .clamp(0, 255) as u8;
            let c = ((scale * ((self.intensity_maps[chroma_idx][i] as i32) - 128) + 128 * 64 + 32)
                >> 6)
                .clamp(0, 255) as u8;
            self.intensity_maps[luma_idx][i] = l;
            self.intensity_maps[chroma_idx][i] = c;
        }
        self.intensity_in_use[parity] = true;
    }

    #[inline]
    pub fn intensity_map(&self, parity: usize, plane: usize) -> Option<&[u8; 256]> {
        if !self.intensity_in_use[parity] {
            return None;
        }
        let idx = parity * 2 + if plane == 0 { 0 } else { 1 };
        Some(&self.intensity_maps[idx])
    }

    pub fn copy_as_skipped(&mut self, anchor: &Vc1Picture) {
        self.frame.copy_from(&anchor.frame);
        self.pic_type = Vc1PictureType::P;
        self.fcm = anchor.fcm;
        self.tff = anchor.tff;
        self.range_reduced = anchor.range_reduced;
        self.range_map_y = anchor.range_map_y;
        self.range_map_uv = anchor.range_map_uv;
        self.coded_width = anchor.coded_width;
        self.coded_height = anchor.coded_height;
        self.multires = anchor.multires;
        self.pan_scan = anchor.pan_scan.clone();
        self.repeat_frames = 0;
        self.repeat_field = false;
        self.clear_direct();
        self.reset_intensity();
        if !(anchor.intensity_in_use[0] || anchor.intensity_in_use[1]) {
            return;
        }
        for p in 0..3 {
            let plane = self.frame.plane_mut(p);
            for y in 0..plane.height {
                let Some(map) = anchor.intensity_map(y & 1, p) else {
                    continue;
                };
                let row = plane.origin + y * plane.stride;
                for x in 0..plane.width {
                    plane.storage[row + x] = map[plane.storage[row + x] as usize];
                }
            }
        }
    }

    #[inline]
    pub fn interlaced(&self) -> bool {
        self.fcm != Vc1FrameCoding::Progressive
    }

    #[inline]
    pub fn direct_index(&self, field: usize, mb: usize) -> usize {
        field * self.mb_width * self.mb_height + mb
    }

    pub fn clear_direct(&mut self) {
        self.direct_mv.fill([0, 0]);
        self.direct_flags.fill(1);
    }
}

/// Reorder timestamps queue matching `VideoTimestampQueue`.
#[derive(Default)]
pub struct Vc1TimestampQueue {
    pts: VecDeque<i64>,
}

impl Vc1TimestampQueue {
    pub fn push(&mut self, pts_ns: i64) {
        self.pts.push_back(pts_ns);
    }

    pub fn pop_min(&mut self) -> i64 {
        if self.pts.is_empty() {
            return 0;
        }
        let mut best_idx = 0;
        for i in 1..self.pts.len() {
            if self.pts[i] < self.pts[best_idx] {
                best_idx = i;
            }
        }
        self.pts.remove(best_idx).unwrap_or(0)
    }

    pub fn drop_exact(&mut self, pts_ns: i64) {
        if let Some(pos) = self.pts.iter().position(|&p| p == pts_ns) {
            self.pts.remove(pos);
        }
    }

    pub fn clear(&mut self) {
        self.pts.clear();
    }
}
