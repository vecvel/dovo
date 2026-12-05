import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';

/// Steps in an edge fade: enough that no band between two stops shows.
const int _fadeSteps = 16;

/// Smoothstep: the fade eases in and out, so it has no visible start or end line.
double _smoothTail(double t) => t * t * (3 - 2 * t);

/// Appends one edge of the shared soft fade where content runs out of view, as gradient [stops]
/// and mask [colors] (for a [ShaderMask] with [BlendMode.modulate]): from [startStop] to [endStop],
/// fully clear at the outer edge when [progress] is 1 and opaque when it is 0, all at [opacity].
/// [fadeFromStart] puts the clear end at [startStop] (the left edge).
void appendDovoEdgeFadeStops({
  required List<double> stops,
  required List<Color> colors,
  required double startStop,
  required double endStop,
  required double progress,
  double opacity = 1,
  required bool fadeFromStart,
}) {
  if (progress <= 0 || endStop - startStop <= 0.001) {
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

/// A sideways scroll view [child] whose ends fade softly where more content waits past them: each
/// edge fades in over [width] as the content scrolls beyond it and is sharp once the end is reached.
class DovoScrollEdgeFade extends StatefulWidget {
  const DovoScrollEdgeFade({super.key, required this.width, required this.child});

  /// How far in from each edge the fade reaches.
  final double width;

  final Widget child;

  @override
  State<DovoScrollEdgeFade> createState() => _DovoScrollEdgeFadeState();
}

class _DovoScrollEdgeFadeState extends State<DovoScrollEdgeFade> {
  // Keeps the scroll view (and its offset) when the mask comes and goes around it.
  final _content = GlobalKey();
  double _before = 0, _after = 0, _view = 0;

  bool _onMetrics(ScrollMetrics m) {
    if (m.axis != Axis.horizontal) return false;
    final before = (m.pixels - m.minScrollExtent).clamp(0.0, widget.width);
    final after = (m.maxScrollExtent - m.pixels).clamp(0.0, widget.width);
    if (before != _before || after != _after || m.viewportDimension != _view) {
      setState(() {
        _before = before;
        _after = after;
        _view = m.viewportDimension;
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final width = widget.width;
    Widget content = KeyedSubtree(key: _content, child: widget.child);
    if (_view > 0 && width > 0 && (_before > 0 || _after > 0)) {
      final edge = (width / _view).clamp(0.0, 0.5);
      final stops = <double>[], colors = <Color>[];
      appendDovoEdgeFadeStops(stops: stops, colors: colors, startStop: 0, endStop: edge, progress: _before / width, fadeFromStart: true);
      appendDovoEdgeFadeStops(stops: stops, colors: colors, startStop: 1 - edge, endStop: 1, progress: _after / width, fadeFromStart: false);
      content = ShaderMask(
        blendMode: BlendMode.modulate,
        shaderCallback: (bounds) => LinearGradient(colors: colors, stops: stops).createShader(bounds),
        child: content,
      );
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
        child: content,
      ),
    );
  }
}
