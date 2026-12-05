// Picking a colour from a picture: the layer covers the picture while a pick runs, the finger is
// dragged over it and lifting picks the colour under it. Shared by the video editor's preview and
// the photo tools; each maps a point of the layer to a colour itself ([DovoEyedropperLayer.sample]).
//
// * A reticle follows the finger. Above it (below it near the top) a loupe shows the picture
//   magnified around the point when the caller can draw it ([DovoEyedropperLayer.loupe]), ringed
//   in the colour under the finger; otherwise a swatch of that colour. The finger never hides it.
// * Samples while dragging go through [DovoEyedropperSampler], which throttles slow samplers (the
//   first move samples at once, later moves wait out the interval and the latest point wins).
//   Releasing samples the release point and hands its colour to the caller.
// * A banner says what to do and has Cancel. Assistive technology activates the area to sample its
//   centre (or the caller's [DovoEyedropperLayer.centre]).

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_button.dart';
import 'dovo_eager_drag.dart';

/// Copy of the eyedropper.
abstract final class DovoEyedropperStrings {
  /// The banner's line and the area's hint.
  static const String hint = 'Drag over the picture to pick a colour';

  /// The banner's button.
  static const String cancel = 'Cancel';

  /// The area's label.
  static const String area = 'Colour picker on the preview';

  /// The colour under the finger ("#00B140").
  static String value(int rgb) => '#${(rgb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
}

/// Throttles colour samples to [interval] while dragging.
class DovoEyedropperSampler {
  /// The sampler; [sample] reads the colour at a point, [onColor] receives every colour.
  DovoEyedropperSampler({required this.sample, required this.onColor, this.interval = defaultInterval});

  /// 15 Hz.
  static const Duration defaultInterval = Duration(microseconds: 1000000 ~/ 15);

  /// Reads the colour at a point.
  final Future<Color?> Function(Offset point) sample;

  /// Receives each sampled colour.
  final ValueChanged<Color> onColor;

  /// The shortest time between two samples while dragging (zero: every move).
  final Duration interval;

  Timer? _cooldown;
  Offset? _pending;
  Color? _last;
  int _requests = 0;
  int _generation = 0;
  bool _disposed = false;

  /// The latest colour sampled.
  Color? get last => _last;

  /// How many samples were requested.
  int get requests => _requests;

  /// The finger moved to [point] (null: off the picture).
  void move(Offset? point) {
    if (_disposed || point == null) return;
    if (_cooldown != null) {
      _pending = point;
      return;
    }
    _fire(point);
    if (interval > Duration.zero) _cooldown = Timer(interval, _onCooldown);
  }

  void _onCooldown() {
    _cooldown = null;
    final p = _pending;
    _pending = null;
    if (p != null && !_disposed) {
      _fire(p);
      _cooldown = Timer(interval, _onCooldown);
    }
  }

  void _fire(Offset p) {
    _requests++;
    final generation = _generation;
    unawaited(_ask(p).then((c) {
      if (c != null && !_disposed && generation == _generation) {
        _last = c;
        onColor(c);
      }
    }));
  }

  Future<Color?> _ask(Offset p) async {
    try {
      return await sample(p);
    } on Object {
      return null;
    }
  }

  /// The finger lifted at [point]: drops pending samples, samples the release point and returns
  /// its colour (the latest colour when it is off the picture or the sample fails).
  Future<Color?> release(Offset? point) async {
    _cooldown?.cancel();
    _cooldown = null;
    _pending = null;
    _generation++;
    if (point == null || _disposed) return _last;
    _requests++;
    final c = await _ask(point);
    if (c != null) {
      _last = c;
      if (!_disposed) onColor(c);
    }
    return c ?? _last;
  }

  /// Stops sampling.
  void dispose() {
    _disposed = true;
    _cooldown?.cancel();
    _cooldown = null;
    _pending = null;
  }
}

/// What the loupe magnifies: [image] around its pixel [at].
@immutable
class DovoLoupe {
  /// The loupe over [image] at [at] (image pixels).
  const DovoLoupe(this.image, this.at);

  /// The picture.
  final ui.Image image;

  /// The pixel under the finger.
  final Offset at;

  @override
  bool operator ==(Object other) => other is DovoLoupe && identical(other.image, image) && other.at == at;

  @override
  int get hashCode => Object.hash(identityHashCode(image), at);
}

/// Picking a colour on the picture under it (see the file comment).
class DovoEyedropperLayer extends StatefulWidget {
  /// The layer; [onDone] receives the picked colour (null: cancelled).
  const DovoEyedropperLayer({
    super.key,
    required this.sample,
    required this.onDone,
    this.onSample,
    this.loupe,
    this.centre,
    this.interval = DovoEyedropperSampler.defaultInterval,
  });

  /// The colour at a point of the layer (null: off the picture).
  final Future<Color?> Function(Offset point) sample;

  /// Receives the picked colour, or null when cancelled.
  final ValueChanged<Color?> onDone;

  /// Receives every colour sampled while dragging.
  final ValueChanged<Color>? onSample;

  /// What the loupe shows at a point of the layer (null: a swatch instead).
  final DovoLoupe? Function(Offset point)? loupe;

  /// The point assistive technology samples (null: the layer's centre).
  final Offset? Function(Size size)? centre;

  /// The sampler's throttle.
  final Duration interval;

  /// Diameter of the swatch.
  static const double swatchSize = 40;

  /// Diameter of the loupe.
  static const double loupeSize = 96;

  @override
  State<DovoEyedropperLayer> createState() => DovoEyedropperLayerState();
}

/// State of [DovoEyedropperLayer] (public for tests and for a caller's back handling).
class DovoEyedropperLayerState extends State<DovoEyedropperLayer> {
  /// The throttled sampler of this pick.
  late final DovoEyedropperSampler sampler = DovoEyedropperSampler(sample: widget.sample, onColor: _onColor, interval: widget.interval);
  Offset? _finger;
  Color? _color;
  bool _done = false;
  Size _size = Size.zero;

  /// Where the reticle is (layer points), or null before the first touch.
  Offset? get finger => _finger;

  /// The colour shown.
  Color? get color => _color;

  /// Whether the pick has ended.
  bool get done => _done;

  @override
  void dispose() {
    sampler.dispose();
    super.dispose();
  }

  void _onColor(Color c) {
    widget.onSample?.call(c);
    if (mounted) setState(() => _color = c);
  }

  void _move(Offset p) {
    if (_done) return;
    setState(() => _finger = p);
    sampler.move(p);
  }

  Future<void> _up() async {
    final p = _finger;
    if (_done || p == null) return;
    _done = true;
    final c = await sampler.release(p);
    widget.onDone(c);
  }

  Future<void> _sampleCentre() async {
    if (_done) return;
    final centre = widget.centre;
    final p = centre == null ? _size.center(Offset.zero) : centre(_size);
    if (p == null) return;
    _finger = p;
    await _up();
  }

  /// Ends the pick without a colour; false when it has already ended.
  bool cancel() {
    if (_done) return false;
    _done = true;
    sampler.dispose();
    widget.onDone(null);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final finger = _finger;
    final color = _color;
    return LayoutBuilder(builder: (context, box) {
      _size = box.biggest;
      return Stack(
        fit: StackFit.expand,
        children: [
          Semantics(
            container: true,
            label: DovoEyedropperStrings.area,
            hint: DovoEyedropperStrings.hint,
            value: color == null ? null : DovoEyedropperStrings.value(color.toARGB32()),
            onTap: () => unawaited(_sampleCentre()),
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              gestures: <Type, GestureRecognizerFactory>{
                DovoEagerDragRecognizer: GestureRecognizerFactoryWithHandlers<DovoEagerDragRecognizer>(
                  DovoEagerDragRecognizer.new,
                  (r) {
                    var cancelled = false;
                    r
                      ..onStart = (p) {
                        cancelled = false;
                        _move(p);
                      }
                      ..onUpdate = _move
                      ..onCancel = () {
                        cancelled = true;
                        cancel();
                      }
                      ..onEnd = () {
                        if (!cancelled) unawaited(_up());
                      };
                  },
                ),
              },
              child: CustomPaint(
                size: Size.infinite,
                painter: finger == null ? null : DovoEyedropperPainter(finger: finger, color: color, loupe: widget.loupe?.call(finger)),
              ),
            ),
          ),
          Positioned(
            left: DovoSpacing.sm,
            right: DovoSpacing.sm,
            top: DovoSpacing.sm,
            child: _Banner(onCancel: cancel),
          ),
        ],
      );
    });
  }
}

class _Banner extends StatelessWidget {
  const _Banner({required this.onCancel});

  final bool Function() onCancel;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: DovoColors.overlayDark,
            borderRadius: DovoRadius.controlAll,
            border: const Border.fromBorderSide(DovoBorders.hairline),
            boxShadow: DovoShadows.subtle,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(DovoSpacing.md, DovoSpacing.xxs, DovoSpacing.xxs, DovoSpacing.xxs),
            child: Row(
              children: [
                const DovoIcon(DovoIcons.eyedropper, size: 18, color: DovoColors.textPrimary),
                const SizedBox(width: DovoSpacing.sm),
                Expanded(
                  child: Text(
                    DovoEyedropperStrings.hint,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textPrimary),
                  ),
                ),
                DovoButton.ghost(
                  key: const ValueKey<String>('eyedropper.cancel'),
                  label: DovoEyedropperStrings.cancel,
                  size: DovoButtonSize.sm,
                  onPressed: onCancel,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Paints the reticle at [finger] and, beside it, the [loupe] or a swatch of [color].
class DovoEyedropperPainter extends CustomPainter {
  /// The painter.
  const DovoEyedropperPainter({required this.finger, this.color, this.loupe});

  /// The finger (layer points).
  final Offset finger;

  /// The sampled colour, or null before the first sample.
  final Color? color;

  /// The magnified picture around the finger (null: a swatch).
  final DovoLoupe? loupe;

  /// The pixels across the loupe.
  static const int loupePixels = 11;

  /// Where a circle [diameter] across sits for [finger] in a layer of [size]: above the finger, or
  /// below it when there is no room above; kept inside the layer horizontally.
  static Offset swatchCenter(Offset finger, Size size, {double diameter = DovoEyedropperLayer.swatchSize}) {
    final r = diameter / 2;
    const gap = 36.0;
    final above = finger.dy - gap - r;
    final y = above - r >= 0 ? above : finger.dy + gap + r;
    final x = finger.dx.clamp(r, math.max(r, size.width - r)).toDouble();
    return Offset(x, y);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = DovoColors.textPrimary;
    final outline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..color = const Color(0x99000000);
    canvas.drawCircle(finger, 12, outline);
    canvas.drawCircle(finger, 12, ring);
    canvas.drawLine(finger - const Offset(4, 0), finger + const Offset(4, 0), ring..strokeWidth = 1);
    canvas.drawLine(finger - const Offset(0, 4), finger + const Offset(0, 4), ring);
    final shadow = Paint()
      ..color = const Color(0x66000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final loupe = this.loupe;
    if (loupe == null) {
      final c = swatchCenter(finger, size);
      const r = DovoEyedropperLayer.swatchSize / 2;
      canvas.drawCircle(c, r + 2, shadow);
      canvas.drawCircle(c, r, Paint()..color = color ?? DovoColors.surfaceElevatedHigher);
      canvas.drawCircle(c, r, ring..strokeWidth = 2);
      return;
    }
    const d = DovoEyedropperLayer.loupeSize;
    final c = swatchCenter(finger, size, diameter: d);
    const r = d / 2;
    final circle = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(c, r + 3, shadow);
    canvas.save();
    canvas.clipPath(Path()..addOval(circle));
    canvas.drawRect(circle, Paint()..color = DovoColors.surface);
    // The pixels around the one under the finger, each a square of the loupe.
    const half = loupePixels / 2;
    final src = Rect.fromLTWH(loupe.at.dx.floorToDouble() + 0.5 - half, loupe.at.dy.floorToDouble() + 0.5 - half, loupePixels.toDouble(), loupePixels.toDouble());
    canvas.drawImageRect(loupe.image, src, circle, Paint()..filterQuality = FilterQuality.none);
    const cell = d / loupePixels;
    final centre = Rect.fromCenter(center: c, width: cell, height: cell);
    canvas.drawRect(
      centre,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = const Color(0xFFFFFFFF),
    );
    canvas.drawRect(
      centre.inflate(1.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0x99000000),
    );
    canvas.restore();
    // Ringed in the picked colour, inside a light edge.
    canvas.drawCircle(
      c,
      r - 3,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..color = color ?? DovoColors.surfaceElevatedHigher,
    );
    canvas.drawCircle(c, r, ring..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(DovoEyedropperPainter old) => old.finger != finger || old.color != color || old.loupe != loupe;
}
