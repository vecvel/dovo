// OWNER: NAT-SIMD
//
// Kernels of the VC-1 / WMV and MPEG-4 / H.263 / MPEG-2 video decoders. Coefficient blocks are
// natural order with stride 8; samples are 8-bit.

#ifndef DOVO_SIMD_VC1_H
#define DOVO_SIMD_VC1_H

#include <stddef.h>
#include <stdint.h>

// MARK: Inverse transforms

/// VC-1 fast inverse transforms in place (SMPTE 421M 8.1.4): 8x8, 8 wide x 4 tall, 4 x 8, 4 x 4.
void dovo_vc1_itx8x8(int16_t *block);
void dovo_vc1_itx8x4(int16_t *block);
void dovo_vc1_itx4x8(int16_t *block);
void dovo_vc1_itx4x4(int16_t *block);

/// Adds a w x h residual (stride 8, w 8 or 4) to dst, clamping to 0...255.
void dovo_vc1_add_residual(const int16_t *block, uint8_t *dst, ptrdiff_t stride, int w, int h);
/// Adds value to a w x h area of dst, clamping.
void dovo_vc1_add_constant(int32_t value, uint8_t *dst, ptrdiff_t stride, int w, int h);
/// Writes an 8x8 signed block as samples: value + bias, clamped.
void dovo_vc1_put(const int16_t *block, ptrdiff_t blockStride, uint8_t *dst, ptrdiff_t stride, int32_t bias);

/// The reference-precision VC-1 8x8 transform (RES_FASTTX = 0): in place, or added to dst (the
/// block keeps the row results, as the reference leaves it).
void dovo_vc1_legacy_itx8x8(int16_t *block);
void dovo_vc1_legacy_add8x8(int16_t *block, uint8_t *dst, ptrdiff_t stride);

/// The WMV 7/8 8x8 inverse transform in place.
void dovo_wmv_idct8x8(int16_t *block);
/// The X8 intra 8x8 inverse transform added to dst (the block keeps the row results).
void dovo_x8_idct_add(int16_t *block, uint8_t *dst, ptrdiff_t stride);
// WMV 7/8 adaptive transform halves added to the picture: an 8-wide, 4-high block (coefficients
// in the first four rows) and a 4-wide, 8-high one (the first four columns); the block keeps the
// row pass, as the reference leaves it.
void dovo_wmv_add8x4(int16_t *block, uint8_t *dst, ptrdiff_t stride);
void dovo_wmv_add4x8(int16_t *block, uint8_t *dst, ptrdiff_t stride);
// One WMV mspel 8x8 block at phase dxy (0-7).
void dovo_wmv_mspel(int dxy, uint8_t *dst, const uint8_t *src, ptrdiff_t stride);
// The WMV in-loop filter across one 8-sample edge at p ([step] across the edge, [along] to the next line).
void dovo_wmv_loop_filter_edge(uint8_t *p, ptrdiff_t step, ptrdiff_t along, int32_t qscale);
// The X8 intra edge filter before p over eight lines.
void dovo_x8_loop_filter(uint8_t *p, ptrdiff_t across, ptrdiff_t along, int32_t quant);

/// The MPEG-4 Part 2 8x8 IDCT in place, clipped to -256...255.
void dovo_m4v_idct(int16_t *block);
/// The MPEG-1/2 8x8 IDCT put into (or added to) dst; rows has bit r set for each row with
/// coefficients, dcOnly when only the first is non-zero. Leaves the block zeroed.
void dovo_mpeg2_idct(int16_t *block, int rows, int dcOnly, uint8_t *dst, ptrdiff_t stride, int add);

// MARK: Edge filters

/// VC-1 overlap smoothing of a vertical edge (p: first sample right of it) over rows rows, and of a
/// horizontal edge (p: first sample below it) over columns columns, on the signed reconstruction.
void dovo_vc1_overlap_v(int16_t *p, ptrdiff_t stride, int rows, int startOdd);
void dovo_vc1_overlap_h(int16_t *p, ptrdiff_t stride, int columns);
/// The VC-1 in-loop deblocking filter over length lines (a multiple of 4): p is the first sample
/// after the edge on the first line, along steps to the next line, across crosses the edge.
void dovo_vc1_loop_filter_edge(uint8_t *p, ptrdiff_t along, ptrdiff_t across, int length, int32_t pq);

// MARK: Motion compensation (rnd / rounding 0 or 1)

/// VC-1 bicubic quarter-sample luma prediction of a size x size block (8 or 16).
void dovo_vc1_bicubic(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int fx,
                      int fy, int32_t rnd, int avg);
/// VC-1 bilinear half-sample luma prediction.
void dovo_vc1_halfpel(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int hx,
                      int hy, int32_t rnd, int avg);
/// VC-1 eighth-sample bilinear chroma prediction of a w x h block (w 8 or 4).
void dovo_vc1_chroma(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int w, int h, int x8,
                     int y8, int32_t rnd, int avg);
/// MPEG-4 Part 2 / H.263 half-sample prediction of a w x h block (w 8 or 16).
void dovo_m4v_halfpel(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int dx,
                      int dy, int rounding, int average);

/// MPEG-1/2 half-sample prediction of a w x h block at src (inside the reference): hx, hy select
/// the half-sample average; with average set the result is averaged into dst.
void dovo_mpeg2_mc_u8(const uint8_t *src, ptrdiff_t stride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int hx,
                      int hy, int average);

/// MPEG-4 Part 2 quarter-sample luma prediction of a width x height block (width 8 or 16; height
/// up to 16) at quarter phase (qx, qy), not both zero: src points at the integer sample.
void dovo_m4v_qpel(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int width, int height,
                   int qx, int qy, int rounding, int average);

/// MPEG-4 one-point global motion compensation: bilinear prediction at 1/2^shift sample precision.
void dovo_m4v_bilinear(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int w, int h,
                       int fx, int fy, int shift, int rounding);

#endif
