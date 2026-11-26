// OWNER: NAT-SIMD
//
// The 8x8 inverse DCT shared by the MPEG-1/2, MPEG-4 Part 2, H.263, MS-MPEG-4, WMV 7 and
// RealVideo 1/2 decoders (docs/v1.2/player/NATIVE_ENGINE.md, "SIMD kernels").

#ifndef DOVO_SIMD_IDCT_H
#define DOVO_SIMD_IDCT_H

#include <stddef.h>
#include <stdint.h>

/// The inverse transform of an 8x8 block (raster order) in place; the results are residuals
/// (-2048...2047) to put or add with clamping.
void dovo_idct8(int16_t *block);
/// The inverse transform of [block] put into (or added to) dst with clamping; leaves the block zeroed.
void dovo_idct8_store(int16_t *block, uint8_t *dst, ptrdiff_t stride, int add);

#endif
