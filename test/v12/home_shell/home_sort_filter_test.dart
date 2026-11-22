// The Files Home's Sort and filter sheet (owner request 2026-11-22), over a real library: the
// sheet of the current tab sorts and filters its grid, the button carries a neutral dot while a
// filter is on, the tab shows one dismissible "Filtered: …" capsule, and the Documents tab has no
// chip rows of its own (its type filter is in the sheet).

// The root package reaches danaview_library through danaview_features.
// ignore_for_file: depend_on_referenced_packages

import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/library/files/library_store_providers.dart';
import 'package:danaview_features/src/library/filters/home_tab_options.dart' show LibraryAllSort;
import 'package:danaview_features/src/library/filters/sort_filter_sheet.dart';
import 'package:danaview_features/src/library/tabs/documents_tab.dart';
import 'package:danaview_features/src/library/tabs/videos_tab.dart';
import 'package:danaview_library/danaview_library.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';
import 'home_shell_support.dart';

Future<void> _tap(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pump();
  await tester.tap(find.byKey(key));
  await pumpFrames(tester);
}

void main() {
  testWidgets('the Videos sheet sorts and filters All videos; the dot and the capsule show the filter', (tester) async {
    useFilesHome(true);
    useSurface(tester, const TestSurface(Size(1280, 1600), 1.0));
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    final videos = <String, FileEntry>{};
    for (final (name, seconds) in [('Beta.mp4', 30), ('Alpha.mp4', 900), ('Gamma.mp4', 120)]) {
      videos[name] = await lib.add(tester, name, meta: EntryMeta(duration: Duration(seconds: seconds)));
      lib.now = lib.now.add(const Duration(minutes: 1));
    }
    await lib.run(tester, (s) => s.write((w, _) => w.setEntryFavourite(videos['Alpha.mp4']!.id, true)));
    await tester.pumpWidget(libraryTestApp(
      env,
      DanaviewHomeScreen(
        onOpenPlayer: () {},
        onOpenFolder: (_) {},
        onOpenPlaylist: (_) {},
        tabSlots: HomeTabSlots(
          videos: (_) => VideosTab(onOpenPlayer: () {}),
          documents: (_) => const DocumentsTab(),
          search: (_) => const SizedBox(height: 44),
        ),
      ),
      overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
    ));
    await pumpFrames(tester);
    await _tap(tester, homeTabKey(HomeTab.videos));

    List<String> shown() {
      final names = [
        for (final e in videos.entries)
          if (find.byKey(ValueKey('library-video-${e.value.id.value}')).hitTestable().evaluate().isNotEmpty) e.key,
      ];
      return names..sort((a, b) => tester.getTopLeft(find.text(a)).dx.compareTo(tester.getTopLeft(find.text(b)).dx));
    }

    expect(shown(), ['Gamma.mp4', 'Alpha.mp4', 'Beta.mp4'], reason: 'Newest first');
    expect(find.byKey(HomeSortFilterLabels.dot), findsNothing);
    expect(find.byKey(HomeSortFilterLabels.capsule), findsNothing);

    // Sort by name.
    await _tap(tester, HomeSortFilterLabels.button);
    await _tap(tester, HomeSortFilterLabels.sort(LibraryAllSort.name));
    expect(tester.widget<DanaviewChoiceChip>(find.byKey(HomeSortFilterLabels.sort(LibraryAllSort.name))).selected, isTrue);
    await _tap(tester, HomeSortFilterLabels.done);
    expect(shown(), ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4']);
    // A sort is no filter: no dot, no capsule.
    expect(find.byKey(HomeSortFilterLabels.dot), findsNothing);
    expect(find.byKey(HomeSortFilterLabels.capsule), findsNothing);

    // Favourites only.
    await _tap(tester, HomeSortFilterLabels.button);
    await _tap(tester, const ValueKey('sort-filter-favourites'));
    await _tap(tester, HomeSortFilterLabels.done);
    expect(shown(), ['Alpha.mp4']);
    expect(find.byKey(HomeSortFilterLabels.dot), findsOneWidget);
    final dot = tester.widget<DecoratedBox>(
      find.descendant(of: find.byKey(HomeSortFilterLabels.dot), matching: find.byType(DecoratedBox)),
    );
    expect((dot.decoration as BoxDecoration).color, DanaviewColors.textPrimary, reason: 'a neutral white dot');
    expect(find.text('Filtered: Favourites'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Sort and filter: Videos, 1 filter on')), findsOneWidget);

    // Length: under a minute (with Favourites: nothing; alone: Beta).
    await _tap(tester, HomeSortFilterLabels.button);
    await _tap(tester, const ValueKey('sort-filter-length-short'));
    await _tap(tester, HomeSortFilterLabels.done);
    expect(shown(), isEmpty);
    expect(find.byKey(const ValueKey('videos-filtered-empty')), findsOneWidget);
    expect(find.text('Filtered: Favourites, Under 1 min'), findsOneWidget);
    await _tap(tester, HomeSortFilterLabels.button);
    await _tap(tester, const ValueKey('sort-filter-favourites'));
    await _tap(tester, HomeSortFilterLabels.done);
    expect(shown(), ['Beta.mp4']);

    // The capsule clears every filter and keeps the sort.
    await _tap(tester, HomeSortFilterLabels.capsule);
    expect(shown(), ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4']);
    expect(find.byKey(HomeSortFilterLabels.dot), findsNothing);
    expect(find.byKey(HomeSortFilterLabels.capsule), findsNothing);

    // Each tab keeps its own options: Documents starts unfiltered, newest first.
    await _tap(tester, homeTabKey(HomeTab.documents));
    expect(find.byKey(HomeSortFilterLabels.dot), findsNothing);
    expect(tester.takeException(), isNull);
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('the Documents tab has no chip rows; its sheet filters by type', (tester) async {
    useFilesHome(true);
    useSurface(tester, const TestSurface(Size(390, 1400), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    final entries = await lib.seedFixture(tester);
    await tester.pumpWidget(libraryTestApp(
      env,
      DanaviewHomeScreen(
        onOpenPlayer: () {},
        onOpenFolder: (_) {},
        onOpenPlaylist: (_) {},
        tabSlots: HomeTabSlots(
          documents: (_) => const DocumentsTab(),
          search: (_) => const SizedBox(height: 44),
        ),
      ),
      overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
    ));
    await pumpFrames(tester);
    await _tap(tester, homeTabKey(HomeTab.documents));
    Finder row(String name) => find.byKey(ValueKey('library-entry-${entries[name]!.id.value}'));
    expect(find.byKey(const ValueKey('documents-sub-filters')), findsNothing);
    expect(find.byType(DanaviewChoiceChip), findsNothing, reason: 'no chip rows on the tab');
    expect(row('Report.pdf'), findsOneWidget);
    expect(row('Letter.docx'), findsOneWidget);

    await _tap(tester, HomeSortFilterLabels.button);
    expect(find.byKey(const ValueKey('documents-sub-all')), findsOneWidget);
    await _tap(tester, const ValueKey('documents-sub-pdf'));
    await _tap(tester, HomeSortFilterLabels.done);
    expect(row('Report.pdf'), findsOneWidget);
    expect(row('Letter.docx'), findsNothing);
    expect(find.text('Filtered: PDF'), findsOneWidget);
    expect(find.byKey(HomeSortFilterLabels.dot), findsOneWidget);

    // Reset in the sheet clears it.
    await _tap(tester, HomeSortFilterLabels.button);
    await _tap(tester, HomeSortFilterLabels.reset);
    await _tap(tester, HomeSortFilterLabels.done);
    expect(row('Letter.docx'), findsOneWidget);
    expect(find.byKey(HomeSortFilterLabels.capsule), findsNothing);
    expect(tester.takeException(), isNull);
    await lib.close(tester);
    await env.dispose();
  });
}
