// OWNER: NAT-SIMD
//
// MPEG-1/2 half-sample motion compensation (ISO/IEC 13818-2, 7.6.4): a block copied, or averaged
// with its right, lower or all three neighbours ((a + b + 1) >> 1, (a + b + c + d + 2) >> 2), then
// either stored or averaged with the prediction already there (bidirectional). Sixteen samples per
// step; the four-sample average sums in 16-bit lanes with one rounding narrow.

#include "dovo_simd_vc1.h"

#include <string.h>

#if defined(__ARM_NEON)
#include <arm_neon.h>

static inline uint8x16_t pred16(const uint8_t *s, ptrdiff_t stride, int hx, int hy) {
  const uint8x16_t a = vld1q_u8(s);
  if (!hx && !hy) return a;
  if (hx && !hy) return vrhaddq_u8(a, vld1q_u8(s + 1));
  if (!hx) return vrhaddq_u8(a, vld1q_u8(s + stride));
  const uint8x16_t b = vld1q_u8(s + 1), c = vld1q_u8(s + stride), d = vld1q_u8(s + stride + 1);
  const uint16x8_t lo = vaddq_u16(vaddl_u8(vget_low_u8(a), vget_low_u8(b)), vaddl_u8(vget_low_u8(c), vget_low_u8(d)));
  const uint16x8_t hi = vaddq_u16(vaddl_high_u8(a, b), vaddl_high_u8(c, d));
  return vcombine_u8(vrshrn_n_u16(lo, 2), vrshrn_n_u16(hi, 2));
}

static inline uint8x8_t pred8(const uint8_t *s, ptrdiff_t stride, int hx, int hy) {
  const uint8x8_t a = vld1_u8(s);
  if (!hx && !hy) return a;
  if (hx && !hy) return vrhadd_u8(a, vld1_u8(s + 1));
  if (!hx) return vrhadd_u8(a, vld1_u8(s + stride));
  const uint16x8_t sum = vaddq_u16(vaddl_u8(a, vld1_u8(s + 1)), vaddl_u8(vld1_u8(s + stride), vld1_u8(s + stride + 1)));
  return vrshrn_n_u16(sum, 2);
}
#endif

static inline uint8_t predOne(const uint8_t *s, ptrdiff_t stride, int hx, int hy) {
  if (!hx && !hy) return s[0];
  if (hx && !hy) return (uint8_t)((s[0] + s[1] + 1) >> 1);
  if (!hx) return (uint8_t)((s[0] + s[stride] + 1) >> 1);
  return (uint8_t)((s[0] + s[1] + s[stride] + s[stride + 1] + 2) >> 2);
}

void dovo_mpeg2_mc_u8(const uint8_t *src, ptrdiff_t stride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int hx,
                      int hy, int average) {
  for (int r = 0; r < h; r++) {
    const uint8_t *s = src + r * stride;
    uint8_t *d = dst + r * dstStride;
    int i = 0;
#if defined(__ARM_NEON)
    for (; i + 16 <= w; i += 16) {
      uint8x16_t p = pred16(s + i, stride, hx, hy);
      if (average) p = vrhaddq_u8(vld1q_u8(d + i), p);
      vst1q_u8(d + i, p);
    }
    for (; i + 8 <= w; i += 8) {
      uint8x8_t p = pred8(s + i, stride, hx, hy);
      if (average) p = vrhadd_u8(vld1_u8(d + i), p);
      vst1_u8(d + i, p);
    }
#endif
    for (; i < w; i++) {
      const uint8_t p = predOne(s + i, stride, hx, hy);
      d[i] = average ? (uint8_t)((d[i] + p + 1) >> 1) : p;
    }
  }
}
