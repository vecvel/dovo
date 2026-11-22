// OWNER: VED-02
//
// Seeded random `.dnphoto` recipes for round-trip and schema tests (VED-02) and for the schema-2
// fuzzer's `ph` generator (VED-15). Every value is already canonical (inside its range, curves
// sorted with distinct x, unique mask ids), so `decode(encode(r)) == r` must hold exactly. With
// `unknowns` the recipe also carries unknown keys, an unknown source kind and an unknown mask type,
// which the codec must keep verbatim (such recipes are not expected to validate against the schema).

import 'dart:math';

import 'package:danaview_editor_core/model.dart' show MediaId;
import 'package:danaview_editor_core/photo.dart';

/// A random recipe for [seed].
PhotoRecipe randomRecipe(int seed, {bool unknowns = false}) => _Gen(Random(seed), unknowns).recipe();

final class _Gen {
  _Gen(this.r, this.unknowns);

  final Random r;
  final bool unknowns;
  int _extraCounter = 0;

  bool chance(double p) => r.nextDouble() < p;

  /// A value in [range]: the default 30% of the time, else uniform (sometimes rounded).
  double v(PhotoRange range) {
    if (chance(0.3)) return range.defaultValue;
    final x = range.min + r.nextDouble() * (range.max - range.min);
    return chance(0.5) ? (x * 100).roundToDouble() / 100 : x;
  }

  double unit() => r.nextDouble();

  PhotoJson extra() {
    if (!unknowns || !chance(0.3)) return emptyPhotoJson;
    final n = _extraCounter++;
    return {
      'zzFuture$n': switch (r.nextInt(4)) {
        0 => n,
        1 => 'value $n',
        2 => [1, 2.5, true, null],
        _ => {'nested': {'k': n}},
      },
    };
  }

  String base62(int length) {
    const chars = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    return String.fromCharCodes([for (var i = 0; i < length; i++) chars.codeUnitAt(r.nextInt(chars.length))]);
  }

  PhotoRecipe recipe() => PhotoRecipe(
        id: PhotoId('ph_${base62(12)}'),
        source: source(),
        tone: chance(0.7)
            ? ToneAdjustments(
                exposure: v(PhotoRanges.exposure),
                contrast: v(PhotoRanges.contrast),
                highlights: v(PhotoRanges.toneSigned),
                shadows: v(PhotoRanges.toneSigned),
                whites: v(PhotoRanges.toneSigned),
                blacks: v(PhotoRanges.toneSigned),
                clarity: v(PhotoRanges.toneSigned),
                texture: v(PhotoRanges.toneSigned),
                dehaze: v(PhotoRanges.toneSigned),
                extra: extra(),
              )
            : ToneAdjustments.identity,
        color: chance(0.6)
            ? ColorAdjustments(
                temperature: v(PhotoRanges.temperature),
                tint: v(PhotoRanges.tint),
                vibrance: v(PhotoRanges.saturationFactor),
                saturation: v(PhotoRanges.saturationFactor),
                extra: extra(),
              )
            : ColorAdjustments.identity,
        hsl: HslMixer(bands: {
          for (final b in HslBand.values)
            if (chance(0.3)) b: HslShift(hue: v(PhotoRanges.hslHue), saturation: v(PhotoRanges.hslAmount), luminance: v(PhotoRanges.hslAmount), extra: extra()),
        }, extra: extra()),
        curves: PhotoCurves(rgb: curve(), red: curve(), green: curve(), blue: curve(), extra: extra()),
        geometry: chance(0.5) ? geometry() : PhotoGeometry.identity,
        masks: [for (var i = 0, n = r.nextInt(maxPhotoMasks + 1); i < n; i++) mask(i)],
        lut: chance(0.4) ? PhotoLut('look_${r.nextInt(50)}', amount: v(PhotoRanges.lutAmount), extra: extra()) : null,
        fx: chance(0.5)
            ? PhotoFx(
                vignette: v(PhotoRanges.vignette),
                grain: chance(0.5)
                    ? GrainSpec(amount: v(PhotoRanges.grainAmount), size: v(PhotoRanges.grainSize), seed: chance(0.5) ? 0 : r.nextInt(1 << 31), extra: extra())
                    : GrainSpec.none,
                extra: extra(),
              )
            : PhotoFx.none,
        overlays: [
          for (var i = 0, n = r.nextInt(3); i < n; i++)
            PhotoOverlay({
              't': ['text', 'sticker', 'border'][r.nextInt(3)],
              'x': unit(),
              'y': unit(),
              'scale': 0.5 + unit(),
              if (chance(0.5)) 'style': {'size': r.nextInt(96) + 8, 'bold': chance(0.5)},
            }),
        ],
        beauty: chance(0.3)
            ? {
                'master': unit(),
                'subjects': [
                  {'id': 0, 'params': {'skinSmooth': unit()}},
                ],
              }
            : null,
        export: chance(0.5)
            ? PhotoExportDefaults(
                format: PhotoExportFormat.values[r.nextInt(PhotoExportFormat.values.length)],
                quality: v(PhotoRanges.exportQuality),
                maxLongSide: chance(0.3) ? 256 + r.nextInt(8000) : null,
                metadata: PhotoMetadataMode.values[r.nextInt(PhotoMetadataMode.values.length)],
                extra: extra(),
              )
            : PhotoExportDefaults.standard,
        presetRef: chance(0.2) ? 'pp_${base62(8)}' : null,
        extra: extra(),
      );

  PhotoSource source() {
    final PhotoSourceRef ref;
    final k = r.nextInt(unknowns ? 3 : 2);
    if (k == 0) {
      ref = LibraryPhotoRef('fe_${base62(12)}', extra: extra());
    } else if (k == 1) {
      ref = MediaPhotoRef(MediaId('md_${base62(12)}'), extra: extra());
    } else {
      ref = UnknownPhotoRef({'kind': 'photoKit', 'asset': 'ph:${base62(8)}'});
    }
    return PhotoSource(
      ref: ref,
      quickHash: chance(0.8) ? base62(40).toLowerCase() : '',
      width: chance(0.9) ? 1 + r.nextInt(8000) : 0,
      height: chance(0.9) ? 1 + r.nextInt(8000) : 0,
      orientation: 1 + r.nextInt(8),
      gamut: PhotoGamut.values[r.nextInt(PhotoGamut.values.length)],
      extra: extra(),
    );
  }

  List<CurvePoint> curve() {
    if (chance(0.6)) return const [];
    final n = 2 + r.nextInt(PhotoRanges.maxCurvePoints - 1);
    final xs = <double>{};
    while (xs.length < n) {
      xs.add(chance(0.3) ? (unit() * 10).roundToDouble() / 10 : unit());
    }
    final sorted = xs.toList()..sort();
    return [for (final x in sorted) CurvePoint(x, unit())];
  }

  PhotoGeometry geometry() {
    final x = chance(0.5) ? 0.0 : unit() * 0.5;
    final y = chance(0.5) ? 0.0 : unit() * 0.5;
    final w = PhotoRanges.minCropSize + unit() * (1 - x - PhotoRanges.minCropSize);
    final h = PhotoRanges.minCropSize + unit() * (1 - y - PhotoRanges.minCropSize);
    return PhotoGeometry(
      crop: chance(0.3) ? PhotoCrop.full : PhotoCrop(x, y, w, h),
      aspect: PhotoAspect.values[r.nextInt(PhotoAspect.values.length)],
      quarterTurns: r.nextInt(4),
      straighten: v(PhotoRanges.straighten),
      keystoneH: v(PhotoRanges.keystone),
      keystoneV: v(PhotoRanges.keystone),
      flipH: chance(0.3),
      flipV: chance(0.2),
      extra: extra(),
    );
  }

  PhotoMask mask(int i) {
    final kinds = unknowns ? 5 : 4;
    final PhotoMaskShape shape = switch (r.nextInt(kinds)) {
      0 => LinearMaskShape(x0: unit(), y0: unit(), x1: unit(), y1: unit(), extra: extra()),
      1 => RadialMaskShape(cx: unit(), cy: unit(), rx: 0.01 + unit() * 0.9, ry: 0.01 + unit() * 0.9, angle: chance(0.5) ? 0 : unit() * 180, extra: extra()),
      2 => () {
          final a = unit(), b = unit();
          return LuminanceMaskShape(lo: min(a, b), hi: max(a, b), soft: chance(0.5) ? 0 : unit(), extra: extra());
        }(),
      3 => BrushMaskShape(strokes: [
          for (var s = 0, n = 1 + r.nextInt(3); s < n; s++)
            BrushStroke(
              points: [for (var k = 0, m = 1 + r.nextInt(6); k < m; k++) CurvePoint(unit(), unit())],
              radius: 0.001 + unit() * 0.2,
              hardness: chance(0.5) ? 0.5 : unit(),
              erase: chance(0.3),
              extra: extra(),
            ),
        ], extra: extra()),
      _ => UnknownMaskShape('gradientMesh', {'cells': [1, 2, 3], 'w': unit()}),
    };
    return PhotoMask(
      id: 'mk_${base62(10)}$i',
      shape: shape,
      feather: v(PhotoRanges.feather),
      invert: chance(0.3),
      op: chance(0.3) ? PhotoMaskOp.subtract : PhotoMaskOp.add,
      adjustments: LocalAdjustments(
        exposure: v(PhotoRanges.localExposure),
        contrast: v(PhotoRanges.localSigned),
        temperature: v(PhotoRanges.localTemperature),
        saturation: v(PhotoRanges.localSigned),
        sharpness: v(PhotoRanges.localSigned),
        extra: extra(),
      ),
      extra: extra(),
    );
  }
}
