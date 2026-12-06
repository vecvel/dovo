// The subtitle a video opens with: the choice saved for it, else the file's flags and the device's
// language.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:dovo_data/domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/player/subtitle_default.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../packages/dovo_playback/test/support/fake_av_player_host.dart';
import 'library_test_utils.dart';

MediaTrack _sub(String id, String? language, {bool isDefault = false, bool isForced = false}) =>
    MediaTrack(id: id, type: TrackType.subtitle, language: language, isDefault: isDefault, isForced: isForced);

TrackSelection _tracks(List<MediaTrack> subtitles, {String audio = 'eng', String? selected = 'no'}) => TrackSelection(
      videoTracks: const [MediaTrack(id: '1', type: TrackType.video)],
      audioTracks: [MediaTrack(id: '1', type: TrackType.audio, language: audio)],
      subtitleTracks: subtitles,
      selectedVideoTrackId: '1',
      selectedAudioTrackId: '1',
      selectedSubtitleTrackId: selected,
    );

/// Sintel.mkv as shipped: English audio, ten subtitle tracks, no default or forced flag on any.
final _sintel = _tracks([
  for (final (i, lang) in ['ger', 'eng', 'spa', 'fre', 'ita', 'dut', 'pol', 'por', 'rus', 'vie'].indexed) _sub('${i + 1}', lang),
]);

/// Opens every file with [_sintel]'s tracks, subtitles Off, and records the subtitle requests.
class _SintelEngine extends FakePlaybackEngine {
  final subtitleCalls = <String?>[];

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) async {
    emitMockSnapshot(const PlayerSnapshot(status: PlaybackStatus.loading));
    emitMockSnapshot(PlayerSnapshot(status: PlaybackStatus.playing, duration: const Duration(minutes: 15), tracks: _sintel));
  }

  @override
  Future<void> setSubtitleTrack(String? id) {
    subtitleCalls.add(id);
    return super.setSubtitleTrack(id);
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('initialSubtitleTrack', () {
    test('a file without flags whose audio is in the device language opens with subtitles off', () {
      expect(initialSubtitleTrack(_sintel, deviceLanguage: 'en'), isNull);
    });

    test('the file\'s default flag picks the track when the engine did not', () {
      final tracks = _tracks([_sub('1', 'ger'), _sub('2', 'eng', isDefault: true)]);
      expect(initialSubtitleTrack(tracks, deviceLanguage: 'en'), '2');
      expect(initialSubtitleTrack(_tracks([_sub('1', 'eng', isDefault: true)], selected: '1'), deviceLanguage: 'en'), isNull,
          reason: 'the engine already shows it');
    });

    test('a forced track wins over a default one', () {
      final tracks = _tracks([_sub('1', 'eng', isDefault: true), _sub('2', 'eng', isForced: true)]);
      expect(initialSubtitleTrack(tracks, deviceLanguage: 'en'), '2');
    });

    test('audio in another language shows the subtitle in the device language', () {
      final french = _tracks([_sub('1', 'ger'), _sub('2', 'eng')], audio: 'fre');
      expect(initialSubtitleTrack(french, deviceLanguage: 'de'), '1', reason: 'ger and de are one language');
      expect(initialSubtitleTrack(french, deviceLanguage: 'en-GB'), '2');
      expect(initialSubtitleTrack(french, deviceLanguage: 'fr'), isNull, reason: 'the audio is understood');
      expect(initialSubtitleTrack(french, deviceLanguage: 'ja'), isNull, reason: 'none in the device language');
    });

    test('the choice saved for the video wins, by id or else by language', () {
      expect(initialSubtitleTrack(_sintel, saved: const SubtitleChoice.track('2', language: 'eng')), '2');
      expect(initialSubtitleTrack(_sintel, saved: const SubtitleChoice.track('9', language: 'en')), '2',
          reason: 'another engine numbers the tracks differently');
      final flagged = _tracks([_sub('1', 'eng', isDefault: true)], selected: '1');
      expect(initialSubtitleTrack(flagged, saved: const SubtitleChoice.off()), 'no');
      expect(initialSubtitleTrack(_sintel, saved: const SubtitleChoice.off()), isNull, reason: 'already off');
      expect(initialSubtitleTrack(_sintel, saved: const SubtitleChoice.track('3', language: 'jpn'), deviceLanguage: 'en'), isNull,
          reason: 'a track no longer there falls back to the defaults');
    });
  });

  group('PlayerController', () {
    late LibraryTestEnv env;
    late _SintelEngine engine;
    late ProviderContainer container;
    final sintel = localRef('/videos/Sintel.mkv');
    final other = localRef('/videos/other.mkv');

    setUp(() async {
      env = await LibraryTestEnv.create();
      engine = _SintelEngine();
      await engine.initialize();
      container = ProviderContainer(overrides: mergeTestOverrides([
        ...env.overrides,
        playbackEngineProvider.overrideWithValue(engine),
        deviceLanguageProvider.overrideWithValue('en'),
      ]));
    });

    tearDown(() async {
      container.dispose();
      await engine.dispose();
      await env.dispose();
    });

    Future<void> play(MediaRef ref) async {
      await container.read(queueControllerProvider.notifier).playFrom([ref]);
      await _flush();
    }

    String? shown() => container.read(playerControllerProvider).tracks.selectedSubtitleTrackId;

    test('English picked for Sintel comes back when it opens again; Off stays off', () async {
      await play(sintel);
      expect(shown(), 'no', reason: 'no flags and English audio: off');
      await container.read(playerControllerProvider.notifier).setSubtitleTrack('2');
      await _flush();

      await play(other);
      expect(shown(), 'no', reason: 'the choice belongs to Sintel only');
      await play(sintel);
      expect(shown(), '2');
      expect(engine.subtitleCalls.last, '2');

      await container.read(playerControllerProvider.notifier).setSubtitleTrack('no');
      await _flush();
      await play(other);
      engine.subtitleCalls.clear();
      await play(sintel);
      expect(shown(), 'no');
      expect(engine.subtitleCalls, isEmpty);
    });
  });

  group('on the phone engine (the hybrid over the native player)', () {
    late LibraryTestEnv env;
    late FakeAvPlayerHost host;
    late HybridPlaybackEngine engine;
    late ProviderContainer container;
    final sintel = localRef('/videos/Sintel.mkv');

    Future<void> boot({required String language}) async {
      host = FakeAvPlayerHost();
      engine = HybridPlaybackEngine(
        createMpv: () => fail('Sintel plays on the native player'),
        avHost: host,
        sidecarLookup: (_, __) async => false,
        nativeEngine: true,
      );
      await engine.initialize();
      container = ProviderContainer(overrides: mergeTestOverrides([
        ...env.overrides,
        playbackEngineProvider.overrideWithValue(engine),
        deviceLanguageProvider.overrideWithValue(language),
      ]));
    }

    setUp(() async => env = await LibraryTestEnv.create());

    tearDown(() async {
      container.dispose();
      await engine.dispose();
      await env.dispose();
    });

    /// Sintel as the native player reports it: English audio a2, subtitles s3 (ger) to s12 (vie),
    /// [selected] showing.
    Future<void> report({String status = 'playing', int positionMs = 60000, String? selected}) => host.push(
          status: status,
          positionMs: positionMs,
          durationMs: 888032,
          tracks: [
            avTrack('v1', 'video', selected: true),
            avTrack('a2', 'audio', selected: true, language: 'eng'),
            for (final (i, lang) in ['ger', 'eng', 'spa', 'fre', 'ita', 'dut', 'pol', 'por', 'rus', 'vie'].indexed)
              avTrack('s${i + 3}', 'subtitle', selected: selected == 's${i + 3}', language: lang),
          ],
        );

    Future<void> play() async {
      await container.read(queueControllerProvider.notifier).playFrom([sintel]);
      await pumpEvents();
    }

    /// Home's Continue watching card on Sintel while the player still has it, paused: the native
    /// player reports the open file once more while the new open is still routing.
    Future<void> continueWatching({required String? showing}) async {
      host.canPlayGate = Completer<void>();
      final opening = container.read(queueControllerProvider.notifier).playFrom([sintel]);
      await pumpEvents();
      await report(status: 'paused', selected: showing);
      host.canPlayGate!.complete();
      await opening;
      await pumpEvents();
      // The file again, as it opens: nothing chosen in it yet.
      await report();
      await pumpEvents();
    }

    Iterable<String> subtitleRequests() => host.calls.where((c) => c.startsWith('track:subtitle:'));

    test('English picked for Sintel comes back from Continue watching', () async {
      await boot(language: 'en');
      await play();
      await report();
      expect(subtitleRequests(), isEmpty, reason: 'English audio, no flags: off, and it is off already');

      await container.read(playerControllerProvider.notifier).setSubtitleTrack('s4');
      await report(status: 'paused', selected: 's4');
      host.calls.clear();

      await continueWatching(showing: 's4');
      expect(subtitleRequests(), ['track:subtitle:s4']);
    });

    test('after an update, a video nobody chose a subtitle for opens with the default, then keeps a choice', () async {
      // What an install from before per-video choices left: where Sintel was, nothing about subtitles.
      await env.session.saveResumePosition(sintel.id, const Duration(minutes: 7), const Duration(minutes: 14, seconds: 48));
      expect(env.prefs.getKeys().where((k) => k.startsWith('dovo_sub_choice_')), isEmpty);
      await boot(language: 'de');

      await play();
      await report(positionMs: 420000);
      expect(subtitleRequests(), ['track:subtitle:s3'], reason: 'German device, English audio: the German track, not Off');
      await report(positionMs: 421000, selected: 's3');

      await container.read(playerControllerProvider.notifier).setSubtitleTrack('s4');
      await report(status: 'paused', selected: 's4');
      host.calls.clear();

      await continueWatching(showing: 's4');
      expect(subtitleRequests(), ['track:subtitle:s4']);
    });

    test('a cold launch restores the choice once the native player has opened the file', () async {
      await env.session.saveSubtitleChoice(sintel.id, const SubtitleChoice.track('s4', language: 'eng'));
      await boot(language: 'en');
      await play();

      // Probed but not open yet: the native player lists the file's tracks and ignores a selection.
      await report(status: 'idle');
      await pumpEvents();
      expect(subtitleRequests(), isEmpty, reason: 'a request now would be dropped, leaving Off');

      await report(status: 'buffering');
      await pumpEvents();
      expect(subtitleRequests(), ['track:subtitle:s4']);
    });
  });
}
