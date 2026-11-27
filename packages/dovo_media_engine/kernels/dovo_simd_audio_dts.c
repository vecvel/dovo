// OWNER: NAT-SIMD
//
// The DTS core integer synthesis (DtsCoreDecoder.swift: DtsDct, DtsSynthesis): the half-length
// inverse DCT (input folding sums, the 8 x 8 / 8 x 7 Q23 DCTs, the modulation butterflies) and
// the windowed overlap-add of the 32- or 64-band filter bank. NEON does the 64-bit
// multiply-accumulates: the DCT rows as two-lane widening products, the filter bank four outputs
// at a time (the ring of history is contiguous over each band-sized segment, so every tap is one
// vector load, reversed where the window reads the segment backwards). Integer sums do not depend
// on their order, so the results equal the Swift reference exactly.

#include "dovo_simd_audio.h"

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#define CLIP23_LO (-8388608)
#define CLIP23_HI 8388607

static inline int32_t wadd(int32_t a, int32_t b) { return (int32_t)((uint32_t)a + (uint32_t)b); }
static inline int32_t wsub(int32_t a, int32_t b) { return (int32_t)((uint32_t)a - (uint32_t)b); }
static inline int64_t norm(int64_t v, int bits) { return bits > 0 ? (v + ((int64_t)1 << (bits - 1))) >> bits : v; }
static inline int32_t clip23_64(int64_t v) { return (int32_t)(v < CLIP23_LO ? CLIP23_LO : (v > CLIP23_HI ? CLIP23_HI : v)); }
static inline int32_t clip23(int32_t v) { return v < CLIP23_LO ? CLIP23_LO : (v > CLIP23_HI ? CLIP23_HI : v); }
static inline int32_t mul23(int32_t a, int32_t b) { return (int32_t)norm((int64_t)a * (int64_t)b, 23); }

static void sum_a(const int32_t *x, int32_t *y, int n) {
  for (int i = 0; i < n; i++) y[i] = wadd(x[2 * i], x[2 * i + 1]);
}
static void sum_b(const int32_t *x, int32_t *y, int n) {
  y[0] = x[0];
  for (int i = 1; i < n; i++) y[i] = wadd(x[2 * i], x[2 * i - 1]);
}
static void sum_c(const int32_t *x, int32_t *y, int n) {
  for (int i = 0; i < n; i++) y[i] = x[2 * i];
}
static void sum_d(const int32_t *x, int32_t *y, int n) {
  y[0] = x[1];
  for (int i = 1; i < n; i++) y[i] = wadd(x[2 * i - 1], x[2 * i + 1]);
}

static void clip_all(int32_t *x, int n) {
#if defined(__aarch64__)
  const int32x4_t lo = vdupq_n_s32(CLIP23_LO), hi = vdupq_n_s32(CLIP23_HI);
  for (int i = 0; i < n; i += 4) vst1q_s32(x + i, vminq_s32(vmaxq_s32(vld1q_s32(x + i), lo), hi));
#else
  for (int i = 0; i < n; i++) x[i] = clip23(x[i]);
#endif
}

/// y[i] = norm(sum over j of m[i * 8 + j] * x[j], 23), eight outputs.
static void dct_a(const int32_t *m, const int32_t *x, int32_t *y) {
#if defined(__aarch64__)
  const int32x4_t x0 = vld1q_s32(x), x1 = vld1q_s32(x + 4);
  for (int i = 0; i < 8; i++) {
    const int32x4_t m0 = vld1q_s32(m + i * 8), m1 = vld1q_s32(m + i * 8 + 4);
    int64x2_t acc = vmull_s32(vget_low_s32(m0), vget_low_s32(x0));
    acc = vmlal_high_s32(acc, m0, x0);
    acc = vmlal_s32(acc, vget_low_s32(m1), vget_low_s32(x1));
    acc = vmlal_high_s32(acc, m1, x1);
    y[i] = (int32_t)norm(vaddvq_s64(acc), 23);
  }
#else
  for (int i = 0; i < 8; i++) {
    int64_t r = 0;
    for (int j = 0; j < 8; j++) r += (int64_t)m[i * 8 + j] * x[j];
    y[i] = (int32_t)norm(r, 23);
  }
#endif
}

/// y[i] = norm((x[0] << 23) + sum over j < 7 of m[i * 7 + j] * x[1 + j], 23), eight outputs.
static void dct_b(const int32_t *m, const int32_t *x, int32_t *y) {
#if defined(__aarch64__)
  const int32x4_t x0 = vld1q_s32(x + 1), x1 = vld1q_s32(x + 4);
  const int64_t base = (int64_t)x[0] * ((int64_t)1 << 23);
  for (int i = 0; i < 8; i++) {
    // Taps 0-3 against x[1 ... 4], taps 3-6 against x[4 ... 7] with tap 3 zeroed (counted once).
    const int32x4_t m0 = vld1q_s32(m + i * 7), m1 = vsetq_lane_s32(0, vld1q_s32(m + i * 7 + 3), 0);
    int64x2_t acc = vmull_s32(vget_low_s32(m0), vget_low_s32(x0));
    acc = vmlal_high_s32(acc, m0, x0);
    acc = vmlal_s32(acc, vget_low_s32(m1), vget_low_s32(x1));
    acc = vmlal_high_s32(acc, m1, x1);
    y[i] = (int32_t)norm(base + vaddvq_s64(acc), 23);
  }
#else
  for (int i = 0; i < 8; i++) {
    int64_t r = (int64_t)x[0] * ((int64_t)1 << 23);
    for (int j = 0; j < 7; j++) r += (int64_t)m[i * 7 + j] * x[1 + j];
    y[i] = (int32_t)norm(r, 23);
  }
#endif
}

/// Sum / difference butterfly with one modulation constant per output (2n constants).
static void modulate(const int32_t *x, int32_t *y, const int32_t *table, int n) {
#if defined(__aarch64__)
  for (int i = 0; i < n; i += 4) {
    const int32x4_t s = vaddq_s32(vld1q_s32(x + i), vld1q_s32(x + n + i));
    const int32x4_t t = vld1q_s32(table + i);
    const int64x2_t lo = vrshrq_n_s64(vmull_s32(vget_low_s32(t), vget_low_s32(s)), 23);
    const int64x2_t hi = vrshrq_n_s64(vmull_high_s32(t, s), 23);
    vst1q_s32(y + i, vcombine_s32(vmovn_s64(lo), vmovn_s64(hi)));
  }
  // y[n + i] = table[n + i] * (x[n - 1 - i] - x[2n - 1 - i]).
  for (int i = 0; i < n; i += 4) {
    int32x4_t a = vld1q_s32(x + n - 4 - i), b = vld1q_s32(x + 2 * n - 4 - i);
    int32x4_t d = vsubq_s32(a, b);
    d = vrev64q_s32(d);
    d = vextq_s32(d, d, 2);
    const int32x4_t t = vld1q_s32(table + n + i);
    const int64x2_t lo = vrshrq_n_s64(vmull_s32(vget_low_s32(t), vget_low_s32(d)), 23);
    const int64x2_t hi = vrshrq_n_s64(vmull_high_s32(t, d), 23);
    vst1q_s32(y + n + i, vcombine_s32(vmovn_s64(lo), vmovn_s64(hi)));
  }
#else
  for (int i = 0; i < n; i++) y[i] = mul23(table[i], wadd(x[i], x[n + i]));
  int k = n - 1;
  for (int i = n; i < 2 * n; i++) {
    y[i] = mul23(table[i], wsub(x[k], x[n + k]));
    k -= 1;
  }
#endif
}

/// The second-half scaling butterfly (n constants over 2n values; x is scaled in place).
static void scale_and_fold(int32_t *x, int32_t *y, const int32_t *table, int n) {
  for (int i = 0; i < n; i++) x[n + i] = mul23(table[i], x[n + i]);
  for (int i = 0; i < n; i++) y[i] = wadd(x[i], x[n + i]);
  int k = n - 1;
  for (int i = n; i < 2 * n; i++) {
    y[i] = wsub(x[k], x[n + k]);
    k -= 1;
  }
}

static int prepare(const int32_t *input, int32_t *a, int n) {
  int64_t magnitude = 0;
  for (int i = 0; i < n; i++) magnitude += input[i] < 0 ? -(int64_t)input[i] : (int64_t)input[i];
  const int shift = magnitude > 0x400000 ? 2 : 0;
  const int32_t round = shift > 0 ? 1 << (shift - 1) : 0;
  for (int i = 0; i < n; i++) a[i] = wadd(input[i], round) >> shift;
  return shift;
}

static void finish(int32_t *b, int32_t *out, int n, int shift) {
  for (int i = 0; i < n; i++) b[i] = clip23_64((int64_t)b[i] * ((int64_t)1 << shift));
  int k = n - 1;
  for (int i = 0; i < n / 2; i++) {
    out[i] = clip23(wsub(b[i], b[k]));
    out[n / 2 + i] = clip23(wadd(b[i], b[k]));
    k -= 1;
  }
}

static void half32(const int32_t *input, int32_t *out, const DovoDtsTables *t) {
  int32_t a[32], b[32];
  const int shift = prepare(input, a, 32);
  sum_a(a, b, 16); sum_b(a, b + 16, 16); clip_all(b, 32);
  sum_a(b, a, 8); sum_b(b, a + 8, 8); sum_c(b + 16, a + 16, 8); sum_d(b + 16, a + 24, 8); clip_all(a, 32);
  dct_a(t->dctA, a, b); dct_b(t->dctB, a + 8, b + 8); dct_b(t->dctB, a + 16, b + 16); dct_b(t->dctB, a + 24, b + 24);
  clip_all(b, 32);
  modulate(b, a, t->mod32a, 8); scale_and_fold(b + 16, a + 16, t->mod32b, 8); clip_all(a, 32);
  modulate(a, b, t->mod32c, 16);
  finish(b, out, 32, shift);
}

static void half64(const int32_t *input, int32_t *out, const DovoDtsTables *t) {
  int32_t a[64], b[64];
  const int shift = prepare(input, a, 64);
  sum_a(a, b, 32); sum_b(a, b + 32, 32); clip_all(b, 64);
  sum_a(b, a, 16); sum_b(b, a + 16, 16); sum_c(b + 32, a + 32, 16); sum_d(b + 32, a + 48, 16); clip_all(a, 64);
  sum_a(a, b, 8); sum_b(a, b + 8, 8); sum_c(a + 16, b + 16, 8); sum_d(a + 16, b + 24, 8);
  sum_c(a + 32, b + 32, 8); sum_d(a + 32, b + 40, 8); sum_c(a + 48, b + 48, 8); sum_d(a + 48, b + 56, 8);
  clip_all(b, 64);
  dct_a(t->dctA, b, a);
  for (int k = 1; k < 8; k++) dct_b(t->dctB, b + 8 * k, a + 8 * k);
  clip_all(a, 64);
  modulate(a, b, t->mod32a, 8);
  for (int k = 1; k < 4; k++) scale_and_fold(a + 16 * k, b + 16 * k, t->mod32b, 8);
  clip_all(b, 64);
  modulate(b, a, t->mod64a, 16); scale_and_fold(b + 32, a + 32, t->mod64b, 16); clip_all(a, 64);
  modulate(a, b, t->mod64c, 32);
  finish(b, out, 64, shift);
}

void dovo_dts_half_dct(int bands, const int32_t *input, int32_t *out, const DovoDtsTables *tables) {
  if (bands == 32) {
    half32(input, out, tables);
  } else {
    half64(input, out, tables);
  }
}

#if defined(__aarch64__)
static inline int32x4_t reverse4(int32x4_t v) {
  v = vrev64q_s32(v);
  return vextq_s32(v, v, 2);
}

static inline int32x4_t clip23x2(int64x2_t lo, int64x2_t hi) {
  // Saturating to 32 bits first keeps the 23-bit clip exact for any 64-bit value.
  const int32x4_t v = vcombine_s32(vqmovn_s64(lo), vqmovn_s64(hi));
  return vminq_s32(vmaxq_s32(v, vdupq_n_s32(CLIP23_LO)), vdupq_n_s32(CLIP23_HI));
}

// Four outputs i0 ... i0 + 3 of the overlap-add, with the normalisation shift as a constant.
#define DOVO_DTS_QMF(SHIFT)                                                                              \
  for (int i0 = 0; i0 < half; i0 += 4) {                                                                \
    const int32x4_t oa = vld1q_s32(overlap + i0), ob = vld1q_s32(overlap + half + i0);                  \
    int64x2_t a0 = vshll_n_s32(vget_low_s32(oa), SHIFT), a1 = vshll_high_n_s32(oa, SHIFT);              \
    int64x2_t b0 = vshll_n_s32(vget_low_s32(ob), SHIFT), b1 = vshll_high_n_s32(ob, SHIFT);              \
    int64x2_t c0 = vdupq_n_s64(0), c1 = c0, d0 = c0, d1 = c0;                                           \
    for (int j = 0; j < ring; j += 2 * n) {                                                             \
      const int32_t *seg = history + ((offset + j) & (ring - 1));                                       \
      const int32_t *w = window + j + i0;                                                               \
      int32x4_t wv = vld1q_s32(w), sv = vld1q_s32(seg + i0);                                            \
      a0 = vmlal_s32(a0, vget_low_s32(wv), vget_low_s32(sv));                                           \
      a1 = vmlal_high_s32(a1, wv, sv);                                                                  \
      wv = vld1q_s32(w + half);                                                                         \
      sv = reverse4(vld1q_s32(seg + half - 4 - i0));                                                    \
      b0 = vmlal_s32(b0, vget_low_s32(wv), vget_low_s32(sv));                                           \
      b1 = vmlal_high_s32(b1, wv, sv);                                                                  \
      wv = vld1q_s32(w + n);                                                                            \
      sv = vld1q_s32(seg + half + i0);                                                                  \
      c0 = vmlal_s32(c0, vget_low_s32(wv), vget_low_s32(sv));                                           \
      c1 = vmlal_high_s32(c1, wv, sv);                                                                  \
      wv = vld1q_s32(w + n + half);                                                                     \
      sv = reverse4(vld1q_s32(seg + n - 4 - i0));                                                       \
      d0 = vmlal_s32(d0, vget_low_s32(wv), vget_low_s32(sv));                                           \
      d1 = vmlal_high_s32(d1, wv, sv);                                                                  \
    }                                                                                                   \
    vst1q_s32(out + i0, clip23x2(vrshrq_n_s64(a0, SHIFT), vrshrq_n_s64(a1, SHIFT)));                    \
    vst1q_s32(out + half + i0, clip23x2(vrshrq_n_s64(b0, SHIFT), vrshrq_n_s64(b1, SHIFT)));             \
    vst1q_s32(overlap + i0,                                                                             \
              vcombine_s32(vmovn_s64(vrshrq_n_s64(c0, SHIFT)), vmovn_s64(vrshrq_n_s64(c1, SHIFT))));    \
    vst1q_s32(overlap + half + i0,                                                                      \
              vcombine_s32(vmovn_s64(vrshrq_n_s64(d0, SHIFT)), vmovn_s64(vrshrq_n_s64(d1, SHIFT))));    \
  }
#endif

void dovo_dts_synthesis(int bands, const int32_t *input, int32_t *history, int offset, int32_t *overlap,
                        const int32_t *window, int32_t *out, const DovoDtsTables *tables) {
  const int n = bands, ring = n * 16, half = n / 2;
  dovo_dts_half_dct(n, input, history + offset, tables);
#if defined(__aarch64__)
  if (n == 32) {
    DOVO_DTS_QMF(21)
  } else {
    DOVO_DTS_QMF(20)
  }
#else
  const int shift = n == 32 ? 21 : 20;
  const int32_t *buffer = history + offset;
  for (int i = 0; i < half; i++) {
    int64_t a = (int64_t)overlap[i] * ((int64_t)1 << shift), b = (int64_t)overlap[i + half] * ((int64_t)1 << shift);
    int64_t c = 0, d = 0;
    for (int j = 0; j < ring; j += 2 * n) {
      const int base = j < ring - offset ? 0 : -ring;
      a += (int64_t)window[i + j] * buffer[i + j + base];
      b += (int64_t)window[i + j + half] * buffer[half - 1 - i + j + base];
      c += (int64_t)window[i + j + n] * buffer[half + i + j + base];
      d += (int64_t)window[i + j + n + half] * buffer[n - 1 - i + j + base];
    }
    out[i] = clip23_64(norm(a, shift));
    out[i + half] = clip23_64(norm(b, shift));
    overlap[i] = (int32_t)norm(c, shift);
    overlap[i + half] = (int32_t)norm(d, shift);
  }
#endif
}

// MARK: - LFE interpolation

__attribute__((unused)) static inline int32_t clip23w(int64_t v) { return (int32_t)(v < -8388608 ? -8388608 : v > 8388607 ? 8388607 : v); }

void dovo_dts_lfe_interpolate(const int32_t *samples, int history, int decimated, const int32_t *filter, int factor,
                              int32_t *out) {
  const int taps = 512 / factor, half = factor / 2;
  // The coefficients by tap, then phase: lower[k][j] = filter[j taps + k], and the mirrored upper half.
  int32_t lower[256], upper[256];
  for (int j = 0; j < half; j++)
    for (int k = 0; k < taps; k++) {
      lower[k * half + j] = filter[j * taps + k];
      upper[k * half + j] = filter[255 - j * taps - k];
    }
  for (int d = 0; d < decimated; d++) {
    const int32_t *cur = samples + history + d;
    int32_t *o = out + d * factor;
#if defined(__aarch64__)
    const int64x2_t lo = vdupq_n_s64(-8388608), hi = vdupq_n_s64(8388607);
    for (int j = 0; j < half; j += 4) {
      int64x2_t a0 = vdupq_n_s64(0), a1 = a0, c0 = a0, c1 = a0;
      for (int k = 0; k < taps; k++) {
        int32_t x = cur[-k];
        int32x4_t l = vld1q_s32(lower + k * half + j), u = vld1q_s32(upper + k * half + j);
        a0 = vmlal_n_s32(a0, vget_low_s32(l), x);
        a1 = vmlal_n_s32(a1, vget_high_s32(l), x);
        c0 = vmlal_n_s32(c0, vget_low_s32(u), x);
        c1 = vmlal_n_s32(c1, vget_high_s32(u), x);
      }
#define FINISH(v) vmovn_s64(vbslq_s64(vcltq_s64(vrshrq_n_s64(v, 23), lo), lo, \
                                      vbslq_s64(vcgtq_s64(vrshrq_n_s64(v, 23), hi), hi, vrshrq_n_s64(v, 23))))
      vst1q_s32(o + j, vcombine_s32(FINISH(a0), FINISH(a1)));
      vst1q_s32(o + half + j, vcombine_s32(FINISH(c0), FINISH(c1)));
#undef FINISH
    }
#else
    for (int j = 0; j < half; j++) {
      int64_t a = 0, c = 0;
      for (int k = 0; k < taps; k++) {
        a += (int64_t)lower[k * half + j] * cur[-k];
        c += (int64_t)upper[k * half + j] * cur[-k];
      }
      o[j] = clip23w((a + (1 << 22)) >> 23);
      o[half + j] = clip23w((c + (1 << 22)) >> 23);
    }
#endif
  }
}
