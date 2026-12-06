// S11 Share on Wi-Fi: the host's share controller (what plays, and sets of photos, documents and
// videos), the item model, resolving library items to files, the Nearby list, Watch together, the
// selection bar's group, and saving shared items into the library (one at a time, failures and
// retries, cancel), on a fake port, the fake playback engine and a real library store.

// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/share.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/import/import_providers.dart';
import 'package:dovo_features/src/library/selection/selection_bar.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../../tooltip_finder.dart';

class _FakePort implements WifiSharePort {
  final List<({String title, int viewers, bool awake})?> statuses = [];
  final stopTaps = StreamController<void>.broadcast();

  @override
  Future<void> showStatus({required String title, required int viewers, required bool awake}) async =>
      statuses.add((title: title, viewers: viewers, awake: awake));

  @override
  Future<void> hideStatus() async => statuses.add(null);

  @override
  Stream<void> get stopRequests => stopTaps.stream;

  final events$ = StreamController<Map<String, Object?>>.broadcast();
  var follow$ = StreamController<Map<String, Object?>>.broadcast();
  int follows = 0;
  final calls = <String>[];
  String? link = 'http://192.168.1.5:5000/abc/';
  int hostMs = 10000;
  List<WifiShareItem> shared = const [];
  String? sharedTitle;
  bool lastWatchTogether = false;

  /// Download answers by URL: the bytes, or a failure.
  final bodies = <String, List<int>>{};
  final failures = <String, WifiShareDownloadFailure>{};

  /// How many more times a URL is out of reach (the sharing phone stepped away).
  final away = <String, int>{};
  final downloads = <String>[];
  Completer<void>? gate;

  @override
  Stream<Map<String, Object?>> get events => events$.stream;

  @override
  Future<String?> start({
    required List<WifiShareItem> items,
    required String title,
    required String hostName,
    required bool viewerControl,
    bool watchTogether = false,
  }) async {
    shared = items;
    sharedTitle = title;
    lastWatchTogether = watchTogether;
    calls.add('start ${items.map((i) => i.path).join(',')} $hostName watch=$watchTogether');
    if (startGates.isNotEmpty) await startGates.removeAt(0).future;
    return link;
  }

  /// Each start waits for the next of these while any are left (the server still getting ready).
  final startGates = <Completer<void>>[];

  @override
  Future<void> setWatchTogether(bool active) async => calls.add('setWatchTogether $active');

  @override
  Future<void> download(String url, String destination, {void Function(int, int?)? onProgress, bool Function()? cancelled}) async {
    downloads.add(url);
    await gate?.future;
    if (cancelled?.call() ?? false) throw const WifiShareDownloadException(WifiShareDownloadFailure.cancelled);
    final times = away[url] ?? 0;
    if (times > 0) {
      away[url] = times - 1;
      throw const WifiShareDownloadException(WifiShareDownloadFailure.network);
    }
    final failure = failures.remove(url);
    if (failure != null) throw WifiShareDownloadException(failure);
    final body = bodies[url] ?? const [1, 2, 3];
    onProgress?.call(body.length, body.length);
    await File(destination).writeAsBytes(body);
  }

  @override
  Future<void> stop() async => calls.add('stop');

  /// The notification prompt: open until [askAnswer] completes; [askFails] makes it throw.
  int asks = 0;
  Completer<void>? askAnswer;
  bool askFails = false;

  @override
  Future<void> askForNotes() async {
    asks++;
    await askAnswer?.future;
    if (askFails) throw StateError('no prompt');
  }

  @override
  Future<void> updatePlayback({required bool playing, required Duration position, required double rate}) async =>
      calls.add('playback $playing ${position.inSeconds} $rate');

  @override
  Future<void> answerJoin(String id, {required bool allow}) async => calls.add('answer $id $allow');

  @override
  Future<void> removeViewer(String id) async => calls.add('remove $id');

  @override
  Future<void> setViewerControl(bool allowed) async => calls.add('control $allowed');

  @override
  Future<void> startBrowsing() async => calls.add('browse');

  @override
  Future<void> stopBrowsing() async => calls.add('unbrowse');

  @override
  Future<WifiShareJoin?> join(String id, {required String name}) async => _videoJoin;

  @override
  Future<Uint8List?> qrPng(String text) async => null;

  @override
  Stream<Map<String, Object?>> follow(String base) {
    follows++;
    return follow$.stream;
  }

  @override
  Future<({int hostMs, int sentMs, int receivedMs})> clock(String base) async =>
      (hostMs: hostMs, sentMs: 0, receivedMs: 0);

  @override
  Future<void> request(String base, {required String action, required Duration position}) async =>
      calls.add('request $action');
}

const _videoJoin = WifiShareJoin(
  base: 'http://h/t/',
  title: 'A',
  host: 'Asha',
  watchTogether: true,
  items: [SharedItem(index: 0, name: 'a.mkv', kind: SharedKind.video, file: 'i/0/a.mkv', duration: Duration(minutes: 5))],
);

final _setJoin = WifiShareJoin.fromMap({
  'base': 'http://h/t/',
  'title': '3 items',
  'host': 'Asha',
  'items': [
    {'index': 0, 'name': 'Trip.mov', 'kind': 'video', 'file': 'i/0/Trip.mov', 'size': 3, 'durationMs': 60000, 'mime': 'video/quicktime'},
    {'index': 1, 'name': 'IMG_1.HEIC', 'kind': 'photo', 'file': 'i/1/IMG_1.HEIC', 'size': 3, 'thumb': 't/1.jpg', 'mime': 'image/heic'},
    {'index': 2, 'name': 'Plan.pdf', 'kind': 'document', 'file': 'i/2/Plan.pdf', 'size': 3, 'mime': 'application/pdf'},
  ],
})!;

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  late LibraryTestEnv env;
  late _FakePort port;
  late ProviderContainer container;

  setUp(() async {
    env = await LibraryTestEnv.create();
    port = _FakePort();
    container = ProviderContainer(overrides: [...env.overrides, wifiSharePortProvider.overrideWithValue(port)]);
  });

  tearDown(() async {
    container.dispose();
    await env.dispose();
  });

  group('sharing', () {
    test('a local file starts a share; a link (remote) can\'t be shared', () async {
      final controller = container.read(wifiShareProvider.notifier);
      expect(controller.canShare(localRef('/v/a.mkv')), isTrue);
      expect(controller.canShare(const MediaRef(id: 'u', title: 'u', pathOrUri: 'https://x/a.mp4', isRemote: true)), isFalse);
      expect(await controller.start(localRef('/v/a.mkv')), isTrue);
      final state = container.read(wifiShareProvider);
      expect(state.active, isTrue);
      expect(state.watchTogether, isTrue);
      expect(state.link, port.link);
      expect(port.calls.first, startsWith('start /v/a.mkv'));
      expect(port.shared.single.kind, SharedKind.video);
      expect(port.shared.single.name, 'a.mkv');
    });

    test('a set is shared in order under its title; its scratch folder goes when it stops', () async {
      final controller = container.read(wifiShareProvider.notifier);
      final scratch = Directory.systemTemp.createTempSync('wifi_share_scratch');
      const items = [
        WifiShareItem(path: '/p/1.jpg', name: '1.jpg', kind: SharedKind.photo),
        WifiShareItem(path: '/d/a.pdf', name: 'a.pdf', kind: SharedKind.document),
        WifiShareItem(path: '/p/2.jpg', name: '2.jpg', kind: SharedKind.photo),
      ];
      expect(await controller.startItems(items, scratch: scratch), isTrue);
      final state = container.read(wifiShareProvider);
      expect(state.watchTogether, isFalse);
      expect(state.items, items);
      expect(port.shared.map((i) => i.path), ['/p/1.jpg', '/d/a.pdf', '/p/2.jpg']);
      expect(port.sharedTitle, '2 photos and 1 document');
      await controller.stop();
      expect(scratch.existsSync(), isFalse);
    });

    test('no local network: start reports false and no share is on', () async {
      port.link = null;
      expect(await container.read(wifiShareProvider.notifier).start(localRef('/v/a.mkv')), isFalse);
      expect(container.read(wifiShareProvider).active, isFalse);
      final scratch = Directory.systemTemp.createTempSync('wifi_share_scratch');
      expect(
        await container.read(wifiShareProvider.notifier).startItems(
          const [WifiShareItem(path: '/p/1.jpg', name: '1.jpg', kind: SharedKind.photo)],
          scratch: scratch,
        ),
        isFalse,
      );
      await _flush();
      expect(scratch.existsSync(), isFalse);
    });

    test('viewers, join requests and answers flow through the controller', () async {
      final controller = container.read(wifiShareProvider.notifier);
      await controller.start(localRef('/v/a.mkv'));
      final requests = <ShareJoinRequest>[];
      final sub = controller.joinRequests.listen(requests.add);
      port.events$.add({'type': 'joinRequest', 'id': 'j1', 'name': 'Asha'});
      port.events$.add({
        'type': 'viewers',
        'viewers': [
          {'id': 'v1', 'name': 'Ben', 'kind': 'browser', 'following': true},
        ],
      });
      await _flush();
      expect(requests.single.name, 'Asha');
      await controller.answer(requests.single, allow: true);
      expect(port.calls, contains('answer j1 true'));
      final viewers = container.read(wifiShareProvider).viewers;
      expect(viewers.single.name, 'Ben');
      expect(viewers.single.browser, isTrue);
      expect(viewers.single.following, isTrue);
      await controller.removeViewer(viewers.single);
      expect(port.calls, contains('remove v1'));
      await sub.cancel();
    });

    test('viewer requests reach the player only when viewers may control it', () async {
      final controller = container.read(wifiShareProvider.notifier);
      await controller.start(localRef('/v/a.mkv'));
      port.events$.add({'type': 'viewerRequest', 'action': 'seek', 'position': 30000, 'viewer': 'Ben'});
      await _flush();
      expect(container.read(playerControllerProvider).position, Duration.zero);
      await controller.setViewerControl(true);
      expect(port.calls, contains('control true'));
    });

    test('a set never pushes playback and ignores viewer requests', () async {
      final controller = container.read(wifiShareProvider.notifier);
      await controller.setViewerControl(true);
      await controller.startItems(const [WifiShareItem(path: '/p/1.jpg', name: '1.jpg', kind: SharedKind.photo)]);
      port.events$.add({'type': 'viewerRequest', 'action': 'play', 'position': 0, 'viewer': 'Ben'});
      await _flush();
      expect(port.calls.where((c) => c.startsWith('playback')), isEmpty);
      expect(container.read(playerControllerProvider).isPlaying, isFalse);
    });

    test('the Live Activity follows the share and its Stop button stops it', () async {
      final controller = container.read(wifiShareProvider.notifier);
      const items = [WifiShareItem(path: '/p/1.jpg', name: '1.jpg', kind: SharedKind.photo)];
      expect(await controller.startItems(items, title: 'Beach'), isTrue);
      await _flush();
      expect(port.statuses.last, (title: 'Beach', viewers: 0, awake: false));
      port.events$.add({
        'type': 'viewers',
        'viewers': [
          {'id': 'v1', 'name': 'Ben', 'kind': 'browser', 'following': false},
          {'id': 'v2', 'name': 'Cy', 'kind': 'dovo', 'following': false},
        ],
      });
      await _flush();
      expect(port.statuses.last, (title: 'Beach', viewers: 2, awake: false));
      final told = port.statuses.length;
      port.events$.add({'type': 'viewers', 'viewers': [
        {'id': 'v1', 'name': 'Ben', 'kind': 'browser', 'following': false},
        {'id': 'v2', 'name': 'Cy', 'kind': 'dovo', 'following': false},
      ]});
      await _flush();
      expect(port.statuses, hasLength(told), reason: 'only changes are passed on');
      port.stopTaps.add(null);
      await _flush();
      await _flush();
      expect(container.read(wifiShareProvider).active, isFalse);
      expect(port.calls, contains('stop'));
      expect(port.statuses.last, isNull, reason: 'the Live Activity goes with the share');
    });

    test('stop ends the share', () async {
      final controller = container.read(wifiShareProvider.notifier);
      await controller.start(localRef('/v/a.mkv'));
      await controller.stop();
      expect(container.read(wifiShareProvider).active, isFalse);
      expect(port.calls, contains('stop'));
    });

    test('the notification prompt is answered before the share starts; any answer starts it', () async {
      final controller = container.read(wifiShareProvider.notifier);
      port.askAnswer = Completer<void>();
      final started = controller.start(localRef('/v/a.mkv'));
      await _flush();
      expect(port.asks, 1);
      expect(port.calls, isEmpty, reason: 'nothing starts while the prompt is open');
      expect(container.read(wifiShareProvider).active, isFalse);
      port
        ..askFails = true
        ..askAnswer!.complete();
      expect(await started, isTrue);
      expect(port.calls.first, startsWith('start /v/a.mkv'));
      expect(container.read(wifiShareProvider).active, isTrue);
    });

    test('reuses an active file share for identical items or source keys without restarting', () async {
      final controller = container.read(wifiShareProvider.notifier);
      final firstScratch = Directory.systemTemp.createTempSync('wifi_share_reuse_1');
      final secondScratch = Directory.systemTemp.createTempSync('wifi_share_reuse_2');
      const items = [
        WifiShareItem(path: '/v/clip.mkv', name: 'clip.mkv', kind: SharedKind.video, duration: Duration(seconds: 30)),
      ];
      const keys = ['lib:item-1'];

      expect(await controller.startItems(items, scratch: firstScratch, sourceKeys: keys), isTrue);
      expect(port.lastWatchTogether, isFalse);
      expect(container.read(wifiShareProvider).watchTogether, isFalse);

      expect(await controller.startItems(items, scratch: secondScratch, sourceKeys: keys), isTrue);
      expect(port.calls.where((c) => c.startsWith('start ')), hasLength(1));
      expect(secondScratch.existsSync(), isFalse);
      expect(firstScratch.existsSync(), isTrue);

      await controller.stop();
      expect(firstScratch.existsSync(), isFalse);
    });

    test('host stopping the player turns Watch together off while keeping the files shared', () async {
      final controller = container.read(wifiShareProvider.notifier);
      final media = localRef('/v/movie.mkv');
      await container.read(playerControllerProvider.notifier).openMedia(media);
      expect(await controller.start(media), isTrue);
      expect(port.lastWatchTogether, isTrue);

      await container.read(playerControllerProvider.notifier).stopAndClear();
      await _flush();

      final share = container.read(wifiShareProvider);
      expect(share.active, isTrue);
      expect(share.watchTogether, isFalse);
      expect(port.calls, contains('setWatchTogether false'));
    });

    test('MediaRef with recordHistory false does not load resume or save playback history', () async {
      final media = localRef('/v/ephemeral.mkv');
      await env.session.saveResumePosition(media.id, const Duration(minutes: 2), const Duration(minutes: 10));
      final ephemeral = media.copyWith(recordHistory: false);

      await container.read(playerControllerProvider.notifier).openMedia(ephemeral);
      await _flush();
      expect(container.read(playerControllerProvider).position, Duration.zero);
      expect(env.engine.currentSnapshot.position, Duration.zero);
      await container.read(playerControllerProvider.notifier).stop();
      await _flush();

      expect(env.library.getRecentlyPlayed(), isEmpty);
      expect(env.session.getResumePosition(ephemeral.id, const Duration(minutes: 10)), const Duration(minutes: 2));
    });
  });

  group('items', () {
    test('summaries and titles', () {
      expect(wifiShareSummary([SharedKind.video]), '1 video');
      expect(wifiShareSummary([SharedKind.photo, SharedKind.photo, SharedKind.document]), '2 photos and 1 document');
      expect(wifiShareSummary([SharedKind.document, SharedKind.video, SharedKind.photo]), '1 video, 1 photo and 1 document');
      expect(wifiShareSummary(const []), 'Nothing');
      expect(wifiShareTitleOf(const [WifiShareItem(path: '/a/Plan v2.pdf', name: 'Plan v2.pdf', kind: SharedKind.document)]),
          'Plan v2');
      expect(WifiShareItem.ofMedia(localRef('/v/My Trip.mkv')).toMap(),
          {'path': '/v/My Trip.mkv', 'name': 'My Trip.mkv', 'kind': 'video', 'durationMs': 0});
    });

    test('the host\'s answer: one video, a set, and malformed ones', () {
      final video = WifiShareJoin.fromMap({
        'base': 'http://h/t/',
        'title': 'A B',
        'file': 'i/0/A%20B.mkv',
        'durationMs': 1500,
        'items': [
          {'index': 0, 'name': 'A B.mkv', 'kind': 'video', 'file': 'i/0/A%20B.mkv', 'durationMs': 1500},
        ],
      })!;
      expect(video.isSingleVideo, isTrue);
      expect(video.playUrl, 'http://h/t/i/0/A%20B.mkv');
      expect(video.duration, const Duration(milliseconds: 1500));
      expect(_setJoin.isSingleVideo, isFalse);
      expect(_setJoin.items.map((i) => i.kind), [SharedKind.video, SharedKind.photo, SharedKind.document]);
      expect(_setJoin.items[1].thumbUrl(_setJoin.base), 'http://h/t/t/1.jpg');
      expect(_setJoin.items[2].thumbUrl(_setJoin.base), isNull);
      expect(WifiShareJoin.fromMap({'base': 1}), isNull);
      expect(WifiShareJoin.fromMap({'base': 'http://h/t/', 'items': []}), isNull);
      expect(SharedItem.fromMap({'index': 0, 'name': 'x', 'kind': 'audio', 'file': 'i/0/x'}), isNull);
      expect(SharedItem.fromMap({'index': 0, 'name': 'x', 'kind': 'photo'}), isNull);
    });

    test('library items resolve to files; missing files and audio are skipped', () async {
      final dir = Directory.systemTemp.createTempSync('wifi_share_resolve');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/a.jpg').writeAsBytesSync([1]);
      File('${dir.path}/b.pdf').writeAsBytesSync([2]);
      File('${dir.path}/c.mp4').writeAsBytesSync([3]);
      File('${dir.path}/d.m4a').writeAsBytesSync([4]);
      final now = DateTime(2026);
      final items = <MediaItem>[
        PhotoMediaItem(id: ItemId.opaque('${dir.path}/a.jpg'), uri: '${dir.path}/a.jpg', name: 'a.jpg', modifiedAt: now, mimeType: 'image/jpeg'),
        DocumentItem(id: ItemId.opaque('${dir.path}/b.pdf'), uri: '${dir.path}/b.pdf', name: 'b.pdf', modifiedAt: now, mimeType: 'application/pdf'),
        VideoMediaItem(
            id: ItemId.opaque('${dir.path}/c.mp4'),
            uri: '${dir.path}/c.mp4',
            name: 'c.mp4',
            modifiedAt: now,
            mimeType: 'video/mp4',
            duration: const Duration(seconds: 9)),
        VideoMediaItem(id: ItemId.opaque('${dir.path}/d.m4a'), uri: '${dir.path}/d.m4a', name: 'd.m4a', modifiedAt: now, mimeType: 'audio/mp4'),
        PhotoMediaItem(id: ItemId.opaque('${dir.path}/gone.jpg'), uri: '${dir.path}/gone.jpg', name: 'gone.jpg', modifiedAt: now, mimeType: 'image/jpeg'),
      ];
      final resolved = await resolveWifiShareItems(items);
      expect(resolved.items.map((i) => (i.name, i.kind)), [
        ('a.jpg', SharedKind.photo),
        ('b.pdf', SharedKind.document),
        ('c.mp4', SharedKind.video),
      ]);
      expect(resolved.items[2].duration, const Duration(seconds: 9));
      expect(resolved.skipped, 2);
      expect(resolved.scratch, isNull);
    });
  });

  group('nearby', () {
    test('lists the shares with their kind and count while watched, and stops browsing after', () async {
      final sub = container.listen(nearbySharesProvider, (_, __) {});
      await _flush();
      expect(port.calls, contains('browse'));
      port.events$.add({
        'type': 'nearby',
        'shares': [
          {'id': 's1', 'host': 'Asha', 'title': 'Trip', 'durationMs': 90000, 'kind': 'video', 'count': 1},
          {'id': 's2', 'host': 'Ben', 'title': '12 photos', 'durationMs': 0, 'kind': 'set', 'count': 12},
        ],
      });
      await _flush();
      final shares = container.read(nearbySharesProvider);
      expect(shares.first.host, 'Asha');
      expect(shares.first.kind, SharedKind.video);
      expect(shares.first.duration, const Duration(minutes: 1, seconds: 30));
      expect(shares.last.kind, isNull);
      expect(shares.last.count, 12);
      sub.close();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(port.calls, contains('unbrowse'));
    });

    test('fetching an item to open keeps it for the next open and goes on dispose', () async {
      final root = Directory.systemTemp.createTempSync('wifi_share_fetch');
      addTearDown(() => root.deleteSync(recursive: true));
      final fetcher = WifiShareFetcher(port, _setJoin, root: root);
      final photo = _setJoin.items[1];
      final path = await fetcher.fetch(photo);
      expect(path, endsWith('/IMG_1.HEIC'));
      expect(File(path!).existsSync(), isTrue);
      expect(await fetcher.fetch(photo), path);
      expect(port.downloads, ['http://h/t/i/1/IMG_1.HEIC']);
      port.failures['http://h/t/i/2/Plan.pdf'] = WifiShareDownloadFailure.network;
      expect(await fetcher.fetch(_setJoin.items[2]), isNull);
      await fetcher.dispose();
      expect(File(path).existsSync(), isFalse);
    });
  });

  group('watch together', () {
    test('follows the host\'s position from its events and clock', () async {
      final controller = container.read(watchTogetherProvider.notifier);
      await controller.start(_videoJoin, host: 'Asha');
      expect(container.read(watchTogetherProvider).following, isTrue);
      // The host paused at 42 s at its clock 10 000 ms.
      port.follow$.add({'playing': false, 'position': 42000, 'rate': 1.0, 'at': port.hostMs, 'seq': 1});
      await _flush();
      expect(controller.hostPosition(), const Duration(seconds: 42));
      expect(container.read(watchTogetherProvider).connected, isTrue);
      controller.watchAlone();
      expect(container.read(watchTogetherProvider).following, isFalse);
      controller.rejoin();
      expect(container.read(watchTogetherProvider).following, isTrue);
      await controller.leave();
      expect(container.read(watchTogetherProvider).joined, isFalse);
    });

    test('the share ending leaves the viewer on their own, still joined', () async {
      final controller = container.read(watchTogetherProvider.notifier);
      await controller.start(_videoJoin, host: 'Asha');
      await port.follow$.close();
      await _flush();
      final state = container.read(watchTogetherProvider);
      expect(state.following, isFalse);
      expect(state.connected, isFalse);
    });

    test('a host that stepped away is followed again when it comes back', () async {
      final rig = ProviderContainer(overrides: [
        ...env.overrides,
        wifiSharePortProvider.overrideWithValue(port),
        watchTogetherReconnectDelaysProvider.overrideWithValue(const [Duration(milliseconds: 20), Duration(milliseconds: 20)]),
      ]);
      addTearDown(rig.dispose);
      final controller = rig.read(watchTogetherProvider.notifier);
      await controller.start(_videoJoin, host: 'Asha');
      port.follow$.add({'playing': false, 'position': 42000, 'rate': 1.0, 'at': port.hostMs, 'seq': 1});
      await _flush();
      expect(rig.read(watchTogetherProvider).connected, isTrue);

      // The host's phone stops answering.
      final lost = port.follow$;
      port.follow$ = StreamController<Map<String, Object?>>.broadcast();
      await lost.close();
      await _flush();
      expect(rig.read(watchTogetherProvider).connected, isFalse);
      expect(rig.read(watchTogetherProvider).following, isFalse);

      // It comes back: the next try hears it and follows again.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(port.follows, 2);
      port.follow$.add({'playing': true, 'position': 50000, 'rate': 1.0, 'at': port.hostMs, 'seq': 2});
      await _flush();
      expect(rig.read(watchTogetherProvider).connected, isTrue);
      expect(rig.read(watchTogetherProvider).following, isTrue, reason: 'it followed before the drop');
      await controller.leave();
    });

    test('a viewer who chose to watch alone stays alone after the host comes back', () async {
      final rig = ProviderContainer(overrides: [
        ...env.overrides,
        wifiSharePortProvider.overrideWithValue(port),
        watchTogetherReconnectDelaysProvider.overrideWithValue(const [Duration(milliseconds: 20)]),
      ]);
      addTearDown(rig.dispose);
      final controller = rig.read(watchTogetherProvider.notifier);
      await controller.start(_videoJoin, host: 'Asha');
      port.follow$.add({'playing': false, 'position': 1000, 'rate': 1.0, 'at': port.hostMs, 'seq': 1});
      await _flush();
      controller.watchAlone();
      final lost = port.follow$;
      port.follow$ = StreamController<Map<String, Object?>>.broadcast();
      await lost.close();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      port.follow$.add({'playing': true, 'position': 2000, 'rate': 1.0, 'at': port.hostMs, 'seq': 2});
      await _flush();
      expect(rig.read(watchTogetherProvider).connected, isTrue);
      expect(rig.read(watchTogetherProvider).following, isFalse);
      await controller.leave();
    });

    test('joining a video shared without Watch together stays joined without following or pausing', () async {
      const staticVideoJoin = WifiShareJoin(
        base: 'http://h/t/',
        title: 'B',
        host: 'Asha',
        watchTogether: false,
        items: [SharedItem(index: 0, name: 'b.mkv', kind: SharedKind.video, file: 'i/0/b.mkv', duration: Duration(minutes: 4))],
      );
      final controller = container.read(watchTogetherProvider.notifier);
      await controller.start(staticVideoJoin, host: 'Asha');
      await _flush();
      final state = container.read(watchTogetherProvider);
      expect(state.joined, isTrue);
      expect(state.following, isFalse);
      expect(port.follow$.hasListener, isFalse);
    });
  });

  group('selection bar', () {
    tearDown(() => FeatureFlags.debugWifiShareOverride = null);

    SelectionActionContext contextOf(List<MediaItem> items) => SelectionActionContext(
          selection: HomeSelection.of(items),
          callbacks: HomeCallbacks.none,
          platform: TargetPlatform.iOS,
        );

    test('offers one Share on Wi-Fi for any selection, only with the flag on', () {
      final items = [
        PhotoMediaItem(id: const ItemId.opaque('/p/1.jpg'), uri: '/p/1.jpg', name: '1.jpg', modifiedAt: DateTime(2026), mimeType: 'image/jpeg'),
        DocumentItem(id: const ItemId.opaque('/d/a.pdf'), uri: '/d/a.pdf', name: 'a.pdf', modifiedAt: DateTime(2026), mimeType: 'application/pdf'),
      ];
      FeatureFlags.debugWifiShareOverride = false;
      expect(wifiShareSelectionGroup(contextOf(items)), isNull);
      FeatureFlags.debugWifiShareOverride = true;
      final group = wifiShareSelectionGroup(contextOf(items))!;
      expect(group.id, wifiShareSelectionGroupId);
      expect(group.actions.single.id, 'wifi-share');
    });
  });

  group('saves', () {
    late Directory root, saves;
    late LibraryStore store;
    late ImportService imports;
    late ProviderContainer rig;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('wifi_share_lib');
      saves = Directory.systemTemp.createTempSync('wifi_share_saves');
      store = await LibraryStore.open(root: root.path, background: false);
      imports = ImportService(store: store);
      rig = ProviderContainer(overrides: [
        ...env.overrides,
        wifiSharePortProvider.overrideWithValue(port),
        libraryStoreProvider.overrideWithValue(store),
        importServiceProvider.overrideWithValue(imports),
        wifiShareSavesDirectoryProvider.overrideWithValue(saves.path),
        shareSaveRetryDelaysProvider.overrideWithValue(const []),
      ]);
    });

    tearDown(() async {
      rig.dispose();
      await imports.dispose();
      await store.close();
      root.deleteSync(recursive: true);
      saves.deleteSync(recursive: true);
    });

    // Real file saves: up to 10 s when the whole suite runs at once, returning as soon as done.
    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 1000 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('Download all saves one at a time, under the files\' own names, into the library', () async {
      final controller = rig.read(shareSavesProvider.notifier);
      for (final item in _setJoin.items) {
        port.bodies[item.url(_setJoin.base)] = [item.index, 7, 7, item.index];
      }
      port.gate = Completer<void>();
      controller.save(_setJoin, _setJoin.items);
      await settle(() => port.downloads.isNotEmpty);
      // One download at a time: the second waits for the first.
      expect(port.downloads, ['http://h/t/i/0/Trip.mov']);
      expect(controller.summaryOf(_setJoin, _setJoin.items).total, 3);
      port.gate!.complete();
      await settle(() => !controller.summaryOf(_setJoin, _setJoin.items).running);
      final summary = controller.summaryOf(_setJoin, _setJoin.items);
      expect(summary.saved, 3);
      expect(summary.fraction, 1.0);
      expect(port.downloads, ['http://h/t/i/0/Trip.mov', 'http://h/t/i/1/IMG_1.HEIC', 'http://h/t/i/2/Plan.pdf']);
      final entries = store.reader.allEntries();
      expect(entries.map((e) => e.displayName).toSet(), {'Trip.mov', 'IMG_1.HEIC', 'Plan.pdf'});
      expect(entries.every((e) => e.sourceHint == SourceHint.wifiShare), isTrue);
      // Nothing is left in the download folder (its cleanup may finish just after the summary).
      await settle(() => saves.listSync().isEmpty);
      expect(saves.listSync(), isEmpty);
    });

    test('a failed save says so and saves on a retry; saving twice does nothing more', () async {
      final controller = rig.read(shareSavesProvider.notifier);
      final pdf = _setJoin.items[2];
      final key = ShareSavesController.keyOf(_setJoin, pdf);
      port.failures[key] = WifiShareDownloadFailure.network;
      final finished = <ShareSave>[];
      final sub = controller.finished.listen(finished.add);
      controller.save(_setJoin, [pdf]);
      await settle(() => rig.read(shareSavesProvider)[key]?.running == false);
      expect(rig.read(shareSavesProvider)[key]!.status, ShareSaveStatus.failed);
      expect(rig.read(shareSavesProvider)[key]!.failure, WifiShareDownloadFailure.network);
      controller.save(_setJoin, [pdf]);
      await settle(() => rig.read(shareSavesProvider)[key]?.status == ShareSaveStatus.saved);
      expect(rig.read(shareSavesProvider)[key]!.status, ShareSaveStatus.saved);
      controller.save(_setJoin, [pdf]);
      await _flush();
      expect(port.downloads.where((u) => u == key), hasLength(2));
      expect(finished.map((s) => s.status), [ShareSaveStatus.failed, ShareSaveStatus.saved]);
      await sub.cancel();
    });

    test('while the sharing phone is away a save waits and goes on by itself', () async {
      final waiting = ProviderContainer(overrides: [
        ...env.overrides,
        wifiSharePortProvider.overrideWithValue(port),
        libraryStoreProvider.overrideWithValue(store),
        importServiceProvider.overrideWithValue(imports),
        wifiShareSavesDirectoryProvider.overrideWithValue(saves.path),
        shareSaveRetryDelaysProvider.overrideWithValue(const [Duration(milliseconds: 300), Duration(milliseconds: 300)]),
      ]);
      addTearDown(waiting.dispose);
      final controller = waiting.read(shareSavesProvider.notifier);
      final pdf = _setJoin.items[2];
      final key = ShareSavesController.keyOf(_setJoin, pdf);
      port.away[key] = 2;
      controller.save(_setJoin, [pdf]);
      await settle(() => waiting.read(shareSavesProvider)[key]?.status == ShareSaveStatus.waiting);
      expect(waiting.read(shareSavesProvider)[key]!.status, ShareSaveStatus.waiting);
      expect(waiting.read(shareSavesProvider)[key]!.running, isTrue);
      await settle(() => waiting.read(shareSavesProvider)[key]?.running == false);
      expect(waiting.read(shareSavesProvider)[key]!.status, ShareSaveStatus.saved);
      expect(port.downloads.where((u) => u == key), hasLength(3), reason: 'two tries while away, then the save');

      // Away for longer than the waits: it fails and can be tried again by hand.
      final photo = _setJoin.items[1];
      final photoKey = ShareSavesController.keyOf(_setJoin, photo);
      port.away[photoKey] = 5;
      controller.save(_setJoin, [photo]);
      await settle(() => waiting.read(shareSavesProvider)[photoKey]?.running == false);
      expect(waiting.read(shareSavesProvider)[photoKey]!.status, ShareSaveStatus.failed);
      expect(waiting.read(shareSavesProvider)[photoKey]!.failure, WifiShareDownloadFailure.network);
    });

    test('cancelling a waiting save stops its tries', () async {
      final waiting = ProviderContainer(overrides: [
        ...env.overrides,
        wifiSharePortProvider.overrideWithValue(port),
        libraryStoreProvider.overrideWithValue(store),
        importServiceProvider.overrideWithValue(imports),
        wifiShareSavesDirectoryProvider.overrideWithValue(saves.path),
        shareSaveRetryDelaysProvider.overrideWithValue(const [Duration(seconds: 30)]),
      ]);
      addTearDown(waiting.dispose);
      final controller = waiting.read(shareSavesProvider.notifier);
      final pdf = _setJoin.items[2];
      final key = ShareSavesController.keyOf(_setJoin, pdf);
      port.away[key] = 1;
      controller.save(_setJoin, [pdf]);
      await settle(() => waiting.read(shareSavesProvider)[key]?.status == ShareSaveStatus.waiting);
      controller.cancel(key);
      await settle(() => waiting.read(shareSavesProvider)[key] == null);
      expect(waiting.read(shareSavesProvider)[key], isNull);
      expect(port.downloads.where((u) => u == key), hasLength(1));
    });

    test('cancel drops a waiting save and stops a running one', () async {
      final controller = rig.read(shareSavesProvider.notifier);
      port.gate = Completer<void>();
      controller.save(_setJoin, _setJoin.items.take(2));
      await settle(() => port.downloads.isNotEmpty);
      final first = ShareSavesController.keyOf(_setJoin, _setJoin.items[0]);
      final second = ShareSavesController.keyOf(_setJoin, _setJoin.items[1]);
      controller.cancel(second);
      expect(rig.read(shareSavesProvider).containsKey(second), isFalse);
      controller.cancel(first);
      port.gate!.complete();
      await settle(() => rig.read(shareSavesProvider).isEmpty);
      expect(rig.read(shareSavesProvider), isEmpty);
      expect(store.reader.allEntries(), isEmpty);
      expect(port.downloads, [first]);
    });
  });

  group('share sheet & top-bar Wi-Fi button', () {
    testWidgets('the sheet opens after the notification prompt, and one tap on Stop sharing stops', (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      late WidgetRef capturedRef;
      await tester.pumpWidget(ProviderScope(
        overrides: [...env.overrides, wifiSharePortProvider.overrideWithValue(port)],
        child: MaterialApp(
          navigatorKey: navKey,
          theme: DovoTheme.darkTheme,
          home: Consumer(builder: (context, ref, _) {
            capturedRef = ref;
            return const Scaffold();
          }),
        ),
      ));
      port.askAnswer = Completer<void>();
      unawaited(showWifiShareSheet(navKey.currentContext!, capturedRef, localRef('/v/a.mkv')));
      await pumpFrames(tester);
      expect(port.asks, 1);
      expect(find.byType(WifiShareSheet), findsNothing, reason: 'the prompt is up: no sheet under it');
      port.askAnswer!.complete();
      await pumpFrames(tester);
      expect(find.byType(WifiShareSheet), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('wifi-share-stop')));
      await pumpFrames(tester);
      expect(find.byType(WifiShareSheet), findsNothing);
      expect(capturedRef.read(wifiShareProvider).active, isFalse);
    });

    testWidgets('the sheet\'s notes line up with its cards and section titles', (tester) async {
      final navKey = GlobalKey<NavigatorState>();
      late WidgetRef capturedRef;
      await tester.pumpWidget(ProviderScope(
        overrides: [...env.overrides, wifiSharePortProvider.overrideWithValue(port)],
        child: MaterialApp(
          navigatorKey: navKey,
          theme: DovoTheme.darkTheme,
          home: Consumer(builder: (context, ref, _) {
            capturedRef = ref;
            return const Scaffold();
          }),
        ),
      ));
      await capturedRef.read(wifiShareProvider.notifier).startItems(const [
        WifiShareItem(path: '/p/Still.jpg', name: 'Still.jpg', kind: SharedKind.photo),
      ]);
      unawaited(openActiveWifiShareSheet(navKey.currentContext!));
      await pumpFrames(tester);
      final card = tester.getTopLeft(find.byType(DovoSurface).first).dx;
      final note = find.textContaining(WifiShareLabels.howTo);
      expect(tester.getTopLeft(note).dx, card, reason: 'the note under the code card');
      final nobody = find.byKey(const ValueKey('wifi-share-nobody'));
      await tester.ensureVisible(nobody);
      await pumpFrames(tester);
      expect(tester.getTopLeft(nobody).dx, card, reason: '"No one has opened it yet."');
      expect(tester.getTopLeft(find.text('Connected')).dx, card, reason: 'its section title');
      expect(tester.takeException(), isNull);
      // Close it: only one share sheet opens at a time, app-wide.
      navKey.currentState!.pop();
      await pumpFrames(tester);
    });

    testWidgets('Library shows active Wi-Fi button left of Import without pill or duplicate sheets', (tester) async {
      FeatureFlags.debugWifiShareOverride = true;
      addTearDown(() => FeatureFlags.debugWifiShareOverride = null);
      final navKey = GlobalKey<NavigatorState>();
      late WidgetRef capturedRef;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...env.overrides,
            wifiSharePortProvider.overrideWithValue(port),
          ],
          child: MaterialApp(
            navigatorKey: navKey,
            theme: DovoTheme.darkTheme,
            builder: (context, child) => WifiShareJoinPrompts(
              navigatorContext: () => navKey.currentContext,
              child: child!,
            ),
            home: Consumer(builder: (context, ref, _) {
              capturedRef = ref;
              return DovoHomeScreen(
                onOpenPlayer: () {},
                onOpenFolder: (_) {},
                onOpenVideoPlaylist: (_) {},
              );
            }),
          ),
        ),
      );
      await pumpFrames(tester);

      expect(find.byKey(const ValueKey('home-wifi-share')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-share-active-pill')), findsNothing);

      final started = await capturedRef.read(wifiShareProvider.notifier).startItems(const [
        WifiShareItem(path: '/v/Movie.mkv', name: 'Movie.mkv', kind: SharedKind.video, duration: Duration(minutes: 2, seconds: 5)),
        WifiShareItem(path: '/p/Still.jpg', name: 'Still.jpg', kind: SharedKind.photo),
      ]);
      expect(started, isTrue);
      await pumpFrames(tester);

      final wifiBtn = find.byKey(const ValueKey('home-wifi-share'));
      final importBtn = find.byKey(const ValueKey('home-import'));
      expect(wifiBtn, findsOneWidget);
      expect(importBtn, findsOneWidget);
      expect(tester.getTopLeft(wifiBtn).dx, lessThan(tester.getTopLeft(importBtn).dx));
      expect(find.byKey(const ValueKey('wifi-share-active-pill')), findsNothing);

      await tester.tap(wifiBtn);
      await pumpFrames(tester);

      expect(find.byType(WifiShareSheet), findsOneWidget);
      expect(find.text('Shared files (2)'), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-share-item-/v/Movie.mkv')), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-share-item-/p/Still.jpg')), findsOneWidget);
      expect(find.text('Video · 2:05'), findsOneWidget);

      // Re-invoking while already open must not stack a duplicate share sheet.
      unawaited(openActiveWifiShareSheet(navKey.currentContext!));
      await pumpFrames(tester);
      expect(find.byType(WifiShareSheet), findsOneWidget);

      final stopBtn = find.byKey(const ValueKey('wifi-share-stop'));
      await tester.ensureVisible(stopBtn);
      await pumpFrames(tester);
      await tester.tap(stopBtn);
      await pumpFrames(tester);

      expect(capturedRef.read(wifiShareProvider).active, isFalse);
      expect(find.byType(WifiShareSheet), findsNothing);
      expect(find.byKey(const ValueKey('home-wifi-share')), findsNothing);
    });

    testWidgets('Stop sharing in the sheet the player opened stays stopped while a second start was on its way',
        (tester) async {
      FeatureFlags.debugWifiShareOverride = true;
      addTearDown(() => FeatureFlags.debugWifiShareOverride = null);
      final engine = FakePlaybackEngine();
      await engine.initialize();
      addTearDown(engine.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: mergeTestOverrides([
          ...env.overrides,
          wifiSharePortProvider.overrideWithValue(port),
          playbackEngineProvider.overrideWithValue(engine),
        ]),
        child: MaterialApp(theme: DovoTheme.darkTheme, home: const DovoPlayerScreen()),
      ));
      final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
      unawaited(container.read(queueControllerProvider.notifier).playFrom([localRef('/v/Sintel.mkv')]));
      await pumpFrames(tester);
      engine.emitMockSnapshot(const PlayerSnapshot(status: PlaybackStatus.playing, duration: Duration(minutes: 15)));
      await pumpFrames(tester);

      Future<void> shareFromOptions() async {
        await tester.tap(find.tooltip('More options').first);
        await pumpFrames(tester);
        final row = find.byKey(const ValueKey('player-sheet-wifi-share'));
        await tester.ensureVisible(row);
        await pumpFrames(tester);
        await tester.tap(row);
        await pumpFrames(tester);
      }

      // The first share takes a while to get going and nothing shows meanwhile, so the person
      // asks again; the first one comes up with its sheet while the second is still on its way.
      final first = Completer<void>(), second = Completer<void>();
      port.startGates.addAll([first, second]);
      await shareFromOptions();
      expect(find.byType(WifiShareSheet), findsNothing);
      await shareFromOptions();
      first.complete();
      await pumpFrames(tester);
      expect(port.calls.where((c) => c.startsWith('start ')), hasLength(2));

      if (find.byType(WifiShareSheet).evaluate().isEmpty) {
        // The second start already took over: its sheet opens once it is ready.
        second.complete();
        await pumpFrames(tester);
      }
      expect(find.byType(WifiShareSheet), findsOneWidget);
      expect(container.read(wifiShareProvider).active, isTrue);

      final stop = find.byKey(const ValueKey('wifi-share-stop'));
      await tester.ensureVisible(stop);
      await pumpFrames(tester);
      await tester.tap(stop);
      await pumpFrames(tester);
      if (!second.isCompleted) second.complete();
      await pumpFrames(tester);
      expect(find.byType(WifiShareSheet), findsNothing);
      expect(container.read(wifiShareProvider).active, isFalse, reason: 'Stop sharing outlasts the start in flight');
      expect(port.calls.last, 'stop');
    });
  });
}
