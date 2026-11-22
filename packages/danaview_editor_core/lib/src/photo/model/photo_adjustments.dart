// OWNER: VED-02
//
// The global adjustment groups of a `.dnphoto` recipe (ARCH v1.2 §5.7): tone, colour, the 8-band
// HSL mixer, curves, geometry, the creative LUT and effects, with the value ranges the codec clamps
// to on decode ([PhotoRanges]). The pixel maths lives with the tickets that render them (tone and
// grain VED-06, HSL VED-07, curves VED-08, geometry VED-09); these are plain immutable values.
//
// Every group carries `extra`, the unknown keys of its JSON object, so a recipe written by a newer
// build survives a round trip through this one (ARCH v1.2 §5.7).

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'photo_json.dart';

/// A closed value range with its default (the identity of the adjustment).
@immutable
final class PhotoRange {
  /// Creates a range; [defaultValue] lies inside it.
  const PhotoRange(this.min, this.max, this.defaultValue);

  /// Smallest allowed value.
  final double min;

  /// Largest allowed value.
  final double max;

  /// The identity value (omitted from the JSON).
  final double defaultValue;

  /// [value] clamped into the range; a non-finite value becomes [defaultValue].
  double clamp(double value) => value.isFinite ? value.clamp(min, max).toDouble() : defaultValue;

  /// Whether [value] is finite and inside the range.
  bool contains(double value) => value.isFinite && value >= min && value <= max;

  @override
  String toString() => 'PhotoRange($min…$max, default $defaultValue)';
}

/// The ranges of every recipe value (VED plan §4, BUILD_PLAN v1.2 VED-06…VED-10).
abstract final class PhotoRanges {
  /// Exposure in EV (±5, 0.01 steps in the UI).
  static const PhotoRange exposure = PhotoRange(-5, 5, 0);

  /// Contrast factor around mid grey (the v1.1 grade's 0.5–2.0).
  static const PhotoRange contrast = PhotoRange(0.5, 2, 1);

  /// Highlights, shadows, whites, blacks, clarity, texture and dehaze.
  static const PhotoRange toneSigned = PhotoRange(-1, 1, 0);

  /// White-balance temperature in kelvin (6500 K = neutral, no shift).
  static const PhotoRange temperature = PhotoRange(2000, 12000, 6500);

  /// White-balance tint, green (−) to magenta (+).
  static const PhotoRange tint = PhotoRange(-100, 100, 0);

  /// Vibrance and saturation factors.
  static const PhotoRange saturationFactor = PhotoRange(0, 2, 1);

  /// HSL band hue shift in degrees.
  static const PhotoRange hslHue = PhotoRange(-100, 100, 0);

  /// HSL band saturation and luminance.
  static const PhotoRange hslAmount = PhotoRange(-100, 100, 0);

  /// Curve point coordinates.
  static const PhotoRange unit = PhotoRange(0, 1, 0);

  /// Straighten angle in degrees.
  static const PhotoRange straighten = PhotoRange(-45, 45, 0);

  /// Horizontal and vertical keystone.
  static const PhotoRange keystone = PhotoRange(-1, 1, 0);

  /// LUT amount.
  static const PhotoRange lutAmount = PhotoRange(0, 1, 1);

  /// Vignette (− darkens, + lightens the edges).
  static const PhotoRange vignette = PhotoRange(-1, 1, 0);

  /// Grain amount.
  static const PhotoRange grainAmount = PhotoRange(0, 1, 0);

  /// Grain size.
  static const PhotoRange grainSize = PhotoRange(0, 1, 0.5);

  /// Mask feather.
  static const PhotoRange feather = PhotoRange(0, 1, 0);

  /// Local exposure in EV.
  static const PhotoRange localExposure = PhotoRange(-4, 4, 0);

  /// Local contrast, saturation and sharpness.
  static const PhotoRange localSigned = PhotoRange(-1, 1, 0);

  /// Local warmth as a temperature offset in kelvin.
  static const PhotoRange localTemperature = PhotoRange(-3000, 3000, 0);

  /// Export quality.
  static const PhotoRange exportQuality = PhotoRange(0.1, 1, 0.9);

  /// Most points per curve (VED-08).
  static const int maxCurvePoints = 8;

  /// Smallest crop width or height, as a fraction of the source.
  static const double minCropSize = 0.01;
}

/// Global tone (VED-06): `{"exp","con","hi","sh","wh","bl","clar","tex","dehaze"}`.
@immutable
final class ToneAdjustments {
  /// Creates tone values (defaults are the identity).
  const ToneAdjustments({
    this.exposure = 0,
    this.contrast = 1,
    this.highlights = 0,
    this.shadows = 0,
    this.whites = 0,
    this.blacks = 0,
    this.clarity = 0,
    this.texture = 0,
    this.dehaze = 0,
    this.extra = emptyPhotoJson,
  });

  /// The identity.
  static const ToneAdjustments identity = ToneAdjustments();

  /// Exposure in EV ([PhotoRanges.exposure]).
  final double exposure;

  /// Contrast factor ([PhotoRanges.contrast]).
  final double contrast;

  /// Highlight recovery ([PhotoRanges.toneSigned]).
  final double highlights;

  /// Shadow lift ([PhotoRanges.toneSigned]).
  final double shadows;

  /// White point ([PhotoRanges.toneSigned]).
  final double whites;

  /// Black point ([PhotoRanges.toneSigned]).
  final double blacks;

  /// Clarity ([PhotoRanges.toneSigned]).
  final double clarity;

  /// Texture ([PhotoRanges.toneSigned]).
  final double texture;

  /// Dehaze ([PhotoRanges.toneSigned]).
  final double dehaze;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether every value is the identity and nothing unknown is kept.
  bool get isIdentity => this == identity;

  /// A copy with the given fields replaced.
  ToneAdjustments copyWith({
    double? exposure,
    double? contrast,
    double? highlights,
    double? shadows,
    double? whites,
    double? blacks,
    double? clarity,
    double? texture,
    double? dehaze,
    PhotoJson? extra,
  }) =>
      ToneAdjustments(
        exposure: exposure ?? this.exposure,
        contrast: contrast ?? this.contrast,
        highlights: highlights ?? this.highlights,
        shadows: shadows ?? this.shadows,
        whites: whites ?? this.whites,
        blacks: blacks ?? this.blacks,
        clarity: clarity ?? this.clarity,
        texture: texture ?? this.texture,
        dehaze: dehaze ?? this.dehaze,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is ToneAdjustments &&
      other.exposure == exposure &&
      other.contrast == contrast &&
      other.highlights == highlights &&
      other.shadows == shadows &&
      other.whites == whites &&
      other.blacks == blacks &&
      other.clarity == clarity &&
      other.texture == texture &&
      other.dehaze == dehaze &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode =>
      Object.hash(exposure, contrast, highlights, shadows, whites, blacks, clarity, texture, dehaze, photoJsonHash(extra));

  @override
  String toString() => 'ToneAdjustments(exp $exposure, con $contrast, hi $highlights, sh $shadows, '
      'wh $whites, bl $blacks, clar $clarity, tex $texture, dehaze $dehaze)';
}

/// Global colour (VED-06): `{"temp","tint","vib","sat"}`.
@immutable
final class ColorAdjustments {
  /// Creates colour values (defaults are the identity).
  const ColorAdjustments({
    this.temperature = 6500,
    this.tint = 0,
    this.vibrance = 1,
    this.saturation = 1,
    this.extra = emptyPhotoJson,
  });

  /// The identity.
  static const ColorAdjustments identity = ColorAdjustments();

  /// Temperature in kelvin ([PhotoRanges.temperature]; 6500 = neutral).
  final double temperature;

  /// Tint ([PhotoRanges.tint]).
  final double tint;

  /// Vibrance factor ([PhotoRanges.saturationFactor]).
  final double vibrance;

  /// Saturation factor ([PhotoRanges.saturationFactor]).
  final double saturation;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether every value is the identity and nothing unknown is kept.
  bool get isIdentity => this == identity;

  /// A copy with the given fields replaced.
  ColorAdjustments copyWith({double? temperature, double? tint, double? vibrance, double? saturation, PhotoJson? extra}) =>
      ColorAdjustments(
        temperature: temperature ?? this.temperature,
        tint: tint ?? this.tint,
        vibrance: vibrance ?? this.vibrance,
        saturation: saturation ?? this.saturation,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is ColorAdjustments &&
      other.temperature == temperature &&
      other.tint == tint &&
      other.vibrance == vibrance &&
      other.saturation == saturation &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(temperature, tint, vibrance, saturation, photoJsonHash(extra));

  @override
  String toString() => 'ColorAdjustments(temp $temperature, tint $tint, vib $vibrance, sat $saturation)';
}

/// The eight bands of the HSL mixer (VED-07), in JSON and UI order.
enum HslBand {
  /// Red.
  red,

  /// Orange.
  orange,

  /// Yellow.
  yellow,

  /// Green.
  green,

  /// Aqua.
  aqua,

  /// Blue.
  blue,

  /// Purple.
  purple,

  /// Magenta.
  magenta,
}

/// One band's shift: `{"h","s","l"}`.
@immutable
final class HslShift {
  /// Creates a shift (zeros are the identity).
  const HslShift({this.hue = 0, this.saturation = 0, this.luminance = 0, this.extra = emptyPhotoJson});

  /// The identity.
  static const HslShift identity = HslShift();

  /// Hue shift in degrees ([PhotoRanges.hslHue]).
  final double hue;

  /// Saturation ([PhotoRanges.hslAmount]).
  final double saturation;

  /// Luminance ([PhotoRanges.hslAmount]).
  final double luminance;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether this is the identity and nothing unknown is kept.
  bool get isIdentity => this == identity;

  /// A copy with the given fields replaced.
  HslShift copyWith({double? hue, double? saturation, double? luminance, PhotoJson? extra}) => HslShift(
        hue: hue ?? this.hue,
        saturation: saturation ?? this.saturation,
        luminance: luminance ?? this.luminance,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is HslShift &&
      other.hue == hue &&
      other.saturation == saturation &&
      other.luminance == luminance &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(hue, saturation, luminance, photoJsonHash(extra));

  @override
  String toString() => 'HslShift(h $hue, s $saturation, l $luminance)';
}

/// The HSL mixer: a shift per band; bands at the identity are absent.
@immutable
final class HslMixer {
  /// Creates a mixer; identity shifts are dropped.
  HslMixer({Map<HslBand, HslShift> bands = const {}, this.extra = emptyPhotoJson})
      : bands = Map.unmodifiable({
          for (final b in HslBand.values)
            if (bands[b] != null && !bands[b]!.isIdentity) b: bands[b]!,
        });

  /// The identity.
  static final HslMixer identity = HslMixer();

  /// Non-identity shifts, in [HslBand] order.
  final Map<HslBand, HslShift> bands;

  /// Unknown keys (bands this build does not know), kept on round trip.
  final PhotoJson extra;

  /// The shift of [band] (the identity when absent).
  HslShift operator [](HslBand band) => bands[band] ?? HslShift.identity;

  /// A copy with [band] set to [shift].
  HslMixer withBand(HslBand band, HslShift shift) => HslMixer(bands: {...bands, band: shift}, extra: extra);

  /// Whether every band is the identity and nothing unknown is kept.
  bool get isIdentity => bands.isEmpty && extra.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is HslMixer && const MapEquality<HslBand, HslShift>().equals(other.bands, bands) && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(const MapEquality<HslBand, HslShift>().hash(bands), photoJsonHash(extra));

  @override
  String toString() => 'HslMixer(${bands.keys.map((b) => b.name).join(', ')})';
}

/// One curve control point in [0, 1]².
@immutable
final class CurvePoint {
  /// Creates a point.
  const CurvePoint(this.x, this.y);

  /// Input.
  final double x;

  /// Output.
  final double y;

  @override
  bool operator ==(Object other) => other is CurvePoint && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'CurvePoint($x, $y)';
}

/// Tone curves (VED-08): `{"rgb","r","g","b"}`, each up to [PhotoRanges.maxCurvePoints] points
/// with strictly increasing x; an empty list is the identity curve.
@immutable
final class PhotoCurves {
  /// Creates curves.
  PhotoCurves({
    List<CurvePoint> rgb = const [],
    List<CurvePoint> red = const [],
    List<CurvePoint> green = const [],
    List<CurvePoint> blue = const [],
    this.extra = emptyPhotoJson,
  })  : rgb = List.unmodifiable(rgb),
        red = List.unmodifiable(red),
        green = List.unmodifiable(green),
        blue = List.unmodifiable(blue);

  /// The identity.
  static final PhotoCurves identity = PhotoCurves();

  /// Master curve.
  final List<CurvePoint> rgb;

  /// Red channel curve.
  final List<CurvePoint> red;

  /// Green channel curve.
  final List<CurvePoint> green;

  /// Blue channel curve.
  final List<CurvePoint> blue;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether every curve is the identity and nothing unknown is kept.
  bool get isIdentity => rgb.isEmpty && red.isEmpty && green.isEmpty && blue.isEmpty && extra.isEmpty;

  /// A copy with the given curves replaced.
  PhotoCurves copyWith({List<CurvePoint>? rgb, List<CurvePoint>? red, List<CurvePoint>? green, List<CurvePoint>? blue, PhotoJson? extra}) =>
      PhotoCurves(
        rgb: rgb ?? this.rgb,
        red: red ?? this.red,
        green: green ?? this.green,
        blue: blue ?? this.blue,
        extra: extra ?? this.extra,
      );

  static const ListEquality<CurvePoint> _eq = ListEquality<CurvePoint>();

  @override
  bool operator ==(Object other) =>
      other is PhotoCurves &&
      _eq.equals(other.rgb, rgb) &&
      _eq.equals(other.red, red) &&
      _eq.equals(other.green, green) &&
      _eq.equals(other.blue, blue) &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(_eq.hash(rgb), _eq.hash(red), _eq.hash(green), _eq.hash(blue), photoJsonHash(extra));

  @override
  String toString() => 'PhotoCurves(rgb ${rgb.length}, r ${red.length}, g ${green.length}, b ${blue.length})';
}

/// Crop aspect presets (VED-09). [jsonName] is the stored string.
enum PhotoAspect {
  /// The source's own aspect (the default).
  original('original'),

  /// Unconstrained.
  free('free'),

  /// 1:1.
  square('1:1'),

  /// 4:5.
  portrait4x5('4:5'),

  /// 9:16.
  portrait9x16('9:16'),

  /// 16:9.
  landscape16x9('16:9'),

  /// 3:2.
  landscape3x2('3:2'),

  /// 4:3.
  landscape4x3('4:3'),

  /// 2.39:1 (anamorphic).
  cinema239('2.39:1');

  const PhotoAspect(this.jsonName);

  /// The stored string.
  final String jsonName;

  /// The aspect stored as [name], or null when unknown.
  static PhotoAspect? fromJsonName(String name) {
    for (final a in values) {
      if (a.jsonName == name) return a;
    }
    return null;
  }
}

/// A crop rectangle in normalized source coordinates (after orientation, before keystone).
@immutable
final class PhotoCrop {
  /// Creates a rectangle from its left, top, width and height.
  const PhotoCrop(this.x, this.y, this.width, this.height);

  /// The whole source.
  static const PhotoCrop full = PhotoCrop(0, 0, 1, 1);

  /// Left edge.
  final double x;

  /// Top edge.
  final double y;

  /// Width.
  final double width;

  /// Height.
  final double height;

  @override
  bool operator ==(Object other) => other is PhotoCrop && other.x == x && other.y == y && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);

  @override
  String toString() => 'PhotoCrop($x, $y, $width × $height)';
}

/// Geometry (VED-09): `{"crop","aspect","rot90","straighten","keyH","keyV","flipH","flipV"}`.
@immutable
final class PhotoGeometry {
  /// Creates geometry (defaults are the identity).
  const PhotoGeometry({
    this.crop = PhotoCrop.full,
    this.aspect = PhotoAspect.original,
    this.quarterTurns = 0,
    this.straighten = 0,
    this.keystoneH = 0,
    this.keystoneV = 0,
    this.flipH = false,
    this.flipV = false,
    this.extra = emptyPhotoJson,
  });

  /// The identity.
  static const PhotoGeometry identity = PhotoGeometry();

  /// Crop rectangle.
  final PhotoCrop crop;

  /// Aspect preset the crop is locked to.
  final PhotoAspect aspect;

  /// Clockwise 90° turns, 0–3 (`rot90`).
  final int quarterTurns;

  /// Straighten angle in degrees ([PhotoRanges.straighten]).
  final double straighten;

  /// Horizontal keystone ([PhotoRanges.keystone]).
  final double keystoneH;

  /// Vertical keystone ([PhotoRanges.keystone]).
  final double keystoneV;

  /// Mirror horizontally.
  final bool flipH;

  /// Mirror vertically.
  final bool flipV;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether this is the identity and nothing unknown is kept.
  bool get isIdentity => this == identity;

  /// A copy with the given fields replaced.
  PhotoGeometry copyWith({
    PhotoCrop? crop,
    PhotoAspect? aspect,
    int? quarterTurns,
    double? straighten,
    double? keystoneH,
    double? keystoneV,
    bool? flipH,
    bool? flipV,
    PhotoJson? extra,
  }) =>
      PhotoGeometry(
        crop: crop ?? this.crop,
        aspect: aspect ?? this.aspect,
        quarterTurns: quarterTurns ?? this.quarterTurns,
        straighten: straighten ?? this.straighten,
        keystoneH: keystoneH ?? this.keystoneH,
        keystoneV: keystoneV ?? this.keystoneV,
        flipH: flipH ?? this.flipH,
        flipV: flipV ?? this.flipV,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is PhotoGeometry &&
      other.crop == crop &&
      other.aspect == aspect &&
      other.quarterTurns == quarterTurns &&
      other.straighten == straighten &&
      other.keystoneH == keystoneH &&
      other.keystoneV == keystoneV &&
      other.flipH == flipH &&
      other.flipV == flipV &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(crop, aspect, quarterTurns, straighten, keystoneH, keystoneV, flipH, flipV, photoJsonHash(extra));

  @override
  String toString() => 'PhotoGeometry($crop, ${aspect.jsonName}, turns $quarterTurns, straighten $straighten, '
      'key $keystoneH/$keystoneV, flip $flipH/$flipV)';
}

/// The creative LUT: `{"id","amt"}` (a bundled look id or an imported LUT's id).
@immutable
final class PhotoLut {
  /// Creates a LUT reference.
  const PhotoLut(this.id, {this.amount = 1, this.extra = emptyPhotoJson});

  /// The look id (never a path).
  final String id;

  /// Blend amount ([PhotoRanges.lutAmount]).
  final double amount;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// A copy with the given fields replaced.
  PhotoLut copyWith({String? id, double? amount, PhotoJson? extra}) =>
      PhotoLut(id ?? this.id, amount: amount ?? this.amount, extra: extra ?? this.extra);

  @override
  bool operator ==(Object other) =>
      other is PhotoLut && other.id == id && other.amount == amount && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(id, amount, photoJsonHash(extra));

  @override
  String toString() => 'PhotoLut($id, $amount)';
}

/// Film grain: `{"amt","size","seed"}` (seeded so renders are deterministic, VED-06).
@immutable
final class GrainSpec {
  /// Creates grain values (amount 0 = no grain).
  const GrainSpec({this.amount = 0, this.size = 0.5, this.seed = 0, this.extra = emptyPhotoJson});

  /// No grain.
  static const GrainSpec none = GrainSpec();

  /// Amount ([PhotoRanges.grainAmount]).
  final double amount;

  /// Size ([PhotoRanges.grainSize]).
  final double size;

  /// Noise seed (a non-negative integer).
  final int seed;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// A copy with the given fields replaced.
  GrainSpec copyWith({double? amount, double? size, int? seed, PhotoJson? extra}) =>
      GrainSpec(amount: amount ?? this.amount, size: size ?? this.size, seed: seed ?? this.seed, extra: extra ?? this.extra);

  @override
  bool operator ==(Object other) =>
      other is GrainSpec && other.amount == amount && other.size == size && other.seed == seed && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(amount, size, seed, photoJsonHash(extra));

  @override
  String toString() => 'GrainSpec($amount, size $size, seed $seed)';
}

/// Effects: `{"vig","grain"}`.
@immutable
final class PhotoFx {
  /// Creates effects (defaults are none).
  const PhotoFx({this.vignette = 0, this.grain = GrainSpec.none, this.extra = emptyPhotoJson});

  /// No effects.
  static const PhotoFx none = PhotoFx();

  /// Vignette ([PhotoRanges.vignette]).
  final double vignette;

  /// Grain.
  final GrainSpec grain;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// Whether there is no effect and nothing unknown is kept.
  bool get isNone => this == none;

  /// A copy with the given fields replaced.
  PhotoFx copyWith({double? vignette, GrainSpec? grain, PhotoJson? extra}) =>
      PhotoFx(vignette: vignette ?? this.vignette, grain: grain ?? this.grain, extra: extra ?? this.extra);

  @override
  bool operator ==(Object other) =>
      other is PhotoFx && other.vignette == vignette && other.grain == grain && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(vignette, grain, photoJsonHash(extra));

  @override
  String toString() => 'PhotoFx(vig $vignette, $grain)';
}
