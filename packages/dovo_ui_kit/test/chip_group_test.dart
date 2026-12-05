// Chip rows stay on one line and scroll sideways (owner 2026-12-05): over the content's side
// padding to the panel's edges, the first chip on the content's edge and the selected one in view.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Future<void> pump(WidgetTester tester, String selected) async {
    tester.view.physicalSize = const Size(400, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      home: Scaffold(
        body: DovoStripBleed(
          padding: 20,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Align(
              alignment: Alignment.topLeft,
              child: DovoChipGroup(children: [
                for (var i = 0; i < 9; i++)
                  DovoChoiceChip(key: ValueKey('c$i'), label: 'Option $i', selected: 'c$i' == selected, onTap: () {}),
              ]),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('chips stay on one line, start on the content edge and scroll to the screen edges', (tester) async {
    await pump(tester, 'c0');
    final first = tester.getRect(find.byKey(const ValueKey('c0')));
    final last = tester.getRect(find.byKey(const ValueKey('c8')));
    expect(last.center.dy, first.center.dy, reason: 'one line, never wrapped');
    expect(first.left, closeTo(20, 1), reason: 'the first chip on the content edge');
    final view = tester.getRect(find.byType(SingleChildScrollView));
    expect((view.left, view.right), (0, 400), reason: 'the row reaches the screen edges');
    expect(last.left, greaterThan(400), reason: 'the rest waits past the edge');
    expect(find.byType(ShaderMask), findsOneWidget, reason: 'the edge fades where more chips wait');
  });

  testWidgets('the selected chip scrolls into view inside the content edges', (tester) async {
    await pump(tester, 'c7');
    final chip = tester.getRect(find.byKey(const ValueKey('c7')));
    expect(chip.left, greaterThanOrEqualTo(20 - 0.5));
    expect(chip.right, lessThanOrEqualTo(380 + 0.5));
  });
}
