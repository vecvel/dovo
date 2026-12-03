// Deleted files leave no links (owner rule 2026-12-03): once a file is deleted, nothing in the app
// shows it, plays it or points to it.
//
// 1. Recently deleted hides every link (Continue watching, video playlists, Recents, Favourites,
//    the Home sections) and Restore brings them back as they were: resume position and frame,
//    the place in each playlist, the favourite, Recents.
// 2. Removed for good (Empty now, the expiry sweep): every link goes, with the resume position,
//    other per-file values, resume frame and cached thumbnails.
// 3. A file outside the library that is gone loses its links at the start check and when its
//    linked folder is read again.
// 4. The play queue: a deleted playing file skips to the next item, or playback stops.

// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/files_home.dart';
import 'package:dovo_features/src/library/filters/filter_providers.dart';
import 'package:dovo_features/src/library/thumbs/thumb_key.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../library_test_utils.dart';
import '../link_videos/resume_frames_support.dart' show FakeFrameEncoder;
import '../thumbs/thumb_fakes.dart';

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Waits (at most a second) for the work a library write starts (preferences, files) to make [done]
/// true.
Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory root;
  late Directory outside;
  late DateTime clock;
  late LibraryStore store;
  late LibraryTestEnv env;
  late ResumeFrameStore frames;
  late MemoryThumbDisk thumbsDisk;
  late ProviderContainer c;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('dovo_unlink_');
    outside = Directory('${root.path}/outside')..createSync();
    clock = DateTime.utc(2026, 12, 1, 12);
    store = await LibraryStore.open(root: '${root.path}/library', background: false, clock: () => clock);
    env = await LibraryTestEnv.create();
    frames = ResumeFrameStore(root: '${root.path}/frames', encoder: FakeFrameEncoder());
    await frames.open();
    thumbsDisk = MemoryThumbDisk();
    c = ProviderContainer(overrides: mergeTestOverrides([
      ...env.overrides,
      libraryStoreProvider.overrideWithValue(store),
      resumeFrameStoreProvider.overrideWithValue(frames),
      thumbnailServiceProvider.overrideWithValue(ThumbnailService(disk: thumbsDisk, generator: FakeGenerator(disk: thumbsDisk))),
    ]));
    c.listen(libraryControllerProvider, (_, __) {});
    c.listen(queueControllerProvider, (_, __) {});
  });

  tearDown(() async {
    c.dispose();
    await store.close();
    await env.dispose();
    root.deleteSync(recursive: true);
  });

  LibraryController controller() => c.read(libraryControllerProvider.notifier);
  List<String> shownRecent() => [for (final item in c.read(libraryControllerProvider).recent) item.media.pathOrUri];
  List<String> shownPlaylist(String name) => [for (final m in controller().videoPlaylistItems(name)) m.pathOrUri];

  Future<FileEntry> addVideo(String name) => store.write((w, now) {
        final job = w.beginImport(now: now);
        (w.fs.openPart(job.id)..writeFromSync([1, 2, 3])).closeSync();
        return w.commitImport(job.id, ImportedFileInfo(displayName: name, kind: FileKind.video), now: now);
      });

  MediaRef refOf(FileEntry e) => localRef(store.paths.entryFile(e.id, e.displayName));

  Future<void> trash(FileEntry e) async {
    await store.write((w, now) => w.trashEntries([e.id], now: now));
    await _settle();
  }

  Future<void> restore(FileEntry e) async {
    await store.write((w, now) => w.restore(e.id, now: now));
    await _settle();
  }

  /// [e] watched for 5 of 40 minutes with a resume frame, in history and in playlist `Trip`
  /// between [before] and [after].
  Future<MediaRef> watched(FileEntry e, {required MediaRef before, required MediaRef after}) async {
    final media = refOf(e);
    for (final m in [after, media, before]) {
      await env.library.recordPlayed(m);
    }
    await env.session.saveResumePosition(media.pathOrUri, const Duration(minutes: 5), const Duration(minutes: 40));
    expect(await frames.save(media.pathOrUri, Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2, 3])), isTrue);
    await env.library.createVideoPlaylist('Trip');
    await env.library.addToVideoPlaylist('Trip', [before, media, after]);
    await controller().refresh();
    return media;
  }

  group('Recently deleted hides the links; Restore brings them back', () {
    test('Continue watching: hidden while trashed, back in place with its resume position and frame', () async {
      final a = refOf(await addVideo('A.mp4'));
      final b = refOf(await addVideo('B.mp4'));
      final entry = await addVideo('Trip.mp4');
      final media = await watched(entry, before: a, after: b);
      expect(shownRecent(), [a.pathOrUri, media.pathOrUri, b.pathOrUri]);

      await trash(entry);
      expect(shownRecent(), [a.pathOrUri, b.pathOrUri]);
      // A refresh while it is hidden keeps what Restore needs.
      await controller().refresh();
      expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), contains(media.pathOrUri));
      expect(frames.lookup(media.pathOrUri), isNotNull);

      await restore(entry);
      final recent = c.read(libraryControllerProvider).recent;
      expect(shownRecent(), [a.pathOrUri, media.pathOrUri, b.pathOrUri]);
      expect(recent[1].resume?.position, const Duration(minutes: 5));
      expect(frames.lookup(media.pathOrUri), isNotNull);
    });

    test('video playlist: hidden while trashed, back at its place after Restore', () async {
      final a = refOf(await addVideo('A.mp4'));
      final b = refOf(await addVideo('B.mp4'));
      final entry = await addVideo('Trip.mp4');
      final media = await watched(entry, before: a, after: b);

      await trash(entry);
      expect(shownPlaylist('Trip'), [a.pathOrUri, b.pathOrUri]);
      expect(c.read(libraryControllerProvider).videoPlaylists.single.itemCount, 2);
      // Edits count the shown rows: removing the second shown row removes B, not the hidden file.
      await controller().removeFromVideoPlaylist('Trip', 1);
      expect(shownPlaylist('Trip'), [a.pathOrUri]);

      await restore(entry);
      expect(shownPlaylist('Trip'), [a.pathOrUri, media.pathOrUri]);
      expect(c.read(libraryControllerProvider).videoPlaylists.single.itemCount, 2);
    });

    test('Recents, Favourites and the Home sections: hidden while trashed, back after Restore', () async {
      final entry = await addVideo('Trip.mp4');
      await store.write((w, now) {
        w.setEntryFavourite(entry.id, true);
        w.markOpened(entry.id, now: now);
      });
      final videos = (filter: LibraryFilter.videos, subFilter: null);
      c.listen(favouritesProvider, (_, __) {});
      c.listen(recentFileOpensProvider, (_, __) {});
      c.listen(libraryFilterEntriesProvider(videos), (_, __) {});
      await _settle();
      expect(c.read(favouritesProvider), hasLength(1));
      expect(c.read(recentFileOpensProvider), hasLength(1));
      expect(c.read(libraryFilterEntriesProvider(videos)).length, 1);

      await trash(entry);
      expect(c.read(favouritesProvider), isEmpty);
      expect(c.read(recentFileOpensProvider), isEmpty);
      expect(c.read(libraryFilterEntriesProvider(videos)).length, 0);

      await restore(entry);
      expect(c.read(favouritesProvider), hasLength(1));
      expect(c.read(recentFileOpensProvider), hasLength(1));
      expect(c.read(libraryFilterEntriesProvider(videos)).length, 1);
    });
  });

  test('removed for good (Empty now): every link goes, with resume values, frame and thumbnails', () async {
    final a = refOf(await addVideo('A.mp4'));
    final b = refOf(await addVideo('B.mp4'));
    final entry = await addVideo('Trip.mp4');
    final media = await watched(entry, before: a, after: b);
    await store.write((w, now) {
      w.setEntryFavourite(entry.id, true);
      w.markOpened(entry.id, now: now);
    });
    // A value saved under the file's earlier name, and a cached library thumbnail.
    final oldName = '${store.paths.entryDir(entry.id)}/Old name.mp4';
    await env.session.saveSubtitleDelay(oldName, const Duration(seconds: 1));
    final thumb = ThumbKey(itemId: entry.id.value, modifiedMs: 1, sizeClass: ThumbSizeClass.m);
    thumbsDisk.files[thumbsDisk.pathOf(thumb)] = 'x';

    await trash(entry);
    await store.write((w, _) => w.emptyTrash());
    await _until(() =>
        thumbsDisk.files.isEmpty &&
        env.session.getSubtitleDelay(oldName) == Duration.zero &&
        frames.lookup(media.pathOrUri) == null &&
        env.library.getVideoPlaylist('Trip').length == 2 &&
        shownRecent().length == 2);

    expect(shownRecent(), [a.pathOrUri, b.pathOrUri]);
    expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), isNot(contains(media.pathOrUri)));
    expect(env.library.getVideoPlaylist('Trip').map((m) => m.pathOrUri), [a.pathOrUri, b.pathOrUri]);
    expect(env.session.getResumeInfo(media.pathOrUri), isNull);
    expect(env.session.getSubtitleDelay(oldName), Duration.zero);
    expect(frames.lookup(media.pathOrUri), isNull);
    expect(thumbsDisk.files, isEmpty);
    expect(c.read(favouritesProvider), isEmpty);
    expect(c.read(recentFileOpensProvider), isEmpty);
  });

  test('removed for good by the expiry sweep: its links go too', () async {
    final a = refOf(await addVideo('A.mp4'));
    final b = refOf(await addVideo('B.mp4'));
    final entry = await addVideo('Trip.mp4');
    final media = await watched(entry, before: a, after: b);

    await trash(entry);
    clock = clock.add(const Duration(days: 31));
    expect((await store.sweepNow()).entries, 1);
    await _until(() => env.library.getVideoPlaylist('Trip').length == 2 && env.session.getResumeInfo(media.pathOrUri) == null);

    expect(env.library.getRecentlyPlayed().map((m) => m.pathOrUri), [a.pathOrUri, b.pathOrUri]);
    expect(env.library.getVideoPlaylist('Trip').map((m) => m.pathOrUri), [a.pathOrUri, b.pathOrUri]);
    expect(env.session.getResumeInfo(media.pathOrUri), isNull);
  });

  group('files outside the library', () {
    test('a missing file leaves Continue watching and its playlist at the start check', () async {
      final kept = File('${outside.path}/Kept.mkv')..writeAsStringSync('x');
      final gone = File('${outside.path}/Gone.mkv')..writeAsStringSync('x');
      final keptRef = localRef(kept.path);
      final goneRef = localRef(gone.path);
      for (final m in [keptRef, goneRef]) {
        await env.library.recordPlayed(m);
      }
      await env.session.saveResumePosition(goneRef.pathOrUri, const Duration(minutes: 3), const Duration(minutes: 30));
      await env.library.createVideoPlaylist('Mix');
      await env.library.addToVideoPlaylist('Mix', [goneRef, keptRef]);
      await controller().refresh();
      gone.deleteSync();

      await controller().forgetMissingFiles();

      expect(shownRecent(), [keptRef.pathOrUri]);
      expect(shownPlaylist('Mix'), [keptRef.pathOrUri]);
      expect(env.library.getVideoPlaylist('Mix').map((m) => m.pathOrUri), [keptRef.pathOrUri]);
      expect(env.session.getResumeInfo(goneRef.pathOrUri), isNull);
    });

    test('reading a linked folder again drops the links to videos that left it', () async {
      final kept = File('${outside.path}/Kept.mkv')..writeAsStringSync('x');
      final gone = File('${outside.path}/Gone.mkv')..writeAsStringSync('x');
      for (final f in [kept, gone]) {
        await env.library.recordPlayed(localRef(f.path));
      }
      await controller().refresh();
      gone.deleteSync();

      // The folder screen watches the listing while it shows.
      final listing = c.listen(folderListingProvider(outside.path), (_, __) {});
      await c.read(folderListingProvider(outside.path).future);
      listing.close();
      await _settle();

      expect(shownRecent(), [kept.path]);
    });
  });

  test('the play queue: a deleted playing file skips to the next item, or playback stops', () async {
    final first = await addVideo('First.mp4');
    final second = await addVideo('Second.mp4');
    final queue = c.read(queueControllerProvider.notifier);
    await queue.playFrom([refOf(first), refOf(second)]);
    await _settle();

    await trash(first);
    expect(c.read(queueControllerProvider).items, [refOf(second)]);
    expect(c.read(queueControllerProvider).currentItem, refOf(second));
    expect(c.read(playerControllerProvider).currentMediaRef, refOf(second));

    await trash(second);
    expect(c.read(queueControllerProvider).items, isEmpty);
    expect(c.read(playerControllerProvider).currentMediaRef, isNull);
  });
}
