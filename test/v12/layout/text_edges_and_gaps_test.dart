// Text outside cards starts where the section titles start (12 pt in on a page, on the content edge
// in a sheet), and two lines of text in a row sit 4 pt apart; bigger gaps are for controls and
// buttons (owner 2026-12-03).
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/more/tools/speed_consent_sheet.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';

Rect _rect(WidgetTester tester, Finder finder) => tester.getRect(finder.first);

void main() {
  const surface = TestSurface(Size(402, 874), 1, padding: EdgeInsets.only(top: 47, bottom: 34));

  testWidgets('About: the name, version and description line up with the section titles', (tester) async {
    useSurface(tester, surface);
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(env, DovoAboutScreen(onBack: () {}, onOpenPrivacy: () {}, onOpenTerms: () {})));
    await pumpFrames(tester);
    final legal = _rect(tester, find.text('Legal')).left;
    expect(_rect(tester, find.text('Dovo')).left, closeTo(legal, 0.5));
    expect(_rect(tester, find.textContaining('Version ')).left, closeTo(legal, 0.5));
    expect(_rect(tester, find.textContaining('One private home')).left, closeTo(legal, 0.5));
    await env.dispose();
  });

  testWidgets('Stream check: the intro lines up with the text inside the field below', (tester) async {
    useSurface(tester, surface);
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(env, DovoStreamCheckScreen(onBack: () {}, onOpenPlayer: () {})));
    await pumpFrames(tester);
    final field = _rect(tester, find.byType(DovoTextField));
    expect(_rect(tester, find.textContaining('Paste the address')).left, closeTo(field.left + DovoRowMetrics.inset, 0.5));
    await env.dispose();
  });

  testWidgets('speed test consent: the body and its "remembered" line sit 4 pt apart', (tester) async {
    useSurface(tester, surface);
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(env, Builder(
      builder: (context) => Center(
        child: DovoButton(label: 'Open', onPressed: () => showSpeedConsentSheet(context)),
      ),
    )));
    await pumpFrames(tester);
    await tester.tap(find.text('Open'));
    await pumpFrames(tester);
    final body = _rect(tester, find.text(SpeedConsentCopy.body));
    final remembered = _rect(tester, find.text(SpeedConsentCopy.remembered));
    expect(remembered.top - body.bottom, closeTo(DovoSpacing.xs, 0.5));
    await env.dispose();
  });
}
