// OWNER: CORE-07
//
// Placement math (ARCH §6.1, §11.6 "Place", domain.md §8) shared by the preview handles, the plan
// compiler, the reference renderer and the photo editor:
//
// * canvas ↔ normalized conversions: positions are canvas fractions with (0, 0) at the canvas
//   centre; text sizes are points at a 1,080 px canvas short side;
// * [baseSize]: the size in canvas px of the cropped, display-oriented source after the fit mode,
//   before the transform (the plan's `base`);
// * the placement matrix
//   `M = T(cx, cy) · R(r° clockwise, y down) · S(s·(fx ? −1 : 1), s·(fy ? −1 : 1)) · T(−base.w/2, −base.h/2)`
//   ([placementMatrix]), which maps base-local px `[0, base.w] × [0, base.h]` to canvas px.
//
// Pure Dart: no Flutter types. The UI converts [Offset2]/[Size2] to `Offset`/`Size` at its edge.

import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../media/media_probe.dart';
import '../plan/render_plan.dart';
import 'canvas.dart';

/// Canvas short side, in px, at which text sizes in points equal px (ARCH §6.1).
const double textReferenceShortSidePx = 1080;

/// A size in canvas px (or any 2-D extent). Pure-Dart stand-in for Flutter's `Size`.
@immutable
final class Size2 {
  /// Creates `width × height`.
  const Size2(this.width, this.height);

  /// `0 × 0`.
  static const Size2 zero = Size2(0, 0);

  /// Width.
  final double width;

  /// Height.
  final double height;

  /// `min(width, height)`.
  double get shortSide => width < height ? width : height;

  /// `max(width, height)`.
  double get longSide => width > height ? width : height;

  /// Whether both sides are finite and positive.
  bool get isPositive => width > 0 && height > 0 && width.isFinite && height.isFinite;

  /// This size scaled by [f] on both axes.
  Size2 operator *(double f) => Size2(width * f, height * f);

  @override
  bool operator ==(Object other) => other is Size2 && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(width, height);

  @override
  String toString() => 'Size2($width, $height)';
}

/// A point or vector in canvas px (y grows downward). Pure-Dart stand-in for Flutter's `Offset`.
@immutable
final class Offset2 {
  /// Creates `(dx, dy)`.
  const Offset2(this.dx, this.dy);

  /// `(0, 0)`.
  static const Offset2 zero = Offset2(0, 0);

  /// Horizontal component.
  final double dx;

  /// Vertical component (down is positive).
  final double dy;

  /// Component-wise sum.
  Offset2 operator +(Offset2 o) => Offset2(dx + o.dx, dy + o.dy);

  /// Component-wise difference.
  Offset2 operator -(Offset2 o) => Offset2(dx - o.dx, dy - o.dy);

  /// Scaled by [f].
  Offset2 operator *(double f) => Offset2(dx * f, dy * f);

  /// Euclidean length.
  double get distance => math.sqrt(dx * dx + dy * dy);

  @override
  bool operator ==(Object other) => other is Offset2 && other.dx == dx && other.dy == dy;

  @override
  int get hashCode => Object.hash(dx, dy);

  @override
  String toString() => 'Offset2($dx, $dy)';
}

/// An axis-aligned rectangle `[left, right) × [top, bottom)` in canvas px.
@immutable
final class Rect2 {
  /// Creates a rectangle from its edges.
  const Rect2(this.left, this.top, this.right, this.bottom);

  /// Left edge.
  final double left;

  /// Top edge.
  final double top;

  /// Right edge.
  final double right;

  /// Bottom edge.
  final double bottom;

  /// `right − left`.
  double get width => right - left;

  /// `bottom − top`.
  double get height => bottom - top;

  /// Centre point.
  Offset2 get center => Offset2((left + right) / 2, (top + bottom) / 2);

  /// Whether [p] lies inside (edges included).
  bool contains(Offset2 p) => p.dx >= left && p.dx <= right && p.dy >= top && p.dy <= bottom;

  @override
  bool operator ==(Object other) =>
      other is Rect2 && other.left == left && other.top == top && other.right == right && other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);

  @override
  String toString() => 'Rect2($left, $top, $right, $bottom)';
}

/// The cosine and sine of [deg] degrees, exact (0, ±1) at multiples of 90°.
(double cos, double sin) cosSinDeg(double deg) {
  final r = deg % 360; // in [0, 360) for finite deg
  if (r == 0) return (1.0, 0.0);
  if (r == 90) return (0.0, 1.0);
  if (r == 180) return (-1.0, 0.0);
  if (r == 270) return (0.0, -1.0);
  final rad = deg * math.pi / 180;
  return (math.cos(rad), math.sin(rad));
}

/// A 2-D affine transform mapping `(x, y)` to `(a·x + c·y + tx, b·x + d·y + ty)` (column-vector
/// convention, y down). `A * B` applies `B` first.
@immutable
final class Affine2 {
  /// Creates the transform with the given coefficients.
  const Affine2(this.a, this.b, this.c, this.d, this.tx, this.ty);

  /// The identity.
  static const Affine2 identity = Affine2(1, 0, 0, 1, 0, 0);

  /// Translation by `(dx, dy)`.
  const Affine2.translation(double dx, double dy) : this(1, 0, 0, 1, dx, dy);

  /// Scale by `(sx, sy)` about the origin.
  const Affine2.scaling(double sx, double sy) : this(sx, 0, 0, sy, 0, 0);

  /// Rotation by [deg] degrees **clockwise on a y-down canvas** (counter-clockwise in y-up maths):
  /// `(1, 0)` rotated by 90° becomes `(0, 1)`. Exact at multiples of 90°.
  factory Affine2.rotationDeg(double deg) {
    final (cos, sin) = cosSinDeg(deg);
    return Affine2(cos, sin, -sin, cos, 0, 0);
  }

  /// x coefficient of x'.
  final double a;

  /// x coefficient of y'.
  final double b;

  /// y coefficient of x'.
  final double c;

  /// y coefficient of y'.
  final double d;

  /// x translation.
  final double tx;

  /// y translation.
  final double ty;

  /// `this ∘ other`: applies [other] first, then this.
  Affine2 operator *(Affine2 o) => Affine2(
        a * o.a + c * o.b,
        b * o.a + d * o.b,
        a * o.c + c * o.d,
        b * o.c + d * o.d,
        a * o.tx + c * o.ty + tx,
        b * o.tx + d * o.ty + ty,
      );

  /// Maps the point [p].
  Offset2 apply(Offset2 p) => Offset2(a * p.dx + c * p.dy + tx, b * p.dx + d * p.dy + ty);

  /// Maps the vector [v] (no translation).
  Offset2 applyVector(Offset2 v) => Offset2(a * v.dx + c * v.dy, b * v.dx + d * v.dy);

  /// `a·d − b·c`.
  double get determinant => a * d - b * c;

  /// The inverse transform, or null when the transform is singular (zero scale).
  Affine2? inverse() {
    final det = determinant;
    if (det == 0 || !det.isFinite) return null;
    final ia = d / det;
    final ib = -b / det;
    final ic = -c / det;
    final id = a / det;
    return Affine2(ia, ib, ic, id, -(ia * tx + ic * ty), -(ib * tx + id * ty));
  }

  /// Whether every coefficient is within [eps] of [other]'s.
  bool closeTo(Affine2 other, [double eps = 1e-9]) =>
      (a - other.a).abs() <= eps &&
      (b - other.b).abs() <= eps &&
      (c - other.c).abs() <= eps &&
      (d - other.d).abs() <= eps &&
      (tx - other.tx).abs() <= eps &&
      (ty - other.ty).abs() <= eps;

  @override
  bool operator ==(Object other) =>
      other is Affine2 &&
      other.a == a &&
      other.b == b &&
      other.c == c &&
      other.d == d &&
      other.tx == tx &&
      other.ty == ty;

  @override
  int get hashCode => Object.hash(a, b, c, d, tx, ty);

  @override
  String toString() => 'Affine2(a: $a, b: $b, c: $c, d: $d, tx: $tx, ty: $ty)';
}

// ---------------------------------------------------------------------------------------------
// Canvas conversions.
// ---------------------------------------------------------------------------------------------

/// Pixel geometry of a [CanvasSpec].
extension CanvasSpecGeometry on CanvasSpec {
  /// The canvas size in px.
  Size2 get sizePx => Size2(widthPx.toDouble(), heightPx.toDouble());

  /// Canvas px per text point: `min(W, H) / 1080`.
  double get pxPerPoint => pxPerPointOf(sizePx);
}

/// Canvas px per text point for a canvas of [canvas] px: `min(W, H) / 1080`.
double pxPerPointOf(Size2 canvas) => canvas.shortSide / textReferenceShortSidePx;

/// A text size in points converted to canvas px.
double pointsToPx(double points, Size2 canvas) => points * pxPerPointOf(canvas);

/// A canvas px length converted to text points.
double pxToPoints(double px, Size2 canvas) => px / pxPerPointOf(canvas);

/// The canvas px of a normalized [position] (canvas fractions, (0, 0) = centre):
/// `(W/2 + x·W, H/2 + y·H)`.
Offset2 positionToCanvas(Vec2 position, Size2 canvas) =>
    Offset2(canvas.width / 2 + position.x * canvas.width, canvas.height / 2 + position.y * canvas.height);

/// The normalized position (canvas fractions, (0, 0) = centre) of the canvas point [p]; the
/// inverse of [positionToCanvas].
Vec2 canvasToPosition(Offset2 p, Size2 canvas) =>
    Vec2((p.dx - canvas.width / 2) / canvas.width, (p.dy - canvas.height / 2) / canvas.height);

// ---------------------------------------------------------------------------------------------
// Base size and the placement matrix.
// ---------------------------------------------------------------------------------------------

/// The display-oriented size of a probed source (rotation already applied by the probe), or null
/// when the probe has no positive picture size (audio, unknown).
Size2? sourceDisplaySize(MediaProbe probe) {
  final w = probe.width;
  final h = probe.height;
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  return Size2(w.toDouble(), h.toDouble());
}

/// The size in canvas px of the [crop]ped, display-oriented [source] after [fit] into [canvas],
/// before the item transform (the plan layer's `base`, ARCH §11.2, §11.6 "Place"):
///
/// * the cropped size is `(source.w·(r − l), source.h·(b − t))`;
/// * `fit` scales it uniformly by `min(W/cw, H/ch)` (letterbox), `fill` by `max(…)` (cover);
/// * `stretch` returns the canvas size.
///
/// Throws [ArgumentError] when the source, the crop or the canvas has no positive area.
Size2 baseSize({required FitMode fit, CropRect crop = CropRect.full, required Size2 source, required Size2 canvas}) {
  if (!source.isPositive) throw ArgumentError.value(source, 'source', 'must have a positive area');
  if (!canvas.isPositive) throw ArgumentError.value(canvas, 'canvas', 'must have a positive area');
  final cw = source.width * (crop.right - crop.left);
  final ch = source.height * (crop.bottom - crop.top);
  if (!(cw > 0 && ch > 0)) throw ArgumentError.value(crop, 'crop', 'must keep a positive area');
  switch (fit) {
    case FitMode.stretch:
      return canvas;
    case FitMode.fit:
    case FitMode.fill:
      final sx = canvas.width / cw;
      final sy = canvas.height / ch;
      final s = fit == FitMode.fit ? (sx < sy ? sx : sy) : (sx > sy ? sx : sy);
      // The constrained side equals the canvas side exactly (no rounding drift).
      if (s == sx) return Size2(canvas.width, ch * s);
      return Size2(cw * s, canvas.height);
  }
}

/// The placement matrix of ARCH §11.6 "Place":
/// `M = T(center) · R(rotationDeg clockwise, y down) · S(s·(flipH ? −1 : 1), s·(flipV ? −1 : 1)) · T(−base.w/2, −base.h/2)`.
///
/// It maps base-local px (`(0, 0)` = top-left of the cropped, fitted source before flips) to canvas
/// px. The Metal and GLSL kernels, the Dart reference renderer and [boxAt] all use this matrix.
Affine2 placementMatrix({
  required Offset2 center,
  required Size2 base,
  double scale = 1,
  double rotationDeg = 0,
  bool flipH = false,
  bool flipV = false,
}) {
  final (cos, sin) = cosSinDeg(rotationDeg);
  final sx = flipH ? -scale : scale;
  final sy = flipV ? -scale : scale;
  final a = cos * sx;
  final b = sin * sx;
  final c = -sin * sy;
  final d = cos * sy;
  final hw = base.width / 2;
  final hh = base.height / 2;
  return Affine2(a, b, c, d, center.dx - (a * hw + c * hh), center.dy - (b * hw + d * hh));
}

/// [placementMatrix] of a plan layer's `xf` and `base` on a canvas of [canvas] px (a null centre
/// means the canvas centre, ARCH §11.2 defaults).
Affine2 planPlacementMatrix(PlanTransform xf, PlanSize base, Size2 canvas) => placementMatrix(
      center: Offset2(xf.cx ?? canvas.width / 2, xf.cy ?? canvas.height / 2),
      base: Size2(base.w, base.h),
      scale: xf.s,
      rotationDeg: xf.r,
      flipH: xf.fx,
      flipV: xf.fy,
    );

// ---------------------------------------------------------------------------------------------
// Item boxes.
// ---------------------------------------------------------------------------------------------

