// LNK-01 (docs/v1.2/player/LINK_VIDEOS.md): the player's capture triggers (pause, leaving the
// player, the app going to the background) and their skip cases, the Continue watching cards
// showing the resume frame (links included, fresh captures at once), and the cleanup with
// Remove from history, Clear Continue watching, the history refresh and the Storage tool's clear.

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../library_test_utils.dart';
import 'resume_frames_support.dart';

const _jpegBytes = <int>[0xFF, 0xD8, 0xFF, 0xD9];

void main() {
  late Directory support;
  late ResumeFrameStore store;

  setUp(() {
    support = Directory.systemTemp.createTempSync('lnk01_ui_');
    store = ResumeFrameStore(root: ResumeFrameStore.rootIn(support.path), encoder: FakeFrameEncoder());
    Directory(store.root).createSync(recursive: true);
  });

  tearDown(() {
    store.dispose();
    if (support.existsSync()) support.deleteSync(recursive: true);
  });

  /// Writes a frame for [pathOrUri] directly (no encoder, no async IO).
  void writeFrame(String pathOrUri) => File(store.pathFor(pathOrUri)).writeAsBytesSync(_jpegBytes);

  group('capture triggers', () {
    late CountingEngine engine;
    late SharedPreferences prefs;

    Future<ProviderContainer> pumpPlayer(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      engine = CountingEngine();
      await engine.initialize();
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          playbackEngineProvider.overrideWithValue(engine),
          sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
          libraryRepositoryProvider.overrideWithValue(LibraryRepository(prefs, storage: LibraryStorage(isMobile: false))),
          resumeFrameStoreProvider.overrideWithValue(store),
        ],
        child: MaterialApp(theme: DovoTheme.darkTheme, home: DovoPlayerScreen(onBack: () {})),
      ));
      await pumpFrames(tester, count: 2);
      return ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
    }

    Future<void> play(WidgetTester tester, ProviderContainer container, {required int seconds}) async {
      unawaited(container.read(playerControllerProvider.notifier).openMedia(localMedia('/videos/clip.mp4')));
      await tester.pump();
      for (var i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await engine.dispose();
    }

    testWidgets('a pause after 2 s asks for the picture without subtitles', (tester) async {
      final container = await pumpPlayer(tester);
      await play(tester, container, seconds: 3);
      expect(engine.calls, isEmpty, reason: 'nothing while playing');
      await container.read(playerControllerProvider.notifier).pause();
      await tester.pump();
      expect(engine.calls, [false]);
      await finish(tester);
    });

    testWidgets('a pause under 2 s in is skipped', (tester) async {
      final container = await pumpPlayer(tester);
      await play(tester, container, seconds: 1);
      expect(container.read(playerControllerProvider).position, lessThan(const Duration(seconds: 2)));
      await container.read(playerControllerProvider.notifier).pause();
      await tester.pump();
      expect(engine.calls, isEmpty);
      await finish(tester);
    });

    testWidgets('with the video track off a pause is skipped', (tester) async {
      final container = await pumpPlayer(tester);
      await play(tester, container, seconds: 3);
      await container.read(playerControllerProvider.notifier).setVideoTrack('no');
      await tester.pump();
      await container.read(playerControllerProvider.notifier).pause();
      await tester.pump();
      expect(engine.calls, isEmpty);
      await finish(tester);
    });

    testWidgets('the app going to the background asks at once', (tester) async {
      final container = await pumpPlayer(tester);
      await play(tester, container, seconds: 3);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(engine.calls, isNotEmpty);
      expect(engine.calls.first, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await finish(tester);
    });

    testWidgets('leaving the player asks for the frame on screen', (tester) async {
      final container = await pumpPlayer(tester);
      await play(tester, container, seconds: 3);
      expect(engine.calls, isEmpty);
      await tester.pumpWidget(const SizedBox());
      expect(engine.calls, [false]);
      await engine.dispose();
    });

    testWidgets('leaving with nothing decoded asks nothing', (tester) async {
      await pumpPlayer(tester);
      await tester.pumpWidget(const SizedBox());
      expect(engine.calls, isEmpty);
      await engine.dispose();
    });
  });

  group('Continue watching cards', () {
    final link = MediaUrl.tryParse('https://videos.example.com/watch/clip.mp4')!;
    final otherLink = MediaUrl.tryParse('https://videos.example.com/watch/other.mkv')!;

    Finder pictureOf(MediaRef media) => find.descendant(
          of: find.ancestor(of: find.text(media.title), matching: find.byType(HomeMediaCard)).first,
          matching: find.byType(HomeResumeFrame),
        );

    Future<LibraryTestEnv> pumpHome(WidgetTester tester, {Size size = const Size(402, 874), double textScale = 1}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final env = await LibraryTestEnv.create();
      await env.library.recordPlayed(otherLink);
      await env.library.recordPlayed(link);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        textScale: textScale,
        overrides: [resumeFrameStoreProvider.overrideWithValue(store)],
      ));
      await pumpFrames(tester);
      return env;
    }

    Future<void> finish(WidgetTester tester, LibraryTestEnv env) async {
      await tester.pumpWidget(const SizedBox());
      await env.dispose();
    }

    testWidgets('a link with a frame shows it instead of the globe; one without keeps the placeholder', (tester) async {
      writeFrame(link.pathOrUri);
      final env = await pumpHome(tester);
      expect(find.text('Continue watching'), findsOneWidget);
      expect(pictureOf(link), findsOneWidget);
      expect(tester.widget<HomeResumeFrame>(pictureOf(link)).frame, store.lookup(link.pathOrUri));
      expect(pictureOf(otherLink), findsNothing);
      final otherCard = tester.widget<HomeMediaCard>(
        find.ancestor(of: find.text(otherLink.title), matching: find.byType(HomeMediaCard)).first,
      );
      expect(otherCard.thumbnail, isNull);
      expect(otherCard.showPlay, isTrue);
      final linkCard = tester.widget<HomeMediaCard>(
        find.ancestor(of: find.text(link.title), matching: find.byType(HomeMediaCard)).first,
      );
      expect(linkCard.showPlay, isFalse);
      await finish(tester, env);
    });

    testWidgets('a fresh capture shows at once, keyed by its modification time', (tester) async {
      final env = await pumpHome(tester);
      expect(pictureOf(otherLink), findsNothing);
      writeFrame(otherLink.pathOrUri);
      File(store.pathFor(otherLink.pathOrUri)).setLastModifiedSync(DateTime(2026, 11, 23, 9));
      store.notifyChanged();
      await tester.pump();
      expect(pictureOf(otherLink), findsOneWidget);
      final first = tester.widget<HomeResumeFrame>(pictureOf(otherLink)).frame;
      File(store.pathFor(otherLink.pathOrUri)).setLastModifiedSync(DateTime(2026, 11, 23, 10));
      store.notifyChanged();
      await tester.pump();
      final second = tester.widget<HomeResumeFrame>(pictureOf(otherLink)).frame;
      expect(second.modified, isNot(first.modified));
      expect(ResumeFrameImage(second), isNot(ResumeFrameImage(first)));
      await finish(tester, env);
    });

    for (final (size, scale) in [(const Size(280, 560), 1.35), (const Size(320, 568), 0.85), (const Size(1280, 800), 1.35)]) {
      testWidgets('cards with frames lay out at ${size.width.toInt()} pt @${scale}x', (tester) async {
        writeFrame(link.pathOrUri);
        writeFrame(otherLink.pathOrUri);
        final env = await pumpHome(tester, size: size, textScale: scale);
        expect(tester.takeException(), isNull);
        expect(find.byType(HomeResumeFrame), findsNWidgets(2));
        await finish(tester, env);
      });
    }
  });

  group('cleanup', () {
    late LibraryTestEnv env;
    final link = MediaUrl.tryParse('https://videos.example.com/watch/clip.mp4')!;
    final file = localMedia('/videos/movie.mkv');

    setUp(() async {
      env = await LibraryTestEnv.create();
      await env.library.recordPlayed(file);
      await env.library.recordPlayed(link);
      writeFrame(link.pathOrUri);
      writeFrame(file.pathOrUri);
    });

    tearDown(() => env.dispose());

    Future<LibraryController> controller() async {
      final container = ProviderContainer(
        overrides: [...env.overrides, resumeFrameStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final c = container.read(libraryControllerProvider.notifier);
      await c.refresh();
      return c;
    }

    test('Remove from history deletes that item\'s frame', () async {
      final c = await controller();
      await c.removeFromHistory(link);
      expect(store.lookup(link.pathOrUri), isNull);
      expect(store.lookup(file.pathOrUri), isNotNull);
    });

    test('Clear Continue watching deletes every frame', () async {
      final c = await controller();
      await c.clearHistory();
      expect(store.lookup(link.pathOrUri), isNull);
      expect(store.lookup(file.pathOrUri), isNull);
    });

    test('a refresh drops frames of items no longer in the history', () async {
      writeFrame('https://gone.example.com/old.mp4');
      await controller();
      // retainOnly runs unawaited after the load.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(store.lookup('https://gone.example.com/old.mp4'), isNull);
      expect(store.lookup(link.pathOrUri), isNotNull);
      expect(store.lookup(file.pathOrUri), isNotNull);
    });

    test('the Storage tool counts the frames folder as cache and clears it', () async {
      final container = ProviderContainer(overrides: [...env.overrides, resumeFrameStoreProvider.overrideWithValue(store)]);
      addTearDown(container.dispose);
      final listed = await container.read(storageUsageServiceProvider).cacheDirectories();
      expect(listed.map((d) => d.path), contains(store.root));
      // Cleared with only the frames folder listed (the test host's own caches stay untouched).
      final service = StorageUsageService(deviceDirectory: () async => null, cacheDirectories: () async => [Directory(store.root)]);
      final usage = await service.measure();
      expect(usage.cache?.files, 2);
      await service.clearCache();
      expect(store.lookup(link.pathOrUri), isNull);
      expect(store.lookup(file.pathOrUri), isNull);
    });
  });

  test('without a store the cards and the controller work as before', () async {
    final env = await LibraryTestEnv.create();
    await env.library.recordPlayed(localMedia('/videos/a.mp4'));
    final container = ProviderContainer(
      overrides: [...env.overrides, resumeFrameStoreProvider.overrideWithValue(null)],
    );
    addTearDown(container.dispose);
    final c = container.read(libraryControllerProvider.notifier);
    await c.refresh();
    await c.clearHistory();
    expect(container.read(libraryControllerProvider).recent, isEmpty);
    container.dispose();
    await env.dispose();
  });
}
