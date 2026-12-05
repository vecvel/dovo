// GIF to photos (ENGINE_TODO §3D) through the shared screen on the fake engine: every frame, every
// few frames and a range in the chain, one file per frame named in order, PNG or JPEG, many
// animations, a still photo, a failing file, and the surface matrix with the owner's UI rules.

import 'package:dovo_library/core.dart';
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
  group('GIF to photos', () {
    testWidgets('every frame of an animation as a PNG, one file each, named in order', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, gifToPhotosTool, [h.photo('spinner.gif', format: 'gif', width: 320, height: 240, animated: true, folder: 'fun')]);
      expect(tester.widget<Text>(find.byKey(GifToPhotosKeys.source)).data, startsWith('12 frames · 320 × 240 · 12 photos'));
      expect(find.byKey(QuickToolKeys.details), findsNothing);
      await h.run(tester);
      final chain = _saved(h);
      expect(chain.output!.frames, ImageFrames.each);
      expect(chain.output!.format, ImageFileFormat.png);
      expect([for (final f in chain.frames) f.frame], List.generate(12, (i) => i));
      final names = [for (final (item, _) in h.librarySaves) item.name];
      expect(names, [for (var i = 1; i <= 12; i++) 'spinner frame ${'$i'.padLeft(2, '0')}.png']);
      expect(h.librarySaves.every((s) => s.$1.folder?.value == 'fd_fun'), isTrue, reason: 'next to the animation');
      expect(find.text('Saved 12 photos'), findsOneWidget);
      // The animation's size is compared once, on the first frame; the others show their own size.
      expect(find.textContaining('0 bytes'), findsNothing);
    });

    testWidgets('every few frames, or a range, as JPEG', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, gifToPhotosTool, [h.photo('spinner.gif', format: 'gif', animated: true)]);
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.jpeg)));
      await h.tap(tester, find.byKey(GifToPhotosKeys.pick(GifFramePick.step)));
      await _slide(tester, h, GifToPhotosKeys.step, 3);
      expect(tester.widget<Text>(find.byKey(GifToPhotosKeys.source)).data, contains('4 photos'));
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect([for (final f in _saved(h).frames) f.frame], [0, 3, 6, 9]);
      expect(_saved(h).output!.format, ImageFileFormat.jpeg);
      expect(_saved(h).ops.whereType<ImageShape>(), hasLength(1), reason: 'white behind clear parts in a JPEG');
      expect(h.fileOut.saves.single.$1, ['spinner frame 1.jpg', 'spinner frame 2.jpg', 'spinner frame 3.jpg', 'spinner frame 4.jpg']);
      expect(h.fileOut.saves.single.$2, SaveOutTarget.files);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      await h.pump(tester, gifToPhotosTool, [h.photo('spinner.gif', format: 'gif', animated: true)]);
      await h.tap(tester, find.byKey(GifToPhotosKeys.pick(GifFramePick.range)));
      await _slide(tester, h, GifToPhotosKeys.last, 7);
      await _slide(tester, h, GifToPhotosKeys.first, 5);
      await h.run(tester);
      expect([for (final f in _saved(h).frames) f.frame], [4, 5, 6]);
    });

    testWidgets('many animations make their own frames; a still photo makes one', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, gifToPhotosTool, [h.photo('a.gif', format: 'gif', animated: true), h.photo('b.jpg')]);
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      final shared = h.fileOut.shares.single;
      expect(shared.length, 13);
      expect(shared.first, 'a frame 01.png');
      expect(shared.last, 'b frame 1.png');
    });

    test('the frames picked of an animation', () {
      expect(const GifToPhotosSettings().framesOf(1), [0]);
      expect(const GifToPhotosSettings(pick: GifFramePick.step, step: 4).framesOf(10), [0, 4, 8]);
      expect(const GifToPhotosSettings(pick: GifFramePick.range, first: 8, last: 20).framesOf(10), [7, 8, 9], reason: 'within its own frames');
      expect(const GifToPhotosSettings(pick: GifFramePick.range, first: 3).framesOf(5), [2, 3, 4]);
    });

    testWidgets('a file that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.invalid, 'damaged');
      await h.pump(tester, gifToPhotosTool, [h.photo('broken.gif', format: 'gif', animated: true), h.photo('ok.gif', format: 'gif', animated: true)]);
      await h.run(tester);
      expect(find.text('Saved 12 photos'), findsOneWidget);
      expect(find.text('broken.gif'), findsOneWidget);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, gifToPhotosTool, [h.photo('An animation with a long name.gif', format: 'gif', animated: true), h.photo('b.gif', format: 'gif', animated: true)],
            surface: surface);
        await h.tap(tester, find.byKey(GifToPhotosKeys.pick(GifFramePick.range)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
