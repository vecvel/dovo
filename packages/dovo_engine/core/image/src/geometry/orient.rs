//! Turning and mirroring by quarter turns (the eight EXIF orientations), and cropping. Exact:
//! every sample is moved, none is computed.

use dovo_base::pixels::{Limits, Picture, PictureRef, PlaneMut, PlaneRef, Sample};
use dovo_base::threads::rows_mut;

use crate::metadata::Orientation;
use crate::raster::{OpError, Packed, PackedMut, new_like, packed, packed_mut};

/// Where output pixel (x, y) of a `w` × `h` source shown with `o` comes from.
#[inline(always)]
pub fn source_of(o: Orientation, w: usize, h: usize, x: usize, y: usize) -> (usize, usize) {
    match o {
        Orientation::Normal => (x, y),
        Orientation::FlipHorizontal => (w - 1 - x, y),
        Orientation::Rotate180 => (w - 1 - x, h - 1 - y),
        Orientation::FlipVertical => (x, h - 1 - y),
        Orientation::Transpose => (y, x),
        Orientation::Rotate90 => (y, h - 1 - x),
        Orientation::Transverse => (w - 1 - y, h - 1 - x),
        Orientation::Rotate270 => (w - 1 - y, x),
    }
}

const ALL: [Orientation; 8] = [
    Orientation::Normal,
    Orientation::FlipHorizontal,
    Orientation::Rotate180,
    Orientation::FlipVertical,
    Orientation::Transpose,
    Orientation::Rotate90,
    Orientation::Transverse,
    Orientation::Rotate270,
];

/// The orientation that shows a picture as `first` and then `then` do one after the other.
pub fn combine(first: Orientation, then: Orientation) -> Orientation {
    // Follow three pixels of a 3 × 2 picture through both and find the one orientation that
    // moves them the same way.
    let (w, h) = (3, 2);
    let (w1, h1) = if first.swaps_sides() { (h, w) } else { (w, h) };
    let (w2, h2) = if then.swaps_sides() { (h1, w1) } else { (w1, h1) };
    let probe = [(0, 0), (w2 - 1, 0), (0, h2 - 1)];
    let through = |x, y| {
        let (x1, y1) = source_of(then, w1, h1, x, y);
        source_of(first, w, h, x1, y1)
    };
    ALL.into_iter()
        .find(|&o| o.swaps_sides() == (first.swaps_sides() != then.swaps_sides()) && probe.iter().all(|&(x, y)| source_of(o, w, h, x, y) == through(x, y)))
        .unwrap_or(Orientation::Normal)
}

/// The orientation that undoes `o`.
pub fn inverse(o: Orientation) -> Orientation {
    ALL.into_iter().find(|&i| combine(o, i) == Orientation::Normal).unwrap_or(Orientation::Normal)
}

/// The orientation of turning `quarter_turns` clockwise.
pub fn rotation(quarter_turns: i32) -> Orientation {
    [Orientation::Normal, Orientation::Rotate90, Orientation::Rotate180, Orientation::Rotate270][quarter_turns.rem_euclid(4) as usize]
}

/// The picture shown with orientation `o` (EXIF: the stored pixels turned upright).
pub fn orient(src: &PictureRef<'_>, o: Orientation, limits: &Limits) -> Result<Picture, OpError> {
    let (w, h) = if o.swaps_sides() { (src.height, src.width) } else { (src.width, src.height) };
    let mut out = new_like(w, h, src.format, limits)?;
    let ch = src.format.layout.channels();
    match (packed(src)?, packed_mut(&mut out)?) {
        (Packed::U8(s), PackedMut::U8(d)) => orient_plane(&s, d, ch, o),
        (Packed::U16(s), PackedMut::U16(d)) => orient_plane(&s, d, ch, o),
        _ => unreachable!("same format"),
    }
    Ok(out)
}

/// Turns `quarter_turns` clockwise.
pub fn rotate(src: &PictureRef<'_>, quarter_turns: i32, limits: &Limits) -> Result<Picture, OpError> {
    orient(src, rotation(quarter_turns), limits)
}

/// Mirrors left to right (`horizontal`) or top to bottom.
pub fn flip(src: &PictureRef<'_>, horizontal: bool, limits: &Limits) -> Result<Picture, OpError> {
    orient(src, if horizontal { Orientation::FlipHorizontal } else { Orientation::FlipVertical }, limits)
}

/// The `width` × `height` rectangle at (`x`, `y`), clipped to the picture; None when nothing is
/// left or the rectangle splits a chroma sample of a Y'CbCr picture.
pub fn crop(src: &PictureRef<'_>, x: usize, y: usize, width: usize, height: usize) -> Option<Picture> {
    let w = width.min(src.width.checked_sub(x)?);
    let h = height.min(src.height.checked_sub(y)?);
    (w > 0 && h > 0).then(|| src.tile(x, y, w, h).map(|t| t.to_picture())).flatten()
}

fn orient_plane<T: Sample>(src: &PlaneRef<'_, T>, mut dst: PlaneMut<'_, T>, ch: usize, o: Orientation) {
    match ch {
        1 => orient_px::<T, 1>(src, &mut dst, o),
        2 => orient_px::<T, 2>(src, &mut dst, o),
        3 => orient_px::<T, 3>(src, &mut dst, o),
        _ => orient_px::<T, 4>(src, &mut dst, o),
    }
}

/// Tile edge of the blocked copy for orientations that swap rows and columns: both the source
/// columns read and the output rows written stay in cache.
const BLOCK: usize = 32;

fn orient_px<T: Sample, const C: usize>(src: &PlaneRef<'_, T>, dst: &mut PlaneMut<'_, T>, o: Orientation) {
    let (sw, sh) = (src.width / C, src.height);
    let (dw, dh) = (dst.width / C, dst.height);
    let stride = dst.stride;
    let px = |x: usize, y: usize| -> [T; C] {
        let at = y * src.stride + x * C;
        std::array::from_fn(|c| src.data[at + c])
    };
    if !o.swaps_sides() {
        // Whole rows: copy forwards or backwards.
        let mirror = matches!(o, Orientation::FlipHorizontal | Orientation::Rotate180);
        rows_mut(dst.data, stride, dh, dw * dh, |y, row| {
            let (_, sy) = source_of(o, sw, sh, 0, y);
            let s = &src.data[sy * src.stride..sy * src.stride + sw * C];
            let row = &mut row[..dw * C];
            if mirror {
                for (d, s) in row.as_chunks_mut::<C>().0.iter_mut().zip(s.as_chunks::<C>().0.iter().rev()) {
                    d.copy_from_slice(s);
                }
            } else {
                row.copy_from_slice(s);
            }
        });
        return;
    }
    // Swapped sides: bands of BLOCK output rows, each filled BLOCK columns at a time.
    let band_samples = stride * BLOCK;
    let bands = dh.div_ceil(BLOCK);
    let work = |b: usize, band: &mut [T]| {
        let y0 = b * BLOCK;
        let rows = BLOCK.min(dh - y0);
        for x0 in (0..dw).step_by(BLOCK) {
            let cols = BLOCK.min(dw - x0);
            for dy in 0..rows {
                let out = &mut band[dy * stride..];
                for dx in 0..cols {
                    let (sx, sy) = source_of(o, sw, sh, x0 + dx, y0 + dy);
                    out[(x0 + dx) * C..(x0 + dx + 1) * C].copy_from_slice(&px(sx, sy));
                }
            }
        }
    };
    rows_mut(dst.data, band_samples, bands, dw * dh, work);
}

#[cfg(test)]
mod tests {
    use super::*;
    use dovo_base::pixels::{Format, Layout};

    fn numbered(w: usize, h: usize) -> Picture {
        Picture::from_u16(w, h, Format::new(Layout::GrayAlpha, 16), (0..w * h).flat_map(|i| [i as u16, 7]).collect()).unwrap()
    }

    fn at(p: &Picture, x: usize, y: usize) -> u16 {
        p.plane_u16(0).unwrap().row(y)[2 * x]
    }

    #[test]
    fn every_orientation_moves_pixels_as_exif_says() {
        let (w, h) = (37, 70);
        let src = numbered(w, h);
        for o in ALL {
            let out = orient(&src.view(), o, &Limits::DEFAULT).unwrap();
            assert_eq!((out.width, out.height), if o.swaps_sides() { (h, w) } else { (w, h) });
            for y in 0..out.height {
                for x in 0..out.width {
                    let (sx, sy) = source_of(o, w, h, x, y);
                    assert_eq!(at(&out, x, y), (sy * w + sx) as u16, "{o:?} at {x},{y}");
                }
            }
        }
        // Rotating clockwise puts the bottom-left corner at the top left.
        let r = rotate(&src.view(), 1, &Limits::DEFAULT).unwrap();
        assert_eq!(at(&r, 0, 0), ((h - 1) * w) as u16);
    }

    #[test]
    fn orientations_combine_and_invert() {
        let src = numbered(5, 3);
        for a in ALL {
            for b in ALL {
                let two = orient(&orient(&src.view(), a, &Limits::DEFAULT).unwrap().view(), b, &Limits::DEFAULT).unwrap();
                let one = orient(&src.view(), combine(a, b), &Limits::DEFAULT).unwrap();
                assert_eq!(two, one, "{a:?} then {b:?}");
            }
            let back = orient(&orient(&src.view(), a, &Limits::DEFAULT).unwrap().view(), inverse(a), &Limits::DEFAULT).unwrap();
            assert_eq!(back, src);
        }
    }

    #[test]
    fn crops_clip_to_the_picture() {
        let src = numbered(10, 4);
        let c = crop(&src.view(), 8, 1, 5, 9).unwrap();
        assert_eq!((c.width, c.height, at(&c, 0, 0)), (2, 3, 18));
        assert!(crop(&src.view(), 10, 0, 1, 1).is_none());
    }
}
