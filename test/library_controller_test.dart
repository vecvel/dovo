import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';

import 'library_test_utils.dart';

MediaRef _ref(String path, {bool remote = false}) => MediaRef(
      id: path,
      title: path.split('/').last,
      pathOrUri: path,
      isRemote: remote,
    );

void main() {
  late Directory media;
  late String existing;
  late SharedPreferences prefs;
  late LibraryRepository repo;
  late SessionRepository session;

  setUpAll(() {
    media = Directory.systemTemp.createTempSync('dovo_controller_test_');
    existing = joinPath([media.path, 'Show.S01E01.mkv']);
    File(existing).writeAsStringSync('x');
  });

  tearDownAll(() => media.deleteSync(recursive: true));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    repo = LibraryRepository(prefs, storage: LibraryStorage(isMobile: false));
    session = SessionRepository(prefs);
  });

  ({ProviderContainer container, LibraryController controller}) mount() {
    final c = ProviderContainer(overrides: [
      libraryRepositoryProvider.overrideWithValue(repo),
      sessionRepositoryProvider.overrideWithValue(session),
      resumeFrameStoreProvider.overrideWithValue(null),
    ]);
    c.listen(libraryControllerProvider, (_, __) {});
    addTearDown(c.dispose);
    return (container: c, controller: c.read(libraryControllerProvider.notifier));
  }

  Future<({ProviderContainer container, LibraryController controller})> loaded() async {
    final m = mount();
    await m.controller.refresh();
    return m;
  }

  test('loads history with resume points and missing-file flags, Video Playlists and folders', () async {
    final local = _ref(existing);
    final missing = _ref('/nowhere/gone.mp4');
    final remote = _ref('https://example.com/live.m3u8', remote: true);
    for (final item in [missing, remote, local]) {
      await repo.recordPlayed(item);
    }
    await session.saveResumePosition(local.id, const Duration(minutes: 10), const Duration(minutes: 40));
    await repo.createVideoPlaylist('Mix');
    await repo.addToVideoPlaylist('Mix', [local, remote]);
    await repo.addFolder(media.path);

    final m = mount();
    final controller = m.controller;
    expect(m.container.read(libraryControllerProvider).isLoading, isTrue);
    expect(m.container.read(libraryControllerProvider).hasLoaded, isFalse);
    await controller.refresh();

    final state = m.container.read(libraryControllerProvider);
    expect(state.hasLoaded, isTrue);
    expect(state.isLoading, isFalse);
    expect(state.error, isNull);
    expect(state.recent.map((r) => r.media.pathOrUri), [local.pathOrUri, remote.pathOrUri, missing.pathOrUri]);
    expect(state.recent[0].progress, closeTo(0.25, 1e-9));
    expect(state.recent[0].exists, isTrue);
    expect(state.recent[1].exists, isTrue, reason: 'links are always playable');
    expect(state.recent[2].exists, isFalse);
    expect(state.recent[2].resume, isNull);
    expect(state.videoPlaylists, [const VideoPlaylistSummary(name: 'Mix', itemCount: 2)]);
    expect(state.roots.single.path, media.path);
    expect(state.userFolders.single.path, media.path);
  });

  test('removeFromHistory & clearHistory keep per-video watch progress; clearWatchProgress clears it', () async {
    final a = _ref('/a.mkv');
    final b = _ref('/b.mkv');
    await repo.recordPlayed(a);
    await repo.recordPlayed(b);
    await session.saveResumePosition(a.id, const Duration(minutes: 1), const Duration(minutes: 9));
    await session.saveResumePosition(b.id, const Duration(minutes: 2), const Duration(minutes: 9));
    final m = await loaded();

    await m.controller.removeFromHistory(b);
    expect(m.container.read(libraryControllerProvider).recent.map((r) => r.media), [a]);
    expect(session.getResumeInfo(b.id), isNotNull);
    expect(session.getResumeInfo(a.id), isNotNull);

    await m.controller.clearHistory();
    expect(m.container.read(libraryControllerProvider).recent, isEmpty);
    expect(repo.getRecentlyPlayed(), isEmpty);
    expect(session.getResumeInfo(a.id), isNotNull);
    expect(session.getResumeInfo(b.id), isNotNull);

    await m.controller.clearWatchProgress(a);
    expect(session.getResumeInfo(a.id), isNull);

    await repo.recordPlayed(b);
    await m.controller.clearHistory(clearResume: true);
    expect(session.getResumeInfo(b.id), isNull);
  });

  test('Video Playlist actions update summaries and bump the revision', () async {
    final m = await loaded();
    final controller = m.controller;
    final start = m.container.read(libraryControllerProvider).videoPlaylistRevision;

    expect(await controller.createVideoPlaylist('  Weekend  '), 'Weekend');
    expect(m.container.read(libraryControllerProvider).videoPlaylists, [const VideoPlaylistSummary(name: 'Weekend', itemCount: 0)]);
    expect(m.container.read(libraryControllerProvider).videoPlaylistRevision, greaterThan(start));

    expect(await controller.addToVideoPlaylist('Weekend', [_ref('/1.mkv'), _ref('/2.mkv'), _ref('/3.mkv')]), 3);
    expect(await controller.addToVideoPlaylist('Weekend', [_ref('/1.mkv')]), 0);
    expect(m.container.read(libraryControllerProvider).videoPlaylists.single.itemCount, 3);

    await controller.moveVideoPlaylistItem('Weekend', 0, 2);
    expect(controller.videoPlaylistItems('Weekend').map((m) => m.pathOrUri), ['/2.mkv', '/3.mkv', '/1.mkv']);

    await controller.removeFromVideoPlaylist('Weekend', 1);
    expect(controller.videoPlaylistItems('Weekend').map((m) => m.pathOrUri), ['/2.mkv', '/1.mkv']);

    expect(await controller.renameVideoPlaylist('Weekend', 'Late Night'), 'Late Night');
    expect(controller.hasVideoPlaylist('Weekend'), isFalse);
    expect(m.container.read(libraryControllerProvider).videoPlaylists, [const VideoPlaylistSummary(name: 'Late Night', itemCount: 2)]);

    await controller.deleteVideoPlaylist('Late Night');
    expect(m.container.read(libraryControllerProvider).videoPlaylists, isEmpty);
  });

  test('invalid Video Playlist names surface VideoPlaylistException messages', () async {
    final m = await loaded();
    final controller = m.controller;
    await controller.createVideoPlaylist('Movies');
    expect(controller.validateVideoPlaylistName('movies'), contains('already used'));
    expect(controller.validateVideoPlaylistName('MOVIES', renaming: 'Movies'), isNull);
    await expectLater(controller.createVideoPlaylist('MOVIES'), throwsA(isA<VideoPlaylistException>()));
    await expectLater(controller.addToVideoPlaylist('Missing', [_ref('/a.mkv')]), throwsA(isA<VideoPlaylistException>()));
    expect(m.container.read(libraryControllerProvider).videoPlaylists, hasLength(1));
  });

  test('folders are added once and removed from the library only', () async {
    final m = await loaded();
    final controller = m.controller;
    final folder = await controller.addFolder(media.path);
    await controller.addFolder(media.path);
    expect(m.container.read(libraryControllerProvider).roots, [folder]);

    await controller.removeFolder(media.path);
    expect(m.container.read(libraryControllerProvider).roots, isEmpty);
    expect(File(existing).existsSync(), isTrue);
  });

  test('on mobile there is no On This Device folder; only user folders remain', () async {
    final support = Directory.systemTemp.createTempSync('dovo_support_');
    addTearDown(() => support.deleteSync(recursive: true));
    repo = LibraryRepository(prefs, storage: LibraryStorage(isMobile: true, supportDirectory: () async => support));
    await repo.addFolder(media.path);
    final m = await loaded();

    expect(m.container.read(libraryControllerProvider).roots.map((r) => r.path), [media.path]);
    expect(m.container.read(libraryControllerProvider).userFolders.map((r) => r.path), [media.path]);
  });

  test('a later refresh reflects changes made outside the controller', () async {
    final m = await loaded();
    expect(m.container.read(libraryControllerProvider).recent, isEmpty);
    await repo.recordPlayed(_ref(existing));
    await m.controller.refresh();
    expect(m.container.read(libraryControllerProvider).recent.single.media.pathOrUri, existing);
  });

  group('providers', () {
    ProviderContainer container() {
      final c = ProviderContainer(overrides: [
        libraryRepositoryProvider.overrideWithValue(repo),
        sessionRepositoryProvider.overrideWithValue(session),
      ]);
      addTearDown(c.dispose);
      return c;
    }

    test('videoPlaylistItemsProvider follows the Video Playlist and is null when it does not exist', () async {
      await repo.createVideoPlaylist('Mix');
      await repo.addToVideoPlaylist('Mix', [_ref('/a.mkv'), _ref('/b.mkv')]);
      final c = container();
      final sub = c.listen(videoPlaylistItemsProvider('Mix'), (_, __) {});
      addTearDown(sub.close);

      expect(sub.read()!.map((m) => m.pathOrUri), ['/a.mkv', '/b.mkv']);
      expect(c.read(videoPlaylistItemsProvider('Nope')), isNull);

      await c.read(libraryControllerProvider.notifier).moveVideoPlaylistItem('Mix', 1, 0);
      expect(sub.read()!.map((m) => m.pathOrUri), ['/b.mkv', '/a.mkv']);

      await c.read(libraryControllerProvider.notifier).deleteVideoPlaylist('Mix');
      expect(sub.read(), isNull);
    });

    test('folderListingProvider reads one level of the disk', () async {
      Directory(joinPath([media.path, 'Extras'])).createSync(recursive: true);
      final c = container();
      final listing = await c.read(folderListingProvider(media.path).future);
      expect(listing.hasError, isFalse);
      expect(listing.folders.map((f) => f.name), ['Extras']);
      expect(listing.media.single.episodeNumber, 1);
    });
  });
}
