// Device frame (ENGINE_TODO §3D) through the shared screen on the fake engine: the device Auto
// picks from a photo's shape, the screen's shape (the photo's own within the device's range, or
// one chosen), the chain (shadow, body, the photo as a layer, the screen's corners, the marks, the
// background), the size cap, the preview on a copy, names and formats, a run per target, a
// failing file, and the surface matrix with the owner's UI rules.

import 'dart:typed_data';

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

const _screenshot = ImageFileInfo(format: 'png', width: 1179, height: 2556);
const _wide = ImageFileInfo(format: 'png', width: 2880, height: 1800);

/// The saved files' chains (not the previews), in order.
List<ImageChain> _files(QuickToolHarness h) => [
      for (final s in h.fake.saved)
        if (s.$2 != null) s.$1
    ];

(int, int) _canvas(ImageChain chain) {
  final d = ByteData.sublistView(chain.encode());
  expect((d.getUint8(8), d.getUint8(13)), (0x01, 1), reason: 'a canvas base');
  return (d.getUint32(14, Endian.little), d.getUint32(18, Endian.little));
}

ImageLayer _layer(ImageChain c) => c.ops.whereType<ImageLayer>().single;

void main() {
  group('Device frame shapes and chain', () {
    test('Auto: tall and very wide photos in a phone, the rest in a laptop', () {
      expect(deviceKindFor(1179, 2556, DeviceKind.auto), DeviceKind.phone);
      expect(deviceKindFor(2556, 1179, DeviceKind.auto), DeviceKind.phone);
      expect(deviceKindFor(2880, 1800, DeviceKind.auto), DeviceKind.laptop);
      expect(deviceKindFor(1000, 1000, DeviceKind.auto), DeviceKind.laptop);
      expect(deviceKindFor(1179, 2556, DeviceKind.browser), DeviceKind.browser);
    });

    test('the screen takes the photo’s shape within the device’s range, or the one chosen', () {
      expect(deviceScreenRatio(1179, 2556, DeviceKind.phone, null), closeTo(1179 / 2556, 1e-9));
      expect(deviceScreenRatio(2000, 3000, DeviceKind.phone, null), 0.62, reason: 'a 2:3 photo would make a tablet');
      expect(deviceScreenRatio(2556, 1179, DeviceKind.phone, null), closeTo(2556 / 1179, 1e-9), reason: 'a phone on its side');
      expect(deviceScreenRatio(2556, 1179, DeviceKind.phone, deviceAspects[DeviceKind.phone]![1]), closeTo(16 / 9, 1e-9));
      expect(deviceScreenRatio(1000, 1000, DeviceKind.laptop, null), 1.25);
      expect(deviceScreenRatio(1000, 1000, DeviceKind.laptop, deviceAspects[DeviceKind.laptop]![1]), 16 / 9);
      expect(deviceScreenRatio(1000, 3000, DeviceKind.window, null), 0.6);
    });

    test('a screenshot in a phone: shadow, body, the screenshot whole, rounded screen, a gradient under', () {
      final c = deviceFrameChain(_screenshot, const DeviceFrameSettings(), const QuickOutputSettings(format: QuickOutputFormat.png));
      expect(c.ops.first, isA<ImageShadow>());
      final layer = _layer(c);
      expect(layer.ops.whereType<ImageCrop>(), isEmpty, reason: 'the screen is the screenshot’s shape');
      expect(layer.ops.whereType<ImageResize>(), isEmpty, reason: 'its own pixels');
      final (w, h) = _canvas(c);
      expect(w, greaterThan(1179));
      expect(h, greaterThan(2556));
      final shapes = c.ops.whereType<ImageShape>().toList();
      final corners = shapes.firstWhere((s) => s.rule == ImageFillRule.evenOdd);
      expect(c.ops.indexOf(corners), c.ops.indexOf(layer) + 1, reason: 'the corners go over the photo');
      expect(shapes.where((s) => s.paint.operator == ImageOperator.destinationOver), hasLength(128), reason: 'the gradient’s bands');
      expect(c.output?.format, ImageFileFormat.png);
    });

    test('a shape chosen is filled from the photo’s middle; a colour or nothing behind; light and dark bodies', () {
      final laptop = deviceFrameChain(
        _wide,
        DeviceFrameSettings(device: DeviceKind.laptop, aspect: deviceAspects[DeviceKind.laptop]![1], background: DeviceBackground.colour, shadow: false),
        const QuickOutputSettings(),
      );
      final crop = _layer(laptop).ops.whereType<ImageCrop>().single;
      expect((crop.x, crop.y, crop.width, crop.height), (0, 90, 2880, 1620));
      expect(laptop.ops.whereType<ImageShadow>(), isEmpty);
      final under = laptop.ops.whereType<ImageShape>().where((s) => s.paint.operator == ImageOperator.destinationOver).toList();
      expect(under, hasLength(2), reason: 'the colour, then a JPEG’s white');

      final clear = deviceFrameChain(_wide, const DeviceFrameSettings(device: DeviceKind.window, background: DeviceBackground.clear),
          const QuickOutputSettings(format: QuickOutputFormat.png));
      expect(clear.ops.whereType<ImageShape>().where((s) => s.paint.operator == ImageOperator.destinationOver), isEmpty);

      ImageColour body(DeviceTone t) => deviceFrameChain(_wide, DeviceFrameSettings(device: DeviceKind.browser, tone: t), const QuickOutputSettings())
          .ops
          .whereType<ImageShape>()
          .first
          .colour;
      expect(body(DeviceTone.light).r, greaterThan(body(DeviceTone.dark).r));
    });

    test('a photo moved and zoomed on the screen: its part is cut, then sized to the screen', () {
      final s = DeviceFrameSettings(device: DeviceKind.laptop, aspect: deviceAspects[DeviceKind.laptop]![1]);
      final c = deviceFrameChain(_wide, s, const QuickOutputSettings(), framing: const QuickFraming(zoom: 2, x: 1, y: -1));
      final layer = _layer(c);
      final crop = layer.ops.whereType<ImageCrop>().single;
      expect((crop.x, crop.y, crop.width, crop.height), (1440, 0, 1440, 810), reason: 'the top right quarter of the 16:9 part');
      final size = layer.ops.whereType<ImageResize>().single;
      expect((size.width, size.height), (2880, 1620), reason: 'the screen keeps the photo’s pixels');
      // Where the screen is on the picture, for moving the photo on the preview.
      final (:screen, :aspect, :ratio) = deviceFrameScreen(2880, 1800, s);
      final (w, h) = _canvas(c);
      expect(aspect, closeTo(w / h, 1e-9));
      expect(ratio, closeTo(16 / 9, 1e-9));
      expect((screen.left * w).round(), layer.x);
      expect((screen.top * h).round(), layer.y);
    });

    test('a huge photo is brought down to about 24 MP; an animation becomes one picture', () {
      const huge = ImageFileInfo(format: 'jpeg', width: 8064, height: 6048);
      final c = deviceFrameChain(huge, const DeviceFrameSettings(device: DeviceKind.laptop), const QuickOutputSettings());
      final (w, h) = _canvas(c);
      expect(w * h, lessThanOrEqualTo(deviceMaxPixels * 1.01));
      expect(_layer(c).ops.whereType<ImageResize>(), hasLength(1));
      const gif = ImageFileInfo(format: 'gif', width: 400, height: 800, frames: 8, animated: true);
      expect(deviceFrameChain(gif, const DeviceFrameSettings(), const QuickOutputSettings(format: QuickOutputFormat.gif)).output?.frames, ImageFrames.still);
    });
  });

  group('Device frame', () {
    testWidgets('Auto puts a screenshot in a phone, saved as PNG; the preview is drawn on a copy', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('Screenshot.png', format: 'png', width: 1179, height: 2556)]);
      expect(h.fake.calls, contains('openBytes'), reason: 'the copy the preview is drawn on');
      expect(find.text('A phone for this one, from its shape.'), findsOneWidget);
      expect(find.byKey(DeviceFrameKeys.aspect), findsNothing, reason: 'Auto shapes the screen itself');
      await h.reveal(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.png)));
      expect(tester.widget<DovoChoiceChip>(find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.png))).selected, isTrue);
      await h.run(tester);
      final c = _files(h).single;
      expect(c.output?.format, ImageFileFormat.png);
      expect(_layer(c).ops.first, isA<ImageOrient>());
      expect(h.librarySaves.single.$1.name, 'Screenshot framed.png');
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a laptop of a chosen shape, a light frame and a colour behind, to Photos', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('a.png', format: 'png', width: 2880, height: 1800), h.photo('b.jpg')]);
      await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.laptop)));
      expect(tester.widget<DovoChoiceChip>(find.byKey(DeviceFrameKeys.ownAspect)).selected, isTrue);
      final wide = deviceAspects[DeviceKind.laptop]![1];
      await h.tap(tester, find.byKey(DeviceFrameKeys.aspectChip(wide)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.toneChip(DeviceTone.light)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.backgroundChip(DeviceBackground.colour)));
      await h.reveal(tester, find.byKey(DeviceFrameKeys.colour));
      tester.widget<QuickColorTile>(find.byKey(DeviceFrameKeys.colour)).onChanged(const Color(0xFF000000));
      await h.settle(tester);
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      final files = _files(h);
      expect([for (final c in files) _layer(c).ops.whereType<ImageCrop>().single.height], [1620, 2250]);
      final colour = files.first.ops.whereType<ImageShape>().firstWhere((s) => s.paint.operator == ImageOperator.destinationOver).colour;
      expect(colour, ImageColour.black);
      expect(h.fileOut.saves.single.$1, ['a framed.png', 'b framed.png']);
    });

    testWidgets('a browser and a window over nothing, without a shadow, to Files and Share', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('page.png', format: 'png', width: 1600, height: 1200)]);
      await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.browser)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.backgroundChip(DeviceBackground.clear)));
      expect(find.textContaining('a JPEG gets white'), findsOneWidget);
      await h.tap(tester, find.byKey(DeviceFrameKeys.shadow));
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      final c = _files(h).single;
      expect(c.ops.whereType<ImageShadow>(), isEmpty);
      expect(c.ops.whereType<ImageShape>().where((s) => s.paint.operator == ImageOperator.destinationOver), isEmpty);
      expect(h.fileOut.saves.single.$1, ['page framed.png']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final s = QuickToolHarness();
      await s.pump(tester, deviceFrameTool, [s.photo('app.jpg')]);
      await s.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.window)));
      await s.tap(tester, find.byKey(DeviceFrameKeys.gradientChip(3)));
      await s.saveTo(tester, QuickSaveTarget.share);
      await s.run(tester);
      expect(s.fileOut.shares.single, ['app framed.jpg']);
    });

    testWidgets('dragging the photo on the preview’s screen moves it in that photo only', (tester) async {
      final h = QuickToolHarness();
      await h.pump(
          tester, deviceFrameTool, [h.photo('a.png', format: 'png', width: 2880, height: 1800), h.photo('b.png', format: 'png', width: 2880, height: 1800)]);
      await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.window)));
      await h.tap(tester, find.byKey(DeviceFrameKeys.aspectChip(deviceAspects[DeviceKind.window]![2])));
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await tester.pump();
      await tester.drag(find.byKey(DeviceFrameKeys.screen), const Offset(40, 0));
      await h.settle(tester);
      await h.run(tester);
      final files = _files(h);
      final cuts = [for (final c in files) _layer(c).ops.whereType<ImageCrop>().single];
      expect(cuts[0].x, lessThan(cuts[1].x), reason: 'only the photo on screen moved');
      expect(cuts[1].x, (2880 - 1800) ~/ 2, reason: 'the other stays in the middle');
      await h.tap(tester, find.byKey(QuickResultKeys.done));
    });

    testWidgets('a photo that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.unsupported, 'no');
      await h.pump(tester, deviceFrameTool, [h.photo('odd.png', format: 'png'), h.photo('fine.png', format: 'png')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('odd.png'), findsOneWidget);
      expect(find.text('This format can’t be read or saved here.'), findsOneWidget);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, deviceFrameTool, [h.photo('A screenshot with a rather long name.png', format: 'png', width: 1179, height: 2556), h.photo('b.jpg')],
            surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.phone)));
        await h.tap(tester, find.byKey(DeviceFrameKeys.backgroundChip(DeviceBackground.colour)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
