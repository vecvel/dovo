// OWNER: FIX-A11Y
//
// DovoSegmentedControl is a row of pills (owner 2026-12-05): DovoChoiceChips in a DovoChipGroup,
// the chosen one filled brand red, the others grey capsules. Each pill is a 44 pt target on touch,
// reads its label once with its selected state, and works from the keyboard; a row too wide for
// its space scrolls sideways and shows the chosen pill.

import 'dart:ui' show Tristate;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'test_utils.dart';

/// The fill of the pill labelled [label].
Color? _fill(WidgetTester tester, String label) {
  final chip = find.widgetWithText(DovoChoiceChip, label);
  final box = tester.widget<AnimatedContainer>(find.descendant(of: chip, matching: find.byType(AnimatedContainer)).first);
  return (box.decoration! as ShapeDecoration).color;
}

void main() {
  for (final surface in surfaces) {
    testWidgets('pills: the chosen one red, 44 pt targets on touch, each label read once [$surface]', (tester) async {
      final handle = tester.ensureSemantics();
      var value = 0;
      await pumpKit(
        tester,
        surface,
        Center(
          child: SizedBox(
            width: 270,
            child: StatefulBuilder(
              builder: (context, setState) => DovoSegmentedControl<int>(
                value: value,
                onChanged: (v) => setState(() => value = v),
                options: const [
                  DovoOption(value: 0, label: 'Fixed'),
                  DovoOption(value: 1, label: 'Curve', icon: Icons.star),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.byType(DovoChipGroup), findsOneWidget, reason: 'one implementation: the chip row');
      expect(find.byType(DovoChoiceChip), findsNWidgets(2));
      expect(find.byIcon(Icons.star), findsOneWidget, reason: 'an option keeps its icon');
      expect(_fill(tester, 'Fixed'), DovoColors.primary);
      expect(_fill(tester, 'Curve'), DovoColors.surfaceElevated);

      final touch = surface.platform == TargetPlatform.android || surface.platform == TargetPlatform.iOS;
      for (final label in ['Fixed', 'Curve']) {
        final node = find.semantics.byLabel(label).evaluate().single;
        final data = node.getSemanticsData();
        expect(data.label, label, reason: 'read once');
        expect(data.hasAction(SemanticsAction.tap), isTrue);
        expect(data.flagsCollection.isSelected == Tristate.isTrue, label == 'Fixed');
        if (touch) expect(node.rect.height, greaterThanOrEqualTo(DovoSpacing.minTapTarget));
      }

      await tester.tap(find.text('Curve'));
      await tester.pumpAndSettle();
      expect(value, 1);
      expect(_fill(tester, 'Curve'), DovoColors.primary);
      expect(_fill(tester, 'Fixed'), DovoColors.surfaceElevated);
      expectNoErrors(tester);
      handle.dispose();
    });
  }

  testWidgets('a tap at the top edge of a pill\'s 44 pt target selects it', (tester) async {
    var value = 0;
    await pumpKit(
      tester,
      surfaces.first,
      Center(
        child: SizedBox(
          width: 260,
          child: StatefulBuilder(
            builder: (context, setState) => DovoSegmentedControl<int>(
              value: value,
              onChanged: (v) => setState(() => value = v),
              options: const [
                DovoOption(value: 0, label: 'Constant'),
                DovoOption(value: 1, label: 'Curve'),
              ],
            ),
          ),
        ),
      ),
    );
    final control = tester.getRect(find.byType(DovoSegmentedControl<int>));
    expect(control.height, DovoSpacing.minTapTarget);
    final pill = tester.getRect(find.widgetWithText(DovoChoiceChip, 'Curve'));
    await tester.tapAt(Offset(pill.center.dx, control.top + 1));
    await tester.pumpAndSettle();
    expect(value, 1);
  });

  testWidgets('a row too wide scrolls sideways and shows the chosen pill', (tester) async {
    var value = 7;
    late StateSetter set;
    await pumpKit(
      tester,
      surfaces.first,
      Padding(
        padding: const EdgeInsets.all(16),
        child: StatefulBuilder(builder: (context, setState) {
          set = setState;
          return DovoSegmentedControl<int>(
            value: value,
            onChanged: (v) => setState(() => value = v),
            options: [for (var i = 0; i < 8; i++) DovoOption(value: i, label: 'Option $i')],
          );
        }),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.descendant(of: find.byType(DovoSegmentedControl<int>), matching: find.byType(SingleChildScrollView));
    expect(tester.widget<SingleChildScrollView>(row).scrollDirection, Axis.horizontal);
    expect(find.byType(DovoScrollEdgeFade), findsOneWidget, reason: 'the shared edge fade');
    final view = tester.getRect(row);
    final last = tester.getRect(find.widgetWithText(DovoChoiceChip, 'Option 7'));
    expect(last.right, lessThanOrEqualTo(view.right + 0.5), reason: 'the chosen pill starts in view');
    expect(tester.getRect(find.widgetWithText(DovoChoiceChip, 'Option 0')).left, lessThan(view.left), reason: 'scrolled');

    set(() => value = 0);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.widgetWithText(DovoChoiceChip, 'Option 0')).left, greaterThanOrEqualTo(view.left - 0.5),
        reason: 'choosing another value reveals it');
    expectNoErrors(tester);
  });

  testWidgets('disabled: pills dim and ignore taps; a disabled option alone dims too', (tester) async {
    final handle = tester.ensureSemantics();
    final changes = <int>[];
    Future<void> pump({required bool enabled}) => pumpKit(
          tester,
          surfaces.first,
          Center(
            child: SizedBox(
              width: 260,
              child: DovoSegmentedControl<int>(
                value: 0,
                enabled: enabled,
                onChanged: changes.add,
                options: const [
                  DovoOption(value: 0, label: 'One'),
                  DovoOption(value: 1, label: 'Two'),
                  DovoOption(value: 2, label: 'Three', enabled: false),
                ],
              ),
            ),
          ),
        );
    await pump(enabled: false);
    await tester.tap(find.text('Two'), warnIfMissed: false);
    expect(changes, isEmpty);
    expect(find.semantics.byLabel('Two').evaluate().single.getSemanticsData().flagsCollection.isEnabled, Tristate.isFalse);

    await pump(enabled: true);
    await tester.tap(find.text('Three'), warnIfMissed: false);
    expect(changes, isEmpty, reason: 'the disabled option');
    await tester.tap(find.text('Two'));
    expect(changes, [1]);
    handle.dispose();
  });

  testWidgets('keyboard: Tab focuses a pill and Enter chooses it', (tester) async {
    final changes = <int>[];
    await pumpKit(
      tester,
      surfaces[2],
      Center(
        child: SizedBox(
          width: 400,
          child: DovoSegmentedControl<int>(
            value: 0,
            onChanged: changes.add,
            options: const [DovoOption(value: 0, label: 'One'), DovoOption(value: 1, label: 'Two')],
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(changes, [1]);
  });
}
