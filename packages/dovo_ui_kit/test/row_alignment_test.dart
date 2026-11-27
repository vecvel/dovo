import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

void main() {
  testWidgets('bare icons and texts line up in one-line and two-line rows', (tester) async {
    await pumpKit(
      tester,
      surfaces.first,
      const Column(children: [
        DovoListTile(leading: DovoIcon(DovoIcons.info, size: 20), title: 'One line'),
        DovoListTile(leading: DovoIcon(DovoIcons.info, size: 20), title: 'Two lines', subtitle: 'Subtitle'),
      ]),
    );
    final icons = find.byType(DovoIcon).evaluate().where((e) => (e.widget as DovoIcon).icon == DovoIcons.info).toList();
    expect(icons, hasLength(2));
    final iconX = icons.map((e) => tester.getTopLeft(find.byWidget(e.widget)).dx).toList();
    expect(iconX[0], iconX[1]);
    expect(tester.getTopLeft(find.text('One line')).dx, tester.getTopLeft(find.text('Two lines')).dx);
    expectNoErrors(tester);
  });
}
