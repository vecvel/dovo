// The reduced inverse DCT for half-size JPEG decoding (4 x 4 samples per block), in 32-bit
// lanes: NEON on arm64, plain C elsewhere. Exactly the Rust scalar path's results for blocks
// whose values fit (see the header).

#include "dovo_simd_jpeg.h"

// Constants of the 4-point transform, 13 fractional bits.
#define C0_211 1730
#define C0_509 4176
#define C0_601 4926
#define C0_765 6270
#define C0_899 7373
#define C1_061 8697
#define C1_451 11893
#define C1_847 15137
#define C2_172 17799
#define C2_562 20995

// Largest magnitude of a product or a value between the passes: every sum stays inside 32 bits
// (at most 2^14 * 77910 per output).
#define LIMIT 16384

#if defined(__aarch64__)
#include <arm_neon.h>

// The 4-point transform of lanes i0..i7 (i4 unused) into o[0..3] (scaled by 2^13).
static inline void four(int32x4_t i0, int32x4_t i1, int32x4_t i2, int32x4_t i3, int32x4_t i5, int32x4_t i6, int32x4_t i7,
                        int32x4_t *o) {
  int32x4_t t0 = vshlq_n_s32(i0, 14);
  int32x4_t t2 = vmlsq_n_s32(vmulq_n_s32(i2, C1_847), i6, C0_765);
  int32x4_t t10 = vaddq_s32(t0, t2), t12 = vsubq_s32(t0, t2);
  int32x4_t o0 = vmlaq_n_s32(vmlsq_n_s32(vmlaq_n_s32(vmulq_n_s32(i7, -C0_211), i5, C1_451), i3, C2_172), i1, C1_061);
  int32x4_t o2 = vmlaq_n_s32(vmlaq_n_s32(vmlsq_n_s32(vmulq_n_s32(i7, -C0_509), i5, C0_601), i3, C0_899), i1, C2_562);
  o[0] = vaddq_s32(t10, o2);
  o[1] = vaddq_s32(t12, o0);
  o[2] = vsubq_s32(t12, o0);
  o[3] = vsubq_s32(t10, o2);
}

static inline void transpose4(int32x4_t *r) {
  int32x4_t a0 = vtrn1q_s32(r[0], r[1]), a1 = vtrn2q_s32(r[0], r[1]);
  int32x4_t a2 = vtrn1q_s32(r[2], r[3]), a3 = vtrn2q_s32(r[2], r[3]);
  r[0] = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(a0), vreinterpretq_s64_s32(a2)));
  r[1] = vreinterpretq_s32_s64(vtrn1q_s64(vreinterpretq_s64_s32(a1), vreinterpretq_s64_s32(a3)));
  r[2] = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(a0), vreinterpretq_s64_s32(a2)));
  r[3] = vreinterpretq_s32_s64(vtrn2q_s64(vreinterpretq_s64_s32(a1), vreinterpretq_s64_s32(a3)));
}

int dovo_img_jpeg_idct4(const int16_t *coef, const int16_t *quant, uint8_t *out, ptrdiff_t stride) {
  // Products, columns 0-3 and 4-7 of each row (row 4 unused).
  int32x4_t lo[8], hi[8];
  uint32x4_t big = vdupq_n_u32(0);
  for (int r = 0; r < 8; r++) {
    if (r == 4) continue;
    lo[r] = vmull_s16(vld1_s16(coef + 8 * r), vld1_s16(quant + 8 * r));
    hi[r] = vmull_s16(vld1_s16(coef + 8 * r + 4), vld1_s16(quant + 8 * r + 4));
    big = vmaxq_u32(big, vmaxq_u32(vreinterpretq_u32_s32(vabsq_s32(lo[r])), vreinterpretq_u32_s32(vabsq_s32(hi[r]))));
  }
  if (vmaxvq_u32(big) > LIMIT) return 0;
  // Columns: four outputs each, descaled by 12 bits (13 - 2 + 1).
  int32x4_t wl[4], wh[4];
  four(lo[0], lo[1], lo[2], lo[3], lo[5], lo[6], lo[7], wl);
  four(hi[0], hi[1], hi[2], hi[3], hi[5], hi[6], hi[7], wh);
  big = vdupq_n_u32(0);
  for (int k = 0; k < 4; k++) {
    wl[k] = vrshrq_n_s32(wl[k], 12);
    // Column 4 isn't read: leave it out of the check.
    wh[k] = vsetq_lane_s32(0, vrshrq_n_s32(wh[k], 12), 0);
    big = vmaxq_u32(big, vmaxq_u32(vreinterpretq_u32_s32(vabsq_s32(wl[k])), vreinterpretq_u32_s32(vabsq_s32(wh[k]))));
  }
  if (vmaxvq_u32(big) > LIMIT) return 0;
  // Rows: lanes become the four rows.
  transpose4(wl);
  transpose4(wh);
  int32x4_t o[4];
  four(wl[0], wl[1], wl[2], wl[3], wh[1], wh[2], wh[3], o);
  uint8x8x4_t px;
  for (int k = 0; k < 4; k++) {
    // Descaled by 19 bits (13 + 2 + 4), wrapped to 10 bits as the range table does, centred.
    int32x4_t v = vshrq_n_s32(vshlq_n_s32(vrshrq_n_s32(o[k], 19), 22), 22);
    v = vaddq_s32(v, vdupq_n_s32(128));
    uint16x4_t n = vqmovun_s32(v);
    px.val[k] = vqmovn_u16(vcombine_u16(n, n));
  }
  vst4_lane_u8(out, px, 0);
  vst4_lane_u8(out + stride, px, 1);
  vst4_lane_u8(out + 2 * stride, px, 2);
  vst4_lane_u8(out + 3 * stride, px, 3);
  return 1;
}

#else  // Plain C.

static void four(const int32_t *i, int32_t *o) {
  int32_t t0 = i[0] * (1 << 14);
  int32_t t2 = i[2] * C1_847 - i[6] * C0_765;
  int32_t t10 = t0 + t2, t12 = t0 - t2;
  int32_t o0 = -i[7] * C0_211 + i[5] * C1_451 - i[3] * C2_172 + i[1] * C1_061;
  int32_t o2 = -i[7] * C0_509 - i[5] * C0_601 + i[3] * C0_899 + i[1] * C2_562;
  o[0] = t10 + o2;
  o[1] = t12 + o0;
  o[2] = t12 - o0;
  o[3] = t10 - o2;
}

static inline int32_t round_shift(int32_t x, int n) { return (int32_t)(((int64_t)x + (1 << (n - 1))) >> n); }
static inline int32_t magnitude(int32_t x) { return x < 0 ? -x : x; }

int dovo_img_jpeg_idct4(const int16_t *coef, const int16_t *quant, uint8_t *out, ptrdiff_t stride) {
  int32_t ws[4][8];
  for (int c = 0; c < 8; c++) {
    if (c == 4) continue;
    int32_t in[8] = {0}, o[4];
    for (int r = 0; r < 8; r++) {
      if (r == 4) continue;
      in[r] = (int32_t)coef[8 * r + c] * quant[8 * r + c];
      if (magnitude(in[r]) > LIMIT) return 0;
    }
    four(in, o);
    for (int r = 0; r < 4; r++) {
      ws[r][c] = round_shift(o[r], 12);
      if (magnitude(ws[r][c]) > LIMIT) return 0;
    }
  }
  for (int r = 0; r < 4; r++) {
    int32_t o[4];
    four(ws[r], o);
    for (int k = 0; k < 4; k++) {
      // Wrapped to 10 bits as the range table does, centred, clamped.
      int32_t v = round_shift(o[k], 19) & 1023;
      v = (v ^ 512) - 512 + 128;
      out[r * stride + k] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
    }
  }
  return 1;
}

#endif
