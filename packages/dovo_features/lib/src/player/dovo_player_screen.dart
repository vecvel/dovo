import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/player_controller.dart';
import '../controllers/providers.dart';
import '../diagnostics/dovo_diagnostics_overlay.dart';
import '../queue/dovo_queue_sheet.dart';
import 'options/dovo_player_options_panel.dart';
import '../share/wifi_share.dart' show WifiShareController, wifiShareProvider;
import 'dovo_controls_overlay.dart';
import 'dovo_player_actions.dart';
import 'dovo_video_viewport.dart';
import 'player_controls_inset.dart';
import 'player_gesture_surface.dart';
import 'player_native_state.dart';
import 'player_options.dart';
import 'player_sheets.dart';
import 'player_system_port.dart';
import 'player_view_transform.dart';
import 'player_volume_controller.dart';
import '../library/home/home_resume_frame.dart' show ResumeFrameImage;
import '../library/library_providers.dart' show libraryControllerProvider;
import 'resume_frames.dart';

// Shortcut Intents
class PlayPauseIntent extends Intent { const PlayPauseIntent(); }
class SeekIntent extends Intent { final Duration delta; const SeekIntent(this.delta); }
class VolumeDeltaIntent extends Intent { final double delta; const VolumeDeltaIntent(this.delta); }
class ToggleMuteIntent extends Intent { const ToggleMuteIntent(); }
class ToggleFullscreenIntent extends Intent { const ToggleFullscreenIntent(); }
class EscapeIntent extends Intent { const EscapeIntent(); }
class ToggleAlwaysOnTopIntent extends Intent { const ToggleAlwaysOnTopIntent(); }
class ToggleDiagnosticsIntent extends Intent { const ToggleDiagnosticsIntent(); }
class ToggleQueueSheetIntent extends Intent { const ToggleQueueSheetIntent(); }
class ToggleSettingsIntent extends Intent { const ToggleSettingsIntent(); }
class OpenFileIntent extends Intent { const OpenFileIntent(); }
class SpeedDeltaIntent extends Intent { final double delta; const SpeedDeltaIntent(this.delta); }
class CycleSubtitleIntent extends Intent { const CycleSubtitleIntent(); }
class CycleAudioTrackIntent extends Intent { const CycleAudioTrackIntent(); }
class EditVideoIntent extends Intent { const EditVideoIntent(); }
class FrameStepIntent extends Intent { final int direction; const FrameStepIntent(this.direction); }

/// What the player's Edit action hands to the video editor (ARCH §17.1, ux.md §4.4). Plain data:
/// `dovo_features` never imports the editor.
@immutable
class PlayerEditRequest {
  const PlayerEditRequest({required this.media, required this.position, required this.wasPlaying});

  /// The local media showing in the player.
  final MediaRef media;

  /// The player's last position snapshot; the editor opens there.
  final Duration position;

  /// Whether it was playing when Edit was chosen.
  final bool wasPlaying;

  @override
  bool operator ==(Object other) =>
      other is PlayerEditRequest && other.media == media && other.position == position && other.wasPlaying == wasPlaying;

  @override
  int get hashCode => Object.hash(media, position, wasPlaying);

  @override
  String toString() => 'PlayerEditRequest(${media.title}, ${position.inMilliseconds} ms, wasPlaying: $wasPlaying)';
}

/// Whether the Edit action applies to what the player shows: something local is open and it did
/// not fail. Remote streams are hidden (the user can't fix that); local files the editor can't use
/// keep the action, and the editor explains on tap.
bool playerCanEditVideo(PlayerState state) {
  final media = state.currentMediaRef;
  return media != null && !media.isRemote && playerHasMedia(state) && state.status != PlaybackStatus.error;
}

class DovoPlayerScreen extends ConsumerStatefulWidget {
  /// Returns to the previous screen (e.g. Home); the back control is hidden when null.
  final VoidCallback? onBack;

  /// Opens the video editor on the current local video (ARCH §17.1). Null hides the Edit action
  /// everywhere: the top-bar button (or the ⋯ sheet row when the top bar has no room for it), the
  /// E key and its cheat-sheet line.
  final ValueChanged<PlayerEditRequest>? onEditVideo;

  const DovoPlayerScreen({super.key, this.onBack, this.onEditVideo});

  @override
  ConsumerState<DovoPlayerScreen> createState() => _DovoPlayerScreenState();
}

class _DovoPlayerScreenState extends ConsumerState<DovoPlayerScreen> {
  static const Map<ShortcutActivator, Intent> _shortcuts = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.space): PlayPauseIntent(),
    SingleActivator(LogicalKeyboardKey.keyK): PlayPauseIntent(),
    SingleActivator(LogicalKeyboardKey.arrowLeft): SeekIntent(Duration(seconds: -5)),
    SingleActivator(LogicalKeyboardKey.arrowRight): SeekIntent(Duration(seconds: 5)),
    SingleActivator(LogicalKeyboardKey.keyJ): SeekIntent(Duration(seconds: -10)),
    SingleActivator(LogicalKeyboardKey.keyL): SeekIntent(Duration(seconds: 10)),
    SingleActivator(LogicalKeyboardKey.arrowUp): VolumeDeltaIntent(5.0),
    SingleActivator(LogicalKeyboardKey.arrowDown): VolumeDeltaIntent(-5.0),
    SingleActivator(LogicalKeyboardKey.keyM): ToggleMuteIntent(),
    SingleActivator(LogicalKeyboardKey.keyF): ToggleFullscreenIntent(),
    SingleActivator(LogicalKeyboardKey.escape): EscapeIntent(),
    SingleActivator(LogicalKeyboardKey.keyT): ToggleAlwaysOnTopIntent(),
    SingleActivator(LogicalKeyboardKey.keyI): ToggleDiagnosticsIntent(),
    SingleActivator(LogicalKeyboardKey.keyP): ToggleQueueSheetIntent(),
    SingleActivator(LogicalKeyboardKey.keyO): OpenFileIntent(),
    SingleActivator(LogicalKeyboardKey.keyC): CycleSubtitleIntent(),
    CharacterActivator('#'): CycleAudioTrackIntent(),
    SingleActivator(LogicalKeyboardKey.bracketLeft): SpeedDeltaIntent(-0.1),
    SingleActivator(LogicalKeyboardKey.bracketRight): SpeedDeltaIntent(0.1),
    SingleActivator(LogicalKeyboardKey.comma): FrameStepIntent(-1),
    SingleActivator(LogicalKeyboardKey.period): FrameStepIntent(1),
    SingleActivator(LogicalKeyboardKey.comma, control: true): ToggleSettingsIntent(),
    SingleActivator(LogicalKeyboardKey.comma, meta: true): ToggleSettingsIntent(),
  };

  static const Map<ShortcutActivator, Intent> _editShortcuts = <ShortcutActivator, Intent>{
    ..._shortcuts,
    SingleActivator(LogicalKeyboardKey.keyE): EditVideoIntent(),
  };

  /// Inside a player sheet the player's own shortcuts are out of reach (the sheet has the focus);
  /// these keep toggling the sheets from there.
  static const Map<ShortcutActivator, Intent> _sheetShortcuts = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.keyI): ToggleDiagnosticsIntent(),
    SingleActivator(LogicalKeyboardKey.keyP): ToggleQueueSheetIntent(),
    SingleActivator(LogicalKeyboardKey.comma, control: true): ToggleSettingsIntent(),
    SingleActivator(LogicalKeyboardKey.comma, meta: true): ToggleSettingsIntent(),
  };

  late final PlayerController _playerCtrl;
  late final PlaybackEngine _engine;

  /// Settings, Queue, Stats and the ⋯ sheet: one bottom sheet at a time.
  late final PlayerSheetHost _sheets = PlayerSheetHost(wrapContent: _wrapSheet);
  bool _isDraggingFile = false;
  bool _isLocked = false;

  /// What the controls cover of the screen's bottom, for the subtitles (the overlay sets it).
  final ValueNotifier<double> _controlsInset = ValueNotifier<double>(0);
  late final VoidCallback _stopFullscreenSync;
  late final AppLifecycleListener _lifecycle;
  late final PlayerSystemPort _system;
  late final PlayerBrightness _brightness;
  late final PlayerViewController _view;
  late final PlayerSleepTimer _sleep;
  late final WifiShareController _wifiShare;
  StreamSubscription<RemoteCommand>? _remote;

  /// The video track to bring back when the app returns after playing on in the background.
  String? _videoTrackBeforeHide;

  /// Whether the app is hidden (between [_onHide] and [_onShow]).
  bool _hidden = false;

  /// After hiding on AVPlayer with background play off: pauses unless Picture in Picture started.
  Timer? _pipWatch;
  NowPlayingInfo? _nowPlaying;
  final Stopwatch _nowPlayingAge = Stopwatch();

  /// LNK-01: saves the frame on screen for Continue watching on pause, on leaving and on hide.
  late final ResumeFrameCapturer _frames;

  /// Whether Picture in Picture is currently active on the underlying engine.
  bool _pipActive = false;

  /// The latest player state, for the capture on leaving (no `ref` reads in [dispose]).
  PlayerState? _latest;

  static bool get _isMobilePlatform =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

  @override
  void initState() {
    super.initState();
    _playerCtrl = ref.read(playerControllerProvider.notifier);
    _engine = ref.read(playbackEngineProvider);
    if (_isMobilePlatform) PlayerOrientation.enter(this);
    _stopFullscreenSync = PlatformBridge.listenFullscreen(_playerCtrl.syncFullscreen);
    _lifecycle = AppLifecycleListener(onInactive: _playerCtrl.saveResumePoint, onHide: _onHide, onShow: _onShow);
    _system = ref.read(playerSystemPortProvider);
    _brightness = ref.read(playerBrightnessProvider.notifier);
    _view = ref.read(playerViewProvider.notifier);
    _sleep = ref.read(playerSleepTimerProvider.notifier);
    _wifiShare = ref.read(wifiShareProvider.notifier);
    // LNK-02: a link saved into Dovo while it plays keeps its frame under the saved copy.
    _frames = ResumeFrameCapturer(
      engine: _engine,
      store: ref.read(resumeFrameStoreProvider),
      keyOf: (media) => _playerCtrl.storageRefFor(media).pathOrUri,
    );
    _latest = ref.read(playerControllerProvider);
    _libraryRefresh = ref.read(libraryControllerProvider.notifier).refresh;
    // HYB-03: follow the hybrid engine from the start (PiP and AirPlay state) and send it the saved
    // "Picture in Picture automatically" choice before the first file plays.
    _pipActive = ref.read(playerNativeStateProvider).pipActive;
    ref.read(playerAutoPipProvider);
    // The saved "Play in background" loads now, not on the first hide (it would read the default).
    ref.read(playerBackgroundAudioProvider);
    unawaited(_system.activate().then((_) {
      if (mounted) unawaited(ref.read(playerVolumeProvider.notifier).refreshSystemVolume());
    }));
    _remote = _system.commands.listen(_onRemoteCommand);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncNowPlaying(ref.read(playerControllerProvider));
    });
  }

  @override
  void dispose() {
    // LNK-01: leaving the player keeps the frame on screen for Continue watching (asked before
    // the pause below; a capture from Back is not repeated).
    _captureFrame(_latest);
    _sheets.dispose();
    _controlsInset.dispose();
    _pipWatch?.cancel();
    _lifecycle.dispose();
    _stopFullscreenSync();
    _remote?.cancel();
    unawaited(_brightness.restore());
    if (!_pipActive) unawaited(_system.deactivate());
    // The sleep timer and the view-only state end with the player; deferred like the fullscreen
    // exit below.
    scheduleMicrotask(() {
      // The whole scope may be gone when the app (or a test) tears down.
      if (_sleep.isMounted && _sleep.isOn) _sleep.choose(0);
      if (_view.isMounted) _view.reset();
      if (_wifiShare.isMounted) _wifiShare.detachWatchTogether();
    });
    // Save the resume point; keep PiP and its playback alive across in-app navigation when PiP is active.
    _playerCtrl.saveResumePoint(position: _latest?.position).ignore();
    if (!_pipActive) {
      _engine.stopPictureInPicture().ignore();
      _playerCtrl.pause().ignore();
    }
    // Library screens have no fullscreen control, so never leave the window stuck in it.
    // Deferred: listeners can't rebuild while the tree is being torn down.
    scheduleMicrotask(() => _playerCtrl.exitFullscreen().ignore());
    if (_isMobilePlatform) PlayerOrientation.release(this);
    // After the resume point and frame are saved above (both are asked first).
    scheduleMicrotask(() => _libraryRefresh().ignore());
    super.dispose();
  }

  /// LNK-01: saves the current frame for Continue watching unless there is nothing worth saving
  /// (see [resumeFrameSkipReason]). The engine is asked synchronously, before any caller turns the
  /// video track off.
  void _captureFrame(PlayerState? state, {Duration? position}) {
    if (state == null) return;
    Duration at;
    try {
      at = position ?? _playerCtrl.currentPosition;
    } on Object {
      // The controller is already gone (the whole scope tears down).
      at = state.position;
    }
    unawaited(_frames.capture(state, position: at, videoHidden: _videoTrackBeforeHide != null));
  }

  void _onHide() {
    _playerCtrl.saveResumePoint();
    // LNK-01: the frame on screen as the app leaves, before the picture may be dropped below.
    _captureFrame(ref.read(playerControllerProvider));
    if (!_isMobilePlatform) return;
    unawaited(_brightness.restore());
    final state = ref.read(playerControllerProvider);
    final native = ref.read(playerNativeStateProvider);
    // Hosting Watch together keeps the video playing (and the share serving) even with background
    // play off: the people watching follow this player.
    final share = ref.read(wifiShareProvider);
    final hosting = share.active && share.watchTogether;
    final keepPlaying =
        state.isPlaying && _system.supportsBackgroundAudio && (hosting || ref.read(playerBackgroundAudioProvider));
    _hidden = true;
    if (native.onAvPlayer) {
      _hideOnAvPlayer(state, native, keepPlaying: keepPlaying);
      return;
    }
    if (!keepPlaying) {
      // "Play in background" off (it is on by default): pause while the app is away.
      unawaited(_playerCtrl.pause());
      return;
    }
    // libmpv draws with OpenGL ES, which iOS forbids in the background: drop the picture and keep
    // the sound; the lock screen's Now Playing card controls it.
    _videoTrackBeforeHide = state.tracks.selectedVideoTrackId ?? 'auto';
    unawaited(_playerCtrl.setVideoTrack('no'));
  }

  /// HYB-03: AVPlayer keeps its own picture as the app leaves, so the video track and the surface
  /// are never touched here (turning the track off or remounting the surface would take the layer
  /// away from Picture in Picture). Picture in Picture takes the picture along (on, or starting by
  /// itself while playing), AirPlay plays on, and otherwise the native player lets its layer go and
  /// plays the sound alone. Only "Play in background" off pauses.
  void _hideOnAvPlayer(PlayerState state, PlayerNativeState native, {required bool keepPlaying}) {
    if (native.pipActive || native.airPlayActive) return;
    final autoPip = native.pipPossible && state.isPlaying && ref.read(playerAutoPipProvider);
    if (autoPip) {
      // iOS may still not start it (its own "Start PiP Automatically" switch is off): then, with
      // background play off, pause before the native player would play the sound on.
      if (!keepPlaying) {
        _pipWatch?.cancel();
        _pipWatch = Timer(playerAutoPipGrace, () {
          if (!mounted || !_hidden || ref.read(playerNativeStateProvider).pipActive) return;
          unawaited(_playerCtrl.pause());
        });
      }
      return;
    }
    if (!keepPlaying) unawaited(_playerCtrl.pause());
  }

  void _onShow() {
    _hidden = false;
    _pipWatch?.cancel();
    _pipWatch = null;
    unawaited(ref.read(playerVolumeProvider.notifier).refreshSystemVolume());
    final track = _videoTrackBeforeHide;
    _videoTrackBeforeHide = null;
    if (track != null) {
      unawaited(_playerCtrl.setVideoTrack(track));
      return;
    }
    // A paused libmpv picture isn't redrawn by itself after the app comes back, so the video area
    // stayed blank (owner 2026-11-23): an exact seek to where it is draws the frame again.
    final state = ref.read(playerControllerProvider);
    if (_isMobilePlatform && !ref.read(playerNativeStateProvider).onAvPlayer && playerHasMedia(state) && !state.isPlaying) {
      unawaited(_playerCtrl.seek(state.position, mode: SeekMode.exact));
    }
  }

  void _onRemoteCommand(RemoteCommand command) {
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    switch (command) {
      case RemotePlay():
        unawaited(_playerCtrl.play());
      case RemotePause():
        unawaited(_playerCtrl.pause());
      case RemoteTogglePlay():
        unawaited(_playerCtrl.togglePlay());
      case RemoteNext():
        unawaited(queueCtrl.next());
      case RemotePrevious():
        unawaited(queueCtrl.previous());
      case RemoteSeekTo(:final position):
        unawaited(_playerCtrl.seek(position, mode: SeekMode.exact));
      case RemoteSkip(:final delta):
        unawaited(_playerCtrl.seekBy(delta));
    }
  }

  /// Keeps the lock-screen card in step: on every change of title, play state, speed, length or
  /// queue neighbours, and when the position drifts from what the card extrapolates (a seek).
  void _syncNowPlaying(PlayerState state) {
    final media = state.currentMediaRef;
    if (media == null || !playerHasMedia(state)) return;
    final queue = ref.read(queueControllerProvider);
    var info = NowPlayingInfo(
      title: media.title,
      duration: state.duration,
      position: state.position,
      rate: state.isPlaying ? state.speed : 0,
      hasNext: queue.hasNext,
      hasPrevious: queue.hasPrevious,
    );
    final last = _nowPlaying;
    if (last != null &&
        last.title == info.title &&
        last.duration == info.duration &&
        last.rate == info.rate &&
        last.hasNext == info.hasNext &&
        last.hasPrevious == info.hasPrevious) {
      final expected = last.position + _nowPlayingAge.elapsed * last.rate;
      if ((info.position - expected).abs() < const Duration(milliseconds: 1500)) return;
    }
    // The card's and the Dynamic Island's picture, looked up only when the card is sent (the
    // native side keeps the decoded image per file and shows the app logo without one).
    final artwork = nowPlayingArtworkPath(
      frame: ref.read(resumeFrameStoreProvider)?.lookup(media.pathOrUri)?.path,
      posterPath: media.posterPath,
    );
    if (artwork != null) {
      info = NowPlayingInfo(
        title: info.title,
        duration: info.duration,
        position: info.position,
        rate: info.rate,
        hasNext: info.hasNext,
        hasPrevious: info.hasPrevious,
        artworkPath: artwork,
      );
    }
    _nowPlaying = info;
    _nowPlayingAge
      ..reset()
      ..start();
    unawaited(_system.updateNowPlaying(info));
  }

  bool _leaving = false;

  /// Refreshes the library (Continue watching) as the player closes, whatever the route's
  /// transition: the player opens with a fade, which doesn't tell the page below it returned.
  late final Future<void> Function() _libraryRefresh;

  Future<void> _handleBack() async {
    if (_leaving) return;
    // Every control hides at once (owner 2026-11-25): the pause below must not flash the centre
    // Play / frame-step cluster while the player fades out.
    setState(() => _leaving = true);
    _controlsInset.value = 0;
    // Continue watching shows the new frame the moment Home appears (owner 2026-11-25): the
    // capture finishes and decodes before the player leaves, bounded so Back never feels slow.
    await _captureAndPrecache(ref.read(playerControllerProvider)).timeout(
      const Duration(milliseconds: 700),
      onTimeout: () {},
    );
    if (!mounted) return;
    // Continue watching is flushed and refreshed while Home is still covered, so its card already
    // shows the latest progress and frame when Home appears (bounded so Back never waits long).
    await _playerCtrl.saveResumePoint().timeout(const Duration(milliseconds: 300), onTimeout: () {}).catchError((Object _) {});
    if (!mounted) return;
    await _libraryRefresh().timeout(const Duration(milliseconds: 400), onTimeout: () {}).catchError((Object _) {});
    if (!mounted) return;
    final pipActive = _pipActive || ref.read(playerNativeStateProvider).pipActive;
    _pipActive = pipActive;
    // Keep Picture in Picture playing across in-app navigation when PiP is active; otherwise pause and stop PiP.
    if (!pipActive) {
      unawaited(_engine.stopPictureInPicture());
      unawaited(_playerCtrl.pause());
    }
    unawaited(_playerCtrl.exitFullscreen());
    // Upright right away, not when the closing route is finally disposed.
    if (_isMobilePlatform) unawaited(PlayerOrientation.release(this));
    widget.onBack?.call();
  }

  /// Captures the current frame (when worth saving) and warms the image cache with it.
  Future<void> _captureAndPrecache(PlayerState state) async {
    final media = state.currentMediaRef;
    final store = ref.read(resumeFrameStoreProvider);
    if (media == null || store == null) return;
    Duration at;
    try {
      at = _playerCtrl.currentPosition;
    } on Object {
      at = state.position;
    }
    final saved = await _frames.capture(state, position: at, videoHidden: _videoTrackBeforeHide != null);
    if (!saved || !mounted) return;
    final frame = store.lookup(_playerCtrl.storageRefFor(media).pathOrUri);
    if (frame != null && mounted) await precacheImage(ResumeFrameImage(frame), context);
  }

  void _handleEscape() {
    if (!_sheets.close()) unawaited(_playerCtrl.exitFullscreen());
  }

  void _toggleLock() {
    if (!_isLocked) _sheets.close();
    setState(() => _isLocked = !_isLocked);
  }

  void _toggleSettings() {
    if (_isLocked || !mounted) return;
    _sheets.toggle(
      context,
      PlayerSheet.settings,
      isScrollControlled: false,
      padding: EdgeInsets.zero,
      builder: (_) => DovoPlayerOptionsPanel(showEditShortcut: widget.onEditVideo != null),
    );
  }

  void _toggleQueue() {
    if (_isLocked || !mounted) return;
    _sheets.toggle(
      context,
      PlayerSheet.queue,
      isScrollControlled: false,
      padding: EdgeInsets.zero,
      builder: (_) => const DovoQueueSheet(),
    );
  }

  void _toggleDiagnostics() {
    if (_isLocked || !mounted) return;
    _sheets.toggle(
      context,
      PlayerSheet.stats,
      title: 'Stats for Nerds',
      // A lighter shade: the stats are read against the playing video.
      barrierColor: DovoColors.scrimLight,
      builder: (_) => const DovoDiagnosticsOverlay(),
    );
  }

  Widget _wrapSheet(BuildContext context, Widget child) {
    return Shortcuts(
      shortcuts: _sheetShortcuts,
      child: Actions(
        actions: <Type, Action<Intent>>{
          ToggleDiagnosticsIntent: CallbackAction<ToggleDiagnosticsIntent>(onInvoke: (_) => _toggleDiagnostics()),
          ToggleQueueSheetIntent: CallbackAction<ToggleQueueSheetIntent>(onInvoke: (_) => _toggleQueue()),
          ToggleSettingsIntent: CallbackAction<ToggleSettingsIntent>(onInvoke: (_) => _toggleSettings()),
        },
        child: Focus(autofocus: true, child: child),
      ),
    );
  }

  /// Hands the current video to the editor; ignored while locked or when the action doesn't apply.
  void _editVideo() {
    final onEdit = widget.onEditVideo;
    if (onEdit == null || _isLocked) return;
    final state = ref.read(playerControllerProvider);
    if (!playerCanEditVideo(state)) return;
    _sheets.close();
    // FIX M-23 (QA-02): the controller's current position, not the raw snapshot, which can read 0
    // after a landed seek while paused (a late reset from the engine on a cold first launch).
    final position = _playerCtrl.currentPosition;
    if (kDebugMode) {
      debugPrint('[Player] Edit: state.position ${state.position.inMicroseconds} us, handing over ${position.inMicroseconds} us');
    }
    onEdit(PlayerEditRequest(media: state.currentMediaRef!, position: position, wasPlaying: state.isPlaying));
  }

  /// C: the next subtitle track (Off included), straight from the keyboard; the bar's Audio &
  /// Subtitles menu offers the same choices.
  void _cycleSubtitles() {
    final tracks = ref.read(playerControllerProvider).tracks;
    final ids = ['no', for (final track in tracks.subtitleTracks) track.id];
    final current = ids.indexOf(tracks.selectedSubtitleTrackId ?? 'no');
    _playerCtrl.setSubtitleTrack(ids[(current + 1) % ids.length]);
  }

  /// #: the next audio track, when there is more than one.
  void _cycleAudioTracks() {
    final tracks = ref.read(playerControllerProvider).tracks;
    final ids = [for (final track in tracks.audioTracks) track.id];
    if (ids.length < 2) return;
    final current = ids.indexOf(tracks.selectedAudioTrackId ?? ids.first);
    _playerCtrl.setAudioTrack(ids[(current + 1) % ids.length]);
  }

  Future<void> _onDragDone(List<String> paths) async {
    setState(() => _isDraggingFile = false);
    final refs = <MediaRef>[];
    for (final path in paths) {
      if (await FileSystemEntity.isDirectory(path)) {
        refs.addAll(await LibraryRepository.scanDirectory(path));
      } else {
        refs.add(LibraryRepository.mediaRefForFile(path));
      }
    }
    if (refs.isNotEmpty) {
      await ref.read(queueControllerProvider.notifier).playFrom(refs);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<PlayerState>(playerControllerProvider, (previous, next) {
      _latest = next;
      _syncNowPlaying(next);
      // LNK-01: playback paused: keep the frame on screen for Continue watching.
      final wasRunning = previous != null && (previous.isPlaying || previous.isBuffering);
      if (wasRunning && next.status == PlaybackStatus.paused) _captureFrame(next);
    });
    ref.listen<MediaRef?>(playerControllerProvider.select((s) => s.currentMediaRef), (previous, next) {
      // Zoom and rotation are per video.
      if (previous != next) _view.reset();
    });
    ref.listen<PlayerNativeState>(playerNativeStateProvider, (_, next) => _pipActive = next.pipActive);
    ref.listen<PlayerError?>(playerControllerProvider.select((s) => s.error), (_, error) {
      if (error == null) return;
      showPlayerToast(context, playerErrorMessage(error), kind: playerErrorToastKind(error));
    });
    final state = ref.watch(playerControllerProvider);
    final titleBarVisible = hasDesktopWindowChrome(context) && state.viewMode != ViewMode.fullscreen;
    final topInset = titleBarVisible ? DovoTitleBar.height : 0.0;
    final canEdit = widget.onEditVideo != null && playerCanEditVideo(state);

    return DovoDropTarget(
      onDragEntered: _isLocked ? null : (_) => setState(() => _isDraggingFile = true),
      onDragExited: _isLocked ? null : (_) => setState(() => _isDraggingFile = false),
      onDragDone: _isLocked ? null : _onDragDone,
      child: Shortcuts(
        shortcuts: _isLocked
            ? const <ShortcutActivator, Intent>{}
            : canEdit
                ? _editShortcuts
                : _shortcuts,
        child: Actions(
          actions: <Type, Action<Intent>>{
            PlayPauseIntent: CallbackAction<PlayPauseIntent>(onInvoke: (_) => _playerCtrl.togglePlay()),
            SeekIntent: CallbackAction<SeekIntent>(onInvoke: (intent) => _playerCtrl.seekBy(intent.delta)),
            VolumeDeltaIntent: CallbackAction<VolumeDeltaIntent>(
              onInvoke: (intent) => ref.read(playerVolumeProvider.notifier).setVolumeDelta(intent.delta),
            ),
            ToggleMuteIntent: CallbackAction<ToggleMuteIntent>(
              onInvoke: (_) => ref.read(playerVolumeProvider.notifier).toggleMute(),
            ),
            ToggleFullscreenIntent: CallbackAction<ToggleFullscreenIntent>(
              onInvoke: (_) => _playerCtrl.toggleFullscreen(),
            ),
            EscapeIntent: CallbackAction<EscapeIntent>(onInvoke: (_) => _handleEscape()),
            ToggleAlwaysOnTopIntent: CallbackAction<ToggleAlwaysOnTopIntent>(
              onInvoke: (_) => _playerCtrl.toggleAlwaysOnTop(),
            ),
            ToggleDiagnosticsIntent: CallbackAction<ToggleDiagnosticsIntent>(onInvoke: (_) => _toggleDiagnostics()),
            ToggleQueueSheetIntent: CallbackAction<ToggleQueueSheetIntent>(onInvoke: (_) => _toggleQueue()),
            ToggleSettingsIntent: CallbackAction<ToggleSettingsIntent>(onInvoke: (_) => _toggleSettings()),
            OpenFileIntent: CallbackAction<OpenFileIntent>(onInvoke: (_) => openVideoFiles(context, ref)),
            SpeedDeltaIntent: CallbackAction<SpeedDeltaIntent>(
              onInvoke: (intent) => _playerCtrl.setSpeedDelta(intent.delta),
            ),
            CycleSubtitleIntent: CallbackAction<CycleSubtitleIntent>(onInvoke: (_) => _cycleSubtitles()),
            CycleAudioTrackIntent: CallbackAction<CycleAudioTrackIntent>(onInvoke: (_) => _cycleAudioTracks()),
            EditVideoIntent: CallbackAction<EditVideoIntent>(onInvoke: (_) => _editVideo()),
            FrameStepIntent: CallbackAction<FrameStepIntent>(onInvoke: (intent) => _playerCtrl.frameStep(intent.direction)),
          },
          child: Focus(
            autofocus: true,
            child: Scaffold(
              backgroundColor: Colors.black,
              body: PlayerControlsInset(
                notifier: _controlsInset,
                child: Stack(
                  children: [
                    const Positioned.fill(child: DovoVideoViewport()),
                    Positioned.fill(
                      child: _leaving
                          ? const SizedBox.shrink()
                          : DovoControlsOverlay(
                        onOpenSettings: _toggleSettings,
                        onOpenQueue: _toggleQueue,
                        onToggleDiagnostics: _toggleDiagnostics,
                        sheets: _sheets,
                        isLocked: _isLocked,
                        onToggleLock: _toggleLock,
                        onBack: widget.onBack == null ? null : () => unawaited(_handleBack()),
                        onEditVideo: canEdit && !_isLocked ? _editVideo : null,
                        topInset: topInset,
                      ),
                    ),
                    if (titleBarVisible)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: DovoTitleBar(
                          title: _isLocked ? null : state.currentMediaRef?.title,
                          isAlwaysOnTop: state.isAlwaysOnTop,
                          onToggleAlwaysOnTop: _isLocked ? null : _playerCtrl.toggleAlwaysOnTop,
                        ),
                      ),
                    if (_isDraggingFile) const Positioned.fill(child: _DropHighlight()),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DropHighlight extends StatelessWidget {
  const _DropHighlight();

  @override
  Widget build(BuildContext context) {
    return const ColoredBox(
      color: DovoColors.scrim,
      child: Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: DovoSurface(
            shadow: DovoShadow.soft,
            constraints: BoxConstraints(maxWidth: 420),
            padding: EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                DovoIconTile(DovoIcons.import, size: 40),
                SizedBox(width: 14),
                Flexible(
                  child: Text(
                    'Drop videos or folders to play',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.headline,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
