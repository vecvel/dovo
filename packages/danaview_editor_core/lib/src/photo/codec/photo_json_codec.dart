// OWNER: VED-02
//
// The `.dnphoto` body codec (ARCH v1.2 §5.7, normative schema `schema/photo.v1.schema.json`).
//
// Encoding is canonical, so equal recipes give equal bytes: keys in the schema's order, values
// equal to their default omitted (empty groups too), doubles in shortest round-trip form with
// integral values written as integers, enums as lower-camel strings, then the unknown keys each
// object carried, in the order they were read.
//
// Decoding never refuses a body it can make sense of (v1.1 ARCH §6.9): values outside their range
// are clamped, wrong types fall back to the default, unknown enum values become the default,
// malformed masks, overlays and curve points are dropped, masks beyond eight are cut, duplicate
// mask ids are renamed; each repair adds a [PhotoDecodeWarning]. Unknown keys are kept, a source
// reference or mask type of an unknown kind is kept verbatim. Only a body that is not a JSON object
// or has no usable `id` and `source` (when the caller gives no fallback) is refused.
//
// The same body without `id`, `source` and `export` is the `ph` field of an image clip
// (`.dnproj` schema 2, VED-15): [PhotoRecipeCodec.toJson] with `forClip: true` and
// [PhotoRecipeCodec.decodeJson] with the clip's fallbacks.

import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../../ids/ids.dart';
import '../model/photo_adjustments.dart';
import '../model/photo_ids.dart';
import '../model/photo_json.dart';
import '../model/photo_masks.dart';
import '../model/photo_recipe.dart';
import '../model/photo_source.dart';
import 'photo_header.dart';

/// Stable codes of [PhotoDecodeWarning].
abstract final class PhotoDecodeCodes {
  /// A number outside its range was clamped.
  static const String clamped = 'clamped';

  /// A value of the wrong type fell back to its default.
  static const String wrongType = 'wrongType';

  /// An unknown enum value fell back to the default.
  static const String unknownEnum = 'unknownEnum';

  /// A reference or mask of an unknown kind was kept verbatim.
  static const String unknownVariant = 'unknownVariant';

  /// A malformed element (mask, stroke, point, overlay, LUT) was dropped.
  static const String dropped = 'dropped';

  /// A list was cut to its maximum length.
  static const String truncated = 'truncated';

  /// A missing, malformed or duplicate id was replaced.
  static const String idRepaired = 'idRepaired';

  /// A curve was sorted, de-duplicated or cut.
  static const String curveRepaired = 'curveRepaired';
}

/// Something decoding repaired or kept without understanding (never fatal). [path] is a JSON
/// location such as `masks[2].adj.exp`; nothing holds user text.
@immutable
final class PhotoDecodeWarning {
  /// Creates a warning.
  const PhotoDecodeWarning(this.code, this.path);

  /// One of [PhotoDecodeCodes].
  final String code;

  /// Where.
  final String path;

  @override
  bool operator ==(Object other) => other is PhotoDecodeWarning && other.code == code && other.path == path;

  @override
  int get hashCode => Object.hash(code, path);

  @override
  String toString() => 'PhotoDecodeWarning($code: $path)';
}

/// A decoded recipe with the repairs that were needed.
@immutable
final class PhotoDecodeResult {
  /// Creates a result.
  PhotoDecodeResult(this.recipe, List<PhotoDecodeWarning> warnings) : warnings = List.unmodifiable(warnings);

  /// The recipe.
  final PhotoRecipe recipe;

  /// Repairs and kept unknowns, in document order.
  final List<PhotoDecodeWarning> warnings;
}

/// Encodes and decodes `.dnphoto` bodies (see the file header). Stateless.
final class PhotoRecipeCodec {
  /// Creates the codec.
  const PhotoRecipeCodec();

  // ------------------------------------------------------------------------------------ encode

  /// The canonical body object of [recipe]. With [forClip] the `id`, `source` and `export` keys are
  /// left out (the clip's `ph` field, VED-15).
  Map<String, Object?> toJson(PhotoRecipe recipe, {bool forClip = false}) {
    final j = <String, Object?>{};
    if (!forClip) {
      j['id'] = recipe.id.value;
      j['source'] = _source(recipe.source);
    }
    _putObj(j, 'tone', _tone(recipe.tone));
    _putObj(j, 'color', _color(recipe.color));
    _putObj(j, 'hsl', _hsl(recipe.hsl));
    _putObj(j, 'curves', _curves(recipe.curves));
    _putObj(j, 'geom', _geom(recipe.geometry));
    if (recipe.masks.isNotEmpty) j['masks'] = [for (final m in recipe.masks) _mask(m)];
    final lut = recipe.lut;
    if (lut != null) j['lut'] = _withExtra({'id': lut.id, if (lut.amount != PhotoRanges.lutAmount.defaultValue) 'amt': _num(lut.amount)}, lut.extra);
    _putObj(j, 'fx', _fx(recipe.fx));
    if (recipe.overlays.isNotEmpty) j['overlays'] = [for (final o in recipe.overlays) o.spec];
    if (recipe.beauty != null) j['beauty'] = recipe.beauty;
    if (!forClip) _putObj(j, 'export', _export(recipe.export));
    if (recipe.presetRef != null) j['presetRef'] = recipe.presetRef;
    return _withExtra(j, forClip ? _without(recipe.extra, const {'id', 'source', 'export'}) : recipe.extra);
  }

  /// [toJson] as a JSON string.
  String encode(PhotoRecipe recipe) => jsonEncode(toJson(recipe));

  /// [encode] as UTF-8 bytes (the body line of a document).
  Uint8List encodeBytes(PhotoRecipe recipe) => utf8.encode(encode(recipe));

  Map<String, Object?> _source(PhotoSource s) {
    final ref = s.ref;
    final Object? refJson = switch (ref) {
      LibraryPhotoRef(:final entryId) => _withExtra({'kind': LibraryPhotoRef.kindName, 'id': entryId}, ref.extra),
      MediaPhotoRef(:final mediaId) => _withExtra({'kind': MediaPhotoRef.kindName, 'id': mediaId.value}, ref.extra),
      UnknownPhotoRef(:final raw) => raw,
    };
    return _withExtra({
      'ref': refJson,
      if (s.quickHash.isNotEmpty) 'quickHash': s.quickHash,
      if (s.width != 0) 'w': s.width,
      if (s.height != 0) 'h': s.height,
      if (s.orientation != 1) 'orient': s.orientation,
      if (s.gamut != PhotoGamut.srgb) 'gamut': s.gamut.name,
    }, s.extra);
  }

  Map<String, Object?> _tone(ToneAdjustments t) {
    final j = <String, Object?>{};
    _putNum(j, 'exp', t.exposure, PhotoRanges.exposure);
    _putNum(j, 'con', t.contrast, PhotoRanges.contrast);
    _putNum(j, 'hi', t.highlights, PhotoRanges.toneSigned);
    _putNum(j, 'sh', t.shadows, PhotoRanges.toneSigned);
    _putNum(j, 'wh', t.whites, PhotoRanges.toneSigned);
    _putNum(j, 'bl', t.blacks, PhotoRanges.toneSigned);
    _putNum(j, 'clar', t.clarity, PhotoRanges.toneSigned);
    _putNum(j, 'tex', t.texture, PhotoRanges.toneSigned);
    _putNum(j, 'dehaze', t.dehaze, PhotoRanges.toneSigned);
    return _withExtra(j, t.extra);
  }

  Map<String, Object?> _color(ColorAdjustments c) {
    final j = <String, Object?>{};
    _putNum(j, 'temp', c.temperature, PhotoRanges.temperature);
    _putNum(j, 'tint', c.tint, PhotoRanges.tint);
    _putNum(j, 'vib', c.vibrance, PhotoRanges.saturationFactor);
    _putNum(j, 'sat', c.saturation, PhotoRanges.saturationFactor);
    return _withExtra(j, c.extra);
  }

  Map<String, Object?> _hsl(HslMixer m) {
    final j = <String, Object?>{};
    for (final e in m.bands.entries) {
      final s = e.value;
      final b = <String, Object?>{};
      _putNum(b, 'h', s.hue, PhotoRanges.hslHue);
      _putNum(b, 's', s.saturation, PhotoRanges.hslAmount);
      _putNum(b, 'l', s.luminance, PhotoRanges.hslAmount);
      j[e.key.name] = _withExtra(b, s.extra);
    }
    return _withExtra(j, m.extra);
  }

  Map<String, Object?> _curves(PhotoCurves c) {
    List<Object> pts(List<CurvePoint> l) => [for (final p in l) [_num(p.x), _num(p.y)]];
    return _withExtra({
      if (c.rgb.isNotEmpty) 'rgb': pts(c.rgb),
      if (c.red.isNotEmpty) 'r': pts(c.red),
      if (c.green.isNotEmpty) 'g': pts(c.green),
      if (c.blue.isNotEmpty) 'b': pts(c.blue),
    }, c.extra);
  }

  Map<String, Object?> _geom(PhotoGeometry g) {
    final j = <String, Object?>{};
    if (g.crop != PhotoCrop.full) j['crop'] = [_num(g.crop.x), _num(g.crop.y), _num(g.crop.width), _num(g.crop.height)];
    if (g.aspect != PhotoAspect.original) j['aspect'] = g.aspect.jsonName;
    if (g.quarterTurns != 0) j['rot90'] = g.quarterTurns;
    _putNum(j, 'straighten', g.straighten, PhotoRanges.straighten);
    _putNum(j, 'keyH', g.keystoneH, PhotoRanges.keystone);
    _putNum(j, 'keyV', g.keystoneV, PhotoRanges.keystone);
    if (g.flipH) j['flipH'] = true;
    if (g.flipV) j['flipV'] = true;
    return _withExtra(j, g.extra);
  }

  Map<String, Object?> _mask(PhotoMask m) {
    final shape = m.shape;
    final Object? g = switch (shape) {
      LinearMaskShape() => _withExtra({'x0': _num(shape.x0), 'y0': _num(shape.y0), 'x1': _num(shape.x1), 'y1': _num(shape.y1)}, shape.extra),
      RadialMaskShape() => _withExtra(
          {'cx': _num(shape.cx), 'cy': _num(shape.cy), 'rx': _num(shape.rx), 'ry': _num(shape.ry), if (shape.angle != 0) 'a': _num(shape.angle)},
          shape.extra),
      LuminanceMaskShape() => _withExtra({'lo': _num(shape.lo), 'hi': _num(shape.hi), if (shape.soft != 0) 'soft': _num(shape.soft)}, shape.extra),
      BrushMaskShape() => _withExtra({
          'strokes': [
            for (final s in shape.strokes)
              _withExtra({
                'points': [for (final p in s.points) [_num(p.x), _num(p.y)]],
                'radius': _num(s.radius),
                if (s.hardness != 0.5) 'hardness': _num(s.hardness),
                if (s.erase) 'erase': true,
              }, s.extra),
          ],
        }, shape.extra),
      UnknownMaskShape(:final geometry) => geometry,
    };
    final a = m.adjustments;
    final adj = <String, Object?>{};
    _putNum(adj, 'exp', a.exposure, PhotoRanges.localExposure);
    _putNum(adj, 'con', a.contrast, PhotoRanges.localSigned);
    _putNum(adj, 'temp', a.temperature, PhotoRanges.localTemperature);
    _putNum(adj, 'sat', a.saturation, PhotoRanges.localSigned);
    _putNum(adj, 'sharp', a.sharpness, PhotoRanges.localSigned);
    final j = <String, Object?>{'id': m.id, 't': shape.type, if (g != null) 'g': g};
    _putNum(j, 'feather', m.feather, PhotoRanges.feather);
    if (m.invert) j['inv'] = true;
    if (m.op != PhotoMaskOp.add) j['op'] = m.op.name;
    _putObj(j, 'adj', _withExtra(adj, a.extra));
    return _withExtra(j, m.extra);
  }

  Map<String, Object?> _fx(PhotoFx fx) {
    final j = <String, Object?>{};
    _putNum(j, 'vig', fx.vignette, PhotoRanges.vignette);
    final g = fx.grain;
    final gj = <String, Object?>{};
    _putNum(gj, 'amt', g.amount, PhotoRanges.grainAmount);
    _putNum(gj, 'size', g.size, PhotoRanges.grainSize);
    if (g.seed != 0) gj['seed'] = g.seed;
    _putObj(j, 'grain', _withExtra(gj, g.extra));
    return _withExtra(j, fx.extra);
  }

  Map<String, Object?> _export(PhotoExportDefaults e) {
    final j = <String, Object?>{};
    if (e.format != PhotoExportFormat.jpeg) j['fmt'] = e.format.name;
    _putNum(j, 'q', e.quality, PhotoRanges.exportQuality);
    if (e.maxLongSide != null) j['maxLong'] = e.maxLongSide;
    if (e.metadata != PhotoMetadataMode.keep) j['meta'] = e.metadata.name;
    return _withExtra(j, e.extra);
  }

  /// Canonical number: integral finite doubles become ints; non-finite values become 0.
  static Object _num(double d) {
    if (!d.isFinite) return 0;
    if (d == d.truncateToDouble() && d.abs() < 9007199254740992) return d.toInt();
    return d;
  }

  static void _putNum(Map<String, Object?> j, String k, double v, PhotoRange range) {
    if (v == range.defaultValue || !v.isFinite) return;
    j[k] = _num(v);
  }

  static void _putObj(Map<String, Object?> j, String k, Map<String, Object?> v) {
    if (v.isNotEmpty) j[k] = v;
  }

  /// [j] followed by the [extra] keys it does not already hold.
  static Map<String, Object?> _withExtra(Map<String, Object?> j, PhotoJson extra) {
    for (final e in extra.entries) {
      j.putIfAbsent(e.key, () => e.value);
    }
    return j;
  }

  static PhotoJson _without(PhotoJson m, Set<String> keys) =>
      m.keys.any(keys.contains) ? {for (final e in m.entries) if (!keys.contains(e.key)) e.key: e.value} : m;

  // ------------------------------------------------------------------------------------ decode

  /// Decodes a body line. Throws [PhotoFormatException] (`badBody`) when it is not a JSON object
  /// or lacks a usable id and source (see [decodeJson]).
  PhotoDecodeResult decode(String body, {PhotoId? fallbackId, PhotoSource? fallbackSource}) {
    final Object? raw;
    try {
      raw = jsonDecode(body);
    } on FormatException {
      throw const PhotoFormatException(PhotoFormatIssue.badBody, 'body is not JSON');
    }
    if (raw is! Map<String, Object?>) throw const PhotoFormatException(PhotoFormatIssue.badBody, 'body is not an object');
    return decodeJson(raw, fallbackId: fallbackId, fallbackSource: fallbackSource);
  }

  /// Decodes a body object, repairing what it can (see the file header). [fallbackId] replaces a
  /// missing or malformed `id` (the store passes the directory's id); [fallbackSource] replaces a
  /// missing `source` (a clip's `ph`, VED-15). Throws [PhotoFormatException] (`badBody`) when
  /// either is needed and not given.
  PhotoDecodeResult decodeJson(Map<String, Object?> json, {PhotoId? fallbackId, PhotoSource? fallbackSource}) {
    final r = _Reader();
    final recipe = r.recipe(json, fallbackId, fallbackSource);
    return PhotoDecodeResult(recipe, r.warnings);
  }
}

/// One decode pass: collects warnings.
final class _Reader {
  final List<PhotoDecodeWarning> warnings = [];

  void _warn(String code, String path) => warnings.add(PhotoDecodeWarning(code, path));

  static const Set<String> _recipeKeys = {
    'id', 'source', 'tone', 'color', 'hsl', 'curves', 'geom', 'masks', 'lut', 'fx', 'overlays', 'beauty', 'export', 'presetRef', //
  };

  PhotoRecipe recipe(Map<String, Object?> j, PhotoId? fallbackId, PhotoSource? fallbackSource) {
    final idRaw = j['id'];
    final PhotoId id;
    if (idRaw is String && PhotoId.isValid(idRaw)) {
      id = PhotoId(idRaw);
    } else if (fallbackId != null) {
      if (idRaw != null) _warn(PhotoDecodeCodes.idRepaired, 'id');
      id = fallbackId;
    } else {
      throw const PhotoFormatException(PhotoFormatIssue.badBody, 'no usable id');
    }
    final srcRaw = j['source'];
    final PhotoSource source;
    if (srcRaw is Map<String, Object?>) {
      source = _source(srcRaw);
    } else if (fallbackSource != null) {
      if (srcRaw != null) _warn(PhotoDecodeCodes.wrongType, 'source');
      source = fallbackSource;
    } else {
      throw const PhotoFormatException(PhotoFormatIssue.badBody, 'no source');
    }
    return PhotoRecipe(
      id: id,
      source: source,
      tone: _obj(j, 'tone', 'tone', _tone) ?? ToneAdjustments.identity,
      color: _obj(j, 'color', 'color', _color) ?? ColorAdjustments.identity,
      hsl: _obj(j, 'hsl', 'hsl', _hsl),
      curves: _obj(j, 'curves', 'curves', _curves),
      geometry: _obj(j, 'geom', 'geom', _geom) ?? PhotoGeometry.identity,
      masks: _masks(j['masks']),
      lut: _obj(j, 'lut', 'lut', _lut),
      fx: _obj(j, 'fx', 'fx', _fx) ?? PhotoFx.none,
      overlays: _overlays(j['overlays']),
      beauty: _beauty(j['beauty']),
      export: _obj(j, 'export', 'export', _export) ?? PhotoExportDefaults.standard,
      presetRef: _string(j, 'presetRef', 'presetRef'),
      extra: _extra(j, _recipeKeys),
    );
  }

  /// Decodes `j[key]` with [read] when it is an object; null when absent (or wrong, with a
  /// warning).
  T? _obj<T>(Map<String, Object?> j, String key, String path, T? Function(Map<String, Object?> m, String path) read) {
    final v = j[key];
    if (v == null) return null;
    if (v is Map<String, Object?>) return read(v, path);
    _warn(PhotoDecodeCodes.wrongType, path);
    return null;
  }

  PhotoJson _extra(Map<String, Object?> j, Set<String> known) {
    if (j.keys.every(known.contains)) return emptyPhotoJson;
    return frozenPhotoJson({for (final e in j.entries) if (!known.contains(e.key)) e.key: e.value});
  }

  double _double(Map<String, Object?> j, String key, String path, PhotoRange range, {double? defaultValue}) {
    final def = defaultValue ?? range.defaultValue;
    final v = j[key];
    if (v == null) return def;
    if (v is! num || !v.isFinite) {
      _warn(PhotoDecodeCodes.wrongType, '$path.$key');
      return def;
    }
    final d = v.toDouble();
    final c = range.clamp(d);
    if (c != d) _warn(PhotoDecodeCodes.clamped, '$path.$key');
    return c;
  }

  /// A coordinate or size without a default: [fallback] when missing or wrong.
  double _coord(Map<String, Object?> j, String key, String path, double min, double max, double fallback) {
    final v = j[key];
    if (v is! num || !v.isFinite) {
      _warn(v == null ? PhotoDecodeCodes.dropped : PhotoDecodeCodes.wrongType, '$path.$key');
      return fallback;
    }
    final d = v.toDouble();
    final c = d.clamp(min, max).toDouble();
    if (c != d) _warn(PhotoDecodeCodes.clamped, '$path.$key');
    return c;
  }

  int? _int(Object? v) {
    if (v is int) return v;
    if (v is double && v.isFinite && v == v.truncateToDouble() && v.abs() < 9007199254740992) return v.toInt();
    return null;
  }

  bool _bool(Map<String, Object?> j, String key, String path) {
    final v = j[key];
    if (v == null) return false;
    if (v is bool) return v;
    _warn(PhotoDecodeCodes.wrongType, '$path.$key');
    return false;
  }

  String? _string(Map<String, Object?> j, String key, String path) {
    final v = j[key];
    if (v == null || v is String) return v as String?;
    _warn(PhotoDecodeCodes.wrongType, path);
    return null;
  }

  E _enum<E extends Enum>(Map<String, Object?> j, String key, String path, List<E> values, E def) {
    final v = j[key];
    if (v == null) return def;
    if (v is String) {
      for (final e in values) {
        if (e.name == v) return e;
      }
    }
    _warn(PhotoDecodeCodes.unknownEnum, '$path.$key');
    return def;
  }

  PhotoSource _source(Map<String, Object?> j) {
    const path = 'source';
    final w = _int(j['w']);
    final h = _int(j['h']);
    final o = _int(j['orient']);
    if (j['w'] != null && (w == null || w < 0)) _warn(PhotoDecodeCodes.wrongType, '$path.w');
    if (j['h'] != null && (h == null || h < 0)) _warn(PhotoDecodeCodes.wrongType, '$path.h');
    if (j['orient'] != null && (o == null || o < 1 || o > 8)) _warn(PhotoDecodeCodes.clamped, '$path.orient');
    final qh = j['quickHash'];
    if (qh != null && qh is! String) _warn(PhotoDecodeCodes.wrongType, '$path.quickHash');
    return PhotoSource(
      ref: _ref(j['ref']),
      quickHash: qh is String ? qh : '',
      width: w != null && w > 0 ? w : 0,
      height: h != null && h > 0 ? h : 0,
      orientation: o != null && o >= 1 && o <= 8 ? o : 1,
      gamut: _enum(j, 'gamut', path, PhotoGamut.values, PhotoGamut.srgb),
      extra: _extra(j, const {'ref', 'quickHash', 'w', 'h', 'orient', 'gamut'}),
    );
  }

  PhotoSourceRef _ref(Object? raw) {
    if (raw is Map<String, Object?>) {
      final kind = raw['kind'];
      final id = raw['id'];
      final extra = _extra(raw, const {'kind', 'id'});
      if (kind == LibraryPhotoRef.kindName && id is String && id.startsWith(LibraryPhotoRef.entryPrefix) && id.length > 3) {
        return LibraryPhotoRef(id, extra: extra);
      }
      if (kind == MediaPhotoRef.kindName && id is String && id.isNotEmpty) return MediaPhotoRef(MediaId(id), extra: extra);
    }
    _warn(PhotoDecodeCodes.unknownVariant, 'source.ref');
    return UnknownPhotoRef(raw);
  }

  ToneAdjustments _tone(Map<String, Object?> j, String p) => ToneAdjustments(
        exposure: _double(j, 'exp', p, PhotoRanges.exposure),
        contrast: _double(j, 'con', p, PhotoRanges.contrast),
        highlights: _double(j, 'hi', p, PhotoRanges.toneSigned),
        shadows: _double(j, 'sh', p, PhotoRanges.toneSigned),
        whites: _double(j, 'wh', p, PhotoRanges.toneSigned),
        blacks: _double(j, 'bl', p, PhotoRanges.toneSigned),
        clarity: _double(j, 'clar', p, PhotoRanges.toneSigned),
        texture: _double(j, 'tex', p, PhotoRanges.toneSigned),
        dehaze: _double(j, 'dehaze', p, PhotoRanges.toneSigned),
        extra: _extra(j, const {'exp', 'con', 'hi', 'sh', 'wh', 'bl', 'clar', 'tex', 'dehaze'}),
      );

  ColorAdjustments _color(Map<String, Object?> j, String p) => ColorAdjustments(
        temperature: _double(j, 'temp', p, PhotoRanges.temperature),
        tint: _double(j, 'tint', p, PhotoRanges.tint),
        vibrance: _double(j, 'vib', p, PhotoRanges.saturationFactor),
        saturation: _double(j, 'sat', p, PhotoRanges.saturationFactor),
        extra: _extra(j, const {'temp', 'tint', 'vib', 'sat'}),
      );

  HslMixer _hsl(Map<String, Object?> j, String p) {
    final bands = <HslBand, HslShift>{};
    final known = <String>{};
    for (final band in HslBand.values) {
      final v = j[band.name];
      if (v == null) continue;
      known.add(band.name);
      if (v is! Map<String, Object?>) {
        _warn(PhotoDecodeCodes.wrongType, '$p.${band.name}');
        continue;
      }
      final bp = '$p.${band.name}';
      bands[band] = HslShift(
        hue: _double(v, 'h', bp, PhotoRanges.hslHue),
        saturation: _double(v, 's', bp, PhotoRanges.hslAmount),
        luminance: _double(v, 'l', bp, PhotoRanges.hslAmount),
        extra: _extra(v, const {'h', 's', 'l'}),
      );
    }
    return HslMixer(bands: bands, extra: _extra(j, known));
  }

  List<CurvePoint> _points(Object? raw, String path, {required bool asCurve}) {
    if (raw == null) return const [];
    if (raw is! List) {
      _warn(PhotoDecodeCodes.wrongType, path);
      return const [];
    }
    var points = <CurvePoint>[];
    var repaired = false;
    for (final e in raw) {
      if (e is List && e.length == 2 && e[0] is num && e[1] is num && (e[0] as num).isFinite && (e[1] as num).isFinite) {
        final x = (e[0] as num).toDouble(), y = (e[1] as num).toDouble();
        final cx = x.clamp(0.0, 1.0), cy = y.clamp(0.0, 1.0);
        if (cx != x || cy != y) repaired = true;
        points.add(CurvePoint(cx, cy));
      } else {
        repaired = true;
      }
    }
    if (asCurve) {
      final byX = <double, CurvePoint>{};
      for (final pt in points) {
        if (byX.containsKey(pt.x)) repaired = true;
        byX[pt.x] = pt; // the last point at an x wins
      }
      final sorted = byX.values.toList()..sort((a, b) => a.x.compareTo(b.x));
      for (var i = 0; i < sorted.length; i++) {
        if (!identical(sorted[i], points.length > i ? points[i] : null)) repaired = true;
      }
      points = sorted;
      if (points.length > PhotoRanges.maxCurvePoints) {
        points = [...points.take(PhotoRanges.maxCurvePoints - 1), points.last];
        repaired = true;
      }
      if (points.length == 1) {
        points = const [];
        repaired = true;
      }
    }
    if (repaired) _warn(asCurve ? PhotoDecodeCodes.curveRepaired : PhotoDecodeCodes.dropped, path);
    return points;
  }

  PhotoCurves _curves(Map<String, Object?> j, String p) => PhotoCurves(
        rgb: _points(j['rgb'], '$p.rgb', asCurve: true),
        red: _points(j['r'], '$p.r', asCurve: true),
        green: _points(j['g'], '$p.g', asCurve: true),
        blue: _points(j['b'], '$p.b', asCurve: true),
        extra: _extra(j, const {'rgb', 'r', 'g', 'b'}),
      );

  PhotoGeometry _geom(Map<String, Object?> j, String p) {
    var crop = PhotoCrop.full;
    final c = j['crop'];
    if (c != null) {
      if (c is List && c.length == 4 && c.every((v) => v is num && v.isFinite)) {
        final v = [for (final n in c) (n as num).toDouble()];
        const min = PhotoRanges.minCropSize;
        final x = v[0].clamp(0.0, 1 - min), y = v[1].clamp(0.0, 1 - min);
        final w = v[2].clamp(min, 1 - x), h = v[3].clamp(min, 1 - y);
        crop = PhotoCrop(x, y, w, h);
        if (x != v[0] || y != v[1] || w != v[2] || h != v[3]) _warn(PhotoDecodeCodes.clamped, '$p.crop');
      } else {
        _warn(PhotoDecodeCodes.wrongType, '$p.crop');
      }
    }
    var aspect = PhotoAspect.original;
    final a = j['aspect'];
    if (a != null) {
      final found = a is String ? PhotoAspect.fromJsonName(a) : null;
      if (found == null) _warn(PhotoDecodeCodes.unknownEnum, '$p.aspect');
      aspect = found ?? PhotoAspect.original;
    }
    var turns = 0;
    final r = j['rot90'];
    if (r != null) {
      final n = _int(r);
      if (n == null) {
        _warn(PhotoDecodeCodes.wrongType, '$p.rot90');
      } else {
        turns = (n % 90 == 0 && n.abs() >= 90 ? n ~/ 90 : n) % 4;
        if (turns != n) _warn(PhotoDecodeCodes.clamped, '$p.rot90');
      }
    }
    return PhotoGeometry(
      crop: crop,
      aspect: aspect,
      quarterTurns: turns,
      straighten: _double(j, 'straighten', p, PhotoRanges.straighten),
      keystoneH: _double(j, 'keyH', p, PhotoRanges.keystone),
      keystoneV: _double(j, 'keyV', p, PhotoRanges.keystone),
      flipH: _bool(j, 'flipH', p),
      flipV: _bool(j, 'flipV', p),
      extra: _extra(j, const {'crop', 'aspect', 'rot90', 'straighten', 'keyH', 'keyV', 'flipH', 'flipV'}),
    );
  }

  List<PhotoMask> _masks(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) {
      _warn(PhotoDecodeCodes.wrongType, 'masks');
      return const [];
    }
    final out = <PhotoMask>[];
    final ids = <String>{};
    for (var i = 0; i < raw.length; i++) {
      final p = 'masks[$i]';
      final m = raw[i];
      if (m is! Map<String, Object?> || m['t'] is! String) {
        _warn(PhotoDecodeCodes.dropped, p);
        continue;
      }
      if (out.length == maxPhotoMasks) {
        _warn(PhotoDecodeCodes.truncated, 'masks');
        break;
      }
      var id = m['id'];
      if (id is! String || !isValidPhotoMaskId(id) || ids.contains(id)) {
        _warn(PhotoDecodeCodes.idRepaired, '$p.id');
        var n = i;
        while (ids.contains('${photoMaskIdPrefix}repaired$n')) {
          n++;
        }
        id = '${photoMaskIdPrefix}repaired$n';
      }
      ids.add(id);
      final adj = m['adj'];
      if (adj != null && adj is! Map<String, Object?>) _warn(PhotoDecodeCodes.wrongType, '$p.adj');
      final aj = adj is Map<String, Object?> ? adj : const <String, Object?>{};
      out.add(PhotoMask(
        id: id,
        shape: _shape(m['t']! as String, m['g'], '$p.g'),
        feather: _double(m, 'feather', p, PhotoRanges.feather),
        invert: _bool(m, 'inv', p),
        op: _enum(m, 'op', p, PhotoMaskOp.values, PhotoMaskOp.add),
        adjustments: LocalAdjustments(
          exposure: _double(aj, 'exp', '$p.adj', PhotoRanges.localExposure),
          contrast: _double(aj, 'con', '$p.adj', PhotoRanges.localSigned),
          temperature: _double(aj, 'temp', '$p.adj', PhotoRanges.localTemperature),
          saturation: _double(aj, 'sat', '$p.adj', PhotoRanges.localSigned),
          sharpness: _double(aj, 'sharp', '$p.adj', PhotoRanges.localSigned),
          extra: _extra(aj, const {'exp', 'con', 'temp', 'sat', 'sharp'}),
        ),
        extra: _extra(m, const {'id', 't', 'g', 'feather', 'inv', 'op', 'adj'}),
      ));
    }
    return out;
  }

  PhotoMaskShape _shape(String type, Object? g, String p) {
    const known = {LinearMaskShape.typeName, RadialMaskShape.typeName, LuminanceMaskShape.typeName, BrushMaskShape.typeName};
    if (!known.contains(type)) {
      _warn(PhotoDecodeCodes.unknownVariant, p);
      return UnknownMaskShape(type, g);
    }
    if (g != null && g is! Map<String, Object?>) _warn(PhotoDecodeCodes.wrongType, p);
    final j = g is Map<String, Object?> ? g : const <String, Object?>{};
    switch (type) {
      case LinearMaskShape.typeName:
        return LinearMaskShape(
          x0: _coord(j, 'x0', p, -1, 2, 0.5),
          y0: _coord(j, 'y0', p, -1, 2, 0),
          x1: _coord(j, 'x1', p, -1, 2, 0.5),
          y1: _coord(j, 'y1', p, -1, 2, 1),
          extra: _extra(j, const {'x0', 'y0', 'x1', 'y1'}),
        );
      case RadialMaskShape.typeName:
        return RadialMaskShape(
          cx: _coord(j, 'cx', p, -1, 2, 0.5),
          cy: _coord(j, 'cy', p, -1, 2, 0.5),
          rx: _coord(j, 'rx', p, 0.001, 2, 0.25),
          ry: _coord(j, 'ry', p, 0.001, 2, 0.25),
          angle: j['a'] == null ? 0 : _coord(j, 'a', p, -360, 360, 0),
          extra: _extra(j, const {'cx', 'cy', 'rx', 'ry', 'a'}),
        );
      case LuminanceMaskShape.typeName:
        var lo = _coord(j, 'lo', p, 0, 1, 0);
        var hi = _coord(j, 'hi', p, 0, 1, 1);
        if (hi < lo) {
          (lo, hi) = (hi, lo);
          _warn(PhotoDecodeCodes.clamped, '$p.hi');
        }
        return LuminanceMaskShape(
          lo: lo,
          hi: hi,
          soft: j['soft'] == null ? 0 : _coord(j, 'soft', p, 0, 1, 0),
          extra: _extra(j, const {'lo', 'hi', 'soft'}),
        );
      default:
        return BrushMaskShape(strokes: _strokes(j['strokes'], '$p.strokes'), extra: _extra(j, const {'strokes'}));
    }
  }

  List<BrushStroke> _strokes(Object? raw, String p) {
    if (raw == null) return const [];
    if (raw is! List) {
      _warn(PhotoDecodeCodes.wrongType, p);
      return const [];
    }
    final out = <BrushStroke>[];
    for (var i = 0; i < raw.length; i++) {
      final s = raw[i];
      final sp = '$p[$i]';
      if (s is! Map<String, Object?>) {
        _warn(PhotoDecodeCodes.dropped, sp);
        continue;
      }
      final points = _points(s['points'], '$sp.points', asCurve: false);
      if (points.isEmpty) {
        _warn(PhotoDecodeCodes.dropped, sp);
        continue;
      }
      out.add(BrushStroke(
        points: points,
        radius: _coord(s, 'radius', sp, 0.0005, 1, 0.05),
        hardness: s['hardness'] == null ? 0.5 : _coord(s, 'hardness', sp, 0, 1, 0.5),
        erase: _bool(s, 'erase', sp),
        extra: _extra(s, const {'points', 'radius', 'hardness', 'erase'}),
      ));
    }
    return out;
  }

  PhotoLut? _lut(Map<String, Object?> j, String p) {
    final id = j['id'];
    if (id is! String || id.isEmpty) {
      _warn(PhotoDecodeCodes.dropped, p);
      return null;
    }
    return PhotoLut(id, amount: _double(j, 'amt', p, PhotoRanges.lutAmount), extra: _extra(j, const {'id', 'amt'}));
  }

  PhotoFx _fx(Map<String, Object?> j, String p) {
    final g = _obj(j, 'grain', '$p.grain', (m, gp) {
      final seed = _int(m['seed']);
      if (m['seed'] != null && (seed == null || seed < 0)) _warn(PhotoDecodeCodes.wrongType, '$gp.seed');
      return GrainSpec(
        amount: _double(m, 'amt', gp, PhotoRanges.grainAmount),
        size: _double(m, 'size', gp, PhotoRanges.grainSize),
        seed: seed != null && seed >= 0 ? seed : 0,
        extra: _extra(m, const {'amt', 'size', 'seed'}),
      );
    });
    return PhotoFx(
      vignette: _double(j, 'vig', p, PhotoRanges.vignette),
      grain: g ?? GrainSpec.none,
      extra: _extra(j, const {'vig', 'grain'}),
    );
  }

  List<PhotoOverlay> _overlays(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List) {
      _warn(PhotoDecodeCodes.wrongType, 'overlays');
      return const [];
    }
    final out = <PhotoOverlay>[];
    for (var i = 0; i < raw.length; i++) {
      final o = raw[i];
      if (o is Map<String, Object?> && o['t'] is String) {
        out.add(PhotoOverlay(o));
      } else {
        _warn(PhotoDecodeCodes.dropped, 'overlays[$i]');
      }
    }
    return out;
  }

  Map<String, Object?>? _beauty(Object? raw) {
    if (raw == null) return null;
    if (raw is Map<String, Object?>) return raw;
    _warn(PhotoDecodeCodes.wrongType, 'beauty');
    return null;
  }

  PhotoExportDefaults _export(Map<String, Object?> j, String p) {
    int? maxLong;
    final m = j['maxLong'];
    if (m != null) {
      final n = _int(m);
      if (n == null || n < 1) {
        _warn(PhotoDecodeCodes.wrongType, '$p.maxLong');
      } else {
        maxLong = n;
      }
    }
    return PhotoExportDefaults(
      format: _enum(j, 'fmt', p, PhotoExportFormat.values, PhotoExportFormat.jpeg),
      quality: _double(j, 'q', p, PhotoRanges.exportQuality),
      maxLongSide: maxLong,
      metadata: _enum(j, 'meta', p, PhotoMetadataMode.values, PhotoMetadataMode.keep),
      extra: _extra(j, const {'fmt', 'q', 'maxLong', 'meta'}),
    );
  }
}
