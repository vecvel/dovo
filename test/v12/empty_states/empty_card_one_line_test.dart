// The empty cards' messages stay on one line (owner 2026-12-02). The test font draws every glyph
// 1 em wide, so instead of measuring, the card caps the message at one line and each message keeps
// to [_budget] characters: about 230 pt at 15 pt in the system font, which fits the card on the
// smallest phone (320 pt wide: 256 pt inside the gutters and the card's padding).
import 'package:dovo_features/src/library/home/home_empty.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _budget = 32;

/// Messages shown outside [LibraryEmptyCard]'s own: the Photos tab's and the Editor tab's.
const _otherMessages = [
  'Import or show device photos.',
  'Photos you import show up here.',
  'Add photos to this album.',
  'Import photos and PDFs to edit.',
];

Text _message(WidgetTester tester) =>
    tester.widgetList<Text>(find.descendant(of: find.byType(DovoEmptyCard), matching: find.byType(Text))).elementAt(1);

void main() {
  testWidgets('every empty card message is one short line', (tester) async {
    final messages = [..._otherMessages];
    for (final kind in LibraryEmptyKind.values) {
      await tester.pumpWidget(ProviderScope(child: MaterialApp(home: Scaffold(body: LibraryEmptyCard(kind: kind)))));
      final text = _message(tester);
      expect((text.maxLines, text.softWrap, text.overflow), (1, false, TextOverflow.ellipsis), reason: '$kind');
      messages.add(text.data!);
    }
    for (final message in messages) {
      expect(message.length, lessThanOrEqualTo(_budget), reason: message);
    }
  });
}
