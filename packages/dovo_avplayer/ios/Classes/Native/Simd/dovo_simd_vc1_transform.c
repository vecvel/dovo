// OWNER: NAT-SIMD
//
// Inverse transforms of the VC-1 / WMV and MPEG-4 Part 2 / MPEG-2 decoders on NEON: the VC-1
// fast transform (SMPTE 421M 8.1.4, 8x8 / 8x4 / 4x8 / 4x4), its older reference-precision 8x8, the
// 11-bit-cosine 8x8 transform with the 181/256 odd butterfly (WMV 7/8 and the X8 intra blocks),
// the MPEG 8x8 IDCT (separable even/odd butterflies, IEEE 1180 accuracy), and the residual writers.
//
// Every 1-D pass is written once on a lane type V: four 32-bit NEON lanes on arm64, one int32 in
// the plain C build. Rows run with one row per lane (the block is transposed in registers), columns
// with one column per lane. Arithmetic wraps in 32 bits exactly as the Swift reference does, so the
// results match it bit for bit on any input.

#include "dovo_simd_vc1.h"

#if defined(__ARM_NEON)
#include <arm_neon.h>
typedef int32x4_t V;
#define VADD(a, b) vaddq_s32((a), (b))
#define VSUB(a, b) vsubq_s32((a), (b))
#define VMUL(a, k) vmulq_n_s32((a), (k))
#define VSHR(a, n) vshrq_n_s32((a), (n))
#define VSHL(a, n) vshlq_n_s32((a), (n))
#define VDUP(k) vdupq_n_s32(k)
#else
typedef int32_t V;
#define VADD(a, b) ((int32_t)((uint32_t)(a) + (uint32_t)(b)))
#define VSUB(a, b) ((int32_t)((uint32_t)(a) - (uint32_t)(b)))
#define VMUL(a, k) ((int32_t)((uint32_t)(a) * (uint32_t)(k)))
#define VSHR(a, n) ((int32_t)(a) >> (n))
#define VSHL(a, n) ((int32_t)((uint32_t)(a) << (n)))
#define VDUP(k) ((int32_t)(k))
#endif

// MARK: - 1-D passes

// VC-1 fast transform, 8-point row: rounding +4, shift 3.
static inline void vc1Row8(const V *s, V *d) {
  V t1 = VADD(VMUL(VADD(s[0], s[4]), 12), VDUP(4));
  V t2 = VADD(VMUL(VSUB(s[0], s[4]), 12), VDUP(4));
  V t3 = VADD(VMUL(s[2], 16), VMUL(s[6], 6));
  V t4 = VSUB(VMUL(s[2], 6), VMUL(s[6], 16));
  V t5 = VADD(t1, t3), t6 = VADD(t2, t4), t7 = VSUB(t2, t4), t8 = VSUB(t1, t3);
  V o1 = VADD(VADD(VADD(VMUL(s[1], 16), VMUL(s[3], 15)), VMUL(s[5], 9)), VMUL(s[7], 4));
  V o2 = VSUB(VSUB(VSUB(VMUL(s[1], 15), VMUL(s[3], 4)), VMUL(s[5], 16)), VMUL(s[7], 9));
  V o3 = VADD(VADD(VSUB(VMUL(s[1], 9), VMUL(s[3], 16)), VMUL(s[5], 4)), VMUL(s[7], 15));
  V o4 = VSUB(VADD(VSUB(VMUL(s[1], 4), VMUL(s[3], 9)), VMUL(s[5], 15)), VMUL(s[7], 16));
  d[0] = VSHR(VADD(t5, o1), 3); d[1] = VSHR(VADD(t6, o2), 3);
  d[2] = VSHR(VADD(t7, o3), 3); d[3] = VSHR(VADD(t8, o4), 3);
  d[4] = VSHR(VSUB(t8, o4), 3); d[5] = VSHR(VSUB(t7, o3), 3);
  d[6] = VSHR(VSUB(t6, o2), 3); d[7] = VSHR(VSUB(t5, o1), 3);
}

// VC-1 fast transform, 4-point row.
static inline void vc1Row4(const V *s, V *d) {
  V t1 = VADD(VMUL(VADD(s[0], s[2]), 17), VDUP(4));
  V t2 = VADD(VMUL(VSUB(s[0], s[2]), 17), VDUP(4));
  V t3 = VADD(VMUL(s[1], 22), VMUL(s[3], 10));
  V t4 = VSUB(VMUL(s[3], 22), VMUL(s[1], 10));
  d[0] = VSHR(VADD(t1, t3), 3); d[1] = VSHR(VSUB(t2, t4), 3);
  d[2] = VSHR(VADD(t2, t4), 3); d[3] = VSHR(VSUB(t1, t3), 3);
}

// VC-1 fast transform, 8-point column: rounding +64, shift 7, +1 on the lower half.
static inline void vc1Col8(const V *e, V *o) {
  V t1 = VADD(VMUL(VADD(e[0], e[4]), 12), VDUP(64));
  V t2 = VADD(VMUL(VSUB(e[0], e[4]), 12), VDUP(64));
  V t3 = VADD(VMUL(e[2], 16), VMUL(e[6], 6));
  V t4 = VSUB(VMUL(e[2], 6), VMUL(e[6], 16));
  V t5 = VADD(t1, t3), t6 = VADD(t2, t4), t7 = VSUB(t2, t4), t8 = VSUB(t1, t3);
  V o1 = VADD(VADD(VADD(VMUL(e[1], 16), VMUL(e[3], 15)), VMUL(e[5], 9)), VMUL(e[7], 4));
  V o2 = VSUB(VSUB(VSUB(VMUL(e[1], 15), VMUL(e[3], 4)), VMUL(e[5], 16)), VMUL(e[7], 9));
  V o3 = VADD(VADD(VSUB(VMUL(e[1], 9), VMUL(e[3], 16)), VMUL(e[5], 4)), VMUL(e[7], 15));
  V o4 = VSUB(VADD(VSUB(VMUL(e[1], 4), VMUL(e[3], 9)), VMUL(e[5], 15)), VMUL(e[7], 16));
  V one = VDUP(1);
  o[0] = VSHR(VADD(t5, o1), 7); o[1] = VSHR(VADD(t6, o2), 7);
  o[2] = VSHR(VADD(t7, o3), 7); o[3] = VSHR(VADD(t8, o4), 7);
  o[4] = VSHR(VADD(VSUB(t8, o4), one), 7); o[5] = VSHR(VADD(VSUB(t7, o3), one), 7);
  o[6] = VSHR(VADD(VSUB(t6, o2), one), 7); o[7] = VSHR(VADD(VSUB(t5, o1), one), 7);
}

// VC-1 fast transform, 4-point column.
static inline void vc1Col4(const V *e, V *o) {
  V t1 = VADD(VMUL(VADD(e[0], e[2]), 17), VDUP(64));
  V t2 = VADD(VMUL(VSUB(e[0], e[2]), 17), VDUP(64));
  V t3 = VADD(VMUL(e[1], 22), VMUL(e[3], 10));
  V t4 = VSUB(VMUL(e[3], 22), VMUL(e[1], 10));
  o[0] = VSHR(VADD(t1, t3), 7); o[1] = VSHR(VSUB(t2, t4), 7);
  o[2] = VSHR(VADD(t2, t4), 7); o[3] = VSHR(VSUB(t1, t3), 7);
}

// The MPEG 8-point IDCT (2048 * sqrt(2) * cos(k * pi / 16) cosines), one pass. Rows: inputs scaled
// by 2^11, +128, outputs >> 8. Columns: inputs scaled by 2^8, +8192, rounded products >> 3,
// outputs >> 14 (the caller clamps).
enum { kW1 = 2841, kW2 = 2676, kW3 = 2408, kW5 = 1609, kW6 = 1108, kW7 = 565 };

static inline void mpegRow(const V *b, V *o) {
  V x1 = VSHL(b[4], 11);
  V x2 = b[6], x3 = b[2], x4 = b[1], x5 = b[7], x6 = b[5], x7 = b[3];
  V x0 = VADD(VSHL(b[0], 11), VDUP(128));
  V x8 = VMUL(VADD(x4, x5), kW7);
  x4 = VADD(x8, VMUL(x4, kW1 - kW7));
  x5 = VSUB(x8, VMUL(x5, kW1 + kW7));
  x8 = VMUL(VADD(x6, x7), kW3);
  x6 = VSUB(x8, VMUL(x6, kW3 - kW5));
  x7 = VSUB(x8, VMUL(x7, kW3 + kW5));
  x8 = VADD(x0, x1);
  x0 = VSUB(x0, x1);
  x1 = VMUL(VADD(x3, x2), kW6);
  x2 = VSUB(x1, VMUL(x2, kW2 + kW6));
  x3 = VADD(x1, VMUL(x3, kW2 - kW6));
  x1 = VADD(x4, x6);
  x4 = VSUB(x4, x6);
  x6 = VADD(x5, x7);
  x5 = VSUB(x5, x7);
  x7 = VADD(x8, x3);
  x8 = VSUB(x8, x3);
  x3 = VADD(x0, x2);
  x0 = VSUB(x0, x2);
  x2 = VSHR(VADD(VMUL(VADD(x4, x5), 181), VDUP(128)), 8);
  x4 = VSHR(VADD(VMUL(VSUB(x4, x5), 181), VDUP(128)), 8);
  o[0] = VSHR(VADD(x7, x1), 8); o[1] = VSHR(VADD(x3, x2), 8);
  o[2] = VSHR(VADD(x0, x4), 8); o[3] = VSHR(VADD(x8, x6), 8);
  o[4] = VSHR(VSUB(x8, x6), 8); o[5] = VSHR(VSUB(x0, x4), 8);
  o[6] = VSHR(VSUB(x3, x2), 8); o[7] = VSHR(VSUB(x7, x1), 8);
}

static inline void mpegCol(const V *b, V *o) {
  V four = VDUP(4);
  V x1 = VSHL(b[4], 8);
  V x2 = b[6], x3 = b[2], x4 = b[1], x5 = b[7], x6 = b[5], x7 = b[3];
  V x0 = VADD(VSHL(b[0], 8), VDUP(8192));
  V x8 = VADD(VMUL(VADD(x4, x5), kW7), four);
  x4 = VSHR(VADD(x8, VMUL(x4, kW1 - kW7)), 3);
  x5 = VSHR(VSUB(x8, VMUL(x5, kW1 + kW7)), 3);
  x8 = VADD(VMUL(VADD(x6, x7), kW3), four);
  x6 = VSHR(VSUB(x8, VMUL(x6, kW3 - kW5)), 3);
  x7 = VSHR(VSUB(x8, VMUL(x7, kW3 + kW5)), 3);
  x8 = VADD(x0, x1);
  x0 = VSUB(x0, x1);
  x1 = VADD(VMUL(VADD(x3, x2), kW6), four);
  x2 = VSHR(VSUB(x1, VMUL(x2, kW2 + kW6)), 3);
  x3 = VSHR(VADD(x1, VMUL(x3, kW2 - kW6)), 3);
  x1 = VADD(x4, x6);
  x4 = VSUB(x4, x6);
  x6 = VADD(x5, x7);
  x5 = VSUB(x5, x7);
  x7 = VADD(x8, x3);
  x8 = VSUB(x8, x3);
  x3 = VADD(x0, x2);
  x0 = VSUB(x0, x2);
  x2 = VSHR(VADD(VMUL(VADD(x4, x5), 181), VDUP(128)), 8);
  x4 = VSHR(VADD(VMUL(VSUB(x4, x5), 181), VDUP(128)), 8);
  o[0] = VSHR(VADD(x7, x1), 14); o[1] = VSHR(VADD(x3, x2), 14);
  o[2] = VSHR(VADD(x0, x4), 14); o[3] = VSHR(VADD(x8, x6), 14);
  o[4] = VSHR(VSUB(x8, x6), 14); o[5] = VSHR(VSUB(x0, x4), 14);
  o[6] = VSHR(VSUB(x3, x2), 14); o[7] = VSHR(VSUB(x7, x1), 14);
}

// 181 * x rounded >> 8: 32-bit wrapping for the X8 blocks; exact (64-bit product) for WMV 7/8,
// whose reference computes in 64 bits.
#if defined(__ARM_NEON)
static inline V oddWide(V x) {
  int64x2_t lo = vmull_n_s32(vget_low_s32(x), 181), hi = vmull_high_n_s32(x, 181);
  lo = vshrq_n_s64(vaddq_s64(lo, vdupq_n_s64(128)), 8);
  hi = vshrq_n_s64(vaddq_s64(hi, vdupq_n_s64(128)), 8);
  return vcombine_s32(vmovn_s64(lo), vmovn_s64(hi));
}
#else
static inline V oddWide(V x) { return (int32_t)(((int64_t)x * 181 + 128) >> 8); }
#endif
static inline V oddWrap(V x) { return VSHR(VADD(VMUL(x, 181), VDUP(128)), 8); }

enum { kV0 = 2048 };

// The 11-bit-cosine transform. Row: outputs (v + 128) >> 8. Column: products rounded >> 3,
// outputs (v + 8192) >> 14 (left unclamped, unnarrowed here).
#define ELEVEN_BIT_ROW(NAME, ODD) \
  static inline void NAME(const V *s, V *o) { \
    V a1 = VADD(VMUL(s[1], kW1), VMUL(s[7], kW7)), a7 = VSUB(VMUL(s[1], kW7), VMUL(s[7], kW1)); \
    V a5 = VADD(VMUL(s[5], kW5), VMUL(s[3], kW3)), a3 = VSUB(VMUL(s[5], kW3), VMUL(s[3], kW5)); \
    V a2 = VADD(VMUL(s[2], kW2), VMUL(s[6], kW6)), a6 = VSUB(VMUL(s[2], kW6), VMUL(s[6], kW2)); \
    V a0 = VADD(VMUL(s[0], kV0), VMUL(s[4], kV0)), a4 = VSUB(VMUL(s[0], kV0), VMUL(s[4], kV0)); \
    V t1 = ODD(VSUB(VADD(VSUB(a1, a5), a7), a3)); \
    V t2 = ODD(VADD(VSUB(VSUB(a1, a5), a7), a3)); \
    V r = VDUP(128); \
    o[0] = VSHR(VADD(VADD(VADD(VADD(a0, a2), a1), a5), r), 8); \
    o[1] = VSHR(VADD(VADD(VADD(a4, a6), t1), r), 8); \
    o[2] = VSHR(VADD(VADD(VSUB(a4, a6), t2), r), 8); \
    o[3] = VSHR(VADD(VADD(VADD(VSUB(a0, a2), a7), a3), r), 8); \
    o[4] = VSHR(VADD(VSUB(VSUB(VSUB(a0, a2), a7), a3), r), 8); \
    o[5] = VSHR(VADD(VSUB(VSUB(a4, a6), t2), r), 8); \
    o[6] = VSHR(VADD(VSUB(VADD(a4, a6), t1), r), 8); \
    o[7] = VSHR(VADD(VSUB(VSUB(VADD(a0, a2), a1), a5), r), 8); \
  }

#define ELEVEN_BIT_COL(NAME, ODD) \
  static inline void NAME(const V *s, V *o) { \
    V f = VDUP(4); \
    V a1 = VSHR(VADD(VADD(VMUL(s[1], kW1), VMUL(s[7], kW7)), f), 3); \
    V a7 = VSHR(VADD(VSUB(VMUL(s[1], kW7), VMUL(s[7], kW1)), f), 3); \
    V a5 = VSHR(VADD(VADD(VMUL(s[5], kW5), VMUL(s[3], kW3)), f), 3); \
    V a3 = VSHR(VADD(VSUB(VMUL(s[5], kW3), VMUL(s[3], kW5)), f), 3); \
    V a2 = VSHR(VADD(VADD(VMUL(s[2], kW2), VMUL(s[6], kW6)), f), 3); \
    V a6 = VSHR(VADD(VSUB(VMUL(s[2], kW6), VMUL(s[6], kW2)), f), 3); \
    V a0 = VSHR(VADD(VMUL(s[0], kV0), VMUL(s[4], kV0)), 3); \
    V a4 = VSHR(VSUB(VMUL(s[0], kV0), VMUL(s[4], kV0)), 3); \
    V t1 = ODD(VSUB(VADD(VSUB(a1, a5), a7), a3)); \
    V t2 = ODD(VADD(VSUB(VSUB(a1, a5), a7), a3)); \
    V r = VDUP(1 << 13); \
    o[0] = VSHR(VADD(VADD(VADD(VADD(a0, a2), a1), a5), r), 14); \
    o[1] = VSHR(VADD(VADD(VADD(a4, a6), t1), r), 14); \
    o[2] = VSHR(VADD(VADD(VSUB(a4, a6), t2), r), 14); \
    o[3] = VSHR(VADD(VADD(VADD(VSUB(a0, a2), a7), a3), r), 14); \
    o[4] = VSHR(VADD(VSUB(VSUB(VSUB(a0, a2), a7), a3), r), 14); \
    o[5] = VSHR(VADD(VSUB(VSUB(a4, a6), t2), r), 14); \
    o[6] = VSHR(VADD(VSUB(VADD(a4, a6), t1), r), 14); \
    o[7] = VSHR(VADD(VSUB(VSUB(VADD(a0, a2), a1), a5), r), 14); \
  }

ELEVEN_BIT_ROW(wmvRow, oddWide)
ELEVEN_BIT_COL(wmvCol, oddWide)
ELEVEN_BIT_ROW(x8Row, oddWrap)
ELEVEN_BIT_COL(x8Col, oddWrap)

// The reference-precision 8-point transform of RES_FASTTX = 0 streams (14-bit cosines).
enum { kL1 = 22725, kL2 = 21407, kL3 = 19266, kL4 = 16383, kL5 = 12873, kL6 = 8867, kL7 = 4520 };

// Row: (sum + 2^10) >> 11, or s0 << 3 when the AC terms are all zero (the caller selects).
static inline void legacyRow8(const V *s, V *o) {
  V base = VADD(VMUL(s[0], kL4), VDUP(1 << 10));
  V a0 = VADD(VADD(VADD(base, VMUL(s[2], kL2)), VMUL(s[4], kL4)), VMUL(s[6], kL6));
  V a1 = VSUB(VSUB(VADD(base, VMUL(s[2], kL6)), VMUL(s[4], kL4)), VMUL(s[6], kL2));
  V a2 = VADD(VSUB(VSUB(base, VMUL(s[2], kL6)), VMUL(s[4], kL4)), VMUL(s[6], kL2));
  V a3 = VSUB(VADD(VSUB(base, VMUL(s[2], kL2)), VMUL(s[4], kL4)), VMUL(s[6], kL6));
  V b0 = VADD(VADD(VADD(VMUL(s[1], kL1), VMUL(s[3], kL3)), VMUL(s[5], kL5)), VMUL(s[7], kL7));
  V b1 = VSUB(VSUB(VSUB(VMUL(s[1], kL3), VMUL(s[3], kL7)), VMUL(s[5], kL1)), VMUL(s[7], kL5));
  V b2 = VADD(VADD(VSUB(VMUL(s[1], kL5), VMUL(s[3], kL1)), VMUL(s[5], kL7)), VMUL(s[7], kL3));
  V b3 = VSUB(VADD(VSUB(VMUL(s[1], kL7), VMUL(s[3], kL5)), VMUL(s[5], kL3)), VMUL(s[7], kL1));
  o[0] = VSHR(VADD(a0, b0), 11); o[7] = VSHR(VSUB(a0, b0), 11);
  o[1] = VSHR(VADD(a1, b1), 11); o[6] = VSHR(VSUB(a1, b1), 11);
  o[2] = VSHR(VADD(a2, b2), 11); o[5] = VSHR(VSUB(a2, b2), 11);
  o[3] = VSHR(VADD(a3, b3), 11); o[4] = VSHR(VSUB(a3, b3), 11);
}

static inline void legacyCol8(const V *s, V *o) {
  V base = VMUL(VADD(s[0], VDUP(32)), kL4);
  V a0 = VADD(VADD(VADD(base, VMUL(s[2], kL2)), VMUL(s[4], kL4)), VMUL(s[6], kL6));
  V a1 = VSUB(VSUB(VADD(base, VMUL(s[2], kL6)), VMUL(s[4], kL4)), VMUL(s[6], kL2));
  V a2 = VADD(VSUB(VSUB(base, VMUL(s[2], kL6)), VMUL(s[4], kL4)), VMUL(s[6], kL2));
  V a3 = VSUB(VADD(VSUB(base, VMUL(s[2], kL2)), VMUL(s[4], kL4)), VMUL(s[6], kL6));
  V b0 = VADD(VADD(VADD(VMUL(s[1], kL1), VMUL(s[3], kL3)), VMUL(s[5], kL5)), VMUL(s[7], kL7));
  V b1 = VSUB(VSUB(VSUB(VMUL(s[1], kL3), VMUL(s[3], kL7)), VMUL(s[5], kL1)), VMUL(s[7], kL5));
  V b2 = VADD(VADD(VSUB(VMUL(s[1], kL5), VMUL(s[3], kL1)), VMUL(s[5], kL7)), VMUL(s[7], kL3));
  V b3 = VSUB(VADD(VSUB(VMUL(s[1], kL7), VMUL(s[3], kL5)), VMUL(s[5], kL3)), VMUL(s[7], kL1));
  o[0] = VSHR(VADD(a0, b0), 20); o[1] = VSHR(VADD(a1, b1), 20);
  o[2] = VSHR(VADD(a2, b2), 20); o[3] = VSHR(VADD(a3, b3), 20);
  o[4] = VSHR(VSUB(a3, b3), 20); o[5] = VSHR(VSUB(a2, b2), 20);
  o[6] = VSHR(VSUB(a1, b1), 20); o[7] = VSHR(VSUB(a0, b0), 20);
}

__attribute__((unused)) static inline uint8_t clampByte(int32_t v) { return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v)); }
__attribute__((unused)) static inline int16_t clampShort(int32_t v) { return (int16_t)(v < -32768 ? -32768 : (v > 32767 ? 32767 : v)); }

#if defined(__ARM_NEON)

// MARK: - NEON data movement

static inline void transpose4(V *a, V *b, V *c, V *d) {
  int32x4_t t0 = vtrn1q_s32(*a, *b), t1 = vtrn2q_s32(*a, *b);
  int32x4_t t2 = vtrn1q_s32(*c, *d), t3 = vtrn2q_s32(*c, *d);
  *a = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2)));
  *b = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3)));
  *c = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2)));
  *d = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3)));
}

static inline void transpose8x8s16(int16x8_t *r) {
  int16x8_t a0 = vtrn1q_s16(r[0], r[1]), a1 = vtrn2q_s16(r[0], r[1]);
  int16x8_t a2 = vtrn1q_s16(r[2], r[3]), a3 = vtrn2q_s16(r[2], r[3]);
  int16x8_t a4 = vtrn1q_s16(r[4], r[5]), a5 = vtrn2q_s16(r[4], r[5]);
  int16x8_t a6 = vtrn1q_s16(r[6], r[7]), a7 = vtrn2q_s16(r[6], r[7]);
#define S32(x) vreinterpretq_s32_s16(x)
  int32x4_t b0 = vtrn1q_s32(S32(a0), S32(a2)), b2 = vtrn2q_s32(S32(a0), S32(a2));
  int32x4_t b1 = vtrn1q_s32(S32(a1), S32(a3)), b3 = vtrn2q_s32(S32(a1), S32(a3));
  int32x4_t b4 = vtrn1q_s32(S32(a4), S32(a6)), b6 = vtrn2q_s32(S32(a4), S32(a6));
  int32x4_t b5 = vtrn1q_s32(S32(a5), S32(a7)), b7 = vtrn2q_s32(S32(a5), S32(a7));
#undef S32
#define T1(x, y) vreinterpretq_s16_s64(vtrn1q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
#define T2(x, y) vreinterpretq_s16_s64(vtrn2q_s64(vreinterpretq_s64_s32(x), vreinterpretq_s64_s32(y)))
  r[0] = T1(b0, b4); r[4] = T2(b0, b4);
  r[1] = T1(b1, b5); r[5] = T2(b1, b5);
  r[2] = T1(b2, b6); r[6] = T2(b2, b6);
  r[3] = T1(b3, b7); r[7] = T2(b3, b7);
#undef T1
#undef T2
}

// Loads an 8x8 int16 block (stride 8) as columns: lo[k] / hi[k] hold column k of rows 0-3 / 4-7.
static inline void loadColumns8x8(const int16_t *block, V *lo, V *hi) {
  int16x8_t r[8];
  for (int i = 0; i < 8; i++) r[i] = vld1q_s16(block + i * 8);
  transpose8x8s16(r);
  for (int k = 0; k < 8; k++) {
    lo[k] = vmovl_s16(vget_low_s16(r[k]));
    hi[k] = vmovl_high_s16(r[k]);
  }
}

// Row results (lo[k] / hi[k]: position k of rows 0-3 / 4-7) to row vectors: left[r] / right[r]
// hold columns 0-3 / 4-7 of row r.
static inline void rowsToRowVectors(V *lo, V *hi, V *left, V *right) {
  for (int k = 0; k < 8; k++) { left[k] = k < 4 ? lo[k] : hi[k - 4]; right[k] = k < 4 ? lo[k + 4] : hi[k]; }
  transpose4(&left[0], &left[1], &left[2], &left[3]);
  transpose4(&left[4], &left[5], &left[6], &left[7]);
  transpose4(&right[0], &right[1], &right[2], &right[3]);
  transpose4(&right[4], &right[5], &right[6], &right[7]);
}

static inline void storeRowTruncated(int16_t *p, V left, V right) {
  vst1q_s16(p, vcombine_s16(vmovn_s32(left), vmovn_s32(right)));
}

// MARK: - VC-1 fast transform

void dovo_vc1_itx8x8(int16_t *block) {
  V lo[8], hi[8], dl[8], dh[8], left[8], right[8], ol[8], or_[8];
  loadColumns8x8(block, lo, hi);
  vc1Row8(lo, dl);
  vc1Row8(hi, dh);
  rowsToRowVectors(dl, dh, left, right);
  vc1Col8(left, ol);
  vc1Col8(right, or_);
  for (int r = 0; r < 8; r++) storeRowTruncated(block + r * 8, ol[r], or_[r]);
}

void dovo_vc1_itx8x4(int16_t *block) {
  V l[4], h[4], c[8], d[8], ol[4], or_[4];
  for (int r = 0; r < 4; r++) {
    int16x8_t row = vld1q_s16(block + r * 8);
    l[r] = vmovl_s16(vget_low_s16(row));
    h[r] = vmovl_high_s16(row);
  }
  transpose4(&l[0], &l[1], &l[2], &l[3]);
  transpose4(&h[0], &h[1], &h[2], &h[3]);
  for (int k = 0; k < 4; k++) { c[k] = l[k]; c[k + 4] = h[k]; }
  vc1Row8(c, d);
  transpose4(&d[0], &d[1], &d[2], &d[3]);
  transpose4(&d[4], &d[5], &d[6], &d[7]);
  vc1Col4(d, ol);
  vc1Col4(d + 4, or_);
  for (int r = 0; r < 4; r++) storeRowTruncated(block + r * 8, ol[r], or_[r]);
}

void dovo_vc1_itx4x8(int16_t *block) {
  V rows[8], d[8], o[8];
  for (int r = 0; r < 8; r++) rows[r] = vmovl_s16(vld1_s16(block + r * 8));
  transpose4(&rows[0], &rows[1], &rows[2], &rows[3]);
  transpose4(&rows[4], &rows[5], &rows[6], &rows[7]);
  vc1Row4(rows, d);
  vc1Row4(rows + 4, d + 4);
  transpose4(&d[0], &d[1], &d[2], &d[3]);
  transpose4(&d[4], &d[5], &d[6], &d[7]);
  vc1Col8(d, o);
  for (int r = 0; r < 8; r++) vst1_s16(block + r * 8, vmovn_s32(o[r]));
}

void dovo_vc1_itx4x4(int16_t *block) {
  V rows[4], d[4], o[4];
  for (int r = 0; r < 4; r++) rows[r] = vmovl_s16(vld1_s16(block + r * 8));
  transpose4(&rows[0], &rows[1], &rows[2], &rows[3]);
  vc1Row4(rows, d);
  transpose4(&d[0], &d[1], &d[2], &d[3]);
  vc1Col4(d, o);
  for (int r = 0; r < 4; r++) vst1_s16(block + r * 8, vmovn_s32(o[r]));
}

// MARK: - Residual writers

void dovo_vc1_add_residual(const int16_t *block, uint8_t *dst, ptrdiff_t stride, int w, int h) {
  if (w == 8) {
    for (int y = 0; y < h; y++) {
      uint8_t *d = dst + y * stride;
      int16x8_t s = vqaddq_s16(vld1q_s16(block + y * 8), vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))));
      vst1_u8(d, vqmovun_s16(s));
    }
  } else {
    for (int y = 0; y < h; y++) {
      uint8_t *d = dst + y * stride;
      uint32_t word;
      __builtin_memcpy(&word, d, 4);
      uint8x8_t p = vreinterpret_u8_u32(vdup_n_u32(word));
      int16x8_t s = vqaddq_s16(vcombine_s16(vld1_s16(block + y * 8), vdup_n_s16(0)),
                               vreinterpretq_s16_u16(vmovl_u8(p)));
      vst1_lane_u32((uint32_t *)(void *)d, vreinterpret_u32_u8(vqmovun_s16(s)), 0);
    }
  }
}

void dovo_vc1_add_constant(int32_t value, uint8_t *dst, ptrdiff_t stride, int w, int h) {
  if (value > INT32_MAX - 255) {
    // The 32-bit sum can wrap: sample by sample, exactly as the reference.
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x++) {
        uint8_t *d = dst + y * stride + x;
        *d = clampByte((int32_t)((uint32_t)*d + (uint32_t)value));
      }
    return;
  }
  // Samples are 0...255, so a constant beyond +-255 clamps like +-255: 16-bit lanes suffice.
  int16x8_t add = vdupq_n_s16((int16_t)(value < -255 ? -255 : (value > 255 ? 255 : value)));
  for (int y = 0; y < h; y++) {
    uint8_t *d = dst + y * stride;
    if (w == 8) {
      vst1_u8(d, vqmovun_s16(vaddq_s16(vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))), add)));
    } else {
      uint32_t word;
      __builtin_memcpy(&word, d, 4);
      uint8x8_t p = vreinterpret_u8_u32(vdup_n_u32(word));
      word = vget_lane_u32(vreinterpret_u32_u8(vqmovun_s16(vaddq_s16(vreinterpretq_s16_u16(vmovl_u8(p)), add))), 0);
      __builtin_memcpy(d, &word, 4);
    }
  }
}

void dovo_vc1_put(const int16_t *block, ptrdiff_t blockStride, uint8_t *dst, ptrdiff_t stride, int32_t bias) {
  int32x4_t add = vdupq_n_s32(bias), zero = vdupq_n_s32(0), top = vdupq_n_s32(255);
  for (int y = 0; y < 8; y++) {
    int16x8_t r = vld1q_s16(block + y * blockStride);
    int32x4_t a = vaddq_s32(vmovl_s16(vget_low_s16(r)), add);
    int32x4_t b = vaddq_s32(vmovl_high_s16(r), add);
    a = vminq_s32(vmaxq_s32(a, zero), top);
    b = vminq_s32(vmaxq_s32(b, zero), top);
    vst1_u8(dst + y * stride,
            vmovn_u16(vcombine_u16(vmovn_u32(vreinterpretq_u32_s32(a)), vmovn_u32(vreinterpretq_u32_s32(b)))));
  }
}

// Adds eight 32-bit results (columns 0-3 and 4-7 of one row) to dst, clamping to 0...255.
static inline void addRow8(uint8_t *d, V left, V right) {
  int16x8_t r = vcombine_s16(vqmovn_s32(left), vqmovn_s32(right));
  vst1_u8(d, vqmovun_s16(vqaddq_s16(r, vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))))));
}

// MARK: - Reference-precision VC-1 8x8

// Rows of the reference-precision transform, results truncated to 16 bits, back as row vectors.
static inline void legacyRows(const int16_t *block, V *left, V *right) {
  V lo[8], hi[8], ol[8], oh[8];
  loadColumns8x8(block, lo, hi);
  legacyRow8(lo, ol);
  legacyRow8(hi, oh);
  V zero = vdupq_n_s32(0);
  V acl = zero, ach = zero;
  for (int k = 1; k < 8; k++) { acl = vorrq_s32(acl, lo[k]); ach = vorrq_s32(ach, hi[k]); }
  uint32x4_t dcl = vceqq_s32(acl, zero), dch = vceqq_s32(ach, zero);
  V dcvl = vshlq_n_s32(lo[0], 3), dcvh = vshlq_n_s32(hi[0], 3);
  int16x8_t r[8];
  for (int k = 0; k < 8; k++) {
    V a = vbslq_s32(dcl, dcvl, ol[k]), b = vbslq_s32(dch, dcvh, oh[k]);
    r[k] = vcombine_s16(vmovn_s32(a), vmovn_s32(b));  // r[k]: position k of rows 0-7
  }
  transpose8x8s16(r);  // r[i]: row i
  for (int i = 0; i < 8; i++) { left[i] = vmovl_s16(vget_low_s16(r[i])); right[i] = vmovl_high_s16(r[i]); }
}

void dovo_vc1_legacy_itx8x8(int16_t *block) {
  V left[8], right[8], ol[8], or_[8];
  legacyRows(block, left, right);
  legacyCol8(left, ol);
  legacyCol8(right, or_);
  for (int r = 0; r < 8; r++) storeRowTruncated(block + r * 8, ol[r], or_[r]);
}

void dovo_vc1_legacy_add8x8(int16_t *block, uint8_t *dst, ptrdiff_t stride) {
  V left[8], right[8], ol[8], or_[8];
  legacyRows(block, left, right);
  // The reference leaves the row results in the block.
  for (int i = 0; i < 8; i++) storeRowTruncated(block + i * 8, left[i], right[i]);
  legacyCol8(left, ol);
  legacyCol8(right, or_);
  for (int r = 0; r < 8; r++) addRow8(dst + r * stride, ol[r], or_[r]);
}

// MARK: - 11-bit-cosine transforms (WMV 7/8, X8)

void dovo_wmv_idct8x8(int16_t *block) {
  V lo[8], hi[8], ol[8], oh[8], left[8], right[8], cl[8], cr[8];
  loadColumns8x8(block, lo, hi);
  wmvRow(lo, ol);
  wmvRow(hi, oh);
  int16x8_t r[8];
  for (int k = 0; k < 8; k++) r[k] = vcombine_s16(vmovn_s32(ol[k]), vmovn_s32(oh[k]));
  transpose8x8s16(r);
  for (int i = 0; i < 8; i++) { left[i] = vmovl_s16(vget_low_s16(r[i])); right[i] = vmovl_high_s16(r[i]); }
  wmvCol(left, cl);
  wmvCol(right, cr);
  for (int i = 0; i < 8; i++) vst1q_s16(block + i * 8, vcombine_s16(vqmovn_s32(cl[i]), vqmovn_s32(cr[i])));
}

void dovo_x8_idct_add(int16_t *block, uint8_t *dst, ptrdiff_t stride) {
  V lo[8], hi[8], ol[8], oh[8], left[8], right[8], cl[8], cr[8];
  loadColumns8x8(block, lo, hi);
  x8Row(lo, ol);
  x8Row(hi, oh);
  int16x8_t r[8];
  for (int k = 0; k < 8; k++) r[k] = vcombine_s16(vmovn_s32(ol[k]), vmovn_s32(oh[k]));
  transpose8x8s16(r);
  for (int i = 0; i < 8; i++) {
    vst1q_s16(block + i * 8, r[i]);  // the reference leaves the row results in the block
    left[i] = vmovl_s16(vget_low_s16(r[i]));
    right[i] = vmovl_high_s16(r[i]);
  }
  x8Col(left, cl);
  x8Col(right, cr);
  for (int i = 0; i < 8; i++) {
    int16x8_t v = vcombine_s16(vmovn_s32(cl[i]), vmovn_s32(cr[i]));  // truncated, as the reference
    uint8_t *d = dst + i * stride;
    vst1_u8(d, vqmovun_s16(vqaddq_s16(v, vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))))));
  }
}

// MARK: - MPEG 8x8 IDCT

void dovo_m4v_idct(int16_t *block) {
  V lo[8], hi[8], ol[8], oh[8], left[8], right[8], cl[8], cr[8];
  loadColumns8x8(block, lo, hi);
  mpegRow(lo, ol);
  mpegRow(hi, oh);
  rowsToRowVectors(ol, oh, left, right);
  mpegCol(left, cl);
  mpegCol(right, cr);
  V lo256 = vdupq_n_s32(-256), hi255 = vdupq_n_s32(255);
  for (int i = 0; i < 8; i++) {
    V a = vminq_s32(vmaxq_s32(cl[i], lo256), hi255), b = vminq_s32(vmaxq_s32(cr[i], lo256), hi255);
    storeRowTruncated(block + i * 8, a, b);
  }
}

static inline void mpegStore(int16x8_t v, uint8_t *d, int add) {
  if (add) v = vaddq_s16(v, vreinterpretq_s16_u16(vmovl_u8(vld1_u8(d))));
  vst1_u8(d, vqmovun_s16(v));
}

void dovo_mpeg2_idct(int16_t *block, int rows, int dcOnly, uint8_t *dst, ptrdiff_t stride, int add) {
  if (dcOnly) {
    int32_t value = ((int32_t)block[0] + 4) >> 3;
    block[0] = 0;
    value = value < -256 ? -256 : (value > 255 ? 255 : value);
    int16x8_t v = vdupq_n_s16((int16_t)value);
    for (int y = 0; y < 8; y++) mpegStore(v, dst + y * stride, add);
    return;
  }
  // Rows without coefficients (by [rows]) transform as zeros.
  int16x8_t r[8];
  for (int i = 0; i < 8; i++) r[i] = (rows >> i) & 1 ? vld1q_s16(block + i * 8) : vdupq_n_s16(0);
  for (int i = 0; i < 8; i++) vst1q_s16(block + i * 8, vdupq_n_s16(0));
  V lo256 = vdupq_n_s32(-256), hi255 = vdupq_n_s32(255);
  if (rows == 1) {
    // Only row 0: every row of the column pass is (r0 + 32) >> 6.
    V lo[8], hi[8], ol[8], oh[8];
    transpose8x8s16(r);
    for (int k = 0; k < 8; k++) { lo[k] = vmovl_s16(vget_low_s16(r[k])); hi[k] = vmovl_high_s16(r[k]); }
    mpegRow(lo, ol);
    mpegRow(hi, oh);
    V left[8], right[8];
    rowsToRowVectors(ol, oh, left, right);
    V a = vminq_s32(vmaxq_s32(vshrq_n_s32(vaddq_s32(left[0], vdupq_n_s32(32)), 6), lo256), hi255);
    V b = vminq_s32(vmaxq_s32(vshrq_n_s32(vaddq_s32(right[0], vdupq_n_s32(32)), 6), lo256), hi255);
    int16x8_t v = vcombine_s16(vmovn_s32(a), vmovn_s32(b));
    for (int y = 0; y < 8; y++) mpegStore(v, dst + y * stride, add);
    return;
  }
  V lo[8], hi[8], ol[8], oh[8], left[8], right[8], cl[8], cr[8];
  transpose8x8s16(r);
  for (int k = 0; k < 8; k++) { lo[k] = vmovl_s16(vget_low_s16(r[k])); hi[k] = vmovl_high_s16(r[k]); }
  mpegRow(lo, ol);
  mpegRow(hi, oh);
  rowsToRowVectors(ol, oh, left, right);
  mpegCol(left, cl);
  mpegCol(right, cr);
  for (int i = 0; i < 8; i++) {
    V a = vminq_s32(vmaxq_s32(cl[i], lo256), hi255), b = vminq_s32(vmaxq_s32(cr[i], lo256), hi255);
    mpegStore(vcombine_s16(vmovn_s32(a), vmovn_s32(b)), dst + i * stride, add);
  }
}

#else  // Plain C: one row or column at a time through the same passes.

static void separable(int16_t *block, int w, int h, void (*row)(const V *, V *), void (*col)(const V *, V *),
                      int32_t *out) {
  int32_t tmp[64];
  for (int r = 0; r < h; r++) {
    V s[8], d[8];
    for (int k = 0; k < w; k++) s[k] = block[r * 8 + k];
    row(s, d);
    for (int k = 0; k < w; k++) tmp[r * 8 + k] = d[k];
  }
  for (int c = 0; c < w; c++) {
    V e[8], o[8];
    for (int r = 0; r < h; r++) e[r] = tmp[r * 8 + c];
    col(e, o);
    for (int r = 0; r < h; r++) out[r * 8 + c] = o[r];
  }
}

void dovo_vc1_itx8x8(int16_t *block) {
  int32_t out[64];
  separable(block, 8, 8, vc1Row8, vc1Col8, out);
  for (int i = 0; i < 64; i++) block[i] = (int16_t)out[i];
}
void dovo_vc1_itx8x4(int16_t *block) {
  int32_t out[64];
  separable(block, 8, 4, vc1Row8, vc1Col4, out);
  for (int i = 0; i < 32; i++) block[i] = (int16_t)out[i];
}
void dovo_vc1_itx4x8(int16_t *block) {
  int32_t out[64];
  separable(block, 4, 8, vc1Row4, vc1Col8, out);
  for (int r = 0; r < 8; r++) for (int c = 0; c < 4; c++) block[r * 8 + c] = (int16_t)out[r * 8 + c];
}
void dovo_vc1_itx4x4(int16_t *block) {
  int32_t out[64];
  separable(block, 4, 4, vc1Row4, vc1Col4, out);
  for (int r = 0; r < 4; r++) for (int c = 0; c < 4; c++) block[r * 8 + c] = (int16_t)out[r * 8 + c];
}

void dovo_vc1_add_residual(const int16_t *block, uint8_t *dst, ptrdiff_t stride, int w, int h) {
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) dst[y * stride + x] = clampByte(dst[y * stride + x] + block[y * 8 + x]);
}

void dovo_vc1_add_constant(int32_t value, uint8_t *dst, ptrdiff_t stride, int w, int h) {
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      uint8_t *d = dst + y * stride + x;
      *d = clampByte((int32_t)((uint32_t)*d + (uint32_t)value));
    }
}

void dovo_vc1_put(const int16_t *block, ptrdiff_t blockStride, uint8_t *dst, ptrdiff_t stride, int32_t bias) {
  for (int y = 0; y < 8; y++)
    for (int x = 0; x < 8; x++)
      dst[y * stride + x] = clampByte((int32_t)((uint32_t)block[y * blockStride + x] + (uint32_t)bias));
}

static void legacyRowsScalar(int16_t *block) {
  for (int r = 0; r < 8; r++) {
    int16_t *p = block + r * 8;
    V s[8], o[8];
    int ac = 0;
    for (int k = 0; k < 8; k++) { s[k] = p[k]; if (k) ac |= p[k]; }
    legacyRow8(s, o);
    for (int k = 0; k < 8; k++) p[k] = ac ? (int16_t)o[k] : (int16_t)VSHL(s[0], 3);
  }
}

void dovo_vc1_legacy_itx8x8(int16_t *block) {
  legacyRowsScalar(block);
  for (int c = 0; c < 8; c++) {
    V s[8], o[8];
    for (int r = 0; r < 8; r++) s[r] = block[r * 8 + c];
    legacyCol8(s, o);
    for (int r = 0; r < 8; r++) block[r * 8 + c] = (int16_t)o[r];
  }
}

void dovo_vc1_legacy_add8x8(int16_t *block, uint8_t *dst, ptrdiff_t stride) {
  legacyRowsScalar(block);
  for (int c = 0; c < 8; c++) {
    V s[8], o[8];
    for (int r = 0; r < 8; r++) s[r] = block[r * 8 + c];
    legacyCol8(s, o);
    for (int r = 0; r < 8; r++) dst[r * stride + c] = clampByte(VADD(dst[r * stride + c], o[r]));
  }
}

static void elevenBitRows(int16_t *block, void (*row)(const V *, V *)) {
  for (int r = 0; r < 8; r++) {
    V s[8], o[8];
    for (int k = 0; k < 8; k++) s[k] = block[r * 8 + k];
    row(s, o);
    for (int k = 0; k < 8; k++) block[r * 8 + k] = (int16_t)o[k];
  }
}

void dovo_wmv_idct8x8(int16_t *block) {
  elevenBitRows(block, wmvRow);
  for (int c = 0; c < 8; c++) {
    V s[8], o[8];
    for (int r = 0; r < 8; r++) s[r] = block[r * 8 + c];
    wmvCol(s, o);
    for (int r = 0; r < 8; r++) block[r * 8 + c] = clampShort(o[r]);
  }
}

void dovo_x8_idct_add(int16_t *block, uint8_t *dst, ptrdiff_t stride) {
  elevenBitRows(block, x8Row);
  for (int c = 0; c < 8; c++) {
    V s[8], o[8];
    for (int r = 0; r < 8; r++) s[r] = block[r * 8 + c];
    x8Col(s, o);
    for (int r = 0; r < 8; r++) dst[r * stride + c] = clampByte(dst[r * stride + c] + (int16_t)o[r]);
  }
}

void dovo_m4v_idct(int16_t *block) {
  int32_t out[64];
  separable(block, 8, 8, mpegRow, mpegCol, out);
  for (int i = 0; i < 64; i++) block[i] = (int16_t)(out[i] < -256 ? -256 : (out[i] > 255 ? 255 : out[i]));
}

void dovo_mpeg2_idct(int16_t *block, int rows, int dcOnly, uint8_t *dst, ptrdiff_t stride, int add) {
  int32_t out[64];
  if (dcOnly) {
    int32_t value = ((int32_t)block[0] + 4) >> 3;
    block[0] = 0;
    value = value < -256 ? -256 : (value > 255 ? 255 : value);
    for (int i = 0; i < 64; i++) out[i] = value;
  } else {
    int16_t in[64];
    for (int i = 0; i < 64; i++) { in[i] = (rows >> (i >> 3)) & 1 ? block[i] : 0; block[i] = 0; }
    separable(in, 8, 8, mpegRow, mpegCol, out);
    if (rows == 1) {
      // The reference's shortcut: (r0 + 32) >> 6 of the first row's results.
      int32_t tmp[8];
      V s[8], d[8];
      for (int k = 0; k < 8; k++) s[k] = in[k];
      mpegRow(s, d);
      for (int k = 0; k < 8; k++) tmp[k] = VSHR(VADD(d[k], 32), 6);
      for (int i = 0; i < 64; i++) out[i] = tmp[i & 7];
    }
    for (int i = 0; i < 64; i++) out[i] = out[i] < -256 ? -256 : (out[i] > 255 ? 255 : out[i]);
  }
  for (int y = 0; y < 8; y++)
    for (int x = 0; x < 8; x++) {
      int32_t v = out[y * 8 + x] + (add ? dst[y * stride + x] : 0);
      dst[y * stride + x] = clampByte(v);
    }
}

#endif
