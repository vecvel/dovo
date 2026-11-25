// OWNER: NAT-SIMD
//
// VP9 inverse transforms (VP9 bitstream specification, 8.7.1 and 8.7.2) for 8-bit video: rows,
// then columns, four rows or columns per pass on four 32-bit lanes, every butterfly in the order
// of the Swift reference (Vp9Transform.swift / Vp9Butterflies.swift) with the same wrapping
// arithmetic. Between the passes each group of four rows is turned into four columns with a 4x4
// lane transpose, so both passes load contiguous vectors.

#include "dovo_simd_vp9.h"

#include <string.h>

#if defined(__ARM_NEON)
#include <arm_neon.h>
typedef int32x4_t V;
#define DOVO_V(x) vdupq_n_s32(x)
#else
typedef int32_t V __attribute__((vector_size(16)));
#define DOVO_V(x) ((V){(x), (x), (x), (x)})
#endif

#include "dovo_vp9_butterflies.inc"

static inline V load4(const int32_t *p) {
#if defined(__ARM_NEON)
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
#if defined(__ARM_NEON)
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
#if defined(__ARM_NEON)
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

void dovo_vp9_itx_add_u8(const int32_t *coefT, int txSize, int txType, int maxRow, uint8_t *dst, ptrdiff_t stride) {
  const int log2 = txSize + 2, n = 1 << log2;
  const int rowAdst = txType == 2 || txType == 3;
  const int colAdst = txType == 1 || txType == 3;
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
#if defined(__ARM_NEON)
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
#if defined(__ARM_NEON)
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
