// OWNER: LNK-02
//
// Save to Dovo for direct link videos (docs/v1.2/player/LINK_VIDEOS.md): which links qualify, every
// case the option is hidden in (links that can't be saved, items already in Dovo, a save running),
// the flow over a fake native port (Wi-Fi, mobile data asked and declined, success, duplicate,
// failure, cancel), the repointing of the Continue watching item (position, per-file values and
// the resume frame), a save that finished while the app was not running, the native port adapter
// and the menus (the card's ⋯ menu and the player's ⋯ sheet, with "Saving… N %" and Cancel).
//
// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_library/downloads.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/import/import_providers.dart';
import 'package:dovo_features/src/player/dovo_player_actions.dart';
import 'package:dovo_features/src/player/link_save.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dovo/wiring/link_save_wiring.dart';
import '../../library_test_utils.dart';
import 'resume_frames_support.dart' show FakeFrameEncoder, decodedState;

/// A native port the test drives: [start] records the call; [finish], [fail] and [progress] send
/// the events the plugin would.
final class _FakePort implements LinkDownloadPort {
  _FakePort(this.stagingDirectory);

  @override
  final String stagingDirectory;

  @override
  bool allowsInsecureLinks = true;

  LinkHeadInfo headInfo = const LinkHeadInfo(statusCode: 200, sizeBytes: 4000, mimeType: 'video/mp4');
  LinkNetworkInfo networkInfo = const LinkNetworkInfo();
  final started = <({String id, String url, String dest})>[];
  final cancelled = <String>[];
  List<String> activeIds = const [];
  final _events = StreamController<LinkSaveEvent>.broadcast();
  final _startedSignal = StreamController<void>.broadcast();

  @override
  Future<LinkHeadInfo> head(String url) async => headInfo;

  @override
  Future<LinkNetworkInfo> network() async => networkInfo;

  @override
  Future<void> start({required String id, required String url, required String destinationPath}) async {
    started.add((id: id, url: url, dest: destinationPath));
    _startedSignal.add(null);
  }

  @override
  Future<void> cancel(String id) async {
    cancelled.add(id);
    final s = started.where((s) => s.id == id).lastOrNull;
    if (s != null) {
      final f = File(s.dest);
      if (f.existsSync()) f.deleteSync();
    }
    _events.add(LinkSaveCancelledEvent(id));
  }

  @override
  Future<List<String>> active() async => activeIds;

  @override
  Stream<LinkSaveEvent> get events => _events.stream;

  Future<void> get nextStart => _startedSignal.stream.first;

  void progress(int received, int total) => _events.add(LinkSaveProgressEvent(started.last.id, received, total));

  /// Writes [bytes] at the last download's destination and reports it done.
  void finish(List<int> bytes) {
    final s = started.last;
    File(s.dest)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    _events.add(LinkSaveDoneEvent(s.id, s.dest));
  }

  void fail(LinkSaveFailure failure, {int? status}) {
    final s = started.last;
    File(s.dest)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    _events.add(LinkSaveFailedEvent(s.id, failure, statusCode: status));
  }

  Future<void> close() async {
    await _events.close();
    await _startedSignal.close();
  }
}

List<int> _bytes(int n, {int seed = 1}) => List<int>.generate(n, (i) => (i * seed + 7) % 251);

/// A library, an import service, a fake port and a provider container over a [LibraryTestEnv].
final class _Rig {
  _Rig._(this.env, this.root, this.staging, this.store, this.imports, this.port, this.container, this.frameMoves);

  final LibraryTestEnv env;
  final Directory root;
  final Directory staging;
  final LibraryStore store;
  final ImportService imports;
  final _FakePort port;
  final ProviderContainer container;
  final List<(String, String)> frameMoves;

  static Future<_Rig> open() async {
    final env = await LibraryTestEnv.create();
    final root = Directory.systemTemp.createTempSync('lnk02_lib_');
    final staging = Directory.systemTemp.createTempSync('lnk02_stage_');
    final store = await LibraryStore.open(root: root.path, background: false);
    final imports = ImportService(store: store);
    final port = _FakePort(staging.path);
    final container = ProviderContainer(overrides: [
      ...env.overrides,
      libraryStoreProvider.overrideWithValue(store),
      importServiceProvider.overrideWithValue(imports),
      linkDownloadPortProvider.overrideWithValue(port),
    ]);
    return _Rig._(env, root, staging, store, imports, port, container, []);
  }

  LinkSaveController get controller => container.read(linkSaveControllerProvider.notifier);

  Future<void> close() async {
    container.dispose();
    await port.close();
    await imports.dispose();
    await store.close();
    await env.dispose();
    root.deleteSync(recursive: true);
    staging.deleteSync(recursive: true);
  }
}

MediaRef _link(String url) => MediaUrl.tryParse(url)!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('which links', () {
    test('http(s) links ending in a library video extension, a query string allowed', () {
      for (final url in [
        'https://example.com/a/Trip.mp4',
        'http://example.com/clip.MKV',
        'https://cdn.example.com/v/clip.webm?token=abc&x=1',
        'https://example.com/old.avi',
        'https://example.com/tv.ts',
        'https://example.com/m.m4v#t=10',
        for (final ext in linkSaveVideoExtensions) 'https://example.com/v.$ext',
      ]) {
        expect(isSaveableLink(url), isTrue, reason: url);
      }
      expect(linkFileName('https://cdn.example.com/v/My%20Trip.mp4?token=abc'), 'My Trip.mp4');
    });

    test('never HLS, DASH, RTSP/RTMP, other files, no extension, headers or live streams', () {
      for (final url in [
        'https://example.com/live/index.m3u8',
        'https://example.com/manifest.mpd',
        'rtsp://example.com/stream.mp4',
        'rtmp://example.com/live/stream.mp4',
        'ftp://example.com/a.mp4',
        'https://example.com/page.html',
        'https://example.com/photo.jpg',
        'https://example.com/watch?v=abc',
        'https://example.com/',
        'https://example.com/video',
        'https://example.com/.mp4',
        'file:///tmp/a.mp4',
      ]) {
        expect(isSaveableLink(url), isFalse, reason: url);
      }
      expect(isSaveableLink('https://example.com/a.mp4', hasHeaders: true), isFalse);
      expect(isSaveableLink('https://example.com/a.mp4', isLive: true), isFalse);
      expect(isSaveableLink('http://example.com/a.mp4', allowInsecure: false), isFalse, reason: 'iOS blocks plain http');
      expect(isSaveableLink('https://example.com/a.mp4', allowInsecure: false), isTrue);
    });

    test('the download id is stable per link', () {
      expect(linkSaveIdFor('https://example.com/a.mp4'), linkSaveIdFor('https://example.com/a.mp4'));
      expect(linkSaveIdFor('https://example.com/a.mp4'), isNot(linkSaveIdFor('https://example.com/b.mp4')));
      expect(linkSaveIdFor('https://example.com/a.mp4'), startsWith('lnk_'));
    });

    test('sizes read "About N MB"', () {
      expect(approximateSize(null), isNull);
      expect(approximateSize(42 * 1000 * 1000), 'About 42 MB');
      expect(approximateSize(1500), 'About 1 MB');
      expect(approximateSize(1200 * 1000 * 1000), 'About 1.2 GB');
    });
  });

  group('the flow', () {
    test('on Wi-Fi it starts at once, imports into Imported and is then hidden', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/v/Trip.mp4?sig=1');
      expect(rig.controller.availability(media), isA<LinkSaveOffered>());

      var asked = false;
      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (_) async => asked = true);
      await started;
      final running = rig.controller.availability(media) as LinkSaveRunning;
      expect(running.progress.label, 'Saving… 0 %');
      rig.port.progress(1700, 4000);
      await pumpEventQueue();
      expect((rig.controller.availability(media) as LinkSaveRunning).progress.label, 'Saving… 42 %');
      rig.port.finish(_bytes(4000));
      final r = await result;

      expect(asked, isFalse, reason: 'Wi-Fi: no question');
      expect(r.kind, LinkSaveResultKind.saved);
      expect(r.entry!.displayName, 'Trip.mp4');
      expect(r.entry!.sourceHint, SourceHint.player);
      expect(r.entry!.folderId, isNull);
      expect(File(rig.port.started.single.dest).existsSync(), isFalse, reason: 'the staged download is gone');
      expect(rig.env.library.pendingLinkSaves(), isEmpty);
      expect(rig.controller.availability(media), isA<LinkSaveHidden>(), reason: 'already in Dovo');
      final again = await rig.controller.save(media, confirmMobileData: (_) async => true);
      expect(again.kind, LinkSaveResultKind.alreadySaved);
      expect(again.entry!.id, r.entry!.id);
      expect(rig.port.started, hasLength(1), reason: 'the same link is not downloaded again');
      expect(linkSaveMessage(r), ('Saved to Dovo', DovoToastKind.success));
      expect(linkSaveMessage(again), ('Already in Dovo', DovoToastKind.info));
    });

    test('on mobile data it asks with the size; declined, nothing starts', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      rig.port.networkInfo = const LinkNetworkInfo(expensive: true);
      rig.port.headInfo = const LinkHeadInfo(statusCode: 200, sizeBytes: 42 * 1000 * 1000);
      final media = _link('https://example.com/a.mkv');
      int? askedSize;
      final r = await rig.controller.save(media, confirmMobileData: (size) async {
        askedSize = size;
        return false;
      });
      expect(askedSize, 42 * 1000 * 1000);
      expect(r.kind, LinkSaveResultKind.declined);
      expect(rig.port.started, isEmpty);
      expect(linkSaveMessage(r), isNull);
      expect(rig.controller.availability(media), isA<LinkSaveOffered>());
    });

    test('on mobile data, accepted, it saves; an unknown size is fine', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      rig.port.networkInfo = const LinkNetworkInfo(expensive: true);
      rig.port.headInfo = const LinkHeadInfo(statusCode: 405);
      final media = _link('https://example.com/a.mkv');
      int? askedSize = -1;
      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (size) async {
        askedSize = size;
        return true;
      });
      await started;
      rig.port.finish(_bytes(3000, seed: 3));
      expect((await result).kind, LinkSaveResultKind.saved);
      expect(askedSize, isNull);
    });

    test('the same content already in the library says "Already in Dovo" and points at it', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final src = File('${rig.staging.path}/../lnk02_dup_${DateTime.now().microsecondsSinceEpoch}.mp4')..writeAsBytesSync(_bytes(5000, seed: 5));
      addTearDown(() => src.existsSync() ? src.deleteSync() : null);
      final existing = (await rig.imports.result(rig.imports.enqueue(ImportSource.file(src.path)))).entry!;
      final media = _link('https://example.com/copy.mp4');
      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.finish(_bytes(5000, seed: 5));
      final r = await result;
      expect(r.kind, LinkSaveResultKind.alreadySaved);
      expect(r.entry!.id, existing.id);
      expect(rig.store.reader.allEntries(), hasLength(1));
      expect(rig.controller.availability(media), isA<LinkSaveHidden>());
    });

    test('a server error, a full disk and an unreachable network fail with a clear toast and leave nothing', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/gone.mp4');
      var started = rig.port.nextStart;
      var result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.fail(LinkSaveFailure.server, status: 503);
      var r = await result;
      expect(r.kind, LinkSaveResultKind.failed);
      expect(r.failure, LinkSaveFailure.server);
      expect(linkSaveMessage(r)!.$1, contains('error 503'));
      expect(linkSaveMessage(r)!.$2, DovoToastKind.error);
      expect(File(rig.port.started.last.dest).existsSync(), isFalse, reason: 'partial files are deleted');
      expect(rig.env.library.pendingLinkSaves(), isEmpty);

      started = rig.port.nextStart;
      result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.fail(LinkSaveFailure.disk);
      r = await result;
      expect(linkSaveMessage(r)!.$1, contains("isn't enough space"));
      expect(File(rig.port.started.last.dest).existsSync(), isFalse);

      rig.port.headInfo = const LinkHeadInfo(statusCode: 404);
      r = await rig.controller.save(media, confirmMobileData: (_) async => true);
      expect(r.failure, LinkSaveFailure.server);
      expect(r.statusCode, 404);
      rig.port.headInfo = const LinkHeadInfo(statusCode: 200, mimeType: 'text/html');
      r = await rig.controller.save(media, confirmMobileData: (_) async => true);
      expect(r.failure, LinkSaveFailure.notVideo);
      rig.port.headInfo = const LinkHeadInfo(statusCode: 0);
      rig.port.networkInfo = const LinkNetworkInfo(reachable: false);
      r = await rig.controller.save(media, confirmMobileData: (_) async => true);
      expect(r.failure, LinkSaveFailure.network);
      expect(linkSaveMessage(r)!.$1, contains('connection'));
      expect(rig.port.started, hasLength(2), reason: 'early failures start nothing');
      expect(rig.store.reader.allEntries(), isEmpty);
      expect(rig.controller.availability(media), isA<LinkSaveOffered>());
    });

    test('cancel stops the download and leaves nothing', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/long.mov');
      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      await rig.controller.cancel(media.pathOrUri);
      final r = await result;
      expect(r.kind, LinkSaveResultKind.cancelled);
      expect(rig.port.cancelled, [linkSaveIdFor(media.pathOrUri)]);
      expect(linkSaveMessage(r), ('Saving cancelled', DovoToastKind.info));
      expect(rig.store.reader.allEntries(), isEmpty);
      expect(rig.controller.availability(media), isA<LinkSaveOffered>());
    });

    test('a second save of a link already saving does nothing', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/a.mp4');
      final started = rig.port.nextStart;
      final first = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      expect((await rig.controller.save(media, confirmMobileData: (_) async => true)).kind, LinkSaveResultKind.unavailable);
      rig.port.finish(_bytes(100));
      expect((await first).kind, LinkSaveResultKind.saved);
      expect(rig.port.started, hasLength(1));
    });

    test('a save that finished while the app was not running is imported on the next start', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      const url = 'https://example.com/night.mp4';
      final id = linkSaveIdFor(url);
      final dest = '${rig.staging.path}/$id.mp4';
      File(dest).writeAsBytesSync(_bytes(2500, seed: 9));
      await rig.env.library.setPendingLinkSave(id, {'url': url, 'title': 'night.mp4', 'dest': dest});
      await rig.env.library.setPendingLinkSave('lnk_gone', {'url': 'https://example.com/gone.mp4', 'title': 'gone.mp4', 'dest': '${rig.staging.path}/none.mp4'});
      rig.controller; // created: picks up the pending saves
      // A time limit, not a try count: the import does real file I/O, which a loaded parallel run
      // can stretch past a couple of seconds.
      final wait = Stopwatch()..start();
      while ((rig.store.reader.allEntries().isEmpty || rig.env.library.pendingLinkSaves().isNotEmpty) &&
          wait.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(rig.store.reader.allEntries().single.displayName, 'night.mp4');
      expect(rig.env.library.pendingLinkSaves(), isEmpty);
      expect(rig.controller.availability(_link(url)), isA<LinkSaveHidden>());
    });
  });

  group('hidden', () {
    test('without a port or a library nothing is offered', () async {
      final env = await LibraryTestEnv.create();
      addTearDown(env.dispose);
      final container = ProviderContainer(overrides: env.overrides);
      addTearDown(container.dispose);
      final media = _link('https://example.com/a.mp4');
      expect(container.read(linkSaveControllerProvider.notifier).availability(media), isA<LinkSaveHidden>());
      final port = _FakePort(Directory.systemTemp.path);
      addTearDown(port.close);
      final noLibrary = ProviderContainer(overrides: [...env.overrides, linkDownloadPortProvider.overrideWithValue(port)]);
      addTearDown(noLibrary.dispose);
      expect(noLibrary.read(linkSaveControllerProvider.notifier).availability(media), isA<LinkSaveHidden>());
    });

    test('links that cannot be saved, local files and saved links are hidden; a deleted entry drops the record', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final c = rig.controller;
      expect(c.availability(_link('https://example.com/live.m3u8')), isA<LinkSaveHidden>());
      expect(c.availability(_link('rtsp://example.com/cam.mp4')), isA<LinkSaveHidden>());
      const page = 'https://example.com/movie.php';
      expect(c.availability(const MediaRef(id: page, title: 'movie', pathOrUri: page, isRemote: true)), isA<LinkSaveHidden>());
      expect(c.availability(_link('https://example.com/a.mp4'), hasHeaders: true), isA<LinkSaveHidden>());
      expect(c.availability(_link('https://example.com/a.mp4'), isLive: true), isA<LinkSaveHidden>());
      expect(c.availability(LibraryRepository.mediaRefForFile('/tmp/a.mp4')), isA<LinkSaveHidden>(), reason: 'local files use Save to Dovo folder');

      final media = _link('https://example.com/kept.mp4');
      final started = rig.port.nextStart;
      final result = c.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.finish(_bytes(800, seed: 4));
      final entry = (await result).entry!;
      expect(c.availability(media), isA<LinkSaveHidden>());
      expect(rig.env.library.savedEntryIdFor(media.pathOrUri), entry.id.value);

      await rig.store.write((w, now) => w.trashEntries([entry.id], now: now));
      expect(c.availability(media), isA<LinkSaveOffered>(), reason: 'its entry was deleted');
      await pumpEventQueue();
      expect(rig.env.library.savedEntryIdFor(media.pathOrUri), isNull, reason: 'the record is dropped');
    });

    test('plain http links are hidden with the iOS port (App Transport Security blocks them)', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      expect(NativeLinkDownloadPort(stagingDirectory: rig.staging.path).allowsInsecureLinks, isFalse);
      rig.port.allowsInsecureLinks = false;
      final http = _link('http://example.com/movie.mp4').copyWith(duration: const Duration(minutes: 3));
      expect(rig.controller.availability(http), isA<LinkSaveHidden>());
      expect(rig.controller.cardAvailability(http), isA<LinkSaveHidden>());
      final r = await rig.controller.save(http, confirmMobileData: (_) async => true);
      expect(r.failure, LinkSaveFailure.insecure);
      expect(rig.port.started, isEmpty, reason: 'nothing is downloaded');
      expect(rig.controller.availability(_link('https://example.com/movie.mp4')), isA<LinkSaveOffered>());
    });

    test('the card hides a link whose length was never known (a possible live stream)', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final c = rig.controller;
      final live = _link('https://iptv.example.com/channel/7.ts');
      expect(live.duration, Duration.zero);
      expect(c.cardAvailability(live), isA<LinkSaveHidden>(), reason: 'no length: may be live');
      expect(c.availability(live), isA<LinkSaveOffered>(), reason: 'the plain check knows nothing of liveness');
      expect(c.cardAvailability(live.copyWith(duration: const Duration(minutes: 20))), isA<LinkSaveOffered>(),
          reason: 'the history kept its duration');
      await rig.env.session.saveResumePosition(live.id, const Duration(minutes: 2), const Duration(minutes: 20));
      expect(c.cardAvailability(live), isA<LinkSaveOffered>(), reason: 'the resume point kept the length');
    });

    test('a local file under the library root or already saved is not offered "Save to Dovo folder"', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final store = rig.store;
      final src = File('${rig.staging.path}/Holiday.mov')..writeAsBytesSync(_bytes(3000, seed: 2));
      final entry = (await rig.imports.result(rig.imports.enqueue(ImportSource.file(src.path)))).entry!;
      final inLibrary = LibraryRepository.mediaRefForFile(store.paths.entryFile(entry.id, entry.displayName));
      expect(isUnderLibraryRoot(store, inLibrary.pathOrUri), isTrue);
      expect(mediaAlreadyInDovo(inLibrary, repo: rig.env.library, store: store), isTrue);
      final outside = LibraryRepository.mediaRefForFile(src.path);
      expect(mediaAlreadyInDovo(outside, repo: rig.env.library, store: store), isFalse);
      await rig.env.library.rememberSavedEntry(outside.pathOrUri, entry.id.value);
      expect(mediaAlreadyInDovo(outside, repo: rig.env.library, store: store), isTrue, reason: 'the duplicate check found it');
      expect(mediaAlreadyInDovo(outside, repo: rig.env.library, store: null), isFalse);
    });
  });

  group('repointing', () {
    test('the Continue watching item plays the saved file at the same position, with its frame', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/show/Episode.mp4');
      final other = LibraryRepository.mediaRefForFile('/tmp/other.mp4');
      await rig.env.library.recordPlayed(media.copyWith(duration: const Duration(minutes: 40)));
      await rig.env.library.recordPlayed(other);
      await rig.env.session.saveResumePosition(media.id, const Duration(minutes: 12), const Duration(minutes: 40));
      await rig.env.session.saveSubtitleDelay(media.id, const Duration(milliseconds: 300));

      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.finish(_bytes(1200, seed: 6));
      final entry = (await result).entry!;
      final path = rig.store.paths.entryFile(entry.id, entry.displayName);

      final history = rig.env.library.getRecentlyPlayed();
      expect(history.map((m) => m.pathOrUri), [other.pathOrUri, path], reason: 'in place, the link replaced');
      expect(history.last.isRemote, isFalse);
      expect(history.last.duration, const Duration(minutes: 40));
      expect(rig.env.session.getResumeInfo(path), const ResumeInfo(position: Duration(minutes: 12), duration: Duration(minutes: 40)));
      expect(rig.env.session.getSubtitleDelay(path), const Duration(milliseconds: 300));
      expect(rig.env.session.getResumeInfo(media.id), isNull);
    });

    test('a link still playing when its save finishes keeps its resume point and frame on the saved file', () async {
      final rig = await _Rig.open();
      addTearDown(rig.close);
      final media = _link('https://example.com/show/Live.mp4');
      final player = rig.container.read(playerControllerProvider.notifier);
      await rig.container.read(queueControllerProvider.notifier).playFrom([media]);
      await pumpEventQueue();
      await player.pause();
      await player.seek(const Duration(minutes: 3));
      await pumpEventQueue();

      final started = rig.port.nextStart;
      final result = rig.controller.save(media, confirmMobileData: (_) async => true);
      await started;
      rig.port.finish(_bytes(1500, seed: 9));
      final entry = (await result).entry!;
      final path = rig.store.paths.entryFile(entry.id, entry.displayName);
      expect(rig.env.session.getResumeInfo(path)!.position, const Duration(minutes: 3));
      expect(player.storageRefFor(media).pathOrUri, path);

      // Watching goes on with the link; then the player closes.
      await player.seek(const Duration(minutes: 7));
      await pumpEventQueue();
      player.saveResumePoint();
      await player.setSubtitleDelay(const Duration(milliseconds: 250));
      await player.stopAndClear();
      await pumpEventQueue();

      expect(rig.env.session.getResumeInfo(path)!.position, const Duration(minutes: 7), reason: 'the final position');
      expect(rig.env.session.getSubtitleDelay(path), const Duration(milliseconds: 250));
      expect(rig.env.session.getResumeInfo(media.id), isNull, reason: 'no orphaned link values');
      expect(rig.env.library.getRecentlyPlayed().map((m) => m.pathOrUri), [path]);

      // The frame captured on leaving goes under the saved file (retainOnly keeps it).
      final store = ResumeFrameStore(root: '${rig.staging.path}/frames', encoder: FakeFrameEncoder());
      final capturer = ResumeFrameCapturer(engine: rig.env.engine, store: store, keyOf: (m) => player.storageRefFor(m).pathOrUri);
      expect(await capturer.capture(decodedState(media, status: PlaybackStatus.paused, position: const Duration(minutes: 7))), isTrue);
      expect(store.lookup(path), isNotNull);
      expect(store.lookup(media.pathOrUri), isNull);
    });

    test('repointContinueWatchingItem moves the history entry, the resume values and the frame', () async {
      final env = await LibraryTestEnv.create();
      addTearDown(env.dispose);
      final from = _link('https://example.com/a.mp4');
      final to = LibraryRepository.mediaRefForFile('/data/a.mp4');
      await env.library.recordPlayed(from);
      await env.session.saveResumePosition(from.id, const Duration(seconds: 90), const Duration(minutes: 5));
      final moves = <(String, String)>[];
      final listed = await repointContinueWatchingItem(
        from: from,
        to: to,
        library: env.library,
        session: env.session,
        moveResumeFrame: (a, b) async {
          moves.add((a, b));
          return true;
        },
      );
      expect(listed, isTrue);
      expect(env.library.getRecentlyPlayed().single.pathOrUri, to.pathOrUri);
      expect(env.session.getResumeInfo(to.id)!.position, const Duration(seconds: 90));
      expect(moves, [(from.pathOrUri, to.pathOrUri)]);
      expect(
        await repointContinueWatchingItem(from: from, to: to, library: env.library, session: env.session),
        isFalse,
        reason: 'no longer listed',
      );
    });
  });

  group('the native port adapter', () {
    test('maps the plugin events and failures', () {
      expect(NativeLinkDownloadPort.linkSaveEventOf(const LinkDownloadProgress('a', 5, 10)), isA<LinkSaveProgressEvent>());
      expect((NativeLinkDownloadPort.linkSaveEventOf(const LinkDownloadFinished('a', '/p')) as LinkSaveDoneEvent).path, '/p');
      final failed = NativeLinkDownloadPort.linkSaveEventOf(const LinkDownloadFailed('a', LinkDownloadFailure.server, statusCode: 500))
          as LinkSaveFailedEvent;
      expect(failed.failure, LinkSaveFailure.server);
      expect(failed.statusCode, 500);
      expect(NativeLinkDownloadPort.linkSaveEventOf(const LinkDownloadCancelled('a')), isA<LinkSaveCancelledEvent>());
      for (final f in LinkDownloadFailure.values) {
        expect(NativeLinkDownloadPort.failureOf(f).name, f.name);
      }
    });

    test('overrides on iOS and Android, with the staging folder under Application Support', () async {
      final support = Directory.systemTemp.createTempSync('lnk02_support_');
      addTearDown(() => support.deleteSync(recursive: true));
      expect(await linkSaveOverrides(platform: TargetPlatform.macOS, supportDirectory: support.path), isEmpty);
      expect(await linkSaveOverrides(platform: TargetPlatform.android, supportDirectory: support.path), hasLength(2));
      final overrides = await linkSaveOverrides(platform: TargetPlatform.iOS, supportDirectory: support.path);
      expect(overrides, hasLength(2));
      expect(Directory(linkSaveStagingIn(support.path)).existsSync(), isTrue);
      expect(linkSaveStagingIn('/s'), '/s/dovo/link_saves/files');
    });
  });

  group('menus', () {
    testWidgets('the card menu offers Save to Dovo, then Saving… N % with Cancel saving; the toast follows', (tester) async {
      useSurface(tester, librarySurfaces[1]);
      final rig = (await tester.runAsync(_Rig.open))!;
      final media = _link('https://example.com/menu.mp4').copyWith(duration: const Duration(minutes: 4));
      late WidgetRef ref;
      late BuildContext ctx;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: rig.container,
        child: MaterialApp(
          theme: DovoTheme.darkTheme,
          home: Consumer(builder: (context, r, _) {
            ref = r;
            ctx = context;
            r.watch(linkSaveControllerProvider);
            return const SizedBox.expand();
          }),
        ),
      ));
      await pumpFrames(tester);
      var entries = linkSaveMenuEntries(ctx, ref, media);
      expect(entries.map((e) => (e as DovoMenuItem).label), ['Save to Dovo']);

      late Future<LinkSaveResult> result;
      await tester.runAsync(() async {
        final started = rig.port.nextStart;
        result = saveLinkToDovo(ctx, ref, media);
        await started;
        rig.port.progress(2100, 5000);
        await pumpEventQueue();
      });
      await tester.pump();
      entries = linkSaveMenuEntries(ctx, ref, media);
      expect(entries.map((e) => (e as DovoMenuItem).label), ['Saving… 42 %', 'Cancel saving']);
      expect((entries.first as DovoMenuItem).enabled, isFalse);
      expect(find.text('Saving… 42 %'), findsOneWidget, reason: 'the progress toast');
      expect(find.text('Cancel'), findsOneWidget);

      await tester.runAsync(() async {
        rig.port.finish(_bytes(5000, seed: 8));
        await result;
      });
      await pumpFrames(tester);
      expect(find.text('Saved to Dovo'), findsOneWidget);
      expect(linkSaveMenuEntries(ctx, ref, media), isEmpty, reason: 'already in Dovo');

      DovoToast.dismiss();
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(rig.close);
    });

    testWidgets('the player sheet rows: Save to Dovo for a link, Saving… with Cancel while it runs', (tester) async {
      useSurface(tester, librarySurfaces[1]);
      final rig = (await tester.runAsync(_Rig.open))!;
      final media = _link('https://example.com/sheet.webm');
      late WidgetRef ref;
      late BuildContext ctx;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: rig.container,
        child: MaterialApp(
          theme: DovoTheme.darkTheme,
          home: Consumer(builder: (context, r, _) {
            ref = r;
            ctx = context;
            return Column(children: playerLinkSaveTiles(r, actionRef: r, toastContext: context, closeThen: (a) => a()));
          }),
        ),
      ));
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('player-sheet-save-link')), findsNothing, reason: 'nothing playing');

      // A live .ts link: playing, but no length.
      final live = _link('https://iptv.example.com/channel/7.ts');
      await tester.runAsync(() async {
        await ref.read(queueControllerProvider.notifier).playFrom([live]);
        await pumpEventQueue();
        rig.env.engine.emitMockSnapshot(const PlayerSnapshot(status: PlaybackStatus.playing, position: Duration(seconds: 30)));
        await pumpEventQueue();
      });
      await pumpFrames(tester);
      expect(find.text('Save to Dovo'), findsNothing, reason: 'a live stream is never offered');
      // While a link still loads it is not offered either.
      await tester.runAsync(() async {
        rig.env.engine.emitMockSnapshot(const PlayerSnapshot(status: PlaybackStatus.loading));
        await pumpEventQueue();
      });
      await pumpFrames(tester);
      expect(find.text('Save to Dovo'), findsNothing, reason: 'still loading');

      await tester.runAsync(() => ref.read(queueControllerProvider.notifier).playFrom([media]));
      await pumpFrames(tester);
      expect(find.text('Save to Dovo'), findsOneWidget);
      expect(saveableCurrentMedia(ref), isNull, reason: 'the local entry stays hidden for a link');

      await tester.runAsync(() async {
        final started = rig.port.nextStart;
        unawaited(saveLinkToDovo(ctx, ref, media, inPlayer: true));
        await started;
        rig.port.progress(500, 1000);
        await pumpEventQueue();
      });
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('player-sheet-saving-link')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('player-sheet-saving-link')), matching: find.text('Saving… 50 %')), findsOneWidget);
      final cancel = find.byKey(const ValueKey('player-sheet-cancel-save-link'));
      expect(tester.getSize(cancel).height, greaterThanOrEqualTo(44));
      await tester.tap(cancel);
      await tester.runAsync(() async {
        for (var i = 0; i < 50 && rig.container.read(linkSaveControllerProvider).isNotEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await pumpFrames(tester);
      expect(rig.port.cancelled, hasLength(1));
      expect(find.text('Save to Dovo'), findsOneWidget);
      expect(find.text('Saving cancelled'), findsOneWidget);

      DovoToast.dismiss();
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(rig.close);
    });
  });
}
