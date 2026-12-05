// Border and frame (ENGINE_TODO §3D) through the shared screen on the fake engine: the layout
// (border, corners, room to a shape, room for the shadow), the chain front to back (shadow, the
// photo through its stencil, the border and the background under it), the preview on a copy,
// names and formats, a run per target, a failing file, and the surface matrix with the owner's UI
// rules.

import 'dart:typed_data';

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

const _photo = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000);

/// The saved files' chains (not the previews), in order.
List<ImageChain> _files(QuickToolHarness h) => [for (final s in h.fake.saved) if (s.$2 != null) s.$1];

/// A canvas chain's size, from its recipe (the base record: tag, length, kind, width, height).
(int, int) _canvas(ImageChain chain) {
  final d = ByteData.sublistView(chain.encode());
  expect((d.getUint8(8), d.getUint8(13)), (0x01, 1), reason: 'a canvas base');
  return (d.getUint32(14, Endian.little), d.getUint32(18, Endian.little));
}

List<ImageOperator> _shapeOperators(ImageChain c) => [for (final s in c.ops.whereType<ImageShape>()) s.paint.operator];

void main() {
  group('Border and frame layout and chain', () {
    test('a border of the shorter side, room to a shape, room for the shadow', () {
      final plain = borderLayoutFor(4000, 3000, const BorderSettings());
      expect((plain.width, plain.height, plain.photo.x, plain.photo.y), (4300, 3300, 150.0, 150.0));
      final square = borderLayoutFor(4000, 3000, const BorderSettings(shape: BorderShape.square));
      expect((square.width, square.height, square.frame.y), (4300, 4300, 500.0));
      final story = borderLayoutFor(4000, 3000, const BorderSettings(width: 0, shape: BorderShape.story));
      expect((story.width, story.height), (4000, 7111));
      final shadow = borderLayoutFor(4000, 3000, const BorderSettings(width: 0, shadow: true));
      expect((shadow.width, shadow.height, shadow.photo.x), (4640, 3640, 320.0));
      final round = borderLayoutFor(4000, 3000, const BorderSettings(width: 2, corners: 10));
      expect((round.outer, round.inner), (312.0, 252.0), reason: 'the photo’s corners follow the frame’s');
    });

    test('front to back: the photo, the border and the background under it; a JPEG gets white', () {
      final c = borderChain(_photo, const BorderSettings(shape: BorderShape.square, background: BorderBackground.colour), const QuickOutputSettings());
      expect(_canvas(c), (4300, 4300));
      final layer = c.ops.whereType<ImageLayer>().single;
      expect((layer.input, layer.x, layer.y, layer.paint.operator), (0, 150, 650, ImageOperator.sourceOver));
      expect(layer.ops.first, isA<ImageOrient>());
      expect(_shapeOperators(c), [ImageOperator.destinationOver, ImageOperator.destinationOver, ImageOperator.destinationOver]);
      expect(c.ops.whereType<ImageShadow>(), isEmpty);
      expect(c.output?.format, ImageFileFormat.jpeg);
    });

    test('rounded corners go through a stencil; a shadow is cleared under the frame and kept in the corners', () {
      final c = borderChain(_photo, const BorderSettings(width: 0, corners: 10, shadow: true, background: BorderBackground.clear),
          const QuickOutputSettings(format: QuickOutputFormat.png));
      expect(c.ops.first, isA<ImageShadow>());
      expect(_shapeOperators(c), [ImageOperator.destinationOut, ImageOperator.sourceOver, ImageOperator.sourceAtop]);
      expect(c.ops.whereType<ImageLayer>().single.paint.operator, ImageOperator.sourceAtop);
      expect(c.ops.whereType<ImageShape>().last.rule, ImageFillRule.evenOdd);
    });

    test('the blurred background is the photo, made tiny and stretched, under everything', () {
      final c = borderChain(_photo, const BorderSettings(shape: BorderShape.wide), const QuickOutputSettings(format: QuickOutputFormat.png));
      final layers = c.ops.whereType<ImageLayer>().toList();
      expect(layers.length, 2);
      final blur = layers.last;
      expect(blur.paint.operator, ImageOperator.destinationOver);
      final resizes = blur.ops.whereType<ImageResize>().toList();
      expect(resizes.first.width, lessThan(40));
      expect((resizes.last.width, resizes.last.height), _canvas(c));
    });

    test('an animation is framed as one picture', () {
      const gif = ImageFileInfo(format: 'gif', width: 400, height: 300, frames: 8, animated: true);
      expect(borderChain(gif, const BorderSettings(), const QuickOutputSettings(format: QuickOutputFormat.gif)).output?.frames, ImageFrames.still);
    });
  });

  group('Border and frame', () {
    testWidgets('frames a photo in its own format; the preview is drawn on a copy', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, borderFrameTool, [h.photo('beach.png', format: 'png')]);
      expect(h.fake.calls, contains('openBytes'), reason: 'the copy the preview is drawn on');
      expect(find.byKey(BorderFrameKeys.backgroundChip(BorderBackground.blur)), findsNothing, reason: 'nothing shows around the frame yet');
      await h.run(tester);
      final c = _files(h).single;
      expect(_canvas(c), (4300, 3300));
      expect(c.output?.format, ImageFileFormat.png);
      expect(h.librarySaves.single.$1.name, 'beach framed.png');
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the border, its colour, the corners and the shape change the chain', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, borderFrameTool, [h.photo('a.jpg'), h.photo('b.jpg', width: 3000, height: 4000)]);
      tester.widget<QuickSliderRow>(find.byKey(BorderFrameKeys.width)).onChanged!(10);
      await h.settle(tester);
      await h.reveal(tester, find.byKey(BorderFrameKeys.colour));
      tester.widget<DovoColorRow>(find.byKey(BorderFrameKeys.colour)).onChanged(const Color(0xFF000000));
      await h.settle(tester);
      tester.widget<QuickSliderRow>(find.byKey(BorderFrameKeys.corners)).onChanged!(15);
      await h.settle(tester);
      await h.tap(tester, find.byKey(BorderFrameKeys.shapeChip(BorderShape.portrait)));
      await h.tap(tester, find.byKey(BorderFrameKeys.backgroundChip(BorderBackground.colour)));
      await h.reveal(tester, find.byKey(BorderFrameKeys.backgroundColour));
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      final files = _files(h);
      expect([for (final c in files) _canvas(c)], [(4600, 5750), (3680, 4600)]);
      final border = files.first.ops.whereType<ImageShape>().firstWhere((s) => s.paint.operator == ImageOperator.destinationOver);
      expect(border.colour, ImageColour.black);
      expect(files.first.ops.whereType<ImageLayer>().single.paint.operator, ImageOperator.sourceAtop);
      expect(h.fileOut.saves.single.$1, ['a framed.jpg', 'b framed.jpg']);
    });

    testWidgets('no border, a shadow over a clear background to Files; share another', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, borderFrameTool, [h.photo('a.png', format: 'png')]);
      tester.widget<QuickSliderRow>(find.byKey(BorderFrameKeys.width)).onChanged!(0);
      await h.settle(tester);
      expect(find.byKey(BorderFrameKeys.colour), findsNothing);
      await h.tap(tester, find.byKey(BorderFrameKeys.shadow));
      await h.tap(tester, find.byKey(BorderFrameKeys.backgroundChip(BorderBackground.clear)));
      expect(find.textContaining('a JPEG gets white'), findsOneWidget);
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      final c = _files(h).single;
      expect(c.ops.first, isA<ImageShadow>());
      expect(c.ops.whereType<ImageLayer>(), hasLength(1), reason: 'no blurred background');
      expect(h.fileOut.saves.single.$1, ['a framed.png']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final s = QuickToolHarness();
      await s.pump(tester, borderFrameTool, [s.photo('b.jpg')]);
      await s.saveTo(tester, QuickSaveTarget.share);
      await s.run(tester);
      expect(s.fileOut.shares.single, ['b framed.jpg']);
    });

    testWidgets('a photo that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.io, 'io');
      await h.pump(tester, borderFrameTool, [h.photo('gone.jpg'), h.photo('here.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('gone.jpg'), findsOneWidget);
      expect(find.text('The file couldn’t be read or written.'), findsOneWidget);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, borderFrameTool, [h.photo('A photo with a rather long name.heic', format: 'heif'), h.photo('b.jpg')], surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        await h.tap(tester, find.byKey(BorderFrameKeys.shapeChip(BorderShape.story)));
        await h.tap(tester, find.byKey(BorderFrameKeys.backgroundChip(BorderBackground.colour)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
