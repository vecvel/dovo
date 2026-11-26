// Rows keep their 12 pt inset around the leading picture whatever its size (owner 2026-11-27): a
// tall picture (a signature, a thumbnail) grows the row instead of squeezing the inset, in a
// grouped card and outside one, for every row of a list.

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

void main() {
  for (final height in [28.0, 40.0, 56.0, 72.0]) {
    testWidgets('a ${height.toInt()} pt picture sits 12 pt from the card on every row', (tester) async {
      await pumpKit(
        tester,
        surfaces.first,
        SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: DovoGroupedList(
            children: [
              for (var i = 0; i < 4; i++)
                DovoListTile(
                  key: ValueKey('row-$i'),
                  title: 'Row $i',
                  subtitle: i.isEven ? 'With a second line' : null,
                  leading: SizedBox(key: ValueKey('pic-$i'), width: height * 2, height: height),
                ),
            ],
          ),
        ),
      );
      final card = tester.getRect(find.byType(DovoGroupedList));
      for (var i = 0; i < 4; i++) {
        final row = tester.getRect(find.byKey(ValueKey('row-$i')));
        final pic = tester.getRect(find.byKey(ValueKey('pic-$i')));
        expect(pic.top - row.top, greaterThanOrEqualTo(12 - 0.5), reason: 'row $i top');
        expect(row.bottom - pic.bottom, greaterThanOrEqualTo(12 - 0.5), reason: 'row $i bottom');
        expect(pic.left - card.left, closeTo(12, 0.5), reason: 'row $i start');
      }
      expectNoErrors(tester);
    });
  }
}
