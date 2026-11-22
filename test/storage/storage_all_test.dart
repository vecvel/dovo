// Storage & history covers everything Danaview keeps on the device: the library split by type,
// Recently deleted, caches, editor projects and privacy data, with a total and a split bar. Fake
// services stand in for the disk; the real library measurement is checked against a real store.

import 'dart:async';
import 'dart:io';

import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/flags.dart';
import 'package:danaview_features/src/library/home/home_tab_strip.dart' show HomeTabStrip;
import 'package:danaview_library/danaview_library.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../library_test_utils.dart';

const _nb = ' ';

class _FakeStorage extends StorageUsageService {
  _FakeStorage() : super(deviceDirectory: () async => null, cacheDirectories: () async => const []);

  @override
  Future<StorageUsage> measure() async => const StorageUsage(
        deviceVideos: FolderUsage(files: 2, bytes: 2000000000),
        cache: FolderUsage(files: 5, bytes: 50000000),
      );

  @override
  Future<CacheClearResult> clearCache({Set<String> keep = const {}}) async => const CacheClearResult();
}

const _library = LibraryInventory(
  byType: {
    StorageLibraryType.videos: FolderUsage(files: 3, bytes: 1000000000),
    StorageLibraryType.photos: FolderUsage(files: 120, bytes: 3000000000),
    StorageLibraryType.documents: FolderUsage(files: 40, bytes: 200000000),
    StorageLibraryType.other: FolderUsage(files: 2, bytes: 10000000),
  },
  trash: FolderUsage(files: 4, bytes: 500000000),
  databaseBytes: 1000000,
  recentFiles: 7,
);

const _full = StorageInventory(
  library: _library,
  thumbnails: FolderUsage(files: 900, bytes: 80000000),
  signatures: FolderUsage(files: 2, bytes: 40000),
);

/// Fixed figures; every clean-up is recorded and empties what it cleared.
class _FakeInventory extends StorageInventoryService {
  _FakeInventory();

  StorageInventory inventory = _full;
  int measured = 0;
  final List<String> calls = [];

  /// When set, measuring waits for it (to show cached figures meanwhile).
  Completer<void>? gate;

  @override
  Future<StorageInventory> measure() async {
    measured++;
    await gate?.future;
    return inventory;
  }

  LibraryInventory get _lib => inventory.library!;

  @override
  Future<int> emptyTrash() async {
    calls.add('emptyTrash');
    final freed = _lib.trash.bytes;
    inventory = StorageInventory(
      library: LibraryInventory(byType: _lib.byType, databaseBytes: _lib.databaseBytes, recentFiles: _lib.recentFiles),
      thumbnails: inventory.thumbnails,
      signatures: inventory.signatures,
    );
    return freed;
  }

  @override
  Future<int> clearThumbnails() async {
    calls.add('clearThumbnails');
    final freed = inventory.thumbnails!.bytes;
    inventory = StorageInventory(library: inventory.library, thumbnails: const FolderUsage(), signatures: inventory.signatures);
    return freed;
  }

  @override
  Future<void> clearRecentFiles() async {
    calls.add('clearRecentFiles');
    inventory = StorageInventory(
      library: LibraryInventory(byType: _lib.byType, trash: _lib.trash, databaseBytes: _lib.databaseBytes),
      thumbnails: inventory.thumbnails,
      signatures: inventory.signatures,
    );
  }

  @override
  Future<void> deleteSignatures() async {
    calls.add('deleteSignatures');
    inventory = StorageInventory(library: inventory.library, thumbnails: inventory.thumbnails, signatures: const FolderUsage());
  }
}

class _Contributor extends StorageContributor {
  _Contributor(this.id, this.title, this.group, this.bytes, {this.opens = false, this.clears = false});

  @override
  final String id;
  @override
  final String title;
  @override
  final StorageGroup group;
  final int bytes;
  final bool opens;
  final bool clears;
  final List<BuildContext> opened = [];

  @override
  String get section => 'Video editor';
  @override
  String get subtitle => 'Kept by the editor.';
  @override
  IconData get icon => DanaviewIcons.editor;

  @override
  Stream<StorageContributorUsage> watchUsage() async* {
    yield StorageContributorUsage(bytes: bytes);
  }

  @override
  StorageOpenAction? get openAction => opens ? StorageOpenAction(label: 'Opens Projects', onOpen: opened.add) : null;

  @override
  StorageClearAction? get clearAction => clears
      ? StorageClearAction(
          label: 'Clear $title',
          confirmTitle: 'Clear $title?',
          confirmMessage: 'Made again when needed.',
          run: () async => const StorageClearOutcome.done(),
        )
      : null;
}

List<StorageContributor> _editor() => [
      _Contributor('editor.projects', 'Projects', StorageGroup.editor, 1200000000, opens: true),
      _Contributor('editor.waves', 'Waveforms', StorageGroup.caches, 20000000, clears: true),
      _Contributor('editor.speech', 'Models', StorageGroup.caches, 150000000, clears: true),
    ];

Finder _row(String id) => find.byKey(ValueKey('storage-row-$id'));

Finder _action(String id) => find.byKey(ValueKey('storage-row-$id-action'));

Finder _group(StorageGroup group) => find.byKey(ValueKey('storage-group-${group.name}'), skipOffstage: false);

Finder _inRow(String id, String text) => find.descendant(of: _row(id), matching: find.text(text));

DanaviewButton _button(WidgetTester tester, String id) =>
    tester.widget<DanaviewButton>(find.descendant(of: _action(id), matching: find.byType(DanaviewButton)));

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 200, scrollable: find.byType(Scrollable).first);
  await pumpFrames(tester);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await _scrollTo(tester, finder);
  await tester.tap(finder);
  await pumpFrames(tester);
}

Future<(LibraryTestEnv, _FakeInventory, List<HomeTab>)> _pump(
  WidgetTester tester, {
  _FakeInventory? inventory,
  List<StorageContributor> contributors = const [],
  bool manage = true,
}) async {
  useSurface(tester, librarySurfaces[2]);
  final env = await LibraryTestEnv.create();
  final fake = inventory ?? _FakeInventory();
  final opened = <HomeTab>[];
  await tester.pumpWidget(libraryTestApp(
    env,
    DanaviewStorageScreen(onBack: () {}, onOpenLibraryTab: manage ? opened.add : null),
    overrides: [
      storageUsageServiceProvider.overrideWithValue(_FakeStorage()),
      storageInventoryServiceProvider.overrideWithValue(fake),
      storageContributorsProvider.overrideWithValue(contributors),
    ],
  ));
  await pumpFrames(tester);
  return (env, fake, opened);
}

Future<void> _finish(WidgetTester tester, LibraryTestEnv env) async {
  DanaviewToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await env.dispose();
}

void main() {
  tearDown(FeatureFlags.debugReset);

  group('with DANAVIEW_FILES_HOME', () {
    setUp(() => FeatureFlags.debugFilesHomeOverride = true);

    testWidgets('every group shows its rows with their sizes', (tester) async {
      final (env, _, _) = await _pump(tester, contributors: _editor());

      expect(_inRow('videos', '5 videos · 3${_nb}GB'), findsOneWidget);
      expect(_inRow('photos', '120 photos · 3${_nb}GB'), findsOneWidget);
      expect(_inRow('documents', '40 documents · 200${_nb}MB'), findsOneWidget);
      expect(_inRow('other', '2 files and the library index · 11${_nb}MB'), findsOneWidget);
      expect(_inRow('trash', '4 files · 500${_nb}MB. Kept for 30 days'), findsOneWidget);

      await _scrollTo(tester, _row('temporary'));
      expect(_group(StorageGroup.caches), findsOneWidget);
      expect(_inRow('thumbnails', 'Photos, videos and documents · 80${_nb}MB'), findsOneWidget);
      expect(_inRow('editor.waves', '20${_nb}MB'), findsOneWidget);
      expect(_inRow('editor.speech', '150${_nb}MB'), findsOneWidget);
      expect(_inRow('temporary', '5 files · 50${_nb}MB'), findsOneWidget);

      await _scrollTo(tester, _row('editor.projects'));
      expect(_group(StorageGroup.editor), findsOneWidget);
      expect(_inRow('editor.projects', '1.2${_nb}GB'), findsOneWidget);

      await _scrollTo(tester, _row('signatures'));
      expect(_group(StorageGroup.privacy), findsOneWidget);
      expect(find.text('Privacy data'), findsOneWidget);
      expect(_row('history'), findsOneWidget);
      expect(_row('resume'), findsOneWidget);
      expect(_inRow('recents', '7 files'), findsOneWidget);
      expect(_inRow('signatures', '2 signatures · 40${_nb}KB'), findsOneWidget);

      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });

    testWidgets('the total adds every group and the bar marks only the largest in red', (tester) async {
      final (env, _, _) = await _pump(tester, contributors: _editor());

      // Library 6.711 GB + Caches 300 MB + Editor 1.2 GB + Privacy 40 KB.
      expect(find.text('Danaview uses 8.21${_nb}GB on this device'), findsOneWidget);
      expect(find.text('Library 6.71${_nb}GB'), findsOneWidget);
      expect(find.text('Caches 300${_nb}MB'), findsOneWidget);
      expect(find.text('Editor 1.2${_nb}GB'), findsOneWidget);
      expect(find.text('Privacy data 40${_nb}KB'), findsOneWidget);
      Color bar(StorageGroup group) => tester.widget<ColoredBox>(find.byKey(ValueKey('storage-bar-${group.name}'))).color;
      expect(bar(StorageGroup.library), DanaviewColors.primary);
      expect(tester.getSize(find.byKey(const ValueKey('storage-bar-library'))).height, 8);
      // The largest group takes most of the bar.
      expect(tester.getSize(find.byKey(const ValueKey('storage-bar-library'))).width,
          greaterThan(tester.getSize(find.byKey(const ValueKey('storage-bar-editor'))).width * 4));
      for (final group in [StorageGroup.caches, StorageGroup.editor, StorageGroup.privacy]) {
        expect(bar(group), isNot(DanaviewColors.primary));
        expect(StorageSummaryCard.greys, contains(bar(group)));
      }
      await _finish(tester, env);
    });

    testWidgets('library types offer Manage only: nothing in the library is deleted from here', (tester) async {
      final (env, fake, opened) = await _pump(tester);

      for (final (id, tab) in [('videos', HomeTab.videos), ('photos', HomeTab.photos), ('documents', HomeTab.documents)]) {
        expect(find.descendant(of: _action(id), matching: find.text('Manage')), findsOneWidget);
        expect(find.descendant(of: _row(id), matching: find.textContaining(RegExp('Clear|Delete|Empty'))), findsNothing);
        await _tapVisible(tester, _action(id));
        expect(opened.last, tab);
        expect(find.byType(Dialog), findsNothing);
      }
      expect(_action('other'), findsNothing);
      // Only Recently deleted can be emptied.
      expect(find.descendant(of: _action('trash'), matching: find.text('Empty')), findsOneWidget);
      expect(fake.calls, isEmpty);
      await _finish(tester, env);
    });

    testWidgets('without a library tab opener there is no Manage', (tester) async {
      final (env, _, _) = await _pump(tester, manage: false);
      expect(_action('photos'), findsNothing);
      expect(_action('videos'), findsNothing);
      expect(find.text('Manage'), findsNothing);
      await _finish(tester, env);
    });

    for (final (id, label, title, call) in [
      ('trash', 'Empty', 'Empty Recently deleted', 'emptyTrash'),
      ('thumbnails', 'Clear', 'Clear thumbnails and previews', 'clearThumbnails'),
      ('recents', 'Clear', 'Clear recent photos and documents', 'clearRecentFiles'),
      ('signatures', 'Delete', 'Delete saved signatures', 'deleteSignatures'),
    ]) {
      testWidgets('$id: asks first, runs only after $label, then measures again', (tester) async {
        final (env, fake, _) = await _pump(tester);
        expect(fake.measured, 1);

        await _tapVisible(tester, _action(id));
        expect(find.text(title), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await pumpFrames(tester);
        expect(fake.calls, isEmpty);

        await _tapVisible(tester, _action(id));
        await tester.tap(find.text(label).last);
        await pumpFrames(tester);
        expect(fake.calls, [call]);
        expect(fake.measured, 2);
        // Nothing left to clear.
        expect(_button(tester, id).onPressed, isNull);
        await _finish(tester, env);
      });
    }

    testWidgets('the last figures show at once on the next visit while they are measured again', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      final fake = _FakeInventory();
      final shown = ValueNotifier(true);
      await tester.pumpWidget(libraryTestApp(
        env,
        ValueListenableBuilder<bool>(
          valueListenable: shown,
          builder: (context, show, _) => show ? DanaviewStorageScreen(onBack: () {}) : const SizedBox(),
        ),
        overrides: [
          storageUsageServiceProvider.overrideWithValue(_FakeStorage()),
          storageInventoryServiceProvider.overrideWithValue(fake),
        ],
      ));
      await pumpFrames(tester);
      expect(_inRow('photos', '120 photos · 3${_nb}GB'), findsOneWidget);

      shown.value = false;
      await pumpFrames(tester);
      fake.gate = Completer<void>();
      shown.value = true;
      await tester.pump();
      expect(fake.measured, 2);
      expect(_inRow('photos', '120 photos · 3${_nb}GB'), findsOneWidget);
      fake.gate!.complete();
      await pumpFrames(tester);
      await _finish(tester, env);
    });
  });

  testWidgets("Manage's tab request selects that tab on the Home and is cleared", (tester) async {
    FeatureFlags.debugFilesHomeOverride = true;
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(
      env,
      DanaviewHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenPlaylist: (_) {}),
    ));
    await pumpFrames(tester);
    HomeTab? selected() => tester.widget<HomeTabStrip>(find.byKey(const ValueKey('home-tab-strip'))).selected;
    expect(selected(), HomeTab.home);
    final container = ProviderScope.containerOf(tester.element(find.byType(DanaviewHomeScreen)));
    container.read(homeTabRequestProvider.notifier).state = HomeTab.photos;
    await pumpFrames(tester);
    expect(selected(), HomeTab.photos);
    expect(container.read(homeTabRequestProvider), isNull);
    await _finish(tester, env);
  });

  group('without DANAVIEW_FILES_HOME', () {
    setUp(() => FeatureFlags.debugFilesHomeOverride = false);

    testWidgets('only videos, caches and history show; no photos, documents or editor rows', (tester) async {
      final (env, _, _) = await _pump(tester);

      expect(_inRow('videos', '2 videos · 2${_nb}GB'), findsOneWidget);
      expect(_action('videos'), findsNothing);
      for (final id in ['photos', 'documents', 'other', 'trash', 'thumbnails', 'recents', 'signatures']) {
        expect(find.byKey(ValueKey('storage-row-$id'), skipOffstage: false), findsNothing, reason: id);
      }
      expect(find.byKey(const ValueKey('storage-group-editor'), skipOffstage: false), findsNothing);
      expect(find.text('Danaview uses 2.05${_nb}GB on this device'), findsOneWidget);
      await _scrollTo(tester, _row('resume'));
      expect(_row('history'), findsOneWidget);
      await _finish(tester, env);
    });
  });

  group('StorageInventoryService over a real library', () {
    late Directory root;
    late LibraryStore store;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('danaview_storage_inventory_');
      store = await LibraryStore.open(root: root.path, background: false);
    });

    tearDown(() async {
      await store.close();
      root.deleteSync(recursive: true);
    });

    Future<FileEntry> add(String name, int bytes) {
      final cls = classify(fileName: name);
      return store.write((w, now) {
        final job = w.beginImport(now: now);
        (w.fs.openPart(job.id)..writeFromSync(List.filled(bytes, 7))).closeSync();
        return w.commitImport(job.id, ImportedFileInfo(displayName: name, kind: cls.kind, subKind: cls.subKind), now: now);
      });
    }

    for (final background in [false, true]) {
      test('splits the library by type, counts Recently deleted and Recents, empties only Recently deleted '
          '(background: $background)', () async {
        await add('clip.mp4', 100);
        final photo = await add('beach.jpg', 30);
        await add('photo two.png', 20);
        final doc = await add('notes.pdf', 50);
        await add('song.mp3', 7);
        final code = await add('Wifi code.dvcode', 3);
        await store.write((w, _) => w.db.execute("UPDATE entries SET kind = 'savedCode' WHERE id = ?", [code.id.value]));
        await store.write((w, now) => w.trashEntries([doc.id], now: now));
        final organiser = LibraryOrganiser(store);
        await organiser.markOpened(photo.id);

        final service = StorageInventoryService(store: store, organiser: organiser, background: background);
        final library = (await service.measure()).library!;
        expect(library.of(StorageLibraryType.videos), const FolderUsage(files: 1, bytes: 100));
        expect(library.of(StorageLibraryType.photos), const FolderUsage(files: 2, bytes: 50));
        expect(library.of(StorageLibraryType.documents), const FolderUsage());
        // Audio and a kind from a newer Danaview are Other.
        expect(library.of(StorageLibraryType.other), const FolderUsage(files: 2, bytes: 10));
        expect(library.trash, const FolderUsage(files: 1, bytes: 50));
        expect(library.recentFiles, 1);
        expect(library.databaseBytes, greaterThan(0));

        expect(await service.emptyTrash(), 50);
        final after = (await service.measure()).library!;
        expect(after.trash, const FolderUsage());
        expect(after.of(StorageLibraryType.photos), const FolderUsage(files: 2, bytes: 50));

        await service.clearRecentFiles();
        expect((await service.measure()).library!.recentFiles, 0);
      });
    }

    test('without a library, thumbnails or signatures nothing is measured', () async {
      final none = await StorageInventoryService().measure();
      expect(none.library, isNull);
      expect(none.thumbnails, isNull);
      expect(none.signatures, isNull);
      expect(StorageInventoryService().ownedCachePaths, isEmpty);
    });
  });
}
