// The image engine in the app on iOS (ENGINE_TODO §3D, image engine part 1): the core linked into
// the app, with the system's HEIC, subject and text functions registered by the render plugin.
// Pictures are made by the engine itself; the subject check uses a photo from the test media:
//
//   flutter test integration_test/v12/image_engine/image_engine_test.dart -d <simulator> \
//     --dart-define=IMAGE_MEDIA_DIR=$HOME/Desktop/vecvel/dovo-test-media/image

import 'dart:io';

import 'package:dovo_render/bridge.dart';
import 'package:dovo_render/image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _media = String.fromEnvironment('IMAGE_MEDIA_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late FfiImageEngine engine;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('image-engine-');
    engine = FfiImageEngine.load()!;
  });

  tearDownAll(() => dir.deleteSync(recursive: true));

  ImageChain card() => ImageChain.canvas(640, 480, colour: ImageColour.white, alpha: false, ops: [
        ImageShape(ImagePath()..rect(160, 120, 320, 240), const ImageColour(1, 0, 0)),
      ]);

  test('the system adds HEIC, subjects and text', () {
    final f = engine.features;
    expect((f.readHeif, f.writeHeic, f.subject, f.text), (true, true, true, true));
  });

  test('saves JPEG, PNG and HEIC and reads them back', () async {
    for (final (format, name) in [(ImageFileFormat.jpeg, 'jpeg'), (ImageFileFormat.png, 'png'), (ImageFileFormat.heic, 'heif')]) {
      final path = '${dir.path}/card.$name';
      final task = ImageTask();
      await engine.save(card().savedAs(ImageOutput(format, quality: 90)), [], path, task: task);
      expect(task.latest, 1);
      final s = await engine.open(path);
      expect((s.info.format, s.info.width, s.info.height), (name, 640, 480), reason: name);
      final p = await engine.preview(ImageChain.input(ops: [const ImageResize(64, 48)]), [s], maxPixels: 64 * 48);
      // The middle is red, a corner white (within what lossy formats change).
      final mid = (24 * 64 + 32) * 4;
      expect(p.bytes[mid], greaterThan(230), reason: name);
      expect(p.bytes[mid + 1], lessThan(25), reason: name);
      expect(p.bytes.sublist(0, 3).every((v) => v > 230), isTrue, reason: name);
      engine.close(s);
    }
  });

  test('sets text', () async {
    final p = await engine.preview(
      ImageChain.canvas(400, 100, colour: ImageColour.black, alpha: false, ops: [const ImageText('Dovo', x: 10, y: 10, size: 60)]),
      [],
      maxPixels: 40000,
    );
    expect(p.bytes.any((v) => v > 200), isTrue);
  });

  test('finds the subject of a photo', () async {
    if (_media.isEmpty) return markTestSkipped('pass --dart-define=IMAGE_MEDIA_DIR');
    final s = await engine.open('$_media/suites/kodak/kodim23.png');
    final chain = ImageChain.input(ops: [const ImageSubject()]);
    if (Directory.systemTemp.path.contains('CoreSimulator')) {
      // Vision's subject requests need the Neural Engine: on the simulator they fail, and so
      // does the operation (never an empty cut-out that looks like "no subject").
      await expectLater(
        engine.preview(chain, [s]),
        throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.platform)),
      );
    } else {
      final p = await engine.preview(chain, [s], maxPixels: 1 << 20);
      expect((p.width, p.height, p.channels), (768, 512, 4));
      var clear = 0, kept = 0;
      for (var i = 3; i < p.bytes.length; i += 4) {
        if (p.bytes[i] < 32) clear++;
        if (p.bytes[i] >= 224) kept++;
      }
      // The two parrots are kept, the leaves around them cut away.
      expect(clear, greaterThan(p.width * p.height ~/ 5));
      expect(kept, greaterThan(p.width * p.height ~/ 5));
    }
    engine.close(s);
  });

  test('stops cancelled work', () async {
    final task = ImageTask()..cancel();
    await expectLater(
      engine.encode(card().savedAs(const ImageOutput(ImageFileFormat.png)), [], task: task),
      throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.cancelled)),
    );
  });
}
