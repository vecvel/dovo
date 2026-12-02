// EXTENDED: HOM-06 (hub preservation: Now Playing return-to-player, Show all / Show less, Open link
// protocols of P-7; the hub suite lives in test/v12/preservation/hub/)

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/chrome.dart' show DovoLibraryTopBar;
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/thumbs/library_thumbnail.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_test_utils.dart';
import 'tooltip_finder.dart';

const _longVideoPlaylist = 'Weekend Anime Marathon With An Absurdly Long Video Playlist Name That Never Ends';

/// Scrolls the main list to the end, checking every step for layout errors.
Future<void> _scrollThrough(WidgetTester tester) async {
  final scrollable = find.byType(Scrollable).first;
  for (var i = 0; i < 40; i++) {
    final position = tester.state<ScrollableState>(scrollable).position;
    if (position.pixels >= position.maxScrollExtent) break;
    await tester.drag(scrollable, const Offset(0, -400));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  }
  await pumpFrames(tester, count: 10);
  expect(tester.takeException(), isNull);
}

Future<void> _openContinueWatching(WidgetTester tester) async {
  final seeAll = find.byKey(const ValueKey('home-continue-watching-see-all'));
  await tester.tap(seeAll);
  await tester.pumpAndSettle();
  expect(find.byKey(homeDestinationScreenKey(HomeDestination.continueWatching)), findsOneWidget);
}

/// The [DovoIcon] showing [icon] inside the nearest [within] around [text]: by default the
/// [DovoPressable] of the library row showing it.
Finder _iconIn(String text, IconData icon, {Type within = DovoPressable}) => find.descendant(
      of: find.ancestor(of: find.text(text), matching: find.byType(within)).first,
      matching: find.byWidgetPredicate((w) => w is DovoIcon && w.icon == icon),
    );

/// Taps the quick action [label]: the empty Home's button, else the row of the top bar's Import
/// (+) menu (DESIGN_SYSTEM §10.1).
Future<void> _tapQuickAction(WidgetTester tester, String label) async {
  final button = find.descendant(of: find.byKey(const ValueKey('home-empty-state')), matching: find.text(label));
  if (button.evaluate().isEmpty) {
    await tester.tap(find.tooltip(HomeChromeLabels.import));
    await pumpFrames(tester);
    await tester.tap(find.text(label).last);
  } else {
    await tester.tap(button);
  }
  await pumpFrames(tester);
}

Future<void> _finish(WidgetTester tester, LibraryTestEnv env) async {
  DovoToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await env.dispose();
}

void main() {
  late Directory tree;
  late String seasonPath;
  late DirectoryListing rootListing;
  late DirectoryListing seasonListing;

  setUpAll(() async {
    tree = createMediaTree();
    seasonPath = joinPath([tree.path, 'Season 1']);
    rootListing = await LibraryRepository.browseDirectory(tree.path);
    seasonListing = await LibraryRepository.browseDirectory(seasonPath);
  });

  tearDownAll(() => tree.deleteSync(recursive: true));

  List<Override> listingOverrides() => [
        folderListingProvider.overrideWith((ref, path) async => path == tree.path ? rootListing : seasonListing),
      ];

  group('no overflow', () {
    for (final surface in librarySurfaces) {
      testWidgets('Home at $surface', (tester) async {
        useSurface(tester, surface);
        final env = await LibraryTestEnv.create();
        await seedLibrary(env, existingDir: tree.path);
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
          textScale: surface.textScale,
        ));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        // Open file is a row of the top bar's Import menu once the Home has content.
        expect(find.tooltip(HomeChromeLabels.import), findsOneWidget);
        expect(find.text('Continue watching'), findsOneWidget);

        await _openContinueWatching(tester);
        await _scrollThrough(tester);
        final cwScroll = find.descendant(
          of: find.byKey(
            homeDestinationScreenKey(HomeDestination.continueWatching),
          ),
          matching: find.byType(Scrollable),
        ).first;
        await tester.drag(cwScroll, const Offset(0, 2000));
        await tester.pumpAndSettle();
        await tester.tap(find.tooltip('Back'));
        await tester.pumpAndSettle();
        await _scrollThrough(tester);
        expect(find.text('Folders'), findsOneWidget);
        await _finish(tester, env);
      });

      testWidgets('empty Home at $surface', (tester) async {
        useSurface(tester, surface);
        final env = await LibraryTestEnv.create();
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
          textScale: surface.textScale,
          platform: TargetPlatform.macOS,
        ));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        // One empty state with the quick actions instead of an empty state per section.
        expect(find.byKey(const ValueKey('home-empty-state')), findsOneWidget);
        expect(find.text('Open file'), findsOneWidget);
        expect(find.text('No Video Playlists yet'), findsNothing);
        await _scrollThrough(tester);
        await _finish(tester, env);
      });

      testWidgets('Folder at $surface', (tester) async {
        useSurface(tester, surface);
        final env = await LibraryTestEnv.create();
        await seedLibrary(env, existingDir: tree.path);
        for (final path in [tree.path, seasonPath]) {
          await tester.pumpWidget(libraryTestApp(
            env,
            DovoFolderScreen(
              key: ValueKey(path),
              path: path,
              onBack: () {},
              onOpenFolder: (_) {},
              onOpenPlayer: () {},
            ),
            textScale: surface.textScale,
            overrides: listingOverrides(),
          ));
          await pumpFrames(tester);
          expect(tester.takeException(), isNull);
          expect(find.text('Play all'), findsOneWidget);
          await _scrollThrough(tester);
        }
        await _finish(tester, env);
      });

      testWidgets('Video Playlist at $surface', (tester) async {
        useSurface(tester, surface);
        final env = await LibraryTestEnv.create();
        await seedLibrary(env, existingDir: tree.path);
        for (var i = 0; i < 20; i++) {
          await env.library.addToVideoPlaylist(_longVideoPlaylist, [localRef(joinPath([tree.path, 'Movie $i - $longTitle.mp4']))]);
        }
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoVideoPlaylistScreen(name: _longVideoPlaylist, onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
          textScale: surface.textScale,
        ));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('Shuffle'), findsOneWidget);
        await _scrollThrough(tester);

        await tester.pumpWidget(libraryTestApp(
          env,
          DovoVideoPlaylistScreen(name: 'Empty', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
          textScale: surface.textScale,
        ));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('This Video Playlist is empty'), findsOneWidget);
        await _finish(tester, env);
      });
    }
  });

  group('Home', () {
    testWidgets('continue watching menu removes an entry and its resume point', (tester) async {
      useSurface(tester, librarySurfaces.first);
      final env = await LibraryTestEnv.create();
      await seedLibrary(env, existingDir: tree.path);
      final first = env.library.getRecentlyPlayed().first;
      expect(env.session.getResumeInfo(first.id), isNotNull);

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        textScale: 1.35,
      ));
      await pumpFrames(tester);
      await tester.tap(find.tooltip('More').first);
      await pumpFrames(tester);
      expect(find.text('Add to Video Playlist…'), findsOneWidget);
      await tester.ensureVisible(find.text('Remove from history'));
      await tester.pump();
      await tester.tap(find.text('Remove from history'));
      await pumpFrames(tester);

      expect(tester.takeException(), isNull);
      expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), isNot(contains(first.pathOrUri)));
      // Removing from Continue watching keeps per-video watch progress intact.
      expect(env.session.getResumeInfo(first.id), isNotNull);
      expect(find.byKey(const ValueKey('home-continue-watching-see-all')), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('missing files are dimmed and labelled', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await seedLibrary(env, existingDir: tree.path);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      await _openContinueWatching(tester);
      final screenScroll = find.descendant(
        of: find.byKey(homeDestinationScreenKey(HomeDestination.continueWatching)),
        matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(find.text('File not found'), 300, scrollable: screenScroll);
      final subtitle = find.text('File not found');
      expect(subtitle, findsOneWidget);
      double opacityOf(Finder finder) {
        var opacity = 1.0;
        tester.element(finder).visitAncestorElements((element) {
          final widget = element.widget;
          if (widget is Opacity) opacity *= widget.opacity;
          return true;
        });
        return opacity;
      }

      final row = find.ancestor(of: subtitle, matching: find.byType(HomeMediaCard)).first;
      final title = find.descendant(of: row, matching: find.textContaining('Missing Movie'));
      final leading = find.descendant(of: row, matching: find.byWidgetPredicate((w) => w is Icon)).first;
      expect(opacityOf(leading), lessThan(1));
      for (final text in [subtitle, title]) {
        expect(opacityOf(text), 1.0);
        final color = tester.widget<Text>(text).style!.color!;
        expect(DovoColors.contrastRatio(color, DovoColors.surface), greaterThanOrEqualTo(4.5));
      }
      await _finish(tester, env);
    });

    testWidgets('clips under a minute show their length in seconds', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      final clip = localRef(joinPath([seasonPath, 'Show.S01E01.$longTitle.mkv']));
      await env.library.recordPlayed(clip);
      await env.library.updateHistoryDuration(clip.pathOrUri, const Duration(seconds: 10));
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      expect(find.text('10s'), findsOneWidget);
      expect(find.text('1m'), findsNothing);
      await _finish(tester, env);
    });

    testWidgets('new Video Playlist prompt validates live, creates, and opens the Video Playlist', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await env.library.createVideoPlaylist('Movies');
      String? opened;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (name) => opened = name),
      ));
      await pumpFrames(tester);
      // New video playlist is the Videos tab's row under the video playlists.
      await tapHomeTab(tester, HomeTab.videos);
      await pumpFrames(tester);
      await tester.tap(find.text('New Video Playlist'));
      await pumpFrames(tester);
      await tester.enterText(find.byType(EditableText), 'movies');
      await tester.tap(find.text('Create'));
      await pumpFrames(tester);
      expect(find.text('That name is already used by another Video Playlist.'), findsOneWidget);

      await tester.enterText(find.byType(EditableText), 'Anime');
      await pumpFrames(tester);
      expect(find.textContaining('already used'), findsNothing);
      await tester.tap(find.text('Create'));
      await pumpFrames(tester);
      expect(opened, 'Anime');
      expect(env.library.getSavedVideoPlaylistNames(), ['Movies', 'Anime']);
      expect(find.text('Anime'), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('deleting a Video Playlist asks first and keeps the videos', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await env.library.createVideoPlaylist('Movies');
      await env.library.addToVideoPlaylist('Movies', [localRef(joinPath([tree.path, 'Movie 1 - $longTitle.mp4']))]);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      await tester.tap(find.tooltip('More'));
      await pumpFrames(tester);
      await tester.tap(find.text('Delete'));
      await pumpFrames(tester);
      expect(find.text('"Movies" will be deleted. The videos stay on disk.'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Delete'));
      await pumpFrames(tester);
      expect(env.library.getSavedVideoPlaylistNames(), isEmpty);
      // The Home hides the now-empty Video playlists section (DESIGN_SYSTEM §10.3).
      expect(find.text('Movies'), findsNothing);
      expect(find.text('Video Playlists'), findsNothing);
      expect(File(joinPath([tree.path, 'Movie 1 - $longTitle.mp4'])).existsSync(), isTrue);
      await _finish(tester, env);
    });

    testWidgets('add to Video Playlist sheet adds once and reports duplicates', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await seedLibrary(env, existingDir: tree.path);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      final first = env.library.getRecentlyPlayed().first;

      Future<void> addFirstTo(String videoPlaylist) async {
        await tester.tap(find.tooltip('More').first);
        await pumpFrames(tester);
        await tester.tap(find.text('Add to Video Playlist…'));
        await pumpFrames(tester);
        await tester.tap(find.text(videoPlaylist).last);
        await pumpFrames(tester);
      }

      expect(env.library.getVideoPlaylist('Empty'), isEmpty);
      await addFirstTo('Empty');
      expect(env.library.getVideoPlaylist('Empty').map((m) => m.pathOrUri), [first.pathOrUri]);
      expect(find.text('Added to Empty'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));

      await addFirstTo('Empty');
      expect(env.library.getVideoPlaylist('Empty'), hasLength(1));
      expect(find.text('Already in Empty'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });

    testWidgets('mobile hides On This Device and shows user-linked folders cleanly', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final support = Directory.systemTemp.createTempSync('dovo_support_');
      addTearDown(() => support.deleteSync(recursive: true));
      final env = await LibraryTestEnv.create(
        storage: LibraryStorage(isMobile: true, supportDirectory: () async => support),
      );
      await env.library.addFolder(tree.path);
      String? opened;
      await tester.runAsync(() async {
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (path) => opened = path, onOpenVideoPlaylist: (_) {}),
        ));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await pumpFrames(tester);
      await _scrollThrough(tester);

      expect(find.text('On This Device'), findsNothing);
      expect(find.text('Files app › On My iPhone › Dovo'), findsNothing);
      expect(_iconIn(tree.path, DovoIcons.folderVideo), findsOneWidget);

      await tester.tap(find.text(tree.path));
      await tester.pump();
      expect(opened, tree.path);
      await _finish(tester, env);
    });
  });

  group('Home glyphs', () {
    testWidgets('the quick actions and the Import menu draw the folder glyphs', (tester) async {
      useSurface(tester, librarySurfaces[4]);
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        platform: TargetPlatform.macOS,
      ));
      await pumpFrames(tester);
      expect(
        find.descendant(
          of: find.ancestor(of: find.text('Open file'), matching: find.byType(DovoPressable)).first,
          matching: find.byWidgetPredicate((w) => w is DovoIcon && w.icon == DovoIcons.file),
        ),
        findsOneWidget,
      );
      expect(find.text('Open folder'), findsNothing);
      // The empty Home hides the empty Folders section; Add folder is a row of the Import menu.
      expect(find.text('No folders yet'), findsNothing);
      await tester.tap(find.tooltip(HomeChromeLabels.import));
      await pumpFrames(tester);
      expect(_iconIn('Add folder', DovoIcons.folderAdd), findsOneWidget);
      expect(_iconIn('Open file', DovoIcons.file), findsWidgets);
      expect(_iconIn('Open link', DovoIcons.link), findsWidgets);
      expect(find.text('Open folder'), findsNothing);
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });

    testWidgets('the folder menu opens with the open-folder glyph and removes with its own icon', (tester) async {
      useSurface(tester, librarySurfaces[4]);
      final env = await LibraryTestEnv.create();
      await env.library.addFolder(tree.path);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        platform: TargetPlatform.macOS,
      ));
      await pumpFrames(tester);
      final more = find.descendant(
        of: find.ancestor(of: find.text(tree.path), matching: find.byType(DovoPressable)).first,
        matching: find.tooltip('More'),
      );
      await tester.scrollUntilVisible(more, 300, scrollable: find.byType(Scrollable).first);
      await tester.tap(more);
      await pumpFrames(tester);
      expect(find.byWidgetPredicate((w) => w is DovoIcon && w.icon == DovoIcons.folderOpen), findsWidgets);

      await tester.tap(find.text('Remove from library'));
      await pumpFrames(tester);
      // The confirm keeps the menu entry's metaphor; the slashed folder means "can't open".
      expect(find.descendant(of: find.byType(DovoDialog), matching: find.byIcon(DovoIcons.removeCircle)),
          findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is DovoIcon && w.icon == DovoIcons.folderOff), findsNothing);
      await tester.tap(find.text('Cancel'));
      await pumpFrames(tester);
      expect(env.library.getFolders().map((f) => f.path), contains(tree.path));
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });
  });

  group('Folder', () {
    testWidgets('lists subfolders first, then videos, and plays from the tapped one', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await env.library.addFolder(tree.path);
      var played = 0;
      String? openedFolder;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoFolderScreen(
          path: tree.path,
          onBack: () {},
          onOpenFolder: (path) => openedFolder = path,
          onOpenPlayer: () => played++,
        ),
        overrides: listingOverrides(),
      ));
      await pumpFrames(tester);

      final folderTop = tester.getTopLeft(find.text('Season 1')).dy;
      final videoTop = tester.getTopLeft(find.text(rootListing.media.first.title)).dy;
      expect(folderTop, lessThan(videoTop));
      expect(find.text('9 videos'), findsOneWidget);
      expect(_iconIn('Season 1', DovoIcons.folder), findsOneWidget);

      await tester.tap(find.text('Season 1'));
      expect(openedFolder, seasonPath);

      await tester.tap(find.text(rootListing.media[1].title));
      await pumpFrames(tester);
      expect(played, 1);
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoFolderScreen)));
      final queue = container.read(queueControllerProvider);
      expect(queue.items.length, rootListing.media.length);
      expect(queue.currentIndex, 1);
      await _finish(tester, env);
    });

    testWidgets('breadcrumb on wide screens jumps to an ancestor', (tester) async {
      useSurface(tester, librarySurfaces[4]);
      final env = await LibraryTestEnv.create();
      await env.library.addFolder(tree.path);
      String? jumped;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoFolderScreen(
          path: seasonPath,
          onBack: () {},
          onOpenFolder: (_) {},
          onJumpToFolder: (path) => jumped = path,
          onOpenPlayer: () {},
        ),
        overrides: listingOverrides(),
        platform: TargetPlatform.macOS,
      ));
      await pumpFrames(tester);
      final rootLabel = env.library.getFolders().single.label;
      expect(_iconIn(rootLabel, DovoIcons.folderVideo, within: DovoButton), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, rootLabel));
      expect(jumped, tree.path);
      expect(find.text('S01E01'), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('reads the disk and shows unreadable folders as an empty state', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      final missing = joinPath([tree.path, 'does-not-exist']);
      await tester.runAsync(() async {
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoFolderScreen(path: missing, onBack: () {}, onOpenFolder: (_) {}, onOpenPlayer: () {}),
        ));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await pumpFrames(tester);
      expect(find.text("Can't open this folder"), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(_iconIn("Can't open this folder", DovoIcons.folderOff, within: DovoEmptyState), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.runAsync(() async {
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoFolderScreen(
            key: const ValueKey('season'),
            path: seasonPath,
            onBack: () {},
            onOpenFolder: (_) {},
            onOpenPlayer: () {},
          ),
        ));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await pumpFrames(tester);
      expect(find.text('Play all'), findsOneWidget);
      expect(find.text('S01E01'), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('empty folder shows No videos here message cleanly', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final emptyDir = Directory.systemTemp.createTempSync('dovo_empty_folder_');
      addTearDown(() => emptyDir.deleteSync(recursive: true));
      final env = await LibraryTestEnv.create();
      await tester.runAsync(() async {
        await tester.pumpWidget(libraryTestApp(
          env,
          DovoFolderScreen(path: emptyDir.path, onBack: () {}, onOpenFolder: (_) {}, onOpenPlayer: () {}),
        ));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await pumpFrames(tester);
      expect(find.text('No videos here'), findsOneWidget);
      expect(find.text('This folder has no videos or subfolders.'), findsOneWidget);
      expect(find.textContaining('On My iPhone › Dovo'), findsNothing);
      await _finish(tester, env);
    });
  });

  group('Video Playlist', () {
    Future<LibraryTestEnv> videoPlaylistEnv() async {
      final env = await LibraryTestEnv.create();
      await env.library.createVideoPlaylist('Mix');
      await env.library.addToVideoPlaylist('Mix', [
        for (var i = 1; i <= 4; i++) localRef(joinPath([tree.path, 'Movie $i - $longTitle.mp4'])),
      ]);
      return env;
    }

    List<String> titles(LibraryTestEnv env) => env.library.getVideoPlaylist('Mix').map((m) => m.title).toList();

    testWidgets('hold and drag reorders the Video Playlist without a drag handle icon', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await videoPlaylistEnv();
      final before = titles(env);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(name: 'Mix', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
      ));
      await pumpFrames(tester);

      expect(find.byIcon(DovoIcons.dragHandle), findsNothing);
      final firstRow = find.text(before[0]);
      final secondRow = find.text(before[1]);
      final rowHeight = tester.getCenter(secondRow).dy - tester.getCenter(firstRow).dy;
      final gesture = await tester.startGesture(tester.getCenter(firstRow));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      for (var i = 0; i < 8; i++) {
        await gesture.moveBy(Offset(0, rowHeight * 0.25));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await pumpFrames(tester);

      expect(tester.takeException(), isNull);
      expect(titles(env), [before[1], before[2], before[0], before[3]]);
      await _finish(tester, env);
    });

    testWidgets('watched videos in playlists and folders show progress ring on 3-dots instead of progress bar',
        (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await videoPlaylistEnv();
      final item = localRef(joinPath([tree.path, 'Movie 1 - $longTitle.mp4']));
      await env.session.saveResumePosition(
        item.id,
        const Duration(minutes: 15),
        const Duration(minutes: 60),
      );
      await env.library.addFolder(tree.path);

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(name: 'Mix', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
      ));
      await pumpFrames(tester);

      final titleText = tester.widget<Text>(find.text('Movie 1 - $longTitle.mp4'));
      expect(titleText.maxLines, 1);

      final playlistRings = tester.widgetList<DovoProgressRing>(find.byType(DovoProgressRing)).toList();
      expect(playlistRings.where((r) => (r.progress ?? 0) > 0).map((r) => r.progress), [closeTo(0.25, 1e-6)]);
      expect(playlistRings.first.diameter, DovoSpacing.xxl);
      expect(
        tester
            .widget<DovoIconButton>(
              find.descendant(of: find.byType(DovoProgressRing).first, matching: find.byType(DovoIconButton)),
            )
            .size,
        DovoSpacing.xxl,
      );

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoFolderScreen(
          path: tree.path,
          onBack: () {},
          onOpenFolder: (_) {},
          onOpenPlayer: () {},
        ),
      ));
      for (var i = 0; i < 20 && find.text('Movie 1 - $longTitle.mp4').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await pumpFrames(tester);
      }

      final folderRings = tester.widgetList<DovoProgressRing>(find.byType(DovoProgressRing)).toList();
      expect(folderRings.where((r) => (r.progress ?? 0) > 0).map((r) => r.progress), [closeTo(0.25, 1e-6)]);
      await _finish(tester, env);
    });

    testWidgets('playlist rings reflect live playback at 1s and keep a 100% Watched ring on completion',
        (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await videoPlaylistEnv();
      final item = env.library.getVideoPlaylist('Mix').first;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(name: 'Mix', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
      ));
      await pumpFrames(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(DovoVideoPlaylistScreen)));
      await container.read(playerControllerProvider.notifier).openMedia(item);
      env.engine.emitMockSnapshot(const PlayerSnapshot(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 2),
        duration: Duration(seconds: 100),
      ));
      await pumpFrames(tester, count: 2);

      var rings = tester.widgetList<DovoProgressRing>(find.byType(DovoProgressRing)).toList();
      expect(rings.first.progress, closeTo(0.02, 1e-6));

      env.engine.emitMockSnapshot(const PlayerSnapshot(
        status: PlaybackStatus.ended,
        position: Duration(seconds: 100),
        duration: Duration(seconds: 100),
      ));
      await pumpFrames(tester, count: 3);

      rings = tester.widgetList<DovoProgressRing>(find.byType(DovoProgressRing)).toList();
      expect(rings.first.progress, 1.0);
      expect(find.text('Watched'), findsOneWidget);

      // Clearing watch progress from the row menu clears the ring cleanly.
      await tester.tap(find.tooltip('More').first);
      await pumpFrames(tester);
      expect(find.text('Clear watch progress'), findsOneWidget);
      await tester.tap(find.text('Clear watch progress'));
      await pumpFrames(tester);
      rings = tester.widgetList<DovoProgressRing>(find.byType(DovoProgressRing)).toList();
      expect(rings.first.progress ?? 0, 0);
      expect(find.text('Watched'), findsNothing);
      await _finish(tester, env);
    });

    testWidgets('Home Video Playlist mosaic shows video thumbnails and playlist icon fallbacks when under 4 items',
        (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      final m1 = localRef(joinPath([tree.path, 'Movie 1 - $longTitle.mp4']));
      final m2 = localRef(joinPath([tree.path, 'Movie 2 - $longTitle.mp4']));
      await env.library.createVideoPlaylist('Short Mix');
      await env.library.addToVideoPlaylist('Short Mix', [m1, m2]);

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);

      final card = find.byKey(const ValueKey('home-video-playlist-Short Mix'));
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byType(LibraryThumbnail)), findsNWidgets(2));
      expect(find.descendant(of: card, matching: find.byIcon(DovoIcons.videoPlaylist)), findsNWidgets(4));
      await _finish(tester, env);
    });

    testWidgets('Home Video Playlist mosaic shows +3 badge on 4th thumb for 7-item playlist and playlist screen shows thumbnails',
        (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      final refs = <MediaRef>[
        for (var i = 1; i <= 7; i++)
          localRef(joinPath([tree.path, 'Season 1', 'Show.S01E0$i.$longTitle.mkv'])),
      ];
      await env.library.createVideoPlaylist('Seven Mix');
      await env.library.addToVideoPlaylist('Seven Mix', refs);

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);

      final card = find.byKey(const ValueKey('home-video-playlist-Seven Mix'));
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byType(LibraryThumbnail)), findsNWidgets(4));
      expect(find.descendant(of: card, matching: find.text('+3')), findsOneWidget);

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(name: 'Seven Mix', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
      ));
      await pumpFrames(tester);
      expect(find.byType(LibraryThumbnail), findsWidgets);
      await _finish(tester, env);
    });

    testWidgets('row menu removes an item; rename and delete go through the top bar menu', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await videoPlaylistEnv();
      String? renamedTo;
      var backs = 0;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(
          name: 'Mix',
          onBack: () => backs++,
          onOpenPlayer: () {},
          onRenamed: (name) => renamedTo = name,
        ),
      ));
      await pumpFrames(tester);

      await tester.tap(find.tooltip('More').first);
      await pumpFrames(tester);
      await tester.tap(find.text('Remove from Video Playlist'));
      await pumpFrames(tester);
      expect(env.library.getVideoPlaylist('Mix'), hasLength(3));

      await tester.tap(find.tooltip('Video Playlist options'));
      await pumpFrames(tester);
      await tester.tap(find.text('Rename'));
      await pumpFrames(tester);
      await tester.enterText(find.byType(EditableText), 'Late Night');
      await tester.tap(find.widgetWithText(DovoButton, 'Rename'));
      await pumpFrames(tester);
      expect(renamedTo, 'Late Night');
      expect(env.library.getVideoPlaylist('Late Night'), hasLength(3));
      expect(find.text('Late Night'), findsOneWidget);

      await tester.tap(find.tooltip('Video Playlist options'));
      await pumpFrames(tester);
      await tester.tap(find.text('Delete Video Playlist'));
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(DovoButton, 'Delete'));
      await pumpFrames(tester);
      expect(backs, 1);
      expect(env.library.getSavedVideoPlaylistNames(), isEmpty);
      expect(find.text('Video Playlist not found'), findsNothing);
      await _finish(tester, env);
    });

    testWidgets('add link validates and appends a stream', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await videoPlaylistEnv();
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoVideoPlaylistScreen(name: 'Mix', onBack: () {}, onOpenPlayer: () {}, onRenamed: (_) {}),
      ));
      await pumpFrames(tester);
      // Add link sits in the header's ⋯ menu.
      await tester.tap(find.descendant(of: find.byType(DovoLibraryTopBar), matching: find.byIcon(DovoIcons.more)));
      await pumpFrames(tester);
      await tester.tap(find.text('Add link'));
      await pumpFrames(tester);
      await tester.enterText(find.byType(EditableText), 'javascript:alert(1)');
      await tester.tap(find.widgetWithText(DovoButton, 'Add'));
      await pumpFrames(tester);
      expect(find.text(MediaUrl.validationError('javascript:alert(1)')!), findsOneWidget);

      await tester.enterText(find.byType(EditableText), 'https://cdn.example.com/live/master.m3u8');
      await tester.tap(find.widgetWithText(DovoButton, 'Add'));
      await pumpFrames(tester);
      final items = env.library.getVideoPlaylist('Mix');
      expect(items, hasLength(5));
      expect(items.last.isRemote, isTrue);
      expect(find.text('Added to Mix'), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('Now Playing card displays error state on failure and clear button dismisses card', (tester) async {
      final env = await LibraryTestEnv.create();
      final engine = FakePlaybackEngine();
      await engine.initialize();
      final item = remoteRef('https://example.com/stream.m3u8');

      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        overrides: [
          playbackEngineProvider.overrideWithValue(engine),
        ],
      ));
      await pumpFrames(tester);

      final container = ProviderScope.containerOf(tester.element(find.byType(DovoHomeScreen)));
      await container.read(queueControllerProvider.notifier).playFrom([item]);
      await pumpFrames(tester);

      expect(find.text('Now playing'), findsOneWidget);
      expect(find.tooltip('Clear'), findsOneWidget);

      // Simulate player error
      engine.emitMockError(const UnsupportedFormat('stream.m3u8', details: 'Unrecognized'));
      await pumpFrames(tester);

      expect(find.text("Couldn't play"), findsOneWidget);
      expect(find.tooltip('Retry'), findsOneWidget);
      expect(find.byIcon(DovoIcons.error), findsWidgets);

      // Tap Clear to dismiss
      await tester.tap(find.tooltip('Clear'));
      await pumpFrames(tester);

      expect(find.text("Couldn't play"), findsNothing);
      expect(find.text('Now playing'), findsNothing);

      await engine.dispose();
      await _finish(tester, env);
    });
  });

  group('Home hub (HOM-06)', () {
    testWidgets('tapping the Now Playing card returns to the player (HOM-06, P-1)', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      var opened = 0;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () => opened++, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      final item = remoteRef('https://example.com/stream.m3u8');
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoHomeScreen)));
      await container.read(queueControllerProvider.notifier).playFrom([item]);
      await pumpFrames(tester);
      await tester.tap(find.text('Now playing'));
      await pumpFrames(tester);
      expect(opened, 1);
      expect(container.read(queueControllerProvider).items, [item]);
      await _finish(tester, env);
    });

    testWidgets('See all opens Continue watching screen with multi-select Remove and Clear all', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      await seedLibrary(env, existingDir: tree.path);
      final seeded = env.library.getRecentlyPlayed();
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      expect(find.textContaining('Missing Movie'), findsNothing);

      // Home caps preview at 6 without a bottom Show all / Show less button.
      expect(find.textContaining('Show all'), findsNothing);
      expect(find.text('Show less'), findsNothing);
      await _openContinueWatching(tester);

      final screen = find.byKey(homeDestinationScreenKey(HomeDestination.continueWatching));
      final screenScroll = find.descendant(of: screen, matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.textContaining('Missing Movie'), 300, scrollable: screenScroll);
      expect(find.textContaining('Missing Movie'), findsOneWidget);
      await tester.drag(screenScroll, const Offset(0, 800));
      await tester.pumpAndSettle();

      // Multi-select mode: Select -> pick 2 items -> Remove removes both while keeping resume info.
      // Verify bottom safe area (e.g. iPhone Home Indicator) is preserved and not stripped by Scaffold.
      tester.view.padding = const FakeViewPadding(bottom: 34.0);
      addTearDown(tester.view.resetPadding);
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('continue-watching-selection-bar')), findsOneWidget);
      expect(find.text('Tap items to select'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('continue-watching-item-${seeded[0].pathOrUri}')));
      await tester.tap(find.byKey(ValueKey('continue-watching-item-${seeded[1].pathOrUri}')));
      await tester.pumpAndSettle();
      final removeBottom = tester.getBottomLeft(find.byKey(const ValueKey('continue-watching-selection-remove'))).dy;
      final barBottom = tester.getBottomLeft(find.byKey(const ValueKey('continue-watching-selection-bar'))).dy;
      expect(barBottom - removeBottom, greaterThanOrEqualTo(34.0 + DovoSpacing.md));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('continue-watching-selection-bar')),
          matching: find.text('2 selected'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('continue-watching-selection-play')), findsOneWidget);
      expect(find.byKey(const ValueKey('continue-watching-selection-clear-progress')), findsOneWidget);
      final removeBtn = find.byKey(const ValueKey('continue-watching-selection-remove'));
      await tester.ensureVisible(removeBtn);
      await tester.pumpAndSettle();
      await tester.tap(removeBtn);
      await tester.pumpAndSettle();
      final remaining = env.library.getRecentlyPlayed();
      expect(remaining.length, seeded.length - 2);
      expect(remaining.map((m) => m.pathOrUri), isNot(contains(seeded[0].pathOrUri)));
      expect(remaining.map((m) => m.pathOrUri), isNot(contains(seeded[1].pathOrUri)));
      expect(env.session.getResumeInfo(seeded[0].id), isNotNull);

      // Select all -> Deselect all -> Cancel selection.
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('continue-watching-select-all')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('continue-watching-selection-bar')),
          matching: find.text('${remaining.length} selected'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('continue-watching-select-all')));
      await tester.pumpAndSettle();
      expect(find.text('Tap items to select'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('continue-watching-select-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('continue-watching-selection-bar')), findsNothing);

      // Clear all empties Continue watching and shows empty state.
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear all').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(DovoButton, 'Clear').last);
      await tester.pumpAndSettle();
      expect(env.library.getRecentlyPlayed(), isEmpty);
      expect(find.text('Nothing in Continue watching'), findsOneWidget);

      await tester.tap(find.descendant(of: screen, matching: find.tooltip('Back')));
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      expect(find.text('Continue watching'), findsNothing);
      await _finish(tester, env);
    });

    testWidgets('Open link plays every network protocol (HOM-06, P-7)', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      var opened = 0;
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () => opened++, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
      ));
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoHomeScreen)));
      const links = [
        'http://media.example.com/feature.mp4',
        'https://cdn.example.com/live/master.m3u8',
        'rtsp://camera.example.com:554/stream1',
        'rtmp://live.example.com/app/key',
        'srt://ingest.example.com:9000',
        'udp://239.0.0.1:1234',
        'rtp://239.0.0.2:5004',
        'mms://broadcast.example.com/live',
      ];
      for (final link in links) {
        await _tapQuickAction(tester, 'Open link');
        await tester.enterText(find.byType(EditableText), link);
        await tester.tap(find.widgetWithText(DovoButton, 'Open'));
        await pumpFrames(tester);
        expect(container.read(queueControllerProvider).items, [MediaUrl.tryParse(link)!], reason: link);
      }
      expect(opened, links.length);
      await _finish(tester, env);
    });
  });
}
