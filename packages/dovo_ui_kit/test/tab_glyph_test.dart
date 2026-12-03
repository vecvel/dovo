import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

const _background = Color(0xFF000000);

/// The three tab glyphs, selected and idle, at the tab bar's 24 pt and large.
Widget _sheet() => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: RepaintBoundary(
          key: const ValueKey('sheet'),
          child: ColoredBox(
            color: _background,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final selected in const [true, false])
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final kind in DovoTabGlyphKind.values)
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: DovoTabGlyph(kind, size: 24, selected: selected),
                          ),
                        // A large copy to check the shapes.
                        for (final kind in DovoTabGlyphKind.values)
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: DovoTabGlyph(kind, size: 72, selected: selected),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

Future<ui.Image> _capture(WidgetTester tester, Widget child, double size) async {
  final key = GlobalKey();
  await tester.pumpWidget(Directionality(
    textDirection: TextDirection.ltr,
    child: Center(child: RepaintBoundary(key: key, child: SizedBox.square(dimension: size, child: child))),
  ));
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  return (await tester.runAsync(() => boundary.toImage()))!;
}

/// The RGBA pixel under [grid] (a point on the 24 pt grid).
Future<List<int>> _pixelAt(WidgetTester tester, ui.Image image, Offset grid, double size) async {
  final data = (await tester.runAsync(() => image.toByteData()))!;
  final x = (grid.dx * size / 24).floor();
  final y = (grid.dy * size / 24).floor();
  final i = (y * image.width + x) * 4;
  return [for (var c = 0; c < 4; c++) data.getUint8(i + c)];
}

void main() {
  testWidgets('the named constructors pick the kind', (tester) async {
    expect(const DovoTabGlyph.library().kind, DovoTabGlyphKind.library);
    expect(const DovoTabGlyph.edit().kind, DovoTabGlyphKind.edit);
    expect(const DovoTabGlyph.more().kind, DovoTabGlyphKind.more);
  });

  testWidgets('sizes like an Icon from the IconTheme and passes selected to the painter', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: IconTheme(data: IconThemeData(size: 20), child: DovoTabGlyph.edit(selected: true)),
      ),
    ));
    expect(tester.getSize(find.byType(DovoTabGlyph)), const Size(20, 20));
    final painter = tester
        .widget<CustomPaint>(
          find.descendant(of: find.byType(DovoTabGlyph), matching: find.byType(CustomPaint)),
        )
        .painter! as DovoTabGlyphPainter;
    expect((painter.kind, painter.selected), (DovoTabGlyphKind.edit, true));
  });

  testWidgets('is decorative unless labelled', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: DovoTabGlyph.library(size: 22)),
    ));
    expect(find.bySemanticsLabel('Library'), findsNothing);
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: DovoTabGlyph.library(size: 22, semanticLabel: 'Library')),
    ));
    expect(find.bySemanticsLabel('Library'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('solid shapes in both states: white when selected, grey when idle', (tester) async {
    const size = 96.0;
    bool isWhite(List<int> p) => p[3] == 255 && p.take(3).every((c) => c > 245);
    bool isGrey(List<int> p) => p[3] == 255 && (p[0] - 138).abs() < 6 && p[0] == p[1] && p[1] == p[2];
    bool clear(List<int> p) => p[3] == 0;

    for (final selected in const [true, false]) {
      bool ink(List<int> p) => selected ? isWhite(p) : isGrey(p);
      Future<List<int>> at(ui.Image image, Offset grid) => _pixelAt(tester, image, grid, size);
      final reason = 'selected: $selected';

      final library = await _capture(tester, DovoTabGlyph.library(selected: selected), size);
      for (final point in const [Offset(7.4, 7.4), Offset(7.4, 16.6), Offset(16.8, 12)]) {
        expect(ink(await at(library, point)), isTrue, reason: 'tile at $point, $reason');
      }
      expect(clear(await at(library, const Offset(7.4, 12))), isTrue, reason: 'between the squares');
      expect(clear(await at(library, const Offset(12.25, 12))), isTrue, reason: 'between the squares and the tall tile');

      final edit = await _capture(tester, DovoTabGlyph.edit(selected: selected), size);
      expect(ink(await at(edit, const Offset(7, 11))), isTrue, reason: 'the page is solid, $reason');
      expect(ink(await at(edit, DovoTabGlyphPainter.penPivot)), isTrue, reason: 'the pen is solid, $reason');
      expect(clear(await at(edit, const Offset(17.5, 13.8))), isTrue, reason: 'the gap before the pen');
      expect(clear(await at(edit, const Offset(21.2, 20.2))), isTrue, reason: 'nothing past the pen');

      final more = await _capture(tester, DovoTabGlyph.more(selected: selected), size);
      expect(ink(await at(more, const Offset(12, 12))), isTrue, reason: 'dot, $reason');
      expect(clear(await at(more, const Offset(8.5, 12))), isTrue, reason: 'between the dots');
      for (final image in [library, edit, more]) {
        image.dispose();
      }
    }
  });

  testWidgets('selected and idle glyphs (golden)', (tester) async {
    tester.view.physicalSize = const Size(400, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_sheet());
    await expectLater(find.byKey(const ValueKey('sheet')), matchesGoldenFile('goldens/tab_glyphs.png'));
  });
}
