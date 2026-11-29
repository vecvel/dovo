//! DC prediction, dequantization, 16-bit integer IDCT, motion-compensated prediction, loop
//! filter, and bottom-up-to-top-down output conversion for Theora I / VP3.1.

use crate::decoders::video::{ChromaSiting, PicturePlanes, VideoColour, VideoPicture};

use super::decoder::TheoraFrameDecoder;
use super::headers::TheoraSetup;
use super::tables::{MODE_INTRA, MODE_REFERENCE, ZIGZAG};

impl TheoraFrameDecoder {
    pub(crate) fn reconstruct(&mut self) {
        self.undo_dc_prediction();
        let current = (0..3)
            .find(|&i| Some(i) != self.previous && Some(i) != self.golden)
            .unwrap_or(0);

        for pli in 0..3 {
            self.reconstruct_plane(pli, current);
        }

        let limit = self.setup.loop_limits[self.qis[0] as usize];
        if limit > 0 {
            self.prepare_filter(limit);
        }
        for pli in 0..3 {
            if limit > 0 {
                self.loop_filter(pli, current);
            }
            self.frames[current].extend_borders(pli);
        }

        self.previous = Some(current);
        if self.intra_frame {
            self.golden = Some(current);
        }
    }

    fn undo_dc_prediction(&mut self) {
        let flags = &self.coded;
        let coeffs = &mut self.coefficients;
        let owner = &self.layout.block_macroblock;
        let md = &self.modes;

        for plane in &self.layout.planes {
            let mut last = [0i32; 3];
            let w = plane.blocks_wide;
            for by in 0..plane.blocks_high {
                for bx in 0..w {
                    let b = plane.first_block + by * w + bx;
                    if flags[b] != 1 {
                        continue;
                    }
                    let ref_idx = MODE_REFERENCE[md[owner[b]] as usize];
                    let available = |n: usize| -> bool {
                        flags[n] == 1 && MODE_REFERENCE[md[owner[n]] as usize] == ref_idx
                    };
                    let mut mask = 0u32;
                    if bx > 0 && available(b - 1) {
                        mask |= 1;
                    }
                    if by > 0 {
                        let d = b - w;
                        if bx > 0 && available(d - 1) {
                            mask |= 2;
                        }
                        if available(d) {
                            mask |= 4;
                        }
                        if bx < w - 1 && available(d + 1) {
                            mask |= 8;
                        }
                    }

                    let dc = |idx: usize| -> i32 { coeffs[idx * 64] as i32 };
                    let l = b.wrapping_sub(1);
                    let dl = b.wrapping_sub(w + 1);
                    let d = b.wrapping_sub(w);
                    let dr = b.wrapping_sub(w).wrapping_add(1);

                    let prediction = match mask {
                        0 => last[ref_idx as usize],
                        1 | 3 => dc(l),
                        2 => dc(dl),
                        4 | 6 | 12 => dc(d),
                        5 => (dc(l) + dc(d)) / 2,
                        8 => dc(dr),
                        9 | 11 | 13 => (75 * dc(l) + 53 * dc(dr)) / 128,
                        10 => (dc(dl) + dc(dr)) / 2,
                        14 => (3 * (dc(dl) + dc(dr)) + 10 * dc(d)) / 16,
                        _ => {
                            let p0 = dc(l);
                            let p1 = dc(dl);
                            let p2 = dc(d);
                            let mut p = (29 * (p0 + p2) - 26 * p1) / 32;
                            if (p - p2).abs() > 128 {
                                p = p2;
                            } else if (p - p0).abs() > 128 {
                                p = p0;
                            } else if (p - p1).abs() > 128 {
                                p = p1;
                            }
                            p
                        }
                    };
                    let value = (dc(b) + prediction) as i16;
                    coeffs[b * 64] = value;
                    last[ref_idx as usize] = value as i32;
                }
            }
        }
    }

    fn reconstruct_plane(&mut self, pli: usize, current: usize) {
        let plane = self.layout.planes[pli];
        let stride = self.frames[current].stride[pli];
        let out_origin = self.frames[current].origin[pli];
        let prior_idx = self.previous;
        let gold_idx = self.golden;

        let unit_x = if pli != 0 && self.info.chroma_shift_x() == 1 {
            4
        } else {
            2
        };
        let unit_y = if pli != 0 && self.info.chroma_shift_y() == 1 {
            4
        } else {
            2
        };
        let mut residual = [0i16; 64];
        let mut work = [0i16; 128];

        // Safety: `current` is distinct from `previous` and `golden`.
        let (prior_ptr, gold_ptr) = {
            let p_ptr = prior_idx.map(|idx| unsafe {
                self.frames[idx]
                    .storage
                    .as_ptr()
                    .add(self.frames[idx].origin[pli])
            });
            let g_ptr = gold_idx.map(|idx| unsafe {
                self.frames[idx]
                    .storage
                    .as_ptr()
                    .add(self.frames[idx].origin[pli])
            });
            (p_ptr, g_ptr)
        };
        let cur_ptr = unsafe { self.frames[current].storage.as_mut_ptr().add(out_origin) };

        for by in 0..plane.blocks_high {
            for bx in 0..plane.blocks_wide {
                let b = plane.first_block + by * plane.blocks_wide + bx;
                let offset = by * 8 * stride + bx * 8;
                let dst = unsafe { cur_ptr.add(offset) };

                if self.coded[b] != 1 {
                    if let Some(prior) = prior_ptr {
                        unsafe {
                            let src = prior.add(offset);
                            for r in 0..8 {
                                std::ptr::copy_nonoverlapping(
                                    src.add(r * stride),
                                    dst.add(r * stride),
                                    8,
                                );
                            }
                        }
                    }
                    continue;
                }

                let mode = self.modes[self.layout.block_macroblock[b]];
                let ref_kind = MODE_REFERENCE[mode as usize];
                let qti = if mode == MODE_INTRA { 0 } else { 1 };
                self.make_residual(b, pli, qti, &mut residual, &mut work);

                let source = match ref_kind {
                    1 => prior_ptr,
                    2 => gold_ptr,
                    _ => None,
                };
                let Some(source) = source else {
                    for r in 0..8 {
                        unsafe {
                            let row = dst.add(r * stride);
                            for c in 0..8 {
                                *row.add(c) = clamp_u8(residual[r * 8 + c] as i32 + 128);
                            }
                        }
                    }
                    continue;
                };

                let mx = self.mv_x[b] as i32;
                let my = self.mv_y[b] as i32;
                let ox = mx / unit_x;
                let oy = my / unit_y;
                let ox2 = if mx % unit_x == 0 {
                    0
                } else if mx < 0 {
                    -1
                } else {
                    1
                };
                let oy2 = if my % unit_y == 0 {
                    0
                } else if my < 0 {
                    -1
                } else {
                    1
                };

                let s1_off = (offset as isize) + (oy as isize) * (stride as isize) + (ox as isize);
                let s1 = unsafe { source.offset(s1_off) };
                if (ox2 | oy2) == 0 {
                    for r in 0..8 {
                        unsafe {
                            let row = dst.add(r * stride);
                            let p = s1.add(r * stride);
                            for c in 0..8 {
                                *row.add(c) =
                                    clamp_u8(*p.add(c) as i32 + residual[r * 8 + c] as i32);
                            }
                        }
                    }
                } else {
                    let s2 =
                        unsafe { s1.offset((oy2 as isize) * (stride as isize) + (ox2 as isize)) };
                    for r in 0..8 {
                        unsafe {
                            let row = dst.add(r * stride);
                            let p = s1.add(r * stride);
                            let q = s2.add(r * stride);
                            for c in 0..8 {
                                let pred = (*p.add(c) as i32 + *q.add(c) as i32) >> 1;
                                *row.add(c) = clamp_u8(pred + residual[r * 8 + c] as i32);
                            }
                        }
                    }
                }
            }
        }
    }

    #[inline]
    fn make_residual(
        &self,
        b: usize,
        pli: usize,
        qti: usize,
        out: &mut [i16; 64],
        work: &mut [i16; 128],
    ) {
        let coeffs = &self.coefficients[b * 64..(b + 1) * 64];
        let table = &self.setup.dequant;
        let dc_factor = table[TheoraSetup::dequant_index(qti, pli, self.qis[0] as usize)];
        let dc_value = ((coeffs[0] as i32).wrapping_mul(dc_factor as i32)) as i16;
        let count = self.coefficient_count[b] as usize;
        if count <= 1 {
            let mut v = ((46341i32.wrapping_mul(dc_value as i32)) >> 16) as i16 as i32;
            v = ((46341i32.wrapping_mul(v)) >> 16) as i16 as i32;
            let res = ((v.wrapping_add(8)) >> 4) as i16;
            out.fill(res);
            return;
        }
        let ac_idx = TheoraSetup::dequant_index(qti, pli, self.qis[self.qii[b] as usize] as usize);
        let ac = &table[ac_idx..ac_idx + 64];
        work[..64].fill(0);
        work[0] = dc_value;
        for zz in 1..count.min(64) {
            if coeffs[zz] != 0 {
                work[ZIGZAG[zz]] = ((coeffs[zz] as i32).wrapping_mul(ac[zz] as i32)) as i16;
            }
        }
        let (input, temp) = work.split_at_mut(64);
        Self::inverse_transform(input, temp, out);
    }

    fn inverse_transform(input: &[i16], temp: &mut [i16], out: &mut [i16; 64]) {
        for i in 0..8 {
            let row = &input[i * 8..(i + 1) * 8];
            if (row[0] | row[1] | row[2] | row[3] | row[4] | row[5] | row[6] | row[7]) == 0 {
                for k in 0..8 {
                    temp[i + k * 8] = 0;
                }
            } else {
                Self::idct8(row, temp, i);
            }
        }
        for i in 0..8 {
            Self::idct8(&temp[i * 8..(i + 1) * 8], out, i);
        }
        for v in out.iter_mut() {
            *v = ((*v as i32).wrapping_add(8) >> 4) as i16;
        }
    }

    #[inline]
    fn idct8(x: &[i16], y: &mut [i16], col: usize) {
        const C1: i32 = 64277;
        const C2: i32 = 60547;
        const C3: i32 = 54491;
        const C4: i32 = 46341;
        const C5: i32 = 36410;
        const C6: i32 = 25080;
        const C7: i32 = 12785;

        let x0 = x[0] as i32;
        let x1 = x[1] as i32;
        let x2 = x[2] as i32;
        let x3 = x[3] as i32;
        let x4 = x[4] as i32;
        let x5 = x[5] as i32;
        let x6 = x[6] as i32;
        let x7 = x[7] as i32;

        #[inline]
        fn s16(v: i32) -> i32 {
            (v as i16) as i32
        }

        let mut t0 = (C4.wrapping_mul(s16(x0.wrapping_add(x4)))) >> 16;
        let mut t1 = (C4.wrapping_mul(s16(x0.wrapping_sub(x4)))) >> 16;
        let mut t2 = (C6.wrapping_mul(x2) >> 16).wrapping_sub(C2.wrapping_mul(x6) >> 16);
        let mut t3 = (C2.wrapping_mul(x2) >> 16).wrapping_add(C6.wrapping_mul(x6) >> 16);
        let mut t4 = (C7.wrapping_mul(x1) >> 16).wrapping_sub(C1.wrapping_mul(x7) >> 16);
        let mut t5 = (C3.wrapping_mul(x5) >> 16).wrapping_sub(C5.wrapping_mul(x3) >> 16);
        let mut t6 = (C5.wrapping_mul(x5) >> 16).wrapping_add(C3.wrapping_mul(x3) >> 16);
        let mut t7 = (C1.wrapping_mul(x1) >> 16).wrapping_add(C7.wrapping_mul(x7) >> 16);

        let mut r = t4.wrapping_add(t5);
        t5 = (C4.wrapping_mul(s16(t4.wrapping_sub(t5)))) >> 16;
        t4 = r;
        r = t7.wrapping_add(t6);
        t6 = (C4.wrapping_mul(s16(t7.wrapping_sub(t6)))) >> 16;
        t7 = r;
        r = t0.wrapping_add(t3);
        t3 = t0.wrapping_sub(t3);
        t0 = r;
        r = t1.wrapping_add(t2);
        t2 = t1.wrapping_sub(t2);
        t1 = r;
        r = t6.wrapping_add(t5);
        t5 = t6.wrapping_sub(t5);
        t6 = r;

        y[col] = t0.wrapping_add(t7) as i16;
        y[col + 8] = t1.wrapping_add(t6) as i16;
        y[col + 16] = t2.wrapping_add(t5) as i16;
        y[col + 24] = t3.wrapping_add(t4) as i16;
        y[col + 32] = t3.wrapping_sub(t4) as i16;
        y[col + 40] = t2.wrapping_sub(t5) as i16;
        y[col + 48] = t1.wrapping_sub(t6) as i16;
        y[col + 56] = t0.wrapping_sub(t7) as i16;
    }

    fn prepare_filter(&mut self, limit: i32) {
        for i in 0..=256usize {
            let r = i as i32 - 128;
            let v = if r <= -2 * limit || r >= 2 * limit {
                0
            } else if r <= -limit {
                -r - 2 * limit
            } else if r >= limit {
                2 * limit - r
            } else {
                r
            };
            self.filter_response[i] = v as i16;
        }
    }

    fn loop_filter(&mut self, pli: usize, current: usize) {
        let plane = self.layout.planes[pli];
        let stride = self.frames[current].stride[pli];
        let origin = self.frames[current].origin[pli];
        let storage = &mut self.frames[current].storage;
        let flags = &self.coded;
        let response = &self.filter_response;
        let w = plane.blocks_wide;
        let h = plane.blocks_high;

        for by in 0..h {
            for bx in 0..w {
                let b = plane.first_block + by * w + bx;
                if flags[b] != 1 {
                    continue;
                }
                let p = origin + by * 8 * stride + bx * 8;
                if bx > 0 {
                    Self::filter_vertical_edge(storage, p, stride, response);
                }
                if by > 0 {
                    Self::filter_horizontal_edge(storage, p, stride, response);
                }
                if bx < w - 1 && flags[b + 1] == 0 {
                    Self::filter_vertical_edge(storage, p + 8, stride, response);
                }
                if by < h - 1 && flags[b + w] == 0 {
                    Self::filter_horizontal_edge(storage, p + 8 * stride, stride, response);
                }
            }
        }
    }

    #[inline]
    fn filter_vertical_edge(storage: &mut [u8], p: usize, stride: usize, response: &[i16; 257]) {
        for r in 0..8 {
            let q = p + r * stride - 2;
            let a = storage[q] as i32;
            let b = storage[q + 1] as i32;
            let c = storage[q + 2] as i32;
            let d = storage[q + 3] as i32;
            let v = response[(((a - d + 3 * (c - b) + 4) >> 3) + 128) as usize] as i32;
            storage[q + 1] = clamp_u8(b + v);
            storage[q + 2] = clamp_u8(c - v);
        }
    }

    #[inline]
    fn filter_horizontal_edge(storage: &mut [u8], p: usize, stride: usize, response: &[i16; 257]) {
        for col in 0..8 {
            let q = p + col;
            let a = storage[q - 2 * stride] as i32;
            let b = storage[q - stride] as i32;
            let c = storage[q] as i32;
            let d = storage[q + stride] as i32;
            let v = response[(((a - d + 3 * (c - b) + 4) >> 3) + 128) as usize] as i32;
            storage[q - stride] = clamp_u8(b + v);
            storage[q] = clamp_u8(c - v);
        }
    }

    /// Extracts the picture region as top-down positive-stride planes at the stream's chroma
    /// resolution.
    pub(crate) fn output_picture(
        &self,
        frame_idx: usize,
        pts_ns: i64,
        colour: VideoColour,
        sar: Option<(u32, u32)>,
    ) -> VideoPicture {
        let frame = &self.frames[frame_idx];
        let sx = self.info.chroma_shift_x();
        let sy = self.info.chroma_shift_y();
        let w = self.info.picture_width;
        let h = self.info.picture_height;
        let cw = (w + sx) >> sx;
        let ch = (h + sy) >> sy;
        let top = self.info.picture_y + self.info.picture_height - 1;
        let left = self.info.picture_x;

        let copy_flipped = |pli: usize, pw: usize, ph: usize| -> Vec<u8> {
            let shift_x = if pli == 0 { 0 } else { sx };
            let shift_y = if pli == 0 { 0 } else { sy };
            let s = frame.stride[pli];
            let top_row = (top >> shift_y) * s + (left >> shift_x);
            let mut out = vec![0u8; pw * ph];
            for r in 0..ph {
                let src_idx = frame.origin[pli] + top_row - r * s;
                let dst_idx = r * pw;
                out[dst_idx..dst_idx + pw].copy_from_slice(&frame.storage[src_idx..src_idx + pw]);
            }
            out
        };

        let y = copy_flipped(0, w, h);
        let cb = copy_flipped(1, cw, ch);
        let cr = copy_flipped(2, cw, ch);

        VideoPicture {
            planes: PicturePlanes::U8 {
                y,
                cb,
                cr,
                y_stride: w,
                c_stride: cw,
            },
            width: w,
            height: h,
            bit_depth: 8,
            chroma_shift_x: sx as u8,
            chroma_shift_y: sy as u8,
            is_rgb: false,
            pts_ns,
            duration_ns: None,
            field_order: crate::decoders::video::FieldOrder::Progressive,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Center,
            sar,
        }
    }
}

#[inline]
fn clamp_u8(v: i32) -> u8 {
    v.clamp(0, 255) as u8
}
