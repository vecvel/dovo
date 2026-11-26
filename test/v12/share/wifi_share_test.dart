// S11 Share on Wi-Fi: the host's share controller, the Nearby list and Watch together, on a fake
// port and the fake playback engine.

import 'dart:async';
import 'dart:typed_data';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/share.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../library_test_utils.dart';

class _FakePort implements WifiSharePort {
  final events$ = StreamController<Map<String, Object?>>.broadcast();
  final follow$ = StreamController<Map<String, Object?>>.broadcast();
  final calls = <String>[];
  String? link = 'http://192.168.1.5:5000/abc/';
  int hostMs = 10000;

  @override
  Stream<Map<String, Object?>> get events => events$.stream;

  @override
  Future<String?> start({
    required String path,
    required String title,
    required Duration duration,
    required String hostName,
    required bool viewerControl,
  }) async {
    calls.add('start $path $hostName');
    return link;
  }

  @override
  Future<void> stop() async => calls.add('stop');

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
  Future<WifiShareJoin?> join(String id, {required String name}) async =>
      const WifiShareJoin(base: 'http://h/t/', file: 'f/a.mkv', title: 'A', duration: Duration(minutes: 1));

  @override
  Future<Uint8List?> qrPng(String text) async => null;

  @override
  Stream<Map<String, Object?>> follow(String base) => follow$.stream;

  @override
  Future<({int hostMs, int sentMs, int receivedMs})> clock(String base) async =>
      (hostMs: hostMs, sentMs: 0, receivedMs: 0);

  @override
  Future<void> request(String base, {required String action, required Duration position}) async =>
      calls.add('request $action');
}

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
      expect(state.link, port.link);
      expect(port.calls.first, startsWith('start /v/a.mkv'));
    });

    test('no local network: start reports false and no share is on', () async {
      port.link = null;
      expect(await container.read(wifiShareProvider.notifier).start(localRef('/v/a.mkv')), isFalse);
      expect(container.read(wifiShareProvider).active, isFalse);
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

    test('stop ends the share', () async {
      final controller = container.read(wifiShareProvider.notifier);
      await controller.start(localRef('/v/a.mkv'));
      await controller.stop();
      expect(container.read(wifiShareProvider).active, isFalse);
      expect(port.calls, contains('stop'));
    });
  });

  group('nearby', () {
    test('lists the shares while watched and stops browsing after', () async {
      final sub = container.listen(nearbySharesProvider, (_, __) {});
      await _flush();
      expect(port.calls, contains('browse'));
      port.events$.add({
        'type': 'nearby',
        'shares': [
          {'id': 's1', 'host': 'Asha', 'title': 'Trip', 'durationMs': 90000},
        ],
      });
      await _flush();
      final shares = container.read(nearbySharesProvider);
      expect(shares.single.host, 'Asha');
      expect(shares.single.duration, const Duration(minutes: 1, seconds: 30));
      sub.close();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(port.calls, contains('unbrowse'));
    });
  });

  group('watch together', () {
    test('follows the host\'s position from its events and clock', () async {
      final controller = container.read(watchTogetherProvider.notifier);
      const join = WifiShareJoin(base: 'http://h/t/', file: 'f/a.mkv', title: 'A', duration: Duration(minutes: 5));
      await controller.start(join, host: 'Asha');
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
      const join = WifiShareJoin(base: 'http://h/t/', file: 'f/a.mkv', title: 'A', duration: Duration.zero);
      await controller.start(join, host: 'Asha');
      await port.follow$.close();
      await _flush();
      final state = container.read(watchTogetherProvider);
      expect(state.following, isFalse);
      expect(state.connected, isFalse);
    });
  });

  test('WifiShareJoin reads the host\'s answer', () {
    final join = WifiShareJoin.fromMap({'base': 'http://h/t/', 'file': 'f/A%20B.mkv', 'title': 'A B', 'durationMs': 1500});
    expect(join!.playUrl, 'http://h/t/f/A%20B.mkv');
    expect(join.duration, const Duration(milliseconds: 1500));
    expect(WifiShareJoin.fromMap({'base': 1}), isNull);
  });
}
