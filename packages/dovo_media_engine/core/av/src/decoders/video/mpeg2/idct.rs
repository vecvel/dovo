//! 8x8 inverse DCT for MPEG-1 / MPEG-2 via the shared `dovo_idct8_store` C/NEON kernel, with a
//! DC-only shortcut matching the kernel bit-for-bit.

use crate::kernels::dovo_idct8_store;

const C4: i32 = 16383;

/// Inverse-transforms `block` (raster order; `dc_only` when only the first coefficient is non-zero)
/// into `dst`: put for intra blocks, added to the prediction otherwise. Leaves `block` zeroed.
///
/// # Safety
/// `dst` must be valid for writes across 8 rows of 8 bytes separated by `stride` bytes (and reads
/// as well when `add` is true).
#[inline]
pub(crate) unsafe fn apply(
    block: &mut [i16; 64],
    dc_only: bool,
    dst: *mut u8,
    stride: usize,
    add: bool,
) {
    if dc_only {
        dc_block(block, dst, stride, add);
    } else {
        unsafe {
            dovo_idct8_store(
                block.as_mut_ptr(),
                dst,
                stride as isize,
                if add { 1 } else { 0 },
            );
        }
    }
}

/// Only the DC coefficient is non-zero: the row pass of row 0 gives one value, the column pass one
/// value for all 64 samples.
#[inline]
fn dc_block(block: &mut [i16; 64], dst: *mut u8, stride: usize, add: bool) {
    let first = (C4.wrapping_mul(block[0] as i32).wrapping_add(1024) >> 11) as i16;
    block[0] = 0;
    let v = (((C4.wrapping_mul(first.wrapping_add(32) as i32)) >> 16) as i16 >> 4) as i32;
    if add {
        for r in 0..8 {
            let line = unsafe { dst.add(r * stride) };
            for c in 0..8 {
                unsafe {
                    let p = *line.add(c) as i32;
                    *line.add(c) = (v + p).clamp(0, 255) as u8;
                }
            }
        }
    } else {
        let clamped = v.clamp(0, 255) as u8;
        for r in 0..8 {
            let line = unsafe { dst.add(r * stride) };
            unsafe {
                std::ptr::write_bytes(line, clamped, 8);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::apply;

    #[test]
    fn dc_only_matches_full_idct_store() {
        for &dc in &[-2048i16, -512, -1, 0, 1, 128, 1024, 2047] {
            for &add in &[false, true] {
                let mut dst_dc = [100u8; 64];
                let mut dst_full = [100u8; 64];
                let mut blk_dc = [0i16; 64];
                let mut blk_full = [0i16; 64];
                blk_dc[0] = dc;
                blk_full[0] = dc;
                unsafe {
                    apply(&mut blk_dc, true, dst_dc.as_mut_ptr(), 8, add);
                    apply(&mut blk_full, false, dst_full.as_mut_ptr(), 8, add);
                }
                assert_eq!(dst_dc, dst_full, "dc={dc} add={add}");
                assert_eq!(blk_dc, [0i16; 64]);
                assert_eq!(blk_full, [0i16; 64]);
            }
        }
    }
}
