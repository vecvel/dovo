#version 460 core

// One resize of the image engine, on the GPU: the window of the source picture resampled to the
// output size with the engine's filters, weights and edge rule, so a live preview shows what the
// engine makes. Each output pixel is a weighted sum of the source pixels under the filter's kernel,
// centred on the output pixel's centre mapped into the window; when shrinking, the kernel is widened
// by the scale. Taps outside the picture are left out and the rest renormalised. Area takes the
// exact average of the covered source area, partial pixels weighted by how much of them it covers.
// Values are averaged as stored (encoded sRGB), the way the engine resizes by default.

#include <flutter/runtime_effect.glsl>

precision highp float;

// The source picture's size in pixels.
uniform vec2 uSource;
// The window resampled: left, top, right, bottom, in source pixels.
uniform vec4 uWindow;
// The output's size in pixels.
uniform vec2 uSize;
// The filter: 0 nearest, 1 bilinear, 2 Catmull-Rom, 3 Mitchell, 4 Lanczos 3, 5 area.
uniform float uFilter;
uniform sampler2D uImage;

out vec4 fragColor;

const int kMaxTaps = 2048;
const float kPi = 3.14159265358979;

float cubic(float x, float b, float c) {
  if (x < 1.0) {
    return ((12.0 - 9.0 * b - 6.0 * c) * x * x * x + (-18.0 + 12.0 * b + 6.0 * c) * x * x + (6.0 - 2.0 * b)) / 6.0;
  }
  if (x < 2.0) {
    return ((-b - 6.0 * c) * x * x * x + (6.0 * b + 30.0 * c) * x * x + (-12.0 * b - 48.0 * c) * x + (8.0 * b + 24.0 * c)) / 6.0;
  }
  return 0.0;
}

float sinc(float x) {
  return x == 0.0 ? 1.0 : sin(kPi * x) / (kPi * x);
}

float kernel(float x) {
  x = abs(x);
  if (uFilter < 1.5) return max(0.0, 1.0 - x);
  if (uFilter < 2.5) return cubic(x, 0.0, 0.5);
  if (uFilter < 3.5) return cubic(x, 1.0 / 3.0, 1.0 / 3.0);
  return x < 3.0 ? sinc(x) * sinc(x / 3.0) : 0.0;
}

float support() {
  if (uFilter < 1.5) return 1.0;
  if (uFilter < 3.5) return 2.0;
  return 3.0;
}

// The taps of output sample [i] along one axis: the first source sample, how many, and the
// scale; [from] and [to] bound the window in a source of [len] samples resampled to [count].
vec3 taps(float i, float from, float to, float len, float count) {
  float scale = (to - from) / count;
  if (uFilter < 0.5) {
    return vec3(min(floor(from + (i + 0.5) * scale), len - 1.0), 1.0, scale);
  }
  if (uFilter > 4.5) {
    float a = from + i * scale;
    float b = from + (i + 1.0) * scale;
    float lo = min(floor(a), len - 1.0);
    float hi = clamp(ceil(b), lo + 1.0, len);
    return vec3(lo, hi - lo, scale);
  }
  float centre = from + (i + 0.5) * scale;
  float s = support() * max(scale, 1.0);
  float lo = min(max(floor(centre - s + 0.5), 0.0), len - 1.0);
  float hi = clamp(floor(centre + s + 0.5), lo + 1.0, len);
  return vec3(lo, hi - lo, scale);
}

// The weight of source sample [j] for output sample [i] along one axis.
float weight(float j, float i, float from, float scale) {
  if (uFilter < 0.5) return 1.0;
  if (uFilter > 4.5) {
    float a = from + i * scale;
    float b = from + (i + 1.0) * scale;
    return max(0.0, min(b, j + 1.0) - max(a, j));
  }
  float centre = from + (i + 0.5) * scale;
  return kernel((j + 0.5 - centre) / max(scale, 1.0));
}

void main() {
  vec2 at = floor(FlutterFragCoord().xy);
  vec3 tx = taps(at.x, uWindow.x, uWindow.z, uSource.x, uSize.x);
  vec3 ty = taps(at.y, uWindow.y, uWindow.w, uSource.y, uSize.y);
  int nx = int(tx.y);
  int ny = int(ty.y);
  float sx = 0.0;
  for (int k = 0; k < kMaxTaps; k++) {
    if (k >= nx) break;
    sx += weight(tx.x + float(k), at.x, uWindow.x, tx.z);
  }
  float sy = 0.0;
  for (int k = 0; k < kMaxTaps; k++) {
    if (k >= ny) break;
    sy += weight(ty.x + float(k), at.y, uWindow.y, ty.z);
  }
  sx = sx != 0.0 ? 1.0 / sx : 1.0;
  sy = sy != 0.0 ? 1.0 / sy : 1.0;
  vec4 sum = vec4(0.0);
  for (int r = 0; r < kMaxTaps; r++) {
    if (r >= ny) break;
    float y = ty.x + float(r);
    vec4 row = vec4(0.0);
    for (int k = 0; k < kMaxTaps; k++) {
      if (k >= nx) break;
      float x = tx.x + float(k);
      row += weight(x, at.x, uWindow.x, tx.z) * sx * texture(uImage, (vec2(x, y) + 0.5) / uSource);
    }
    sum += weight(y, at.y, uWindow.y, ty.z) * sy * row;
  }
  fragColor = sum;
}
