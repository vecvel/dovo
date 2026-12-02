import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// The phone tab bar's own icons (owner 2026-12-02): one chunky family on a 24 pt grid, solid
/// shapes filled with a diagonal gradient (top left to bottom right, like the logo's tile). The
/// folder and the page share one 18 pt square box ([box]) so they line up in the bar. The selected
/// tab's gradient runs through the logo's red; idle tabs are grey.
enum DovoTabGlyphKind {
  /// A two-tone folder: the Library tab.
  library,

  /// A page with a pen on its corner, cut out of the page: the Edit tab.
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

  /// The Library tab's folder.
  const DovoTabGlyph.library({super.key, this.size, this.selected = false, this.semanticLabel})
      : kind = DovoTabGlyphKind.library;

  /// The Edit tab's page with a pen.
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

  /// The folder's back (with its tab), behind the front panel.
  static const List<Color> selectedBackGradient = [Color(0xFFD0101A), Color(0xFF6E0308)];
  static const List<Color> idleBackGradient = [Color(0xFF7A7A7A), Color(0xFF333333)];

  /// The More dots.
  static const Color markColor = Color(0xFFFFFFFF);

  /// The pen's cap, as a share of the pen's colour.
  static const double penCapOpacity = 0.75;

  /// The box the folder and the page fill.
  static const Rect box = Rect.fromLTRB(3, 3, 21, 21);

  /// The corner radius of the folder and the page.
  static const double cornerRadius = 2.8;

  /// The folder's back: the body with the tab on its top left.
  static Path get folderBack => Path()
    ..moveTo(3, 5.8)
    ..arcToPoint(const Offset(5.8, 3), radius: const Radius.circular(cornerRadius))
    ..lineTo(9.6, 3)
    ..quadraticBezierTo(10.3, 3, 10.8, 3.5)
    ..lineTo(12.3, 5)
    ..lineTo(18.2, 5)
    ..arcToPoint(const Offset(21, 7.8), radius: const Radius.circular(cornerRadius))
    ..lineTo(21, 18.2)
    ..arcToPoint(const Offset(18.2, 21), radius: const Radius.circular(cornerRadius))
    ..lineTo(5.8, 21)
    ..arcToPoint(const Offset(3, 18.2), radius: const Radius.circular(cornerRadius))
    ..close();

  /// The folder's front panel.
  static Path get folderFront => Path()
    ..moveTo(3, 9.8)
    ..arcToPoint(const Offset(5.4, 7.4), radius: const Radius.circular(2.4))
    ..lineTo(18.6, 7.4)
    ..arcToPoint(const Offset(21, 9.8), radius: const Radius.circular(2.4))
    ..lineTo(21, 18.2)
    ..arcToPoint(const Offset(18.2, 21), radius: const Radius.circular(cornerRadius))
    ..lineTo(5.8, 21)
    ..arcToPoint(const Offset(3, 18.2), radius: const Radius.circular(cornerRadius))
    ..close();

  /// The page, its top right corner cut for the fold.
  static Path get page => Path()
    ..moveTo(5.8, 3)
    ..lineTo(15, 3)
    ..lineTo(21, 9)
    ..lineTo(21, 18.2)
    ..arcToPoint(const Offset(18.2, 21), radius: const Radius.circular(cornerRadius))
    ..lineTo(5.8, 21)
    ..arcToPoint(const Offset(3, 18.2), radius: const Radius.circular(cornerRadius))
    ..lineTo(3, 5.8)
    ..arcToPoint(const Offset(5.8, 3), radius: const Radius.circular(cornerRadius))
    ..close();

  /// The folded corner, in the gradient's lightest colour.
  static Path get fold => Path()
    ..moveTo(15, 3)
    ..lineTo(15, 7.5)
    ..arcToPoint(const Offset(16.5, 9), radius: const Radius.circular(1.5), clockwise: false)
    ..lineTo(21, 9)
    ..close();

  /// The pen stands upright about the origin and is drawn turned 45° about [penPivot], on the
  /// page's bottom right corner, half outside it.
  static const Offset penPivot = Offset(17.3, 16.9);
  static final RRect penCap = RRect.fromRectAndRadius(
    const Rect.fromLTRB(-2.1, -7.3, 2.1, -5.5),
    const Radius.circular(0.8),
  );
  static final RRect penBody = RRect.fromRectAndRadius(
    const Rect.fromLTRB(-2.1, -4.9, 2.1, 3.5),
    const Radius.circular(0.8),
  );
  static Path get penTip => Path()
    ..moveTo(-2.1, 3.9)
    ..lineTo(2.1, 3.9)
    ..lineTo(0, 7.3)
    ..close();

  /// The gap cut out of the page around the pen.
  static final RRect penGap = RRect.fromRectAndRadius(
    const Rect.fromLTRB(-3.5, -8.7, 3.5, 8.7),
    const Radius.circular(2.2),
  );

  /// The More disc.
  static const Offset discCentre = Offset(12, 12);
  static const double discRadius = 10;

  /// The three dots of More.
  static const List<Offset> dots = [Offset(7.6, 12), Offset(12, 12), Offset(16.4, 12)];
  static const double dotRadius = 1.75;

  static Paint _gradient(List<Color> colors, Rect bounds, {List<double>? stops}) => Paint()
    ..isAntiAlias = true
    ..shader = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: colors,
      stops: stops,
    ).createShader(bounds);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);

    final colors = selected ? selectedGradient : idleGradient;
    switch (kind) {
      case DovoTabGlyphKind.library:
        canvas.drawPath(folderBack, _gradient(selected ? selectedBackGradient : idleBackGradient, box));
        final front = folderFront;
        canvas.drawPath(front, _gradient(colors, front.getBounds(), stops: gradientStops));
      case DovoTabGlyphKind.edit:
        // One layer, so the gap clears only the page.
        canvas.saveLayer(const Rect.fromLTWH(0, 0, 24, 24), Paint());
        canvas.drawPath(page, _gradient(colors, box, stops: gradientStops));
        canvas.drawPath(fold, Paint()..color = colors.first);
        canvas.translate(penPivot.dx, penPivot.dy);
        canvas.rotate(math.pi / 4);
        canvas.drawRRect(penGap, Paint()..blendMode = BlendMode.clear);
        final pen = _gradient(colors, penGap.outerRect, stops: gradientStops);
        canvas.drawRRect(penBody, pen);
        canvas.drawPath(penTip, pen);
        canvas.saveLayer(penCap.outerRect, Paint()..color = Color.fromRGBO(0, 0, 0, penCapOpacity));
        canvas.drawRRect(penCap, pen);
        canvas.restore();
        canvas.restore();
      case DovoTabGlyphKind.more:
        canvas.drawCircle(
          discCentre,
          discRadius,
          _gradient(colors, Rect.fromCircle(center: discCentre, radius: discRadius), stops: gradientStops),
        );
        final dot = Paint()
          ..color = markColor
          ..isAntiAlias = true;
        for (final centre in dots) {
          canvas.drawCircle(centre, dotRadius, dot);
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(DovoTabGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.selected != selected;
}
