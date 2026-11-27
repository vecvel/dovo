// OWNER: HOM-07
// EXTENDED: owner 2026-11-27 (the video playlists live on the Videos tab as rows with no header, a New
// video playlist row and See more; there is no Video playlists screen; the Home tab keeps Continue watching, so the add-to-video playlist
// sheet, and its Video playlists row of cards)
//
// Shared fixtures of the video playlist preservation tests (BUILD_PLAN HOM-07; FILES_MEDIA_HOME_PLAN
// P-4, P-6): a media tree whose video playlist entries exist on disk under fixed folder names (so no
// temp path is ever drawn), a library seeded with video playlists and a short history (for the
// add-to-video playlist sheet), and pump helpers for the places the video playlist actions live: the `Home`
// tab (Continue watching and its add-to-video playlist sheet) and the Videos tab's Video playlists list. The
// video playlist screen itself is pumped by [pumpVideoPlaylistScreen].

import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoListTile;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';

export '../../home_shell/home_shell_support.dart' show finishHome;
import '../../../tooltip_finder.dart';

/// Where the video playlist actions are shown.
enum VideoPlaylistsHost {
  /// The `Home` tab (Overview): Continue watching and its add-to-video playlist sheet, and the
  /// Video playlists row of cards.
  homeTab('Home tab'),

  /// The Videos tab: the Video playlists list above the videos.
  videosTab('Videos tab');

  const VideoPlaylistsHost(this.label);

  final String label;

  /// The tab whose page holds the host.
  HomeTab get tab => this == VideoPlaylistsHost.homeTab ? HomeTab.home : HomeTab.videos;

  /// The hosts with a Video playlists section (header, rows, menus, New).
  static const List<VideoPlaylistsHost> withSection = [videosTab];
}

/// The name of the long-titled video playlist used by the overflow and golden checks.
const String longVideoPlaylistName = 'Weekend Anime Marathon With An Absurdly Long Video Playlist Name';

/// The videos of the `Road Trip` video playlist, in video playlist order.
const List<String> roadTripFiles = [
  'Day 1 - Leaving Town.mp4',
  'Day 2 - Mountain Pass.mkv',
  'Day 3 - Coast Road.mp4',
  'Day 4 - $longTitle.mkv',
];

/// A temp media tree with the `Road Trip` videos and a `Single` video, each in a folder with a
/// fixed name. Delete it with [Directory.deleteSync].
Directory createVideoPlaylistTree() {
  final root = Directory.systemTemp.createTempSync('dovo_video_playlists_test_');
  final trip = Directory(joinPath([root.path, 'Trip Footage']))..createSync();
  for (final name in roadTripFiles) {
    File(joinPath([trip.path, name])).writeAsStringSync('x');
  }
  final misc = Directory(joinPath([root.path, 'Misc']))..createSync();
  File(joinPath([misc.path, 'Solo Clip.mp4'])).writeAsStringSync('x');
  return root;
}

/// The `Road Trip` video playlist items, in order.
List<MediaRef> roadTripRefs(Directory tree) => [
      for (final name in roadTripFiles) localRef(joinPath([tree.path, 'Trip Footage', name])),
    ];

/// The one item of the `Single` video playlist.
MediaRef soloRef(Directory tree) => localRef(joinPath([tree.path, 'Misc', 'Solo Clip.mp4']));

/// A video playlist entry whose file is gone.
final MediaRef missingRef = localRef('/Volumes/Gone/Missing Movie.mp4');

/// Video playlists, in creation order: `Road Trip` (four videos on disk), the long-named one (three
/// videos plus a missing one), `Single` (one video) and `Empty`; a history of two entries (the
/// solo clip, then the first Road Trip video) so the Home has a Continue watching section.
Future<void> seedVideoPlaylists(LibraryTestEnv env, Directory tree) async {
  final trip = roadTripRefs(tree);
  for (final name in ['Road Trip', longVideoPlaylistName, 'Single', 'Empty']) {
    await env.library.createVideoPlaylist(name);
  }
  await env.library.addToVideoPlaylist('Road Trip', trip);
  await env.library.addToVideoPlaylist(longVideoPlaylistName, [...trip.take(3), missingRef]);
  await env.library.addToVideoPlaylist('Single', [soloRef(tree)]);
  await env.library.recordPlayed(soloRef(tree));
  await env.library.recordPlayed(trip.first);
}

/// Counts what the Home and the video playlist screen hand to their callbacks.
class VideoPlaylistCalls {
  int playerOpens = 0;
  int backs = 0;
  final List<String> opened = [];
  final List<String> renamed = [];

  DovoHomeScreen home() => DovoHomeScreen(
        onOpenPlayer: () => playerOpens++,
        onOpenFolder: (_) {},
        onOpenVideoPlaylist: opened.add,
        onOpenSettings: () {},
        onOpenEditor: () {},
      );

  DovoVideoPlaylistScreen screen(String name) => DovoVideoPlaylistScreen(
        name: name,
        onBack: () => backs++,
        onOpenPlayer: () => playerOpens++,
        onRenamed: renamed.add,
      );
}

const TestSurface defaultVideoPlaylistSurface =
    TestSurface(Size(402, 1600), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34));

/// Installs the Home for [host] over a seeded library and opens the Video playlists screen for that
/// host.
Future<LibraryTestEnv> pumpVideoPlaylistsHome(
  WidgetTester tester, {
  required VideoPlaylistsHost host,
  required Directory tree,
  VideoPlaylistCalls? calls,
  TestSurface surface = defaultVideoPlaylistSurface,
  bool seed = true,
}) async {
  useSurface(tester, surface);
  final env = await LibraryTestEnv.create();
  if (seed) await seedVideoPlaylists(env, tree);
  await tester.pumpWidget(libraryTestApp(env, (calls ?? VideoPlaylistCalls()).home(), textScale: surface.textScale));
  await pumpFrames(tester);
  if (host == VideoPlaylistsHost.videosTab) await tapHomeTab(tester, HomeTab.videos);
  expect(tester.takeException(), isNull);
  return env;
}

/// Installs the video playlist screen of [name].
Future<LibraryTestEnv> pumpVideoPlaylistScreen(
  WidgetTester tester, {
  required Directory tree,
  String name = 'Road Trip',
  VideoPlaylistCalls? calls,
  TestSurface surface = defaultVideoPlaylistSurface,
}) async {
  useSurface(tester, surface);
  final env = await LibraryTestEnv.create();
  await seedVideoPlaylists(env, tree);
  await tester.pumpWidget(libraryTestApp(env, (calls ?? VideoPlaylistCalls()).screen(name), textScale: surface.textScale));
  await pumpFrames(tester);
  expect(tester.takeException(), isNull);
  return env;
}

Future<void> tapHomeTab(WidgetTester tester, HomeTab tab) async {
  final finder = find.byKey(homeTabKey(tab));
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(finder);
  await pumpFrames(tester, count: 4);
}

ProviderContainer videoPlaylistsContainer(WidgetTester tester) => ProviderScope.containerOf(
      // The Home stays mounted (offstage) under the Video playlists screen.
      tester.element(
        find.byWidgetPredicate((w) => w is DovoHomeScreen || w is DovoVideoPlaylistScreen, skipOffstage: false).first,
      ),
    );

/// The player queue.
QueueState queueOf(WidgetTester tester) => videoPlaylistsContainer(tester).read(queueControllerProvider);

QueueController queueControllerOf(WidgetTester tester) =>
    videoPlaylistsContainer(tester).read(queueControllerProvider.notifier);

/// The page or screen of [host].
Finder _hostRoot(VideoPlaylistsHost host) => switch (host) {
      VideoPlaylistsHost.homeTab => find.byKey(const ValueKey('home-tab-page-home')),
      VideoPlaylistsHost.videosTab => find.byKey(const ValueKey('home-tab-page-videos')),
    };

/// The scroll view holding the Video playlists section for [host].
Finder videoPlaylistsScrollable(VideoPlaylistsHost host) => find
    .descendant(
      of: _hostRoot(host),
      matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
    )
    .first;

/// Restricts [finder] to the page of [host] (other tab pages stay mounted).
Finder inHost(VideoPlaylistsHost host, Finder finder) => find.descendant(of: _hostRoot(host), matching: finder);

/// P-4: the Videos tab's "New video playlist" row.
Finder videoPlaylistsNew(VideoPlaylistsHost host) => inHost(host, find.byKey(const ValueKey('videos-video-playlists-new')));

/// P-4: the group of video playlists: the Videos tab's grouped list, the Home's row of cards.
Finder videoPlaylistsGroup(VideoPlaylistsHost host) => host == VideoPlaylistsHost.videosTab
    ? inHost(host, find.byKey(const ValueKey('videos-video-playlists'))).first
    : inHost(host, find.byKey(const ValueKey('home-video-playlists-row'))).first;

/// The widget type of one video playlist in [host]: a list row on the Videos tab, a card on Home.
Type videoPlaylistItemType(VideoPlaylistsHost host) => host == VideoPlaylistsHost.videosTab ? DovoListTile : HomeVideoPlaylistCard;

/// The video playlists shown in [host], in order, as (title, subtitle) (New and See more are not).
List<(String, String?)> videoPlaylistItems(WidgetTester tester, VideoPlaylistsHost host) => [
      for (final w in tester.widgetList(find.descendant(of: videoPlaylistsGroup(host), matching: find.byType(videoPlaylistItemType(host)))))
        switch (w) {
          HomeVideoPlaylistCard(:final name, :final subtitle) => (name, subtitle),
          DovoListTile(:final title) when title == VideoPlaylistsList.seeMore || title == VideoPlaylistsList.newVideoPlaylist => null,
          DovoListTile(:final title, :final subtitle) => (title, subtitle),
          _ => throw StateError('unexpected $w'),
        },
    ].nonNulls.toList();

/// The `More` menu of the video playlist row titled [name].
Finder videoPlaylistMenu(VideoPlaylistsHost host, String name) => inHost(
      host,
      find.descendant(
        of: find.ancestor(of: find.text(name), matching: find.byType(videoPlaylistItemType(host))).first,
        matching: find.tooltip('More'),
      ),
    );

/// Scrolls [finder] into view inside [host].
Future<void> scrollToInHost(WidgetTester tester, VideoPlaylistsHost host, Finder finder) async {
  await tester.scrollUntilVisible(finder, 300, scrollable: videoPlaylistsScrollable(host));
  await tester.pump();
}

/// Opens the row menu of video playlist [name] and taps [item].
Future<void> videoPlaylistMenuAction(WidgetTester tester, VideoPlaylistsHost host, String name, String item) async {
  final menu = videoPlaylistMenu(host, name);
  await scrollToInHost(tester, host, menu);
  await tester.tap(menu);
  await pumpFrames(tester);
  await tester.tap(find.text(item).last);
  await pumpFrames(tester);
}

/// Lets toasts time out so the next one is the only one on screen.
Future<void> waitOutToasts(WidgetTester tester) => tester.pump(const Duration(seconds: 4));
