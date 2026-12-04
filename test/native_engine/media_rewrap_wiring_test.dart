// The MP4 rewrap port at the app root (docs/v1.2/player/NATIVE_ENGINE.md, foundation): only on iOS
// with DOVO_NATIVE_ENGINE, output names next to each other never clash, and cancel and failures
// reach the callers.
import 'dart:io';

import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_data/files.dart' show RewrapCancellation;
// ignore: implementation_imports
import 'package:dovo_features/src/flags.dart';
import 'package:dovo/wiring/media_rewrap_wiring.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeRewrapper implements MediaRewrapper {
  final calls = <(String, String)>[];
  RewrapOutcome outcome = const RewrapOutcome(ok: true);
  Future<void> Function()? cancel;

  @override
  Future<bool> canRewrap(String path) async => true;

  @override
  Future<RewrapOutcome> rewrap(String inputPath, String outputPath,
      {void Function(double fraction)? onProgress, void Function(Future<void> Function() cancel)? onStart}) async {
    calls.add((inputPath, outputPath));
    onStart?.call(() async => cancel?.call());
    onProgress?.call(1);
    return outcome;
  }
}

void main() {
  tearDown(FeatureFlags.debugReset);

  test('the port exists only on iOS with the native engine on', () {
    FeatureFlags.debugNativeEngineOverride = false;
    expect(mediaRewrapOverrides(platform: TargetPlatform.iOS), isEmpty);
    FeatureFlags.debugNativeEngineOverride = true;
    expect(mediaRewrapOverrides(platform: TargetPlatform.iOS), hasLength(2)); // the library's and the editor's
    expect(mediaRewrapOverrides(platform: TargetPlatform.android), isEmpty);
  });

  test('MKV and WebM are handled; the MP4 is named after the file and never overwrites one', () async {
    final fake = _FakeRewrapper();
    final port = NativeMediaRewrapPort(fake);
    expect(port.handles('/a/Film.MKV'), isTrue);
    expect(port.handles('/a/clip.webm'), isTrue);
    expect(port.handles('/a/clip.mp4'), isFalse);
    final dir = await Directory.systemTemp.createTemp('rewrap_test_');
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/Film.mp4').writeAsString('taken');
    final r = await port.toMp4('/a/Film.mkv', outputDir: dir.path);
    expect(r.ok, isTrue);
    expect(r.path, '${dir.path}/Film (2).mp4');
    expect(fake.calls.single, ('/a/Film.mkv', '${dir.path}/Film (2).mp4'));
  });

  test('cancel reaches the native job; a cancelled or failed rewrap gives no file', () async {
    final fake = _FakeRewrapper()..outcome = const RewrapOutcome(ok: false, error: 'cancelled');
    var cancelled = false;
    fake.cancel = () async => cancelled = true;
    final stop = RewrapCancellation();
    final dir = await Directory.systemTemp.createTemp('rewrap_test_');
    addTearDown(() => dir.delete(recursive: true));
    final r = await NativeMediaRewrapPort(fake).toMp4('/a/Film.mkv', outputDir: dir.path, cancellation: stop);
    await stop.cancel();
    expect(cancelled, isTrue);
    expect(r.ok, isFalse);
    expect(r.cancelled, isTrue);
    fake.outcome = const RewrapOutcome(ok: false, error: 'unsupported');
    final failed = await NativeMediaRewrapPort(fake).toMp4('/a/Film.mkv', outputDir: dir.path);
    expect(failed.ok, isFalse);
    expect(failed.cancelled, isFalse);
  });
}
