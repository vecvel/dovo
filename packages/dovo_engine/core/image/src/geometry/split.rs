//! Splitting a picture into a grid of tiles (rows and columns as even as whole pixels allow).

use dovo_base::pixels::{Picture, PictureRef};

/// A rectangle in pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: usize,
    pub y: usize,
    pub width: usize,
    pub height: usize,
}

/// The tiles of a `width` × `height` picture cut into `columns` × `rows`, row by row; tile edges
/// at the nearest whole pixel to even fractions, so sizes differ by at most one. Empty when
/// there are more columns than pixels across (or rows than down) or none.
pub fn grid(width: usize, height: usize, columns: usize, rows: usize) -> Vec<Rect> {
    if columns == 0 || rows == 0 || columns > width || rows > height {
        return Vec::new();
    }
    let edge = |i: usize, n: usize, len: usize| (i * len + n / 2) / n;
    let mut out = Vec::with_capacity(columns * rows);
    for r in 0..rows {
        let (y0, y1) = (edge(r, rows, height), edge(r + 1, rows, height));
        for c in 0..columns {
            let (x0, x1) = (edge(c, columns, width), edge(c + 1, columns, width));
            out.push(Rect { x: x0, y: y0, width: x1 - x0, height: y1 - y0 });
        }
    }
    out
}

/// The tiles themselves (see [`grid`]); None for a Y'CbCr picture whose tile edges would split
/// chroma samples.
pub fn split(src: &PictureRef<'_>, columns: usize, rows: usize) -> Option<Vec<Picture>> {
    grid(src.width, src.height, columns, rows).into_iter().map(|r| src.tile(r.x, r.y, r.width, r.height).map(|t| t.to_picture())).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tiles_cover_the_picture_once() {
        for (w, h, c, r) in [(10, 10, 3, 3), (1001, 7, 4, 7), (5, 5, 5, 1)] {
            let g = grid(w, h, c, r);
            assert_eq!(g.len(), c * r);
            let mut hit = vec![0u8; w * h];
            for t in &g {
                assert!(t.width >= w / c && t.width <= w.div_ceil(c) && t.height >= h / r && t.height <= h.div_ceil(r));
                for y in t.y..t.y + t.height {
                    for x in t.x..t.x + t.width {
                        hit[y * w + x] += 1;
                    }
                }
            }
            assert!(hit.iter().all(|&n| n == 1));
        }
        assert!(grid(3, 3, 4, 1).is_empty());
    }
}
