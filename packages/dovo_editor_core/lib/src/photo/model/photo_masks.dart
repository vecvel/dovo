// OWNER: VED-02
//
// Selective masks and local adjustments of a `.dvphoto` recipe (ARCH v1.2 §5.7, V2-311): up to
// [maxPhotoMasks] masks, each `{"id","t","g","feather","inv","op","adj"}`. Linear, radial and
// luminance masks are analytic (evaluated in the plan); brush masks store vector strokes that
// VED-10 rasterizes deterministically at plan compile time. Coordinates are normalized to the
// cropped output. A mask type written by a newer app is kept verbatim ([UnknownMaskShape]) and
// ignored by renderers.

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'photo_adjustments.dart';
import 'photo_json.dart';

/// Most masks a recipe keeps (VED-10).
const int maxPhotoMasks = 8;

/// The shape of a mask (the `t` and `g` keys).
@immutable
sealed class PhotoMaskShape {
  const PhotoMaskShape({this.extra = emptyPhotoJson});

  /// Unknown keys of the `g` object, kept on round trip.
  final PhotoJson extra;

  /// The `t` value.
  String get type;
}

/// A linear gradient: full strength at `(x0, y0)`, none at `(x1, y1)`.
final class LinearMaskShape extends PhotoMaskShape {
  /// Creates the gradient.
  const LinearMaskShape({required this.x0, required this.y0, required this.x1, required this.y1, super.extra});

  /// `t` value.
  static const String typeName = 'linear';

  /// Start x.
  final double x0;

  /// Start y.
  final double y0;

  /// End x.
  final double x1;

  /// End y.
  final double y1;

  @override
  String get type => typeName;

  @override
  bool operator ==(Object other) =>
      other is LinearMaskShape && other.x0 == x0 && other.y0 == y0 && other.x1 == x1 && other.y1 == y1 && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(typeName, x0, y0, x1, y1, photoJsonHash(extra));

  @override
  String toString() => 'LinearMaskShape(($x0, $y0) → ($x1, $y1))';
}

/// A radial (elliptical) mask centred at `(cx, cy)` with radii `rx`, `ry`, rotated by `a` degrees.
final class RadialMaskShape extends PhotoMaskShape {
  /// Creates the ellipse.
  const RadialMaskShape({required this.cx, required this.cy, required this.rx, required this.ry, this.angle = 0, super.extra});

  /// `t` value.
  static const String typeName = 'radial';

  /// Centre x.
  final double cx;

  /// Centre y.
  final double cy;

  /// Horizontal radius (> 0).
  final double rx;

  /// Vertical radius (> 0).
  final double ry;

  /// Rotation in degrees.
  final double angle;

  @override
  String get type => typeName;

  @override
  bool operator ==(Object other) =>
      other is RadialMaskShape &&
      other.cx == cx &&
      other.cy == cy &&
      other.rx == rx &&
      other.ry == ry &&
      other.angle == angle &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(typeName, cx, cy, rx, ry, angle, photoJsonHash(extra));

  @override
  String toString() => 'RadialMaskShape(($cx, $cy), $rx × $ry, $angle°)';
}

/// A luminance range mask: full strength for luma in [lo, hi], softened by `soft` outside.
final class LuminanceMaskShape extends PhotoMaskShape {
  /// Creates the range.
  const LuminanceMaskShape({required this.lo, required this.hi, this.soft = 0, super.extra});

  /// `t` value.
  static const String typeName = 'luminance';

  /// Lower luma bound, 0–1.
  final double lo;

  /// Upper luma bound, 0–1, ≥ [lo].
  final double hi;

  /// Softness, 0–1.
  final double soft;

  @override
  String get type => typeName;

  @override
  bool operator ==(Object other) =>
      other is LuminanceMaskShape && other.lo == lo && other.hi == hi && other.soft == soft && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(typeName, lo, hi, soft, photoJsonHash(extra));

  @override
  String toString() => 'LuminanceMaskShape($lo…$hi, soft $soft)';
}

/// One brush stroke: `{"points":[[x,y],…],"radius","hardness","erase"}`.
@immutable
final class BrushStroke {
  /// Creates a stroke.
  BrushStroke({required List<CurvePoint> points, required this.radius, this.hardness = 0.5, this.erase = false, this.extra = emptyPhotoJson})
      : points = List.unmodifiable(points);

  /// The path, normalized coordinates (stored as `[x, y]` pairs).
  final List<CurvePoint> points;

  /// Brush radius as a fraction of the output's long side (> 0, ≤ 1).
  final double radius;

  /// Edge hardness, 0–1.
  final double hardness;

  /// Whether the stroke removes from the mask.
  final bool erase;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  @override
  bool operator ==(Object other) =>
      other is BrushStroke &&
      const ListEquality<CurvePoint>().equals(other.points, points) &&
      other.radius == radius &&
      other.hardness == hardness &&
      other.erase == erase &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(const ListEquality<CurvePoint>().hash(points), radius, hardness, erase, photoJsonHash(extra));

  @override
  String toString() => 'BrushStroke(${points.length} points, r $radius, hard $hardness${erase ? ', erase' : ''})';
}

/// A brush mask: `{"strokes":[…]}`.
final class BrushMaskShape extends PhotoMaskShape {
  /// Creates the brush mask.
  BrushMaskShape({List<BrushStroke> strokes = const [], super.extra}) : strokes = List.unmodifiable(strokes);

  /// `t` value.
  static const String typeName = 'brush';

  /// Strokes in painting order.
  final List<BrushStroke> strokes;

  @override
  String get type => typeName;

  @override
  bool operator ==(Object other) =>
      other is BrushMaskShape && const ListEquality<BrushStroke>().equals(other.strokes, strokes) && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(typeName, const ListEquality<BrushStroke>().hash(strokes), photoJsonHash(extra));

  @override
  String toString() => 'BrushMaskShape(${strokes.length} strokes)';
}

/// A mask type this build does not know, kept verbatim (renderers skip it).
final class UnknownMaskShape extends PhotoMaskShape {
  /// Creates the shape from its `t` value and the raw `g` value.
  UnknownMaskShape(this.type, Object? geometry) : geometry = frozenPhotoJsonValue(geometry);

  @override
  final String type;

  /// The `g` value exactly as read.
  final Object? geometry;

  @override
  bool operator ==(Object other) => other is UnknownMaskShape && other.type == type && photoJsonEquality.equals(other.geometry, geometry);

  @override
  int get hashCode => Object.hash(type, photoJsonHash(geometry));

  @override
  String toString() => 'UnknownMaskShape($type)';
}

/// How a mask combines with the masks before it.
enum PhotoMaskOp {
  /// Adds its area (the default).
  add,

  /// Subtracts its area.
  subtract,
}

/// Per-mask adjustments (ARCH v1.2 §6.2 step 9): `{"exp","con","temp","sat","sharp"}`.
@immutable
final class LocalAdjustments {
  /// Creates local values (zeros are the identity).
  const LocalAdjustments({
    this.exposure = 0,
    this.contrast = 0,
    this.temperature = 0,
    this.saturation = 0,
    this.sharpness = 0,
    this.extra = emptyPhotoJson,
  });

  /// The identity.
  static const LocalAdjustments identity = LocalAdjustments();

  /// Exposure in EV ([PhotoRanges.localExposure]).
  final double exposure;

  /// Contrast ([PhotoRanges.localSigned]).
  final double contrast;

  /// Warmth as a kelvin offset ([PhotoRanges.localTemperature]).
  final double temperature;

  /// Saturation ([PhotoRanges.localSigned]).
  final double saturation;

  /// Sharpness ([PhotoRanges.localSigned]).
  final double sharpness;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// A copy with the given fields replaced.
  LocalAdjustments copyWith({double? exposure, double? contrast, double? temperature, double? saturation, double? sharpness, PhotoJson? extra}) =>
      LocalAdjustments(
        exposure: exposure ?? this.exposure,
        contrast: contrast ?? this.contrast,
        temperature: temperature ?? this.temperature,
        saturation: saturation ?? this.saturation,
        sharpness: sharpness ?? this.sharpness,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is LocalAdjustments &&
      other.exposure == exposure &&
      other.contrast == contrast &&
      other.temperature == temperature &&
      other.saturation == saturation &&
      other.sharpness == sharpness &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(exposure, contrast, temperature, saturation, sharpness, photoJsonHash(extra));

  @override
  String toString() => 'LocalAdjustments(exp $exposure, con $contrast, temp $temperature, sat $saturation, sharp $sharpness)';
}

/// One selective mask with its adjustments.
@immutable
final class PhotoMask {
  /// Creates a mask.
  const PhotoMask({
    required this.id,
    required this.shape,
    this.feather = 0,
    this.invert = false,
    this.op = PhotoMaskOp.add,
    this.adjustments = LocalAdjustments.identity,
    this.extra = emptyPhotoJson,
  });

  /// `mk_…`, unique within the recipe.
  final String id;

  /// Shape and geometry.
  final PhotoMaskShape shape;

  /// Feather ([PhotoRanges.feather]).
  final double feather;

  /// Whether the selection is inverted.
  final bool invert;

  /// Combination with earlier masks.
  final PhotoMaskOp op;

  /// What the mask changes.
  final LocalAdjustments adjustments;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// A copy with the given fields replaced.
  PhotoMask copyWith({
    String? id,
    PhotoMaskShape? shape,
    double? feather,
    bool? invert,
    PhotoMaskOp? op,
    LocalAdjustments? adjustments,
    PhotoJson? extra,
  }) =>
      PhotoMask(
        id: id ?? this.id,
        shape: shape ?? this.shape,
        feather: feather ?? this.feather,
        invert: invert ?? this.invert,
        op: op ?? this.op,
        adjustments: adjustments ?? this.adjustments,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is PhotoMask &&
      other.id == id &&
      other.shape == shape &&
      other.feather == feather &&
      other.invert == invert &&
      other.op == op &&
      other.adjustments == adjustments &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(id, shape, feather, invert, op, adjustments, photoJsonHash(extra));

  @override
  String toString() => 'PhotoMask($id, ${shape.type}, feather $feather${invert ? ', inverted' : ''}, ${op.name})';
}
