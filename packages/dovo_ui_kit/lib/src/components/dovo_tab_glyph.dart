import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// The phone tab bar's own icons (owner 2026-12-02): one chunky family on a 24 pt grid, a solid
/// shape filled with a diagonal gradient (top left to bottom right, like the logo's tile) and a
/// white mark in its middle. The selected tab's gradient runs through the logo's red; idle tabs
/// are grey.
enum DovoTabGlyphKind {
  /// A page with a play triangle: the Library tab.
  library,

  /// A page with a pencil: the Edit tab.
  edit,

  /// A disc with three dots: the More tab.
  more,
}

/// Draws a [DovoTabGlyphKind], sized like [Icon].
///
/// [size] falls back to the ambient [IconTheme]. [selected] picks the brand gradient
/// ([DovoTabGlyphPainter.selectedGradient]) over the idle one. Decorative unless [semanticLabel]
/// is set.
class DovoTabGlyph extends StatelessWidget {
  const DovoTabGlyph(this.kind, {super.key, this.size, this.selected = false, this.semanticLabel});

  /// The Library tab's page with a play triangle.
  const DovoTabGlyph.library({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.library;

  /// The Edit tab's page with a pencil.
  const DovoTabGlyph.edit({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.edit;

  /// The More tab's disc with three dots.
  const DovoTabGlyph.more({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.more;

  final DovoTabGlyphKind kind;
  final double? size;
  final bool selected;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final dimension = size ?? IconTheme.of(context).size ?? 24;
    final glyph = SizedBox.square(
      dimension: dimension,
      child: CustomPaint(painter: DovoTabGlyphPainter(kind: kind, selected: selected)),
    );
    if (semanticLabel == null) return ExcludeSemantics(child: glyph);
    return Semantics(label: semanticLabel, image: true, child: ExcludeSemantics(child: glyph));
  }
}

/// Paints a [DovoTabGlyphKind] scaled from its 24 pt grid to the canvas size.
class DovoTabGlyphPainter extends CustomPainter {
  const DovoTabGlyphPainter({required this.kind, required this.selected});

  final DovoTabGlyphKind kind;
  final bool selected;

  /// The selected tab's gradient: coral, the logo's flap red, deep red.
  static const List<Color> selectedGradient = [Color(0xFFFF8A5C), Color(0xFFE50914), Color(0xFF9E0610)];

  /// The idle tabs' gradient.
  static const List<Color> idleGradient = [Color(0xFFB4B4B4), Color(0xFF7A7A7A), Color(0xFF444444)];

  /// Where the middle colour sits along the diagonal.
  static const List<double> gradientStops = [0, 0.55, 1];

  /// The mark (play triangle, pencil, dots).
  static const Color markColor = Color(0xFFFFFFFF);

  /// The pencil's ferrule, as a share of [markColor].
  static const double ferruleOpacity = 0.7;

  /// The page: a 16 × 20 sheet with 3.5 corners and its top right corner cut for the fold.
  static Path get page => Path()
    ..moveTo(7.5, 2)
    ..lineTo(14.5, 2)
    ..lineTo(20, 7.5)
    ..lineTo(20, 18.5)
    ..arcToPoint(const Offset(16.5, 22), radius: const Radius.circular(3.5))
    ..lineTo(7.5, 22)
    ..arcToPoint(const Offset(4, 18.5), radius: const Radius.circular(3.5))
    ..lineTo(4, 5.5)
    ..arcToPoint(const Offset(7.5, 2), radius: const Radius.circular(3.5))
    ..close();

  /// The folded corner, in the gradient's lightest colour.
  static Path get fold => Path()
    ..moveTo(14.5, 2)
    ..lineTo(14.5, 6)
    ..arcToPoint(const Offset(16, 7.5), radius: const Radius.circular(1.5), clockwise: false)
    ..lineTo(20, 7.5)
    ..close();

  /// The More disc.
  static const Offset discCentre = Offset(12, 12);
  static const double discRadius = 10;

  /// The play triangle with softened corners.
  static Path get play => Path()
    ..moveTo(9.6, 9.4)
    ..quadraticBezierTo(9.6, 8.6, 10.3, 9)
    ..lineTo(16.2, 12.7)
    ..quadraticBezierTo(16.9, 13.2, 16.2, 13.7)
    ..lineTo(10.3, 17.4)
    ..quadraticBezierTo(9.6, 17.8, 9.6, 17)
    ..close();

  /// The pencil stands upright here and is turned 45° about [pencilPivot].
  static const Offset pencilPivot = Offset(12, 13);
  static final RRect pencilFerrule = RRect.fromRectAndRadius(
    const Rect.fromLTWH(10.3, 6.4, 3.4, 1.6),
    const Radius.circular(0.5),
  );
  static final RRect pencilBody = RRect.fromRectAndRadius(
    const Rect.fromLTWH(10.3, 8.6, 3.4, 7.4),
    const Radius.circular(0.5),
  );
  static Path get pencilTip => Path()
    ..moveTo(10.3, 16.6)
    ..lineTo(13.7, 16.6)
    ..lineTo(12, 19.5)
    ..close();

  /// The three dots of More.
  static const List<Offset> dots = [Offset(7.6, 12), Offset(12, 12), Offset(16.4, 12)];
  static const double dotRadius = 1.75;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);

    final colors = selected ? selectedGradient : idleGradient;
    final shape = kind == DovoTabGlyphKind.more
        ? (Path()..addOval(Rect.fromCircle(center: discCentre, radius: discRadius)))
        : page;
    final bounds = shape.getBounds();
    canvas.drawPath(
      shape,
      Paint()
        ..isAntiAlias = true
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
          stops: gradientStops,
        ).createShader(bounds),
    );
    if (kind != DovoTabGlyphKind.more) {
      canvas.drawPath(fold, Paint()..color = colors.first);
    }

    final mark = Paint()
      ..color = markColor
      ..isAntiAlias = true;
    switch (kind) {
      case DovoTabGlyphKind.library:
        canvas.drawPath(
          play,
          mark
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..strokeJoin = StrokeJoin.round,
        );
        canvas.drawPath(play, mark..style = PaintingStyle.fill);
      case DovoTabGlyphKind.edit:
        canvas.translate(pencilPivot.dx, pencilPivot.dy);
        canvas.rotate(math.pi / 4);
        canvas.translate(-pencilPivot.dx, -pencilPivot.dy);
        canvas.drawRRect(pencilFerrule, Paint()..color = markColor.withValues(alpha: ferruleOpacity));
        canvas.drawRRect(pencilBody, mark);
        canvas.drawPath(pencilTip, mark);
      case DovoTabGlyphKind.more:
        for (final dot in dots) {
          canvas.drawCircle(dot, dotRadius, mark);
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(DovoTabGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.selected != selected;
}
