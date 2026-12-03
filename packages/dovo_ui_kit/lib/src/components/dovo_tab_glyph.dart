import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';

/// The phone tab bar's own icons (owner 2026-12-03): flat icons in the language of [DovoIcons]
/// (24 pt grid, 1.8 rounded stroke) inside one 18 pt square, grey outlines when idle and filled
/// white when selected.
enum DovoTabGlyphKind {
  /// Two solid squares in a column beside a book with a slanted top: the Library tab.
  library,

  /// A page with a pen in its cut-off corner: the Edit tab.
  edit,

  /// Three dots: the More tab.
  more,
}

/// Draws a [DovoTabGlyphKind], sized like [Icon].
///
/// [size] falls back to the ambient [IconTheme]. [selected] draws the filled white glyph
/// ([DovoTabGlyphPainter.selectedColor]) instead of the grey outline. Decorative unless
/// [semanticLabel] is set.
class DovoTabGlyph extends StatelessWidget {
  const DovoTabGlyph(this.kind, {super.key, this.size, this.selected = false, this.semanticLabel});

  /// The Library tab's squares and book.
  const DovoTabGlyph.library({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.library;

  /// The Edit tab's page with a pen.
  const DovoTabGlyph.edit({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.edit;

  /// The More tab's dots.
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

  /// The selected glyph's fill.
  static const Color selectedColor = DovoColors.textPrimary;

  /// The idle glyph's outline.
  static const Color idleColor = DovoColors.tabIdle;

  /// The outline's width, as [DovoIcons] draw.
  static const double strokeWidth = 1.8;

  /// The Library's two squares, one above the other; solid in both states (owner 2026-12-03).
  static final List<RRect> librarySquares = [
    RRect.fromLTRBR(3.4, 3.4, 11.4, 11.4, const Radius.circular(2.2)),
    RRect.fromLTRBR(3.4, 12.6, 11.4, 20.6, const Radius.circular(2.2)),
  ];

  /// The Library's book, its top slanting down to the right.
  static Path get libraryBook => Path()
    ..moveTo(14, 4.3)
    ..lineTo(19.6, 7.4)
    ..lineTo(19.6, 19.4)
    ..arcToPoint(const Offset(18.4, 20.6), radius: const Radius.circular(1.2))
    ..lineTo(15.2, 20.6)
    ..arcToPoint(const Offset(14, 19.4), radius: const Radius.circular(1.2))
    ..close();

  /// The page's outline: open at the corner the pen sits in.
  static Path get pageOutline => Path()
    ..moveTo(8.4, 21)
    ..lineTo(6, 21)
    ..arcToPoint(const Offset(3, 18), radius: const Radius.circular(3))
    ..lineTo(3, 6)
    ..arcToPoint(const Offset(6, 3), radius: const Radius.circular(3))
    ..lineTo(14.2, 3)
    ..lineTo(19.5, 8.3)
    ..lineTo(19.5, 9.9);

  /// The filled page: [pageOutline] closed along the cut by the pen.
  static Path get pageFill => Path()
    ..moveTo(6, 3)
    ..lineTo(14.2, 3)
    ..lineTo(19.5, 8.3)
    ..lineTo(19.5, 9.9)
    ..lineTo(8.4, 21)
    ..lineTo(6, 21)
    ..arcToPoint(const Offset(3, 18), radius: const Radius.circular(3))
    ..lineTo(3, 6)
    ..arcToPoint(const Offset(6, 3), radius: const Radius.circular(3))
    ..close();

  /// The folded corner: solid on the outline, cut as a line through the filled page.
  static Path get fold => Path()
    ..moveTo(14.2, 3)
    ..lineTo(14.2, 7.1)
    ..arcToPoint(const Offset(15.4, 8.3), radius: const Radius.circular(1.2), clockwise: false)
    ..lineTo(19.5, 8.3);

  /// The pen stands upright about the origin and is drawn turned 45° about [penPivot]; its
  /// body and its tip are separate pieces, both solid.
  static const Offset penPivot = Offset(19.38, 15.62);
  static final RRect penBody = RRect.fromLTRBR(-2, -4.3, 2, 2.4, const Radius.circular(1));
  static Path get penTip => Path()
    ..moveTo(-2, 3.4)
    ..lineTo(2, 3.4)
    ..lineTo(0, 6.4)
    ..close();

  /// More's dots.
  static const List<Offset> dots = [Offset(5, 12), Offset(12, 12), Offset(19, 12)];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);

    final color = selected ? selectedColor : idleColor;
    Paint stroke([double width = strokeWidth]) => Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final fill = Paint()
      ..color = color
      ..isAntiAlias = true;

    switch (kind) {
      case DovoTabGlyphKind.library:
        for (final square in librarySquares) {
          canvas.drawRRect(square, fill);
        }
        if (selected) canvas.drawPath(libraryBook, fill);
        canvas.drawPath(libraryBook, stroke());
      case DovoTabGlyphKind.edit:
        if (selected) {
          // One layer, so the fold's line cuts through the page to whatever is behind it.
          canvas.saveLayer(const Rect.fromLTWH(0, 0, 24, 24), Paint());
          canvas.drawPath(pageFill, fill);
          canvas.drawPath(
            fold,
            Paint()
              ..blendMode = BlendMode.clear
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.3
              ..strokeJoin = StrokeJoin.round,
          );
          canvas.restore();
        } else {
          canvas.drawPath(pageOutline, stroke());
          canvas.drawPath(Path.from(fold)..close(), fill);
          canvas.drawPath(fold, stroke());
        }
        canvas.translate(penPivot.dx, penPivot.dy);
        canvas.rotate(math.pi / 4);
        canvas.drawRRect(penBody, fill);
        canvas.drawPath(penTip, fill);
        canvas.drawPath(penTip, stroke(0.8));
      case DovoTabGlyphKind.more:
        for (final dot in dots) {
          if (selected) {
            canvas.drawCircle(dot, 2.2, fill);
          } else {
            canvas.drawCircle(dot, 1.6, stroke());
          }
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(DovoTabGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.selected != selected;
}
