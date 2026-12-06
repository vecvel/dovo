import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_platform/dovo_platform.dart';
import '../library/file_actions/library_entry_media_item.dart' show resolveFileEntryForMedia;
import '../library/files/library_store_providers.dart' show libraryStoreProvider;
import '../library/library_providers.dart' show libraryControllerProvider;
import '../library/organise/organise_providers.dart' show recordLibraryOpenProvider;
import '../player/player_system_port.dart' show playerSystemPortProvider;
import '../player/resume_frames.dart' show resumeFrameStoreProvider;
import '../player/subtitle_default.dart';
import 'providers.dart';

class PlayerController extends Notifier<PlayerState> {
  PlayerController([
    this._overrideEngine,
    this._overrideSessionRepo,
    this._overrideLibraryRepo,
  ]);

  final PlaybackEngine? _overrideEngine;
  final SessionRepository? _overrideSessionRepo;
  final LibraryRepository? _overrideLibraryRepo;

  late final PlaybackEngine _engine = _overrideEngine ?? ref.watch(playbackEngineProvider);
  late final SessionRepository _sessionRepo = _overrideSessionRepo ?? ref.watch(sessionRepositoryProvider);
  late final LibraryRepository _libraryRepo = _overrideLibraryRepo ?? ref.watch(libraryRepositoryProvider);

  StreamSubscription<PlayerSnapshot>? _snapshotSub;
  StreamSubscription<PlayerError>? _errorSub;
  Timer? _resumeSaveTimer;
  Timer? _seekSaveTimer;
  Future<void>? _inFlightResumeSave;
  HwdecMode _hwdecMode = HwdecMode.autoSafe;
  bool _awaitingHistoryDuration = false;
  bool _reportedNoAudio = false;
  bool _playedSinceOpen = false;
  MediaRef? _lastMediaRef;
  Duration _lastPosition = Duration.zero;
  Duration _lastDuration = Duration.zero;

  /// Bumped by every [openMedia]; continuations of a superseded open bail out.
  int _openToken = 0;

  /// Snapshots queued before the engine reports the new file as loading still describe the
  /// previous one.
  bool _sawLoadSinceOpen = false;

  /// Whether position and duration describe [PlayerState.currentMediaRef] yet.
  bool _mediaLoaded = false;

  /// Whether the open video's subtitle was set: restored, defaulted or picked ([_settleSubtitle]).
  bool _subtitleSettled = false;

  /// FIX M-23 (QA-02): the position held across an unexplained reset to 0 while paused.
  ///
  /// While the player is paused by a command, its position only moves through this controller's
  /// own commands (seek, frame step, open, stop, play). mpv can still report `time-pos` 0 after a
  /// landed seek, for example when media_kit's `open` rewrites `videoVideoPlaylist-pos` and the file restarts
  /// late on a slow cold first launch. Such a report must not become the Edit handoff position,
  /// so [currentPosition] keeps the last real position until the engine reports a non-zero one.
  Duration? _heldPosition;

  /// Whether the last command can legitimately take the position to 0 (see [_heldPosition]).
  bool _zeroExplained = true;

  /// Whether [pause] was asked for since the last command that may start playback.
  bool _pauseRequested = false;

  /// Positions within this of 0 count as "at the start" for [_zeroExplained].
  static const Duration _nearStart = Duration(milliseconds: 50);

  /// Settings saves waiting out [_settingsSaveDelay], by what they save (the last one wins). The
  /// sliders that change them report every drag frame and have no change-end hook.
  final Map<String, Future<void> Function()> _pendingSaves = {};
  Timer? _settingsSaveTimer;
  static const Duration _settingsSaveDelay = Duration(milliseconds: 400);

  /// LNK-02: links saved into Dovo this run -> their library copy, by the link's `pathOrUri`.
  /// A link that keeps playing after its save finished stores its resume point, per-file values,
  /// history duration and resume frame under the copy (which Continue watching now lists).
  final Map<String, MediaRef> _savedCopies = {};

  HwdecMode get hwdecMode => _hwdecMode;

  /// LNK-02: from now on [link] stores its per-file values under [copy] (its Dovo library copy),
  /// also while it is still playing.
  void adoptSavedCopy(MediaRef link, MediaRef copy) {
    if (link.pathOrUri == copy.pathOrUri) return;
    _savedCopies[link.pathOrUri] = copy;
  }

  /// The media whose per-file values, history entry and resume frame stand for [media]: its saved
  /// copy ([adoptSavedCopy]), else [media] normalized so local/link items share one canonical
  /// [MediaRef.pathOrUri] key across Videos, Folders, Continue watching, and Video Playlists.
  MediaRef storageRefFor(MediaRef media) {
    final target = _savedCopies[media.pathOrUri] ?? media;
    if (target.pathOrUri.isNotEmpty && target.id != target.pathOrUri) {
      return target.copyWith(id: target.pathOrUri);
    }
    return target;
  }

  /// [storageRefFor] of the open media, or null.
  MediaRef? get _storedMedia {
    final media = state.currentMediaRef;
    return media == null ? null : storageRefFor(media);
  }

  /// The player's real current position: [PlayerState.position], except across an unexplained
  /// reset to 0 while paused (FIX M-23), when it is the position before that reset. The editor
  /// handoff and resume points use this.
  Duration get currentPosition => _heldPosition ?? state.position;

  @override
  PlayerState build() {
    ref.onDispose(_disposeController);
    _init();
    return const PlayerState();
  }

  void _init() {
    _snapshotSub = _engine.snapshots.listen(_handleSnapshot);
    _errorSub = _engine.errors.listen(_handleError);

    // Initial global settings: on mobile OS media volume owns 0–100 %, so start the engine at
    // unity (100 %) and never blast a saved boost or attenuate hardware volume at launch.
    final usesSystemVolume = ref.read(playerSystemPortProvider).supportsSystemVolume;
    final vol = usesSystemVolume ? 100.0 : _sessionRepo.getGlobalVolume();
    final speed = _sessionRepo.getGlobalSpeed();
    _engine.setVolume(vol);
    _engine.setSpeed(speed);
    // Before any file opens, so its first frame has them. A style alone never moves a file off
    // AVPlayer (only a subtitle the user turns on does); a lasting audio filter plays on libmpv.
    final subtitleStyle = _sessionRepo.getSubtitleStyle();
    if (!isDefaultSubtitleStyle(subtitleStyle)) _engine.setSubtitleStyle(subtitleStyle);
    final audioFilter = _sessionRepo.getAudioFilter();
    if (!isNeutralAudioFilter(audioFilter)) _engine.setAudioFilters(audioFilter);

    // Periodic resume save every 5s
    _resumeSaveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveCurrentResume();
    });
  }

  void _handleSnapshot(PlayerSnapshot s) {
    if (_openToken > 0 && !_sawLoadSinceOpen) {
      if (s.status != PlaybackStatus.loading) return;
      _sawLoadSinceOpen = true;
    }
    // Idle is no file open: an engine that lists a file it hasn't opened yet ignores commands on it.
    if (!_mediaLoaded &&
        s.status != PlaybackStatus.loading &&
        s.status != PlaybackStatus.idle &&
        s.duration > Duration.zero) {
      _mediaLoaded = true;
    }
    if (s.status == PlaybackStatus.playing) _playedSinceOpen = true;
    _trackHeldPosition(s);
    final wasEnded = state.status == PlaybackStatus.ended;
    final nextStatus = state.status == PlaybackStatus.error && state.error != null
        ? PlaybackStatus.error
        : s.status;

    // Handle sleep inhibitor
    if (nextStatus == PlaybackStatus.playing && state.status != PlaybackStatus.playing) {
      PlatformBridge.setSleepInhibited(true);
    } else if (nextStatus != PlaybackStatus.playing && state.status == PlaybackStatus.playing) {
      PlatformBridge.setSleepInhibited(false);
    }

    _lastPosition = s.position;
    _lastDuration = s.duration;
    state = state.copyWith(
      status: nextStatus,
      position: s.position,
      duration: s.duration,
      cacheEnd: s.cacheEnd,
      speed: s.speed,
      volume: s.volume,
      muted: s.muted,
      tracks: s.tracks,
      chapters: s.chapters,
      adjust: s.adjust,
      transform: s.transform,
      subtitleStyle: s.subtitleStyle,
      audioFilter: s.audioFilter,
      subtitleDelay: s.subtitleDelay,
      audioDelay: s.audioDelay,
      abLoop: s.abLoop,
      stats: s.stats,
    );
    _syncHistoryDuration();
    _settleSubtitle(s.tracks);

    // Position updates keep arriving at EOF; record completion and advance the queue once.
    if (s.status == PlaybackStatus.ended && !wasEnded) {
      unawaited(_handlePlaybackEnded());
      ref.read(queueControllerProvider.notifier).onPlaybackEnded();
    }
  }

  /// Once the open video's tracks are known, shows the subtitle chosen for it last time, else the
  /// one its flags and the device's language call for ([initialSubtitleTrack]).
  void _settleSubtitle(TrackSelection tracks) {
    if (_subtitleSettled || !_mediaLoaded || (tracks.videoTracks.isEmpty && tracks.audioTracks.isEmpty)) return;
    final media = _storedMedia;
    if (media == null) return;
    _subtitleSettled = true;
    final target = initialSubtitleTrack(
      tracks,
      saved: _sessionRepo.getSubtitleChoice(media.id),
      deviceLanguage: ref.read(deviceLanguageProvider),
    );
    if (target != null) unawaited(_engine.setSubtitleTrack(target));
  }

  /// FIX M-23: see [_heldPosition].
  void _trackHeldPosition(PlayerSnapshot s) {
    final steady = _mediaLoaded &&
        _pauseRequested &&
        s.status != PlaybackStatus.playing &&
        s.status != PlaybackStatus.loading &&
        s.status != PlaybackStatus.idle &&
        s.status != PlaybackStatus.ended;
    if (!steady) {
      _heldPosition = null;
      return;
    }
    if (s.position > Duration.zero) {
      _heldPosition = null;
      _zeroExplained = false;
      return;
    }
    final before = currentPosition;
    if (_zeroExplained || before <= Duration.zero || _heldPosition != null) return;
    _heldPosition = before;
    if (kDebugMode) {
      debugPrint('[PlayerController] Unexplained position reset to 0 while paused; holding ${before.inMicroseconds} us');
    }
  }

  /// A command that may move the position anywhere, 0 included.
  void _positionMayReset() {
    _zeroExplained = true;
    _heldPosition = null;
  }

  /// A seek towards [target]: only a target near the start explains a later 0.
  void _seekingTo(Duration target) {
    _heldPosition = null;
    _zeroExplained = target <= _nearStart;
  }

  void _handleError(PlayerError err) {
    if (err is PlaybackWarning) return;
    // Unclassified mpv errors after playback started (e.g. an undecodable extra track) don't stop the video.
    if (err is GenericPlayerError && _playedSinceOpen) {
      debugPrint('[PlayerController] Ignoring non-fatal error during playback: ${err.message}');
      return;
    }
    if (err is AudioOutputUnavailable) {
      if (_reportedNoAudio) return;
      _reportedNoAudio = true;
    }
    final isFatal = err is! AudioOutputUnavailable && err is! DecoderInitFailed;
    if (isFatal) {
      PlatformBridge.setSleepInhibited(false);
      _engine.pause();
    }
    state = state.copyWith(
      error: err,
      status: isFatal ? PlaybackStatus.error : state.status,
    );
  }

  void _syncHistoryDuration() {
    final media = _storedMedia;
    final duration = state.duration;
    if (!_awaitingHistoryDuration || !_mediaLoaded || media == null || !media.recordHistory || duration <= Duration.zero) {
      return;
    }
    _awaitingHistoryDuration = false;
    _libraryRepo.updateHistoryDuration(media.pathOrUri, duration);
  }

  Future<void> _persistResume({
    MediaRef? media,
    Duration? position,
    Duration? duration,
    bool completed = false,
  }) {
    final target = media ?? _lastMediaRef;
    final total = duration ?? _lastDuration;
    if (target == null || !target.recordHistory || !_mediaLoaded || total <= Duration.zero) {
      return _inFlightResumeSave ?? Future.value();
    }
    final stored = storageRefFor(target);
    final pos = position ?? (_heldPosition ?? _lastPosition);
    final future = _sessionRepo.saveResumePosition(
      stored.id,
      pos,
      total,
      completed: completed,
    );
    _inFlightResumeSave = future;
    future.whenComplete(() {
      if (identical(_inFlightResumeSave, future)) _inFlightResumeSave = null;
    });
    return future;
  }

  void _saveCurrentResume() {
    unawaited(_persistResume());
  }

  void _scheduleSeekSave() {
    _seekSaveTimer?.cancel();
    _seekSaveTimer = Timer(const Duration(milliseconds: 250), _saveCurrentResume);
  }

  Future<void> _handlePlaybackEnded() async {
    _seekSaveTimer?.cancel();
    _seekSaveTimer = null;
    final media = _lastMediaRef;
    final total = _lastDuration;
    if (media == null || !media.recordHistory || !_mediaLoaded || total <= Duration.zero) {
      return;
    }
    final stored = storageRefFor(media);
    final repeatOne = ref.mounted && ref.read(queueControllerProvider).repeatMode == RepeatMode.one;
    await _persistResume(media: media, position: total, duration: total, completed: true);
    if (!repeatOne) {
      await _libraryRepo.removeFromHistory(stored.pathOrUri);
      if (ref.mounted) {
        await ref.read(resumeFrameStoreProvider)?.remove(stored.pathOrUri);
      }
    }
    if (ref.mounted && ref.read(libraryControllerProvider.exists)) {
      await ref.read(libraryControllerProvider.notifier).refresh();
    }
  }

  /// Flushes and awaits the current resume point (e.g. before backgrounding or leaving the player).
  Future<void> saveResumePoint({Duration? position}) {
    _seekSaveTimer?.cancel();
    _seekSaveTimer = null;
    return _persistResume(position: position);
  }

  Future<void> openMedia(MediaRef media, {Duration? startAt}) async {
    final token = ++_openToken;
    _seekSaveTimer?.cancel();
    _seekSaveTimer = null;
    _flushSettingsSaves();
    _saveCurrentResume();
    _positionMayReset();
    _pauseRequested = false;
    _playedSinceOpen = false;
    _sawLoadSinceOpen = false;
    _mediaLoaded = false;
    _subtitleSettled = false;
    _awaitingHistoryDuration = false;
    _lastMediaRef = media;
    _lastPosition = Duration.zero;
    _lastDuration = Duration.zero;

    state = state.copyWith(
      currentMediaRef: media,
      currentSource: media.isRemote
          ? MediaSource.network(media.pathOrUri, title: media.title)
          : MediaSource.file(media.pathOrUri, title: media.title),
      status: PlaybackStatus.loading,
      position: Duration.zero,
      duration: Duration.zero,
      error: null,
    );

    // Check for saved resume position if startAt is null
    final stored = storageRefFor(media);
    if (media.recordHistory && media.id != stored.id && _sessionRepo.getResumeInfo(stored.id) == null) {
      await _sessionRepo.moveMediaValues(media.id, stored.id);
      if (token != _openToken) return;
    }
    final resumePos = startAt ?? (media.recordHistory ? _sessionRepo.getResumePosition(stored.id, media.duration) : null);

    await _engine.open(
      state.currentSource!,
      startAt: resumePos,
    );
    if (token != _openToken) return;
    if (_pauseRequested) {
      await _engine.pause();
      if (token != _openToken) return;
    }

    // Per-file preferences; defaults too, since mpv keeps the previous file's values.
    await _engine.setSubtitleDelay(_sessionRepo.getSubtitleDelay(stored.id));
    await _engine.setAudioDelay(_sessionRepo.getAudioDelay(stored.id));
    await _engine.setVideoAdjust(_sessionRepo.getVideoAdjust(stored.id));
    await _engine.setVideoTransform(_sessionRepo.getVideoTransform(stored.id));
    if (token != _openToken) return;

    // Sidecar subtitles (file.srt, Subs/file.en.srt) are loaded by mpv's sub-auto.

    // Recents lists a library file however it was opened (its row, Continue watching, a video
    // playlist, the queue).
    unawaited(_recordRecentOpen(media));

    if (stored.recordHistory) {
      await _libraryRepo.recordPlayed(stored);
      if (token != _openToken) return;
      _awaitingHistoryDuration = true;
      _syncHistoryDuration();
    }
  }

  /// Marks [media] opened in Recents when it is a Dovo library file; a failed write is ignored.
  Future<void> _recordRecentOpen(MediaRef media) async {
    if (!ref.mounted) return;
    final entry = resolveFileEntryForMedia(ref.read(libraryStoreProvider), _libraryRepo, media);
    if (entry == null || entry.isTrashed) return;
    try {
      await ref.read(recordLibraryOpenProvider)(entry.id);
    } on Object {
      // Recents is a convenience: playback goes on without it.
    }
  }

  Future<void> togglePlay() {
    _pauseRequested = false;
    _positionMayReset();
    if (state.status == PlaybackStatus.error && state.currentMediaRef != null) {
      return openMedia(state.currentMediaRef!);
    }
    return _engine.playOrPause();
  }

  Future<void> play() {
    _pauseRequested = false;
    _positionMayReset();
    if (state.status == PlaybackStatus.error && state.currentMediaRef != null) {
      return openMedia(state.currentMediaRef!);
    }
    return _engine.play();
  }

  Future<void> pause() {
    _pauseRequested = true;
    _seekSaveTimer?.cancel();
    _seekSaveTimer = null;
    _saveCurrentResume();
    return _engine.pause();
  }

  Future<void> stop() {
    _positionMayReset();
    return _engine.stop();
  }

  Future<void> stopAndClear() async {
    _openToken++;
    _seekSaveTimer?.cancel();
    _seekSaveTimer = null;
    _saveCurrentResume();
    _lastMediaRef = null;
    _lastPosition = Duration.zero;
    _lastDuration = Duration.zero;
    _positionMayReset();
    await _engine.stop();
    PlatformBridge.setSleepInhibited(false);
    state = state.copyWith(
      currentMediaRef: null,
      currentSource: null,
      status: PlaybackStatus.idle,
      position: Duration.zero,
      duration: Duration.zero,
      error: null,
    );
  }

  /// Resets the live resume state if [media] is currently loaded, so clearing watch progress takes
  /// effect immediately without leaving a stale held position or re-saving on close.
  Future<void> clearLiveResume(MediaRef media) async {
    final current = state.currentMediaRef;
    if (current == null || canonicalMediaKey(current) != canonicalMediaKey(media)) return;
    _heldPosition = null;
    _lastPosition = Duration.zero;
    _zeroExplained = true;
    if (state.status == PlaybackStatus.ended) {
      await _engine.stop();
      state = state.copyWith(
        currentMediaRef: null,
        currentSource: null,
        status: PlaybackStatus.idle,
        position: Duration.zero,
        duration: Duration.zero,
      );
      return;
    }
    state = state.copyWith(position: Duration.zero);
    if (state.status == PlaybackStatus.paused) {
      await _engine.seek(Duration.zero);
    }
  }

  Future<void> seek(Duration pos, {SeekMode mode = SeekMode.keyframe}) {
    _seekingTo(pos);
    _lastPosition = pos;
    _scheduleSeekSave();
    return _engine.seek(pos, mode: mode);
  }

  /// Relative to [currentPosition], so a held position (FIX M-23) is the base, not a stray 0.
  Future<void> seekBy(Duration delta) {
    final target = currentPosition + delta;
    return seek(target < Duration.zero ? Duration.zero : target);
  }

  Future<void> frameStep(int direction) {
    if (direction < 0) {
      _seekingTo(currentPosition - _nearStart);
    } else {
      _seekingTo(currentPosition + _nearStart * 2);
    }
    _scheduleSeekSave();
    return _engine.frameStep(direction);
  }

  Future<void> setVolume(double vol) async {
    await _engine.setVolume(vol);
    await _sessionRepo.saveGlobalVolume(vol);
  }

  Future<void> setVolumeDelta(double delta) async {
    final nextVol = (state.volume + delta).clamp(0.0, 300.0);
    await setVolume(nextVol);
  }

  Future<void> toggleMute() => _engine.setMuted(!state.muted);

  Future<void> setSpeed(double speed) async {
    await _engine.setSpeed(speed);
    await _sessionRepo.saveGlobalSpeed(speed);
  }

  Future<void> setSpeedDelta(double delta) async {
    final nextSpeed = (state.speed + delta).clamp(0.1, 16.0);
    await setSpeed(nextSpeed);
  }

  Future<void> setAudioTrack(String? id) => _engine.setAudioTrack(id);
  Future<void> setVideoTrack(String? id) => _engine.setVideoTrack(id);
  /// Shows subtitle [id] ('no' for Off) and keeps the choice for this video.
  Future<void> setSubtitleTrack(String? id) async {
    // A pick made before the tracks settled wins over the restore.
    _subtitleSettled = true;
    final media = _storedMedia;
    if (media != null && id != null && id != 'auto') {
      final track = state.tracks.subtitleTracks.where((t) => t.id == id).firstOrNull;
      final choice = id == 'no' ? const SubtitleChoice.off() : SubtitleChoice.track(id, language: track?.validLanguage);
      unawaited(_sessionRepo.saveSubtitleChoice(media.id, choice));
    }
    await _engine.setSubtitleTrack(id);
  }
  Future<void> setSecondarySubtitleTrack(String? id) =>
      _engine.setSecondarySubtitleTrack(id);

  Future<void> setSubtitleDelay(Duration delay) async {
    await _engine.setSubtitleDelay(delay);
    if (_storedMedia case final media?) {
      await _sessionRepo.saveSubtitleDelay(media.id, delay);
    }
  }

  Future<void> setAudioDelay(Duration delay) async {
    await _engine.setAudioDelay(delay);
    if (_storedMedia case final media?) {
      await _sessionRepo.saveAudioDelay(media.id, delay);
    }
  }

  Future<void> setVideoAdjust(VideoAdjust adjust) async {
    await _engine.setVideoAdjust(adjust);
    if (_storedMedia case final media?) {
      await _sessionRepo.saveVideoAdjust(media.id, adjust);
    }
  }

  Future<void> setHwdec(HwdecMode mode) {
    _hwdecMode = mode;
    return _engine.setHwdec(mode);
  }

  /// Aspect ratio and zoom, kept per file like colours and delays.
  Future<void> setVideoTransform(VideoTransform t) async {
    final media = _storedMedia;
    if (media != null) {
      final id = media.id;
      _scheduleSave('transform:$id', () => _sessionRepo.saveVideoTransform(id, t));
    }
    await _engine.setVideoTransform(t);
  }

  /// The equalizer (and so its preset), night mode and loudness, kept for every file.
  Future<void> setAudioFilters(AudioFilter filter) async {
    _scheduleSave('audioFilter', () => _sessionRepo.saveAudioFilter(filter));
    await _engine.setAudioFilters(filter);
  }

  /// The subtitle style, kept for every file.
  Future<void> setSubtitleStyle(SubtitleStyle style) async {
    _scheduleSave('subtitleStyle', () => _sessionRepo.saveSubtitleStyle(style));
    await _engine.setSubtitleStyle(style);
  }

  void _scheduleSave(String key, Future<void> Function() save) {
    _pendingSaves[key] = save;
    _settingsSaveTimer?.cancel();
    _settingsSaveTimer = Timer(_settingsSaveDelay, _flushSettingsSaves);
  }

  /// Writes the settings saves still waiting (before another file opens, and on dispose).
  void _flushSettingsSaves() {
    _settingsSaveTimer?.cancel();
    _settingsSaveTimer = null;
    if (_pendingSaves.isEmpty) return;
    final saves = _pendingSaves.values.toList();
    _pendingSaves.clear();
    for (final save in saves) {
      unawaited(save());
    }
  }

  Future<void> setAbLoop(Duration? a, Duration? b) => _engine.setAbLoop(a, b);

  Future<void> toggleFullscreen() async {
    final nextMode = state.viewMode == ViewMode.fullscreen
        ? ViewMode.windowed
        : ViewMode.fullscreen;
    state = state.copyWith(viewMode: nextMode);
    await PlatformBridge.setFullscreen(nextMode == ViewMode.fullscreen);
  }

  Future<void> exitFullscreen() async {
    if (state.viewMode != ViewMode.fullscreen) return;
    state = state.copyWith(viewMode: ViewMode.windowed);
    await PlatformBridge.setFullscreen(false);
  }

  /// Mirrors a fullscreen change the window made on its own (e.g. through the OS).
  void syncFullscreen(bool fullscreen) {
    if ((state.viewMode == ViewMode.fullscreen) == fullscreen) return;
    state = state.copyWith(viewMode: fullscreen ? ViewMode.fullscreen : ViewMode.windowed);
  }

  Future<void> toggleAlwaysOnTop() async {
    final next = !state.isAlwaysOnTop;
    state = state.copyWith(isAlwaysOnTop: next);
    await PlatformBridge.setAlwaysOnTop(next);
  }

  Future<Uint8List?> captureScreenshot({bool includeSubtitles = true}) =>
      _engine.screenshot(includeSubtitles: includeSubtitles);

  // ---- Editor handoff (ARCH §17.1, ux.md §4.6). `dovo_features` never imports the editor; the
  // app root adapts these calls to the editor launcher's port.

  /// Pauses (and with [PlayerHandoffMode.release] stops the engine) and returns where to come back
  /// to, or null when nothing is open. [position] overrides the current position (the Edit
  /// request's snapshot).
  Future<PlayerResumeToken?> suspendForEditor(PlayerHandoffMode mode, {Duration? position}) async {
    final media = state.currentMediaRef;
    if (media == null) return null;
    final wasPlaying = state.isPlaying;
    final at = position ?? currentPosition;
    await pause();
    _saveCurrentResume();
    final release = mode == PlayerHandoffMode.release;
    if (release) {
      // A superseded open must not resume behind the editor.
      _openToken++;
      await _engine.stop();
      PlatformBridge.setSleepInhibited(false);
    }
    return PlayerResumeToken(media: media, position: at, released: release, wasPlaying: wasPlaying);
  }

  /// Restores the player after the editor closed: the same media, paused at the original position
  /// (a released engine reopens the file there). Playback never starts on its own.
  Future<void> resumeAfterEditor(PlayerResumeToken token) async {
    if (token.released) {
      final current = state.currentMediaRef;
      // The queue moved on (e.g. the item was removed): nothing to restore.
      if (current != null && current.id != token.media.id) return;
      // mpv keeps `pause` across loads, so the reopened file starts paused.
      await pause();
      await openMedia(token.media, startAt: token.position);
      await pause();
      return;
    }
    await pause();
    if (state.currentMediaRef?.id != token.media.id) return;
    final drift = (state.position - token.position).abs();
    if (drift > const Duration(milliseconds: 40)) await seek(token.position, mode: SeekMode.exact);
  }

  void _disposeController() {
    _flushSettingsSaves();
    _seekSaveTimer?.cancel();
    _resumeSaveTimer?.cancel();
    _saveCurrentResume();
    _snapshotSub?.cancel();
    _errorSub?.cancel();
  }
}

// -------------------------------------------------------------------------------------------------
// Editor handoff (ARCH §17.1, ux.md §4.6)
// -------------------------------------------------------------------------------------------------

/// How the player steps aside while the video editor is open (ux.md §4.6).
enum PlayerHandoffMode {
  /// Pause and keep the engine loaded, so returning is instant.
  pause,

  /// Pause, save the resume point and stop the engine, so the editor's decoders get the hardware
  /// and memory (low-memory devices). The queue keeps the item, so Home still shows it.
  release,
}

/// Where the player was when the editor opened; [PlayerController.resumeAfterEditor] restores it.
@immutable
final class PlayerResumeToken {
  /// Creates a token.
  const PlayerResumeToken({
    required this.media,
    required this.position,
    required this.released,
    this.wasPlaying = false,
  });

  /// The media that was showing.
  final MediaRef media;

  /// The playback position when the editor opened.
  final Duration position;

  /// Whether the engine was stopped ([PlayerHandoffMode.release]).
  final bool released;

  /// Whether it was playing before the handoff (playback is never restarted on return).
  final bool wasPlaying;

  @override
  String toString() => 'PlayerResumeToken(${position.inMilliseconds} ms, released: $released)';
}
