//! The C SIMD kernels (../../kernels, built into this library by build.rs): bindings for the
//! ones the Rust decoders call.

/// Constant DCT and modulation tables passed into the DTS synthesis C kernels.
#[repr(C)]
pub struct DovoDtsTables {
    pub dct_a: *const i32,
    pub dct_b: *const i32,
    pub mod32a: *const i32,
    pub mod32b: *const i32,
    pub mod32c: *const i32,
    pub mod64a: *const i32,
    pub mod64b: *const i32,
    pub mod64c: *const i32,
}

/// One channel's state and sample buffer passed into `dovo_truehd_filter_channels`.
#[repr(C)]
pub struct DovoTrueHdChannel {
    pub samples: *mut i32,
    pub fir_state: *mut i32,
    pub fir_coeff: *const i32,
    pub fir_order: i32,
    pub iir_state: *mut i32,
    pub iir_coeff: *const i32,
    pub iir_order: i32,
    pub shift: i32,
    pub mask: i32,
}

unsafe extern "C" {
    /// The inverse transform of an 8x8 block (raster order) in place; the results are residuals
    /// (-2048...2047) to put or add with clamping.
    pub fn dovo_idct8(block: *mut i16);
    /// The inverse transform of `block` put into (or added to) `dst` with clamping; leaves the
    /// block zeroed.
    pub fn dovo_idct8_store(block: *mut i16, dst: *mut u8, stride: isize, add: i32);

    // MARK: VC-1 / WMV / MPEG-4 / H.263 / MPEG-2

    pub fn dovo_vc1_itx8x8(block: *mut i16);
    pub fn dovo_vc1_itx8x4(block: *mut i16);
    pub fn dovo_vc1_itx4x8(block: *mut i16);
    pub fn dovo_vc1_itx4x4(block: *mut i16);
    pub fn dovo_vc1_add_residual(block: *const i16, dst: *mut u8, stride: isize, w: i32, h: i32);
    pub fn dovo_vc1_add_constant(value: i32, dst: *mut u8, stride: isize, w: i32, h: i32);
    pub fn dovo_vc1_put(block: *const i16, block_stride: isize, dst: *mut u8, stride: isize, bias: i32);
    pub fn dovo_vc1_legacy_itx8x8(block: *mut i16);
    pub fn dovo_vc1_legacy_add8x8(block: *mut i16, dst: *mut u8, stride: isize);
    pub fn dovo_wmv_idct8x8(block: *mut i16);
    pub fn dovo_x8_idct_add(block: *mut i16, dst: *mut u8, stride: isize);
    pub fn dovo_wmv_add8x4(block: *mut i16, dst: *mut u8, stride: isize);
    pub fn dovo_wmv_add4x8(block: *mut i16, dst: *mut u8, stride: isize);
    pub fn dovo_wmv_mspel(dxy: i32, dst: *mut u8, src: *const u8, stride: isize);
    pub fn dovo_wmv_loop_filter_edge(p: *mut u8, step: isize, along: isize, qscale: i32);
    pub fn dovo_x8_loop_filter(p: *mut u8, across: isize, along: isize, quant: i32);
    pub fn dovo_vc1_overlap_v(p: *mut i16, stride: isize, rows: i32, start_odd: i32);
    pub fn dovo_vc1_overlap_h(p: *mut i16, stride: isize, columns: i32);
    pub fn dovo_vc1_loop_filter_edge(p: *mut u8, along: isize, across: isize, length: i32, pq: i32);
    pub fn dovo_vc1_bicubic(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        size: i32,
        fx: i32,
        fy: i32,
        rnd: i32,
        avg: i32,
    );
    pub fn dovo_vc1_halfpel(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        size: i32,
        hx: i32,
        hy: i32,
        rnd: i32,
        avg: i32,
    );
    pub fn dovo_vc1_chroma(
        dst: *mut u8,
        dst_stride: isize,
        src: *const u8,
        src_stride: isize,
        w: i32,
        h: i32,
        x8: i32,
        y8: i32,
        rnd: i32,
        avg: i32,
    );
    pub fn dovo_m4v_halfpel(
        src: *const u8,
        src_stride: isize,
        dst: *mut u8,
        dst_stride: isize,
        w: i32,
        h: i32,
        dx: i32,
        dy: i32,
        rounding: i32,
        average: i32,
    );
    pub fn dovo_mpeg2_mc_u8(
        src: *const u8,
        stride: isize,
        dst: *mut u8,
        dst_stride: isize,
        w: i32,
        h: i32,
        hx: i32,
        hy: i32,
        average: i32,
    );
    pub fn dovo_m4v_qpel(
        src: *const u8,
        src_stride: isize,
        dst: *mut u8,
        dst_stride: isize,
        width: i32,
        height: i32,
        qx: i32,
        qy: i32,
        rounding: i32,
        average: i32,
    );
    pub fn dovo_m4v_bilinear(
        src: *const u8,
        src_stride: isize,
        dst: *mut u8,
        dst_stride: isize,
        w: i32,
        h: i32,
        fx: i32,
        fy: i32,
        shift: i32,
        rounding: i32,
    );

    // MARK: VP9

    pub fn dovo_vp9_itx_add_u8(
        coef_t: *const i32,
        tx_size: i32,
        tx_type: i32,
        max_row: i32,
        dst: *mut u8,
        stride: isize,
    );
    pub fn dovo_vp9_itx_add_u16(
        coef_t: *const i32,
        tx_size: i32,
        tx_type: i32,
        max_row: i32,
        dst: *mut u16,
        stride: isize,
        max_value: i32,
    );
    pub fn dovo_vp9_iwht_add_u8(coef_t: *const i32, dst: *mut u8, stride: isize);
    pub fn dovo_vp9_iwht_add_u16(coef_t: *const i32, dst: *mut u16, stride: isize, max_value: i32);
    pub fn dovo_vp9_add_dc_u8(dst: *mut u8, stride: isize, n: i32, value: i32);
    pub fn dovo_vp9_add_dc_u16(dst: *mut u16, stride: isize, n: i32, value: i32, max_value: i32);
    pub fn dovo_vp9_lf_edge_u8(
        q0: *mut u8,
        across: isize,
        along: isize,
        size: i32,
        limit: i32,
        blimit: i32,
        thresh: i32,
    );
    pub fn dovo_vp9_lf_edge_u16(
        q0: *mut u16,
        across: isize,
        along: isize,
        size: i32,
        limit: i32,
        blimit: i32,
        thresh: i32,
        bit_depth: i32,
    );
    pub fn dovo_vp9_mc8_u8(
        src: *const u8,
        tap: isize,
        src_stride: isize,
        dst: *mut u8,
        dst_stride: isize,
        w: i32,
        h: i32,
        k: *const i16,
    );
    pub fn dovo_vp9_mc8_u16(
        src: *const u16,
        tap: isize,
        src_stride: isize,
        dst: *mut u16,
        dst_stride: isize,
        w: i32,
        h: i32,
        k: *const i16,
        max_value: i32,
    );
    pub fn dovo_vp9_scaled_row_u8(
        s: *const u8,
        start_x: i32,
        step_x: i32,
        w: i32,
        kernels: *const i16,
        out: *mut u8,
    );
    pub fn dovo_vp9_scaled_row_u16(
        s: *const u16,
        start_x: i32,
        step_x: i32,
        w: i32,
        kernels: *const i16,
        out: *mut u16,
        max_value: i32,
    );
    pub fn dovo_vp9_avg_u8(a: *const u8, b: *const u8, dst: *mut u8, count: i32);
    pub fn dovo_vp9_avg_u16(a: *const u16, b: *const u16, dst: *mut u16, count: i32);

    // MARK: Audio

    pub fn dovo_dts_synthesis(
        bands: i32,
        input: *const i32,
        history: *mut i32,
        offset: i32,
        overlap: *mut i32,
        window: *const i32,
        out: *mut i32,
        tables: *const DovoDtsTables,
    );

    pub fn dovo_dts_lfe_interpolate(
        samples: *const i32,
        history: i32,
        decimated: i32,
        filter: *const i32,
        factor: i32,
        out: *mut i32,
    );

    pub fn dovo_truehd_filter_channels(channels: *const DovoTrueHdChannel, n: i32, count: i32);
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
