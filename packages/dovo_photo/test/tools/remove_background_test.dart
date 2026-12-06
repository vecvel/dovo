// Remove background (ENGINE_TODO §3D) through the shared screen on the fake engine: each background
// in the chain, Keep text, the soft and moved edge as a matte made first, many photos, signature mode (one
// photo, cropped clear ink, Saved signatures), a failing file, the catalog's subject rule and the
// surface matrix with the owner's UI rules; and the mattes' pure parts.

import 'dart:typed_data';

import 'package:dovo_photo/src/tools/remove_background/background_mattes.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

List<ImageChain> _encoded(QuickToolHarness h) => [for (final s in h.fake.saved) if (s.$2 == null) s.$1];

ImageShape? _behind(ImageChain chain) {
  for (final op in chain.ops) {
    if (op is ImageShape && op.paint.operator == ImageOperator.destinationOver) return op;
  }
  return null;
}

void main() {
  group('Remove background', () {
    testWidgets('a clear background keeps the subject as a PNG named "cutout"', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('beach.jpg', folder: 'trip')]);
      expect(find.text('Remove background'), findsWidgets);
      await h.run(tester);
      final chain = _saved(h);
      expect(chain.ops.first, isA<ImageOrient>());
      expect(chain.ops.whereType<ImageSubject>(), hasLength(1));
      expect(_behind(chain), isNull);
      expect(chain.output!.format, ImageFileFormat.png);
      expect(h.librarySaves.single.$1.name, 'beach cutout.png');
      expect(h.librarySaves.single.$1.folder?.value, 'fd_trip');
      expect(_encoded(h), isEmpty, reason: 'a sharp edge needs no matte of its own');
      expect(h.fake.openSources, 0);
    });

    testWidgets('Keep text is on at first and off when switched off; hidden where the engine finds no text', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('sign.jpg')]);
      await h.run(tester);
      expect(_saved(h).ops.whereType<ImageSubject>().single.keepText, isTrue);
      await h.tap(tester, find.byKey(QuickResultKeys.open));

      await h.tap(tester, find.byKey(RemoveBackgroundKeys.keepText));
      await h.run(tester);
      expect(_saved(h).ops.whereType<ImageSubject>().single.keepText, isFalse);

      final plain = QuickToolHarness(engine: FakeImageEngine(features: const ImageFeatures(subject: true, things: true)));
      await plain.pump(tester, removeBackgroundTool, [plain.photo('sign.jpg')]);
      expect(find.byKey(RemoveBackgroundKeys.keepText), findsNothing);
    });

    testWidgets('white, a colour and green screen go behind the subject', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('beach.jpg')]);
      for (final (mode, colour) in [
        (BackgroundMode.white, const ImageColour(1, 1, 1)),
        (BackgroundMode.greenScreen, const ImageColour(0, 0xB1 / 255, 0x40 / 255)),
        (BackgroundMode.colour, const ImageColour(0xDC / 255, 0xE8 / 255, 0xF5 / 255)),
      ]) {
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(mode)));
        await h.run(tester);
        expect(_behind(_saved(h))?.colour, colour, reason: mode.name);
        await h.tap(tester, find.byKey(QuickResultKeys.open));
      }
      expect(find.byKey(RemoveBackgroundKeys.colour), findsOneWidget, reason: 'Colour shows its swatch');
    });

    testWidgets('a soft or moved edge is a matte made first, read back as input 1', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('beach.jpg')]);
      final slider = find.descendant(of: find.byKey(RemoveBackgroundKeys.softness), matching: find.byType(DovoSlider));
      await h.reveal(tester, slider);
      tester.widget<DovoSlider>(slider).onChanged!(4);
      await h.settle(tester);
      final matte = _encoded(h).last;
      expect(matte.ops.whereType<ImageSubject>(), hasLength(1), reason: 'the preview made the matte from the subject');
      expect(matte.ops.whereType<ImageResize>().length, greaterThanOrEqualTo(2), reason: 'blurred by shrinking and growing');
      expect(matte.ops.last, isA<ImageLut>());
      await h.run(tester);
      final chain = _saved(h);
      final m = chain.ops.whereType<ImageMatte>().single;
      expect((m.input, m.source, m.invert), (1, ImageMatteSource.luminance, false));
      expect(chain.ops.whereType<ImageSubject>(), isEmpty);
      expect(h.fake.openSources, lessThanOrEqualTo(1), reason: 'the made matte is closed; only the preview keeps its photo');
    });

    testWidgets('many photos make one cutout each', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('a.jpg'), h.photo('b.heic', format: 'heif'), h.photo('c.png', format: 'png')]);
      expect(find.text('Remove 3 backgrounds'), findsOneWidget);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['a cutout.png', 'b cutout.png', 'c cutout.png']);
    });

    testWidgets('signature mode makes clear cropped ink of the photo on screen and adds it to Saved signatures', (tester) async {
      final added = <Uint8List>[];
      final h = QuickToolHarness();
      await h.pump(
        tester,
        removeBackgroundTool,
        [h.photo('note.jpg'), h.photo('other.jpg')],
        overrides: [savedSignatureAdderProvider.overrideWithValue((png) async => added.add(png))],
      );
      await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(BackgroundMode.signature)));
      expect(find.byKey(QuickToolKeys.format), findsNothing, reason: 'a signature is always a clear PNG');
      expect(find.textContaining('Works on the photo on screen'), findsOneWidget);
      await h.tap(tester, find.byKey(RemoveBackgroundKeys.ink(SignatureInkColour.black)));
      await h.run(tester);

      expect(h.fake.calls.where((c) => c == 'save'), hasLength(1), reason: 'one photo at a time');
      final chain = _saved(h);
      expect(chain.ops.whereType<ImageCrop>(), hasLength(1));
      expect(chain.ops.whereType<ImageSubject>(), isEmpty, reason: 'ink, not the subject finder');
      final ink = chain.ops.whereType<ImageShape>().single;
      expect(ink.colour, const ImageColour(0x11 / 255, 0x11 / 255, 0x11 / 255));
      final m = chain.ops.whereType<ImageMatte>().single;
      expect((m.source, m.invert), (ImageMatteSource.luminance, true));
      expect((chain.output!.format, chain.output!.keep), (ImageFileFormat.png, ImageMetadataKeep.colourOnly));
      final matte = _encoded(h).last;
      expect(matte.ops.whereType<ImageLayer>().single.paint.blend, ImageBlend.colorDodge, reason: 'the paper evened out');
      expect(h.librarySaves.single.$1.name, 'note signature.png');
      expect(added.single, hasLength(h.savedBytes));
      expect(find.text('Added to Saved signatures.'), findsOneWidget);
    });

    testWidgets('without Saved signatures the switch is hidden; off, nothing is added', (tester) async {
      final added = <Uint8List>[];
      final h = QuickToolHarness();
      await h.pump(tester, removeBackgroundTool, [h.photo('note.jpg')]);
      await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(BackgroundMode.signature)));
      expect(find.byKey(RemoveBackgroundKeys.addToSignatures), findsNothing);

      await h.pump(tester, removeBackgroundTool, [h.photo('note.jpg')], overrides: [savedSignatureAdderProvider.overrideWithValue((png) async => added.add(png))]);
      await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(BackgroundMode.signature)));
      await h.tap(tester, find.byKey(RemoveBackgroundKeys.addToSignatures));
      await h.run(tester);
      expect(added, isEmpty);
      expect(h.librarySaves, hasLength(1));
    });

    testWidgets('a photo that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.platform, 'no subject');
      await h.pump(tester, removeBackgroundTool, [h.photo('cat.jpg'), h.photo('dog.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('cat.jpg'), findsOneWidget);
      expect(find.text('The system couldn’t process it.'), findsOneWidget);
    });

    group('touch-ups', () {
      setUp(CutoutStore.shared.clear);
      tearDown(CutoutStore.shared.clear);

      /// Chooses [tool] and lets the photo's copy and its things load and decode.
      Future<QuickToolHarness> touchUp(WidgetTester tester, CutoutTool tool) async {
        final h = QuickToolHarness();
        await h.pump(tester, removeBackgroundTool, [h.photo('beach.jpg', width: 400, height: 300)]);
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.touchUp(tool)));
        // Back up to the preview (the page builds lazily), and let the copy and its things decode.
        tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
        for (var i = 0; i < 3; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          await h.settle(tester);
        }
        expect(find.byKey(CutoutKeys.layer), findsOneWidget);
        expect(h.fake.calls.where((c) => c == 'subjectThings'), hasLength(1), reason: 'things are found once per photo');
        return h;
      }

      Rect picture(WidgetTester tester) {
        final layer = tester.getRect(find.byKey(CutoutKeys.layer));
        return quickPictureRect(layer.size, 4 / 3).shift(layer.topLeft);
      }

      testWidgets('a brush stroke is drawn live with no engine call, then is one step: undone, redone, and saved as the mask', (tester) async {
        final h = await touchUp(tester, CutoutTool.erase);
        final previews = h.fake.calls.where((c) => c == 'preview').length;
        final r = picture(tester);
        final g = await tester.startGesture(r.center - Offset(r.width / 4, 0));
        for (var i = 0; i < 8; i++) {
          await g.moveBy(Offset(r.width / 16, 0));
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.byKey(CutoutKeys.loupe), findsOneWidget);
        final loupe = tester.getRect(find.byKey(CutoutKeys.loupe));
        expect(loupe.contains(r.center + Offset(r.width / 4, 0)), isFalse, reason: 'never under the finger');
        expect(h.fake.calls.where((c) => c == 'preview'), hasLength(previews), reason: 'painted in Flutter while the finger is down');
        await g.up();
        await h.settle(tester);
        expect(find.byKey(CutoutKeys.loupe), findsNothing);

        Future<ImageChain> save() async {
          await h.run(tester);
          final chain = _saved(h);
          await h.tap(tester, find.byKey(QuickResultKeys.open));
          return chain;
        }

        var chain = await save();
        expect(chain.ops.whereType<ImageMatte>().single.source, ImageMatteSource.luminance, reason: 'the stroke’s mask is input 1');
        expect(chain.ops.whereType<ImageSubject>(), isEmpty);
        expect(chain.output!.format, ImageFileFormat.png, reason: 'clear stays see-through');

        await h.tap(tester, find.byKey(RemoveBackgroundKeys.undo));
        chain = await save();
        expect(chain.ops.whereType<ImageSubject>(), hasLength(1), reason: 'undone: the automatic cut-out');
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.redo));
        chain = await save();
        expect(chain.ops.whereType<ImageMatte>(), hasLength(1), reason: 'redone');
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.startOver));
        chain = await save();
        expect(chain.ops.whereType<ImageSubject>(), hasLength(1), reason: 'started over');
      });

      testWidgets('two fingers zoom the view and paint nothing', (tester) async {
        final h = await touchUp(tester, CutoutTool.erase);
        final r = picture(tester);
        final a = await tester.startGesture(r.center - const Offset(30, 0), pointer: 91);
        final b = await tester.startGesture(r.center + const Offset(30, 0), pointer: 92);
        for (var i = 0; i < 6; i++) {
          await a.moveBy(const Offset(-10, 0));
          await b.moveBy(const Offset(10, 0));
          await tester.pump(const Duration(milliseconds: 40));
        }
        await a.up();
        await b.up();
        await h.settle(tester);
        expect(QuickZoomScope.of(tester.element(find.byKey(CutoutKeys.layer))), greaterThan(1.5));
        await h.run(tester);
        expect(_saved(h).ops.whereType<ImageSubject>(), hasLength(1), reason: 'no stroke was added');
      });

      testWidgets('magic cutout keeps the thing tapped; a tap on nothing says so', (tester) async {
        final h = await touchUp(tester, CutoutTool.magic);
        final r = picture(tester);
        // The fake finds one thing: the photo's left half.
        await tester.tapAt(r.centerRight - Offset(r.width / 8, 0));
        await h.settle(tester);
        expect(find.textContaining('Nothing to keep there'), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
        await tester.tapAt(r.centerLeft + Offset(r.width / 8, 0));
        await h.settle(tester);
        await h.run(tester);
        expect(_saved(h).ops.whereType<ImageMatte>(), hasLength(1), reason: 'the kept thing’s matte is the mask');
        expect(h.fake.lastKeepText, isTrue, reason: 'blocks of text are things to tap');
      });
    });

    test('listed only where the engine finds subjects', () {
      PhotoFlags.debugToolsOverride = true;
      addTearDown(PhotoFlags.debugReset);
      ProviderContainer container(ImageEngine engine) {
        final c = ProviderContainer(overrides: [imageEngineProvider.overrideWithValue(engine)]);
        addTearDown(c.dispose);
        return c;
      }

      expect(container(FakeImageEngine()).read(quickToolsProvider), contains(removeBackgroundTool));
      expect(container(FakeImageEngine(features: ImageFeatures.none)).read(quickToolsProvider), isNot(contains(removeBackgroundTool)));
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, removeBackgroundTool, [h.photo('A beach at dusk with a long name.jpg'), h.photo('b.jpg')],
            surface: surface, overrides: [savedSignatureAdderProvider.overrideWithValue((png) async {})]);
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(BackgroundMode.colour)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        await h.tap(tester, find.byKey(RemoveBackgroundKeys.mode(BackgroundMode.signature)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });

  group('mattes', () {
    test('levels: black up to low, white from high, a ramp between', () {
      final rows = levelsCube(0.25, 0.75).split('\n');
      expect(rows.first, 'LUT_1D_SIZE 256');
      expect(rows[1], '0.00000 0.00000 0.00000');
      expect(rows[256], '1.00000 1.00000 1.00000');
      expect(double.parse(rows[129].split(' ').first), closeTo(0.5, 0.01));
    });

    test('lightness: the eight corners, red fastest', () {
      final rows = lightnessCube().split('\n');
      expect(rows.first, 'LUT_3D_SIZE 2');
      expect(rows[2], '0.21260 0.21260 0.21260', reason: 'pure red');
      expect(rows[8], '1.00000 1.00000 1.00000');
      expect(lightnessCube(invert: true).split('\n')[1], '1.00000 1.00000 1.00000');
    });

    test('a signature: the threshold between ink and paper, the ink bounds padded; no ink crops nothing', () {
      const w = 200, h = 100;
      final bytes = Uint8List(w * h)..fillRange(0, w * h, 250);
      for (var y = 40; y < 60; y++) {
        for (var x = 50; x < 150; x++) {
          bytes[y * w + x] = 30;
        }
      }
      bytes[5 * w + 5] = 10; // a speck
      final ink = measureSignatureInk(ImagePixels(w, h, 1, bytes));
      expect(ink.threshold, inInclusiveRange(30 / 255, 250 / 255));
      expect(ink.left, inInclusiveRange(0.2, 0.25));
      expect(ink.right, inInclusiveRange(0.75, 0.8));
      expect(ink.top, inInclusiveRange(0.3, 0.4));
      expect(ink.bottom, inInclusiveRange(0.6, 0.7));
      final crop = ink.cropOf(4000, 2000);
      expect((crop.x, crop.width > 2000, crop.height < 2000), (ink.left * 4000 ~/ 1, true, true));

      final blank = measureSignatureInk(ImagePixels(w, h, 1, Uint8List(w * h)..fillRange(0, w * h, 240)));
      expect((blank.left, blank.top, blank.right, blank.bottom), (0, 0, 1, 1));
    });

    test('a subject edge: soft widens the ramp, refine moves its middle', () {
      final sharp = SubjectEdge.of(2000, softness: 0, refine: 0);
      final soft = SubjectEdge.of(2000, softness: 10, refine: 0);
      final grown = SubjectEdge.of(2000, softness: 0, refine: 5);
      expect(soft.high - soft.low, greaterThan(sharp.high - sharp.low));
      expect((grown.low + grown.high) / 2, lessThan(0.5), reason: 'a lower threshold takes in more');
      expect(SubjectEdge.of(2000, softness: 0, refine: -5).low, greaterThan(sharp.low));
      expect(fitPixels(4000, 3000, 2000000), (1632, 1224));
      expect(fitSide(4000, 1000, 2048), (2048, 512));
    });
  });
}
