// On a phone in landscape a bottom sheet is centred and at most 560 pt wide, so it never runs under
// the Dynamic Island or the notch, even where a full-screen page removed the safe-area padding
// (owner 2026-11-23). Portrait phones keep the full-width sheet.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<Rect> _sheetRect(WidgetTester tester, Size size, {EdgeInsets padding = EdgeInsets.zero}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(padding: padding, viewPadding: padding),
        child: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => showDovoSheet<void>(context, title: 'Options', builder: (_) => const SizedBox(height: 80, child: Text('Body'))),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return tester.getRect(find.ancestor(of: find.text('Body'), matching: find.byType(DecoratedBox)).last);
}

void main() {
  testWidgets('landscape phone: centred, at most 560 pt, clear of a 62 pt island inset', (tester) async {
    final r = await _sheetRect(tester, const Size(874, 402), padding: const EdgeInsets.only(left: 62, right: 62));
    expect(r.width, lessThanOrEqualTo(landscapePhoneMaxWidth));
    expect(r.left, greaterThanOrEqualTo(62));
    expect(874 - r.right, greaterThanOrEqualTo(62));
    expect((r.left - (874 - r.right)).abs(), lessThan(1), reason: 'centred');
  });

  testWidgets('landscape phone with the padding removed (full-screen player): still clear', (tester) async {
    final r = await _sheetRect(tester, const Size(874, 402));
    expect(r.width, lessThanOrEqualTo(landscapePhoneMaxWidth));
    expect(r.left, greaterThan(62));
  });

  testWidgets('portrait phone: full width as before', (tester) async {
    final r = await _sheetRect(tester, const Size(402, 874));
    expect(r.width, 402);
  });
}
