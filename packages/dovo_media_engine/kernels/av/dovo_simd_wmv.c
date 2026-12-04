// OWNER: NAT-SIMD
//
// WMV 7/8 and X8 intra kernels on NEON: the 8x4 and 4x8 halves of the adaptive block transform
// (reference-precision cosines), the eight mspel motion phases of an 8x8 block, the WMV in-loop
// edge filter and the X8 intra edge filter.
//
// The transform halves multiply 16-bit coefficients by 15-bit cosines and sum eight products, which
// needs more than 32 bits only when a coefficient's magnitude exceeds 16383. The kernels check the
// block's largest magnitude first and take an exact 64-bit path for such blocks (they never occur in
// real streams), so every result matches the Swift reference bit for bit. The filters run eight
// lines side by side in 16-bit lanes, where every intermediate fits.

#include "dovo_simd_vc1.h"

#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// The cosines of the reference-precision transform (x sqrt(2) x 2^14 for the 8-point; x sqrt(2) x 2^12
// for the 4-point column pass and x sqrt(2) x 2^15 for the 4-point row pass).
enum { S1 = 22725, S2 = 21407, S3 = 19266, S4 = 16383, S5 = 12873, S6 = 8867, S7 = 4520 };
enum { C1 = 3784, C2 = 1567, C3 = 2896, R1 = 30274, R2 = 12540, R3 = 23170 };
// The largest coefficient magnitude for which every sum fits in 32 bits.
enum { WMV_SAFE = 16383 };

static inline uint8_t clip255(int64_t v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }

// MARK: - Exact scalar passes (64-bit, the reference's arithmetic)

static void row8Exact(int16_t *row) {
  int all = 1;
  for (int i = 1; i < 8; i++) all &= row[i] == 0;
  if (all) {
    int16_t dc = (int16_t)(uint16_t)((uint32_t)(int32_t)row[0] << 3);
    for (int i = 0; i < 8; i++) row[i] = dc;
    return;
  }
  int64_t r[8];
  for (int i = 0; i < 8; i++) r[i] = row[i];
  int64_t a0 = S4 * r[0] + (1 << 10), a1 = a0, a2 = a0, a3 = a0;
  a0 += S2 * r[2]; a1 += S6 * r[2]; a2 -= S6 * r[2]; a3 -= S2 * r[2];
  int64_t b0 = S1 * r[1] + S3 * r[3], b1 = S3 * r[1] - S7 * r[3];
  int64_t b2 = S5 * r[1] - S1 * r[3], b3 = S7 * r[1] - S5 * r[3];
  a0 += S4 * r[4] + S6 * r[6]; a1 += -S4 * r[4] - S2 * r[6];
  a2 += -S4 * r[4] + S2 * r[6]; a3 += S4 * r[4] - S6 * r[6];
  b0 += S5 * r[5] + S7 * r[7]; b1 += -S1 * r[5] - S5 * r[7];
  b2 += S7 * r[5] + S3 * r[7]; b3 += S3 * r[5] - S1 * r[7];
  int64_t out[8] = {a0 + b0, a1 + b1, a2 + b2, a3 + b3, a3 - b3, a2 - b2, a1 - b1, a0 - b0};
  for (int i = 0; i < 8; i++) row[i] = (int16_t)(uint16_t)(uint64_t)(out[i] >> 11);
}

static void column8AddExact(const int16_t *col, uint8_t *dst, ptrdiff_t stride) {
  int64_t c[8];
  for (int i = 0; i < 8; i++) c[i] = col[i * 8];
  int64_t a0 = S4 * (c[0] + ((1 << 19) / S4)), a1 = a0, a2 = a0, a3 = a0;
  a0 += S2 * c[2]; a1 += S6 * c[2]; a2 -= S6 * c[2]; a3 -= S2 * c[2];
  int64_t b0 = S1 * c[1] + S3 * c[3], b1 = S3 * c[1] - S7 * c[3];
  int64_t b2 = S5 * c[1] - S1 * c[3], b3 = S7 * c[1] - S5 * c[3];
  a0 += S4 * c[4]; a1 -= S4 * c[4]; a2 -= S4 * c[4]; a3 += S4 * c[4];
  b0 += S5 * c[5]; b1 -= S1 * c[5]; b2 += S7 * c[5]; b3 += S3 * c[5];
  a0 += S6 * c[6]; a1 -= S2 * c[6]; a2 += S2 * c[6]; a3 -= S6 * c[6];
  b0 += S7 * c[7]; b1 -= S5 * c[7]; b2 += S3 * c[7]; b3 -= S1 * c[7];
  int64_t out[8] = {a0 + b0, a1 + b1, a2 + b2, a3 + b3, a3 - b3, a2 - b2, a1 - b1, a0 - b0};
  for (int i = 0; i < 8; i++) dst[i * stride] = clip255(dst[i * stride] + (out[i] >> 20));
}

static void column4AddExact(const int16_t *col, uint8_t *dst, ptrdiff_t stride) {
  int64_t a0 = col[0], a1 = col[8], a2 = col[16], a3 = col[24];
  int64_t k0 = (a0 + a2) * C3 + (1 << 16), k2 = (a0 - a2) * C3 + (1 << 16);
  int64_t k1 = a1 * C1 + a3 * C2, k3 = a1 * C2 - a3 * C1;
  dst[0] = clip255(dst[0] + ((k0 + k1) >> 17));
  dst[stride] = clip255(dst[stride] + ((k2 + k3) >> 17));
  dst[2 * stride] = clip255(dst[2 * stride] + ((k2 - k3) >> 17));
  dst[3 * stride] = clip255(dst[3 * stride] + ((k0 - k1) >> 17));
}

__attribute__((unused)) static void row4Exact(int16_t *row) {
  int64_t a0 = row[0], a1 = row[1], a2 = row[2], a3 = row[3];
  int64_t k0 = (a0 + a2) * R3 + (1 << 10), k2 = (a0 - a2) * R3 + (1 << 10);
  int64_t k1 = a1 * R1 + a3 * R2, k3 = a1 * R2 - a3 * R1;
  row[0] = (int16_t)(uint16_t)(uint64_t)((k0 + k1) >> 11);
  row[1] = (int16_t)(uint16_t)(uint64_t)((k2 + k3) >> 11);
  row[2] = (int16_t)(uint16_t)(uint64_t)((k2 - k3) >> 11);
  row[3] = (int16_t)(uint16_t)(uint64_t)((k0 - k1) >> 11);
}

#if defined(__aarch64__)

// MARK: - NEON transform halves

typedef int32x4_t V;

// Transposes four rows of eight 16-bit values (or two 4x4 blocks side by side): on return t[k]
// holds element k of rows 0-3 in its low half and element k + 4 in its high half... as the pairs
// (t[0] = elements 0 | 4, t[1] = 2 | 6, t[2] = 1 | 5, t[3] = 3 | 7). Applying it again undoes it.
static inline void transpose4x8(int16x8_t r0, int16x8_t r1, int16x8_t r2, int16x8_t r3, int16x8_t *t) {
  int16x8x2_t a = vtrnq_s16(r0, r1), b = vtrnq_s16(r2, r3);
  int32x4x2_t c = vtrnq_s32(vreinterpretq_s32_s16(a.val[0]), vreinterpretq_s32_s16(b.val[0]));
  int32x4x2_t d = vtrnq_s32(vreinterpretq_s32_s16(a.val[1]), vreinterpretq_s32_s16(b.val[1]));
  t[0] = vreinterpretq_s16_s32(c.val[0]);
  t[1] = vreinterpretq_s16_s32(c.val[1]);
  t[2] = vreinterpretq_s16_s32(d.val[0]);
  t[3] = vreinterpretq_s16_s32(d.val[1]);
}

// The inverse of transpose4x8.
static inline void untranspose4x8(const int16x8_t *t, int16x8_t *r) {
  int32x4x2_t c = vtrnq_s32(vreinterpretq_s32_s16(t[0]), vreinterpretq_s32_s16(t[1]));
  int32x4x2_t d = vtrnq_s32(vreinterpretq_s32_s16(t[2]), vreinterpretq_s32_s16(t[3]));
  int16x8x2_t a = vtrnq_s16(vreinterpretq_s16_s32(c.val[0]), vreinterpretq_s16_s32(d.val[0]));
  int16x8x2_t b = vtrnq_s16(vreinterpretq_s16_s32(c.val[1]), vreinterpretq_s16_s32(d.val[1]));
  r[0] = a.val[0]; r[1] = a.val[1]; r[2] = b.val[0]; r[3] = b.val[1];
}

static inline int maxMagnitude(const int16_t *b, int count) {
  int16x8_t m = vdupq_n_s16(0);
  for (int i = 0; i < count; i += 8) m = vmaxq_s16(m, vqabsq_s16(vld1q_s16(b + i)));
  return vmaxvq_s16(m);
}

// The 8-point reference-precision transform on four lanes (32-bit, safe inputs): e[k] is input k,
// o[k] output k before the final shift.
static inline void cos8(const V *e, V *o, int32_t round) {
  V a0 = vmlaq_n_s32(vdupq_n_s32(round), e[0], S4), a1 = a0, a2 = a0, a3 = a0;
  a0 = vmlaq_n_s32(a0, e[2], S2); a1 = vmlaq_n_s32(a1, e[2], S6);
  a2 = vmlsq_n_s32(a2, e[2], S6); a3 = vmlsq_n_s32(a3, e[2], S2);
  V b0 = vmlaq_n_s32(vmulq_n_s32(e[1], S1), e[3], S3), b1 = vmlsq_n_s32(vmulq_n_s32(e[1], S3), e[3], S7);
  V b2 = vmlsq_n_s32(vmulq_n_s32(e[1], S5), e[3], S1), b3 = vmlsq_n_s32(vmulq_n_s32(e[1], S7), e[3], S5);
  a0 = vmlaq_n_s32(a0, e[4], S4); a1 = vmlsq_n_s32(a1, e[4], S4);
  a2 = vmlsq_n_s32(a2, e[4], S4); a3 = vmlaq_n_s32(a3, e[4], S4);
  a0 = vmlaq_n_s32(a0, e[6], S6); a1 = vmlsq_n_s32(a1, e[6], S2);
  a2 = vmlaq_n_s32(a2, e[6], S2); a3 = vmlsq_n_s32(a3, e[6], S6);
  b0 = vmlaq_n_s32(b0, e[5], S5); b1 = vmlsq_n_s32(b1, e[5], S1);
  b2 = vmlaq_n_s32(b2, e[5], S7); b3 = vmlaq_n_s32(b3, e[5], S3);
  b0 = vmlaq_n_s32(b0, e[7], S7); b1 = vmlsq_n_s32(b1, e[7], S5);
  b2 = vmlaq_n_s32(b2, e[7], S3); b3 = vmlsq_n_s32(b3, e[7], S1);
  o[0] = vaddq_s32(a0, b0); o[1] = vaddq_s32(a1, b1); o[2] = vaddq_s32(a2, b2); o[3] = vaddq_s32(a3, b3);
  o[4] = vsubq_s32(a3, b3); o[5] = vsubq_s32(a2, b2); o[6] = vsubq_s32(a1, b1); o[7] = vsubq_s32(a0, b0);
}

static inline void addRow4(uint8_t *dst, int16x4_t v) {
  uint32_t word;
  memcpy(&word, dst, 4);
  uint8x8_t px = vreinterpret_u8_u32(vdup_n_u32(word));
  int16x8_t s = vaddq_s16(vreinterpretq_s16_u16(vmovl_u8(px)), vcombine_s16(v, v));
  word = vget_lane_u32(vreinterpret_u32_u8(vqmovun_s16(s)), 0);
  memcpy(dst, &word, 4);
}

void dovo_wmv_add8x4(int16_t *b, uint8_t *dst, ptrdiff_t stride) {
  if (maxMagnitude(b, 32) > WMV_SAFE) {
    for (int i = 0; i < 4; i++) row8Exact(b + i * 8);
    for (int i = 0; i < 8; i++) column4AddExact(b + i, dst + i, stride);
    return;
  }
  // Rows: one row per lane.
  int16x8_t t[4];
  transpose4x8(vld1q_s16(b), vld1q_s16(b + 8), vld1q_s16(b + 16), vld1q_s16(b + 24), t);
  V e[8] = {vmovl_s16(vget_low_s16(t[0])), vmovl_s16(vget_low_s16(t[2])), vmovl_s16(vget_low_s16(t[1])),
            vmovl_s16(vget_low_s16(t[3])), vmovl_s16(vget_high_s16(t[0])), vmovl_s16(vget_high_s16(t[2])),
            vmovl_s16(vget_high_s16(t[1])), vmovl_s16(vget_high_s16(t[3]))};
  V o[8];
  cos8(e, o, 1 << 10);
  // A row whose AC coefficients are all zero takes its DC times eight.
  V ac = vorrq_s32(vorrq_s32(vorrq_s32(e[1], e[2]), vorrq_s32(e[3], e[4])), vorrq_s32(vorrq_s32(e[5], e[6]), e[7]));
  uint32x4_t flat = vceqq_s32(ac, vdupq_n_s32(0));
  V dc = vshlq_n_s32(e[0], 3);
  int16x4_t n[8];
  for (int k = 0; k < 8; k++) n[k] = vmovn_s32(vbslq_s32(flat, dc, vshrq_n_s32(o[k], 11)));
  int16x8_t u[4] = {vcombine_s16(n[0], n[4]), vcombine_s16(n[2], n[6]), vcombine_s16(n[1], n[5]),
                    vcombine_s16(n[3], n[7])};
  int16x8_t r[4];
  untranspose4x8(u, r);
  for (int i = 0; i < 4; i++) vst1q_s16(b + i * 8, r[i]);
  // Columns: the 4-point transform, eight columns side by side.
  for (int half = 0; half < 2; half++) {
    V a0 = vmovl_s16(half ? vget_high_s16(r[0]) : vget_low_s16(r[0]));
    V a1 = vmovl_s16(half ? vget_high_s16(r[1]) : vget_low_s16(r[1]));
    V a2 = vmovl_s16(half ? vget_high_s16(r[2]) : vget_low_s16(r[2]));
    V a3 = vmovl_s16(half ? vget_high_s16(r[3]) : vget_low_s16(r[3]));
    V k0 = vmlaq_n_s32(vdupq_n_s32(1 << 16), vaddq_s32(a0, a2), C3);
    V k2 = vmlaq_n_s32(vdupq_n_s32(1 << 16), vsubq_s32(a0, a2), C3);
    V k1 = vmlaq_n_s32(vmulq_n_s32(a1, C1), a3, C2), k3 = vmlsq_n_s32(vmulq_n_s32(a1, C2), a3, C1);
    V y[4] = {vshrq_n_s32(vaddq_s32(k0, k1), 17), vshrq_n_s32(vaddq_s32(k2, k3), 17),
              vshrq_n_s32(vsubq_s32(k2, k3), 17), vshrq_n_s32(vsubq_s32(k0, k1), 17)};
    for (int i = 0; i < 4; i++) addRow4(dst + i * stride + half * 4, vmovn_s32(y[i]));
  }
}

void dovo_wmv_add4x8(int16_t *b, uint8_t *dst, ptrdiff_t stride) {
  // Rows: the 4-point transform, rows 0-3 in the low halves and 4-7 in the high halves.
  int16x8_t t[4];
  transpose4x8(vcombine_s16(vld1_s16(b), vld1_s16(b + 32)), vcombine_s16(vld1_s16(b + 8), vld1_s16(b + 40)),
               vcombine_s16(vld1_s16(b + 16), vld1_s16(b + 48)), vcombine_s16(vld1_s16(b + 24), vld1_s16(b + 56)), t);
  // t[0] = element 0, t[2] = element 1, t[1] = element 2, t[3] = element 3 of every row.
  int16x8_t u[4];
  for (int half = 0; half < 2; half++) {
    V a0 = vmovl_s16(half ? vget_high_s16(t[0]) : vget_low_s16(t[0]));
    V a1 = vmovl_s16(half ? vget_high_s16(t[2]) : vget_low_s16(t[2]));
    V a2 = vmovl_s16(half ? vget_high_s16(t[1]) : vget_low_s16(t[1]));
    V a3 = vmovl_s16(half ? vget_high_s16(t[3]) : vget_low_s16(t[3]));
    V k0 = vmlaq_n_s32(vdupq_n_s32(1 << 10), vaddq_s32(a0, a2), R3);
    V k2 = vmlaq_n_s32(vdupq_n_s32(1 << 10), vsubq_s32(a0, a2), R3);
    V k1 = vmlaq_n_s32(vmulq_n_s32(a1, R1), a3, R2), k3 = vmlsq_n_s32(vmulq_n_s32(a1, R2), a3, R1);
    int16x4_t y0 = vmovn_s32(vshrq_n_s32(vaddq_s32(k0, k1), 11)), y1 = vmovn_s32(vshrq_n_s32(vaddq_s32(k2, k3), 11));
    int16x4_t y2 = vmovn_s32(vshrq_n_s32(vsubq_s32(k2, k3), 11)), y3 = vmovn_s32(vshrq_n_s32(vsubq_s32(k0, k1), 11));
    if (half == 0) { u[0] = vcombine_s16(y0, y0); u[2] = vcombine_s16(y1, y1); u[1] = vcombine_s16(y2, y2); u[3] = vcombine_s16(y3, y3); }
    else {
      u[0] = vcombine_s16(vget_low_s16(u[0]), y0); u[2] = vcombine_s16(vget_low_s16(u[2]), y1);
      u[1] = vcombine_s16(vget_low_s16(u[1]), y2); u[3] = vcombine_s16(vget_low_s16(u[3]), y3);
    }
  }
  int16x8_t r[4];
  untranspose4x8(u, r);
  for (int i = 0; i < 4; i++) {
    vst1_s16(b + i * 8, vget_low_s16(r[i]));
    vst1_s16(b + (i + 4) * 8, vget_high_s16(r[i]));
  }
  // Columns: the 8-point transform, four columns side by side.
  int16x4_t c16[8];
  int16x4_t m = vdup_n_s16(0);
  for (int i = 0; i < 8; i++) {
    c16[i] = vld1_s16(b + i * 8);
    m = vmax_s16(m, vqabs_s16(c16[i]));
  }
  if (vmaxv_s16(m) > WMV_SAFE) {
    for (int i = 0; i < 4; i++) column8AddExact(b + i, dst + i, stride);
    return;
  }
  V c[8], o[8];
  for (int i = 0; i < 8; i++) c[i] = vmovl_s16(c16[i]);
  c[0] = vaddq_s32(c[0], vdupq_n_s32((1 << 19) / S4));
  cos8(c, o, 0);
  for (int i = 0; i < 8; i++) addRow4(dst + i * stride, vmovn_s32(vshrq_n_s32(o[i], 20)));
}

#else

void dovo_wmv_add8x4(int16_t *b, uint8_t *dst, ptrdiff_t stride) {
  for (int i = 0; i < 4; i++) row8Exact(b + i * 8);
  for (int i = 0; i < 8; i++) column4AddExact(b + i, dst + i, stride);
}

void dovo_wmv_add4x8(int16_t *b, uint8_t *dst, ptrdiff_t stride) {
  for (int i = 0; i < 8; i++) row4Exact(b + i * 8);
  for (int i = 0; i < 4; i++) column8AddExact(b + i, dst + i, stride);
}

#endif

// MARK: - mspel motion

#if defined(__aarch64__)

// (9 (b + c) - (a + d) + 8) >> 4, clamped, for eight samples.
static inline uint8x8_t tap4(uint8x8_t a, uint8x8_t b, uint8x8_t c, uint8x8_t d) {
  int16x8_t mid = vreinterpretq_s16_u16(vmulq_n_u16(vaddl_u8(b, c), 9));
  int16x8_t out = vreinterpretq_s16_u16(vaddl_u8(a, d));
  return vqshrun_n_s16(vaddq_s16(vsubq_s16(mid, out), vdupq_n_s16(8)), 4);
}

static void lowpassH(uint8_t *dst, ptrdiff_t ds, const uint8_t *src, ptrdiff_t ss, int rows) {
  for (int y = 0; y < rows; y++) {
    const uint8_t *s = src + y * ss;
    vst1_u8(dst + y * ds, tap4(vld1_u8(s - 1), vld1_u8(s), vld1_u8(s + 1), vld1_u8(s + 2)));
  }
}

static void lowpassV(uint8_t *dst, ptrdiff_t ds, const uint8_t *src, ptrdiff_t ss) {
  uint8x8_t a = vld1_u8(src - ss), b = vld1_u8(src), c = vld1_u8(src + ss);
  for (int y = 0; y < 8; y++) {
    uint8x8_t d = vld1_u8(src + (y + 2) * ss);
    vst1_u8(dst + y * ds, tap4(a, b, c, d));
    a = b; b = c; c = d;
  }
}

static void average(uint8_t *dst, ptrdiff_t ds, const uint8_t *a, ptrdiff_t as, const uint8_t *b, ptrdiff_t bs) {
  for (int y = 0; y < 8; y++) vst1_u8(dst + y * ds, vrhadd_u8(vld1_u8(a + y * as), vld1_u8(b + y * bs)));
}

#else

static void lowpassH(uint8_t *dst, ptrdiff_t ds, const uint8_t *src, ptrdiff_t ss, int rows) {
  for (int y = 0; y < rows; y++) {
    const uint8_t *s = src + y * ss;
    for (int x = 0; x < 8; x++) dst[y * ds + x] = clip255((9 * (s[x] + s[x + 1]) - (s[x - 1] + s[x + 2]) + 8) >> 4);
  }
}

static void lowpassV(uint8_t *dst, ptrdiff_t ds, const uint8_t *src, ptrdiff_t ss) {
  for (int y = 0; y < 8; y++)
    for (int x = 0; x < 8; x++) {
      const uint8_t *p = src + y * ss + x;
      dst[y * ds + x] = clip255((9 * (p[0] + p[ss]) - (p[-ss] + p[2 * ss]) + 8) >> 4);
    }
}

static void average(uint8_t *dst, ptrdiff_t ds, const uint8_t *a, ptrdiff_t as, const uint8_t *b, ptrdiff_t bs) {
  for (int y = 0; y < 8; y++)
    for (int x = 0; x < 8; x++) dst[y * ds + x] = (uint8_t)((a[y * as + x] + b[y * bs + x] + 1) >> 1);
}

#endif

void dovo_wmv_mspel(int dxy, uint8_t *dst, const uint8_t *src, ptrdiff_t stride) {
  uint8_t halfH[88], halfV[64], halfHV[64];
  switch (dxy) {
  case 0:
    for (int y = 0; y < 8; y++) memcpy(dst + y * stride, src + y * stride, 8);
    break;
  case 1:
    lowpassH(halfH, 8, src, stride, 8);
    average(dst, stride, src, stride, halfH, 8);
    break;
  case 2:
    lowpassH(dst, stride, src, stride, 8);
    break;
  case 3:
    lowpassH(halfH, 8, src, stride, 8);
    average(dst, stride, src + 1, stride, halfH, 8);
    break;
  case 4:
    lowpassV(dst, stride, src, stride);
    break;
  case 5:
  case 7:
    lowpassH(halfH, 8, src - stride, stride, 11);
    lowpassV(halfV, 8, src + (dxy == 7 ? 1 : 0), stride);
    lowpassV(halfHV, 8, halfH + 8, 8);
    average(dst, stride, halfV, 8, halfHV, 8);
    break;
  default:
    lowpassH(halfH, 8, src - stride, stride, 11);
    lowpassV(dst, stride, halfH + 8, 8);
    break;
  }
}

// MARK: - WMV in-loop edge filter

// H.263 Table J.2: the filter strength for each quantiser.
static const int8_t wmvStrength[32] = {0, 1, 1, 2, 2, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 7,
                                       7, 8, 8, 8, 9, 9, 9, 10, 10, 10, 11, 11, 11, 12, 12, 12};

static void wmvEdgeScalar(uint8_t *p, ptrdiff_t step, ptrdiff_t along, int s) {
  for (int k = 0; k < 8; k++) {
    uint8_t *q = p + k * along;
    int p0 = q[-2 * step], p1 = q[-step], p2 = q[0], p3 = q[step];
    int d = (p0 - p3 + 4 * (p2 - p1)) / 8;
    int d1 = d < -2 * s ? 0 : d < -s ? -2 * s - d : d < s ? d : d < 2 * s ? 2 * s - d : 0;
    p1 = p1 + d1; p1 = p1 < 0 ? 0 : p1 > 255 ? 255 : p1;
    p2 = p2 - d1; p2 = p2 < 0 ? 0 : p2 > 255 ? 255 : p2;
    q[-step] = (uint8_t)p1;
    q[0] = (uint8_t)p2;
    int ad1 = abs(d1) >> 1;
    int d2 = (p0 - p3) / 4;
    d2 = d2 < -ad1 ? -ad1 : d2 > ad1 ? ad1 : d2;
    q[-2 * step] = clip255(p0 - d2);
    q[step] = clip255(p3 + d2);
  }
}

#if defined(__aarch64__)

// Division by 2^n rounding towards zero (as C and Swift divide).
static inline int16x8_t divPow2(int16x8_t v, int n) {
  int16x8_t neg = vshrq_n_s16(v, 15); // -1 where negative
  int16x8_t add = vandq_s16(neg, vdupq_n_s16((int16_t)((1 << n) - 1)));
  return vshlq_s16(vaddq_s16(v, add), vdupq_n_s16((int16_t)-n));
}

// The filter on eight lines: p0 p1 | p2 p3 across the edge, one line per lane.
static inline void wmvEdge8(uint8x8_t *a0, uint8x8_t *a1, uint8x8_t *a2, uint8x8_t *a3, int s) {
  int16x8_t p0 = vreinterpretq_s16_u16(vmovl_u8(*a0)), p1 = vreinterpretq_s16_u16(vmovl_u8(*a1));
  int16x8_t p2 = vreinterpretq_s16_u16(vmovl_u8(*a2)), p3 = vreinterpretq_s16_u16(vmovl_u8(*a3));
  int16x8_t d = divPow2(vaddq_s16(vsubq_s16(p0, p3), vshlq_n_s16(vsubq_s16(p2, p1), 2)), 3);
  int16x8_t vs = vdupq_n_s16((int16_t)s), v2s = vdupq_n_s16((int16_t)(2 * s));
  int16x8_t ad = vabsq_s16(d);
  // |d| < s: d; s <= |d| < 2s: sign(d) (2s - |d|); else 0.
  int16x8_t fold = vsubq_s16(v2s, ad);
  int16x8_t sign = vshrq_n_s16(d, 15);
  int16x8_t folded = vsubq_s16(veorq_s16(fold, sign), sign);
  int16x8_t d1 = vbslq_s16(vcltq_s16(ad, vs), d, vbslq_s16(vcltq_s16(ad, v2s), folded, vdupq_n_s16(0)));
  *a1 = vqmovun_s16(vaddq_s16(p1, d1));
  *a2 = vqmovun_s16(vsubq_s16(p2, d1));
  int16x8_t ad1 = vshrq_n_s16(vabsq_s16(d1), 1);
  int16x8_t d2 = vmaxq_s16(vnegq_s16(ad1), vminq_s16(ad1, divPow2(vsubq_s16(p0, p3), 2)));
  *a0 = vqmovun_s16(vsubq_s16(p0, d2));
  *a3 = vqmovun_s16(vaddq_s16(p3, d2));
}

// Transposes eight rows of eight bytes in place.
static inline void transpose8x8u8(uint8x8_t *r) {
  uint8x8x2_t a = vtrn_u8(r[0], r[1]), b = vtrn_u8(r[2], r[3]), c = vtrn_u8(r[4], r[5]), d = vtrn_u8(r[6], r[7]);
  uint16x4x2_t e = vtrn_u16(vreinterpret_u16_u8(a.val[0]), vreinterpret_u16_u8(b.val[0]));
  uint16x4x2_t f = vtrn_u16(vreinterpret_u16_u8(a.val[1]), vreinterpret_u16_u8(b.val[1]));
  uint16x4x2_t g = vtrn_u16(vreinterpret_u16_u8(c.val[0]), vreinterpret_u16_u8(d.val[0]));
  uint16x4x2_t h = vtrn_u16(vreinterpret_u16_u8(c.val[1]), vreinterpret_u16_u8(d.val[1]));
  uint32x2x2_t i = vtrn_u32(vreinterpret_u32_u16(e.val[0]), vreinterpret_u32_u16(g.val[0]));
  uint32x2x2_t j = vtrn_u32(vreinterpret_u32_u16(f.val[0]), vreinterpret_u32_u16(h.val[0]));
  uint32x2x2_t k = vtrn_u32(vreinterpret_u32_u16(e.val[1]), vreinterpret_u32_u16(g.val[1]));
  uint32x2x2_t l = vtrn_u32(vreinterpret_u32_u16(f.val[1]), vreinterpret_u32_u16(h.val[1]));
  r[0] = vreinterpret_u8_u32(i.val[0]); r[1] = vreinterpret_u8_u32(j.val[0]);
  r[2] = vreinterpret_u8_u32(k.val[0]); r[3] = vreinterpret_u8_u32(l.val[0]);
  r[4] = vreinterpret_u8_u32(i.val[1]); r[5] = vreinterpret_u8_u32(j.val[1]);
  r[6] = vreinterpret_u8_u32(k.val[1]); r[7] = vreinterpret_u8_u32(l.val[1]);
}

void dovo_wmv_loop_filter_edge(uint8_t *p, ptrdiff_t step, ptrdiff_t along, int32_t qscale) {
  int s = wmvStrength[qscale < 0 ? 0 : qscale > 31 ? 31 : qscale];
  if (along == 1) {
    uint8x8_t a0 = vld1_u8(p - 2 * step), a1 = vld1_u8(p - step), a2 = vld1_u8(p), a3 = vld1_u8(p + step);
    wmvEdge8(&a0, &a1, &a2, &a3, s);
    vst1_u8(p - 2 * step, a0); vst1_u8(p - step, a1); vst1_u8(p, a2); vst1_u8(p + step, a3);
    return;
  }
  if (step != 1) { wmvEdgeScalar(p, step, along, s); return; }
  // A vertical edge: the four samples p-2 ... p+1 of each of the eight rows (only those: the
  // samples past them belong to the next block), transposed so each lane is one row.
  uint8x8_t r[8];
  for (int k = 0; k < 8; k++) {
    uint32_t word;
    memcpy(&word, p - 2 + k * along, 4);
    r[k] = vreinterpret_u8_u32(vdup_n_u32(word));
  }
  transpose8x8u8(r);
  wmvEdge8(&r[0], &r[1], &r[2], &r[3], s);
  transpose8x8u8(r);
  for (int k = 0; k < 8; k++) {
    const uint32_t word = vget_lane_u32(vreinterpret_u32_u8(r[k]), 0);
    memcpy(p - 2 + k * along, &word, 4);
  }
}

#else

void dovo_wmv_loop_filter_edge(uint8_t *p, ptrdiff_t step, ptrdiff_t along, int32_t qscale) {
  wmvEdgeScalar(p, step, along, wmvStrength[qscale < 0 ? 0 : qscale > 31 ? 31 : qscale]);
}

#endif

// MARK: - X8 intra edge filter

static void x8EdgeScalar(uint8_t *p, ptrdiff_t a, ptrdiff_t along, int quant) {
  int ql = (quant + 10) >> 3;
  uint8_t *q = p;
  for (int line = 0; line < 8; line++, q += along) {
#define X8V(k) ((int)q[(k) * a])
    int p0 = X8V(-5), p1 = X8V(-4), p2 = X8V(-3), p3 = X8V(-2), p4 = X8V(-1);
    int p5 = X8V(0), p6 = X8V(1), p7 = X8V(2), p8 = X8V(3), p9 = X8V(4);
#undef X8V
#define NEAR(x, y) (abs((x) - (y)) <= ql ? 1 : 0)
    int t = NEAR(p1, p2) + NEAR(p2, p3) + NEAR(p3, p4) + NEAR(p4, p5);
    if (t > 0) {
      t += NEAR(p5, p6) + NEAR(p6, p7) + NEAR(p7, p8) + NEAR(p8, p9) + NEAR(p0, p1);
      if (t >= 6) {
        int lo = p1, hi = p1;
        int all[7] = {p2, p3, p4, p5, p6, p7, p8};
        for (int i = 0; i < 7; i++) { lo = all[i] < lo ? all[i] : lo; hi = all[i] > hi ? all[i] : hi; }
        if (hi - lo < 2 * quant) {
          q[-2 * a] = (uint8_t)((4 * p2 + 3 * p3 + 1 * p7 + 4) >> 3);
          q[-a] = (uint8_t)((3 * p2 + 3 * p4 + 2 * p7 + 4) >> 3);
          q[0] = (uint8_t)((2 * p2 + 3 * p5 + 3 * p7 + 4) >> 3);
          q[a] = (uint8_t)((1 * p2 + 3 * p6 + 4 * p7 + 4) >> 3);
          continue;
        }
      }
    }
#undef NEAR
    int x0 = (2 * p3 - 5 * p4 + 5 * p5 - 2 * p6 + 4) >> 3;
    if (!(abs(x0) < quant)) continue;
    int x1 = (2 * p1 - 5 * p2 + 5 * p3 - 2 * p4 + 4) >> 3;
    int x2 = (2 * p5 - 5 * p6 + 5 * p7 - 2 * p8 + 4) >> 3;
    int ax1 = abs(x1), ax2 = abs(x2);
    int x = abs(x0) - (ax1 < ax2 ? ax1 : ax2);
    int m = p4 - p5;
    if (!(x > 0 && (m ^ x0) < 0)) continue;
    int h = (5 * x) >> 3, am = abs(m) >> 1;
    x = h < am ? h : am;
    if (m < 0) x = -x;
    q[-a] = (uint8_t)(p4 - x);
    q[0] = (uint8_t)(p5 + x);
  }
}

#if defined(__aarch64__)

static inline int16x8_t w16(uint8x8_t v) { return vreinterpretq_s16_u16(vmovl_u8(v)); }

// The X8 filter on eight lines, one per lane: s[0 ... 9] are the samples p0 ... p9; s[3 ... 6]
// are rewritten.
static inline void x8Edge8(uint8x8_t *s, int quant) {
  int16x8_t p[10];
  for (int i = 0; i < 10; i++) p[i] = w16(s[i]);
  int16x8_t ql = vdupq_n_s16((int16_t)((quant + 10) >> 3)), q2 = vdupq_n_s16((int16_t)(2 * quant));
  int16x8_t vq = vdupq_n_s16((int16_t)quant), four = vdupq_n_s16(4);
  // Count of near neighbours: the four pairs around the edge, then all nine.
#define NEARV(i, j) vreinterpretq_s16_u16(vcleq_s16(vabdq_s16(p[i], p[j]), ql))
  int16x8_t inner = vaddq_s16(vaddq_s16(NEARV(1, 2), NEARV(2, 3)), vaddq_s16(NEARV(3, 4), NEARV(4, 5)));
  int16x8_t outer = vaddq_s16(vaddq_s16(vaddq_s16(NEARV(5, 6), NEARV(6, 7)), vaddq_s16(NEARV(7, 8), NEARV(8, 9))), NEARV(0, 1));
#undef NEARV
  // The comparisons give -1 per near pair.
  uint16x8_t smoothable = vandq_u16(vcltq_s16(inner, vdupq_n_s16(0)), vcleq_s16(vaddq_s16(inner, outer), vdupq_n_s16(-6)));
  int16x8_t lo = p[1], hi = p[1];
  for (int i = 2; i <= 8; i++) { lo = vminq_s16(lo, p[i]); hi = vmaxq_s16(hi, p[i]); }
  uint16x8_t smooth = vandq_u16(smoothable, vcltq_s16(vsubq_s16(hi, lo), q2));
  // Smoothing towards p2 and p7.
  int16x8_t sm3 = vshrq_n_s16(vaddq_s16(vaddq_s16(vshlq_n_s16(p[2], 2), vmulq_n_s16(p[3], 3)), vaddq_s16(p[7], four)), 3);
  int16x8_t sm4 = vshrq_n_s16(vaddq_s16(vmulq_n_s16(vaddq_s16(p[2], p[4]), 3), vaddq_s16(vshlq_n_s16(p[7], 1), four)), 3);
  int16x8_t sm5 = vshrq_n_s16(vaddq_s16(vaddq_s16(vshlq_n_s16(p[2], 1), vmulq_n_s16(vaddq_s16(p[5], p[7]), 3)), four), 3);
  int16x8_t sm6 = vshrq_n_s16(vaddq_s16(vaddq_s16(p[2], vmulq_n_s16(p[6], 3)), vaddq_s16(vshlq_n_s16(p[7], 2), four)), 3);
  // The edge correction.
#define TAP(a, b, c, d) vshrq_n_s16(vaddq_s16(vsubq_s16(vaddq_s16(vshlq_n_s16(p[a], 1), vmulq_n_s16(p[c], 5)), \
                                                          vaddq_s16(vmulq_n_s16(p[b], 5), vshlq_n_s16(p[d], 1))), four), 3)
  int16x8_t x0 = TAP(3, 4, 5, 6), x1 = TAP(1, 2, 3, 4), x2 = TAP(5, 6, 7, 8);
#undef TAP
  int16x8_t x = vsubq_s16(vabsq_s16(x0), vminq_s16(vabsq_s16(x1), vabsq_s16(x2)));
  int16x8_t m = vsubq_s16(p[4], p[5]);
  uint16x8_t correct = vandq_u16(vcltq_s16(vabsq_s16(x0), vq), vcgtq_s16(x, vdupq_n_s16(0)));
  correct = vandq_u16(correct, vcltq_s16(veorq_s16(m, x0), vdupq_n_s16(0)));
  int16x8_t mag = vminq_s16(vshrq_n_s16(vmulq_n_s16(x, 5), 3), vshrq_n_s16(vabsq_s16(m), 1));
  int16x8_t neg = vshrq_n_s16(m, 15);
  int16x8_t signedMag = vsubq_s16(veorq_s16(mag, neg), neg);
  int16x8_t c4 = vbslq_s16(correct, vsubq_s16(p[4], signedMag), p[4]);
  int16x8_t c5 = vbslq_s16(correct, vaddq_s16(p[5], signedMag), p[5]);
  s[3] = vmovn_u16(vreinterpretq_u16_s16(vbslq_s16(smooth, sm3, p[3])));
  s[4] = vmovn_u16(vreinterpretq_u16_s16(vbslq_s16(smooth, sm4, c4)));
  s[5] = vmovn_u16(vreinterpretq_u16_s16(vbslq_s16(smooth, sm5, c5)));
  s[6] = vmovn_u16(vreinterpretq_u16_s16(vbslq_s16(smooth, sm6, p[6])));
}

void dovo_x8_loop_filter(uint8_t *p, ptrdiff_t across, ptrdiff_t along, int32_t quant) {
  if (along == 1) {
    uint8x8_t s[10];
    for (int i = 0; i < 10; i++) s[i] = vld1_u8(p + (i - 5) * across);
    x8Edge8(s, quant);
    for (int i = 3; i <= 6; i++) vst1_u8(p + (i - 5) * across, s[i]);
    return;
  }
  if (across != 1) { x8EdgeScalar(p, across, along, quant); return; }
  // A vertical edge: each row's p-5 ... p+2 and p-3 ... p+4, transposed.
  uint8x8_t a[8], b[8];
  for (int k = 0; k < 8; k++) { a[k] = vld1_u8(p - 5 + k * along); b[k] = vld1_u8(p - 3 + k * along); }
  transpose8x8u8(a);
  transpose8x8u8(b);
  uint8x8_t s[10] = {a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], b[6], b[7]};
  x8Edge8(s, quant);
  for (int i = 3; i <= 6; i++) a[i] = s[i];
  transpose8x8u8(a);
  for (int k = 0; k < 8; k++) vst1_u8(p - 5 + k * along, a[k]);
}

#else

void dovo_x8_loop_filter(uint8_t *p, ptrdiff_t across, ptrdiff_t along, int32_t quant) {
  x8EdgeScalar(p, across, along, quant);
}

#endif
