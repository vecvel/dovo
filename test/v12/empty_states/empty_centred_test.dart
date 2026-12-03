// The tabs' empty states sit in the true middle of the space left under the content above them
// (owner 2026-12-03): measured, the gap above equals the gap below.
import 'package:dovo_features/src/library/home/home_empty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<Rect> _place(WidgetTester tester, {required double above, required double bottomInset}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(size: const Size(400, 800), padding: EdgeInsets.only(bottom: bottomInset)),
      child: CustomScrollView(slivers: [
        SliverToBoxAdapter(child: SizedBox(height: above)),
        const SliverEmptyFill(
          gutter: EdgeInsets.symmetric(horizontal: 16),
          child: SizedBox(key: ValueKey('state'), width: 200, height: 180),
        ),
      ]),
    ),
  ));
  return tester.getRect(find.byKey(const ValueKey('state')));
}

void main() {
  for (final (above, inset) in const [(0.0, 0.0), (120.0, 0.0), (240.0, 34.0)]) {
    testWidgets('centred under $above pt of content with a $inset pt bottom inset', (tester) async {
      final r = await _place(tester, above: above, bottomInset: inset);
      final gapAbove = r.top - above;
      final gapBelow = (800 - inset) - r.bottom;
      expect(gapAbove, moreOrLessEquals(gapBelow, epsilon: 0.5));
      expect(r.center.dx, 200, reason: 'centred across too');
    });
  }

  testWidgets('a state taller than the space left scrolls instead of overflowing', (tester) async {
    final r = await _place(tester, above: 700, bottomInset: 0);
    expect(r.top, moreOrLessEquals(700, epsilon: 0.5));
    expect(tester.takeException(), isNull);
  });
}
