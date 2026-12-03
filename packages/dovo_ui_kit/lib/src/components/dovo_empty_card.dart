import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// What a [DovoEmptyCard]'s illustration shows (owner 2026-12-02).
enum DovoEmptyArtKind {
  /// A folder with a document and a photo peeking out: the Library's Home, and "everything".
  library,

  /// A film frame with a play triangle.
  videos,

  /// A photo with a sun and hills.
  photos,

  /// A page with lines of text.
  documents,

  /// A page with a pen in its cut-off corner and a spark: the Editor.
  edit,
}

/// The one empty state of the tab roots: an illustration in the brand gradient, a title, a message
/// and the tab's own buttons (the first one primary), straight on the page.
class DovoEmptyCard extends StatelessWidget {
  const DovoEmptyCard({
    super.key,
    required this.art,
    required this.title,
    this.message,
    this.actions = const [],
  });

  final DovoEmptyArtKind art;
  final String title;

  /// One short line.
  final String? message;

  /// The buttons, in order; [DovoButton.primary] first, the rest [DovoButton.secondary].
  final List<Widget> actions;

  /// The illustration's size.
  static const double artSize = 96;

  @override
  Widget build(BuildContext context) {
    // Straight on the page, no card or border (owner 2026-12-03): the empty state is the page.
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.lg, vertical: DovoSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DovoEmptyArt(art),
          const SizedBox(height: DovoSpacing.md),
          Semantics(
            header: true,
            child: Text(title, textAlign: TextAlign.center, style: DovoTextStyles.rowTitle),
          ),
          if (message case final message?) ...[
            const SizedBox(height: DovoSpacing.xs),
            // One line only (owner 2026-12-02): keep messages short; a long one ends in an ellipsis.
            Text(
              message,
              textAlign: TextAlign.center,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: DovoTextStyles.subhead,
            ),
          ],
          if (actions.isNotEmpty) ...[
            const SizedBox(height: DovoSpacing.lg),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: DovoSpacing.sm,
              runSpacing: DovoSpacing.sm,
              children: actions,
            ),
          ],
        ],
      ),
    );
  }
}

/// A [DovoEmptyArtKind] illustration, [DovoEmptyCard.artSize] square. Decorative.
class DovoEmptyArt extends StatelessWidget {
  const DovoEmptyArt(this.kind, {super.key, this.size = DovoEmptyCard.artSize});

  final DovoEmptyArtKind kind;
  final double size;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: SizedBox.square(dimension: size, child: CustomPaint(painter: DovoEmptyArtPainter(kind))),
      );
}

/// Paints a [DovoEmptyArtKind] on a 96 pt grid: the main shape in the brand gradient
/// ([brandGradient]), the shape behind it in grey, white marks.
class DovoEmptyArtPainter extends CustomPainter {
  const DovoEmptyArtPainter(this.kind);

  final DovoEmptyArtKind kind;

  /// The main shape's gradient: coral, the logo's flap red, deep red.
  static const List<Color> brandGradient = [Color(0xFFFF8A5C), Color(0xFFE50914), Color(0xFF9E0610)];

  /// Where the middle colour sits along the diagonal.
  static const List<double> brandStops = [0, 0.55, 1];

  /// The darker red of a folder's back.
  static const List<Color> brandBackGradient = [Color(0xFFD0101A), Color(0xFF6E0308)];

  /// The grey of the shapes behind the main one.
  static const List<Color> backGradient = [Color(0xFF9A9A9A), Color(0xFF4A4A4A)];

  static Paint _gradient(List<Color> colors, Rect bounds, {List<double>? stops}) => Paint()
    ..isAntiAlias = true
    ..shader = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: colors,
      stops: stops,
    ).createShader(bounds);

  static Paint _brand(Rect bounds) =>
      _gradient(brandGradient, bounds, stops: brandStops);

  static Paint _grey(Rect bounds) => _gradient(backGradient, bounds);

  static Paint _white(double opacity) => Paint()
    ..isAntiAlias = true
    ..color = Colors.white.withValues(alpha: opacity);

  static Paint _line(double width, double opacity) => _white(opacity)
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round;

  /// Runs [draw] turned [degrees] about [pivot].
  static void _turned(Canvas canvas, Offset pivot, double degrees, void Function() draw) {
    canvas.save();
    canvas.translate(pivot.dx, pivot.dy);
    canvas.rotate(degrees * math.pi / 180);
    canvas.translate(-pivot.dx, -pivot.dy);
    draw();
    canvas.restore();
  }

  static RRect _rrect(double l, double t, double w, double h, double r) =>
      RRect.fromRectAndRadius(Rect.fromLTWH(l, t, w, h), Radius.circular(r));

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 96;
    canvas.save();
    canvas.translate((size.width - 96 * scale) / 2, (size.height - 96 * scale) / 2);
    canvas.scale(scale);
    switch (kind) {
      case DovoEmptyArtKind.library:
        _library(canvas);
      case DovoEmptyArtKind.videos:
        _videos(canvas);
      case DovoEmptyArtKind.photos:
        _photos(canvas);
      case DovoEmptyArtKind.documents:
        _documents(canvas);
      case DovoEmptyArtKind.edit:
        _edit(canvas);
    }
    canvas.restore();
  }

  void _library(Canvas canvas) {
    _turned(canvas, const Offset(34, 50), -10, () {
      final doc = _rrect(18, 22, 30, 38, 6);
      canvas.drawRRect(doc, _grey(doc.outerRect));
      final line = _line(2.4, 0.7);
      canvas.drawLine(const Offset(26, 34), const Offset(40, 34), line);
      canvas.drawLine(const Offset(26, 40), const Offset(40, 40), line);
      canvas.drawLine(const Offset(26, 46), const Offset(35, 46), line);
    });
    _turned(canvas, const Offset(62, 46), 9, () {
      final photo = _rrect(48, 20, 32, 38, 6);
      canvas.drawRRect(photo, _grey(photo.outerRect));
      canvas.drawCircle(const Offset(58, 31), 3.2, _white(0.8));
      canvas.drawPath(
        Path()
          ..moveTo(51, 53)
          ..lineTo(60, 42)
          ..lineTo(66, 49)
          ..lineTo(70, 45)
          ..lineTo(77, 53)
          ..close(),
        _white(0.8),
      );
    });
    final back = Path()
      ..moveTo(14, 46)
      ..arcToPoint(const Offset(21, 39), radius: const Radius.circular(7))
      ..lineTo(36, 39)
      ..lineTo(41, 44)
      ..lineTo(74, 44)
      ..arcToPoint(const Offset(81, 51), radius: const Radius.circular(7))
      ..lineTo(81, 77)
      ..arcToPoint(const Offset(74, 84), radius: const Radius.circular(7))
      ..lineTo(21, 84)
      ..arcToPoint(const Offset(14, 77), radius: const Radius.circular(7))
      ..close();
    canvas.drawPath(back, _gradient(brandBackGradient, back.getBounds()));
    final front = Path()
      ..moveTo(14, 56)
      ..arcToPoint(const Offset(20, 50), radius: const Radius.circular(6))
      ..lineTo(75, 50)
      ..arcToPoint(const Offset(81, 56), radius: const Radius.circular(6))
      ..lineTo(81, 76)
      ..arcToPoint(const Offset(74, 83), radius: const Radius.circular(7))
      ..lineTo(21, 83)
      ..arcToPoint(const Offset(14, 76), radius: const Radius.circular(7))
      ..close();
    canvas.drawPath(front, _brand(front.getBounds()));
  }

  void _videos(Canvas canvas) {
    _turned(canvas, const Offset(48, 36), -7, () {
      final back = _rrect(22, 18, 52, 36, 7);
      canvas.drawRRect(back, _grey(back.outerRect));
    });
    final frame = _rrect(14, 30, 68, 48, 9);
    canvas.drawRRect(frame, _brand(frame.outerRect));
    canvas.drawLine(
      const Offset(14, 40),
      const Offset(82, 40),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.18)
        ..strokeWidth = 2,
    );
    for (var k = 0; k < 5; k++) {
      canvas.drawRRect(_rrect(20.0 + k * 12, 32.5, 6, 5, 1.2), _white(0.55));
    }
    final play = Path()
      ..moveTo(42, 49)
      ..lineTo(42, 68)
      ..lineTo(57, 58.5)
      ..close();
    canvas.drawPath(
      play,
      _white(1)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawPath(play, _white(1));
  }

  void _photos(Canvas canvas) {
    _turned(canvas, const Offset(53, 36), 9, () {
      final back = _rrect(28, 14, 50, 44, 7);
      canvas.drawRRect(back, _grey(back.outerRect));
    });
    final photo = _rrect(14, 26, 62, 52, 9);
    canvas.drawRRect(photo, _brand(photo.outerRect));
    canvas.drawCircle(const Offset(31, 42), 6, _white(0.9));
    canvas.drawPath(
      Path()
        ..moveTo(19, 72)
        ..lineTo(37, 52)
        ..lineTo(48, 64)
        ..lineTo(56, 56)
        ..lineTo(71, 72)
        ..close(),
      _white(0.9),
    );
  }

  static Path _page(double l, double t, double r, double b, {required double fold, required double corner}) => Path()
    ..moveTo(l + corner, t)
    ..lineTo(r - fold, t)
    ..lineTo(r, t + fold)
    ..lineTo(r, b - corner)
    ..arcToPoint(Offset(r - corner, b), radius: Radius.circular(corner))
    ..lineTo(l + corner, b)
    ..arcToPoint(Offset(l, b - corner), radius: Radius.circular(corner))
    ..lineTo(l, t + corner)
    ..arcToPoint(Offset(l + corner, t), radius: Radius.circular(corner))
    ..close();

  static Path _fold(double r, double t, double fold) => Path()
    ..moveTo(r - fold, t)
    ..lineTo(r - fold, t + fold - 4)
    ..arcToPoint(Offset(r - fold + 4, t + fold), radius: const Radius.circular(4), clockwise: false)
    ..lineTo(r, t + fold)
    ..close();

  void _documents(Canvas canvas) {
    _turned(canvas, const Offset(49, 42), 8, () {
      final back = _page(27, 12, 72, 73, fold: 14, corner: 7);
      canvas.drawPath(back, _grey(back.getBounds()));
    });
    final page = _page(16, 22, 66, 83, fold: 15, corner: 7);
    canvas.drawPath(page, _brand(page.getBounds()));
    canvas.drawPath(_fold(66, 22, 15), Paint()..color = brandGradient.first);
    final line = _line(3, 0.85);
    canvas.drawLine(const Offset(25, 46), const Offset(55, 46), line);
    canvas.drawLine(const Offset(25, 54), const Offset(55, 54), line);
    canvas.drawLine(const Offset(25, 62), const Offset(45, 62), line);
  }

  /// The pen's pivot; the page is cut off 11 pt in from the pen's axis, as on the Edit tab glyph.
  static const Offset _penPivot = Offset(66, 64);

  void _edit(Canvas canvas) {
    final turn = Matrix4.identity()
      ..translateByDouble(_penPivot.dx, _penPivot.dy, 0, 1)
      ..rotateZ(math.pi / 4);
    final beyond = (Path()..addRect(const Rect.fromLTRB(-11, -60, 69, 60))).transform(turn.storage);
    final outline = _page(15, 18, 67, 80, fold: 15, corner: 7);
    final page = Path.combine(PathOperation.difference, outline, beyond);
    canvas.drawPath(page, _brand(outline.getBounds()));
    canvas.drawPath(_fold(67, 18, 15), Paint()..color = brandGradient.first);

    canvas.save();
    canvas.translate(_penPivot.dx, _penPivot.dy);
    canvas.rotate(math.pi / 4);
    final pen = _brand(const Rect.fromLTRB(-6.5, -21, 6.5, 20));
    canvas.saveLayer(const Rect.fromLTRB(-7, -22, 7, -16), Paint()..color = const Color.fromRGBO(0, 0, 0, 0.75));
    canvas.drawRRect(_rrect(-6.5, -21, 13, 4.5, 2), pen);
    canvas.restore();
    canvas.drawRRect(_rrect(-6.5, -14, 13, 22, 2.4), pen);
    canvas.drawPath(
      Path()
        ..moveTo(-6.5, 10)
        ..lineTo(6.5, 10)
        ..lineTo(0, 20)
        ..close(),
      pen,
    );
    canvas.restore();

    canvas.drawPath(
      Path()
        ..moveTo(78, 14)
        ..lineTo(80.4, 19.6)
        ..lineTo(86, 22)
        ..lineTo(80.4, 24.4)
        ..lineTo(78, 30)
        ..lineTo(75.6, 24.4)
        ..lineTo(70, 22)
        ..lineTo(75.6, 19.6)
        ..close(),
      Paint()..color = brandGradient.first,
    );
  }

  @override
  bool shouldRepaint(DovoEmptyArtPainter oldDelegate) => oldDelegate.kind != kind;
}
