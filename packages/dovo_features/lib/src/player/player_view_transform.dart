// How the player shows the frame, on top of what the engine draws: a pinch zoom (no upper
// limit, owner 2026-11-22; panned while zoomed) and a quarter-turn rotation. Both are view-only: the file
// and the engine's own transform (Settings > Video) are never touched, and both reset when another
// video opens.

import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The deepest pinch zoom: none (owner 2026-11-22: the user zooms as far as they like).
const double playerMaxZoom = double.infinity;

/// A pinch shorter than this counts as a quick flick: out snaps to fill, in snaps back to fit.
const Duration playerQuickPinch = Duration(milliseconds: 320);

/// The view-only transform of the frame.
@immutable
class PlayerViewState {
  const PlayerViewState({this.scale = 1, this.offset = Offset.zero, this.quarterTurns = 0});

  /// 1 is fit.
  final double scale;

  /// Pan from the centre, in logical pixels.
  final Offset offset;

  /// Clockwise quarter turns, 0–3.
  final int quarterTurns;

  bool get isZoomed => scale > 1.01;

  bool get isRotated => quarterTurns % 4 != 0;

  PlayerViewState copyWith({double? scale, Offset? offset, int? quarterTurns}) => PlayerViewState(
        scale: scale ?? this.scale,
        offset: offset ?? this.offset,
        quarterTurns: quarterTurns ?? this.quarterTurns,
      );

  @override
  bool operator ==(Object other) =>
      other is PlayerViewState && other.scale == scale && other.offset == offset && other.quarterTurns == quarterTurns;

  @override
  int get hashCode => Object.hash(scale, offset, quarterTurns);

  @override
  String toString() => 'PlayerViewState(scale: ${scale.toStringAsFixed(2)}, offset: $offset, turns: $quarterTurns)';
}

class PlayerViewController extends Notifier<PlayerViewState> {
  @override
  PlayerViewState build() => const PlayerViewState();

  bool get isMounted => ref.mounted;

  void setZoom(double scale, Offset offset) => state = state.copyWith(scale: scale, offset: offset);

  void resetZoom() => state = state.copyWith(scale: 1, offset: Offset.zero);

  /// Turns the view a quarter clockwise; the zoom goes back to fit.
  void rotateClockwise() => state = PlayerViewState(quarterTurns: (state.quarterTurns + 1) % 4);

  void reset() => state = const PlayerViewState();
}

final playerViewProvider = NotifierProvider<PlayerViewController, PlayerViewState>(PlayerViewController.new);

/// Width over height of the playing video as the viewport fits it, or null when unknown or when an
/// aspect override already stretches it over the whole screen.
double? playerVideoAspect(PlayerState state) {
  final override = state.transform.aspectOverride;
  if (override == 'fill' || override == 'cover') return null;
  final ratio = _parseRatio(override);
  if (ratio != null) return ratio;
  final tracks = state.tracks.videoTracks;
  if (tracks.isEmpty) return null;
  final selected = tracks.where((t) => t.id == state.tracks.selectedVideoTrackId).firstOrNull ?? tracks.first;
  final w = selected.width, h = selected.height;
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  return w / h;
}

double? _parseRatio(String? value) {
  if (value == null) return null;
  final parts = value.split(':');
  if (parts.length != 2) return null;
  final w = double.tryParse(parts[0]), h = double.tryParse(parts[1]);
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  return w / h;
}

/// The size of a video of [aspect] fitted (contain) into [box] after [quarterTurns]; the whole box
/// when the aspect is unknown.
Size playerFittedSize(Size box, double? aspect, int quarterTurns) {
  if (aspect == null || aspect <= 0 || box.isEmpty) return box;
  final a = quarterTurns.isOdd ? 1 / aspect : aspect;
  final boxAspect = box.width / box.height;
  return a > boxAspect ? Size(box.width, box.width / a) : Size(box.height * a, box.height);
}

/// The zoom at which the fitted video covers [box] (1 when it already does or the aspect is unknown).
double playerFillScale(Size box, double? aspect, int quarterTurns) {
  final fitted = playerFittedSize(box, aspect, quarterTurns);
  if (fitted.isEmpty) return 1;
  return math.max(box.width / fitted.width, box.height / fitted.height).clamp(1.0, playerMaxZoom);
}

/// Keeps the zoomed video's edges from leaving the screen edges (no black gaps while panning).
Offset clampPlayerPan(Offset offset, double scale, Size box, double? aspect, int quarterTurns) {
  final fitted = playerFittedSize(box, aspect, quarterTurns);
  final maxX = math.max(0.0, (fitted.width * scale - box.width) / 2);
  final maxY = math.max(0.0, (fitted.height * scale - box.height) / 2);
  return Offset(offset.dx.clamp(-maxX, maxX), offset.dy.clamp(-maxY, maxY));
}

/// The pan that keeps the frame point under [startFocal] (from the box centre) under [focal] while
/// the zoom goes from [startScale] (at [startOffset]) to [scale].
Offset playerZoomOffset({
  required Offset startFocal,
  required Offset focal,
  required Offset startOffset,
  required double startScale,
  required double scale,
}) =>
    focal - (startFocal - startOffset) * (scale / startScale);

/// Where a pinch settles when the fingers lift.
enum PinchOutcome { fit, fill, free }

/// Decides where a pinch from [startScale] that ended at [endScale] after [elapsed] settles: below
/// fit springs back; a quick pinch out snaps to fill and a quick pinch in to fit (iOS Photos);
/// otherwise the zoom stays where it is, snapping to fit or fill when it lands close to them.
PinchOutcome resolvePinchEnd({
  required double startScale,
  required double endScale,
  required Duration elapsed,
  required double fillScale,
}) {
  final canFill = fillScale > 1.01;
  if (endScale < 1.0) return PinchOutcome.fit;
  if (elapsed < playerQuickPinch) {
    if (endScale > startScale * 1.05) return canFill && startScale < fillScale - 0.01 ? PinchOutcome.fill : PinchOutcome.free;
    if (endScale < startScale / 1.05) return PinchOutcome.fit;
  }
  if (endScale < 1.04) return PinchOutcome.fit;
  if (canFill && (endScale - fillScale).abs() < 0.05) return PinchOutcome.fill;
  return PinchOutcome.free;
}
