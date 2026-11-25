// The Editor hub's search (lib/edit_hub/edit_hub_screen.dart, lib/wiring/edit_hub_wiring.dart):
//
// * the field sits under the title exactly where Library's search field sits, at its height, and
//   the hub's first section starts 16 pt below it;
// * typing filters projects by name, tools by label and keyword, recent edits by file name;
// * a query that matches nothing shows "No matches"; clearing or Cancel brings the hub back.

// The root package reaches the library through dovo_features in its fixtures.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:io';

import 'package:dovo/edit_hub/edit_hub_screen.dart';
import 'package:dovo/wiring/edit_hub_wiring.dart';
import 'package:dovo_features/dovo_features.dart' show HomeProject, homeProjectsProvider;
import 'package:dovo_features/src/flags.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart' show libraryStoreProvider;
import 'package:dovo_features/src/library/home/home_chrome.dart' show homeSearchFieldHeight, homeTopBarRowHeight;
import 'package:dovo_features/src/library/home/home_projects.dart' show homeProjectsClockProvider;
import 'package:dovo_features/src/library/home/leading_space_trim.dart' show LeadingSpaceTrim;
import 'package:dovo_features/src/library/import/import_providers.dart' show importStagingDirectoryProvider;
import 'package:dovo_features/src/library/library_widgets.dart' show DovoFrameScrollView;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';
import '../../tooltip_finder.dart';

void main() {
  tearDown(FeatureFlags.debugReset);

  group('searchEditHub', () {
    final base = DateTime.utc(2026, 11, 1);
    final projects = [
      HomeProject(id: 'trip', name: 'Summer Trip', updatedAt: base),
      HomeProject(id: 'party', name: 'Birthday party', updatedAt: base),
    ];
    String photo(EditHubSearchResults r) => [for (final t in r.photoTools) t.name].join(',');
    String doc(EditHubSearchResults r) => [for (final t in r.documentTools) t.name].join(',');
    EditHubSearchResults search(String q, {bool signatures = false}) => searchEditHub(
          q,
          projects: projects,
          photoTools: EditHubPhotoTool.values,
          documentTools: EditHubDocumentTool.values,
          signatures: signatures,
        );

    test('a blank query finds nothing', () {
      expect(search('').isEmpty, isTrue);
      expect(search('   ').isEmpty, isTrue);
    });

    test('projects by name, any case, every word', () {
      expect([for (final p in search('TRIP').projects) p.id], ['trip']);
      expect([for (final p in search('birthday par').projects) p.id], ['party']);
      expect(search('trip party').projects, isEmpty);
    });

    test('tools by label and keyword', () {
      expect(doc(search('merge')), 'merge');
      expect(photo(search('merge')), 'mergeIntoPdf');
      expect(photo(search('pdf')), 'mergeIntoPdf');
      expect(doc(search('pdf')), 'merge,organise,annotate,sign,compress');
      expect(photo(search('rotate')), 'rotateCopy');
      expect(doc(search('rotate')), 'organise');
      expect(doc(search('signature')), 'sign');
      expect(doc(search('shrink')), 'compress');
      expect(doc(search('Compress')), 'compress');
      expect(search('zzz').isEmpty, isTrue);
    });

    test('saved signatures are their own match, never a tool, and only where shown', () {
      for (final q in ['signature', 'Saved signatures', 'saved', 'autograph']) {
        final r = search(q, signatures: true);
        expect(r.savedSignatures, isTrue, reason: q);
        expect(r.documentTools, isNot(contains(predicate<EditHubDocumentTool>((t) => t.label == 'Saved signatures'))));
        expect(r.isEmpty, isFalse, reason: q);
      }
      expect(search('signature').savedSignatures, isFalse, reason: 'not offered');
      expect(search('merge', signatures: true).savedSignatures, isFalse);
      expect(search('', signatures: true).isEmpty, isTrue);
    });
  });

  group('the hub search', () {
    late LibraryTestEnv env;
    late FixtureLibrary lib;
    late Directory staging;
    late FileEntry merged;
    late FileEntry signed;

    Future<void> setUpLibrary(WidgetTester tester) async {
      FeatureFlags.debugFilesHomeOverride = true;
      env = await LibraryTestEnv.create();
      lib = await FixtureLibrary.open(tester);
      await lib.seedFixture(tester);
      merged = await lib.add(tester, 'Budget (merged).pdf');
      signed = await lib.add(tester, 'Lease (signed).pdf');
      staging = Directory.systemTemp.createTempSync('edit_hub_search_staging_');
      addTearDown(() async {
        await lib.close(tester);
        await env.dispose();
        if (staging.existsSync()) staging.deleteSync(recursive: true);
      });
    }

    Future<void> pump(WidgetTester tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final container = ProviderContainer(overrides: [
        ...env.overrides,
        libraryStoreProvider.overrideWithValue(lib.store),
        importStagingDirectoryProvider.overrideWithValue(staging.path),
        homeProjectsProvider.overrideWithValue([
          HomeProject(id: 'trip', name: 'Summer Trip', updatedAt: lib.now),
          HomeProject(id: 'party', name: 'Birthday party', updatedAt: lib.now),
        ]),
        homeProjectsClockProvider.overrideWithValue(() => lib.now),
        editHubPhotoToolsProvider.overrideWithValue(const [EditHubPhotoTool.rotateCopy, EditHubPhotoTool.mergeIntoPdf]),
        editHubDocumentToolsProvider.overrideWithValue(EditHubDocumentTool.values),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: DovoTheme.darkTheme.copyWith(platform: TargetPlatform.iOS),
          home: EditHubScreen(showVideo: true, showFiles: true, onNewProject: () {}, onOpenProject: (_) {}, onSeeAllProjects: () {}),
        ),
      ));
      await pumpFrames(tester, count: 3);
    }

    Future<void> type(WidgetTester tester, String text) async {
      await tester.enterText(find.descendant(of: find.byKey(EditHubKeys.searchField), matching: find.byType(EditableText)), text);
      await pumpFrames(tester, count: 2);
    }

    void expectHub() {
      expect(find.byKey(EditHubKeys.video), findsOneWidget);
      expect(find.byKey(EditHubKeys.photo), findsOneWidget);
      expect(find.byKey(EditHubKeys.results), findsNothing);
      expect(find.byKey(EditHubKeys.noMatches), findsNothing);
    }

    testWidgets('the field sits where Library\'s does, at its height, and the hub starts 16 pt below it', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      final field = find.byKey(EditHubKeys.searchField);
      expect(field, findsOneWidget);
      expect(tester.widget<DovoSearchField>(field).hint, 'Search projects and tools');
      expect(find.text('Search projects and tools'), findsOneWidget);
      expect(find.tooltip('Sort and filter'), findsNothing, reason: 'no filter button');

      // Library: the title row 12 pt under the top, the search field 12 pt under the title row.
      final context = tester.element(field);
      final rect = tester.getRect(field);
      expect(rect.top, DovoSpacing.md + homeTopBarRowHeight(context) + DovoSpacing.md);
      expect(rect.left, 16);
      expect(rect.right, 390 - 16);
      expect(rect.height, homeSearchFieldHeight(context));

      // The filter tabs sit under the field like Library's, and the first section's title starts
      // 16 pt under them (owner 2026-11-23).
      final strip = tester.getRect(find.byKey(EditHubKeys.tabs));
      expect(strip.top, rect.bottom + DovoSpacing.xs);
      final first = find.byType(LeadingSpaceTrim).first;
      expect(find.descendant(of: first, matching: find.byKey(EditHubKeys.video)), findsOneWidget);
      expect(tester.getTopLeft(first).dy, strip.bottom + 16);
      expect(tester.takeException(), isNull);
    });

    testWidgets('typing filters projects by name', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      await type(tester, 'trip');
      expect(find.byKey(EditHubKeys.results), findsOneWidget);
      expect(find.byKey(EditHubKeys.video), findsNothing);
      expect(find.byKey(EditHubKeys.resultsProjects), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-hub-search-project-trip')), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-hub-search-project-party')), findsNothing);
      expect(find.byKey(EditHubKeys.resultsTools), findsNothing);
      expect(find.byKey(EditHubKeys.searchClose), findsOneWidget);
      // The results start 16 pt under the tabs, as the hub does.
      final strip = tester.getRect(find.byKey(EditHubKeys.tabs));
      expect(tester.getTopLeft(find.byType(LeadingSpaceTrim).first).dy, strip.bottom + 16);
      expect(tester.takeException(), isNull);
    });

    testWidgets('typing filters tools by name and by keyword', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      await type(tester, 'Rotate photo');
      expect(find.byKey(EditHubPhotoTool.rotateCopy.key), findsOneWidget);
      expect(find.byKey(EditHubPhotoTool.mergeIntoPdf.key), findsNothing);
      expect(find.byKey(EditHubDocumentTool.organise.key), findsNothing);

      await type(tester, 'shrink');
      expect(find.byKey(EditHubKeys.resultsTools), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.compress.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.merge.key), findsNothing);

      await type(tester, 'signature');
      expect(find.byKey(EditHubDocumentTool.sign.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.compress.key), findsNothing);

      await type(tester, 'merge');
      expect(find.byKey(EditHubPhotoTool.mergeIntoPdf.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.merge.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.sign.key), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('typing filters recent edits by file name', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      await type(tester, 'budget');
      expect(find.byKey(EditHubKeys.resultsRecent), findsOneWidget);
      expect(find.byKey(ValueKey('edit-hub-recent-file-${merged.id.value}')), findsOneWidget);
      expect(find.byKey(ValueKey('edit-hub-recent-file-${signed.id.value}')), findsNothing);
      expect(find.text('Budget (merged).pdf'), findsOneWidget);
      expect(find.byKey(EditHubKeys.resultsProjects), findsNothing);
      expect(find.byKey(EditHubKeys.resultsTools), findsNothing);
    });

    testWidgets('no results shows No matches; clear and Close restore the hub', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      expectHub();
      expect(find.byKey(EditHubKeys.searchClose), findsNothing);

      await type(tester, 'qqqq');
      expect(find.byKey(EditHubKeys.noMatches), findsOneWidget);
      expect(find.text('No matches'), findsOneWidget);
      expect(find.byKey(EditHubKeys.video), findsNothing);

      // The field's clear button.
      await tester.tap(find.bySemanticsLabel('Clear'));
      await pumpFrames(tester, count: 2);
      expectHub();

      await type(tester, 'trip');
      expect(find.byKey(EditHubKeys.resultsProjects), findsOneWidget);
      // Close is a square icon button after the field, as tall as the field, named for touch and
      // screen readers; no Cancel text and no Sort and filter (nothing here to sort).
      final close = find.byKey(EditHubKeys.searchClose);
      final field = tester.getRect(find.byKey(EditHubKeys.searchField));
      expect(tester.getRect(close).left, greaterThan(field.right));
      expect(tester.getSize(close).height, moreOrLessEquals(field.height, epsilon: 0.5));
      expect(find.descendant(of: find.byKey(EditHubKeys.search), matching: find.text('Cancel')), findsNothing);
      expect(find.bySemanticsLabel('Close search'), findsOneWidget);
      expect(find.tooltip('Close search'), findsOneWidget);
      expect(find.tooltip('Sort and filter'), findsNothing);
      await tester.tap(close);
      await pumpFrames(tester, count: 2);
      expectHub();
      expect(find.byKey(EditHubKeys.searchClose), findsNothing);
      expect(find.text('trip'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('dragging the results drops the keyboard', (tester) async {
      await setUpLibrary(tester);
      await pump(tester);
      await type(tester, 'pdf');
      final editable = find.descendant(of: find.byKey(EditHubKeys.searchField), matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      final list = tester.widget<DovoFrameScrollView>(find.byKey(EditHubKeys.results));
      expect(list.keyboardDismissBehavior, ScrollViewKeyboardDismissBehavior.onDrag);
      await tester.drag(find.byKey(EditHubKeys.results), const Offset(0, -200));
      await pumpFrames(tester, count: 2);
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
    });
  });
}
