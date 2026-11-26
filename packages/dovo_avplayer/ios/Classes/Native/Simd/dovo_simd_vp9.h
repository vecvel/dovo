// OWNER: NAT-SIMD
//
// Kernels of the VP9 decoder (VP9 bitstream specification, 8.5.2.4, 8.7 and 8.8). Samples are
// 8-bit (u8) or 10/12-bit in 16-bit words (u16); strides count samples.

#ifndef DOVO_SIMD_VP9_H
#define DOVO_SIMD_VP9_H

#include <stddef.h>
#include <stdint.h>

/// Inverse transform of the transposed coefficients (column-major n x n, n = 4 << txSize) added
/// to the 8-bit block at dst: DCT/ADST rows then columns, Round2 by min(6, log2 + 2), clamped.
/// Row groups past maxRow are zero. 32-bit wrapping arithmetic, as the 8-bit reference.
void dovo_vp9_itx_add_u8(const int32_t *coefT, int txSize, int txType, int maxRow, uint8_t *dst, ptrdiff_t stride);

/// The same for 10/12-bit samples, on 64-bit lanes as the high-depth reference.
void dovo_vp9_itx_add_u16(const int32_t *coefT, int txSize, int txType, int maxRow, uint16_t *dst, ptrdiff_t stride,
                          int maxValue);

/// The lossless inverse Walsh-Hadamard transform of a 4x4 block (8.7.1.10) added to dst.
void dovo_vp9_iwht_add_u8(const int32_t *coefT, uint8_t *dst, ptrdiff_t stride);
void dovo_vp9_iwht_add_u16(const int32_t *coefT, uint16_t *dst, ptrdiff_t stride, int maxValue);

/// Adds value to an n x n block, clamping to 0...maxValue (the DC-only shortcut).
void dovo_vp9_add_dc_u8(uint8_t *dst, ptrdiff_t stride, int n, int value);
void dovo_vp9_add_dc_u16(uint16_t *dst, ptrdiff_t stride, int n, int value, int maxValue);

/// The sample filters of one edge (8.8.5) at four positions: q0 is the first sample past the
/// edge, across steps over it, along steps to the next position. size: 0 = 4-tap, 1 = 8, 2 = 16.
void dovo_vp9_lf_edge_u8(uint8_t *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit,
                         int thresh);
void dovo_vp9_lf_edge_u16(uint16_t *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit,
                          int thresh, int bitDepth);

/// Eight-tap filter of a w x h block (w a multiple of 4): dst(r, c) = Clip1(Round2(sum over t of
/// k[t] * src[r * srcStride + c + t * tap], 7)); tap is 1 (horizontal) or the row stride.
void dovo_vp9_mc8_u8(const uint8_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride,
                     int w, int h, const int16_t *k);
void dovo_vp9_mc8_u16(const uint16_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint16_t *dst, ptrdiff_t dstStride,
                      int w, int h, const int16_t *k, int maxValue);

/// One intermediate row of scaled prediction: out[c] = Clip1(Round2(sum over t of
/// kernels[(p & 15) * 8 + t] * s[(p >> 4) - 3 + t], 7)) with p = startX + stepX * c.
void dovo_vp9_scaled_row_u8(const uint8_t *s, int startX, int stepX, int w, const int16_t *kernels, uint8_t *out);
void dovo_vp9_scaled_row_u16(const uint16_t *s, int startX, int stepX, int w, const int16_t *kernels, uint16_t *out,
                             int maxValue);

/// dst[k] = (a[k] + b[k] + 1) >> 1 for count samples (a multiple of 4).
void dovo_vp9_avg_u8(const uint8_t *a, const uint8_t *b, uint8_t *dst, int count);
void dovo_vp9_avg_u16(const uint16_t *a, const uint16_t *b, uint16_t *dst, int count);

#endif
