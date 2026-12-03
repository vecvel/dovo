// The lock-screen / Dynamic Island card's picture (owner 2026-11-23: "the Dynamic Island does not
// show our logo"): the player sends the video's resume frame (or a local poster) as
// `artworkPath` on the `dovo/player_system` channel's `setNowPlaying`; without one the key is left
// out and ios/Runner/AppDelegate.swift shows the Dovo logo (asset NowPlayingLogo).

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Port implements PlayerSystemPort {
  final List<NowPlayingInfo> nowPlaying = [];

  @override
  bool get supportsBrightness => false;

  @override
  bool get supportsBackgroundAudio => true;

  @override
  bool get supportsSystemVolume => false;

  @override
  Future<double?> brightness() async => null;

  @override
  Future<void> setBrightness(double value) async {}

  @override
  Future<double?> systemVolume() async => null;

  @override
  Future<void> setSystemVolume(double value) async {}

  @override
  Stream<double> get systemVolumes => const Stream.empty();

  @override
  Future<void> activate() async {}

  @override
  Future<void> deactivate() async {}

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) async => nowPlaying.add(info);

  @override
  Stream<RemoteCommand> get commands => const Stream.empty();
}

class _NoEncoder implements ResumeFrameEncoder {
  @override
  Future<bool> encode({
    required String sourcePath,
    required String outputPath,
    required int maxSide,
    required double quality,
  }) async =>
      false;
}

const _info = NowPlayingInfo(
  title: 'Holiday.mp4',
  duration: Duration(minutes: 10),
  position: Duration(minutes: 1),
  rate: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('channel arguments', () {
    test('artworkPath goes along only when there is one', () {
      expect(_info.toMap().containsKey('artworkPath'), isFalse);
      const withArt = NowPlayingInfo(
        title: 'Holiday.mp4',
        duration: Duration(minutes: 10),
        position: Duration(minutes: 1),
        rate: 1,
        artworkPath: '/frames/a.jpg',
      );
      expect(withArt.toMap(), {
        'title': 'Holiday.mp4',
        'durationMs': 600000,
        'positionMs': 60000,
        'rate': 1.0,
        'hasNext': false,
        'hasPrevious': false,
        'artworkPath': '/frames/a.jpg',
      });
      expect(withArt == _info, isFalse);
    });

    test('setNowPlaying carries the artwork path over the channel', () async {
      const channel = MethodChannel('test/player_system_artwork');
      final calls = <MethodCall>[];
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final port = ChannelPlayerSystemPort(channel: channel);
      await port.updateNowPlaying(const NowPlayingInfo(
        title: 'Holiday.mp4',
        duration: Duration(minutes: 10),
        position: Duration.zero,
        rate: 0,
        artworkPath: '/frames/a.jpg',
      ));
      await port.updateNowPlaying(_info);
      expect(calls.map((c) => c.method), ['setNowPlaying', 'setNowPlaying']);
      expect((calls.first.arguments as Map)['artworkPath'], '/frames/a.jpg');
      expect((calls.last.arguments as Map).containsKey('artworkPath'), isFalse);
    });

    test('the resume frame wins over a poster; only absolute local paths are sent', () {
      expect(nowPlayingArtworkPath(frame: '/f/a.jpg', posterPath: '/p/a.jpg'), '/f/a.jpg');
      expect(nowPlayingArtworkPath(posterPath: '/p/a.jpg'), '/p/a.jpg');
      expect(nowPlayingArtworkPath(posterPath: 'https://example.com/p.jpg'), isNull);
      expect(nowPlayingArtworkPath(), isNull);
    });
  });

  group('player screen', () {
    late Directory support;
    late ResumeFrameStore store;

    setUp(() {
      support = Directory.systemTemp.createTempSync('now_playing_art');
      store = ResumeFrameStore(root: ResumeFrameStore.rootIn(support.path), encoder: _NoEncoder());
      Directory(store.root).createSync(recursive: true);
    });

    tearDown(() {
      store.dispose();
      if (support.existsSync()) support.deleteSync(recursive: true);
    });

    Future<(_Port, FakePlaybackEngine)> pump(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final engine = FakePlaybackEngine();
      await engine.initialize();
      final port = _Port();
      tester.view.physicalSize = const Size(874, 402);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          playbackEngineProvider.overrideWithValue(engine),
          sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
          libraryRepositoryProvider.overrideWithValue(LibraryRepository(prefs)),
          playerSystemPortProvider.overrideWithValue(port),
          resumeFrameStoreProvider.overrideWithValue(store),
        ],
        child: MaterialApp(theme: DovoTheme.darkTheme, home: const DovoPlayerScreen()),
      ));
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
      await container.read(queueControllerProvider.notifier).playFrom([
        const MediaRef(id: '/v/a.mp4', title: 'Holiday.mp4', pathOrUri: '/v/a.mp4'),
      ]);
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      engine.emitMockSnapshot(const PlayerSnapshot(
        status: PlaybackStatus.paused,
        position: Duration(minutes: 1),
        duration: Duration(minutes: 10),
      ));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      return (port, engine);
    }

    testWidgets("sends the video's resume frame as the artwork", (tester) async {
      File(store.pathFor('/v/a.mp4')).writeAsBytesSync([1, 2, 3]);
      final (port, engine) = await pump(tester);
      expect(port.nowPlaying, isNotEmpty);
      expect(port.nowPlaying.last.title, 'Holiday.mp4');
      expect(port.nowPlaying.last.artworkPath, store.pathFor('/v/a.mp4'));
      await engine.dispose();
    });

    testWidgets('without a frame no artwork path goes (the native side shows the logo)', (tester) async {
      final (port, engine) = await pump(tester);
      expect(port.nowPlaying, isNotEmpty);
      expect(port.nowPlaying.last.artworkPath, isNull);
      expect(port.nowPlaying.last.toMap().containsKey('artworkPath'), isFalse);
      await engine.dispose();
    });
  });
}
