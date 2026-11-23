// One page rhythm on every screen (owner 2026-11-23): 16 pt under the top bar's line and at the
// sides, 20 pt between sections, 8 pt from a section title to its content, 10 pt between cards.
// The values live in the kit and its few page helpers, never per screen; this pins them so no
// screen drifts.
import 'package:dovo_features/src/library/home/home_grid.dart' show homeCardGridGap;
import 'package:dovo_features/src/library/home/home_media_card.dart' show homeMediaCardGap;
import 'package:dovo_features/src/library/home/home_tab_host.dart' show homeTabTopInset;
import 'package:dovo_features/src/library/library_widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('the rhythm tokens', () {
    expect(DovoSpacing.page, 16);
    expect(DovoSpacing.section, 20);
    expect(DovoSpacing.page, DovoSpacing.lg, reason: 'the side margin');
  });

  test('every page starts the same distance under its top bar', () {
    expect(homeTabTopInset, DovoSpacing.page, reason: 'the Home tabs');
    expect(dovoInnerTopInset, DovoSpacing.page, reason: 'every inner screen');
  });

  test('every section header opens with the section gap and sits 8 pt above its content', () {
    final large = const DovoSectionHeader.large('Title').padding.resolve(TextDirection.ltr);
    expect(large.top, DovoSpacing.section);
    expect(large.bottom, DovoSpacing.sm);
    final plain = const DovoSectionHeader('Title', large: true).padding.resolve(TextDirection.ltr);
    expect(plain.top, DovoSpacing.section);
    expect(const DovoLibrarySectionHeader('Title').topSpacing, isNull, reason: 'no per-screen value');
  });

  test('cards and grid tiles sit 10 pt apart everywhere', () {
    expect(homeCardGridGap, 10);
    expect(homeMediaCardGap, homeCardGridGap);
  });

  testWidgets('a library section header lays out with the section gap', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Align(alignment: Alignment.topLeft, child: DovoLibrarySectionHeader('Title', prominent: true)),
    ));
    final header = tester.widget<DovoSectionHeader>(find.byType(DovoSectionHeader));
    expect(header.padding.resolve(TextDirection.ltr).top, DovoSpacing.section);
  });
}
