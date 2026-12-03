// OWNER: UX-23
//
// The crop frame on an editor's preview, in view pixels: the outside of the crop dimmed, the frame,
// a rule-of-thirds grid and eight handles (corners and edges), plus which handle a press hits. The
// editor maps its own crop value into the view, drives the drag and decides what a move does.

import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// A crop handle: corners, edges, and the frame itself.
enum DovoCropHandle {
  /// Top-left corner.
  topLeft(-1, -1),

  /// Top edge.
  top(0, -1),

  /// Top-right corner.
  topRight(1, -1),

  /// Right edge.
  right(1, 0),

  /// Bottom-right corner.
  bottomRight(1, 1),

  /// Bottom edge.
  bottom(0, 1),

  /// Bottom-left corner.
  bottomLeft(-1, 1),

  /// Left edge.
  left(-1, 0),

  /// Inside the frame: moves it.
  move(0, 0);

  const DovoCropHandle(this.sx, this.sy);

  /// −1 for a handle on the left, 1 on the right, 0 in the middle.
  final int sx;

  /// −1 for a handle on the top, 1 on the bottom, 0 in the middle.
  final int sy;

  /// Whether it is a corner.
  bool get isCorner => sx != 0 && sy != 0;

  /// The handle of [crop] (in the view) under [point], or null; [slop] is the hit radius.
  static DovoCropHandle? hit(Rect crop, Offset point, {required double slop}) {
    for (final h in values) {
      if (h == move) continue;
      if ((h.pointOn(crop) - point).distance <= slop) return h;
    }
    // Edges anywhere along their length.
    if (point.dy >= crop.top && point.dy <= crop.bottom) {
      if ((point.dx - crop.left).abs() <= slop / 2) return left;
      if ((point.dx - crop.right).abs() <= slop / 2) return right;
    }
    if (point.dx >= crop.left && point.dx <= crop.right) {
      if ((point.dy - crop.top).abs() <= slop / 2) return top;
      if ((point.dy - crop.bottom).abs() <= slop / 2) return bottom;
    }
    return crop.contains(point) ? move : null;
  }

  /// Where this handle sits on [crop] (view px).
  Offset pointOn(Rect crop) => Offset(crop.center.dx + sx * crop.width / 2, crop.center.dy + sy * crop.height / 2);
}

/// Paints crop mode: the outside of the crop dimmed, the frame, the thirds and eight handles.
class DovoCropPainter extends CustomPainter {
  /// Creates the painter.
  const DovoCropPainter({required this.source, required this.crop, this.active});

  /// The picture's rect (view px).
  final Rect source;

  /// The crop rect (view px).
  final Rect crop;

  /// The handle being dragged.
  final DovoCropHandle? active;

  @override
  void paint(Canvas canvas, Size size) {
    // Shapes stay inside the preview, however far they are rotated or moved.
    canvas.clipRect(Offset.zero & size);
    if (source.isEmpty) return;
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(source)
      ..addRect(crop);
    canvas.drawPath(outside, Paint()..color = DovoColors.scrim);
    final grid = Paint()
      ..color = const Color(0x66FFFFFF)
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      final x = crop.left + crop.width * i / 3;
      final y = crop.top + crop.height * i / 3;
      canvas.drawLine(Offset(x, crop.top), Offset(x, crop.bottom), grid);
      canvas.drawLine(Offset(crop.left, y), Offset(crop.right, y), grid);
    }
    canvas.drawRect(
      crop,
      Paint()
        ..color = DovoColors.primaryLight
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    final fill = Paint()..color = DovoColors.textPrimary;
    final shadow = Paint()
      ..color = const Color(0x66000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);
    for (final h in DovoCropHandle.values) {
      if (h == DovoCropHandle.move) continue;
      final p = h.pointOn(crop);
      final r = h == active ? 8.0 : 6.0;
      if (h.isCorner) {
        canvas.drawCircle(p, r + 1, shadow);
        canvas.drawCircle(p, r, fill);
      } else {
        final bar = h.sx == 0 ? Rect.fromCenter(center: p, width: 22, height: 6) : Rect.fromCenter(center: p, width: 6, height: 22);
        final rr = RRect.fromRectAndRadius(bar, const Radius.circular(DovoRadius.capsule));
        canvas.drawRRect(rr.inflate(1), shadow);
        canvas.drawRRect(rr, fill);
      }
    }
  }

  @override
  bool shouldRepaint(DovoCropPainter old) => old.source != source || old.crop != crop || old.active != active;
}
