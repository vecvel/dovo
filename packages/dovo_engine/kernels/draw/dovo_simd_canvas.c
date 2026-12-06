// The canvas's hot loops (see the header). Every step is a separate single precision multiply,
// add or subtract in the scalar path's order: nothing may be fused (the build turns contraction
// off for every kernel).

#include "dovo_simd_canvas.h"

static inline uint8_t byte(float v) {
  v = v * 255.0f;
  v = v + 0.5f;
  // NaN fails both tests and gives 0, as the scalar path's clamp and cast do.
  if (!(v > 0.0f)) return 0;
  return v >= 255.0f ? 255 : (uint8_t)v;
}

static inline void over(float *d, const float *s, float keep) {
  for (int c = 0; c < 4; c++) d[c] = s[c] + d[c] * keep;
}

static inline void masked_one(float *d, float mask, float cover, float opacity, const float *colour) {
  float m = cover * mask;
  if (!(m > 0.0f)) return;
  float k = opacity * m, s[4];
  for (int c = 0; c < 4; c++) s[c] = colour[c] * k;
  over(d, s, 1.0f - s[3]);
}

#if defined(__aarch64__)
#include <arm_neon.h>

void dovo_draw_to8(const float *src, uint8_t *dst, size_t n) {
  const float32x4_t full = vdupq_n_f32(255.0f), half = vdupq_n_f32(0.5f);
  size_t i = 0;
  for (; i + 16 <= n; i += 16) {
    uint16x4_t h[4];
    for (int q = 0; q < 4; q++) {
      float32x4_t v = vaddq_f32(vmulq_f32(vld1q_f32(src + i + q * 4), full), half);
      // The conversion truncates, takes negatives and NaN to 0 and saturates; narrowing
      // saturates again at 255.
      h[q] = vqmovn_u32(vcvtq_u32_f32(v));
    }
    uint8x8_t lo = vqmovn_u16(vcombine_u16(h[0], h[1])), hi = vqmovn_u16(vcombine_u16(h[2], h[3]));
    vst1q_u8(dst + i, vcombine_u8(lo, hi));
  }
  for (; i < n; i++) dst[i] = byte(src[i]);
}

void dovo_draw_solid(float *dst, size_t n, const float *s) {
  const float32x4_t c = vld1q_f32(s), keep = vdupq_n_f32(1.0f - s[3]);
  size_t i = 0;
  for (; i + 4 <= n; i += 4) {
    for (int p = 0; p < 4; p++) {
      float *d = dst + (i + p) * 4;
      vst1q_f32(d, vaddq_f32(c, vmulq_f32(vld1q_f32(d), keep)));
    }
  }
  for (; i < n; i++) {
    float *d = dst + i * 4;
    vst1q_f32(d, vaddq_f32(c, vmulq_f32(vld1q_f32(d), keep)));
  }
}

void dovo_draw_solid_masked(float *dst, size_t n, const float *mask, float cover, float opacity, const float *colour) {
  const float32x4_t c = vld1q_f32(colour), one = vdupq_n_f32(1.0f), zero = vdupq_n_f32(0.0f);
  size_t i = 0;
  for (; i + 4 <= n; i += 4) {
    float32x4_t m = vmulq_n_f32(vld1q_f32(mask + i), cover);
    uint32x4_t on = vcgtq_f32(m, zero);
    float32x4_t k = vmulq_n_f32(m, opacity);
    float lane_k[4];
    uint32_t lane_on[4];
    vst1q_f32(lane_k, k);
    vst1q_u32(lane_on, on);
    for (int p = 0; p < 4; p++) {
      if (!lane_on[p]) continue;
      float *d = dst + (i + p) * 4;
      float32x4_t s = vmulq_n_f32(c, lane_k[p]);
      float32x4_t keep = vsubq_f32(one, vdupq_laneq_f32(s, 3));
      vst1q_f32(d, vaddq_f32(s, vmulq_f32(vld1q_f32(d), keep)));
    }
  }
  for (; i < n; i++) masked_one(dst + i * 4, mask[i], cover, opacity, colour);
}

#else

void dovo_draw_to8(const float *src, uint8_t *dst, size_t n) {
  for (size_t i = 0; i < n; i++) dst[i] = byte(src[i]);
}

void dovo_draw_solid(float *dst, size_t n, const float *s) {
  float keep = 1.0f - s[3];
  for (size_t i = 0; i < n; i++) over(dst + i * 4, s, keep);
}

void dovo_draw_solid_masked(float *dst, size_t n, const float *mask, float cover, float opacity, const float *colour) {
  for (size_t i = 0; i < n; i++) masked_one(dst + i * 4, mask[i], cover, opacity, colour);
}

#endif
