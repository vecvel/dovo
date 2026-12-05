import 'dart:async';

import 'platform/pigeon/avplayer_api.g.dart';
import 'package:dovo_data/domain.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'engine_route.dart';
import 'playback_engine.dart';

/// The native side of [AvPlayerEngine]: `AvPlayerHostApi` plus the `AvPlayerFlutterApi` state
/// pushes. [PigeonAvPlayerHost] is the real one; tests use a fake.
abstract interface class AvPlayerHost {
  /// Every native player's state pushes ([AvStateMsg.playerId] tells them apart).
  Stream<AvStateMsg> get states;

  /// PiP restore requests ([playerId] asked to bring its Flutter player UI back).
  Stream<int> get pipRestores;

  /// With [nativeFallback], an MP4 / MOV AVFoundation refuses gets the native engine's answer.
  Future<AvCanPlayResult> canPlay(String url, {bool nativeFallback = false});
  Future<int> create();
  Future<void> open(int playerId, AvOpenRequest request);
  Future<void> play(int playerId);
  Future<void> pause(int playerId);
  Future<void> seek(int playerId, int positionMs, bool exact);
  Future<void> setRate(int playerId, double rate);
  Future<void> setVolume(int playerId, double volume);
  Future<void> setMuted(int playerId, bool muted);
  Future<void> setGravity(int playerId, String gravity);
  Future<void> selectTrack(int playerId, String kind, String? trackId);
  Future<void> stepFrames(int playerId, int count);
  Future<Uint8List?> snapshot(int playerId);
  Future<bool> isPipSupported();
  Future<void> startPip(int playerId);
  Future<void> stopPip(int playerId);
  Future<void> setAutoPip(int playerId, bool enabled);
  Future<void> setAllowsExternalPlayback(int playerId, bool allowed);
  Future<void> stop(int playerId);
  Future<void> dispose(int playerId);

  // Native engine only (see [AvPlayerEngine.forceNative]).
  Future<void> setAudioDelay(int playerId, int delayMs);
  Future<void> setSubtitleDelay(int playerId, int delayMs);
  Future<void> setAudioFilter(int playerId, AvAudioFilterMsg filter);
  Future<void> setVideoAdjust(int playerId, AvVideoAdjustMsg adjust);
  Future<void> setDeinterlace(int playerId, bool on);
  Future<void> setSecondarySubtitle(int playerId, String? trackId);
  Future<void> setSubtitleStyle(int playerId, AvSubtitleStyleMsg style);
  Future<bool> addSubtitleFile(int playerId, String path);
}

/// [AvPlayerHost] over the generated Pigeon API. One per app ([instance]): the state channel has a
/// single handler, which fans out to every engine through [states].
final class PigeonAvPlayerHost implements AvPlayerHost, AvPlayerFlutterApi {
  PigeonAvPlayerHost({BinaryMessenger? binaryMessenger})
      : _messenger = binaryMessenger,
        _api = AvPlayerHostApi(binaryMessenger: binaryMessenger);

  static final PigeonAvPlayerHost instance = PigeonAvPlayerHost();

  final BinaryMessenger? _messenger;
  final AvPlayerHostApi _api;
  final StreamController<AvStateMsg> _states = StreamController<AvStateMsg>.broadcast();
  final StreamController<int> _pipRestores = StreamController<int>.broadcast();
  bool _listening = false;

  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    AvPlayerFlutterApi.setUp(this, binaryMessenger: _messenger);
  }

  @override
  Stream<AvStateMsg> get states {
    _ensureListening();
    return _states.stream;
  }

  @override
  Stream<int> get pipRestores {
    _ensureListening();
    return _pipRestores.stream;
  }

  @override
  void onState(AvStateMsg state) => _states.add(state);

  @override
  void onRestorePip(int playerId) => _pipRestores.add(playerId);

  final Map<String, void Function(double fraction)> _rewrapProgress = {};

  @override
  void onRewrapProgress(String jobId, double fraction) => _rewrapProgress[jobId]?.call(fraction);

  /// Whether the native engine can rewrap [path] (a local MKV / WebM) to MP4.
  Future<bool> canRewrap(String path) => _api.canRewrap(path);

  /// Rewraps [request] natively, reporting progress to [onProgress].
  Future<RewrapResult> rewrap(RewrapRequest request, {void Function(double fraction)? onProgress}) async {
    states; // makes sure the flutter API (progress) is listening
    if (onProgress != null) _rewrapProgress[request.jobId] = onProgress;
    try {
      return await _api.rewrap(request);
    } finally {
      _rewrapProgress.remove(request.jobId);
    }
  }

  Future<void> cancelRewrap(String jobId) => _api.cancelRewrap(jobId);

  @override
  Future<AvCanPlayResult> canPlay(String url, {bool nativeFallback = false}) => _api.canPlay(url, nativeFallback);
  @override
  Future<int> create() => _api.create();
  @override
  Future<void> open(int playerId, AvOpenRequest request) => _api.open(playerId, request);
  @override
  Future<void> play(int playerId) => _api.play(playerId);
  @override
  Future<void> pause(int playerId) => _api.pause(playerId);
  @override
  Future<void> seek(int playerId, int positionMs, bool exact) => _api.seek(playerId, positionMs, exact);
  @override
  Future<void> setRate(int playerId, double rate) => _api.setRate(playerId, rate);
  @override
  Future<void> setVolume(int playerId, double volume) => _api.setVolume(playerId, volume);
  @override
  Future<void> setMuted(int playerId, bool muted) => _api.setMuted(playerId, muted);
  @override
  Future<void> setGravity(int playerId, String gravity) => _api.setGravity(playerId, gravity);
  @override
  Future<void> selectTrack(int playerId, String kind, String? trackId) => _api.selectTrack(playerId, kind, trackId);
  @override
  Future<void> stepFrames(int playerId, int count) => _api.stepFrames(playerId, count);
  @override
  Future<Uint8List?> snapshot(int playerId) => _api.snapshot(playerId);
  @override
  Future<bool> isPipSupported() => _api.isPipSupported();
  @override
  Future<void> startPip(int playerId) => _api.startPip(playerId);
  @override
  Future<void> stopPip(int playerId) => _api.stopPip(playerId);
  @override
  Future<void> setAutoPip(int playerId, bool enabled) => _api.setAutoPip(playerId, enabled);
  @override
  Future<void> setAllowsExternalPlayback(int playerId, bool allowed) => _api.setAllowsExternalPlayback(playerId, allowed);
  @override
  Future<void> stop(int playerId) => _api.stop(playerId);
  @override
  Future<void> dispose(int playerId) => _api.dispose(playerId);

  @override
  Future<void> setAudioDelay(int playerId, int delayMs) => _api.setAudioDelay(playerId, delayMs);

  @override
  Future<void> setSubtitleDelay(int playerId, int delayMs) => _api.setSubtitleDelay(playerId, delayMs);

  @override
  Future<void> setAudioFilter(int playerId, AvAudioFilterMsg filter) => _api.setAudioFilter(playerId, filter);

  @override
  Future<void> setVideoAdjust(int playerId, AvVideoAdjustMsg adjust) => _api.setVideoAdjust(playerId, adjust);

  @override
  Future<void> setDeinterlace(int playerId, bool on) => _api.setDeinterlace(playerId, on);

  @override
  Future<void> setSecondarySubtitle(int playerId, String? trackId) => _api.setSecondarySubtitle(playerId, trackId);

  @override
  Future<void> setSubtitleStyle(int playerId, AvSubtitleStyleMsg style) => _api.setSubtitleStyle(playerId, style);

  @override
  Future<bool> addSubtitleFile(int playerId, String path) => _api.addSubtitleFile(playerId, path);

  /// A thumbnail of any video the native readers know (no player needed).
  Future<bool> grabFrame(String path, int maxPixels, String outputPath) =>
      _api.grabFrame(path, maxPixels, outputPath);
}

/// AVPlayer could not play the file it was opening (`unsupported` or `decode` before it was
/// ready), or can't play it at the asked speed (`rate`: the item caps it). Under
/// [AvPlayerEngine.handOffUnsupported] this goes to [AvPlayerEngine.fallbacks] instead of
/// [PlaybackEngine.errors], and the hybrid hands the file to libmpv.
@immutable
final class AvFallback {
  const AvFallback(this.code, {this.details});

  /// `unsupported`, `decode` or `rate`.
  final String code;

  /// Debug text (error domains and codes, never a URL).
  final String? details;
}

/// [PlaybackEngine] over Apple's AVPlayer (iOS): hardware decoding, Picture in Picture, AirPlay.
///
/// Volume, speed, view transform, subtitle style and the A-B loop are kept here; the native player
/// reports everything else in whole-state pushes. libmpv-only features (video adjustments, audio
/// filters, delays, deinterlacing, extra subtitle files, raw mpv) are silent no-ops: the
/// [HybridPlaybackEngine] hands the file to libmpv before they get here.
class AvPlayerEngine implements PlaybackEngine {
  AvPlayerEngine({
    required this.host,
    this.handOffUnsupported = false,
    this.nativeEngine = false,
    this.forceNative = false,
  });

  final AvPlayerHost host;

  /// Report AVPlayer refusing a file while loading on [fallbacks] (the hybrid then switches to
  /// libmpv) rather than as an error.
  final bool handOffUnsupported;

  /// The native engine is on: an MP4 / MOV AVPlayer refuses opens there ([nativeFallbackFor]).
  final bool nativeEngine;

  /// Every file opens in the native engine (Dovo's own readers and decoders), whatever its
  /// extension, with its HTTP headers; the settings AVPlayer can't apply (delays, audio filters and
  /// boost, picture adjustments, deinterlacing, subtitle style and files) go to it. The iOS player's
  /// fallback engine, which replaced libmpv there.
  final bool forceNative;

  static const Set<String> _fallbackCodes = {'unsupported', 'decode'};

  final StreamController<PlayerSnapshot> _snapshotController = StreamController<PlayerSnapshot>.broadcast();
  final StreamController<PlayerError> _errorController = StreamController<PlayerError>.broadcast();
  final StreamController<AvFallback> _fallbackController = StreamController<AvFallback>.broadcast();
  final StreamController<void> _pipRestoreController = StreamController<void>.broadcast();
  final ValueNotifier<int?> _textureId = ValueNotifier<int?>(null);

  StreamSubscription<AvStateMsg>? _stateSub;
  StreamSubscription<int>? _pipRestoreSub;
  Future<int?>? _creating;
  int? _playerId;
  bool _disposed = false;

  PlayerSnapshot _snapshot = const PlayerSnapshot(engineKind: PlaybackEngineKind.avPlayer);

  // Kept in Dart: the native player knows only 0–1 volume, and its rate is 0 while paused.
  double _volume = 100.0;
  bool _muted = false;
  double _speed = 1.0;
  VideoTransform _transform = VideoTransform.normal;
  SubtitleStyle _subtitleStyle = SubtitleStyle.normal;
  bool _autoPip = true;

  // Per file.
  MediaSource? _source;
  String _rawStatus = 'idle';
  int _openSeq = 0;
  bool _playIntent = false;
  bool _sawPlaying = false;
  bool _loaded = false;
  bool _fellBack = false;
  String? _lastErrorKey;

  /// A seek asked for before the item was ready, sent once it is (the native player drops a seek
  /// while it is still loading the asset).
  ({int ms, bool exact})? _pendingSeek;

  /// setRate calls on their way to the native player: until they land, a state push may still
  /// carry the previous rate.
  int _ratesInFlight = 0;

  /// The speed a `rate` fallback was last reported for (once per speed).
  double? _rateFallbackFor;

  // A-B loop (AVPlayer has none; see [_checkAbLoop]).
  AbLoop? _abLoop;
  bool _abJumping = false;
  Timer? _abTimer;

  /// The native player's id once created.
  int? get playerId => _playerId;

  /// The latest snapshot.
  PlayerSnapshot get currentSnapshot => _snapshot;

  /// Whether playback is wanted: set by play/open, cleared by pause or the end of the file.
  bool get playIntent => _playIntent;

  /// The source of the current file.
  MediaSource? get source => _source;

  /// Files AVPlayer refused while loading, or speeds it can't play (only under
  /// [handOffUnsupported]).
  Stream<AvFallback> get fallbacks => _fallbackController.stream;

  /// Where a seek asked for while the file was still loading goes once it is ready, or null.
  Duration? get pendingSeek => _pendingSeek == null ? null : Duration(milliseconds: _pendingSeek!.ms);

  /// Whether AVFoundation can play [url] (false on any channel failure).
  Future<bool> canPlay(String url) async {
    try {
      return (await host.canPlay(url)).playable;
    } catch (e) {
      _debug('canPlay failed: ${e.runtimeType}');
      return false;
    }
  }

  @override
  ValueListenable<int?> get textureId => _textureId;

  @override
  AvVideoHandle? get videoController => _playerId == null ? null : AvVideoHandle(_playerId!);

  @override
  Stream<PlayerSnapshot> get snapshots => _snapshotController.stream;

  @override
  Stream<PlayerError> get errors => _errorController.stream;

  @override
  Stream<void> get pipRestoreRequests => _pipRestoreController.stream;

  @override
  Future<void> initialize({EngineConfig config = EngineConfig.defaultDesktop}) async {
    await _ensurePlayer();
    _emit(_snapshot);
  }

  Future<int?> _ensurePlayer() {
    if (_playerId != null) return Future.value(_playerId);
    return _creating ??= _create();
  }

  Future<int?> _create() async {
    _stateSub ??= host.states.listen(_onState);
    _pipRestoreSub ??= host.pipRestores.listen((id) {
      if (id == _playerId && !_pipRestoreController.isClosed) _pipRestoreController.add(null);
    });
    try {
      final id = await host.create();
      if (_disposed) {
        await _call(() => host.dispose(id));
        return null;
      }
      _playerId = id;
      await _call(() => host.setAutoPip(id, _autoPip));
      return id;
    } catch (e) {
      _debug('create failed: ${e.runtimeType}');
      _creating = null;
      return null;
    }
  }

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) async {
    final openSeq = ++_openSeq;
    _source = source;
    _rawStatus = 'loading';
    _playIntent = true;
    _sawPlaying = false;
    _loaded = false;
    _fellBack = false;
    _lastErrorKey = null;
    _pendingSeek = null;
    _rateFallbackFor = null;
    _secondarySubtitle = null;
    _clearAbLoop();
    _emit(_snapshot = _snapshot.copyWith(
      status: PlaybackStatus.loading,
      position: Duration.zero,
      duration: Duration.zero,
      cacheEnd: Duration.zero,
      tracks: const TrackSelection.empty(),
      abLoop: null,
      error: null,
      pipPossible: false,
      stats: DiagnosticsStats.empty,
    ));
    final id = await _ensurePlayer();
    if (_disposed || openSeq != _openSeq) return;
    if (id == null) {
      _fail('other', 'no native player');
      return;
    }
    final url = avPlayerUrlFor(source) ?? source.uri;
    final start = startAt ?? source.startAt;
    try {
      await host.open(
        id,
        AvOpenRequest(
          url: url,
          isLocalFile: url.startsWith('file:'),
          autoplay: _playIntent,
          volume: _avVolume,
          muted: _muted,
          rate: _speed,
          startMs: start == null || start <= Duration.zero ? null : start.inMilliseconds,
          title: source.title,
          nativeFallback: nativeFallbackFor(source, nativeEngine: nativeEngine),
          forceNative: forceNative ? true : null,
          headers: forceNative ? source.httpHeaders : null,
        ),
      );
      if (!_disposed && openSeq == _openSeq && !_playIntent) {
        await _call(() => host.pause(id));
      }
    } on PlatformException catch (e) {
      _fail(e.code, e.message);
    } catch (e) {
      _fail('other', '${e.runtimeType}');
    }
  }

  /// A failure outside a state push (open threw, no player).
  void _fail(String code, String? message) {
    if (_disposed) return;
    if (_handOff(code)) return;
    _rawStatus = 'failed';
    final error = mapAvError(code, message, source: _source);
    _emit(_snapshot = _snapshot.copyWith(status: PlaybackStatus.error, error: error));
    _addError(code, message, error);
  }

  /// Sends a pre-ready `unsupported` / `decode` to [fallbacks]; true when it did (or did before).
  bool _handOff(String? code) {
    if (!handOffUnsupported || _loaded || code == null || !_fallbackCodes.contains(code)) return false;
    if (!_fellBack) {
      _fellBack = true;
      if (!_fallbackController.isClosed) _fallbackController.add(AvFallback(code));
    }
    return true;
  }

  void _onState(AvStateMsg m) {
    if (_disposed || m.playerId != _playerId) return;
    final wasLoaded = _loaded;
    _rawStatus = m.status;
    switch (m.status) {
      case 'ready' || 'paused' || 'ended':
        _loaded = true;
      case 'playing':
        _loaded = true;
        _sawPlaying = true;
        _playIntent = true;
    }
    if (m.status == 'ended' || (m.status == 'paused' && _sawPlaying)) _playIntent = false;
    if ((m.status == 'failed' || m.errorCode != null) && _handOff(m.errorCode)) {
      // The hybrid is moving the file to libmpv: keep showing it as loading.
      _emit(_snapshot = _snapshot.copyWith(status: PlaybackStatus.loading, error: null));
      return;
    }
    final error = m.errorCode == null ? null : mapAvError(m.errorCode!, m.errorMessage, source: _source);
    final pending = _loaded && !wasLoaded ? _pendingSeek : null;
    _pendingSeek = _loaded ? null : _pendingSeek;
    var snapshot = _mapState(m, error);
    if (pending != null) snapshot = snapshot.copyWith(position: Duration(milliseconds: pending.ms));
    _emit(_snapshot = snapshot);
    if (error != null) _addError(m.errorCode!, m.errorMessage, error);
    if (pending != null) {
      // The item is ready now: the seek asked for while it loaded goes through.
      final id = _playerId;
      if (id != null) unawaited(_call(() => host.seek(id, pending.ms, pending.exact)));
      return;
    }
    _checkRate(m);
    _checkAbLoop(Duration(milliseconds: m.positionMs), playing: m.status == 'playing');
  }

  /// The native player reports the rate it really plays at (the item may cap it, e.g. 2x for a
  /// stream without fast-forward support). When that is not the asked speed, AVPlayer can't do it:
  /// the hybrid hands the file to libmpv, which can.
  void _checkRate(AvStateMsg m) {
    if (!handOffUnsupported || !_loaded || _ratesInFlight > 0 || m.rate <= 0) return;
    if ((m.rate - _speed).abs() < 0.01 || _rateFallbackFor == _speed) return;
    _rateFallbackFor = _speed;
    if (!_fallbackController.isClosed) _fallbackController.add(const AvFallback('rate'));
  }

  PlayerSnapshot _mapState(AvStateMsg m, PlayerError? error) {
    final hasPicture = m.width > 0 && m.height > 0;
    return PlayerSnapshot(
      status: mapAvStatus(m.status, playIntent: _playIntent),
      position: Duration(milliseconds: m.positionMs),
      duration: Duration(milliseconds: m.durationMs),
      cacheEnd: Duration(milliseconds: m.bufferedMs),
      speed: _speed,
      volume: _volume,
      muted: m.muted,
      tracks: mapAvTracks(m.tracks, width: m.width, height: m.height)
          .copyWith(selectedSecondarySubtitleTrackId: _secondarySubtitle),
      chapters: mapAvChapters(m.chapters, duration: Duration(milliseconds: m.durationMs)),
      adjust: VideoAdjust.normal,
      transform: _transform,
      subtitleStyle: _subtitleStyle,
      audioFilter: _snapshot.audioFilter,
      abLoop: _abLoop,
      hwdecCurrent: hasPicture ? 'videotoolbox' : null,
      stats: DiagnosticsStats(
        container: m.info?.container,
        videoCodec: m.info?.videoCodec,
        audioCodec: m.info?.audioCodec,
        resolution: hasPicture ? '${m.width}x${m.height}' : null,
        colorSpace: m.info?.colorSpace,
        primaries: [m.info?.primaries, m.info?.transfer].nonNulls.join(' · ').ifEmptyNull,
        bitDepth: m.info?.bitDepth,
        hwdec: m.info?.decoder ?? (hasPicture ? 'videotoolbox' : null),
        fps: m.info?.fps ?? 0,
        droppedFrames: m.info?.droppedFrames ?? 0,
        videoBitrate: m.info?.videoBitrateKbps ?? 0,
        audioBitrate: m.info?.audioBitrateKbps ?? 0,
        audioChannels: m.info?.audioChannels,
        audioSampleRate: m.info?.audioSampleRate,
        cacheDuration: m.bufferedMs > m.positionMs ? Duration(milliseconds: m.bufferedMs - m.positionMs) : Duration.zero,
      ),
      error: error,
      engineKind: PlaybackEngineKind.avPlayer,
      pipPossible: m.pipPossible,
      pipActive: m.pipActive,
      airPlayActive: m.externalPlaybackActive,
      airPlayRouteName: m.externalPlaybackActive ? m.externalRouteName : null,
    );
  }

  /// Each error once per file, not on every state push that still carries it.
  void _addError(String code, String? message, PlayerError error) {
    final key = '$code|$message';
    if (key == _lastErrorKey || _errorController.isClosed) return;
    _lastErrorKey = key;
    _errorController.add(error);
  }

  // ---- A-B loop: back to A as soon as the position reaches B. A state arrives every 250 ms while
  // playing, so a one-shot timer catches B between two of them.

  void _checkAbLoop(Duration pos, {required bool playing}) {
    _abTimer?.cancel();
    _abTimer = null;
    final loop = _abLoop;
    final b = loop?.b;
    if (loop == null || b == null || b <= loop.a) return;
    if (_abJumping) {
      if (pos >= b) return;
      _abJumping = false;
    }
    if (pos >= b) {
      _jumpToA();
      return;
    }
    if (!playing) return;
    final remaining = b - pos;
    if (remaining > const Duration(milliseconds: 400)) return;
    final wait = Duration(microseconds: (remaining.inMicroseconds / (_speed <= 0 ? 1.0 : _speed)).round());
    _abTimer = Timer(wait, () {
      _abTimer = null;
      if (identical(_abLoop, loop) && !_abJumping) _jumpToA();
    });
  }

  void _jumpToA() {
    final loop = _abLoop;
    if (loop == null) return;
    _abJumping = true;
    _abLoop = loop.copyWith(count: loop.count + 1);
    _emit(_snapshot = _snapshot.copyWith(abLoop: _abLoop));
    unawaited(seek(loop.a, mode: SeekMode.exact));
  }

  void _clearAbLoop() {
    _abTimer?.cancel();
    _abTimer = null;
    _abLoop = null;
    _abJumping = false;
  }

  @override
  Future<void> setAbLoop(Duration? a, Duration? b) async {
    _clearAbLoop();
    if (a != null) _abLoop = AbLoop(a: a, b: b);
    _emit(_snapshot = _snapshot.copyWith(abLoop: _abLoop));
    // B is usually set at the playhead; start the loop now, like libmpv.
    if (a != null && b != null && b > a && _snapshot.position >= b - const Duration(milliseconds: 250)) {
      _jumpToA();
    }
  }

  // ---- Transport

  @override
  Future<void> stop() async {
    _openSeq++;
    _playIntent = false;
    _clearAbLoop();
    _pendingSeek = null;
    _rawStatus = 'idle';
    final id = _playerId;
    if (id != null) await _call(() => host.stop(id));
    _emit(_snapshot = _snapshot.copyWith(
      status: PlaybackStatus.idle,
      position: Duration.zero,
      abLoop: null,
      pipPossible: false,
      pipActive: false,
    ));
  }

  @override
  Future<void> play() async {
    final id = _playerId;
    if (id == null) return;
    _playIntent = true;
    if (_rawStatus == 'ended') await _call(() => host.seek(id, 0, false));
    await _call(() => host.play(id));
    // Some AVPlayer setups start at the default rate; apply ours once playing.
    if (_speed != 1.0) await _call(() => host.setRate(id, _speed));
  }

  @override
  Future<void> pause() async {
    _playIntent = false;
    final id = _playerId;
    if (id != null) await _call(() => host.pause(id));
  }

  @override
  Future<void> playOrPause() => _playIntent ? pause() : play();

  @override
  Future<void> seek(Duration position, {SeekMode mode = SeekMode.keyframe}) async {
    final id = _playerId;
    if (id == null) return;
    final ms = position < Duration.zero ? 0 : position.inMilliseconds;
    if (_source != null && !_loaded && _rawStatus == 'loading') {
      // The native player drops a seek while it is still loading the asset: hold it until ready.
      _pendingSeek = (ms: ms, exact: mode == SeekMode.exact);
      _emit(_snapshot = _snapshot.copyWith(position: Duration(milliseconds: ms)));
      return;
    }
    await _call(() => host.seek(id, ms, mode == SeekMode.exact));
  }

  @override
  Future<void> seekBy(Duration delta) async {
    final target = _snapshot.position + delta;
    await seek(target < Duration.zero ? Duration.zero : target);
  }

  @override
  Future<void> frameStep(int direction) async {
    final id = _playerId;
    if (id == null || direction == 0) return;
    // Stepping works while paused, as with libmpv's frame-step.
    if (_playIntent) await pause();
    await _call(() => host.stepFrames(id, direction));
  }

  // ---- Audio

  /// AVPlayer stops at 100 %; the native engine boosts up to 300 % (with a limiter).
  double get _avVolume => (_volume / 100.0).clamp(0.0, forceNative ? 3.0 : 1.0);

  @override
  Future<void> setVolume(double percent) async {
    _volume = percent.clamp(0.0, 300.0);
    final id = _playerId;
    if (id != null) await _call(() => host.setVolume(id, _avVolume));
    _emit(_snapshot = _snapshot.copyWith(volume: _volume));
  }

  @override
  Future<void> setMuted(bool muted) async {
    _muted = muted;
    final id = _playerId;
    if (id != null) await _call(() => host.setMuted(id, muted));
    _emit(_snapshot = _snapshot.copyWith(muted: muted));
  }

  @override
  Future<void> setAudioTrack(String? id) async {
    final pid = _playerId;
    if (pid == null || id == null || id == 'auto' || id == 'no') return;
    await _call(() => host.selectTrack(pid, 'audio', id));
  }

  @override
  Future<void> setAudioDelay(Duration delay) => _native((id) => host.setAudioDelay(id, delay.inMilliseconds));

  @override
  Future<void> setAudioFilters(AudioFilter filter) => _native((id) => host.setAudioFilter(
        id,
        AvAudioFilterMsg(
          bandFrequencies: [for (final b in filter.equalizerBands) b.frequency],
          bandGainsDb: [for (final b in filter.equalizerBands) b.gain],
          nightMode: filter.nightModeDrc,
          loudnessNormalization: filter.loudnessNormalization,
          downmix: filter.channelDownmix,
        ),
      ));

  /// [body] with the player id, only in [forceNative] mode (AVPlayer has none of these settings;
  /// the hybrid moves the file to the native engine before they matter).
  Future<void> _native(Future<void> Function(int id) body) async {
    final id = _playerId;
    if (!forceNative || id == null) return;
    await _call(() => body(id));
  }

  // ---- Video

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed.clamp(0.0625, 16.0);
    _emit(_snapshot = _snapshot.copyWith(speed: _speed));
    final id = _playerId;
    if (id == null) return;
    // Paused, the native player keeps the rate for the next play without starting.
    _ratesInFlight++;
    try {
      await _call(() => host.setRate(id, _speed));
    } finally {
      _ratesInFlight--;
    }
  }

  @override
  Future<void> setVideoTrack(String? id) async {}

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) => _native((id) => host.setVideoAdjust(
        id,
        AvVideoAdjustMsg(
          brightness: adjust.brightness,
          contrast: adjust.contrast,
          saturation: adjust.saturation,
          gamma: adjust.gamma,
          hue: adjust.hue,
        ),
      ));

  /// Zoom, pan, rotation and flips are drawn by the viewport around the surface; only the aspect
  /// override reaches the native layer, as its gravity.
  @override
  Future<void> setVideoTransform(VideoTransform t) async {
    final gravityChanged = avGravityFor(t) != avGravityFor(_transform);
    _transform = t;
    final id = _playerId;
    if (id != null && gravityChanged) await _call(() => host.setGravity(id, avGravityFor(t)));
    _emit(_snapshot = _snapshot.copyWith(transform: t));
  }

  @override
  Future<void> setDeinterlace(bool on) => _native((id) => host.setDeinterlace(id, on));

  @override
  Future<void> setHwdec(HwdecMode mode) async {}

  // ---- Subtitles (AVPlayer's legible media-selection group, drawn natively in iOS's caption style)

  @override
  Future<void> setSubtitleTrack(String? id) async {
    final pid = _playerId;
    if (pid == null || id == 'auto') return;
    await _call(() => host.selectTrack(pid, 'subtitle', id == 'no' ? null : id));
  }

  @override
  Future<void> addSubtitleFile(String path, {bool select = true}) async {
    final id = _playerId;
    if (!forceNative || id == null) return;
    try {
      if (!await host.addSubtitleFile(id, path)) _fail('subtitle', 'subtitle file not readable');
    } catch (e) {
      _fail('other', '${e.runtimeType}');
    }
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) => _native((id) => host.setSubtitleDelay(id, delay.inMilliseconds));

  @override
  Future<void> setSubtitleStyle(SubtitleStyle style) async {
    _subtitleStyle = style;
    _emit(_snapshot = _snapshot.copyWith(subtitleStyle: style));
    await _native((id) => host.setSubtitleStyle(
          id,
          AvSubtitleStyleMsg(
            fontFamily: style.fontFamily,
            fontSize: style.fontSize,
            fontColor: style.fontColor,
            borderColor: style.borderColor,
            borderSize: style.borderSize,
            backgroundColor: style.backgroundColor,
            shadowOffset: style.shadowOffset,
            verticalPosition: style.verticalPosition,
            scale: style.scale,
            overrideAss: style.assOverrideMode == 'force' || style.assOverrideMode == 'yes',
          ),
        ));
  }

  /// The secondary subtitle the native engine shows (forceNative only); reported in the tracks.
  String? _secondarySubtitle;

  @override
  Future<void> setSecondarySubtitleTrack(String? id) async {
    final track = id == null || id == 'no' || id == 'auto' ? null : id;
    if (!forceNative) return;
    _secondarySubtitle = track;
    _emit(_snapshot = _snapshot.copyWith(tracks: _snapshot.tracks.copyWith(selectedSecondarySubtitleTrackId: track)));
    await _native((pid) => host.setSecondarySubtitle(pid, track));
  }

  /// AVPlayer's captions are drawn natively from its legible output; colors never apply here
  /// (they move the file to libmpv).
  @override
  Future<void> setEngineDrawsSubtitles(bool draws) async {}

  // ---- Picture in Picture

  @override
  Future<void> startPictureInPicture() async {
    final id = _playerId;
    if (id != null) await _call(() => host.startPip(id));
  }

  @override
  Future<void> stopPictureInPicture() async {
    final id = _playerId;
    if (id != null) await _call(() => host.stopPip(id));
  }

  @override
  Future<void> setAutoPictureInPicture(bool enabled) async {
    _autoPip = enabled;
    final id = _playerId;
    if (id != null) await _call(() => host.setAutoPip(id, enabled));
  }

  // ---- Misc

  @override
  Future<Uint8List?> screenshot({bool includeSubtitles = true}) async {
    final id = _playerId;
    if (id == null) return null;
    try {
      return await host.snapshot(id);
    } catch (e) {
      _debug('snapshot failed: ${e.runtimeType}');
      return null;
    }
  }

  @override
  Future<T?> getProperty<T>(String name) async => null;

  @override
  Future<void> setProperty(String name, Object? value) async {}

  @override
  Future<void> command(List<String> args) async {}

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _clearAbLoop();
    await _stateSub?.cancel();
    _stateSub = null;
    await _pipRestoreSub?.cancel();
    _pipRestoreSub = null;
    final id = _playerId;
    _playerId = null;
    if (id != null) await _call(() => host.dispose(id));
    await _snapshotController.close();
    await _errorController.close();
    await _fallbackController.close();
    await _pipRestoreController.close();
    _textureId.dispose();
  }

  void _emit(PlayerSnapshot s) {
    if (!_snapshotController.isClosed) _snapshotController.add(s);
  }

  /// Native calls never throw out of the engine (a missing plugin, a disposed player).
  Future<void> _call(Future<void> Function() body) async {
    try {
      await body();
    } catch (e) {
      _debug('native call failed: ${e.runtimeType}');
    }
  }

  // Rule 30: only error types here, never a URL, a path or a title.
  static void _debug(String message) {
    if (kDebugMode) debugPrint('[AvPlayerEngine] $message');
  }
}

/// The player status for a native [status]. `ready` is AVPlayer's item loaded: buffering when
/// playback is wanted (it is about to start), paused otherwise.
PlaybackStatus mapAvStatus(String status, {required bool playIntent}) => switch (status) {
      'idle' => PlaybackStatus.idle,
      'loading' => PlaybackStatus.loading,
      'ready' => playIntent ? PlaybackStatus.buffering : PlaybackStatus.paused,
      'playing' => PlaybackStatus.playing,
      'paused' => PlaybackStatus.paused,
      'buffering' => PlaybackStatus.buffering,
      'ended' => PlaybackStatus.ended,
      'failed' => PlaybackStatus.error,
      _ => PlaybackStatus.loading,
    };

/// A native error code as a [PlayerError]; [details] is debug text without URLs.
PlayerError mapAvError(String code, String? details, {MediaSource? source}) => switch (code) {
      'unsupported' => UnsupportedFormat('AVPlayer', details: details),
      'decode' => UnsupportedFormat('codec', details: details),
      'encrypted' => UnsupportedFormat(encryptedDiscFormat, details: details),
      'network' => NetworkUnreachable(source?.uri ?? '', details: details),
      _ => GenericPlayerError('Playback failed', technicalDetails: details),
    };

/// The [UnsupportedFormat.format] of a disc whose streams are still encrypted (AACS, BD+, CSS).
const String encryptedDiscFormat = 'encrypted disc';

/// The native chapters (start times in order) as [Chapter]s, each ending where the next starts and
/// the last at [duration]; untitled chapters are numbered.
List<Chapter> mapAvChapters(List<AvChapterMsg>? chapters, {required Duration duration}) {
  final list = [...?chapters]..sort((a, b) => a.startMs.compareTo(b.startMs));
  return [
    for (var i = 0; i < list.length; i++)
      Chapter(
        id: i + 1,
        title: list[i].title ?? 'Chapter ${i + 1}',
        start: Duration(milliseconds: list[i].startMs),
        end: i + 1 < list.length
            ? Duration(milliseconds: list[i + 1].startMs)
            : (duration > Duration.zero ? duration : null),
      ),
  ];
}

/// The native tracks as a [TrackSelection]; the video track gets the presentation size.
TrackSelection mapAvTracks(List<AvTrackMsg> tracks, {int width = 0, int height = 0}) {
  MediaTrack toTrack(AvTrackMsg t, TrackType type) => MediaTrack(
        id: t.id,
        type: type,
        title: t.title,
        language: t.language,
        languageName: t.languageName,
        channelLayout: t.channelLayout,
        isForced: t.isForced ?? false,
        characteristics: t.characteristics ?? const [],
        width: type == TrackType.video && width > 0 ? width : null,
        height: type == TrackType.video && height > 0 ? height : null,
      );
  List<MediaTrack> of(String kind, TrackType type) => [
        for (final t in tracks)
          if (t.kind == kind) toTrack(t, type),
      ];
  String? selected(String kind) {
    for (final t in tracks) {
      if (t.kind == kind && t.selected) return t.id;
    }
    return null;
  }

  return TrackSelection(
    videoTracks: of('video', TrackType.video),
    audioTracks: of('audio', TrackType.audio),
    subtitleTracks: of('subtitle', TrackType.subtitle),
    selectedVideoTrackId: selected('video'),
    selectedAudioTrackId: selected('audio'),
    selectedSubtitleTrackId: selected('subtitle'),
  );
}

extension on String {
  /// Null for an empty string (a joined list with nothing in it).
  String? get ifEmptyNull => isEmpty ? null : this;
}
