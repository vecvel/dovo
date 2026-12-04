// OWNER: HYB-03
//
// The player UI of the iOS hybrid engine (docs/v1.2/player/HYBRID_PLAYER.md): the viewport picks
// the AVPlayer surface for an AVPlayer handle, the top bar offers Picture in Picture and AVPlayer's
// AirPlay only when allowed, the viewport says where the picture plays while on AirPlay or in PiP,
// the Playback sheet keeps "Picture in Picture automatically", and the app builds the hybrid engine
// on iOS only.

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/player/player_native_state.dart';
import 'package:dovo_features/src/player/player_options.dart'
    show PlayerAutoPip, playerAutoPipKey, playerAutoPipProvider, playerBackgroundAudioKey;
import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:dovo/wiring/player_wiring.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tooltip_finder.dart';

/// A fake engine whose video handle the test sets (an [AvVideoHandle] while "AVPlayer" plays).
class _HybridFake extends FakePlaybackEngine {
  Object? handle;

  /// Every video track the player asked for (libmpv drops its picture in the background).
  final List<String?> videoTracks = [];

  @override
  dynamic get videoController => handle;

  @override
  Future<void> setVideoTrack(String? id) async {
    videoTracks.add(id);
    await super.setVideoTrack(id);
  }
}

/// A phone with background playback (the iOS channel's answers), recording nothing else.
class _BackgroundPort implements PlayerSystemPort {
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
  Future<void> updateNowPlaying(NowPlayingInfo info) async {}

  @override
  Stream<RemoteCommand> get commands => const Stream.empty();
}

class _Harness {
  _Harness(this.engine, this.prefs);

  final _HybridFake engine;
  final SharedPreferences prefs;
}

Future<_Harness> _pump(
  WidgetTester tester, {
  bool nativeControls = true,
  Size size = const Size(402, 874),
  double textScale = 1.0,
  Map<String, Object> prefs = const {},
  PlayerSystemPort? system,
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final store = await SharedPreferences.getInstance();
  final engine = _HybridFake();
  await engine.initialize();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(store)),
        libraryRepositoryProvider.overrideWithValue(LibraryRepository(store)),
        playerNativeControlsProvider.overrideWithValue(nativeControls),
        if (system != null) playerSystemPortProvider.overrideWithValue(system),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DovoTheme.darkTheme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const DovoPlayerScreen(),
      ),
    ),
  );
  await _settle(tester);
  return _Harness(engine, store);
}

/// Small steps only: the player's spinners animate forever.
Future<void> _settle(WidgetTester tester, {int frames = 5}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(tester.takeException(), isNull);
}

/// Something plays on [kind], with the given native state.
Future<void> _play(
  WidgetTester tester,
  _HybridFake engine, {
  PlaybackEngineKind kind = PlaybackEngineKind.avPlayer,
  PlaybackStatus status = PlaybackStatus.playing,
  bool pipPossible = false,
  bool pipActive = false,
  bool airPlayActive = false,
  String? route,
  String? aspect,
}) async {
  engine.handle = kind == PlaybackEngineKind.avPlayer ? const AvVideoHandle(7) : null;
  engine.emitMockSnapshot(PlayerSnapshot(
    status: status,
    duration: const Duration(minutes: 3),
    transform: VideoTransform(aspectOverride: aspect),
    engineKind: kind,
    pipPossible: pipPossible,
    pipActive: pipActive,
    airPlayActive: airPlayActive,
    airPlayRouteName: route,
  ));
  await _settle(tester);
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));

void main() {
  group('viewport', () {
    testWidgets('an AVPlayer handle shows the AVPlayer surface inside the zoom and rotation wrappers', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      final surface = tester.widget<AvPlayerSurface>(find.byType(AvPlayerSurface));
      expect(surface.playerId, 7);
      expect(surface.gravity, 'aspect');
      expect(find.ancestor(of: find.byType(AvPlayerSurface), matching: find.byKey(const ValueKey('player-view-rotation'))),
          findsOneWidget);
      expect(find.ancestor(of: find.byType(AvPlayerSurface), matching: find.byKey(const ValueKey('player-view-zoom'))),
          findsOneWidget);
    });

    testWidgets('the aspect override becomes the surface gravity', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, aspect: 'fill');
      expect(tester.widget<AvPlayerSurface>(find.byType(AvPlayerSurface)).gravity, 'fill');
      await _play(tester, h.engine, aspect: 'cover');
      expect(tester.widget<AvPlayerSurface>(find.byType(AvPlayerSurface)).gravity, 'cover');
      // A ratio boxes the surface to it, stretched to fill the box.
      await _play(tester, h.engine, aspect: '16:9');
      expect(tester.widget<AvPlayerSurface>(find.byType(AvPlayerSurface)).gravity, 'fill');
      final box = find.ancestor(of: find.byType(AvPlayerSurface), matching: find.byKey(const ValueKey('player-aspect-box')));
      expect(tester.widget<PlayerRatioBox>(box).ratio, closeTo(16 / 9, 1e-9));
      expect(tester.getSize(find.byType(AvPlayerSurface)).aspectRatio, closeTo(16 / 9, 0.01));
      await _play(tester, h.engine, aspect: '4:3');
      expect(tester.getSize(find.byType(AvPlayerSurface)).aspectRatio, closeTo(4 / 3, 0.01));
      await _play(tester, h.engine);
      expect(tester.widget<PlayerRatioBox>(find.byKey(const ValueKey('player-aspect-box'))).ratio, isNull);
      expect(tester.widget<AvPlayerSurface>(find.byType(AvPlayerSurface)).gravity, 'aspect');
    });

    testWidgets('switching the aspect between Auto and a ratio keeps the same AVPlayer surface', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      final element = tester.element(find.byType(AvPlayerSurface));
      final state = tester.state(find.byType(AvPlayerSurface));
      await _play(tester, h.engine, aspect: '16:9');
      expect(tester.getSize(find.byType(AvPlayerSurface)).aspectRatio, closeTo(16 / 9, 0.01));
      expect(tester.element(find.byType(AvPlayerSurface)), same(element));
      await _play(tester, h.engine);
      await _play(tester, h.engine, aspect: '4:3');
      await _play(tester, h.engine, aspect: 'fill');
      expect(tester.element(find.byType(AvPlayerSurface)), same(element));
      expect(tester.state(find.byType(AvPlayerSurface)), same(state), reason: 'the native view is not recreated');
    });

    testWidgets('Settings zoom scales the picture on AVPlayer too', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      h.engine.emitMockSnapshot(h.engine.currentSnapshot.copyWith(transform: const VideoTransform(zoom: 2)));
      await _settle(tester);
      final zoom = tester.widget<Transform>(find.byKey(const ValueKey('player-view-zoom')));
      expect(zoom.transform.getMaxScaleOnAxis(), closeTo(2, 1e-9));
    });

    testWidgets('libmpv (no AVPlayer handle) shows no AVPlayer surface', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, kind: PlaybackEngineKind.mpv);
      expect(find.byType(AvPlayerSurface), findsNothing);
    });
  });

  group('top bar', () {
    testWidgets('Picture in Picture shows only on AVPlayer while possible, and toggles start / stop', (tester) async {
      final h = await _pump(tester);
      final pip = find.byKey(const ValueKey('player-pip'));

      await _play(tester, h.engine);
      expect(pip, findsNothing, reason: 'not possible yet');

      await _play(tester, h.engine, kind: PlaybackEngineKind.mpv, pipPossible: true);
      expect(pip, findsNothing, reason: 'libmpv has no Picture in Picture');

      await _play(tester, h.engine, pipPossible: true);
      expect(pip, findsOneWidget);
      expect(find.bySemanticsLabel('Picture in Picture'), findsWidgets);
      await tester.tap(pip);
      await _settle(tester);
      expect(h.engine.pictureInPictureCalls.where((c) => !c.startsWith('auto')), ['start']);

      await _play(tester, h.engine, pipActive: true);
      expect(find.bySemanticsLabel('Exit Picture in Picture'), findsWidgets);
      await tester.tap(pip);
      await _settle(tester);
      expect(h.engine.pictureInPictureCalls.where((c) => !c.startsWith('auto')), ['start', 'stop']);
    });

    testWidgets('off iOS (no native controls) neither PiP nor AVPlayer AirPlay shows', (tester) async {
      final h = await _pump(tester, nativeControls: false);
      await _play(tester, h.engine, pipPossible: true);
      expect(find.byKey(const ValueKey('player-pip')), findsNothing);
      expect(find.byType(AirPlayButton), findsNothing);
    });

    testWidgets("AVPlayer's AirPlay button shows whenever AVPlayer plays", (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      expect(find.byType(AirPlayButton), findsOneWidget);
      expect(tester.getSize(find.byType(AirPlayButton)), const Size(AirPlayButton.size, AirPlayButton.size));
      await _play(tester, h.engine, kind: PlaybackEngineKind.mpv);
      expect(find.byType(AirPlayButton), findsNothing);
    });

    for (final width in [280.0, 320.0, 1280.0]) {
      for (final scale in [0.85, 1.35]) {
        testWidgets('every top-bar button fits at $width pt, text scale $scale', (tester) async {
          final h = await _pump(tester, size: Size(width, 700), textScale: scale);
          await _play(tester, h.engine, pipPossible: true);
          expect(find.byKey(const ValueKey('player-pip')), findsOneWidget);
          expect(find.byType(AirPlayButton), findsOneWidget);
          final pip = tester.getRect(find.byKey(const ValueKey('player-pip')));
          expect(pip.width, greaterThanOrEqualTo(44));
          expect(pip.right, lessThanOrEqualTo(width));
          expect(tester.getRect(find.byType(AirPlayButton)).right, lessThanOrEqualTo(width));
        });
      }
    }
  });

  group('sheets over the AVPlayer picture (PLS-01)', () {
    testWidgets('Settings, Queue and Stats open as one sheet at a time and leave the surface in place', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      final surface = tester.element(find.byType(AvPlayerSurface));

      await tester.tap(find.tooltip('More options').first);
      await _settle(tester);
      final settingsRow = find.text('Settings');
      await tester.ensureVisible(settingsRow);
      await _settle(tester, frames: 3);
      await tester.tap(settingsRow);
      await _settle(tester);
      expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
      expect(find.byType(DovoSheetHeader), findsOneWidget, reason: 'the ⋯ sheet closed first');

      await tester.tap(find.tooltip('Close'));
      await _settle(tester);
      await tester.tap(find.tooltip('Stats for nerds (I)'));
      await _settle(tester);
      expect(find.text('Stats for Nerds'), findsOneWidget);
      expect(find.byType(DovoSheetHeader), findsOneWidget);
      expect(tester.element(find.byType(AvPlayerSurface)), same(surface), reason: 'the picture is not rebuilt under a sheet');
      await tester.tap(find.tooltip('Close'));
      await _settle(tester);
      expect(find.byType(DovoSheetHeader), findsNothing);
      expect(tester.element(find.byType(AvPlayerSurface)), same(surface));
    });
  });

  group('playing elsewhere', () {
    testWidgets('"Playing on {route}" shows over the viewport while on AirPlay', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine);
      expect(find.byKey(const ValueKey('player-elsewhere')), findsNothing);

      await _play(tester, h.engine, airPlayActive: true, route: 'Living Room TV');
      expect(find.text('Playing on Living Room TV'), findsOneWidget);
      expect(find.bySemanticsLabel('Playing on Living Room TV'), findsOneWidget);

      await _play(tester, h.engine, airPlayActive: true);
      expect(find.text('Playing on AirPlay'), findsOneWidget);

      await _play(tester, h.engine);
      expect(find.byKey(const ValueKey('player-elsewhere')), findsNothing);
    });

    testWidgets('Picture in Picture says where the picture went', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, pipActive: true);
      expect(find.text('Playing in Picture in Picture'), findsOneWidget);
    });

    testWidgets('at the end, Replay waits for the picture to come back from Picture in Picture', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, status: PlaybackStatus.ended, pipActive: true);
      expect(find.text('Playing in Picture in Picture'), findsOneWidget);
      expect(find.tooltip('Replay'), findsNothing, reason: 'the small window has its own play button');

      await _play(tester, h.engine, status: PlaybackStatus.ended);
      expect(find.tooltip('Replay'), findsOneWidget);
    });

    testWidgets('the state fits at 280 pt with text scale 1.35', (tester) async {
      final h = await _pump(tester, size: const Size(280, 560), textScale: 1.35);
      await _play(tester, h.engine, airPlayActive: true, route: 'A very long living room television name, upstairs');
      expect(find.byKey(const ValueKey('player-elsewhere-title')), findsOneWidget);
    });
  });

  group('Picture in Picture automatically', () {
    testWidgets('on by default, sent to the engine, and the switch turns it off and saves it', (tester) async {
      final h = await _pump(tester);
      expect(h.engine.pictureInPictureCalls, contains('auto:true'));
      await _play(tester, h.engine);
      final container = _container(tester);
      expect(container.read(playerAutoPipProvider), isTrue);

      await tester.tap(find.tooltip('More options').first);
      await _settle(tester);
      final row = find.byKey(const ValueKey('player-sheet-auto-pip'));
      await tester.ensureVisible(row);
      await _settle(tester, frames: 3);
      expect(find.text('Picture in Picture automatically'), findsOneWidget);
      await tester.tap(row);
      await _settle(tester);

      expect(container.read(playerAutoPipProvider), isFalse);
      expect(h.engine.pictureInPictureCalls.last, 'auto:false');
      expect(h.prefs.getBool(playerAutoPipKey), isFalse);
    });

    testWidgets('the switch is iOS only', (tester) async {
      final h = await _pump(tester, nativeControls: false);
      await _play(tester, h.engine);
      await tester.tap(find.tooltip('More options').first);
      await _settle(tester);
      expect(find.byKey(const ValueKey('player-sheet-auto-pip')), findsNothing);
    });

    test('a saved "off" reaches the engine once loaded', () async {
      SharedPreferences.setMockInitialValues({playerAutoPipKey: false});
      final sent = <bool>[];
      final container = ProviderContainer(
        overrides: [playerAutoPipProvider.overrideWith(() => PlayerAutoPip(apply: (on) async => sent.add(on)))],
      );
      addTearDown(container.dispose);
      container.listen(playerAutoPipProvider, (_, __) {});
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(playerAutoPipProvider), isFalse);
      expect(sent, [false]);
    });
  });

  group('going to the background', () {
    /// The app goes to the background and comes back. Frames stop while hidden, so the test pumps
    /// only once it is back; what the player did on hide has happened by then.
    Future<void> hideAndReturn(WidgetTester tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _settle(tester);
    }

    testWidgets('AVPlayer with automatic PiP keeps playing', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, pipPossible: true);
      await hideAndReturn(tester);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    testWidgets('AirPlay keeps playing', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, airPlayActive: true);
      await hideAndReturn(tester);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    testWidgets('libmpv without background audio pauses as before', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, kind: PlaybackEngineKind.mpv);
      await hideAndReturn(tester);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.paused);
    });

    // The app as it is hidden: the lifecycle goes on, frames stop (only time passes).
    void hide(WidgetTester tester) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    }

    Finder surface() => find.byType(AvPlayerSurface);

    testWidgets('AVPlayer with automatic PiP leaves the video track and the surface alone', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort());
      await _play(tester, h.engine, pipPossible: true);
      final element = tester.element(surface());
      await hideAndReturn(tester);
      expect(h.engine.videoTracks, isEmpty);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
      // The same native view: Picture in Picture keeps its layer.
      expect(tester.element(surface()), same(element));
    });

    testWidgets('AVPlayer while PiP is on (or starting) leaves everything alone, background play off too',
        (tester) async {
      final h = await _pump(tester, system: _BackgroundPort(), prefs: {'flutter.$playerBackgroundAudioKey': false});
      await _play(tester, h.engine, pipActive: true);
      hide(tester);
      await tester.pump(playerAutoPipGrace * 3);
      expect(h.engine.videoTracks, isEmpty);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    testWidgets('AVPlayer without PiP plays the sound on natively: no video track change, no pause', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort());
      await _play(tester, h.engine);
      await hideAndReturn(tester);
      // libmpv's "drop the picture" is not AVPlayer's way: the native player lets its layer go.
      expect(h.engine.videoTracks, isEmpty);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
      expect(surface(), findsOneWidget);
    });

    testWidgets('AVPlayer without PiP and background play off pauses', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort(), prefs: {'flutter.$playerBackgroundAudioKey': false});
      await _play(tester, h.engine);
      await hideAndReturn(tester);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.paused);
      expect(h.engine.videoTracks, isEmpty);
    });

    testWidgets('automatic PiP that never starts, background play off: pauses after the grace', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort(), prefs: {'flutter.$playerBackgroundAudioKey': false});
      await _play(tester, h.engine, pipPossible: true);
      hide(tester);
      await tester.pump(playerAutoPipGrace ~/ 2);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
      await tester.pump(playerAutoPipGrace);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.paused);
      expect(h.engine.videoTracks, isEmpty);
    });

    testWidgets('automatic PiP that starts, background play off: keeps playing', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort(), prefs: {'flutter.$playerBackgroundAudioKey': false});
      await _play(tester, h.engine, pipPossible: true);
      hide(tester);
      // iOS takes the picture: the native state says PiP is starting / on.
      h.engine.emitMockSnapshot(h.engine.currentSnapshot.copyWith(pipActive: true));
      await tester.pump(playerAutoPipGrace * 3);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    testWidgets('coming back before the grace cancels the pause', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort(), prefs: {'flutter.$playerBackgroundAudioKey': false});
      await _play(tester, h.engine, pipPossible: true);
      await hideAndReturn(tester);
      await tester.pump(playerAutoPipGrace * 3);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });

    testWidgets('libmpv with background play drops the picture and brings it back', (tester) async {
      final h = await _pump(tester, system: _BackgroundPort());
      await _play(tester, h.engine, kind: PlaybackEngineKind.mpv);
      await hideAndReturn(tester);
      expect(h.engine.videoTracks, ['no', 'auto']);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
    });
  });

  group('leaving the player (in-app PiP)', () {
    testWidgets('keeps Picture in Picture playing when leaving while PiP is active', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, pipPossible: true, pipActive: true);
      h.engine.pictureInPictureCalls.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(h.engine.pictureInPictureCalls, isEmpty);
      expect(h.engine.currentSnapshot.status, PlaybackStatus.playing);
      await h.engine.dispose();
    });

    testWidgets('ends Picture in Picture and pauses when leaving while PiP is inactive', (tester) async {
      final h = await _pump(tester);
      await _play(tester, h.engine, pipPossible: true, pipActive: false);
      h.engine.pictureInPictureCalls.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(h.engine.pictureInPictureCalls, ['stop']);
      expect(h.engine.currentSnapshot.status, isNot(PlaybackStatus.playing));
      await h.engine.dispose();
    });
  });

  group('wiring', () {
    test('iOS builds the hybrid engine, everything else libmpv alone', () {
      final mpv = FakePlaybackEngine();
      expect(createPlaybackEngine(platform: TargetPlatform.iOS, createMpv: () => mpv), isA<HybridPlaybackEngine>());
      for (final platform in [TargetPlatform.android, TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux]) {
        expect(createPlaybackEngine(platform: platform, createMpv: () => mpv), same(mpv), reason: platform.name);
      }
      expect(createPlaybackEngine(platform: TargetPlatform.android), isA<MpvPlaybackEngine>());
    });

    test('the native state follows the snapshots and ignores position ticks', () async {
      final engine = _HybridFake();
      final container = ProviderContainer(overrides: [playbackEngineProvider.overrideWithValue(engine)]);
      final seen = <PlayerNativeState>[];
      container.listen<PlayerNativeState>(playerNativeStateProvider, (_, next) => seen.add(next));
      engine.emitMockSnapshot(const PlayerSnapshot(engineKind: PlaybackEngineKind.avPlayer, pipPossible: true));
      engine.emitMockSnapshot(const PlayerSnapshot(
          engineKind: PlaybackEngineKind.avPlayer, pipPossible: true, position: Duration(seconds: 1)));
      await Future<void>.delayed(Duration.zero);
      expect(seen, [const PlayerNativeState(engineKind: PlaybackEngineKind.avPlayer, pipPossible: true)]);
      expect(container.read(playerNativeStateProvider).offersPip, isTrue);
      container.dispose();
      await engine.dispose();
    });
  });
}
