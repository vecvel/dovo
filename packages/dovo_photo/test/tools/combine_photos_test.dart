// Combine photos (ENGINE_TODO §3D) through the shared screen on the fake engine: the size chosen
// from the photos, each option changing the chain, reordering by dragging, the preview reading
// screen-size copies, the run's name and place, an unreadable photo left out, a failing run, and
// the surface matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';
import 'tool_test_steps.dart';

ImageChain _saved(QuickToolHarness h) => h.fake.saved.last.$1;

List<ImageLayer> _layers(ImageChain chain) => chain.ops.whereType<ImageLayer>().toList();

void main() {
  group('Combine photos', () {
    testWidgets('two photos side by side at a common height, saved next to the first', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, combinePhotosTool, [
        h.photo('a.jpg', width: 4000, height: 3000, folder: 'trip'),
        h.photo('b.jpg', width: 3000, height: 4000),
      ]);
      expect(find.text('Combine 2 photos'), findsOneWidget);
      expect(find.byKey(CombineKeys.arrangement(CombineArrangement.grid)), findsNothing, reason: 'no grid for two');
      expect(find.byKey(QuickToolKeys.details), findsNothing, reason: 'a new picture has no details to keep');
      // The preview read screen-size copies, not the photos.
      expect(h.fake.calls.where((c) => c == 'openBytes').length, greaterThanOrEqualTo(2));
      await h.run(tester);

      final chain = _saved(h);
      // Height: the median of 3000 and 4000; widths keep each photo's shape; 2% spacing.
      final (w, hgt) = canvasOf(chain);
      expect(hgt, 3500);
      expect(w, closeTo(4667 + 2625 + 69, 2));
      final layers = _layers(chain);
      expect([for (final l in layers) (l.input, l.x, l.y)], [(0, 0, 0), (1, 4667 + 69, 0)]);
      expect(layers.first.ops.first, isA<ImageOrient>(), reason: 'upright first');
      expect(chain.output?.format, ImageFileFormat.jpeg);
      final (item, _) = h.librarySaves.single;
      expect((item.name, item.folder?.value), ('a combined.jpg', 'fd_trip'));
      expect(find.text('Saved 1 photo'), findsOneWidget);
    });

    testWidgets('four photos start as a 2 × 2 grid; columns, cells, fill and fit change it', (tester) async {
      final h = QuickToolHarness();
      final photos = [
        for (final n in ['a', 'b', 'c', 'd', 'e']) h.photo('$n.jpg', width: 3000, height: 2000)
      ];
      await h.pump(tester, combinePhotosTool, photos.take(4).toList());
      expect(await chipSelected(tester, h, CombineKeys.arrangement(CombineArrangement.grid)), isTrue);
      await h.run(tester);
      var layers = _layers(_saved(h));
      expect({for (final l in layers) l.x}, hasLength(2), reason: 'two columns');
      expect({for (final l in layers) l.y}, hasLength(2), reason: 'two rows');
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      // Five photos in three columns: the short last row sits in the middle.
      await h.pump(tester, combinePhotosTool, photos);
      await h.reveal(tester, find.byKey(CombineKeys.columns));
      expect(find.text('3 × 2'), findsOneWidget);
      await h.tap(tester, find.byKey(CombineKeys.shape(CombineShape.square)));
      await h.run(tester);
      final chain = _saved(h);
      layers = _layers(chain);
      expect({for (final l in layers.take(3)) l.y}, hasLength(1));
      final (w, _) = canvasOf(chain);
      final cell = layers[1].x - layers[0].x;
      expect(layers[3].x, closeTo((w - 2 * cell) / 2 + 0, cell * 0.1), reason: 'the last row is centred');
      // Square cells crop 3:2 photos.
      expect(layers.first.ops.whereType<ImageCrop>(), hasLength(1));
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      await h.pump(tester, combinePhotosTool, photos);
      await h.tap(tester, find.byKey(CombineKeys.shape(CombineShape.square)));
      await h.tap(tester, find.byKey(CombineKeys.fit(QuickCellFit.fit, all: true)));
      await h.run(tester);
      expect(_layers(_saved(h)).expand((l) => l.ops).whereType<ImageCrop>(), isEmpty, reason: 'fit never crops');
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      // Fit for the photo on screen only.
      await h.pump(tester, combinePhotosTool, photos);
      await h.tap(tester, find.byKey(QuickToolKeys.photo(2)));
      await h.tap(tester, find.byKey(CombineKeys.shape(CombineShape.square)));
      await h.tap(tester, find.byKey(CombineKeys.fit(QuickCellFit.fit)));
      await h.run(tester);
      layers = _layers(_saved(h));
      expect([for (final l in layers) l.ops.whereType<ImageCrop>().isEmpty], [false, false, true, false, false]);
    });

    testWidgets('stacked, spacing, margin, corners, background and size', (tester) async {
      final h = QuickToolHarness();
      final photos = [h.photo('a.jpg', width: 2000, height: 1000), h.photo('b.jpg', width: 2000, height: 1000)];
      await h.pump(tester, combinePhotosTool, photos);
      await h.tap(tester, find.byKey(CombineKeys.arrangement(CombineArrangement.stacked)));
      await h.tap(tester, find.byKey(CombineKeys.background(CombineBackground.clear)));
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.png)));
      await slideTo(tester, h, CombineKeys.margin, 0.5);
      await slideTo(tester, h, CombineKeys.radius, 0.5);
      await h.tap(tester, find.byKey(CombineKeys.size(CombineSize.small)));
      await h.run(tester);
      final chain = _saved(h);
      final (w, hgt) = canvasOf(chain);
      expect(hgt, 1080, reason: 'Small: 1080 on the long side');
      expect(w, lessThan(hgt));
      final layers = _layers(chain);
      expect(layers[0].x, greaterThan(0), reason: 'a margin');
      expect(layers[1].y, greaterThan(layers[0].y));
      final corners = chain.ops.whereType<ImageShape>().where((s) => s.paint.operator == ImageOperator.copy);
      expect(corners, hasLength(2), reason: 'rounded corners on each photo');
      expect(corners.first.colour, ImageColour.transparent);
      expect(chain.output?.format, ImageFileFormat.png);
      expect(chain.ops.whereType<ImageShape>().where((s) => s.paint.operator == ImageOperator.destinationOver), isEmpty,
          reason: 'PNG keeps the clear background');
    });

    testWidgets('dragging a filled photo in the preview moves it in its cell; the other stays', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, combinePhotosTool, [h.photo('a.jpg', width: 4000, height: 3000), h.photo('b.jpg', width: 4000, height: 3000)]);
      await h.tap(tester, find.byKey(CombineKeys.shape(CombineShape.square)));
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await tester.pump();
      await tester.drag(find.byKey(CombineKeys.cell(0)), const Offset(30, 0));
      await h.settle(tester);
      await h.run(tester);
      final cuts = [for (final l in _layers(_saved(h))) l.ops.whereType<ImageCrop>().single.x];
      expect(cuts[0], lessThan(500), reason: 'moved right: more of its left shows');
      expect(cuts[1], 500, reason: 'the other in the middle');
    });

    testWidgets('dragging a photo in the strip puts it first', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, combinePhotosTool, [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')]);
      await dragPhoto(tester, 1, 0);
      await h.settle(tester);
      expect([for (final p in tester.widget<QuickPhotoStrip>(find.byType(QuickPhotoStrip)).photos) p.name], ['b.jpg', 'a.jpg', 'c.jpg']);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['b combined.jpg']);
    });

    testWidgets('a photo that can’t be read is left out; a failing run says so', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['open'] = const ImageEngineException(ImageErrorCode.invalid, 'damaged');
      await h.pump(tester, combinePhotosTool, [h.photo('broken.jpg'), h.photo('b.jpg'), h.photo('c.jpg')]);
      await h.run(tester);
      expect(_layers(_saved(h)), hasLength(2));
      expect(h.librarySaves.single.$1.name, 'b combined.jpg');
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final f = QuickToolHarness();
      f.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await f.pump(tester, combinePhotosTool, [f.photo('a.jpg'), f.photo('b.jpg')]);
      await f.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(find.text('a.jpg, b.jpg'), findsOneWidget);
      expect(find.text('The photo is too large.'), findsOneWidget);
    });

    test('a filled photo moved and zoomed in its cell: its part is cut first, then sized to the cell', () {
      const photo = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000);
      final photos = [for (var i = 0; i < 2; i++) (i, photo, QuickCellFit.fill)];
      final c = combineLayout(photos, const CombineSettings(shape: CombineShape.square, spacing: 0),
          framings: {0: const QuickFraming(x: -1), 1: const QuickFraming(zoom: 2, x: 1, y: 1)})!;
      final layers = _layers(c.layout.chainAt(c.scale));
      final cuts = [for (final l in layers) l.ops.whereType<ImageCrop>().single];
      expect([for (final k in cuts) (k.x, k.y, k.width, k.height)], [(0, 0, 3000, 3000), (2500, 1500, 1500, 1500)]);
      for (final l in layers) {
        expect(l.ops.last, isA<ImageResize>(), reason: 'sized after the cut, never the whole photo zoomed');
      }
      // The preview's copies: the same parts of a smaller picture.
      const copy = ImageFileInfo(format: 'png', width: 400, height: 300);
      final preview = _layers(c.layout.chainAt(0.1, copies: true, inputs: const [copy, copy]));
      final small = preview[1].ops.whereType<ImageCrop>().single;
      expect((small.x, small.y, small.width, small.height), (250, 150, 150, 150));
    });

    test('the size: at most 50 MP, and the long side of Large, Medium and Small', () {
      const big = ImageFileInfo(format: 'jpeg', width: 8000, height: 6000);
      final photos = [for (var i = 0; i < 4; i++) (i, big, QuickCellFit.fill)];
      final full = combineLayout(photos, const CombineSettings(arrangement: CombineArrangement.grid))!;
      final (w, hgt) = full.layout.sizeAt(full.scale);
      expect(w * hgt, lessThanOrEqualTo(50e6));
      for (final (size, side) in [(CombineSize.large, 4096), (CombineSize.medium, 2048), (CombineSize.small, 1080)]) {
        final c = combineLayout(photos, CombineSettings(arrangement: CombineArrangement.grid, size: size))!;
        final (cw, ch) = c.layout.sizeAt(c.scale);
        expect(cw > ch ? cw : ch, side, reason: size.name);
      }
      expect(combineLayout(const [], const CombineSettings()), isNull);
      expect(combineColumns(9, null), 3);
      expect(combineColumns(3, 7), 2);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(
            tester,
            combinePhotosTool,
            [
              for (final n in ['A long name for a photo of the sea.jpg', 'b.jpg', 'c.jpg', 'd.jpg']) h.photo(n)
            ],
            surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
