// HybridPlaybackEngine: routing, delegation, the handoff to libmpv (triggers and carry-over),
// Picture in Picture and dispose, over a fake AVPlayer host and a recording libmpv stand-in.
import 'dart:async';
import 'dart:io';

import 'package:dovo_avplayer/dovo_avplayer.dart' show AvTrackMsg;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_engine/dovo_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_av_player_host.dart';

/// libmpv's stand-in: the fake engine, recording calls.
class _RecordingMpv extends FakePlaybackEngine {
  final List<String> calls = [];
  final Object controller = Object();
  bool disposed = false;

  @override
  dynamic get videoController => controller;

  @override
  Future<void> initialize({EngineConfig config = EngineConfig.defaultDesktop}) async {
    calls.add('initialize');
    await super.initialize(config: config);
  }

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) async {
    calls.add('open:${startAt?.inMilliseconds}');
    await super.open(source, startAt: startAt);
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    await super.stop();
  }

  @override
  Future<void> play() async {
    calls.add('play');
    await super.play();
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    await super.pause();
  }

  @override
  Future<void> setVolume(double percent) async {
    calls.add('volume:$percent');
    await super.setVolume(percent);
  }

  @override
  Future<void> setSpeed(double speed) async {
    calls.add('speed:$speed');
    await super.setSpeed(speed);
  }

  @override
  Future<void> setAudioTrack(String? id) async {
    calls.add('audio:$id');
    await super.setAudioTrack(id);
  }

  @override
  Future<void> setSubtitleTrack(String? id) async {
    calls.add('subtitle:$id');
    await super.setSubtitleTrack(id);
  }

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) async {
    calls.add('adjust:${adjust.brightness}');
    await super.setVideoAdjust(adjust);
  }

  @override
  Future<void> setAudioFilters(AudioFilter filter) async {
    calls.add('filters');
    await super.setAudioFilters(filter);
  }

  @override
  Future<void> setAudioDelay(Duration delay) async {
    calls.add('audioDelay:${delay.inMilliseconds}');
    await super.setAudioDelay(delay);
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    calls.add('subDelay:${delay.inMilliseconds}');
    await super.setSubtitleDelay(delay);
  }

  @override
  Future<void> setDeinterlace(bool on) async => calls.add('deinterlace:$on');

  @override
  Future<void> setHwdec(HwdecMode mode) async => calls.add('hwdec:${mode.mpvValue}');

  @override
  Future<void> addSubtitleFile(String path, {bool select = true}) async => calls.add('addSub');

  @override
  Future<void> setSecondarySubtitleTrack(String? id) async {
    calls.add('secondary:$id');
    await super.setSecondarySubtitleTrack(id);
  }

  @override
  Future<void> setProperty(String name, Object? value) async => calls.add('prop:$name');

  @override
  Future<void> command(List<String> args) async => calls.add('cmd:${args.join(' ')}');

  @override
  Future<void> setAbLoop(Duration? a, Duration? b) async {
    calls.add('ab:${a?.inMilliseconds}-${b?.inMilliseconds}');
    await super.setAbLoop(a, b);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

void main() {
  late FakeAvPlayerHost host;
  late _RecordingMpv mpv;
  late int mpvCreated;
  late HybridPlaybackEngine engine;
  late List<PlayerSnapshot> snaps;
  late List<PlayerError> errors;
  late Set<String> sidecars;

  setUp(() async {
    host = FakeAvPlayerHost();
    sidecars = {};
    mpv = _RecordingMpv();
    mpvCreated = 0;
    engine = HybridPlaybackEngine(
      createMpv: () {
        mpvCreated++;
        return mpv;
      },
      avHost: host,
      sidecarLookup: (path, _) async => sidecars.contains(path),
    );
    snaps = [];
    errors = [];
    engine.snapshots.listen(snaps.add);
    engine.errors.listen(errors.add);
    await engine.initialize();
  });

  tearDown(() => engine.dispose());

  /// Opens [path] on AVPlayer and reports it playing at [positionMs] of a 10 min file.
  Future<void> openOnAv({String path = '/m/a.mp4', int positionMs = 42000, String status = 'playing', List<AvTrackMsg> tracks = const []}) async {
    await engine.open(MediaSource.file(path));
    expect(engine.activeKind, PlaybackEngineKind.avPlayer);
    await host.push(status: status, positionMs: positionMs, tracks: tracks);
  }

  group('routing', () {
    test('a playable MP4 plays on AVPlayer; libmpv is never created', () async {
      await engine.open(MediaSource.file('/m/a.mp4'));
      expect(host.canPlayUrls, ['file:///m/a.mp4']);
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(engine.videoController, AvVideoHandle(host.lastId!));
      expect(host.opened.single.url, 'file:///m/a.mp4');
      expect(mpvCreated, 0);
      expect(snaps.last.engineKind, PlaybackEngineKind.avPlayer);
    });

    test('an MKV goes straight to libmpv without asking AVFoundation', () async {
      await engine.open(MediaSource.file('/m/a.mkv'), startAt: const Duration(seconds: 3));
      expect(host.canPlayUrls, isEmpty);
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(engine.videoController, same(mpv.controller));
      expect(mpv.calls, contains('open:3000'));
      expect(host.calls, isNot(contains('create')));
    });

    test('an MP4 AVFoundation refuses plays on libmpv', () async {
      host.playable = false;
      await engine.open(MediaSource.file('/m/a.mp4'));
      expect(host.canPlayUrls, hasLength(1));
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(host.opened, isEmpty);
    });

    test('an MP4 with a sidecar subtitle plays on libmpv, which loads it', () async {
      sidecars.add('/m/movie.mp4');
      await engine.open(MediaSource.file('/m/movie.mp4'));
      expect(host.canPlayUrls, isEmpty);
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(host.opened, isEmpty);
      // A file:// URL is looked up by its path.
      sidecars.add('/m/b c.mp4');
      await engine.open(const MediaSource(uri: 'file:///m/b%20c.mp4'));
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(host.canPlayUrls, isEmpty);
    });

    test('RTSP goes to libmpv, HLS to AVPlayer', () async {
      await engine.open(MediaSource.network('rtsp://cam.local/live'));
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      await engine.open(MediaSource.network('https://cdn.example/live/index.m3u8'));
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(mpv.calls, contains('stop'));
    });

    test('open shows loading at once, before routing answers', () async {
      final first = engine.snapshots.first;
      final opening = engine.open(MediaSource.file('/m/a.mp4'));
      expect((await first).status, PlaybackStatus.loading);
      await opening;
    });

    test('settings asked for before the first file reach the engine that plays it', () async {
      await engine.setVolume(150);
      await engine.setSpeed(1.5);
      expect(snaps.last.volume, 150);
      expect(snaps.last.speed, 1.5);
      await engine.open(MediaSource.file('/m/a.mp4'));
      expect(host.opened.single.volume, 1.0);
      expect(host.opened.single.rate, 1.5);
    });
  });

  group('handoff to libmpv', () {
    test('a libmpv-only call while a new file routes moves nothing', () async {
      await openOnAv(path: '/m/a.mp4', positionMs: 42000);
      final gate = host.canPlayGate = Completer<void>();
      final opening = engine.open(MediaSource.file('/m/b.mp4'));
      await pumpEvents();
      // Settings panel, or the previous file's per-file values, while AVFoundation answers.
      await engine.setAudioDelay(const Duration(milliseconds: 200));
      await engine.setVideoAdjust(const VideoAdjust(brightness: 10));
      expect(mpvCreated, 0);
      gate.complete();
      await opening;
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(mpv.calls.where((c) => c.startsWith('open:')), isEmpty);
      expect(host.opened.map((r) => r.url), ['file:///m/a.mp4', 'file:///m/b.mp4']);
      // Once B is AVPlayer's, a libmpv-only call hands B over as usual.
      await host.push(positionMs: 5000);
      await engine.setAudioDelay(const Duration(milliseconds: 300));
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(mpv.calls, contains('open:5000'));
    });

    test('a libmpv-only feature moves the file at the same position, playing, with speed and volume', () async {
      await engine.setVolume(150);
      await engine.setSpeed(1.25);
      await openOnAv(positionMs: 42000);
      await engine.setVideoAdjust(const VideoAdjust(brightness: 20));
      await pumpEvents();

      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(engine.videoController, same(mpv.controller));
      expect(host.calls, contains('stop'));
      expect(mpv.calls, containsAllInOrder(['volume:150.0', 'speed:1.25', 'adjust:20.0', 'open:42000']));
      expect(mpv.calls, isNot(contains('pause')));
      expect(mpv.calls.where((c) => c.startsWith('adjust:')), hasLength(1));
      expect(snaps.last.engineKind, PlaybackEngineKind.mpv);
      expect(snaps.last.position, const Duration(seconds: 42));
    });

    test('a paused file stays paused in libmpv', () async {
      await openOnAv(positionMs: 5000, status: 'playing');
      await engine.pause();
      await host.push(status: 'paused', positionMs: 5000);
      await engine.setAudioDelay(const Duration(milliseconds: 200));
      await pumpEvents();
      expect(mpv.calls, containsAllInOrder(['audioDelay:200', 'open:5000', 'pause']));
    });

    test('neutral values stay on AVPlayer', () async {
      await openOnAv();
      await engine.setVideoAdjust(VideoAdjust.normal);
      await engine.setAudioDelay(Duration.zero);
      await engine.setSubtitleDelay(Duration.zero);
      await engine.setAudioFilters(const AudioFilter());
      await engine.setDeinterlace(false);
      await engine.setSecondarySubtitleTrack(null);
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(mpvCreated, 0);
    });

    final triggers = <String, Future<void> Function(HybridPlaybackEngine e)>{
      'video adjust': (e) => e.setVideoAdjust(const VideoAdjust(contrast: 5)),
      'deinterlace': (e) => e.setDeinterlace(true),
      'audio filter': (e) => e.setAudioFilters(const AudioFilter(loudnessNormalization: true)),
      'audio delay': (e) => e.setAudioDelay(const Duration(milliseconds: -100)),
      'subtitle delay': (e) => e.setSubtitleDelay(const Duration(milliseconds: 300)),
      'subtitle file': (e) => e.addSubtitleFile('/m/a.srt'),
      'secondary subtitle': (e) => e.setSecondarySubtitleTrack('2'),
      'decoder mode': (e) => e.setHwdec(HwdecMode.no),
      'raw property': (e) => e.setProperty('sub-ass', 'yes'),
      'raw command': (e) => e.command(['cycle', 'sub']),
    };
    triggers.forEach((name, trigger) {
      test('$name hands the file over', () async {
        await openOnAv(positionMs: 30000);
        await trigger(engine);
        await pumpEvents();
        expect(engine.activeKind, PlaybackEngineKind.mpv, reason: name);
        expect(mpv.calls, contains('open:30000'), reason: name);
      });
    });

    test('per-file commands reach libmpv once it has loaded the file', () async {
      await openOnAv();
      await engine.addSubtitleFile('/m/a.srt');
      await engine.command(['cycle', 'sub']);
      expect(mpv.calls.indexOf('addSub'), greaterThan(mpv.calls.indexOf('open:42000')));
      expect(mpv.calls.last, 'cmd:cycle sub');
    });

    test('AVPlayer refusing the file while loading hands over at the start, with no error', () async {
      await engine.open(MediaSource.file('/m/a.mov'), startAt: const Duration(seconds: 9));
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      await host.push(status: 'failed', errorCode: 'unsupported', positionMs: 0, durationMs: 0);
      await pumpEvents();
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(mpv.calls, contains('open:9000'));
      expect(errors, isEmpty);
      expect(snaps.where((s) => s.status == PlaybackStatus.error), isEmpty);
    });

    test('a decode failure while loading also hands over', () async {
      await engine.open(MediaSource.file('/m/a.mp4'));
      await host.push(status: 'loading', errorCode: 'decode', positionMs: 0, durationMs: 0);
      await pumpEvents();
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(mpv.calls, contains('open:null'));
    });

    test('a network error is reported, not handed over', () async {
      await engine.open(MediaSource.network('https://cdn.example/a.m3u8'));
      await host.push(status: 'failed', errorCode: 'network', positionMs: 0, durationMs: 0);
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(errors.single, isA<NetworkUnreachable>());
    });

    test('audio and subtitle choices carry over where the ids map', () async {
      await openOnAv(tracks: [
        avTrack('0', 'audio', selected: true),
        avTrack('0', 'subtitle'),
      ]);
      await engine.setDeinterlace(true);
      await pumpEvents();
      // AVPlayer option 0 is libmpv track 1 (already selected by the fake), subtitles were off.
      expect(mpv.calls, isNot(contains('audio:1')));
      expect(mpv.calls, contains('subtitle:no'));
    });

    test('the A-B loop carries over', () async {
      await openOnAv(positionMs: 4000);
      await engine.setAbLoop(const Duration(seconds: 2), const Duration(seconds: 6));
      await host.push(positionMs: 4500);
      await engine.setHwdec(HwdecMode.auto);
      await pumpEvents();
      expect(mpv.calls, contains('ab:2000-6000'));
    });

    test('several triggers at once hand over once', () async {
      await openOnAv();
      await Future.wait([
        engine.setVideoAdjust(const VideoAdjust(hue: 3)),
        engine.setDeinterlace(true),
        engine.setAudioDelay(const Duration(milliseconds: 50)),
      ]);
      await pumpEvents();
      expect(mpv.calls.where((c) => c.startsWith('open:')), hasLength(1));
      expect(host.calls.where((c) => c == 'stop'), hasLength(1));
    });

    test('back to AVPlayer only on the next open', () async {
      await openOnAv();
      await engine.setVideoAdjust(const VideoAdjust(brightness: 1));
      await pumpEvents();
      await engine.play();
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(host.calls.where((c) => c == 'play'), isEmpty);

      await engine.open(MediaSource.file('/m/b.mp4'));
      expect(engine.activeKind, PlaybackEngineKind.avPlayer);
      expect(mpv.calls.last, 'stop');
      expect(host.opened, hasLength(2));
    });

    test('a lasting audio filter keeps the next MP4 on libmpv', () async {
      await engine.setAudioFilters(const AudioFilter().applyPreset('Rock'));
      await engine.open(MediaSource.file('/m/a.mp4'));
      expect(engine.activeKind, PlaybackEngineKind.mpv);
      expect(host.canPlayUrls, isEmpty);
      expect(mpv.calls, contains('filters'));
    });
  });

  group('delegation', () {
    test('snapshots and errors come only from the active engine', () async {
      await openOnAv();
      expect(snaps.last.engineKind, PlaybackEngineKind.avPlayer);
      expect(snaps.last.position, const Duration(seconds: 42));
      await engine.setDeinterlace(true);
      await pumpEvents();
      final count = snaps.length;
      // AVPlayer is stopped now; a late push of its old state is ignored.
      await host.push(positionMs: 99000);
      expect(snaps.length, count);
      mpv.emitMockError(const GenericPlayerError('x'));
      await pumpEvents();
      expect(errors.single, isA<GenericPlayerError>());
    });

    test('transport goes to the active engine', () async {
      await openOnAv();
      await engine.pause();
      await engine.seek(const Duration(seconds: 3), mode: SeekMode.exact);
      await engine.setAudioTrack('1');
      await engine.setSubtitleTrack('0');
      expect(host.calls.sublist(host.calls.indexOf('pause')),
          ['pause', 'seek:3000:true', 'track:audio:1', 'track:subtitle:0']);
      expect(mpvCreated, 0);
    });

    test('seekBy is relative to the shown position', () async {
      await openOnAv(positionMs: 10000);
      await engine.seekBy(const Duration(seconds: -15));
      await engine.seekBy(const Duration(seconds: 5));
      expect(host.calls.where((c) => c.startsWith('seek:')), ['seek:0:false', 'seek:15000:false']);
    });
  });

  group('Picture in Picture', () {
    test('goes to AVPlayer', () async {
      await openOnAv();
      await engine.startPictureInPicture();
      await engine.stopPictureInPicture();
      await engine.setAutoPictureInPicture(false);
      expect(host.calls, containsAllInOrder(['startPip', 'stopPip', 'autoPip:false']));
    });

    test('is a no-op on libmpv', () async {
      await engine.open(MediaSource.file('/m/a.mkv'));
      await engine.startPictureInPicture();
      await engine.stopPictureInPicture();
      expect(host.calls, isNot(contains('startPip')));
      expect(mpv.pictureInPictureCalls, isEmpty);
    });

    test('the auto setting chosen before AVPlayer exists reaches it', () async {
      await engine.setAutoPictureInPicture(false);
      await engine.open(MediaSource.file('/m/a.mp4'));
      expect(host.calls.where((c) => c.startsWith('autoPip:')).last, 'autoPip:false');
    });
  });

  test('dispose disposes both engines and closes the streams', () async {
    await openOnAv();
    await engine.setDeinterlace(true);
    await pumpEvents();
    final avId = host.lastId!;
    var done = false;
    engine.snapshots.listen(null, onDone: () => done = true);
    await engine.dispose();
    expect(mpv.disposed, isTrue);
    expect(host.calls.last, 'dispose:$avId');
    expect(done, isTrue);
  });

  test('neutral checks', () {
    expect(isNeutralVideoAdjust(VideoAdjust.normal), isTrue);
    expect(isNeutralVideoAdjust(const VideoAdjust(gamma: 1)), isFalse);
    expect(isNeutralAudioFilter(const AudioFilter()), isTrue);
    expect(isNeutralAudioFilter(const AudioFilter().applyPreset('Flat')), isTrue);
    expect(isNeutralAudioFilter(const AudioFilter(channelDownmix: 'stereo')), isFalse);
  });

  test('findSidecarSubtitles looks next to the file and in sub-file-paths folders', () async {
    final dir = await Directory.systemTemp.createTemp('dovo_sidecar_');
    addTearDown(() => dir.delete(recursive: true));
    final movie = File('${dir.path}/movie.mp4')..writeAsStringSync('');
    File('${dir.path}/other.srt').writeAsStringSync('');
    expect(await findSidecarSubtitles(movie.path, EngineConfig.defaultDesktop), isFalse);
    Directory('${dir.path}/Subs').createSync();
    File('${dir.path}/Subs/movie.en.srt').writeAsStringSync('');
    expect(await findSidecarSubtitles(movie.path, EngineConfig.defaultDesktop), isTrue);
    expect(await findSidecarSubtitles(movie.path, const EngineConfig(subAuto: 'no')), isFalse);
    expect(await findSidecarSubtitles('${dir.path}/missing/a.mp4', EngineConfig.defaultDesktop), isFalse);
  });
}
