//! Inverse transforms, motion compensation, and wavelet recomposition for Indeo 4 and 5.

use crate::decoders::video::classic::idct::ClassicIdct;

/// Identifier for block inverse transforms.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransformKind {
    Haar8x8,
    RowHaar8,
    ColHaar8,
    Identity8x8,
    Slant8x8,
    RowSlant8,
    ColSlant8,
    Dct8x8,
    RowDct8,
    ColDct8,
    Haar4x4,
    Slant4x4,
    Identity4x4,
    RowHaar4,
    ColHaar4,
    RowSlant4,
    ColSlant4,
    Dct4x4,
}

impl TransformKind {
    pub fn from_iv4_id(id: usize) -> Option<Self> {
        match id {
            0 => Some(Self::Haar8x8),
            1 => Some(Self::RowHaar8),
            2 => Some(Self::ColHaar8),
            3 => Some(Self::Identity8x8),
            4 => Some(Self::Slant8x8),
            5 => Some(Self::RowSlant8),
            6 => Some(Self::ColSlant8),
            7 => Some(Self::Dct8x8),
            8 => Some(Self::RowDct8),
            9 => Some(Self::ColDct8),
            10 => Some(Self::Haar4x4),
            11 => Some(Self::Slant4x4),
            12 => Some(Self::Identity4x4),
            13 => Some(Self::RowHaar4),
            14 => Some(Self::ColHaar4),
            15 => Some(Self::RowSlant4),
            16 => Some(Self::ColSlant4),
            17 => Some(Self::Dct4x4),
            _ => None,
        }
    }

    #[inline]
    pub fn block_size(self) -> usize {
        match self {
            Self::Haar8x8
            | Self::RowHaar8
            | Self::ColHaar8
            | Self::Identity8x8
            | Self::Slant8x8
            | Self::RowSlant8
            | Self::ColSlant8
            | Self::Dct8x8
            | Self::RowDct8
            | Self::ColDct8 => 8,
            _ => 4,
        }
    }

    #[inline]
    pub fn is_2d_for_iv4(self) -> bool {
        matches!(
            self,
            Self::Haar8x8
                | Self::Identity8x8
                | Self::Slant8x8
                | Self::RowSlant8
                | Self::ColSlant8
                | Self::Dct8x8
                | Self::Haar4x4
                | Self::Slant4x4
                | Self::Identity4x4
                | Self::Dct4x4
        )
    }

    #[inline]
    pub fn is_2d_for_iv5(self) -> bool {
        matches!(self, Self::Slant8x8 | Self::Slant4x4)
    }

    pub fn inverse(self, coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize, col_flags: &[u8; 8]) {
        match self {
            Self::Haar8x8 => inverse_haar_8x8(coeffs, out, offs, pitch, col_flags),
            Self::RowHaar8 => row_haar8(coeffs, out, offs, pitch),
            Self::ColHaar8 => col_haar8(coeffs, out, offs, pitch, col_flags),
            Self::Identity8x8 => put_pixels(coeffs, out, offs, pitch, 8),
            Self::Slant8x8 => inverse_slant_8x8(coeffs, out, offs, pitch, col_flags),
            Self::RowSlant8 => row_slant8(coeffs, out, offs, pitch),
            Self::ColSlant8 => col_slant8(coeffs, out, offs, pitch, col_flags),
            Self::Dct8x8 => inverse_dct_8x8(coeffs, out, offs, pitch),
            Self::RowDct8 => row_dct8(coeffs, out, offs, pitch),
            Self::ColDct8 => col_dct8(coeffs, out, offs, pitch, col_flags),
            Self::Haar4x4 => inverse_haar_4x4(coeffs, out, offs, pitch, col_flags),
            Self::Slant4x4 => inverse_slant_4x4(coeffs, out, offs, pitch, col_flags),
            Self::Identity4x4 => put_pixels(coeffs, out, offs, pitch, 4),
            Self::RowHaar4 => row_haar4(coeffs, out, offs, pitch),
            Self::ColHaar4 => col_haar4(coeffs, out, offs, pitch, col_flags),
            Self::RowSlant4 => row_slant4(coeffs, out, offs, pitch),
            Self::ColSlant4 => col_slant4(coeffs, out, offs, pitch, col_flags),
            Self::Dct4x4 => inverse_dct_4x4(coeffs, out, offs, pitch),
        }
    }

    pub fn dc_only(self, dc: i32, out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
        match self {
            Self::Haar8x8 | Self::RowHaar8 | Self::ColHaar8 | Self::Haar4x4 | Self::RowHaar4 | Self::ColHaar4 => {
                dc_fill_2d(dc >> 3, out, offs, pitch, blk_size);
            }
            Self::Slant8x8 | Self::Slant4x4 => {
                dc_fill_2d((dc + 1) >> 1, out, offs, pitch, blk_size);
            }
            Self::RowSlant8 | Self::RowSlant4 => {
                dc_fill_row((dc + 1) >> 1, out, offs, pitch, blk_size);
            }
            Self::ColSlant8 | Self::ColSlant4 => {
                dc_fill_col((dc + 1) >> 1, out, offs, pitch, blk_size);
            }
            Self::Identity8x8 | Self::Identity4x4 => {
                dc_fill_pixel(dc, out, offs, pitch, blk_size);
            }
            Self::Dct8x8 => {
                dc_fill_2d(dc >> 3, out, offs, pitch, 8);
            }
            Self::Dct4x4 => {
                dc_fill_2d(dc >> 2, out, offs, pitch, 4);
            }
            Self::RowDct8 => {
                dc_fill_row(dc >> 3, out, offs, pitch, 8);
            }
            Self::ColDct8 => {
                dc_fill_col(dc >> 3, out, offs, pitch, 8);
            }
        }
    }
}

#[inline]
fn clamp_i16(v: i32) -> i16 {
    v.clamp(i16::MIN as i32, i16::MAX as i32) as i16
}

#[inline]
fn clamp_u8(v: i32) -> u8 {
    v.clamp(0, 255) as u8
}

#[inline]
fn dc_fill_2d(val: i32, out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
    let v = clamp_i16(val);
    for y in 0..blk_size {
        let row = offs + y * pitch;
        out[row..row + blk_size].fill(v);
    }
}

#[inline]
fn dc_fill_row(val: i32, out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
    let v = clamp_i16(val);
    out[offs..offs + blk_size].fill(v);
    for y in 1..blk_size {
        let row = offs + y * pitch;
        out[row..row + blk_size].fill(0);
    }
}

#[inline]
fn dc_fill_col(val: i32, out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
    let v = clamp_i16(val);
    for y in 0..blk_size {
        let row = offs + y * pitch;
        out[row] = v;
        out[row + 1..row + blk_size].fill(0);
    }
}

#[inline]
fn dc_fill_pixel(val: i32, out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
    out[offs] = clamp_i16(val);
    out[offs + 1..offs + blk_size].fill(0);
    for y in 1..blk_size {
        let row = offs + y * pitch;
        out[row..row + blk_size].fill(0);
    }
}

fn put_pixels(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize, blk_size: usize) {
    for y in 0..blk_size {
        let src = y * blk_size;
        let dst = offs + y * pitch;
        for x in 0..blk_size {
            out[dst + x] = clamp_i16(coeffs[src + x]);
        }
    }
}

// --- Slant transforms ---

#[inline]
fn slant_bfly(a: i32, b: i32) -> (i32, i32) {
    (a.wrapping_add(b), a.wrapping_sub(b))
}

#[inline]
fn slant_ireflect(a: i32, b: i32) -> (i32, i32) {
    let o1 = ((a.wrapping_add(b.wrapping_mul(2)).wrapping_add(2)) >> 2).wrapping_add(a);
    let o2 = ((a.wrapping_mul(2).wrapping_sub(b).wrapping_add(2)) >> 2).wrapping_sub(b);
    (o1, o2)
}

#[inline]
fn slant_part4(a: i32, b: i32) -> (i32, i32) {
    let o1 = b.wrapping_add((a.wrapping_mul(4).wrapping_sub(b).wrapping_add(4)) >> 3);
    let o2 = a.wrapping_add(((-a).wrapping_sub(b.wrapping_mul(4)).wrapping_add(4)) >> 3);
    (o1, o2)
}

#[inline]
fn inv_slant8_1d(s: [i32; 8]) -> [i32; 8] {
    let (s1, s4, s8, s5, s2, s6, s3, s7) = (s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]);
    let (t4, t5) = slant_part4(s4, s5);
    let (t1, t5) = slant_bfly(s1, t5);
    let (t2, t6) = slant_bfly(s2, s6);
    let (t7, t3) = slant_bfly(s7, s3);
    let (t4, t8) = slant_bfly(t4, s8);

    let (t1, t2) = slant_bfly(t1, t2);
    let (t4, t3) = slant_ireflect(t4, t3);
    let (t5, t6) = slant_bfly(t5, t6);
    let (t8, t7) = slant_ireflect(t8, t7);

    let (t1, t4) = slant_bfly(t1, t4);
    let (t2, t3) = slant_bfly(t2, t3);
    let (t5, t8) = slant_bfly(t5, t8);
    let (t6, t7) = slant_bfly(t6, t7);
    [t1, t2, t3, t4, t5, t6, t7, t8]
}

#[inline]
fn inv_slant4_1d(s: [i32; 4]) -> [i32; 4] {
    let (s1, s4, s2, s3) = (s[0], s[1], s[2], s[3]);
    let (t1, t2) = slant_bfly(s1, s2);
    let (t4, t3) = slant_ireflect(s4, s3);
    let (t1, t4) = slant_bfly(t1, t4);
    let (t2, t3) = slant_bfly(t2, t3);
    [t1, t2, t3, t4]
}

fn inverse_slant_8x8(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    let mut tmp = [0i32; 64];
    for c in 0..8 {
        if col_flags[c] != 0 {
            let col = inv_slant8_1d([
                coeffs[c],
                coeffs[8 + c],
                coeffs[16 + c],
                coeffs[24 + c],
                coeffs[32 + c],
                coeffs[40 + c],
                coeffs[48 + c],
                coeffs[56 + c],
            ]);
            for r in 0..8 {
                tmp[r * 8 + c] = col[r];
            }
        }
    }
    for r in 0..8 {
        let row = &tmp[r * 8..r * 8 + 8];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 8].fill(0);
        } else {
            let res = inv_slant8_1d([
                row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7],
            ]);
            for c in 0..8 {
                out[dst + c] = clamp_i16((res[c].wrapping_add(1)) >> 1);
            }
        }
    }
}

fn row_slant8(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    for r in 0..8 {
        let row = &coeffs[r * 8..r * 8 + 8];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 8].fill(0);
        } else {
            let res = inv_slant8_1d([
                row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7],
            ]);
            for c in 0..8 {
                out[dst + c] = clamp_i16((res[c].wrapping_add(1)) >> 1);
            }
        }
    }
}

fn col_slant8(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    for c in 0..8 {
        if col_flags[c] != 0 {
            let res = inv_slant8_1d([
                coeffs[c],
                coeffs[8 + c],
                coeffs[16 + c],
                coeffs[24 + c],
                coeffs[32 + c],
                coeffs[40 + c],
                coeffs[48 + c],
                coeffs[56 + c],
            ]);
            for r in 0..8 {
                out[offs + r * pitch + c] = clamp_i16((res[r].wrapping_add(1)) >> 1);
            }
        } else {
            for r in 0..8 {
                out[offs + r * pitch + c] = 0;
            }
        }
    }
}

fn inverse_slant_4x4(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    let mut tmp = [0i32; 16];
    for c in 0..4 {
        if col_flags[c] != 0 {
            let col = inv_slant4_1d([coeffs[c], coeffs[4 + c], coeffs[8 + c], coeffs[12 + c]]);
            for r in 0..4 {
                tmp[r * 4 + c] = col[r];
            }
        }
    }
    for r in 0..4 {
        let row = &tmp[r * 4..r * 4 + 4];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 4].fill(0);
        } else {
            let res = inv_slant4_1d([row[0], row[1], row[2], row[3]]);
            for c in 0..4 {
                out[dst + c] = clamp_i16((res[c].wrapping_add(1)) >> 1);
            }
        }
    }
}

fn row_slant4(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    for r in 0..4 {
        let row = &coeffs[r * 4..r * 4 + 4];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 4].fill(0);
        } else {
            let res = inv_slant4_1d([row[0], row[1], row[2], row[3]]);
            for c in 0..4 {
                out[dst + c] = clamp_i16((res[c].wrapping_add(1)) >> 1);
            }
        }
    }
}

fn col_slant4(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    for c in 0..4 {
        if col_flags[c] != 0 {
            let res = inv_slant4_1d([coeffs[c], coeffs[4 + c], coeffs[8 + c], coeffs[12 + c]]);
            for r in 0..4 {
                out[offs + r * pitch + c] = clamp_i16((res[r].wrapping_add(1)) >> 1);
            }
        } else {
            for r in 0..4 {
                out[offs + r * pitch + c] = 0;
            }
        }
    }
}

// --- Haar transforms ---

#[inline]
fn haar_bfly(a: i32, b: i32) -> (i32, i32) {
    (a.wrapping_add(b) >> 1, a.wrapping_sub(b) >> 1)
}

#[inline]
fn inv_haar8_1d(s: [i32; 8]) -> [i32; 8] {
    let (s1, s5, s3, s7, s2, s4, s6, s8) = (s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]);
    let (t1, t5) = haar_bfly(s1.wrapping_mul(2), s5.wrapping_mul(2));
    let (t1, t3) = haar_bfly(t1, s3);
    let (t5, t7) = haar_bfly(t5, s7);
    let (t1, t2) = haar_bfly(t1, s2);
    let (t3, t4) = haar_bfly(t3, s4);
    let (t5, t6) = haar_bfly(t5, s6);
    let (t7, t8) = haar_bfly(t7, s8);
    [t1, t2, t3, t4, t5, t6, t7, t8]
}

#[inline]
fn inv_haar4_1d(s: [i32; 4]) -> [i32; 4] {
    let (s1, s3, s5, s7) = (s[0], s[1], s[2], s[3]);
    let (t0, t1) = haar_bfly(s1, s3);
    let (d1, d2) = haar_bfly(t0, s5);
    let (d3, d4) = haar_bfly(t1, s7);
    [d1, d2, d3, d4]
}

fn inverse_haar_8x8(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    let mut tmp = [0i32; 64];
    for c in 0..8 {
        if col_flags[c] != 0 {
            let shift = if (c & 4) == 0 { 1 } else { 0 };
            let col = inv_haar8_1d([
                coeffs[c] << shift,
                coeffs[8 + c] << shift,
                coeffs[16 + c] << shift,
                coeffs[24 + c] << shift,
                coeffs[32 + c],
                coeffs[40 + c],
                coeffs[48 + c],
                coeffs[56 + c],
            ]);
            for r in 0..8 {
                tmp[r * 8 + c] = col[r];
            }
        }
    }
    for r in 0..8 {
        let row = &tmp[r * 8..r * 8 + 8];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 8].fill(0);
        } else {
            let res = inv_haar8_1d([
                row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7],
            ]);
            for c in 0..8 {
                out[dst + c] = clamp_i16(res[c]);
            }
        }
    }
}

fn row_haar8(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    for r in 0..8 {
        let row = &coeffs[r * 8..r * 8 + 8];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 8].fill(0);
        } else {
            let res = inv_haar8_1d([
                row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7],
            ]);
            for c in 0..8 {
                out[dst + c] = clamp_i16(res[c]);
            }
        }
    }
}

fn col_haar8(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    for c in 0..8 {
        if col_flags[c] != 0 {
            let res = inv_haar8_1d([
                coeffs[c],
                coeffs[8 + c],
                coeffs[16 + c],
                coeffs[24 + c],
                coeffs[32 + c],
                coeffs[40 + c],
                coeffs[48 + c],
                coeffs[56 + c],
            ]);
            for r in 0..8 {
                out[offs + r * pitch + c] = clamp_i16(res[r]);
            }
        } else {
            for r in 0..8 {
                out[offs + r * pitch + c] = 0;
            }
        }
    }
}

fn inverse_haar_4x4(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    let mut tmp = [0i32; 16];
    for c in 0..4 {
        if col_flags[c] != 0 {
            let shift = if (c & 2) == 0 { 1 } else { 0 };
            let col = inv_haar4_1d([
                coeffs[c] << shift,
                coeffs[4 + c] << shift,
                coeffs[8 + c],
                coeffs[12 + c],
            ]);
            for r in 0..4 {
                tmp[r * 4 + c] = col[r];
            }
        }
    }
    for r in 0..4 {
        let row = &tmp[r * 4..r * 4 + 4];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 4].fill(0);
        } else {
            let res = inv_haar4_1d([row[0], row[1], row[2], row[3]]);
            for c in 0..4 {
                out[dst + c] = clamp_i16(res[c]);
            }
        }
    }
}

fn row_haar4(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    for r in 0..4 {
        let row = &coeffs[r * 4..r * 4 + 4];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 4].fill(0);
        } else {
            let res = inv_haar4_1d([row[0], row[1], row[2], row[3]]);
            for c in 0..4 {
                out[dst + c] = clamp_i16(res[c]);
            }
        }
    }
}

fn col_haar4(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    for c in 0..4 {
        if col_flags[c] != 0 {
            let res = inv_haar4_1d([coeffs[c], coeffs[4 + c], coeffs[8 + c], coeffs[12 + c]]);
            for r in 0..4 {
                out[offs + r * pitch + c] = clamp_i16(res[r]);
            }
        } else {
            for r in 0..4 {
                out[offs + r * pitch + c] = 0;
            }
        }
    }
}

// --- DCT transforms ---

fn inverse_dct_8x8(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    let mut block = [0i32; 64];
    ClassicIdct::inverse_8x8(coeffs, &mut block);
    for r in 0..8 {
        let dst = offs + r * pitch;
        for c in 0..8 {
            out[dst + c] = clamp_i16(block[r * 8 + c]);
        }
    }
}

fn idct_1d_8(input: [i32; 8]) -> [i32; 8] {
    let inv_sqrt2 = std::f64::consts::FRAC_1_SQRT_2;
    let mut res = [0i32; 8];
    for (x, slot) in res.iter_mut().enumerate() {
        let mut sum = 0.0f64;
        for (u, &v) in input.iter().enumerate() {
            if v != 0 {
                let c = if u == 0 { inv_sqrt2 } else { 1.0 };
                sum += v as f64 * c * 0.5 * (((2 * x + 1) * u) as f64 * std::f64::consts::PI / 16.0).cos();
            }
        }
        *slot = (sum * inv_sqrt2 * 0.5).round() as i32;
    }
    res
}

fn row_dct8(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    for r in 0..8 {
        let row = &coeffs[r * 8..r * 8 + 8];
        let dst = offs + r * pitch;
        if row.iter().all(|&v| v == 0) {
            out[dst..dst + 8].fill(0);
        } else {
            let res = idct_1d_8([
                row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7],
            ]);
            for c in 0..8 {
                out[dst + c] = clamp_i16(res[c]);
            }
        }
    }
}

fn col_dct8(
    coeffs: &[i32; 64],
    out: &mut [i16],
    offs: usize,
    pitch: usize,
    col_flags: &[u8; 8],
) {
    for c in 0..8 {
        if col_flags[c] != 0 {
            let res = idct_1d_8([
                coeffs[c],
                coeffs[8 + c],
                coeffs[16 + c],
                coeffs[24 + c],
                coeffs[32 + c],
                coeffs[40 + c],
                coeffs[48 + c],
                coeffs[56 + c],
            ]);
            for r in 0..8 {
                out[offs + r * pitch + c] = clamp_i16(res[r]);
            }
        } else {
            for r in 0..8 {
                out[offs + r * pitch + c] = 0;
            }
        }
    }
}

fn inverse_dct_4x4(coeffs: &[i32; 64], out: &mut [i16], offs: usize, pitch: usize) {
    let inv_sqrt2 = std::f64::consts::FRAC_1_SQRT_2;
    let mut rows = [0.0f64; 16];
    for r in 0..4 {
        for x in 0..4 {
            let mut sum = 0.0f64;
            for u in 0..4 {
                let v = coeffs[r * 4 + u];
                if v != 0 {
                    let c = if u == 0 { inv_sqrt2 } else { 1.0 };
                    sum += v as f64 * c * 0.5 * (((2 * x + 1) * u) as f64 * std::f64::consts::PI / 8.0).cos();
                }
            }
            rows[r * 4 + x] = sum;
        }
    }
    for x in 0..4 {
        for y in 0..4 {
            let mut sum = 0.0f64;
            for v in 0..4 {
                let c = if v == 0 { inv_sqrt2 } else { 1.0 };
                sum += rows[v * 4 + x] * c * 0.5 * (((2 * y + 1) * v) as f64 * std::f64::consts::PI / 8.0).cos();
            }
            out[offs + y * pitch + x] = clamp_i16(sum.round() as i32);
        }
    }
}

// --- Motion compensation ---

#[inline]
fn mc_sample(ref_buf: &[i16], idx: usize, pitch: usize, mc_type: u8) -> i32 {
    match mc_type {
        0 => ref_buf[idx] as i32,
        1 => (ref_buf[idx] as i32 + ref_buf[idx + 1] as i32) >> 1,
        2 => (ref_buf[idx] as i32 + ref_buf[idx + pitch] as i32) >> 1,
        _ => {
            (ref_buf[idx] as i32
                + ref_buf[idx + 1] as i32
                + ref_buf[idx + pitch] as i32
                + ref_buf[idx + pitch + 1] as i32)
                >> 2
        }
    }
}

/// Reference plane window for motion compensation.
#[derive(Clone, Copy)]
pub struct McRef<'a> {
    pub buf: &'a [i16],
    pub offs: usize,
    pub mc_type: u8,
}

/// Single-reference motion compensation (either overwrite or add to residual).
pub fn mc_single(
    buf: &mut [i16],
    dst_offs: usize,
    src: McRef<'_>,
    pitch: usize,
    blk_size: usize,
    add_delta: bool,
) {
    for y in 0..blk_size {
        let d_row = dst_offs + y * pitch;
        let r_row = src.offs + y * pitch;
        for x in 0..blk_size {
            let pred = mc_sample(src.buf, r_row + x, pitch, src.mc_type);
            if add_delta {
                buf[d_row + x] = clamp_i16(buf[d_row + x] as i32 + pred);
            } else {
                buf[d_row + x] = clamp_i16(pred);
            }
        }
    }
}

/// Bidirectional averaged motion compensation (either overwrite or add to residual).
pub fn mc_avg(
    buf: &mut [i16],
    dst_offs: usize,
    src1: McRef<'_>,
    src2: McRef<'_>,
    pitch: usize,
    blk_size: usize,
    add_delta: bool,
) {
    for y in 0..blk_size {
        let d_row = dst_offs + y * pitch;
        let r1_row = src1.offs + y * pitch;
        let r2_row = src2.offs + y * pitch;
        for x in 0..blk_size {
            let p1 = mc_sample(src1.buf, r1_row + x, pitch, src1.mc_type);
            let p2 = mc_sample(src2.buf, r2_row + x, pitch, src2.mc_type);
            let avg = (p1 + p2) >> 1;
            if add_delta {
                buf[d_row + x] = clamp_i16(buf[d_row + x] as i32 + avg);
            } else {
                buf[d_row + x] = clamp_i16(avg);
            }
        }
    }
}

// --- Plane output & wavelet recomposition ---

/// Copies a single-band 16-bit signed plane to an 8-bit plane with +128 bias and clamping.
pub fn output_plane(src: &[i16], pitch: usize, width: usize, height: usize, dst: &mut [u8]) {
    for y in 0..height {
        let s_row = &src[y * pitch..y * pitch + width];
        let d_row = &mut dst[y * width..y * width + width];
        for (d, &s) in d_row.iter_mut().zip(s_row.iter()) {
            *d = clamp_u8(s as i32 + 128);
        }
    }
}

/// Indeo 4 Haar 4-band wavelet recomposition into an 8-bit plane.
pub fn recompose_haar(
    bands: [&[i16]; 4],
    pitch: usize,
    width: usize,
    height: usize,
    dst: &mut [u8],
) {
    let [b0_buf, b1_buf, b2_buf, b3_buf] = bands;
    let mut row_off = 0usize;
    let mut y = 0usize;
    while y < height {
        let has_y1 = y + 1 < height;
        let mut x = 0usize;
        let mut idx = 0usize;
        while x < width {
            let b0 = b0_buf[row_off + idx] as i32;
            let b1 = b1_buf[row_off + idx] as i32;
            let b2 = b2_buf[row_off + idx] as i32;
            let b3 = b3_buf[row_off + idx] as i32;

            let p0 = ((b0 + b1 + b2 + b3 + 2) >> 2) + 128;
            let p1 = ((b0 + b1 - b2 - b3 + 2) >> 2) + 128;
            let p2 = ((b0 - b1 + b2 - b3 + 2) >> 2) + 128;
            let p3 = ((b0 - b1 - b2 + b3 + 2) >> 2) + 128;

            dst[y * width + x] = clamp_u8(p0);
            if x + 1 < width {
                dst[y * width + x + 1] = clamp_u8(p1);
            }
            if has_y1 {
                dst[(y + 1) * width + x] = clamp_u8(p2);
                if x + 1 < width {
                    dst[(y + 1) * width + x + 1] = clamp_u8(p3);
                }
            }

            x += 2;
            idx += 1;
        }
        y += 2;
        row_off += pitch;
    }
}

/// Indeo 5 5/3 4-band wavelet recomposition into an 8-bit plane.
pub fn recompose_53(
    bands: [&[i16]; 4],
    pitch: usize,
    width: usize,
    height: usize,
    dst: &mut [u8],
) {
    let [b0_buf, b1_buf, b2_buf, b3_buf] = bands;
    let mut cur_row = 0usize;
    let mut y = 0usize;
    while y < height {
        let prev_row = if y == 0 { 0 } else { cur_row - pitch };
        let next_row = if y + 2 >= height { cur_row } else { cur_row + pitch };
        let has_y1 = y + 1 < height;

        let mut b0_1 = b0_buf[cur_row] as i32;
        let mut b0_2 = b0_buf[next_row] as i32;

        let mut b1_1 = b1_buf[prev_row] as i32;
        let mut b1_2 = b1_buf[cur_row] as i32;
        let mut b1_3 = b1_1 - b1_2 * 6 + b1_buf[next_row] as i32;

        let mut b2_2 = b2_buf[cur_row] as i32;
        let mut b2_3 = b2_2;
        let mut b2_5 = b2_buf[next_row] as i32;
        let mut b2_6 = b2_5;

        let mut b3_2 = b3_buf[prev_row] as i32;
        let mut b3_3 = b3_2;
        let mut b3_5 = b3_buf[cur_row] as i32;
        let mut b3_6 = b3_5;
        let mut b3_8 = b3_2 - b3_5 * 6 + b3_buf[next_row] as i32;
        let mut b3_9 = b3_8;

        let mut x = 0usize;
        let mut idx = 0usize;
        while x < width {
            let x_next = if x + 2 >= width { idx } else { idx + 1 };

            let b2_1 = b2_2;
            b2_2 = b2_3;
            let b2_4 = b2_5;
            b2_5 = b2_6;

            let b3_1 = b3_2;
            b3_2 = b3_3;
            let b3_4 = b3_5;
            b3_5 = b3_6;
            let b3_7 = b3_8;
            b3_8 = b3_9;

            // LL band
            let tmp0 = b0_1;
            let tmp2 = b0_2;
            b0_1 = b0_buf[cur_row + x_next] as i32;
            b0_2 = b0_buf[next_row + x_next] as i32;
            let tmp1 = tmp0 + b0_1;

            let mut p0 = tmp0 * 16;
            let mut p1 = tmp1 * 8;
            let mut p2 = (tmp0 + tmp2) * 8;
            let mut p3 = (tmp1 + tmp2 + b0_2) * 4;

            // HL band
            let tmp0 = b1_2;
            let tmp1 = b1_1;
            b1_2 = b1_buf[cur_row + x_next] as i32;
            b1_1 = b1_buf[prev_row + x_next] as i32;
            let tmp2 = tmp1 - tmp0 * 6 + b1_3;
            b1_3 = b1_1 - b1_2 * 6 + b1_buf[next_row + x_next] as i32;

            p0 += (tmp0 + tmp1) * 8;
            p1 += (tmp0 + tmp1 + b1_1 + b1_2) * 4;
            p2 += tmp2 * 4;
            p3 += (tmp2 + b1_3) * 2;

            // LH band
            b2_3 = b2_buf[cur_row + x_next] as i32;
            b2_6 = b2_buf[next_row + x_next] as i32;
            let tmp0 = b2_1 + b2_2;
            let tmp1 = b2_1 - b2_2 * 6 + b2_3;

            p0 += tmp0 * 8;
            p1 += tmp1 * 4;
            p2 += (tmp0 + b2_4 + b2_5) * 4;
            p3 += (tmp1 + b2_4 - b2_5 * 6 + b2_6) * 2;

            // HH band
            b3_6 = b3_buf[cur_row + x_next] as i32;
            b3_3 = b3_buf[prev_row + x_next] as i32;
            let tmp0 = b3_1 + b3_4;
            let tmp1 = b3_2 + b3_5;
            let tmp2 = b3_3 + b3_6;
            b3_9 = b3_3 - b3_6 * 6 + b3_buf[next_row + x_next] as i32;

            p0 += (tmp0 + tmp1) * 4;
            p1 += (tmp0 - tmp1 * 6 + tmp2) * 2;
            p2 += (b3_7 + b3_8) * 2;
            p3 += b3_7 - b3_8 * 6 + b3_9;

            dst[y * width + x] = clamp_u8((p0 >> 6) + 128);
            if x + 1 < width {
                dst[y * width + x + 1] = clamp_u8((p1 >> 6) + 128);
            }
            if has_y1 {
                dst[(y + 1) * width + x] = clamp_u8((p2 >> 6) + 128);
                if x + 1 < width {
                    dst[(y + 1) * width + x + 1] = clamp_u8((p3 >> 6) + 128);
                }
            }

            x += 2;
            idx += 1;
        }
        y += 2;
        cur_row += pitch;
    }
}
