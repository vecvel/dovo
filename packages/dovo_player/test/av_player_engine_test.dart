// AvPlayerEngine over a fake native host: state mapping, volume scale, A-B loop, errors and dispose.
import 'dart:async';

import 'package:dovo_player/src/platform/pigeon/avplayer_api.g.dart' show AvChapterMsg;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_av_player_host.dart';

void main() {
  late FakeAvPlayerHost host;
  late AvPlayerEngine engine;
  late List<PlayerSnapshot> snaps;
  late List<PlayerError> errors;

  Future<void> setUpEngine({bool handOff = false}) async {
    host = FakeAvPlayerHost();
    engine = AvPlayerEngine(host: host, handOffUnsupported: handOff);
    snaps = [];
    errors = [];
    engine.snapshots.listen(snaps.add);
    engine.errors.listen(errors.add);
    await engine.initialize();
  }

  tearDown(() => engine.dispose());

  test('initialize creates one native player, the handle carries its id', () async {
    await setUpEngine();
    expect(host.calls.where((c) => c == 'create'), hasLength(1));
    expect(engine.videoController, AvVideoHandle(host.lastId!));
    expect(engine.textureId.value, isNull);
  });

  test('a local file opens as a file:// URL with the volume, rate and start', () async {
    await setUpEngine();
    await engine.setVolume(50);
    await engine.setMuted(true);
    await engine.setSpeed(1.5);
    await engine.open(MediaSource.file('/media/My clip.mp4'), startAt: const Duration(seconds: 12));
    final req = host.opened.single;
    expect(req.url, 'file:///media/My%20clip.mp4');
    expect(req.isLocalFile, isTrue);
    expect(req.autoplay, isTrue);
    expect(req.volume, 0.5);
    expect(req.muted, isTrue);
    expect(req.rate, 1.5);
    expect(req.startMs, 12000);
    expect(snaps.last.status, PlaybackStatus.loading);
    expect(snaps.last.engineKind, PlaybackEngineKind.avPlayer);
  });

  test('volume 0–300 % maps to 0–1 (boost stays at 1); the snapshot keeps the percent', () async {
    await setUpEngine();
    await engine.setVolume(40);
    await engine.setVolume(100);
    await engine.setVolume(250);
    expect(host.calls.where((c) => c.startsWith('volume:')), ['volume:0.4', 'volume:1.0', 'volume:1.0']);
    expect(engine.currentSnapshot.volume, 250);
  });

  test('a native state maps to a whole snapshot', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await engine.setSpeed(1.25);
    await host.push(
      positionMs: 61500,
      durationMs: 120000,
      bufferedMs: 90000,
      pipPossible: true,
      external: true,
      routeName: 'Living Room',
      tracks: [
        avTrack('0', 'video', selected: true),
        avTrack('0', 'audio', language: 'en'),
        avTrack('1', 'audio', selected: true, language: 'fr'),
        avTrack('0', 'subtitle', language: 'en'),
      ],
    );
    final s = snaps.last;
    expect(s.status, PlaybackStatus.playing);
    expect(s.position, const Duration(milliseconds: 61500));
    expect(s.duration, const Duration(minutes: 2));
    expect(s.cacheEnd, const Duration(milliseconds: 90000));
    expect(s.speed, 1.25);
    expect(s.engineKind, PlaybackEngineKind.avPlayer);
    expect(s.pipPossible, isTrue);
    expect(s.pipActive, isFalse);
    expect(s.airPlayActive, isTrue);
    expect(s.airPlayRouteName, 'Living Room');
    expect(s.tracks.audioTracks.map((t) => t.id), ['0', '1']);
    expect(s.tracks.selectedAudioTrackId, '1');
    expect(s.tracks.subtitleTracks.single.language, 'en');
    expect(s.tracks.selectedSubtitleTrackId, isNull);
    expect(s.tracks.videoTracks.single.width, 1920);
    expect(s.stats.resolution, '1920x1080');
  });

  test('status mapping', () {
    expect(mapAvStatus('ready', playIntent: true), PlaybackStatus.buffering);
    expect(mapAvStatus('ready', playIntent: false), PlaybackStatus.paused);
    expect(mapAvStatus('failed', playIntent: true), PlaybackStatus.error);
    expect(mapAvStatus('ended', playIntent: false), PlaybackStatus.ended);
    expect(mapAvStatus('idle', playIntent: false), PlaybackStatus.idle);
  });

  test('errors map to PlayerErrors, once per file', () async {
    await setUpEngine();
    await engine.open(MediaSource.network('https://x.example/a.m3u8'));
    await host.push(status: 'failed', errorCode: 'network', errorMessage: 'NSURLErrorDomain -1009');
    await host.push(status: 'failed', errorCode: 'network', errorMessage: 'NSURLErrorDomain -1009');
    expect(errors, hasLength(1));
    expect(errors.single, isA<NetworkUnreachable>());
    expect(snaps.last.status, PlaybackStatus.error);
    expect(mapAvError('unsupported', null), isA<UnsupportedFormat>());
    expect(mapAvError('decode', null), isA<UnsupportedFormat>());
    expect(mapAvError('other', 'x'), isA<GenericPlayerError>());
  });

  test('an encrypted disc is an error of its own, never handed off', () async {
    await setUpEngine(handOff: true);
    final fallbacks = <AvFallback>[];
    engine.fallbacks.listen(fallbacks.add);
    await engine.open(MediaSource.file('/m/Movie.iso'));
    await host.push(status: 'failed', errorCode: 'encrypted', errorMessage: 'encrypted disc', positionMs: 0, durationMs: 0);
    expect(fallbacks, isEmpty);
    expect(errors.single, isA<UnsupportedFormat>().having((e) => e.format, 'format', encryptedDiscFormat));
    expect(snaps.last.status, PlaybackStatus.error);
  });

  test('chapters reach the snapshot, each ending where the next starts', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/Movie/BDMV/index.bdmv'));
    await host.push(durationMs: 100000, chapters: [
      AvChapterMsg(startMs: 60000),
      AvChapterMsg(startMs: 0, title: 'Opening'),
    ]);
    final chapters = snaps.last.chapters;
    expect(chapters.map((c) => c.title), ['Opening', 'Chapter 2']);
    expect(chapters.map((c) => c.start), [Duration.zero, const Duration(minutes: 1)]);
    expect(chapters.map((c) => c.end), [const Duration(minutes: 1), const Duration(seconds: 100)]);
    await host.push(durationMs: 100000);
    expect(snaps.last.chapters, isEmpty);
  });

  test('handing off: unsupported while loading goes to fallbacks, not errors', () async {
    await setUpEngine(handOff: true);
    final fallbacks = <AvFallback>[];
    engine.fallbacks.listen(fallbacks.add);
    await engine.open(MediaSource.file('/m/a.mov'));
    await host.push(status: 'failed', errorCode: 'unsupported', positionMs: 0, durationMs: 0);
    await host.push(status: 'failed', errorCode: 'unsupported', positionMs: 0, durationMs: 0);
    expect(fallbacks.map((f) => f.code), ['unsupported']);
    expect(errors, isEmpty);
    expect(snaps.last.status, PlaybackStatus.loading);
  });

  test('a decode error after the file played is an ordinary error', () async {
    await setUpEngine(handOff: true);
    final fallbacks = <AvFallback>[];
    engine.fallbacks.listen(fallbacks.add);
    await engine.open(MediaSource.file('/m/a.mov'));
    await host.push(status: 'playing', positionMs: 1000);
    await host.push(status: 'failed', errorCode: 'decode', positionMs: 2000);
    expect(fallbacks, isEmpty);
    expect(errors.single, isA<UnsupportedFormat>());
  });

  test('A-B loop: past B seeks back to A exactly and counts the loop', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await host.push(positionMs: 5000);
    await engine.setAbLoop(const Duration(seconds: 2), const Duration(seconds: 8));
    expect(host.calls.where((c) => c.startsWith('seek:')), isEmpty);
    await host.push(positionMs: 8100);
    expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:2000:true']);
    expect(engine.currentSnapshot.abLoop!.count, 1);
    // States still past B before the seek lands don't seek again.
    await host.push(positionMs: 8300);
    expect(host.calls.where((c) => c.startsWith('seek:')), hasLength(1));
    await host.push(positionMs: 2000);
    await host.push(positionMs: 8000);
    expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:2000:true', 'seek:2000:true']);
  });

  test('A-B loop: a timer catches B between two state pushes', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await host.push(positionMs: 1000);
    await engine.setAbLoop(Duration.zero, const Duration(milliseconds: 7050));
    await host.push(positionMs: 7000);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:0:true']);
  });

  test('B set at the playhead starts the loop at once; clearing stops it', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await host.push(positionMs: 9000);
    await engine.setAbLoop(const Duration(seconds: 3), const Duration(seconds: 9));
    expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:3000:true']);
    await engine.setAbLoop(null, null);
    await host.push(positionMs: 9500);
    expect(host.calls.where((c) => c.startsWith('seek:')), hasLength(1));
    expect(engine.currentSnapshot.abLoop, isNull);
  });

  test('speed reaches a paused player at once (the native player keeps it for play)', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await engine.pause();
    await engine.setSpeed(2.0);
    expect(host.calls.where((c) => c.startsWith('rate:')), ['rate:2.0']);
    expect(engine.currentSnapshot.speed, 2.0);
    // Back to 1x while paused reaches it too, so play doesn't resume at the old rate.
    await engine.setSpeed(1.0);
    expect(host.calls.last, 'rate:1.0');
    await engine.play();
    expect(host.calls.last, 'play');
  });

  test('a seek while the file loads waits for it to be ready, then goes through', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await host.push(status: 'loading', positionMs: 0, durationMs: 0);
    await engine.seek(const Duration(seconds: 30), mode: SeekMode.exact);
    expect(host.calls.where((c) => c.startsWith('seek:')), isEmpty);
    expect(engine.pendingSeek, const Duration(seconds: 30));
    expect(engine.currentSnapshot.position, const Duration(seconds: 30));
    await host.push(status: 'ready', positionMs: 0);
    expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:30000:true']);
    expect(engine.pendingSeek, isNull);
    // Ready: seeks go straight through.
    await engine.seek(const Duration(seconds: 5));
    expect(host.calls.last, 'seek:5000:false');
  });

  test('a new file drops a pending seek', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await engine.seek(const Duration(seconds: 30));
    await engine.open(MediaSource.file('/m/b.mp4'));
    await host.push(status: 'ready', positionMs: 0);
    expect(host.calls.where((c) => c.startsWith('seek:')), isEmpty);
  });

  test('a rate the item caps is reported once as a rate fallback', () async {
    await setUpEngine(handOff: true);
    final fallbacks = <String>[];
    engine.fallbacks.listen((f) => fallbacks.add(f.code));
    await engine.open(MediaSource.file('/m/a.m4v'));
    await host.push(status: 'playing');
    await engine.setSpeed(3.0);
    await host.push(status: 'playing');
    expect(fallbacks, isEmpty);
    // The native player clamped it to 2x.
    await host.push(status: 'playing', rate: 2.0);
    await host.push(status: 'playing', rate: 2.0);
    expect(fallbacks, ['rate']);
  });

  test('no rate fallback while a setRate is still on its way', () async {
    await setUpEngine(handOff: true);
    final fallbacks = <String>[];
    engine.fallbacks.listen((f) => fallbacks.add(f.code));
    await engine.open(MediaSource.file('/m/a.mp4'));
    await host.push(status: 'playing');
    final gate = host.setRateGate = Completer<void>();
    final setting = engine.setSpeed(1.5);
    // A state from before the native player took the new rate.
    await host.push(status: 'playing', rate: 1.0);
    expect(fallbacks, isEmpty);
    gate.complete();
    await setting;
    await host.push(status: 'playing');
    expect(fallbacks, isEmpty);
  });

  test('libmpv-only features are silent no-ops; tracks, gravity and PiP reach the native side', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    final before = host.calls.length;
    await engine.setVideoAdjust(const VideoAdjust(brightness: 10));
    await engine.setAudioFilters(const AudioFilter(nightModeDrc: true));
    await engine.setAudioDelay(const Duration(milliseconds: 100));
    await engine.setSubtitleDelay(const Duration(milliseconds: 100));
    await engine.setDeinterlace(true);
    await engine.setHwdec(HwdecMode.no);
    await engine.addSubtitleFile('/m/a.srt');
    await engine.setSecondarySubtitleTrack('1');
    await engine.setProperty('x', 'y');
    await engine.command(['x']);
    expect(await engine.getProperty<String>('x'), isNull);
    expect(host.calls.length, before);

    await engine.setAudioTrack('1');
    await engine.setSubtitleTrack('no');
    await engine.setVideoTransform(const VideoTransform(aspectOverride: 'cover'));
    await engine.setVideoTransform(const VideoTransform(aspectOverride: 'cover', zoom: 2));
    await engine.startPictureInPicture();
    await engine.stopPictureInPicture();
    await engine.setAutoPictureInPicture(false);
    expect(host.calls.sublist(before), [
      'track:audio:1',
      'track:subtitle:null',
      'gravity:cover',
      'startPip',
      'stopPip',
      'autoPip:false',
    ]);
    expect(await engine.screenshot(), [1, 2, 3]);
  });

  test('frame step pauses first', () async {
    await setUpEngine();
    await engine.open(MediaSource.file('/m/a.mp4'));
    await engine.frameStep(-1);
    expect(host.calls.sublist(host.calls.length - 2), ['pause', 'step:-1']);
  });

  test('pause while open is in flight clears playIntent and pauses after open returns', () async {
    await setUpEngine();
    host.openGate = Completer<void>();
    final opening = engine.open(MediaSource.network('http://127.0.0.1:9999/merged/m1/show.dovomerge'));
    await pumpEvents();
    await engine.pause();
    expect(engine.playIntent, isFalse);

    host.openGate!.complete();
    await opening;

    expect(engine.playIntent, isFalse);
    expect(host.calls.last, 'pause');
  });

  test('dispose releases the native player and closes the streams', () async {
    await setUpEngine();
    final id = host.lastId!;
    var done = false;
    engine.snapshots.listen(null, onDone: () => done = true);
    await engine.dispose();
    expect(host.calls.last, 'dispose:$id');
    expect(done, isTrue);
    expect(engine.videoController, isNull);
  });
}
