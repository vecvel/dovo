// Resize (ENGINE_TODO §3D) through the shared screen on the fake engine: the plans for the long
// edge, a percentage and an exact size (proportions kept, Fit, Fill, Stretch), never enlarging
// unless asked, the presets, names and formats, a run per target, a failing file, and the surface
// matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

/// The saved files' chains (not the previews' encodes), in order.
List<ImageChain> _files(QuickToolHarness h) => [for (final s in h.fake.saved) if (s.$2 != null) s.$1];

(int, int)? _resize(ImageChain chain) => switch (chain.ops.whereType<ImageResize>().firstOrNull) {
      final r? => (r.width, r.height),
      null => null,
    };

(int, int, int, int)? _crop(ImageChain chain) => switch (chain.ops.whereType<ImageCrop>().firstOrNull) {
      final c? => (c.x, c.y, c.width, c.height),
      null => null,
    };

Future<void> _number(WidgetTester tester, QuickToolHarness h, Key key, double value) async {
  await h.reveal(tester, find.byKey(key));
  tester.widget<DovoNumberField>(find.byKey(key)).onChanged!(value);
  await h.settle(tester);
}

void main() {
  group('Resize plans', () {
    (int, int, (int, int, int, int)?) plan(int w, int h, ResizeSettings s) {
      final p = resizePlanFor(w, h, s);
      return (p.width, p.height, p.crop);
    }

    test('long edge and percentage keep the shape and never enlarge unless asked', () {
      expect(plan(4000, 3000, const ResizeSettings()), (1920, 1440, null));
      expect(plan(3000, 4000, const ResizeSettings(longEdge: 1080)), (810, 1080, null));
      expect(plan(800, 600, const ResizeSettings()), (800, 600, null));
      expect(plan(800, 600, const ResizeSettings(enlarge: true)), (1920, 1440, null));
      expect(plan(4000, 3000, const ResizeSettings(by: ResizeBy.percent, percent: 25)), (1000, 750, null));
      expect(plan(400, 300, const ResizeSettings(by: ResizeBy.percent, percent: 200)), (400, 300, null));
      expect(plan(400, 300, const ResizeSettings(by: ResizeBy.percent, percent: 200, enlarge: true)), (800, 600, null));
    });

    test('an exact size: proportions kept per photo, Fit inside, Fill trimmed from the middle, Stretch', () {
      const exact = ResizeSettings(by: ResizeBy.exact, width: 1000, height: 1000);
      expect(plan(4000, 3000, exact), (1000, 750, null));
      expect(plan(3000, 4000, exact), (1000, 1333, null));
      const free = ResizeSettings(by: ResizeBy.exact, width: 1080, height: 1920, keepProportions: false);
      expect(plan(4000, 3000, free), (1080, 810, null));
      expect(plan(4000, 3000, free.copyWith(fit: ResizeFit.fill)), (1080, 1920, (1156, 0, 1688, 3000)));
      expect(plan(4000, 3000, free.copyWith(fit: ResizeFit.stretch)), (1080, 1920, null));
    });

    test('an exact size larger than the photo: its own pixels, in the shape asked for', () {
      const story = ResizeSettings(by: ResizeBy.exact, width: 1080, height: 1920, keepProportions: false, fit: ResizeFit.fill);
      expect(plan(800, 600, story), (338, 600, (231, 0, 338, 600)));
      expect(plan(800, 600, story.copyWith(enlarge: true)), (1080, 1920, (231, 0, 338, 600)));
      expect(plan(800, 600, story.copyWith(fit: ResizeFit.fit)), (800, 600, null));
      expect(plan(800, 600, story.copyWith(fit: ResizeFit.stretch)), (338, 600, null));
      expect(resizePlanFor(800, 600, story.copyWith(fit: ResizeFit.fit)).ops(800, 600), isEmpty, reason: 'nothing to do');
      expect(resizeResultLine(800, 600, resizePlanFor(800, 600, story.copyWith(fit: ResizeFit.fit))), 'Stays 800 × 600: saved only for another format or fewer details');
    });
  });

  group('Resize', () {
    testWidgets('starts at a 1920 long edge in the photo’s own format', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('beach.png', format: 'png')]);
      expect(tester.widget<DovoChoiceChip>(find.byKey(ResizePhotoKeys.byChip(ResizeBy.longEdge))).selected, isTrue);
      expect(tester.widget<Text>(find.byKey(ResizePhotoKeys.result)).data, '4000 × 3000 → 1920 × 1440');
      await h.run(tester);
      final chain = _files(h).single;
      expect(_resize(chain), (1920, 1440));
      expect(chain.ops.first, isA<ImageOrient>(), reason: 'upright first');
      expect(chain.output?.format, ImageFileFormat.png);
      expect(h.librarySaves.single.$1.name, 'beach resized.png');
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a long edge chip and the field change the chain', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('a.jpg'), h.photo('b.jpg', width: 3000, height: 4000)]);
      await h.tap(tester, find.byKey(ResizePhotoKeys.edgeChip(1080)));
      expect(tester.widget<Text>(find.byKey(ResizePhotoKeys.result)).data, '4000 × 3000 → 1080 × 810');
      await _number(tester, h, ResizePhotoKeys.longEdge, 1000);
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      expect([for (final c in _files(h)) _resize(c)], [(1000, 750), (750, 1000)]);
      expect(h.fileOut.saves.single.$1, ['a resized.jpg', 'b resized.jpg']);
    });

    testWidgets('a percentage; smaller photos keep their size until enlarging is allowed', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('small.jpg', width: 400, height: 300)]);
      await h.tap(tester, find.byKey(ResizePhotoKeys.byChip(ResizeBy.percent)));
      expect(tester.widget<QuickSliderRow>(find.byKey(ResizePhotoKeys.percent)).max, 100);
      tester.widget<QuickSliderRow>(find.byKey(ResizePhotoKeys.percent)).onChanged!(25);
      await h.settle(tester);
      expect(tester.widget<Text>(find.byKey(ResizePhotoKeys.result)).data, '400 × 300 → 100 × 75');
      await h.tap(tester, find.byKey(ResizePhotoKeys.enlarge));
      expect(tester.widget<QuickSliderRow>(find.byKey(ResizePhotoKeys.percent)).max, 400);
      tester.widget<QuickSliderRow>(find.byKey(ResizePhotoKeys.percent)).onChanged!(250);
      await h.settle(tester);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(_resize(_files(h).single), (1000, 750));
      expect(h.fileOut.saves.single.$1, ['small resized.jpg']);
    });

    testWidgets('an exact width keeps each photo’s shape; a preset fills its own shape', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('wide.jpg'), h.photo('tall.jpg', width: 3000, height: 4000)]);
      await h.tap(tester, find.byKey(ResizePhotoKeys.byChip(ResizeBy.exact)));
      await _number(tester, h, ResizePhotoKeys.width, 1200);
      expect(tester.widget<DovoNumberField>(find.byKey(ResizePhotoKeys.height)).value, 900, reason: 'the photo on screen’s height');
      expect(find.byKey(ResizePhotoKeys.fitChip(ResizeFit.fill)), findsNothing, reason: 'no fit while proportions are kept');
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      expect([for (final c in _files(h)) _resize(c)], [(1200, 900), (1200, 1600)]);
      expect(h.fileOut.shares.single, ['wide resized.jpg', 'tall resized.jpg']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final p = QuickToolHarness();
      await p.pump(tester, resizePhotoTool, [p.photo('wide.jpg')]);
      await p.tap(tester, find.byKey(ResizePhotoKeys.byChip(ResizeBy.exact)));
      await p.tap(tester, find.byKey(ResizePhotoKeys.presetChip(resizePresets[2])));
      expect(tester.widget<DovoChoiceChip>(find.byKey(ResizePhotoKeys.fitChip(ResizeFit.fill))).selected, isTrue);
      expect(tester.widget<DovoSwitchRow>(find.byKey(ResizePhotoKeys.keepProportions)).value, isFalse);
      await p.run(tester);
      final story = _files(p).single;
      expect((_crop(story), _resize(story)), ((1156, 0, 1688, 3000), (1080, 1920)));
      await p.tap(tester, find.byKey(QuickResultKeys.done));

      final s = QuickToolHarness();
      await s.pump(tester, resizePhotoTool, [s.photo('wide.jpg')]);
      await s.tap(tester, find.byKey(ResizePhotoKeys.byChip(ResizeBy.exact)));
      await s.tap(tester, find.byKey(ResizePhotoKeys.keepProportions));
      await _number(tester, s, ResizePhotoKeys.height, 500);
      await s.tap(tester, find.byKey(ResizePhotoKeys.fitChip(ResizeFit.stretch)));
      await s.run(tester);
      expect((_crop(_files(s).single), _resize(_files(s).single)), (null, (1920, 500)));
    });

    testWidgets('a photo already that size is left as it is, not copied', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('done.jpg', width: 1920, height: 1440)]);
      expect(tester.widget<Text>(find.byKey(ResizePhotoKeys.result)).data, 'Stays 1920 × 1440: saved only for another format or fewer details');
      expect(tester.widget<DovoButton>(find.byKey(QuickToolKeys.run)).onPressed, isNull, reason: 'nothing to save');
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.png)));
      expect(tester.widget<DovoButton>(find.byKey(QuickToolKeys.run)).onPressed, isNotNull, reason: 'another format is a new file');
      await h.run(tester);
      expect(_resize(_files(h).single), isNull);
      expect(_files(h).single.output?.format, ImageFileFormat.png);
    });

    testWidgets('a batch saves only the photos that change and says how many were left', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, resizePhotoTool, [h.photo('big.jpg'), h.photo('done.jpg', width: 1920, height: 1080)]);
      await h.run(tester);
      expect([for (final c in _files(h)) _resize(c)], [(1920, 1440)]);
      expect(h.librarySaves.single.$1.name, 'big resized.jpg');
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('1 photo was already that size and is left as it is.'), findsOneWidget);
    });

    testWidgets('a photo that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await h.pump(tester, resizePhotoTool, [h.photo('huge.jpg'), h.photo('fine.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('huge.jpg'), findsOneWidget);
      expect(find.text('The photo is too large.'), findsOneWidget);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, resizePhotoTool, [h.photo('A photo with a rather long name.heic', format: 'heif'), h.photo('b.jpg')], surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        for (final by in [ResizeBy.percent, ResizeBy.exact]) {
          await h.tap(tester, find.byKey(ResizePhotoKeys.byChip(by)));
          expect(tester.takeException(), isNull);
          expectOwnerUiRules(tester);
        }
        await h.tap(tester, find.byKey(ResizePhotoKeys.keepProportions));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        final (width, height) = (find.byKey(ResizePhotoKeys.width), find.byKey(ResizePhotoKeys.height));
        expect((tester.getTopLeft(width).dx, tester.getSize(width).width), (tester.getTopLeft(height).dx, tester.getSize(height).width),
            reason: 'the width and height fields line up');
      });
    }
  });
}
