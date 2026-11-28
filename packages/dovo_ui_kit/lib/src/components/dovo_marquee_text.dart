import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// Single-line text that smoothly pans horizontally with transparent edge fades when wider than
/// its container (like Netflix/tvOS media titles), staying completely static when it fits.
class DovoMarqueeText extends StatefulWidget {
  const DovoMarqueeText(
    this.text, {
    super.key,
    this.style,
    this.velocity = 36,
    this.fadeWidth = DovoSpacing.xl,
    this.leftBleed = 0,
  });

  final String text;
  final TextStyle? style;

  /// Scroll speed in logical pixels per second.
  final double velocity;

  /// Width of the horizontal edge alpha mask when text extends past an edge.
  final double fadeWidth;

  /// Extra visual distance to the left of the layout box that scrolling text can slide into
  /// while dissolving to transparent (e.g. into the empty margin beside a Back icon).
  final double leftBleed;

  @override
  State<DovoMarqueeText> createState() => _DovoMarqueeTextState();
}

class _DovoMarqueeTextState extends State<DovoMarqueeText> with SingleTickerProviderStateMixin {
  static const Duration _startPause = Duration(milliseconds: 1400);
  static const Duration _endPause = Duration(milliseconds: 1200);
  static const Duration _resetFade = Duration(milliseconds: 240);
  static const int _fadeSteps = 16;

  static double _smoothTail(double t) => t * t * (3 - 2 * t);

  late final AnimationController _controller = AnimationController(vsync: this);
  double _travel = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _syncAnimation(double travel, bool disabled) {
    final target = disabled ? 0.0 : travel;
    if ((target - _travel).abs() < 0.5) return;
    _travel = target;
    if (_travel <= 0) {
      _controller.stop();
      _controller.value = 0;
      return;
    }
    final scrollMs = ((_travel / widget.velocity) * 1000).round().clamp(1200, 14000);
    final total = _startPause + Duration(milliseconds: scrollMs) + _endPause + _resetFade + _resetFade;
    _controller.duration = total;
    _controller.repeat();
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

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final direction = Directionality.of(context);

    return LayoutBuilder(builder: (context, constraints) {
      final maxWidth = constraints.maxWidth;
      if (!maxWidth.isFinite || maxWidth <= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncAnimation(0, true);
        });
        return Text(widget.text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style);
      }

      final painter = TextPainter(
        text: TextSpan(text: widget.text, style: style),
        maxLines: 1,
        textDirection: direction,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final textWidth = painter.width;
      final lineHeight = painter.height;
      painter.dispose();

      final overflow = textWidth - maxWidth;
      if (overflow <= 1 || disableAnimations) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncAnimation(0, true);
        });
        return Text(widget.text, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style);
      }

      final travel = overflow + DovoSpacing.xxs;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncAnimation(travel, false);
      });

      final line = Text(widget.text, maxLines: 1, softWrap: false, style: style);
      final bleed = widget.leftBleed.clamp(0.0, 40.0);
      final maskWidth = maxWidth + bleed;
      return SizedBox(
        width: maxWidth,
        height: lineHeight,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: -bleed,
              right: 0,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: ClipRect(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, child) {
                      final frame = _evaluate(_controller.value);
                      final leftMaxFade = math.min(widget.fadeWidth + bleed, maskWidth * 0.35);
                      final rightMaxFade = math.min(DovoSpacing.sm, maskWidth * 0.12);
                      final leftRampSpan = bleed > 0 ? math.max(bleed * 0.5, 4.0) : leftMaxFade;
                      final leftProgress = leftRampSpan <= 0 ? 0.0 : (frame.offset / leftRampSpan).clamp(0.0, 1.0);
                      final rightProgress =
                          rightMaxFade <= 0 ? 0.0 : ((travel - frame.offset) / rightMaxFade).clamp(0.0, 1.0);
                      final leftStop = ((leftMaxFade / maskWidth) * (bleed > 0 ? 1.0 : leftProgress)).clamp(0.0, 0.35);
                      final rightStop = 1.0 - ((rightMaxFade * rightProgress) / maskWidth).clamp(0.0, 0.12);
                      final needsMask = leftProgress > 0 || rightProgress > 0 || frame.opacity < 1;

                      final stops = <double>[];
                      final colors = <Color>[];
                      if (leftProgress > 0 && leftStop > 0.001) {
                        for (var i = 0; i <= _fadeSteps; i++) {
                          final t = i / _fadeSteps;
                          final alpha = 1.0 - leftProgress * (1.0 - _smoothTail(t));
                          stops.add(leftStop * t);
                          colors.add(DovoColors.maskOpaque.withValues(alpha: frame.opacity * alpha));
                        }
                      } else {
                        stops.add(0.0);
                        colors.add(DovoColors.maskOpaque.withValues(alpha: frame.opacity));
                      }
                      if (rightStop < 0.999) {
                        for (var i = 0; i <= _fadeSteps; i++) {
                          final t = i / _fadeSteps;
                          final alpha = 1.0 - rightProgress * (1.0 - _smoothTail(1.0 - t));
                          stops.add(rightStop + (1.0 - rightStop) * t);
                          colors.add(DovoColors.maskOpaque.withValues(alpha: frame.opacity * alpha));
                        }
                      } else {
                        stops.add(1.0);
                        colors.add(DovoColors.maskOpaque.withValues(alpha: frame.opacity));
                      }

                      Widget content = Transform.translate(
                        offset: Offset(bleed - frame.offset, 0),
                        child: OverflowBox(
                          alignment: Alignment.centerLeft,
                          minWidth: textWidth,
                          maxWidth: textWidth + 1,
                          minHeight: lineHeight,
                          maxHeight: lineHeight,
                          child: child,
                        ),
                      );
                      if (needsMask) {
                        content = ShaderMask(
                          blendMode: BlendMode.modulate,
                          shaderCallback: (bounds) => LinearGradient(
                            colors: colors,
                            stops: stops,
                          ).createShader(bounds),
                          child: content,
                        );
                      }
                      return content;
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
