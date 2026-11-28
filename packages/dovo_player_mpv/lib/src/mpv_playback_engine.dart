import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'mpv_events.dart';

class MpvPlaybackEngine implements PlaybackEngine {
  MpvPlaybackEngine({this.subtitleFontAssets = const []});

  /// Whether media_kit draws video through its GPU path. On iPhone and iPad that path is OpenGL ES,
  /// which shows no picture on current iOS (sound plays, the texture stays black), so iOS uses
  /// media_kit's software output; decoding stays on the hardware through [hwdecFor].
  static bool get useHardwareVideoOutput => !Platform.isIOS;

  /// The mpv `hwdec` value for a requested [mode] on this platform. With the software output the
  /// hardware decoder must copy frames back to memory, so the automatic modes become
  /// `videotoolbox-copy` on iOS; `no` stays software decoding.
  static String hwdecFor(String mode) => !useHardwareVideoOutput && mode.startsWith('auto') ? 'videotoolbox-copy' : mode;

  /// Whether libmpv applies the color adjustments (brightness, contrast, saturation, gamma, hue)
  /// itself. Its GPU output does; the software output (iOS, [useHardwareVideoOutput] false) has no
  /// video equalizer, and this libmpv build has no `eq`/`hue` filters, so the player's viewport
  /// draws them over the picture instead.
  static bool get appliesVideoAdjust => useHardwareVideoOutput;

  /// Whether libmpv draws the subtitles itself (libass, with the bundled fonts), so the player's
  /// subtitle style (font, size, color, outline, box, position) shows on screen. Without it
  /// media_kit hides libmpv's subtitles and its Flutter subtitle view draws plain white text that
  /// ignores the style. Android keeps that view: its libass finds no system font.
  static bool get drawsSubtitles => !Platform.isAndroid;

  /// Whether the bundled libavfilter has the dynamics filters night mode (`dynaudnorm`) and loudness
  /// normalization (`loudnorm`) need. The iOS and macOS builds of media_kit's libmpv carry only
  /// `equalizer` among audio filters, so those two are unavailable there.
  static bool get supportsAudioDynamics => !Platform.isIOS && !Platform.isMacOS;

  /// The libmpv `af` chain for [filter]: one `equalizer` per band that is not flat (octave wide,
  /// the filter every libmpv build carries), then the dynamics filters when [dynamics] is on.
  /// Empty for a neutral filter.
  static String audioFilterChain(AudioFilter filter, {bool dynamics = true}) {
    final af = <String>[
      for (final band in filter.equalizerBands)
        if (band.gain.abs() >= 0.05) 'lavfi=[equalizer=f=${band.frequency}:t=o:w=1:g=${band.gain.toStringAsFixed(1)}]',
      if (dynamics && filter.nightModeDrc) 'lavfi=[dynaudnorm]',
      if (dynamics && filter.loudnessNormalization) 'lavfi=[loudnorm=I=-16]',
    ];
    return af.join(',');
  }

  /// libmpv's `#AARRGGBB` for an ARGB [color].
  static String mpvColor(int color) => '#${(color & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0').toUpperCase()}';

  /// Font files (asset keys) that subtitles and the OSD render with, so they use the app's own
  /// typeface rather than whatever the system has installed.
  final List<String> subtitleFontAssets;

  mk.Player? _player;
  mkv.VideoController? _videoController;

  final StreamController<PlayerSnapshot> _snapshotController =
      StreamController<PlayerSnapshot>.broadcast();
  final StreamController<PlayerError> _errorController =
      StreamController<PlayerError>.broadcast();

  final ValueNotifier<int?> _textureIdNotifier = ValueNotifier<int?>(null);

  PlayerSnapshot _currentSnapshot = const PlayerSnapshot();
  Timer? _statsTimer;
  final List<StreamSubscription> _subscriptions = [];

  bool _isDisposed = false;
  bool _playing = false;
  bool _buffering = false;
  bool _completed = false;

  /// Between [open] and [stop]: only then do the diagnostics polls run.
  bool _hasFile = false;

  @override
  ValueListenable<int?> get textureId => _textureIdNotifier;

  @override
  mkv.VideoController? get videoController => _videoController;

  @override
  Stream<PlayerSnapshot> get snapshots => _snapshotController.stream;

  @override
  Stream<PlayerError> get errors => _errorController.stream;

  @override
  Stream<void> get pipRestoreRequests => const Stream.empty();

  @override
  Future<void> initialize({EngineConfig config = EngineConfig.defaultDesktop}) async {
    mk.MediaKit.ensureInitialized();

    final playerConfig = mk.PlayerConfiguration(
      title: 'Dovo',
      ready: () {
        debugPrint('[MpvPlaybackEngine] libmpv is ready');
      },
      bufferSize: config.demuxerMaxBytes,
      libass: drawsSubtitles,
      logLevel: _diag ? mk.MPVLogLevel.v : mk.MPVLogLevel.warn,
    );

    _player = mk.Player(configuration: playerConfig);
    if (_diag) unawaited(_startDiag());
    _videoController = mkv.VideoController(
      _player!,
      configuration: mkv.VideoControllerConfiguration(enableHardwareAcceleration: useHardwareVideoOutput),
    );

    // Not awaited: media_kit's setProperty waits for the VideoController's
    // native texture, which is only created once the Video widget mounts after
    // runApp(). Awaiting here deadlocks startup.
    unawaited(_configureMpv(config));

    _wireSubscriptions();
  }

  /// Copies [subtitleFontAssets] to a real folder (libass can't read the asset bundle) and points
  /// mpv at it. Kept out of the cache folders, which the Storage tool may clear.
  Future<void> _installSubtitleFonts() async {
    if (subtitleFontAssets.isEmpty) return;
    try {
      final dir = Directory('${(await getApplicationSupportDirectory()).path}/fonts');
      await dir.create(recursive: true);
      for (final asset in subtitleFontAssets) {
        final file = File('${dir.path}/${asset.split('/').last}');
        if (await file.exists()) continue;
        final data = await rootBundle.load(asset);
        await file.writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), flush: true);
      }
      await setProperty('sub-fonts-dir', dir.path);
      await setProperty('osd-fonts-dir', dir.path);
      // Used until a SubtitleStyle is applied; the style's default is the same family.
      await setProperty('sub-font', const SubtitleStyle().fontFamily);
      await setProperty('osd-font', const SubtitleStyle().fontFamily);
    } catch (e) {
      debugPrint('[MpvPlaybackEngine] Subtitle fonts unavailable: $e');
    }
  }

  Future<void> _configureMpv(EngineConfig config) async {
    if (_player == null) return;
    await _installSubtitleFonts();
    try {
      await setProperty('keep-open', 'yes');
      await setProperty('osc', 'no');
      await setProperty('osd-level', '0');
      await setProperty('input-default-bindings', 'no');
      await setProperty('volume-max', '${config.volumeMax}');
      await setProperty('audio-pitch-correction', 'yes');
      await setProperty('sub-auto', config.subAuto);
      await setProperty('sub-file-paths', config.subFilePaths.join(':'));
      await setProperty('audio-file-auto', config.audioFileAuto);
      await setProperty('demuxer-max-bytes', '${config.demuxerMaxBytes}');
      await setProperty('demuxer-readahead-secs', '${config.demuxerReadaheadSecs}');
      await setProperty('hwdec', hwdecFor(config.hwdec));
    } catch (e) {
      debugPrint('[MpvPlaybackEngine] Note: mpv initial options config: $e');
    }
  }

  // Development diagnostics (--dart-define=DOVO_MPV_DIAG=true): mpv's log and the video state
  // every 2 s go to <Application Support>/mpv_diag.log, to read off a device. Never in a release.
  static const bool _diag = bool.fromEnvironment('DOVO_MPV_DIAG');

  // Whether [selectUnselectedTracks] ran for the open file (once, right after its tracks arrive).
  bool _tracksChecked = false;

  Future<void> _startDiag() async {
    final f = File('${(await getApplicationSupportDirectory()).path}/mpv_diag.log');
    final sink = f.openWrite(mode: FileMode.append);
    sink.writeln('--- start ${DateTime.now().toIso8601String()} hwOutput=$useHardwareVideoOutput');
    _subscriptions.add(_player!.stream.log.listen((l) => sink.writeln('[${l.level}] ${l.prefix}: ${l.text.trim()}')));
    _subscriptions.add(_player!.stream.error.listen((e) => sink.writeln('[ERROR] $e')));
    _videoController!.id.addListener(() => sink.writeln('[texture] id=${_videoController!.id.value}'));
    Timer.periodic(const Duration(seconds: 2), (t) async {
      if (_isDisposed) return t.cancel();
      final props = <String>[];
      for (final n in ['video-codec', 'hwdec-current', 'current-vo', 'vo-configured', 'video-params/pixelformat', 'video-params/w', 'video-out-params/w', 'vid', 'estimated-vf-fps', 'frame-drop-count', 'time-pos']) {
        String v;
        try {
          final dynamic platform = _player?.platform;
          v = '${await platform?.getProperty(n)}';
        } catch (e) {
          v = 'ERR';
        }
        props.add('$n=$v');
      }
      sink.writeln('[state] rect=${_videoController!.rect.value} ${props.join(' ')}');
      await sink.flush();
    });
  }

  void _wireSubscriptions() {
    if (_player == null) return;

    _subscriptions.add(_player!.stream.playing.listen((playing) {
      _playing = playing;
      if (playing) _completed = false;
      _emitTransportStatus();
    }));

    _subscriptions.add(_player!.stream.buffering.listen((buffering) {
      _buffering = buffering;
      _emitTransportStatus();
    }));

    _subscriptions.add(_player!.stream.completed.listen((completed) {
      _completed = completed;
      _emitTransportStatus();
    }));

    _subscriptions.add(_player!.stream.position.listen((pos) {
      _countAbLoop(_currentSnapshot.position, pos);
      _emitSnapshot(_currentSnapshot = _cloneWith(position: pos));
    }));

    _subscriptions.add(_player!.stream.duration.listen((dur) {
      _emitSnapshot(_currentSnapshot = _cloneWith(duration: dur));
    }));

    _subscriptions.add(_player!.stream.buffer.listen((buf) {
      _emitSnapshot(_currentSnapshot = _cloneWith(cacheEnd: buf));
    }));

    _subscriptions.add(_player!.stream.volume.listen((vol) {
      _emitSnapshot(_currentSnapshot = _cloneWith(volume: vol));
    }));

    _subscriptions.add(_player!.stream.rate.listen((rate) {
      _emitSnapshot(_currentSnapshot = _cloneWith(speed: rate));
    }));

    _subscriptions.add(_player!.stream.tracks.listen((tracks) {
      _mapTracks(tracks);
      final dynamic native = _player?.platform;
      if (native != null && !_tracksChecked && tracks.video.length + tracks.audio.length > 4) {
        _tracksChecked = true;
        unawaited(selectUnselectedTracks(native));
      }
    }));

    _subscriptions.add(_player!.stream.track.listen((track) {
      _updateActiveTracks(track);
    }));

    _subscriptions.add(_player!.stream.error.listen((err) {
      debugPrint('[MpvPlaybackEngine] Player error: $err');
      _errorController.add(classifyMpvError(err));
    }));
  }

  void _emitTransportStatus() {
    _emitSnapshot(_currentSnapshot = _cloneWith(
      status: mpvTransportStatus(playing: _playing, buffering: _buffering, completed: _completed),
    ));
  }

  /// media_kit only reports `completed` while its play state is unlocked, so EOF reached after a
  /// pause-and-seek would otherwise go unnoticed.
  void _syncEndOfFile(bool eofReached) {
    final status = _currentSnapshot.status;
    if (eofReached == _completed || status == PlaybackStatus.loading || status == PlaybackStatus.idle) return;
    if (eofReached && _playing) return;
    _completed = eofReached;
    _emitTransportStatus();
  }

  /// mpv loops natively via ab-loop-a/b, but only clips at B when playback was before B once B
  /// was set; anything that still runs well past B is sent back here. Also counts the loops.
  void _countAbLoop(Duration previous, Duration pos) {
    final loop = _currentSnapshot.abLoop;
    final b = loop?.b;
    if (loop == null || b == null) return;
    if (pos >= b + const Duration(milliseconds: 500)) {
      seek(loop.a, mode: SeekMode.exact);
      return;
    }
    if (previous >= b - const Duration(milliseconds: 500) && pos < previous && pos <= loop.a + const Duration(seconds: 1)) {
      _currentSnapshot = _cloneWith(abLoop: loop.copyWith(count: loop.count + 1));
    }
  }

  static const MethodChannel _systemChannel = MethodChannel('dovo/player_system');
  static final Map<String, String?> _androidLanguageCache = {};
  static const Set<String> _noLanguageCodes = {'und', 'mul', 'zxx', 'mis'};
  mk.Tracks? _lastMkTracks;

  static String? _mpvChannelLayout(int? ch) => switch (ch) {
        null || <= 0 => null,
        1 => 'Mono',
        2 => 'Stereo',
        3 => '2.1',
        6 => '5.1',
        7 => '6.1',
        8 => '7.1',
        10 => '5.1.4',
        12 => '7.1.4',
        _ => '$ch channels',
      };

  static String? _normalizedLangKey(String? code) {
    final trimmed = code?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final primary = trimmed.split(RegExp(r'[-_]')).first.toLowerCase();
    if (_noLanguageCodes.contains(primary)) return null;
    return trimmed;
  }

  String? _cachedLanguageName(String? code) {
    if (!Platform.isAndroid) return null;
    final key = _normalizedLangKey(code);
    if (key == null) return null;
    return _androidLanguageCache[key];
  }

  void _resolveAndroidLanguages(mk.Tracks mkTracks) {
    if (!Platform.isAndroid) return;
    final missing = <String>{};
    for (final t in [...mkTracks.audio, ...mkTracks.subtitle]) {
      final key = _normalizedLangKey(t.language);
      if (key != null && !_androidLanguageCache.containsKey(key)) missing.add(key);
    }
    if (missing.isEmpty) return;
    unawaited(_fetchAndroidLanguages(missing.toList()));
  }

  Future<void> _fetchAndroidLanguages(List<String> codes) async {
    try {
      final resolved = await _systemChannel.invokeMapMethod<String, String>(
        'resolveLanguages',
        {'codes': codes},
      );
      for (final c in codes) {
        final name = resolved?[c]?.trim();
        _androidLanguageCache[c] = (name == null || name.isEmpty) ? null : name;
      }
      if (!_isDisposed && _lastMkTracks != null) _mapTracks(_lastMkTracks!);
    } catch (_) {
      for (final c in codes) {
        _androidLanguageCache.putIfAbsent(c, () => null);
      }
    }
  }

  void _mapTracks(mk.Tracks mkTracks) {
    _lastMkTracks = mkTracks;
    _resolveAndroidLanguages(mkTracks);
    final videoTracks = mkTracks.video
        .where((t) => _isRealTrackId(t.id))
        .map((t) => MediaTrack(
              id: t.id,
              type: TrackType.video,
              title: t.title,
              language: t.language,
              codec: t.codec,
              width: t.w,
              height: t.h,
              fps: t.fps,
              bitrate: t.bitrate,
            ))
        .toList();

    final audioTracks = mkTracks.audio
        .where((t) => _isRealTrackId(t.id))
        .map((t) {
          final ch = int.tryParse(t.channels?.toString() ?? '');
          return MediaTrack(
            id: t.id,
            type: TrackType.audio,
            title: t.title,
            language: t.language,
            languageName: _cachedLanguageName(t.language),
            channelLayout: _mpvChannelLayout(ch),
            codec: t.codec,
            channels: ch,
            bitrate: t.bitrate,
          );
        })
        .toList();

    final subtitleTracks = mkTracks.subtitle
        .where((t) => _isRealTrackId(t.id))
        .map((t) => MediaTrack(
              id: t.id,
              type: TrackType.subtitle,
              title: t.title,
              language: t.language,
              languageName: _cachedLanguageName(t.language),
              codec: t.codec,
            ))
        .toList();

    final trackSelection = _currentSnapshot.tracks.copyWith(
      videoTracks: videoTracks,
      audioTracks: audioTracks,
      subtitleTracks: subtitleTracks,
    );

    _emitSnapshot(_currentSnapshot = _cloneWith(tracks: trackSelection));
  }

  // media_kit lists mpv's 'auto' and 'no' pseudo-tracks alongside the real ones.
  static bool _isRealTrackId(String id) => id != 'auto' && id != 'no';

  void _updateActiveTracks(mk.Track currentTrack) {
    final sel = _currentSnapshot.tracks.copyWith(
      selectedVideoTrackId: currentTrack.video.id,
      selectedAudioTrackId: currentTrack.audio.id,
      selectedSubtitleTrackId: currentTrack.subtitle.id,
    );
    _emitSnapshot(_currentSnapshot = _cloneWith(tracks: sel));
  }

  /// Polls the diagnostics while a file is open; [stop] and [dispose] end it, so a stopped libmpv
  /// (iOS keeps one around while AVPlayer plays) costs nothing.
  void _startStatsPolling() {
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      if (_player == null || _isDisposed || !_hasFile) return;
      try {
        final fps = await getProperty<double>('estimated-vf-fps') ?? 0.0;
        final dropped = await getProperty<int>('frame-drop-count') ?? 0;
        final voDelayed = await getProperty<int>('vo-delayed-frame-count') ?? 0;
        final vBitrate = await getProperty<double>('video-bitrate') ?? 0.0;
        final aBitrate = await getProperty<double>('audio-bitrate') ?? 0.0;
        final avDesync = await getProperty<double>('avsync') ?? 0.0;
        final hwdecCur = await getProperty<String>('hwdec-current');
        // Short codec names ("hevc", "aac"): this libmpv build's video-codec / audio-codec carry a
        // "((null))" description where the long name is missing.
        final vCodec = codecLabel(await getProperty<String>('video-format'), await getProperty<String>('video-codec'));
        final aCodec = codecLabel(await getProperty<String>('audio-codec-name'), await getProperty<String>('audio-codec'));
        final vWidth = await getProperty<int>('video-params/w');
        final vHeight = await getProperty<int>('video-params/h');
        final colormatrix = await getProperty<String>('video-params/colormatrix');
        final primaries = await getProperty<String>('video-params/primaries');
        final sampleRate = await getProperty<int>('audio-params/samplerate');
        final audioChannels = await getProperty<String>('audio-params/channels');
        final eof = await getProperty<String>('eof-reached');
        if (eof != null && !_isDisposed) _syncEndOfFile(eof == 'yes');

        final stats = DiagnosticsStats(
          videoCodec: vCodec,
          audioCodec: aCodec,
          resolution: vWidth != null && vHeight != null ? '${vWidth}x$vHeight' : null,
          colorSpace: colormatrix,
          primaries: primaries,
          hwdec: hwdecCur,
          fps: fps,
          droppedFrames: dropped,
          voDelayedFrames: voDelayed,
          avDesync: avDesync,
          videoBitrate: vBitrate / 1000.0,
          audioBitrate: aBitrate / 1000.0,
          audioChannels: audioChannels,
          audioSampleRate: sampleRate,
        );

        _emitSnapshot(_currentSnapshot = _cloneWith(
          hwdecCurrent: hwdecCur,
          stats: stats,
        ));
      } catch (_) {}
    });
  }

  void _emitSnapshot(PlayerSnapshot s) {
    if (!_snapshotController.isClosed) {
      _snapshotController.add(s);
    }
  }

  static const Object _keep = Object();

  PlayerSnapshot _cloneWith({
    PlaybackStatus? status,
    Duration? position,
    Duration? duration,
    Duration? cacheEnd,
    double? speed,
    double? volume,
    bool? muted,
    TrackSelection? tracks,
    List<Chapter>? chapters,
    VideoAdjust? adjust,
    VideoTransform? transform,
    SubtitleStyle? subtitleStyle,
    AudioFilter? audioFilter,
    Duration? subtitleDelay,
    Duration? audioDelay,
    Object? abLoop = _keep,
    String? hwdecCurrent,
    DiagnosticsStats? stats,
    PlayerError? error,
  }) {
    return PlayerSnapshot(
      status: status ?? _currentSnapshot.status,
      position: position ?? _currentSnapshot.position,
      duration: duration ?? _currentSnapshot.duration,
      cacheEnd: cacheEnd ?? _currentSnapshot.cacheEnd,
      speed: speed ?? _currentSnapshot.speed,
      volume: volume ?? _currentSnapshot.volume,
      muted: muted ?? _currentSnapshot.muted,
      tracks: tracks ?? _currentSnapshot.tracks,
      chapters: chapters ?? _currentSnapshot.chapters,
      adjust: adjust ?? _currentSnapshot.adjust,
      transform: transform ?? _currentSnapshot.transform,
      subtitleStyle: subtitleStyle ?? _currentSnapshot.subtitleStyle,
      audioFilter: audioFilter ?? _currentSnapshot.audioFilter,
      subtitleDelay: subtitleDelay ?? _currentSnapshot.subtitleDelay,
      audioDelay: audioDelay ?? _currentSnapshot.audioDelay,
      abLoop: identical(abLoop, _keep) ? _currentSnapshot.abLoop : abLoop as AbLoop?,
      hwdecCurrent: hwdecCurrent ?? _currentSnapshot.hwdecCurrent,
      stats: stats ?? _currentSnapshot.stats,
      error: error ?? _currentSnapshot.error,
    );
  }

  @override
  Future<void> open(MediaSource source, {Duration? startAt}) async {
    if (_player == null) return;
    _completed = false;
    _tracksChecked = false;
    _hasFile = true;
    _startStatsPolling();
    final hadAbLoop = _currentSnapshot.abLoop != null;
    // Position and duration belong to the previous file until the new one reports its own.
    _emitSnapshot(_currentSnapshot = _cloneWith(
      status: PlaybackStatus.loading,
      position: Duration.zero,
      duration: Duration.zero,
      cacheEnd: Duration.zero,
      abLoop: null,
    ));
    if (hadAbLoop) {
      await setProperty('ab-loop-a', 'no');
      await setProperty('ab-loop-b', 'no');
    }

    final mkMedia = mk.Media(
      source.uri,
      httpHeaders: source.httpHeaders,
      start: startAt ?? source.startAt,
    );

    try {
      await _player!.open(mkMedia, play: true);
    } catch (e) {
      _errorController.add(GenericPlayerError('Failed to open source: $e', technicalDetails: '$e'));
    }
  }

  @override
  Future<void> stop() async {
    _hasFile = false;
    _statsTimer?.cancel();
    _statsTimer = null;
    await _player?.stop();
    _emitSnapshot(_currentSnapshot = _cloneWith(status: PlaybackStatus.idle));
  }

  @override
  Future<void> play() async => await _player?.play();

  @override
  Future<void> pause() async => await _player?.pause();

  @override
  Future<void> playOrPause() async => await _player?.playOrPause();

  @override
  Future<void> seek(Duration position, {SeekMode mode = SeekMode.keyframe}) async {
    if (_player == null) return;
    if (mode == SeekMode.exact) {
      await command(['seek', '${position.inMilliseconds / 1000.0}', 'absolute+exact']);
    } else {
      await _player!.seek(position);
    }
  }

  @override
  Future<void> seekBy(Duration delta) async {
    final current = _currentSnapshot.position;
    final target = current + delta;
    await seek(target < Duration.zero ? Duration.zero : target);
  }

  @override
  Future<void> frameStep(int direction) async {
    if (direction > 0) {
      await command(['frame-step']);
    } else {
      await command(['frame-back-step']);
    }
  }

  @override
  Future<void> setVolume(double percent) async {
    final clamped = percent.clamp(0.0, 300.0);
    _emitSnapshot(_currentSnapshot = _cloneWith(volume: clamped));
    await _player?.setVolume(clamped);
  }

  @override
  Future<void> setMuted(bool muted) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(muted: muted));
    await setProperty('mute', muted ? 'yes' : 'no');
  }

  @override
  Future<void> setAudioDelay(Duration delay) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(audioDelay: delay));
    await setProperty('audio-delay', '${delay.inMicroseconds / 1000000.0}');
  }

  @override
  Future<void> setAudioTrack(String? id) async {
    if (_player == null) return;
    if (id == null || id == 'auto') {
      await _player!.setAudioTrack(mk.AudioTrack.auto());
    } else if (id == 'no') {
      await _player!.setAudioTrack(mk.AudioTrack.no());
    } else {
      final track = _player!.state.tracks.audio.firstWhere(
        (t) => t.id == id,
        orElse: () => mk.AudioTrack.auto(),
      );
      await _player!.setAudioTrack(track);
    }
  }

  @override
  Future<void> setAudioFilters(AudioFilter filter) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(audioFilter: filter));
    await setProperty('audio-channels', switch (filter.channelDownmix) {
      'stereo' || 'mono' || '5.1' => filter.channelDownmix,
      _ => 'auto',
    });
    final dynamics = supportsAudioDynamics && (filter.nightModeDrc || filter.loudnessNormalization);
    if (dynamics) {
      await setProperty('af', audioFilterChain(filter));
      // libmpv refuses a chain naming a filter its build lacks, and keeps the old one: then the
      // equalizer goes on alone.
      final applied = await getProperty<String>('af') ?? '';
      if (applied.contains('dynaudnorm') || applied.contains('loudnorm')) return;
    }
    await setProperty('af', audioFilterChain(filter, dynamics: false));
  }

  @override
  Future<void> setSpeed(double speed) async {
    final clamped = speed.clamp(0.0625, 16.0);
    _emitSnapshot(_currentSnapshot = _cloneWith(speed: clamped));
    await _player?.setRate(clamped);
  }

  @override
  Future<void> setVideoTrack(String? id) async {
    if (_player == null) return;
    if (id == null || id == 'auto') {
      await _player!.setVideoTrack(mk.VideoTrack.auto());
      // Automatic selection skips a forced-only video track (MKV FlagForced), which left the
      // picture blank when the player came back from the background; pick it as on load.
      final dynamic native = _player?.platform;
      if (native != null) await selectUnselectedTracks(native, audio: false);
    } else if (id == 'no') {
      await _player!.setVideoTrack(mk.VideoTrack.no());
    } else {
      final track = _player!.state.tracks.video.firstWhere(
        (t) => t.id == id,
        orElse: () => mk.VideoTrack.auto(),
      );
      await _player!.setVideoTrack(track);
    }
  }

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(adjust: adjust));
    // Without a GPU output these do nothing; the viewport draws the colors (see appliesVideoAdjust).
    if (!appliesVideoAdjust) return;
    await setProperty('brightness', '${adjust.brightness.round()}');
    await setProperty('contrast', '${adjust.contrast.round()}');
    await setProperty('saturation', '${adjust.saturation.round()}');
    await setProperty('gamma', '${adjust.gamma.round()}');
    await setProperty('hue', '${adjust.hue.round()}');
  }

  /// The zoom and the aspect override are drawn by the player's viewport around the video (the same
  /// way for AVPlayer), so libmpv keeps its own at neutral; it turns and pans the frame.
  @override
  Future<void> setVideoTransform(VideoTransform t) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(transform: t));
    await setProperty('video-pan-x', '${t.panX}');
    await setProperty('video-pan-y', '${t.panY}');
    await setProperty('video-rotate', '${t.rotation}');
  }

  @override
  Future<void> setDeinterlace(bool on) async {
    await setProperty('deinterlace', on ? 'yes' : 'no');
  }

  @override
  Future<void> setHwdec(HwdecMode mode) async {
    await setProperty('hwdec', hwdecFor(mode.mpvValue));
  }

  @override
  Future<void> setSubtitleTrack(String? id) async {
    if (_player == null) return;
    if (id == null || id == 'no') {
      await _player!.setSubtitleTrack(mk.SubtitleTrack.no());
    } else if (id == 'auto') {
      await _player!.setSubtitleTrack(mk.SubtitleTrack.auto());
    } else {
      final track = _player!.state.tracks.subtitle.firstWhere(
        (t) => t.id == id,
        orElse: () => mk.SubtitleTrack.auto(),
      );
      await _player!.setSubtitleTrack(track);
    }
  }

  @override
  Future<void> addSubtitleFile(String path, {bool select = true}) async {
    if (_player == null) return;
    final flag = select ? 'select' : 'auto';
    await command(['sub-add', path, flag]);
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(subtitleDelay: delay));
    await setProperty('sub-delay', '${delay.inMicroseconds / 1000000.0}');
  }

  @override
  Future<void> setSubtitleStyle(SubtitleStyle style) async {
    _emitSnapshot(_currentSnapshot = _cloneWith(subtitleStyle: style));
    await setProperty('sub-font', style.fontFamily);
    await setProperty('sub-font-size', '${style.fontSize.round()}');
    await setProperty('sub-color', mpvColor(style.fontColor));
    await setProperty('sub-border-color', mpvColor(style.borderColor));
    await setProperty('sub-border-size', '${style.borderSize}');
    // An opaque back color draws a box behind the text (libass BorderStyle 4 in this libmpv).
    await setProperty('sub-back-color', mpvColor(style.backgroundColor));
    await setProperty('sub-shadow-offset', '${style.shadowOffset}');
    await setProperty('sub-pos', '${style.verticalPosition}');
    await setProperty('sub-scale', '${style.scale}');
    await setProperty('sub-ass-override', style.assOverrideMode);
  }

  @override
  Future<void> setSecondarySubtitleTrack(String? id) async {
    if (id == null || id == 'no') {
      await setProperty('secondary-sid', 'no');
    } else {
      await setProperty('secondary-sid', id);
    }
  }

  /// Hides or shows libass's subtitles (primary and secondary). Hidden subtitles are still
  /// decoded and timed, so `sub-text` keeps reporting the line the player then draws itself.
  @override
  Future<void> setEngineDrawsSubtitles(bool draws) async {
    if (!drawsSubtitles) return; // media_kit already hides them where libass is off.
    final value = draws ? 'yes' : 'no';
    await setProperty('sub-visibility', value);
    await setProperty('secondary-sub-visibility', value);
  }

  // Picture in Picture is AVPlayer's (iOS hybrid player); libmpv has none.
  @override
  Future<void> startPictureInPicture() async {}

  @override
  Future<void> stopPictureInPicture() async {}

  @override
  Future<void> setAutoPictureInPicture(bool enabled) async {}

  @override
  Future<void> setAbLoop(Duration? a, Duration? b) async {
    if (a == null) {
      _emitSnapshot(_currentSnapshot = _cloneWith(abLoop: null));
      await setProperty('ab-loop-a', 'no');
      await setProperty('ab-loop-b', 'no');
    } else {
      _emitSnapshot(_currentSnapshot = _cloneWith(abLoop: AbLoop(a: a, b: b)));
      await setProperty('ab-loop-a', '${a.inMilliseconds / 1000.0}');
      await setProperty('ab-loop-b', b == null ? 'no' : '${b.inMilliseconds / 1000.0}');
      // B is usually set at the playhead, which mpv treats as already past it; start the loop now.
      if (b != null && _currentSnapshot.position >= b - const Duration(milliseconds: 250)) {
        await seek(a, mode: SeekMode.exact);
      }
    }
  }

  @override
  Future<Uint8List?> screenshot({bool includeSubtitles = true}) async {
    final player = _player;
    if (player == null) return null;
    // media_kit grabs the raw frame and encodes it itself: libmpv's own screenshot-to-file needs
    // an image encoder the iOS build does not ship, so it silently writes nothing there.
    try {
      final png = await player
          .screenshot(format: 'image/png', includeLibassSubtitles: includeSubtitles)
          .timeout(const Duration(seconds: 5));
      if (png != null && png.isNotEmpty) return png;
    } on Object {
      // Fall back to libmpv's file screenshot below.
    }
    final tempDir = Directory.systemTemp;
    final file = File('${tempDir.path}/dovo_snap_${DateTime.now().millisecondsSinceEpoch}.png');
    final flag = includeSubtitles ? 'subtitles' : 'video';
    await command(['screenshot-to-file', file.path, flag]);
    if (await file.exists()) {
      final bytes = await file.readAsBytes();
      await file.delete();
      return bytes;
    }
    return null;
  }

  @override
  Future<T?> getProperty<T>(String name) async {
    if (_player == null) return null;
    try {
      final dynamic platform = _player!.platform;
      if (platform != null) {
        final val = await platform.getProperty(name);
        // media_kit's native player returns every property as a string.
        if (val is String) return _parseProperty<T>(val);
        if (val is T) return val;
        if (T == double && val is num) return val.toDouble() as T;
        if (T == int && val is num) return val.toInt() as T;
        if (T == String) return val?.toString() as T?;
        return val as T?;
      }
    } catch (_) {}
    return null;
  }

  static T? _parseProperty<T>(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    final Object? parsed = switch (T) {
      const (double) => double.tryParse(value),
      const (int) => int.tryParse(value) ?? double.tryParse(value)?.toInt(),
      const (bool) => switch (value) { 'yes' || 'true' => true, 'no' || 'false' => false, _ => null },
      _ => value,
    };
    return parsed is T ? parsed : null;
  }

  @override
  Future<void> setProperty(String name, Object? value) async {
    if (_player == null) return;
    try {
      final dynamic platform = _player!.platform;
      if (platform != null) {
        await platform.setProperty(name, value?.toString() ?? '');
      }
    } catch (_) {}
  }

  @override
  Future<void> command(List<String> args) async {
    if (_player == null) return;
    try {
      final dynamic platform = _player!.platform;
      if (platform != null) {
        await platform.command(args);
      }
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    _isDisposed = true;
    _statsTimer?.cancel();
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
    await _player?.dispose();
    await _snapshotController.close();
    await _errorController.close();
    _textureIdNotifier.dispose();
  }
}

/// Selects the first real video track, and the first audio track, when mpv auto-selected none of
/// that type although the file has one. Some files mark their only video or audio track "forced"
/// (MKV FlagForced), and mpv's automatic selection skips forced audio and video tracks, so such a
/// file played sound only, or nothing. Cover art (`albumart`) never counts as video. A track the
/// user turns off later stays off: this only acts while nothing of that type is selected for the
/// file: the engine calls it once per file, right after its tracks arrive.
Future<void> selectUnselectedTracks(dynamic native, {bool audio = true}) async {
  Future<String> prop(String name) async {
    try {
      return '${await native.getProperty(name)}';
    } catch (_) {
      return '';
    }
  }

  final count = int.tryParse(await prop('track-list/count')) ?? 0;
  if (count == 0) return;
  String? firstVideo;
  String? firstAudio;
  var videoSelected = false;
  var audioSelected = false;
  for (var i = 0; i < count; i++) {
    final type = await prop('track-list/$i/type');
    if (type != 'video' && type != 'audio') continue;
    final selected = await prop('track-list/$i/selected') == 'yes';
    final id = await prop('track-list/$i/id');
    if (type == 'video') {
      if (await prop('track-list/$i/albumart') == 'yes') continue;
      videoSelected |= selected;
      firstVideo ??= id;
    } else {
      audioSelected |= selected;
      firstAudio ??= id;
    }
  }
  if (!videoSelected && firstVideo != null) {
    await native.setProperty('vid', firstVideo);
  }
  if (audio && !audioSelected && firstAudio != null) {
    await native.setProperty('aid', firstAudio);
  }
}

/// The codec name for the stats: mpv's short name ([short], e.g. `hevc`), else its codec string
/// ([long], e.g. `hevc (HEVC (High Efficiency Video Coding))`) without an empty `((null))` or
/// `(null)` description. Null when neither says anything.
String? codecLabel(String? short, String? long) {
  bool empty(String? v) => v == null || v.trim().isEmpty || v.trim() == 'null';
  if (!empty(short)) return short!.trim();
  if (empty(long)) return null;
  final cleaned = long!.replaceAll(RegExp(r'\s*\(+null\)+'), '').trim();
  return cleaned.isEmpty ? null : cleaned;
}

