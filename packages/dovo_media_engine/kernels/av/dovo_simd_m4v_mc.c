// OWNER: NAT-SIMD
//
// MPEG-4 Part 2 quarter-sample luma prediction (ISO/IEC 14496-2, 7.6.2.1) and one-point global
// motion compensation's bilinear prediction. Quarter-sample: an 8-tap half-sample filter
// (20, -6, 3, -1 on each side) along each row, the line mirrored past its ends, then the same
// down each column of that result; a quarter position averages the half-sample value with its
// integer neighbour (with the picture's rounding control). Each pass first lays the mirrored line
// out in a small buffer, so the filter itself is straight vector code over eight samples at a
// time in 16-bit lanes, and the saturating narrow is the final clip to 0...255.

#include "dovo_simd_vc1.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

static inline int mirror(int k, int n) { return k < 0 ? -1 - k : (k > n ? 2 * n + 1 - k : k); }

static inline uint8_t halfOne(const uint8_t *e, int x, int r) {
  const int sum = 20 * (e[x] + e[x + 1]) - 6 * (e[x - 1] + e[x + 2]) + 3 * (e[x - 2] + e[x + 3]) - (e[x - 3] + e[x + 4]);
  const int v = (sum + 16 - r) >> 5;
  return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}

// Half-sample values between e[x] and e[x + 1] for x in 0..<n (e has 3 samples before and 4 after).
static inline void halfLine(const uint8_t *e, uint8_t *out, int n, int r) {
  int x = 0;
#if defined(__aarch64__)
  const int16x8_t bias = vdupq_n_s16((int16_t)(16 - r));
  for (; x + 8 <= n; x += 8) {
    const int16x8_t m3 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x - 3)));
    const int16x8_t m2 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x - 2)));
    const int16x8_t m1 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x - 1)));
    const int16x8_t p0 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x)));
    const int16x8_t p1 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x + 1)));
    const int16x8_t p2 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x + 2)));
    const int16x8_t p3 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x + 3)));
    const int16x8_t p4 = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(e + x + 4)));
    int16x8_t sum = vmulq_n_s16(vaddq_s16(p0, p1), 20);
    sum = vmlsq_n_s16(sum, vaddq_s16(m1, p2), 6);
    sum = vmlaq_n_s16(sum, vaddq_s16(m2, p3), 3);
    sum = vsubq_s16(sum, vaddq_s16(m3, p4));
    vst1_u8(out + x, vqmovun_s16(vshrq_n_s16(vaddq_s16(sum, bias), 5)));
  }
#endif
  for (; x < n; x++) out[x] = halfOne(e, x, r);
}

// q: 0 integer, 1 average with the left/upper sample, 2 half, 3 average with the right/lower one.
static inline void quarterLine(const uint8_t *e, const uint8_t *half, uint8_t *out, int n, int q, int r) {
  const uint8_t *side = q == 1 ? e : e + 1;
  int x = 0;
#if defined(__aarch64__)
  for (; x + 8 <= n; x += 8) {
    const uint8x8_t a = vld1_u8(side + x), b = vld1_u8(half + x);
    vst1_u8(out + x, r ? vhadd_u8(a, b) : vrhadd_u8(a, b));
  }
#endif
  for (; x < n; x++) out[x] = (uint8_t)((side[x] + half[x] + 1 - r) >> 1);
}

void dovo_m4v_qpel(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int width, int height,
                   int qx, int qy, int rounding, int average) {
  // rows: height + 1 lines of width samples after the horizontal pass (stride 24).
  uint8_t rows[24 * 18], col[24 * 17];
  uint8_t ext[32], half[24];
  for (int y = 0; y <= height; y++) {
    const uint8_t *s = src + y * srcStride;
    uint8_t *o = rows + y * 24;
    if (qx == 0) {
      memcpy(o, s, (size_t)width);
      continue;
    }
    for (int k = -3; k <= width + 4; k++) ext[k + 3] = s[mirror(k, width)];
    if (qx == 2) {
      halfLine(ext + 3, o, width, rounding);
    } else {
      halfLine(ext + 3, half, width, rounding);
      quarterLine(ext + 3, half, o, width, qx, rounding);
    }
  }
  // Vertical: the same filter down the columns, rows mirrored at 0 and height.
  if (qy == 0) {
    for (int y = 0; y < height; y++) memcpy(col + y * 24, rows + y * 24, (size_t)width);
  } else {
    for (int y = 0; y < height; y++) {
      uint8_t *o = col + y * 24;
      const uint8_t *t[8];
      for (int k = 0; k < 8; k++) t[k] = rows + mirror(y - 3 + k, height) * 24;
      int x = 0;
#if defined(__aarch64__)
      const int16x8_t bias = vdupq_n_s16((int16_t)(16 - rounding));
      for (; x + 8 <= width; x += 8) {
        int16x8_t v[8];
        for (int k = 0; k < 8; k++) v[k] = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(t[k] + x)));
        int16x8_t sum = vmulq_n_s16(vaddq_s16(v[3], v[4]), 20);
        sum = vmlsq_n_s16(sum, vaddq_s16(v[2], v[5]), 6);
        sum = vmlaq_n_s16(sum, vaddq_s16(v[1], v[6]), 3);
        sum = vsubq_s16(sum, vaddq_s16(v[0], v[7]));
        const uint8x8_t h = vqmovun_s16(vshrq_n_s16(vaddq_s16(sum, bias), 5));
        if (qy == 2) {
          vst1_u8(o + x, h);
        } else {
          const uint8x8_t a = vld1_u8((qy == 1 ? t[3] : t[4]) + x);
          vst1_u8(o + x, rounding ? vhadd_u8(a, h) : vrhadd_u8(a, h));
        }
      }
#endif
      for (; x < width; x++) {
        const int sum = 20 * (t[3][x] + t[4][x]) - 6 * (t[2][x] + t[5][x]) + 3 * (t[1][x] + t[6][x]) - (t[0][x] + t[7][x]);
        int hv = (sum + 16 - rounding) >> 5;
        hv = hv < 0 ? 0 : (hv > 255 ? 255 : hv);
        o[x] = qy == 2 ? (uint8_t)hv : (uint8_t)(((qy == 1 ? t[3][x] : t[4][x]) + hv + 1 - rounding) >> 1);
      }
    }
  }
  for (int y = 0; y < height; y++) {
    const uint8_t *s = col + y * 24;
    uint8_t *d = dst + y * dstStride;
    int x = 0;
    if (average) {
#if defined(__aarch64__)
      for (; x + 8 <= width; x += 8) vst1_u8(d + x, vrhadd_u8(vld1_u8(d + x), vld1_u8(s + x)));
#endif
      for (; x < width; x++) d[x] = (uint8_t)((d[x] + s[x] + 1) >> 1);
    } else {
      memcpy(d, s, (size_t)width);
    }
  }
}

void dovo_m4v_bilinear(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int w, int h,
                       int fx, int fy, int shift, int rounding) {
  const int s = 1 << shift;
  const int a = (s - fx) * (s - fy), b = fx * (s - fy), c = (s - fx) * fy, d = fx * fy;
  const int bias = (1 << (2 * shift - 1)) - rounding;
  for (int y = 0; y < h; y++) {
    const uint8_t *p = src + y * srcStride, *q = p + srcStride;
    uint8_t *o = dst + y * dstStride;
    int x = 0;
#if defined(__aarch64__)
    // The weights sum to s * s <= 256, so every sum stays below 65536 in unsigned 16-bit lanes.
    if (shift <= 4) {
      const uint16x8_t vb = vdupq_n_u16((uint16_t)bias);
      const int16x8_t down = vdupq_n_s16((int16_t)-(2 * shift));
      for (; x + 8 <= w; x += 8) {
        uint16x8_t sum = vmulq_n_u16(vmovl_u8(vld1_u8(p + x)), (uint16_t)a);
        sum = vmlaq_n_u16(sum, vmovl_u8(vld1_u8(p + x + 1)), (uint16_t)b);
        sum = vmlaq_n_u16(sum, vmovl_u8(vld1_u8(q + x)), (uint16_t)c);
        sum = vmlaq_n_u16(sum, vmovl_u8(vld1_u8(q + x + 1)), (uint16_t)d);
        vst1_u8(o + x, vmovn_u16(vshlq_u16(vaddq_u16(sum, vb), down)));
      }
    }
#endif
    for (; x < w; x++) o[x] = (uint8_t)((a * p[x] + b * p[x + 1] + c * q[x] + d * q[x + 1] + bias) >> (2 * shift));
  }
}
