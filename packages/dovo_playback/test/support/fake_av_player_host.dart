import 'dart:async';

import 'package:dovo_playback/src/platform/pigeon/avplayer_api.g.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter/foundation.dart';

/// An [AvPlayerHost] that records every call and lets a test push native states.
final class FakeAvPlayerHost implements AvPlayerHost {
  FakeAvPlayerHost({this.playable = true});

  /// What [canPlay] answers.
  bool playable;

  final List<String> calls = [];
  final List<String> canPlayUrls = [];

  /// When set, [canPlay] waits for it (an AVFoundation probe still running).
  Completer<void>? canPlayGate;

  /// When set, [open] waits for it (native reader / container open still running).
  Completer<void>? openGate;
  final List<AvOpenRequest> opened = [];
  final StreamController<AvStateMsg> _states = StreamController<AvStateMsg>.broadcast();
  final StreamController<int> _pipRestores = StreamController<int>.broadcast();
  int _nextId = 7;
  int? lastId;

  /// The rate the native player reports (as AvPlayerSession does: the rate asked for, not 0 while
  /// paused), from the open request or setRate unless a push names one.
  double rate = 1.0;

  /// When set, setRate waits for it (the call still on its way to the native player).
  Completer<void>? setRateGate;

  /// When set, seek waits for it.
  Completer<void>? seekGate;

  @override
  Stream<AvStateMsg> get states => _states.stream;

  @override
  Stream<int> get pipRestores => _pipRestores.stream;

  void pushRestorePip([int? playerId]) {
    _pipRestores.add(playerId ?? lastId!);
  }

  /// Pushes a native state for the last created player and lets listeners run.
  Future<void> push({
    String status = 'playing',
    int positionMs = 0,
    int durationMs = 600000,
    int bufferedMs = 0,
    bool muted = false,
    int width = 1920,
    int height = 1080,
    bool pipPossible = false,
    bool pipActive = false,
    bool external = false,
    String? routeName,
    List<AvTrackMsg> tracks = const [],
    String? errorCode,
    String? errorMessage,
    int? playerId,
    double? rate,
    List<AvChapterMsg>? chapters,
  }) async {
    _states.add(AvStateMsg(
      playerId: playerId ?? lastId!,
      status: status,
      positionMs: positionMs,
      durationMs: durationMs,
      bufferedMs: bufferedMs,
      rate: rate ?? this.rate,
      volume: 1.0,
      muted: muted,
      width: width,
      height: height,
      isLive: false,
      pipPossible: pipPossible,
      pipActive: pipActive,
      externalPlaybackActive: external,
      externalRouteName: routeName,
      tracks: tracks,
      errorCode: errorCode,
      errorMessage: errorMessage,
      chapters: chapters,
    ));
    await pumpEvents();
  }

  @override
  Future<AvCanPlayResult> canPlay(String url, {bool nativeFallback = false}) async {
    canPlayUrls.add(url);
    final gate = canPlayGate;
    if (gate != null) await gate.future;
    return AvCanPlayResult(playable: playable, hasVideo: true, hasAudio: true);
  }

  @override
  Future<int> create() async {
    calls.add('create');
    return lastId = _nextId++;
  }

  @override
  Future<void> open(int playerId, AvOpenRequest request) async {
    calls.add('open');
    opened.add(request);
    rate = request.rate;
    final gate = openGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> play(int playerId) async => calls.add('play');
  @override
  Future<void> pause(int playerId) async => calls.add('pause');
  @override
  Future<void> seek(int playerId, int positionMs, bool exact) async {
    calls.add('seek:$positionMs:$exact');
    final gate = seekGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> setRate(int playerId, double rate) async {
    calls.add('rate:$rate');
    final gate = setRateGate;
    if (gate != null) await gate.future;
    this.rate = rate;
  }
  @override
  Future<void> setVolume(int playerId, double volume) async => calls.add('volume:$volume');
  @override
  Future<void> setMuted(int playerId, bool muted) async => calls.add('muted:$muted');
  @override
  Future<void> setGravity(int playerId, String gravity) async => calls.add('gravity:$gravity');
  @override
  Future<void> selectTrack(int playerId, String kind, String? trackId) async => calls.add('track:$kind:$trackId');
  @override
  Future<void> stepFrames(int playerId, int count) async => calls.add('step:$count');
  @override
  Future<Uint8List?> snapshot(int playerId) async => Uint8List.fromList([1, 2, 3]);
  @override
  Future<bool> isPipSupported() async => true;
  @override
  Future<void> startPip(int playerId) async => calls.add('startPip');
  @override
  Future<void> stopPip(int playerId) async => calls.add('stopPip');
  @override
  Future<void> setAutoPip(int playerId, bool enabled) async => calls.add('autoPip:$enabled');
  @override
  Future<void> setAllowsExternalPlayback(int playerId, bool allowed) async => calls.add('external:$allowed');
  @override
  Future<void> stop(int playerId) async => calls.add('stop');
  @override
  Future<void> dispose(int playerId) async => calls.add('dispose:$playerId');

  @override
  Future<void> setAudioDelay(int playerId, int delayMs) async => calls.add('audioDelay:$playerId:$delayMs');

  @override
  Future<void> setSubtitleDelay(int playerId, int delayMs) async => calls.add('subtitleDelay:$playerId:$delayMs');

  @override
  Future<void> setAudioFilter(int playerId, AvAudioFilterMsg filter) async => calls.add('audioFilter:$playerId');

  @override
  Future<void> setVideoAdjust(int playerId, AvVideoAdjustMsg adjust) async => calls.add('videoAdjust:$playerId');

  @override
  Future<void> setDeinterlace(int playerId, bool on) async => calls.add('deinterlace:$playerId:$on');

  @override
  Future<void> setSecondarySubtitle(int playerId, String? trackId) async =>
      calls.add('secondarySubtitle:$playerId:$trackId');

  @override
  Future<void> setSubtitleStyle(int playerId, AvSubtitleStyleMsg style) async => calls.add('subtitleStyle:$playerId');

  @override
  Future<bool> addSubtitleFile(int playerId, String path) async {
    calls.add('addSubtitleFile:$playerId');
    return true;
  }
}

/// Lets queued microtasks and zero-delay timers run.
Future<void> pumpEvents() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

AvTrackMsg avTrack(String id, String kind, {bool selected = false, String? language}) =>
    AvTrackMsg(id: id, kind: kind, selected: selected, language: language);
