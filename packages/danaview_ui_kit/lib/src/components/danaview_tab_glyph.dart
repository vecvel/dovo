import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/danaview_theme.dart';

/// The phone tab bar's own icons: one family on a 24 pt grid, a page outline (1.8 stroke, round
/// joins) with a filled folded corner, and a filled mark at its bottom right cut out of the page.
enum DanaviewTabGlyphKind {
  /// The page with a play triangle: the Library tab.
  library,

  /// The page with a pencil: the Edit tab.
  edit,
}

/// Draws a [DanaviewTabGlyphKind] in one colour, sized and themed like [Icon].
///
/// [size] and [color] fall back to the ambient [IconTheme]. The tab bar passes
/// [DanaviewColors.primaryLight] for the selected tab and [DanaviewColors.tabIdle] for the others.
/// The gap around the mark is cut through to whatever is behind the glyph, so it works on any
/// background. Decorative unless [semanticLabel] is set.
class DanaviewTabGlyph extends StatelessWidget {
  const DanaviewTabGlyph(this.kind, {super.key, this.size, this.color, this.semanticLabel});

  /// The Library tab's page with a play triangle.
  const DanaviewTabGlyph.library({super.key, this.size, this.color, this.semanticLabel})
      : kind = DanaviewTabGlyphKind.library;

  /// The Edit tab's page with a pencil.
  const DanaviewTabGlyph.edit({super.key, this.size, this.color, this.semanticLabel})
      : kind = DanaviewTabGlyphKind.edit;

  final DanaviewTabGlyphKind kind;
  final double? size;
  final Color? color;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final iconTheme = IconTheme.of(context);
    final opacity = (iconTheme.opacity ?? 1).clamp(0.0, 1.0);
    var glyphColor = color ?? iconTheme.color ?? DanaviewColors.tabIdle;
    if (opacity < 1) glyphColor = glyphColor.withValues(alpha: glyphColor.a * opacity);
    final dimension = size ?? iconTheme.size ?? 24;
    final glyph = SizedBox.square(
      dimension: dimension,
      child: CustomPaint(painter: DanaviewTabGlyphPainter(kind: kind, color: glyphColor)),
    );
    if (semanticLabel == null) return ExcludeSemantics(child: glyph);
    return Semantics(label: semanticLabel, image: true, child: ExcludeSemantics(child: glyph));
  }
}

/// Paints a [DanaviewTabGlyphKind] scaled from its 24 pt grid to the canvas size.
class DanaviewTabGlyphPainter extends CustomPainter {
  DanaviewTabGlyphPainter({required this.kind, required this.color});

  final DanaviewTabGlyphKind kind;
  final Color color;

  /// The page outline's stroke on the 24 pt grid.
  static const double strokeWidth = 1.8;

  /// The page: `M13.5 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h4.5`.
  static Path get page => Path()
    ..moveTo(13.5, 3)
    ..lineTo(7, 3)
    ..arcToPoint(const Offset(5, 5), radius: const Radius.circular(2), clockwise: false)
    ..lineTo(5, 19)
    ..arcToPoint(const Offset(7, 21), radius: const Radius.circular(2), clockwise: false)
    ..lineTo(11.5, 21);

  /// The folded edge: `M13.5 3 18.5 8v2.5`.
  static Path get edge => Path()
    ..moveTo(13.5, 3)
    ..lineTo(18.5, 8)
    ..lineTo(18.5, 10.5);

  /// The filled fold: `M13.5 3v4a1 1 0 0 0 1 1h4z`.
  static Path get fold => Path()
    ..moveTo(13.5, 3)
    ..lineTo(13.5, 7)
    ..arcToPoint(const Offset(14.5, 8), radius: const Radius.circular(1), clockwise: false)
    ..lineTo(18.5, 8)
    ..close();

  /// The Library mark: `M13.4 13.4 L21.4 17.6 L13.4 21.8 Z`.
  static Path get play => Path()
    ..moveTo(13.4, 13.4)
    ..lineTo(21.4, 17.6)
    ..lineTo(13.4, 21.8)
    ..close();

  /// The width of the gap cut around the play triangle (a stroke of the triangle, half each side).
  static const double playGap = 3.2;

  /// The pencil's rotation about [pencilPivot].
  static const double pencilAngle = math.pi / 4;
  static const Offset pencilPivot = Offset(17.5, 17.5);

  static final RRect pencilBody = RRect.fromRectAndRadius(
    const Rect.fromLTWH(15.6, 10.2, 3.8, 9.6),
    const Radius.circular(0.6),
  );
  static const Rect pencilFerrule = Rect.fromLTWH(15.6, 9.2, 3.8, 1.6);

  /// The pencil's tip: `M15.6 20.2h3.8l-1.9 3.1z`.
  static Path get pencilTip => Path()
    ..moveTo(15.6, 20.2)
    ..lineTo(19.4, 20.2)
    ..lineTo(17.5, 23.3)
    ..close();

  /// The gap cut around the pencil.
  static final RRect pencilGap = RRect.fromRectAndRadius(
    const Rect.fromLTWH(14.4, 8, 6.2, 16.8),
    const Radius.circular(1.6),
  );

  /// The ferrule's opacity relative to [color].
  static const double ferruleOpacity = 0.55;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || color.a == 0) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);
    // One layer: the cut-out clears only the page, and the colour's alpha applies to the whole
    // glyph at once (overlaps never darken).
    canvas.saveLayer(const Rect.fromLTWH(-2, -2, 28, 28), Paint()..color = Color.fromRGBO(0, 0, 0, color.a));

    final solid = Color.from(alpha: 1, red: color.r, green: color.g, blue: color.b, colorSpace: color.colorSpace);
    final stroke = Paint()
      ..color = solid
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    final fill = Paint()
      ..color = solid
      ..isAntiAlias = true;
    final clear = Paint()
      ..blendMode = BlendMode.clear
      ..isAntiAlias = true;

    canvas.drawPath(page, stroke);
    canvas.drawPath(edge, stroke);
    canvas.drawPath(fold, fill);

    switch (kind) {
      case DanaviewTabGlyphKind.library:
        final triangle = play;
        canvas.drawPath(
          triangle,
          Paint()
            ..blendMode = BlendMode.clear
            ..style = PaintingStyle.stroke
            ..strokeWidth = playGap
            ..strokeJoin = StrokeJoin.round
            ..isAntiAlias = true,
        );
        canvas.drawPath(triangle, clear);
        canvas.drawPath(triangle, fill);
      case DanaviewTabGlyphKind.edit:
        canvas.translate(pencilPivot.dx, pencilPivot.dy);
        canvas.rotate(pencilAngle);
        canvas.translate(-pencilPivot.dx, -pencilPivot.dy);
        canvas.drawRRect(pencilGap, clear);
        canvas.drawRect(pencilFerrule, Paint()..color = solid.withValues(alpha: ferruleOpacity));
        canvas.drawRRect(pencilBody, fill);
        canvas.drawPath(pencilTip, fill);
    }

    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(DanaviewTabGlyphPainter oldDelegate) => oldDelegate.kind != kind || oldDelegate.color != color;
}
