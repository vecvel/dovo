import 'dart:async';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_features/src/controllers/providers.dart';
import 'package:dovo_features/src/player/player_gesture_surface.dart';
import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_features/src/player/player_volume_controller.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSystemPort implements PlayerSystemPort {
  _TestSystemPort({
    required this.supportsSystemVolume,
    this.osVolume = 0.5,
    this.gateOsWrite,
  });

  @override
  bool get supportsBrightness => false;

  @override
  bool get supportsBackgroundAudio => supportsSystemVolume;

  @override
  final bool supportsSystemVolume;

  double osVolume;
  final List<double> osWrites = [];
  Completer<void>? gateOsWrite;
  final StreamController<double> _osStream = StreamController<double>.broadcast();

  void emitExternalOsVolume(double value) {
    osVolume = value;
    _osStream.add(value);
  }

  @override
  Future<double?> brightness() async => null;

  @override
  Future<void> setBrightness(double value) async {}

  @override
  Future<double?> systemVolume() async => supportsSystemVolume ? osVolume : null;

  @override
  Future<void> setSystemVolume(double value) async {
    osWrites.add(value);
    if (gateOsWrite != null && !gateOsWrite!.isCompleted) {
      await gateOsWrite!.future;
    }
    osVolume = value;
  }

  @override
  Stream<double> get systemVolumes => _osStream.stream;

  @override
  Future<void> activate() async {}

  @override
  Future<void> deactivate() async {}

  @override
  Future<void> updateNowPlaying(NowPlayingInfo info) async {}

  @override
  Stream<RemoteCommand> get commands => const Stream.empty();

  Future<void> dispose() => _osStream.close();
}

class _TrackingEngine extends FakePlaybackEngine {
  final List<double> volumeCalls = [];
  final List<bool> muteCalls = [];

  @override
  Future<void> setVolume(double percent) async {
    volumeCalls.add(percent);
    await super.setVolume(percent);
  }

  @override
  Future<void> setMuted(bool muted) async {
    muteCalls.add(muted);
    await super.setMuted(muted);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(ProviderContainer, _TrackingEngine, _TestSystemPort, SessionRepository)> makeEnv({
    required bool mobile,
    double initialOs = 0.5,
    double savedGlobalVolume = 80,
    DateTime Function()? clock,
    Completer<void>? gateOsWrite,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final sessionRepo = SessionRepository(prefs);
    await sessionRepo.saveGlobalVolume(savedGlobalVolume);
    final engine = _TrackingEngine();
    final port = _TestSystemPort(
      supportsSystemVolume: mobile,
      osVolume: initialOs,
      gateOsWrite: gateOsWrite,
    );
    final container = ProviderContainer(
      overrides: [
        sessionRepositoryProvider.overrideWithValue(sessionRepo),
        playbackEngineProvider.overrideWithValue(engine),
        playerSystemPortProvider.overrideWithValue(port),
        if (clock != null)
          playerVolumeProvider.overrideWith(() => PlayerVolumeController(clock: clock)),
      ],
    );
    container.read(playerVolumeProvider);
    await Future<void>.delayed(Duration.zero);
    return (container, engine, port, sessionRepo);
  }

  group('PlayerVolumeController (mobile: 0-100% OS, 101-300% native boost)', () {
    test('loads live OS volume without applying saved global volume to engine', () async {
      final (container, engine, port, _) = await makeEnv(
        mobile: true,
        initialOs: 0.42,
        savedGlobalVolume: 250,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      final st = container.read(playerVolumeProvider);
      expect(st.usesSystemVolume, isTrue);
      expect(st.volume, closeTo(42.0, 0.01));
      expect(st.engineVolume, 100.0);
      // Mobile never blasts saved boost onto engine on startup.
      expect(engine.volumeCalls.last, 100.0);
    });

    test('0-100% writes OS volume only (engine stays at 100%); >100% pins OS=1.0 and boosts engine', () async {
      final (container, engine, port, _) = await makeEnv(mobile: true, initialOs: 0.4);
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      engine.volumeCalls.clear();
      port.osWrites.clear();

      final ctrl = container.read(playerVolumeProvider.notifier);
      await ctrl.setVolume(75);
      await Future<void>.delayed(Duration.zero);

      expect(port.osWrites, [0.75]);
      expect(engine.volumeCalls, isEmpty, reason: 'engine is already at unity 100%');
      expect(container.read(playerVolumeProvider).volume, 75.0);

      // Crossing into Boost pins OS to 1.0 and raises native engine gain.
      await ctrl.setVolume(215);
      await Future<void>.delayed(Duration.zero);

      expect(port.osWrites.last, 1.0);
      expect(engine.volumeCalls.last, 215.0);
      expect(container.read(playerVolumeProvider).isBoosted, isTrue);
      expect(container.read(playerVolumeProvider).volume, 215.0);

      // Dragging further inside Boost writes engine only (OS already at 1.0).
      port.osWrites.clear();
      await ctrl.setVolume(280);
      await Future<void>.delayed(Duration.zero);

      expect(port.osWrites, isEmpty);
      expect(engine.volumeCalls.last, 280.0);
    });

    test('toggleMute mutes engine only without touching OS volume', () async {
      final (container, engine, port, _) = await makeEnv(mobile: true, initialOs: 0.6);
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      port.osWrites.clear();
      final ctrl = container.read(playerVolumeProvider.notifier);
      await ctrl.toggleMute();

      expect(container.read(playerVolumeProvider).muted, isTrue);
      expect(engine.muteCalls.last, isTrue);
      expect(port.osWrites, isEmpty);
      expect(port.osVolume, 0.6);
    });

    test('single-slot coalescer collapses rapid drag writes without queueing backlog', () async {
      final gate = Completer<void>();
      final (container, engine, port, _) = await makeEnv(
        mobile: true,
        initialOs: 0.2,
        gateOsWrite: gate,
      );
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      final ctrl = container.read(playerVolumeProvider.notifier);
      ctrl.beginDrag();
      for (var i = 21; i <= 90; i++) {
        unawaited(ctrl.setVolume(i.toDouble(), fromDrag: true));
      }
      // Only the first write is in flight while the gate is held.
      expect(port.osWrites, [0.21]);
      expect(container.read(playerVolumeProvider).volume, 90.0);

      gate.complete();
      await Future<void>.delayed(Duration.zero);
      ctrl.endDrag();

      // 70 frames collapsed cleanly into 2 OS IPC calls (first + latest).
      expect(port.osWrites, [0.21, 0.90]);
    });

    test('echo suppression ignores own OS callback, hardware Volume Down resets active boost', () async {
      var now = DateTime(2026, 11, 30, 10, 0, 0);
      final (container, engine, port, _) = await makeEnv(
        mobile: true,
        initialOs: 0.5,
        clock: () => now,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      final externalEvents = <double>[];
      final ctrl = container.read(playerVolumeProvider.notifier);
      final sub = ctrl.externalVolumeEvents.listen(externalEvents.add);
      addTearDown(sub.cancel);

      // Programmatic write -> immediate quantized echo within 250ms is ignored.
      await ctrl.setVolume(60);
      await Future<void>.delayed(Duration.zero);
      port.emitExternalOsVolume(0.625);
      await Future<void>.delayed(Duration.zero);
      expect(externalEvents, isEmpty);
      expect(container.read(playerVolumeProvider).volume, 60.0);

      // Boost to 210 %, advance clock past echo window, then press physical Volume Down.
      await ctrl.setVolume(210);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(playerVolumeProvider).volume, 210.0);

      now = now.add(const Duration(milliseconds: 500));
      port.emitExternalOsVolume(0.88);
      await Future<void>.delayed(Duration.zero);

      expect(container.read(playerVolumeProvider).volume, closeTo(88.0, 0.01));
      expect(container.read(playerVolumeProvider).engineVolume, 100.0);
      expect(engine.volumeCalls.last, 100.0);
      expect(externalEvents, [closeTo(88.0, 0.01)]);
    });

    test('restoreSnapshot rolls back OS volume, engine boost, and mute state', () async {
      final (container, engine, port, _) = await makeEnv(mobile: true, initialOs: 0.4);
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      final ctrl = container.read(playerVolumeProvider.notifier);
      await ctrl.toggleMute();
      ctrl.beginDrag();
      final snap = ctrl.captureSnapshot();

      await ctrl.setVolume(220, fromDrag: true);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(playerVolumeProvider).volume, 220.0);
      expect(container.read(playerVolumeProvider).muted, isFalse);

      await ctrl.restoreSnapshot(snap);
      await Future<void>.delayed(Duration.zero);

      expect(container.read(playerVolumeProvider).volume, closeTo(40.0, 0.01));
      expect(container.read(playerVolumeProvider).muted, isTrue);
      expect(port.osVolume, closeTo(0.4, 0.001));
      expect(engine.volumeCalls.last, 100.0);
    });
  });

  group('PlayerVolumeController (desktop: app-only 0-300%)', () {
    test('routes full 0-300% to engine and persists global volume', () async {
      final (container, engine, port, repo) = await makeEnv(
        mobile: false,
        savedGlobalVolume: 80,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
        await port.dispose();
      });

      expect(container.read(playerVolumeProvider).volume, 80.0);
      await container.read(playerVolumeProvider.notifier).setVolume(175);
      await Future<void>.delayed(Duration.zero);

      expect(port.osWrites, isEmpty);
      expect(engine.volumeCalls.last, 175.0);
      expect(repo.getGlobalVolume(), 175.0);
    });
  });

  group('Piecewise scrub track with 100% detent', () {
    test('pauses at 100% across detentPx and reaches 300% smoothly', () {
      const base = 180.0;
      const boost = 180.0;
      const detent = playerVolumeDetentPx;

      final start50 = volumeScrubTrackPosition(volumePercent: 50, travelBase: base, travelBoost: boost);
      expect(start50, closeTo(90.0, 0.01));

      // Reaching 100% enters detent plateau; dragging +10px stays pinned at 100%.
      final atEdge = volumeFromScrubTrackPosition(position: base + 10, travelBase: base, travelBoost: boost);
      expect(atEdge.percent, 100.0);
      expect(atEdge.inDetent, isTrue);

      // Pushing past the detent enters Boost cleanly up to 300%.
      final midBoost = volumeFromScrubTrackPosition(
        position: base + detent + boost / 2,
        travelBase: base,
        travelBoost: boost,
      );
      expect(midBoost.percent, closeTo(200.0, 0.01));
      expect(midBoost.inDetent, isFalse);

      final maxBoost = volumeFromScrubTrackPosition(
        position: base + detent + boost + 50,
        travelBase: base,
        travelBoost: boost,
      );
      expect(maxBoost.percent, 300.0);
    });
  });

  group('ChannelPlayerSystemPort system volume channel', () {
    test('forwards getSystemVolume, setSystemVolume, and incoming systemVolumeChanged', () async {
      const channel = MethodChannel('dovo/test_player_system_vol');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          calls.add(call);
          if (call.method == 'getSystemVolume') return 0.65;
          return null;
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      });

      final port = ChannelPlayerSystemPort(channel: channel);
      expect(await port.systemVolume(), 0.65);

      await port.setSystemVolume(0.8);
      expect(calls.last.method, 'setSystemVolume');
      expect((calls.last.arguments as Map)['value'], 0.8);

      final received = <double>[];
      final sub = port.systemVolumes.listen(received.add);
      addTearDown(sub.cancel);

      const codec = StandardMethodCodec();
      final data = codec.encodeMethodCall(const MethodCall('systemVolumeChanged', {'value': 0.35}));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(channel.name, data, (_) {});
      await Future<void>.delayed(Duration.zero);

      expect(received, [0.35]);
    });
  });
}
