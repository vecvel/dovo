import 'dart:async';
import 'dart:io';

import 'package:dovo_data/domain.dart';
import 'package:flutter/foundation.dart';

import 'av_player_engine.dart';
import 'engine_route.dart';
import 'playback_engine.dart';

/// The iOS player: Apple's AVPlayer for what iOS plays itself (hardware decoding, Picture in
/// Picture, AirPlay, least battery and heat) and a fallback engine for everything else. The
/// fallback is whatever [createMpv] builds: on iOS Dovo's own native engine
/// ([AvPlayerEngine.forceNative], libmpv is not in the iOS app), elsewhere libmpv. "libmpv" below
/// means that fallback engine.
///
/// - **Routing** ([routeFor]): a file or http(s) URL with an AVPlayer extension goes to AVPlayer
///   when AVFoundation says it can play it; everything else goes to libmpv. Each engine is created
///   the first time a file needs it. A local file with a sidecar subtitle next to it (or in a
///   `sub-file-paths` folder) goes to libmpv, which loads it by itself; AVPlayer loads none. With
///   the native engine on, an MP4 / MOV AVPlayer refuses plays in the native engine
///   ([nativeFallbackFor]) before libmpv is asked.
/// - **Delegation:** every call goes to the active engine; [snapshots] and [errors] carry only the
///   active engine's, and [videoController] is its handle ([AvVideoHandle] or media_kit's).
/// - **Handoff:** when AVPlayer refuses a file while loading, or a libmpv-only feature is asked for
///   (video adjustments, deinterlacing, audio filters, audio or subtitle delay, an extra subtitle
///   file, a secondary subtitle, software decoding, a volume boost over 100 %, a speed AVPlayer
///   can't play, a styled subtitle the user turned on, raw mpv), the file moves to libmpv at the same
///   position, with its play state, speed, volume and the tracks whose ids map. It comes back to
///   AVPlayer only on the next [open].
/// - **Live settings:** every snapshot carries the settings as asked for (speed, volume, colors,
///   audio filter, delays, view transform, subtitle style), whichever engine plays and while a
///   handoff is still under way, so the controls show a change the moment it is made.
/// - Picture in Picture is AVPlayer's; on libmpv the calls do nothing.
class HybridPlaybackEngine implements PlaybackEngine {
  HybridPlaybackEngine({
    required PlaybackEngine Function() createMpv,
    AvPlayerHost? avHost,
    SidecarSubtitleLookup? sidecarLookup,
    this.canPlayTimeout = const Duration(seconds: 6),
    this.handoffLoadTimeout = const Duration(seconds: 8),
    this.nativeEngine = false,
  })  : _createMpv = createMpv,
        _avHost = avHost ?? PigeonAvPlayerHost.instance,
        _sidecarLookup = sidecarLookup ?? findSidecarSubtitles;

  final PlaybackEngine Function() _createMpv;
  final AvPlayerHost _avHost;
  final SidecarSubtitleLookup _sidecarLookup;

  /// How long routing waits for AVFoundation's answer before choosing libmpv (the native probe
  /// gives up after 4 s itself).
  final Duration canPlayTimeout;

  /// How long a libmpv-only command waits for a handed-off file to load in libmpv.
  final Duration handoffLoadTimeout;

  /// Local MKV and WebM files ask the native side first: its own engine plays what Apple's
  /// hardware decodes (phase 1 of docs/v1.2/player/NATIVE_ENGINE.md), libmpv the rest.
  final bool nativeEngine;

  EngineConfig _config = EngineConfig.defaultDesktop;
  bool _disposed = false;

  PlaybackEngine? _mpv;
  AvPlayerEngine? _av;
  Future<PlaybackEngine>? _mpvReady;
  Future<AvPlayerEngine>? _avReady;
  PlaybackEngine? _active;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  final Map<PlaybackEngine, PlayerSnapshot> _lastOf = {};

  final StreamController<PlayerSnapshot> _snapshotController = StreamController<PlayerSnapshot>.broadcast();
  final StreamController<PlayerError> _errorController = StreamController<PlayerError>.broadcast();
  final StreamController<void> _pipRestoreController = StreamController<void>.broadcast();
  final ValueNotifier<int?> _textureId = ValueNotifier<int?>(null);
  ValueListenable<int?>? _textureSource;
  PlayerSnapshot _current = const PlayerSnapshot();

  // What the player asked for, applied to whichever engine plays (see [_sync]). Null: never asked,
  // the engine's own default stands.
  double _volume = 100.0;
  bool _muted = false;
  double _speed = 1.0;
  VideoTransform? _transform;
  SubtitleStyle? _subtitleStyle;
  AudioFilter? _audioFilter;
  bool? _deinterlace;
  HwdecMode? _hwdec;
  VideoAdjust? _adjust;
  Duration? _audioDelay;
  Duration? _subtitleDelay;
  bool? _engineDrawsSubtitles;
  bool _autoPip = true;

  /// Whether the user turned a subtitle on in Dovo for the open file ([setSubtitleTrack]). Only
  /// such a subtitle moves a styled file to libmpv: one AVFoundation selects by itself (forced-only
  /// subtitles, the system's captions or SDH setting, the file's default) stays on AVPlayer, which
  /// keeps Picture in Picture and AirPlay.
  bool _userSubtitle = false;

  /// Per engine, the setting values last sent to it (so [_sync] sends only what changed).
  final Map<PlaybackEngine, Map<String, Object?>> _sent = {};

  // The open file.
  Duration? _openStartAt;
  int _openGen = 0;
  bool _playIntent = false;

  /// The [_openGen] of the file the active engine has. While it differs from [_openGen], a new
  /// [open] is still routing: no handoff then (that open picks the engine itself).
  int _activeGen = 0;

  /// An [open] is under way and the active engine hasn't reported the new file yet: what it sends
  /// until its own loading snapshot (queued before the file reached it) is the previous file's
  /// (its tracks, its position) and stays out of the stream.
  bool _routing = false;

  // A handoff to libmpv in progress, and what it carries until libmpv has loaded the file.
  Future<void>? _handoff;
  _Carry? _carry;
  Completer<void>? _carryLoaded;
  _TrackCarry? _trackCarry;

  /// The engine playing now (null before the first file).
  PlaybackEngineKind? get activeKind => _active == null ? null : _kindOf(_active!);

  @override
  ValueListenable<int?> get textureId => _textureId;

  @override
  dynamic get videoController => _active?.videoController;

  @override
  Stream<PlayerSnapshot> get snapshots => _snapshotController.stream;

  @override
  Stream<PlayerError> get errors => _errorController.stream;

  @override
  Stream<void> get pipRestoreRequests => _pipRestoreController.stream;

  bool get _onAv => _active != null && identical(_active, _av);

  /// The fallback engine is libmpv, or (iOS without libmpv) a native-engine [AvPlayerEngine], whose
  /// picture is the same native surface as AVPlayer's.
  PlaybackEngineKind _kindOf(PlaybackEngine e) =>
      identical(e, _av) || e is AvPlayerEngine ? PlaybackEngineKind.avPlayer : PlaybackEngineKind.mpv;

  @override
  Future<void> initialize({EngineConfig config = EngineConfig.defaultDesktop}) async {
    _config = config;
    _emit(_current);
  }

  // ---- Engines

  Future<PlaybackEngine> _ensureMpv() => _mpvReady ??= () async {
        final engine = _createMpv();
        _mpv = engine;
        _wire(engine);
        await engine.initialize(config: _config);
        return engine;
      }();

  Future<AvPlayerEngine> _ensureAv() => _avReady ??= () async {
        final engine = AvPlayerEngine(host: _avHost, handOffUnsupported: true, nativeEngine: nativeEngine);
        _av = engine;
        _wire(engine);
        _subscriptions.add(engine.fallbacks.listen((_) {
          if (identical(_active, engine)) unawaited(_handOffToMpv());
        }));
        await engine.initialize(config: _config);
        return engine;
      }();

  void _wire(PlaybackEngine engine) {
    _subscriptions.add(engine.snapshots.listen((s) => _onSnapshot(engine, s)));
    _subscriptions.add(engine.errors.listen((e) {
      if (identical(engine, _active) && !_errorController.isClosed) _errorController.add(e);
    }));
    _subscriptions.add(engine.pipRestoreRequests.listen((_) {
      if (identical(engine, _active) && !_pipRestoreController.isClosed) _pipRestoreController.add(null);
    }));
  }

  /// Makes [engine] the active one and tells the UI at once (its viewport follows
  /// [PlayerSnapshot.engineKind]; libmpv's texture only appears once its video widget mounts).
  void _activate(PlaybackEngine engine) {
    if (identical(_active, engine)) return;
    _textureSource?.removeListener(_onTexture);
    _active = engine;
    _textureSource = engine.textureId..addListener(_onTexture);
    _textureId.value = engine.textureId.value;
    _emit(_current.copyWith(
      status: PlaybackStatus.loading,
      engineKind: _kindOf(engine),
      pipPossible: false,
      pipActive: false,
      airPlayActive: false,
      airPlayRouteName: null,
      error: null,
    ));
  }

  void _onTexture() => _textureId.value = _textureSource?.value;

  /// Sends [engine] every setting the player asked for that it hasn't got yet.
  Future<void> _sync(PlaybackEngine engine) async {
    await _send(engine, 'volume', _volume, () => engine.setVolume(_volume));
    await _send(engine, 'muted', _muted, () => engine.setMuted(_muted));
    await _send(engine, 'speed', _speed, () => engine.setSpeed(_speed));
    await _send(engine, 'transform', _transform, () => engine.setVideoTransform(_transform!));
    await _send(engine, 'subtitleStyle', _subtitleStyle, () => engine.setSubtitleStyle(_subtitleStyle!));
    if (identical(engine, _av)) {
      await _send(engine, 'autoPip', _autoPip, () => engine.setAutoPictureInPicture(_autoPip));
      return; // The rest is libmpv's only.
    }
    await _send(engine, 'audioFilter', _audioFilter, () => engine.setAudioFilters(_audioFilter!));
    await _send(engine, 'deinterlace', _deinterlace, () => engine.setDeinterlace(_deinterlace!));
    await _send(engine, 'hwdec', _hwdec, () => engine.setHwdec(_hwdec!));
    await _send(engine, 'adjust', _adjust, () => engine.setVideoAdjust(_adjust!));
    await _send(engine, 'audioDelay', _audioDelay, () => engine.setAudioDelay(_audioDelay!));
    await _send(engine, 'subtitleDelay', _subtitleDelay, () => engine.setSubtitleDelay(_subtitleDelay!));
    await _send(engine, 'engineSubtitles', _engineDrawsSubtitles,
        () => engine.setEngineDrawsSubtitles(_engineDrawsSubtitles!));
  }

  Future<void> _send(PlaybackEngine engine, String key, Object? value, Future<void> Function() apply) async {
    if (value == null) return;
    final sent = _sent.putIfAbsent(engine, () => {});
    if (sent.containsKey(key) && sent[key] == value) return;
    sent[key] = value;
    await apply();
  }

  /// Sends one setting to the active engine unless it already has it (a handoff's [_sync] may
  /// have sent it just now).
  Future<void> _setting(String key, Object value, Future<void> Function(PlaybackEngine e) apply) async {
    final engine = _active;
    if (engine == null) return;
    await _send(engine, key, value, () => apply(engine));
  }

  // ---- Routing

  /// Whether the player's lasting settings need libmpv for every file (an audio filter,
  /// deinterlacing, software decoding, a speed out of AVPlayer's range); per-file ones (delays,
  /// adjustments) are set after open. A volume boost is per file too: it moves the file playing
  /// when it is asked for, and a file that opens on AVPlayer plays at 100 % at most (see [open]),
  /// so a saved boost never keeps every later file off AVPlayer (Picture in Picture, AirPlay).
  bool get _settingsNeedMpv =>
      (_audioFilter != null && !isNeutralAudioFilter(_audioFilter!)) ||
      _deinterlace == true ||
      (_hwdec != null && hwdecNeedsMpv(_hwdec!)) ||
      !avPlayerCanPlayRate(_speed);

  /// Whether the subtitle style differs from AVPlayer's (its captions keep iOS's caption style):
  /// a styled subtitle the user turned on moves the file to libmpv, which draws the style. A style
  /// alone (e.g. restored at launch) never routes a file to libmpv.
  bool get _styledSubtitles => _subtitleStyle != null && !isDefaultSubtitleStyle(_subtitleStyle!);

  /// Whether a subtitle AVPlayer reports in [tracks] needs libmpv's styling: the user turned it
  /// on in Dovo and the style isn't the default.
  bool _needsStyledSubtitles(TrackSelection tracks) =>
      _styledSubtitles && _userSubtitle && tracks.selectedSubtitleTrackId != null;

  Future<PlaybackEngineKind> _engineFor(MediaSource source) async {
    final route = routeFor(source, nativeEngine: nativeEngine);
    if (route == EngineRoute.mpv || _settingsNeedMpv) return PlaybackEngineKind.mpv;
    final url = avPlayerUrlFor(source);
    if (url == null) return PlaybackEngineKind.mpv;
    final path = localPathOf(source);
    // The native engine loads subtitle files next to the video itself; AVPlayer can't.
    final native = nativeEngine && nativeEngineExtensions.contains(mediaExtension(source));
    if (!native && path != null && await _hasSidecarSubtitles(path)) return PlaybackEngineKind.mpv;
    var playable = false;
    try {
      playable = (await _avHost
              .canPlay(url, nativeFallback: nativeFallbackFor(source, nativeEngine: nativeEngine))
              .timeout(canPlayTimeout))
          .playable;
    } catch (e) {
      _debug('canPlay failed: ${e.runtimeType}');
    }
    return resolveEngine(route, playable: playable);
  }

  Future<bool> _hasSidecarSubtitles(String path) async {
    try {
      final found = await _sidecarLookup(path, _config).timeout(_sidecarTimeout);
      if (found) _debug('sidecar subtitles: libmpv plays the file');
      return found;
    } catch (e) {
      _debug('sidecar lookup failed: ${e.runtimeType}');
      return false;
    }
  }

  static const Duration _sidecarTimeout = Duration(seconds: 2);

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) async {
    final gen = ++_openGen;
    _playIntent = true;
    _openStartAt = startAt ?? source.startAt;
    _userSubtitle = false;
    _clearCarry();
    _routing = true;
    try {
      await _route(gen, source, startAt);
    } finally {
      if (gen == _openGen) _routing = false;
    }
  }

  Future<void> _route(int gen, MediaSource source, Duration? startAt) async {
    // Loading right away: routing may wait for AVFoundation. Nothing of the previous file stays.
    _emit(_current.copyWith(
      status: PlaybackStatus.loading,
      position: Duration.zero,
      duration: Duration.zero,
      cacheEnd: Duration.zero,
      tracks: const TrackSelection.empty(),
      abLoop: null,
      error: null,
    ));
    final kind = await _engineFor(source);
    if (gen != _openGen || _disposed) return;
    PlaybackEngine engine;
    if (kind == PlaybackEngineKind.avPlayer) {
      final av = await _ensureAv();
      // No native player (plugin missing): libmpv plays it.
      engine = av.playerId == null ? await _ensureMpv() : av;
    } else {
      engine = await _ensureMpv();
    }
    if (gen != _openGen || _disposed) return;
    final previous = _active;
    if (previous != null && !identical(previous, engine)) await previous.stop();
    if (gen != _openGen || _disposed) return;
    _activate(engine);
    // AVPlayer stops at 100 %: a boost from an earlier file (or restored at launch) ends here
    // instead of moving this file to libmpv; the controls show the volume it plays at.
    if (identical(engine, _av) && _volume > 100) {
      _volume = 100;
      _emit(_current);
    }
    await _sync(engine);
    if (gen != _openGen || _disposed) return;
    _activeGen = gen;
    final openFuture = engine.open(source, startAt: startAt);
    if (!_playIntent) await engine.pause();
    await openFuture;
    if (gen == _openGen && !_disposed && !_playIntent) {
      await engine.pause();
    }
  }

  // ---- Handoff to libmpv

  /// Moves the open file from AVPlayer to libmpv (once; later callers share the same handoff).
  /// Nothing while a new [open] is routing: AVPlayer still has the previous file then.
  Future<void> _handOffToMpv() {
    if (!_onAv || _activeGen != _openGen) return _handoff ?? Future<void>.value();
    return _handoff ??= _doHandOff().whenComplete(() => _handoff = null);
  }

  Future<void> _doHandOff() async {
    final av = _av!;
    // The file AVPlayer has (a newer open may be routing another one).
    final source = av.source;
    if (source == null || _activeGen != _openGen || _disposed) return;
    final gen = _openGen;
    final snap = av.currentSnapshot;
    final loaded = snap.duration > Duration.zero && snap.status != PlaybackStatus.loading;
    // A seek asked for while AVPlayer was still loading is where the file goes on.
    final position = av.pendingSeek ?? (loaded ? snap.position : (_openStartAt ?? Duration.zero));
    final play = av.playIntent;
    final abLoop = loaded ? snap.abLoop : null;
    _carry = _Carry(position, snap.duration);
    _carryLoaded = Completer<void>();
    _trackCarry = loaded ? _TrackCarry.from(snap.tracks) : null;
    _debug('handing the file to libmpv');

    final mpv = await _ensureMpv();
    if (gen != _openGen || _disposed) return;
    _activate(mpv);
    await av.stop();
    if (gen != _openGen || _disposed) return;
    await _sync(mpv);
    if (gen != _openGen || _disposed) return;
    await mpv.open(source, startAt: position > Duration.zero ? position : null);
    if (gen != _openGen || _disposed) return;
    if (!play) await mpv.pause();
    if (gen != _openGen || _disposed) return;
    if (abLoop != null) await mpv.setAbLoop(abLoop.a, abLoop.b);
  }

  /// libmpv for a libmpv-only call: hands the file over if AVPlayer has it, and waits until
  /// libmpv has loaded it (commands on a file need the file).
  Future<PlaybackEngine?> _mpvForCommand() async {
    if (_onAv) await _handOffToMpv();
    final handoff = _handoff;
    if (handoff != null) await handoff;
    final loaded = _carryLoaded;
    if (loaded != null) {
      await loaded.future.timeout(handoffLoadTimeout, onTimeout: () {});
    }
    if (_disposed) return null;
    return identical(_active, _mpv) ? _mpv : null;
  }

  /// Waits out a handoff in progress, so transport calls reach the engine that has the file.
  Future<PlaybackEngine?> _settled() async {
    final handoff = _handoff;
    if (handoff != null) await handoff;
    return _active;
  }

  void _clearCarry() {
    _carry = null;
    _trackCarry = null;
    final loaded = _carryLoaded;
    _carryLoaded = null;
    if (loaded != null && !loaded.isCompleted) loaded.complete();
  }

  // ---- Observation

  void _onSnapshot(PlaybackEngine from, PlayerSnapshot s) {
    _lastOf[from] = s;
    if (!identical(from, _active)) return;
    if (_routing) {
      if (_activeGen != _openGen || s.status != PlaybackStatus.loading) return;
      _routing = false;
    }
    // A subtitle the user turned on, showing on AVPlayer while a style is set: iOS would draw it
    // in its own style, so libmpv takes the file and draws the chosen one. One AVFoundation turned
    // on by itself stays on AVPlayer (see [_userSubtitle]).
    if (identical(from, _av) &&
        _needsStyledSubtitles(s.tracks) &&
        s.status != PlaybackStatus.loading &&
        _activeGen == _openGen) {
      unawaited(_handOffToMpv());
    }
    var out = s;
    final carry = _carry;
    if (carry != null && identical(from, _mpv)) {
      if (s.status == PlaybackStatus.loading || s.duration <= Duration.zero) {
        // Until libmpv has the file, keep showing where AVPlayer was.
        out = s.copyWith(
          position: carry.position,
          duration: s.duration > Duration.zero ? s.duration : carry.duration,
        );
      } else {
        final tracks = _trackCarry;
        _carry = null;
        _trackCarry = null;
        final loaded = _carryLoaded;
        _carryLoaded = null;
        if (loaded != null && !loaded.isCompleted) loaded.complete();
        if (tracks != null) unawaited(_applyTrackCarry(from, tracks, s.tracks));
      }
    }
    _emit(out);
  }

  /// Selects in libmpv the audio and subtitle tracks AVPlayer had, where the ids map (AVPlayer's
  /// media-selection option index i is libmpv's track id i + 1).
  Future<void> _applyTrackCarry(PlaybackEngine mpv, _TrackCarry carry, TrackSelection tracks) async {
    final audio = carry.audio;
    if (audio != null && audio != tracks.selectedAudioTrackId && tracks.audioTracks.any((t) => t.id == audio)) {
      await mpv.setAudioTrack(audio);
    }
    if (carry.subtitleOff) {
      if (tracks.selectedSubtitleTrackId != null) await mpv.setSubtitleTrack('no');
    } else {
      final sub = carry.subtitle;
      if (sub != null && sub != tracks.selectedSubtitleTrackId && tracks.subtitleTracks.any((t) => t.id == sub)) {
        await mpv.setSubtitleTrack(sub);
      }
    }
  }

  void _emit(PlayerSnapshot s) {
    _current = _present(s);
    if (!_snapshotController.isClosed) _snapshotController.add(_current);
  }

  /// [s] with the settings as the player asked for them: AVPlayer reports neutral colors, filters
  /// and delays (it has none), and a handoff takes a moment, but the controls follow the request
  /// at once.
  PlayerSnapshot _present(PlayerSnapshot s) => s.copyWith(
        speed: _speed,
        volume: _volume,
        muted: _muted,
        adjust: _adjust,
        transform: _transform,
        subtitleStyle: _subtitleStyle,
        audioFilter: _audioFilter,
        audioDelay: _audioDelay,
        subtitleDelay: _subtitleDelay,
      );

  // ---- Transport

  @override
  Future<void> stop() async {
    _openGen++;
    _routing = false;
    _playIntent = false;
    _clearCarry();
    await _av?.stop();
    await _mpv?.stop();
  }

  @override
  Future<void> play() async {
    _playIntent = true;
    await (await _settled())?.play();
  }

  @override
  Future<void> pause() async {
    _playIntent = false;
    await (await _settled())?.pause();
  }

  @override
  Future<void> playOrPause() async => (await _settled())?.playOrPause();

  @override
  Future<void> seek(Duration position, {SeekMode mode = SeekMode.keyframe}) async =>
      (await _settled())?.seek(position, mode: mode);

  @override
  Future<void> seekBy(Duration delta) async {
    final target = _current.position + delta;
    await seek(target < Duration.zero ? Duration.zero : target);
  }

  @override
  Future<void> frameStep(int direction) async => (await _settled())?.frameStep(direction);

  // ---- Audio

  @override
  Future<void> setVolume(double percent) async {
    _volume = percent.clamp(0.0, 300.0);
    _emit(_current);
    // AVPlayer stops at 100 %: a boost is libmpv's.
    if (_volume > 100 && _onAv) await _handOffToMpv();
    await _setting('volume', _volume, (e) => e.setVolume(_volume));
  }

  @override
  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _emit(_current);
    await _setting('muted', muted, (e) => e.setMuted(muted));
  }

  @override
  Future<void> setAudioDelay(Duration delay) async {
    _audioDelay = delay;
    _emit(_current);
    if (delay != Duration.zero && _onAv) await _handOffToMpv();
    await _setting('audioDelay', delay, (e) => e.setAudioDelay(delay));
  }

  @override
  Future<void> setAudioTrack(String? id) async => (await _settled())?.setAudioTrack(id);

  @override
  Future<void> setAudioFilters(AudioFilter filter) async {
    _audioFilter = filter;
    _emit(_current);
    if (!isNeutralAudioFilter(filter) && _onAv) await _handOffToMpv();
    await _setting('audioFilter', filter, (e) => e.setAudioFilters(filter));
  }

  // ---- Video

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed.clamp(0.0625, 16.0);
    _emit(_current);
    // Out of AVPlayer's range: libmpv plays it (a rate the item caps comes back as a fallback).
    if (!avPlayerCanPlayRate(_speed) && _onAv) await _handOffToMpv();
    await _setting('speed', _speed, (e) => e.setSpeed(_speed));
  }

  @override
  Future<void> setVideoTrack(String? id) async => (await _settled())?.setVideoTrack(id);

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) async {
    _adjust = adjust;
    _emit(_current);
    if (!isNeutralVideoAdjust(adjust) && _onAv) await _handOffToMpv();
    await _setting('adjust', adjust, (e) => e.setVideoAdjust(adjust));
  }

  @override
  Future<void> setVideoTransform(VideoTransform t) async {
    _transform = t;
    _emit(_current);
    await _setting('transform', t, (e) => e.setVideoTransform(t));
  }

  @override
  Future<void> setDeinterlace(bool on) async {
    _deinterlace = on;
    _emit(_current);
    if (on && _onAv) await _handOffToMpv();
    await _setting('deinterlace', on, (e) => e.setDeinterlace(on));
  }

  @override
  Future<void> setHwdec(HwdecMode mode) async {
    _hwdec = mode;
    // AVPlayer always decodes in hardware: only software decoding needs libmpv.
    if (hwdecNeedsMpv(mode) && _onAv) await _handOffToMpv();
    await _setting('hwdec', mode, (e) => e.setHwdec(mode));
  }

  // ---- Subtitles

  @override
  Future<void> setSubtitleTrack(String? id) async {
    // 'auto' leaves the choice to the engine: not the user's pick.
    if (id != 'auto') _userSubtitle = id != null && id != 'no';
    await (await _settled())?.setSubtitleTrack(id);
  }

  @override
  Future<void> addSubtitleFile(String path, {bool select = true}) async {
    if (_active == null) return;
    await (await _mpvForCommand())?.addSubtitleFile(path, select: select);
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    _subtitleDelay = delay;
    _emit(_current);
    if (delay != Duration.zero && _onAv) await _handOffToMpv();
    await _setting('subtitleDelay', delay, (e) => e.setSubtitleDelay(delay));
  }

  @override
  Future<void> setSubtitleStyle(SubtitleStyle style) async {
    _subtitleStyle = style;
    _emit(_current);
    if (_onAv && _needsStyledSubtitles(_current.tracks)) await _handOffToMpv();
    await _setting('subtitleStyle', style, (e) => e.setSubtitleStyle(style));
  }

  @override
  Future<void> setSecondarySubtitleTrack(String? id) async {
    final on = id != null && id != 'no';
    if (on && _onAv) {
      await (await _mpvForCommand())?.setSecondarySubtitleTrack(id);
      return;
    }
    await (await _settled())?.setSecondarySubtitleTrack(id);
  }

  /// libmpv's only (AVPlayer's captions come from its own legible output). Sent to libmpv whether
  /// or not it plays now, and again by [_sync] to a libmpv created later; it never moves the file.
  @override
  Future<void> setEngineDrawsSubtitles(bool draws) async {
    _engineDrawsSubtitles = draws;
    final mpv = _mpv;
    if (mpv != null) await _send(mpv, 'engineSubtitles', draws, () => mpv.setEngineDrawsSubtitles(draws));
  }

  // ---- Picture in Picture (AVPlayer's; nothing on libmpv)

  @override
  Future<void> startPictureInPicture() async {
    if (_onAv) await _av!.startPictureInPicture();
  }

  @override
  Future<void> stopPictureInPicture() async {
    if (_onAv) await _av!.stopPictureInPicture();
  }

  @override
  Future<void> setAutoPictureInPicture(bool enabled) async {
    _autoPip = enabled;
    final av = _av;
    if (av != null) await _send(av, 'autoPip', enabled, () => av.setAutoPictureInPicture(enabled));
  }

  // ---- Misc

  @override
  Future<void> setAbLoop(Duration? a, Duration? b) async => (await _settled())?.setAbLoop(a, b);

  @override
  Future<Uint8List?> screenshot({bool includeSubtitles = true}) async =>
      (await _settled())?.screenshot(includeSubtitles: includeSubtitles);

  @override
  Future<T?> getProperty<T>(String name) async => (await _settled())?.getProperty<T>(name);

  @override
  Future<void> setProperty(String name, Object? value) async {
    if (_active == null) return;
    await (await _mpvForCommand())?.setProperty(name, value);
  }

  @override
  Future<void> command(List<String> args) async {
    if (_active == null) return;
    await (await _mpvForCommand())?.command(args);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _openGen++;
    _clearCarry();
    _textureSource?.removeListener(_onTexture);
    _textureSource = null;
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
    _active = null;
    // An engine still starting is disposed once it has started (not under its feet).
    for (final ready in [_mpvReady, _avReady]) {
      if (ready == null) continue;
      try {
        await (await ready).dispose();
      } catch (e) {
        _debug('engine dispose failed: ${e.runtimeType}');
      }
    }
    await _snapshotController.close();
    await _errorController.close();
    await _pipRestoreController.close();
    _textureId.dispose();
  }

  // Rule 30: never a URL, a path or a title.
  static void _debug(String message) {
    if (kDebugMode) debugPrint('[HybridPlaybackEngine] $message');
  }
}

/// Whether a local media file has a sidecar subtitle libmpv would load (see [findSidecarSubtitles]).
typedef SidecarSubtitleLookup = Future<bool> Function(String mediaPath, EngineConfig config);

/// Whether libmpv would load a sidecar subtitle for the local file [mediaPath] with [config]'s
/// `sub-auto` and `sub-file-paths`: a subtitle file ([isSidecarSubtitle]) next to it or in one of
/// those folders. Unreadable folders count as none.
Future<bool> findSidecarSubtitles(String mediaPath, EngineConfig config) async {
  if (config.subAuto == 'no') return false;
  final name = mediaPath.split('/').last;
  final seen = <String>{};
  for (final dir in sidecarSubtitleDirs(mediaPath, config.subFilePaths)) {
    if (!seen.add(dir.toLowerCase())) continue; // iOS file systems ignore case: subs == Subs.
    try {
      final folder = Directory(dir);
      if (!await folder.exists()) continue;
      await for (final entry in folder.list(followLinks: false)) {
        if (entry is Directory) continue;
        if (isSidecarSubtitle(name, entry.path.split('/').last, subAuto: config.subAuto)) return true;
      }
    } on FileSystemException {
      continue;
    }
  }
  return false;
}

/// Whether [adjust] leaves the picture as it is (AVPlayer can play it).
bool isNeutralVideoAdjust(VideoAdjust adjust) =>
    adjust.brightness == 0 && adjust.contrast == 0 && adjust.saturation == 0 && adjust.gamma == 0 && adjust.hue == 0;

/// Whether AVPlayer can play at [speed]: its native player takes 0.25x–4x (an item may cap it
/// lower; that comes back as an [AvFallback] `rate`).
bool avPlayerCanPlayRate(double speed) => speed >= 0.25 - 1e-9 && speed <= 4.0 + 1e-9;

/// Whether decoding [mode] needs libmpv: AVPlayer decodes in hardware, so only software decoding.
bool hwdecNeedsMpv(HwdecMode mode) => mode == HwdecMode.no;

/// Whether [style] is the default one (AVPlayer's subtitles keep iOS's caption style; any other
/// style needs libmpv).
bool isDefaultSubtitleStyle(SubtitleStyle style) {
  const d = SubtitleStyle.normal;
  return style.fontFamily == d.fontFamily &&
      style.fontSize == d.fontSize &&
      style.fontColor == d.fontColor &&
      style.borderColor == d.borderColor &&
      style.borderSize == d.borderSize &&
      style.backgroundColor == d.backgroundColor &&
      style.shadowOffset == d.shadowOffset &&
      style.verticalPosition == d.verticalPosition &&
      style.scale == d.scale &&
      style.assOverrideMode == d.assOverrideMode;
}

/// Whether [filter] leaves the sound as it is: a flat equalizer, no night mode, no loudness
/// normalization and automatic channels (AVPlayer can play it).
bool isNeutralAudioFilter(AudioFilter filter) =>
    filter.equalizerBands.every((b) => b.gain == 0) &&
    !filter.nightModeDrc &&
    !filter.loudnessNormalization &&
    filter.channelDownmix == 'auto';

/// Where AVPlayer was when a handoff started.
final class _Carry {
  const _Carry(this.position, this.duration);

  final Duration position;
  final Duration duration;
}

/// AVPlayer's track choice in libmpv ids.
final class _TrackCarry {
  const _TrackCarry({this.audio, this.subtitle, this.subtitleOff = false});

  factory _TrackCarry.from(TrackSelection tracks) => _TrackCarry(
        audio: _mpvId(tracks.selectedAudioTrackId),
        subtitle: _mpvId(tracks.selectedSubtitleTrackId),
        subtitleOff: tracks.subtitleTracks.isNotEmpty && tracks.selectedSubtitleTrackId == null,
      );

  final String? audio;
  final String? subtitle;
  final bool subtitleOff;

  static String? _mpvId(String? avId) {
    final index = avId == null ? null : int.tryParse(avId);
    return index == null || index < 0 ? null : '${index + 1}';
  }
}
