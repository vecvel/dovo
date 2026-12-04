// OWNER: NAT-SIMD
//
// VC-1 edge filters and motion compensation, and the MPEG-4 Part 2 half-sample prediction, on
// NEON: overlap smoothing (SMPTE 421M 8.5) four rows or columns per vector, the in-loop deblocking
// filter (8.6) eight lines per vector with the third line of each group of four deciding for the
// group, the bicubic quarter-sample, bilinear half-sample and eighth-sample chroma predictions
// (8.3.6 / 8.3.7) eight samples per vector. Integer results equal the Swift reference's exactly.
// The rounding controls (rnd, rounding) are 0 or 1, as the bitstreams code them.

#include "dovo_simd_vc1.h"

__attribute__((unused)) static inline uint8_t clampByte(int32_t v) { return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v)); }
__attribute__((unused)) static inline int32_t absI(int32_t v) { return v < 0 ? -v : v; }

// MARK: - Scalar forms (the plain C build, and the tails)

static inline void overlapLine(int16_t *qa, int16_t *qb, int16_t *qc, int16_t *qd, int32_t rnd1, int32_t rnd2) {
  int32_t a = *qa, b = *qb, c = *qc, d = *qd;
  int32_t d1 = a - d, d2 = a - d + b - c;
  *qa = (int16_t)((a * 8 - d1 + rnd1) >> 3);
  *qb = (int16_t)((b * 8 - d2 + rnd2) >> 3);
  *qc = (int16_t)((c * 8 + d2 + rnd1) >> 3);
  *qd = (int16_t)((d * 8 + d1 + rnd2) >> 3);
}

__attribute__((unused)) static int filterLineScalar(uint8_t *p, ptrdiff_t s, int32_t pq) {
#define VAL(k) ((int32_t)p[(k) * s])
  int32_t a0 = (2 * (VAL(-2) - VAL(1)) - 5 * (VAL(-1) - VAL(0)) + 4) >> 3;
  int32_t a0Sign = a0 >> 31;
  a0 = (a0 ^ a0Sign) - a0Sign;
  if (!(a0 < pq)) return 0;
  int32_t a1 = absI((2 * (VAL(-4) - VAL(-1)) - 5 * (VAL(-3) - VAL(-2)) + 4) >> 3);
  int32_t a2 = absI((2 * (VAL(0) - VAL(3)) - 5 * (VAL(1) - VAL(2)) + 4) >> 3);
  if (!(a1 < a0 || a2 < a0)) return 0;
  int32_t clip = VAL(-1) - VAL(0);
  int32_t clipSign = clip >> 31;
  clip = ((clip ^ clipSign) - clipSign) >> 1;
  if (clip == 0) return 0;
  int32_t a3 = a1 < a2 ? a1 : a2;
  int32_t d = 5 * (a3 - a0);
  int32_t dSign = d >> 31;
  d = ((d ^ dSign) - dSign) >> 3;
  dSign ^= a0Sign;
  if ((dSign ^ clipSign) == 0) {
    d = d < clip ? d : clip;
    d = (d ^ dSign) - dSign;
    int32_t m = VAL(-1), z = VAL(0);
    p[-s] = clampByte(m - d);
    p[0] = clampByte(z + d);
  }
  return 1;
#undef VAL
}

// Whether the line at p would be filtered (filterLineScalar's decision, nothing written): the
// group's third line decides for all four.
__attribute__((unused)) static int lineEligible(const uint8_t *p, ptrdiff_t s, int32_t pq) {
#define VAL(k) ((int32_t)p[(k) * s])
  int32_t a0 = absI((2 * (VAL(-2) - VAL(1)) - 5 * (VAL(-1) - VAL(0)) + 4) >> 3);
  if (!(a0 < pq)) return 0;
  int32_t a1 = absI((2 * (VAL(-4) - VAL(-1)) - 5 * (VAL(-3) - VAL(-2)) + 4) >> 3);
  int32_t a2 = absI((2 * (VAL(0) - VAL(3)) - 5 * (VAL(1) - VAL(2)) + 4) >> 3);
  if (!(a1 < a0 || a2 < a0)) return 0;
  return VAL(-1) - VAL(0) > 1 || VAL(-1) - VAL(0) < -1;
#undef VAL
}

#if defined(__aarch64__)
#include <arm_neon.h>

// MARK: - Overlap smoothing

static inline void transpose4s32(int32x4_t *a, int32x4_t *b, int32x4_t *c, int32x4_t *d) {
  int32x4_t t0 = vtrn1q_s32(*a, *b), t1 = vtrn2q_s32(*a, *b);
  int32x4_t t2 = vtrn1q_s32(*c, *d), t3 = vtrn2q_s32(*c, *d);
  *a = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2)));
  *b = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3)));
  *c = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t0), vreinterpretq_s64_s32(t2)));
  *d = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(t1), vreinterpretq_s64_s32(t3)));
}

static inline void overlapVectors(int32x4_t *a, int32x4_t *b, int32x4_t *c, int32x4_t *d, int32x4_t r1,
                                  int32x4_t r2) {
  int32x4_t d1 = vsubq_s32(*a, *d), d2 = vsubq_s32(vaddq_s32(d1, *b), *c);
  int32x4_t na = vshrq_n_s32(vaddq_s32(vsubq_s32(vshlq_n_s32(*a, 3), d1), r1), 3);
  int32x4_t nb = vshrq_n_s32(vaddq_s32(vsubq_s32(vshlq_n_s32(*b, 3), d2), r2), 3);
  int32x4_t nc = vshrq_n_s32(vaddq_s32(vaddq_s32(vshlq_n_s32(*c, 3), d2), r1), 3);
  int32x4_t nd = vshrq_n_s32(vaddq_s32(vaddq_s32(vshlq_n_s32(*d, 3), d1), r2), 3);
  *a = na; *b = nb; *c = nc; *d = nd;
}

void dovo_vc1_overlap_v(int16_t *p, ptrdiff_t stride, int rows, int startOdd) {
  int32_t rnd1 = startOdd ? 3 : 4;
  int y = 0;
  for (; y + 4 <= rows; y += 4) {
    int16_t *q = p + y * stride - 2;
    int32x4_t a = vmovl_s16(vld1_s16(q)), b = vmovl_s16(vld1_s16(q + stride));
    int32x4_t c = vmovl_s16(vld1_s16(q + 2 * stride)), d = vmovl_s16(vld1_s16(q + 3 * stride));
    transpose4s32(&a, &b, &c, &d);  // a..d: samples -2...1 of the four rows
    int32_t pattern[4] = {rnd1, 7 - rnd1, rnd1, 7 - rnd1};
    int32x4_t r1 = vld1q_s32(pattern);
    int32x4_t r2 = vsubq_s32(vdupq_n_s32(7), r1);
    overlapVectors(&a, &b, &c, &d, r1, r2);
    transpose4s32(&a, &b, &c, &d);
    vst1_s16(q, vmovn_s32(a));
    vst1_s16(q + stride, vmovn_s32(b));
    vst1_s16(q + 2 * stride, vmovn_s32(c));
    vst1_s16(q + 3 * stride, vmovn_s32(d));
  }
  for (; y < rows; y++) {
    int16_t *q = p + y * stride;
    int32_t r1 = (y & 1) ? 7 - rnd1 : rnd1;
    overlapLine(q - 2, q - 1, q, q + 1, r1, 7 - r1);
  }
}

void dovo_vc1_overlap_h(int16_t *p, ptrdiff_t stride, int columns) {
  static const int32_t pattern[4] = {4, 3, 4, 3};
  int32x4_t r1 = vld1q_s32(pattern), r2 = vsubq_s32(vdupq_n_s32(7), r1);
  int x = 0;
  for (; x + 4 <= columns; x += 4) {
    int16_t *q = p + x;
    int32x4_t a = vmovl_s16(vld1_s16(q - 2 * stride)), b = vmovl_s16(vld1_s16(q - stride));
    int32x4_t c = vmovl_s16(vld1_s16(q)), d = vmovl_s16(vld1_s16(q + stride));
    overlapVectors(&a, &b, &c, &d, r1, r2);
    vst1_s16(q - 2 * stride, vmovn_s32(a));
    vst1_s16(q - stride, vmovn_s32(b));
    vst1_s16(q, vmovn_s32(c));
    vst1_s16(q + stride, vmovn_s32(d));
  }
  for (; x < columns; x++) {
    int16_t *q = p + x;
    int32_t r = (x & 1) ? 3 : 4;
    overlapLine(q - 2 * stride, q - stride, q, q + stride, r, 7 - r);
  }
}

// MARK: - In-loop deblocking

static inline int16x8_t absS16(int16x8_t v) { return vabsq_s16(v); }

// v[k] = sample k - 4 across the edge (k = 0...7) of eight lines; returns the new samples -1 and 0
// in *m1 / *z0 (unchanged where nothing is filtered). Lines 4...7 are a second group.
static inline void deblock8(const int16x8_t *v, int16x8_t pq, int16x8_t *m1, int16x8_t *z0) {
  int16x8_t four = vdupq_n_s16(4);
  // (2 * (x - y) - 5 * (z - w) + 4) >> 3
#define STEP(x, y, z, w) \
  vshrq_n_s16(vaddq_s16(vsubq_s16(vshlq_n_s16(vsubq_s16((x), (y)), 1), vmulq_n_s16(vsubq_s16((z), (w)), 5)), four), 3)
  int16x8_t a0s = STEP(v[2], v[5], v[3], v[4]);
  int16x8_t a0Sign = vshrq_n_s16(a0s, 15);
  int16x8_t a0 = absS16(a0s);
  int16x8_t a1 = absS16(STEP(v[0], v[3], v[1], v[2]));
  int16x8_t a2 = absS16(STEP(v[4], v[7], v[5], v[6]));
#undef STEP
  int16x8_t clipRaw = vsubq_s16(v[3], v[4]);
  int16x8_t clipSign = vshrq_n_s16(clipRaw, 15);
  int16x8_t clip = vshrq_n_s16(absS16(clipRaw), 1);
  uint16x8_t eligible = vcltq_s16(a0, pq);
  eligible = vandq_u16(eligible, vorrq_u16(vcltq_s16(a1, a0), vcltq_s16(a2, a0)));
  eligible = vandq_u16(eligible, vmvnq_u16(vceqzq_s16(clip)));
  int16x8_t a3 = vminq_s16(a1, a2);
  int16x8_t d = vmulq_n_s16(vsubq_s16(a3, a0), 5);
  int16x8_t dSign = vshrq_n_s16(d, 15);
  d = vshrq_n_s16(absS16(d), 3);
  dSign = veorq_s16(dSign, a0Sign);
  uint16x8_t apply = vandq_u16(eligible, vceqq_s16(dSign, clipSign));
  // The third line of each group decides whether its other three are filtered.
  uint16x4_t lo = vget_low_u16(eligible), hi = vget_high_u16(eligible);
  uint16x8_t group = vcombine_u16(vdup_lane_u16(lo, 2), vdup_lane_u16(hi, 2));
  static const uint16_t third[8] = {0, 0, 0xFFFF, 0, 0, 0, 0xFFFF, 0};
  apply = vandq_u16(apply, vorrq_u16(group, vld1q_u16(third)));
  d = vminq_s16(d, clip);
  d = vsubq_s16(veorq_s16(d, dSign), dSign);
  int16x8_t nm = vsubq_s16(v[3], d), nz = vaddq_s16(v[4], d);  // within -255...510: no clamping needed yet
  *m1 = vbslq_s16(apply, nm, v[3]);
  *z0 = vbslq_s16(apply, nz, v[4]);
}

static inline void transpose8x8u8(uint8x8_t *r) {
  uint8x8_t a0 = vtrn1_u8(r[0], r[1]), a1 = vtrn2_u8(r[0], r[1]);
  uint8x8_t a2 = vtrn1_u8(r[2], r[3]), a3 = vtrn2_u8(r[2], r[3]);
  uint8x8_t a4 = vtrn1_u8(r[4], r[5]), a5 = vtrn2_u8(r[4], r[5]);
  uint8x8_t a6 = vtrn1_u8(r[6], r[7]), a7 = vtrn2_u8(r[6], r[7]);
#define U16(x) vreinterpret_u16_u8(x)
  uint16x4_t b0 = vtrn1_u16(U16(a0), U16(a2)), b2 = vtrn2_u16(U16(a0), U16(a2));
  uint16x4_t b1 = vtrn1_u16(U16(a1), U16(a3)), b3 = vtrn2_u16(U16(a1), U16(a3));
  uint16x4_t b4 = vtrn1_u16(U16(a4), U16(a6)), b6 = vtrn2_u16(U16(a4), U16(a6));
  uint16x4_t b5 = vtrn1_u16(U16(a5), U16(a7)), b7 = vtrn2_u16(U16(a5), U16(a7));
#undef U16
#define T1(x, y) vreinterpret_u8_u32(vtrn1_u32(vreinterpret_u32_u16(x), vreinterpret_u32_u16(y)))
#define T2(x, y) vreinterpret_u8_u32(vtrn2_u32(vreinterpret_u32_u16(x), vreinterpret_u32_u16(y)))
  r[0] = T1(b0, b4); r[4] = T2(b0, b4);
  r[1] = T1(b1, b5); r[5] = T2(b1, b5);
  r[2] = T1(b2, b6); r[6] = T2(b2, b6);
  r[3] = T1(b3, b7); r[7] = T2(b3, b7);
#undef T1
#undef T2
}

static inline int16x8_t widen(uint8x8_t v) { return vreinterpretq_s16_u16(vmovl_u8(v)); }

static inline uint8x8_t loadLines(const uint8_t *p, int lines) {
  if (lines == 8) return vld1_u8(p);
  uint32_t word;
  __builtin_memcpy(&word, p, 4);
  return vreinterpret_u8_u32(vdup_n_u32(word));
}

static inline void storeLines(uint8_t *p, uint8x8_t v, int lines) {
  if (lines == 8) {
    vst1_u8(p, v);
  } else {
    uint32_t word = vget_lane_u32(vreinterpret_u32_u8(v), 0);
    __builtin_memcpy(p, &word, 4);
  }
}

void dovo_vc1_loop_filter_edge(uint8_t *p, ptrdiff_t along, ptrdiff_t across, int length, int32_t pq) {
  int16x8_t pqv = vdupq_n_s16((int16_t)(pq < -32768 ? -32768 : (pq > 32767 ? 32767 : pq)));
  for (int done = 0; done < length;) {
    int lines = length - done >= 8 ? 8 : 4;
    uint8_t *q = p + done * along;
    // Most groups are not filtered: their deciding line is checked first, as the scalar filter
    // does, and only runs where both groups filter go through the vector filter.
    int first = lineEligible(q + 2 * along, across, pq);
    int second = lines == 8 && lineEligible(q + 6 * along, across, pq);
    if (!first && !second) { done += lines; continue; }
    if (!(first && second)) {
      uint8_t *line = q + (first ? 0 : 4) * along;
      filterLineScalar(line + 2 * along, across, pq);
      filterLineScalar(line, across, pq);
      filterLineScalar(line + along, across, pq);
      filterLineScalar(line + 3 * along, across, pq);
      done += lines;
      continue;
    }
    int16x8_t v[8], m1, z0;
    if (along == 1) {
      for (int k = 0; k < 8; k++) v[k] = widen(loadLines(q + (k - 4) * across, lines));
      deblock8(v, pqv, &m1, &z0);
      storeLines(q - across, vqmovun_s16(m1), lines);
      storeLines(q, vqmovun_s16(z0), lines);
    } else if (across == 1) {
      uint8x8_t r[8];
      for (int l = 0; l < 8; l++) r[l] = l < lines ? vld1_u8(q + l * along - 4) : vdup_n_u8(0);
      transpose8x8u8(r);
      for (int k = 0; k < 8; k++) v[k] = widen(r[k]);
      deblock8(v, pqv, &m1, &z0);
      uint8x8x2_t pair = {{vqmovun_s16(m1), vqmovun_s16(z0)}};
      vst2_lane_u8(q - 1, pair, 0);
      vst2_lane_u8(q + along - 1, pair, 1);
      vst2_lane_u8(q + 2 * along - 1, pair, 2);
      vst2_lane_u8(q + 3 * along - 1, pair, 3);
      if (lines == 8) {
        vst2_lane_u8(q + 4 * along - 1, pair, 4);
        vst2_lane_u8(q + 5 * along - 1, pair, 5);
        vst2_lane_u8(q + 6 * along - 1, pair, 6);
        vst2_lane_u8(q + 7 * along - 1, pair, 7);
      }
    } else {
      // Any other geometry: the lines one by one.
      for (int g = 0; g < lines; g += 4) {
        uint8_t *line = q + g * along;
        if (filterLineScalar(line + 2 * along, across, pq)) {
          filterLineScalar(line, across, pq);
          filterLineScalar(line + along, across, pq);
          filterLineScalar(line + 3 * along, across, pq);
        }
      }
    }
    done += lines;
  }
}

// MARK: - Motion compensation

static inline uint8x8_t emit(int16x8_t v, const uint8_t *d, int avg) {
  uint8x8_t s = vqmovun_s16(v);
  return avg ? vrhadd_u8(s, vld1_u8(d)) : s;
}

static inline int16x8_t load8(const uint8_t *p) { return widen(vld1_u8(p)); }

// The 4-tap sums of the bicubic filter at modes 1-3 over a, b, c, d (samples -1, 0, 1, 2).
static inline int16x8_t tap16(int m, int16x8_t a, int16x8_t b, int16x8_t c, int16x8_t d) {
  switch (m) {
  case 1: return vsubq_s16(vmlaq_n_s16(vmlaq_n_s16(vmulq_n_s16(a, -4), b, 53), c, 18), vmulq_n_s16(d, 3));
  case 2: return vsubq_s16(vsubq_s16(vmulq_n_s16(vaddq_s16(b, c), 9), a), d);
  default: return vsubq_s16(vmlaq_n_s16(vmlaq_n_s16(vmulq_n_s16(a, -3), b, 18), c, 53), vmulq_n_s16(d, 4));
  }
}

static inline int32x4_t tap32(int m, int16x4_t a, int16x4_t b, int16x4_t c, int16x4_t d) {
  switch (m) {
  case 1: return vmlsl_n_s16(vmlal_n_s16(vmlal_n_s16(vmull_n_s16(a, -4), b, 53), c, 18), d, 3);
  case 2: return vsubq_s32(vsubq_s32(vmull_n_s16(vadd_s16(b, c), 9), vmovl_s16(a)), vmovl_s16(d));
  default: return vmlsl_n_s16(vmlal_n_s16(vmlal_n_s16(vmull_n_s16(a, -3), b, 18), c, 53), d, 4);
  }
}

static const int32_t kShiftValue[4] = {0, 5, 1, 5};

void dovo_vc1_bicubic(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int fx,
                      int fy, int32_t rnd, int avg) {
  int groups = size >> 3;
  if (fx == 0 && fy == 0) {
    for (int j = 0; j < size; j++)
      for (int g = 0; g < groups; g++) {
        uint8_t *d = dst + j * dstStride + g * 8;
        uint8x8_t s = vld1_u8(src + j * srcStride + g * 8);
        vst1_u8(d, avg ? vrhadd_u8(s, vld1_u8(d)) : s);
      }
    return;
  }
  if (fy == 0 || fx == 0) {
    int m = fy == 0 ? fx : fy;
    ptrdiff_t step = fy == 0 ? 1 : srcStride;
    int32_t round = m == 2 ? 8 : 32;
    int16x8_t r = vdupq_n_s16((int16_t)(fy == 0 ? round - rnd : round - (1 - rnd)));
    for (int j = 0; j < size; j++)
      for (int g = 0; g < groups; g++) {
        const uint8_t *p = src + j * srcStride + g * 8;
        int16x8_t v = vaddq_s16(tap16(m, load8(p - step), load8(p), load8(p + step), load8(p + 2 * step)), r);
        v = m == 2 ? vshrq_n_s16(v, 4) : vshrq_n_s16(v, 6);
        uint8_t *d = dst + j * dstStride + g * 8;
        vst1_u8(d, emit(v, d, avg));
      }
    return;
  }
  // Two passes: vertical into 16 bits over columns -1 ... size + 1, then horizontal.
  int32_t shift = (kShiftValue[fx] + kShiftValue[fy]) >> 1;
  int16x8_t r1 = vdupq_n_s16((int16_t)((1 << (shift - 1)) + rnd - 1));
  int16x8_t negShift = vdupq_n_s16((int16_t)-shift);
  int16_t t[16 * 24];
  for (int j = 0; j < size; j++) {
    const uint8_t *s = src + j * srcStride - 1;
    for (int x = 0; x < size + 3; x += 8) {
      int cx = x < size + 3 - 8 ? x : size + 3 - 8;
      const uint8_t *p = s + cx;
      int16x8_t v = vaddq_s16(tap16(fy, load8(p - srcStride), load8(p), load8(p + srcStride), load8(p + 2 * srcStride)), r1);
      vst1q_s16(t + j * 24 + cx, vshlq_s16(v, negShift));
    }
  }
  int32x4_t r2 = vdupq_n_s32(64 - rnd);
  for (int j = 0; j < size; j++)
    for (int g = 0; g < groups; g++) {
      const int16_t *p = t + j * 24 + 1 + g * 8;
      int16x8_t a = vld1q_s16(p - 1), b = vld1q_s16(p), c = vld1q_s16(p + 1), e = vld1q_s16(p + 2);
      int32x4_t lo = vshrq_n_s32(vaddq_s32(tap32(fx, vget_low_s16(a), vget_low_s16(b), vget_low_s16(c), vget_low_s16(e)), r2), 7);
      int32x4_t hi = vshrq_n_s32(vaddq_s32(tap32(fx, vget_high_s16(a), vget_high_s16(b), vget_high_s16(c), vget_high_s16(e)), r2), 7);
      uint8x8_t s8 = vqmovn_u16(vcombine_u16(vqmovun_s32(lo), vqmovun_s32(hi)));
      uint8_t *d = dst + j * dstStride + g * 8;
      vst1_u8(d, avg ? vrhadd_u8(s8, vld1_u8(d)) : s8);
    }
}

void dovo_vc1_halfpel(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int hx,
                      int hy, int32_t rnd, int avg) {
  int groups = size >> 3;
  uint16x8_t r1 = vdupq_n_u16((uint16_t)(1 - rnd)), r2 = vdupq_n_u16((uint16_t)(2 - rnd));
  for (int j = 0; j < size; j++)
    for (int g = 0; g < groups; g++) {
      const uint8_t *p = src + j * srcStride + g * 8;
      uint8x8_t s;
      if (!hx && !hy) {
        s = vld1_u8(p);
      } else if (hx && !hy) {
        s = vmovn_u16(vshrq_n_u16(vaddq_u16(vaddl_u8(vld1_u8(p), vld1_u8(p + 1)), r1), 1));
      } else if (!hx && hy) {
        s = vmovn_u16(vshrq_n_u16(vaddq_u16(vaddl_u8(vld1_u8(p), vld1_u8(p + srcStride)), r1), 1));
      } else {
        uint16x8_t sum = vaddq_u16(vaddl_u8(vld1_u8(p), vld1_u8(p + 1)),
                                   vaddl_u8(vld1_u8(p + srcStride), vld1_u8(p + srcStride + 1)));
        s = vmovn_u16(vshrq_n_u16(vaddq_u16(sum, r2), 2));
      }
      uint8_t *d = dst + j * dstStride + g * 8;
      vst1_u8(d, avg ? vrhadd_u8(s, vld1_u8(d)) : s);
    }
}

// Four samples in the low lanes (the high lanes repeat them).
static inline uint8x8_t load4(const uint8_t *p) {
  uint32_t word;
  __builtin_memcpy(&word, p, 4);
  return vreinterpret_u8_u32(vdup_n_u32(word));
}

void dovo_vc1_chroma(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int w, int h, int x8,
                     int y8, int32_t rnd, int avg) {
  uint8x8_t a = vdup_n_u8((uint8_t)((8 - x8) * (8 - y8))), b = vdup_n_u8((uint8_t)(x8 * (8 - y8)));
  uint8x8_t c = vdup_n_u8((uint8_t)((8 - x8) * y8)), e = vdup_n_u8((uint8_t)(x8 * y8));
  uint16x8_t round = vdupq_n_u16(rnd == 0 ? 32 : 28);
  for (int j = 0; j < h; j++) {
    const uint8_t *p = src + j * srcStride;
    // A 4-wide block reads only its 5 x 2 source samples.
    const uint8x8_t p0 = w == 8 ? vld1_u8(p) : load4(p), p1 = w == 8 ? vld1_u8(p + 1) : load4(p + 1);
    const uint8x8_t q0 = w == 8 ? vld1_u8(p + srcStride) : load4(p + srcStride);
    const uint8x8_t q1 = w == 8 ? vld1_u8(p + srcStride + 1) : load4(p + srcStride + 1);
    uint16x8_t sum = vmlal_u8(vmlal_u8(vmlal_u8(vmull_u8(p0, a), p1, b), q0, c), q1, e);
    uint8x8_t s = vqmovn_u16(vshrq_n_u16(vaddq_u16(sum, round), 6));
    uint8_t *d = dst + j * dstStride;
    if (w == 8) {
      vst1_u8(d, avg ? vrhadd_u8(s, vld1_u8(d)) : s);
    } else {
      if (avg) {
        uint32_t word;
        __builtin_memcpy(&word, d, 4);
        s = vrhadd_u8(s, vreinterpret_u8_u32(vdup_n_u32(word)));
      }
      uint32_t out = vget_lane_u32(vreinterpret_u32_u8(s), 0);
      __builtin_memcpy(d, &out, 4);
    }
  }
}

void dovo_m4v_halfpel(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int dx,
                      int dy, int rounding, int average) {
  uint16x8_t r1 = vdupq_n_u16((uint16_t)(1 - rounding)), r2 = vdupq_n_u16((uint16_t)(2 - rounding));
  for (int g = 0; g < w; g += 8) {
    const uint8_t *s = src + g;
    uint8_t *d = dst + g;
    uint16x8_t above = dx ? vaddl_u8(vld1_u8(s), vld1_u8(s + 1)) : vmovl_u8(vld1_u8(s));
    for (int y = 0; y < h; y++) {
      const uint8_t *row = s + y * srcStride;
      uint8x8_t v;
      if (!dx && !dy) {
        v = vld1_u8(row);
      } else if (dx && !dy) {
        v = vmovn_u16(vshrq_n_u16(vaddq_u16(vaddl_u8(vld1_u8(row), vld1_u8(row + 1)), r1), 1));
      } else if (!dx) {
        uint16x8_t below = vmovl_u8(vld1_u8(row + srcStride));
        v = vmovn_u16(vshrq_n_u16(vaddq_u16(vaddq_u16(above, below), r1), 1));
        above = below;
      } else {
        uint16x8_t below = vaddl_u8(vld1_u8(row + srcStride), vld1_u8(row + srcStride + 1));
        v = vmovn_u16(vshrq_n_u16(vaddq_u16(vaddq_u16(above, below), r2), 2));
        above = below;
      }
      uint8_t *o = d + y * dstStride;
      vst1_u8(o, average ? vrhadd_u8(v, vld1_u8(o)) : v);
    }
  }
}

#else  // Plain C.

void dovo_vc1_overlap_v(int16_t *p, ptrdiff_t stride, int rows, int startOdd) {
  int32_t rnd1 = startOdd ? 3 : 4;
  for (int y = 0; y < rows; y++) {
    int16_t *q = p + y * stride;
    int32_t r1 = (y & 1) ? 7 - rnd1 : rnd1;
    overlapLine(q - 2, q - 1, q, q + 1, r1, 7 - r1);
  }
}

void dovo_vc1_overlap_h(int16_t *p, ptrdiff_t stride, int columns) {
  for (int x = 0; x < columns; x++) {
    int16_t *q = p + x;
    int32_t r = (x & 1) ? 3 : 4;
    overlapLine(q - 2 * stride, q - stride, q, q + stride, r, 7 - r);
  }
}

void dovo_vc1_loop_filter_edge(uint8_t *p, ptrdiff_t along, ptrdiff_t across, int length, int32_t pq) {
  for (int g = 0; g < length; g += 4) {
    uint8_t *line = p + g * along;
    if (filterLineScalar(line + 2 * along, across, pq)) {
      filterLineScalar(line, across, pq);
      filterLineScalar(line + along, across, pq);
      filterLineScalar(line + 3 * along, across, pq);
    }
  }
}

static int32_t tapScalar(int m, int32_t a, int32_t b, int32_t c, int32_t d) {
  switch (m) {
  case 1: return -4 * a + 53 * b + 18 * c - 3 * d;
  case 2: return 9 * (b + c) - a - d;
  default: return -3 * a + 18 * b + 53 * c - 4 * d;
  }
}

static inline void emitScalar(uint8_t *d, int32_t v, int avg) {
  int32_t s = clampByte(v);
  *d = (uint8_t)(avg ? (s + *d + 1) >> 1 : s);
}

static const int32_t kShiftValue[4] = {0, 5, 1, 5};

void dovo_vc1_bicubic(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int fx,
                      int fy, int32_t rnd, int avg) {
  if (fx == 0 && fy == 0) {
    for (int j = 0; j < size; j++)
      for (int x = 0; x < size; x++) emitScalar(dst + j * dstStride + x, src[j * srcStride + x], avg);
    return;
  }
  if (fy == 0 || fx == 0) {
    int m = fy == 0 ? fx : fy;
    ptrdiff_t step = fy == 0 ? 1 : srcStride;
    int32_t round = m == 2 ? 8 : 32, shift = m == 2 ? 4 : 6;
    int32_t r = fy == 0 ? round - rnd : round - (1 - rnd);
    for (int j = 0; j < size; j++)
      for (int x = 0; x < size; x++) {
        const uint8_t *p = src + j * srcStride + x;
        emitScalar(dst + j * dstStride + x, (tapScalar(m, p[-step], p[0], p[step], p[2 * step]) + r) >> shift, avg);
      }
    return;
  }
  int32_t shift = (kShiftValue[fx] + kShiftValue[fy]) >> 1;
  int32_t r1 = (1 << (shift - 1)) + rnd - 1, r2 = 64 - rnd;
  int16_t t[16 * 24];
  for (int j = 0; j < size; j++)
    for (int x = 0; x < size + 3; x++) {
      const uint8_t *p = src + j * srcStride - 1 + x;
      t[j * 24 + x] = (int16_t)((tapScalar(fy, p[-srcStride], p[0], p[srcStride], p[2 * srcStride]) + r1) >> shift);
    }
  for (int j = 0; j < size; j++)
    for (int x = 0; x < size; x++) {
      const int16_t *p = t + j * 24 + 1 + x;
      emitScalar(dst + j * dstStride + x, (tapScalar(fx, p[-1], p[0], p[1], p[2]) + r2) >> 7, avg);
    }
}

void dovo_vc1_halfpel(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int size, int hx,
                      int hy, int32_t rnd, int avg) {
  for (int j = 0; j < size; j++)
    for (int x = 0; x < size; x++) {
      const uint8_t *p = src + j * srcStride + x;
      int32_t v;
      if (!hx && !hy) v = p[0];
      else if (hx && !hy) v = (p[0] + p[1] + (1 - rnd)) >> 1;
      else if (!hx) v = (p[0] + p[srcStride] + (1 - rnd)) >> 1;
      else v = (p[0] + p[1] + p[srcStride] + p[srcStride + 1] + (2 - rnd)) >> 2;
      emitScalar(dst + j * dstStride + x, v, avg);
    }
}

void dovo_vc1_chroma(uint8_t *dst, ptrdiff_t dstStride, const uint8_t *src, ptrdiff_t srcStride, int w, int h, int x8,
                     int y8, int32_t rnd, int avg) {
  int32_t a = (8 - x8) * (8 - y8), b = x8 * (8 - y8), c = (8 - x8) * y8, d = x8 * y8;
  int32_t round = rnd == 0 ? 32 : 28;
  for (int j = 0; j < h; j++)
    for (int x = 0; x < w; x++) {
      const uint8_t *p = src + j * srcStride + x;
      int32_t v = (a * p[0] + b * p[1] + c * p[srcStride] + d * p[srcStride + 1] + round) >> 6;
      emitScalar(dst + j * dstStride + x, v, avg);
    }
}

void dovo_m4v_halfpel(const uint8_t *src, ptrdiff_t srcStride, uint8_t *dst, ptrdiff_t dstStride, int w, int h, int dx,
                      int dy, int rounding, int average) {
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      const uint8_t *p = src + y * srcStride + x;
      int32_t v;
      if (!dx && !dy) v = p[0];
      else if (dx && !dy) v = (p[0] + p[1] + 1 - rounding) >> 1;
      else if (!dx) v = (p[0] + p[srcStride] + 1 - rounding) >> 1;
      else v = (p[0] + p[1] + p[srcStride] + p[srcStride + 1] + 2 - rounding) >> 2;
      uint8_t *o = dst + y * dstStride + x;
      *o = (uint8_t)(average ? (*o + v + 1) >> 1 : v);
    }
}

#endif
