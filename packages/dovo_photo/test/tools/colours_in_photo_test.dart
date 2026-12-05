// Colours in photo (ENGINE_TODO §3D) through the shared screen on the fake engine: the palette
// found through the engine's quantiser, the colour count, copying as hex or RGB, picking a colour on
// the photo, saving the palette card with and without the system's text, a photo whose colours
// can't be found, and the surface matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';
import 'tool_test_steps.dart';

/// Records what is copied.
List<String> _clipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

/// The quantised copies the engine made, as their output.
List<ImageOutput> _quantised(QuickToolHarness h) => [
      for (final s in h.fake.saved)
        if (s.$2 == null && s.$1.output!.colours > 0) s.$1.output!,
    ];

void main() {
  group('Colours in photo', () {
    testWidgets('finds the palette through the quantiser; a tap copies a colour, as hex or RGB', (tester) async {
      final copied = _clipboard(tester);
      final h = QuickToolHarness();
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg')]);
      expect(find.text('Save palette'), findsOneWidget);
      final out = _quantised(h).single;
      expect((out.format, out.colours, out.dither), (ImageFileFormat.png, 6, ImageDither.none));
      // The fake engine's pictures are flat grey: one colour, all of the photo.
      await h.reveal(tester, find.byKey(ColoursKeys.swatch(0)));
      expect(find.text('#808080'), findsOneWidget);
      expect(find.text('100% · 128, 128, 128'), findsOneWidget);
      expect(h.fake.openSources, lessThanOrEqualTo(1), reason: 'only the preview keeps its photo open');
      await h.tap(tester, find.byKey(ColoursKeys.swatch(0)));
      expect(copied, ['#808080']);
      expect(find.text('Copied #808080'), findsOneWidget);
      await h.tap(tester, find.byKey(ColoursKeys.code(ColourCode.rgb)));
      await h.tap(tester, find.byKey(ColoursKeys.swatch(0)));
      expect(copied.last, '128, 128, 128');
    });

    testWidgets('the colour count asks the quantiser again', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg')]);
      await slideTo(tester, h, ColoursKeys.count, 1);
      expect(_quantised(h).last.colours, 12);
    });

    testWidgets('a tap on the photo picks the colour there', (tester) async {
      final copied = _clipboard(tester);
      final h = QuickToolHarness();
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg')]);
      expect(find.byKey(ColoursKeys.picked), findsNothing);
      await tester.tap(find.byKey(ColoursKeys.picker));
      await h.settle(tester);
      await h.tap(tester, find.byKey(ColoursKeys.picked));
      expect(copied, ['#808080']);
    });

    testWidgets('saves the palette card: the photo above its colours, labelled', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg', width: 4800, height: 3600, folder: 'trip')]);
      expect(await chipSelected(tester, h, QuickToolKeys.formatChip(QuickOutputFormat.png)), isTrue);
      await h.run(tester);
      final chain = h.fake.saved.lastWhere((s) => s.$2 != null).$1;
      final (w, height) = canvasOf(chain);
      expect(w, 2400);
      expect(height, greaterThan(1800));
      expect(chain.ops.whereType<ImageLayer>(), hasLength(1));
      expect(chain.ops.whereType<ImageShape>(), hasLength(1), reason: 'one colour, one block');
      expect(chain.ops.whereType<ImageText>().single.text, '#808080');
      final twelve = paletteCardChain(const ImageFileInfo(format: 'png', width: 2400, height: 1800), [for (var i = 0; i < 12; i++) (rgb: i, share: 1 / 12)], text: true);
      for (final t in twelve.ops.whereType<ImageText>()) {
        expect(t.size * 4.2, lessThan(t.maxWidth), reason: 'twelve labels each fit their block');
      }
      expect((h.librarySaves.single.$1.name, h.librarySaves.single.$1.folder?.value), ('beach colours.png', 'fd_trip'));
    });

    testWidgets('without the system’s text the card has no labels', (tester) async {
      final h = QuickToolHarness(engine: FakeImageEngine(features: ImageFeatures.none));
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg')]);
      await h.run(tester);
      expect(h.fake.saved.lastWhere((s) => s.$2 != null).$1.ops.whereType<ImageText>(), isEmpty);
    });

    testWidgets('colours that can’t be found say so, and nothing is saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['encode'] = const ImageEngineException(ImageErrorCode.fault, 'fault');
      await h.pump(tester, coloursInPhotoTool, [h.photo('beach.jpg')]);
      await h.reveal(tester, find.text('The colours couldn’t be found in this photo.'));
      expect(tester.widget<DovoButton>(find.byKey(QuickToolKeys.run)).onPressed, isNull, reason: 'nothing to save');
      await h.run(tester);
      expect(h.librarySaves, isEmpty);
      expect(h.fake.openSources, lessThanOrEqualTo(1));
    });

    test('a palette counts only opaque pixels, the most common first', () {
      final bytes = Uint8List.fromList([
        255, 0, 0, 255, //
        0, 0, 255, 255,
        0, 0, 255, 255,
        9, 9, 9, 0,
      ]);
      expect(paletteOf(ImagePixels(4, 1, 4, bytes)), [(rgb: 0x0000FF, share: 2 / 3), (rgb: 0xFF0000, share: 1 / 3)]);
      final speck = Uint8List(4 * 300)..fillRange(0, 4 * 300, 255);
      speck.setRange(0, 4, [1, 2, 3, 255]);
      expect(paletteOf(ImagePixels(300, 1, 4, speck)), hasLength(1), reason: 'one pixel in 300 is an edge, not a colour');
      expect(colourHex(0x0A0B0C), '#0A0B0C');
      expect(colourRgb(0x0A0B0C), '10, 11, 12');
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, coloursInPhotoTool, [h.photo('A photo of the sea with a long name.jpg')], surface: surface);
        await tester.tap(find.byKey(ColoursKeys.picker));
        await h.settle(tester);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
