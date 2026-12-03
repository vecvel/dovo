// OWNER: FIX-A11Y
//
// FIX-KIT-1 (QA-08): DovoSegmentedControl segments are full-height tap targets (44 px on
// touch) and read their label once, while the control looks the same (3 px inset indicator).

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

void main() {
  for (final surface in surfaces) {
    testWidgets('segments fill the control height and read their label once [$surface]', (tester) async {
      final handle = tester.ensureSemantics();
      await pumpKit(
        tester,
        surface,
        Center(
          child: SizedBox(
            // Wide enough for segments (not the chip fallback) at text scale 1.35.
            width: 270,
            child: DovoSegmentedControl<int>(
              value: 0,
              onChanged: (_) {},
              options: const [
                DovoOption(value: 0, label: 'Fixed'),
                DovoOption(value: 1, label: 'Curve'),
              ],
            ),
          ),
        ),
      );
      expect(find.byType(DovoChoiceChip), findsNothing, reason: 'a segmented control, not chips');
      final control = tester.getRect(find.byType(DovoSegmentedControl<int>));
      final touch = surface.platform == TargetPlatform.android || surface.platform == TargetPlatform.iOS;
      expect(control.height, touch ? DovoSpacing.minTapTarget : 36.0);
      for (final label in ['Fixed', 'Curve']) {
        final node = find.semantics.byLabel(label).evaluate().single;
        final data = node.getSemanticsData();
        expect(data.label, label, reason: 'read once');
        expect(data.hasAction(SemanticsAction.tap), isTrue);
        final rect = node.rect;
        expect(rect.height, control.height, reason: '$label spans the control height');
      }
      // The chosen tab's underline: 2 px, 6 px above the bottom, as wide as its label and under it.
      final underline = tester.getRect(find.descendant(of: find.byType(DovoSegmentedControl<int>), matching: find.byType(AnimatedPositioned)));
      expect(underline.height, 2);
      expect(control.bottom - underline.bottom, 6);
      final chosen = tester.getRect(find.text('Fixed'));
      expect(underline.width, closeTo(chosen.width, 1));
      expect(underline.left, closeTo(chosen.left, 0.5));
      // Left-aligned: the first label starts at the control's left edge.
      expect(tester.getRect(find.text('Fixed')).left, closeTo(control.left, 0.5));
      expectNoErrors(tester);
      handle.dispose();
    });
  }

  testWidgets('a tap on the inset edge of a segment selects it', (tester) async {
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
    await tester.tapAt(Offset(control.right - 40, control.top + 1));
    await tester.pumpAndSettle();
    expect(value, 1);
  });
}
