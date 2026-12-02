//! ITU-T H.263 optional modes: Annex D (unlimited motion vectors), Annex J (in-loop deblocking),
//! Annex F (OBMC blending), and Annex I (advanced intra DC/AC prediction).

use std::sync::OnceLock;

use crate::decoders::video::mpeg4::bits::M4vBitReader;
use crate::decoders::video::mpeg4::dsp::M4vFrame;
use crate::decoders::video::mpeg4::tables::FILTER_STRENGTH;

/// One vector component from the reversible code of Annex D.2 added to `prediction`.
pub fn unlimited_component(r: &mut M4vBitReader<'_>, prediction: i32) -> Option<i32> {
    if r.flag() {
        return Some(prediction);
    }
    let mut code = 2 + r.read(1);
    while r.flag() {
        code = (code << 1) + r.read(1);
        if code >= 32768 || r.overrun() {
            return None;
        }
    }
    let magnitude = code >> 1;
    Some(if (code & 1) != 0 {
        prediction - magnitude
    } else {
        prediction + magnitude
    })
}

/// Annex J in-loop deblocking filter on the edges of macroblock `(mb_x, mb_y)` and those it
/// shares with the macroblocks above and to the left.
#[allow(clippy::too_many_arguments)]
pub fn deblock<FQuant, FSkipped, FChroma>(
    frame: &mut M4vFrame,
    mb_x: usize,
    mb_y: usize,
    mb_w: usize,
    mb_h: usize,
    current_qc: i32,
    quant: FQuant,
    skipped: FSkipped,
    chroma: FChroma,
) where
    FQuant: Fn(usize) -> i32,
    FSkipped: Fn(usize) -> bool,
    FChroma: Fn(i32) -> i32,
{
    let mb = mb_y * mb_w + mb_x;
    let ys = frame.y.stride as isize;
    let cs = frame.cb.stride as isize;
    let y = frame.y.ptr_mut((mb_x * 16) as isize, (mb_y * 16) as isize);
    let cb = frame.cb.ptr_mut((mb_x * 8) as isize, (mb_y * 8) as isize);
    let cr = frame.cr.ptr_mut((mb_x * 8) as isize, (mb_y * 8) as isize);

    unsafe {
        if current_qc > 0 {
            filter_horizontal_edge(y.offset(8 * ys), ys, current_qc);
            filter_horizontal_edge(y.offset(8 * ys + 8), ys, current_qc);
        }
        if mb_y > 0 {
            let qt = if skipped(mb - mb_w) {
                0
            } else {
                quant(mb - mb_w)
            };
            let qtc = if current_qc > 0 { current_qc } else { qt };
            if qtc > 0 {
                filter_horizontal_edge(y, ys, qtc);
                filter_horizontal_edge(y.offset(8), ys, qtc);
                filter_horizontal_edge(cb, cs, chroma(qtc));
                filter_horizontal_edge(cr, cs, chroma(qtc));
            }
            if qt > 0 {
                filter_vertical_edge(y.offset(-8 * ys + 8), ys, qt);
            }
            if mb_x > 0 {
                let qd = if qt > 0 || skipped(mb - 1 - mb_w) {
                    qt
                } else {
                    quant(mb - 1 - mb_w)
                };
                if qd > 0 {
                    filter_vertical_edge(y.offset(-8 * ys), ys, qd);
                    filter_vertical_edge(cb.offset(-8 * cs), cs, chroma(qd));
                    filter_vertical_edge(cr.offset(-8 * cs), cs, chroma(qd));
                }
            }
        }
        if current_qc > 0 {
            filter_vertical_edge(y.offset(8), ys, current_qc);
            if mb_y + 1 == mb_h {
                filter_vertical_edge(y.offset(8 * ys + 8), ys, current_qc);
            }
        }
        if mb_x > 0 {
            let ql = if current_qc > 0 || skipped(mb - 1) {
                current_qc
            } else {
                quant(mb - 1)
            };
            if ql > 0 {
                filter_vertical_edge(y, ys, ql);
                if mb_y + 1 == mb_h {
                    filter_vertical_edge(y.offset(8 * ys), ys, ql);
                    filter_vertical_edge(cb, cs, chroma(ql));
                    filter_vertical_edge(cr, cs, chroma(ql));
                }
            }
        }
    }
}

#[inline]
unsafe fn filter_edge(p: *mut u8, step: isize, along: isize, qp: i32) {
    let strength = FILTER_STRENGTH[qp.clamp(0, 31) as usize] as i32;
    for n in 0..8isize {
        unsafe {
            let s = p.offset(n * along);
            let a = *s.offset(-2 * step) as i32;
            let b = *s.offset(-step) as i32;
            let c = *s as i32;
            let d = *s.offset(step) as i32;
            let delta = (a - d + 4 * (c - b)) / 8;
            let d1 = if delta < -2 * strength {
                0
            } else if delta < -strength {
                -2 * strength - delta
            } else if delta < strength {
                delta
            } else if delta < 2 * strength {
                2 * strength - delta
            } else {
                0
            };
            *s.offset(-step) = (b + d1).clamp(0, 255) as u8;
            *s = (c - d1).clamp(0, 255) as u8;
            let half = d1.abs() >> 1;
            let d2 = ((a - d) / 4).clamp(-half, half);
            *s.offset(-2 * step) = (a - d2) as u8;
            *s.offset(step) = (d + d2) as u8;
        }
    }
}

#[inline]
unsafe fn filter_horizontal_edge(p: *mut u8, stride: isize, qp: i32) {
    unsafe { filter_edge(p, stride, 1, qp) };
}

#[inline]
unsafe fn filter_vertical_edge(p: *mut u8, stride: isize, qp: i32) {
    unsafe { filter_edge(p, 1, stride, qp) };
}

type ObmcWeight = (u8, u8, u8, u8, u8);
type ObmcRun = (usize, u8, u8, u8, u8, u8);

fn obmc_weights() -> &'static [ObmcWeight; 64] {
    static WEIGHTS: OnceLock<[ObmcWeight; 64]> = OnceLock::new();
    WEIGHTS.get_or_init(|| {
        let lines: [&[ObmcRun]; 8] = [
            &[
                (1, 2, 2, 4, 0, 0),
                (1, 2, 1, 5, 0, 0),
                (2, 2, 1, 5, 0, 0),
                (2, 2, 0, 5, 1, 0),
                (1, 2, 0, 5, 1, 0),
                (1, 2, 0, 4, 2, 0),
            ],
            &[
                (2, 1, 2, 5, 0, 0),
                (2, 2, 1, 5, 0, 0),
                (2, 2, 0, 5, 1, 0),
                (2, 1, 0, 5, 2, 0),
            ],
            &[
                (2, 1, 2, 5, 0, 0),
                (2, 1, 1, 6, 0, 0),
                (2, 1, 0, 6, 1, 0),
                (2, 1, 0, 5, 2, 0),
            ],
            &[
                (2, 1, 2, 5, 0, 0),
                (2, 1, 1, 6, 0, 0),
                (2, 1, 0, 6, 1, 0),
                (2, 1, 0, 5, 2, 0),
            ],
            &[
                (2, 0, 2, 5, 0, 1),
                (2, 0, 1, 6, 0, 1),
                (2, 0, 0, 6, 1, 1),
                (2, 0, 0, 5, 2, 1),
            ],
            &[
                (2, 0, 2, 5, 0, 1),
                (2, 0, 1, 6, 0, 1),
                (2, 0, 0, 6, 1, 1),
                (2, 0, 0, 5, 2, 1),
            ],
            &[
                (2, 0, 2, 5, 0, 1),
                (2, 0, 1, 5, 0, 2),
                (2, 0, 0, 5, 1, 2),
                (2, 0, 0, 5, 2, 1),
            ],
            &[
                (1, 0, 2, 4, 0, 2),
                (1, 0, 1, 5, 0, 2),
                (2, 0, 1, 5, 0, 2),
                (2, 0, 0, 5, 1, 2),
                (1, 0, 0, 5, 1, 2),
                (1, 0, 0, 4, 2, 2),
            ],
        ];
        let mut out = [(0u8, 0u8, 0u8, 0u8, 0u8); 64];
        let mut idx = 0;
        for line in &lines {
            for &(count, t, l, m, r, b) in *line {
                for _ in 0..count {
                    out[idx] = (t, l, m, r, b);
                    idx += 1;
                }
            }
        }
        debug_assert_eq!(idx, 64);
        out
    })
}

/// Blends the five 8x8 OBMC predictions (stride 8) into `dst`.
///
/// # Safety
/// `dst` must point to a valid writable `8 x 8` luma block with row stride `stride`.
pub unsafe fn blend_obmc(
    dst: *mut u8,
    stride: isize,
    own: &[u8; 64],
    top: &[u8; 64],
    left: &[u8; 64],
    right: &[u8; 64],
    bottom: &[u8; 64],
) {
    let w = obmc_weights();
    for y in 0..8usize {
        for x in 0..8usize {
            let i = y * 8 + x;
            let (wt, wl, wm, wr, wb) = w[i];
            let sum = wt as i32 * top[i] as i32
                + wl as i32 * left[i] as i32
                + wm as i32 * own[i] as i32
                + wr as i32 * right[i] as i32
                + wb as i32 * bottom[i] as i32;
            unsafe {
                *dst.offset(y as isize * stride + x as isize) = ((sum + 4) >> 3) as u8;
            }
        }
    }
}

/// Advanced intra coding prediction (Annex I).
pub struct H263IntraPredictor {
    mb_h: usize,
    luma_stride: usize,
    chroma_stride: usize,
    dc: Vec<i32>,
    ac: Vec<i16>,
}

impl H263IntraPredictor {
    pub fn new(mb_w: usize, mb_h: usize) -> Self {
        let luma_stride = 2 * mb_w + 1;
        let chroma_stride = mb_w + 1;
        let blocks = luma_stride * (2 * mb_h + 1) + 2 * chroma_stride * (mb_h + 1);
        Self {
            mb_h,
            luma_stride,
            chroma_stride,
            dc: vec![1024; blocks],
            ac: vec![0; blocks * 16],
        }
    }

    pub fn reset(&mut self) {
        self.dc.fill(1024);
        self.ac.fill(0);
    }

    #[inline]
    fn index(&self, k: usize, mb_x: usize, mb_y: usize) -> usize {
        if k < 4 {
            (2 * mb_y + (k >> 1) + 1) * self.luma_stride + 2 * mb_x + (k & 1) + 1
        } else {
            self.luma_stride * (2 * self.mb_h + 1)
                + (k - 4) * self.chroma_stride * (self.mb_h + 1)
                + (mb_y + 1) * self.chroma_stride
                + mb_x
                + 1
        }
    }

    pub fn clear(&mut self, mb_x: usize, mb_y: usize) {
        for k in 0..6 {
            let i = self.index(k, mb_x, mb_y);
            self.dc[i] = 1024;
            self.ac[i * 16..i * 16 + 16].fill(0);
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn predict(
        &mut self,
        block: &mut [i16; 64],
        k: usize,
        mb_x: usize,
        mb_y: usize,
        ac_prediction: bool,
        left: bool,
        scale: i32,
        first_slice_line: bool,
        resync_x: usize,
    ) {
        let i = self.index(k, mb_x, mb_y);
        let left_index = i - 1;
        let top_index = i - if k < 4 {
            self.luma_stride
        } else {
            self.chroma_stride
        };
        let mut a = self.dc[left_index];
        let mut c = self.dc[top_index];
        if first_slice_line && k != 3 {
            if k != 2 {
                c = 1024;
            }
            if k != 1 && mb_x == resync_x {
                a = 1024;
            }
        }
        let dc_prediction;
        if ac_prediction {
            if left {
                if a != 1024 {
                    for n in 1..8 {
                        block[n << 3] =
                            (block[n << 3] as i32 + self.ac[left_index * 16 + n] as i32) as i16;
                    }
                    dc_prediction = a;
                } else {
                    dc_prediction = 1024;
                }
            } else if c != 1024 {
                for (slot, &ac_val) in block[1..8]
                    .iter_mut()
                    .zip(self.ac[top_index * 16 + 9..top_index * 16 + 16].iter())
                {
                    *slot = (*slot as i32 + ac_val as i32) as i16;
                }
                dc_prediction = c;
            } else {
                dc_prediction = 1024;
            }
        } else if a != 1024 && c != 1024 {
            dc_prediction = (a + c) >> 1;
        } else {
            dc_prediction = if a != 1024 { a } else { c };
        }
        let mut value = (block[0] as i32) * scale + dc_prediction;
        value = if value < 0 { 0 } else { value | 1 };
        block[0] = value as i16;
        self.dc[i] = value;
        for n in 1..8 {
            self.ac[i * 16 + n] = block[n << 3];
            self.ac[i * 16 + 8 + n] = block[n];
        }
    }
}
