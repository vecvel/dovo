import 'dart:async';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/player_controller.dart';
import '../controllers/providers.dart';
import '../diagnostics/dovo_diagnostics_overlay.dart';
import '../queue/dovo_queue_sheet.dart';
import '../settings/dovo_settings_panel.dart';
import 'dovo_controls_overlay.dart';
import 'dovo_player_actions.dart';
import 'dovo_video_viewport.dart';
import 'player_gesture_surface.dart';
import 'player_native_state.dart';
import 'player_options.dart';
import 'player_system_port.dart';
import 'player_view_transform.dart';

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
  /// everywhere: the top-bar button, the Playback sheet row, the E key and its cheat-sheet line.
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

  late final PlayerController _playerCtrl;
  bool _showSettings = false;
  bool _showQueue = false;
  bool _showDiagnostics = false;
  bool _isDraggingFile = false;
  bool _isLocked = false;
  late final VoidCallback _stopFullscreenSync;
  late final AppLifecycleListener _lifecycle;
  late final PlayerSystemPort _system;
  late final PlayerBrightness _brightness;
  late final PlayerViewController _view;
  late final PlayerSleepTimer _sleep;
  StreamSubscription<RemoteCommand>? _remote;

  /// The video track to bring back when the app returns after playing on in the background.
  String? _videoTrackBeforeHide;
  NowPlayingInfo? _nowPlaying;
  final Stopwatch _nowPlayingAge = Stopwatch();

  static bool get _isMobilePlatform =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

  @override
  void initState() {
    super.initState();
    _playerCtrl = ref.read(playerControllerProvider.notifier);
    if (_isMobilePlatform) PlayerOrientation.enter(this);
    _stopFullscreenSync = PlatformBridge.listenFullscreen(_playerCtrl.syncFullscreen);
    _lifecycle = AppLifecycleListener(onInactive: _playerCtrl.saveResumePoint, onHide: _onHide, onShow: _onShow);
    _system = ref.read(playerSystemPortProvider);
    _brightness = ref.read(playerBrightnessProvider.notifier);
    _view = ref.read(playerViewProvider.notifier);
    _sleep = ref.read(playerSleepTimerProvider.notifier);
    // HYB-03: follow the hybrid engine from the start (PiP and AirPlay state) and send it the saved
    // "Picture in Picture automatically" choice before the first file plays.
    ref.read(playerNativeStateProvider);
    ref.read(playerAutoPipProvider);
    unawaited(_system.activate());
    _remote = _system.commands.listen(_onRemoteCommand);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncNowPlaying(ref.read(playerControllerProvider));
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _stopFullscreenSync();
    _remote?.cancel();
    unawaited(_brightness.restore());
    unawaited(_system.deactivate());
    // The sleep timer and the view-only state end with the player; deferred like the fullscreen
    // exit below.
    scheduleMicrotask(() {
      // The whole scope may be gone when the app (or a test) tears down.
      if (_sleep.mounted && _sleep.isOn) _sleep.choose(0);
      if (_view.mounted) _view.reset();
    });
    // The engine may already be shut down when the whole app tears down.
    _playerCtrl.pause().ignore();
    // Library screens have no fullscreen control, so never leave the window stuck in it.
    // Deferred: listeners can't rebuild while the tree is being torn down.
    scheduleMicrotask(() => _playerCtrl.exitFullscreen().ignore());
    if (_isMobilePlatform) PlayerOrientation.release(this);
    super.dispose();
  }

  void _onHide() {
    _playerCtrl.saveResumePoint();
    if (!_isMobilePlatform) return;
    unawaited(_brightness.restore());
    final state = ref.read(playerControllerProvider);
    // HYB-03: on AVPlayer, Picture in Picture takes the picture along (already on, or starting by
    // itself as the app leaves while playing), so playback goes on untouched. The same holds while
    // AVPlayer plays on an AirPlay device: external playback goes on with the phone in the background.
    final native = ref.read(playerNativeStateProvider);
    final autoPip = native.pipPossible && state.isPlaying && ref.read(playerAutoPipProvider);
    if (native.onAvPlayer && (native.pipActive || native.airPlayActive || autoPip)) return;
    final keepPlaying = state.isPlaying && _system.supportsBackgroundAudio && ref.read(playerBackgroundAudioProvider);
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

  void _onShow() {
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
    final info = NowPlayingInfo(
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
    _nowPlaying = info;
    _nowPlayingAge
      ..reset()
      ..start();
    unawaited(_system.updateNowPlaying(info));
  }

  void _handleBack() {
    unawaited(_playerCtrl.pause());
    unawaited(_playerCtrl.exitFullscreen());
    // Upright right away, not when the closing route is finally disposed.
    if (_isMobilePlatform) unawaited(PlayerOrientation.release(this));
    widget.onBack?.call();
  }

  void _handleEscape() {
    if (_showSettings || _showQueue || _showDiagnostics) {
      setState(() {
        _showSettings = false;
        _showQueue = false;
        _showDiagnostics = false;
      });
    } else {
      unawaited(_playerCtrl.exitFullscreen());
    }
  }

  void _toggleLock() {
    setState(() {
      _isLocked = !_isLocked;
      if (_isLocked) {
        _showSettings = false;
        _showQueue = false;
        _showDiagnostics = false;
      }
    });
  }

  void _toggleSettings() {
    setState(() {
      _showSettings = !_showSettings;
      _showQueue = false;
    });
  }

  void _toggleQueue() {
    setState(() {
      _showQueue = !_showQueue;
      _showSettings = false;
    });
  }

  /// Hands the current video to the editor; ignored while locked or when the action doesn't apply.
  void _editVideo() {
    final onEdit = widget.onEditVideo;
    if (onEdit == null || _isLocked) return;
    final state = ref.read(playerControllerProvider);
    if (!playerCanEditVideo(state)) return;
    setState(() {
      _showSettings = false;
      _showQueue = false;
    });
    // FIX M-23 (QA-02): the controller's current position, not the raw snapshot, which can read 0
    // after a landed seek while paused (a late reset from the engine on a cold first launch).
    final position = _playerCtrl.currentPosition;
    if (kDebugMode) {
      debugPrint('[Player] Edit: state.position ${state.position.inMicroseconds} us, handing over ${position.inMicroseconds} us');
    }
    onEdit(PlayerEditRequest(media: state.currentMediaRef!, position: position, wasPlaying: state.isPlaying));
  }

  void _cycleSubtitles() {
    final tracks = ref.read(playerControllerProvider).tracks;
    final ids = ['no', for (final track in tracks.subtitleTracks) track.id];
    final current = ids.indexOf(tracks.selectedSubtitleTrackId ?? 'no');
    _playerCtrl.setSubtitleTrack(ids[(current + 1) % ids.length]);
  }

  void _cycleAudioTracks() {
    final tracks = ref.read(playerControllerProvider).tracks;
    final ids = [for (final track in tracks.audioTracks) track.id];
    if (ids.length < 2) return;
    final current = ids.indexOf(tracks.selectedAudioTrackId ?? ids.first);
    _playerCtrl.setAudioTrack(ids[(current + 1) % ids.length]);
  }

  Future<void> _onDragDone(DropDoneDetails details) async {
    setState(() => _isDraggingFile = false);
    final refs = <MediaRef>[];
    for (final file in details.files) {
      if (await FileSystemEntity.isDirectory(file.path)) {
        refs.addAll(await LibraryRepository.scanDirectory(file.path));
      } else {
        refs.add(LibraryRepository.mediaRefForFile(file.path));
      }
    }
    if (refs.isNotEmpty) {
      await ref.read(queueControllerProvider.notifier).playFrom(refs);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<PlayerState>(playerControllerProvider, (_, next) => _syncNowPlaying(next));
    ref.listen<MediaRef?>(playerControllerProvider.select((s) => s.currentMediaRef), (previous, next) {
      // Zoom and rotation are per video.
      if (previous != next) _view.reset();
    });
    ref.listen<PlayerError?>(playerControllerProvider.select((s) => s.error), (_, error) {
      if (error == null) return;
      showPlayerToast(context, playerErrorMessage(error), kind: playerErrorToastKind(error));
    });
    final state = ref.watch(playerControllerProvider);
    final insets = MediaQuery.paddingOf(context);
    final titleBarVisible = hasDesktopWindowChrome(context) && state.viewMode != ViewMode.fullscreen;
    final topInset = titleBarVisible ? DovoTitleBar.height : 0.0;
    final canEdit = widget.onEditVideo != null && playerCanEditVideo(state);

    return DropTarget(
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
              onInvoke: (intent) => _playerCtrl.setVolumeDelta(intent.delta),
            ),
            ToggleMuteIntent: CallbackAction<ToggleMuteIntent>(onInvoke: (_) => _playerCtrl.toggleMute()),
            ToggleFullscreenIntent: CallbackAction<ToggleFullscreenIntent>(
              onInvoke: (_) => _playerCtrl.toggleFullscreen(),
            ),
            EscapeIntent: CallbackAction<EscapeIntent>(onInvoke: (_) => _handleEscape()),
            ToggleAlwaysOnTopIntent: CallbackAction<ToggleAlwaysOnTopIntent>(
              onInvoke: (_) => _playerCtrl.toggleAlwaysOnTop(),
            ),
            ToggleDiagnosticsIntent: CallbackAction<ToggleDiagnosticsIntent>(
              onInvoke: (_) => setState(() => _showDiagnostics = !_showDiagnostics),
            ),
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
              body: Stack(
                children: [
                  const Positioned.fill(child: DovoVideoViewport()),
                  Positioned.fill(
                    child: DovoControlsOverlay(
                      onOpenSettings: _toggleSettings,
                      onOpenQueue: _toggleQueue,
                      onToggleDiagnostics: () => setState(() => _showDiagnostics = !_showDiagnostics),
                      isLocked: _isLocked,
                      onToggleLock: _toggleLock,
                      onBack: widget.onBack == null ? null : _handleBack,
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
                  if (_showSettings)
                    _PanelSlot(
                      topInset: topInset,
                      maxWidth: 360,
                      maxHeight: 640,
                      child: DovoSettingsPanel(
                        onClose: () => setState(() => _showSettings = false),
                        showEditShortcut: widget.onEditVideo != null,
                      ),
                    ),
                  if (_showQueue)
                    _PanelSlot(
                      topInset: topInset,
                      maxWidth: 380,
                      maxHeight: 560,
                      child: DovoQueueSheet(onClose: () => setState(() => _showQueue = false)),
                    ),
                  if (_showDiagnostics)
                    DovoDiagnosticsOverlay(
                      onClose: () => setState(() => _showDiagnostics = false),
                      padding: EdgeInsets.fromLTRB(
                        insets.left,
                        insets.top + topInset + 52,
                        insets.right,
                        insets.bottom + playerControlsReserve(context),
                      ),
                    ),
                  if (_isDraggingFile) const Positioned.fill(child: _DropHighlight()),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Places a floating panel at the bottom end, between the top bar and the controls; on short
/// screens it spans nearly the full height instead.
class _PanelSlot extends StatelessWidget {
  const _PanelSlot({
    required this.topInset,
    required this.maxWidth,
    required this.maxHeight,
    required this.child,
  });

  final double topInset;
  final double maxWidth;
  final double maxHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.paddingOf(context);
    final reserve = playerControlsReserve(context);
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < DovoBreakpoints.compact;
          final short = constraints.maxHeight < 520;
          final side = compact ? 12.0 : 16.0;
          return Padding(
            padding: EdgeInsets.fromLTRB(
              insets.left + side,
              insets.top + topInset + (short ? 8 : 64),
              insets.right + side,
              insets.bottom + (short ? 8 : reserve),
            ),
            child: Align(
              alignment: AlignmentDirectional.bottomEnd,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: compact ? double.infinity : maxWidth,
                  maxHeight: maxHeight,
                ),
                child: child,
              ),
            ),
          );
        },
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
