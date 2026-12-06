// Compositing's hot loop for 8-bit pictures: a source with alpha over a destination, in single
// precision with the scalar path's operations in its order, so each result is exactly what the
// Rust scalar path gives (the draw crate's tests compare them on random input). NEON on arm64,
// plain C elsewhere. Internal to the core library: hidden symbols.

#ifndef DOVO_SIMD_COMPOSE_H
#define DOVO_SIMD_COMPOSE_H

#include <stddef.h>
#include <stdint.h>

#define DOVO_DRAW_HIDDEN __attribute__((visibility("hidden")))

/// `n` pixels of `src` (4 samples each, alpha last; premultiplied when `src_pre`) composited
/// source-over onto `n` pixels of `dst` (`dst_channels` 3 without alpha, or 4 with alpha last,
/// premultiplied when `dst_pre`), colours in the same order on both sides, the source's
/// premultiplied colour and alpha first scaled by `opacity` (0 to 1).
DOVO_DRAW_HIDDEN void dovo_draw_over8(const uint8_t *src, int src_pre, uint8_t *dst, int dst_channels, int dst_pre, size_t n, float opacity);

#endif
