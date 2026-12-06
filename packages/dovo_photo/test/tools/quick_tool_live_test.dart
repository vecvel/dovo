// Live moves and colour picks on a tool's preview: where a band point lands on the photo's pixels
// (the picture fitted in the band, the pixel under a point, see-through pixels skipped), the live
// scene a preview chain draws in Flutter (the photo's part and place match the export's), a drag
// or a slider drawn live with no engine call and rendered once when it ends (none when nothing
// changed, a double-tap gliding the same way), the saved file matching the last preview, and a
// colour row's eyedropper picking from the preview, and a tool's layer kept while the live layer
// comes and goes (its gesture goes on).

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

ImageLayer _layer(ImageChain c) => c.ops.whereType<ImageLayer>().single;

/// The colour put under the whole picture (the background, or a JPEG's white); null when none.
ImageShape? _behind(ImageChain c) => c.ops.whereType<ImageShape>().where((s) {
      final (verb, v) = s.path.commands.first;
      return s.paint.operator == ImageOperator.destinationOver && verb == 6 && v[0] == 0 && v[1] == 0;
    }).firstOrNull;

/// The part of the photo a device frame chain puts on its screen, as shares of the photo.
Rect _part(ImageChain c, int w, int h) {
  final crop = _layer(c).ops.whereType<ImageCrop>().firstOrNull;
  if (crop == null) return const Rect.fromLTWH(0, 0, 1, 1);
  return Rect.fromLTWH(crop.x / w, crop.y / h, crop.width / w, crop.height / h);
}

void _closeTo(Rect a, Rect b, double tolerance, {String? reason}) {
  for (final (x, y) in [(a.left, b.left), (a.top, b.top), (a.width, b.width), (a.height, b.height)]) {
    expect(x, closeTo(y, tolerance), reason: reason);
  }
}

void main() {
  group('picking a pixel', () {
    test('the picture is fitted in the band, centred', () {
      expect(quickPictureRect(const Size(400, 300), 2), const Rect.fromLTWH(0, 50, 400, 200));
      expect(quickPictureRect(const Size(400, 300), 0.5), const Rect.fromLTWH(125, 0, 150, 300));
    });

    test('a band point maps to the pixel under it; off the picture is nothing', () {
      const picture = Rect.fromLTWH(0, 50, 400, 200);
      expect(quickPixelAt(const Offset(0, 50), picture, 800, 400), (x: 0, y: 0));
      expect(quickPixelAt(const Offset(200, 150), picture, 800, 400), (x: 400, y: 200));
      expect(quickPixelAt(const Offset(399.9, 249.9), picture, 800, 400), (x: 799, y: 399));
      expect(quickPixelAt(const Offset(200, 49), picture, 800, 400), isNull);
      expect(quickPixelAt(const Offset(400, 100), picture, 800, 400), isNull);
    });

    test('the colour is the pixel’s, opaque; a see-through pixel gives none', () {
      final rgba = ImagePixels(2, 1, 4, Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 100]));
      expect(quickColourAt(rgba, 0, 0), const Color(0xFF0A141E));
      expect(quickColourAt(rgba, 1, 0), isNull);
      expect(quickColourAt(rgba, 2, 0), isNull);
      final rgb = ImagePixels(1, 1, 3, Uint8List.fromList([1, 2, 3]));
      expect(quickColourAt(rgb, 0, 0), const Color(0xFF010203));
      final grey = ImagePixels(1, 1, 1, Uint8List.fromList([7]));
      expect(quickColourAt(grey, 0, 0), const Color(0xFF070707));
    });
  });

  group('the live scene matches the export', () {
    test('a device frame on a copy: the photo’s part and the screen’s place are the export’s', () {
      final s = DeviceFrameSettings(device: DeviceKind.laptop, aspect: deviceAspects[DeviceKind.laptop]![1]);
      const framing = QuickFraming(zoom: 1.7, x: 0.4, y: -0.6);
      const full = ImageFileInfo(format: 'png', width: 2880, height: 1800);
      const copy = ImageFileInfo(format: 'png', width: 1024, height: 640);
      final export = deviceFrameChain(full, s, const QuickOutputSettings(), framing: framing);
      final preview = deviceFrameChain(copy, s, const QuickOutputSettings(), framing: framing);
      _closeTo(_part(preview, 1024, 640), _part(export, 2880, 1800), 2 / 640, reason: 'the same part of the photo, to a pixel of the copy');

      final scene = QuickLiveScene.of(preview, const [Size(1024, 640)])!;
      final canvas = export.canvas!;
      expect(scene.aspect, closeTo(canvas.width / canvas.height, 0.01));
      final image = scene.steps.whereType<QuickLiveImage>().single;
      final layer = _layer(export);
      final screen = layer.ops.whereType<ImageResize>().single;
      _closeTo(
        Rect.fromLTWH(image.dst.left / scene.width, image.dst.top / scene.height, image.dst.width / scene.width, image.dst.height / scene.height),
        Rect.fromLTWH(layer.x / canvas.width, layer.y / canvas.height, screen.width / canvas.width, screen.height / canvas.height),
        0.002,
        reason: 'the screen is in the same place',
      );
      _closeTo(
        Rect.fromLTWH(image.src.left / 1024, image.src.top / 640, image.src.width / 1024, image.src.height / 640),
        _part(export, 2880, 1800),
        2 / 640,
        reason: 'the live layer draws the part the file gets',
      );
    });

    test('a photo zoomed in on a screen is resampled, not blurred; one made small and grown back is resized as the engine does', () {
      const copy = ImageFileInfo(format: 'png', width: 1311, height: 603);
      final zoomed = deviceFrameChain(copy, const DeviceFrameSettings(device: DeviceKind.iphone, turn: DeviceTurn.upright), const QuickOutputSettings(),
          framing: const QuickFraming(zoom: 3));
      final image = QuickLiveScene.of(zoomed, const [Size(1311, 603)])!.steps.whereType<QuickLiveImage>().single;
      expect(image.dst.width / image.src.width, greaterThan(2), reason: 'grown more than twice');
      expect(image.resizes, isEmpty, reason: 'a blur would fade the edges and let the white stencil show at the screen’s sides');

      final shrunk = ImageChain.canvas(400, 400, ops: const [
        ImageLayer(0, ops: [ImageResize(40, 40, filter: ImageResizeFilter.area), ImageCrop(2, 3, 30, 30), ImageResize(400, 400)]),
      ]);
      final blurred = QuickLiveScene.of(shrunk, const [Size(400, 400)])!.steps.whereType<QuickLiveImage>().single;
      expect(blurred.resizes, const [
        QuickLiveResize(Rect.fromLTWH(0, 0, 400, 400), 40, 40, ImageResizeFilter.area),
        QuickLiveResize(Rect.fromLTWH(2, 3, 30, 30), 400, 400, ImageResizeFilter.lanczos3),
      ]);
      expect((blurred.src, blurred.dst), (const Rect.fromLTWH(0, 0, 400, 400), const Rect.fromLTWH(0, 0, 400, 400)));
      final linear = ImageChain.canvas(400, 400, ops: const [
        ImageLayer(0, ops: [ImageResize(40, 40), ImageResize(400, 400, linearLight: true)]),
      ]);
      expect(QuickLiveScene.of(linear, const [Size(400, 400)]), isNull, reason: 'resizes in light are the engine’s alone');
    });

    test('each device and turn has a live scene', () {
      const copy = ImageFileInfo(format: 'png', width: 600, height: 1300);
      for (final d in DeviceKind.values) {
        for (final t in DeviceTurn.values) {
          final chain = deviceFrameChain(copy, DeviceFrameSettings(device: d, turn: t), const QuickOutputSettings());
          expect(QuickLiveScene.of(chain, const [Size(600, 1300)]), isNotNull, reason: '$d $t');
        }
      }
    });

    test('a framing glides in a straight line', () {
      const a = QuickFraming(zoom: 1, x: -1, y: 0.5);
      const b = QuickFraming(zoom: 3, x: 1, y: -0.5);
      expect(QuickFraming.lerp(a, b, 0), a);
      expect(QuickFraming.lerp(a, b, 1), b);
      expect(QuickFraming.lerp(a, b, 0.5), const QuickFraming(zoom: 2, x: 0, y: 0));
    });
  });

  group('drawn live, rendered once', () {
    Future<QuickToolHarness> pumpWindow(WidgetTester tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('a.png', format: 'png', width: 2880, height: 1800)]);
      await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.window)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.aspectChip(deviceAspects[DeviceKind.window]![2])));
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await h.settle(tester);
      return h;
    }

    testWidgets('a drag on the screen calls the engine once, when the finger lifts; the file matches that preview', (tester) async {
      final h = await pumpWindow(tester);
      final before = h.previewed.length;
      final g = await tester.startGesture(tester.getCenter(find.byKey(DeviceFrameKeys.screen)));
      for (var i = 0; i < 12; i++) {
        await g.moveBy(const Offset(6, 1));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.previewed.length, before, reason: 'no engine call while the finger is down');
      expect(h.fake.calls.where((c) => c == 'preview'), hasLength(before));
      await g.up();
      await h.settle(tester);
      expect(h.previewed.length, before + 1, reason: 'one render when it ends');
      final shown = _layer(h.previewed.last).ops.whereType<ImageCrop>().single;
      await h.run(tester);
      final saved = _layer([for (final s in h.fake.saved) if (s.$2 != null) s.$1].single).ops.whereType<ImageCrop>().single;
      // A square part of a 16:10 photo: its full height, so the copy's height is the crop's.
      final copyWidth = shown.height * 2880 / 1800;
      expect(shown.width, lessThan(1800), reason: 'the preview is drawn on a smaller copy');
      expect(saved.x, lessThan((2880 - 1800) ~/ 2), reason: 'the drag moved the photo');
      expect(saved.x / 2880, closeTo(shown.x / copyWidth, 1 / copyWidth), reason: 'the file gets the part the last preview showed');
    });

    testWidgets('a drag that ends where it started renders nothing more', (tester) async {
      final h = await pumpWindow(tester);
      final before = h.previewed.length;
      final g = await tester.startGesture(tester.getCenter(find.byKey(DeviceFrameKeys.screen)));
      await g.moveBy(const Offset(0, 30));
      await tester.pump(const Duration(milliseconds: 50));
      await g.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 50));
      await g.up();
      await h.settle(tester);
      expect(h.previewed.length, before, reason: 'a square part of a wide photo has no room up or down: the framing never changed');
    });

    testWidgets('a double-tap glides back to the centre and renders once at the end', (tester) async {
      final h = await pumpWindow(tester);
      await tester.drag(find.byKey(DeviceFrameKeys.screen), const Offset(60, 0));
      await h.settle(tester);
      final before = h.previewed.length;
      final centre = tester.getCenter(find.byKey(DeviceFrameKeys.screen));
      await tester.tapAt(centre);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(centre);
      await tester.pump(const Duration(milliseconds: 120));
      expect(h.previewed.length, before, reason: 'no engine call while it glides');
      await h.settle(tester);
      expect(h.previewed.length, before + 1);
      await h.run(tester);
      final saved = [for (final s in h.fake.saved) if (s.$2 != null) s.$1].single;
      final part = _layer(saved).ops.whereType<ImageCrop>().single;
      expect(part.x, (2880 - part.width) ~/ 2, reason: 'centred again');
    });

    testWidgets('a slider is drawn live and rendered once when it is let go', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, borderFrameTool, [h.photo('a.jpg')]);
      await h.reveal(tester, find.byKey(BorderFrameKeys.width));
      final slider = find.descendant(of: find.byKey(BorderFrameKeys.width), matching: find.byType(DovoSlider));
      final before = h.previewed.length;
      final g = await tester.startGesture(tester.getCenter(slider));
      for (var i = 0; i < 8; i++) {
        await g.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.previewed.length, before, reason: 'no engine call while dragging');
      await g.up();
      await h.settle(tester);
      expect(h.previewed.length, before + 1);
    });
  });

  group('a blur drawn live is the engine’s', () {
    // A wallpaper of a dark photo with thin bright lines: the photo blurred behind (made small,
    // cut, grown back), the photo on it, the whole picture blurred. A Gaussian in place of the
    // engine's resizes left the lines about a fifth brighter live than rendered.
    const w = 150, h = 96;
    final photo = _lines(64, 40);
    ImageChain wallpaper(int px, int py) => ImageChain.canvas(w, h, alpha: false, ops: [
          const ImageLayer(0, ops: [
            ImageOrient.upright(),
            ImageResize(37, 24, filter: ImageResizeFilter.area),
            ImageCrop(0, 0, 37, 24),
            ImageResize(w, h, filter: ImageResizeFilter.mitchell),
          ]),
          ImageLayer(0, x: px, y: py, ops: const []),
          ImageResize(w ~/ 7, h ~/ 7, filter: ImageResizeFilter.area),
          const ImageResize(w, h, filter: ImageResizeFilter.mitchell),
        ]);

    /// The engine's [wallpaper]: each resize with its weights, rounded to bytes as it goes.
    _Rgb engine(int px, int py) {
      final backdrop = _resizeLike(_resizeLike(photo, 37, 24, ImageResizeFilter.area), w, h, ImageResizeFilter.mitchell);
      for (var y = 0; y < photo.h; y++) {
        for (var x = 0; x < photo.w; x++) {
          for (var c = 0; c < 3; c++) {
            backdrop.v[((py + y) * w + px + x) * 3 + c] = photo.v[(y * photo.w + x) * 3 + c];
          }
        }
      }
      return _resizeLike(_resizeLike(backdrop, w ~/ 7, h ~/ 7, ImageResizeFilter.area), w, h, ImageResizeFilter.mitchell);
    }

    Future<Uint8List> live(int px, int py) async {
      final input = await _image(photo);
      final scene = QuickLiveScene.of(wallpaper(px, py), [Size(photo.w.toDouble(), photo.h.toDouble())])!;
      expect(scene.resizes, isTrue);
      final recorder = ui.PictureRecorder();
      QuickLivePainter(scene, [input]).paint(Canvas(recorder), Size(w.toDouble(), h.toDouble()));
      final out = await recorder.endRecording().toImage(w, h);
      final rgba = (await out.toByteData())!.buffer.asUint8List();
      input.dispose();
      out.dispose();
      return rgba;
    }

    for (final (px, py) in [(43, 28), (51, 31)]) {
      test('the photo at ($px, $py): every pixel within one level of the engine’s', () async {
        final want = engine(px, py);
        final got = await live(px, py);
        var worst = 0;
        var brightest = (0, 0);
        for (var i = 0; i < w * h; i++) {
          for (var c = 0; c < 3; c++) {
            worst = math.max(worst, (got[i * 4 + c] - want.v[i * 3 + c]).abs());
          }
          if (want.v[i * 3] > brightest.$1) brightest = (want.v[i * 3], got[i * 4]);
        }
        expect(worst, lessThanOrEqualTo(1), reason: 'only rounding apart');
        expect(brightest.$2, closeTo(brightest.$1, 1), reason: 'the brightest line as bright live as rendered');
      });
    }
  });

  test('the checker under a clear picture stays inside its box', () async {
    // A box whose sides fall partway through a square: its last row and column are cut at the box,
    // so nothing shows beside the picture while the live layer is up.
    const box = Size(194.5, 100.5);
    final recorder = ui.PictureRecorder();
    const QuickCheckerPainter().paint(Canvas(recorder), box);
    final image = await recorder.endRecording().toImage(220, 120);
    final rgba = (await image.toByteData())!;
    int alpha(int x, int y) => rgba.getUint8((y * 220 + x) * 4 + 3);
    expect(alpha(194, 50), greaterThan(0), reason: 'the box is covered to its edge');
    expect(alpha(196, 50), 0, reason: 'nothing right of the box');
    expect(alpha(100, 102), 0, reason: 'nothing below the box');
    image.dispose();
  });

  test('a see-through preview pixel is drawn over what is under it, not added to it', () async {
    // The engine hands out straight alpha; raw pixels are drawn premultiplied. Left straight, a clear
    // pixel that kept its colour (a removed background) added it to the checker under it.
    final pixels = ImagePixels(3, 1, 4, Uint8List.fromList([200, 100, 50, 0, 200, 100, 50, 128, 200, 100, 50, 255]));
    expect(quickPremultipliedRgba(pixels), [0, 0, 0, 0, 100, 50, 25, 128, 200, 100, 50, 255]);
    expect(pixels.bytes[4], 200, reason: 'the preview itself is untouched');
    final opaque = ImagePixels(1, 1, 4, Uint8List.fromList([1, 2, 3, 255]));
    expect(identical(quickPremultipliedRgba(opaque), opaque.bytes), isTrue, reason: 'an opaque preview is not copied');

    final image = await decodeQuickPixels(pixels);
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..drawRect(const Rect.fromLTWH(0, 0, 3, 1), Paint()..color = const Color(0xFF0000FF))
      ..drawImage(image, Offset.zero, Paint());
    final out = await recorder.endRecording().toImage(3, 1);
    final rgba = (await out.toByteData())!.buffer.asUint8List();
    expect(rgba.sublist(0, 4), [0, 0, 255, 255], reason: 'a clear pixel shows what is under it');
    expect(rgba[4], closeTo(100, 2));
    expect(rgba[6], closeTo(25 + 127, 2));
    expect(rgba.sublist(8, 12), [200, 100, 50, 255]);
    image.dispose();
    out.dispose();
  });

  testWidgets('the live layer coming and going keeps the tool’s layer and the gesture on it', (tester) async {
    var built = 0;
    final layer = _Counted(onInit: () => built++);
    final photo = (await tester.runAsync(() async {
      final r = ui.PictureRecorder();
      Canvas(r).drawRect(const Rect.fromLTWH(0, 0, 8, 8), Paint()..color = const Color(0xFF3366CC));
      return r.endRecording().toImage(8, 8);
    }))!;
    addTearDown(photo.dispose);
    final scene = QuickLiveScene.of(
      ImageChain.canvas(8, 8, ops: [const ImageLayer(0, x: 0, y: 0, ops: [])]),
      const [Size(8, 8)],
    )!;
    Widget band(QuickLiveView? live) => Directionality(
          textDirection: TextDirection.ltr,
          child: QuickPreviewView(preview: null, busy: false, overlay: layer, live: live),
        );
    await tester.pumpWidget(band(null));
    expect(built, 1);
    await tester.pumpWidget(band((scene: scene, images: [photo])));
    expect(find.byKey(QuickToolKeys.live), findsOneWidget);
    await tester.pumpWidget(band(null));
    await tester.pump(const Duration(milliseconds: 400));
    expect(built, 1, reason: 'one layer from start to end: a gesture on it is never dropped');
  });

  group('a colour row’s eyedropper', () {
    testWidgets('opens from the row, closes the sheet, picks from the preview, and the sheet comes back with the colour', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('a.png', format: 'png', width: 1600, height: 1200)]);
      await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.laptop)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.backgroundChip(DeviceBackground.colour)));
      await h.reveal(tester, find.byKey(DeviceFrameKeys.colour));
      // The row's label opens the picker as the swatch does.
      final row = tester.getRect(find.byKey(DeviceFrameKeys.colour));
      await tester.tapAt(row.centerLeft + const Offset(24, 0));
      await h.settle(tester);
      expect(find.byType(DovoColorPicker), findsOneWidget);
      final eyedropper = find.byKey(const ValueKey<String>('dovo-color-picker-eyedropper'));
      expect(eyedropper, findsOneWidget);
      await tester.tap(eyedropper);
      await h.settle(tester);
      expect(find.byType(DovoColorPicker), findsNothing, reason: 'the preview is in view');
      final layer = find.byKey(QuickToolKeys.eyedropper);
      expect(layer, findsOneWidget);
      final g = await tester.startGesture(tester.getCenter(layer));
      await g.moveBy(const Offset(10, 5));
      await tester.pump();
      await g.up();
      await h.settle(tester);
      expect(layer, findsNothing);
      expect(find.byType(DovoColorPicker), findsOneWidget, reason: 'the sheet comes back');
      expect(find.text(DovoColorFieldStrings.recent), findsNothing, reason: 'a colour joins the recents when the sheet closes');
      Navigator.of(tester.element(find.byType(DovoColorPicker))).pop();
      await h.settle(tester);
      expect(DovoRecentColors.shared.value.first, const Color(0xFF808080), reason: 'the fake preview is mid grey');
      await h.run(tester);
      final saved = [for (final s in h.fake.saved) if (s.$2 != null) s.$1].single;
      final behind = _behind(saved)!.colour;
      expect(behind.r, closeTo(128 / 255, 1e-3));
    });
  });
}

/// An RGB picture of [w] x [h] bytes.
typedef _Rgb = ({int w, int h, List<int> v});

/// A dark photo with thin bright lines, one pixel wide, across and down.
_Rgb _lines(int w, int h) {
  final v = List<int>.filled(w * h * 3, 0);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final line = x % 11 == 3 || y % 9 == 5;
      final o = (y * w + x) * 3;
      v[o] = line ? 250 : 20 + (x * 3) % 40;
      v[o + 1] = line ? 240 : 30 + (y * 5) % 50;
      v[o + 2] = line ? 230 : 60;
    }
  }
  return (w: w, h: h, v: v);
}

Future<ui.Image> _image(_Rgb p) {
  final rgba = Uint8List(p.w * p.h * 4);
  for (var i = 0; i < p.w * p.h; i++) {
    rgba.setRange(i * 4, i * 4 + 3, p.v, i * 3);
    rgba[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, p.w, p.h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// [p] resized to [w] x [h] by the image engine's rules, written out here from them: each output
/// sample the sum of the source samples under the filter centred on it (area: the exact overlap of
/// each source pixel with its footprint), taps outside the picture left out and the rest
/// renormalised, across each row and then down each column in float, rounded to bytes at the end.
_Rgb _resizeLike(_Rgb p, int w, int h, ImageResizeFilter f) {
  List<(int, List<double>)> weights(int src, int dst) => [
        for (var i = 0; i < dst; i++)
          () {
            final scale = src / dst;
            final int lo, hi;
            final double Function(int) weight;
            if (f == ImageResizeFilter.area) {
              final (a, b) = (i * scale, (i + 1) * scale);
              lo = math.min(a.floor(), src - 1);
              hi = b.ceil().clamp(lo + 1, src);
              weight = (j) => math.max(0.0, math.min(b, j + 1.0) - math.max(a, j.toDouble()));
            } else {
              final centre = (i + 0.5) * scale;
              final fscale = math.max(scale, 1.0);
              lo = math.min((centre - 2 * fscale + 0.5).floor(), src - 1).clamp(0, src - 1);
              hi = (centre + 2 * fscale + 0.5).floor().clamp(lo + 1, src);
              weight = (j) => _mitchell((j + 0.5 - centre) / fscale);
            }
            final ws = [for (var j = lo; j < hi; j++) weight(j)];
            final sum = ws.fold(0.0, (a, b) => a + b);
            return (lo, [for (final x in ws) x / sum]);
          }(),
      ];
  final across = weights(p.w, w), down = weights(p.h, h);
  final mid = List<double>.filled(w * p.h * 3, 0);
  for (var y = 0; y < p.h; y++) {
    for (var x = 0; x < w; x++) {
      final (lo, ws) = across[x];
      for (var k = 0; k < ws.length; k++) {
        for (var c = 0; c < 3; c++) {
          mid[(y * w + x) * 3 + c] += ws[k] * p.v[(y * p.w + lo + k) * 3 + c] / 255;
        }
      }
    }
  }
  final v = List<int>.filled(w * h * 3, 0);
  for (var y = 0; y < h; y++) {
    final (lo, ws) = down[y];
    for (var x = 0; x < w; x++) {
      for (var c = 0; c < 3; c++) {
        var acc = 0.0;
        for (var k = 0; k < ws.length; k++) {
          acc += ws[k] * mid[((lo + k) * w + x) * 3 + c];
        }
        v[(y * w + x) * 3 + c] = (acc * 255 + 0.5).clamp(0.0, 255.0).floor();
      }
    }
  }
  return (w: w, h: h, v: v);
}

/// The Mitchell-Netravali cubic, B = C = 1/3.
double _mitchell(double x) {
  x = x.abs();
  const b = 1 / 3, c = 1 / 3;
  if (x < 1) return ((12 - 9 * b - 6 * c) * x * x * x + (-18 + 12 * b + 6 * c) * x * x + (6 - 2 * b)) / 6;
  if (x < 2) return ((-b - 6 * c) * x * x * x + (6 * b + 30 * c) * x * x + (-12 * b - 48 * c) * x + (8 * b + 24 * c)) / 6;
  return 0;
}

/// A layer that counts how often it is built afresh.
class _Counted extends StatefulWidget {
  const _Counted({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_Counted> createState() => _CountedState();
}

class _CountedState extends State<_Counted> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
