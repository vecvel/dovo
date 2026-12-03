import 'package:material_ui/material_ui.dart';
import 'dart:ui' show Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

enum _Section { light, color, detail }

Widget _tabs(_Section value, ValueChanged<_Section> onChanged, {bool enabled = true}) => Padding(
      padding: const EdgeInsets.all(16),
      child: DovoTabs<_Section>(
        semanticLabel: 'Sections',
        value: value,
        enabled: enabled,
        onChanged: onChanged,
        options: const [
          DovoOption(value: _Section.light, label: 'Light'),
          DovoOption(value: _Section.color, label: 'Color'),
          DovoOption(value: _Section.detail, label: 'Detail'),
        ],
      ),
    );

/// The coloured line under [label], or null when it is transparent.
Color? _line(WidgetTester tester, String label) {
  final tab = find.ancestor(of: find.text(label), matching: find.byType(Stack)).first;
  final box = tester.widget<AnimatedContainer>(find.descendant(of: tab, matching: find.byType(AnimatedContainer)));
  final color = (box.decoration! as BoxDecoration).color!;
  return color.a == 0 ? null : color;
}

void main() {
  for (final surface in surfaces) {
    testWidgets('the selected tab is primary text over a red line; a tap picks another [$surface]', (tester) async {
      var value = _Section.light;
      await pumpKit(tester, surface, StatefulBuilder(builder: (context, setState) => _tabs(value, (v) => setState(() => value = v))));
      expect(_line(tester, 'Light'), DovoColors.primary);
      expect(_line(tester, 'Color'), isNull);
      expect(tester.widget<DefaultTextStyle>(find.ancestor(of: find.text('Light'), matching: find.byType(DefaultTextStyle)).first).style.color,
          DovoColors.textPrimary);
      expect(tester.widget<DefaultTextStyle>(find.ancestor(of: find.text('Color'), matching: find.byType(DefaultTextStyle)).first).style.color,
          DovoColors.textSecondary);
      // At large text the labels run past a narrow screen and the row scrolls sideways.
      await tester.drag(find.byType(DovoTabs<_Section>), const Offset(-400, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Detail'));
      await tester.pumpAndSettle();
      expect(value, _Section.detail);
      expect(_line(tester, 'Detail'), DovoColors.primary);
      expect(_line(tester, 'Light'), isNull);
      expect(tester.getSize(find.byType(DovoTabs<_Section>)).height,
          (surface.platform == TargetPlatform.iOS || surface.platform == TargetPlatform.android ? DovoSpacing.minTapTarget : 36) + DovoBorders.hairline.width,
          reason: 'the tap row plus the line under it');
      expectNoErrors(tester);
    });
  }

  testWidgets('tabs start at the content edge and read as selected buttons in a named group', (tester) async {
    final handle = tester.ensureSemantics();
    await pumpKit(tester, surfaces.first, _tabs(_Section.color, (_) {}));
    expect(tester.getTopLeft(find.byType(DovoTabs<_Section>)).dx, 16);
    expect(tester.getTopLeft(find.text('Light')).dx, 16);
    expect(find.bySemanticsLabel('Sections'), findsOneWidget);
    expect(tester.getSemantics(find.bySemanticsLabel('Color')).getSemanticsData().flagsCollection.isSelected, Tristate.isTrue);
    handle.dispose();
  });

  testWidgets('disabled tabs ignore taps', (tester) async {
    var taps = 0;
    await pumpKit(tester, surfaces.first, _tabs(_Section.light, (_) => taps++, enabled: false));
    await tester.tap(find.text('Color'), warnIfMissed: false);
    await tester.pump();
    expect(taps, 0);
  });

  testWidgets('a selected tab past a narrow screen scrolls into view, and only the tab row moves', (tester) async {
    await pumpKit(
      tester,
      surfaces[1],
      SingleChildScrollView(child: Column(children: [const SizedBox(height: 40), _tabs(_Section.detail, (_) {}), const SizedBox(height: 900)])),
    );
    await tester.pumpAndSettle();
    final detail = tester.getRect(find.text('Detail'));
    expect(detail.right, lessThanOrEqualTo(280), reason: 'the selected label is on screen');
    expect(tester.getTopLeft(find.byType(DovoTabs<_Section>)).dy, 56, reason: 'the page did not scroll');
  });
}
