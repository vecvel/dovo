import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// Single-line text that smoothly pans horizontally with transparent 16-step edge fades when
/// wider than its container, staying static when it fits or reduced motion is enabled.
class DovoMarqueeText extends StatefulWidget {
  const DovoMarqueeText(
    this.text, {
    super.key,
    this.style,
    this.velocity = _defaultVelocity,
    this.fadeWidth = DovoSpacing.xl,
    this.leftBleed = 0,
    this.rightBleed = 0,
  });

  static const double _defaultVelocity = 36;

  final String text;
  final TextStyle? style;

  /// Scroll speed in logical pixels per second.
  final double velocity;

  /// Base fade width on the left scrolling edge.
  final double fadeWidth;

  /// Visual distance left of the layout box that scrolled text can fade into (e.g. Back margin).
  final double leftBleed;

  /// Visual distance right of the layout box that overflowing text can fade into.
  final double rightBleed;

  @override
  State<DovoMarqueeText> createState() => _DovoMarqueeTextState();
}

class _DovoMarqueeTextState extends State<DovoMarqueeText> with SingleTickerProviderStateMixin {
  static const Duration _startPause = Duration(milliseconds: 1400);
  static const Duration _endPause = Duration(milliseconds: 1200);
  static const Duration _resetFade = DovoMotion.normal;
  static const int _minScrollMs = 1200;
  static const int _maxScrollMs = 14000;
  static const int _fadeSteps = 16;
  static const double _overflowSlop = 1.0;
  static const double _syncEpsilon = 0.5;
  static const double _minFadeStopSpan = 0.001;
  static const double _maxEdgeFraction = 0.35;
  static const double _maxBleed = DovoSpacing.xl + DovoSpacing.lg;

  late final AnimationController _controller = AnimationController(vsync: this);
  double _travel = 0;

  String? _measuredText;
  TextStyle? _measuredStyle;
  TextDirection? _measuredDirection;
  TextScaler? _measuredScaler;
  double _textWidth = 0;
  double _lineHeight = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _measureIfNeeded(TextStyle style, TextDirection direction, TextScaler scaler) {
    if (_measuredText == widget.text &&
        _measuredStyle == style &&
        _measuredDirection == direction &&
        _measuredScaler == scaler) {
      return;
    }
    _measuredText = widget.text;
    _measuredStyle = style;
    _measuredDirection = direction;
    _measuredScaler = scaler;
    final painter = TextPainter(
      text: TextSpan(text: widget.text, style: style),
      maxLines: 1,
      textDirection: direction,
      textScaler: scaler,
    )..layout();
    _textWidth = painter.width;
    _lineHeight = painter.height;
    painter.dispose();
  }

  void _scheduleSync(double travel, bool disabled) {
    final target = disabled ? 0.0 : travel;
    if ((target - _travel).abs() < _syncEpsilon) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _travel = target;
      if (_travel <= 0) {
        _controller.stop();
        _controller.value = 0;
        return;
      }
      final scrollMs = ((_travel / widget.velocity) * 1000).round().clamp(_minScrollMs, _maxScrollMs);
      _controller.duration = _startPause + Duration(milliseconds: scrollMs) + _endPause + _resetFade + _resetFade;
      _controller.repeat();
    });
  }

  _MarqueeFrame _evaluate(double t) {
    final totalMs = (_controller.duration?.inMilliseconds ?? 1).toDouble();
    final p0 = _startPause.inMilliseconds / totalMs;
    final scrollMs = totalMs - _startPause.inMilliseconds - _endPause.inMilliseconds - _resetFade.inMilliseconds * 2;
    final p1 = (_startPause.inMilliseconds + scrollMs) / totalMs;
    final p2 = (_startPause.inMilliseconds + scrollMs + _endPause.inMilliseconds) / totalMs;
    final p3 = p2 + _resetFade.inMilliseconds / totalMs;
    if (t <= p0) return const _MarqueeFrame(offset: 0, opacity: 1);
    if (t <= p1) {
      final frac = Curves.easeInOut.transform(((t - p0) / (p1 - p0)).clamp(0.0, 1.0));
      return _MarqueeFrame(offset: _travel * frac, opacity: 1);
    }
    if (t <= p2) return _MarqueeFrame(offset: _travel, opacity: 1);
    if (t <= p3) {
      final frac = ((t - p2) / (p3 - p2)).clamp(0.0, 1.0);
      return _MarqueeFrame(offset: _travel, opacity: 1 - frac);
    }
    final frac = ((t - p3) / (1.0 - p3)).clamp(0.0, 1.0);
    return _MarqueeFrame(offset: 0, opacity: frac);
  }

  static double _smoothTail(double t) => t * t * (3 - 2 * t);

  static void _appendEdgeStops({
    required List<double> stops,
    required List<Color> colors,
    required double startStop,
    required double endStop,
    required double progress,
    required double opacity,
    required bool fadeFromStart,
  }) {
    if (progress <= 0 || endStop - startStop <= _minFadeStopSpan) {
      stops.add(fadeFromStart ? startStop : endStop);
      colors.add(DovoColors.maskOpaque.withValues(alpha: opacity));
      return;
    }
    for (var i = 0; i <= _fadeSteps; i++) {
      final t = i / _fadeSteps;
      final curveT = _smoothTail(fadeFromStart ? t : 1.0 - t);
      final alpha = 1.0 - progress * (1.0 - curveT);
      stops.add(startStop + (endStop - startStop) * t);
      colors.add(DovoColors.maskOpaque.withValues(alpha: opacity * alpha));
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);

    return LayoutBuilder(builder: (context, constraints) {
      final maxWidth = constraints.maxWidth;
      if (!maxWidth.isFinite || maxWidth <= 0) {
        _scheduleSync(0, true);
        return Text(widget.text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style);
      }

      _measureIfNeeded(style, direction, scaler);
      final overflow = _textWidth - maxWidth;
      if (overflow <= _overflowSlop || disableAnimations) {
        _scheduleSync(0, true);
        return Text(widget.text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style);
      }

      final travel = overflow + DovoSpacing.xxs;
      _scheduleSync(travel, false);

      final lBleed = widget.leftBleed.clamp(0.0, _maxBleed);
      final rBleed = widget.rightBleed.clamp(0.0, _maxBleed);
      final maskWidth = maxWidth + lBleed + rBleed;
      final line = Text(widget.text, maxLines: 1, softWrap: false, style: style);

      return SizedBox(
        width: maxWidth,
        height: _lineHeight,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: -lBleed,
              right: -rBleed,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: ClipRect(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, child) {
                      final frame = _evaluate(_controller.value);
                      final leftMaxFade = math.min(widget.fadeWidth + lBleed, maskWidth * _maxEdgeFraction);
                      final rightMaxFade = math.min(DovoSpacing.sm + rBleed, maskWidth * _maxEdgeFraction);
                      final leftRamp = lBleed > 0 ? math.max(lBleed * 0.5, DovoSpacing.xs) : leftMaxFade;
                      final rightRamp = rBleed > 0 ? math.max(rBleed, DovoSpacing.sm) : rightMaxFade;
                      final leftProgress = leftRamp <= 0 ? 0.0 : (frame.offset / leftRamp).clamp(0.0, 1.0);
                      final rightProgress = rightRamp <= 0 ? 0.0 : ((travel - frame.offset) / rightRamp).clamp(0.0, 1.0);
                      final leftStop = ((leftMaxFade / maskWidth) * (lBleed > 0 ? 1.0 : leftProgress)).clamp(0.0, _maxEdgeFraction);
                      final rightStop =
                          1.0 - ((rightMaxFade / maskWidth) * (rBleed > 0 ? 1.0 : rightProgress)).clamp(0.0, _maxEdgeFraction);
                      final needsMask = leftProgress > 0 || rightProgress > 0 || frame.opacity < 1;

                      Widget content = Transform.translate(
                        offset: Offset(lBleed - frame.offset, 0),
                        child: OverflowBox(
                          alignment: Alignment.centerLeft,
                          minWidth: _textWidth,
                          maxWidth: _textWidth + 1,
                          minHeight: _lineHeight,
                          maxHeight: _lineHeight,
                          child: child,
                        ),
                      );
                      if (!needsMask) return content;

                      final stops = <double>[];
                      final colors = <Color>[];
                      _appendEdgeStops(
                        stops: stops,
                        colors: colors,
                        startStop: 0.0,
                        endStop: leftStop,
                        progress: leftProgress,
                        opacity: frame.opacity,
                        fadeFromStart: true,
                      );
                      _appendEdgeStops(
                        stops: stops,
                        colors: colors,
                        startStop: rightStop,
                        endStop: 1.0,
                        progress: rightProgress,
                        opacity: frame.opacity,
                        fadeFromStart: false,
                      );
                      return ShaderMask(
                        blendMode: BlendMode.modulate,
                        shaderCallback: (bounds) => LinearGradient(colors: colors, stops: stops).createShader(bounds),
                        child: content,
                      );
                    },
                    child: line,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _MarqueeFrame {
  const _MarqueeFrame({required this.offset, required this.opacity});
  final double offset;
  final double opacity;
}
