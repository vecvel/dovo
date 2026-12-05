// Make GIF (ENGINE_TODO §3D) through the shared screen on the fake engine: each photo fitted to a
// frame first, then joined in order with its delay; the options in the chain (format, loop, size,
// fit, colours, boomerang, per-frame delays, a dragged order); the animated preview; the name; a
// failing run; and the surface matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

Future<void> _slide(WidgetTester tester, QuickToolHarness h, Key key, double value) async {
  final slider = find.descendant(of: find.byKey(key), matching: find.byType(DovoSlider));
  await h.reveal(tester, slider);
  tester.widget<DovoSlider>(slider).onChanged!(value);
  await h.settle(tester);
}

void main() {
  group('Make GIF', () {
    setUp(clearGifFrameCache);

    testWidgets('fits each photo to a frame, then joins them in order as a looping GIF', (tester) async {
      final h = QuickToolHarness();
      final photos = [h.photo('a.jpg', folder: 'trip'), h.photo('b.jpg', width: 3000, height: 4000), h.photo('c.jpg')];
      await h.pump(tester, makeGifTool, photos);
      expect(find.byKey(QuickToolKeys.format), findsNothing, reason: 'the tool has its own format chips');
      await h.run(tester);

      final chain = _saved(h);
      final out = chain.output!;
      expect((out.format, out.frames, out.loops, out.colours, out.dither), (ImageFileFormat.gif, ImageFrames.animation, 0, 256, ImageDither.floydSteinberg));
      expect([for (final f in chain.frames) (f.input, f.delay.inMilliseconds)], [(0, 500), (1, 500), (2, 500)]);
      final frames = [for (final s in h.fake.saved) if (s.$2 == null) s.$1];
      expect(frames.length, greaterThanOrEqualTo(3));
      final made = frames.sublist(frames.length - 3);
      expect(made.every((f) => f.ops.single is ImageLayer), isTrue, reason: 'a photo on its frame');
      expect(made[1].ops.single, isA<ImageLayer>().having((l) => l.x, 'centred across', greaterThan(0)), reason: 'the portrait photo is fitted');
      expect(h.librarySaves.single.$1.name, 'a animation.gif');
      expect(h.librarySaves.single.$1.folder?.value, 'fd_trip');
      expect(h.fake.openSources, 0);
    });

    testWidgets('the options change the animation', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, makeGifTool, [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')]);
      await h.tap(tester, find.byKey(MakeGifKeys.loop(GifLoop.three)));
      await h.tap(tester, find.byKey(MakeGifKeys.colours(GifColours.smallest)));
      await h.tap(tester, find.byKey(MakeGifKeys.boomerang));
      await _slide(tester, h, MakeGifKeys.delay, 1230);
      await h.run(tester);
      var chain = _saved(h);
      expect((chain.output!.loops, chain.output!.colours, chain.output!.dither), (2, 48, ImageDither.ordered));
      expect([for (final f in chain.frames) f.input], [0, 1, 2, 1], reason: 'boomerang plays back without repeating the ends');
      expect(chain.frames.every((f) => f.delay.inMilliseconds == 1250), isTrue, reason: 'delays in steps of 50 ms');
      await h.tap(tester, find.byKey(QuickResultKeys.open));

      await h.tap(tester, find.byKey(MakeGifKeys.format(GifFormat.apng)));
      expect(find.byKey(MakeGifKeys.colours(GifColours.best)), findsNothing, reason: 'an animated PNG has every colour');
      await h.tap(tester, find.byKey(MakeGifKeys.size(320)));
      await h.tap(tester, find.byKey(MakeGifKeys.fit(GifFit.fill)));
      await h.run(tester);
      chain = _saved(h);
      expect((chain.output!.format, chain.output!.colours), (ImageFileFormat.png, 0));
      final frame = [for (final s in h.fake.saved) if (s.$2 == null) s.$1].last;
      final layer = frame.ops.single as ImageLayer;
      expect(layer.ops.last, isA<ImageCrop>(), reason: 'fill cuts the edges');
      expect(h.librarySaves.last.$1.name, 'a animation.png');
    });

    testWidgets('frames may have their own delays; a dragged order is kept', (tester) async {
      final h = QuickToolHarness();
      final photos = [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')];
      await h.pump(tester, makeGifTool, photos);
      await h.tap(tester, find.byKey(MakeGifKeys.perFrame));
      await h.tap(tester, find.byKey(MakeGifKeys.frame(1)));
      expect(find.text('Frame 2'), findsOneWidget);
      await _slide(tester, h, MakeGifKeys.delay, 2000);
      await h.run(tester);
      expect([for (final f in _saved(h).frames) f.delay.inMilliseconds], [500, 2000, 500]);

      const settings = MakeGifSettings();
      final moved = settings.copyWith(order: [photos[2], photos[0]]);
      expect(moved.ordered(photos), [photos[2], photos[0], photos[1]], reason: 'photos not dragged keep their place after');
      expect(moved.ordered([photos[0], photos[1]]), [photos[0], photos[1]], reason: 'a removed photo leaves the order');
      expect(gifSequence(2, boomerang: true), [0, 1]);
    });

    testWidgets('the preview plays every frame as saved, small', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, makeGifTool, [h.photo('a.jpg'), h.photo('b.jpg')]);
      expect(h.fake.calls, contains('frames'), reason: 'the saved animation is read back frame by frame');
      final encoded = [for (final s in h.fake.saved) if (s.$2 == null) s.$1];
      final frame = encoded.firstWhere((c) => c.ops.isNotEmpty);
      final layer = frame.ops.single as ImageLayer;
      expect((layer.ops[1] as ImageResize).width, lessThanOrEqualTo(gifPreviewSide));
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a run that fails says so and saves nothing', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, makeGifTool, [h.photo('a.jpg'), h.photo('b.jpg')]);
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await h.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(find.text('The photo is too large.'), findsOneWidget);
      expect(h.librarySaves, isEmpty);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, makeGifTool, [h.photo('First photo with a long name.jpg'), h.photo('b.jpg'), h.photo('c.jpg')], surface: surface);
        await h.tap(tester, find.byKey(MakeGifKeys.perFrame));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
