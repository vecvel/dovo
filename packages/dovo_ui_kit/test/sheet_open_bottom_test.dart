// A sheet's hairline runs over its top and down its sides, never along its bottom: the bottom
// always meets the screen edge or the keyboard, where the line would show across the keyboard.
import 'dart:ui' as ui;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _red = Color(0xFFFF0000);

/// The alpha of each pixel of [box] at [y] (x in the middle).
Future<int> _alphaAt(WidgetTester tester, GlobalKey box, int x, int y) async {
  final image = await tester.runAsync(() => (box.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage());
  final bytes = (await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
  final alpha = bytes.getUint8((y * image!.width + x) * 4 + 3);
  image.dispose();
  return alpha;
}

void main() {
  testWidgets('DovoOpenBottomDecoration paints the top and sides of its border, not the bottom', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(Center(
      child: RepaintBoundary(
        key: key,
        child: const SizedBox(
          width: 40,
          height: 40,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: DovoOpenBottomDecoration(BoxDecoration(border: Border.fromBorderSide(BorderSide(color: _red, width: 2))), lineWidth: 2),
          ),
        ),
      ),
    ));
    expect(await _alphaAt(tester, key, 20, 0), 255, reason: 'top line');
    expect(await _alphaAt(tester, key, 0, 20), 255, reason: 'left line');
    expect(await _alphaAt(tester, key, 39, 20), 255, reason: 'right line');
    expect(await _alphaAt(tester, key, 20, 39), 0, reason: 'no bottom line');
    expect(await _alphaAt(tester, key, 20, 38), 0, reason: 'no bottom line');
  });

  testWidgets('with the keyboard up the sheet sits on it and its edge has no bottom line', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.reset);
    late BuildContext host;
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      home: Builder(builder: (context) {
        host = context;
        return const SizedBox.expand();
      }),
    ));
    showDovoSheet<void>(host, title: 'Language', builder: (_) => const DovoSearchField(onChanged: _ignore));
    await tester.pumpAndSettle();

    final edge = find.byKey(const ValueKey('dovo-sheet-edge'));
    final decoration = tester.widget<DecoratedBox>(edge).decoration;
    expect(decoration, isA<DovoOpenBottomDecoration>());
    final border = ((decoration as DovoOpenBottomDecoration).edge as ShapeDecoration).shape as DovoDepthBorder;
    expect(border.side, DovoBorders.hairline);
    expect(decoration.lineWidth, DovoBorders.hairline.width, reason: 'exactly the hairline is left out');
    expect(tester.getRect(edge).bottom, closeTo(874 - 300, 0.5), reason: 'the bottom edge rests on the keyboard');
  });
}

void _ignore(String _) {}
