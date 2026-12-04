// OWNER: UX-04
//
// Settings › Storage contributors and the Settings "Video editor" row (ARCH §17.10, ux.md §4.8):
// `dovo_features` renders storage owned by other packages through `StorageContributor` without
// depending on them. Fake contributors stand in for the editor and speech ones.

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/data.dart'
    show StorageClearAction, StorageClearOutcome, StorageContributor, StorageContributorUsage, StorageGroup, StorageOpenAction;
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../library_test_utils.dart';

/// Fixed app figures; records clean-ups instead of touching the disk.
class _FakeStorage extends StorageUsageService {
  _FakeStorage() : super(deviceDirectory: () async => null, cacheDirectories: () async => const []);

  final List<Set<String>> cleared = [];

  @override
  Future<StorageUsage> measure() async => const StorageUsage(
        deviceVideos: FolderUsage(files: 3, bytes: 3000000000),
        cache: FolderUsage(files: 10, bytes: 50000000),
      );

  @override
  Future<CacheClearResult> clearCache({Set<String> keep = const {}}) async {
    cleared.add(keep);
    return const CacheClearResult();
  }
}

class _FakeContributor extends StorageContributor {
  _FakeContributor({
    required this.id,
    required this.title,
    required this.usage,
    this.section = 'Video editor',
    this.group = StorageGroup.caches,
    this.subtitle = 'What it keeps.',
    this.icon = DovoIcons.project,
    this.withClear = false,
    this.withOpen = false,
    this.owned = const {},
    this.failMeasure = false,
  });

  @override
  final String id;
  @override
  final String section;
  @override
  final String title;
  @override
  final String subtitle;
  @override
  final IconData icon;
  @override
  final StorageGroup group;

  StorageContributorUsage usage;
  final bool withClear;
  final bool withOpen;
  StorageClearOutcome clearResult = const StorageClearOutcome.done(freedBytes: 240000000);
  final Set<String> owned;
  final bool failMeasure;

  int measured = 0;
  int cleared = 0;
  final List<BuildContext> opened = [];

  @override
  Stream<StorageContributorUsage> watchUsage() async* {
    measured++;
    if (failMeasure) throw StateError('unreadable');
    yield usage;
  }

  @override
  StorageClearAction? get clearAction => withClear
      ? StorageClearAction(
          label: 'Clear $title',
          confirmTitle: 'Clear $title?',
          confirmMessage: 'Made again when needed. Your projects stay.',
          run: () async {
            cleared++;
            if (clearResult.done) usage = const StorageContributorUsage(bytes: 0);
            return clearResult;
          },
        )
      : null;

  @override
  StorageOpenAction? get openAction => withOpen ? StorageOpenAction(label: 'Opens Projects', onOpen: opened.add) : null;

  @override
  Set<String> get ownedPaths => owned;
}

_FakeContributor _projects() => _FakeContributor(
      id: 'editor.projects',
      title: 'Video editor projects',
      subtitle: 'Delete projects in Projects to free this space.',
      group: StorageGroup.editor,
      usage: const StorageContributorUsage(bytes: 1200000000, detail: '3 projects'),
      withOpen: true,
    );

_FakeContributor _cache({StorageContributorUsage usage = const StorageContributorUsage(bytes: 240000000)}) => _FakeContributor(
      id: 'editor.cache',
      title: 'Editor cache',
      subtitle: 'Thumbnails and waveforms, made again when needed.',
      icon: DovoIcons.editVideo,
      usage: usage,
      withClear: true,
      owned: {'/cache/dovo/editor'},
    );

Future<(LibraryTestEnv, _FakeStorage)> _pumpStorage(
  WidgetTester tester,
  List<StorageContributor> contributors, {
  TestSurface? surface,
}) async {
  final s = surface ?? librarySurfaces[2];
  useSurface(tester, s);
  final env = await LibraryTestEnv.create();
  final storage = _FakeStorage();
  await tester.pumpWidget(libraryTestApp(
    env,
    DovoStorageScreen(onBack: () {}),
    textScale: s.textScale,
    overrides: [
      storageUsageServiceProvider.overrideWithValue(storage),
      storageContributorsProvider.overrideWithValue(contributors),
    ],
  ));
  await pumpFrames(tester);
  return (env, storage);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 200, scrollable: find.byType(Scrollable).first);
  await tester.pump();
  await tester.tap(finder);
  await pumpFrames(tester);
}

Future<void> _finish(WidgetTester tester, LibraryTestEnv env) async {
  DovoToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await env.dispose();
}

/// The library matrix plus the narrowest phone and a short landscape phone at the largest text
/// scale (ARCH §1.3 rule 5: 280–1280 px wide).
final List<TestSurface> _surfaces = [
  ...librarySurfaces,
  const TestSurface(Size(280, 500), 1.35),
  const TestSurface(Size(568, 320), 1.35, padding: EdgeInsets.only(left: 20, right: 20)),
];

Finder _row(String id) => find.byKey(ValueKey('storage-row-$id'));

/// The row's action button (Clear, Delete or Manage).
Finder _action(String id) => find.byKey(ValueKey('storage-row-$id-action'));

DovoButton _button(WidgetTester tester, String id) =>
    tester.widget<DovoButton>(find.descendant(of: _action(id), matching: find.byType(DovoButton)));

void main() {
  group('Storage screen contributors', () {
    testWidgets('each contributor shows its size under its group and the total includes it', (tester) async {
      final projects = _projects();
      final cache = _cache();
      final (env, _) = await _pumpStorage(tester, [projects, cache]);

      // The cache is listed under Caches, the projects under Editor (after Caches).
      await tester.scrollUntilVisible(_row('editor.projects'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('Video editor projects'), findsOneWidget);
      expect(find.text('3 projects · 1.2 GB'), findsOneWidget);
      expect(find.text('Editor'), findsOneWidget);
      expect(tester.getTopLeft(_row('editor.projects')).dy, greaterThan(tester.getTopLeft(_row('editor.cache')).dy));
      expect(find.text('Editor cache'), findsOneWidget);
      expect(find.descendant(of: _row('editor.cache'), matching: find.text('240 MB')), findsOneWidget);
      expect(find.textContaining('Thumbnails and waveforms, made again when needed.'), findsOneWidget);
      final footnote = find.text('Delete projects in Projects to free this space.');
      await tester.scrollUntilVisible(footnote, 200, scrollable: find.byType(Scrollable).first);
      expect(footnote, findsOneWidget);
      // 3 GB videos + 50 MB cache + 1.2 GB projects + 240 MB editor cache.
      tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
      await pumpFrames(tester);
      expect(find.text('Dovo uses 4.49 GB on this device'), findsOneWidget);
      expect(find.text('Editor 1.2 GB'), findsOneWidget);
      expect(find.text('Caches 290 MB'), findsOneWidget);
      expect(projects.measured, 1);
      expect(cache.measured, 1);
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });

    testWidgets('a contributor with an open action offers Manage; one without a clear action has no Clear', (tester) async {
      final projects = _projects();
      final (env, _) = await _pumpStorage(tester, [projects, _cache()]);

      await tester.scrollUntilVisible(_row('editor.projects'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.descendant(of: _action('editor.projects'), matching: find.text('Manage')), findsOneWidget);
      expect(find.descendant(of: _row('editor.projects'), matching: find.text('Clear')), findsNothing);
      expect(find.descendant(of: _action('editor.cache'), matching: find.text('Clear')), findsOneWidget);
      await _tapVisible(tester, _action('editor.projects'));
      expect(projects.opened, hasLength(1));
      await _tapVisible(tester, _row('editor.projects'));
      expect(projects.opened, hasLength(2));
      expect(find.bySemanticsLabel(RegExp('Video editor projects.*Opens Projects')), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('clearing asks with the contributor copy, runs only after Clear and measures again', (tester) async {
      final cache = _cache();
      final (env, storage) = await _pumpStorage(tester, [_projects(), cache]);

      await _tapVisible(tester, _action('editor.cache'));
      expect(find.text('Clear Editor cache?'), findsOneWidget);
      expect(find.text('Made again when needed. Your projects stay.'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await pumpFrames(tester);
      expect(cache.cleared, 0);

      await _tapVisible(tester, _action('editor.cache'));
      await tester.tap(find.text('Clear').last);
      await pumpFrames(tester);
      expect(cache.cleared, 1);
      expect(cache.measured, 2);
      // Nothing left: the action is disabled.
      expect(_button(tester, 'editor.cache').onPressed, isNull);
      // The app's own cache was never cleared by a contributor's clean-up.
      expect(storage.cleared, isEmpty);
      await _finish(tester, env);
    });

    testWidgets('a clean-up that is blocked is disabled and shows why', (tester) async {
      final cache = _cache(
        usage: const StorageContributorUsage(bytes: 240000000, clearBlockedReason: 'Close the video editor to clear its cache.'),
      );
      final (env, _) = await _pumpStorage(tester, [cache]);

      await tester.scrollUntilVisible(_row('editor.cache'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.descendant(of: _row('editor.cache'), matching: find.textContaining('Close the video editor to clear its cache.')),
          findsOneWidget);
      expect(_button(tester, 'editor.cache').onPressed, isNull);
      await tester.tap(_action('editor.cache'), warnIfMissed: false);
      await pumpFrames(tester);
      expect(find.text('Clear Editor cache?'), findsNothing);
      expect(cache.cleared, 0);
      await _finish(tester, env);
    });

    testWidgets('a clean-up that reports blocked at run time deletes nothing and tells why', (tester) async {
      final cache = _cache()..clearResult = const StorageClearOutcome.blocked('An export is running. Clear the cache when it finishes.');
      final (env, _) = await _pumpStorage(tester, [cache]);

      await _tapVisible(tester, _action('editor.cache'));
      await tester.tap(find.text('Clear').last);
      await pumpFrames(tester);
      expect(cache.cleared, 1);
      expect(find.text('An export is running. Clear the cache when it finishes.'), findsOneWidget);
      expect(find.descendant(of: _row('editor.cache'), matching: find.text('240 MB')), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('a contributor that cannot be measured says so', (tester) async {
      final broken = _FakeContributor(
        id: 'speech.model',
        section: 'Auto captions',
        title: 'Speech model',
        usage: const StorageContributorUsage(bytes: 0),
        failMeasure: true,
        withClear: true,
      );
      final (env, _) = await _pumpStorage(tester, [broken]);
      await tester.scrollUntilVisible(_row('speech.model'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.descendant(of: _row('speech.model'), matching: find.text("Couldn't be measured")), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });

    for (final surface in _surfaces) {
      testWidgets('contributors without overflow at $surface', (tester) async {
        final long = _FakeContributor(
          id: 'long',
          section: 'A section header that is much longer than any real one would be',
          title: 'A contributor title that keeps going far beyond the width of a phone',
          subtitle: 'An explanation long enough to wrap over several lines on the narrowest phones in the matrix.',
          usage: const StorageContributorUsage(
            bytes: 987654321098,
            detail: '12,345 projects with very long names',
            complete: false,
            clearBlockedReason: 'Close the video editor to clear its cache before trying again later today.',
          ),
          withClear: true,
          withOpen: true,
        );
        final (env, _) = await _pumpStorage(tester, [_projects(), _cache(), long], surface: surface);
        expect(tester.takeException(), isNull);
        final scrollable = find.byType(Scrollable).first;
        for (var i = 0; i < 40; i++) {
          final position = tester.state<ScrollableState>(scrollable).position;
          if (position.pixels >= position.maxScrollExtent) break;
          await tester.drag(scrollable, const Offset(0, -400));
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.takeException(), isNull);
        }
        await _finish(tester, env);
      });
    }
  });

  group('StorageUsageService and contributor-owned folders', () {
    late Directory root;

    setUp(() => root = Directory.systemTemp.createTempSync('dovo_storage_contributors_'));
    tearDown(() => root.deleteSync(recursive: true));

    File write(String rel, int bytes) {
      final file = File(joinPath([root.path, ...rel.split('/')]));
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(List.filled(bytes, 1));
      return file;
    }

    test("owned folders are left out of the cache figure and survive the app's Clear cache", () async {
      final cache = Directory(joinPath([root.path, 'cache']))..createSync();
      final appTemp = write('cache/picked/movie.mp4', 1000);
      final thumb = write('cache/dovo/editor/thumbs/a.jpg', 300);
      final work = write('cache/dovo/editor/work/picks/x/clip.mov', 500);
      final sibling = write('cache/dovo/other.bin', 70);
      final service = StorageUsageService(
        deviceDirectory: () async => null,
        cacheDirectories: () async => [cache],
        excludedPaths: {
          joinPath([cache.path, 'dovo', 'editor'])
        },
      );

      final usage = await service.measure();
      expect(usage.cache, const FolderUsage(files: 2, bytes: 1070));

      final result = await service.clearCache();
      expect(result.bytes, 1070);
      expect(appTemp.existsSync(), isFalse);
      expect(sibling.existsSync(), isFalse);
      expect(thumb.existsSync(), isTrue);
      expect(work.existsSync(), isTrue);
    });

    test('an owned folder that does not exist yet changes nothing', () async {
      final cache = Directory(joinPath([root.path, 'cache']))..createSync();
      write('cache/a.bin', 10);
      final service = StorageUsageService(
        deviceDirectory: () async => null,
        cacheDirectories: () async => [cache],
        excludedPaths: {
          joinPath([cache.path, 'dovo', 'editor'])
        },
      );
      expect((await service.measure()).cache, const FolderUsage(files: 1, bytes: 10));
    });

    test('the provider passes every contributor-owned folder to the service', () async {
      final env = await LibraryTestEnv.create();
      final container = ProviderContainer(overrides: [
        ...env.overrides,
        storageContributorsProvider.overrideWithValue([_projects(), _cache()]),
      ]);
      addTearDown(container.dispose);
      addTearDown(env.dispose);
      expect(container.read(storageUsageServiceProvider).excludedPaths, {'/cache/dovo/editor'});
    });
  });

  group('Settings "Video editor" row', () {
    Future<LibraryTestEnv> pumpSettings(WidgetTester tester, {VoidCallback? onOpenEditorSettings, TestSurface? surface}) async {
      final s = surface ?? librarySurfaces[2];
      useSurface(tester, s);
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoSettingsScreen(onBack: () {}, onNavigate: (_) {}, onOpenEditorSettings: onOpenEditorSettings),
        textScale: s.textScale,
      ));
      await pumpFrames(tester);
      return env;
    }

    testWidgets('is hidden when the callback is null', (tester) async {
      final env = await pumpSettings(tester);
      expect(find.byKey(const ValueKey('settings-video-editor')), findsNothing);
      expect(find.text('Video editor'), findsNothing);
      expect(find.byIcon(DovoIcons.editVideo), findsNothing);
      await _finish(tester, env);
    });

    testWidgets('is shown in Tools and opens the editor settings', (tester) async {
      var opened = 0;
      final env = await pumpSettings(tester, onOpenEditorSettings: () => opened++);
      final row = find.byKey(const ValueKey('settings-video-editor'));
      await _tapVisible(tester, row);
      expect(opened, 1);
      expect(find.text('Video editor'), findsOneWidget);
      expect(find.text('Proxy media, preview quality and new projects'), findsOneWidget);
      // Listed right after Storage & history.
      expect(tester.getTopLeft(row).dy, greaterThan(tester.getTopLeft(find.text('Storage & history')).dy));
      await _finish(tester, env);
    });

    for (final surface in _surfaces) {
      testWidgets('without overflow at $surface', (tester) async {
        final env = await pumpSettings(tester, onOpenEditorSettings: () {}, surface: surface);
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('settings-video-editor')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        await _finish(tester, env);
      });
    }
  });
}
