// The chain's encoding: the shared fixture (test_fixtures/image/chain_v1.dvir), which the core's
// recipe reader also reads in its tests, and the record layout of each operation.

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every operation and output field once.
ImageChain everything() {
  final path = ImagePath()
    ..moveTo(1, 2)
    ..lineTo(3, 4)
    ..quadTo(5, 6, 7, 8)
    ..cubicTo(1, 2, 3, 4, 5, 6)
    ..close()
    ..arc(10, 10, 4, 3, 0, 1.5)
    ..rect(0, 0, 8, 6)
    ..roundedRect(1, 1, 6, 4, 1)
    ..ellipse(5, 5, 2, 3)
    ..border(0, 0, 10, 10, 2, 1);
  const cube = 'LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n';
  return ImageChain.input(
    ops: [
      const ImageOrient.upright(),
      const ImageCrop(2, 3, 100, 80),
      const ImageResize(50, 40, filter: ImageResizeFilter.mitchell, linearLight: true),
      ImageOrient.rotate90,
      const ImageRotate(12.5, expand: false, sampling: ImageSampling.bilinear, edge: ImageEdge.colour(ImageColour(1, 0, 0, 0.5))),
      const ImagePerspective([0, 0, 40, 1, 39, 30, 1, 29], width: 40, height: 30),
      const ImageWarp(40, 30, [1, 0, 0, 0, 1, 0, 0, 0, 1], edge: ImageEdge.nearest()),
      const ImageConvert(ImageColourSpace.displayP3, intent: ImageIntent.relativeColorimetric),
      ImageProfile(Uint8List.fromList([1, 2, 3])),
      const ImageLut(cube),
      ImageShape(path, const ImageColour(0, 0.5, 1), rule: ImageFillRule.evenOdd, strokeWidth: 2, paint: const ImagePaint(blend: ImageBlend.multiply, opacity: 0.5)),
      ImageShadow(ImagePath()..rect(1, 1, 5, 5), dx: 2, dy: 3, sigma: 4),
      ImageLayer(1, frame: 2, x: -3, y: 4, ops: [const ImageResize(10, 10)], paint: const ImagePaint(operator: ImageOperator.sourceAtop)),
      const ImageMatte(1, source: ImageMatteSource.luminance, invert: true),
      const ImageSubject(invert: true, keepText: true),
      const ImageText('Dovo ÄÖ', x: 4, y: 5, size: 20, maxWidth: 100, align: ImageTextAlign.centre, font: 'Figtree'),
    ],
    output: const ImageOutput(ImageFileFormat.png, quality: 80, keep: ImageMetadataKeep.colourOnly, frames: ImageFrames.animation, colours: 64, dither: ImageDither.ordered, loops: 0, iconSizes: [16, 32]),
    frames: const [ImageFrameRef(0, 0, Duration(milliseconds: 100)), ImageFrameRef(1, 3, Duration(milliseconds: 40))],
  );
}

void main() {
  final fixture = File('test_fixtures/image/chain_v1.dvir');

  test('the chain of every operation is the shared fixture, byte for byte', () {
    final bytes = everything().encode();
    if (!fixture.existsSync() || Platform.environment['DOVO_UPDATE_FIXTURES'] == '1') fixture.writeAsBytesSync(bytes);
    expect(bytes, fixture.readAsBytesSync());
  });

  test('a chain starts with the header and its base, then its output, frames and operations', () {
    final b = ImageChain.input(input: 2, frame: 7).then(const ImageCrop(1, 2, 3, 4)).encode();
    final d = ByteData.sublistView(b);
    expect(String.fromCharCodes(b.sublist(0, 4)), 'DVIR');
    expect(d.getUint16(4, Endian.little), 1);
    // BASE: tag, length 7, kind 0, input 2, frame 7.
    expect(b[8], 0x01);
    expect(d.getUint32(9, Endian.little), 7);
    expect(b.sublist(13, 20), [0, 2, 0, 7, 0, 0, 0]);
    // CROP: four u32.
    expect(b[20], 0x10);
    expect(d.getUint32(21, Endian.little), 16);
    expect(d.getUint32(25 + 12, Endian.little), 4);
    expect(b.length, 25 + 16);

    final canvas = ImageChain.canvas(30, 20, colour: ImageColour.white, alpha: false).savedAs(const ImageOutput(ImageFileFormat.jpeg)).encode();
    final c = ByteData.sublistView(canvas);
    expect(canvas[13], 1);
    expect(c.getUint32(14, Endian.little), 30);
    expect(c.getFloat32(22, Endian.little), 1);
    expect(canvas[38], 0);
    // OUTPUT: jpeg (1), quality 90, no location, a still.
    expect(canvas[39], 0x02);
    expect(canvas.sublist(44, 48), [1, 90, 1, 0]);
  });

  test('a chain is immutable: then and savedAs give new chains', () {
    final a = ImageChain.input();
    final b = a.then(const ImageSubject());
    expect(a.ops, isEmpty);
    expect(b.ops, hasLength(1));
    expect(b.savedAs(const ImageOutput(ImageFileFormat.gif)).output?.format, ImageFileFormat.gif);
    expect(b.output, isNull);
    expect(() => b.ops.add(const ImageSubject()), throwsUnsupportedError);
  });

  test('large chains grow their buffer', () {
    var chain = ImageChain.input();
    final text = 'x' * 5000;
    for (var i = 0; i < 20; i++) {
      chain = chain.then(ImageText(text));
    }
    expect(chain.encode().length, greaterThan(20 * 5000));
  });
}
