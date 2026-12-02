// The four-tab Files & Media Home (DESIGN_SYSTEM §10.2–10.4, approved by the owner from a preview):
// * the strip is Home · Videos · Photos · Documents (Documents follows its slice switch), with or
//   without the editor, and the arrow keys walk the four tabs;
// * every "See all" pushes its full screen: Folders (Home), Recent projects (Projects, with Manage
//   in the top bar), the Video playlists row (Video playlists, with New in the top bar and Play / Shuffle /
//   Rename / Delete in each card's menu); Back pops them;
// * Continue watching, with Clear, is on the Home tab;
// * the Videos tab shows just the videos grid (owner 2026-11-22), like Photos and Documents: no
//   Continue watching, Projects, Video playlists or "All videos" header, with the editor wired and not,
//   on mobile and desktop; the grid follows the Sort and filter order and keeps its empty state.
//   The Edit hub's tests cover the projects row
//   (test/v12/edit_hub/edit_hub_test.dart);
// * the search field reads "Search everything"; opening the search lists every file (an empty
//   query), and Cancel or a tab closes it;
// * the Sort and filter button is hidden on Home and opens the current tab's sheet elsewhere.

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/filters/entry_widgets.dart' show LibraryVideoTile;
import 'package:dovo_features/src/library/filters/home_tab_options.dart';
import 'package:dovo_features/src/library/filters/sort_filter_sheet.dart';
import 'package:dovo_features/src/library/home/home_tab_strip.dart' show HomeTabStrip;
import 'package:dovo_features/src/library/search/library_search_field.dart';
import 'package:dovo_features/src/library/search/name_search_controller.dart' show nameSearchControllerProvider;
import 'package:dovo_features/src/library/search/search_sort_filter.dart';
import 'package:dovo_features/src/library/tabs/all_tab.dart';
import 'package:dovo_features/src/library/tabs/videos_tab.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';
import 'home_shell_support.dart';
import '../../tooltip_finder.dart';

final DateTime _now = DateTime(2026, 10, 30, 12);

List<HomeProject> _projects(int count) => [
      for (var i = 0; i < count; i++)
        HomeProject(id: 'p$i', name: 'Project $i', updatedAt: _now.subtract(Duration(hours: 1 + i * 5))),
    ];

class _Calls {
  final List<String> opened = [];
  final List<String> videoPlaylists = [];
  int created = 0;
  int manage = 0;
  int player = 0;

  HomeCallbacks callbacks({bool editor = true}) => editor
      ? HomeCallbacks(onOpenProjects: () => manage++, onOpenProject: opened.add, onNewProject: () => created++)
      : HomeCallbacks.none;
}

Widget _home(
  _Calls calls, {
  bool editor = true,
  HomeTabSlots slots = HomeTabSlots.none,
}) =>
    DovoHomeScreen(
      onOpenPlayer: () => calls.player++,
      onOpenFolder: (_) {},
      onOpenVideoPlaylist: calls.videoPlaylists.add,
      onOpenSettings: () {},
      callbacks: calls.callbacks(editor: editor),
      tabSlots: slots,
    );

/// The Home's slots as the app fills them where the editor runs (the overview's Recent projects
/// and the Projects screen's body), plus a search row so the filter button shows.
HomeTabSlots _editorSlots({HomeSlotBuilder? all, HomeSlotBuilder? search}) => HomeTabSlots(
      projectsOverview: (_) => const HomeProjectsSection(),
      projects: (_) => const HomeProjectsTab(showHeader: false),
      search: search ?? (_) => const SizedBox(height: 44),
      all: all,
    );

Future<LibraryTestEnv> _pump(
  WidgetTester tester,
  Widget home, {
  Size size = const Size(402, 1600),
  TargetPlatform platform = TargetPlatform.iOS,
  int projects = 3,
  List<Override> overrides = const [],
  bool seed = true,
  FixtureLibrary? lib,
}) async {
  useSurface(tester, TestSurface(size, 1.0, padding: const EdgeInsets.only(top: 47, bottom: 34)));
  final env = await LibraryTestEnv.create();
  if (seed) await seedFixedLibrary(env);
  await tester.pumpWidget(libraryTestApp(
    env,
    home,
    platform: platform,
    overrides: [
      homeProjectsProvider.overrideWithValue(_projects(projects)),
      homeProjectsClockProvider.overrideWithValue(() => _now),
      if (lib != null) libraryStoreProvider.overrideWithValue(lib.store),
      ...overrides,
    ],
  ));
  await pumpFrames(tester);
  expect(tester.takeException(), isNull);
  return env;
}

final Finder _strip = find.byKey(const ValueKey('home-tab-strip'));

List<HomeTab> _stripTabs(WidgetTester tester) => tester.widget<HomeTabStrip>(_strip).tabs;

HomeTab? _selected(WidgetTester tester) => tester.widget<HomeTabStrip>(_strip).selected;

Finder _page(HomeTab tab) => find.byKey(homeTabPageKey(tab));

Finder _screen(HomeDestination destination) => find.byKey(homeDestinationScreenKey(destination));

Future<void> _tapTab(WidgetTester tester, HomeTab tab) async {
  await tester.ensureVisible(find.byKey(homeTabKey(tab)));
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.byKey(homeTabKey(tab)));
  await pumpFrames(tester, count: 4);
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await pumpFrames(tester, count: 8);
  expect(tester.takeException(), isNull);
}

Future<void> _back(WidgetTester tester) async {
  await tester.tap(find.tooltip('Back').last);
  await pumpFrames(tester, count: 8);
}

Future<void> _openFilter(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('home-filter')));
  await pumpFrames(tester);
}

void main() {
  group('the four tabs', () {
    for (final editor in [false, true]) {
      testWidgets('Home · Videos · Photos · Documents ${editor ? 'with' : 'without'} the editor', (tester) async {
        final calls = _Calls();
        final env = await _pump(tester, _home(calls, editor: editor, slots: _editorSlots()));
        expect(_stripTabs(tester), [HomeTab.home, HomeTab.videos, HomeTab.photos, HomeTab.documents]);
        for (final tab in HomeTab.values) {
          expect(find.descendant(of: find.byKey(homeTabKey(tab)), matching: find.text(tab.label)), findsOneWidget);
        }
        for (final gone in ['All', 'Video Playlists', 'Folders', 'Projects']) {
          expect(find.descendant(of: _strip, matching: find.text(gone)), findsNothing, reason: '$gone is no tab');
        }
        expect(_selected(tester), HomeTab.home);
        await finishHome(tester, env);
      });
    }

    testWidgets('Documents follows its slice switch: three tabs while it is off', (tester) async {
      final env = await _pump(tester, _home(_Calls(), slots: const HomeTabSlots(showDocuments: false)));
      expect(_stripTabs(tester), [HomeTab.home, HomeTab.videos, HomeTab.photos]);
      await finishHome(tester, env);
    });

    testWidgets('arrow keys walk the four tabs and stop at the ends', (tester) async {
      final env = await _pump(tester, _home(_Calls()));
      Focus.of(tester.element(find.descendant(of: find.byKey(homeTabKey(HomeTab.home)), matching: find.text('Home'))))
          .requestFocus();
      await tester.pump();
      for (final tab in [HomeTab.videos, HomeTab.photos, HomeTab.documents, HomeTab.documents]) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await pumpFrames(tester, count: 2);
        expect(_selected(tester), tab);
        expect(_page(tab).hitTestable(), findsOneWidget);
      }
      for (final tab in [HomeTab.photos, HomeTab.videos, HomeTab.home, HomeTab.home]) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await pumpFrames(tester, count: 2);
        expect(_selected(tester), tab);
      }
      await finishHome(tester, env);
    });

  });

  group('See all opens a full screen', () {
    testWidgets('Home: Folders See all opens the Folders screen; Back returns to Home', (tester) async {
      final env = await _pump(tester, _home(_Calls()));
      final shell = tester.state(find.byType(DovoHomeScreen));
      expect(find.descendant(of: _page(HomeTab.home), matching: find.text('Folders')), findsOneWidget);
      await _tapKey(tester, 'home-folders-see-all');
      expect(_screen(HomeDestination.folders), findsOneWidget);
      expect(find.descendant(of: _screen(HomeDestination.folders), matching: find.text('Movies')), findsOneWidget);
      expect(find.descendant(of: _screen(HomeDestination.folders), matching: find.tooltip('Back')), findsOneWidget);
      await _back(tester);
      expect(_screen(HomeDestination.folders), findsNothing);
      expect(_page(HomeTab.home).hitTestable(), findsOneWidget);
      expect(tester.state(find.byType(DovoHomeScreen)), same(shell), reason: 'the Home is kept under the screen');
      await finishHome(tester, env);
    });

    testWidgets('Home: the Folders screen shows the supplied body (HOM-18)', (tester) async {
      final env = await _pump(tester, _home(_Calls(), slots: HomeTabSlots(folders: (_) => const Text('FOLDERS BODY'))));
      await _tapKey(tester, 'home-folders-see-all');
      expect(find.descendant(of: _screen(HomeDestination.folders), matching: find.text('FOLDERS BODY')), findsOneWidget);
      await finishHome(tester, env);
    });

    testWidgets('Home: Recent projects shows the newest two; See all opens the Projects screen', (tester) async {
      final calls = _Calls();
      final env = await _pump(tester, _home(calls, slots: _editorSlots()), projects: 5);
      final section = find.byKey(const ValueKey('home-projects'));
      expect(find.descendant(of: section, matching: find.text('Projects')), findsOneWidget);
      expect(find.descendant(of: section, matching: find.byType(HomeProjectCard)), findsNWidgets(2));
      expect(find.descendant(of: section, matching: find.text('Project 0')), findsOneWidget);
      expect(find.descendant(of: section, matching: find.text('Project 2')), findsNothing);
      // One Projects screen (owner 2026-11-25): See all opens the editor's own list directly.
      await _tapKey(tester, 'home-projects-see-all');
      expect(calls.manage, 1);
      expect(_screen(HomeDestination.projects), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets("the Home's Video Playlists row: its cards, and See all asks for the Videos tab", (tester) async {
      final env = await LibraryTestEnv.create();
      await seedFixedLibrary(env);
      final requested = <HomeTab>[];
      await tester.pumpWidget(libraryTestApp(
        env,
        NotificationListener<HomeTabRequestNotification>(
          onNotification: (n) {
            requested.add(n.tab);
            return true;
          },
          child: SingleChildScrollView(child: HomeVideoPlaylistsRow(onOpenPlayer: () {}, onOpenVideoPlaylist: (_) {})),
        ),
      ));
      await pumpFrames(tester);
      final row = find.byKey(const ValueKey('home-video-playlists-row'));
      expect(find.descendant(of: row, matching: find.byType(HomeVideoPlaylistCard)), findsNWidgets(3));
      await _tapKey(tester, 'home-video-playlists-see-all');
      expect(requested, [HomeTab.videos]);
      await finishHome(tester, env);
    });

    testWidgets('the Videos tab: the Video Playlists head it with no header; rows open, menus act, New Video Playlist asks', (tester) async {
      final env = await LibraryTestEnv.create();
      await seedFixedLibrary(env);
      final opened = <String>[];
      var players = 0;
      await tester.pumpWidget(libraryTestApp(env, VideosTab(onOpenPlayer: () => players++, onOpenVideoPlaylist: opened.add)));
      await pumpFrames(tester);
      final list = find.byKey(const ValueKey('videos-video-playlists'));
      expect(list, findsOneWidget);
      expect(find.text('Video Playlists'), findsNothing, reason: 'no header over the Video Playlists');
      expect(find.descendant(of: list, matching: find.byKey(const ValueKey('videos-video-playlist-Docs'))), findsOneWidget);
      expect(find.descendant(of: list, matching: find.byKey(const ValueKey('videos-video-playlists-new'))), findsOneWidget);
      expect(find.byKey(const ValueKey('home-video-playlists-see-all')), findsNothing, reason: 'no See all: the list is here');
      expect(find.byKey(const ValueKey('videos-video-playlists-more')), findsNothing, reason: 'three Video Playlists fit the first page');
      expect(find.text('All videos'), findsNothing, reason: 'the videos keep no header');
      // A row's menu: Play, Shuffle, Rename, Delete.
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('videos-video-playlist-Docs')), matching: find.tooltip('More')));
      await pumpFrames(tester);
      for (final item in ['Play', 'Shuffle', 'Rename', 'Delete']) {
        expect(find.text(item), findsOneWidget, reason: item);
      }
      await tester.tap(find.text('Play'));
      await pumpFrames(tester);
      expect(players, 1);
      // A row opens its video playlist; New asks for a name.
      await tester.tap(find.text('Docs'));
      await pumpFrames(tester);
      expect(opened, ['Docs']);
      await _tapKey(tester, 'videos-video-playlists-new');
      expect(find.text('New Video Playlist'), findsNWidgets(2), reason: 'the row and the prompt');
      await finishHome(tester, env);
    });

    testWidgets('See more Video Playlists loads the next page; See less folds it back', (tester) async {
      final env = await LibraryTestEnv.create();
      await seedFixedLibrary(env);
      await tester.pumpWidget(libraryTestApp(
        env,
        SingleChildScrollView(child: VideoPlaylistsList(onOpenPlayer: () {}, onOpenVideoPlaylist: (_) {}, pageSize: 2)),
      ));
      await pumpFrames(tester);
      List<String> rows() => [
            for (final w in tester.widgetList<DovoListTile>(
                find.descendant(of: find.byKey(const ValueKey('videos-video-playlists')), matching: find.byType(DovoListTile))))
              w.title,
          ];
      expect(rows(), hasLength(4), reason: 'two Video Playlists, New Video Playlist, See more');
      expect(rows().sublist(2), [VideoPlaylistsList.newVideoPlaylist, VideoPlaylistsList.seeMore]);
      expect(tester.widget<DovoListTile>(find.byKey(const ValueKey('videos-video-playlists-new'))).subtitle,
          VideoPlaylistsList.newVideoPlaylistSubtitle);
      await _tapKey(tester, 'videos-video-playlists-more');
      expect(rows(), hasLength(5), reason: 'all three Video Playlists, New Video Playlist, See less');
      expect(rows().sublist(3), [VideoPlaylistsList.newVideoPlaylist, VideoPlaylistsList.seeLess]);
      await _tapKey(tester, 'videos-video-playlists-less');
      expect(rows(), hasLength(4), reason: 'back to the first page and See more');
      expect(rows().last, VideoPlaylistsList.seeMore);
      await finishHome(tester, env);
    });

    testWidgets('without the Video Playlist callback the Videos tab shows just the videos', (tester) async {
      final env = await LibraryTestEnv.create();
      await seedFixedLibrary(env);
      await tester.pumpWidget(libraryTestApp(env, const VideosTab()));
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('videos-video-playlists')), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('the + menu has no New Video Playlist: it is the Videos tab\'s own row', (tester) async {
      final env = await _pump(tester, _home(_Calls(), slots: _editorSlots()));
      for (final tab in [HomeTab.home, HomeTab.videos, HomeTab.photos]) {
        await _tapTab(tester, tab);
        await _tapKey(tester, 'home-import');
        // Only the Videos tab's own row says New video playlist; the menu never does.
        expect(find.text('New Video Playlist'), tab == HomeTab.videos ? findsOneWidget : findsNothing, reason: '$tab');
        await tester.tapAt(const Offset(4, 400));
        await pumpFrames(tester, count: 6);
      }
      await finishHome(tester, env);
    });
  });

  group('Continue watching on the Home tab', () {
    testWidgets('Continue watching with See all sits on the Home tab, not on Videos', (tester) async {
      final env = await _pump(tester, _home(_Calls(), slots: _editorSlots()));
      final section = find.descendant(of: _page(HomeTab.home), matching: find.byKey(const ValueKey('home-continue-watching')));
      expect(section, findsOneWidget);
      expect(find.descendant(of: section, matching: find.text('Continue watching')), findsOneWidget);
      expect(find.descendant(of: section, matching: find.byKey(const ValueKey('home-continue-watching-see-all'))), findsOneWidget);
      expect(find.descendant(of: section, matching: find.byType(HomeMediaCard)), findsWidgets);
      await finishHome(tester, env);
    });

    testWidgets('See all opens Continue watching screen where Clear all asks first, then empties', (tester) async {
      final env = await _pump(tester, _home(_Calls()));
      final section = find.descendant(of: _page(HomeTab.home), matching: find.byKey(const ValueKey('home-continue-watching')));
      final seeAll = find.descendant(of: section, matching: find.byKey(const ValueKey('home-continue-watching-see-all')));
      await tester.ensureVisible(seeAll);
      await tester.pump();
      await tester.tap(seeAll);
      await tester.pumpAndSettle();
      expect(_screen(HomeDestination.continueWatching), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear all').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Clear Continue watching'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Clear').last);
      await tester.pumpAndSettle();
      await tester.tap(find.tooltip('Back').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home-continue-watching')), findsNothing);
      await finishHome(tester, env);
    });
  });

  group('the Videos tab', () {
    for (final (label, editor, platform) in [
      ('editor on', true, TargetPlatform.iOS),
      ('editor off', false, TargetPlatform.iOS),
      ('desktop (macOS) with the callbacks', true, TargetPlatform.macOS),
    ]) {
      testWidgets('$label: the Video Playlists list, then the videos grid; no Continue watching, Projects or header', (tester) async {
        final lib = await FixtureLibrary.open(tester);
        final names = ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4'];
        for (final name in names) {
          await lib.add(tester, name);
          lib.now = lib.now.add(const Duration(minutes: 1));
        }
        final env = await _pump(
          tester,
          _home(_Calls(), editor: editor, slots: _editorSlots()),
          platform: platform,
          lib: lib,
        );
        // Home keeps Continue watching (and Recent projects where the editor runs).
        expect(find.descendant(of: _page(HomeTab.home), matching: find.byKey(const ValueKey('home-continue-watching'))),
            findsOneWidget);
        await _tapTab(tester, HomeTab.videos);
        final page = _page(HomeTab.videos);
        Finder inPage(Finder f) => find.descendant(of: page, matching: f);
        final grid = inPage(find.byKey(const ValueKey('videos-grid-newest')));
        expect(grid, findsOneWidget);
        for (final name in names) {
          expect(find.descendant(of: grid, matching: find.text(name)), findsOneWidget, reason: name);
        }
        expect(inPage(find.byType(LibraryVideoTile)), findsNWidgets(names.length));
        for (final key in [
          'videos-continue-watching',
          'home-continue-watching',
          'home-projects-row',
          'home-projects-new-card',
          'home-video-playlists-row',
          'videos-all-header',
        ]) {
          expect(inPage(find.byKey(ValueKey(key))), findsNothing, reason: key);
        }
        expect(inPage(find.byType(HomeProjectCard)), findsNothing);
        expect(inPage(find.byType(HomeVideoPlaylistCard)), findsNothing, reason: 'rows, not cards');
        // The video playlists head the tab, above the grid (owner 2026-11-27).
        final videoPlaylists = inPage(find.byKey(const ValueKey('videos-video-playlists')));
        if (videoPlaylists.evaluate().isNotEmpty) {
          expect(tester.getRect(videoPlaylists).bottom, lessThanOrEqualTo(tester.getRect(inPage(find.byType(LibraryVideoTile)).first).top));
        }
        for (final text in ['Continue watching', 'Projects', 'All videos']) {
          expect(inPage(find.text(text)), findsNothing, reason: text);
        }
        expect(tester.takeException(), isNull);
        await lib.close(tester);
        await finishHome(tester, env);
      });
    }

    testWidgets('an empty library shows the empty state alone', (tester) async {
      final env = await _pump(tester, _home(_Calls(), editor: false), seed: false);
      await _tapTab(tester, HomeTab.videos);
      expect(find.byKey(const ValueKey('videos-continue-watching')), findsNothing);
      expect(find.byKey(const ValueKey('home-video-playlists-row')), findsNothing);
      expect(find.text('All videos'), findsNothing);
      expect(find.descendant(of: _page(HomeTab.videos), matching: find.text('Nothing here yet')), findsOneWidget);
      expect(find.descendant(of: _page(HomeTab.videos), matching: find.byType(LibraryVideoTile)), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('All videos follow the Sort and filter order: Newest, Oldest, Name and Size', (tester) async {
      useSurface(tester, const TestSurface(Size(1280, 2000), 1.0));
      final env = await LibraryTestEnv.create();
      final lib = await FixtureLibrary.open(tester);
      for (final (name, bytes) in [('Beta.mp4', 5), ('Alpha.mp4', 9), ('Gamma.mp4', 2)]) {
        await lib.add(tester, name, bytes: bytes);
        lib.now = lib.now.add(const Duration(minutes: 1));
      }
      await tester.pumpWidget(filtersApp(env, const VideosTab(), lib: lib));
      await pumpFrames(tester);
      List<String> order() {
        final names = ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4'];
        return names..sort((a, b) => tester.getTopLeft(find.text(a)).dx.compareTo(tester.getTopLeft(find.text(b)).dx));
      }

      // The sort moved into the Home's sheet: no Sort button in the header.
      expect(find.byKey(const ValueKey('videos-sort')), findsNothing);
      expect(order(), ['Gamma.mp4', 'Alpha.mp4', 'Beta.mp4'], reason: 'Newest first');
      final container = ProviderScope.containerOf(tester.element(find.byType(VideosTab)));
      for (final (sort, expected) in [
        (LibraryAllSort.oldest, ['Beta.mp4', 'Alpha.mp4', 'Gamma.mp4']),
        (LibraryAllSort.name, ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4']),
        (LibraryAllSort.size, ['Alpha.mp4', 'Beta.mp4', 'Gamma.mp4']),
        (LibraryAllSort.newest, ['Gamma.mp4', 'Alpha.mp4', 'Beta.mp4']),
      ]) {
        container.read(homeTabOptionsProvider(HomeTab.videos).notifier).set(HomeTabOptions(sort: sort));
        await pumpFrames(tester);
        expect(order(), expected, reason: '$sort');
      }
      expect(tester.takeException(), isNull);
      await lib.close(tester);
      await env.dispose();
    });
  });

  group('Sort and filter and the search', () {
    testWidgets('the button is hidden on Home and opens the current tab\'s sheet elsewhere', (tester) async {
      final env = await _pump(tester, _home(_Calls(), slots: _editorSlots()));
      expect(find.byKey(HomeSortFilterLabels.button), findsNothing, reason: 'Home has nothing to sort');
      for (final (tab, sections) in [
        (HomeTab.videos, ['Sort by', 'Show', 'Length']),
        (HomeTab.photos, ['Sort by', 'Show']),
        (HomeTab.documents, ['Sort by', 'Type']),
      ]) {
        await _tapTab(tester, tab);
        expect(find.tooltip(HomeSortFilterLabels.title), findsOneWidget, reason: '$tab');
        await _openFilter(tester);
        final sheet = find.byKey(HomeSortFilterLabels.sheet);
        expect(sheet, findsOneWidget, reason: '$tab');
        expect(find.text(HomeSortFilterLabels.title), findsWidgets);
        for (final section in sections) {
          expect(find.descendant(of: sheet, matching: find.text(section)), findsOneWidget, reason: '$tab $section');
        }
        for (final sort in LibraryAllSort.values) {
          expect(find.byKey(HomeSortFilterLabels.sort(sort)), findsOneWidget, reason: '$tab $sort');
        }
        expect(tester.widget<DovoChoiceChip>(find.byKey(HomeSortFilterLabels.sort(LibraryAllSort.newest))).selected, isTrue);
        await tester.tap(find.byKey(HomeSortFilterLabels.done));
        await pumpFrames(tester);
        expect(sheet, findsNothing, reason: '$tab');
      }
      await finishHome(tester, env);
    });

    testWidgets('opening the search lists every file in place of the tab; Close and the tabs close it', (tester) async {
      final env = await _pump(
        tester,
        _home(_Calls(), slots: _editorSlots(all: (_) => const Text('ALL BODY'), search: (_) => LibrarySearchField(onOpen: (_) {}))),
      );
      final field = find.byKey(const ValueKey('library-search-field'));
      await _tapTab(tester, HomeTab.videos);
      await tester.tap(field);
      await pumpFrames(tester, count: 4);
      expect(_selected(tester), isNull);
      expect(find.byKey(homeAllPageKey).hitTestable(), findsOneWidget);
      expect(find.text('ALL BODY').hitTestable(), findsOneWidget);
      expect(_page(HomeTab.videos).hitTestable(), findsNothing);
      // The tab's Sort and filter gives way to the search's own buttons after the field: Close and
      // the every-file view's Sort and filter, square, as tall as the field, in that order.
      expect(find.byKey(HomeSortFilterLabels.button), findsNothing);
      final close = find.byKey(const ValueKey('library-search-close'));
      final filter = find.byKey(SearchSortFilterLabels.button);
      final fieldRect = tester.getRect(field);
      expect(tester.getRect(close).left, greaterThan(fieldRect.right));
      expect(tester.getRect(filter).left, greaterThan(tester.getRect(close).right));
      for (final button in [close, filter]) {
        expect(tester.getSize(button).width, moreOrLessEquals(fieldRect.height, epsilon: 0.5));
        expect(tester.getSize(button).height, moreOrLessEquals(fieldRect.height, epsilon: 0.5));
      }
      expect(find.text('Cancel'), findsNothing);
      expect(find.tooltip('Close search'), findsOneWidget);
      expect(find.bySemanticsLabel('Close search'), findsOneWidget);
      expect(find.tooltip('Sort and filter'), findsOneWidget);
      await tester.tap(close);
      await pumpFrames(tester, count: 4);
      expect(_selected(tester), HomeTab.videos);
      expect(find.text('ALL BODY').hitTestable(), findsNothing);
      expect(close, findsNothing);
      expect(filter, findsNothing);

      // Picking a tab closes it too.
      await tester.tap(field);
      await pumpFrames(tester, count: 4);
      expect(find.text('ALL BODY').hitTestable(), findsOneWidget);
      await _tapTab(tester, HomeTab.photos);
      expect(_selected(tester), HomeTab.photos);
      expect(find.text('ALL BODY').hitTestable(), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('an empty search lists every file', (tester) async {
      useSurface(tester, const TestSurface(Size(1280, 3000), 1.0));
      final env = await LibraryTestEnv.create();
      final lib = await FixtureLibrary.open(tester);
      final entries = await lib.seedFixture(tester);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(
          onOpenPlayer: () {},
          onOpenFolder: (_) {},
          onOpenVideoPlaylist: (_) {},
          tabSlots: HomeTabSlots(
            all: (_) => const AllTab(),
            search: (_) => LibrarySearchField(hint: 'Search everything', onOpen: (_) {}),
          ),
        ),
        overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
      ));
      await pumpFrames(tester);
      expect(find.text('Search everything'), findsOneWidget);
      Set<String> shown() => {
            for (final e in entries.values)
              if (find.byKey(ValueKey('library-entry-${e.id.value}')).hitTestable().evaluate().isNotEmpty) e.displayName,
          };

      expect(shown(), isEmpty, reason: 'the Home tab lists no library grid');
      await tester.tap(find.byType(EditableText));
      await pumpFrames(tester, count: 4);
      expect(shown(), entries.keys.toSet(), reason: 'every kind, the unknown one included');

      // A query lists its hits under the field; clearing it leaves every file listed.
      await tester.enterText(find.byType(EditableText), 'pdf');
      for (var i = 0; i < 5 && find.byKey(const ValueKey('library-search-count')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await pumpFrames(tester, count: 2);
      }
      expect(find.byKey(const ValueKey('library-search-count')), findsOneWidget);
      await tester.enterText(find.byType(EditableText), '');
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('library-search-count')), findsNothing);
      expect(shown(), entries.keys.toSet());
      expect(tester.takeException(), isNull);
      await lib.close(tester);
      await env.dispose();
    });

    testWidgets("the search's Sort and filter: chips that apply at once, a dot while on, reset on Close",
        (tester) async {
      useSurface(tester, const TestSurface(Size(1280, 3000), 1.0));
      final env = await LibraryTestEnv.create();
      final lib = await FixtureLibrary.open(tester);
      final entries = await lib.seedFixture(tester);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(
          onOpenPlayer: () {},
          onOpenFolder: (_) {},
          onOpenVideoPlaylist: (_) {},
          tabSlots: HomeTabSlots(
            all: (_) => const AllTab(),
            search: (_) => LibrarySearchField(hint: 'Search everything', onOpen: (_) {}),
          ),
        ),
        overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
      ));
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoHomeScreen)));
      Set<String> shown() => {
            for (final e in entries.values)
              if (find.byKey(ValueKey('library-entry-${e.id.value}')).hitTestable().evaluate().isNotEmpty) e.displayName,
          };
      bool chosen(Key chip) => tester.widget<DovoChoiceChip>(find.byKey(chip)).selected;
      Future<void> tapAndSettle(Finder target) async {
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await tester.tap(find.byType(EditableText));
      await pumpFrames(tester, count: 4);
      expect(shown(), entries.keys.toSet());
      expect(find.byKey(SearchSortFilterLabels.dot), findsNothing, reason: 'the default choice carries no dot');

      await tapAndSettle(find.byKey(SearchSortFilterLabels.button));
      expect(find.byKey(SearchSortFilterLabels.sheet), findsOneWidget);
      expect(find.text('Sort by'), findsOneWidget);
      expect(find.text('Type'), findsOneWidget);
      for (final sort in LibraryAllSort.values) {
        expect(chosen(SearchSortFilterLabels.sort(sort)), sort == LibraryAllSort.newest);
      }
      for (final type in LibraryAllType.values) {
        expect(chosen(SearchSortFilterLabels.type(type)), type == LibraryAllType.all);
      }

      // A tap applies at once: the grid, the hits' kinds and the check follow; the sheet stays.
      await tapAndSettle(find.byKey(SearchSortFilterLabels.type(LibraryAllType.videos)));
      expect(find.byKey(SearchSortFilterLabels.sheet), findsOneWidget);
      expect(chosen(SearchSortFilterLabels.type(LibraryAllType.videos)), isTrue);
      expect(chosen(SearchSortFilterLabels.type(LibraryAllType.all)), isFalse);
      expect(container.read(nameSearchControllerProvider).kinds, {FileKind.video});
      await tapAndSettle(find.byKey(SearchSortFilterLabels.sort(LibraryAllSort.name)));
      expect(chosen(SearchSortFilterLabels.sort(LibraryAllSort.name)), isTrue);
      expect(container.read(libraryAllOptionsProvider), (sort: LibraryAllSort.name, type: LibraryAllType.videos));

      await tapAndSettle(find.tooltip('Close'));
      expect(find.byKey(SearchSortFilterLabels.sheet), findsNothing);
      expect(shown(), {'Holiday.mp4', 'Interview.mov'});
      expect(find.byKey(SearchSortFilterLabels.dot), findsOneWidget);
      expect(find.bySemanticsLabel('Sort and filter: Name, Videos'), findsOneWidget);

      // Close ends the search and its sort and filter.
      await tapAndSettle(find.byKey(const ValueKey('library-search-close')));
      expect(container.read(libraryAllOptionsProvider), libraryAllDefaultOptions);
      expect(container.read(nameSearchControllerProvider).kinds, isNull);
      await tester.tap(find.byType(EditableText));
      await pumpFrames(tester, count: 4);
      expect(find.byKey(SearchSortFilterLabels.dot), findsNothing);
      expect(shown(), entries.keys.toSet());
      expect(tester.takeException(), isNull);
      await lib.close(tester);
      await env.dispose();
    });
  });
}
