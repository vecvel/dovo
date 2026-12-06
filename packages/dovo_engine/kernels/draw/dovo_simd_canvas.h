// The canvas's hot loops on premultiplied RGBA in single precision: a solid colour put down
// source-over, and the canvas made 8-bit. Each result is exactly what the Rust scalar path gives
// (the same operations in the same order, nothing fused; the draw crate's tests and the
// `kernel_canvas` fuzz target compare them). NEON on arm64, plain C elsewhere. Internal to the
// core library: hidden symbols.

#ifndef DOVO_SIMD_CANVAS_H
#define DOVO_SIMD_CANVAS_H

#include <stddef.h>
#include <stdint.h>

#define DOVO_DRAW_HIDDEN __attribute__((visibility("hidden")))

/// `n` samples of `src` as bytes: `(v * 255 + 0.5)` clamped to 0..255 and truncated (NaN gives 0).
DOVO_DRAW_HIDDEN void dovo_draw_to8(const float *src, uint8_t *dst, size_t n);

/// `n` pixels of `dst` (4 samples each) with the premultiplied colour `s` (4 samples) put over
/// them: `d = s + d * (1 - s[3])` for every sample.
DOVO_DRAW_HIDDEN void dovo_draw_solid(float *dst, size_t n, const float *s);

/// `n` pixels of `dst` with `colour` (premultiplied) put over them, pixel `i` covered
/// `m = cover * mask[i]`: where `m > 0`, `k = opacity * m`, `s = colour * k` and
/// `d = s + d * (1 - s[3])`; elsewhere `d` is kept.
DOVO_DRAW_HIDDEN void dovo_draw_solid_masked(float *dst, size_t n, const float *mask, float cover, float opacity, const float *colour);

#endif
