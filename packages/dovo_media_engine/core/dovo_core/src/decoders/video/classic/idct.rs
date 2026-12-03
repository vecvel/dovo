//! Inverse DCTs shared by the classic and pro video decoders: the 8x8 transform (DV, DNxHD/HR
//! at 8 to 12 bits) and DV's 2-4-8 transform for field-coded blocks.
//!
//! Coefficients follow MPEG normalization (a DC of `8 * v` produces `v`), executed separably in
//! single precision from precomputed cosine tables and rounded to the nearest integer.

use std::sync::LazyLock;

static BASIS8: LazyLock<[f32; 64]> = LazyLock::new(|| {
    let mut table = [0.0f32; 64];
    let inv_sqrt2 = std::f64::consts::FRAC_1_SQRT_2;
    for (i, slot) in table.iter_mut().enumerate() {
        let u = i / 8;
        let x = i % 8;
        let c = if u == 0 { inv_sqrt2 } else { 1.0 };
        *slot = (c / 2.0 * (((2 * x + 1) * u) as f64 * std::f64::consts::PI / 16.0).cos()) as f32;
    }
    table
});

static BASIS4: LazyLock<[f32; 16]> = LazyLock::new(|| {
    let mut table = [0.0f32; 16];
    let sqrt2 = std::f64::consts::SQRT_2;
    for (i, slot) in table.iter_mut().enumerate() {
        let k = i / 4;
        let n = i % 4;
        let c = if k == 0 {
            1.0
        } else {
            sqrt2 * (((2 * n + 1) * k) as f64 * std::f64::consts::PI / 8.0).cos()
        };
        *slot = (c / (2.0 * sqrt2)) as f32;
    }
    table
});

pub struct ClassicIdct;

impl ClassicIdct {
    /// Computes the unclamped 8x8 inverse DCT of `block` (raster order) into `out`.
    pub fn inverse_8x8(block: &[i32; 64], out: &mut [i32; 64]) {
        let b = &*BASIS8;
        let mut rows = [0.0f32; 64];
        for r in 0..8 {
            let row_slice = &block[r * 8..(r + 1) * 8];
            if !row_slice.iter().any(|&v| v != 0) {
                continue;
            }
            for x in 0..8 {
                let mut s = 0.0f32;
                for (u, &coeff) in row_slice.iter().enumerate() {
                    s += coeff as f32 * b[u * 8 + x];
                }
                rows[r * 8 + x] = s;
            }
        }
        for x in 0..8 {
            for y in 0..8 {
                let mut s = 0.0f32;
                for v in 0..8 {
                    s += rows[v * 8 + x] * b[v * 8 + y];
                }
                out[y * 8 + x] = s.round() as i32;
            }
        }
    }

    /// Computes DV's 2-4-8 inverse transform: rows `2k` and `2k + 1` carry the sum and difference
    /// of the two fields' vertical frequency `k`, and output lines interleave the two fields.
    pub fn inverse_248(block: &[i32; 64], out: &mut [i32; 64]) {
        let b = &*BASIS8;
        let c = &*BASIS4;
        let mut rows = [0.0f32; 64];
        for k in 0..4 {
            let row_a = &block[2 * k * 8..(2 * k + 1) * 8];
            let row_d = &block[(2 * k + 1) * 8..(2 * k + 2) * 8];
            for x in 0..8 {
                let mut sum = 0.0f32;
                let mut diff = 0.0f32;
                for u in 0..8 {
                    let a = row_a[u] as f32;
                    let d = row_d[u] as f32;
                    let bu = b[u * 8 + x];
                    sum += (a + d) * bu;
                    diff += (a - d) * bu;
                }
                rows[2 * k * 8 + x] = sum;
                rows[(2 * k + 1) * 8 + x] = diff;
            }
        }
        for field in 0..2 {
            for x in 0..8 {
                for n in 0..4 {
                    let mut s = 0.0f32;
                    for k in 0..4 {
                        s += rows[(2 * k + field) * 8 + x] * c[k * 4 + n];
                    }
                    out[(2 * n + field) * 8 + x] = s.round() as i32;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dc_only_8x8_and_248_produce_uniform_block() {
        let mut block = [0i32; 64];
        block[0] = 8 * 42;
        let mut out8 = [0i32; 64];
        ClassicIdct::inverse_8x8(&block, &mut out8);
        assert!(out8.iter().all(|&v| v == 42));

        let mut out248 = [0i32; 64];
        ClassicIdct::inverse_248(&block, &mut out248);
        assert!(out248.iter().all(|&v| v == 42));
    }
}
