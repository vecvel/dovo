// The iOS-style player additions: pinch zoom (fit / fill / free, panning), rotate view, swipe to
// scrub, brightness and volume swipes with their HUD, the lock disabling gestures, frame step, the
// Playback sheet's loop, sleep timer, background audio and save-frame rows, and the Now Playing
// card with its remote commands.

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/file_actions/file_action_providers.dart';
import 'package:dovo_features/src/player/player_gesture_surface.dart';
import 'package:dovo_features/src/player/player_options.dart';
import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_features/src/player/player_view_transform.dart';
import 'package:dovo_features/src/player/player_volume_controller.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide RepeatMode;
import 'package:shared_preferences/shared_preferences.dart';


class _FakeSystemPort implements PlayerSystemPort {
  _FakeSystemPort({this.supportsSystemVolumeValue = false});

  final bool supportsSystemVolumeValue;
  double brightnessValue = 0.4;
  double systemVolumeValue = 0.5;
  final List<double> brightnessSets = [];
  final List<double> systemVolumeSets = [];
  final List<NowPlayingInfo> nowPlaying = [];
  int activations = 0;
  int deactivations = 0;
  final StreamController<RemoteCommand> remote = StreamController<RemoteCommand>.broadcast();
  final StreamController<double> systemVolumeStream = StreamController<double>.broadcast();

  @override
  bool get supportsBrightness => true;

  @override
  bool get supportsBackgroundAudio => true;

  @override
  bool get supportsSystemVolume => supportsSystemVolumeValue;

  @override
  Future<double?> brightness() async => brightnessValue;

  @override
  Future<void> setBrightness(double value) async {
    brightnessValue = value;
    brightnessSets.add(value);
  }

  @override
  Future<double?> systemVolume() async => supportsSystemVolumeValue ? systemVolumeValue : null;

  @override
  Future<void> setSystemVolume(double value) async {
    systemVolumeValue = value;
    systemVolumeSets.add(value);
  }

  @override
  Stream<double> get systemVolumes => systemVolumeStream.stream;

  @override
  Future<void> activate() async => activations++;

  @override
  Future<void> deactivate() async => deactivations++;

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) async => nowPlaying.add(info);

  @override
  Stream<RemoteCommand> get commands => remote.stream;
}

class _FakeFileOut implements FileOutPort {
  final List<(List<OutFile>, SaveOutTarget)> saves = [];

  @override
  FileOutCapabilities get capabilities => FileOutCapabilities.of(FileOutPlatform.iOS);

  @override
  Future<SaveOutOutcome> saveOut(List<OutFile> files, SaveOutTarget target, {OutAnchor? anchor}) async {
    saves.add((files, target));
    return SaveOutOutcome(cancelled: false, saved: files.length, failed: 0);
  }

  @override
  Future<ShareOutcome> share(List<OutFile> files, {String? subject, OutAnchor? anchor}) async =>
      const ShareOutcome(completed: true);

  @override
  Future<bool> openIn(OutFile file, {OutAnchor? anchor}) async => true;
}

class _Harness {
  _Harness(this.engine, this.port, this.fileOut);
  final FakePlaybackEngine engine;
  final _FakeSystemPort port;
  final _FakeFileOut fileOut;
}

const Size _landscape = Size(874, 402);

const PlayerSnapshot _video = PlayerSnapshot(
  status: PlaybackStatus.paused,
  position: Duration(minutes: 1),
  duration: Duration(minutes: 10),
  volume: 80,
  tracks: TrackSelection(
    videoTracks: [MediaTrack(id: '1', type: TrackType.video, width: 1920, height: 1080)],
    selectedVideoTrackId: '1',
  ),
);

Future<_Harness> _pump(
  WidgetTester tester, {
  Size size = _landscape,
  bool home = true,
  bool supportsSystemVolume = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final engine = FakePlaybackEngine();
  await engine.initialize();
  final port = _FakeSystemPort(supportsSystemVolumeValue: supportsSystemVolume);
  final fileOut = _FakeFileOut();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      playbackEngineProvider.overrideWithValue(engine),
      sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
      libraryRepositoryProvider.overrideWithValue(LibraryRepository(prefs)),
      playerSystemPortProvider.overrideWithValue(port),
      fileOutPortProvider.overrideWithValue(fileOut),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: DovoTheme.darkTheme,
      home: home ? DovoPlayerScreen(onBack: () {}) : const SizedBox(),
    ),
  ));
  await _settle(tester);
  return _Harness(engine, port, fileOut);
}

Future<void> _settle(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(tester.takeException(), isNull);
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));

Future<void> _open(WidgetTester tester, _Harness h, {PlayerSnapshot snapshot = _video}) async {
  final container = _container(tester);
  await container.read(queueControllerProvider.notifier).playFrom([
    const MediaRef(id: '/v/a.mkv', title: 'Holiday.mkv', pathOrUri: '/v/a.mkv'),
    const MediaRef(id: '/v/b.mkv', title: 'Second.mkv', pathOrUri: '/v/b.mkv'),
  ]);
  await _settle(tester, frames: 2);
  h.engine.emitMockSnapshot(snapshot);
  await _settle(tester);
}

/// Hides the controls so a drag lands on the gesture surface, not on a bar.
Future<void> _hideControls(WidgetTester tester) async {
  // Above the centre Play cluster, in the middle third (a tap there toggles the controls).
  await tester.tapAt(const Offset(437, 110));
  // The tap lands after the double-tap window, and the controls keep taking touches until their
  // fade ends, so wait for both before the next gesture.
  await _settle(tester, frames: 8);
}

Future<void> _pinch(WidgetTester tester, {required double spreadTo, Duration over = const Duration(milliseconds: 100)}) async {
  const centre = Offset(437, 201);
  final a = await tester.createGesture(pointer: 11);
  final b = await tester.createGesture(pointer: 12);
  await a.down(centre - const Offset(50, 0), timeStamp: Duration.zero);
  await b.down(centre + const Offset(50, 0), timeStamp: Duration.zero);
  await tester.pump();
  const steps = 8;
  for (var i = 1; i <= steps; i++) {
    final half = 50 + (spreadTo - 50) * i / steps;
    final stamp = over * (i / steps);
    await a.moveTo(centre - Offset(half, 0), timeStamp: stamp);
    await b.moveTo(centre + Offset(half, 0), timeStamp: stamp);
    await tester.pump(const Duration(milliseconds: 16));
  }
  await a.up(timeStamp: over);
  await b.up(timeStamp: over);
  await _settle(tester);
}

Future<void> _openSheet(WidgetTester tester) async {
  if (find.byIcon(DovoIcons.more).hitTestable().evaluate().isEmpty) {
    await tester.tapAt(const Offset(437, 110));
    await _settle(tester, frames: 3);
  }
  await tester.tap(find.byIcon(DovoIcons.more));
  await _settle(tester);
}

Future<void> _tapInSheet(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _settle(tester, frames: 3);
  await tester.tap(finder);
  await _settle(tester);
}

void main() {
  group('view transform', () {
    test('a 16:9 video fits a wide phone screen and fills it at 1.22×', () {
      const box = _landscape;
      final fitted = playerFittedSize(box, 16 / 9, 0);
      expect(fitted.height, box.height);
      expect(fitted.width, closeTo(714.7, 0.1));
      expect(playerFillScale(box, 16 / 9, 0), closeTo(1.223, 0.001));
      // Turned a quarter, the video is tall: filling needs the full ratio (no zoom cap).
      expect(playerFillScale(box, 16 / 9, 1), greaterThan(3));
      expect(playerFillScale(box, null, 0), 1);
    });

    test('panning stops at the video edges', () {
      const box = _landscape;
      expect(clampPlayerPan(const Offset(500, 500), 1, box, 16 / 9, 0), Offset.zero);
      final clamped = clampPlayerPan(const Offset(900, -900), 2, box, 16 / 9, 0);
      expect(clamped.dx, closeTo((714.7 * 2 - 874) / 2, 0.2));
      expect(clamped.dy, closeTo(-(402 * 2 - 402) / 2, 0.01));
    });

    test('pinch end: quick out fills, quick in fits, slow stays, below fit springs back', () {
      const quick = Duration(milliseconds: 120);
      const slow = Duration(milliseconds: 900);
      expect(resolvePinchEnd(startScale: 1, endScale: 1.4, elapsed: quick, fillScale: 1.22), PinchOutcome.fill);
      expect(resolvePinchEnd(startScale: 2, endScale: 1.5, elapsed: quick, fillScale: 1.22), PinchOutcome.fit);
      expect(resolvePinchEnd(startScale: 1, endScale: 2.2, elapsed: slow, fillScale: 1.22), PinchOutcome.free);
      expect(resolvePinchEnd(startScale: 1, endScale: 1.24, elapsed: slow, fillScale: 1.22), PinchOutcome.fill);
      expect(resolvePinchEnd(startScale: 1.5, endScale: 0.8, elapsed: slow, fillScale: 1.22), PinchOutcome.fit);
      expect(resolvePinchEnd(startScale: 1, endScale: 1.02, elapsed: slow, fillScale: 1.22), PinchOutcome.fit);
      // Nothing to fill (same aspect as the screen): a quick pinch out keeps the free zoom.
      expect(resolvePinchEnd(startScale: 1, endScale: 1.8, elapsed: quick, fillScale: 1), PinchOutcome.free);
    });

    test('the zoom keeps the pinched point under the fingers', () {
      final offset = playerZoomOffset(
        startFocal: const Offset(100, 0),
        focal: const Offset(100, 0),
        startOffset: Offset.zero,
        startScale: 1,
        scale: 2,
      );
      // Content point 100 px right of centre now sits at 100 + 2·(100 − 0)… shifted back by −100.
      expect(offset, const Offset(-100, 0));
    });
  });

  group('helpers', () {
    test('scrub deltas, frame file names, sleep status and remote commands', () {
      expect(formatScrubDelta(const Duration(seconds: 12)), '+12s');
      expect(formatScrubDelta(const Duration(seconds: -65)), '−01:05');
      expect(playerFrameFileName('My/Clip: one.mkv', const Duration(minutes: 1, seconds: 23)), 'My Clip one 01-23.png');
      expect(playerFrameFileName(null, Duration.zero), 'Frame 00-00.png');
      final now = DateTime(2026, 1, 1, 12);
      expect(sleepTimerStatus(SleepTimerState.off, now), isNull);
      expect(sleepTimerStatus(const SleepTimerState(kind: SleepTimerKind.endOfVideo), now), 'Stops at the end of this video');
      expect(
        sleepTimerStatus(SleepTimerState(kind: SleepTimerKind.minutes, minutes: 15, endsAt: now.add(const Duration(minutes: 14, seconds: 10))), now),
        'Stops in 15 min',
      );
      expect(parseRemoteCommand({'command': 'seek', 'positionMs': 5000}), isA<RemoteSeekTo>());
      expect((parseRemoteCommand({'command': 'skip', 'positionMs': -15000})! as RemoteSkip).delta, const Duration(seconds: -15));
      expect(parseRemoteCommand({'command': 'toggle'}), isA<RemoteTogglePlay>());
      expect(parseRemoteCommand({'command': 'nope'}), isNull);
    });
  });

  testWidgets('a quick pinch out snaps to fill, a slow one zooms freely and pinching in returns to fit', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    final container = _container(tester);

    await _pinch(tester, spreadTo: 75, over: const Duration(milliseconds: 120));
    expect(container.read(playerViewProvider).scale, closeTo(1.223, 0.01));

    await _pinch(tester, spreadTo: 150, over: const Duration(milliseconds: 900));
    final free = container.read(playerViewProvider).scale;
    expect(free, greaterThan(2.5));
    expect(free, lessThanOrEqualTo(playerMaxZoom));
    expect(tester.widget<Transform>(find.byKey(const ValueKey('player-view-zoom'))).transform.getMaxScaleOnAxis(), closeTo(free, 0.01));

    await _pinch(tester, spreadTo: 10, over: const Duration(milliseconds: 900));
    expect(container.read(playerViewProvider).scale, 1);
    expect(container.read(playerViewProvider).offset, Offset.zero);
    await h.engine.dispose();
  });

  testWidgets('two fingers pan a zoomed video while one finger keeps scrubbing, brightness and volume', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);
    await _pinch(tester, spreadTo: 120, over: const Duration(milliseconds: 900));
    expect(container.read(playerViewProvider).isZoomed, isTrue);

    // Two fingers drag together: pans without changing playback position.
    final a = await tester.createGesture(pointer: 21);
    final b = await tester.createGesture(pointer: 22);
    await a.down(const Offset(400, 200), timeStamp: Duration.zero);
    await b.down(const Offset(470, 200), timeStamp: Duration.zero);
    await tester.pump();
    for (var i = 1; i <= 5; i++) {
      final stamp = Duration(milliseconds: i * 32);
      await a.moveBy(const Offset(24, 0), timeStamp: stamp);
      await b.moveBy(const Offset(24, 0), timeStamp: stamp);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up(timeStamp: const Duration(milliseconds: 192));
    await b.up(timeStamp: const Duration(milliseconds: 192));
    await _settle(tester);
    expect(container.read(playerViewProvider).offset.dx, greaterThan(0));
    expect(container.read(playerControllerProvider).position, const Duration(minutes: 1));

    // One finger on a zoomed video still scrubs, adjusts volume (right) and brightness (left).
    final right = await tester.startGesture(const Offset(700, 300));
    for (var i = 0; i < 6; i++) {
      await right.moveBy(const Offset(0, -18));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await right.up();
    await _settle(tester);
    expect(container.read(playerControllerProvider).volume, greaterThan(80));

    final left = await tester.startGesture(const Offset(150, 300));
    for (var i = 0; i < 6; i++) {
      await left.moveBy(const Offset(0, -18));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await left.up();
    await _settle(tester);
    expect(h.port.brightnessValue, greaterThan(0.4));

    await tester.dragFrom(const Offset(300, 200), const Offset(120, 0));
    await _settle(tester);
    expect(container.read(playerControllerProvider).position, greaterThan(const Duration(minutes: 1)));
    await h.engine.dispose();
  });

  testWidgets('a sideways swipe scrubs with a time preview and seeks on release', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final gesture = await tester.startGesture(const Offset(300, 200));
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(43.7, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsOneWidget);
    // Not seeking yet: only the preview moves.
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1));
    await gesture.up();
    await _settle(tester);
    // Half the width scrubs half of 120 s.
    final position = _container(tester).read(playerControllerProvider).position;
    expect(position.inSeconds, inInclusiveRange(118, 121));
    await _settle(tester, frames: 10);
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsNothing);
    await h.engine.dispose();
  });

  testWidgets('swiping up on the right raises the volume, on the left the brightness, each with a HUD', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);

    final right = await tester.startGesture(const Offset(700, 300));
    for (var i = 0; i < 6; i++) {
      await right.moveBy(const Offset(0, -20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-volume')), findsOneWidget);
    await right.up();
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).volume, greaterThan(80));

    final left = await tester.startGesture(const Offset(150, 300));
    for (var i = 0; i < 6; i++) {
      await left.moveBy(const Offset(0, -20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-brightness')), findsOneWidget);
    await left.up();
    await _settle(tester);
    expect(h.port.brightnessSets, isNotEmpty);
    expect(h.port.brightnessValue, greaterThan(0.4));

    // Leaving the player puts the screen back where it was.
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(h.port.brightnessValue, 0.4);
    expect(h.port.deactivations, 1);
    await h.engine.dispose();
  });

  testWidgets('closing the player route puts the brightness back, with no provider change while it unmounts', (tester) async {
    final h = await _pump(tester, home: false);
    final container = ProviderScope.containerOf(tester.element(find.byType(SizedBox).first));
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).push(PageRouteBuilder<void>(
      pageBuilder: (context, animation, secondary) => DovoPlayerScreen(onBack: () {}),
    )));
    await _settle(tester);
    // A brightness swipe (on iOS the gesture surface also reads the level on open).
    await container.read(playerBrightnessProvider.notifier).set(0.9);
    expect(container.read(playerBrightnessProvider), 0.9);
    expect(h.port.brightnessValue, 0.9);

    // Back: the route unmounts inside a frame, the app (and its providers) stays.
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await _settle(tester);
    expect(find.byType(DovoPlayerScreen), findsNothing);
    expect(h.port.brightnessValue, 0.4);
    expect(container.read(playerBrightnessProvider), isNull);
    await tester.pumpWidget(const SizedBox());
    await h.engine.dispose();
  });

  testWidgets('swipes starting in the system edge strips are left alone', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    await tester.dragFrom(const Offset(300, 395), const Offset(300, 0));
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1));
    await h.engine.dispose();
  });

  testWidgets('locked controls ignore pinch and swipes', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await tester.tap(find.byIcon(DovoIcons.unlock));
    await _settle(tester);
    expect(find.byKey(const ValueKey('player-gesture-surface')), findsNothing);
    await tester.dragFrom(const Offset(300, 200), const Offset(300, 0));
    await _pinch(tester, spreadTo: 120, over: const Duration(milliseconds: 900));
    final container = _container(tester);
    expect(container.read(playerControllerProvider).position, const Duration(minutes: 1));
    expect(container.read(playerViewProvider).scale, 1);
    await h.engine.dispose();
  });

  testWidgets('paused mid-video, frame step buttons flank Play', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    expect(find.byKey(const ValueKey('player-frame-back')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('player-frame-forward')));
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1, milliseconds: 40));
    await tester.tap(find.byKey(const ValueKey('player-frame-back')));
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1));
    // Playing: no frame step.
    await _container(tester).read(playerControllerProvider.notifier).play();
    await _settle(tester);
    expect(find.byKey(const ValueKey('player-frame-back')), findsNothing);
    await h.engine.dispose();
  });

  testWidgets('Rotate view turns the picture a quarter per tap and resets with the next video', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    RotatedBox rotation() => tester.widget<RotatedBox>(find.byKey(const ValueKey('player-view-rotation')));
    expect(rotation().quarterTurns, 0);
    await _openSheet(tester);
    await _tapInSheet(tester, find.byKey(const ValueKey('player-sheet-rotate')));
    expect(rotation().quarterTurns, 1);
    expect(find.byKey(const ValueKey('player-hud-notice')), findsOneWidget);
    await _openSheet(tester);
    expect(find.text('Turned 90° · the file is unchanged'), findsOneWidget);
    await _tapInSheet(tester, find.byKey(const ValueKey('player-sheet-rotate')));
    expect(rotation().quarterTurns, 2);
    await _container(tester).read(queueControllerProvider.notifier).next();
    await _settle(tester);
    expect(rotation().quarterTurns, 0);
    await h.engine.dispose();
  });

  testWidgets('Loop: this video repeats, A–B loops between two points, Off clears both', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    final container = _container(tester);
    await _openSheet(tester);
    await _tapInSheet(tester, find.text('This video'));
    expect(container.read(queueControllerProvider).repeatMode, RepeatMode.one);

    await _tapInSheet(tester, find.text('A–B'));
    expect(container.read(queueControllerProvider).repeatMode, RepeatMode.off);
    expect(container.read(playerControllerProvider).abLoop?.a, const Duration(minutes: 1));
    expect(find.text('A 01:00 · B –'), findsOneWidget);

    await h.engine.seek(const Duration(minutes: 2));
    await _settle(tester);
    await _tapInSheet(tester, find.byKey(const ValueKey('player-sheet-set-b')));
    expect(container.read(playerControllerProvider).abLoop?.b, const Duration(minutes: 2));

    await _tapInSheet(tester, find.descendant(of: find.byKey(const ValueKey('player-sheet-loop')), matching: find.text('Off')));
    expect(container.read(playerControllerProvider).abLoop, isNull);
    expect(container.read(queueControllerProvider).repeatMode, RepeatMode.off);
    await h.engine.dispose();
  });

  testWidgets('the sleep timer pauses after the chosen minutes; End stops after this video', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    final container = _container(tester);
    await container.read(playerControllerProvider.notifier).play();
    await _settle(tester);
    await _openSheet(tester);
    await _tapInSheet(tester, find.text('15 min'));
    expect(find.byKey(const ValueKey('player-sheet-sleep-status')), findsOneWidget);
    expect(container.read(playerControllerProvider).isPlaying, isTrue);
    await tester.pump(const Duration(minutes: 15));
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isFalse);
    expect(container.read(playerSleepTimerProvider).isOn, isFalse);

    container.read(playerSleepTimerProvider.notifier).choose(-1);
    expect(container.read(queueControllerProvider).stopAfterCurrent, isTrue);
    container.read(playerSleepTimerProvider.notifier).choose(0);
    expect(container.read(queueControllerProvider).stopAfterCurrent, isFalse);
    await h.engine.dispose();
  });

  testWidgets('Save frame as photo grabs the frame and saves a PNG to Photos', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _openSheet(tester);
    expect(find.text('To Photos'), findsOneWidget);
    await _tapInSheet(tester, find.byKey(const ValueKey('player-sheet-save-frame')));
    for (var i = 0; i < 20 && h.fileOut.saves.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await _settle(tester);
    expect(h.fileOut.saves, hasLength(1));
    expect(h.fileOut.saves.single.$2, SaveOutTarget.photos);
    expect(h.fileOut.saves.single.$1.single.displayName, 'Holiday 01-00.png');
    expect(h.fileOut.saves.single.$1.single.mime, 'image/png');
    await h.engine.dispose();
  });

  testWidgets('Play in background keeps the sound and drops the picture while the app is hidden', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    final container = _container(tester);
    // On by default (owner 2026-11-23): leaving the app keeps the sound.
    expect(container.read(playerBackgroundAudioProvider), isTrue);
    await container.read(playerControllerProvider.notifier).play();
    await _settle(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isTrue);
    expect(container.read(playerControllerProvider).tracks.selectedVideoTrackId, 'no');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _settle(tester);
    expect(container.read(playerControllerProvider).tracks.selectedVideoTrackId, '1');

    // Off: hiding pauses, as before.
    await container.read(playerBackgroundAudioProvider.notifier).set(false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await h.engine.dispose();
  });

  testWidgets('Now Playing follows the video and the lock-screen buttons drive the player', (tester) async {
    final h = await _pump(tester);
    expect(h.port.activations, 1);
    await _open(tester, h);
    final container = _container(tester);
    expect(h.port.nowPlaying.last.title, 'Holiday.mkv');
    expect(h.port.nowPlaying.last.rate, 0);
    expect(h.port.nowPlaying.last.hasNext, isTrue);

    h.port.remote.add(const RemotePlay());
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isTrue);
    expect(h.port.nowPlaying.last.rate, 1);

    h.port.remote.add(const RemoteSeekTo(Duration(minutes: 5)));
    await _settle(tester);
    // Playing: the fake engine ticks a second at a time.
    expect(container.read(playerControllerProvider).position.inSeconds, inInclusiveRange(300, 301));
    expect(h.port.nowPlaying.last.position.inSeconds, inInclusiveRange(300, 301));

    h.port.remote.add(const RemotePause());
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isFalse);

    h.port.remote.add(const RemoteNext());
    await _settle(tester);
    expect(container.read(playerControllerProvider).currentMediaRef?.title, 'Second.mkv');
    await h.engine.dispose();
  });

  testWidgets('loading a subtitle file is in the Audio & Subtitles menu, and in ⋯ only once the button has no room',
      (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    final button = find.byKey(const ValueKey('player-audio-subtitles'));
    expect(button, findsOneWidget, reason: 'one audio track and no subtitles: loading a file is still a choice');
    await tester.tap(button);
    await _settle(tester, frames: 3);
    expect(find.text('Load subtitle file…'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await _settle(tester, frames: 3);
    await _openSheet(tester);
    expect(find.byKey(const ValueKey('player-sheet-load-subtitles')), findsNothing, reason: 'the bar has it');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);

    // A narrow portrait phone has no room for the button: the sheet takes its choices.
    tester.view.physicalSize = const Size(320, 640);
    await _settle(tester);
    expect(button, findsNothing);
    await _openSheet(tester);
    expect(find.byKey(const ValueKey('player-sheet-load-subtitles')), findsOneWidget);
    expect(find.byKey(const ValueKey('player-sheet-subtitles')), findsOneWidget);
    expect(find.byKey(const ValueKey('player-sheet-audio-track')), findsNothing, reason: 'a single audio track');
    await h.engine.dispose();
  });

  testWidgets('the ⋯ sheet is one of the player sheets: the Settings shortcut from it swaps it, never stacks', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _openSheet(tester);
    expect(find.text('Options'), findsOneWidget);
    Future<void> settingsShortcut() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
    }

    await settingsShortcut();
    expect(find.text('Options'), findsNothing);
    expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
    expect(find.byType(DovoSheetHeader), findsOneWidget);
    await settingsShortcut();
    expect(find.byType(DovoSheetHeader), findsNothing);
    await h.engine.dispose();
  });

  testWidgets('the ⋯ sheet follows the player while open', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _openSheet(tester);
    final loop = find.byKey(const ValueKey('player-sheet-loop'));
    await tester.ensureVisible(loop);
    await _settle(tester, frames: 3);
    expect(find.byKey(const ValueKey('player-sheet-ab-status')), findsNothing);
    await _container(tester).read(playerControllerProvider.notifier).setAbLoop(const Duration(seconds: 5), null);
    await _settle(tester, frames: 2);
    expect(find.byKey(const ValueKey('player-sheet-ab-status')), findsOneWidget, reason: 'live, no reopen');
    await h.engine.dispose();
  });

  testWidgets('frame step keys step while paused', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await tester.sendKeyEvent(LogicalKeyboardKey.period);
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1, milliseconds: 40));
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await _settle(tester);
    expect(_container(tester).read(playerControllerProvider).position, const Duration(minutes: 1));
    await h.engine.dispose();
  });

  testWidgets('multi-touch rolls back staggered brightness, volume (muted) and scrub unconditionally', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);

    // System brightness changed mid-session before any player brightness drag.
    h.port.brightnessValue = 0.72;

    // Staggered touch-down on brightness side (> 10 px), then 2nd finger lands after > 300 ms.
    final b1 = await tester.createGesture(pointer: 31);
    await b1.down(const Offset(150, 300));
    await tester.pump(const Duration(milliseconds: 16));
    await b1.moveBy(const Offset(0, -60));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('player-hud-brightness')), findsOneWidget);
    expect(h.port.brightnessValue, greaterThan(0.72 - 0.5));

    final b2 = await tester.createGesture(pointer: 32);
    await b2.down(const Offset(260, 300));
    await _settle(tester, frames: 3);
    expect(h.port.brightnessValue, closeTo(0.72, 0.001));
    expect(container.read(playerBrightnessProvider), isNull);
    expect(find.byKey(const ValueKey('player-hud-brightness')), findsNothing);
    await b1.up();
    await b2.up();
    await _settle(tester);

    // Staggered touch-down on volume side starting muted -> unmuted during 1-finger drag -> restored on 2nd finger.
    await container.read(playerControllerProvider.notifier).toggleMute();
    await _settle(tester);
    final v1 = await tester.createGesture(pointer: 33);
    await v1.down(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 16));
    await v1.moveBy(const Offset(0, -60));
    await tester.pump(const Duration(milliseconds: 32));
    expect(find.byKey(const ValueKey('player-hud-volume')), findsOneWidget);
    expect(container.read(playerControllerProvider).muted, isFalse);

    final v2 = await tester.createGesture(pointer: 34);
    await v2.down(const Offset(600, 300));
    await _settle(tester, frames: 3);
    expect(container.read(playerControllerProvider).volume, 80);
    expect(container.read(playerControllerProvider).muted, isTrue);
    expect(find.byKey(const ValueKey('player-hud-volume')), findsNothing);
    await v1.up();
    await v2.up();
    await _settle(tester);

    // Staggered touch-down on scrub -> 2nd finger lands -> no seek after lifting.
    final s1 = await tester.createGesture(pointer: 35);
    await s1.down(const Offset(300, 200));
    await tester.pump(const Duration(milliseconds: 16));
    await s1.moveBy(const Offset(80, 0));
    await tester.pump(const Duration(milliseconds: 32));
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsOneWidget);
    final s2 = await tester.createGesture(pointer: 36);
    await s2.down(const Offset(420, 200));
    await _settle(tester, frames: 3);
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsNothing);
    await s1.up();
    await s2.up();
    await _settle(tester);
    expect(container.read(playerControllerProvider).position, const Duration(minutes: 1));
    await h.engine.dispose();
  });

  testWidgets('multi-touch locks out staggered lifts, 3+ fingers and cancel, and unlocks once all lift', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);

    // Three fingers touch and pinch, then lift two sequentially while dragging the last remaining finger.
    final p1 = await tester.createGesture(pointer: 41);
    final p2 = await tester.createGesture(pointer: 42);
    final p3 = await tester.createGesture(pointer: 43);
    await p1.down(const Offset(400, 200));
    await p2.down(const Offset(480, 200));
    await p3.down(const Offset(520, 220));
    await tester.pump(const Duration(milliseconds: 16));
    await p2.moveBy(const Offset(40, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await p3.up();
    await p2.up();
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < 6; i++) {
      await p1.moveBy(const Offset(40, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsNothing);
    expect(container.read(playerControllerProvider).position, const Duration(minutes: 1));
    await p1.up();
    await _settle(tester);

    // Cancel clears the multiTouch state at 0 pointers so the next 1-finger swipe works immediately.
    final c1 = await tester.createGesture(pointer: 44);
    final c2 = await tester.createGesture(pointer: 45);
    await c1.down(const Offset(300, 200));
    await c2.down(const Offset(360, 200));
    await tester.pump(const Duration(milliseconds: 16));
    await c1.cancel();
    await c2.cancel();
    await _settle(tester);

    final after = await tester.startGesture(const Offset(300, 200));
    for (var i = 0; i < 6; i++) {
      await after.moveBy(const Offset(40, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-scrub')), findsOneWidget);
    await after.up();
    await _settle(tester);
    expect(container.read(playerControllerProvider).position, greaterThan(const Duration(minutes: 1)));
    await h.engine.dispose();
  });

  testWidgets('panning while zoomed with minor finger drift or a 3rd finger preserves exact zoom without HUD flicker',
      (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);

    // Slow pinch past 2x, then let HUD linger timer expire.
    await _pinch(tester, spreadTo: 150, over: const Duration(milliseconds: 900));
    await _settle(tester, frames: 60);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    final initialScale = container.read(playerViewProvider).scale;
    expect(initialScale, greaterThan(2.0));
    expect(find.byKey(const ValueKey('player-hud-zoom')), findsNothing);

    // Quick two-finger pan with slight spread drift (< pan distance): scale stays locked, no ZoomHud, no flick-snap.
    final f1 = await tester.createGesture(pointer: 51);
    final f2 = await tester.createGesture(pointer: 52);
    await f1.down(const Offset(360, 200), timeStamp: Duration.zero);
    await f2.down(const Offset(460, 200), timeStamp: Duration.zero);
    await tester.pump();
    for (var i = 1; i <= 4; i++) {
      final stamp = Duration(milliseconds: i * 20);
      await f1.moveBy(const Offset(25, 0), timeStamp: stamp);
      await f2.moveBy(const Offset(23, 0), timeStamp: stamp); // 8px total spread drift across 100px pan
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-zoom')), findsNothing);
    expect(container.read(playerViewProvider).scale, initialScale);
    expect(container.read(playerViewProvider).offset.dx, greaterThan(0));

    // A 3rd finger joins mid-pan and keeps panning: re-anchors cleanly with zero scale change or ZoomHud.
    final f3 = await tester.createGesture(pointer: 53);
    await f3.down(const Offset(520, 260), timeStamp: const Duration(milliseconds: 90));
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 3; i++) {
      final stamp = Duration(milliseconds: 100 + i * 20);
      await f1.moveBy(const Offset(-20, 0), timeStamp: stamp);
      await f2.moveBy(const Offset(-20, 0), timeStamp: stamp);
      await f3.moveBy(const Offset(-20, 0), timeStamp: stamp);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(container.read(playerViewProvider).scale, initialScale);
    expect(find.byKey(const ValueKey('player-hud-zoom')), findsNothing);

    await f1.up(timeStamp: const Duration(milliseconds: 170));
    await f2.up(timeStamp: const Duration(milliseconds: 170));
    await f3.up(timeStamp: const Duration(milliseconds: 170));
    await _settle(tester);
    expect(container.read(playerViewProvider).scale, initialScale);
    await h.engine.dispose();
  });

  testWidgets('intentional pinch while zoomed breaks the dominance latch and scales without jumping', (tester) async {
    final h = await _pump(tester);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);

    await _pinch(tester, spreadTo: 130, over: const Duration(milliseconds: 900));
    final initialScale = container.read(playerViewProvider).scale;
    expect(initialScale, greaterThan(1.5));

    // Deliberate pinch out from 2.0x (pinchPx > panPx and > touchSlop) unlocks zoom smoothly.
    final p1 = await tester.createGesture(pointer: 61);
    final p2 = await tester.createGesture(pointer: 62);
    await p1.down(const Offset(390, 200), timeStamp: Duration.zero);
    await p2.down(const Offset(470, 200), timeStamp: Duration.zero);
    await tester.pump();
    for (var i = 1; i <= 8; i++) {
      final stamp = Duration(milliseconds: i * 80);
      await p1.moveBy(const Offset(-10, 0), timeStamp: stamp);
      await p2.moveBy(const Offset(10, 0), timeStamp: stamp);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await p1.up(timeStamp: const Duration(milliseconds: 700));
    await p2.up(timeStamp: const Duration(milliseconds: 700));
    await _settle(tester);
    expect(container.read(playerViewProvider).scale, greaterThan(initialScale + 0.5));
    await h.engine.dispose();
  });

  testWidgets('mobile right-side swipe drives OS 0-100%, crosses detent into boost >100%, and syncs hardware buttons',
      (tester) async {
    final h = await _pump(tester, supportsSystemVolume: true);
    await _open(tester, h);
    await _hideControls(tester);
    final container = _container(tester);

    // Starts synced with live OS volume (50 %).
    expect(container.read(playerVolumeProvider).volume, closeTo(50.0, 0.5));

    // Swipe up across 100 % detent into boost band.
    final right = await tester.startGesture(const Offset(700, 320));
    for (var i = 0; i < 12; i++) {
      await right.moveBy(const Offset(0, -18));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey('player-hud-volume')), findsOneWidget);
    await right.up();
    await _settle(tester);

    expect(h.port.systemVolumeValue, closeTo(1.0, 0.01));
    expect(container.read(playerVolumeProvider).volume, greaterThan(120));
    expect(container.read(playerControllerProvider).volume, greaterThan(120));

    // Wait past the HUD linger + echo window, then simulate physical Volume Down press.
    await tester.pump(const Duration(milliseconds: 900));
    h.port.systemVolumeStream.add(0.65);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const ValueKey('player-hud-volume')), findsOneWidget);
    expect(find.text('65%'), findsOneWidget);
    expect(container.read(playerVolumeProvider).volume, closeTo(65.0, 0.5));
    expect(container.read(playerControllerProvider).volume, closeTo(100.0, 0.5));

    await tester.pumpWidget(const SizedBox());
    await h.engine.dispose();
  });
}
