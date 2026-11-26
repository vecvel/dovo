// OWNER: HOM-06
//
// BUILD_PLAN HOM-06 acceptance: the hub sections of the `Home` tab (P-1 Now Playing card, P-2
// Continue watching header, cards collapsed and expanded, Show all / Show less, and P-3 the quick
// actions of the empty Home's empty state) match their goldens at three widths. The Continue
// watching cards take the Videos tab's size and show no play disc (owner 2026-11-23).
//
// The Home gets a stand-in Documents section so the grouped-lists column exists and the hub keeps
// its column width at 1280 px. The goldens in goldens/ are written with:
//   flutter test test/v12/preservation/hub/hub_golden_test.dart --update-goldens
// and then the whole file must pass without --update-goldens.

import 'dart:io';

import 'package:dovo_features/dovo_features.dart' show HomeTabSlots;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';
import 'hub_support.dart';

const _widths = [320.0, 402.0, 1280.0];

TestSurface _surface(double width) => TestSurface(Size(width, 2400), 1.0, padding: const EdgeInsets.only(top: 20));

/// The hub sections in capture order, each with its golden name.
Map<String, Finder> _sections({required bool expanded}) => expanded
    ? {'continue_watching_expanded': continueWatchingRows, 'show_less': showAllButton}
    : {
        'now_playing': nowPlayingCard,
        'continue_watching_header': continueWatchingHeader,
        'continue_watching_rows': continueWatchingRows,
        'show_all': showAllButton,
      };

/// The stand-in Documents section (the grouped-lists column's content).
final HomeTabSlots _slots = HomeTabSlots(documentsOverview: (_) => const SizedBox(key: ValueKey('documents-probe'), height: 120));

void main() {
  late Directory tree;

  setUpAll(() => tree = createHubTree());
  tearDownAll(() => tree.deleteSync(recursive: true));

  for (final width in _widths) {
    final w = width.toInt();

    testWidgets('the hub sections match their goldens at $w px', (tester) async {
      final env = await pumpHub(tester, tree: tree, surface: _surface(width), tabSlots: _slots);
      await startPlaying(tester, hubStream);
      for (final expanded in [false, true]) {
        if (expanded) {
          await tester.tap(find.text('Show all 10'));
          await pumpFrames(tester);
        }
        for (final MapEntry(key: name, value: finder) in _sections(expanded: expanded).entries) {
          expect(finder, findsOneWidget, reason: name);
          await expectLater(finder, matchesGoldenFile('goldens/${name}_$w.png'));
        }
      }
      expect(tester.takeException(), isNull);
      await finishHome(tester, env);
    });

    testWidgets('the empty Home\'s quick actions match their golden at $w px', (tester) async {
      final env = await pumpHub(tester, tree: tree, surface: _surface(width), seed: false);
      expect(homeEmptyState, findsOneWidget);
      expect(find.descendant(of: homeEmptyState, matching: quickActions), findsOneWidget);
      await expectLater(homeEmptyState, matchesGoldenFile('goldens/empty_state_$w.png'));
      expect(tester.takeException(), isNull);
      await finishHome(tester, env);
    });
  }
}
