// The touch surface behind the player's controls. Taps and double taps keep their meaning (the
// overlay decides: show/hide the controls, double-tap seek on the sides); on top of that:
//
// * pinch zooms the frame up to 3× around the fingers and pans it with two fingers while zoomed;
//   a quick pinch out snaps to fill and a quick pinch in back to fit, like iOS Photos; releasing
//   below fit springs back;
// * one finger sideways scrubs, with the target time in a HUD, and seeks on release;
// * one finger up or down changes the screen brightness on the left half (iOS) and the player's
//   volume on the right half, each with a small level HUD, whether zoomed or not.
//
// Swipes that start in the system gesture strips at the top and bottom edge are left to iOS. The
// lock button replaces this surface entirely, so a locked player ignores every gesture.

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/providers.dart';
import 'dovo_player_actions.dart';
import 'player_system_port.dart';
import 'player_view_transform.dart';
import 'player_volume_controller.dart';

// ---- HUD

/// What the HUD capsule shows.
sealed class PlayerHud {
  const PlayerHud();
}

/// Scrubbing to [target] of [duration], [delta] from where the swipe began.
class ScrubHud extends PlayerHud {
  const ScrubHud({required this.target, required this.duration, required this.delta});
  final Duration target;
  final Duration duration;
  final Duration delta;
}

enum LevelKind { brightness, volume }

/// A brightness (0–1) or volume (0–3, where 1 = 100 % OS max and >1 = boost) level.
class LevelHud extends PlayerHud {
  const LevelHud(this.kind, this.value);
  final LevelKind kind;
  final double value;
}

/// Height of the tactile detent plateau at 100 % on the vertical volume scrub gesture.
const double playerVolumeDetentPx = 22.0;

/// Maps a starting volume (0–300 %) to its position along the piecewise vertical scrub track:
/// `[0, travelBase]` for 0–100 %, `[travelBase, travelBase + detentPx]` for the 100 % notch,
/// and `[travelBase + detentPx, travelBase + detentPx + travelBoost]` for 100–300 % boost.
double volumeScrubTrackPosition({
  required double volumePercent,
  required double travelBase,
  required double travelBoost,
  double detentPx = playerVolumeDetentPx,
}) {
  final v = volumePercent.clamp(0.0, playerVolumeMax);
  if (v <= playerVolumeUnity) {
    return (v / playerVolumeUnity) * travelBase;
  }
  return travelBase + detentPx + ((v - playerVolumeUnity) / (playerVolumeMax - playerVolumeUnity)) * travelBoost;
}

/// Inverse of [volumeScrubTrackPosition]: maps a vertical scrub position back to 0–300 %,
/// reporting whether the finger is resting inside the 100 % detent notch.
({double percent, bool inDetent}) volumeFromScrubTrackPosition({
  required double position,
  required double travelBase,
  required double travelBoost,
  double detentPx = playerVolumeDetentPx,
}) {
  final total = travelBase + detentPx + travelBoost;
  final p = position.clamp(0.0, total);
  if (p <= travelBase) {
    return (percent: (p / travelBase) * playerVolumeUnity, inDetent: false);
  }
  if (p <= travelBase + detentPx) {
    return (percent: playerVolumeUnity, inDetent: true);
  }
  final boostFraction = (p - travelBase - detentPx) / travelBoost;
  return (
    percent: (playerVolumeUnity + boostFraction * (playerVolumeMax - playerVolumeUnity)).clamp(
      playerVolumeUnity,
      playerVolumeMax,
    ),
    inDetent: false,
  );
}

/// The zoom, as "Fit", "Fill" or "2.4×".
class ZoomHud extends PlayerHud {
  const ZoomHud(this.label);
  final String label;
}

/// A text-only notice ("Rotated 90°").
class NoticeHud extends PlayerHud {
  const NoticeHud(this.icon, this.label);
  final IconData icon;
  final String label;
}

/// "+12s" / "−1:05".
String formatScrubDelta(Duration delta) {
  final negative = delta.isNegative;
  final abs = negative ? -delta : delta;
  final text = abs.inMinutes > 0 ? formatPlaybackDuration(abs) : '${abs.inSeconds}s';
  return '${negative ? '−' : '+'}$text';
}

/// The capsules, painted above the controls; they take no input.
class PlayerHudLayer extends StatelessWidget {
  const PlayerHudLayer({super.key, required this.hud});

  final ValueListenable<PlayerHud?> hud;

  static const Color _background = Color(0xB3000000);

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return IgnorePointer(
      child: ValueListenableBuilder<PlayerHud?>(
        valueListenable: hud,
        builder: (context, value, _) {
          final child = value == null ? null : _capsule(value);
          return AnimatedOpacity(
            opacity: value == null ? 0 : 1,
            duration: disable ? Duration.zero : DovoMotion.fast,
            child: child == null
                ? const SizedBox.shrink()
                : Align(
                    alignment: value is ScrubHud ? Alignment.center : Alignment.topCenter,
                    child: Padding(
                      padding: EdgeInsets.only(top: value is ScrubHud ? 0 : top + 64),
                      child: Semantics(liveRegion: true, child: child),
                    ),
                  ),
          );
        },
      ),
    );
  }

  Widget _capsule(PlayerHud hud) {
    const textStyle = TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w600,
      color: DovoColors.textPrimary,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    final Widget content = switch (hud) {
      ScrubHud(:final target, :final duration, :final delta) => Column(
          key: const ValueKey('player-hud-scrub'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${formatPlaybackDuration(target)} / ${formatPlaybackDuration(duration)}',
                maxLines: 1, style: textStyle.copyWith(fontSize: 17)),
            const SizedBox(height: 2),
            Text(formatScrubDelta(delta),
                maxLines: 1, style: textStyle.copyWith(fontSize: 12.5, color: DovoColors.textSecondary)),
          ],
        ),
      LevelHud(:final kind, :final value) => () {
          final isVolume = kind == LevelKind.volume;
          final isBoosted = isVolume && value > 1.005;
          final accent = isBoosted ? DovoColors.boostBand : DovoColors.textPrimary;
          final fillFactor = isVolume ? (value / 3.0).clamp(0.0, 1.0) : value.clamp(0.0, 1.0);
          return Row(
            key: ValueKey('player-hud-${kind.name}'),
            mainAxisSize: MainAxisSize.min,
            children: [
              DovoIcon(
                kind == LevelKind.brightness
                    ? (value < 0.34 ? DovoIcons.brightnessLow : DovoIcons.brightnessHigh)
                    : (value <= 0
                        ? DovoIcons.volumeMuted
                        : value < 0.5
                            ? DovoIcons.volumeLow
                            : DovoIcons.volumeHigh),
                size: 18,
                color: accent,
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: isVolume ? 108 : 96,
                height: 6,
                child: Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    Positioned.fill(
                      top: 1,
                      bottom: 1,
                      child: ClipRRect(
                        borderRadius: const BorderRadius.all(Radius.circular(2)),
                        child: Stack(fit: StackFit.expand, children: [
                          const ColoredBox(color: DovoColors.trackBackground),
                          FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: fillFactor,
                            child: ColoredBox(color: accent),
                          ),
                        ]),
                      ),
                    ),
                    if (isVolume)
                      Positioned(
                        left: 35.25,
                        top: 0,
                        bottom: 0,
                        child: Container(
                          width: 1.5,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.55),
                            borderRadius: const BorderRadius.all(Radius.circular(1)),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: isVolume ? 44 : 36,
                child: Text(
                  '${(value * 100).round()}%',
                  maxLines: 1,
                  textAlign: TextAlign.end,
                  style: textStyle.copyWith(fontSize: 12.5, color: accent),
                ),
              ),
            ],
          );
        }(),
      ZoomHud(:final label) => Row(
          key: const ValueKey('player-hud-zoom'),
          mainAxisSize: MainAxisSize.min,
          children: [
            const DovoIcon(DovoIcons.zoomIn, size: 18, color: DovoColors.textPrimary),
            const SizedBox(width: 8),
            Text(label, maxLines: 1, style: textStyle),
          ],
        ),
      NoticeHud(:final icon, :final label) => Row(
          key: const ValueKey('player-hud-notice'),
          mainAxisSize: MainAxisSize.min,
          children: [
            DovoIcon(icon, size: 18, color: DovoColors.textPrimary),
            const SizedBox(width: 8),
            Text(label, maxLines: 1, style: textStyle),
          ],
        ),
    };
    return DecoratedBox(
      decoration: const ShapeDecoration(color: _background, shape: StadiumBorder()),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: hud is ScrubHud ? 20 : 16, vertical: hud is ScrubHud ? 10 : 9),
        child: content,
      ),
    );
  }
}

// ---- Brightness session

/// The screen brightness while the player is open: remembers what it was before the first swipe
/// and puts it back when the player closes or the app goes to the background.
class PlayerBrightness extends Notifier<double?> {
  PlayerBrightness([this._overridePort]);

  final PlayerSystemPort? _overridePort;
  late final PlayerSystemPort _port = _overridePort ?? ref.watch(playerSystemPortProvider);
  double? _original;
  int _token = 0;

  @override
  double? build() => null;

  bool get supported => _port.supportsBrightness;

  /// Reads the live system brightness without marking the session as having overridden it.
  Future<double?> readSystemBrightness() => _port.brightness();

  /// The current level, read from the screen the first time.
  Future<double> current() async {
    final known = state;
    if (known != null) return known;
    return (await _port.brightness()) ?? 0.5;
  }

  /// Snapshots the live system brightness while the session hasn't overridden it yet.
  Future<double?> refreshBaseline() async {
    if (state != null) return state;
    final token = ++_token;
    final read = await _port.brightness();
    if (_token != token) return null;
    if (state == null && read != null) _original = read;
    return read;
  }

  Future<void> set(double value) async {
    final v = value.clamp(0.0, 1.0);
    final token = ++_token;
    if (_original == null && state == null) {
      final read = await _port.brightness();
      if (_token != token) return;
      _original ??= read;
    } else {
      _original ??= state;
    }
    if (_token != token) return;
    if (ref.mounted) state = v;
    await _port.setBrightness(v);
  }

  /// Puts the screen back to where it was before the player changed it. The screen is asked at
  /// once; the level is cleared only after an await, because the player restores while its tree
  /// unmounts, when a provider must not change (on iOS the gesture surface has read the level).
  Future<double?> restore() async {
    final token = ++_token;
    final original = _original;
    _original = null;
    if (original != null) {
      await _port.setBrightness(original);
      if (_token != token) return original;
    }
    if (ref.mounted) state = null;
    return original;
  }
}

final playerBrightnessProvider = NotifierProvider<PlayerBrightness, double?>(PlayerBrightness.new);

// ---- Gestures

enum _Mode { idle, undecided, scrub, brightness, volume, multiTouch }

/// Movement, in logical pixels, before a one-finger swipe picks its axis.
const double playerSwipeDecideDistance = 10;

/// Height of the strips at the top and bottom edge whose swipes belong to iOS.
const double playerSystemEdge = 24;

/// Seconds a swipe across the full width scrubs (at most; short videos scrub their length).
const double playerScrubSecondsPerWidth = 120;

class PlayerGestureSurface extends ConsumerStatefulWidget {
  const PlayerGestureSurface({
    super.key,
    required this.hud,
    required this.onTapUp,
    required this.onDoubleTapDown,
    required this.onDoubleTap,
    this.onGestureStart,
  });

  final ValueNotifier<PlayerHud?> hud;
  final void Function(Offset position, double width) onTapUp;
  final ValueChanged<Offset> onDoubleTapDown;
  final ValueChanged<double> onDoubleTap;

  /// A swipe or pinch took over (the overlay hides its controls).
  final VoidCallback? onGestureStart;

  @override
  ConsumerState<PlayerGestureSurface> createState() => PlayerGestureSurfaceState();
}

class PlayerGestureSurfaceState extends ConsumerState<PlayerGestureSurface> with SingleTickerProviderStateMixin {
  static const Duration _hudLinger = Duration(milliseconds: 700);

  _Mode _mode = _Mode.idle;
  Size _size = Size.zero;
  Offset _startLocal = Offset.zero;

  /// Where the first finger touched down: the recognizer only starts after some movement, and the
  /// swipes measure from the touch itself so the picture follows the finger exactly.
  Offset _downLocal = Offset.zero;
  final Map<int, Offset> _activePointers = {};
  Offset _startFocal = Offset.zero;
  double _startScale = 1;
  double _scaleAnchor = 1;
  Offset _startOffset = Offset.zero;
  Offset _panAnchorCentroid = Offset.zero;
  double _panCarryPx = 0;
  double _panMaxSegmentPx = 0;
  double _pinchAnchorSpan = 0;
  int _lastMultiPointerCount = 0;
  bool _zoomUnlocked = false;
  bool _needsUnlockReanchor = false;
  final Stopwatch _pinchClock = Stopwatch();
  Duration? _pinchStartStamp;
  Duration? _pinchLastStamp;
  double _pinchFrom = 1;
  bool _pinchActive = false;
  bool _edgeStart = false;

  int get _pointers => _activePointers.length;

  Duration _scrubFrom = Duration.zero;
  Duration? _scrubTarget;
  bool _brightnessAdjustedBeforeDrag = false;
  double _brightnessBeforeDrag = 0.5;
  PlayerVolumeSnapshot? _volumeSnapshot;
  double _volumeStartTrackPx = 0;
  bool _volumeInDetent = false;
  double _levelFrom = 0;
  double _level = 0;
  double? _brightnessCache;
  StreamSubscription<double>? _externalVolumeSub;

  Timer? _hudTimer;
  late final AnimationController _settle;
  PlayerViewState? _settleFrom;
  PlayerViewState? _settleTo;

  /// The current gesture, for tests.
  String get mode => _mode.name;

  @override
  void initState() {
    super.initState();
    _settle = AnimationController(vsync: this, duration: DovoMotion.normal)..addListener(_onSettleTick);
    final brightness = ref.read(playerBrightnessProvider.notifier);
    if (brightness.supported) {
      unawaited(brightness.readSystemBrightness().then((v) {
        if (mounted && v != null) _brightnessCache = v;
      }).catchError((Object _) => null));
    }
    _externalVolumeSub = ref.read(playerVolumeProvider.notifier).externalVolumeEvents.listen((vol) {
      if (!mounted || _mode == _Mode.volume) return;
      _showHud(LevelHud(LevelKind.volume, vol / 100.0), linger: true);
    });
  }

  @override
  void dispose() {
    _externalVolumeSub?.cancel();
    _hudTimer?.cancel();
    _settle.dispose();
    super.dispose();
  }

  PlayerViewController get _view => ref.read(playerViewProvider.notifier);

  double? get _aspect => playerVideoAspect(ref.read(playerControllerProvider));

  Offset _fromCentre(Offset local) => local - _size.center(Offset.zero);

  void _showHud(PlayerHud hud, {bool linger = false}) {
    _hudTimer?.cancel();
    widget.hud.value = hud;
    if (linger) _hudTimer = Timer(_hudLinger, () => widget.hud.value = null);
  }

  void _hideHudSoon() {
    _hudTimer?.cancel();
    _hudTimer = Timer(_hudLinger, () {
      if (mounted) widget.hud.value = null;
    });
  }

  // ---- settle animation

  void _onSettleTick() {
    final from = _settleFrom, to = _settleTo;
    if (from == null || to == null) return;
    final t = DovoMotion.curve.transform(_settle.value);
    _view.setZoom(
      from.scale + (to.scale - from.scale) * t,
      Offset.lerp(from.offset, to.offset, t)!,
    );
  }

  void _animateZoom(double scale, Offset offset) {
    _settle.stop();
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final target = PlayerViewState(scale: scale, offset: offset);
    if (disable) {
      _view.setZoom(scale, offset);
      return;
    }
    _settleFrom = ref.read(playerViewProvider);
    _settleTo = target;
    _settle.forward(from: 0);
  }

  String _zoomLabel(double scale, double fill) {
    if (scale <= 1.01) return 'Fit';
    if (fill > 1.01 && (scale - fill).abs() < 0.02) return 'Fill';
    return '${scale.toStringAsFixed(1)}×';
  }

  // ---- scale callbacks (one finger is a scale gesture with one pointer)

  void _refreshBrightnessIfUnset() {
    if (ref.read(playerBrightnessProvider) != null) return;
    final brightness = ref.read(playerBrightnessProvider.notifier);
    if (!brightness.supported) return;
    unawaited(brightness.refreshBaseline().then((v) {
      if (mounted && v != null) _brightnessCache = v;
    }).catchError((Object _) => null));
  }

  void _enterMultiTouch() {
    if (_mode == _Mode.scrub || _mode == _Mode.brightness || _mode == _Mode.volume) {
      _rollbackOneFinger();
    }
    _mode = _Mode.multiTouch;
  }

  Offset _centroidOfActivePointers() {
    var sum = Offset.zero;
    for (final p in _activePointers.values) {
      sum += p;
    }
    return sum / _activePointers.length.toDouble();
  }

  double _spanOfActivePointers(Offset centroid) {
    var sum = 0.0;
    for (final p in _activePointers.values) {
      sum += (p - centroid).distance;
    }
    return sum / _activePointers.length;
  }

  void _syncPointerTrack({required bool enteredMultiTouch}) {
    if (_pointers < 2) {
      _pinchAnchorSpan = 0;
      return;
    }
    final centroid = _centroidOfActivePointers();
    final span = _spanOfActivePointers(centroid);
    if (enteredMultiTouch) {
      _panCarryPx = 0;
      _panMaxSegmentPx = 0;
      _panAnchorCentroid = centroid;
      _pinchAnchorSpan = span;
      _zoomUnlocked = ref.read(playerViewProvider).scale <= 1.01;
      _needsUnlockReanchor = false;
    } else {
      // Preserve panning already travelled before the pointer count changed (2<->3+), and
      // reset the pinch span baseline cleanly so an added/removed finger creates zero span spike.
      _panCarryPx += _panMaxSegmentPx;
      _panMaxSegmentPx = 0;
      _panAnchorCentroid = centroid;
      _pinchAnchorSpan = span;
    }
  }

  void _trackMultiTouchMove() {
    if (_pointers < 2) return;
    final centroid = _centroidOfActivePointers();
    final span = _spanOfActivePointers(centroid);
    final segPan = (centroid - _panAnchorCentroid).distance;
    if (segPan > _panMaxSegmentPx) _panMaxSegmentPx = segPan;
    if (_zoomUnlocked || _pinchAnchorSpan <= 0 || span <= 0) return;

    final panPx = _panCarryPx + _panMaxSegmentPx;
    final pinchPx = span * (math.log(span / _pinchAnchorSpan)).abs();
    final touchSlop = MediaQuery.maybeGestureSettingsOf(context)?.touchSlop ?? kTouchSlop;
    if (pinchPx > panPx && pinchPx > touchSlop) {
      _zoomUnlocked = true;
      _needsUnlockReanchor = true;
    }
  }

  void _reanchorMultiTouch({
    required Offset localFocalPoint,
    required double scale,
    required int pointerCount,
  }) {
    final view = ref.read(playerViewProvider);
    _startScale = view.scale;
    _startOffset = view.offset;
    _startFocal = _fromCentre(localFocalPoint);
    _scaleAnchor = scale > 0 ? scale : 1.0;
    _lastMultiPointerCount = pointerCount;
    _needsUnlockReanchor = false;
  }

  void _finishMultiTouch({required bool allReleased}) {
    if (_pinchActive) {
      _pinchClock.stop();
      _settlePinch();
      _pinchActive = false;
    }
    _zoomUnlocked = false;
    _needsUnlockReanchor = false;
    if (allReleased) {
      _lastMultiPointerCount = 0;
      _pinchAnchorSpan = 0;
      _mode = _Mode.idle;
    } else {
      _lastMultiPointerCount = _pointers;
    }
  }

  void _handlePointerRemoved(int pointer, {required bool cancelled}) {
    final prev = _pointers;
    _activePointers.remove(pointer);
    if (_pointers > 0) {
      if (prev >= 2 && _pointers >= 2) _syncPointerTrack(enteredMultiTouch: false);
      return;
    }
    if (_mode == _Mode.multiTouch) {
      _finishMultiTouch(allReleased: true);
      return;
    }
    if (!cancelled) return;
    if (_mode == _Mode.scrub || _mode == _Mode.brightness || _mode == _Mode.volume) {
      _rollbackOneFinger();
    }
    _mode = _Mode.idle;
  }

  void _onScaleStart(ScaleStartDetails d) {
    // A pinch that just lost a finger is settling.
    if (d.pointerCount >= 2 || !_settle.isAnimating) _settle.stop();
    final view = ref.read(playerViewProvider);
    _reanchorMultiTouch(
      localFocalPoint: d.localFocalPoint,
      scale: 1.0,
      pointerCount: d.pointerCount,
    );
    if (d.pointerCount >= 2 || _pointers >= 2 || _mode == _Mode.multiTouch) {
      if (d.pointerCount >= 2) {
        _enterMultiTouch();
        if (!_pinchActive) {
          _pinchClock
            ..reset()
            ..start();
          _pinchStartStamp = d.sourceTimeStamp;
          _pinchLastStamp = null;
          _pinchFrom = view.scale;
          _pinchActive = true;
          widget.onGestureStart?.call();
        }
      }
      return;
    }
    _startLocal = _downLocal;
    final insets = MediaQuery.paddingOf(context);
    _edgeStart = _startLocal.dy < insets.top + playerSystemEdge ||
        _startLocal.dy > _size.height - insets.bottom - playerSystemEdge;
    _mode = _Mode.undecided;
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    switch (_mode) {
      case _Mode.multiTouch:
        if (d.pointerCount < 2) return;
        final safeScale = d.scale > 0 ? d.scale : 1.0;
        if (d.pointerCount != _lastMultiPointerCount) {
          // Pointer count changed (1->2 takeover or 2<->3+ fingers joining/leaving): re-anchor
          // so Flutter's centroid/span shift doesn't jump zoom or pan.
          _reanchorMultiTouch(
            localFocalPoint: d.localFocalPoint,
            scale: safeScale,
            pointerCount: d.pointerCount,
          );
          if (!_pinchActive) {
            _pinchClock
              ..reset()
              ..start();
            _pinchStartStamp = d.sourceTimeStamp;
            _pinchLastStamp = null;
            _pinchFrom = _startScale;
            _pinchActive = true;
            widget.onGestureStart?.call();
          }
          return;
        }
        _pinchLastStamp = d.sourceTimeStamp ?? _pinchLastStamp;
        if (_needsUnlockReanchor) {
          _reanchorMultiTouch(
            localFocalPoint: d.localFocalPoint,
            scale: safeScale,
            pointerCount: d.pointerCount,
          );
          _pinchClock
            ..reset()
            ..start();
          _pinchStartStamp = d.sourceTimeStamp;
          _pinchFrom = _startScale;
        }

        final aspect = _aspect;
        final turns = ref.read(playerViewProvider).quarterTurns;
        final relativeScale = _scaleAnchor > 0 ? safeScale / _scaleAnchor : 1.0;
        final scale = _zoomUnlocked ? (_startScale * relativeScale).clamp(0.6, playerMaxZoom) : _startScale;
        var offset = playerZoomOffset(
          startFocal: _startFocal,
          focal: _fromCentre(d.localFocalPoint),
          startOffset: _startOffset,
          startScale: _startScale,
          scale: scale,
        );
        offset = scale <= 1 ? Offset.zero : clampPlayerPan(offset, scale, _size, aspect, turns);
        _view.setZoom(scale, offset);
        if (_zoomUnlocked) _showHud(ZoomHud(_zoomLabel(scale, playerFillScale(_size, aspect, turns))));
      case _Mode.undecided:
        if (_pointers > 1) {
          _enterMultiTouch();
          return;
        }
        final moved = d.localFocalPoint - _startLocal;
        if (moved.distance < playerSwipeDecideDistance || _edgeStart) return;
        _decide(moved);
        _applyOneFinger(moved);
      case _Mode.scrub || _Mode.brightness || _Mode.volume:
        if (_pointers > 1) {
          _enterMultiTouch();
          return;
        }
        _applyOneFinger(d.localFocalPoint - _startLocal);
      case _Mode.idle:
        break;
    }
  }

  void _decide(Offset moved) {
    if (_pointers > 1 || _mode != _Mode.undecided) return;
    // Mouse drags on desktop keep their old meaning (idle); a trackpad pinch still zooms.
    if (!context.isTouchPlatform) {
      _mode = _Mode.idle;
      return;
    }
    final player = ref.read(playerControllerProvider);
    if (moved.dx.abs() > moved.dy.abs()) {
      if (player.duration <= Duration.zero) {
        _mode = _Mode.idle;
        return;
      }
      _mode = _Mode.scrub;
      _scrubFrom = ref.read(playerControllerProvider.notifier).currentPosition;
      _scrubTarget = _scrubFrom;
    } else if (_startLocal.dx < _size.width / 2) {
      final brightness = ref.read(playerBrightnessProvider.notifier);
      if (!brightness.supported) {
        _mode = _Mode.idle;
        return;
      }
      final currentOverride = ref.read(playerBrightnessProvider);
      _brightnessAdjustedBeforeDrag = currentOverride != null;
      _brightnessBeforeDrag = currentOverride ?? _brightnessCache ?? 0.5;
      if (!_brightnessAdjustedBeforeDrag) _refreshBrightnessIfUnset();
      _mode = _Mode.brightness;
      _levelFrom = _brightnessBeforeDrag;
    } else {
      _mode = _Mode.volume;
      final volCtrl = ref.read(playerVolumeProvider.notifier);
      final volState = ref.read(playerVolumeProvider);
      volCtrl.beginDrag();
      _volumeSnapshot = volCtrl.captureSnapshot();
      final startVol = volState.effectiveVolume;
      final travel = math.max(120.0, _size.height * 0.45);
      _volumeStartTrackPx = volumeScrubTrackPosition(
        volumePercent: startVol,
        travelBase: travel,
        travelBoost: travel,
      );
      _volumeInDetent = false;
      _level = startVol / 100.0;
    }
    widget.onGestureStart?.call();
  }

  void _applyOneFinger(Offset moved) {
    if (_pointers > 1 || (_mode != _Mode.scrub && _mode != _Mode.brightness && _mode != _Mode.volume)) return;
    switch (_mode) {
      case _Mode.scrub:
        final duration = ref.read(playerControllerProvider).duration;
        final perWidth = math.min(duration.inMilliseconds / 1000, playerScrubSecondsPerWidth);
        final width = _size.width <= 0 ? 1 : _size.width;
        final deltaMs = (moved.dx / width * perWidth * 1000).round();
        var target = _scrubFrom + Duration(milliseconds: deltaMs);
        if (target < Duration.zero) target = Duration.zero;
        if (target > duration) target = duration;
        _scrubTarget = target;
        _showHud(ScrubHud(target: target, duration: duration, delta: target - _scrubFrom));
      case _Mode.brightness:
        final travel = _size.height * 0.6;
        _level = (_levelFrom - moved.dy / (travel <= 0 ? 1 : travel)).clamp(0.0, 1.0);
        _brightnessCache = _level;
        unawaited(ref.read(playerBrightnessProvider.notifier).set(_level));
        _showHud(LevelHud(LevelKind.brightness, _level));
      case _Mode.volume:
        final travel = math.max(120.0, _size.height * 0.45);
        final mapped = volumeFromScrubTrackPosition(
          position: _volumeStartTrackPx - moved.dy,
          travelBase: travel,
          travelBoost: travel,
        );
        if (mapped.inDetent && !_volumeInDetent) {
          HapticFeedback.selectionClick();
        }
        _volumeInDetent = mapped.inDetent;
        _level = mapped.percent / 100.0;
        unawaited(ref.read(playerVolumeProvider.notifier).setVolume(mapped.percent, fromDrag: true));
        _showHud(LevelHud(LevelKind.volume, _level));
      default:
        break;
    }
  }

  void _rollbackOneFinger() {
    switch (_mode) {
      case _Mode.brightness:
        final brightness = ref.read(playerBrightnessProvider.notifier);
        if (_brightnessAdjustedBeforeDrag) {
          _brightnessCache = _brightnessBeforeDrag;
          unawaited(brightness.set(_brightnessBeforeDrag));
        } else {
          unawaited(brightness.restore().then((original) {
            if (mounted && original != null) _brightnessCache = original;
          }));
        }
      case _Mode.volume:
        final snapshot = _volumeSnapshot;
        _volumeSnapshot = null;
        if (snapshot != null) {
          unawaited(ref.read(playerVolumeProvider.notifier).restoreSnapshot(snapshot));
        } else {
          ref.read(playerVolumeProvider.notifier).endDrag();
        }
      case _Mode.scrub:
        _scrubTarget = null;
      default:
        break;
    }
    _hudTimer?.cancel();
    widget.hud.value = null;
  }

  void _onScaleEnd(ScaleEndDetails d) {
    if (d.pointerCount > 0 || _pointers > 0) {
      // A finger was added or lifted mid-gesture; settle the pinch zoom once down to < 2 fingers,
      // while staying in multiTouch until every finger lifts.
      if (_mode == _Mode.multiTouch && _pinchActive && d.pointerCount < 2) {
        _finishMultiTouch(allReleased: false);
      }
      return;
    }
    switch (_mode) {
      case _Mode.multiTouch:
        _finishMultiTouch(allReleased: true);
      case _Mode.scrub || _Mode.brightness || _Mode.volume:
        _finishOneFinger(commit: true);
      case _Mode.undecided || _Mode.idle:
        _mode = _Mode.idle;
    }
  }

  void _finishOneFinger({required bool commit}) {
    if (_pointers > 1 || (_mode != _Mode.scrub && _mode != _Mode.brightness && _mode != _Mode.volume)) {
      _scrubTarget = null;
      return;
    }
    final mode = _mode;
    _mode = _Mode.idle;
    switch (mode) {
      case _Mode.scrub:
        final target = _scrubTarget;
        _scrubTarget = null;
        if (commit && target != null) {
          unawaited(ref.read(playerControllerProvider.notifier).seek(target, mode: SeekMode.exact));
        }
        HapticFeedback.selectionClick();
      case _Mode.volume:
        _volumeSnapshot = null;
        ref.read(playerVolumeProvider.notifier).endDrag();
      default:
        break;
    }
    _hideHudSoon();
  }

  /// How long the pinch took, from the events' own timestamps when the platform gives them.
  Duration get _pinchElapsed {
    final start = _pinchStartStamp, last = _pinchLastStamp;
    if (start != null && last != null && last >= start) return last - start;
    return _pinchClock.elapsed;
  }

  void _settlePinch() {
    if (!_zoomUnlocked) return;
    final view = ref.read(playerViewProvider);
    final aspect = _aspect;
    final fill = playerFillScale(_size, aspect, view.quarterTurns);
    final outcome = resolvePinchEnd(
      startScale: _pinchFrom,
      endScale: view.scale,
      elapsed: _pinchElapsed,
      fillScale: fill,
    );
    final scale = switch (outcome) {
      PinchOutcome.fit => 1.0,
      PinchOutcome.fill => fill,
      PinchOutcome.free => view.scale.clamp(1.0, playerMaxZoom),
    };
    final offset = scale <= 1 ? Offset.zero : clampPlayerPan(view.offset, scale, _size, aspect, view.quarterTurns);
    _animateZoom(scale, offset);
    _showHud(ZoomHud(_zoomLabel(scale, fill)), linger: true);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      _size = constraints.biggest;
      return Listener(
        onPointerDown: (event) {
          final prev = _pointers;
          _activePointers[event.pointer] = event.localPosition;
          if (prev == 0 && _mode == _Mode.idle) {
            _downLocal = event.localPosition;
            _refreshBrightnessIfUnset();
          }
          if (_pointers >= 2) {
            _syncPointerTrack(enteredMultiTouch: prev < 2);
            _enterMultiTouch();
          }
        },
        onPointerMove: (event) {
          if (_activePointers.containsKey(event.pointer)) {
            _activePointers[event.pointer] = event.localPosition;
            _trackMultiTouchMove();
          }
        },
        onPointerUp: (event) => _handlePointerRemoved(event.pointer, cancelled: false),
        onPointerCancel: (event) => _handlePointerRemoved(event.pointer, cancelled: true),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) => widget.onTapUp(details.localPosition, constraints.maxWidth),
          onDoubleTapDown: (details) => widget.onDoubleTapDown(details.localPosition),
          onDoubleTap: () => widget.onDoubleTap(constraints.maxWidth),
          onScaleStart: _onScaleStart,
          onScaleUpdate: _onScaleUpdate,
          onScaleEnd: _onScaleEnd,
        ),
      );
    });
  }
}
