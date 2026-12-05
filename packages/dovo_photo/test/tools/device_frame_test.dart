// Device frame (ENGINE_TODO §3D) through the shared screen on the fake engine: the device Auto
// picks from a photo's shape on each system, the screen's shape (a phone's or tablet's model, a
// laptop's or window's own within its range or one chosen), the phones and tablet drawn from their
// published sizes (screen corners, border, Dynamic Island, punch hole, camera, buttons, upright and
// on the side), the chain (shadow, body, the photo as a layer, the screen's corners, the marks, the
// background), the size cap, the preview on a copy, names and formats, a run per target, a failing
// file, and the surface matrix with the owner's UI rules.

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

/// The colour put under the whole picture (the background, or a JPEG's white); null when none.
ImageShape? _behind(ImageChain c) => c.ops.whereType<ImageShape>().where((s) {
      final (verb, v) = s.path.commands.first;
      return s.paint.operator == ImageOperator.destinationOver && verb == 6 && v[0] == 0 && v[1] == 0;
    }).firstOrNull;

void main() {
  group('Device frame shapes and chain', () {
    test('Auto: an iPhone or an iPad on Apple’s systems, an Android phone on Android, else a laptop', () {
      const ios = TargetPlatform.iOS;
      expect(deviceKindFor(1179, 2556, DeviceKind.auto, platform: ios), DeviceKind.iphone);
      expect(deviceKindFor(2556, 1179, DeviceKind.auto, platform: ios), DeviceKind.iphone);
      expect(deviceKindFor(2064, 2752, DeviceKind.auto, platform: ios), DeviceKind.ipad);
      expect(deviceKindFor(2752, 2064, DeviceKind.auto, platform: TargetPlatform.macOS), DeviceKind.ipad);
      expect(deviceKindFor(2880, 1800, DeviceKind.auto, platform: ios), DeviceKind.laptop);
      expect(deviceKindFor(1000, 1000, DeviceKind.auto, platform: ios), DeviceKind.laptop);
      expect(deviceKindFor(1080, 2400, DeviceKind.auto, platform: TargetPlatform.android), DeviceKind.android);
      expect(deviceKindFor(2064, 2752, DeviceKind.auto, platform: TargetPlatform.android), DeviceKind.android);
      expect(deviceKindFor(2880, 1800, DeviceKind.auto, platform: TargetPlatform.android), DeviceKind.laptop);
      expect(deviceKindFor(1179, 2556, DeviceKind.browser), DeviceKind.browser);
    });

    test('a phone’s or tablet’s screen has its model’s shape, standing as asked; the others the photo’s or one chosen', () {
      const s = DeviceFrameSettings();
      expect(deviceScreenRatio(1179, 2556, DeviceKind.iphone, s), closeTo(1206 / 2622, 1e-9));
      expect(deviceScreenRatio(1179, 2556, DeviceKind.iphone, s.copyWith(model: DeviceModel.iphone17ProMax)), closeTo(1320 / 2868, 1e-9));
      expect(deviceScreenRatio(1179, 2556, DeviceKind.iphone, s.copyWith(model: DeviceModel.iphoneAir)), closeTo(1260 / 2736, 1e-9));
      expect(deviceScreenRatio(2556, 1179, DeviceKind.iphone, s), closeTo(2622 / 1206, 1e-9), reason: 'on its side, as the photo is');
      expect(deviceScreenRatio(2556, 1179, DeviceKind.iphone, s.copyWith(turn: DeviceTurn.upright)), closeTo(1206 / 2622, 1e-9));
      expect(deviceScreenRatio(1179, 2556, DeviceKind.ipad, s.copyWith(turn: DeviceTurn.side)), closeTo(2752 / 2064, 1e-9));
      expect(deviceScreenRatio(1179, 2556, DeviceKind.android, s), closeTo(1080 / 2400, 1e-9));
      expect(deviceScreenRatio(1000, 1000, DeviceKind.laptop, s), 1.25);
      expect(deviceScreenRatio(1000, 1000, DeviceKind.laptop, DeviceFrameSettings(aspect: deviceAspects[DeviceKind.laptop]![1])), 16 / 9);
      expect(deviceScreenRatio(1000, 3000, DeviceKind.window, s), 0.6);
    });

    test('a screenshot in an iPhone 17 Pro: shadow, body, the screenshot filling the screen, rounded screen, a gradient under', () {
      final c = deviceFrameChain(_screenshot, const DeviceFrameSettings(device: DeviceKind.iphone), const QuickOutputSettings(format: QuickOutputFormat.png));
      expect(c.ops.first, isA<ImageShadow>());
      final layer = _layer(c);
      final crop = layer.ops.whereType<ImageCrop>().single;
      expect(crop.height, 2556, reason: 'the 17 Pro’s screen is a hair narrower: the screenshot’s whole height, its own pixels');
      expect(crop.width, closeTo(2556 * 1206 / 2622, 1));
      expect(layer.ops.whereType<ImageResize>(), isEmpty, reason: 'its own pixels');
      final (w, h) = _canvas(c);
      expect(w, greaterThan(1179));
      expect(h, greaterThan(2556));
      final shapes = c.ops.whereType<ImageShape>().toList();
      expect(layer.ops.whereType<ImageShape>(), isEmpty);
      expect(layer.paint.operator, ImageOperator.sourceAtop, reason: 'drawn through a stencil of the rounded screen');
      final i = c.ops.indexOf(layer);
      expect(c.ops[1], isA<ImageShape>().having((s) => s.paint.operator, 'cut', ImageOperator.destinationOut), reason: 'the shadow only around the device');
      final stencil = c.ops[i - 1] as ImageShape;
      expect(stencil.paint.operator, ImageOperator.sourceOver);
      expect(stencil.path.commands.single.$1, 7, reason: 'a rounded rectangle');
      expect(stencil.path.commands.single.$2.last, closeTo(186 * 1179 / 1206, 2), reason: 'the 17 Pro’s display corner');
      final back = c.ops[i + 1] as ImageShape;
      expect((back.rule, back.paint.operator, back.colour), (ImageFillRule.evenOdd, ImageOperator.sourceAtop, ImageColour.black),
          reason: 'past the body the photo’s corners become shadow again');
      expect(c.ops.skip(i + 2).take(3).map((s) => (s as ImageShape).paint.operator), everyElement(ImageOperator.destinationOver),
          reason: 'the glass, band and buttons go in under the photo');
      expect(shapes.where((s) => s.paint.operator == ImageOperator.destinationOver), hasLength(3 + 128), reason: 'the device, then the gradient’s bands');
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
      expect(under, hasLength(5), reason: 'the base, the bezel and the lid, the colour, then a JPEG’s white');
      expect(_behind(laptop), under[3]);

      final clear = deviceFrameChain(_wide, const DeviceFrameSettings(device: DeviceKind.window, background: DeviceBackground.clear),
          const QuickOutputSettings(format: QuickOutputFormat.png));
      expect(_behind(clear), isNull);

      ImageColour body(DeviceTone t) => deviceFrameChain(_wide, DeviceFrameSettings(device: DeviceKind.browser, tone: t), const QuickOutputSettings())
          .ops
          .whereType<ImageShape>()
          .firstWhere((s) => s.paint.operator == ImageOperator.destinationOver)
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

  group('Phones and tablets drawn from their sizes', () {
    test('an iPhone 17 Pro upright: an even border, the display’s corners, the Dynamic Island, the buttons', () {
      final l = handheldLayout(DeviceModel.iphone17Pro.geometry, 1206, 2622);
      final (b, sc) = (l.body, l.screen);
      final e = 0.0396 * 1206;
      expect(sc.x, closeTo(e, 1e-9));
      expect(sc.y, closeTo(e, 1e-9));
      expect((sc.w, sc.h), (1206.0, 2622.0));
      expect(b.w - sc.x - sc.w, closeTo(e, 1e-9), reason: 'the same border all round');
      expect(b.h - sc.y - sc.h, closeTo(e, 1e-9));
      expect(sc.r, closeTo(62 * 3, 1e-9), reason: '62 points at 3 pixels a point');
      expect(b.r, closeTo(sc.r + e, 1e-9), reason: 'the body follows the display’s curve');
      expect(l.glass.x, greaterThan(0));
      expect(l.glass.x, lessThan(sc.x));
      final i = l.cutout!;
      expect(i.w, closeTo(375, 1e-9), reason: '125 × 37 points');
      expect(i.h, closeTo(111, 1e-9));
      expect(i.y - sc.y, closeTo(33, 1e-9), reason: '11 points below the top');
      expect(i.x + i.w / 2, closeTo(sc.x + sc.w / 2, 1e-9));
      expect(i.r, i.h / 2, reason: 'a pill');
      expect(l.camera, isNull);
      expect(l.buttons.where((x) => x.x < 0), hasLength(3), reason: 'Action and volume on the left');
      expect(l.buttons.where((x) => x.x + x.w > b.w), hasLength(2), reason: 'side button and Camera Control on the right');
    });

    test('on its side the island is on the left and the buttons top and bottom', () {
      final up = handheldLayout(DeviceModel.iphone17Pro.geometry, 1206, 2622);
      final l = handheldLayout(DeviceModel.iphone17Pro.geometry, 2622, 1206);
      expect(l.body.w, closeTo(up.body.h, 1e-9));
      expect(l.body.h, closeTo(up.body.w, 1e-9));
      expect((l.screen.w, l.screen.h), (2622.0, 1206.0));
      final i = l.cutout!;
      expect(i.h, greaterThan(i.w), reason: 'the island stands up');
      expect(i.x, lessThan(l.screen.x + 0.1 * l.screen.w));
      expect(i.y + i.h / 2, closeTo(l.screen.y + l.screen.h / 2, 1e-9));
      expect(l.buttons.where((x) => x.y < 0), hasLength(2), reason: 'the right side is the top');
      expect(l.buttons.where((x) => x.y + x.h > l.body.h), hasLength(3));
    });

    test('every iPhone has the island; the screens are the published ones', () {
      expect(DeviceModel.iphones, [DeviceModel.iphone17, DeviceModel.iphoneAir, DeviceModel.iphone17Pro, DeviceModel.iphone17ProMax]);
      expect([for (final m in DeviceModel.iphones) (m.geometry.screenWidth, m.geometry.screenHeight)],
          [(1206, 2622), (1260, 2736), (1206, 2622), (1320, 2868)]);
      for (final m in DeviceModel.iphones) {
        final g = m.geometry;
        final l = handheldLayout(g, g.screenWidth.toDouble(), g.screenHeight.toDouble());
        final points = g.screenWidth / 3;
        expect(l.cutout!.w, closeTo(125 * 3, 1e-6), reason: '${m.label}: the island is the same size on every one');
        expect(l.screen.r, closeTo(62 / points * g.screenWidth, 1e-6));
      }
      expect(DeviceModel.iphone17Pro.finishes, contains(DeviceFinish.orange));
      expect(DeviceModel.iphone17.finishes, [DeviceFinish.black, DeviceFinish.silver]);
    });

    test('the iPad has a thin even border and its camera on the long edge; the Android phone a punch hole', () {
      final pad = handheldLayout(DeviceModel.ipadPro.geometry, 2064, 2752);
      expect(pad.cutout, isNull);
      final c = pad.camera!;
      expect(c.x, greaterThan(pad.screen.x + pad.screen.w), reason: 'in the bezel');
      expect(c.y + c.h / 2, closeTo(pad.body.h / 2, 1e-9), reason: 'in the middle of the long edge');
      expect(pad.screen.x / 2064, lessThan(0.05));
      final side = handheldLayout(DeviceModel.ipadPro.geometry, 2752, 2064);
      expect(side.camera!.y, lessThan(side.screen.y), reason: 'on its side the camera is on top, as in a keyboard case');

      final droid = handheldLayout(DeviceModel.android.geometry, 1080, 2400);
      final p = droid.cutout!;
      expect(p.w, p.h);
      expect(p.r, p.w / 2, reason: 'round');
      expect(p.x + p.w / 2, closeTo(droid.screen.x + 540, 1e-9));
      expect(droid.buttons.every((x) => x.x > droid.screen.x), isTrue, reason: 'buttons on the right');
    });

    test('a wide screenshot in an iPhone turns it on its side; Upright keeps it standing', () {
      const wide = ImageFileInfo(format: 'png', width: 2622, height: 1206);
      final (w, h) = _canvas(deviceFrameChain(wide, const DeviceFrameSettings(device: DeviceKind.iphone), const QuickOutputSettings()));
      expect(w, greaterThan(h));
      final (uw, uh) = _canvas(deviceFrameChain(wide, const DeviceFrameSettings(device: DeviceKind.iphone, turn: DeviceTurn.upright), const QuickOutputSettings()));
      expect(uh, greaterThan(uw));
    });
  });

  group('Device frame', () {
    testWidgets('Auto puts a screenshot in an iPhone on iOS, saved as PNG; the preview is drawn on a copy', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, deviceFrameTool, [h.photo('Screenshot.png', format: 'png', width: 1179, height: 2556)]);
      expect(h.fake.calls, contains('openBytes'), reason: 'the copy the preview is drawn on');
      expect(find.text('An iPhone for this one, from its shape.'), findsOneWidget);
      expect(find.byKey(DeviceFrameKeys.modelChip(DeviceModel.iphone17Pro)), findsOneWidget, reason: 'the model row shows for an iPhone');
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
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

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
      final colour = _behind(files.first)!.colour;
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
      expect(_behind(c), isNull);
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
        await h.tap(tester, find.byKey(DeviceFrameKeys.deviceChip(DeviceKind.iphone)));
        await h.tap(tester, find.byKey(DeviceFrameKeys.finishChip(DeviceFinish.orange)));
        await h.tap(tester, find.byKey(DeviceFrameKeys.backgroundChip(DeviceBackground.colour)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
