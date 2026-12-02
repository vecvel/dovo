// OWNER: NAT-SIMD
//
// VP9 inverse transforms (VP9 bitstream specification, 8.7.1 and 8.7.2) for 8-bit video: rows,
// then columns, four rows or columns per pass on four 32-bit lanes, every butterfly in the order
// of the Swift reference (Vp9Transform.swift / Vp9Butterflies.swift) with the same wrapping
// arithmetic. Between the passes each group of four rows is turned into four columns with a 4x4
// lane transpose, so both passes load contiguous vectors.

#include "dovo_simd_vp9.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
typedef int32x4_t V;
#define DOVO_V(x) vdupq_n_s32(x)
#else
typedef int32_t V __attribute__((vector_size(16)));
#define DOVO_V(x) ((V){(x), (x), (x), (x)})
#endif

#include "dovo_vp9_butterflies.inc"

static inline V load4(const int32_t *p) {
#if defined(__aarch64__)
  return vld1q_s32(p);
#else
  V v;
  memcpy(&v, p, sizeof v);
  return v;
#endif
}

// The inverse ADST4 (8.7.1.6), as the reference orders it.
static inline void iadst4(V *t) {
  const V sin1 = DOVO_V(5283), sin2 = DOVO_V(9929), sin3 = DOVO_V(13377), sin4 = DOVO_V(15212);
  const V r14 = DOVO_V(8192);
  const V t0 = t[0], t1 = t[1], t2 = t[2], t3 = t[3];
  const V s0 = sin1 * t0, s1 = sin2 * t0, s2 = sin3 * t1, s3 = sin4 * t2;
  const V s4 = sin1 * t2, s5 = sin2 * t3, s6 = sin4 * t3;
  const V v = t0 - t2 + t3;
  const V s7 = sin3 * v;
  const V x0 = s0 + s3 + s5;
  const V x1 = s1 - s4 - s6;
  const V x2 = s7;
  const V x3 = s2;
  t[0] = (x0 + x3 + r14) >> 14;
  t[1] = (x1 + x3 + r14) >> 14;
  t[2] = (x2 + r14) >> 14;
  t[3] = (x0 + x1 - x3 + r14) >> 14;
}

static inline void transform(V *t, int log2, int adst) {
  switch (log2) {
  case 2: if (adst) iadst4(t); else dovo_vp9_idct4(t); break;
  case 3: if (adst) dovo_vp9_iadst8(t); else dovo_vp9_idct8(t); break;
  case 4: if (adst) dovo_vp9_iadst16(t); else dovo_vp9_idct16(t); break;
  default: dovo_vp9_idct32(t); break;
  }
}

// Four lane vectors (lane k of a[j] = row k, column j) stored as four rows of out.
static inline void transposeStore(const V *a, int32_t *out, int n) {
#if defined(__aarch64__)
  const int32x4_t t0 = vtrn1q_s32(a[0], a[1]), t1 = vtrn2q_s32(a[0], a[1]);
  const int32x4_t t2 = vtrn1q_s32(a[2], a[3]), t3 = vtrn2q_s32(a[2], a[3]);
  vst1q_s32(out, vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2))));
  vst1q_s32(out + n, vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3))));
  vst1q_s32(out + 2 * n, vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2))));
  vst1q_s32(out + 3 * n, vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3))));
#else
  for (int k = 0; k < 4; k++)
    for (int j = 0; j < 4; j++) out[k * n + j] = a[j][k];
#endif
}

// Four samples of row += r, clamped to 0...255 (r added with 32-bit wrap, as the reference).
static inline void addRow4(uint8_t *row, V r) {
#if defined(__aarch64__)
  uint32_t word;
  memcpy(&word, row, 4);
  const uint16x4_t wide = vget_low_u16(vmovl_u8(vreinterpret_u8_u32(vdup_n_u32(word))));
  int32x4_t sum = vaddq_s32(vreinterpretq_s32_u32(vmovl_u16(wide)), r);
  sum = vminq_s32(vmaxq_s32(sum, vdupq_n_s32(0)), vdupq_n_s32(255));
  const uint16x4_t n16 = vmovn_u32(vreinterpretq_u32_s32(sum));
  const uint8x8_t n8 = vmovn_u16(vcombine_u16(n16, n16));
  word = vget_lane_u32(vreinterpret_u32_u8(n8), 0);
  memcpy(row, &word, 4);
#else
  for (int k = 0; k < 4; k++) {
    int32_t s = (int32_t)((uint32_t)row[k] + (uint32_t)r[k]);
    row[k] = (uint8_t)(s < 0 ? 0 : (s > 255 ? 255 : s));
  }
#endif
}

#if defined(__aarch64__)

// MARK: - Eight 16-bit lanes

// 8x8 blocks whose coefficients stay within dovo_vp9_s16_limit run on eight 16-bit lanes: twice
// the lanes of the 32-bit path, with products and their sums still in 32 bits, so the result is the
// reference's bit for bit (the generator proves the limit from every step's exact linear form).
// Larger blocks gain nothing from it and stay on the 32-bit path.
#include "dovo_vp9_butterflies16.inc"

static inline void transform16(int16x8_t *t, int adst) {
  if (adst) dovo_vp9_iadst8_s16(t); else dovo_vp9_idct8_s16(t);
}

static inline void transpose8x8s16(int16x8_t *r) {
  const int16x8x2_t a = vtrnq_s16(r[0], r[1]), b = vtrnq_s16(r[2], r[3]);
  const int16x8x2_t c = vtrnq_s16(r[4], r[5]), d = vtrnq_s16(r[6], r[7]);
  const int32x4x2_t e = vtrnq_s32(vreinterpretq_s32_s16(a.val[0]), vreinterpretq_s32_s16(b.val[0]));
  const int32x4x2_t f = vtrnq_s32(vreinterpretq_s32_s16(a.val[1]), vreinterpretq_s32_s16(b.val[1]));
  const int32x4x2_t g = vtrnq_s32(vreinterpretq_s32_s16(c.val[0]), vreinterpretq_s32_s16(d.val[0]));
  const int32x4x2_t h = vtrnq_s32(vreinterpretq_s32_s16(c.val[1]), vreinterpretq_s32_s16(d.val[1]));
#define LO(x, y) vreinterpretq_s16_s64(vtrn1q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
#define HI(x, y) vreinterpretq_s16_s64(vtrn2q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
  r[0] = LO(e.val[0], g.val[0]); r[1] = LO(f.val[0], h.val[0]);
  r[2] = LO(e.val[1], g.val[1]); r[3] = LO(f.val[1], h.val[1]);
  r[4] = HI(e.val[0], g.val[0]); r[5] = HI(f.val[0], h.val[0]);
  r[6] = HI(e.val[1], g.val[1]); r[7] = HI(f.val[1], h.val[1]);
#undef LO
#undef HI
}

static inline void addRow8(uint8_t *row, int16x8_t r) {
  vst1_u8(row, vqmovun_s16(vaddq_s16(vreinterpretq_s16_u16(vmovl_u8(vld1_u8(row))), r)));
}

// An 8x8 block on 16-bit lanes; 0 (nothing written) when its coefficients exceed the limit.
static int itx16(const int32_t *coefT, int rowAdst, int colAdst, int maxRow, uint8_t *dst, ptrdiff_t stride) {
  const int n = 8;
  // The 32-bit path transforms rows in fours up to the group holding maxRow; rows after are zero.
  const int lastRow = (maxRow < n - 1 ? maxRow : n - 1) | 3;
  int32x4_t sum = vdupq_n_s32(0);
  for (int j = 0; j < n; j++)
    for (int r = 0; r <= lastRow; r += 4) sum = vqaddq_s32(sum, vqabsq_s32(vld1q_s32(coefT + j * n + r)));
  const int64_t total = vaddlvq_s32(sum);
  if (total > dovo_vp9_s16_limit[rowAdst][colAdst]) return 0;
  int16_t tmp[8 * 8] __attribute__((aligned(16)));
  int16x8_t v[8];
  for (int r0 = 0; r0 < n; r0 += 8) {
    if (r0 > lastRow) {
      memset(tmp + r0 * n, 0, (size_t)(n - r0) * n * sizeof(int16_t));
      break;
    }
    // Lane k is row r0 + k; rows past lastRow count as zero.
    const int live = lastRow - r0 + 1;
    const uint16x8_t keep = vcltq_u16((uint16x8_t){0, 1, 2, 3, 4, 5, 6, 7}, vdupq_n_u16((uint16_t)(live > 8 ? 8 : live)));
    for (int j = 0; j < n; j++) {
      const int16x8_t c = vcombine_s16(vmovn_s32(vld1q_s32(coefT + j * n + r0)), vmovn_s32(vld1q_s32(coefT + j * n + r0 + 4)));
      v[j] = vandq_s16(c, vreinterpretq_s16_u16(keep));
    }
    transform16(v, rowAdst);
    for (int j0 = 0; j0 < n; j0 += 8) {
      transpose8x8s16(v + j0);
      for (int k = 0; k < 8; k++) vst1q_s16(tmp + (r0 + k) * n + j0, v[j0 + k]);
    }
  }
  for (int c0 = 0; c0 < n; c0 += 8) {
    for (int i = 0; i < n; i++) v[i] = vld1q_s16(tmp + i * n + c0);
    transform16(v, colAdst);
    for (int i = 0; i < n; i++) {
      addRow8(dst + i * stride + c0, vrshrq_n_s16(v[i], 5));
    }
  }
  return 1;
}

#endif

void dovo_vp9_itx_add_u8(const int32_t *coefT, int txSize, int txType, int maxRow, uint8_t *dst, ptrdiff_t stride) {
  const int log2 = txSize + 2, n = 1 << log2;
  const int rowAdst = txType == 2 || txType == 3;
  const int colAdst = txType == 1 || txType == 3;
#if defined(__aarch64__)
  if (log2 == 3 && itx16(coefT, rowAdst, colAdst, maxRow, dst, stride)) return;
#endif
  int32_t tmp[32 * 32] __attribute__((aligned(16)));
  V v[32];
  // Rows, four at a time: lane k of v[j] is row r0 + k, column j.
  for (int r0 = 0; r0 < n; r0 += 4) {
    if (r0 > maxRow) {
      memset(tmp + r0 * n, 0, (size_t)(n - r0) * n * sizeof(int32_t));
      break;
    }
    for (int j = 0; j < n; j++) v[j] = load4(coefT + j * n + r0);
    transform(v, log2, rowAdst);
    for (int j = 0; j < n; j += 4) transposeStore(v + j, tmp + r0 * n + j, n);
  }
  // Columns, four at a time: v[i] is row i of those columns.
  const int shift = log2 + 2 < 6 ? log2 + 2 : 6;
  const V round = DOVO_V(1 << (shift - 1));
  for (int c0 = 0; c0 < n; c0 += 4) {
    for (int i = 0; i < n; i++) v[i] = load4(tmp + i * n + c0);
    transform(v, log2, colAdst);
    for (int i = 0; i < n; i++) addRow4(dst + i * stride + c0, (v[i] + round) >> shift);
  }
}

// The Walsh-Hadamard steps of 8.7.1.10 on 64-bit values.
static inline void wht(int64_t *t, int shift) {
  int64_t a = t[0] >> shift, c = t[1] >> shift, d = t[2] >> shift, b = t[3] >> shift;
  a += c;
  d -= b;
  const int64_t e = (a - d) >> 1;
  b = e - b;
  c = e - c;
  a -= b;
  d += c;
  t[0] = a; t[1] = b; t[2] = c; t[3] = d;
}

// The 4x4 lossless transform's output (out[i * 4 + j] = row i, column j).
static inline void iwht(const int32_t *coefT, int64_t *out) {
  int64_t m[16];
  for (int i = 0; i < 4; i++) {
    int64_t t[4] = {coefT[i], coefT[4 + i], coefT[8 + i], coefT[12 + i]};
    wht(t, 2);
    for (int k = 0; k < 4; k++) m[i * 4 + k] = t[k];
  }
  for (int j = 0; j < 4; j++) {
    int64_t t[4] = {m[j], m[4 + j], m[8 + j], m[12 + j]};
    wht(t, 0);
    for (int i = 0; i < 4; i++) out[i * 4 + j] = t[i];
  }
}

void dovo_vp9_iwht_add_u8(const int32_t *coefT, uint8_t *dst, ptrdiff_t stride) {
  int64_t out[16];
  iwht(coefT, out);
  for (int i = 0; i < 4; i++)
    for (int j = 0; j < 4; j++) {
      const int64_t s = dst[i * stride + j] + out[i * 4 + j];
      dst[i * stride + j] = (uint8_t)(s < 0 ? 0 : (s > 255 ? 255 : s));
    }
}

void dovo_vp9_iwht_add_u16(const int32_t *coefT, uint16_t *dst, ptrdiff_t stride, int maxValue) {
  int64_t out[16];
  iwht(coefT, out);
  for (int i = 0; i < 4; i++)
    for (int j = 0; j < 4; j++) {
      const int64_t s = dst[i * stride + j] + out[i * 4 + j];
      dst[i * stride + j] = (uint16_t)(s < 0 ? 0 : (s > maxValue ? maxValue : s));
    }
}

void dovo_vp9_add_dc_u8(uint8_t *dst, ptrdiff_t stride, int n, int value) {
#if defined(__aarch64__)
  // value + sample (0...255) wraps only above INT32_MAX - 255; that case takes the lane path.
  if (value <= INT32_MAX - 255) {
    const int up = value > 0;
    const int mag = up ? (value > 255 ? 255 : value) : (value < -255 ? 255 : -value);
    const uint8x16_t d = vdupq_n_u8((uint8_t)mag);
    for (int i = 0; i < n; i++) {
      uint8_t *row = dst + i * stride;
      if (n >= 16) {
        for (int x = 0; x < n; x += 16) {
          const uint8x16_t s = vld1q_u8(row + x);
          vst1q_u8(row + x, up ? vqaddq_u8(s, d) : vqsubq_u8(s, d));
        }
      } else if (n == 8) {
        const uint8x8_t s = vld1_u8(row);
        vst1_u8(row, up ? vqadd_u8(s, vget_low_u8(d)) : vqsub_u8(s, vget_low_u8(d)));
      } else {
        uint32_t word;
        memcpy(&word, row, 4);
        const uint8x8_t s = vreinterpret_u8_u32(vdup_n_u32(word));
        word = vget_lane_u32(vreinterpret_u32_u8(up ? vqadd_u8(s, vget_low_u8(d)) : vqsub_u8(s, vget_low_u8(d))), 0);
        memcpy(row, &word, 4);
      }
    }
    return;
  }
#endif
  for (int i = 0; i < n; i++)
    for (int x = 0; x < n; x++) {
      uint8_t *p = dst + i * stride + x;
      const int32_t s = (int32_t)((uint32_t)*p + (uint32_t)value);
      *p = (uint8_t)(s < 0 ? 0 : (s > 255 ? 255 : s));
    }
}

void dovo_vp9_add_dc_u16(uint16_t *dst, ptrdiff_t stride, int n, int value, int maxValue) {
#if defined(__aarch64__)
  const int32x4_t add = vdupq_n_s32(value), hi = vdupq_n_s32(maxValue), zero = vdupq_n_s32(0);
  for (int i = 0; i < n; i++) {
    uint16_t *row = dst + i * stride;
    for (int x = 0; x < n; x += 4) {
      const int32x4_t s = vaddq_s32(vreinterpretq_s32_u32(vmovl_u16(vld1_u16(row + x))), add);
      vst1_u16(row + x, vmovn_u32(vreinterpretq_u32_s32(vminq_s32(vmaxq_s32(s, zero), hi))));
    }
  }
#else
  for (int i = 0; i < n; i++)
    for (int x = 0; x < n; x++) {
      uint16_t *p = dst + i * stride + x;
      const int32_t s = (int32_t)((uint32_t)*p + (uint32_t)value);
      *p = (uint16_t)(s < 0 ? 0 : (s > maxValue ? maxValue : s));
    }
#endif
}
