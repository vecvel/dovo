// Source-over compositing of 8-bit pixels (see the header). Every step is a separate single
// precision multiply or add in the scalar path's order: nothing may be fused (the build turns
// contraction off for every kernel).

#include "dovo_simd_compose.h"

#define K (1.0f / 255.0f)

static inline uint8_t sample(float v) {
  v = v + 0.5f;
  v = v < 0.0f ? 0.0f : v;
  v = v > 255.0f ? 255.0f : v;
  return (uint8_t)v;
}

static inline __attribute__((always_inline)) void over_one(const uint8_t *s, uint8_t *d, int dch, int spre, int dpre, float opacity) {
  float sa = (float)s[3] * K, c[4], b[4];
  for (int i = 0; i < 3; i++) {
    float v = (float)s[i] * K;
    c[i] = spre ? v : v * sa;
  }
  c[3] = sa;
  for (int i = 0; i < 4; i++) c[i] = c[i] * opacity;
  float da = dch == 4 ? (float)d[3] * K : 1.0f;
  for (int i = 0; i < 3; i++) {
    float v = (float)d[i] * K;
    b[i] = (dch == 4 && dpre) ? v : v * da;
  }
  b[3] = da;
  float k = 1.0f - c[3], o[4];
  for (int i = 0; i < 4; i++) o[i] = c[i] + b[i] * k;
  float a = o[3] < 0.0f ? 0.0f : o[3];
  a = a > 1.0f ? 1.0f : a;
  if (dch == 4 && !dpre) {
    float r = a > 0.0f ? 1.0f / a : 0.0f;
    for (int i = 0; i < 3; i++) o[i] = o[i] * r;
  }
  for (int i = 0; i < 3; i++) d[i] = sample(o[i] * 255.0f);
  if (dch == 4) d[3] = sample(a * 255.0f);
}

#if defined(__aarch64__)
#include <arm_neon.h>

// Lanes q*4 .. q*4+3 of 16 samples as floats.
static inline float32x4_t lanes(uint8x16_t v, int q) {
  uint16x8_t h = q < 2 ? vmovl_u8(vget_low_u8(v)) : vmovl_u8(vget_high_u8(v));
  uint32x4_t w = (q & 1) ? vmovl_u16(vget_high_u16(h)) : vmovl_u16(vget_low_u16(h));
  return vcvtq_f32_u32(w);
}

static inline uint32x4_t samples(float32x4_t v) {
  v = vaddq_f32(v, vdupq_n_f32(0.5f));
  v = vminq_f32(vmaxq_f32(v, vdupq_n_f32(0.0f)), vdupq_n_f32(255.0f));
  return vcvtq_u32_f32(v);
}

static inline uint8x16_t narrow(uint32x4_t q[4]) {
  uint16x8_t lo = vcombine_u16(vmovn_u32(q[0]), vmovn_u32(q[1]));
  uint16x8_t hi = vcombine_u16(vmovn_u32(q[2]), vmovn_u32(q[3]));
  return vcombine_u8(vmovn_u16(lo), vmovn_u16(hi));
}

// 16 pixels: channels s[0..3] over d[0..dch-1], in place.
static inline __attribute__((always_inline)) void over16(const uint8x16_t *s, uint8x16_t *d, int dch, int spre, int dpre, float opacity) {
  const float32x4_t k = vdupq_n_f32(K), one = vdupq_n_f32(1.0f), zero = vdupq_n_f32(0.0f), full = vdupq_n_f32(255.0f);
  uint32x4_t out[4][4];
  for (int q = 0; q < 4; q++) {
    float32x4_t sa = vmulq_f32(lanes(s[3], q), k), c[4], b[4];
    for (int i = 0; i < 3; i++) {
      float32x4_t v = vmulq_f32(lanes(s[i], q), k);
      c[i] = spre ? v : vmulq_f32(v, sa);
    }
    c[3] = sa;
    for (int i = 0; i < 4; i++) c[i] = vmulq_n_f32(c[i], opacity);
    float32x4_t da = dch == 4 ? vmulq_f32(lanes(d[3], q), k) : one;
    for (int i = 0; i < 3; i++) {
      float32x4_t v = vmulq_f32(lanes(d[i], q), k);
      b[i] = (dch == 4 && dpre) ? v : vmulq_f32(v, da);
    }
    b[3] = da;
    float32x4_t kk = vsubq_f32(one, c[3]), o[4];
    for (int i = 0; i < 4; i++) o[i] = vaddq_f32(c[i], vmulq_f32(b[i], kk));
    float32x4_t a = vminq_f32(vmaxq_f32(o[3], zero), one);
    if (dch == 4 && !dpre) {
      float32x4_t r = vbslq_f32(vcgtq_f32(a, zero), vdivq_f32(one, a), zero);
      for (int i = 0; i < 3; i++) o[i] = vmulq_f32(o[i], r);
    }
    for (int i = 0; i < 3; i++) out[i][q] = samples(vmulq_f32(o[i], full));
    out[3][q] = samples(vmulq_f32(a, full));
  }
  for (int i = 0; i < dch; i++) d[i] = narrow(out[i]);
}

static inline __attribute__((always_inline)) void run(const uint8_t *src, uint8_t *dst, size_t n, int dch, int spre, int dpre, float opacity) {
  size_t i = 0;
  for (; i + 16 <= n; i += 16) {
    uint8x16x4_t s = vld4q_u8(src + i * 4);
    if (dch == 4) {
      uint8x16x4_t d = vld4q_u8(dst + i * 4);
      over16(s.val, d.val, 4, spre, dpre, opacity);
      vst4q_u8(dst + i * 4, d);
    } else {
      uint8x16x3_t d = vld3q_u8(dst + i * 3);
      over16(s.val, d.val, 3, spre, dpre, opacity);
      vst3q_u8(dst + i * 3, d);
    }
  }
  for (; i < n; i++) over_one(src + i * 4, dst + i * dch, dch, spre, dpre, opacity);
}
#else
static inline __attribute__((always_inline)) void run(const uint8_t *src, uint8_t *dst, size_t n, int dch, int spre, int dpre, float opacity) {
  for (size_t i = 0; i < n; i++) over_one(src + i * 4, dst + i * dch, dch, spre, dpre, opacity);
}
#endif

void dovo_draw_over8(const uint8_t *src, int src_pre, uint8_t *dst, int dst_channels, int dst_pre, size_t n, float opacity) {
  // Each case its own loop, the flags constant inside it.
  int spre = src_pre != 0;
  if (dst_channels == 3) {
    if (spre) run(src, dst, n, 3, 1, 0, opacity);
    else run(src, dst, n, 3, 0, 0, opacity);
  } else if (dst_pre) {
    if (spre) run(src, dst, n, 4, 1, 1, opacity);
    else run(src, dst, n, 4, 0, 1, opacity);
  } else {
    if (spre) run(src, dst, n, 4, 1, 0, opacity);
    else run(src, dst, n, 4, 0, 0, opacity);
  }
}
