// OWNER: VED-02
//
// The `.dvphoto` codec (ARCH v1.2 §5.7, BUILD_PLAN v1.2 VED-02): every fixture round trips, unknown
// keys are kept, a newer `minReader` is refused, a newer schema with an old `minReader` opens
// read-only, seeded random recipes survive encode → decode, decode clamps and repairs instead of
// refusing, and the header protects the body (length and checksum).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_editor_core/codec.dart' show SchemaCompatibility;
import 'package:dovo_editor_core/model.dart' show MediaId;
import 'package:dovo_editor_core/photo.dart';
import 'package:dovo_editor_core/testing.dart' show randomRecipe;
import 'package:dovo_photo/editor.dart';
import 'package:flutter_test/flutter_test.dart';

// The fixtures sit with the recipe codec in dovo_editor_core; the schema test reads their bodies too.
const String _dir = '../dovo_editor_core/test/fixtures/photos';

Uint8List fixture(String name) => File('$_dir/$name').readAsBytesSync();

String bodyLine(Uint8List doc) => utf8.decode(doc).split('\n')[1];

const PhotoRecipeCodec codec = PhotoRecipeCodec();

void main() {
  group('fixtures round trip', () {
    for (final name in ['minimal.dvphoto', 'media_ref.dvphoto', 'kitchen_sink.dvphoto']) {
      test('$name: canonical body re-encodes byte for byte', () {
        final doc = fixture(name);
        final read = PhotoDocument.decode(doc);
        expect(read.warnings, isEmpty);
        expect(read.readOnly, isFalse);
        expect(read.compatibility, SchemaCompatibility.current);
        expect(codec.encode(read.recipe), bodyLine(doc));
        final again = PhotoDocument.decode(PhotoDocument.encode(read.recipe, app: '1.0.0+1', savedAt: DateTime.utc(2026, 11, 23)));
        expect(again.recipe, read.recipe);
      });
    }

    test('every fixture this build can read decodes, re-encodes and decodes to the same recipe', () {
      for (final f in Directory(_dir).listSync().whereType<File>().where((f) => f.path.endsWith('.dvphoto'))) {
        final name = f.uri.pathSegments.last;
        final PhotoDocumentRead read;
        try {
          read = PhotoDocument.decode(f.readAsBytesSync());
        } on PhotoFormatException catch (e) {
          expect(e.issue, anyOf(PhotoFormatIssue.needsNewerApp, PhotoFormatIssue.unsupportedOld), reason: name);
          continue;
        }
        final bytes = PhotoDocument.encode(read.recipe);
        expect(PhotoDocument.isIntact(bytes), isTrue, reason: name);
        final again = PhotoDocument.decode(bytes);
        expect(again.recipe, read.recipe, reason: name);
        expect(again.warnings.where((w) => w.code != PhotoDecodeCodes.unknownVariant), isEmpty,
            reason: '$name: a repaired recipe needs no further repair');
        expect(codec.encode(again.recipe), codec.encode(read.recipe), reason: name);
      }
    });

    test('kitchen sink decodes to the expected values', () {
      final r = PhotoDocument.decode(fixture('kitchen_sink.dvphoto')).recipe;
      expect(r.id, PhotoId('ph_7Gq2Lm9Xc4Rt'));
      expect(r.source.ref, const LibraryPhotoRef('fe_A1b2C3d4E5f6'));
      expect(r.source.orientation, 6);
      expect(r.source.orientedWidth, 3024);
      expect(r.source.gamut, PhotoGamut.p3);
      expect(r.tone.exposure, 0.35);
      expect(r.tone.contrast, 1.1);
      expect(r.color.temperature, 5600);
      expect(r.color.tint, 4);
      expect(r.hsl[HslBand.orange], const HslShift(hue: -2, saturation: 5, luminance: 8));
      expect(r.hsl[HslBand.blue].saturation, -12.5);
      expect(r.hsl[HslBand.red], HslShift.identity);
      expect(r.curves.rgb, const [CurvePoint(0, 0), CurvePoint(0.25, 0.22), CurvePoint(1, 1)]);
      expect(r.curves.red, isEmpty);
      expect(r.geometry.crop, const PhotoCrop(0.05, 0.05, 0.9, 0.9));
      expect(r.geometry.aspect, PhotoAspect.portrait4x5);
      expect(r.geometry.quarterTurns, 1);
      expect(r.geometry.flipH, isTrue);
      expect(r.masks.map((m) => m.shape.type), ['radial', 'linear', 'luminance', 'brush']);
      expect(r.masks[0].adjustments, const LocalAdjustments(exposure: 0.3, temperature: -200, saturation: 0.1));
      expect(r.masks[1].invert, isTrue);
      expect(r.masks[2].op, PhotoMaskOp.subtract);
      final brush = r.masks[3].shape as BrushMaskShape;
      expect(brush.strokes, hasLength(2));
      expect(brush.strokes[1].erase, isTrue);
      expect(brush.strokes[1].hardness, 0.5);
      expect(r.lut, const PhotoLut('teal_and_orange_cinematic', amount: 0.8));
      expect(r.fx.grain, const GrainSpec(amount: 0.08, seed: 42));
      expect(r.overlays.single.type, 'text');
      expect(r.beauty!['master'], 0.6);
      expect(r.export, const PhotoExportDefaults(format: PhotoExportFormat.heic, maxLongSide: 4096, metadata: PhotoMetadataMode.noLocation));
      expect(r.presetRef, 'pp_warmFilm');
      expect(r.hasNoEdits, isFalse);
    });

    test('the minimal fixture (ARCH header without checksum) is the identity recipe', () {
      final read = PhotoDocument.decode(fixture('minimal.dvphoto'));
      expect(read.header.bodySha256, isNull);
      expect(read.recipe.hasNoEdits, isTrue);
      expect(read.recipe.export, PhotoExportDefaults.standard);
    });

    test('a media reference keeps its MediaId', () {
      final r = PhotoDocument.decode(fixture('media_ref.dvphoto')).recipe;
      expect(r.source.ref, MediaPhotoRef(MediaId('md_Q9w8E7r6T5y4')));
      expect(r.export.quality, 1);
    });
  });

  group('unknown keys are preserved', () {
    test('at every level, plus an unknown source kind and an unknown mask type', () {
      final doc = fixture('unknown_keys.dvphoto');
      final read = PhotoDocument.decode(doc);
      final r = read.recipe;
      expect(r.source.ref, isA<UnknownPhotoRef>());
      expect(r.source.ref.kind, 'photoKit');
      expect(r.source.extra, {'capturedWith': 'futureField'});
      expect(r.tone.extra, {'glow': 0.4});
      expect(r.hsl.extra.keys, ['teal']);
      expect(r.hsl[HslBand.red].extra, {'hueRange': 2});
      expect(r.masks[0].shape, isA<UnknownMaskShape>());
      expect(r.masks[0].adjustments.extra, {'bloom': 0.2});
      expect(r.masks[0].extra, {'label': 'x'});
      expect(r.masks[1].shape.extra, {'shape': 'squircle'});
      expect(r.fx.extra.keys, ['halation']);
      expect(r.export.extra, {'colorProfile': 'displayP3'});
      expect(r.extra.keys, ['futureTopLevel', 'history']);
      expect(read.warnings.map((w) => w.code), containsAll([PhotoDecodeCodes.unknownVariant]));
      // Nothing is lost: the re-encoded body equals the original as JSON (key order may be
      // canonicalized).
      final original = jsonDecode(bodyLine(doc));
      final reencoded = jsonDecode(codec.encode(r));
      expect(photoJsonEquality.equals(reencoded, original), isTrue, reason: '${codec.encode(r)}\n${bodyLine(doc)}');
    });

    test('model values are deeply unmodifiable', () {
      final r = PhotoDocument.decode(fixture('unknown_keys.dvphoto')).recipe;
      expect(() => (r.extra['futureTopLevel']! as Map)['v'] = 3, throwsUnsupportedError);
      expect(() => (r.extra['history']! as List).add(4), throwsUnsupportedError);
      expect(() => r.masks.add(r.masks.first), throwsUnsupportedError);
    });
  });

  group('schema classification (D-12)', () {
    test('a newer minReader is refused from the header alone', () {
      final doc = fixture('newer_min_reader.dvphoto');
      expect(PhotoDocument.classify(doc), SchemaCompatibility.needsNewerApp);
      expect(
        () => PhotoDocument.decode(doc),
        throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.needsNewerApp)),
      );
      // The header alone decides: a garbage body changes nothing.
      final header = utf8.decode(doc).split('\n').first;
      final garbled = Uint8List.fromList(utf8.encode('$header\n{not json'));
      expect(() => PhotoDocument.decode(garbled), throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.needsNewerApp)));
    });

    test('a newer schema with an old minReader opens read-only and keeps its new keys', () {
      final read = PhotoDocument.decode(fixture('newer_schema_readonly.dvphoto'));
      expect(read.compatibility, SchemaCompatibility.readOnlyNewer);
      expect(read.readOnly, isTrue);
      expect(read.recipe.tone.exposure, 1);
      expect(read.recipe.extra.keys, ['relight']);
    });

    test('a schema below the first photo schema is unsupported', () {
      expect(() => PhotoDocument.decode(fixture('old_schema.dvphoto')),
          throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.unsupportedOld)));
    });

    test('the photo migration chain is empty and targets schema 1', () {
      expect(photoMigrations.chain, isEmpty);
      expect(photoMigrations.target, currentPhotoSchema);
      expect(photoMigrations.classify(schema: 1, minReader: 1), SchemaCompatibility.current);
    });
  });

  group('random recipes', () {
    test('500 seeded recipes survive encode → decode exactly (canonical bytes are stable)', () {
      for (var seed = 0; seed < 500; seed++) {
        final r = randomRecipe(seed, unknowns: seed.isOdd);
        final doc = PhotoDocument.encode(r, app: '1.0.0+1', savedAt: DateTime.utc(2026));
        final read = PhotoDocument.decode(doc);
        expect(read.recipe, r, reason: 'seed $seed');
        expect(read.recipe.hashCode, r.hashCode, reason: 'seed $seed');
        final unexpected = read.warnings.where((w) => w.code != PhotoDecodeCodes.unknownVariant);
        expect(unexpected, isEmpty, reason: 'seed $seed: canonical values need no repair');
        expect(PhotoDocument.encode(read.recipe, app: '1.0.0+1', savedAt: DateTime.utc(2026)), doc, reason: 'seed $seed');
      }
    });

    test('clip form (ph, VED-15) leaves out id, source and export and decodes with fallbacks', () {
      for (var seed = 0; seed < 100; seed++) {
        final r = randomRecipe(seed);
        final j = codec.toJson(r, forClip: true);
        expect(j.keys, isNot(anyOf(contains('id'), contains('source'), contains('export'))));
        final back = codec.decodeJson(jsonDecode(jsonEncode(j)) as Map<String, Object?>, fallbackId: r.id, fallbackSource: r.source).recipe;
        expect(back, r.copyWith(export: PhotoExportDefaults.standard), reason: 'seed $seed');
      }
    });
  });

  group('repair on decode', () {
    test('out-of-range and malformed values are clamped or dropped, never refused', () {
      final read = PhotoDocument.decode(fixture('repair_needed.dvphoto'));
      final r = read.recipe;
      expect(r.source.width, 0);
      expect(r.source.orientation, 1);
      expect(r.source.gamut, PhotoGamut.srgb);
      expect(r.tone, const ToneAdjustments(exposure: 5, contrast: 0.5, dehaze: -1));
      expect(r.color, const ColorAdjustments(temperature: 2000, vibrance: 2));
      expect(r.hsl.bands.keys, [HslBand.green]);
      expect(r.hsl[HslBand.green].hue, 100);
      expect(r.curves.rgb, const [CurvePoint(0, 0), CurvePoint(0.5, 0.6), CurvePoint(1, 1)]);
      expect(r.curves.red, isEmpty, reason: 'a one-point curve is the identity');
      expect(r.geometry.crop.x, closeTo(0.8, 1e-12));
      expect(r.geometry.crop.y, 0);
      expect(r.geometry.crop.width, closeTo(0.2, 1e-12));
      expect(r.geometry.crop.height, 1);
      expect(r.geometry.aspect, PhotoAspect.original);
      expect(r.geometry.quarterTurns, 3, reason: '270 degrees read as three quarter turns');
      expect(r.geometry.straighten, 45);
      expect(r.geometry.flipH, isFalse);
      expect(r.masks, hasLength(maxPhotoMasks));
      expect(r.masks.map((m) => m.id).toSet(), hasLength(maxPhotoMasks), reason: 'ids unique after repair');
      expect(r.masks.every((m) => isValidPhotoMaskId(m.id)), isTrue);
      expect((r.masks[0].shape as RadialMaskShape).rx, 0.001);
      final luma = r.masks[1].shape as LuminanceMaskShape;
      expect([luma.lo, luma.hi], [0.1, 0.9]);
      expect(r.masks[2].shape, const LinearMaskShape(x0: 0.5, y0: 0, x1: 0.5, y1: 1), reason: 'missing geometry gets defaults');
      expect(r.lut, isNull);
      expect(r.fx.grain, const GrainSpec(amount: 1));
      expect(r.overlays.map((o) => o.type), ['text']);
      expect(r.beauty, isNull);
      expect(r.export, const PhotoExportDefaults(quality: 0.1));
      expect(r.presetRef, isNull);
      final codes = read.warnings.map((w) => w.code).toSet();
      expect(codes, containsAll([
        PhotoDecodeCodes.clamped,
        PhotoDecodeCodes.wrongType,
        PhotoDecodeCodes.unknownEnum,
        PhotoDecodeCodes.dropped,
        PhotoDecodeCodes.truncated,
        PhotoDecodeCodes.idRepaired,
        PhotoDecodeCodes.curveRepaired,
      ]));
    });

    test('a missing id uses the fallback; without one the body is refused', () {
      final body = {'source': {'ref': {'kind': 'library', 'id': 'fe_X1'}}};
      expect(codec.decodeJson(body, fallbackId: PhotoId('ph_Fallback1')).recipe.id, PhotoId('ph_Fallback1'));
      expect(() => codec.decodeJson(body), throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.badBody)));
      expect(() => codec.decodeJson({'id': 'ph_NoSource1'}), throwsA(isA<PhotoFormatException>()));
      expect(() => codec.decode('[1,2]'), throwsA(isA<PhotoFormatException>()));
      expect(() => codec.decode('{nope'), throwsA(isA<PhotoFormatException>()));
    });

    test('non-finite or wrong-typed numbers fall back to the default', () {
      final r = codec.decodeJson({
        'id': 'ph_Numbers0001',
        'source': {'ref': {'kind': 'library', 'id': 'fe_X1'}},
        'tone': {'exp': true, 'con': null, 'hi': [1]},
        'geom': {'rot90': 1.5, 'crop': [0, 0, 'w', 1]},
      });
      expect(r.recipe.tone, ToneAdjustments.identity);
      expect(r.recipe.geometry, PhotoGeometry.identity);
      expect(r.warnings.map((w) => w.path), containsAll(['tone.exp', 'tone.hi', 'geom.rot90', 'geom.crop']));
    });
  });

  group('header and integrity', () {
    final recipe = randomRecipe(7);

    test('the header line carries format, schema, minReader, app, savedAt and the body checksum', () {
      final doc = PhotoDocument.encode(recipe, app: '1.0.0+1', savedAt: DateTime.utc(2026, 11, 23, 9));
      final header = jsonDecode(utf8.decode(doc).split('\n').first) as Map<String, Object?>;
      expect(header.keys, ['format', 'schema', 'minReader', 'app', 'savedAt', 'bodyBytes', 'bodySha256']);
      expect(header['format'], photoFormatName);
      expect(header['schema'], 1);
      expect(header['minReader'], 1);
      expect(utf8.decode(doc).endsWith('\n'), isTrue);
      expect(PhotoDocument.readHeader(doc).savedAt, DateTime.utc(2026, 11, 23, 9));
    });

    test('truncated, bit-flipped and trailing data are detected', () {
      final doc = PhotoDocument.encode(recipe);
      expect(PhotoDocument.isIntact(doc), isTrue);
      expect(PhotoDocument.isIntact(Uint8List.sublistView(doc, 0, doc.length - 1)), isTrue, reason: 'the final newline is optional');
      final truncated = Uint8List.sublistView(doc, 0, doc.length - 10);
      expect(() => PhotoDocument.decode(truncated), throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.truncated)));
      final flipped = Uint8List.fromList(doc);
      flipped[flipped.length - 5] ^= 0x01;
      expect(PhotoDocument.isIntact(flipped), isFalse);
      expect(() => PhotoDocument.decode(flipped), throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.checksumMismatch)));
      final trailing = Uint8List.fromList([...doc, ...utf8.encode('{}\n')]);
      expect(() => PhotoDocument.decode(trailing), throwsA(isA<PhotoFormatException>().having((e) => e.issue, 'issue', PhotoFormatIssue.trailingData)));
    });

    test('headers of other formats and broken headers are rejected', () {
      for (final bad in ['', '{"format":"dovo.editor.project","schema":2,"minReader":1}\n{}', 'not json\n{}', '{"format":"dovo.photo","schema":"1","minReader":1}\n{}']) {
        expect(PhotoDocument.isIntact(Uint8List.fromList(utf8.encode(bad))), isFalse, reason: bad);
        expect(() => PhotoDocument.decode(Uint8List.fromList(utf8.encode(bad))), throwsA(isA<PhotoFormatException>()), reason: bad);
      }
    });

    test('without a checksum a body that is not JSON is not intact', () {
      expect(PhotoDocument.isIntact(Uint8List.fromList(utf8.encode('{"format":"dovo.photo","schema":1,"minReader":1}\n{"id":'))), isFalse);
    });
  });
}
