import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';

import 'library_test_utils.dart';

/// Records the per-file calls the controller makes on top of the fake engine.
class _RecordingEngine extends FakePlaybackEngine {
  final calls = <String>[];
  final subtitleStyles = <SubtitleStyle>[];
  final audioFilters = <AudioFilter>[];
  final transforms = <VideoTransform>[];

  @override
  Future<void> setSubtitleStyle(SubtitleStyle style) {
    subtitleStyles.add(style);
    return super.setSubtitleStyle(style);
  }

  @override
  Future<void> setAudioFilters(AudioFilter filter) {
    audioFilters.add(filter);
    return super.setAudioFilters(filter);
  }

  @override
  Future<void> setVideoTransform(VideoTransform t) {
    transforms.add(t);
    return super.setVideoTransform(t);
  }

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) {
    calls.add('open ${source.uri}');
    return super.open(source, startAt: startAt);
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) {
    calls.add('subDelay ${delay.inMilliseconds}');
    return super.setSubtitleDelay(delay);
  }

  @override
  Future<void> setAudioDelay(Duration delay) {
    calls.add('audioDelay ${delay.inMilliseconds}');
    return super.setAudioDelay(delay);
  }

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) {
    calls.add('adjust ${adjust == VideoAdjust.normal ? 'normal' : 'custom'}');
    return super.setVideoAdjust(adjust);
  }

  @override
  Future<void> seek(Duration position, {SeekMode mode = SeekMode.keyframe}) {
    calls.add('seek ${position.inSeconds}');
    return super.seek(position, mode: mode);
  }
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

PlayerSnapshot _snapshot(PlaybackStatus status, Duration position) => PlayerSnapshot(
      status: status,
      position: position,
      duration: const Duration(minutes: 10),
    );

void main() {
  late LibraryTestEnv env;
  late _RecordingEngine engine;
  late ProviderContainer container;
  final a = localRef('/videos/a.mkv');
  final b = localRef('/videos/b.mkv');
  final c = localRef('/videos/c.mkv');

  setUp(() async {
    env = await LibraryTestEnv.create();
    engine = _RecordingEngine();
    await engine.initialize();
    container = ProviderContainer(overrides: mergeTestOverrides([
      ...env.overrides,
      playbackEngineProvider.overrideWithValue(engine),
    ]));
  });

  tearDown(() async {
    container.dispose();
    await engine.dispose();
    await env.dispose();
  });

  QueueController queue() => container.read(queueControllerProvider.notifier);
  PlayerController player() => container.read(playerControllerProvider.notifier);
  QueueState queueState() => container.read(queueControllerProvider);
  PlayerState playerState() => container.read(playerControllerProvider);

  Future<void> endPlayback() async {
    engine.emitMockSnapshot(_snapshot(PlaybackStatus.ended, const Duration(minutes: 10)));
    await _flush();
    await _flush();
  }

  group('QueueController', () {
    test('repeat one replays a single opened file at its end', () async {
      await queue().playFrom([a]);
      await _flush();
      queue().setRepeat(RepeatMode.one);
      engine.calls.clear();
      await endPlayback();
      expect(engine.calls, contains('seek 0'));
      expect(engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    test('repeat one replays the last item of a queue', () async {
      await queue().playFrom([a, b], startIndex: 1);
      await _flush();
      queue().setRepeat(RepeatMode.one);
      engine.calls.clear();
      await endPlayback();
      expect(engine.calls, ['seek 0']);
      expect(queueState().currentIndex, 1);
    });

    test('removing the playing item plays the one that took its place', () async {
      await queue().playFrom([a, b, c]);
      await _flush();
      engine.calls.clear();
      await queue().remove(0);
      expect(queueState().items, [b, c]);
      expect(queueState().currentIndex, 0);
      expect(playerState().currentMediaRef, b);
      expect(engine.calls.first, 'open ${b.pathOrUri}');

      await queue().remove(1);
      expect(queueState().currentIndex, 0);
      await queue().remove(0);
      await _flush();
      expect(queueState().currentIndex, -1);
      expect(engine.currentSnapshot.status, PlaybackStatus.idle);
    });

    test('items queued while shuffled survive turning shuffle off; removed ones stay gone', () async {
      await queue().playFrom([a, b]);
      queue().setShuffle(true);
      await queue().addToQueue([c]);
      final extra = localRef('/videos/d.mkv');
      await queue().playNext(extra);
      await queue().remove(queueState().items.indexOf(b));
      queue().setShuffle(false);
      expect(queueState().items, [a, extra, c]);
      expect(queueState().currentItem, a);
    });

    test('clear resets queue items and clears player state', () async {
      await queue().playFrom([a, b]);
      await _flush();
      expect(queueState().items.length, 2);
      expect(playerState().currentMediaRef, a);

      await queue().clear();
      await _flush();

      expect(queueState().items, isEmpty);
      expect(queueState().currentItem, isNull);
      expect(queueState().currentIndex, -1);
      expect(playerState().currentMediaRef, isNull);
      expect(playerState().status, PlaybackStatus.idle);
      expect(playerState().error, isNull);
    });
  });

  group('PlayerController', () {
    test("the next file's resume point is never written with the previous file's position", () async {
      await queue().playFrom([a, b]);
      await _flush();
      engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(minutes: 5)));
      await _flush();

      // A stale position from the first file is still queued when the second one opens.
      engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(minutes: 6)));
      final opening = queue().next();
      player().saveResumePoint();
      await opening;
      player().saveResumePoint();
      await _flush();
      player().saveResumePoint();

      expect(env.session.getResumePosition(a.id, Duration.zero), const Duration(minutes: 5));
      expect(env.session.getResumePosition(b.id, Duration.zero), isNull);
      expect(playerState().position, Duration.zero);
    });

    test("per-file delays and colour are applied for every file, so one file's values never leak", () async {
      await env.session.saveSubtitleDelay(a.id, const Duration(seconds: 2));
      await env.session.saveAudioDelay(a.id, const Duration(milliseconds: 300));
      await queue().playFrom([a, b]);
      await _flush();
      engine.calls.clear();
      await queue().next();
      expect(engine.calls, ['open ${b.pathOrUri}', 'subDelay 0', 'audioDelay 0', 'adjust normal']);
    });

    /// A new controller on the same saved settings, as after an app restart.
    Future<(_RecordingEngine, ProviderContainer)> restart() async {
      container.dispose(); // Writes the settings saves still waiting.
      await engine.dispose();
      final next = _RecordingEngine();
      await next.initialize();
      final restarted = ProviderContainer(overrides: mergeTestOverrides([
        ...env.overrides,
        playbackEngineProvider.overrideWithValue(next),
      ]));
      container = restarted;
      engine = next;
      restarted.read(playerControllerProvider.notifier);
      await _flush();
      return (next, restarted);
    }

    test('the subtitle style survives a restart and reaches the engine before any file opens', () async {
      const style = SubtitleStyle(fontSize: 72, fontColor: 0xFFFFFF00, backgroundColor: 0xA0000000, verticalPosition: 80);
      await player().setSubtitleStyle(style);
      final (next, _) = await restart();
      expect(next.subtitleStyles, hasLength(1));
      final restored = next.subtitleStyles.single;
      expect(restored.fontSize, 72);
      expect(restored.fontColor, 0xFFFFFF00);
      expect(restored.backgroundColor, 0xA0000000);
      expect(restored.verticalPosition, 80);
      expect(env.session.getSubtitleStyle().fontSize, 72);
    });

    test('the equalizer, its preset and the dynamics survive a restart', () async {
      final filter = const AudioFilter().applyPreset('Rock').copyWith(nightModeDrc: true);
      await player().setAudioFilters(filter);
      final (next, _) = await restart();
      final restored = next.audioFilters.single;
      expect(restored.equalizerBands.map((b) => b.gain), AudioFilter.presets['Rock']);
      expect(restored.nightModeDrc, isTrue);
      expect(restored.loudnessNormalization, isFalse);
    });

    test('default style and flat equalizer are not sent at start', () async {
      await player().setSubtitleStyle(SubtitleStyle.normal);
      await player().setAudioFilters(const AudioFilter());
      final (next, _) = await restart();
      expect(next.subtitleStyles, isEmpty);
      expect(next.audioFilters, isEmpty);
    });

    test('aspect ratio and zoom are kept per file and never leak to another one', () async {
      await player().openMedia(a);
      await player().setVideoTransform(const VideoTransform(aspectOverride: '4:3', zoom: 1.5));
      // Opening another file writes the pending save for the first one.
      await player().openMedia(b);
      expect(engine.transforms.last.aspectOverride, isNull);
      expect(engine.transforms.last.zoom, 1.0);

      final (next, restarted) = await restart();
      await restarted.read(playerControllerProvider.notifier).openMedia(a);
      expect(next.transforms.last.aspectOverride, '4:3');
      expect(next.transforms.last.zoom, 1.5);
      await restarted.read(playerControllerProvider.notifier).openMedia(b);
      expect(next.transforms.last.aspectOverride, isNull);
      expect(next.transforms.last.zoom, 1.0);
    });

    test('going back to Auto and 100 % forgets the file\'s transform', () async {
      await player().openMedia(a);
      await player().setVideoTransform(const VideoTransform(aspectOverride: '16:9'));
      await player().setVideoTransform(VideoTransform.normal);
      final (next, restarted) = await restart();
      expect(env.prefs.getKeys().where((k) => k.startsWith('dovo_video_transform_')), isEmpty);
      await restarted.read(playerControllerProvider.notifier).openMedia(a);
      expect(next.transforms.last.isNormal, isTrue);
    });

    test('a slider drag writes once, after it settles', () async {
      await player().openMedia(a);
      for (final zoom in [1.1, 1.2, 1.3]) {
        await player().setVideoTransform(VideoTransform(zoom: zoom));
      }
      expect(env.session.getVideoTransform(a.id).isNormal, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(env.session.getVideoTransform(a.id).zoom, 1.3);
    });

    test('a superseded open does not apply its settings or record history', () async {
      await env.session.saveSubtitleDelay(a.id, const Duration(seconds: 2));
      final first = player().openMedia(a);
      final second = player().openMedia(b);
      await Future.wait([first, second]);
      expect(engine.calls.where((call) => call.startsWith('subDelay')), ['subDelay 0']);
      expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), [b.pathOrUri]);
      expect(playerState().currentMediaRef, b);
    });

    test('fatal error transitions status to error and does not revert on snapshot', () async {
      await player().openMedia(a);
      await _flush();

      engine.emitMockError(const UnsupportedFormat('test.xyz', details: 'Failed to recognize format'));
      await _flush();

      expect(playerState().status, PlaybackStatus.error);
      expect(playerState().error, isA<UnsupportedFormat>());

      // Subsequent engine snapshot reporting playing status should NOT overwrite error status
      engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(seconds: 1)));
      await _flush();

      expect(playerState().status, PlaybackStatus.error);
      expect(playerState().error, isA<UnsupportedFormat>());
    });

    test('togglePlay when in error state retries openMedia', () async {
      await player().openMedia(a);
      await _flush();
      engine.calls.clear();

      engine.emitMockError(const UnsupportedFormat('test.xyz'));
      await _flush();
      expect(playerState().status, PlaybackStatus.error);

      await player().togglePlay();
      await _flush();
      expect(engine.calls, contains('open ${a.pathOrUri}'));
    });
  });

  group('Sidecar subtitles', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('dovo_subs'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('only match the video name, in its folder and Subs folders, without duplicates', () async {
      File(joinPath([dir.path, 'Show S01E01.mkv'])).writeAsStringSync('');
      for (final name in ['Show S01E01.srt', 'Show S01E01.en.ass', 'Show S01E02.srt', 'notes.txt']) {
        File(joinPath([dir.path, name])).writeAsStringSync('');
      }
      Directory(joinPath([dir.path, 'Subs'])).createSync();
      for (final name in ['Show S01E01.es.srt', 'Show S01E02.es.srt']) {
        File(joinPath([dir.path, 'Subs', name])).writeAsStringSync('');
      }

      final found = await LibraryRepository.discoverSidecarSubtitles(joinPath([dir.path, 'Show S01E01.mkv']));
      final names = found.map((path) => path.substring(dir.path.length + 1)).toList()..sort();
      expect(names, ['Show S01E01.en.ass', 'Show S01E01.srt', joinPath(['Subs', 'Show S01E01.es.srt'])]);
    });
  });

  test('SessionRepository moves per-file values to rebased ids', () async {
    const oldPath = '/var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Documents/a.mkv';
    const newPath = '/var/mobile/Containers/Data/Application/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Documents/a.mkv';
    await env.session.saveResumePosition(oldPath, const Duration(minutes: 3), const Duration(minutes: 40));
    await env.session.saveSubtitleDelay(oldPath, const Duration(seconds: 1));
    await env.session.saveVideoTransform(oldPath, const VideoTransform(aspectOverride: '4:3'));
    await env.session.saveResumePosition('/Volumes/x.mkv', const Duration(minutes: 2), const Duration(minutes: 40));

    final moved = await env.session.migrateMediaIds((id) => id == oldPath ? newPath : id);
    expect(moved, 4);
    expect(env.session.getResumePosition(newPath, Duration.zero), const Duration(minutes: 3));
    expect(env.session.getResumeInfo(newPath)?.duration, const Duration(minutes: 40));
    expect(env.session.getSubtitleDelay(newPath), const Duration(seconds: 1));
    expect(env.session.getResumePosition(oldPath, Duration.zero), isNull);
    expect(env.session.getVideoTransform(newPath).aspectOverride, '4:3');
    expect(env.session.getResumePosition('/Volumes/x.mkv', Duration.zero), const Duration(minutes: 2));
  });

  test('SessionRepository moves every per-file value of a saved link to its copy, aspect and zoom included',
      () async {
    const link = 'https://example.com/v.mp4';
    const copy = '/var/mobile/Documents/v.mp4';
    await env.session.saveResumePosition(link, const Duration(minutes: 3), const Duration(minutes: 40));
    await env.session.saveSubtitleDelay(link, const Duration(seconds: 1));
    await env.session.saveAudioDelay(link, const Duration(milliseconds: -200));
    await env.session.saveVideoAdjust(link, const VideoAdjust(brightness: 20));
    await env.session.saveVideoTransform(link, const VideoTransform(aspectOverride: '4:3', zoom: 1.5));

    final moved = await env.session.moveMediaValues(link, copy);
    expect(moved, 6);
    expect(env.session.getResumePosition(copy, Duration.zero), const Duration(minutes: 3));
    expect(env.session.getSubtitleDelay(copy), const Duration(seconds: 1));
    expect(env.session.getAudioDelay(copy), const Duration(milliseconds: -200));
    expect(env.session.getVideoAdjust(copy).brightness, 20);
    expect(env.session.getVideoTransform(copy).aspectOverride, '4:3');
    expect(env.session.getVideoTransform(copy).zoom, 1.5);
    expect(env.session.getVideoTransform(link).isNormal, isTrue, reason: 'nothing stays keyed to the link');
    expect(env.session.getResumePosition(link, Duration.zero), isNull);
  });

  test('PlayerController and LibraryController share resume progress between Videos paths and entry-id playlist refs',
      () async {
    const path = '/videos/shared.mp4';
    const fileRef = MediaRef(id: path, title: 'shared.mp4', pathOrUri: path);
    const playlistEntryRef = MediaRef(id: 'fe_shared1', title: 'shared.mp4', pathOrUri: path);

    await player().openMedia(fileRef);
    await _flush();
    engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(minutes: 4)));
    await _flush();
    player().saveResumePoint();

    // Playing via path updates the canonical resume key so a playlist item referencing the same
    // file reads the exact same progress even if it carried an entry id.
    final lib = container.read(libraryControllerProvider.notifier);
    expect(lib.resumeInfoFor(fileRef)?.position, const Duration(minutes: 4));
    expect(lib.resumeInfoFor(playlistEntryRef)?.position, const Duration(minutes: 4));

    // Legacy progress stored under the entry id is migrated seamlessly when opened from a playlist.
    await player().stop();
    await _flush();
    await env.session.clearResumePosition(path);
    await env.session.saveResumePosition('fe_shared1', const Duration(minutes: 6), const Duration(minutes: 10));
    expect(lib.resumeInfoFor(playlistEntryRef)?.position, const Duration(minutes: 6));

    engine.calls.clear();
    await player().openMedia(playlistEntryRef);
    await _flush();
    expect(env.session.getResumePosition(path, Duration.zero), const Duration(minutes: 6));
    expect(env.session.getResumeInfo('fe_shared1'), isNull);
  });

  test('PlayerController saves on pause/seek immediately, preserves near-end, and removes completed from Continue watching while keeping 100% for playlists',
      () async {
    const path = '/videos/series_ep1.mp4';
    const media = MediaRef(id: path, title: 'series_ep1.mp4', pathOrUri: path, duration: Duration(minutes: 10));
    await env.library.createVideoPlaylist('Series');
    await env.library.addToVideoPlaylist('Series', [media]);
    final lib = container.read(libraryControllerProvider.notifier);
    await lib.refresh();

    await player().openMedia(media);
    await _flush();
    engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(seconds: 2)));
    await _flush();
    await player().pause();
    await _flush();

    expect(env.session.getResumeInfo(path)?.position, const Duration(seconds: 2));

    // A few seconds before the end must still keep the resume point & progress ring.
    engine.emitMockSnapshot(_snapshot(PlaybackStatus.playing, const Duration(minutes: 9, seconds: 55)));
    await _flush();
    await player().pause();
    await _flush();
    expect(env.session.getResumeInfo(path)?.position, const Duration(minutes: 9, seconds: 55));
    expect(env.session.getResumeInfo(path)?.isCompleted, isFalse);

    // Reaching real EOF removes the item from Continue watching while keeping 1.0 watched state in playlists.
    await endPlayback();
    await _flush();
    expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), isNot(contains(path)));
    expect(container.read(libraryControllerProvider).recent.map((r) => r.media.pathOrUri), isNot(contains(path)));
    final stored = lib.resumeInfoFor(media)!;
    expect(stored.isCompleted, isTrue);
    expect(stored.progress, 1.0);
    expect(env.session.getResumePosition(path, media.duration), isNull);
  });
}
