// OWNER: NAT-SIMD
//
// VP9 inverse transforms for 10- and 12-bit video (VP9 bitstream specification, 8.7.2). The
// products of the 16- and 8-point ADST outgrow 32 bits at these depths, so every step runs on
// 64-bit lanes, four per vector (two NEON registers), in the order of the Swift reference with
// the same wrapping. Rows are loaded as 32-bit coefficients and widened; between the passes each
// group of four rows is turned into four columns.

#include "dovo_simd_vp9.h"

#include <string.h>

typedef int64_t V __attribute__((vector_size(32)));
typedef int32_t V32 __attribute__((vector_size(16)));
#define DOVO_V(x) ((V){(x), (x), (x), (x)})

#include "dovo_vp9_butterflies.inc"

static inline V load4(const int32_t *p) {
  V32 v;
  memcpy(&v, p, sizeof v);
  return __builtin_convertvector(v, V);
}

static inline V load4w(const int64_t *p) {
  V v;
  memcpy(&v, p, sizeof v);
  return v;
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

void dovo_vp9_itx_add_u16(const int32_t *coefT, int txSize, int txType, int maxRow, uint16_t *dst, ptrdiff_t stride,
                          int maxValue) {
  const int log2 = txSize + 2, n = 1 << log2;
  const int rowAdst = txType == 2 || txType == 3;
  const int colAdst = txType == 1 || txType == 3;
  int64_t tmp[32 * 32] __attribute__((aligned(32)));
  V v[32];
  for (int r0 = 0; r0 < n; r0 += 4) {
    if (r0 > maxRow) {
      memset(tmp + r0 * n, 0, (size_t)(n - r0) * n * sizeof(int64_t));
      break;
    }
    for (int j = 0; j < n; j++) v[j] = load4(coefT + j * n + r0);
    transform(v, log2, rowAdst);
    for (int j = 0; j < n; j += 4)
      for (int k = 0; k < 4; k++) {
        const V row = {v[j][k], v[j + 1][k], v[j + 2][k], v[j + 3][k]};
        memcpy(tmp + (r0 + k) * n + j, &row, sizeof row);
      }
  }
  const int shift = log2 + 2 < 6 ? log2 + 2 : 6;
  const V round = DOVO_V(1 << (shift - 1));
  for (int c0 = 0; c0 < n; c0 += 4) {
    for (int i = 0; i < n; i++) v[i] = load4w(tmp + i * n + c0);
    transform(v, log2, colAdst);
    for (int i = 0; i < n; i++) {
      const V r = (v[i] + round) >> shift;
      uint16_t *row = dst + i * stride + c0;
      for (int k = 0; k < 4; k++) {
        const int64_t s = (int64_t)row[k] + r[k];
        row[k] = (uint16_t)(s < 0 ? 0 : (s > maxValue ? maxValue : s));
      }
    }
  }
}
