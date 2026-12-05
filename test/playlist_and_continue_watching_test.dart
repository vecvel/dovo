// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/share.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/library_widgets.dart' show DovoMediaMoreButton;
import 'package:dovo_features/src/library/thumbs/library_thumbnail.dart';
import 'package:dovo_features/src/library/video_library_picker.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'library_test_utils.dart';

class _FakeWifiPort implements WifiSharePort {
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
  final follow$ = StreamController<Map<String, Object?>>.broadcast();
  List<WifiShareItem> sharedItems = const [];
  String? sharedTitle;
  int startCount = 0;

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
    startCount++;
    sharedItems = items;
    sharedTitle = title;
    return 'http://192.168.1.9:5000/test/';
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> askForNotes() async {}

  @override
  Future<void> setWatchTogether(bool active) async {}

  @override
  Future<void> updatePlayback({required bool playing, required Duration position, required double rate}) async {}

  @override
  Future<void> answerJoin(String id, {required bool allow}) async {}

  @override
  Future<void> removeViewer(String id) async {}

  @override
  Future<void> setViewerControl(bool allowed) async {}

  @override
  Future<void> startBrowsing() async {}

  @override
  Future<void> stopBrowsing() async {}

  @override
  Future<WifiShareJoin?> join(String id, {required String name}) async => null;

  @override
  Future<Uint8List?> qrPng(String text) async => null;

  @override
  Stream<Map<String, Object?>> follow(String base) => follow$.stream;

  @override
  Future<({int hostMs, int sentMs, int receivedMs})> clock(String base) async =>
      (hostMs: 0, sentMs: 0, receivedMs: 0);

  @override
  Future<void> request(String base, {required String action, required Duration position}) async {}

  @override
  Future<void> download(String url, String destination,
      {void Function(int, int?)? onProgress, bool Function()? cancelled}) async {}

  Future<void> dispose() async {
    await events$.close();
    await follow$.close();
  }
}

Future<({Directory root, LibraryStore store, List<FileEntry> entries, List<String> paths})> _seedStoreVideos(
  WidgetTester tester,
  int count,
) async {
  late Directory root;
  late LibraryStore store;
  final entries = <FileEntry>[];
  final paths = <String>[];
  await tester.runAsync(() async {
    root = Directory.systemTemp.createTempSync('dovo_playlist_test_');
    var tick = DateTime.utc(2026, 11, 29, 12, 0);
    store = await LibraryStore.open(root: root.path, background: false, clock: () => tick);
    for (var i = 0; i < count; i++) {
      tick = tick.add(const Duration(minutes: 1));
      final name = 'Video_${(i + 1).toString().padLeft(2, '0')}.mp4';
      final cls = classify(fileName: name);
      final entry = await store.write((w, now) {
        final job = w.beginImport(now: now);
        (w.fs.openPart(job.id)..writeFromSync(List.filled(1024 * (i + 1), 7))).closeSync();
        return w.commitImport(
          job.id,
          ImportedFileInfo(displayName: name, kind: cls.kind, subKind: cls.subKind),
          now: now,
        );
      });
      entries.add(entry);
      paths.add(store.paths.entryFile(entry.id, entry.displayName));
    }
  });
  return (root: root, store: store, entries: entries, paths: paths);
}

Future<void> _closeStore(WidgetTester tester, Directory root, LibraryStore store) async {
  await tester.runAsync(() async {
    await store.close();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });
}

void main() {
  setUp(() {
    FeatureFlags.debugWifiShareOverride = true;
  });

  tearDown(() {
    FeatureFlags.debugWifiShareOverride = null;
    DovoToast.dismiss();
  });

  testWidgets('Add videos from Dovo sheet scrolls through many videos, instant-adds via +, and multi-selects via Add N',
      (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 18);
    await env.library.createVideoPlaylist('Trips');

    List<MediaRef>? returned;
    await tester.pumpWidget(
      libraryTestApp(
        env,
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: DovoButton.primary(
                label: 'Open picker',
                onPressed: () async {
                  returned = await showDovoLibraryVideoPicker(context, playlistName: 'Trips');
                },
              ),
            ),
          ),
        ),
        overrides: [libraryStoreProvider.overrideWithValue(seeded.store)],
      ),
    );
    await pumpFrames(tester);

    await tester.tap(find.text('Open picker'));
    await pumpFrames(tester);

    // Picker list is visible and scrollable down to the earliest video (sorted newest first).
    final listFinder = find.byKey(const ValueKey('video-library-picker-list'));
    expect(listFinder, findsOneWidget);
    final scrollable = find.descendant(of: listFinder, matching: find.byType(Scrollable));
    expect(scrollable, findsOneWidget);
    final posBefore = tester.state<ScrollableState>(scrollable).position;
    expect(posBefore.maxScrollExtent, greaterThan(0));

    await tester.scrollUntilVisible(find.text('Video_01.mp4'), 250, scrollable: scrollable);
    expect(find.text('Video_01.mp4'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Scroll back to top (Video_18.mp4 is first because descending by addedAt).
    await tester.scrollUntilVisible(find.text('Video_18.mp4'), -300, scrollable: scrollable);
    await pumpFrames(tester);

    final topEntry = seeded.entries.last; // Video_18.mp4
    final secondEntry = seeded.entries[seeded.entries.length - 2]; // Video_17.mp4
    final thirdEntry = seeded.entries[seeded.entries.length - 3]; // Video_16.mp4

    // Multi-select checkboxes: tap Video_17 and Video_16 -> button becomes "Add 2".
    await tester.tap(find.byKey(ValueKey('video-picker-row-${secondEntry.id.value}')));
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('video-picker-row-${thirdEntry.id.value}')));
    await tester.pump();
    expect(find.text('Add 2'), findsOneWidget);

    // Tap right '+' icon on Video_18 -> instant-adds directly into playlist and flips dynamically.
    await tester.tap(find.byKey(ValueKey('video-picker-quick-add-${topEntry.id.value}')));
    await pumpFrames(tester);
    expect(env.library.getVideoPlaylist('Trips').map((m) => m.title), contains('Video_18.mp4'));
    expect(find.byKey(ValueKey('video-picker-added-${topEntry.id.value}')), findsOneWidget);
    expect(find.textContaining('Already in playlist'), findsOneWidget);
    // Cancel flips to Done once an instant-add happened, while multi-select Add 2 stays intact.
    expect(find.text('Done'), findsOneWidget);
    expect(find.text('Add 2'), findsOneWidget);

    // Tap right '+' on already-checked Video_17 -> instant-adds it AND drops it from selection ("Add 1").
    await tester.tap(find.byKey(ValueKey('video-picker-quick-add-${secondEntry.id.value}')));
    await pumpFrames(tester);
    expect(env.library.getVideoPlaylist('Trips').map((m) => m.title), containsAll(['Video_18.mp4', 'Video_17.mp4']));
    expect(find.text('Add 1'), findsOneWidget);

    // Confirming "Add 1" pops with Video_16.
    await tester.tap(find.byKey(const ValueKey('video-picker-confirm-add')));
    await pumpFrames(tester);
    expect(returned, isNotNull);
    expect(returned!.map((m) => m.title).toList(), ['Video_16.mp4']);

    await tester.pumpWidget(const SizedBox());
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });

  testWidgets('Playlist 3-dot menus on Home card, Videos list, and inside Playlist screen offer Share on Wi-Fi',
      (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 2);
    final wifiPort = _FakeWifiPort();
    await env.library.createVideoPlaylist('Roadtrip');
    await env.library.addToVideoPlaylist('Roadtrip', [
      LibraryRepository.mediaRefForFile(seeded.paths[0]),
      LibraryRepository.mediaRefForFile(seeded.paths[1]),
    ]);

    // 1. Home playlist card menu & Videos tab playlist list row menu.
    await tester.pumpWidget(
      libraryTestApp(
        env,
        Scaffold(
          body: ListView(
            children: [
              HomeVideoPlaylistsRow(onOpenPlayer: () {}, onOpenVideoPlaylist: (_) {}),
              VideoPlaylistsList(onOpenPlayer: () {}, onOpenVideoPlaylist: (_) {}),
            ],
          ),
        ),
        overrides: [
          libraryStoreProvider.overrideWithValue(seeded.store),
          wifiSharePortProvider.overrideWithValue(wifiPort),
        ],
      ),
    );
    await pumpFrames(tester);

    // Open card's ⋯ menu and trigger Share on Wi-Fi.
    final cardMore = find.descendant(
      of: find.byKey(const ValueKey('home-video-playlists-row')),
      matching: find.byType(DovoMenuIconTrigger),
    );
    await tester.tap(cardMore);
    await pumpFrames(tester);
    expect(find.text(WifiShareLabels.share), findsOneWidget);
    await tester.tap(find.text(WifiShareLabels.share));
    await pumpFrames(tester);
    expect(wifiPort.startCount, 1);
    expect(wifiPort.sharedTitle, 'Roadtrip');
    expect(wifiPort.sharedItems.length, 2);

    // Stop the active share and dismiss the sheet before testing the Videos-tab playlist row menu.
    final container = ProviderScope.containerOf(tester.element(find.byType(HomeVideoPlaylistsRow)));
    await container.read(wifiShareProvider.notifier).stop();
    Navigator.of(tester.element(find.byType(HomeVideoPlaylistsRow))).pop();
    await pumpFrames(tester);

    // Open Videos-tab playlist list row's ⋯ menu and verify Share on Wi-Fi is offered.
    final listRowMore = find.descendant(
      of: find.byKey(const ValueKey('videos-video-playlist-Roadtrip')),
      matching: find.byType(DovoMenuIconTrigger),
    );
    await tester.tap(listRowMore);
    await pumpFrames(tester);
    expect(find.text(WifiShareLabels.share), findsOneWidget);
    await tester.tap(find.text(WifiShareLabels.share));
    await pumpFrames(tester);
    expect(wifiPort.startCount, 2);
    Navigator.of(tester.element(find.byType(HomeVideoPlaylistsRow))).pop();
    await pumpFrames(tester);

    await tester.pumpWidget(const SizedBox());
    await wifiPort.dispose();
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });

  testWidgets('DovoVideoPlaylistScreen supports top-menu Wi-Fi share and multi-select actions (share, remove)',
      (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 3);
    final wifiPort = _FakeWifiPort();
    await env.library.createVideoPlaylist('Watchlist');
    await env.library.addToVideoPlaylist('Watchlist', [
      for (final path in seeded.paths) LibraryRepository.mediaRefForFile(path),
    ]);

    await tester.pumpWidget(
      libraryTestApp(
        env,
        DovoVideoPlaylistScreen(
          name: 'Watchlist',
          onBack: () {},
          onOpenPlayer: () {},
          onRenamed: (_) {},
        ),
        overrides: [
          libraryStoreProvider.overrideWithValue(seeded.store),
          wifiSharePortProvider.overrideWithValue(wifiPort),
        ],
      ),
    );
    await pumpFrames(tester);

    // Top-right ⋯ menu offers both Select and Share on Wi-Fi.
    await tester.tap(find.byKey(const ValueKey('playlist-top-menu')));
    await pumpFrames(tester);
    expect(find.text('Select'), findsOneWidget);
    expect(find.text(WifiShareLabels.share), findsOneWidget);

    // Enter multi-select mode.
    await tester.tap(find.text('Select'));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('playlist-selection-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlist-select-all')), findsOneWidget);

    // Select first and third videos.
    await tester.tap(find.text('Video_01.mp4'));
    await tester.pump();
    await tester.tap(find.text('Video_03.mp4'));
    await tester.pump();
    expect(find.byKey(const ValueKey('playlist-selection-count')), findsOneWidget);
    expect((tester.widget<Text>(find.byKey(const ValueKey('playlist-selection-count')))).data, '2 selected');
    expect(find.byKey(const ValueKey('playlist-selection-action-play')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlist-selection-action-queue')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlist-selection-action-wifi-share')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlist-selection-action-remove')), findsOneWidget);

    // Share only the 2 selected items on Wi-Fi (scroll horizontally inside the action bar).
    final wifiBtn = find.byKey(const ValueKey('playlist-selection-action-wifi-share'));
    await tester.ensureVisible(wifiBtn);
    await tester.pump();
    await tester.tap(wifiBtn);
    await pumpFrames(tester);
    expect(wifiPort.startCount, 1);
    expect(wifiPort.sharedTitle, 'Watchlist');
    expect(wifiPort.sharedItems.length, 2);

    // Close the Wi-Fi share sheet, re-enter Select, select Video_02, and Remove it.
    Navigator.of(tester.element(find.byType(DovoVideoPlaylistScreen))).pop();
    await pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('playlist-top-menu')));
    await pumpFrames(tester);
    await tester.tap(find.text('Select'));
    await pumpFrames(tester);
    await tester.tap(find.text('Video_02.mp4'));
    await tester.pump();
    final removeBtn = find.byKey(const ValueKey('playlist-selection-action-remove'));
    await tester.ensureVisible(removeBtn);
    await tester.pump();
    await tester.tap(removeBtn);
    await pumpFrames(tester);

    expect(env.library.getVideoPlaylist('Watchlist').map((m) => m.title).toList(), ['Video_01.mp4', 'Video_03.mp4']);
    expect(find.byKey(const ValueKey('playlist-selection-bar')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await wifiPort.dispose();
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });

  testWidgets('Continue watching 3-dot menu exposes full video actions for local Dovo videos and Copy link for remote',
      (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 1);
    final wifiPort = _FakeWifiPort();
    final localRef = LibraryRepository.mediaRefForFile(seeded.paths[0]);
    const remoteRef = MediaRef(
      id: 'https://example.com/live/stream.m3u8',
      title: 'Live Stream',
      pathOrUri: 'https://example.com/live/stream.m3u8',
      isRemote: true,
    );
    await env.library.recordPlayed(remoteRef);
    await env.library.recordPlayed(localRef);

    await tester.pumpWidget(
      libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        overrides: [
          libraryStoreProvider.overrideWithValue(seeded.store),
          wifiSharePortProvider.overrideWithValue(wifiPort),
        ],
      ),
    );
    await pumpFrames(tester);

    // Open ⋯ on the local Continue watching card (first card).
    final moreButtons = find.descendant(
      of: find.byKey(const ValueKey('home-continue-watching')),
      matching: find.byType(DovoMediaMoreButton),
    );
    expect(moreButtons, findsNWidgets(2));
    await tester.tap(moreButtons.first);
    await pumpFrames(tester);

    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Play next'), findsOneWidget);
    expect(find.text('Add to queue'), findsOneWidget);
    expect(find.text('Add to Video Playlist…'), findsOneWidget);
    expect(find.text('Add to favourites'), findsOneWidget);
    expect(find.text(WifiShareLabels.share), findsOneWidget);
    expect(find.text('File info'), findsOneWidget);
    expect(find.text('More actions…'), findsOneWidget);
    expect(find.text('Remove from history'), findsOneWidget);

    // Close menu, then open ⋯ on the remote Continue watching card (second card).
    await tester.tapAt(const Offset(10, 10));
    await pumpFrames(tester);
    await tester.tap(moreButtons.at(1));
    await pumpFrames(tester);

    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Play next'), findsOneWidget);
    expect(find.text('Add to queue'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.text('Remove from history'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await wifiPort.dispose();
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });

  testWidgets('a Dovo video\'s Continue watching card shows its library thumbnail, not a second one of its own',
      (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 1);
    final entry = seeded.entries.single;
    await env.library.recordPlayed(LibraryRepository.mediaRefForFile(seeded.paths.single));

    await tester.pumpWidget(
      libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        overrides: [libraryStoreProvider.overrideWithValue(seeded.store)],
      ),
    );
    await pumpFrames(tester);

    final thumb = tester.widget<LibraryThumbnail>(find.descendant(
      of: find.byKey(const ValueKey('home-continue-watching')),
      matching: find.byType(LibraryThumbnail),
    ));
    expect(thumb.itemId, entry.id.value, reason: 'the Videos tab\'s cached thumbnail, made when the file was added');
    expect(thumb.source, seeded.paths.single);
    expect(thumb.modifiedAt, entry.modifiedAt);

    await tester.pumpWidget(const SizedBox());
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });

  testWidgets('Scrolling inside a Continue watching 3-dot popover does not collapse the Home header', (tester) async {
    useSurface(tester, const TestSurface(Size(375, 667), 1.2, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final seeded = await _seedStoreVideos(tester, 1);
    final wifiPort = _FakeWifiPort();
    await env.library.recordPlayed(LibraryRepository.mediaRefForFile(seeded.paths[0]));

    await tester.pumpWidget(
      libraryTestApp(
        env,
        DovoHomeScreen(onOpenPlayer: () {}, onOpenFolder: (_) {}, onOpenVideoPlaylist: (_) {}),
        overrides: [
          libraryStoreProvider.overrideWithValue(seeded.store),
          wifiSharePortProvider.overrideWithValue(wifiPort),
        ],
      ),
    );
    await pumpFrames(tester);

    final headerTopBefore = tester.getTopLeft(find.text('Dovo')).dy;

    final moreButton = find.descendant(
      of: find.byKey(const ValueKey('home-continue-watching')),
      matching: find.byType(DovoMediaMoreButton),
    );
    await tester.tap(moreButton.first);
    await pumpFrames(tester);

    // Drag vertically inside the menu popover to scroll it.
    await tester.drag(find.text('Add to Video Playlist…'), const Offset(0, -180));
    await pumpFrames(tester);

    final headerTopAfter = tester.getTopLeft(find.text('Dovo')).dy;
    expect(headerTopAfter, closeTo(headerTopBefore, 0.5));

    await tester.pumpWidget(const SizedBox());
    await wifiPort.dispose();
    await _closeStore(tester, seeded.root, seeded.store);
    await env.dispose();
  });
}
