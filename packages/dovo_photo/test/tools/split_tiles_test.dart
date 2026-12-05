// Split into tiles (ENGINE_TODO §3D) through the shared screen on the fake engine: a 3 × 3 grid of
// tiles named in order, rows and columns, square tiles, the carousel's slices, the preview's cut
// lines, several photos, a failing tile, and the surface matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';
import 'tool_test_steps.dart';

List<ImageCrop> _crops(QuickToolHarness h) => [for (final s in h.fake.saved.where((s) => s.$2 != null)) s.$1.ops.whereType<ImageCrop>().single];

void main() {
  group('Split into tiles', () {
    testWidgets('a 3 × 3 grid: nine tiles in reading order, next to the photo', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, splitTilesTool, [h.photo('beach.jpg', width: 3000, height: 2001, folder: 'trip')]);
      expect(find.text('9 tiles of about 1000 × 667 from each photo'), findsOneWidget);
      await h.run(tester);
      expect([for (final (item, _) in h.librarySaves) item.name], [for (var i = 1; i <= 9; i++) 'beach $i.jpg']);
      expect({for (final (item, _) in h.librarySaves) item.folder?.value}, {'fd_trip'});
      final crops = _crops(h);
      expect([for (final c in crops.take(4)) (c.x, c.y, c.width, c.height)], [(0, 0, 1000, 667), (1000, 0, 1000, 667), (2000, 0, 1000, 667), (0, 667, 1000, 667)]);
      expect(crops.last.y + crops.last.height, 2001, reason: 'the tiles cover the whole photo');
      expect(h.fake.saved.first.$1.ops.first, isA<ImageOrient>(), reason: 'upright first');
      expect(find.text('Saved 9 photos'), findsOneWidget);
      expect(find.textContaining('→'), findsOneWidget, reason: 'the totals set the tiles against the photo, not the first tile');
    });

    testWidgets('rows, columns and square tiles; ten or more tiles get two-digit numbers', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, splitTilesTool, [h.photo('pano.png', format: 'png', width: 4000, height: 1000)]);
      expect(await chipSelected(tester, h, QuickToolKeys.keepFormat), isTrue, reason: 'a PNG stays a PNG');
      await slideTo(tester, h, SplitKeys.rows, 0);
      await slideTo(tester, h, SplitKeys.columns, 1);
      await h.tap(tester, find.byKey(SplitKeys.square));
      expect(find.text('10 tiles of about 400 × 400 from each photo'), findsOneWidget);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      final names = h.fileOut.saves.single.$1;
      expect(names.first, 'pano 01.png');
      expect(names.last, 'pano 10.png');
      final crops = _crops(h);
      expect({for (final c in crops) (c.width, c.height)}, {(400, 400)}, reason: 'square tiles from the middle');
      expect(crops.first.y, 300);
    });

    testWidgets('a carousel of three square slices from the photo’s middle; 4:5 slices too', (tester) async {
      final h = QuickToolHarness();
      final photo = h.photo('wide.jpg', width: 6000, height: 1000);
      await h.pump(tester, splitTilesTool, [photo]);
      await h.tap(tester, find.byKey(SplitKeys.mode(SplitMode.carousel)));
      await h.run(tester);
      var crops = _crops(h);
      expect([for (final c in crops) (c.x, c.y, c.width, c.height)], [(1500, 0, 1000, 1000), (2500, 0, 1000, 1000), (3500, 0, 1000, 1000)]);
      expect([for (final (item, _) in h.librarySaves) item.name], ['wide 1.jpg', 'wide 2.jpg', 'wide 3.jpg']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final p = QuickToolHarness();
      await p.pump(tester, splitTilesTool, [p.photo('tall.jpg', width: 3000, height: 4000)]);
      await p.tap(tester, find.byKey(SplitKeys.mode(SplitMode.carousel)));
      await p.tap(tester, find.byKey(SplitKeys.slice(SplitSlice.portrait)));
      await p.run(tester);
      crops = _crops(p);
      expect({for (final c in crops) (c.width, c.height)}, {(1000, 1250)});
      expect(crops.first.y, (4000 - 1250) ~/ 2);
    });

    testWidgets('several photos: each cut in its own format, each tile named after its photo', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, splitTilesTool, [h.photo('a.jpg'), h.photo('b.heic', format: 'heif')]);
      await h.tap(tester, find.byKey(SplitKeys.mode(SplitMode.carousel)));
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      expect(h.fileOut.shares.single, ['a 1.jpg', 'a 2.jpg', 'a 3.jpg', 'b 1.heic', 'b 2.heic', 'b 3.heic'], reason: 'a mixed batch keeps each format');
      expect(find.text('Shared 6 photos'), findsOneWidget);
    });

    testWidgets('a format chosen over "Original" applies to every photo', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, splitTilesTool, [h.photo('a.png', format: 'png'), h.photo('b.heic', format: 'heif')]);
      await h.tap(tester, find.byKey(SplitKeys.mode(SplitMode.carousel)));
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.jpeg)));
      expect(await chipSelected(tester, h, QuickToolKeys.keepFormat), isFalse);
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      expect(h.fileOut.shares.single, ['a 1.jpg', 'a 2.jpg', 'a 3.jpg', 'b 1.jpg', 'b 2.jpg', 'b 3.jpg']);
    });

    testWidgets('a tile that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await h.pump(tester, splitTilesTool, [h.photo('beach.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 8 photos'), findsOneWidget);
      expect(find.byKey(QuickResultKeys.failures), findsOneWidget);
      expect(h.librarySaves.first.$1.name, 'beach 2.jpg');
    });

    test('the preview draws the cut lines and dims what is cropped away', () {
      const info = ImageFileInfo(format: 'jpeg', width: 3000, height: 2000);
      final context = QuickToolContext(photos: [const QuickToolInput(path: '/p/a.jpg', name: 'a.jpg')], current: 0, features: ImageFeatures.none, info: info);
      final plain = const SplitTilesSpec().preview(context, const SplitSettings(), const QuickOutputSettings())!;
      final shapes = plain.chain!.ops.whereType<ImageShape>().toList();
      expect(shapes, hasLength(1), reason: 'the cuts only');
      expect(shapes.single.path.length, 12, reason: 'six tiles have a cut on their left, six on their top');
      final square = const SplitTilesSpec().preview(context, const SplitSettings(square: true), const QuickOutputSettings())!;
      expect(square.chain!.ops.whereType<ImageShape>(), hasLength(2), reason: 'the dimmed edges and the cuts');
    });

    test('tiles cover the used part exactly, whatever the division', () {
      for (final (w, h, r, c) in [(1001, 999, 3, 7), (7, 5, 5, 7), (4032, 3024, 10, 10)]) {
        final (:area, :tiles) = splitTiles(w, h, SplitSettings(rows: r, columns: c));
        expect(tiles.fold(0, (sum, t) => sum + t.w * t.h), area.w * area.h, reason: '$w x $h in $r x $c');
      }
      expect(splitTileName('beach.heic', 0, 9), 'beach 1');
      expect(splitTileName('beach.heic', 0, 100), 'beach 001');
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, splitTilesTool, [h.photo('A beach with a very long name indeed.jpg')], surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
