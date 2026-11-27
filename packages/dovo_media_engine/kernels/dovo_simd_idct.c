// OWNER: NAT-SIMD
//
// The 8x8 inverse DCT of the MPEG-family decoders: separable, cosines √2·cos(kπ/16) scaled by
// 2^14, 32-bit sums.
//
// - Rows: even part from coefficients 0, 2, 4, 6 plus a rounding term of 2^10, odd part from 1, 3,
//   5, 7; each output is (even ± odd) >> 11 kept to 16 bits.
// - Columns: the first input gets 32 added at 16 bits before its product (the rounding term,
//   2^19 / C4), the same butterflies, and each output is the top 16 bits of the 32-bit sum
//   shifted right by 4 more.
//
// This is the integer transform the reference decoder runs on arm64 for these codecs (and the one
// their main encoders use), so pictures match it exactly instead of drifting at the IEEE 1180
// error level. Every step wraps at 16 or 32 bits exactly as the Swift reference does
// (`MpegIdct.transformReference`).

#include "dovo_simd_idct.h"

enum { C1 = 22725, C2 = 21407, C3 = 19266, C4 = 16383, C5 = 12873, C6 = 8867, C7 = 4520 };

#if defined(__aarch64__)
#include <arm_neon.h>

// The eight butterfly sums of one pass for four lines: x[k] holds input k of each line.
static inline void sums4(const int16x4_t *x, int32x4_t bias, int32x4_t *s) {
  int32x4_t e = vmlal_n_s16(bias, x[0], C4);
  int32x4_t a0 = vmlal_n_s16(e, x[2], C2), a1 = vmlal_n_s16(e, x[2], C6);
  int32x4_t a2 = vmlsl_n_s16(e, x[2], C6), a3 = vmlsl_n_s16(e, x[2], C2);
  a0 = vmlal_n_s16(vmlal_n_s16(a0, x[4], C4), x[6], C6);
  a1 = vmlsl_n_s16(vmlsl_n_s16(a1, x[4], C4), x[6], C2);
  a2 = vmlal_n_s16(vmlsl_n_s16(a2, x[4], C4), x[6], C2);
  a3 = vmlsl_n_s16(vmlal_n_s16(a3, x[4], C4), x[6], C6);
  int32x4_t b0 = vmlal_n_s16(vmlal_n_s16(vmlal_n_s16(vmull_n_s16(x[1], C1), x[3], C3), x[5], C5), x[7], C7);
  int32x4_t b1 = vmlsl_n_s16(vmlsl_n_s16(vmlsl_n_s16(vmull_n_s16(x[1], C3), x[3], C7), x[5], C1), x[7], C5);
  int32x4_t b2 = vmlal_n_s16(vmlal_n_s16(vmlsl_n_s16(vmull_n_s16(x[1], C5), x[3], C1), x[5], C7), x[7], C3);
  int32x4_t b3 = vmlsl_n_s16(vmlal_n_s16(vmlsl_n_s16(vmull_n_s16(x[1], C7), x[3], C5), x[5], C3), x[7], C1);
  s[0] = vaddq_s32(a0, b0); s[7] = vsubq_s32(a0, b0);
  s[1] = vaddq_s32(a1, b1); s[6] = vsubq_s32(a1, b1);
  s[2] = vaddq_s32(a2, b2); s[5] = vsubq_s32(a2, b2);
  s[3] = vaddq_s32(a3, b3); s[4] = vsubq_s32(a3, b3);
}

static inline void transpose8(int16x8_t *r) {
  int16x8_t a0 = vtrn1q_s16(r[0], r[1]), a1 = vtrn2q_s16(r[0], r[1]);
  int16x8_t a2 = vtrn1q_s16(r[2], r[3]), a3 = vtrn2q_s16(r[2], r[3]);
  int16x8_t a4 = vtrn1q_s16(r[4], r[5]), a5 = vtrn2q_s16(r[4], r[5]);
  int16x8_t a6 = vtrn1q_s16(r[6], r[7]), a7 = vtrn2q_s16(r[6], r[7]);
  int32x4_t b0 = vtrn1q_s32(vreinterpretq_s32_s16(a0), vreinterpretq_s32_s16(a2));
  int32x4_t b2 = vtrn2q_s32(vreinterpretq_s32_s16(a0), vreinterpretq_s32_s16(a2));
  int32x4_t b1 = vtrn1q_s32(vreinterpretq_s32_s16(a1), vreinterpretq_s32_s16(a3));
  int32x4_t b3 = vtrn2q_s32(vreinterpretq_s32_s16(a1), vreinterpretq_s32_s16(a3));
  int32x4_t b4 = vtrn1q_s32(vreinterpretq_s32_s16(a4), vreinterpretq_s32_s16(a6));
  int32x4_t b6 = vtrn2q_s32(vreinterpretq_s32_s16(a4), vreinterpretq_s32_s16(a6));
  int32x4_t b5 = vtrn1q_s32(vreinterpretq_s32_s16(a5), vreinterpretq_s32_s16(a7));
  int32x4_t b7 = vtrn2q_s32(vreinterpretq_s32_s16(a5), vreinterpretq_s32_s16(a7));
#define LO(x, y) vreinterpretq_s16_s64(vtrn1q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
#define HI(x, y) vreinterpretq_s16_s64(vtrn2q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
  r[0] = LO(b0, b4); r[4] = HI(b0, b4);
  r[1] = LO(b1, b5); r[5] = HI(b1, b5);
  r[2] = LO(b2, b6); r[6] = HI(b2, b6);
  r[3] = LO(b3, b7); r[7] = HI(b3, b7);
#undef LO
#undef HI
}

// Rows then columns: out[k] is output row k (raster), residuals.
static inline void transform(const int16_t *block, int16x8_t *out) {
  int16x8_t r[8];
  for (int i = 0; i < 8; i++) r[i] = vld1q_s16(block + i * 8);
  transpose8(r);  // r[k]: coefficient k of rows 0-7
  int16x4_t lo[8], hi[8];
  for (int k = 0; k < 8; k++) { lo[k] = vget_low_s16(r[k]); hi[k] = vget_high_s16(r[k]); }
  int32x4_t sl[8], sh[8], rowBias = vdupq_n_s32(1 << 10);
  sums4(lo, rowBias, sl);
  sums4(hi, rowBias, sh);
  int16x8_t t[8];
  for (int k = 0; k < 8; k++) t[k] = vcombine_s16(vshrn_n_s32(sl[k], 11), vshrn_n_s32(sh[k], 11));
  transpose8(t);  // t[r]: row r's results, one column per lane
  t[0] = vaddq_s16(t[0], vdupq_n_s16(32));
  for (int k = 0; k < 8; k++) { lo[k] = vget_low_s16(t[k]); hi[k] = vget_high_s16(t[k]); }
  int32x4_t zero = vdupq_n_s32(0);
  sums4(lo, zero, sl);
  sums4(hi, zero, sh);
  for (int k = 0; k < 8; k++) out[k] = vshrq_n_s16(vcombine_s16(vshrn_n_s32(sl[k], 16), vshrn_n_s32(sh[k], 16)), 4);
}

void dovo_idct8(int16_t *block) {
  int16x8_t out[8];
  transform(block, out);
  for (int k = 0; k < 8; k++) vst1q_s16(block + k * 8, out[k]);
}

void dovo_idct8_store(int16_t *block, uint8_t *dst, ptrdiff_t stride, int add) {
  int16x8_t out[8];
  transform(block, out);
  int16x8_t zero = vdupq_n_s16(0);
  for (int k = 0; k < 8; k++) {
    vst1q_s16(block + k * 8, zero);
    uint8_t *d = dst + k * stride;
    int16x8_t v = out[k];
    if (add) v = vaddq_s16(v, vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))));
    vst1_u8(d, vqmovun_s16(v));
  }
}

#else  // Plain C, one line at a time.

static void sums1(const int16_t *x, int32_t bias, int32_t *s) {
#define M(a, k) ((uint32_t)(int32_t)(a) * (uint32_t)(k))
  uint32_t e = (uint32_t)bias + M(x[0], C4);
  uint32_t a0 = e + M(x[2], C2) + M(x[4], C4) + M(x[6], C6);
  uint32_t a1 = e + M(x[2], C6) - M(x[4], C4) - M(x[6], C2);
  uint32_t a2 = e - M(x[2], C6) - M(x[4], C4) + M(x[6], C2);
  uint32_t a3 = e - M(x[2], C2) + M(x[4], C4) - M(x[6], C6);
  uint32_t b0 = M(x[1], C1) + M(x[3], C3) + M(x[5], C5) + M(x[7], C7);
  uint32_t b1 = M(x[1], C3) - M(x[3], C7) - M(x[5], C1) - M(x[7], C5);
  uint32_t b2 = M(x[1], C5) - M(x[3], C1) + M(x[5], C7) + M(x[7], C3);
  uint32_t b3 = M(x[1], C7) - M(x[3], C5) + M(x[5], C3) - M(x[7], C1);
#undef M
  s[0] = (int32_t)(a0 + b0); s[7] = (int32_t)(a0 - b0);
  s[1] = (int32_t)(a1 + b1); s[6] = (int32_t)(a1 - b1);
  s[2] = (int32_t)(a2 + b2); s[5] = (int32_t)(a2 - b2);
  s[3] = (int32_t)(a3 + b3); s[4] = (int32_t)(a3 - b3);
}

static void transform(const int16_t *block, int16_t *out) {
  int16_t t[64];
  for (int r = 0; r < 8; r++) {
    int32_t s[8];
    sums1(block + r * 8, 1 << 10, s);
    for (int k = 0; k < 8; k++) t[r * 8 + k] = (int16_t)(s[k] >> 11);
  }
  for (int c = 0; c < 8; c++) {
    int16_t x[8];
    for (int r = 0; r < 8; r++) x[r] = t[r * 8 + c];
    x[0] = (int16_t)(x[0] + 32);
    int32_t s[8];
    sums1(x, 0, s);
    for (int k = 0; k < 8; k++) out[k * 8 + c] = (int16_t)((int16_t)(s[k] >> 16) >> 4);
  }
}

void dovo_idct8(int16_t *block) {
  int16_t out[64];
  transform(block, out);
  for (int i = 0; i < 64; i++) block[i] = out[i];
}

void dovo_idct8_store(int16_t *block, uint8_t *dst, ptrdiff_t stride, int add) {
  int16_t out[64];
  transform(block, out);
  for (int i = 0; i < 64; i++) {
    block[i] = 0;
    uint8_t *d = dst + (i >> 3) * stride + (i & 7);
    int v = out[i] + (add ? *d : 0);
    *d = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
  }
}

#endif
