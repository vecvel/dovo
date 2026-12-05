// Compress (ENGINE_TODO §3D) through the shared screen on the fake engine: the format each photo
// keeps or gets, the quality and its estimate, fitting a file size (the search and the steps
// down in size), names, a run per target, a failing file, and the surface matrix with the owner's
// UI rules.

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

const _all = ImageFeatures(readHeif: true, writeHeic: true);
const _jpeg = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000);

/// The outputs of the files saved (not the previews' encodes), in order.
List<ImageOutput> _files(QuickToolHarness h) => [for (final s in h.fake.saved) if (s.$2 != null) s.$1.output!];

ImageOutput _out(QuickToolHarness h, [int i = -1]) => i < 0 ? _files(h).last : _files(h)[i];

Future<bool> _selected(WidgetTester tester, QuickToolHarness h, Key key) async {
  await h.reveal(tester, find.byKey(key));
  return tester.widget<DovoChoiceChip>(find.byKey(key)).selected;
}

/// A file whose size falls with the quality and the pixel count: [perPixel] bytes a pixel at 100.
QuickMeasure _model(ImageFileInfo info, {double perPixel = 1.0, List<(int, double)>? log}) => (chain) async {
      final out = chain.output!;
      final resize = chain.ops.whereType<ImageResize>().firstOrNull;
      final pixels = resize == null ? info.displayWidth * info.displayHeight : resize.width * resize.height;
      final scale = resize == null ? 1.0 : resize.width / info.displayWidth;
      log?.add((out.quality, scale));
      final q = out.format == ImageFileFormat.png ? 100 : out.quality;
      return (pixels * perPixel * q / 100).round();
    };

void main() {
  group('Compress', () {
    test('each photo keeps its format where it compresses, or gets the one chosen', () {
      QuickOutputFormat of(String format, CompressFormat f, {ImageFeatures features = _all, bool alpha = false}) =>
          compressFormatOf(ImageFileInfo(format: format, width: 1, height: 1, hasAlpha: alpha), f, features);
      expect(of('heif', CompressFormat.same), QuickOutputFormat.heic);
      expect(of('heif', CompressFormat.same, features: ImageFeatures.none), QuickOutputFormat.jpeg);
      expect(of('png', CompressFormat.same), QuickOutputFormat.png);
      expect(of('bmp', CompressFormat.same), QuickOutputFormat.png);
      expect(of('webp', CompressFormat.same), QuickOutputFormat.jpeg);
      expect(of('webp', CompressFormat.same, alpha: true), QuickOutputFormat.png);
      expect(of('png', CompressFormat.jpeg), QuickOutputFormat.jpeg);
      expect(of('jpeg', CompressFormat.heic), QuickOutputFormat.heic);
      expect(of('jpeg', CompressFormat.heic, features: ImageFeatures.none), QuickOutputFormat.jpeg);
      expect(compressOutputName('beach.heic'), 'beach compressed');
    });

    test('a file size: the best quality that fits, found in a few tries', () async {
      final log = <(int, double)>[];
      // 12 MP at 0.2 bytes a pixel at quality 100: 2.4 MB; 1 MB fits at about 41.
      final chain = await compressToFit(_jpeg, QuickOutputFormat.jpeg,
          maxBytes: 1000000, details: QuickDetails.noLocation, measure: _model(_jpeg, perPixel: 0.2, log: log));
      final q = chain.output!.quality;
      expect(q, inInclusiveRange(36, 41));
      expect(log.length, lessThanOrEqualTo(8));
      expect(chain.ops.whereType<ImageResize>(), isEmpty, reason: 'the quality alone was enough');
      expect(chain.output!.effort, ImagePngEffort.best);
    });

    test('a file size the lowest quality misses: the photo is made smaller too', () async {
      final chain = await compressToFit(_jpeg, QuickOutputFormat.jpeg,
          maxBytes: 100000, details: QuickDetails.none, measure: _model(_jpeg, perPixel: 2));
      final resize = chain.ops.whereType<ImageResize>().single;
      expect(resize.width, lessThan(4000));
      expect(resize.width / resize.height, closeTo(4 / 3, 0.01));
      expect(await _model(_jpeg, perPixel: 2)(chain), lessThanOrEqualTo(100000));
      expect(chain.output!.keep, ImageMetadataKeep.colourOnly);
    });

    test('a lossless format fits by size alone; a tiny photo is saved at the best quality', () async {
      const png = ImageFileInfo(format: 'png', width: 2000, height: 1000);
      final fitted = await compressToFit(png, QuickOutputFormat.png, maxBytes: 500000, details: QuickDetails.all, measure: _model(png));
      expect(await _model(png)(fitted), lessThanOrEqualTo(500000));
      expect(fitted.output!.format, ImageFileFormat.png);
      final small = await compressToFit(_jpeg, QuickOutputFormat.jpeg, maxBytes: 5000000, details: QuickDetails.all, measure: _model(_jpeg, perPixel: 0.1));
      expect(small.output!.quality, compressMaxQuality);
    });

    test('a lossy file never comes out larger than its original', () async {
      // 12 MP at 0.1 bytes a pixel at quality 100: 1.2 MB at 100; the original is 600 KB.
      const small = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000, bytes: 600000);
      final measure = _model(small, perPixel: 0.1);
      final fits = await compressToFit(small, QuickOutputFormat.jpeg, maxBytes: 2000000, details: QuickDetails.all, measure: measure);
      expect(await measure(fits), lessThan(600000), reason: 'under the size asked for, and under the original');
      expect(fits.ops.whereType<ImageResize>(), isEmpty, reason: 'only the quality steps down');
      final log = <(int, double)>[];
      final chosen = await compressToFit(small, QuickOutputFormat.jpeg, top: 40, details: QuickDetails.all, measure: _model(small, perPixel: 0.1, log: log));
      expect((chosen.output!.quality, log.length), (40, 1), reason: 'the quality chosen is already smaller: one try');
      final stepped = await compressToFit(small, QuickOutputFormat.jpeg, top: 90, details: QuickDetails.all, measure: measure);
      expect(stepped.output!.quality, lessThan(50));
      expect(await measure(stepped), lessThan(600000));
      const unknown = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000);
      expect((await compressToFit(unknown, QuickOutputFormat.jpeg, top: 90, details: QuickDetails.all, measure: measure)).output!.quality, 90,
          reason: 'no size to beat: the quality chosen');
    });

    testWidgets('starts at quality 75 keeping the format; the estimate shows under the slider', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, compressPhotoTool, [h.photo('IMG_1.HEIC', format: 'heif', bytes: 3000000)]);
      expect(await _selected(tester, h, CompressPhotoKeys.targetChip(CompressTarget.quality)), isTrue);
      expect(await _selected(tester, h, CompressPhotoKeys.formatChip(CompressFormat.same)), isTrue);
      expect(tester.widget<QuickSliderRow>(find.byKey(CompressPhotoKeys.quality)).value, 75);
      expect(tester.widget<QuickSliderRow>(find.byKey(CompressPhotoKeys.quality)).caption, startsWith('About '));
      expect(find.byKey(QuickToolKeys.format), findsNothing, reason: 'Compress picks each file’s format');
      expect(find.byKey(QuickToolKeys.details), findsOneWidget);
      await h.run(tester);
      expect((_out(h).format, _out(h).quality), (ImageFileFormat.heic, 75));
      expect(h.librarySaves.single.$1.name, 'IMG_1 compressed.heic');
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a photo already smaller than the quality makes it says so and steps down', (tester) async {
      final h = QuickToolHarness();
      // The fake engine's files are 4 bytes: this 3-byte photo beats every quality.
      await h.pump(tester, compressPhotoTool, [h.photo('tiny.jpg', bytes: 3)]);
      expect(tester.widget<QuickSliderRow>(find.byKey(CompressPhotoKeys.quality)).caption, startsWith('Now '));
      await h.run(tester);
      expect(_out(h).quality, compressMinQuality, reason: 'the smallest it can be');
      expect(find.text('Saved 1 photo'), findsOneWidget);
    });

    testWidgets('the quality and the format change the chain; HEIC only where the system writes it', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, compressPhotoTool, [h.photo('a.png', format: 'png'), h.photo('b.jpg')]);
      tester.widget<QuickSliderRow>(find.byKey(CompressPhotoKeys.quality)).onChanged!(40);
      await h.settle(tester);
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      expect([for (final o in _files(h)) o.format], [ImageFileFormat.png, ImageFileFormat.jpeg]);
      expect((_out(h, 0).effort, _out(h, 1).quality), (ImagePngEffort.best, 40));
      expect(h.fileOut.saves.single.$1, ['a compressed.png', 'b compressed.jpg']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final noHeic = QuickToolHarness(engine: FakeImageEngine(features: ImageFeatures.none));
      await noHeic.pump(tester, compressPhotoTool, [noHeic.photo('a.png', format: 'png')]);
      expect(find.byKey(CompressPhotoKeys.formatChip(CompressFormat.heic)), findsNothing);
      await noHeic.tap(tester, find.byKey(CompressPhotoKeys.formatChip(CompressFormat.jpeg)));
      await noHeic.saveTo(tester, QuickSaveTarget.files);
      await noHeic.run(tester);
      expect(_out(noHeic).format, ImageFileFormat.jpeg);
      expect(_out(noHeic).quality, 75);
      expect(noHeic.fileOut.saves.single.$1, ['a compressed.jpg']);
      expect(noHeic.fileOut.saves.single.$2, SaveOutTarget.files);
    });

    testWidgets('a file size measures each photo in memory first, then shows every file’s savings', (tester) async {
      final h = QuickToolHarness()..savedBytes = 1000;
      await h.pump(tester, compressPhotoTool, [h.photo('a.jpg', bytes: 4000), h.photo('b.jpg', bytes: 8000)]);
      await h.tap(tester, find.byKey(CompressPhotoKeys.targetChip(CompressTarget.size)));
      expect(find.byKey(CompressPhotoKeys.quality), findsNothing);
      await h.tap(tester, find.byKey(CompressPhotoKeys.sizeChip(250000)));
      expect(await _selected(tester, h, CompressPhotoKeys.sizeChip(250000)), isTrue);
      h.fake.calls.clear();
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      // The fake's files are 4 bytes: the best quality fits at once.
      expect(h.fake.calls.where((c) => c == 'encode' || c == 'save'), ['encode', 'save', 'encode', 'save']);
      expect(_out(h).quality, compressMaxQuality);
      expect(h.fileOut.shares.single, ['a compressed.jpg', 'b compressed.jpg']);
      expect(find.text(quickSizeChange(4000, 1000)), findsOneWidget);
      expect(find.text(quickSizeChange(8000, 1000)), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(QuickResultKeys.totals)).data, quickSizeChange(12000, 2000));
    });

    testWidgets('a photo that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.invalid, 'damaged');
      await h.pump(tester, compressPhotoTool, [h.photo('broken.jpg'), h.photo('fine.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.byKey(QuickResultKeys.failures), findsOneWidget);
      expect(find.text('broken.jpg'), findsOneWidget);
      expect(find.text('The file is damaged or isn’t a photo.'), findsOneWidget);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, compressPhotoTool, [h.photo('A photo with a rather long name.heic', format: 'heif'), h.photo('b.jpg')], surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        await h.tap(tester, find.byKey(CompressPhotoKeys.targetChip(CompressTarget.size)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
