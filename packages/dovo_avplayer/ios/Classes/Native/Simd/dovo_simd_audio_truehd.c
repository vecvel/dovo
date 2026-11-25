// OWNER: NAT-SIMD
//
// The TrueHD / MLP prediction filters (TrueHdDecoder.swift): per sample, the FIR and IIR
// histories (eight entries each, newest first) times their coefficients, summed in 64 bits,
// shifted down and added to the residual. The recursion is serial, so the vector work is the
// dot product: each history is laid out oldest-first in a running buffer, so the eight entries
// of any sample are one contiguous load, multiplied by the coefficients in reverse (zero past the
// filter's order, which adds nothing) with widening multiply-accumulates. The sum of exact
// products does not depend on order, so the result equals the Swift reference.

#include "dovo_simd_audio.h"

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define DOVO_TRUEHD_MAX_BLOCK 2560

void dovo_truehd_filter(int32_t *samples, int count, int32_t *firState, const int32_t *firCoeff, int firOrder,
                        int32_t *iirState, const int32_t *iirCoeff, int iirOrder, int shift, int32_t mask) {
  // fh[i + 7 - k] is fir.state[k] at sample i; fh[i + 8] receives sample i's result (ih likewise).
  int32_t fh[DOVO_TRUEHD_MAX_BLOCK + 8], ih[DOVO_TRUEHD_MAX_BLOCK + 8];
  int32_t fc[8], ic[8];
  for (int k = 0; k < 8; k++) {
    fh[7 - k] = firState[k];
    ih[7 - k] = iirState[k];
    fc[7 - k] = k < firOrder ? firCoeff[k] : 0;
    ic[7 - k] = k < iirOrder ? iirCoeff[k] : 0;
  }
  while (count > 0) {
    const int n = count < DOVO_TRUEHD_MAX_BLOCK ? count : DOVO_TRUEHD_MAX_BLOCK;
#if defined(__ARM_NEON)
    const int32x4_t f0 = vld1q_s32(fc), f1 = vld1q_s32(fc + 4);
    const int32x4_t i0 = vld1q_s32(ic), i1 = vld1q_s32(ic + 4);
    const int wideFir = firOrder > 4, wideIir = iirOrder > 4;
#endif
    for (int i = 0; i < n; i++) {
#if defined(__ARM_NEON)
      // Entries 4-7 of each window are the four newest; 0-3 matter only past order 4.
      const int32x4_t fa = vld1q_s32(fh + i + 4), ia = vld1q_s32(ih + i + 4);
      int64x2_t acc = vmull_s32(vget_low_s32(fa), vget_low_s32(f1));
      acc = vmlal_high_s32(acc, fa, f1);
      acc = vmlal_s32(acc, vget_low_s32(ia), vget_low_s32(i1));
      acc = vmlal_high_s32(acc, ia, i1);
      if (wideFir) {
        const int32x4_t fb = vld1q_s32(fh + i);
        acc = vmlal_s32(acc, vget_low_s32(fb), vget_low_s32(f0));
        acc = vmlal_high_s32(acc, fb, f0);
      }
      if (wideIir) {
        const int32x4_t ib = vld1q_s32(ih + i);
        acc = vmlal_s32(acc, vget_low_s32(ib), vget_low_s32(i0));
        acc = vmlal_high_s32(acc, ib, i0);
      }
      const int64_t accum = vaddvq_s64(acc);
#else
      int64_t accum = 0;
      for (int m = 0; m < 8; m++) accum += (int64_t)fh[i + m] * fc[m] + (int64_t)ih[i + m] * ic[m];
#endif
      const int32_t predicted = (int32_t)(accum >> shift);
      const int32_t result = (int32_t)((uint32_t)predicted + (uint32_t)samples[i]) & mask;
      fh[i + 8] = result;
      ih[i + 8] = (int32_t)((uint32_t)result - (uint32_t)predicted);
      samples[i] = result;
    }
    // Carry the newest eight entries over to the next chunk.
    for (int k = 0; k < 8; k++) {
      fh[k] = fh[n + k];
      ih[k] = ih[n + k];
    }
    samples += n;
    count -= n;
  }
  for (int k = 0; k < 8; k++) {
    firState[k] = fh[7 - k];
    iirState[k] = ih[7 - k];
  }
}
