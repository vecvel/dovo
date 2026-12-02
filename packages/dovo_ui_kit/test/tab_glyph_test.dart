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

  testWidgets('gradient shapes in one box: red when selected, grey when idle', (tester) async {
    const size = 96.0;
    bool isRed(List<int> p) => p[3] == 255 && p[0] > p[1] + 80 && p[0] > p[2] + 80;
    bool isGrey(List<int> p) => p[3] == 255 && (p[0] - p[1]).abs() < 6 && (p[1] - p[2]).abs() < 6 && p[0] < 230;
    bool isWhite(List<int> p) => p[3] == 255 && p.take(3).every((c) => c > 245);

    for (final kind in DovoTabGlyphKind.values) {
      for (final selected in const [true, false]) {
        final image = await _capture(tester, DovoTabGlyph(kind, selected: selected), size);
        final reason = '$kind selected: $selected';
        bool coloured(List<int> p) => selected ? isRed(p) : isGrey(p);
        // The body (left middle) is filled in the gradient; outside the shape is clear.
        final body = await _pixelAt(tester, image, const Offset(5.5, 14), size);
        expect(coloured(body), isTrue, reason: '$reason body $body');
        expect((await _pixelAt(tester, image, const Offset(1, 23), size))[3], 0, reason: reason);
        switch (kind) {
          case DovoTabGlyphKind.library:
            // Four tiles with a clear gap between them.
            for (final centre in const [Offset(7, 7.5), Offset(17, 7.5), Offset(7, 16.5), Offset(17, 16.5)]) {
              expect(coloured(await _pixelAt(tester, image, centre, size)), isTrue, reason: '$reason tile $centre');
            }
            expect((await _pixelAt(tester, image, const Offset(12, 7.5), size))[3], 0, reason: reason);
            expect((await _pixelAt(tester, image, const Offset(7, 12), size))[3], 0, reason: reason);
          case DovoTabGlyphKind.edit:
            // The pen (at its pivot) is filled; the gap before it is clear, and so is the page's
            // bottom right corner beyond it (nothing of the page shows past the pen).
            final pen = await _pixelAt(tester, image, DovoTabGlyphPainter.penPivot, size);
            expect(coloured(pen), isTrue, reason: '$reason pen $pen');
            expect((await _pixelAt(tester, image, const Offset(18.1, 14.7), size))[3], 0, reason: reason);
            expect((await _pixelAt(tester, image, const Offset(21.2, 20.2), size))[3], 0, reason: reason);
            // The pen's tip ends level with the page's bottom edge: nothing below the box.
            for (var x = 0.5; x < 24; x += 0.5) {
              expect((await _pixelAt(tester, image, Offset(x, 21.0), size))[3], 0, reason: '$reason below at $x');
            }
          case DovoTabGlyphKind.more:
            expect(isWhite(await _pixelAt(tester, image, const Offset(12, 12), size)), isTrue, reason: reason);
        }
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
