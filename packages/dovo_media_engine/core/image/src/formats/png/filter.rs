//! PNG row filters (filter method 0): each byte is predicted from the byte `bpp` to its left (a),
//! the byte above (b) and the one above-left (c), and stored as the difference.

pub const NONE: u8 = 0;
pub const SUB: u8 = 1;
pub const UP: u8 = 2;
pub const AVERAGE: u8 = 3;
pub const PAETH: u8 = 4;

/// The Paeth predictor: whichever of a, b, c is closest to a + b - c (ties to a, then b).
#[inline(always)]
pub fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let (ia, ib, ic) = (a as i16, b as i16, c as i16);
    let pa = (ib - ic).abs();
    let pb = (ia - ic).abs();
    let pc = (ia + ib - 2 * ic).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

/// Undoes filter `kind` on `row` in place, `prev` being the row above already unfiltered (zeros
/// for the first row). False for an unknown filter type (the row is left as it is).
pub fn unfilter(kind: u8, bpp: usize, row: &mut [u8], prev: &[u8]) -> bool {
    let n = row.len();
    debug_assert!(prev.len() >= n && bpp >= 1);
    let prev = &prev[..n];
    match kind {
        NONE => {}
        SUB => match bpp {
            3 => carry_run::<3>(row, prev, |a, _, _| a),
            4 => carry_run::<4>(row, prev, |a, _, _| a),
            _ => {
                for i in bpp..n {
                    row[i] = row[i].wrapping_add(row[i - bpp]);
                }
            }
        },
        UP => {
            for (r, &p) in row.iter_mut().zip(prev) {
                *r = r.wrapping_add(p);
            }
        }
        AVERAGE => {
            let head = bpp.min(n);
            for i in 0..head {
                row[i] = row[i].wrapping_add(prev[i] >> 1);
            }
            let avg = |a: u8, b: u8, _| ((a as u16 + b as u16) >> 1) as u8;
            match bpp {
                3 => carry_run::<3>(row, prev, avg),
                4 => carry_run::<4>(row, prev, avg),
                _ => {
                    for i in head..n {
                        row[i] = row[i].wrapping_add(avg(row[i - bpp], prev[i], 0));
                    }
                }
            }
        }
        PAETH => {
            let head = bpp.min(n);
            for i in 0..head {
                // a and c are zero: the predictor is b.
                row[i] = row[i].wrapping_add(prev[i]);
            }
            match bpp {
                3 => carry_run::<3>(row, prev, paeth),
                4 => carry_run::<4>(row, prev, paeth),
                _ => {
                    for i in head..n {
                        row[i] = row[i].wrapping_add(paeth(row[i - bpp], prev[i], prev[i - bpp]));
                    }
                }
            }
        }
        _ => return false,
    }
    true
}

/// A filter whose prediction `predict(a, b, c)` uses the byte to the left, over whole pixels of
/// `B` bytes after the first, carrying the left and above-left pixels in registers (no reading
/// back what was just written).
#[inline(always)]
fn carry_run<const B: usize>(row: &mut [u8], prev: &[u8], predict: impl Fn(u8, u8, u8) -> u8) {
    let n = row.len();
    if n <= B {
        return;
    }
    let mut a = [0u8; B];
    let mut c = [0u8; B];
    a.copy_from_slice(&row[..B]);
    c.copy_from_slice(&prev[..B]);
    let mut i = B;
    while i + B <= n {
        for k in 0..B {
            let b = prev[i + k];
            let v = row[i + k].wrapping_add(predict(a[k], b, c[k]));
            row[i + k] = v;
            a[k] = v;
            c[k] = b;
        }
        i += B;
    }
    // A partial pixel can't happen (rows are whole pixels), but stay total.
    while i < n {
        row[i] = row[i].wrapping_add(predict(row[i - B], prev[i], prev[i - B]));
        i += 1;
    }
}

/// Writes `row` filtered with `kind` into `out` (the same length), `prev` being the row above.
pub fn filter(kind: u8, bpp: usize, row: &[u8], prev: &[u8], out: &mut [u8]) {
    let n = row.len();
    let prev = &prev[..n];
    let out = &mut out[..n];
    let head = bpp.min(n);
    match kind {
        SUB => {
            out[..head].copy_from_slice(&row[..head]);
            for i in head..n {
                out[i] = row[i].wrapping_sub(row[i - bpp]);
            }
        }
        UP => {
            for i in 0..n {
                out[i] = row[i].wrapping_sub(prev[i]);
            }
        }
        AVERAGE => {
            for i in 0..head {
                out[i] = row[i].wrapping_sub(prev[i] >> 1);
            }
            for i in head..n {
                out[i] = row[i].wrapping_sub(((row[i - bpp] as u16 + prev[i] as u16) >> 1) as u8);
            }
        }
        PAETH => {
            for i in 0..head {
                out[i] = row[i].wrapping_sub(prev[i]);
            }
            for i in head..n {
                out[i] = row[i].wrapping_sub(paeth(row[i - bpp], prev[i], prev[i - bpp]));
            }
        }
        _ => out.copy_from_slice(row),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_invert() {
        let mut seed = 7u32;
        let mut next = || {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
            (seed >> 16) as u8
        };
        for bpp in [1, 2, 3, 4, 6, 8] {
            for len in [0, 1, bpp, bpp * 5, bpp * 33] {
                let prev: Vec<u8> = (0..len).map(|_| next()).collect();
                let row: Vec<u8> = (0..len).map(|_| next()).collect();
                for kind in 0..5 {
                    let mut f = vec![0; len];
                    filter(kind, bpp, &row, &prev, &mut f);
                    assert!(unfilter(kind, bpp, &mut f, &prev));
                    assert_eq!(f, row, "kind {kind} bpp {bpp} len {len}");
                }
            }
        }
        assert!(!unfilter(5, 1, &mut [0], &[0]));
        // The predictor's ties.
        assert_eq!(paeth(10, 10, 10), 10);
        assert_eq!(paeth(10, 20, 10), 20);
        assert_eq!(paeth(20, 10, 10), 20);
        assert_eq!(paeth(1, 200, 100), 100);
    }
}
