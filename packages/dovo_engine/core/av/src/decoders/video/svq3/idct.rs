//! SVQ3 4x4 integer inverse transforms, 4x4 intra-16x16 luma DC transform, and 2x2 chroma DC
//! Hadamard transform.

use super::tables::DEQUANT_COEFF;

/// Inverse-transforms and dequantizes the 16 DC coefficients of an `I_16x16` macroblock into the
/// DC slot (`[16 * k]`) of each of the 16 luma 4x4 residual blocks in `output`.
pub(crate) fn luma_dc_dequant_idct(output: &mut [i16], input: &[i16; 16], qp: usize) {
    const X_OFFSET: [usize; 4] = [0, 16, 64, 80];
    let qmul = DEQUANT_COEFF[qp];
    let mut temp = [0i32; 16];

    for i in 0..4 {
        let i0 = input[4 * i] as i32;
        let i1 = input[4 * i + 1] as i32;
        let i2 = input[4 * i + 2] as i32;
        let i3 = input[4 * i + 3] as i32;

        let z0 = 13 * (i0 + i2);
        let z1 = 13 * (i0 - i2);
        let z2 = 7 * i1 - 17 * i3;
        let z3 = 17 * i1 + 7 * i3;

        temp[4 * i] = z0 + z3;
        temp[4 * i + 1] = z1 + z2;
        temp[4 * i + 2] = z1 - z2;
        temp[4 * i + 3] = z0 - z3;
    }

    for i in 0..4 {
        let offset = X_OFFSET[i];
        let t0 = temp[i];
        let t1 = temp[4 + i];
        let t2 = temp[8 + i];
        let t3 = temp[12 + i];

        let z0 = 13 * (t0 + t2);
        let z1 = 13 * (t0 - t2);
        let z2 = 7 * t1 - 17 * t3;
        let z3 = 17 * t1 + 7 * t3;

        let scale = |v: i32| -> i16 {
            (((v as u32).wrapping_mul(qmul).wrapping_add(0x80000)) as i32 >> 20) as i16
        };
        output[offset] = scale(z0 + z3);
        output[32 + offset] = scale(z1 + z2);
        output[128 + offset] = scale(z1 - z2);
        output[160 + offset] = scale(z0 - z3);
    }
}

/// Inverse-transforms and dequantizes a 4x4 chroma DC block in-place (`[0, 16, 32, 48]`).
pub(crate) fn chroma_dc_dequant_idct(block: &mut [i16]) {
    const QMUL: u32 = 1024;
    let a0 = block[0] as i32 as u32;
    let b0 = block[16] as i32 as u32;
    let c0 = block[32] as i32 as u32;
    let d0 = block[48] as i32 as u32;

    let e = a0.wrapping_sub(b0);
    let a = a0.wrapping_add(b0);
    let b = c0.wrapping_sub(d0);
    let c = c0.wrapping_add(d0);

    block[0] = ((a.wrapping_add(c).wrapping_mul(QMUL) as i32) >> 7) as i16;
    block[16] = ((e.wrapping_add(b).wrapping_mul(QMUL) as i32) >> 7) as i16;
    block[32] = ((a.wrapping_sub(c).wrapping_mul(QMUL) as i32) >> 7) as i16;
    block[48] = ((e.wrapping_sub(b).wrapping_mul(QMUL) as i32) >> 7) as i16;
}

/// Adds the 4x4 SVQ3 inverse DCT residual to `dst[dst_base..]` and clears `block[..16]`.
///
/// `dc_mode`: `0` = standard AC+DC block, `1` = `I_16x16` luma block (pre-scaled DC in `block[0]`),
/// `2` = chroma block (Hadamard-scaled DC in `block[0]`).
pub(crate) fn add_idct(
    dst: &mut [u8],
    dst_base: usize,
    stride: usize,
    block: &mut [i16],
    qp: usize,
    dc_mode: u8,
) {
    let qmul = DEQUANT_COEFF[qp];
    let dc: u32 = match dc_mode {
        0 => 0,
        1 => {
            let v = 13u32
                .wrapping_mul(13)
                .wrapping_mul(1538u32.wrapping_mul(block[0] as i32 as u32));
            block[0] = 0;
            v
        }
        _ => {
            let scaled = (qmul as i32).wrapping_mul(block[0] as i32 >> 3) / 2;
            let v = (13i32 * 13).wrapping_mul(scaled) as u32;
            block[0] = 0;
            v
        }
    };

    for i in 0..4 {
        let b0 = block[4 * i] as i32;
        let b1 = block[4 * i + 1] as i32;
        let b2 = block[4 * i + 2] as i32;
        let b3 = block[4 * i + 3] as i32;

        let z0 = 13 * (b0 + b2);
        let z1 = 13 * (b0 - b2);
        let z2 = 7 * b1 - 17 * b3;
        let z3 = 17 * b1 + 7 * b3;

        block[4 * i] = (z0 + z3) as i16;
        block[4 * i + 1] = (z1 + z2) as i16;
        block[4 * i + 2] = (z1 - z2) as i16;
        block[4 * i + 3] = (z0 - z3) as i16;
    }

    let rr = dc.wrapping_add(0x80000);
    for i in 0..4 {
        let b0 = block[i] as i32;
        let b1 = block[i + 4] as i32;
        let b2 = block[i + 8] as i32;
        let b3 = block[i + 12] as i32;

        let z0 = (13 * (b0 + b2)) as u32;
        let z1 = (13 * (b0 - b2)) as u32;
        let z2 = (7 * b1 - 17 * b3) as u32;
        let z3 = (17 * b1 + 7 * b3) as u32;

        let vals = [
            z0.wrapping_add(z3),
            z1.wrapping_add(z2),
            z1.wrapping_sub(z2),
            z0.wrapping_sub(z3),
        ];
        for (row, &val) in vals.iter().enumerate() {
            let idx = dst_base + row * stride + i;
            let delta = (val.wrapping_mul(qmul).wrapping_add(rr) as i32) >> 20;
            dst[idx] = (dst[idx] as i32 + delta).clamp(0, 255) as u8;
        }
    }

    block[..16].fill(0);
}
