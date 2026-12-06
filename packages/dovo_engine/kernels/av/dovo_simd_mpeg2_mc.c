// OWNER: NAT-SIMD
//
// MPEG-1/2 half-sample motion compensation (ISO/IEC 13818-2, 7.6.4): a block copied, or averaged
// with its right, lower or all three neighbours ((a + b + 1) >> 1, (a + b + c + d + 2) >> 2), then
// either stored or averaged with the prediction already there (bidirectional). Sixteen samples per
// step; the four-sample average sums in 16-bit lanes with one rounding narrow.

#include "dovo_simd_vc1.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

#endif

static inline uint8_t predOne(const uint8_t *s, ptrdiff_t stride, int hx, int hy) {
  if (!hx && !hy) return s[0];
  if (hx && !hy) return (uint8_t)((s[0] + s[1] + 1) >> 1);
  if (!hx) return (uint8_t)((s[0] + s[stride] + 1) >> 1);
  return (uint8_t)((s[0] + s[1] + s[stride] + s[stride + 1] + 2) >> 2);
}

// One loop per mode, so no row decides anything; w is 16 or 8 on the vector paths (the
// decoder's luma and chroma blocks), anything else takes the sample loop.
#if defined(__aarch64__)
#define DOVO_MPEG2_ROWS(PRED16, PRED8, AVG)                                                             \
  if (w == 16) {                                                                                       \
    for (int r = 0; r < h; r++, src += stride, dst += dstStride) {                                     \
      uint8x16_t p = PRED16;                                                                           \
      if (AVG) p = vrhaddq_u8(vld1q_u8(dst), p);                                                       \
      vst1q_u8(dst, p);                                                                                \
    }                                                                                                  \
    return;                                                                                            \
  }                                                                                                    \
  if (w == 8) {                                                                                        \
    for (int r = 0; r < h; r++, src += stride, dst += dstStride) {                                     \
      uint8x8_t p = PRED8;                                                                             \
      if (AVG) p = vrhadd_u8(vld1_u8(dst), p);                                                         \
      vst1_u8(dst, p);                                                                                 \
    }                                                                                                  \
    return;                                                                                            \
  }

static inline uint8x16_t quad16(const uint8_t *s, ptrdiff_t stride) {
  const uint8x16_t a = vld1q_u8(s), b = vld1q_u8(s + 1), c = vld1q_u8(s + stride), d = vld1q_u8(s + stride + 1);
  const uint16x8_t lo = vaddq_u16(vaddl_u8(vget_low_u8(a), vget_low_u8(b)), vaddl_u8(vget_low_u8(c), vget_low_u8(d)));
  const uint16x8_t hi = vaddq_u16(vaddl_high_u8(a, b), vaddl_high_u8(c, d));
  return vcombine_u8(vrshrn_n_u16(lo, 2), vrshrn_n_u16(hi, 2));
}

static inline uint8x8_t quad8(const uint8_t *s, ptrdiff_t stride) {
  return vrshrn_n_u16(vaddq_u16(vaddl_u8(vld1_u8(s), vld1_u8(s + 1)), vaddl_u8(vld1_u8(s + stride), vld1_u8(s + stride + 1))), 2);
}

#define DOVO_MPEG2_MODE(AVG)                                                                            \
  if (!hx && !hy) { DOVO_MPEG2_ROWS(vld1q_u8(src), vld1_u8(src), AVG) }                                \
  else if (!hy) { DOVO_MPEG2_ROWS(vrhaddq_u8(vld1q_u8(src), vld1q_u8(src + 1)),                         \
                                  vrhadd_u8(vld1_u8(src), vld1_u8(src + 1)), AVG) }                     \
  else if (!hx) { DOVO_MPEG2_ROWS(vrhaddq_u8(vld1q_u8(src), vld1q_u8(src + stride)),                    \
                                  vrhadd_u8(vld1_u8(src), vld1_u8(src + stride)), AVG) }                \
  else { DOVO_MPEG2_ROWS(quad16(src, stride), quad8(src, stride), AVG) }
#endif

void dovo_mpeg2_mc_u8(const uint8_t *src, ptrdiff_t stride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int hx,
                      int hy, int average) {
#if defined(__aarch64__)
  if (average) {
    DOVO_MPEG2_MODE(1)
  } else {
    DOVO_MPEG2_MODE(0)
  }
#endif
  for (int r = 0; r < h; r++) {
    const uint8_t *s = src + r * stride;
    uint8_t *d = dst + r * dstStride;
    for (int i = 0; i < w; i++) {
      const uint8_t p = predOne(s + i, stride, hx, hy);
      d[i] = average ? (uint8_t)((d[i] + p + 1) >> 1) : p;
    }
  }
}
