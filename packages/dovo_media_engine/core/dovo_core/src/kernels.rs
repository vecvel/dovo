//! The C SIMD kernels (../../kernels, built into this library by build.rs): bindings for the
//! ones the Rust decoders call.

unsafe extern "C" {
    /// The inverse transform of an 8x8 block (raster order) in place; the results are residuals
    /// (-2048...2047) to put or add with clamping.
    pub fn dovo_idct8(block: *mut i16);
}

/// The 8x8 inverse DCT shared by the MPEG-family decoders, in place.
#[inline]
pub fn idct8(block: &mut [i16; 64]) {
    unsafe { dovo_idct8(block.as_mut_ptr()) }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_dc_block_comes_back_flat() {
        let mut block = [0i16; 64];
        block[0] = 64;
        super::idct8(&mut block);
        assert!(block.iter().all(|&v| v == block[0]) && block[0] != 0);
    }
}
