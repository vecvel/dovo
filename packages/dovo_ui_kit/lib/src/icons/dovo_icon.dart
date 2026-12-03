import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'dovo_icon_data.dart';
import 'svg_path.dart';

/// Draws an icon: a [DovoIconData] from its paths, any other [IconData] the way [Icon] does.
///
/// It is an [Icon], so it sizes, colours and themes like one: [size], [color], [shadows] and
/// [applyTextScaling] fall back to the ambient [IconTheme], whose opacity also applies. The paths
/// are drawn on the 24-unit grid scaled to [size], centred in a [size] square. Icons whose data
/// asks to match the text direction (back, chevrons) are mirrored in right-to-left text.
/// Decorative unless [semanticLabel] is set, like [Icon].
class DovoIcon extends Icon {
  const DovoIcon(
    super.icon, {
    super.key,
    super.size,
    super.fill,
    super.weight,
    super.grade,
    super.opticalSize,
    super.color,
    super.shadows,
    super.semanticLabel,
    super.textDirection,
    super.applyTextScaling,
    super.blendMode,
    super.fontWeight,
  });

  @override
  Widget build(BuildContext context) {
    final drawing = DovoIconData.drawingOf(icon);
    if (drawing == null) return super.build(context);

    final iconTheme = IconTheme.of(context);
    final scaleWithText = applyTextScaling ?? iconTheme.applyTextScaling ?? false;
    final tentativeSize = size ?? iconTheme.size ?? 24;
    final iconSize = scaleWithText ? MediaQuery.textScalerOf(context).scale(tentativeSize) : tentativeSize;
    final opacity = (iconTheme.opacity ?? 1).clamp(0.0, 1.0);
    var iconColor = color ?? iconTheme.color ?? const Color(0xFF000000);
    if (opacity < 1) iconColor = iconColor.withValues(alpha: iconColor.a * opacity);
    final direction = textDirection ?? Directionality.maybeOf(context);

    return Semantics(
      label: semanticLabel,
      child: ExcludeSemantics(
        // Like Icon: a parent that forces a larger box (a tight 40 px badge, say) centres the
        // drawing at its own size instead of stretching it.
        child: SizedBox.square(
          dimension: iconSize,
          child: Center(
            child: SizedBox.square(
              dimension: iconSize,
              child: CustomPaint(
                painter: DovoIconPainter(
                  drawing: drawing,
                  color: iconColor,
                  mirror: icon!.matchTextDirection && direction == TextDirection.rtl,
                  shadows: shadows ?? iconTheme.shadows,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paints a [DovoIconDrawing] in one colour, scaled from its 24-unit grid to the canvas.
/// Paints [icon] from its vector drawing, [size] square and centred at [center], in [color],
/// straight onto [canvas]: for canvases that host no widgets (the editor's timeline and preview
/// overlays). An icon must never be drawn as its code point in text: Dovo's icons sit in the
/// private-use range, which iOS's emoji font fills with old carrier emoji. Nothing is drawn for an
/// icon without a drawing.
void paintDovoIcon(Canvas canvas, IconData icon, {required Offset center, required double size, required Color color}) {
  final drawing = DovoIconData.drawingOf(icon);
  if (drawing == null || size <= 0) return;
  canvas.save();
  canvas.translate(center.dx - size / 2, center.dy - size / 2);
  DovoIconPainter(drawing: drawing, color: color).paint(canvas, Size.square(size));
  canvas.restore();
}

class DovoIconPainter extends CustomPainter {
  DovoIconPainter({required this.drawing, required this.color, this.mirror = false, this.shadows});

  final DovoIconDrawing drawing;
  final Color color;

  /// Flips the drawing horizontally (right-to-left text).
  final bool mirror;
  final List<Shadow>? shadows;

  static final Map<DovoIconDrawing, List<ui.Path>> _cache = Map.identity();

  /// The parsed paths of [drawing], parsed once per drawing.
  static List<ui.Path> pathsOf(DovoIconDrawing drawing) => _cache.putIfAbsent(
      drawing,
      () => [
            for (final p in drawing.paths)
              parseSvgPath(p.data)
                ..fillType = p.kind == DovoIconPathKind.fill ? PathFillType.evenOdd : PathFillType.nonZero,
          ]);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);
    if (mirror) {
      canvas.translate(24, 0);
      canvas.scale(-1, 1);
    }
    for (final shadow in shadows ?? const <Shadow>[]) {
      if (shadow.color.a == 0) continue;
      canvas.save();
      canvas.translate(shadow.offset.dx / scale * (mirror ? -1 : 1), shadow.offset.dy / scale);
      _paintLayer(canvas, shadow.color, blurSigma: shadow.blurSigma / scale);
      canvas.restore();
    }
    if (color.a > 0) _paintLayer(canvas, color);
    canvas.restore();
  }

  /// One layer per colour: erases clear only this icon, and the colour's alpha applies to the
  /// whole icon at once, so overlapping paths never darken.
  void _paintLayer(Canvas canvas, Color color, {double blurSigma = 0}) {
    final paths = pathsOf(drawing);
    final solid = color.withValues(alpha: 1);
    final hasErase = drawing.paths.any((p) => p.kind == DovoIconPathKind.erase);
    final layered = color.a < 1 || hasErase || blurSigma > 0;
    if (layered) {
      final bounds = Rect.fromLTWH(-2 - 3 * blurSigma, -2 - 3 * blurSigma, 28 + 6 * blurSigma, 28 + 6 * blurSigma);
      canvas.saveLayer(
        bounds,
        Paint()
          ..color = Color.fromRGBO(0, 0, 0, color.a)
          ..imageFilter = blurSigma > 0 ? ui.ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma) : null,
      );
    }
    for (final (i, p) in drawing.paths.indexed) {
      final paint = Paint()..isAntiAlias = true;
      switch (p.kind) {
        case DovoIconPathKind.stroke:
          paint
            ..color = solid
            ..style = PaintingStyle.stroke
            ..strokeWidth = p.width
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round;
          canvas.drawPath(paths[i], paint);
        case DovoIconPathKind.fill:
          paint.color = solid;
          canvas.drawPath(paths[i], paint);
        case DovoIconPathKind.erase:
          paint
            ..blendMode = BlendMode.clear
            ..style = PaintingStyle.stroke
            ..strokeWidth = p.width
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round;
          canvas.drawPath(paths[i], paint);
      }
    }
    if (layered) canvas.restore();
  }

  @override
  bool shouldRepaint(DovoIconPainter oldDelegate) =>
      !identical(oldDelegate.drawing, drawing) ||
      oldDelegate.color != color ||
      oldDelegate.mirror != mirror ||
      !_sameShadows(oldDelegate.shadows, shadows);

  static bool _sameShadows(List<Shadow>? a, List<Shadow>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
