import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo/app.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_test_utils.dart';

Future<void> _pumpWithRealIo(WidgetTester tester) async {
  for (var i = 0; i < 30 && find.byType(DovoPlayerScreen).evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await pumpFrames(tester, count: 3);
  }
  await pumpFrames(tester, count: 5);
}

Future<FakePlaybackEngine> _pumpApp(WidgetTester tester, {LibraryStorage? storage}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final engine = FakePlaybackEngine();
  await engine.initialize();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
        libraryRepositoryProvider.overrideWithValue(
          LibraryRepository(prefs, storage: storage ?? LibraryStorage(isMobile: false)),
        ),
      ],
      child: const DovoApp(),
    ),
  );
  await pumpFrames(tester);
  return engine;
}

Future<void> _tearDown(WidgetTester tester, FakePlaybackEngine engine) async {
  DovoToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await engine.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('IncomingMediaBridge Unit Tests', () {
    test('getInitialMedia returns mockInitialMedia and resets', () async {
      IncomingMediaBridge.mockInitialMedia = 'https://example.com/video.mp4';
      final initial = await IncomingMediaBridge.getInitialMedia();
      expect(initial, 'https://example.com/video.mp4');
    });

    test('MethodChannel getInitialMedia and onOpenMedia communication', () async {
      const channel = MethodChannel('dovo/media_intent');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getInitialMedia') {
          return '/storage/emulated/0/Download/sample.mp4';
        }
        return null;
      });

      final initial = await IncomingMediaBridge.getInitialMedia();
      expect(initial, '/storage/emulated/0/Download/sample.mp4');

      final events = <String>[];
      final sub = IncomingMediaBridge.onMediaOpened.listen(events.add);

      // Simulate native platform invoking onOpenMedia
      final binaryMessenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final encodedCall = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onOpenMedia', '/storage/emulated/0/Movies/runtime.mp4'),
      );
      await binaryMessenger.handlePlatformMessage('dovo/media_intent', encodedCall, (data) {});
      await Future<void>.delayed(Duration.zero);

      expect(events, ['/storage/emulated/0/Movies/runtime.mp4']);
      await sub.cancel();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('onMediaOpened receives emitted mock media', () async {
      final events = <String>[];
      final sub = IncomingMediaBridge.onMediaOpened.listen(events.add);

      IncomingMediaBridge.emitMockMedia('https://example.com/stream.m3u8');
      await Future<void>.delayed(Duration.zero);

      expect(events, ['https://example.com/stream.m3u8']);
      await sub.cancel();
    });
  });

  group('DovoApp Incoming Media Handling', () {
    testWidgets('Cold launch with mock initial media automatically plays and opens player', (tester) async {
      const videoUrl = 'https://example.com/files_app_open.mp4';
      IncomingMediaBridge.mockInitialMedia = videoUrl;

      final engine = await _pumpApp(tester);
      await pumpFrames(tester, count: 10);

      // Player screen should be presented
      expect(find.byType(DovoPlayerScreen), findsOneWidget);
      expect(engine.currentSnapshot.status, PlaybackStatus.playing);

      final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
      expect(container.read(playerControllerProvider).currentMediaRef?.pathOrUri, videoUrl);

      await _tearDown(tester, engine);
    });

    testWidgets('Cold launch with dovo:// deep link plays target media', (tester) async {
      const targetUrl = 'https://example.com/deep_link_video.mp4';
      IncomingMediaBridge.mockInitialMedia = 'dovo://open?url=$targetUrl';

      final engine = await _pumpApp(tester);
      await pumpFrames(tester, count: 10);

      expect(find.byType(DovoPlayerScreen), findsOneWidget);
      expect(engine.currentSnapshot.status, PlaybackStatus.playing);

      final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
      expect(container.read(playerControllerProvider).currentMediaRef?.pathOrUri, targetUrl);

      await _tearDown(tester, engine);
    });

    testWidgets('Runtime media event while app is open triggers playback and navigates to player', (tester) async {
      IncomingMediaBridge.mockInitialMedia = null;
      final engine = await _pumpApp(tester);

      expect(find.byType(DovoHomeScreen), findsOneWidget);
      expect(find.byType(DovoPlayerScreen), findsNothing);

      const runtimeUrl = 'https://example.com/opened_from_files_at_runtime.mp4';
      IncomingMediaBridge.emitMockMedia(runtimeUrl);
      await pumpFrames(tester, count: 10);

      expect(find.byType(DovoPlayerScreen), findsOneWidget);
      expect(engine.currentSnapshot.status, PlaybackStatus.playing);

      final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
      expect(container.read(playerControllerProvider).currentMediaRef?.pathOrUri, runtimeUrl);

      await _tearDown(tester, engine);
    });

    testWidgets('iOS external file outside managed library plays without recording Continue Watching history', (tester) async {
      final containerRoot = Directory.systemTemp.createTempSync('dovo_ios_container_');
      final support = Directory('${containerRoot.path}/Library/Application Support')..createSync(recursive: true);
      final externalRoot = Directory.systemTemp.createTempSync('dovo_ios_ext_');
      final externalFile = File('${externalRoot.path}/movie.mp4')..createSync(recursive: true);
      final storage = LibraryStorage(isMobile: true, supportDirectory: () async => support);

      expect(await tester.runAsync(() => storage.isPersistentPath(externalFile.path)), isFalse);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      FakePlaybackEngine? engine;
      try {
        IncomingMediaBridge.mockInitialMedia = Uri.file(externalFile.path).toString();
        engine = await _pumpApp(tester, storage: storage);
        await _pumpWithRealIo(tester);

        expect(find.byType(DovoPlayerScreen), findsOneWidget);
        expect(engine.currentSnapshot.status, PlaybackStatus.playing);

        final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
        final currentRef = container.read(playerControllerProvider).currentMediaRef;
        expect(currentRef?.pathOrUri, externalFile.path);
        expect(currentRef?.recordHistory, isFalse);
        expect(container.read(libraryRepositoryProvider).getRecentlyPlayed(), isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        if (engine != null) await _tearDown(tester, engine);
        containerRoot.deleteSync(recursive: true);
        externalRoot.deleteSync(recursive: true);
      }
    });

    testWidgets('iOS file inside managed library plays and keeps Continue Watching history', (tester) async {
      final root = Directory.systemTemp.createTempSync('dovo_ios_doc_');
      final support = Directory('${root.path}/Library/Application Support')..createSync(recursive: true);
      final libFile = File('${support.path}/dovo/library/imports/episode.mp4')..createSync(recursive: true);
      final storage = LibraryStorage(isMobile: true, supportDirectory: () async => support);

      expect(await tester.runAsync(() => storage.isPersistentPath(libFile.path)), isTrue);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      FakePlaybackEngine? engine;
      try {
        IncomingMediaBridge.mockInitialMedia = Uri.file(libFile.path).toString();
        engine = await _pumpApp(tester, storage: storage);
        await _pumpWithRealIo(tester);

        expect(find.byType(DovoPlayerScreen), findsOneWidget);
        expect(engine.currentSnapshot.status, PlaybackStatus.playing);

        final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
        final currentRef = container.read(playerControllerProvider).currentMediaRef;
        expect(currentRef?.pathOrUri, libFile.path);
        expect(currentRef?.recordHistory, isTrue);
        expect(container.read(libraryRepositoryProvider).getRecentlyPlayed().map((e) => e.pathOrUri), [libFile.path]);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        if (engine != null) await _tearDown(tester, engine);
        root.deleteSync(recursive: true);
      }
    });
  });
}
