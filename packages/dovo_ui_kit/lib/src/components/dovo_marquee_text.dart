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
    this.fadeWidth = DovoSpacing.sm,
  });

  final String text;
  final TextStyle? style;

  /// Scroll speed in logical pixels per second.
  final double velocity;

  /// Width of the horizontal edge alpha mask when text extends past an edge.
  final double fadeWidth;

  @override
  State<DovoMarqueeText> createState() => _DovoMarqueeTextState();
}

class _DovoMarqueeTextState extends State<DovoMarqueeText> with SingleTickerProviderStateMixin {
  static const Duration _startPause = Duration(milliseconds: 1400);
  static const Duration _endPause = Duration(milliseconds: 1200);
  static const Duration _resetFade = Duration(milliseconds: 240);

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

      final travel = overflow + widget.fadeWidth * 0.5;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncAnimation(travel, false);
      });

      final line = Text(widget.text, maxLines: 1, softWrap: false, style: style);
      return SizedBox(
        width: maxWidth,
        height: lineHeight,
        child: ClipRect(
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, child) {
              final frame = _evaluate(_controller.value);
              final fadeFraction = (widget.fadeWidth / maxWidth).clamp(0.0, 0.25);
              final fadeLeft = frame.offset > 1;
              final fadeRight = frame.offset < travel - 1;

              final solid = DovoColors.maskOpaque.withValues(alpha: frame.opacity);
              final needsMask = fadeLeft || fadeRight || frame.opacity < 1;

              Widget content = Transform.translate(
                offset: Offset(-frame.offset, 0),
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
                    colors: [
                      if (fadeLeft) DovoColors.maskTransparent else solid,
                      solid,
                      solid,
                      if (fadeRight) DovoColors.maskTransparent else solid,
                    ],
                    stops: [0, fadeFraction, 1 - fadeFraction, 1],
                  ).createShader(bounds),
                  child: content,
                );
              }
              return content;
            },
            child: line,
          ),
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
