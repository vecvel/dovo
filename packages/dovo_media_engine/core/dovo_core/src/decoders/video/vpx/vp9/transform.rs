//! VP9 2D inverse transform dispatch to the `dovo_vp9_*` SIMD/C kernels (section 8.7.2).

use crate::decoders::video::vpx::picture::VpxSample;
use super::constants as c;

/// # Safety
/// Caller must ensure `coef_t` and `dst` point to valid buffers for `tx_size` with `stride`.
#[allow(clippy::too_many_arguments)]
pub unsafe fn inverse_transform_add<P: VpxSample>(
    coef_t: *const i32,
    tx_size: usize,
    tx_type: usize,
    eob: usize,
    max_row: usize,
    lossless: bool,
    bit_depth: u8,
    dst: *mut P,
    stride: isize,
) {
    let max_value = (1i32 << bit_depth) - 1;
    unsafe {
        if lossless {
            P::vp9_iwht_add(coef_t, dst, stride, max_value);
            return;
        }
        let log2 = tx_size + 2;
        if eob == 1 && tx_type == c::DCT_DCT {
            let dc = *coef_t as i64;
            let a = (dc * 11585 + 8192) >> 14;
            let b = (a * 11585 + 8192) >> 14;
            let shift = (log2 + 2).min(6);
            let value = ((b + (1i64 << (shift - 1))) >> shift) as i32;
            let n = 1i32 << log2;
            P::vp9_add_dc(dst, stride, n, value, max_value);
            return;
        }
        P::vp9_itx_add(
            coef_t,
            tx_size as i32,
            tx_type as i32,
            max_row as i32,
            dst,
            stride,
            max_value,
        );
    }
}
