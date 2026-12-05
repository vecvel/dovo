// The device engine's binding against the core built for the Mac: the core's static library
// (cargo build -p dovo_core --release in packages/dovo_media_engine/core) is linked into a
// dynamic library here, and the engine runs through it as on the phone, without the platform's
// HEIC, subject and text functions. Skipped when the library hasn't been built.
@TestOn('mac-os')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_render/bridge.dart';
import 'package:dovo_render/image.dart';
import 'package:flutter_test/flutter_test.dart';

final _static = File('../dovo_media_engine/core/target/release/libdovo_core.a');

void main() {
  late Directory dir;
  FfiImageEngine? engine;

  setUpAll(() async {
    if (!_static.existsSync()) return;
    dir = Directory.systemTemp.createTempSync('dovo-image-ffi-');
    final dylib = '${dir.path}/libdovo_core.dylib';
    final r = await Process.run('xcrun', ['clang', '-dynamiclib', '-o', dylib, '-Wl,-force_load,${_static.absolute.path}', '-framework', 'CoreFoundation']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    engine = FfiImageEngine.load(libraryPath: dylib);
  });

  tearDownAll(() {
    if (_static.existsSync()) dir.deleteSync(recursive: true);
  });

  bool skip() {
    if (engine == null) markTestSkipped('the core is not built for the Mac (${_static.path})');
    return engine == null;
  }

  ImageChain card(ImageColour colour) => ImageChain.canvas(40, 30, colour: colour, alpha: false, ops: [
        ImageShape(ImagePath()..rect(10, 5, 20, 20), const ImageColour(1, 0, 0)),
      ]);

  test('encodes, opens, describes, previews and saves', () async {
    if (skip()) return;
    final e = engine!;
    expect(e.features.writeHeic, isFalse);
    final png = await e.encode(card(ImageColour.white).savedAs(const ImageOutput(ImageFileFormat.png)), []);
    expect(png.sublist(1, 4), 'PNG'.codeUnits);
    final s = await e.openBytes(png);
    expect((s.info.format, s.info.width, s.info.height, s.info.frames, s.info.bytes), ('png', 40, 30, 1, png.length));

    final p = await e.preview(ImageChain.input(), [s], maxPixels: 300);
    expect((p.width, p.height, p.channels), (20, 15, 4));
    // The middle is the red square.
    final mid = (7 * p.width + 10) * 4;
    expect(p.bytes.sublist(mid, mid + 4), [255, 0, 0, 255]);

    final task = ImageTask();
    final path = '${dir.path}/small.jpg';
    await e.save(ImageChain.input(ops: [const ImageResize(20, 15)], output: const ImageOutput(ImageFileFormat.jpeg, quality: 70)), [s], path, task: task);
    expect(task.latest, 1);
    final j = await e.open(path);
    expect((j.info.format, j.info.width, j.info.height), ('jpeg', 20, 15));
    e
      ..close(j)
      ..close(s);
  });

  test('makes an animation and reads its frames back', () async {
    if (skip()) return;
    final e = engine!;
    final a = await e.openBytes(await e.encode(card(ImageColour.white).savedAs(const ImageOutput(ImageFileFormat.png)), []));
    final b = await e.openBytes(await e.encode(card(ImageColour.black).savedAs(const ImageOutput(ImageFileFormat.png)), []));
    final path = '${dir.path}/anim.gif';
    await e.save(
      ImageChain.input(
        output: const ImageOutput(ImageFileFormat.gif, frames: ImageFrames.animation, loops: 0),
        frames: const [ImageFrameRef(0, 0, Duration(milliseconds: 100)), ImageFrameRef(1, 0, Duration(milliseconds: 200))],
      ),
      [a, b],
      path,
    );
    final g = await e.open(path);
    expect((g.info.format, g.info.frames, g.info.animated, g.info.loops, g.info.duration), ('gif', 2, true, 0, const Duration(milliseconds: 300)));
    final frames = await e.frames(g, count: 5, maxPixels: 300);
    expect(frames.map((f) => f.delay.inMilliseconds), [100, 200]);
    expect((frames[1].pixels.width, frames[1].pixels.bytes[0]), (20, 0));
    for (final s in [a, b, g]) {
      e.close(s);
    }
  });

  test('fails with codes and messages, and stops cancelled work', () async {
    if (skip()) return;
    final e = engine!;
    await expectLater(e.openBytes(Uint8List.fromList([1, 2, 3])), throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.invalid)));
    await expectLater(e.open('${dir.path}/missing.png'), throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.io)));
    final s = await e.openBytes(await e.encode(card(ImageColour.white).savedAs(const ImageOutput(ImageFileFormat.png)), []));
    await expectLater(
      e.encode(ImageChain.input(), [s]),
      throwsA(isA<ImageEngineException>().having((x) => (x.code, x.message), 'failure', (ImageErrorCode.chain, 'recipe: a recipe without an output'))),
    );
    await expectLater(
      e.encode(ImageChain.input(output: const ImageOutput(ImageFileFormat.heic)), [s]),
      throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.unsupported)),
    );
    final task = ImageTask()..cancel();
    await expectLater(
      e.encode(ImageChain.input(output: const ImageOutput(ImageFileFormat.png)), [s], task: task),
      throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.cancelled)),
    );
    e.maxPixels = 100;
    await expectLater(e.encode(ImageChain.input(output: const ImageOutput(ImageFileFormat.png)), [s]), throwsA(isA<ImageEngineException>().having((x) => x.code, 'code', ImageErrorCode.tooLarge)));
    e.maxPixels = 0;
    e.close(s);
  });
}
