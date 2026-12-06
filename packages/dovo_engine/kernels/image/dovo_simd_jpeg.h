// The JPEG reader's and writer's hot loops for 8-bit samples: the accurate integer inverse and
// forward DCT, interpolating 2:1 chroma upsampling and Y'CbCr to RGB conversion. NEON on arm64,
// plain C elsewhere; each one gives exactly what the Rust scalar path gives (the image crate's
// tests compare them on random input). Internal to the core library: hidden symbols.

#ifndef DOVO_SIMD_JPEG_H
#define DOVO_SIMD_JPEG_H

#include <stddef.h>
#include <stdint.h>

#define DOVO_IMG_HIDDEN __attribute__((visibility("hidden")))

/// Inverse-transforms the quantised coefficients `coef` (natural order) times `quant` (whose
/// largest magnitude is `qmax`) into 8 rows of 8 samples at `out`, rows `stride` apart,
/// range-limited as the scalar path does. Works in 32-bit lanes: returns 0 without writing when a
/// product or an intermediate value doesn't fit 16 bits (only damaged data does that), for the
/// caller to use the scalar path.
DOVO_IMG_HIDDEN int dovo_img_jpeg_idct(const int16_t *coef, const int16_t *quant, int32_t qmax, uint8_t *out, ptrdiff_t stride);

/// The reduced inverse transform for half-size output: 4 rows of 4 samples at `out` (rows
/// `stride` apart) from the coefficients `coef` (natural order, all but row and column 4) times
/// `quant`, range-limited as the scalar path does. Returns 0 without writing when a product or a
/// value between the passes is larger than 2^14 in magnitude (only damaged data has them), for
/// the caller to use the scalar path.
DOVO_IMG_HIDDEN int dovo_img_jpeg_idct4(const int16_t *coef, const int16_t *quant, uint8_t *out, ptrdiff_t stride);

/// The forward transform of 8 rows of 8 samples (`stride` apart), level-shifted, into 64
/// coefficients (natural order), 8 times the orthonormal DCT's.
DOVO_IMG_HIDDEN void dovo_img_jpeg_fdct(const uint8_t *samples, ptrdiff_t stride, int32_t *out);

/// Each coefficient (natural order, from the forward transform) to its nearest quantiser step,
/// ties away from zero, at most 1023 steps, into `out` in zigzag order. Per natural position:
/// `half` is 4 times the step, and the step divides (|c| + half) / 8 as a multiply by `recip`
/// and a shift right by `shift`.
DOVO_IMG_HIDDEN void dovo_img_jpeg_quantise(const int32_t *coef, const uint16_t *half, const uint16_t *recip, const uint16_t *shift,
                                            int16_t *out);

/// Bit k set where coefficient k of the block is nonzero.
DOVO_IMG_HIDDEN uint64_t dovo_img_jpeg_nonzero(const int16_t *blk);

/// `width` pixels of 8-bit RGB (or BGR when `bgr`; `channels` 3, or 4 with the fourth ignored) to
/// rows of Y', Cb and Cr samples (JFIF).
DOVO_IMG_HIDDEN void dovo_img_jpeg_rgb_ycc(const uint8_t *src, size_t width, int channels, int bgr, uint8_t *y, uint8_t *cb, uint8_t *cr);

/// One row of a component upsampled 2:1 across by interpolation: `width` (> 2) samples in,
/// 2 * `width` out.
DOVO_IMG_HIDDEN void dovo_img_jpeg_up_h2v1(const uint8_t *in, size_t width, uint8_t *out);

/// One output row of a component upsampled 2:1 both ways by interpolation, from its nearer and
/// farther source rows: `width` (> 2) samples each, 2 * `width` out.
DOVO_IMG_HIDDEN void dovo_img_jpeg_up_h2v2(const uint8_t *near, const uint8_t *far, size_t width, uint8_t *out);

/// `width` pixels of Y', Cb and Cr samples to interleaved RGB.
DOVO_IMG_HIDDEN void dovo_img_jpeg_ycc_rgb(const uint8_t *y, const uint8_t *cb, const uint8_t *cr, size_t width, uint8_t *out);

#endif
