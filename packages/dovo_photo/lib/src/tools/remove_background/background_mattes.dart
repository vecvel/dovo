// The mattes behind Remove background, built from engine operations: the subject's matte made
// soft or moved in and out (blurred by shrinking and growing it, then levelled), and a signature's
// matte made from the photo's lightness (paper evened out by dividing by its own blur, levelled at
// a threshold measured on a small copy, cropped to the ink). Each is encoded into memory and handed
// back to the chain as an input, which ImageMatte reads. The pure parts (the look tables, the
// threshold and the ink's bounds) are here too, so they can be tested without an engine.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

/// A rectangle covering any picture (the engine's pictures are at most 65 535 pixels a side).
final ImagePath wholePicture = ImagePath()..rect(0, 0, 65536, 65536);

/// The largest matte made for a subject: the size the system finds subjects at.
const int subjectMattePixels = 2000000;

/// The longest side of a signature: plenty for a page, small to keep.
const int signatureMaxSide = 2048;

/// The small copy a signature's threshold and bounds are measured on.
const int signatureMeasurePixels = 1 << 19;

/// [width] x [height] scaled down to at most [pixels] (never up).
(int, int) fitPixels(int width, int height, int pixels) {
  if (width * height <= pixels) return (width, height);
  final s = math.sqrt(pixels / (width * height));
  return (math.max(1, (width * s).floor()), math.max(1, (height * s).floor()));
}

/// [width] x [height] scaled down so the longer side is at most [side] (never up).
(int, int) fitSide(int width, int height, int side) {
  final long = math.max(width, height);
  if (long <= side) return (width, height);
  final s = side / long;
  return (math.max(1, (width * s).round()), math.max(1, (height * s).round()));
}

/// A `.cube` table mapping each channel through levels: [low] and below to black, [high] and
/// above to white, a straight ramp between (both 0 to 1, [low] < [high]).
String levelsCube(double low, double high) {
  final lo = low.clamp(0.0, 1.0);
  final hi = math.max(lo + 1 / 255, high.clamp(0.0, 1.0));
  final b = StringBuffer('LUT_1D_SIZE 256\n');
  for (var i = 0; i < 256; i++) {
    final v = ((i / 255 - lo) / (hi - lo)).clamp(0.0, 1.0).toStringAsFixed(5);
    b.write('$v $v $v\n');
  }
  return b.toString();
}

/// A `.cube` table turning a colour into its lightness (Rec. 709 weights) as gray, or its
/// opposite with [invert]. Lightness is linear in the channels, so the eight corners are exact.
String lightnessCube({bool invert = false}) {
  final b = StringBuffer('LUT_3D_SIZE 2\n');
  // Red changes fastest, as the format orders the entries.
  for (var bl = 0; bl < 2; bl++) {
    for (var g = 0; g < 2; g++) {
      for (var r = 0; r < 2; r++) {
        var l = 0.2126 * r + 0.7152 * g + 0.0722 * bl;
        if (invert) l = 1 - l;
        final v = l.toStringAsFixed(5);
        b.write('$v $v $v\n');
      }
    }
  }
  return b.toString();
}

/// The steps that blur a [width] x [height] picture by about [radius] pixels: shrunk with box
/// averages, then grown back smoothly.
List<ImageOp> blurOps(int width, int height, int radius) {
  final k = math.max(1, radius);
  if (k == 1) return const [];
  return [
    ImageResize(math.max(1, width ~/ k), math.max(1, height ~/ k), filter: ImageResizeFilter.area),
    ImageResize(width, height, filter: ImageResizeFilter.bilinear),
  ];
}

/// What a subject matte's edge does: soft by [soft] pixels, moved out by [grow] pixels (in when
/// negative), as levels on the matte blurred by [radius].
@immutable
final class SubjectEdge {
  /// The edge of a matte whose longer side is [side] pixels, for the sliders' [softness] and
  /// [refine] (each step a thousandth of the longer side).
  factory SubjectEdge.of(int side, {required int softness, required int refine}) {
    final unit = side / 1000;
    final soft = softness * unit;
    final grow = refine * unit;
    final radius = math.max(2, (grow.abs() + soft + 1).round());
    final middle = 0.5 - grow / (2 * radius);
    final width = math.max(soft, 1) / (2 * radius);
    return SubjectEdge._(radius, middle - width / 2, middle + width / 2);
  }

  const SubjectEdge._(this.radius, this.low, this.high);

  /// The blur, in pixels.
  final int radius;

  /// The levels' black and white points.
  final double low, high;
}

/// The ink of a signature photo: the lightness that parts ink from paper and where the ink is.
@immutable
final class SignatureInk {
  /// [threshold] (0 to 1) and the ink's bounds as shares of the picture (left, top, right, bottom).
  const SignatureInk(this.threshold, this.left, this.top, this.right, this.bottom);

  /// Lighter than this is paper.
  final double threshold;

  /// The ink's bounds, padded, as shares of the picture's width and height.
  final double left, top, right, bottom;

  /// The crop of a [width] x [height] picture.
  ImageCrop cropOf(int width, int height) {
    final x = (left * width).floor().clamp(0, width - 1);
    final y = (top * height).floor().clamp(0, height - 1);
    final r = (right * width).ceil().clamp(x + 1, width);
    final b = (bottom * height).ceil().clamp(y + 1, height);
    return ImageCrop(x, y, r - x, b - y);
  }
}

/// Measures the ink of an evened-out gray [pixels] (paper near white): the threshold by Otsu's
/// method over its histogram, moved by [shift] (positive keeps fainter strokes), and the bounds
/// of what is darker, ignoring specks; the whole picture when there is no ink.
SignatureInk measureSignatureInk(ImagePixels pixels, {double shift = 0}) {
  final w = pixels.width, h = pixels.height, n = w * h, ch = pixels.channels;
  final bytes = pixels.bytes;
  final histogram = Int32List(256);
  for (var i = 0, o = 0; i < n; i++, o += ch) {
    histogram[bytes[o]]++;
  }
  final otsu = _otsu(histogram, n);
  final threshold = (otsu / 255 + shift).clamp(0.05, 0.95);
  final cut = (threshold * 255).round();
  final rows = Int32List(h), cols = Int32List(w);
  var ink = 0;
  for (var y = 0, o = 0; y < h; y++) {
    for (var x = 0; x < w; x++, o += ch) {
      if (bytes[o] < cut) {
        rows[y]++;
        cols[x]++;
        ink++;
      }
    }
  }
  // Under a twentieth of a percent dark: no ink to find, so nothing is cropped.
  if (ink * 2000 < n) return SignatureInk(threshold, 0, 0, 1, 1);
  int first(Int32List counts, int min) {
    for (var i = 0; i < counts.length; i++) {
      if (counts[i] >= min) return i;
    }
    return 0;
  }

  int last(Int32List counts, int min) {
    for (var i = counts.length - 1; i >= 0; i--) {
      if (counts[i] >= min) return i;
    }
    return counts.length - 1;
  }

  // A row or column with fewer dark pixels than this is a speck, not ink.
  final minRow = 2 + w ~/ 400, minCol = 2 + h ~/ 400;
  var l = first(cols, minCol), r = last(cols, minCol), t = first(rows, minRow), b = last(rows, minRow);
  if (r < l || b < t) return SignatureInk(threshold, 0, 0, 1, 1);
  final pad = math.max(3, (math.max(r - l, b - t) * 0.04).round());
  l = math.max(0, l - pad);
  t = math.max(0, t - pad);
  r = math.min(w - 1, r + pad);
  b = math.min(h - 1, b + pad);
  return SignatureInk(threshold, l / w, t / h, (r + 1) / w, (b + 1) / h);
}

/// The lightness between ink and paper: Otsu's split of the histogram (the one that best parts
/// two groups), placed halfway between the two groups' means so neither sits on the edge.
double _otsu(Int32List histogram, int total) {
  var sum = 0.0;
  for (var i = 0; i < 256; i++) {
    sum += i * histogram[i];
  }
  var sumB = 0.0, weightB = 0, best = -1.0, threshold = 128.0;
  for (var i = 0; i < 256; i++) {
    weightB += histogram[i];
    if (weightB == 0) continue;
    final weightF = total - weightB;
    if (weightF == 0) break;
    sumB += i * histogram[i];
    final meanB = sumB / weightB, meanF = (sum - sumB) / weightF;
    final between = weightB * weightF * (meanB - meanF) * (meanB - meanF);
    if (between > best) {
      best = between;
      threshold = (meanB + meanF) / 2;
    }
  }
  return threshold;
}

/// The steps that turn a [width] x [height] picture made by [base] into its lightness with the
/// paper evened out: divided by its own blur (the colour-dodge of the blur's opposite), so shade
/// across the sheet goes and the paper is near white wherever it is.
List<ImageOp> evenedLightness(List<ImageOp> base, int width, int height) => [
      ImageLut(lightnessCube()),
      ImageLayer(
        0,
        ops: [...base, ...blurOps(width, height, math.max(2, math.max(width, height) ~/ 16)), ImageLut(lightnessCube(invert: true))],
        paint: const ImagePaint(blend: ImageBlend.colorDodge),
      ),
    ];
