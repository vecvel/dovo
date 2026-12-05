// Compare two photos (ENGINE_TODO §3D) through the shared screen on the fake engine: the table of
// differences and its summary, the slider dragged and saved at its position, side by side, blink,
// labels, Change and swapping by dragging, a failing save, and the surface matrix with the owner's
// UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';
import 'tool_test_steps.dart';

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

/// Lets the preview's picture decode (real time), then draws it.
Future<void> _decoded(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await tester.pump();
}

Future<void> _pumpPair(WidgetTester tester, QuickToolHarness h) async {
  await h.pump(tester, comparePhotosTool, [
    h.photo('before.heic', format: 'heif', width: 4000, height: 3000, bytes: 2000000),
    h.photo('after.jpg', width: 2000, height: 1500, bytes: 1000000),
  ]);
  await _decoded(tester);
}

void main() {
  group('Compare two photos', () {
    testWidgets('the table says what differs; the summary sums it up', (tester) async {
      final h = QuickToolHarness();
      await _pumpPair(tester, h);
      expect(find.text('Save comparison'), findsOneWidget);
      expect(find.byKey(CompareKeys.row('Format')), findsOneWidget);
      expect(find.text('HEIC'), findsOneWidget);
      expect(find.text('2000\u00A0×\u00A01500 · 3.0\u00A0MP'), findsOneWidget);
      final summary = tester.widget<Text>(find.byKey(CompareKeys.summary)).data!;
      expect(summary, 'After is 50% smaller, fewer pixels, differs in format.');
      expect(find.byKey(QuickToolKeys.change), findsOneWidget, reason: 'two photos: Change, not Add');
      expect(find.byKey(QuickToolKeys.add), findsNothing);
    });

    testWidgets('the slider: drag the divider, save the picture at that place', (tester) async {
      final h = QuickToolHarness();
      await _pumpPair(tester, h);
      final viewer = find.byKey(CompareKeys.viewer);
      expect(find.descendant(of: viewer, matching: find.text('Before')), findsOneWidget);
      final box = tester.getRect(find.byKey(QuickToolKeys.preview));
      String label() => tester.getSemantics(find.byKey(QuickToolKeys.preview)).label;
      await tester.dragFrom(box.center, Offset(-box.width, 0));
      await h.settle(tester);
      expect(label(), contains('divided at 0%'));
      await tester.tapAt(box.center + Offset(box.height * 0.05, 0));
      await h.settle(tester);
      final percent = int.parse(RegExp(r'divided at (\d+)%').firstMatch(label())![1]!);
      expect(percent, inInclusiveRange(51, 90), reason: 'right of the middle');
      await h.run(tester);
      final chain = _saved(h);
      expect(canvasOf(chain), (4000, 3000), reason: 'the size of the first photo');
      final layers = chain.ops.whereType<ImageLayer>().toList();
      expect([for (final l in layers) l.input], [1, 0], reason: 'after under, before up to the divider');
      expect(layers.last.ops.whereType<ImageCrop>().single.width, closeTo(percent * 40, 40));
      expect(chain.ops.whereType<ImageText>().map((t) => t.text), ['Before', 'After']);
      expect(h.librarySaves.single.$1.name, 'before compared.jpg');
    });

    testWidgets('side by side and blink save the two side by side; labels can be left off', (tester) async {
      final h = QuickToolHarness();
      await _pumpPair(tester, h);
      await h.tap(tester, find.byKey(CompareKeys.view(CompareView.blink)));
      await scrollToTop(tester, h);
      await _decoded(tester);
      expect(tester.getSemantics(find.byKey(QuickToolKeys.preview)).label, startsWith('Before; tap for after'));
      await tester.tap(find.byKey(QuickToolKeys.preview));
      await tester.pump();
      expect(tester.getSemantics(find.byKey(QuickToolKeys.preview)).label, startsWith('After; tap for before'));
      await h.tap(tester, find.byKey(CompareKeys.labels));
      await h.run(tester);
      final chain = _saved(h);
      expect(canvasOf(chain), (8080, 3000), reason: 'two cells of 4000 and a 2% gap');
      final layers = chain.ops.whereType<ImageLayer>().toList();
      expect([for (final l in layers) (l.input, l.x)], [(0, 0), (1, 4080)]);
      expect(layers.last.ops.whereType<ImageResize>().single, isA<ImageResize>().having((r) => r.width, 'width', 4000));
      expect(chain.ops.whereType<ImageText>(), isEmpty);
    });

    testWidgets('Change replaces the photo on screen; dragging swaps before and after', (tester) async {
      final h = QuickToolHarness();
      final other = h.photo('other.png', format: 'png');
      await _pumpPair(tester, h);
      h.nextPick = [other];
      await h.tap(tester, find.byKey(QuickToolKeys.change));
      expect(h.picks.single, ('Choose a photo', false));
      expect(find.descendant(of: find.byType(Table), matching: find.text('PNG')), findsOneWidget, reason: 'the new photo in the table');

      final from = tester.getCenter(find.byKey(QuickToolKeys.photo(1)));
      final to = tester.getCenter(find.byKey(QuickToolKeys.photo(0)));
      final gesture = await tester.startGesture(from);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      for (var x = from.dx; x > to.dx - 30; x -= 10) {
        await gesture.moveTo(Offset(x, from.dy));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await h.settle(tester);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['after compared.jpg']);
    });

    testWidgets('a save that fails says why', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.io, 'disk');
      await _pumpPair(tester, h);
      await h.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(find.text('before.heic, after.jpg'), findsOneWidget);
    });

    test('the same two photos say so', () {
      const a = ImageFileInfo(format: 'jpeg', width: 10, height: 10, bytes: 5);
      expect(compareSummary(a, a, compareRows(a, a)), 'The same size, format and details.');
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, comparePhotosTool, [h.photo('A photo with a very long name before.heic', format: 'heif'), h.photo('b.jpg')], surface: surface);
        await _decoded(tester);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
