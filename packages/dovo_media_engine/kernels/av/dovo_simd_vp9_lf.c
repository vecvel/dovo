// OWNER: NAT-SIMD
//
// The VP9 loop filter's sample filtering (VP9 bitstream specification, 8.8.5) on the four
// positions of one edge run. Samples go to four 16-bit lanes (any bit depth up to 12 fits:
// the widest sum, sixteen samples of the 16-wide filter, stays below 65536 in unsigned lanes).
// Vertical edges load each position's row and transpose it into lanes; horizontal edges load
// a row of four samples per tap. Only the samples the chosen filters may change are written.

#include "dovo_simd_vp9.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

typedef int16x4_t L;
typedef uint16x4_t M;

static inline L absd(L a, L b) { return vabd_s16(a, b); }

// Lanes where |a - b| > limit.
static inline M over(L a, L b, L limit) { return vcgt_s16(absd(a, b), limit); }

static inline L clampL(L v, L lo, L hi) { return vmin_s16(vmax_s16(v, lo), hi); }

// The 8- or 16-wide smoothing (8.8.5.3) of the n taps on each side into o, on the lanes of use.
static inline void wide(const L *s, L *o, int n, int log2, M use) {
  // Running sum over the window: t(i) = s[i] + sum over j of s[clamp(i + j, -(n + 1), n)].
  uint16x4_t t = vreinterpret_u16_s16(s[-n]);
  for (int j = -n; j <= n; j++) {
    int p = -n + j;
    p = p < -(n + 1) ? -(n + 1) : (p > n ? n : p);
    t = vadd_u16(t, vreinterpret_u16_s16(s[p]));
  }
  for (int i = -n; i < n; i++) {
    const uint16x4_t r = log2 == 3 ? vrshr_n_u16(t, 3) : vrshr_n_u16(t, 4);
    o[i] = vbsl_s16(use, vreinterpret_s16_u16(r), o[i]);
    if (i + 1 < n) {
      // Slide: drop s[i] and the window's first sample, add s[i + 1] and the new last one.
      int first = i - n, last = i + 1 + n;
      first = first < -(n + 1) ? -(n + 1) : first;
      last = last > n ? n : last;
      t = vsub_u16(t, vreinterpret_u16_s16(s[i]));
      t = vsub_u16(t, vreinterpret_u16_s16(s[first]));
      t = vadd_u16(t, vreinterpret_u16_s16(s[i + 1]));
      t = vadd_u16(t, vreinterpret_u16_s16(s[last]));
    }
  }
}

// Filters the lanes s[-reach ..< reach] into o; returns 0 when no lane is filtered.
static inline int filterLanes(const L *s, L *o, int size, int limit, int blimit, int thresh, int bitDepth) {
  const int reach = size == 2 ? 8 : 4;
  const int shiftBd = bitDepth - 8;
  const L p0 = s[-1], p1 = s[-2], p2 = s[-3], p3 = s[-4];
  const L q0 = s[0], q1 = s[1], q2 = s[2], q3 = s[3];
  const L threshBd = vdup_n_s16((int16_t)(thresh << shiftBd));
  const L limitBd = vdup_n_s16((int16_t)(limit << shiftBd));
  const L blimitBd = vdup_n_s16((int16_t)(blimit << shiftBd));
  const M hev = vorr_u16(over(p1, p0, threshBd), over(q1, q0, threshBd));
  M exceed = over(p3, p2, limitBd);
  exceed = vorr_u16(exceed, over(p2, p1, limitBd));
  exceed = vorr_u16(exceed, over(p1, p0, limitBd));
  exceed = vorr_u16(exceed, over(q1, q0, limitBd));
  exceed = vorr_u16(exceed, over(q2, q1, limitBd));
  exceed = vorr_u16(exceed, over(q3, q2, limitBd));
  const L edgeSum = vadd_s16(vshl_n_s16(absd(p0, q0), 1), vshr_n_s16(absd(p1, q1), 1));
  exceed = vorr_u16(exceed, vcgt_s16(edgeSum, blimitBd));
  const M filterMask = vmvn_u16(exceed);
  if (vget_lane_u64(vreinterpret_u64_u16(filterMask), 0) == 0) return 0;
  const L one = vdup_n_s16((int16_t)(1 << shiftBd));
  M flat = vdup_n_u16(0);
  if (size >= 1) {
    M m = over(p1, p0, one);
    m = vorr_u16(m, over(q1, q0, one));
    m = vorr_u16(m, over(p2, p0, one));
    m = vorr_u16(m, over(q2, q0, one));
    m = vorr_u16(m, over(p3, p0, one));
    m = vorr_u16(m, over(q3, q0, one));
    flat = vmvn_u16(m);
  }
  M flat2 = vdup_n_u16(0);
  if (size == 2) {
    M m = over(s[-5], p0, one);
    m = vorr_u16(m, over(s[4], q0, one));
    m = vorr_u16(m, over(s[-6], p0, one));
    m = vorr_u16(m, over(s[5], q0, one));
    m = vorr_u16(m, over(s[-7], p0, one));
    m = vorr_u16(m, over(s[6], q0, one));
    m = vorr_u16(m, over(s[-8], p0, one));
    m = vorr_u16(m, over(s[7], q0, one));
    flat2 = vmvn_u16(m);
  }
  const M useNarrow = size == 0 ? filterMask : vbic_u16(filterMask, flat);
  const M use8 = size == 1 ? vand_u16(filterMask, flat) : vbic_u16(vand_u16(filterMask, flat), flat2);
  const M use16 = vand_u16(vand_u16(filterMask, flat), flat2);

  for (int k = -reach; k < reach; k++) o[k] = s[k];
  if (vget_lane_u64(vreinterpret_u64_u16(useNarrow), 0) != 0) {
    const L lo = vdup_n_s16((int16_t)-(1 << (bitDepth - 1))), hi = vdup_n_s16((int16_t)((1 << (bitDepth - 1)) - 1));
    const L off = vdup_n_s16((int16_t)(0x80 << shiftBd));
    const L ps1 = vsub_s16(p1, off), ps0 = vsub_s16(p0, off), qs0 = vsub_s16(q0, off), qs1 = vsub_s16(q1, off);
    L filter = vand_s16(clampL(vsub_s16(ps1, qs1), lo, hi), vreinterpret_s16_u16(hev));
    filter = clampL(vmla_n_s16(filter, vsub_s16(qs0, ps0), 3), lo, hi);
    const L f1 = vshr_n_s16(clampL(vadd_s16(filter, vdup_n_s16(4)), lo, hi), 3);
    const L f2 = vshr_n_s16(clampL(vadd_s16(filter, vdup_n_s16(3)), lo, hi), 3);
    o[0] = vbsl_s16(useNarrow, vadd_s16(clampL(vsub_s16(qs0, f1), lo, hi), off), o[0]);
    o[-1] = vbsl_s16(useNarrow, vadd_s16(clampL(vadd_s16(ps0, f2), lo, hi), off), o[-1]);
    const L outer = vrshr_n_s16(f1, 1);
    const M notHev = vbic_u16(useNarrow, hev);
    o[1] = vbsl_s16(notHev, vadd_s16(clampL(vsub_s16(qs1, outer), lo, hi), off), o[1]);
    o[-2] = vbsl_s16(notHev, vadd_s16(clampL(vadd_s16(ps1, outer), lo, hi), off), o[-2]);
  }
  if (size >= 1 && vget_lane_u64(vreinterpret_u64_u16(use8), 0) != 0) wide(s, o, 3, 3, use8);
  if (size == 2 && vget_lane_u64(vreinterpret_u64_u16(use16), 0) != 0) wide(s, o, 7, 4, use16);
  return 1;
}

// Transposes four rows of four 16-bit lanes in place (a[r] lane c <-> a[c] lane r).
static inline void transpose4(L *a) {
  const int16x4x2_t t01 = vtrn_s16(a[0], a[1]), t23 = vtrn_s16(a[2], a[3]);
  const int32x2x2_t u0 = vtrn_s32(vreinterpret_s32_s16(t01.val[0]), vreinterpret_s32_s16(t23.val[0]));
  const int32x2x2_t u1 = vtrn_s32(vreinterpret_s32_s16(t01.val[1]), vreinterpret_s32_s16(t23.val[1]));
  a[0] = vreinterpret_s16_s32(u0.val[0]);
  a[1] = vreinterpret_s16_s32(u1.val[0]);
  a[2] = vreinterpret_s16_s32(u0.val[1]);
  a[3] = vreinterpret_s16_s32(u1.val[1]);
}

static inline int spanOf(int size) { return size == 2 ? 7 : (size == 1 ? 3 : 2); }

void dovo_vp9_lf_edge_u8(uint8_t *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit,
                         int thresh) {
  const int reach = size == 2 ? 8 : 4, span = spanOf(size);
  L sb[16], ob[16];
  L *s = sb + 8, *o = ob + 8;
  if (across == 1) {
    // Vertical edge: position r's samples are row r, reach before q0 to reach after.
    int16x8_t rows[2][4];
    for (int r = 0; r < 4; r++) {
      const uint8_t *p = q0 + r * along - reach;
      if (reach == 8) {
        const uint8x16_t b = vld1q_u8(p);
        rows[0][r] = vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(b)));
        rows[1][r] = vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(b)));
      } else {
        rows[0][r] = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(p)));
      }
    }
    // Taps in groups of four: group gi is half gi / 2 of each row, low or high four lanes.
    for (int gi = 0; gi < reach / 2; gi++) {
      L a[4];
      for (int r = 0; r < 4; r++) a[r] = (gi & 1) ? vget_high_s16(rows[gi >> 1][r]) : vget_low_s16(rows[gi >> 1][r]);
      transpose4(a);
      for (int c = 0; c < 4; c++) s[-reach + gi * 4 + c] = a[c];
    }
    if (!filterLanes(s, o, size, limit, blimit, thresh, 8)) return;
    // Back to rows: transpose each group of four taps and write samples -span ..< span.
    uint8_t out[4][16];
    for (int g = -reach; g < reach; g += 4) {
      L a[4] = {o[g], o[g + 1], o[g + 2], o[g + 3]};
      transpose4(a);
      for (int r = 0; r < 4; r++) {
        const uint8x8_t n8 = vqmovun_s16(vcombine_s16(a[r], a[r]));
        uint32_t word = vget_lane_u32(vreinterpret_u32_u8(n8), 0);
        memcpy(&out[r][g + reach], &word, 4);
      }
    }
    for (int r = 0; r < 4; r++) memcpy(q0 + r * along - span, &out[r][reach - span], (size_t)(2 * span));
  } else {
    // Horizontal edge: tap k of the four positions is the row k * across.
    for (int k = -reach; k < reach; k++) {
      uint32_t word;
      memcpy(&word, q0 + k * across, 4);
      s[k] = vget_low_s16(vreinterpretq_s16_u16(vmovl_u8(vreinterpret_u8_u32(vdup_n_u32(word)))));
    }
    if (!filterLanes(s, o, size, limit, blimit, thresh, 8)) return;
    for (int k = -span; k < span; k++) {
      const uint8x8_t n8 = vqmovun_s16(vcombine_s16(o[k], o[k]));
      uint32_t word = vget_lane_u32(vreinterpret_u32_u8(n8), 0);
      memcpy(q0 + k * across, &word, 4);
    }
  }
}

void dovo_vp9_lf_edge_u16(uint16_t *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit,
                          int thresh, int bitDepth) {
  const int reach = size == 2 ? 8 : 4, span = spanOf(size);
  L sb[16], ob[16];
  L *s = sb + 8, *o = ob + 8;
  if (across == 1) {
    for (int g = -reach; g < reach; g += 4) {
      L a[4];
      for (int r = 0; r < 4; r++) a[r] = vreinterpret_s16_u16(vld1_u16(q0 + r * along + g));
      transpose4(a);
      for (int c = 0; c < 4; c++) s[g + c] = a[c];
    }
    if (!filterLanes(s, o, size, limit, blimit, thresh, bitDepth)) return;
    uint16_t out[4][16];
    for (int g = -reach; g < reach; g += 4) {
      L a[4] = {o[g], o[g + 1], o[g + 2], o[g + 3]};
      transpose4(a);
      for (int r = 0; r < 4; r++) vst1_u16(&out[r][g + reach], vreinterpret_u16_s16(a[r]));
    }
    for (int r = 0; r < 4; r++)
      memcpy(q0 + r * along - span, &out[r][reach - span], (size_t)(2 * span) * sizeof(uint16_t));
  } else {
    for (int k = -reach; k < reach; k++) s[k] = vreinterpret_s16_u16(vld1_u16(q0 + k * across));
    if (!filterLanes(s, o, size, limit, blimit, thresh, bitDepth)) return;
    for (int k = -span; k < span; k++) vst1_u16(q0 + k * across, vreinterpret_u16_s16(o[k]));
  }
}

#else

// Plain C: the same filter one position at a time.
static inline int absi(int v) { return v < 0 ? -v : v; }
static inline int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

static void filterPosition(int *s, int *o, int size, int limit, int blimit, int thresh, int bitDepth) {
  const int reach = size == 2 ? 8 : 4, shiftBd = bitDepth - 8;
  const int p0 = s[-1], p1 = s[-2], p2 = s[-3], p3 = s[-4], q0 = s[0], q1 = s[1], q2 = s[2], q3 = s[3];
  const int t = thresh << shiftBd, l = limit << shiftBd, b = blimit << shiftBd, one = 1 << shiftBd;
  for (int k = -reach; k < reach; k++) o[k] = s[k];
  const int hev = absi(p1 - p0) > t || absi(q1 - q0) > t;
  if (absi(p3 - p2) > l || absi(p2 - p1) > l || absi(p1 - p0) > l || absi(q1 - q0) > l || absi(q2 - q1) > l ||
      absi(q3 - q2) > l || absi(p0 - q0) * 2 + (absi(p1 - q1) >> 1) > b) return;
  const int flat = size >= 1 && !(absi(p1 - p0) > one || absi(q1 - q0) > one || absi(p2 - p0) > one ||
                                  absi(q2 - q0) > one || absi(p3 - p0) > one || absi(q3 - q0) > one);
  int flat2 = 0;
  if (size == 2) {
    flat2 = 1;
    for (int k = 4; k < 8; k++)
      if (absi(s[-1 - k] - p0) > one || absi(s[k] - q0) > one) flat2 = 0;
  }
  if (size == 0 || !flat) {
    const int lo = -(1 << (bitDepth - 1)), hi = (1 << (bitDepth - 1)) - 1, off = 0x80 << shiftBd;
    const int ps1 = p1 - off, ps0 = p0 - off, qs0 = q0 - off, qs1 = q1 - off;
    int f = hev ? clampi(ps1 - qs1, lo, hi) : 0;
    f = clampi(f + 3 * (qs0 - ps0), lo, hi);
    const int f1 = clampi(f + 4, lo, hi) >> 3, f2 = clampi(f + 3, lo, hi) >> 3;
    o[0] = clampi(qs0 - f1, lo, hi) + off;
    o[-1] = clampi(ps0 + f2, lo, hi) + off;
    if (!hev) {
      const int outer = (f1 + 1) >> 1;
      o[1] = clampi(qs1 - outer, lo, hi) + off;
      o[-2] = clampi(ps1 + outer, lo, hi) + off;
    }
    return;
  }
  const int n = (size == 2 && flat2) ? 7 : 3, log2 = n == 7 ? 4 : 3;
  for (int i = -n; i < n; i++) {
    int sum = s[i];
    for (int j = -n; j <= n; j++) sum += s[clampi(i + j, -(n + 1), n)];
    o[i] = (sum + (1 << (log2 - 1))) >> log2;
  }
}

#define DOVO_LF_SCALAR(NAME, T, MAXDEPTH)                                                                  \
  void NAME(T *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit, int thresh,         \
            int bitDepth) {                                                                                \
    const int reach = size == 2 ? 8 : 4, span = size == 2 ? 7 : (size == 1 ? 3 : 2);                       \
    for (int r = 0; r < 4; r++) {                                                                          \
      int sb[16], ob[16];                                                                                  \
      T *p = q0 + r * along;                                                                               \
      for (int k = -reach; k < reach; k++) sb[8 + k] = p[k * across];                                     \
      filterPosition(sb + 8, ob + 8, size, limit, blimit, thresh, bitDepth);                               \
      for (int k = -span; k < span; k++) p[k * across] = (T)ob[8 + k];                                     \
    }                                                                                                      \
  }

static DOVO_LF_SCALAR(lfScalarU8, uint8_t, 8)
DOVO_LF_SCALAR(dovo_vp9_lf_edge_u16, uint16_t, 12)

void dovo_vp9_lf_edge_u8(uint8_t *q0, ptrdiff_t across, ptrdiff_t along, int size, int limit, int blimit,
                         int thresh) {
  lfScalarU8(q0, across, along, size, limit, blimit, thresh, 8);
}

#endif
