// setEngineDrawsSubtitles: the hybrid engine passes it to libmpv (never to AVPlayer, never moving
// the file), once per change, and to a libmpv created later.
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_av_player_host.dart';

class _Mpv extends FakePlaybackEngine {
  final Object controller = Object();

  @override
  dynamic get videoController => controller;
}

void main() {
  late FakeAvPlayerHost host;
  late _Mpv mpv;
  late int mpvCreated;
  late HybridPlaybackEngine engine;

  setUp(() async {
    host = FakeAvPlayerHost();
    mpv = _Mpv();
    mpvCreated = 0;
    engine = HybridPlaybackEngine(
      createMpv: () {
        mpvCreated++;
        return mpv;
      },
      avHost: host,
      sidecarLookup: (path, _) async => false,
    );
    await engine.initialize();
  });

  tearDown(() => engine.dispose());

  test('libmpv playing: each change reaches it once', () async {
    await engine.open(MediaSource.file('/m/a.mkv'));
    expect(engine.activeKind, PlaybackEngineKind.mpv);
    await engine.setEngineDrawsSubtitles(false);
    await engine.setEngineDrawsSubtitles(false);
    await engine.setEngineDrawsSubtitles(true);
    expect(mpv.engineDrawsSubtitlesCalls, [false, true]);
  });

  test('on AVPlayer it never moves the file; a libmpv taking over later gets it', () async {
    await engine.open(MediaSource.file('/m/a.mp4'));
    expect(engine.activeKind, PlaybackEngineKind.avPlayer);
    await host.push(status: 'playing', positionMs: 1000);
    await engine.setEngineDrawsSubtitles(false);
    expect(engine.activeKind, PlaybackEngineKind.avPlayer);
    expect(mpvCreated, 0);

    await engine.setVideoAdjust(const VideoAdjust(brightness: 20));
    await pumpEvents();
    expect(engine.activeKind, PlaybackEngineKind.mpv);
    expect(mpv.engineDrawsSubtitlesCalls, [false]);
  });

  test('AVPlayer ignores it (iOS draws its captions)', () async {
    final av = AvPlayerEngine(host: host);
    await av.setEngineDrawsSubtitles(false);
    expect(host.calls, isEmpty);
  });
}
