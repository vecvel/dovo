// The contract's values: file descriptions as the core writes them, feature bits, tasks and
// error codes; and the fake engine widget tests use.

import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a description reads the JSON the core writes', () {
    final info = ImageFileInfo.fromJson({
      'format': 'jpeg', 'width': 4032, 'height': 3024, 'orientation': 6, 'displayWidth': 3024, 'displayHeight': 4032, 'frames': 1, //
      'animated': false, 'loops': null, 'durationMs': 0, 'hasAlpha': false, 'bits': 8, 'bytes': 2400000, 'hasProfile': true,
      'hasExif': true, 'hasXmp': false, 'hasLocation': true, 'profile': 'Display P3', 'make': 'Apple', 'model': 'iPhone 17 Pro',
      'taken': '2026:12:05 10:11:12',
    });
    expect((info.format, info.width, info.height, info.displayWidth, info.displayHeight), ('jpeg', 4032, 3024, 3024, 4032));
    expect((info.hasLocation, info.profile, info.model, info.loops, info.bits), (true, 'Display P3', 'iPhone 17 Pro', null, 8));
    final gif = ImageFileInfo.fromJson({'format': 'gif', 'width': 10, 'height': 5, 'frames': 3, 'animated': true, 'loops': 0, 'durationMs': 300});
    expect((gif.frames, gif.animated, gif.loops, gif.duration, gif.orientation), (3, true, 0, const Duration(milliseconds: 300), 1));
  });

  test('feature bits and error codes follow the core', () {
    final f = ImageFeatures.fromBits(2 | 8);
    expect((f.readHeif, f.writeHeic, f.subject, f.text, f.things), (false, true, false, true, false));
    expect(ImageFeatures.fromBits(4 | 16).things, isTrue, reason: 'each thing in front on its own');
    expect(ImageErrorCode.of(5), ImageErrorCode.cancelled);
    expect(ImageErrorCode.of(9), ImageErrorCode.argument);
    expect(ImageErrorCode.of(99), ImageErrorCode.fault);
  });

  test('a task reports progress and stops its work once', () async {
    final task = ImageTask();
    final seen = <double>[];
    final sub = task.progress.listen(seen.add);
    var stops = 0;
    task.attach(() => stops++);
    task
      ..report(0.5)
      ..report(0.5)
      ..report(1)
      ..cancel()
      ..cancel();
    expect(seen, [0.5, 1.0]);
    expect((task.latest, stops, task.isCancelled), (1.0, 1, true));
    // Cancelled before the work starts: stopped as it attaches.
    final early = ImageTask()..cancel();
    early.attach(() => stops++);
    expect(stops, 2);
    await sub.cancel();
  });

  group('the fake engine', () {
    test('opens, previews and saves, logging each call', () async {
      final e = FakeImageEngine()..infos['/a.heic'] = const ImageFileInfo(format: 'heif', width: 4000, height: 3000, orientation: 6);
      final s = await e.open('/a.heic');
      expect((s.info.displayWidth, e.openSources), (3000, 1));
      final p = await e.preview(ImageChain.input(), [s], maxPixels: 12000);
      expect((p.width, p.height, p.bytes.length), (94, 126, 94 * 126 * 4));
      final task = ImageTask();
      final chain = ImageChain.input(ops: [const ImageOrient.upright()], output: const ImageOutput(ImageFileFormat.jpeg));
      await e.save(chain, [s], '/out.jpg', task: task);
      expect((e.saved.single.$2, task.latest), ('/out.jpg', 1.0));
      expect(await e.encode(chain, [s]), Uint8List.fromList('FAKE'.codeUnits));
      e.close(s);
      await expectLater(e.preview(ImageChain.input(), [s]), throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.argument)));
      expect(e.calls, ['open', 'preview', 'save', 'encode', 'close', 'preview']);
    });

    test('fails as told, refuses chains without an output and stops cancelled work', () async {
      final e = FakeImageEngine(features: ImageFeatures.none);
      expect(e.features.writeHeic, isFalse);
      e.failNext['open'] = const ImageEngineException(ImageErrorCode.invalid, 'damaged');
      await expectLater(e.open('/x.jpg'), throwsA(isA<ImageEngineException>()));
      final s = await e.open('/x.jpg');
      await expectLater(e.save(ImageChain.input(), [s], '/y.png'), throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.chain)));
      final task = ImageTask()..cancel();
      await expectLater(
        e.save(ImageChain.input(output: const ImageOutput(ImageFileFormat.png)), [s], '/y.png', task: task),
        throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.cancelled)),
      );
      await expectLater(e.frames(s, first: 1), throwsA(isA<ImageEngineException>()));
      expect(e.saved, isEmpty);
    });
  });
}
