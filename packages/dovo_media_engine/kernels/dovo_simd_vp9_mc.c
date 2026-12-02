// OWNER: NAT-SIMD
//
// VP9 inter prediction filters (VP9 bitstream specification, 8.5.2.4): the eight-tap sub-pixel
// filter, one intermediate row of scaled prediction and the compound average. Samples widen to
// 16-bit lanes; products accumulate in 32-bit lanes (the sharp kernels' sums pass 16 bits) and
// one rounding, saturating narrow gives Clip1(Round2(sum, 7)). Vertical filtering walks down
// eight columns at a time keeping the last eight rows in registers, so every source row is
// loaded once per column group.

#include "dovo_simd_vp9.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

static inline uint32_t load32(const void *p) {
  uint32_t v;
  memcpy(&v, p, 4);
  return v;
}

static inline void storeLow32(void *p, uint8x8_t v) {
  const uint32_t w = vget_lane_u32(vreinterpret_u32_u8(v), 0);
  memcpy(p, &w, 4);
}

// Eight taps over eight 16-bit lanes: the rounded, clamped result of each lane (unsigned 16-bit).
static inline uint16x8_t taps8(const int16x8_t *x, int16x8_t k) {
  int32x4_t lo = vmull_laneq_s16(vget_low_s16(x[0]), k, 0);
  int32x4_t hi = vmull_high_laneq_s16(x[0], k, 0);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[1]), k, 1); hi = vmlal_high_laneq_s16(hi, x[1], k, 1);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[2]), k, 2); hi = vmlal_high_laneq_s16(hi, x[2], k, 2);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[3]), k, 3); hi = vmlal_high_laneq_s16(hi, x[3], k, 3);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[4]), k, 4); hi = vmlal_high_laneq_s16(hi, x[4], k, 4);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[5]), k, 5); hi = vmlal_high_laneq_s16(hi, x[5], k, 5);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[6]), k, 6); hi = vmlal_high_laneq_s16(hi, x[6], k, 6);
  lo = vmlal_laneq_s16(lo, vget_low_s16(x[7]), k, 7); hi = vmlal_high_laneq_s16(hi, x[7], k, 7);
  return vcombine_u16(vqrshrun_n_s32(lo, 7), vqrshrun_n_s32(hi, 7));
}

// The same on four lanes.
static inline uint16x4_t taps4(const int16x4_t *x, int16x8_t k) {
  int32x4_t a = vmull_laneq_s16(x[0], k, 0);
  a = vmlal_laneq_s16(a, x[1], k, 1);
  a = vmlal_laneq_s16(a, x[2], k, 2);
  a = vmlal_laneq_s16(a, x[3], k, 3);
  a = vmlal_laneq_s16(a, x[4], k, 4);
  a = vmlal_laneq_s16(a, x[5], k, 5);
  a = vmlal_laneq_s16(a, x[6], k, 6);
  a = vmlal_laneq_s16(a, x[7], k, 7);
  return vqrshrun_n_s32(a, 7);
}

static inline int16x8_t wide8(const uint8_t *p) { return vreinterpretq_s16_u16(vmovl_u8(vld1_u8(p))); }
static inline int16x4_t wide4(const uint8_t *p) {
  return vget_low_s16(vreinterpretq_s16_u16(vmovl_u8(vreinterpret_u8_u32(vdup_n_u32(load32(p))))));
}
static inline int16x8_t wide8h(const uint16_t *p) { return vreinterpretq_s16_u16(vld1q_u16(p)); }
static inline int16x4_t wide4h(const uint16_t *p) { return vreinterpret_s16_u16(vld1_u16(p)); }

void dovo_vp9_mc8_u8(const uint8_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride,
                     int w, int h, const int16_t *k) {
  const int16x8_t kv = vld1q_s16(k);
  if (tap == 1) {
    for (int r = 0; r < h; r++) {
      const uint8_t *s = src + r * srcStride;
      uint8_t *d = dst + r * dstStride;
      int c = 0;
      // Tap t of eight outputs is one unaligned load at c + t (never past the last sample read).
      for (; c + 8 <= w; c += 8) {
        int16x8_t x[8];
        for (int t = 0; t < 8; t++) x[t] = wide8(s + c + t);
        vst1_u8(d + c, vqmovn_u16(taps8(x, kv)));
      }
      for (; c < w; c += 4) {
        int16x4_t x[8];
        for (int t = 0; t < 8; t++) x[t] = wide4(s + c + t);
        const uint16x4_t r4 = taps4(x, kv);
        storeLow32(d + c, vqmovn_u16(vcombine_u16(r4, r4)));
      }
    }
    return;
  }
  // Vertical: down each group of eight (then four) columns with a window of eight rows.
  int c = 0;
  for (; c + 8 <= w; c += 8) {
    int16x8_t x[8];
    for (int t = 0; t < 7; t++) x[t] = wide8(src + t * tap + c);
    for (int r = 0; r < h; r++) {
      x[7] = wide8(src + (r + 7) * tap + c);
      vst1_u8(dst + r * dstStride + c, vqmovn_u16(taps8(x, kv)));
      for (int t = 0; t < 7; t++) x[t] = x[t + 1];
    }
  }
  for (; c < w; c += 4) {
    int16x4_t x[8];
    for (int t = 0; t < 7; t++) x[t] = wide4(src + t * tap + c);
    for (int r = 0; r < h; r++) {
      x[7] = wide4(src + (r + 7) * tap + c);
      const uint16x4_t r4 = taps4(x, kv);
      storeLow32(dst + r * dstStride + c, vqmovn_u16(vcombine_u16(r4, r4)));
      for (int t = 0; t < 7; t++) x[t] = x[t + 1];
    }
  }
}

void dovo_vp9_mc8_u16(const uint16_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint16_t *dst, ptrdiff_t dstStride,
                      int w, int h, const int16_t *k, int maxValue) {
  const int16x8_t kv = vld1q_s16(k);
  const uint16x8_t hi8 = vdupq_n_u16((uint16_t)maxValue);
  const uint16x4_t hi4 = vdup_n_u16((uint16_t)maxValue);
  if (tap == 1) {
    for (int r = 0; r < h; r++) {
      const uint16_t *s = src + r * srcStride;
      uint16_t *d = dst + r * dstStride;
      int c = 0;
      for (; c + 8 <= w; c += 8) {
        int16x8_t x[8];
        for (int t = 0; t < 8; t++) x[t] = wide8h(s + c + t);
        vst1q_u16(d + c, vminq_u16(taps8(x, kv), hi8));
      }
      for (; c < w; c += 4) {
        int16x4_t x[8];
        for (int t = 0; t < 8; t++) x[t] = wide4h(s + c + t);
        vst1_u16(d + c, vmin_u16(taps4(x, kv), hi4));
      }
    }
    return;
  }
  int c = 0;
  for (; c + 8 <= w; c += 8) {
    int16x8_t x[8];
    for (int t = 0; t < 7; t++) x[t] = wide8h(src + t * tap + c);
    for (int r = 0; r < h; r++) {
      x[7] = wide8h(src + (r + 7) * tap + c);
      vst1q_u16(dst + r * dstStride + c, vminq_u16(taps8(x, kv), hi8));
      for (int t = 0; t < 7; t++) x[t] = x[t + 1];
    }
  }
  for (; c < w; c += 4) {
    int16x4_t x[8];
    for (int t = 0; t < 7; t++) x[t] = wide4h(src + t * tap + c);
    for (int r = 0; r < h; r++) {
      x[7] = wide4h(src + (r + 7) * tap + c);
      vst1_u16(dst + r * dstStride + c, vmin_u16(taps4(x, kv), hi4));
      for (int t = 0; t < 7; t++) x[t] = x[t + 1];
    }
  }
}

// One output of scaled prediction: the eight-sample dot product at its own phase.
static inline int32_t dot8(int16x8_t x, int16x8_t k) {
  int32x4_t a = vmull_s16(vget_low_s16(x), vget_low_s16(k));
  a = vmlal_high_s16(a, x, k);
  return vaddvq_s32(a);
}

void dovo_vp9_scaled_row_u8(const uint8_t *s, int startX, int stepX, int w, const int16_t *kernels, uint8_t *out) {
  for (int c = 0; c < w; c++) {
    const int p = startX + stepX * c;
    const int32_t v = dot8(wide8(s + (p >> 4) - 3), vld1q_s16(kernels + (p & 15) * 8));
    const int32_t r = (v + 64) >> 7;
    out[c] = (uint8_t)(r < 0 ? 0 : (r > 255 ? 255 : r));
  }
}

void dovo_vp9_scaled_row_u16(const uint16_t *s, int startX, int stepX, int w, const int16_t *kernels, uint16_t *out,
                             int maxValue) {
  for (int c = 0; c < w; c++) {
    const int p = startX + stepX * c;
    const int32_t v = dot8(wide8h(s + (p >> 4) - 3), vld1q_s16(kernels + (p & 15) * 8));
    const int32_t r = (v + 64) >> 7;
    out[c] = (uint16_t)(r < 0 ? 0 : (r > maxValue ? maxValue : r));
  }
}

void dovo_vp9_avg_u8(const uint8_t *a, const uint8_t *b, uint8_t *dst, int count) {
  int x = 0;
  for (; x + 16 <= count; x += 16) vst1q_u8(dst + x, vrhaddq_u8(vld1q_u8(a + x), vld1q_u8(b + x)));
  for (; x + 8 <= count; x += 8) vst1_u8(dst + x, vrhadd_u8(vld1_u8(a + x), vld1_u8(b + x)));
  for (; x < count; x += 4) {
    const uint8x8_t r = vrhadd_u8(vreinterpret_u8_u32(vdup_n_u32(load32(a + x))),
                                  vreinterpret_u8_u32(vdup_n_u32(load32(b + x))));
    storeLow32(dst + x, r);
  }
}

void dovo_vp9_avg_u16(const uint16_t *a, const uint16_t *b, uint16_t *dst, int count) {
  int x = 0;
  for (; x + 8 <= count; x += 8) vst1q_u16(dst + x, vrhaddq_u16(vld1q_u16(a + x), vld1q_u16(b + x)));
  for (; x < count; x += 4) vst1_u16(dst + x, vrhadd_u16(vld1_u16(a + x), vld1_u16(b + x)));
}

#else

#define DOVO_MC_SCALAR(T)                                                                                \
  for (int r = 0; r < h; r++)                                                                            \
    for (int c = 0; c < w; c++) {                                                                        \
      const T *p = src + r * srcStride + c;                                                              \
      int32_t acc = 0;                                                                                   \
      for (int t = 0; t < 8; t++) acc += k[t] * (int32_t)p[t * tap];                                     \
      const int32_t v = (acc + 64) >> 7;                                                                 \
      dst[r * dstStride + c] = (T)(v < 0 ? 0 : (v > maxValue ? maxValue : v));                           \
    }

void dovo_vp9_mc8_u8(const uint8_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride,
                     int w, int h, const int16_t *k) {
  const int maxValue = 255;
  DOVO_MC_SCALAR(uint8_t)
}

void dovo_vp9_mc8_u16(const uint16_t *src, ptrdiff_t tap, ptrdiff_t srcStride, uint16_t *dst, ptrdiff_t dstStride,
                      int w, int h, const int16_t *k, int maxValue) {
  DOVO_MC_SCALAR(uint16_t)
}

#define DOVO_SCALED_SCALAR(T)                                                                            \
  for (int c = 0; c < w; c++) {                                                                          \
    const int p = startX + stepX * c;                                                                    \
    const T *x = s + (p >> 4) - 3;                                                                       \
    const int16_t *k = kernels + (p & 15) * 8;                                                           \
    int32_t acc = 0;                                                                                     \
    for (int t = 0; t < 8; t++) acc += k[t] * (int32_t)x[t];                                             \
    const int32_t v = (acc + 64) >> 7;                                                                   \
    out[c] = (T)(v < 0 ? 0 : (v > maxValue ? maxValue : v));                                             \
  }

void dovo_vp9_scaled_row_u8(const uint8_t *s, int startX, int stepX, int w, const int16_t *kernels, uint8_t *out) {
  const int maxValue = 255;
  DOVO_SCALED_SCALAR(uint8_t)
}

void dovo_vp9_scaled_row_u16(const uint16_t *s, int startX, int stepX, int w, const int16_t *kernels, uint16_t *out,
                             int maxValue) {
  DOVO_SCALED_SCALAR(uint16_t)
}

void dovo_vp9_avg_u8(const uint8_t *a, const uint8_t *b, uint8_t *dst, int count) {
  for (int x = 0; x < count; x++) dst[x] = (uint8_t)((a[x] + b[x] + 1) >> 1);
}

void dovo_vp9_avg_u16(const uint16_t *a, const uint16_t *b, uint16_t *dst, int count) {
  for (int x = 0; x < count; x++) dst[x] = (uint16_t)((a[x] + b[x] + 1) >> 1);
}

#endif
