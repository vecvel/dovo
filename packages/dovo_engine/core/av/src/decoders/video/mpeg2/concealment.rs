//! Error concealment for lost macroblocks in MPEG-1 / MPEG-2 pictures.

use super::motion::{self, FramePtrs};
use super::slice::Mpeg2PictureParams;

/// Fills lost macroblocks in `p` (recorded as status `0` in `p.map`) and returns how many were
/// concealed. `previous` is the latest reference frame, used when the picture has none of its own
/// (an I picture).
pub(crate) fn conceal(p: &mut Mpeg2PictureParams<'_>, previous: Option<FramePtrs>) -> usize {
    let total = p.mb_width * p.mb_rows;
    let mut lost = 0usize;
    for i in 0..total {
        if p.map[i * 3] == 0 {
            lost += 1;
        }
    }
    if lost == 0 {
        return 0;
    }

    let cur = p.current;
    let reference = p.forward.or(p.backward).or(previous).filter(|&r| r != cur);

    let field = p.structure != 3;
    let parity = if p.structure == 2 { 1 } else { 0 };
    let field_arg = if field { parity } else { -1 };

    for mby in 0..p.mb_rows {
        for mbx in 0..p.mb_width {
            let idx = (mby * p.mb_width + mbx) * 3;
            if p.map[idx] != 0 {
                continue;
            }
            let Some(ref_frame) = reference else {
                repeat_above(p, mbx, mby);
                continue;
            };
            let (vx, vy) = neighbour_vector(p.map, p.mb_width, p.mb_rows, mbx, mby);
            unsafe {
                motion::predict(
                    ref_frame,
                    field_arg,
                    cur,
                    field_arg,
                    (mbx * 16) as i32,
                    (mby * 16) as i32,
                    16,
                    16,
                    vx,
                    vy,
                    p.chroma,
                    false,
                );
            }
            // Concealed: its vector serves the lost macroblocks below it as well.
            p.map[idx] = 3;
            p.map[idx + 1] = vx;
            p.map[idx + 2] = vy;
        }
    }
    lost
}

/// Vector of the nearest macroblock above that has one (decoded or concealed), else of the nearest
/// decoded one below, else `(0, 0)`.
fn neighbour_vector(
    map: &[i32],
    mb_width: usize,
    mb_rows: usize,
    mbx: usize,
    mby: usize,
) -> (i32, i32) {
    if mby > 0 {
        let above = ((mby - 1) * mb_width + mbx) * 3;
        if map[above] >= 2 {
            return (map[above + 1], map[above + 2]);
        }
    }
    for row in (mby + 1)..mb_rows {
        let below = (row * mb_width + mbx) * 3;
        if map[below] == 2 {
            return (map[below + 1], map[below + 2]);
        }
        if map[below] == 1 {
            break;
        }
    }
    (0, 0)
}

/// No reference available: repeat the last line of the macroblock above (leave the top row alone).
fn repeat_above(p: &Mpeg2PictureParams<'_>, mbx: usize, mby: usize) {
    if mby == 0 {
        return;
    }
    let cur = p.current;
    let field = p.structure != 3;
    let line_step = if field { 2 } else { 1 };
    let first = if field && p.structure == 2 { 1 } else { 0 };

    let fill = |plane: *mut u8, width: usize, x: usize, w: usize, top: usize, h: usize| unsafe {
        let src = plane.add((first + (top - 1) * line_step) * width + x);
        for line in 0..h {
            let dst = plane.add((first + (top + line) * line_step) * width + x);
            std::ptr::copy_nonoverlapping(src, dst, w);
        }
    };

    fill(cur.y, cur.width, mbx * 16, 16, mby * 16, 16);
    let cw = if p.chroma == 3 { 16 } else { 8 };
    let ch = if p.chroma == 1 { 8 } else { 16 };
    fill(cur.cb, cur.chroma_width, mbx * cw, cw, mby * ch, ch);
    fill(cur.cr, cur.chroma_width, mbx * cw, cw, mby * ch, ch);
}
