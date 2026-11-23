import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_utils.dart';

void main() {
  test('controlHeight is the fields\' minimum and the tap target', () {
    expect(DovoSpacing.controlHeight, 44);
    expect(DovoSpacing.controlHeight, DovoSpacing.minTapTarget);
  });

  for (final surface in const [
    Surface('touch 1.0x', Size(800, 500), 1.0, TargetPlatform.android),
    Surface('desktop 1.0x', Size(1200, 800), 1.0, TargetPlatform.macOS),
  ]) {
    testWidgets('field + field button + dropdown + icon button line up ($surface)', (tester) async {
      await pumpKit(
        tester,
        surface,
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Expanded(key: ValueKey('text'), child: DovoTextField(hint: 'Name')),
              const SizedBox(width: DovoSpacing.md),
              Expanded(key: const ValueKey('search'), child: DovoSearchField(onChanged: (_) {})),
              const SizedBox(width: DovoSpacing.md),
              DovoButton.primary(
                key: const ValueKey('button'),
                label: 'Import',
                size: DovoButtonSize.field,
                onPressed: () {},
              ),
              const SizedBox(width: DovoSpacing.md),
              DovoDropdown<int>(
                key: const ValueKey('dropdown'),
                value: 0,
                field: true,
                options: const [DovoOption(value: 0, label: 'A')],
                onChanged: (_) {},
              ),
              const SizedBox(width: DovoSpacing.md),
              DovoIconButton(
                key: const ValueKey('icon'),
                icon: Icons.add_rounded,
                size: DovoSpacing.controlHeight,
                variant: DovoIconButtonVariant.filled,
                onPressed: () {},
              ),
            ],
          ),
        ),
      );
      final keys = ['text', 'search', 'button', 'dropdown', 'icon'];
      expectEqualRowHeights(tester, [for (final k in keys) find.byKey(ValueKey(k))], height: DovoSpacing.controlHeight);

      ShapeBorder shape(String k) => (controlFrameWidget(tester, find.byKey(ValueKey(k))).decoration! as ShapeDecoration).shape;
      BorderRadiusGeometry radius(String k) => (shape(k) as RoundedSuperellipseBorder).borderRadius;
      for (final k in ['search', 'button', 'dropdown']) {
        expect(radius(k), radius('text'), reason: '$k radius');
      }
      expect(radius('text'), DovoRadius.controlAll);
      expect(shape('icon'), isA<CircleBorder>());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the existing sm, md and lg button sizes are unchanged', (tester) async {
    await pumpKit(
      tester,
      surfaces[2],
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final s in DovoButtonSize.values)
            DovoButton(key: ValueKey(s), label: s.name, size: s, onPressed: () {}),
        ],
      ),
    );
    double h(DovoButtonSize s) => tester.getRect(find.descendant(
          of: find.byKey(ValueKey(s)),
          matching: find.byWidgetPredicate((w) => w is AnimatedContainer && w.decoration != null),
        )).height;
    expect(h(DovoButtonSize.sm), 32);
    expect(h(DovoButtonSize.md), 40);
    expect(h(DovoButtonSize.lg), 48);
    expect(h(DovoButtonSize.field), DovoSpacing.controlHeight);
  });
}
