// Wallpaper maker (ENGINE_TODO §3D) through the shared screen on the fake engine: the photo cut and
// sized for this screen and saved to Photos first; phone and tablet sizes, fit on a blurred photo
// or a colour, zoom, dim and blur in the chain; dragging and pinching the preview; where the photo
// may go; the name; a failing run; and the surface matrix with the owner's UI rules.

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

List<ImageLayer> _layers(ImageChain chain) => chain.ops.whereType<ImageLayer>().toList();

/// The photo's layer: the last one.
ImageLayer _photo(ImageChain chain) => _layers(chain).last;

(int, int) _sized(ImageLayer layer) {
  final r = layer.ops.whereType<ImageResize>().last;
  return (r.width, r.height);
}

Future<void> _slide(WidgetTester tester, QuickToolHarness h, Key key, double value) async {
  final slider = find.descendant(of: find.byKey(key), matching: find.byType(DovoSlider));
  await h.reveal(tester, slider);
  tester.widget<DovoSlider>(slider).onChanged!(value);
  await h.settle(tester);
}

void main() {
  group('Wallpaper maker', () {
    testWidgets("cuts the photo to this screen's size and saves it to Photos", (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, wallpaperTool, [h.photo('beach.jpg', width: 4000, height: 3000)]);
      expect(find.text('390 × 844 pixels, the size of this screen.'), findsOneWidget, reason: 'the test screen');
      expect(find.byKey(QuickToolKeys.details), findsNothing);
      await h.run(tester);

      final chain = _saved(h);
      expect(chain.output!.format, ImageFileFormat.jpeg);
      final photo = _photo(chain);
      expect(_layers(chain), hasLength(1), reason: 'filled: nothing behind the photo');
      expect((photo.x, photo.y), (0, 0));
      expect(_sized(photo), (390, 844), reason: 'exactly the screen');
      final cut = photo.ops.whereType<ImageCrop>().first;
      expect(cut.height, 3000);
      expect(cut.x + cut.width / 2, closeTo(2000, 2), reason: 'the middle of the photo');
      expect(h.fileOut.saves.single.$2, SaveOutTarget.photos);
      expect(h.fileOut.saves.single.$1, ['beach wallpaper 390x844.jpg']);
      expect(h.librarySaves, isEmpty);
    });

    testWidgets('sizes, fit on a blurred photo or a colour, zoom, dim and blur change the picture', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, wallpaperTool, [h.photo('beach.jpg', width: 4000, height: 3000)]);
      await h.tap(tester, find.byKey(WallpaperKeys.device(WallpaperDevice.tablet)));
      expect(find.byKey(WallpaperKeys.size(wallpaperPhoneSizes.first)), findsNothing);
      await h.tap(tester, find.byKey(WallpaperKeys.device(WallpaperDevice.phone)));
      await h.tap(tester, find.byKey(WallpaperKeys.size((1080, 2400))));
      await h.tap(tester, find.byKey(WallpaperKeys.fit(WallpaperFit.fit)));
      await _slide(tester, h, WallpaperKeys.dim, 0.3);
      await _slide(tester, h, WallpaperKeys.blur, 5);
      await h.run(tester);

      var chain = _saved(h);
      final layers = _layers(chain);
      expect(layers, hasLength(2), reason: 'the photo on itself, blurred');
      expect(_sized(layers.first), (1080, 2400));
      expect(_sized(layers.last), (1080, 810), reason: 'all of the photo across the screen');
      expect(layers.last.y, (2400 - 810) ~/ 2);
      expect(chain.ops.whereType<ImageResize>(), hasLength(2), reason: 'the whole picture blurred');
      expect(chain.ops.whereType<ImageShape>().single.colour.a, closeTo(0.3, 1e-9));
      expect(h.fileOut.saves.single.$1, ['beach wallpaper 1080x2400.jpg']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      await h.pump(tester, wallpaperTool, [h.photo('beach.jpg', width: 4000, height: 3000)]);
      await h.tap(tester, find.byKey(WallpaperKeys.device(WallpaperDevice.phone)));
      await h.tap(tester, find.byKey(WallpaperKeys.size((1080, 2400))));
      await h.tap(tester, find.byKey(WallpaperKeys.fit(WallpaperFit.fit)));
      await h.tap(tester, find.byKey(WallpaperKeys.backdrop(WallpaperBackdrop.colour)));
      expect(find.byKey(WallpaperKeys.colour), findsOneWidget);
      await _slide(tester, h, WallpaperKeys.zoom, 2);
      await h.run(tester);
      chain = _saved(h);
      expect(_layers(chain), hasLength(1), reason: 'a colour behind instead');
      expect(_sized(_photo(chain)), (1080, 1620), reason: 'twice as large, only what shows of it');
      expect(_photo(chain).ops.whereType<ImageCrop>().first.width, 2000, reason: 'the middle half of the photo across');
    });

    testWidgets('dragging the preview moves the photo; a double tap centres it', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, wallpaperTool, [h.photo('beach.jpg', width: 4000, height: 3000)]);
      // The preview's picture, encoded in the chosen format to show its look.
      ImageCrop cut() => h.fake.saved.lastWhere((s) => s.$2 == null).$1.ops.whereType<ImageLayer>().last.ops.whereType<ImageCrop>().first;
      int cutX() => cut().x;
      expect(h.fake.calls, contains('openBytes'), reason: 'the preview is drawn on a screen-size copy');
      final centred = cutX();
      // Centred, the cut leaves as much of the copy on each side.
      final copyWidth = 2 * centred + cut().width;
      expect(copyWidth, lessThan(4000), reason: 'never the full-size photo');
      await tester.drag(find.byKey(WallpaperKeys.stage), const Offset(60, 0));
      await h.settle(tester);
      expect(cutX(), lessThan(centred), reason: 'moved right: more of its left shows');
      await tester.drag(find.byKey(WallpaperKeys.stage), const Offset(-2000, 0));
      await h.settle(tester);
      expect(cutX() + cut().width, closeTo(copyWidth, 1), reason: 'never past its right edge');

      await tester.tap(find.byKey(WallpaperKeys.stage));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.byKey(WallpaperKeys.stage));
      await h.settle(tester);
      expect(cutX(), centred);
    });

    test('where the photo may go: covering the screen when filled, on it when fitted', () {
      const s = WallpaperSettings(size: (1000, 2000));
      expect(s.placed(3000, 2000, dx: 5).x, closeTo(1, 1e-9), reason: 'a 3000-wide copy may move one screen-width each way');
      expect(s.placed(3000, 2000, dy: 1).y, 0, reason: 'filled top to bottom: no room up or down');
      expect(s.placed(3000, 2000, zoomBy: 10).zoom, wallpaperMaxZoom);
      expect(s.placed(3000, 2000, zoomBy: 0.1).zoom, 1);
      final fitted = s.copyWith(fit: WallpaperFit.fit).placed(3000, 2000, dy: -5);
      expect(fitted.y, closeTo(-(2000 - 2000 / 3) / 4000, 1e-9), reason: 'up until its top edge meets the screen');
      final p = wallpaperPlacement(3000, 2000, s.copyWith(fit: WallpaperFit.fit));
      expect(p.width, 1000);
      expect(p.top, closeTo(2000 / 3, 1e-9));
      expect(s.placed(3000, 2000, dx: 1).centred, s);
      expect(wallpaperOutputName('a.heic', (1206, 2622)), 'a wallpaper 1206x2622');
    });

    test('a pinch keeps the photo’s point under the fingers, not the screen’s middle', () {
      const s = WallpaperSettings(size: (1000, 2000));
      // The share of the photo under a point of the screen (0 to 1 across and down).
      Offset under(WallpaperSettings s, Offset at) {
        final p = wallpaperPlacement(3000, 2000, s);
        return Offset((at.dx * 1000 - p.left) / p.width, (at.dy * 2000 - p.top) / p.height);
      }

      const focal = Offset(0.25, 0.6);
      final before = under(s, focal);
      final zoomed = s.placed(3000, 2000, zoomBy: 1.5, focal: focal);
      expect(zoomed.zoom, 1.5);
      final after = under(zoomed, focal);
      expect(after.dx, closeTo(before.dx, 1e-9));
      expect(after.dy, closeTo(before.dy, 1e-9));
      // Moved and pinched in one step: the point follows the fingers to where they went.
      final moved = s.placed(3000, 2000, dx: 0.05, zoomBy: 1.2, focal: focal + const Offset(0.05, 0));
      expect(under(moved, focal + const Offset(0.05, 0)).dx, closeTo(before.dx, 1e-9));
    });

    testWidgets('a run that fails says so and saves nothing', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, wallpaperTool, [h.photo('a.jpg')]);
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await h.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(h.fileOut.saves, isEmpty);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, wallpaperTool, [h.photo('A photo with a long name for a wallpaper.jpg')], surface: surface);
        await h.tap(tester, find.byKey(WallpaperKeys.device(WallpaperDevice.tablet)));
        await h.tap(tester, find.byKey(WallpaperKeys.fit(WallpaperFit.fit)));
        await h.tap(tester, find.byKey(WallpaperKeys.backdrop(WallpaperBackdrop.colour)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
