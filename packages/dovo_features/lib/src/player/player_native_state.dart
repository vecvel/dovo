// OWNER: HYB-03
//
// What the player UI needs from the iOS hybrid engine beyond PlayerState: which engine plays the
// file (AVPlayer or libmpv), whether Picture in Picture can start or is on, and whether the video
// plays on an AirPlay device. The top bar's PiP and AirPlay buttons, the viewport's "Playing on …"
// state and the background rules of the player screen read it.

import 'dart:async';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/providers.dart';

/// The engine-side state of the player (iOS hybrid player): see the file comment.
@immutable
class PlayerNativeState {
  const PlayerNativeState({
    this.engineKind = PlaybackEngineKind.mpv,
    this.pipPossible = false,
    this.pipActive = false,
    this.airPlayActive = false,
    this.airPlayRouteName,
  });

  /// The parts of [snapshot] this state carries.
  factory PlayerNativeState.of(PlayerSnapshot snapshot) => PlayerNativeState(
        engineKind: snapshot.engineKind,
        pipPossible: snapshot.pipPossible,
        pipActive: snapshot.pipActive,
        airPlayActive: snapshot.airPlayActive,
        airPlayRouteName: snapshot.airPlayActive ? snapshot.airPlayRouteName : null,
      );

  final PlaybackEngineKind engineKind;
  final bool pipPossible;
  final bool pipActive;
  final bool airPlayActive;
  final String? airPlayRouteName;

  bool get onAvPlayer => engineKind == PlaybackEngineKind.avPlayer;

  /// Whether the top bar offers the Picture in Picture button (start, or stop while on).
  bool get offersPip => onAvPlayer && (pipPossible || pipActive);

  /// Whether the picture plays somewhere else (an AirPlay device or the PiP window), so the
  /// viewport says where instead of showing an empty layer.
  bool get playsElsewhere => onAvPlayer && (airPlayActive || pipActive);

  @override
  bool operator ==(Object other) =>
      other is PlayerNativeState &&
      other.engineKind == engineKind &&
      other.pipPossible == pipPossible &&
      other.pipActive == pipActive &&
      other.airPlayActive == airPlayActive &&
      other.airPlayRouteName == airPlayRouteName;

  @override
  int get hashCode => Object.hash(engineKind, pipPossible, pipActive, airPlayActive, airPlayRouteName);

  // No route name here: rule 30 keeps device names out of logs.
  @override
  String toString() => 'PlayerNativeState(${engineKind.name}, pip: $pipPossible/$pipActive, airPlay: $airPlayActive)';
}

/// Follows the engine's snapshots and keeps only the [PlayerNativeState] part, so the widgets that
/// read it rebuild only when it changes (not on every position tick).
class PlayerNativeStateNotifier extends Notifier<PlayerNativeState> {
  PlayerNativeStateNotifier([this._overrideEngine]);

  final PlaybackEngine? _overrideEngine;
  StreamSubscription<PlayerSnapshot>? _sub;

  @override
  PlayerNativeState build() {
    final PlaybackEngine engine = _overrideEngine ?? ref.watch(playbackEngineProvider);
    unawaited(_sub?.cancel());
    _sub = engine.snapshots.listen((snapshot) {
      final next = PlayerNativeState.of(snapshot);
      if (ref.mounted && next != state) state = next;
    });
    ref.onDispose(() {
      unawaited(_sub?.cancel());
      _sub = null;
    });
    return _initial(engine);
  }

  // Before the first snapshot: the engine's video handle tells which engine has the file.
  static PlayerNativeState _initial(PlaybackEngine engine) => engine.videoController is AvVideoHandle
      ? const PlayerNativeState(engineKind: PlaybackEngineKind.avPlayer)
      : const PlayerNativeState();
}

final playerNativeStateProvider = NotifierProvider<PlayerNativeStateNotifier, PlayerNativeState>(
  PlayerNativeStateNotifier.new,
);

/// How long the player screen waits, after the app went to the background while AVPlayer played
/// with automatic Picture in Picture, before it pauses because PiP did not start and "Play in
/// background" is off. Shorter than the native player's own wait (1 s) before it lets the layer
/// go and plays the sound on, so a pause comes first.
const Duration playerAutoPipGrace = Duration(milliseconds: 500);

/// Whether the player shows the hybrid engine's native controls (Picture in Picture, the AVPlayer
/// AirPlay button, the automatic PiP switch): iOS only. Tests override it.
final playerNativeControlsProvider = Provider<bool>(
  (ref) => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS,
);
