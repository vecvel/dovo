// OWNER: AIS-25
//
// Per-row lazy loading of imported fonts (AI_STUDIO_PLAN U16: "others lazily"). The font picker
// and Settings › Fonts wrap each imported font's row in [FontVisibilityLoad]: the row asks for its
// font only once it is laid out inside (or just beyond) the viewport of the nearest vertical
// Scrollable, so opening a long list never reads and registers the whole library at once (an
// engine font can't be unregistered). Without a scrollable ancestor a laid-out row counts as
// visible. Until the font is registered the row draws its preview in Figtree.

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Calls [onVisible] while [active] and the child is on screen (or within [margin] of it).
class FontVisibilityLoad extends StatefulWidget {
  /// Creates the wrapper around [child].
  const FontVisibilityLoad({super.key, required this.active, required this.onVisible, required this.child, this.margin = 200});

  /// Whether the row still needs its font (its load state is idle).
  final bool active;

  /// Asks for the font; may be called again until [active] turns false (the load is idempotent).
  final VoidCallback onVisible;

  /// How far beyond the viewport a row already counts as visible, in logical pixels.
  final double margin;

  /// The row.
  final Widget child;

  @override
  State<FontVisibilityLoad> createState() => _FontVisibilityLoadState();
}

class _FontVisibilityLoadState extends State<FontVisibilityLoad> {
  ScrollPosition? _position;
  bool _scheduled = false;
  bool _requested = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    if (!identical(position, _position)) {
      _position?.removeListener(_schedule);
      _position = position?..addListener(_schedule);
    }
    _schedule();
  }

  @override
  void didUpdateWidget(FontVisibilityLoad oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) _requested = false;
    _schedule();
  }

  @override
  void dispose() {
    _position?.removeListener(_schedule);
    super.dispose();
  }

  void _schedule() {
    if (_scheduled || _requested || !widget.active) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      _check();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _check() {
    if (!mounted || _requested || !widget.active) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final viewport = Scrollable.maybeOf(context, axis: Axis.vertical)?.context.findRenderObject();
    if (viewport is RenderBox && viewport.attached && viewport.hasSize) {
      final rect = MatrixUtils.transformRect(box.getTransformTo(viewport), Offset.zero & box.size);
      if (!rect.overlaps((Offset.zero & viewport.size).inflate(widget.margin))) return;
    }
    _requested = true;
    widget.onVisible();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
