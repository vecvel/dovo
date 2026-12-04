// The JPEG kernels for 8-bit samples (dovo_simd_jpeg.h).
//
// Both transforms are the separable 8-point factorisation with 13-bit fixed-point constants that
// the Rust path uses (core/image/src/formats/jpeg/idct.rs and fdct.rs). Here each output of one
// 8-point pass is written as a sum of its inputs times combined weights, which is the same number
// whenever nothing overflows. The largest output's weights add up to 61214 < 2^16, so with every
// input in 16 bits each partial sum stays below 2^31: in 32-bit lanes the results equal the Rust
// path's exactly. The inverse transform checks its inputs and its intermediate values for 16 bits
// and leaves anything else (damaged data) to the scalar path.

#include "dovo_simd_jpeg.h"

// Combined weights of one 8-point inverse pass (times 2^13). Even part: outputs 0-3 before the
// odd part is added (0-3) or taken away (7-4), from inputs 0, 2, 4 and 6.
enum {
  K0 = 8192,            // input 0 and 4
  KE2A = 10703,         // input 2 into even 0 and 3
  KE2B = 4433,          // input 2 into even 1 and 2; input 6 into even 0 and 3
  KE6B = 10704,         // input 6 into even 1 and 2
};
// Odd part: ODD[k][j] is input 2j+1's weight in odd sum k (paired with even sum k).
static const int16_t ODD[4][4] = {
    {11363, 9633, 6437, 2260},
    {9633, -2259, -11362, -6436},
    {6437, -11362, 2261, 9633},
    {2260, -6436, 9633, -11363},
};

static inline uint8_t range_limit(int32_t x) {
  // The scalar path's table: centred values to samples, clamped, wrapping every 1024.
  int32_t u = ((x + 512) & 1023) - 512 + 128;
  return (uint8_t)(u < 0 ? 0 : u > 255 ? 255 : u);
}

// A block with no AC coefficient is flat: the scalar path's value, 32-bit wrap included.
static void flat(int32_t dc, int32_t q, uint8_t *out, ptrdiff_t stride) {
  int32_t ws = (int32_t)(uint32_t)((uint64_t)((int64_t)dc * q) << 2);
  uint8_t v = range_limit((int32_t)(((int64_t)ws + 16) >> 5));
  for (int r = 0; r < 8; r++)
    for (int k = 0; k < 8; k++) out[r * stride + k] = v;
}


#if defined(__aarch64__)
#include <arm_neon.h>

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

// One inverse pass over four lines: x[k] holds input k of each line, s[k] gets output k (times
// 2^13, not yet descaled).
static inline void inverse4(const int16x4_t *x, int32x4_t *s) {
  int32x4_t p = vshll_n_s16(x[0], 13), q = vshll_n_s16(x[4], 13);
  int32x4_t t0 = vaddq_s32(p, q), t1 = vsubq_s32(p, q);
  int32x4_t t3 = vmlal_n_s16(vmull_n_s16(x[2], KE2A), x[6], KE2B);
  int32x4_t t2 = vmlsl_n_s16(vmull_n_s16(x[2], KE2B), x[6], KE6B);
  int32x4_t e[4] = {vaddq_s32(t0, t3), vaddq_s32(t1, t2), vsubq_s32(t1, t2), vsubq_s32(t0, t3)};
  for (int k = 0; k < 4; k++) {
    int32x4_t o = vmull_n_s16(x[1], ODD[k][0]);
    o = vmlal_n_s16(o, x[3], ODD[k][1]);
    o = vmlal_n_s16(o, x[5], ODD[k][2]);
    o = vmlal_n_s16(o, x[7], ODD[k][3]);
    s[k] = vaddq_s32(e[k], o);
    s[7 - k] = vsubq_s32(e[k], o);
  }
}

// The same when inputs 4-7 are zero (most blocks: their high frequencies are gone).
static inline void inverse4_low(const int16x4_t *x, int32x4_t *s) {
  int32x4_t t0 = vshll_n_s16(x[0], 13);
  int32x4_t t3 = vmull_n_s16(x[2], KE2A), t2 = vmull_n_s16(x[2], KE2B);
  int32x4_t e[4] = {vaddq_s32(t0, t3), vaddq_s32(t0, t2), vsubq_s32(t0, t2), vsubq_s32(t0, t3)};
  for (int k = 0; k < 4; k++) {
    int32x4_t o = vmlal_n_s16(vmull_n_s16(x[1], ODD[k][0]), x[3], ODD[k][1]);
    s[k] = vaddq_s32(e[k], o);
    s[7 - k] = vsubq_s32(e[k], o);
  }
}

// One inverse pass over the eight lanes of x, descaled by `n` bits into s (low, high halves).
#define INVERSE8(x, n, s_lo, s_hi)                                                     \
  do {                                                                                 \
    int16x4_t l_[8], h_[8];                                                            \
    for (int k = 0; k < 8; k++) {                                                      \
      l_[k] = vget_low_s16(x[k]);                                                      \
      h_[k] = vget_high_s16(x[k]);                                                     \
    }                                                                                  \
    int16x8_t high_ = vorrq_s16(vorrq_s16(x[4], x[5]), vorrq_s16(x[6], x[7]));         \
    if (vmaxvq_u16(vreinterpretq_u16_s16(high_)) == 0) {                               \
      inverse4_low(l_, s_lo);                                                          \
      inverse4_low(h_, s_hi);                                                          \
    } else {                                                                           \
      inverse4(l_, s_lo);                                                              \
      inverse4(h_, s_hi);                                                              \
    }                                                                                  \
    for (int k = 0; k < 8; k++) {                                                      \
      s_lo[k] = vrshrq_n_s32(s_lo[k], n);                                              \
      s_hi[k] = vrshrq_n_s32(s_hi[k], n);                                              \
    }                                                                                  \
  } while (0)

int dovo_img_jpeg_idct(const int16_t *coef, const int16_t *quant, int32_t qmax, uint8_t *out, ptrdiff_t stride) {
  int16x8_t x[8];
  for (int r = 0; r < 8; r++) x[r] = vld1q_s16(coef + r * 8);
  int16x8_t ac = vsetq_lane_s16(0, x[0], 0);
  uint16x8_t big = vreinterpretq_u16_s16(vabsq_s16(x[0]));
  for (int r = 1; r < 8; r++) {
    ac = vorrq_s16(ac, x[r]);
    big = vmaxq_u16(big, vreinterpretq_u16_s16(vabsq_s16(x[r])));
  }
  if (vmaxvq_u16(vreinterpretq_u16_s16(ac)) == 0) {
    flat(coef[0], quant[0], out, stride);
    return 1;
  }
  if ((int32_t)vmaxvq_u16(big) * qmax <= 32767) {
    // No product can leave 16 bits (the usual case).
    for (int r = 0; r < 8; r++) x[r] = vmulq_s16(x[r], vld1q_s16(quant + r * 8));
  } else {
    int32x4_t hi_ = vdupq_n_s32(0), lo_ = hi_;
    for (int r = 0; r < 8; r++) {
      int16x8_t q = vld1q_s16(quant + r * 8);
      int32x4_t a = vmull_s16(vget_low_s16(x[r]), vget_low_s16(q)), b = vmull_high_s16(x[r], q);
      hi_ = vmaxq_s32(hi_, vmaxq_s32(a, b));
      lo_ = vminq_s32(lo_, vminq_s32(a, b));
      x[r] = vcombine_s16(vmovn_s32(a), vmovn_s32(b));
    }
    if (vmaxvq_s32(hi_) > 32767 || vminvq_s32(lo_) < -32768) return 0;
  }
  // Columns: lane j of x[r] is row r, column j.
  int32x4_t sl[8], sh[8];
  INVERSE8(x, 11, sl, sh);
  int32x4_t hi = sl[0], lo = sl[0];
  for (int k = 0; k < 8; k++) {
    hi = vmaxq_s32(hi, vmaxq_s32(sl[k], sh[k]));
    lo = vminq_s32(lo, vminq_s32(sl[k], sh[k]));
    x[k] = vcombine_s16(vmovn_s32(sl[k]), vmovn_s32(sh[k]));
  }
  if (vmaxvq_s32(hi) > 32767 || vminvq_s32(lo) < -32768) return 0;
  // Rows: after the transpose, lane r of x[k] is row r's input k.
  transpose8(x);
  INVERSE8(x, 18, sl, sh);
  const int16x8_t add = vdupq_n_s16(512), mask = vdupq_n_s16(1023), sub = vdupq_n_s16(512 - 128);
  for (int k = 0; k < 8; k++) {
    // Results are within 2^13: the range limit's wrap and clamp in 16 bits.
    int16x8_t v = vcombine_s16(vmovn_s32(sl[k]), vmovn_s32(sh[k]));
    x[k] = vsubq_s16(vandq_s16(vaddq_s16(v, add), mask), sub);
  }
  transpose8(x);
  for (int r = 0; r < 8; r++) vst1_u8(out + r * stride, vqmovun_s16(x[r]));
  return 1;
}

// One forward pass over four lines (x[k]: input k), each output weighted sum in 32 bits.
// Even outputs 0 and 4 come back unscaled, the others times 2^13.
static inline void forward4(const int16x4_t *d, int32x4_t *s) {
  int16x4_t t0 = vadd_s16(d[0], d[7]), t7 = vsub_s16(d[0], d[7]);
  int16x4_t t1 = vadd_s16(d[1], d[6]), t6 = vsub_s16(d[1], d[6]);
  int16x4_t t2 = vadd_s16(d[2], d[5]), t5 = vsub_s16(d[2], d[5]);
  int16x4_t t3 = vadd_s16(d[3], d[4]), t4 = vsub_s16(d[3], d[4]);
  int16x4_t t10 = vadd_s16(t0, t3), t13 = vsub_s16(t0, t3);
  int16x4_t t11 = vadd_s16(t1, t2), t12 = vsub_s16(t1, t2);
  s[0] = vaddl_s16(t10, t11);
  s[4] = vsubl_s16(t10, t11);
  s[2] = vmlal_n_s16(vmull_n_s16(t13, KE2A), t12, KE2B);
  s[6] = vmlsl_n_s16(vmull_n_s16(t13, KE2B), t12, KE6B);
  // The odd outputs are the inverse's odd sums read the other way round.
  const int16x4_t t[4] = {t7, t6, t5, t4};
  for (int k = 0; k < 4; k++) {
    int32x4_t o = vmull_n_s16(t[0], ODD[0][k]);
    o = vmlal_n_s16(o, t[1], ODD[1][k]);
    o = vmlal_n_s16(o, t[2], ODD[2][k]);
    o = vmlal_n_s16(o, t[3], ODD[3][k]);
    s[2 * k + 1] = o;
  }
}

void dovo_img_jpeg_fdct(const uint8_t *samples, ptrdiff_t stride, int32_t *out) {
  int16x8_t x[8];
  for (int r = 0; r < 8; r++) x[r] = vreinterpretq_s16_u16(vsubl_u8(vld1_u8(samples + r * stride), vdup_n_u8(128)));
  // Rows: after the transpose, lane r of x[k] is row r's sample k.
  transpose8(x);
  int32x4_t sl[8], sh[8];
  int16x4_t l[8], h[8];
  for (int k = 0; k < 8; k++) {
    l[k] = vget_low_s16(x[k]);
    h[k] = vget_high_s16(x[k]);
  }
  forward4(l, sl);
  forward4(h, sh);
  for (int k = 0; k < 8; k++) {
    if (k == 0 || k == 4) {
      x[k] = vcombine_s16(vmovn_s32(vshlq_n_s32(sl[k], 2)), vmovn_s32(vshlq_n_s32(sh[k], 2)));
    } else {
      x[k] = vcombine_s16(vrshrn_n_s32(sl[k], 11), vrshrn_n_s32(sh[k], 11));
    }
  }
  // Columns: lane j of x[r] is the intermediate row r, column j.
  transpose8(x);
  for (int k = 0; k < 8; k++) {
    l[k] = vget_low_s16(x[k]);
    h[k] = vget_high_s16(x[k]);
  }
  forward4(l, sl);
  forward4(h, sh);
  for (int k = 0; k < 8; k++) {
    int n = (k == 0 || k == 4) ? 2 : 15;
    int32x4_t a = n == 2 ? vrshrq_n_s32(sl[k], 2) : vrshrq_n_s32(sl[k], 15);
    int32x4_t b = n == 2 ? vrshrq_n_s32(sh[k], 2) : vrshrq_n_s32(sh[k], 15);
    vst1q_s32(out + k * 8, a);
    vst1q_s32(out + k * 8 + 4, b);
  }
}

void dovo_img_jpeg_up_h2v1(const uint8_t *in, size_t width, uint8_t *out) {
  out[0] = in[0];
  out[1] = (uint8_t)((in[0] * 3 + in[1] + 2) >> 2);
  size_t i = 1;
  const uint16x8_t one = vdupq_n_u16(1);
  for (; i + 9 <= width; i += 8) {
    uint8x8_t p = vld1_u8(in + i - 1), c = vld1_u8(in + i), n = vld1_u8(in + i + 1);
    uint16x8_t c3 = vmull_u8(c, vdup_n_u8(3));
    uint8x8x2_t o;
    o.val[0] = vshrn_n_u16(vaddq_u16(vaddw_u8(c3, p), one), 2);
    o.val[1] = vrshrn_n_u16(vaddw_u8(c3, n), 2);
    vst2_u8(out + 2 * i, o);
  }
  for (; i + 1 < width; i++) {
    int v = in[i] * 3;
    out[2 * i] = (uint8_t)((v + in[i - 1] + 1) >> 2);
    out[2 * i + 1] = (uint8_t)((v + in[i + 1] + 2) >> 2);
  }
  size_t l = width - 1;
  out[2 * l] = (uint8_t)((in[l] * 3 + in[l - 1] + 1) >> 2);
  out[2 * l + 1] = in[l];
}

void dovo_img_jpeg_up_h2v2(const uint8_t *near, const uint8_t *far, size_t width, uint8_t *out) {
#define SUM(i) (near[i] * 3 + far[i])
  int this = SUM(0), next = SUM(1);
  out[0] = (uint8_t)((this * 4 + 8) >> 4);
  out[1] = (uint8_t)((this * 3 + next + 7) >> 4);
  size_t i = 1;
  const uint8x8_t three = vdup_n_u8(3);
  const uint16x8_t seven = vdupq_n_u16(7);
  for (; i + 9 <= width; i += 8) {
    uint16x8_t p = vmlal_u8(vmovl_u8(vld1_u8(far + i - 1)), vld1_u8(near + i - 1), three);
    uint16x8_t c = vmlal_u8(vmovl_u8(vld1_u8(far + i)), vld1_u8(near + i), three);
    uint16x8_t n = vmlal_u8(vmovl_u8(vld1_u8(far + i + 1)), vld1_u8(near + i + 1), three);
    uint16x8_t c3 = vmulq_n_u16(c, 3);
    uint8x8x2_t o;
    o.val[0] = vrshrn_n_u16(vaddq_u16(c3, p), 4);
    o.val[1] = vshrn_n_u16(vaddq_u16(vaddq_u16(c3, n), seven), 4);
    vst2_u8(out + 2 * i, o);
  }
  int last = SUM(i - 1);
  this = SUM(i);
  for (; i + 1 < width; i++) {
    next = SUM(i + 1);
    out[2 * i] = (uint8_t)((this * 3 + last + 8) >> 4);
    out[2 * i + 1] = (uint8_t)((this * 3 + next + 7) >> 4);
    last = this;
    this = next;
  }
  size_t l = width - 1;
  out[2 * l] = (uint8_t)((this * 3 + last + 8) >> 4);
  out[2 * l + 1] = (uint8_t)((this * 4 + 7) >> 4);
#undef SUM
}

// Y'CbCr to RGB with the 16-bit fixed-point JFIF factors 91881, -22554, -46802 and 116130,
// each split into a whole multiple of 2^16 and a 16-bit rest so the products fit 16x16 bits:
// R = Y + Cr + (26345 Cr + 2^15) >> 16, G = Y - Cr + (-22554 Cb + 18734 Cr + 2^15) >> 16,
// B = Y + 2 Cb + (-14942 Cb + 2^15) >> 16 (Cb and Cr centred on zero).
void dovo_img_jpeg_ycc_rgb(const uint8_t *y, const uint8_t *cb, const uint8_t *cr, size_t width, uint8_t *out) {
  size_t x = 0;
  const int32x4_t half = vdupq_n_s32(1 << 15);
  const uint8x8_t mid = vdup_n_u8(128);
  for (; x + 8 <= width; x += 8) {
    int16x8_t yy = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(y + x)));
    int16x8_t b = vreinterpretq_s16_u16(vsubl_u8(vld1_u8(cb + x), mid));
    int16x8_t r = vreinterpretq_s16_u16(vsubl_u8(vld1_u8(cr + x), mid));
    int16x4_t bl = vget_low_s16(b), bh = vget_high_s16(b), rl = vget_low_s16(r), rh = vget_high_s16(r);
    int16x8_t tr = vcombine_s16(vaddhn_s32(vmull_n_s16(rl, 26345), half), vaddhn_s32(vmull_n_s16(rh, 26345), half));
    int16x8_t tb = vcombine_s16(vaddhn_s32(vmull_n_s16(bl, -14942), half), vaddhn_s32(vmull_n_s16(bh, -14942), half));
    int16x8_t tg = vcombine_s16(vaddhn_s32(vmlal_n_s16(vmull_n_s16(bl, -22554), rl, 18734), half),
                                vaddhn_s32(vmlal_n_s16(vmull_n_s16(bh, -22554), rh, 18734), half));
    uint8x8x3_t o;
    o.val[0] = vqmovun_s16(vaddq_s16(vaddq_s16(yy, r), tr));
    o.val[1] = vqmovun_s16(vaddq_s16(vsubq_s16(yy, r), tg));
    o.val[2] = vqmovun_s16(vaddq_s16(vaddq_s16(yy, vshlq_n_s16(b, 1)), tb));
    vst3_u8(out + 3 * x, o);
  }
  for (; x < width; x++) {
    int b = cb[x] - 128, r = cr[x] - 128, yy = y[x];
    int rv = yy + r + ((26345 * r + (1 << 15)) >> 16);
    int gv = yy - r + ((-22554 * b + 18734 * r + (1 << 15)) >> 16);
    int bv = yy + 2 * b + ((-14942 * b + (1 << 15)) >> 16);
    out[3 * x] = (uint8_t)(rv < 0 ? 0 : rv > 255 ? 255 : rv);
    out[3 * x + 1] = (uint8_t)(gv < 0 ? 0 : gv > 255 ? 255 : gv);
    out[3 * x + 2] = (uint8_t)(bv < 0 ? 0 : bv > 255 ? 255 : bv);
  }
}

// Byte shuffles that read a block's 16-bit values in zigzag order: output vector j takes from
// rows 0-3 (LO) or rows 4-7 (HI); 255 picks nothing.
static const uint8_t ZIGZAG_LO[8][16] = {
    {0, 1, 2, 3, 16, 17, 32, 33, 18, 19, 4, 5, 6, 7, 20, 21},
    {34, 35, 48, 49, 255, 255, 50, 51, 36, 37, 22, 23, 8, 9, 10, 11},
    {24, 25, 38, 39, 52, 53, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
    {54, 55, 40, 41, 26, 27, 12, 13, 14, 15, 28, 29, 42, 43, 56, 57},
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
    {58, 59, 44, 45, 30, 31, 46, 47, 60, 61, 255, 255, 255, 255, 255, 255},
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 62, 63, 255, 255, 255, 255},
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
};
static const uint8_t ZIGZAG_HI[8][16] = {
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
    {255, 255, 255, 255, 0, 1, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
    {255, 255, 255, 255, 255, 255, 2, 3, 16, 17, 32, 33, 18, 19, 4, 5},
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255},
    {6, 7, 20, 21, 34, 35, 48, 49, 50, 51, 36, 37, 22, 23, 8, 9},
    {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 10, 11, 24, 25, 38, 39},
    {52, 53, 54, 55, 40, 41, 26, 27, 12, 13, 255, 255, 14, 15, 28, 29},
    {42, 43, 56, 57, 58, 59, 44, 45, 30, 31, 46, 47, 60, 61, 62, 63},
};

void dovo_img_jpeg_quantise(const int32_t *coef, const uint16_t *half, const uint16_t *recip, const uint16_t *shift, int16_t *out) {
  uint8x16_t q[8];
  const uint32x4_t limit = vdupq_n_u32(1023);
  for (int i = 0; i < 64; i += 8) {
    int32x4_t c0 = vld1q_s32(coef + i), c1 = vld1q_s32(coef + i + 4);
    uint16x8_t h = vld1q_u16(half + i), m = vld1q_u16(recip + i);
    int16x8_t sh = vnegq_s16(vreinterpretq_s16_u16(vld1q_u16(shift + i)));
    // (|c| + half) / 8, then times the reciprocal and shifted: the quotient by q.
    uint32x4_t a0 = vshrq_n_u32(vaddw_u16(vreinterpretq_u32_s32(vabsq_s32(c0)), vget_low_u16(h)), 3);
    uint32x4_t a1 = vshrq_n_u32(vaddw_high_u16(vreinterpretq_u32_s32(vabsq_s32(c1)), h), 3);
    uint32x4_t v0 = vshlq_u32(vmull_u16(vmovn_u32(a0), vget_low_u16(m)), vmovl_s16(vget_low_s16(sh)));
    uint32x4_t v1 = vshlq_u32(vmull_high_u16(vcombine_u16(vmovn_u32(a0), vmovn_u32(a1)), m), vmovl_high_s16(sh));
    int16x8_t v = vreinterpretq_s16_u16(vcombine_u16(vmovn_u32(vminq_u32(v0, limit)), vmovn_u32(vminq_u32(v1, limit))));
    // The sign back: negative coefficients give negative steps.
    int16x8_t neg = vcombine_s16(vmovn_s32(vshrq_n_s32(c0, 31)), vmovn_s32(vshrq_n_s32(c1, 31)));
    q[i / 8] = vreinterpretq_u8_s16(vsubq_s16(veorq_s16(v, neg), neg));
  }
  const uint8x16x4_t lo = {{q[0], q[1], q[2], q[3]}}, hi = {{q[4], q[5], q[6], q[7]}};
  for (int j = 0; j < 8; j++) {
    uint8x16_t v = vorrq_u8(vqtbl4q_u8(lo, vld1q_u8(ZIGZAG_LO[j])), vqtbl4q_u8(hi, vld1q_u8(ZIGZAG_HI[j])));
    vst1q_s16(out + 8 * j, vreinterpretq_s16_u8(v));
  }
}

uint64_t dovo_img_jpeg_nonzero(const int16_t *blk) {
  // One byte per coefficient (0xFF where nonzero), then one bit each.
  uint8x16_t b[4];
  for (int i = 0; i < 4; i++) {
    uint16x8_t lo = vtstq_s16(vld1q_s16(blk + 16 * i), vld1q_s16(blk + 16 * i));
    uint16x8_t hi = vtstq_s16(vld1q_s16(blk + 16 * i + 8), vld1q_s16(blk + 16 * i + 8));
    b[i] = vcombine_u8(vmovn_u16(lo), vmovn_u16(hi));
  }
  const uint8x16_t weights = {1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
  uint64_t mask = 0;
  for (int i = 0; i < 4; i++) {
    uint8x16_t w = vandq_u8(b[i], weights);
    uint8x8_t pair = vpadd_u8(vget_low_u8(w), vget_high_u8(w));
    pair = vpadd_u8(pair, pair);
    pair = vpadd_u8(pair, pair);
    mask |= (uint64_t)vget_lane_u16(vreinterpret_u16_u8(pair), 0) << (16 * i);
  }
  return mask;
}

void dovo_img_jpeg_rgb_ycc(const uint8_t *src, size_t width, int channels, int bgr, uint8_t *y, uint8_t *cb, uint8_t *cr) {
  size_t x = 0;
  const uint32x4_t ybias = vdupq_n_u32(32768), cbias = vdupq_n_u32((128u << 16) + 32767);
  for (; x + 8 <= width; x += 8) {
    uint8x8_t r8, g8, b8;
    if (channels == 4) {
      uint8x8x4_t p = vld4_u8(src + 4 * x);
      r8 = p.val[0]; g8 = p.val[1]; b8 = p.val[2];
    } else {
      uint8x8x3_t p = vld3_u8(src + 3 * x);
      r8 = p.val[0]; g8 = p.val[1]; b8 = p.val[2];
    }
    if (bgr) {
      uint8x8_t t = r8; r8 = b8; b8 = t;
    }
    uint16x8_t r = vmovl_u8(r8), g = vmovl_u8(g8), b = vmovl_u8(b8);
    // Every partial sum stays positive, so the arithmetic is unsigned.
#define CHANNEL(out, first, k1, second, k2, third, k3, bias, op2, op3)                                         \
    do {                                                                                                     \
      uint32x4_t lo = op3(op2(vmlal_n_u16(bias, vget_low_u16(first), k1), vget_low_u16(second), k2), vget_low_u16(third), k3); \
      uint32x4_t hi = op3(op2(vmlal_n_u16(bias, vget_high_u16(first), k1), vget_high_u16(second), k2), vget_high_u16(third), k3); \
      vst1_u8(out + x, vmovn_u16(vcombine_u16(vshrn_n_u32(lo, 16), vshrn_n_u32(hi, 16))));                   \
    } while (0)
    CHANNEL(y, r, 19595, g, 38470, b, 7471, ybias, vmlal_n_u16, vmlal_n_u16);
    CHANNEL(cb, b, 32768, r, 11059, g, 21709, cbias, vmlsl_n_u16, vmlsl_n_u16);
    CHANNEL(cr, r, 32768, g, 27439, b, 5329, cbias, vmlsl_n_u16, vmlsl_n_u16);
#undef CHANNEL
  }
  for (; x < width; x++) {
    const uint8_t *p = src + (size_t)channels * x;
    int r = p[bgr ? 2 : 0], g = p[1], b = p[bgr ? 0 : 2];
    y[x] = (uint8_t)((19595 * r + 38470 * g + 7471 * b + 32768) >> 16);
    cb[x] = (uint8_t)((-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16);
    cr[x] = (uint8_t)((32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16);
  }
}

#else  // Plain C.

// Natural position of each zigzag index.
static const uint8_t ZIGZAG[64] = {
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48,
    41, 34, 27, 20, 13, 6,  7,  14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23,
    30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};


static inline int32_t round_shift(int32_t x, int n) { return (int32_t)(((int64_t)x + (1 << (n - 1))) >> n); }

// One inverse pass over one line of 8 inputs; false when an input doesn't fit 16 bits.
static int inverse1(const int32_t *x, int32_t *s) {
  for (int k = 0; k < 8; k++) {
    if (x[k] < -32768 || x[k] > 32767) return 0;
  }
  int32_t t0 = (x[0] + x[4]) * K0, t1 = (x[0] - x[4]) * K0;
  int32_t t3 = x[2] * KE2A + x[6] * KE2B, t2 = x[2] * KE2B - x[6] * KE6B;
  int32_t e[4] = {t0 + t3, t1 + t2, t1 - t2, t0 - t3};
  for (int k = 0; k < 4; k++) {
    int32_t o = x[1] * ODD[k][0] + x[3] * ODD[k][1] + x[5] * ODD[k][2] + x[7] * ODD[k][3];
    s[k] = e[k] + o;
    s[7 - k] = e[k] - o;
  }
  return 1;
}

int dovo_img_jpeg_idct(const int16_t *coef, const int16_t *quant, int32_t qmax, uint8_t *out, ptrdiff_t stride) {
  (void)qmax;
  int any = 0;
  for (int i = 1; i < 64; i++) any |= coef[i];
  if (!any) {
    flat(coef[0], quant[0], out, stride);
    return 1;
  }
  int32_t ws[64];
  for (int c = 0; c < 8; c++) {
    int32_t x[8], s[8];
    for (int r = 0; r < 8; r++) x[r] = coef[r * 8 + c] * quant[r * 8 + c];
    if (!inverse1(x, s)) return 0;
    for (int r = 0; r < 8; r++) ws[r * 8 + c] = round_shift(s[r], 11);
  }
  int32_t rows[64];
  for (int r = 0; r < 8; r++) {
    if (!inverse1(ws + r * 8, rows + r * 8)) return 0;
  }
  for (int r = 0; r < 8; r++) {
    for (int k = 0; k < 8; k++) out[r * stride + k] = range_limit(round_shift(rows[r * 8 + k], 18));
  }
  return 1;
}

static void forward1(const int32_t *d, int32_t *s) {
  int32_t t0 = d[0] + d[7], t7 = d[0] - d[7], t1 = d[1] + d[6], t6 = d[1] - d[6];
  int32_t t2 = d[2] + d[5], t5 = d[2] - d[5], t3 = d[3] + d[4], t4 = d[3] - d[4];
  int32_t t10 = t0 + t3, t13 = t0 - t3, t11 = t1 + t2, t12 = t1 - t2;
  s[0] = t10 + t11;
  s[4] = t10 - t11;
  s[2] = t13 * KE2A + t12 * KE2B;
  s[6] = t13 * KE2B - t12 * KE6B;
  const int32_t t[4] = {t7, t6, t5, t4};
  for (int k = 0; k < 4; k++) s[2 * k + 1] = t[0] * ODD[0][k] + t[1] * ODD[1][k] + t[2] * ODD[2][k] + t[3] * ODD[3][k];
}

void dovo_img_jpeg_fdct(const uint8_t *samples, ptrdiff_t stride, int32_t *out) {
  int32_t ws[64];
  for (int r = 0; r < 8; r++) {
    int32_t d[8], s[8];
    for (int k = 0; k < 8; k++) d[k] = samples[r * stride + k] - 128;
    forward1(d, s);
    for (int k = 0; k < 8; k++) ws[r * 8 + k] = (k == 0 || k == 4) ? s[k] * 4 : round_shift(s[k], 11);
  }
  for (int c = 0; c < 8; c++) {
    int32_t d[8], s[8];
    for (int r = 0; r < 8; r++) d[r] = ws[r * 8 + c];
    forward1(d, s);
    for (int k = 0; k < 8; k++) out[k * 8 + c] = round_shift(s[k], (k == 0 || k == 4) ? 2 : 15);
  }
}

void dovo_img_jpeg_up_h2v1(const uint8_t *in, size_t width, uint8_t *out) {
  out[0] = in[0];
  out[1] = (uint8_t)((in[0] * 3 + in[1] + 2) >> 2);
  for (size_t i = 1; i + 1 < width; i++) {
    int v = in[i] * 3;
    out[2 * i] = (uint8_t)((v + in[i - 1] + 1) >> 2);
    out[2 * i + 1] = (uint8_t)((v + in[i + 1] + 2) >> 2);
  }
  size_t l = width - 1;
  out[2 * l] = (uint8_t)((in[l] * 3 + in[l - 1] + 1) >> 2);
  out[2 * l + 1] = in[l];
}

void dovo_img_jpeg_up_h2v2(const uint8_t *near, const uint8_t *far, size_t width, uint8_t *out) {
#define SUM(i) (near[i] * 3 + far[i])
  int this = SUM(0), next = SUM(1), last = this;
  out[0] = (uint8_t)((this * 4 + 8) >> 4);
  out[1] = (uint8_t)((this * 3 + next + 7) >> 4);
  for (size_t i = 1; i + 1 < width; i++) {
    this = next;
    next = SUM(i + 1);
    out[2 * i] = (uint8_t)((this * 3 + last + 8) >> 4);
    out[2 * i + 1] = (uint8_t)((this * 3 + next + 7) >> 4);
    last = this;
  }
  this = next;
  size_t l = width - 1;
  out[2 * l] = (uint8_t)((this * 3 + last + 8) >> 4);
  out[2 * l + 1] = (uint8_t)((this * 4 + 7) >> 4);
#undef SUM
}

void dovo_img_jpeg_ycc_rgb(const uint8_t *y, const uint8_t *cb, const uint8_t *cr, size_t width, uint8_t *out) {
  for (size_t x = 0; x < width; x++) {
    int b = cb[x] - 128, r = cr[x] - 128, yy = y[x];
    int rv = yy + r + ((26345 * r + (1 << 15)) >> 16);
    int gv = yy - r + ((-22554 * b + 18734 * r + (1 << 15)) >> 16);
    int bv = yy + 2 * b + ((-14942 * b + (1 << 15)) >> 16);
    out[3 * x] = (uint8_t)(rv < 0 ? 0 : rv > 255 ? 255 : rv);
    out[3 * x + 1] = (uint8_t)(gv < 0 ? 0 : gv > 255 ? 255 : gv);
    out[3 * x + 2] = (uint8_t)(bv < 0 ? 0 : bv > 255 ? 255 : bv);
  }
}

void dovo_img_jpeg_quantise(const int32_t *coef, const uint16_t *half, const uint16_t *recip, const uint16_t *shift, int16_t *out) {
  for (int k = 0; k < 64; k++) {
    int i = ZIGZAG[k];
    int32_t c = coef[i];
    uint32_t a = ((uint32_t)(c < 0 ? -c : c) + half[i]) >> 3;
    uint32_t v = (a * recip[i]) >> shift[i];
    if (v > 1023) v = 1023;
    out[k] = (int16_t)(c < 0 ? -(int32_t)v : (int32_t)v);
  }
}

uint64_t dovo_img_jpeg_nonzero(const int16_t *blk) {
  uint64_t mask = 0;
  for (int k = 0; k < 64; k++) mask |= (uint64_t)(blk[k] != 0) << k;
  return mask;
}

void dovo_img_jpeg_rgb_ycc(const uint8_t *src, size_t width, int channels, int bgr, uint8_t *y, uint8_t *cb, uint8_t *cr) {
  for (size_t x = 0; x < width; x++) {
    const uint8_t *p = src + (size_t)channels * x;
    int r = p[bgr ? 2 : 0], g = p[1], b = p[bgr ? 0 : 2];
    y[x] = (uint8_t)((19595 * r + 38470 * g + 7471 * b + 32768) >> 16);
    cb[x] = (uint8_t)((-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16);
    cr[x] = (uint8_t)((32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16);
  }
}

#endif
