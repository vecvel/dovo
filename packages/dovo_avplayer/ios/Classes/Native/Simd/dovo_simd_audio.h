// OWNER: NAT-SIMD
//
// Kernels of the integer audio decoders (DTS synthesis, TrueHD / MLP prediction filters). Every
// kernel reproduces the Swift reference bit for bit: 64-bit accumulation, round-half-up
// normalisation, 23-bit clipping and 32-bit wrapping where the reference wraps.

#ifndef DOVO_SIMD_AUDIO_H
#define DOVO_SIMD_AUDIO_H

#include <stddef.h>
#include <stdint.h>

/// The constant tables of the DTS integer synthesis (DtsTables): the 8 x 8 and 8 x 7 DCTs and the
/// modulation constants (32a: 16, 32b: 8, 32c: 32, 64a: 32, 64b: 16, 64c: 64 entries), all Q23.
typedef struct {
  const int32_t *dctA;
  const int32_t *dctB;
  const int32_t *mod32a;
  const int32_t *mod32b;
  const int32_t *mod32c;
  const int32_t *mod64a;
  const int32_t *mod64b;
  const int32_t *mod64c;
} DovoDtsTables;

/// The half-length inverse DCT of the integer synthesis: 32 (bands = 32) or 64 inputs to as many
/// outputs.
void dovo_dts_half_dct(int bands, const int32_t *input, int32_t *out, const DovoDtsTables *tables);

/// One step of the integer synthesis filter bank of one channel: the half DCT of `input` (bands
/// values) into history[offset ..< offset + bands] (a ring of 16 * bands values), then the windowed
/// overlap-add into out[0 ..< bands] and the next overlap. The caller steps offset afterwards.
void dovo_dts_synthesis(int bands, const int32_t *input, int32_t *history, int offset, int32_t *overlap,
                        const int32_t *window, int32_t *out, const DovoDtsTables *tables);

/// The DTS LFE interpolation of one frame: decimated input samples after `history` older ones in
/// `samples`, each giving factor (64 or 128) outputs from the symmetric 256-coefficient Q23 filter,
/// rounded half up and clipped to 24 bits, into out[0 ..< decimated * factor].
void dovo_dts_lfe_interpolate(const int32_t *samples, int history, int decimated, const int32_t *filter, int factor,
                              int32_t *out);

/// The TrueHD / MLP FIR + IIR prediction of one channel over count samples, in place: each
/// sample becomes ((predicted + residual) & mask) with predicted = (sum of the fir and iir
/// state-coefficient products) >> shift; both eight-entry histories (newest first) move on
/// every sample, whatever the orders.
void dovo_truehd_filter(int32_t *samples, int count, int32_t *firState, const int32_t *firCoeff, int firOrder,
                        int32_t *iirState, const int32_t *iirCoeff, int iirOrder, int shift, int32_t mask);

/// One channel of dovo_truehd_filter_channels: the same arguments as dovo_truehd_filter.
typedef struct {
  int32_t *samples;
  int32_t *firState;
  const int32_t *firCoeff;
  int firOrder;
  int32_t *iirState;
  const int32_t *iirCoeff;
  int iirOrder;
  int shift;
  int32_t mask;
} DovoTrueHdChannel;

/// dovo_truehd_filter on n channels at once, count samples each: the channels' recursions are
/// independent, so up to four run interleaved and their serial latencies overlap.
void dovo_truehd_filter_channels(const DovoTrueHdChannel *channels, int n, int count);

#endif
