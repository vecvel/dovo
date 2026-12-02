import 'dart:async';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/providers.dart';
import 'player_system_port.dart';

/// Maximum boost percentage across every volume surface (scrub, Options, toolbar, shortcuts).
const double playerVolumeMax = 300.0;

/// Boundary between OS hardware media volume (0–100 %) and software boost (101–300 %) on mobile.
const double playerVolumeUnity = 100.0;

/// Unified volume state shared by the scrub gesture, Options sheet, toolbar slider and shortcuts.
@immutable
class PlayerVolumeState {
  const PlayerVolumeState({
    this.volume = playerVolumeUnity,
    this.muted = false,
    this.usesSystemVolume = false,
    this.systemVolume = 1.0,
    this.engineVolume = playerVolumeUnity,
  });

  /// Displayed and editable volume across every surface, 0–300 %.
  final double volume;

  /// Player-only mute state (never zeroes OS media volume on mobile).
  final bool muted;

  /// True on mobile (iOS/Android), where 0–100 % drives OS volume and 101–300 % drives boost.
  final bool usesSystemVolume;

  /// Last known OS media volume (0–1) when [usesSystemVolume] is true.
  final double systemVolume;

  /// Engine gain (100 % for 0–100 % on mobile; 101–300 % when boosted; 0–300 % on desktop).
  final double engineVolume;

  double get effectiveVolume => muted ? 0.0 : volume.clamp(0.0, playerVolumeMax);

  bool get isBoosted => !muted && volume > playerVolumeUnity;

  PlayerVolumeState copyWith({
    double? volume,
    bool? muted,
    bool? usesSystemVolume,
    double? systemVolume,
    double? engineVolume,
  }) {
    return PlayerVolumeState(
      volume: volume ?? this.volume,
      muted: muted ?? this.muted,
      usesSystemVolume: usesSystemVolume ?? this.usesSystemVolume,
      systemVolume: systemVolume ?? this.systemVolume,
      engineVolume: engineVolume ?? this.engineVolume,
    );
  }
}

/// Snapshot captured at the start of a vertical drag so a 2-finger pinch can roll it back cleanly.
@immutable
class PlayerVolumeSnapshot {
  const PlayerVolumeSnapshot({
    required this.volume,
    required this.muted,
    required this.systemVolume,
    required this.engineVolume,
  });

  final double volume;
  final bool muted;
  final double systemVolume;
  final double engineVolume;
}

/// Single source of truth for player volume across mobile (0–100 % OS + 101–300 % native boost)
/// and desktop (0–300 % app-only), with single-slot IPC coalescing and echo suppression.
class PlayerVolumeController extends Notifier<PlayerVolumeState> {
  PlayerVolumeController({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  static const Duration echoIgnoreWindow = Duration(milliseconds: 250);
  static const double _echoEpsilon = 0.08;

  final DateTime Function() _clock;
  late PlayerSystemPort _port;
  late PlaybackEngine _engine;
  late SessionRepository _sessionRepo;
  StreamSubscription<double>? _systemSub;
  final StreamController<double> _externalVolumeEvents = StreamController<double>.broadcast();

  bool _dragging = false;
  bool _osWriteInFlight = false;
  double? _pendingOsWrite;
  double? _lastDispatchedOs;
  double? _lastOsWritten;
  DateTime? _lastOsWriteAt;

  bool _engineWriteInFlight = false;
  double? _pendingEngineWrite;
  bool _pendingPersist = false;
  double? _lastDispatchedEngine;

  /// Fires with the resulting UI volume (0–300) when physical hardware Volume Up/Down buttons
  /// change OS volume externally while the player is active.
  Stream<double> get externalVolumeEvents => _externalVolumeEvents.stream;

  @override
  PlayerVolumeState build() {
    _port = ref.watch(playerSystemPortProvider);
    _engine = ref.watch(playbackEngineProvider);
    _sessionRepo = ref.watch(sessionRepositoryProvider);

    final player = ref.read(playerControllerProvider);
    final usesSystem = _port.supportsSystemVolume;
    final initialEngine = usesSystem
        ? (player.volume > playerVolumeUnity ? player.volume.clamp(playerVolumeUnity, playerVolumeMax) : playerVolumeUnity)
        : player.volume.clamp(0.0, playerVolumeMax);
    _lastDispatchedEngine = initialEngine;
    _lastDispatchedOs = null;

    ref.listen(playerControllerProvider, (prev, next) {
      if (!ref.mounted) return;
      _onPlayerStateChanged(next.volume, next.muted);
    });

    _systemSub?.cancel();
    if (usesSystem) {
      _systemSub = _port.systemVolumes.listen(_onExternalSystemVolume);
      unawaited(refreshSystemVolume());
    }

    ref.onDispose(() {
      _systemSub?.cancel();
      _systemSub = null;
      _externalVolumeEvents.close();
    });

    return PlayerVolumeState(
      volume: initialEngine,
      muted: player.muted,
      usesSystemVolume: usesSystem,
      systemVolume: 1.0,
      engineVolume: initialEngine,
    );
  }

  void _onPlayerStateChanged(double engineVol, bool muted) {
    final clampedEngine = engineVol.clamp(0.0, playerVolumeMax);
    if (!state.usesSystemVolume) {
      if (_dragging || _engineWriteInFlight || _pendingEngineWrite != null) {
        if (muted != state.muted) state = state.copyWith(muted: muted);
        return;
      }
      _lastDispatchedEngine = clampedEngine;
      if ((clampedEngine - state.volume).abs() > 0.05 || muted != state.muted) {
        state = state.copyWith(volume: clampedEngine, engineVolume: clampedEngine, muted: muted);
      }
      return;
    }

    // Mobile: engine only owns the >100 % boost range; 0–100 % is owned by OS volume.
    if (_dragging || _engineWriteInFlight || _pendingEngineWrite != null) {
      if (muted != state.muted) state = state.copyWith(muted: muted);
      return;
    }
    _lastDispatchedEngine = clampedEngine;
    if (clampedEngine > playerVolumeUnity) {
      state = state.copyWith(
        volume: clampedEngine,
        engineVolume: clampedEngine,
        muted: muted,
      );
    } else if (state.engineVolume > playerVolumeUnity) {
      // Engine reset boost back to 100 % (e.g. a new file opened): drop back to live OS level.
      final osLevel = state.systemVolume * playerVolumeUnity;
      state = state.copyWith(
        volume: osLevel,
        engineVolume: playerVolumeUnity,
        muted: muted,
      );
    } else if (muted != state.muted) {
      state = state.copyWith(muted: muted);
    }
  }

  /// Reads the live OS media volume (call on player open and when returning from background).
  Future<void> refreshSystemVolume() async {
    if (!_port.supportsSystemVolume) return;
    final live = await _port.systemVolume();
    if (!ref.mounted || live == null || _dragging || _osWriteInFlight || _pendingOsWrite != null) return;
    final os = live.clamp(0.0, 1.0);
    _lastDispatchedOs = os;
    // Keep any active boost (>100 %) if OS is still pinned at 100 %; otherwise reflect live OS.
    if (state.engineVolume > playerVolumeUnity && os >= 0.99) {
      state = state.copyWith(systemVolume: os);
    } else {
      if (state.engineVolume > playerVolumeUnity) {
        _enqueueEngineWrite(playerVolumeUnity);
      }
      state = state.copyWith(
        systemVolume: os,
        engineVolume: playerVolumeUnity,
        volume: os * playerVolumeUnity,
      );
    }
  }

  void beginDrag() {
    _dragging = true;
  }

  void endDrag() {
    if (!_dragging) return;
    _dragging = false;
    if (!state.usesSystemVolume) {
      unawaited(_sessionRepo.saveGlobalVolume(state.volume));
    }
  }

  PlayerVolumeSnapshot captureSnapshot() => PlayerVolumeSnapshot(
        volume: state.volume,
        muted: state.muted,
        systemVolume: state.systemVolume,
        engineVolume: state.engineVolume,
      );

  /// Restores volume and mute to [snapshot] (used when a 1-finger drag turns into a 2-finger pinch).
  Future<void> restoreSnapshot(PlayerVolumeSnapshot snapshot) async {
    _dragging = false;
    state = state.copyWith(
      volume: snapshot.volume,
      muted: snapshot.muted,
      systemVolume: snapshot.systemVolume,
      engineVolume: snapshot.engineVolume,
    );
    if (state.usesSystemVolume) {
      _enqueueOsWrite(snapshot.systemVolume);
      _enqueueEngineWrite(snapshot.engineVolume);
    } else {
      _enqueueEngineWrite(snapshot.volume, persist: true);
    }
    if (ref.read(playerControllerProvider).muted != snapshot.muted) {
      await _engine.setMuted(snapshot.muted);
    }
  }

  /// Sets unified volume (0–300 %). On mobile, 0–100 % writes OS volume (engine stays at 100 %)
  /// and 101–300 % pins OS volume to 100 % while applying native boost on the engine.
  Future<void> setVolume(double percent, {bool fromDrag = false}) async {
    final clamped = percent.clamp(0.0, playerVolumeMax);
    final shouldUnmute = state.muted && clamped > 0;
    if (shouldUnmute) {
      unawaited(_engine.setMuted(false));
    }

    if (!state.usesSystemVolume) {
      state = state.copyWith(
        volume: clamped,
        engineVolume: clamped,
        muted: shouldUnmute ? false : state.muted,
      );
      _enqueueEngineWrite(clamped, persist: !fromDrag);
      return;
    }

    final double targetOs;
    final double targetEngine;
    if (clamped <= playerVolumeUnity) {
      targetOs = clamped / playerVolumeUnity;
      targetEngine = playerVolumeUnity;
    } else {
      targetOs = 1.0;
      targetEngine = clamped;
    }

    state = state.copyWith(
      volume: clamped,
      systemVolume: targetOs,
      engineVolume: targetEngine,
      muted: shouldUnmute ? false : state.muted,
    );

    if (_lastDispatchedOs == null || (targetOs - _lastDispatchedOs!).abs() > 0.0005) {
      _enqueueOsWrite(targetOs);
    }
    if (_lastDispatchedEngine == null || (targetEngine - _lastDispatchedEngine!).abs() > 0.05) {
      _enqueueEngineWrite(targetEngine);
    }
  }

  Future<void> setVolumeDelta(double delta) => setVolume(state.volume + delta);

  /// Player-only mute toggle: never modifies OS media volume on mobile.
  Future<void> toggleMute() async {
    final nextMuted = !state.muted;
    state = state.copyWith(muted: nextMuted);
    await _engine.setMuted(nextMuted);
  }

  void _onExternalSystemVolume(double raw) {
    if (!ref.mounted || !state.usesSystemVolume) return;
    final os = raw.clamp(0.0, 1.0);
    if (_dragging || _osWriteInFlight || _pendingOsWrite != null) return;
    if (_lastOsWriteAt != null &&
        _clock().difference(_lastOsWriteAt!) < echoIgnoreWindow &&
        _lastOsWritten != null &&
        (os - _lastOsWritten!).abs() <= _echoEpsilon) {
      return;
    }

    _lastDispatchedOs = os;
    // Hardware Volume Down while boosted immediately drops boost back to 100 % so volume responds
    // predictably and UI never gets stuck showing >100 % over a lowered OS level.
    if (state.engineVolume > playerVolumeUnity && os < 0.99) {
      _enqueueEngineWrite(playerVolumeUnity);
      final uiVol = os * playerVolumeUnity;
      state = state.copyWith(
        systemVolume: os,
        engineVolume: playerVolumeUnity,
        volume: uiVol,
      );
      _externalVolumeEvents.add(uiVol);
      return;
    }

    if (state.engineVolume > playerVolumeUnity && os >= 0.99) {
      state = state.copyWith(systemVolume: os);
      _externalVolumeEvents.add(state.engineVolume);
      return;
    }

    final shouldUnmute = state.muted && os > state.systemVolume + 0.005;
    if (shouldUnmute) {
      unawaited(_engine.setMuted(false));
    }
    final uiVol = os * playerVolumeUnity;
    state = state.copyWith(
      systemVolume: os,
      engineVolume: playerVolumeUnity,
      volume: uiVol,
      muted: shouldUnmute ? false : state.muted,
    );
    _externalVolumeEvents.add(uiVol);
  }

  void _enqueueOsWrite(double value) {
    _pendingOsWrite = value.clamp(0.0, 1.0);
    if (_osWriteInFlight) return;
    unawaited(_flushOsWrites());
  }

  Future<void> _flushOsWrites() async {
    _osWriteInFlight = true;
    try {
      while (_pendingOsWrite != null) {
        final next = _pendingOsWrite!;
        _pendingOsWrite = null;
        _lastDispatchedOs = next;
        _lastOsWritten = next;
        _lastOsWriteAt = _clock();
        try {
          await _port.setSystemVolume(next);
        } catch (_) {
          // Best-effort OS call: never break the coalescer loop.
        }
        _lastOsWriteAt = _clock();
      }
    } finally {
      _osWriteInFlight = false;
    }
  }

  void _enqueueEngineWrite(double value, {bool persist = false}) {
    _pendingEngineWrite = value.clamp(0.0, playerVolumeMax);
    _pendingPersist = _pendingPersist || persist;
    if (_engineWriteInFlight) return;
    unawaited(_flushEngineWrites());
  }

  Future<void> _flushEngineWrites() async {
    _engineWriteInFlight = true;
    try {
      while (_pendingEngineWrite != null) {
        final next = _pendingEngineWrite!;
        final persist = _pendingPersist;
        _pendingEngineWrite = null;
        _pendingPersist = false;
        _lastDispatchedEngine = next;
        try {
          await _engine.setVolume(next);
          if (persist && !state.usesSystemVolume) {
            await _sessionRepo.saveGlobalVolume(next);
          }
        } catch (_) {
          // Best-effort engine call: never stall subsequent writes.
        }
      }
    } finally {
      _engineWriteInFlight = false;
    }
  }
}

final playerVolumeProvider = NotifierProvider<PlayerVolumeController, PlayerVolumeState>(
  PlayerVolumeController.new,
);
