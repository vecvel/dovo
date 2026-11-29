// OWNER: S2-W
// EXTENDED: S3-W (from S3 the Home also shows Documents and a document opens in the viewer router;
// test/v12/wiring/s3_wiring_test.dart covers the S3 wiring itself.)
//
// BUILD_PLAN v1.2 §1A, S2 gate "Wiring and legal": the S2 features (Photos & Files Home) are
// reachable in the real app (DovoApp with the app router):
//
// * the library opens under the support directory, the import, organise, selection,
//   photo-viewer and thumbnail providers are installed; the Home shows Home, Videos, Photos (and
//   Documents from S3; DESIGN_SYSTEM §10.2) with Continue watching and Folders on Home, the Import
//   and "Search everything" row, the filter's Show: All lists every file from the store, See all
//   switches tabs and folder requests push the Folders screen; Settings shows Library storage
//   after Privacy;
// * the Home with the S2 slots and Settings with Library storage don't overflow at 280-1280 px and
//   text scale 0.85-1.35.

// The root package reaches the library through dovo_features in its fixtures.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:io';

import 'package:dovo/app.dart';
import 'package:dovo/router/app_router.dart';
import 'package:dovo/wiring/documents_wiring.dart' show s3DocumentsShown;
import 'package:dovo/wiring/files_home_wiring.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/desktop/desktop_drop_target.dart';
import 'package:dovo_features/src/library/file_actions/file_actions.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/media_picker.dart' as media_picker;
import 'package:dovo_features/src/library/home/home_tab_host.dart' show HomeTabHost;
import 'package:dovo_features/src/library/import/import_pickers.dart';
import 'package:dovo_features/src/library/import/import_providers.dart';
import 'package:dovo_features/src/library/organise/organise_providers.dart';
import 'package:dovo_features/src/library/photo_viewer/photo_viewer_actions.dart';
import 'package:dovo_features/src/library/selection/selection_bar.dart';
import 'package:dovo_features/src/library/sources/desktop_photos_source.dart';
import 'package:dovo_features/src/more/settings_sections/library_storage_section.dart';
import 'package:dovo_documents/dovo_documents.dart' show DocumentViewer;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:dovo_features/src/library/selection/device_actions.dart' show deviceSelectionGroup;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';

import '../../row_heights_test_utils.dart';
import '../../tooltip_finder.dart';

final Finder _tabStrip = find.byKey(const ValueKey('home-tab-strip'));
final Finder _storageSection = find.byKey(const ValueKey('settings-section-libraryStorage'));
final Finder _privacySection = find.byKey(const ValueKey('settings-section-privacy'));

class _App {
  _App(this.tester, this.env, this.container, this.runtime, this.lib);

  final WidgetTester tester;
  final LibraryTestEnv env;
  final ProviderContainer container;
  final FilesHomeRuntime runtime;
  final FixtureLibrary lib;

  GoRouter get router => GoRouter.of(tester.element(find.byType(Navigator).first));

  Future<void> go(String location) async {
    router.go(location);
    await pumpFrames(tester, count: 10);
  }

  /// Opens the search (taps the field): with an empty query every file shows, in the All grid.
  Future<void> showAll() async {
    await tester.tap(find.byKey(const ValueKey('library-search-field')));
    await pumpFrames(tester, count: 8);
  }

  /// Pushes the screen [destination] the way its See all does.
  Future<void> screen(HomeDestination destination) async {
    FilesHomeState.showScreen(tester.element(_tabStrip), destination);
    await pumpFrames(tester, count: 8);
    expect(tester.takeException(), isNull);
  }

  Future<void> tab(HomeTab tab) async {
    await tapHomeTab(tester, tab);
    await pumpFrames(tester, count: 8);
    expect(tester.takeException(), isNull);
  }

  Future<void> dispose() async {
    DovoToast.dismiss();
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester, count: 6);
    container.dispose();
    await lib.close(tester);
    await env.dispose();
  }
}

/// Boots the app. The S2 runtime is built over an in-process fixture library (seeded by [seed])
/// for [platform]; [roots] records where the wiring opened the store.
Future<_App> _pumpApp(
  WidgetTester tester, {
  double textScale = 1.0,
  TargetPlatform platform = TargetPlatform.iOS,
  Future<void> Function(FixtureLibrary lib)? seed,
  List<String>? roots,
  List<Override> overrides = const [],
}) async {
  final env = await LibraryTestEnv.create();
  final lib = await FixtureLibrary.open(tester);
  if (seed != null) await seed(lib);
  final support = Directory.systemTemp.path;
  final runtime = (await tester.runAsync(() => filesHomeOverrides(
        prefs: env.prefs,
        platform: platform,
        directories: FilesHomeDirectories(support: support, cache: Directory.systemTemp.path),
        openStore: (root, _) async {
          roots?.add(root);
          return lib.store;
        },
        openThumbnails: (_) async => throw const FileSystemException('no thumbnails in tests'),
        observeLifecycle: false,
      )))!;
  final container = ProviderContainer(overrides: [...env.overrides, ...runtime.overrides, ...overrides]);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const DovoApp()));
  await pumpFrames(tester);
  return _App(tester, env, container, runtime, lib);
}

Future<void> _seedMixed(FixtureLibrary lib, WidgetTester tester) async {
  for (final name in ['Beach.jpg', 'Holiday.mp4', 'Report.pdf']) {
    await lib.add(tester, name);
    lib.now = lib.now.add(const Duration(minutes: 1));
  }
}

void main() {
  group('the runtime', () {
    testWidgets('opens the library under the support directory and installs the S2 providers', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final roots = <String>[];
      final app = await _pumpApp(tester, roots: roots);
      expect(roots, [libraryRootIn(Directory.systemTemp.path, LibraryRootStyle.appSupport)]);
      final c = app.container;
      expect(c.read(libraryStoreProvider), same(app.lib.store));
      expect(c.read(importServiceProvider), isNotNull);
      expect(c.read(importPickerProvider), isA<NativeImportPicker>());
      expect(c.read(importStagingDirectoryProvider), endsWith('import_staging'));
      expect(c.read(importExtraCopiersProvider).single, isA<NativeImportCopier>());
      expect(c.read(sortPreferenceStoreProvider), isA<PrefsSortPreferenceStore>());
      // The device group gives photos straight from the device's library Import and Share (owner 2026-11-23).
      expect(c.read(selectionActionGroupsProvider), [mediaSelectionGroup, deviceSelectionGroup, fileSelectionGroup]);
      expect(c.read(photoViewerHooksProvider).share, isNotNull, reason: 'iOS has a share sheet');
      expect(c.read(fileOutPortProvider), isA<NativeFileOut>());
      expect(app.runtime.thumbnails, isNull, reason: 'a failed thumbnail cache leaves the Home usable');
      await app.dispose();
    });

    testWidgets('Android keeps the library under filesDir/library', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final roots = <String>[];
      final app = await _pumpApp(tester, roots: roots, platform: TargetPlatform.android);
      expect(roots.single, endsWith('${Platform.pathSeparator}library'));
      await app.dispose();
    });

    testWidgets('Windows and Linux get the DovoPlatform.files picker and the save-dialog port, no share', (tester) async {
      useSurface(tester, const TestSurface(Size(1280, 800), 1.0));
      final app = await _pumpApp(tester, platform: TargetPlatform.linux);
      final c = app.container;
      expect(c.read(importPickerProvider), isA<CallbackImportPicker>());
      expect(c.read(importExtraCopiersProvider), isEmpty);
      expect(c.read(fileOutPortProvider), isA<DesktopFileOut>());
      await app.dispose();
    });

    test('a library that fails to open leaves the store out', () async {
      final runtime = await filesHomeOverrides(
        prefs: (await LibraryTestEnv.create()).prefs,
        platform: TargetPlatform.iOS,
        directories: FilesHomeDirectories(support: Directory.systemTemp.path, cache: Directory.systemTemp.path),
        openStore: (_, __) async => throw const FileSystemException('locked'),
        openThumbnails: (_) async => throw const FileSystemException('none'),
        observeLifecycle: false,
      );
      expect(runtime.store, isNull);
      expect(runtime.overrides, isNotEmpty);
    });

    test('desktop thumbnails and import staging live in the per-app cache, not the system temp folder', () async {
      final sep = Platform.pathSeparator;
      final appCache = '${sep}home${sep}u$sep.cache${sep}app.dovo';
      final support = '${sep}home${sep}u$sep.local${sep}share${sep}app.dovo';
      for (final platform in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS]) {
        final cache = await FilesHomeDirectories.cacheFor(
          platform: platform,
          support: support,
          temporary: Directory.systemTemp.path,
          appCacheDirectories: () async => [Directory(appCache)],
        );
        expect(cache, appCache, reason: '$platform');
        expect(cache, isNot(startsWith(Directory.systemTemp.path)), reason: '$platform');
        final dirs = FilesHomeDirectories(support: support, cache: cache);
        expect(dirs.importStaging, '$appCache${sep}dovo${sep}import_staging');

        final thumbRoots = <String>[];
        await filesHomeOverrides(
          prefs: (await LibraryTestEnv.create()).prefs,
          platform: platform,
          directories: dirs,
          openStore: (_, __) async => throw const FileSystemException('none'),
          openThumbnails: (dir) async {
            thumbRoots.add(dir);
            throw const FileSystemException('none');
          },
          observeLifecycle: false,
        );
        expect(thumbRoots, [appCache], reason: '$platform');

        // No per-app cache folder: fall back under the support directory, never the system temp.
        final fallback = await FilesHomeDirectories.cacheFor(
          platform: platform,
          support: support,
          temporary: Directory.systemTemp.path,
          appCacheDirectories: () async => const [],
        );
        expect(fallback, '$support${sep}cache', reason: '$platform');
      }
    });

    test('iOS and Android keep the app cache path_provider gives as temporary', () async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
        final cache = await FilesHomeDirectories.cacheFor(
          platform: platform,
          support: '/s',
          temporary: '/app/Library/Caches',
          appCacheDirectories: () async => [Directory('/other')],
        );
        expect(cache, '/app/Library/Caches', reason: '$platform');
      }
    });

    test('library entries become the media items the selection and file menu take', () {
      FileEntry entry(String name, FileKind kind, {String? sub}) => FileEntry(
            id: EntryId.parse('fe_0123456789abcdef'),
            folderId: FolderId.parse('fd_0123456789abcdef'),
            displayName: name,
            kind: kind,
            subKind: sub,
            sizeBytes: 3,
            addedAt: DateTime.utc(2026),
            modifiedAt: DateTime.utc(2026),
            sourceHint: SourceHint.files,
          );
      expect(mediaItemOfEntry(entry('a.jpg', FileKind.photo), '/l/a.jpg'), isA<PhotoMediaItem>().having((p) => p.mimeType, 'mime', 'image/jpeg'));
      expect(mediaItemOfEntry(entry('a.mp4', FileKind.video), '/l/a.mp4'), isA<VideoMediaItem>().having((v) => v.uri, 'uri', '/l/a.mp4'));
      expect(mediaItemOfEntry(entry('a.pdf', FileKind.document, sub: 'pdf'), '/l/a.pdf'),
          isA<DocumentItem>().having((d) => d.docKind, 'kind', DocumentKind.pdf));
      expect(mediaItemOfEntry(entry('a.zip', FileKind.other), '/l/a.zip'), isA<DocumentItem>());
    });
  });

  group('the Home in the app', () {
    testWidgets('tabs are Home, Videos, Photos, and Documents from S3', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
      final app = await _pumpApp(tester);
      expect(find.byType(FilesHome), findsOneWidget);
      expect(_tabStrip, findsOneWidget);
      for (final tab in [HomeTab.home, HomeTab.videos, HomeTab.photos]) {
        expect(find.byKey(homeTabKey(tab)), findsOneWidget, reason: tab.name);
      }
      expect(find.byKey(homeTabKey(HomeTab.documents)), findsOneWidget, reason: 'S3-W shows Documents');
      expect(tester.widget<HomeTabHost>(find.byType(HomeTabHost)).tabs, HomeTab.values, reason: 'four tabs');
      // The editor is not wired in tests: no Projects row on the Videos tab.
      await app.tab(HomeTab.videos);
      expect(find.byKey(const ValueKey('home-projects-row')), findsNothing);
      await app.tab(HomeTab.home);
      expect(s2DocumentsShown, isFalse, reason: "HOM-18's package default");
      expect(s3DocumentsShown, isTrue);
      // The top bar holds Import (+) (Open file / link and Import to Dovo…) and, under
      // the title, the search field (DESIGN_SYSTEM §10.1); the Home tab has nothing to sort, so
      // its Sort and filter button is hidden.
      expect(find.byKey(const ValueKey('home-import')), findsOneWidget);
      expect(find.byKey(const ValueKey('s2-search')), findsOneWidget);
      expect(find.text('Search everything'), findsOneWidget);
      expect(find.byKey(const ValueKey('home-filter')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('home-import')));
      await pumpFrames(tester);
      // (The empty library also shows Open file / link in its one empty state.)
      for (final label in [HomeChromeLabels.importToLibrary, 'Open file', 'Open link']) {
        expect(find.text(label), findsWidgets, reason: label);
      }
      await tester.tapAt(Offset.zero);
      await pumpFrames(tester);
      await app.dispose();
    });

    testWidgets('Show: All reads the store; a document opens in the viewer (S3)', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 1400), 1.0));
      final app = await _pumpApp(tester, seed: (lib) => _seedMixed(lib, tester));
      await app.showAll();
      expect(find.text('Beach.jpg'), findsOneWidget);
      expect(find.text('Holiday.mp4'), findsOneWidget);
      expect(find.text('Report.pdf'), findsOneWidget);
      await tester.tap(find.text('Report.pdf'));
      await pumpFrames(tester, count: 8);
      expect(find.byType(DocumentViewer), findsOneWidget, reason: 'S3: the viewer router, not the file menu');
      expect(tester.takeException(), isNull);
      await app.dispose();
    });

    testWidgets('the Folders screen shows the Dovo folders next to the linked ones', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 1400), 1.0));
      final app = await _pumpApp(tester, seed: (lib) => _seedMixed(lib, tester));
      await app.screen(HomeDestination.folders);
      expect(find.byKey(homeDestinationScreenKey(HomeDestination.folders)), findsOneWidget);
      expect(find.text('Dovo folders'), findsWidgets);
      expect(find.textContaining('Recently deleted'), findsWidgets);
      await app.dispose();
    });

    testWidgets('Home exposes Dovo Folders section + See all and Recently deleted without linked desktop folders', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 1400), 1.0));
      media_picker.canPickFoldersOverride = false;
      addTearDown(() => media_picker.canPickFoldersOverride = null);
      late FolderId trips;
      late FolderId japan;
      late FileEntry photoInTrips;
      final app = await _pumpApp(tester, seed: (lib) async {
        await _seedMixed(lib, tester);
        trips = (await tester.runAsync(() => lib.store.write((w, now) => w.createFolder('Trips', now: now))))!;
        japan = (await tester.runAsync(() => lib.store.write((w, now) => w.createFolder('Japan', parent: trips, now: now))))!;
        photoInTrips = await lib.add(tester, 'Kyoto.jpg', folder: trips);
      });

      final homeFolders = find.byKey(const ValueKey('home-folders'));
      expect(homeFolders, findsOneWidget);
      expect(find.descendant(of: homeFolders, matching: find.text('Imported')), findsOneWidget);
      expect(find.descendant(of: homeFolders, matching: find.text('Trips')), findsOneWidget);
      expect(find.descendant(of: homeFolders, matching: find.byKey(const ValueKey('recently-deleted-row'))), findsOneWidget);
      expect(find.byKey(const ValueKey('home-folders-see-all')), findsOneWidget);

      // Tapping a Dovo folder on Home opens FoldersTab directly inside that folder with a single titlebar,
      // no redundant top-level breadcrumbs, and properly sized 16:9 + text cards on frame 1.
      final tripsRow = find.descendant(of: homeFolders, matching: find.byKey(ValueKey('dovo-folder-${trips.value}')));
      await tester.ensureVisible(tripsRow);
      await tester.pump();
      await tester.tap(tripsRow);
      await pumpFrames(tester, count: 8);
      final screen = find.byKey(homeDestinationScreenKey(HomeDestination.folders));
      expect(screen, findsOneWidget);
      expect(find.descendant(of: screen, matching: find.tooltip('Back')), findsOneWidget);
      final topBar = find.byKey(const ValueKey('home-screen-top-bar-folders'));
      expect(find.descendant(of: topBar, matching: find.text('Trips')), findsOneWidget);
      expect(find.byKey(const ValueKey('folder-breadcrumbs')), findsNothing);
      final cardFinder = find.byKey(ValueKey('library-entry-${photoInTrips.id.value}'));
      expect(cardFinder, findsOneWidget);
      expect(tester.getSize(cardFinder).height, greaterThan(120));

      // Entering a nested subfolder shows breadcrumbs cleanly.
      await tester.tap(find.byKey(ValueKey('dovo-folder-${japan.value}')));
      await pumpFrames(tester, count: 8);
      expect(find.descendant(of: topBar, matching: find.text('Japan')), findsOneWidget);
      expect(find.byKey(const ValueKey('folder-breadcrumbs')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('folders-up')));
      await pumpFrames(tester, count: 8);
      expect(find.descendant(of: topBar, matching: find.text('Trips')), findsOneWidget);

      // Tapping Back at direct-entry root pops straight back to Home in one tap.
      await tester.tap(find.byKey(const ValueKey('folders-up')));
      await pumpFrames(tester, count: 8);
      expect(screen, findsNothing);

      // Tapping See all on Home opens FoldersTab root without Linked folders on mobile.
      final seeAll = find.byKey(const ValueKey('home-folders-see-all'));
      await tester.ensureVisible(seeAll);
      await tester.pump();
      await tester.tap(seeAll);
      await pumpFrames(tester, count: 8);
      expect(screen, findsOneWidget);
      expect(find.text('Linked folders'), findsNothing);
      expect(find.descendant(of: topBar, matching: find.text('Your folders')), findsOneWidget);
      expect(find.byKey(const ValueKey('folders-new-root')), findsOneWidget);

      // Entering a folder from Folders root updates the single titlebar instead of nesting a second Back bar.
      await tester.tap(find.byKey(ValueKey('dovo-folder-${trips.value}')));
      await pumpFrames(tester, count: 8);
      expect(find.descendant(of: screen, matching: find.tooltip('Back')), findsOneWidget);
      expect(find.descendant(of: topBar, matching: find.text('Trips')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('folders-up')));
      await pumpFrames(tester, count: 8);
      expect(find.descendant(of: topBar, matching: find.text('Folders')), findsOneWidget);

      // Entering Recently deleted also uses one single titlebar.
      await tester.tap(find.byKey(const ValueKey('recently-deleted-row')));
      await pumpFrames(tester, count: 8);
      expect(find.descendant(of: screen, matching: find.tooltip('Back')), findsOneWidget);
      expect(find.descendant(of: topBar, matching: find.text('Recently deleted')), findsOneWidget);
      await app.dispose();
    });

    testWidgets('a tab request (See all) switches the tab and a folder request pushes the Folders screen, '
        'without re-mounting the Home', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final app = await _pumpApp(tester, seed: (lib) => _seedMixed(lib, tester));
      final shell = tester.state(find.byType(DovoHomeScreen));
      // A library of a photo, a video and a document is not empty: the Overview shows the Recent
      // photos tray and no empty state (every content type counts, DESIGN_SYSTEM §10.3).
      expect(find.byKey(const ValueKey('home-empty-state')), findsNothing);
      final overview = find.byKey(const ValueKey('s2-overview-library'));
      expect(overview.hitTestable(), findsOneWidget);
      FilesHomeState.showTab(tester.element(overview), HomeTab.photos);
      await pumpFrames(tester, count: 8);
      expect(overview.hitTestable(), findsNothing, reason: 'the Photos tab is showing');
      expect(tester.state(find.byType(DovoHomeScreen)), same(shell), reason: 'the shell switched tabs itself');
      // A See all from the Overview (the tray's own notification) does the same.
      await app.tab(HomeTab.home);
      expect(tester.state(find.byType(DovoHomeScreen)), same(shell));
      FilesHomeState.showScreen(tester.element(overview), HomeDestination.folders);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(homeDestinationScreenKey(HomeDestination.folders)), findsOneWidget);
      expect(find.text('Dovo folders'), findsWidgets);
      await tester.tap(find.tooltip('Back').last);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(homeDestinationScreenKey(HomeDestination.folders)), findsNothing);
      expect(tester.state(find.byType(DovoHomeScreen)), same(shell), reason: 'no keyed re-mount');
      await app.dispose();
    });

    for (final (platform, shown) in [
      (TargetPlatform.macOS, true),
      (TargetPlatform.linux, true),
      (TargetPlatform.iOS, false),
      (TargetPlatform.android, false),
    ]) {
      testWidgets('the Photos tab ${shown ? 'has' : 'has no'} desktop photo sidebar on ${platform.name}', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        useSurface(tester, const TestSurface(Size(1024, 768), 1.0));
        final app = await _pumpApp(
          tester,
          platform: platform,
          // A desktop resolver that discovers nothing: no home (no Pictures folder) and no mount
          // directories (no volumes), so no real folders are scanned. A null resolver would mean
          // "not a desktop", where dropped folders are refused.
          overrides: [
            desktopRootResolverProvider.overrideWithValue(shown
                ? DesktopRootResolver(
                    platform: desktopPlatformFor(platform, isWeb: false)!,
                    environment: const {},
                    volumeMountDirs: const [],
                  )
                : null),
          ],
        );
        await app.tab(HomeTab.photos);
        expect(find.byKey(const ValueKey('s2-desktop-sidebar')), shown ? findsOneWidget : findsNothing);
        expect(find.byType(DesktopFolderDropTarget), shown ? findsOneWidget : findsNothing);
        if (shown) {
          expect(find.byKey(const ValueKey('s2-photos-two-pane')), findsOneWidget);
          expect(find.byKey(const ValueKey('desktop-root-all')), findsOneWidget);
          expect(tester.getSize(find.byKey(const ValueKey('desktop-root-all'))).height, greaterThanOrEqualTo(44));
          // A dropped folder becomes a photo root.
          final drop = tester.state<DesktopFolderDropTargetState>(find.byType(DesktopFolderDropTarget));
          final dropped = (await tester.runAsync(() => Directory.systemTemp.createTemp('s2_drop_')))!;
          addTearDown(() => tester.runAsync(() => dropped.delete(recursive: true)));
          await tester.runAsync(() => drop.handleDrop([dropped.path]));
          await pumpFrames(tester, count: 4);
          expect(app.container.read(desktopPhotosControllerProvider).rootsOf(DesktopRootKind.custom), isNotEmpty);
        }
        expect(tester.takeException(), isNull);
        debugDefaultTargetPlatformOverride = null;
        await app.dispose();
      });
    }

    for (final width in [280.0, 1280.0]) {
      testWidgets('the desktop Photos pane does not overflow at ${width.toInt()} px @1.35x', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        useSurface(tester, TestSurface(Size(width, 640), 1.35));
        final app = await _pumpApp(
          tester,
          textScale: 1.35,
          platform: TargetPlatform.macOS,
          overrides: [desktopRootResolverProvider.overrideWithValue(null)],
        );
        await app.tab(HomeTab.photos);
        expect(find.byKey(ValueKey(width < FilesHomePhotosPane.twoPaneMinWidth ? 's2-photos-stacked' : 's2-photos-two-pane')),
            findsOneWidget);
        expect(tester.takeException(), isNull);
        debugDefaultTargetPlatformOverride = null;
        await app.dispose();
      });
    }

    testWidgets('the import sheet opens from Home', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final app = await _pumpApp(tester);
      await tester.tap(find.byKey(const ValueKey('home-import')));
      await pumpFrames(tester);
      await tester.tap(find.text(HomeChromeLabels.importToLibrary));
      await pumpFrames(tester, count: 8);
      expect(find.byKey(const ValueKey('import-sheet')), findsOneWidget);
      await app.dispose();
    });

    testWidgets('Settings shows Library storage after Privacy', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 2400), 1.0));
      final app = await _pumpApp(tester, seed: (lib) => _seedMixed(lib, tester));
      expect(appSettingsSections.ordered.map((e) => e.$1), [SettingsSectionSlot.privacy, SettingsSectionSlot.libraryStorage]);
      await app.go('/settings');
      expect(_privacySection, findsOneWidget);
      expect(_storageSection, findsOneWidget);
      expect(tester.getTopLeft(_storageSection).dy, greaterThan(tester.getTopLeft(_privacySection).dy));
      expect(find.text(LibraryStorageSettingsSection.header), findsOneWidget);
      // flutter test runs as Android: the plain Auto Backup note (V2-V1).
      expect(find.text(LibraryStorageSettingsSection.androidNote), findsOneWidget);
      await app.dispose();
    });
  });

  group('the search and filter row (DESIGN_SYSTEM §10.1)', () {
    final field = find.byKey(const ValueKey('library-search-field'));
    final filter = find.byKey(const ValueKey('home-filter'));

    for (final (width, gutter) in [(1280.0, DovoSpacing.xxl), (375.0, DovoSpacing.lg)]) {
      testWidgets('${width.toInt()} px: the field takes the free width, the square filter button sits 8 pt to its right',
          (tester) async {
        useSurface(tester, TestSurface(Size(width, 812), 1.0, padding: const EdgeInsets.only(top: 47, bottom: 34)));
        final app = await _pumpApp(tester);
        // Home: the field takes the whole row.
        expect(filter, findsNothing);
        expect(tester.getRect(field).right, moreOrLessEquals(width - gutter, epsilon: 0.5));
        await app.tab(HomeTab.videos);
        final f = tester.getRect(field);
        final b = tester.getRect(filter);
        expect(b.left - f.right, moreOrLessEquals(DovoSpacing.sm, epsilon: 0.5));
        expect(b.right, moreOrLessEquals(width - gutter, epsilon: 0.5), reason: 'no max-width cap');
        expect(f.left, moreOrLessEquals(gutter, epsilon: 0.5));
        expect(b.width, moreOrLessEquals(b.height));
        expect(b.center.dy, moreOrLessEquals(f.center.dy, epsilon: 1));
        expectEqualRowHeights(tester, [field, filter], height: DovoSpacing.controlHeight);
        expect(find.tooltip(HomeChromeLabels.filter), findsOneWidget);
        // Import is the title row's 44 pt (+) target with a tooltip and an "Import" label.
        final import = find.byKey(const ValueKey('home-import'));
        expect(tester.getSize(import), const Size(44, 44));
        expect(find.tooltip(HomeChromeLabels.import), findsOneWidget);
        await app.dispose();
      });
    }

    testWidgets('the Sort and filter button opens the current tab\'s sheet', (tester) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
      final app = await _pumpApp(tester);
      await app.tab(HomeTab.documents);
      await tester.tap(filter);
      await pumpFrames(tester);
      expect(find.text('Sort and filter'), findsWidgets);
      expect(find.text('Type'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sort-filter-done')));
      await pumpFrames(tester);
      expect(tester.widget<HomeTabHost>(find.byType(HomeTabHost)).selected, HomeTab.documents);
      await app.dispose();
    });
  });

  group('no overflow', () {
    for (final width in [280.0, 375.0, 1280.0]) {
      for (final scale in [0.85, 1.35]) {
        testWidgets('Home, Show: All, Photos, Folders and Settings at ${width.toInt()} px @${scale}x', (tester) async {
          useSurface(tester, TestSurface(Size(width, width > 1000 ? 800 : 640), scale));
          final app = await _pumpApp(tester, textScale: scale, seed: (lib) => _seedMixed(lib, tester));
          expect(tester.takeException(), isNull);
          final import = find.byKey(const ValueKey('home-import'));
          await tester.ensureVisible(import);
          await pumpFrames(tester);
          expect(tester.getSize(import).height, greaterThanOrEqualTo(44));
          expect(tester.takeException(), isNull);
          await app.showAll();
          await app.tab(HomeTab.photos);
          await app.screen(HomeDestination.folders);
          await tester.tap(find.tooltip('Back').last);
          await pumpFrames(tester, count: 8);
          expect(tester.takeException(), isNull);
          await app.go('/settings');
          await tester.scrollUntilVisible(_storageSection, 200, scrollable: find.byType(Scrollable).first);
          await pumpFrames(tester);
          expect(tester.takeException(), isNull);
          await app.dispose();
        });
      }
    }
  });
}
