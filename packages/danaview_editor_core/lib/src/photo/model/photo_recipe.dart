// OWNER: VED-02
//
// `PhotoRecipe`, the immutable body of a `.dnphoto` file (ARCH v1.2 §5.7, V2-10): the source
// reference and every non-destructive edit of one still photo. The original is never written
// (G-R3); rendering a recipe is VED-03's still plan. The same body without `id`, `source` and
// `export` is the `ph` field of an image clip in `.dnproj` schema 2 (VED-15).
//
// Typed later by their tickets and kept verbatim here: `overlays` (text, stickers, borders; VED-11
// over the v1.1 text model) and `beauty` (`BeautyEffectSpec`, VED-15). Values are clamped into
// [PhotoRanges] by the codec on decode, not by the constructors (editing code clamps its input).

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'photo_adjustments.dart';
import 'photo_ids.dart';
import 'photo_json.dart';
import 'photo_masks.dart';
import 'photo_source.dart';

const Object _keep = Object();

/// One overlay (text, sticker, date stamp, border, frame): the JSON object as stored, with its
/// `t` tag. VED-11 decodes [spec] into the v1.1 text model and its sticker types.
@immutable
final class PhotoOverlay {
  /// Creates an overlay from its JSON object (must carry a string `t`).
  PhotoOverlay(Map<String, Object?> spec) : spec = frozenPhotoJson(spec) {
    if (this.spec['t'] is! String) throw ArgumentError.value(spec, 'spec', 'overlay without a "t" tag');
  }

  /// The JSON object, deep unmodifiable.
  final PhotoJson spec;

  /// The overlay kind (`t`).
  String get type => spec['t']! as String;

  @override
  bool operator ==(Object other) => other is PhotoOverlay && photoJsonEquality.equals(other.spec, spec);

  @override
  int get hashCode => photoJsonHash(spec);

  @override
  String toString() => 'PhotoOverlay($type)';
}

/// Still export file formats (VED-29; WebP only where an encoder exists, V2-V14).
enum PhotoExportFormat {
  /// JPEG (the default).
  jpeg,

  /// HEIC.
  heic,

  /// PNG.
  png,

  /// WebP.
  webp,
}

/// What export does with EXIF/IPTC/XMP (VED-13, V2-314).
enum PhotoMetadataMode {
  /// Keep metadata, orientation reset, dimensions updated (the default).
  keep,

  /// Strip all metadata.
  strip,

  /// Keep metadata except location.
  noLocation,
}

/// The recipe's remembered export settings: `{"fmt","q","maxLong","meta"}`.
@immutable
final class PhotoExportDefaults {
  /// Creates export defaults.
  const PhotoExportDefaults({
    this.format = PhotoExportFormat.jpeg,
    this.quality = 0.9,
    this.maxLongSide,
    this.metadata = PhotoMetadataMode.keep,
    this.extra = emptyPhotoJson,
  });

  /// The defaults.
  static const PhotoExportDefaults standard = PhotoExportDefaults();

  /// File format.
  final PhotoExportFormat format;

  /// Encoder quality ([PhotoRanges.exportQuality]).
  final double quality;

  /// Longest output side in pixels, or null for full resolution.
  final int? maxLongSide;

  /// Metadata handling.
  final PhotoMetadataMode metadata;

  /// Unknown keys, kept on round trip.
  final PhotoJson extra;

  /// A copy with the given fields replaced (pass null [maxLongSide] explicitly to clear it).
  PhotoExportDefaults copyWith({
    PhotoExportFormat? format,
    double? quality,
    Object? maxLongSide = _keep,
    PhotoMetadataMode? metadata,
    PhotoJson? extra,
  }) =>
      PhotoExportDefaults(
        format: format ?? this.format,
        quality: quality ?? this.quality,
        maxLongSide: identical(maxLongSide, _keep) ? this.maxLongSide : maxLongSide as int?,
        metadata: metadata ?? this.metadata,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is PhotoExportDefaults &&
      other.format == format &&
      other.quality == quality &&
      other.maxLongSide == maxLongSide &&
      other.metadata == metadata &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(format, quality, maxLongSide, metadata, photoJsonHash(extra));

  @override
  String toString() => 'PhotoExportDefaults(${format.name}, q $quality, max $maxLongSide, ${metadata.name})';
}

/// The non-destructive edit of one still photo (see the file header).
@immutable
final class PhotoRecipe {
  /// Creates a recipe.
  PhotoRecipe({
    required this.id,
    required this.source,
    this.tone = ToneAdjustments.identity,
    this.color = ColorAdjustments.identity,
    HslMixer? hsl,
    PhotoCurves? curves,
    this.geometry = PhotoGeometry.identity,
    List<PhotoMask> masks = const [],
    this.lut,
    this.fx = PhotoFx.none,
    List<PhotoOverlay> overlays = const [],
    Map<String, Object?>? beauty,
    this.export = PhotoExportDefaults.standard,
    this.presetRef,
    PhotoJson extra = emptyPhotoJson,
  })  : hsl = hsl ?? HslMixer.identity,
        curves = curves ?? PhotoCurves.identity,
        masks = List.unmodifiable(masks),
        overlays = List.unmodifiable(overlays),
        beauty = beauty == null ? null : frozenPhotoJson(beauty),
        extra = frozenPhotoJson(extra);

  /// The recipe id (`ph_…`), also its directory name.
  final PhotoId id;

  /// The original photo.
  final PhotoSource source;

  /// Global tone.
  final ToneAdjustments tone;

  /// Global colour.
  final ColorAdjustments color;

  /// HSL mixer.
  final HslMixer hsl;

  /// Tone curves.
  final PhotoCurves curves;

  /// Crop, rotation, straighten, keystone, flips.
  final PhotoGeometry geometry;

  /// Selective masks (at most [maxPhotoMasks], ids unique).
  final List<PhotoMask> masks;

  /// Creative LUT, or null.
  final PhotoLut? lut;

  /// Vignette and grain.
  final PhotoFx fx;

  /// Text, stickers, borders (VED-11 specs).
  final List<PhotoOverlay> overlays;

  /// The beauty slot: the `BeautyEffectSpec` JSON (typed by VED-15), or null.
  final PhotoJson? beauty;

  /// Remembered export settings.
  final PhotoExportDefaults export;

  /// Id of the preset last applied (VED-12), or null; informational only.
  final String? presetRef;

  /// Unknown top-level keys, kept on round trip.
  final PhotoJson extra;

  /// Whether the recipe changes nothing about the picture (export settings, preset reference and
  /// unknown keys aside): the identity recipe of a freshly opened photo.
  bool get hasNoEdits =>
      tone.isIdentity &&
      color.isIdentity &&
      hsl.isIdentity &&
      curves.isIdentity &&
      geometry.isIdentity &&
      masks.isEmpty &&
      lut == null &&
      fx.isNone &&
      overlays.isEmpty &&
      beauty == null;

  /// A copy with the given fields replaced. Pass null explicitly to clear [lut], [beauty] or
  /// [presetRef].
  PhotoRecipe copyWith({
    PhotoId? id,
    PhotoSource? source,
    ToneAdjustments? tone,
    ColorAdjustments? color,
    HslMixer? hsl,
    PhotoCurves? curves,
    PhotoGeometry? geometry,
    List<PhotoMask>? masks,
    Object? lut = _keep,
    PhotoFx? fx,
    List<PhotoOverlay>? overlays,
    Object? beauty = _keep,
    PhotoExportDefaults? export,
    Object? presetRef = _keep,
    PhotoJson? extra,
  }) =>
      PhotoRecipe(
        id: id ?? this.id,
        source: source ?? this.source,
        tone: tone ?? this.tone,
        color: color ?? this.color,
        hsl: hsl ?? this.hsl,
        curves: curves ?? this.curves,
        geometry: geometry ?? this.geometry,
        masks: masks ?? this.masks,
        lut: identical(lut, _keep) ? this.lut : lut as PhotoLut?,
        fx: fx ?? this.fx,
        overlays: overlays ?? this.overlays,
        beauty: identical(beauty, _keep) ? this.beauty : beauty as Map<String, Object?>?,
        export: export ?? this.export,
        presetRef: identical(presetRef, _keep) ? this.presetRef : presetRef as String?,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      identical(other, this) ||
      other is PhotoRecipe &&
          other.id == id &&
          other.source == source &&
          other.tone == tone &&
          other.color == color &&
          other.hsl == hsl &&
          other.curves == curves &&
          other.geometry == geometry &&
          const ListEquality<PhotoMask>().equals(other.masks, masks) &&
          other.lut == lut &&
          other.fx == fx &&
          const ListEquality<PhotoOverlay>().equals(other.overlays, overlays) &&
          photoJsonEquality.equals(other.beauty, beauty) &&
          other.export == export &&
          other.presetRef == presetRef &&
          photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(
        id,
        source,
        tone,
        color,
        hsl,
        curves,
        geometry,
        const ListEquality<PhotoMask>().hash(masks),
        lut,
        fx,
        const ListEquality<PhotoOverlay>().hash(overlays),
        photoJsonHash(beauty),
        export,
        presetRef,
        photoJsonHash(extra),
      );

  @override
  String toString() => 'PhotoRecipe($id, ${source.ref}, ${masks.length} masks, ${overlays.length} overlays'
      '${beauty == null ? '' : ', beauty'}${hasNoEdits ? ', no edits' : ''})';
}
