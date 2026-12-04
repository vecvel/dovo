// OWNER: CORE-03
//
// Canvas value types shared by the video model, the photo recipe and the render plan (ARCH §6.1,
// §6.5): normalized vectors, fit modes, crops, aspect ratios and the project canvas.

import 'package:meta/meta.dart';

/// A 2-D vector of doubles (canvas fractions or item-local normalized units, by context).
@immutable
final class Vec2 {
  /// Creates `(x, y)`.
  const Vec2(this.x, this.y);

  /// `(0, 0)`.
  static const Vec2 zero = Vec2(0, 0);

  /// Horizontal component.
  final double x;

  /// Vertical component (y grows downward).
  final double y;

  /// A copy with the given components replaced.
  Vec2 copyWith({double? x, double? y}) => Vec2(x ?? this.x, y ?? this.y);

  @override
  bool operator ==(Object other) => other is Vec2 && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'Vec2($x, $y)';
}

/// How the (cropped) source maps onto the canvas before the transform.
enum FitMode {
  /// Letterbox inside the canvas (default for the main lane).
  fit,

  /// Cover the canvas, cropping the overflow.
  fill,

  /// Stretch to the canvas aspect ratio.
  stretch,
}

/// A crop rectangle in normalized, display-oriented source coordinates (left, top, right,
/// bottom in [0, 1], right > left, bottom > top).
@immutable
final class CropRect {
  /// Creates a crop; the default is the full source.
  const CropRect({this.left = 0, this.top = 0, this.right = 1, this.bottom = 1});

  /// The full source (no crop).
  static const CropRect full = CropRect();

  /// Left edge.
  final double left;

  /// Top edge.
  final double top;

  /// Right edge.
  final double right;

  /// Bottom edge.
  final double bottom;

  /// Whether this crop keeps the whole source.
  bool get isFull => left == 0 && top == 0 && right == 1 && bottom == 1;

  /// A copy with the given edges replaced.
  CropRect copyWith({double? left, double? top, double? right, double? bottom}) => CropRect(
        left: left ?? this.left,
        top: top ?? this.top,
        right: right ?? this.right,
        bottom: bottom ?? this.bottom,
      );

  @override
  bool operator ==(Object other) =>
      other is CropRect && other.left == left && other.top == top && other.right == right && other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);
}


/// An aspect ratio `w:h` in small integers (e.g. 16:9, 9:16, 4:5).
@immutable
final class AspectRatio {
  /// Creates `w:h`.
  const AspectRatio(this.w, this.h) : assert(w > 0 && h > 0);

  /// 16:9 landscape.
  static const AspectRatio landscape16x9 = AspectRatio(16, 9);

  /// 9:16 portrait (Shorts, Reels, TikTok).
  static const AspectRatio portrait9x16 = AspectRatio(9, 16);

  /// 1:1 square.
  static const AspectRatio square = AspectRatio(1, 1);

  /// 4:5 portrait (Instagram feed).
  static const AspectRatio portrait4x5 = AspectRatio(4, 5);

  /// 4:3.
  static const AspectRatio classic4x3 = AspectRatio(4, 3);

  /// 21:9.
  static const AspectRatio cinema21x9 = AspectRatio(21, 9);

  /// Standard ratios offered by the Format panel and used when snapping source aspects (±1%).
  static const List<AspectRatio> standard = [landscape16x9, portrait9x16, square, portrait4x5, classic4x3, cinema21x9];

  /// Width term.
  final int w;

  /// Height term.
  final int h;

  /// A copy with the given terms.
  AspectRatio copyWith({int? w, int? h}) => AspectRatio(w ?? this.w, h ?? this.h);

  /// `w / h`.
  double get value => w / h;

  /// Whether this ratio is taller than wide.
  bool get isPortrait => h > w;

  @override
  bool operator ==(Object other) => other is AspectRatio && other.w * h == w * other.h;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => '$w:$h';
}

/// The project canvas: an aspect ratio plus the short side in pixels (720, 1080 or 2160).
/// The long side is rounded to an even number of pixels.
@immutable
final class CanvasSpec {
  /// Creates a canvas.
  const CanvasSpec({this.aspect = AspectRatio.landscape16x9, this.baseShortSide = 1080});

  /// Short sides a v1 project may use.
  static const List<int> supportedShortSides = [720, 1080, 2160];

  /// Aspect ratio.
  final AspectRatio aspect;

  /// Short side in px.
  final int baseShortSide;

  /// Canvas width in px (even).
  int get widthPx => aspect.isPortrait ? baseShortSide : _evenLong;

  /// Canvas height in px (even).
  int get heightPx => aspect.isPortrait ? _evenLong : baseShortSide;

  int get _evenLong {
    final ratio = aspect.isPortrait ? aspect.h / aspect.w : aspect.w / aspect.h;
    final long = (baseShortSide * ratio).round();
    return long.isEven ? long : long + 1;
  }

  /// A copy with the given fields replaced.
  CanvasSpec copyWith({AspectRatio? aspect, int? baseShortSide}) =>
      CanvasSpec(aspect: aspect ?? this.aspect, baseShortSide: baseShortSide ?? this.baseShortSide);

  @override
  bool operator ==(Object other) =>
      other is CanvasSpec && other.aspect == aspect && other.baseShortSide == baseShortSide;

  @override
  int get hashCode => Object.hash(aspect, baseShortSide);

  @override
  String toString() => 'CanvasSpec($aspect, ${widthPx}x$heightPx)';
}

