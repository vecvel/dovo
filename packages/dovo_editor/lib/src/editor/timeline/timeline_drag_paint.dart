// What drags and drops draw over the timeline: the marquee, the ghost outlines of placed items and
// the small text pills (times, "New track"). Shared by the drag interactions and the drop target.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show Placement;
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'timeline_hit.dart' show TimelineCanvasGeometry;
import 'timeline_metrics.dart';
import 'timeline_style.dart';

/// Paints the selection [marquee] (lanes coordinates, drawn under the [ruler]), if any.
void paintTimelineMarquee(Canvas canvas, Rect? marquee, double ruler, TimelineStyle style) {
  if (marquee == null) return;
  final rect = marquee.shift(Offset(0, ruler));
  canvas.drawRect(rect, Paint()..color = style.selection.withValues(alpha: 0.12));
  canvas.drawRect(
    rect,
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = style.selection.withValues(alpha: 0.8),
  );
}

/// Paints a vertical line at [x] from [top] down (ghost times, snap guides).
void paintTimelineLine(Canvas canvas, Size size, double x, Color color, {double top = 0}) {
  canvas.drawLine(
    Offset(x, top),
    Offset(x, size.height),
    Paint()
      ..strokeWidth = 1.5
      ..color = color,
  );
}

/// Paints the outlines of items a drag or drop moves: [shifted] (ripple offsets) faintly, then
/// [placements] in [color]. Lanes the drop creates are drawn around [pointerY] (lanes coordinates);
/// everything is shifted down by the [ruler].
void paintTimelineGhosts(
  Canvas canvas,
  TimelineCanvasGeometry g, {
  required Map<ItemId, Placement> shifted,
  required Map<ItemId, Placement> placements,
  required Color color,
  required TimelineStyle style,
  required double ruler,
  required double pointerY,
}) {
  shifted.forEach((id, p) {
    final rect = _ghostRect(g, p, ruler, pointerY);
    canvas.drawRRect(rect, Paint()..color = style.selection.withValues(alpha: 0.10));
    canvas.drawRRect(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = style.selection.withValues(alpha: 0.55),
    );
  });
  placements.forEach((id, p) {
    final rect = _ghostRect(g, p, ruler, pointerY);
    canvas.drawRRect(rect, Paint()..color = color.withValues(alpha: 0.28));
    canvas.drawRRect(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = p.onNewTrack ? 1.5 : 2
        ..color = color,
    );
  });
}

RRect _ghostRect(TimelineCanvasGeometry g, Placement p, double ruler, double pointerY) {
  final li = g.snapshot.laneIndexOf(p.track);
  final double top, height;
  if (li != null) {
    top = g.laneTop(li) + TimelineMetrics.clipInset;
    height = g.stack.heights[li] - 2 * TimelineMetrics.clipInset;
  } else {
    // A lane the drop creates: drawn where the pointer is.
    final kind = p.newTrack?.kind ?? TrackKind.video;
    height = g.metrics.laneHeightOf(kind) - 2 * TimelineMetrics.clipInset;
    top = pointerY - height / 2;
  }
  final left = g.viewport.xOf(p.range.start);
  final right = g.viewport.xOf(p.range.end);
  return RRect.fromRectAndRadius(
    Rect.fromLTWH(left, top + ruler, math.max(1, right - left), height),
    const Radius.circular(TimelineMetrics.clipRadius),
  );
}

/// A one-line text pill centred on [x] at [top], at most [maxWidth] wide, kept inside [size].
Widget timelinePill(Size size, double x, double top, String text, {required double maxWidth, Key? key}) {
  final width = math.min(maxWidth, size.width);
  final left = (x - width / 2).clamp(0.0, math.max(0.0, size.width - width)).toDouble();
  final y = top.clamp(0.0, math.max(0.0, size.height - 24)).toDouble();
  return Positioned(
    key: key,
    left: left,
    top: y,
    width: width,
    child: Align(
      alignment: Alignment.topCenter,
      child: DovoSurface(
        color: DovoColors.surfaceElevatedHigher,
        borderRadius: DovoRadius.controlAll,
        shadow: DovoShadow.soft,
        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.sm, vertical: 2),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textPrimary),
        ),
      ),
    ),
  );
}
