// What the player's viewport draws around the engine's picture so Settings applies the same way on
// every engine: the color adjustments where libmpv can't (its software output on iOS has no video
// equalizer), and which audio controls the engine can honour.

import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether the viewport draws the color adjustments over libmpv's picture (true where libmpv's own
/// output has no video equalizer). Never on iOS: there the native engine adjusts the pictures
/// itself (libmpv is not in the iOS app). Tests override it.
final playerViewportDrawsColorsProvider =
    Provider<bool>((ref) => !_isIOS && !MpvPlaybackEngine.appliesVideoAdjust);

/// Whether the viewport hides media_kit's Flutter subtitle view because libmpv draws the
/// subtitles itself in the player's style (see [MpvPlaybackEngine.drawsSubtitles]). Tests override it.
final playerEngineDrawsSubtitlesProvider = Provider<bool>((ref) => MpvPlaybackEngine.drawsSubtitles);

/// Whether the engine can do night mode and loudness normalization (the bundled libmpv lacks the
/// dynamics filters on macOS; on iOS the native engine has its own); Settings offers them only
/// then. Tests override it.
final playerAudioDynamicsProvider = Provider<bool>((ref) => _isIOS || MpvPlaybackEngine.supportsAudioDynamics);

bool get _isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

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

/// Draws [child] (the video) with [adjust]'s colors; while they are neutral nothing is filtered.
/// The widget tree is the same either way, so the first slider tick or Reset never remounts the
/// video surface under it.
///
/// Whatever is inside [child] is tinted with it, so subtitles must not be: on libmpv
/// `PlayerMpvPicture` draws them above this filter while the colors are tinted (libass would burn
/// them into the picture otherwise).
class PlayerColorAdjust extends StatelessWidget {
  const PlayerColorAdjust({super.key, required this.adjust, required this.child});

  final VideoAdjust adjust;
  final Widget child;

  @override
  Widget build(BuildContext context) => _ColorFilterBox(
        key: const ValueKey('player-color-adjust'),
        filter: isNeutralVideoAdjust(adjust) ? null : ColorFilter.matrix(playerColorMatrix(adjust)),
        child: child,
      );
}

/// Paints its child through [filter], or plainly (no layer) while it is null.
class _ColorFilterBox extends SingleChildRenderObjectWidget {
  const _ColorFilterBox({super.key, required this.filter, super.child});

  final ColorFilter? filter;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderColorFilterBox(filter);

  @override
  void updateRenderObject(BuildContext context, _RenderColorFilterBox renderObject) => renderObject.filter = filter;
}

class _RenderColorFilterBox extends RenderProxyBox {
  _RenderColorFilterBox(this._filter);

  ColorFilter? _filter;

  set filter(ColorFilter? value) {
    if (value == _filter) return;
    final hadFilter = _filter != null;
    _filter = value;
    if (hadFilter != (value != null)) markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _filter != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    final filter = _filter;
    if (filter == null || child == null) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    layer = context.pushColorFilter(offset, filter, super.paint, oldLayer: layer as ColorFilterLayer?);
  }
}

/// Boxes [child] to [ratio] (width / height) inside the incoming constraints, like [AspectRatio];
/// with no ratio it passes the constraints through. Always present above the video, so choosing
/// a ratio or going back to Auto never remounts the video surface (on AVPlayer that would
/// recreate the native view, flash black and reset Picture in Picture).
class PlayerRatioBox extends SingleChildRenderObjectWidget {
  const PlayerRatioBox({super.key, required this.ratio, super.child})
      : assert(ratio == null || ratio > 0);

  final double? ratio;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRatioBox(ratio);

  @override
  void updateRenderObject(BuildContext context, _RenderRatioBox renderObject) => renderObject.ratio = ratio;
}

class _RenderRatioBox extends RenderProxyBox {
  _RenderRatioBox(this._ratio);

  double? _ratio;

  set ratio(double? value) {
    if (value == _ratio) return;
    _ratio = value;
    markNeedsLayout();
  }

  /// [RenderAspectRatio]'s sizing.
  Size _boxed(BoxConstraints constraints, double ratio) {
    if (constraints.isTight) return constraints.smallest;
    var width = constraints.maxWidth;
    double height;
    if (width.isFinite) {
      height = width / ratio;
    } else {
      height = constraints.maxHeight;
      width = height * ratio;
    }
    if (width > constraints.maxWidth) {
      width = constraints.maxWidth;
      height = width / ratio;
    }
    if (height > constraints.maxHeight) {
      height = constraints.maxHeight;
      width = height * ratio;
    }
    if (width < constraints.minWidth) {
      width = constraints.minWidth;
      height = width / ratio;
    }
    if (height < constraints.minHeight) {
      height = constraints.minHeight;
      width = height * ratio;
    }
    return constraints.constrain(Size(width, height));
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final ratio = _ratio;
    return ratio == null ? super.computeDryLayout(constraints) : _boxed(constraints, ratio);
  }

  @override
  void performLayout() {
    final ratio = _ratio;
    if (ratio == null) {
      super.performLayout();
      return;
    }
    size = _boxed(constraints, ratio);
    child?.layout(BoxConstraints.tight(size));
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
