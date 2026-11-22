import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

const _background = Color(0xFF000000);

/// The two tab glyphs, selected (primaryLight) and idle (tabIdle), at the tab bar's 22 pt.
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
                  for (final color in const [DanaviewColors.primaryLight, DanaviewColors.tabIdle])
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final kind in DanaviewTabGlyphKind.values)
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: DanaviewTabGlyph(kind, size: 22, color: color),
                          ),
                        // A large copy to check the shapes.
                        for (final kind in DanaviewTabGlyphKind.values)
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: DanaviewTabGlyph(kind, size: 72, color: color),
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

Future<int> _alphaAt(WidgetTester tester, ui.Image image, Offset grid, double size) async {
  final data = (await tester.runAsync(() => image.toByteData()))!;
  final x = (grid.dx * size / 24).floor();
  final y = (grid.dy * size / 24).floor();
  return data.getUint8((y * image.width + x) * 4 + 3);
}

void main() {
  testWidgets('the named constructors pick the kind', (tester) async {
    expect(const DanaviewTabGlyph.library().kind, DanaviewTabGlyphKind.library);
    expect(const DanaviewTabGlyph.edit().kind, DanaviewTabGlyphKind.edit);
  });

  testWidgets('sizes like an Icon and takes the IconTheme colour and size', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: IconTheme(
          data: IconThemeData(size: 20, color: DanaviewColors.tabIdle),
          child: DanaviewTabGlyph.edit(),
        ),
      ),
    ));
    expect(tester.getSize(find.byType(DanaviewTabGlyph)), const Size(20, 20));
    final painter = tester
        .widget<CustomPaint>(
          find.descendant(of: find.byType(DanaviewTabGlyph), matching: find.byType(CustomPaint)),
        )
        .painter! as DanaviewTabGlyphPainter;
    expect(painter.color, DanaviewColors.tabIdle);
  });

  testWidgets('is decorative unless labelled', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: DanaviewTabGlyph.library(size: 22)),
    ));
    expect(find.bySemanticsLabel('Library'), findsNothing);
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: DanaviewTabGlyph.library(size: 22, semanticLabel: 'Library')),
    ));
    expect(find.bySemanticsLabel('Library'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('the fold and the mark are filled and the gap around the mark is cut out', (tester) async {
    const size = 96.0;
    final library = await _capture(tester, const DanaviewTabGlyph.library(color: DanaviewColors.primaryLight), size);
    // Inside the fold, inside the play triangle, the page stroke on the left; nothing at the centre.
    expect(await _alphaAt(tester, library, const Offset(15, 6), size), 255);
    expect(await _alphaAt(tester, library, const Offset(16, 17.6), size), 255);
    expect(await _alphaAt(tester, library, const Offset(5, 12), size), greaterThan(200));
    expect(await _alphaAt(tester, library, const Offset(10, 12), size), 0);
    // The edge's stroke would reach 18.5,11.4 with its round cap; the gap around the triangle is clear.
    expect(await _alphaAt(tester, library, const Offset(12.6, 21), size), 0);

    final edit = await _capture(tester, const DanaviewTabGlyph.edit(color: DanaviewColors.primaryLight), size);
    expect(await _alphaAt(tester, edit, const Offset(15, 6), size), 255);
    // The pencil's centre and its tip (rotated 45° about 17.5,17.5) are filled.
    expect(await _alphaAt(tester, edit, const Offset(17.5, 17.5), size), 255);
    expect(await _alphaAt(tester, edit, const Offset(14.4, 20.4), size), 255);
    expect(await _alphaAt(tester, edit, const Offset(10, 12), size), 0);
    library.dispose();
    edit.dispose();
  });

  testWidgets('selected and idle glyphs (golden)', (tester) async {
    tester.view.physicalSize = const Size(400, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_sheet());
    await expectLater(find.byKey(const ValueKey('sheet')), matchesGoldenFile('goldens/tab_glyphs.png'));
  });
}
