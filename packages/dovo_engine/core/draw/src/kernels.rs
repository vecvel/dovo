//! The C SIMD kernels (../../kernels/draw, built by build.rs) behind safe calls. Each gives
//! exactly what the Rust scalar path beside it gives; the tests compare them on random input.

unsafe extern "C" {
    fn dovo_draw_over8(src: *const u8, src_pre: i32, dst: *mut u8, dst_channels: i32, dst_pre: i32, n: usize, opacity: f32);
}

/// 8-bit pixels of `src` (4 samples, alpha last; premultiplied when `src_pre`) composited
/// source-over onto `dst` (3 samples without alpha or 4 with alpha last, by `dst_channels`;
/// premultiplied when `dst_pre`), colours in the same order, the source scaled by `opacity`;
/// as many pixels as `src` holds.
#[inline]
pub fn over8(src: &[u8], src_pre: bool, dst: &mut [u8], dst_channels: usize, dst_pre: bool, opacity: f32) {
    let n = src.len() / 4;
    assert!((dst_channels == 3 || dst_channels == 4) && dst.len() >= n * dst_channels, "rows of the same width");
    // SAFETY: the kernel reads `n` pixels of `src` and reads and writes `n` of `dst`, checked above.
    unsafe { dovo_draw_over8(src.as_ptr(), src_pre as i32, dst.as_mut_ptr(), dst_channels as i32, dst_pre as i32, n, opacity) }
}
