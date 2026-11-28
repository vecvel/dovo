// The touch surface behind the player's controls. Taps and double taps keep their meaning (the
// overlay decides: show/hide the controls, double-tap seek on the sides); on top of that:
//
// * pinch zooms the frame up to 3× around the fingers and pans it while zoomed; a quick pinch out
//   snaps to fill and a quick pinch in back to fit, like iOS Photos; releasing below fit springs
//   back;
// * one finger sideways scrubs, with the target time in a HUD, and seeks on release;
// * one finger up or down changes the screen brightness on the left half (iOS) and the player's
//   volume on the right half, each with a small level HUD;
// * while zoomed, one finger pans instead.
//
// Swipes that start in the system gesture strips at the top and bottom edge are left to iOS. The
// lock button replaces this surface entirely, so a locked player ignores every gesture.

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/providers.dart';
import 'dovo_player_actions.dart';
import 'player_system_port.dart';
import 'player_view_transform.dart';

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

/// A brightness or volume level, 0–1.
class LevelHud extends PlayerHud {
  const LevelHud(this.kind, this.value);
  final LevelKind kind;
  final double value;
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
      LevelHud(:final kind, :final value) => Row(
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
              color: DovoColors.textPrimary,
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 96,
              height: 4,
              child: ClipRRect(
                borderRadius: const BorderRadius.all(Radius.circular(2)),
                child: Stack(fit: StackFit.expand, children: [
                  const ColoredBox(color: DovoColors.trackBackground),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: value.clamp(0.0, 1.0),
                    child: const ColoredBox(color: DovoColors.textPrimary),
                  ),
                ]),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 36,
              child: Text('${(value * 100).round()}%',
                  maxLines: 1, textAlign: TextAlign.end, style: textStyle.copyWith(fontSize: 12.5)),
            ),
          ],
        ),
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

  @override
  double? build() => null;

  bool get supported => _port.supportsBrightness;

  /// The current level, read from the screen the first time.
  Future<double> current() async {
    final known = state;
    if (known != null) return known;
    final read = await _port.brightness() ?? 0.5;
    _original ??= read;
    if (ref.mounted) state = read;
    return read;
  }

  Future<void> set(double value) async {
    final v = value.clamp(0.0, 1.0);
    _original ??= state ?? await _port.brightness();
    if (ref.mounted) state = v;
    await _port.setBrightness(v);
  }

  /// Puts the screen back to where it was before the player changed it. The screen is asked at
  /// once; the level is cleared only after an await, because the player restores while its tree
  /// unmounts, when a provider must not change (on iOS the gesture surface has read the level).
  Future<void> restore() async {
    final original = _original;
    _original = null;
    await (original == null ? Future<void>.value() : _port.setBrightness(original));
    if (ref.mounted) state = null;
  }
}

final playerBrightnessProvider = NotifierProvider<PlayerBrightness, double?>(PlayerBrightness.new);

// ---- Gestures

enum _Mode { none, undecided, scrub, brightness, volume, pinch, pan }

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

  _Mode _mode = _Mode.none;
  Size _size = Size.zero;
  Offset _startLocal = Offset.zero;

  /// Where the first finger touched down: the recognizer only starts after some movement, and the
  /// swipes measure from the touch itself so the picture follows the finger exactly.
  Offset _downLocal = Offset.zero;
  int _pointers = 0;
  Offset _startFocal = Offset.zero;
  double _startScale = 1;
  Offset _startOffset = Offset.zero;
  final Stopwatch _pinchClock = Stopwatch();
  Duration? _pinchStartStamp;
  Duration? _pinchLastStamp;
  double _pinchFrom = 1;
  bool _edgeStart = false;

  Duration _scrubFrom = Duration.zero;
  Duration _scrubTarget = Duration.zero;
  double _levelFrom = 0;
  double _levelMax = 1;
  double _level = 0;
  double? _brightnessCache;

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
      unawaited(brightness.current().then((v) => _brightnessCache = v).catchError((Object _) => 0.5));
    }
  }

  @override
  void dispose() {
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

  void _onScaleStart(ScaleStartDetails d) {
    // A pinch that just lost a finger is settling; the remaining finger pans once it has.
    if (d.pointerCount >= 2 || !_settle.isAnimating) _settle.stop();
    final view = ref.read(playerViewProvider);
    _startScale = view.scale;
    _startOffset = view.offset;
    _startFocal = _fromCentre(d.localFocalPoint);
    if (d.pointerCount >= 2) {
      if (_mode != _Mode.pinch) {
        _cancelOneFinger();
        _pinchClock
          ..reset()
          ..start();
        _pinchStartStamp = d.sourceTimeStamp;
        _pinchLastStamp = null;
        _pinchFrom = view.scale;
        widget.onGestureStart?.call();
      }
      _mode = _Mode.pinch;
      return;
    }
    if (_mode == _Mode.pinch || view.isZoomed) {
      _mode = _Mode.pan;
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
      case _Mode.pinch:
        if (d.pointerCount < 2) return;
        _pinchLastStamp = d.sourceTimeStamp ?? _pinchLastStamp;
        final aspect = _aspect;
        final turns = ref.read(playerViewProvider).quarterTurns;
        final scale = (_startScale * d.scale).clamp(0.6, playerMaxZoom);
        var offset = playerZoomOffset(
          startFocal: _startFocal,
          focal: _fromCentre(d.localFocalPoint),
          startOffset: _startOffset,
          startScale: _startScale,
          scale: scale,
        );
        offset = scale <= 1 ? Offset.zero : clampPlayerPan(offset, scale, _size, aspect, turns);
        _view.setZoom(scale, offset);
        _showHud(ZoomHud(_zoomLabel(scale, playerFillScale(_size, aspect, turns))));
      case _Mode.pan:
        if (_settle.isAnimating) return;
        final view = ref.read(playerViewProvider);
        final offset = clampPlayerPan(view.offset + d.focalPointDelta, view.scale, _size, _aspect, view.quarterTurns);
        _view.setZoom(view.scale, offset);
      case _Mode.undecided:
        final moved = d.localFocalPoint - _startLocal;
        if (moved.distance < playerSwipeDecideDistance || _edgeStart) return;
        _decide(moved);
        _applyOneFinger(moved);
      case _Mode.scrub || _Mode.brightness || _Mode.volume:
        _applyOneFinger(d.localFocalPoint - _startLocal);
      case _Mode.none:
        break;
    }
  }

  void _decide(Offset moved) {
    // Mouse drags on desktop keep their old meaning (none); a trackpad pinch still zooms.
    if (!context.isTouchPlatform) {
      _mode = _Mode.none;
      return;
    }
    final player = ref.read(playerControllerProvider);
    if (moved.dx.abs() > moved.dy.abs()) {
      if (player.duration <= Duration.zero) {
        _mode = _Mode.none;
        return;
      }
      _mode = _Mode.scrub;
      _scrubFrom = ref.read(playerControllerProvider.notifier).currentPosition;
      _scrubTarget = _scrubFrom;
    } else if (_startLocal.dx < _size.width / 2) {
      final brightness = ref.read(playerBrightnessProvider.notifier);
      if (!brightness.supported) {
        _mode = _Mode.none;
        return;
      }
      _mode = _Mode.brightness;
      _levelFrom = ref.read(playerBrightnessProvider) ?? _brightnessCache ?? 0.5;
      _levelMax = 1;
    } else {
      _mode = _Mode.volume;
      final volume = player.muted ? 0.0 : player.volume;
      _levelMax = math.max(100.0, volume) / 100;
      _levelFrom = volume / 100;
    }
    widget.onGestureStart?.call();
  }

  void _applyOneFinger(Offset moved) {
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
      case _Mode.brightness || _Mode.volume:
        final travel = _size.height * 0.6;
        final range = _mode == _Mode.volume ? _levelMax : 1.0;
        _level = (_levelFrom - moved.dy / (travel <= 0 ? 1 : travel) * range).clamp(0.0, range);
        if (_mode == _Mode.brightness) {
          _brightnessCache = _level;
          unawaited(ref.read(playerBrightnessProvider.notifier).set(_level));
          _showHud(LevelHud(LevelKind.brightness, _level));
        } else {
          final engine = ref.read(playbackEngineProvider);
          if (ref.read(playerControllerProvider).muted && _level > 0) unawaited(engine.setMuted(false));
          unawaited(engine.setVolume(_level * 100));
          _showHud(LevelHud(LevelKind.volume, _level / math.max(1.0, _levelMax)));
        }
      default:
        break;
    }
  }

  void _cancelOneFinger() {
    if (_mode == _Mode.scrub || _mode == _Mode.brightness || _mode == _Mode.volume) widget.hud.value = null;
  }

  void _onScaleEnd(ScaleEndDetails d) {
    if (d.pointerCount > 0) {
      // A finger was added or lifted mid-gesture; the recognizer restarts with the new count. A
      // pinch settles as soon as it is no longer two fingers.
      if (_mode == _Mode.pinch) {
        if (d.pointerCount < 2) {
          _pinchClock.stop();
          _settlePinch();
          _mode = _Mode.none;
        }
        return;
      }
      if (_mode == _Mode.scrub || _mode == _Mode.brightness || _mode == _Mode.volume) {
        _finishOneFinger(commit: false);
      }
      return;
    }
    switch (_mode) {
      case _Mode.pinch:
        _pinchClock.stop();
        _settlePinch();
      case _Mode.pan:
        final view = ref.read(playerViewProvider);
        if (!view.isZoomed) _animateZoom(1, Offset.zero);
      case _Mode.scrub || _Mode.brightness || _Mode.volume:
        _finishOneFinger(commit: true);
      case _Mode.undecided || _Mode.none:
        break;
    }
    _mode = _Mode.none;
  }

  void _finishOneFinger({required bool commit}) {
    final mode = _mode;
    _mode = _Mode.none;
    switch (mode) {
      case _Mode.scrub:
        if (commit) unawaited(ref.read(playerControllerProvider.notifier).seek(_scrubTarget, mode: SeekMode.exact));
        HapticFeedback.selectionClick();
      case _Mode.volume:
        unawaited(ref.read(playerControllerProvider.notifier).setVolume(_level * 100));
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
          if (_pointers++ == 0) _downLocal = event.localPosition;
        },
        onPointerUp: (_) => _pointers = math.max(0, _pointers - 1),
        onPointerCancel: (_) => _pointers = math.max(0, _pointers - 1),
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
