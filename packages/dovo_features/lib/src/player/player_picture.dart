// What the player's viewport draws around the engine's picture so Settings applies the same way on
// every engine: the color adjustments where libmpv can't (its software output on iOS has no video
// equalizer), and which audio controls the engine can honour.

import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_engine/dovo_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether the viewport draws the color adjustments over libmpv's picture (true where libmpv's own
/// output has no video equalizer: its software output on iOS). Tests override it.
final playerViewportDrawsColorsProvider = Provider<bool>((ref) => !MpvPlaybackEngine.appliesVideoAdjust);

/// Whether the engine can do night mode and loudness normalization (the bundled libmpv lacks the
/// dynamics filters on iOS and macOS); Settings offers them only then. Tests override it.
final playerAudioDynamicsProvider = Provider<bool>((ref) => MpvPlaybackEngine.supportsAudioDynamics);

/// A 4×5 color matrix (Flutter's [ColorFilter.matrix] layout, offsets on a 0–255 scale) for
/// [adjust], following libmpv's controls (each -100…100): hue turns the colors up to ±180°,
/// saturation scales the chroma (-100 is grey, +100 double), contrast scales around mid grey (0×–2×),
/// gamma bends the mid tones (a straight-line fit of x^(2^(-g/100)), brighter for positive values),
/// and brightness lifts or lowers everything by up to the full range.
List<double> playerColorMatrix(VideoAdjust adjust) {
  var m = _identity;
  if (adjust.hue != 0) m = _mul(_hue(adjust.hue / 100 * math.pi), m);
  if (adjust.saturation != 0) m = _mul(_saturation((adjust.saturation + 100) / 100), m);
  if (adjust.contrast != 0) m = _mul(_linear((adjust.contrast + 100) / 100, 0.5 * (1 - (adjust.contrast + 100) / 100)), m);
  if (adjust.gamma != 0) {
    final p = math.pow(2, -adjust.gamma / 100).toDouble();
    final mean = 1 / (p + 1);
    final slope = 12 * (1 / (p + 2) - mean / 2);
    m = _mul(_linear(slope, mean - slope / 2), m);
  }
  if (adjust.brightness != 0) m = _mul(_linear(1, adjust.brightness / 100), m);
  return [
    for (var r = 0; r < 4; r++)
      for (var c = 0; c < 5; c++) c == 4 ? m[r][c] * 255 : m[r][c],
  ];
}

/// Draws [child] (the video) with [adjust]'s colors; just [child] while they are neutral.
class PlayerColorAdjust extends StatelessWidget {
  const PlayerColorAdjust({super.key, required this.adjust, required this.child});

  final VideoAdjust adjust;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (isNeutralVideoAdjust(adjust)) return child;
    return ColorFiltered(
      key: const ValueKey('player-color-adjust'),
      colorFilter: ColorFilter.matrix(playerColorMatrix(adjust)),
      child: child,
    );
  }
}

// ---- 5×5 matrices (rows R, G, B, A, 1; offsets on a 0–1 scale until the end)

typedef _M = List<List<double>>;

final _M _identity = [
  [1, 0, 0, 0, 0],
  [0, 1, 0, 0, 0],
  [0, 0, 1, 0, 0],
  [0, 0, 0, 1, 0],
  [0, 0, 0, 0, 1],
];

_M _mul(_M a, _M b) => [
      for (var r = 0; r < 5; r++)
        [
          for (var c = 0; c < 5; c++)
            [for (var k = 0; k < 5; k++) a[r][k] * b[k][c]].fold(0.0, (s, v) => s + v),
        ],
    ];

/// out = k·x + offset on R, G and B.
_M _linear(double k, double offset) => [
      [k, 0, 0, 0, offset],
      [0, k, 0, 0, offset],
      [0, 0, k, 0, offset],
      [0, 0, 0, 1, 0],
      [0, 0, 0, 0, 1],
    ];

// Rec. 709 luma weights.
const double _lr = 0.2126, _lg = 0.7152, _lb = 0.0722;

_M _saturation(double s) => [
      [_lr + (1 - _lr) * s, _lg - _lg * s, _lb - _lb * s, 0, 0],
      [_lr - _lr * s, _lg + (1 - _lg) * s, _lb - _lb * s, 0, 0],
      [_lr - _lr * s, _lg - _lg * s, _lb + (1 - _lb) * s, 0, 0],
      [0, 0, 0, 1, 0],
      [0, 0, 0, 0, 1],
    ];

/// The luma-preserving hue rotation by [angle] radians (as CSS `hue-rotate`).
_M _hue(double angle) {
  final c = math.cos(angle), s = math.sin(angle);
  return [
    [_lr + c * (1 - _lr) - s * _lr, _lg - c * _lg - s * _lg, _lb - c * _lb + s * (1 - _lb), 0, 0],
    [_lr - c * _lr + s * 0.143, _lg + c * (1 - _lg) + s * 0.140, _lb - c * _lb - s * 0.283, 0, 0],
    [_lr - c * _lr - s * (1 - _lr), _lg - c * _lg + s * _lg, _lb + c * (1 - _lb) + s * _lb, 0, 0],
    [0, 0, 0, 1, 0],
    [0, 0, 0, 0, 1],
  ];
}
