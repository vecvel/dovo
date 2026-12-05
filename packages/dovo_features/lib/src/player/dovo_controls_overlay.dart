import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart' show AirPlayButton;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/player_controller.dart';
import '../controllers/providers.dart';
import '../flags.dart';
import '../library/import/import_providers.dart' show importServiceProvider;
import '../share/wifi_share.dart';
import '../share/wifi_share_saves.dart';
import '../share/wifi_share_sheets.dart';
import 'dovo_player_actions.dart';
import 'link_save.dart' show playerLinkSaveTiles;
import 'player_airplay_button.dart';
import 'player_controls_inset.dart';
import 'player_gesture_surface.dart';
import 'player_native_state.dart';
import 'player_options.dart';
import 'player_sheets.dart';
import 'player_system_port.dart';
import 'player_view_transform.dart';
import 'player_volume_controller.dart';

enum TimeDisplayMode {
  currentAndTotal,
  remaining,
}

/// The bottom bar's optional controls, in priority order: when the row runs out of room the last
/// ones move into the ⋯ sheet first (owner 2026-12-04: Settings, then Queue, then Speed, then
/// Audio & Subtitles; Next and Previous stay longest and the volume slider goes before all).
enum _BarItem { next, previous, audioSubtitles, speed, queue, settings, volume }

enum _SeekSide { back, forward }

const List<double> _rowSpeeds = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0];
const List<double> _sheetSpeeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

class DovoControlsOverlay extends ConsumerStatefulWidget {
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenQueue;
  final VoidCallback onToggleDiagnostics;
  final bool isLocked;
  final VoidCallback onToggleLock;

  /// Shows a back chevron at the start of the top bar when set.
  final VoidCallback? onBack;

  /// Space taken at the top by the desktop title bar, which also shows the title.
  final double topInset;

  /// Opens the video editor (ARCH §17.1). Null hides the top-bar Edit button (and the Options
  /// sheet's "Edit video" row, offered only when the top bar has no room for the button); the
  /// screen passes null for remote media and while locked.
  final VoidCallback? onEditVideo;

  /// Opens the ⋯ Options sheet, so the player shows one sheet at a time; without it the sheet is
  /// pushed directly.
  final PlayerSheetHost? sheets;

  const DovoControlsOverlay({
    super.key,
    required this.onOpenSettings,
    required this.onOpenQueue,
    required this.onToggleDiagnostics,
    required this.isLocked,
    required this.onToggleLock,
    this.onBack,
    this.topInset = 0,
    this.onEditVideo,
    this.sheets,
  });

  @override
  ConsumerState<DovoControlsOverlay> createState() => _DovoControlsOverlayState();
}

class _DovoControlsOverlayState extends ConsumerState<DovoControlsOverlay> {
  static const Duration _hideDelay = Duration(seconds: 3);
  static const Duration _lockHideDelay = Duration(milliseconds: 2500);

  /// After a double-tap seek, single taps on the same side keep seeking for this long.
  static const Duration _seekStreakWindow = Duration(milliseconds: 800);
  static const double _buttonSize = 40;
  static const double _barPadding = 12;
  static const TextStyle _timeStyle = TextStyle(
    fontSize: 12.5,
    fontWeight: FontWeight.w600,
    color: DovoColors.textPrimary,
    fontFeatures: [FontFeature.tabularFigures()],
  );
  static const TextStyle _speedStyle = TextStyle(fontSize: 13, fontWeight: FontWeight.w600);

  bool _isVisible = true;

  /// Set once the controls have faded out fully. Until then they are still on screen, so a tap
  /// on the seek bar or a button acts on it instead of falling through to the video.
  bool _faded = false;

  /// Whether playback has run since the overlay appeared: the centre Play / frame-step cluster
  /// only stands for a real pause (owner 2026-11-25: no flash of it while a video opens).
  bool _hasPlayed = false;

  /// A video that opens paused shows the cluster after this grace instead.
  bool _openGraceOver = false;
  Timer? _openGraceTimer;
  Timer? _hideTimer;
  TimeDisplayMode _timeMode = TimeDisplayMode.currentAndTotal;

  bool _lockVisible = true;
  Timer? _lockHideTimer;

  Offset? _doubleTapPosition;
  final ValueNotifier<PlayerHud?> _hud = ValueNotifier<PlayerHud?>(null);

  /// What the bars show, so the ⋯ sheet offers exactly the rest (owner 2026-12-04: each control in
  /// one place), and follows when the bars change while it is open.
  final ValueNotifier<Set<_BarItem>> _barShown = ValueNotifier<Set<_BarItem>>(const {});
  final ValueNotifier<bool> _topBarShowsEdit = ValueNotifier<bool>(false);

  Timer? _noticeTimer;
  _SeekSide _seekSide = _SeekSide.forward;
  bool _seekActive = false;
  int _seekTotal = 0;
  int _seekPulse = 0;
  Timer? _seekStreakTimer;

  static bool get _supportsOrientationLock =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

  static bool get _isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  @override
  void initState() {
    super.initState();
    _openGraceTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() => _openGraceOver = true);
    });
    _scheduleHide();
    if (widget.isLocked) _scheduleLockHide();
  }

  @override
  void didUpdateWidget(DovoControlsOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isLocked == widget.isLocked) return;
    _hideTimer?.cancel();
    _isVisible = true;
    _faded = false;
    if (widget.isLocked) {
      _lockVisible = true;
      _scheduleLockHide();
    } else {
      _lockHideTimer?.cancel();
      _scheduleHide();
    }
  }

  @override
  void dispose() {
    _openGraceTimer?.cancel();
    _hideTimer?.cancel();
    _lockHideTimer?.cancel();
    _seekStreakTimer?.cancel();
    _noticeTimer?.cancel();
    _hud.dispose();
    _barShown.dispose();
    _topBarShowsEdit.dispose();
    super.dispose();
  }

  void _scheduleLockHide() {
    _lockHideTimer?.cancel();
    _lockHideTimer = Timer(_lockHideDelay, () {
      if (mounted && widget.isLocked) setState(() => _lockVisible = false);
    });
  }

  /// While locked, any tap (or mouse movement) brings the unlock button back for a moment.
  void _revealLock() {
    if (!_lockVisible) setState(() => _lockVisible = true);
    _scheduleLockHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(_hideDelay, () {
      if (!mounted || !ref.read(playerControllerProvider).isPlaying) return;
      // The bar's menus (Audio & Subtitles, Speed) hang from their buttons: the bars stay while
      // one is open and fade the usual delay after it closes, like the system player.
      if (DovoMenuAnchor.anyOpen) {
        _scheduleHide();
        return;
      }
      setState(() => _isVisible = false);
    });
  }

  void _reveal() {
    if (!_isVisible) {
      setState(() {
        _isVisible = true;
        _faded = false;
      });
    }
    _scheduleHide();
  }

  void _hide() {
    _hideTimer?.cancel();
    setState(() => _isVisible = false);
  }

  /// Left and right thirds seek on touch screens; the middle keeps its tap behaviour.
  _SeekSide? _seekSideAt(Offset position, double width) {
    if (!context.isTouchPlatform || width <= 0) return null;
    if (position.dx < width * 0.35) return _SeekSide.back;
    if (position.dx > width * 0.65) return _SeekSide.forward;
    return null;
  }

  void _onBackgroundTap(Offset position, double width) {
    final side = _seekSideAt(position, width);
    if (side != null && _seekActive && side == _seekSide) {
      _seek(side);
      return;
    }
    if (context.isTouchPlatform) {
      _isVisible ? _hide() : _reveal();
      return;
    }
    ref.read(playerControllerProvider.notifier).togglePlay();
    _reveal();
  }

  void _onBackgroundDoubleTap(double width) {
    final position = _doubleTapPosition;
    final side = position == null ? null : _seekSideAt(position, width);
    if (side != null) {
      _seek(side);
      return;
    }
    final playerCtrl = ref.read(playerControllerProvider.notifier);
    if (context.isTouchPlatform) {
      playerCtrl.togglePlay();
    } else {
      playerCtrl.toggleFullscreen();
    }
    _reveal();
  }

  void _seek(_SeekSide side) {
    final step = ref.read(doubleTapSeekProvider);
    ref
        .read(playerControllerProvider.notifier)
        .seekBy(Duration(seconds: side == _SeekSide.back ? -step : step));
    HapticFeedback.selectionClick();
    final continuing = _seekActive && side == _seekSide;
    setState(() {
      _seekTotal = continuing ? _seekTotal + step : step;
      _seekSide = side;
      _seekActive = true;
      _seekPulse++;
    });
    _seekStreakTimer?.cancel();
    _seekStreakTimer = Timer(_seekStreakWindow, () {
      if (mounted) setState(() => _seekActive = false);
    });
  }

  /// The rotate button: the next side each tap (portrait, landscape left, landscape right).
  void _toggleOrientation() => PlayerOrientation.rotateNext(MediaQuery.orientationOf(context));

  /// A short notice in the HUD capsule ("Rotated 90°").
  void _notice(IconData icon, String label) {
    _noticeTimer?.cancel();
    _hud.value = NoticeHud(icon, label);
    _noticeTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted && _hud.value is NoticeHud) _hud.value = null;
    });
  }

  /// Turns the picture a quarter clockwise on screen; the file is not changed.
  void _rotateView() {
    ref.read(playerViewProvider.notifier).rotateClockwise();
    final turns = ref.read(playerViewProvider).quarterTurns;
    _notice(DovoIcons.rotateRight, turns == 0 ? 'Rotation off' : 'Rotated ${turns * 90}°');
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(playerControllerProvider.select((s) => s.isPlaying), (_, playing) {
      if (playing) {
        _scheduleHide();
      } else {
        _reveal();
      }
    });
    final state = ref.watch(playerControllerProvider);
    final queue = ref.watch(queueControllerProvider);
    final padding = MediaQuery.paddingOf(context);
    // The subtitles move up out from under the bottom bar while it shows and drop back as it fades.
    final inset = PlayerControlsInset.notifierOf(context);
    if (inset != null) {
      final shown = _isVisible && !widget.isLocked && playerHasMedia(state);
      _publishAfterFrame(inset, shown ? playerControlsReserve(context) + padding.bottom : 0.0);
    }

    if (widget.isLocked) return _buildLocked(context);

    final topBar = _buildTopBar(state, padding);
    if (!playerHasMedia(state)) {
      return Stack(children: [Positioned(top: 0, left: 0, right: 0, child: topBar)]);
    }

    final playerCtrl = ref.read(playerControllerProvider.notifier);
    final showSpinner = state.isBuffering || state.status == PlaybackStatus.loading;
    if (state.isPlaying) _hasPlayed = true;

    return MouseRegion(
      onHover: (_) => _reveal(),
      child: Stack(
        children: [
          Positioned.fill(
            child: PlayerGestureSurface(
              key: const ValueKey('player-gesture-surface'),
              hud: _hud,
              onTapUp: _onBackgroundTap,
              onDoubleTapDown: (position) => _doubleTapPosition = position,
              onDoubleTap: _onBackgroundDoubleTap,
              onGestureStart: () {
                if (_isVisible) _hide();
              },
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              ignoring: !_isVisible && _faded,
              child: AnimatedOpacity(
                opacity: _isVisible ? 1.0 : 0.0,
                duration: DovoMotion.slow,
                curve: DovoMotion.curve,
                onEnd: () {
                  if (!_isVisible && !_faded) setState(() => _faded = true);
                },
                child: Listener(
                  onPointerDown: (_) => _reveal(),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: IgnorePointer(
                          child: _Scrims(
                            padding: padding,
                            topInset: widget.topInset,
                            bottomReserve: playerControlsReserve(context),
                          ),
                        ),
                      ),
                      Positioned(top: 0, left: 0, right: 0, child: topBar),
                      // In Picture in Picture the small window has its own play button.
                      if (!state.isPlaying &&
                          !showSpinner &&
                          !ref.watch(playerNativeStateProvider).pipActive &&
                          (state.isEnded || _hasPlayed || _openGraceOver))
                        Center(child: _buildCenterPlay(state, playerCtrl)),
                      Positioned(left: 0, right: 0, bottom: 0, child: _buildBottomBar(state, queue, padding)),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (showSpinner) const IgnorePointer(child: Center(child: DovoSpinner(size: 36))),
          Positioned.fill(
            child: IgnorePointer(
              child: _SeekIndicator(
                side: _seekSide,
                seconds: _seekTotal,
                visible: _seekActive,
                pulse: _seekPulse,
              ),
            ),
          ),
          Positioned.fill(child: PlayerHudLayer(hud: _hud)),
        ],
      ),
    );
  }

  /// Built outside the fading controls so no in-flight hide animation of theirs can affect it. The
  /// unlock button fades away on its own; any tap brings it back without unlocking.
  Widget _buildLocked(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return MouseRegion(
      onHover: (_) => _revealLock(),
      child: Stack(
        key: const ValueKey('locked'),
        children: [
          Positioned.fill(
            child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _revealLock),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomInset + 24),
              child: IgnorePointer(
                ignoring: !_lockVisible,
                child: AnimatedOpacity(
                  opacity: _lockVisible ? 1.0 : 0.0,
                  duration: DovoMotion.slow,
                  curve: DovoMotion.curve,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(shape: BoxShape.circle, boxShadow: DovoShadows.subtle),
                    child: DovoIconButton(
                      icon: DovoIcons.lock,
                      variant: DovoIconButtonVariant.filled,
                      size: 52,
                      iconSize: 24,
                      semanticLabel: 'Unlock controls',
                      onPressed: widget.onToggleLock,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCenterPlay(PlayerState state, PlayerController playerCtrl) {
    final ended = state.isEnded;
    final play = _buildPlayDisc(state, playerCtrl);
    // Paused mid-video: step one frame back or forward on either side of Play.
    if (ended || state.duration <= Duration.zero) return play;
    Widget step(int direction) => DovoIconButton(
          key: ValueKey(direction < 0 ? 'player-frame-back' : 'player-frame-forward'),
          icon: direction < 0 ? DovoIcons.frameBack : DovoIcons.frameForward,
          variant: DovoIconButtonVariant.filled,
          size: DovoSpacing.minTapTarget,
          iconSize: 26,
          tooltip: direction < 0 ? 'Previous frame (,)' : 'Next frame (.)',
          semanticLabel: direction < 0 ? 'Previous frame' : 'Next frame',
          onPressed: () => playerCtrl.frameStep(direction),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [step(-1), const SizedBox(width: 28), play, const SizedBox(width: 28), step(1)],
    );
  }

  Widget _buildPlayDisc(PlayerState state, PlayerController playerCtrl) {
    final ended = state.isEnded;
    return DecoratedBox(
      decoration: const BoxDecoration(shape: BoxShape.circle, boxShadow: DovoShadows.subtle),
      child: DovoIconButton(
        icon: ended ? DovoIcons.replay : DovoIcons.play,
        variant: DovoIconButtonVariant.primary,
        size: 64,
        iconSize: 34,
        tooltip: ended ? 'Replay' : 'Play',
        onPressed: ended
            ? () async {
                await playerCtrl.seek(Duration.zero);
                await playerCtrl.play();
              }
            : playerCtrl.play,
      ),
    );
  }

  Widget _buildTopBar(PlayerState state, EdgeInsets padding) {
    final title = widget.topInset == 0 ? state.currentMediaRef?.title : null;
    final hasMedia = playerHasMedia(state);
    // HYB-03: Picture in Picture and AVPlayer's AirPlay (iOS hybrid player).
    final nativeControls = ref.watch(playerNativeControlsProvider);
    final native = ref.watch(playerNativeStateProvider);
    final showPip = hasMedia && nativeControls && native.offersPip;
    // On AVPlayer the video itself goes over AirPlay; on libmpv the route picker sends the sound.
    final showAvAirPlay = hasMedia && nativeControls && native.onAvPlayer;
    final showAudioAirPlay = hasMedia && !showAvAirPlay && ref.watch(playerAirPlayAvailableProvider);
    return Padding(
      padding: EdgeInsets.fromLTRB(8 + padding.left, padding.top + widget.topInset + 6, 8 + padding.right, 12),
      child: LayoutBuilder(builder: (context, constraints) {
        // Every top-bar button is one touch target wide. On the narrowest screens Edit (then in the
        // Options sheet) and then Stats give way before the row could overflow.
        final slot = context.isTouchPlatform ? DovoSpacing.minTapTarget : 40.0;
        final fixed = (widget.onBack != null ? 1 : 0) +
            (hasMedia ? 1 : 0) + // Lock
            (showPip ? 1 : 0) +
            (showAvAirPlay || showAudioAirPlay ? 1 : 0);
        var room = ((constraints.maxWidth / slot).floor() - fixed).clamp(0, 2);
        final showEdit = hasMedia && widget.onEditVideo != null && room-- > 0;
        final showStats = hasMedia && room > 0;
        _publishAfterFrame(_topBarShowsEdit, showEdit);
        return Row(
          children: [
            if (widget.onBack != null)
              DovoIconButton(
                icon: DovoIcons.back,
                iconSize: 18,
                tooltip: 'Back',
                semanticLabel: 'Back',
                onPressed: widget.onBack,
              ),
            Expanded(
              child: title == null
                  ? const SizedBox.shrink()
                  : DovoMarqueeText(
                      title,
                      style: DovoTextStyles.headline,
                      leftBleed: widget.onBack != null ? DovoSpacing.lg : 0,
                      rightBleed: hasMedia ? DovoSpacing.sm : 0,
                    ),
            ),
            if (hasMedia) ...[
              if (showEdit)
                DovoIconButton(
                  key: const ValueKey('player-edit-video'),
                  icon: DovoIcons.editVideo,
                  iconSize: 20,
                  tooltip: 'Edit video (E)',
                  semanticLabel: 'Edit this video',
                  onPressed: widget.onEditVideo,
                ),
              if (showPip)
                DovoIconButton(
                  key: const ValueKey('player-pip'),
                  icon: DovoIcons.pip,
                  iconSize: 20,
                  tooltip: native.pipActive ? 'Exit Picture in Picture' : 'Picture in Picture',
                  semanticLabel: native.pipActive ? 'Exit Picture in Picture' : 'Picture in Picture',
                  onPressed: () => unawaited(_togglePictureInPicture(native)),
                ),
              if (showAvAirPlay || showAudioAirPlay)
                _buildAirPlayButton(native, showAvAirPlay: showAvAirPlay),
              DovoIconButton(
                icon: DovoIcons.unlock,
                iconSize: 20,
                tooltip: 'Lock controls',
                onPressed: widget.onToggleLock,
              ),
              if (showStats)
                DovoIconButton(
                  icon: DovoIcons.info,
                  iconSize: 20,
                  tooltip: 'Stats for nerds (I)',
                  onPressed: widget.onToggleDiagnostics,
                ),
            ],
          ],
        );
      }),
    );
  }

  static const double _systemPickerHitOpacity = 0.02;

  Widget _buildAirPlayButton(PlayerNativeState native, {required bool showAvAirPlay}) {
    final usesSystemPicker = showAvAirPlay || defaultTargetPlatform == TargetPlatform.iOS;
    final picker = showAvAirPlay
        ? const AirPlayButton(key: ValueKey('player-airplay-video'), tint: DovoColors.textPrimary)
        : const PlayerAirPlayButton();
    if (!usesSystemPicker) return picker;
    return Stack(
      alignment: Alignment.center,
      children: [
        Opacity(opacity: _systemPickerHitOpacity, child: picker),
        IgnorePointer(
          child: DovoIcon(
            DovoIcons.airplay,
            size: DovoIconSizes.lg,
            color: native.airPlayActive ? DovoColors.primaryLight : DovoColors.textPrimary,
          ),
        ),
      ],
    );
  }

  Future<void> _togglePictureInPicture(PlayerNativeState native) async {
    _scheduleHide();
    final engine = ref.read(playbackEngineProvider);
    try {
      if (native.pipActive) {
        await engine.stopPictureInPicture();
      } else {
        await engine.startPictureInPicture();
      }
    } on Object {
      if (mounted) showPlayerToast(context, "Couldn't start Picture in Picture.", kind: DovoToastKind.error);
    }
  }

  Widget _buildBottomBar(PlayerState state, QueueState queue, EdgeInsets padding) {
    final playerCtrl = ref.read(playerControllerProvider.notifier);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        _barPadding + padding.left,
        12,
        _barPadding + padding.right,
        8 + padding.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: DovoSeekBar(
              position: state.position,
              duration: state.duration,
              buffer: state.cacheEnd,
              chapters: state.chapters,
              abLoop: state.abLoop,
              onSeek: playerCtrl.seek,
            ),
          ),
          const SizedBox(height: 2),
          LayoutBuilder(
            builder: (context, constraints) => _buildControlsRow(context, state, queue, constraints.maxWidth),
          ),
        ],
      ),
    );
  }

  /// Sets [notifier] to [value] after this frame: the bars learn their layout while laying out,
  /// when listeners (the open ⋯ sheet) can't rebuild yet.
  void _publishAfterFrame<T>(ValueNotifier<T> notifier, T value) {
    final current = notifier.value;
    final same = value is Set && current is Set ? setEquals(value, current) : value == current;
    if (same) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) notifier.value = value;
    });
  }

  /// Lays out the control row for [width]: Play, the time, rotate (phones), fullscreen (desktop)
  /// and ⋯ always stay inline; the [_BarItem]s follow in priority order while they fit, and the
  /// first one that doesn't fit takes every later one into the ⋯ sheet with it, so they leave in
  /// the order the owner set. The sheet offers exactly what the row leaves out.
  Widget _buildControlsRow(BuildContext context, PlayerState state, QueueState queue, double width) {
    final playerCtrl = ref.read(playerControllerProvider.notifier);
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    final touch = context.isTouchPlatform;
    final button = touch ? math.max(_buttonSize, DovoSpacing.minTapTarget) : _buttonSize;
    final compact = width < DovoBreakpoints.compact;
    final rotate = _supportsOrientationLock;
    final fullscreen = _isDesktop;
    final hasPrevious = queue.hasPrevious || state.position.inSeconds > 5;
    final speedLabel = formatPlaybackSpeed(state.speed);

    final candidates = <_BarItem, double>{
      if (queue.hasNext) _BarItem.next: button,
      if (hasPrevious) _BarItem.previous: button,
      _BarItem.audioSubtitles: button,
      _BarItem.speed: _textWidth(context, speedLabel, _speedStyle) + 42 + 8,
      _BarItem.queue: button,
      _BarItem.settings: button,
      if (!compact) _BarItem.volume: (touch ? DovoSpacing.minTapTarget : 36) + 96 + 40 + 4,
    };

    final fullTime = _formatTime(state.position, state.duration, _timeMode);
    final fullTimeWidth = _timeExtent(context, state.duration);
    // Play, rotate or fullscreen, and ⋯: the sheet always has the loop, the sleep timer and the
    // frame tools, which have no bar button.
    final mandatory = button + (rotate ? button : 0) + (fullscreen ? button : 0) + button;
    final shown = <_BarItem>{};
    var used = mandatory + fullTimeWidth;
    for (final MapEntry(key: item, value: extent) in candidates.entries) {
      if (used + extent > width) break;
      shown.add(item);
      used += extent;
    }
    _publishAfterFrame(_barShown, shown);
    final timeFits = mandatory + fullTimeWidth <= width;
    final timeLabel = timeFits || _timeMode == TimeDisplayMode.remaining
        ? fullTime
        : formatPlaybackDuration(state.position);

    return Row(
      children: [
        DovoIconButton(
          icon: state.isPlaying ? DovoIcons.pause : DovoIcons.play,
          iconSize: 28,
          tooltip: state.isPlaying ? 'Pause (Space)' : 'Play (Space)',
          onPressed: playerCtrl.togglePlay,
        ),
        if (shown.contains(_BarItem.previous))
          DovoIconButton(
            icon: DovoIcons.skipPrevious,
            iconSize: 24,
            tooltip: 'Previous',
            onPressed: queueCtrl.previous,
          ),
        if (shown.contains(_BarItem.next))
          DovoIconButton(
            icon: DovoIcons.skipNext,
            iconSize: 24,
            tooltip: 'Next',
            onPressed: queueCtrl.next,
          ),
        if (shown.contains(_BarItem.volume))
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Consumer(
              builder: (context, ref, _) {
                final vol = ref.watch(playerVolumeProvider);
                final volCtrl = ref.read(playerVolumeProvider.notifier);
                return DovoVolumeSlider(
                  volume: vol.volume,
                  muted: vol.muted,
                  onChangeStart: volCtrl.beginDrag,
                  onChangeEnd: volCtrl.endDrag,
                  onVolumeChanged: (v) => unawaited(volCtrl.setVolume(v, fromDrag: true)),
                  onToggleMute: () => unawaited(volCtrl.toggleMute()),
                );
              },
            ),
          ),
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: _buildTime(timeLabel),
          ),
        ),
        if (shown.contains(_BarItem.audioSubtitles)) _buildAudioSubtitlesButton(state, playerCtrl),
        if (shown.contains(_BarItem.speed))
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: DovoDropdown<double>(
              value: state.speed,
              compact: true,
              label: 'Speed',
              tooltip: 'Playback speed ([ / ])',
              // White over the video, like the bar's other controls.
              chevronColor: DovoColors.textPrimary,
              menuWidth: 140,
              placeholder: speedLabel,
              options: [for (final s in _rowSpeeds) DovoOption(value: s, label: formatPlaybackSpeed(s))],
              onChanged: playerCtrl.setSpeed,
            ),
          ),
        if (shown.contains(_BarItem.queue))
          DovoIconButton(
            icon: DovoIcons.queue,
            iconSize: 24,
            tooltip: 'Queue (P)',
            onPressed: widget.onOpenQueue,
          ),
        if (shown.contains(_BarItem.settings))
          DovoIconButton(
            icon: DovoIcons.settings,
            iconSize: 20,
            tooltip: 'Settings',
            onPressed: widget.onOpenSettings,
          ),
        if (rotate)
          DovoIconButton(
            icon: DovoIcons.orientation,
            iconSize: 20,
            tooltip: 'Rotate screen',
            onPressed: _toggleOrientation,
          ),
        if (fullscreen)
          DovoIconButton(
            icon: state.viewMode == ViewMode.fullscreen ? DovoIcons.fullscreenExit : DovoIcons.fullscreen,
            iconSize: 24,
            tooltip: 'Fullscreen (F)',
            onPressed: playerCtrl.toggleFullscreen,
          ),
        DovoIconButton(
          icon: DovoIcons.more,
          iconSize: 24,
          tooltip: 'More options',
          onPressed: () => _showMoreSheet(context),
        ),
      ],
    );
  }

  Widget _buildTime(String label) {
    final remaining = _timeMode == TimeDisplayMode.remaining;
    return DovoPressable(
      borderRadius: DovoRadius.controlAll,
      semanticLabel: remaining ? 'Time remaining $label' : 'Elapsed time $label',
      tooltip: remaining ? 'Show elapsed time' : 'Show remaining time',
      onTap: () => setState(() {
        _timeMode = remaining ? TimeDisplayMode.currentAndTotal : TimeDisplayMode.remaining;
      }),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Text(label, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: _timeStyle),
      ),
    );
  }

  /// One button for the audio track and the subtitles, like the system player (owner 2026-12-04).
  /// It is offered whenever a video plays, since a subtitle file can be loaded onto any video; its
  /// Audio section shows only when there is another track to switch to. C and # still switch
  /// directly, without the menu.
  Widget _buildAudioSubtitlesButton(PlayerState state, PlayerController playerCtrl) {
    final tracks = state.tracks;
    final selectedId = tracks.selectedSubtitleTrackId;
    final isOn = _subtitlesOn(tracks);
    final secondId = _secondSubtitleId(tracks);
    final secondCandidates = _secondSubtitleCandidates(tracks);
    return DovoMenuIconTrigger(
      key: const ValueKey('player-audio-subtitles'),
      icon: DovoIcons.audioSubtitles,
      iconSize: 22,
      tooltip: 'Audio & Subtitles',
      menuWidth: 260,
      entries: [
        if (tracks.audioTracks.length > 1) ...[
          const DovoMenuHeader('Audio'),
          for (final track in tracks.audioTracks)
            DovoMenuItem(
              label: tracks.trackLabel(track),
              selected: track.id == tracks.selectedAudioTrackId,
              onTap: () => playerCtrl.setAudioTrack(track.id),
            ),
          const DovoMenuDivider(),
        ],
        const DovoMenuHeader('Subtitles'),
        DovoMenuItem(label: 'Off', selected: !isOn, onTap: () => playerCtrl.setSubtitleTrack('no')),
        for (final track in tracks.subtitleTracks)
          DovoMenuItem(
            label: tracks.trackLabel(track),
            selected: track.id == selectedId,
            onTap: () => playerCtrl.setSubtitleTrack(track.id),
          ),
        // A second line at the top of the picture (two languages at once), once a first one is on
        // and the file has another.
        if (isOn && secondCandidates.isNotEmpty) ...[
          const DovoMenuDivider(),
          const DovoMenuHeader('Second subtitle (top)'),
          DovoMenuItem(
            label: 'Off',
            selected: secondId == null,
            onTap: () => playerCtrl.setSecondarySubtitleTrack('no'),
          ),
          for (final track in secondCandidates)
            DovoMenuItem(
              label: tracks.trackLabel(track),
              selected: track.id == secondId,
              onTap: () => playerCtrl.setSecondarySubtitleTrack(track.id),
            ),
        ],
        const DovoMenuDivider(),
        DovoMenuItem(
          label: 'Load subtitle file…',
          icon: DovoIcons.fileAdd,
          onTap: () => unawaited(loadExternalSubtitle(context, ref)),
        ),
      ],
    );
  }

  static bool _subtitlesOn(TrackSelection tracks) {
    final id = tracks.selectedSubtitleTrackId;
    return id != null && id != 'no';
  }

  static String? _secondSubtitleId(TrackSelection tracks) {
    final second = tracks.selectedSecondarySubtitleTrackId;
    return second == null || second == 'no' ? null : second;
  }

  /// The tracks the second subtitle line can show: every track but the first line's, those in
  /// another language leading.
  static List<MediaTrack> _secondSubtitleCandidates(TrackSelection tracks) {
    final selectedId = tracks.selectedSubtitleTrackId;
    final first = tracks.subtitleTracks.where((t) => t.id == selectedId).firstOrNull;
    int differs(MediaTrack t) => t.language != null && t.language != first?.language ? 0 : 1;
    return [
      for (final t in tracks.subtitleTracks)
        if (t.id != selectedId) t,
    ]..sort((a, b) => differs(a).compareTo(differs(b)));
  }

  /// The ⋯ Options sheet: what the bars leave out at this width, then the actions that never have
  /// a bar button (loop, sleep timer, rotate view, frame and save tools). It follows the bars while
  /// open, so a rotation that changes them changes the sheet too.
  void _showMoreSheet(BuildContext context) {
    // The save outlives the sheet: its toast shows from the overlay's context.
    final overlayContext = this.context;
    Widget builder(BuildContext sheetContext) => ListenableBuilder(
          listenable: Listenable.merge([_barShown, _topBarShowsEdit]),
          builder: (context, _) => Consumer(
            builder: (context, ref, _) => _buildMoreSheet(sheetContext, overlayContext, ref),
          ),
        );
    final sheets = widget.sheets;
    if (sheets != null) {
      sheets.show(context, PlayerSheet.more, title: 'Options', builder: builder);
    } else {
      showDovoSheet<void>(context, title: 'Options', builder: builder);
    }
  }

  Widget _buildMoreSheet(BuildContext sheetContext, BuildContext overlayContext, WidgetRef ref) {
    final onBar = _barShown.value;
    final state = ref.watch(playerControllerProvider);
    final queue = ref.watch(queueControllerProvider);
    final playerCtrl = ref.read(playerControllerProvider.notifier);
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    final tracks = state.tracks;
    final showPrevious = (queue.hasPrevious || state.position.inSeconds > 5) && !onBar.contains(_BarItem.previous);
    final showNext = queue.hasNext && !onBar.contains(_BarItem.next);
    final count = queue.items.length;
    final loopMode = playerLoopModeOf(state, queue);
    final sleep = ref.watch(playerSleepTimerProvider);
    final view = ref.watch(playerViewProvider);
    final frameDestination = playerFrameDestination(ref);
    final supportsBackground = ref.watch(playerSystemPortProvider).supportsBackgroundAudio;

    void closeThen(VoidCallback action) {
      Navigator.of(sheetContext).pop();
      action();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showPrevious || showNext) ...[
          const SizedBox(height: 4),
          DovoButtonBar(
            reverseWhenStacked: false,
            children: [
              if (showPrevious)
                DovoButton.secondary(
                  key: const ValueKey('player-sheet-previous'),
                  label: 'Previous',
                  icon: DovoIcons.skipPrevious,
                  onPressed: () => closeThen(queueCtrl.previous),
                ),
              if (showNext)
                DovoButton.secondary(
                  key: const ValueKey('player-sheet-next'),
                  label: 'Next',
                  icon: DovoIcons.skipNext,
                  onPressed: () => closeThen(queueCtrl.next),
                ),
            ],
          ),
        ],
        if (!onBar.contains(_BarItem.volume)) ...[
          const _SheetLabel('Volume'),
          Consumer(builder: (context, ref, _) {
            final vol = ref.watch(playerVolumeProvider);
            final volCtrl = ref.read(playerVolumeProvider.notifier);
            return _SheetVolumeRow(
              key: const ValueKey('player-sheet-volume'),
              volume: vol.volume,
              muted: vol.muted,
              onChangeStart: volCtrl.beginDrag,
              onChangeEnd: volCtrl.endDrag,
              onChanged: (v) => unawaited(volCtrl.setVolume(v, fromDrag: true)),
              onToggleMute: () => unawaited(volCtrl.toggleMute()),
            );
          }),
        ],
        if (!onBar.contains(_BarItem.speed)) ...[
          const _SheetLabel('Speed'),
          DovoSegmentedControl<double>(
            key: const ValueKey('player-sheet-speed'),
            value: state.speed,
            options: [for (final s in _sheetSpeeds) DovoOption(value: s, label: formatPlaybackSpeed(s))],
            onChanged: playerCtrl.setSpeed,
          ),
        ],
        if (!onBar.contains(_BarItem.audioSubtitles)) ..._sheetAudioSubtitles(tracks, playerCtrl, overlayContext, closeThen),
        const _SheetLabel('Loop'),
        DovoSegmentedControl<PlayerLoopMode>(
          key: const ValueKey('player-sheet-loop'),
          value: loopMode,
          options: const [
            DovoOption(value: PlayerLoopMode.off, label: 'Off'),
            DovoOption(value: PlayerLoopMode.one, label: 'This video'),
            DovoOption(value: PlayerLoopMode.ab, label: 'A–B'),
          ],
          onChanged: (mode) => unawaited(setPlayerLoopMode(ref, mode)),
        ),
        if (state.abLoop case final loop?) ...[
          const SizedBox(height: 8),
          Text(
            'A ${formatPlaybackDuration(loop.a)} · B ${loop.b == null ? '–' : formatPlaybackDuration(loop.b!)}',
            key: const ValueKey('player-sheet-ab-status'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: DovoTextStyles.body.copyWith(color: DovoColors.textSecondary),
          ),
          const SizedBox(height: 8),
          DovoButton.secondary(
            key: const ValueKey('player-sheet-set-b'),
            label: loop.b == null ? 'Set B here' : 'Move B here',
            expand: true,
            onPressed: () => unawaited(setPlayerLoopB(ref)),
          ),
        ],
        const _SheetLabel('Sleep timer'),
        DovoSegmentedControl<int>(
          key: const ValueKey('player-sheet-sleep'),
          value: sleep.choice,
          options: [for (final c in sleepTimerChoices) DovoOption(value: c, label: sleepTimerChoiceLabel(c))],
          onChanged: ref.read(playerSleepTimerProvider.notifier).choose,
        ),
        if (sleepTimerStatus(sleep, DateTime.now()) case final status?) ...[
          const SizedBox(height: 8),
          Text(
            status,
            key: const ValueKey('player-sheet-sleep-status'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: DovoTextStyles.body.copyWith(color: DovoColors.textSecondary),
          ),
        ],
        const SizedBox(height: 16),
        Container(height: DovoBorders.width, color: DovoColors.hairline),
        const SizedBox(height: 8),
        DovoListTile(
          key: const ValueKey('player-sheet-rotate'),
          leading: const DovoIconTile(DovoIcons.rotateRight),
          title: 'Rotate view',
          subtitle: view.isRotated ? 'Turned ${view.quarterTurns * 90}° · the file is unchanged' : 'Turn the picture 90°',
          onTap: () => closeThen(_rotateView),
        ),
        if (frameDestination != null)
          DovoListTile(
            key: const ValueKey('player-sheet-save-frame'),
            leading: const DovoIconTile(DovoIcons.photoAdd),
            title: 'Save frame as photo',
            subtitle: frameDestination == FrameDestination.library ? 'To your Dovo folders' : 'To Photos',
            onTap: () => closeThen(() => unawaited(savePlayerFrame(overlayContext, this.ref))),
          ),
        if (supportsBackground)
          DovoSwitchRow(
            key: const ValueKey('player-sheet-background-audio'),
            leading: const DovoIconTile(DovoIcons.headphones),
            title: 'Play in background',
            subtitle: 'Keep the sound going outside Dovo',
            value: ref.watch(playerBackgroundAudioProvider),
            onChanged: (on) => unawaited(ref.read(playerBackgroundAudioProvider.notifier).set(on)),
          ),
        // HYB-03: Picture in Picture by itself when leaving the app while a video plays.
        if (ref.watch(playerNativeControlsProvider))
          DovoSwitchRow(
            key: const ValueKey('player-sheet-auto-pip'),
            leading: const DovoIconTile(DovoIcons.pip),
            title: 'Picture in Picture automatically',
            subtitle: 'Keep watching in a small window when you leave Dovo',
            value: ref.watch(playerAutoPipProvider),
            onChanged: (on) => unawaited(ref.read(playerAutoPipProvider.notifier).set(on)),
          ),
        if (widget.onEditVideo case final onEdit? when !_topBarShowsEdit.value)
          DovoListTile(
            key: const ValueKey('player-sheet-edit-video'),
            leading: const DovoIconTile(DovoIcons.editVideo),
            title: 'Edit video',
            subtitle: 'Trim, add text, captions and more',
            showChevron: true,
            onTap: () => closeThen(onEdit),
          ),
        if (ref.watch(importServiceProvider) != null && saveableCurrentMedia(ref) != null)
          DovoListTile(
            key: const ValueKey('player-sheet-save-to-dovo'),
            leading: const DovoIconTile(DovoIcons.import),
            title: 'Save to Dovo folder',
            subtitle: 'Keep a copy in your Dovo folders',
            onTap: () => closeThen(() => unawaited(saveToDovoFolder(overlayContext, this.ref))),
          ),
        // LNK-02: a direct video link: "Save to Dovo", or "Saving… N %" with Cancel.
        ...playerLinkSaveTiles(ref, actionRef: this.ref, toastContext: overlayContext, closeThen: closeThen),
        // S11: Share on Wi-Fi for a file on this device; Watch together while following a share.
        if (FeatureFlags.wifiShareEnabled) ..._wifiShareTiles(ref, overlayContext, closeThen),
        if (!onBar.contains(_BarItem.queue))
          DovoListTile(
            key: const ValueKey('player-sheet-queue'),
            leading: const DovoIconTile(DovoIcons.queue),
            title: 'Queue',
            subtitle: count == 1 ? '1 video' : '$count videos',
            showChevron: true,
            onTap: () => closeThen(widget.onOpenQueue),
          ),
        if (!onBar.contains(_BarItem.settings))
          DovoListTile(
            key: const ValueKey('player-sheet-settings'),
            leading: const DovoIconTile(DovoIcons.settings),
            title: 'Settings',
            subtitle: 'Video, audio, subtitles and more',
            showChevron: true,
            onTap: () => closeThen(widget.onOpenSettings),
          ),
      ],
    );
  }

  /// The Audio & Subtitles button's choices for the ⋯ sheet, while the bar has no room for it.
  List<Widget> _sheetAudioSubtitles(
    TrackSelection tracks,
    PlayerController playerCtrl,
    BuildContext overlayContext,
    void Function(VoidCallback) closeThen,
  ) {
    final secondCandidates = _secondSubtitleCandidates(tracks);
    return [
      if (tracks.audioTracks.length > 1) ...[
        const _SheetLabel('Audio track'),
        DovoDropdown<String>(
          key: const ValueKey('player-sheet-audio-track'),
          value: tracks.selectedAudioTrackId ?? '',
          expand: true,
          icon: DovoIcons.audio,
          placeholder: 'Default',
          options: [
            for (final track in tracks.audioTracks) DovoOption(value: track.id, label: tracks.trackLabel(track)),
          ],
          onChanged: playerCtrl.setAudioTrack,
        ),
      ],
      const _SheetLabel('Subtitles'),
      DovoDropdown<String>(
        key: const ValueKey('player-sheet-subtitles'),
        value: tracks.selectedSubtitleTrackId ?? 'no',
        expand: true,
        icon: DovoIcons.subtitles,
        placeholder: 'Auto',
        options: [
          const DovoOption(value: 'no', label: 'Off'),
          for (final track in tracks.subtitleTracks) DovoOption(value: track.id, label: tracks.trackLabel(track)),
        ],
        onChanged: playerCtrl.setSubtitleTrack,
      ),
      if (_subtitlesOn(tracks) && secondCandidates.isNotEmpty) ...[
        const SizedBox(height: 8),
        DovoDropdown<String>(
          key: const ValueKey('player-sheet-second-subtitles'),
          value: _secondSubtitleId(tracks) ?? 'no',
          expand: true,
          icon: DovoIcons.subtitles,
          placeholder: 'Second subtitle (top)',
          options: [
            const DovoOption(value: 'no', label: 'No second subtitle'),
            for (final track in secondCandidates)
              DovoOption(value: track.id, label: 'Top: ${tracks.trackLabel(track)}'),
          ],
          onChanged: playerCtrl.setSecondarySubtitleTrack,
        ),
      ],
      const SizedBox(height: 8),
      DovoButton.secondary(
        key: const ValueKey('player-sheet-load-subtitles'),
        label: 'Load subtitle file…',
        icon: DovoIcons.fileAdd,
        expand: true,
        onPressed: () => closeThen(() => unawaited(loadExternalSubtitle(overlayContext, ref))),
      ),
    ];
  }

  /// Share on Wi-Fi (S11): sharing what plays, and Watch together while following a share.
  List<Widget> _wifiShareTiles(WidgetRef ref, BuildContext overlayContext, void Function(VoidCallback) closeThen) {
    final media = ref.watch(playerControllerProvider.select((s) => s.currentMediaRef));
    final share = ref.watch(wifiShareProvider);
    final together = ref.watch(watchTogetherProvider);
    final canShare = ref.read(wifiShareProvider.notifier).canShare(media);
    return [
      if (canShare && media != null)
        DovoListTile(
          key: const ValueKey('player-sheet-wifi-share'),
          leading: const DovoIconTile(DovoIcons.network),
          title: WifiShareLabels.share,
          subtitle: share.active
              ? (share.viewers.isEmpty ? 'Sharing · no one watching yet' : 'Sharing · ${share.viewers.length} watching')
              : 'Let people on this Wi-Fi watch',
          showChevron: true,
          onTap: () => closeThen(() => unawaited(showWifiShareSheet(overlayContext, this.ref, media))),
        ),
      if (together.join?.watchTogether == true)
        DovoSwitchRow(
          key: const ValueKey('player-sheet-watch-together'),
          leading: const DovoIconTile(DovoIcons.network),
          title: 'Watch together',
          subtitle: together.following ? 'Following ${together.host}' : 'Watching on your own',
          value: together.following,
          onChanged: (on) {
            final controller = ref.read(watchTogetherProvider.notifier);
            on ? controller.rejoin() : controller.watchAlone();
          },
        ),
      if (together.join case final join? when ref.watch(importServiceProvider) != null) _wifiShareSaveTile(ref, join, overlayContext),
    ];
  }

  /// Save to Dovo for the video watched from another Dovo, with its progress.
  Widget _wifiShareSaveTile(WidgetRef ref, WifiShareJoin join, BuildContext overlayContext) {
    final item = join.items.first;
    final save = ref.watch(shareSavesProvider.select((s) => s[ShareSavesController.keyOf(join, item)]));
    final fraction = save?.fraction;
    return DovoListTile(
      key: const ValueKey('player-sheet-wifi-save'),
      leading: const DovoIconTile(DovoIcons.download),
      title: switch (save?.status) {
        ShareSaveStatus.saved => 'Saved to Dovo',
        ShareSaveStatus.failed => 'Save to Dovo again',
        ShareSaveStatus.waiting => 'Waiting for the sharing phone',
        null => 'Save to Dovo',
        _ => fraction == null ? 'Saving…' : 'Saving · ${(fraction * 100).round()} %',
      },
      subtitle: save?.status == ShareSaveStatus.failed ? "It stopped; it continues where it was" : 'Keep a copy from ${join.host.isEmpty ? 'the share' : join.host}',
      enabled: save == null || save.status == ShareSaveStatus.failed,
      onTap: () {
        ref.read(shareSavesProvider.notifier).save(join, [item]);
        DovoToast.show(overlayContext, 'Saving to Dovo', icon: DovoIcons.download);
      },
    );
  }

  double _timeExtent(BuildContext context, Duration duration) {
    final total = formatPlaybackDuration(duration);
    final widest = math.max(
      _textWidth(context, '$total / $total', _timeStyle),
      _textWidth(context, '-$total', _timeStyle),
    );
    return widest + 16;
  }

  static double _textWidth(BuildContext context, String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: DefaultTextStyle.of(context).style.merge(style)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    return width;
  }

  static String _formatTime(Duration pos, Duration dur, TimeDisplayMode mode) {
    if (mode == TimeDisplayMode.remaining && dur > Duration.zero) {
      final remaining = dur - pos;
      return '-${formatPlaybackDuration(remaining.isNegative ? Duration.zero : remaining)}';
    }
    return '${formatPlaybackDuration(pos)} / ${formatPlaybackDuration(dur)}';
  }
}

/// A soft shade behind the top and bottom bars (owner 2026-11-23): [_topPeak] / [_bottomPeak] black
/// behind the bars themselves (white text still reads 4.5:1 over a white frame), then a cosine ease
/// to clear over [_fade] that starts and ends flat, so there is no visible edge and the picture
/// shows through.
class _Scrims extends StatelessWidget {
  const _Scrims({required this.padding, required this.topInset, required this.bottomReserve});

  static const double _topPeak = 0.55;
  static const double _bottomPeak = 0.6;
  static const double _topBar = 56;
  static const double _fade = 120;

  /// Stops per side: enough that the eased curve shows no banding.
  static const int _steps = 12;

  final EdgeInsets padding;
  final double topInset;
  final double bottomReserve;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        if (height <= 0) return const SizedBox.shrink();
        double frac(double y) => (y / height).clamp(0.0, 1.0);
        final topBar = padding.top + topInset + _topBar;
        final bottomBar = math.max(height - padding.bottom - bottomReserve, topBar);
        final mid = (topBar + bottomBar) / 2;
        // Where each shade has faded out: past its bar, never beyond the middle.
        final topEnd = math.max(1.0, math.min(topBar + _fade, mid));
        final bottomStart = math.min(height - 1, math.max(bottomBar - _fade, mid));
        // Cosine ease: full at the edge, half way down the fade, zero with a flat tangent.
        double ease(double t) => 0.5 + 0.5 * math.cos(math.pi * t.clamp(0.0, 1.0));
        Color shade(double alpha) => DovoColors.background.withValues(alpha: alpha);
        // Behind each bar the shade holds (legible text over a white frame), then eases out.
        final topHold = math.min(topBar, topEnd);
        final bottomHold = math.max(bottomBar, bottomStart);
        final stops = <double>[0];
        final colors = <Color>[shade(_topPeak)];
        for (var i = 0; i <= _steps; i++) {
          final t = i / _steps;
          stops.add(frac(topHold + (topEnd - topHold) * t));
          colors.add(shade(_topPeak * ease(t)));
        }
        for (var i = _steps; i >= 0; i--) {
          final t = i / _steps;
          stops.add(frac(bottomHold - (bottomHold - bottomStart) * t));
          colors.add(shade(_bottomPeak * ease(t)));
        }
        stops.add(1);
        colors.add(shade(_bottomPeak));
        return DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: stops,
              colors: colors,
            ),
          ),
        );
      },
    );
  }
}

class _SheetLabel extends StatelessWidget {
  const _SheetLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return DovoSectionHeader(label, padding: const EdgeInsets.fromLTRB(4, 16, 4, 8));
  }
}

class _SheetVolumeRow extends StatelessWidget {
  const _SheetVolumeRow({
    super.key,
    required this.volume,
    required this.muted,
    required this.onChanged,
    required this.onToggleMute,
    this.onChangeStart,
    this.onChangeEnd,
  });

  final double volume;
  final bool muted;
  final ValueChanged<double> onChanged;
  final VoidCallback onToggleMute;
  final VoidCallback? onChangeStart;
  final VoidCallback? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final effective = muted ? 0.0 : volume.clamp(0.0, 300.0);
    final boosted = effective > 100;
    final accent = boosted ? DovoColors.boostBand : DovoColors.primary;
    return Row(
      children: [
        DovoIconButton(
          icon: effective == 0
              ? DovoIcons.volumeMuted
              : effective <= 100
                  ? DovoIcons.volumeLow
                  : DovoIcons.volumeHigh,
          iconSize: 20,
          color: boosted ? DovoColors.boostBand : DovoColors.textPrimary,
          tooltip: muted ? 'Unmute' : 'Mute',
          onPressed: onToggleMute,
        ),
        const SizedBox(width: 4),
        Expanded(
          child: DovoSlider(
            value: effective,
            min: 0,
            max: 300,
            activeColor: accent,
            semanticLabel: 'Volume',
            semanticFormatter: (v) => '${v.round()}%',
            onChangeStart: onChangeStart == null ? null : (_) => onChangeStart!(),
            onChangeEnd: onChangeEnd == null ? null : (_) => onChangeEnd!(),
            onChanged: onChanged,
          ),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 48,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: AlignmentDirectional.centerEnd,
            child: Text(
              '${effective.round()}%',
              maxLines: 1,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: boosted ? DovoColors.boostBand : DovoColors.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// "« 10s" / "10s »" bubble shown on the side a double tap seeks towards.
class _SeekIndicator extends StatelessWidget {
  const _SeekIndicator({required this.side, required this.seconds, required this.visible, required this.pulse});

  final _SeekSide side;
  final int seconds;
  final bool visible;

  /// Changes on every seek so the bubble slides in again.
  final int pulse;

  /// How far the bubble slides in, towards the side it seeks to (§11: a plain slide, no bounce).
  static const double _slide = 8;

  @override
  Widget build(BuildContext context) {
    final back = side == _SeekSide.back;
    // §11: with Reduce Motion on, the bubble only crossfades.
    final slide = MediaQuery.disableAnimationsOf(context) ? 0.0 : _slide;
    return LayoutBuilder(
      builder: (context, constraints) {
        final bubble = TweenAnimationBuilder<double>(
          key: ValueKey(pulse),
          tween: Tween(begin: 0.0, end: 1.0),
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          builder: (context, t, child) => Opacity(
            opacity: 0.5 + 0.5 * t,
            child: Transform.translate(offset: Offset((back ? slide : -slide) * (1 - t), 0), child: child),
          ),
          child: Semantics(
            liveRegion: true,
            label: back ? 'Back $seconds seconds' : 'Forward $seconds seconds',
            child: ExcludeSemantics(
              child: DovoSurface(
                color: DovoColors.overlayDark,
                borderRadius: DovoRadius.toastAll,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (back) const DovoIcon(DovoIcons.seekBack, size: 22, color: DovoColors.textPrimary),
                    if (back) const SizedBox(width: 6),
                    Text(
                      '${seconds}s',
                      maxLines: 1,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: DovoColors.textPrimary,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (!back) const SizedBox(width: 6),
                    if (!back) const DovoIcon(DovoIcons.seekForward, size: 22, color: DovoColors.textPrimary),
                  ],
                ),
              ),
            ),
          ),
        );
        return AnimatedOpacity(
          opacity: visible ? 1.0 : 0.0,
          duration: DovoMotion.normal,
          curve: DovoMotion.curve,
          child: Align(
            alignment: back ? const Alignment(-0.62, 0) : const Alignment(0.62, 0),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.3),
              child: FittedBox(fit: BoxFit.scaleDown, child: bubble),
            ),
          ),
        );
      },
    );
  }
}
