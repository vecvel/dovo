// OWNER: HOM-07
// EXTENDED: owner 2026-11-27 (the playlists live on the Videos tab as a list with New and See
// more; there is no Playlists screen; the Home tab keeps Continue watching, so the add-to-playlist
// sheet, and its Playlists row of cards)
//
// Shared fixtures of the playlist preservation tests (BUILD_PLAN HOM-07; FILES_MEDIA_HOME_PLAN
// P-4, P-6): a media tree whose playlist entries exist on disk under fixed folder names (so no
// temp path is ever drawn), a library seeded with playlists and a short history (for the
// add-to-playlist sheet), and pump helpers for the places the playlist actions live: the `Home`
// tab (Continue watching and its add-to-playlist sheet) and the Videos tab's Playlists list. The
// playlist screen itself is pumped by [pumpPlaylistScreen].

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

/// Where the playlist actions are shown.
enum PlaylistsHost {
  /// The `Home` tab (Overview): Continue watching and its add-to-playlist sheet, and the
  /// Playlists row of cards.
  homeTab('Home tab'),

  /// The Videos tab: the Playlists list above the videos.
  videosTab('Videos tab');

  const PlaylistsHost(this.label);

  final String label;

  /// The tab whose page holds the host.
  HomeTab get tab => this == PlaylistsHost.homeTab ? HomeTab.home : HomeTab.videos;

  /// The hosts with a Playlists section (header, rows, menus, New).
  static const List<PlaylistsHost> withSection = [videosTab];
}

/// The name of the long-titled playlist used by the overflow and golden checks.
const String longPlaylistName = 'Weekend Anime Marathon With An Absurdly Long Playlist Name';

/// The videos of the `Road Trip` playlist, in playlist order.
const List<String> roadTripFiles = [
  'Day 1 - Leaving Town.mp4',
  'Day 2 - Mountain Pass.mkv',
  'Day 3 - Coast Road.mp4',
  'Day 4 - $longTitle.mkv',
];

/// A temp media tree with the `Road Trip` videos and a `Single` video, each in a folder with a
/// fixed name. Delete it with [Directory.deleteSync].
Directory createPlaylistTree() {
  final root = Directory.systemTemp.createTempSync('dovo_playlists_test_');
  final trip = Directory(joinPath([root.path, 'Trip Footage']))..createSync();
  for (final name in roadTripFiles) {
    File(joinPath([trip.path, name])).writeAsStringSync('x');
  }
  final misc = Directory(joinPath([root.path, 'Misc']))..createSync();
  File(joinPath([misc.path, 'Solo Clip.mp4'])).writeAsStringSync('x');
  return root;
}

/// The `Road Trip` playlist items, in order.
List<MediaRef> roadTripRefs(Directory tree) => [
      for (final name in roadTripFiles) localRef(joinPath([tree.path, 'Trip Footage', name])),
    ];

/// The one item of the `Single` playlist.
MediaRef soloRef(Directory tree) => localRef(joinPath([tree.path, 'Misc', 'Solo Clip.mp4']));

/// A playlist entry whose file is gone.
final MediaRef missingRef = localRef('/Volumes/Gone/Missing Movie.mp4');

/// Playlists, in creation order: `Road Trip` (four videos on disk), the long-named one (three
/// videos plus a missing one), `Single` (one video) and `Empty`; a history of two entries (the
/// solo clip, then the first Road Trip video) so the Home has a Continue watching section.
Future<void> seedPlaylists(LibraryTestEnv env, Directory tree) async {
  final trip = roadTripRefs(tree);
  for (final name in ['Road Trip', longPlaylistName, 'Single', 'Empty']) {
    await env.library.createPlaylist(name);
  }
  await env.library.addToPlaylist('Road Trip', trip);
  await env.library.addToPlaylist(longPlaylistName, [...trip.take(3), missingRef]);
  await env.library.addToPlaylist('Single', [soloRef(tree)]);
  await env.library.recordPlayed(soloRef(tree));
  await env.library.recordPlayed(trip.first);
}

/// Counts what the Home and the playlist screen hand to their callbacks.
class PlaylistCalls {
  int playerOpens = 0;
  int backs = 0;
  final List<String> opened = [];
  final List<String> renamed = [];

  DovoHomeScreen home() => DovoHomeScreen(
        onOpenPlayer: () => playerOpens++,
        onOpenFolder: (_) {},
        onOpenPlaylist: opened.add,
        onOpenSettings: () {},
        onOpenEditor: () {},
      );

  DovoPlaylistScreen screen(String name) => DovoPlaylistScreen(
        name: name,
        onBack: () => backs++,
        onOpenPlayer: () => playerOpens++,
        onRenamed: renamed.add,
      );
}

const TestSurface defaultPlaylistSurface =
    TestSurface(Size(402, 1600), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34));

/// Installs the Home for [host] over a seeded library and opens the Playlists screen for that
/// host.
Future<LibraryTestEnv> pumpPlaylistsHome(
  WidgetTester tester, {
  required PlaylistsHost host,
  required Directory tree,
  PlaylistCalls? calls,
  TestSurface surface = defaultPlaylistSurface,
  bool seed = true,
}) async {
  useSurface(tester, surface);
  final env = await LibraryTestEnv.create();
  if (seed) await seedPlaylists(env, tree);
  await tester.pumpWidget(libraryTestApp(env, (calls ?? PlaylistCalls()).home(), textScale: surface.textScale));
  await pumpFrames(tester);
  if (host == PlaylistsHost.videosTab) await tapHomeTab(tester, HomeTab.videos);
  expect(tester.takeException(), isNull);
  return env;
}

/// Installs the playlist screen of [name].
Future<LibraryTestEnv> pumpPlaylistScreen(
  WidgetTester tester, {
  required Directory tree,
  String name = 'Road Trip',
  PlaylistCalls? calls,
  TestSurface surface = defaultPlaylistSurface,
}) async {
  useSurface(tester, surface);
  final env = await LibraryTestEnv.create();
  await seedPlaylists(env, tree);
  await tester.pumpWidget(libraryTestApp(env, (calls ?? PlaylistCalls()).screen(name), textScale: surface.textScale));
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

ProviderContainer playlistsContainer(WidgetTester tester) => ProviderScope.containerOf(
      // The Home stays mounted (offstage) under the Playlists screen.
      tester.element(
        find.byWidgetPredicate((w) => w is DovoHomeScreen || w is DovoPlaylistScreen, skipOffstage: false).first,
      ),
    );

/// The player queue.
QueueState queueOf(WidgetTester tester) => playlistsContainer(tester).read(queueControllerProvider);

QueueController queueControllerOf(WidgetTester tester) =>
    playlistsContainer(tester).read(queueControllerProvider.notifier);

/// The page or screen of [host].
Finder _hostRoot(PlaylistsHost host) => switch (host) {
      PlaylistsHost.homeTab => find.byKey(const ValueKey('home-tab-page-home')),
      PlaylistsHost.videosTab => find.byKey(const ValueKey('home-tab-page-videos')),
    };

/// The scroll view holding the Playlists section for [host].
Finder playlistsScrollable(PlaylistsHost host) => find
    .descendant(
      of: _hostRoot(host),
      matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
    )
    .first;

/// Restricts [finder] to the page of [host] (other tab pages stay mounted).
Finder inHost(PlaylistsHost host, Finder finder) => find.descendant(of: _hostRoot(host), matching: finder);

Finder _private(String type) => find.byWidgetPredicate((w) => w.runtimeType.toString() == type);

/// P-4: the Playlists section header (the title, and New on the Videos tab).
Finder playlistsHeader(PlaylistsHost host) => inHost(
      host,
      find.ancestor(of: find.text('Playlists'), matching: _private('DovoLibrarySectionHeader')),
    ).first;

/// P-4: the group of playlists: the Videos tab's grouped list, the Home's row of cards.
Finder playlistsGroup(PlaylistsHost host) => host == PlaylistsHost.videosTab
    ? inHost(host, find.byKey(const ValueKey('videos-playlists-list'))).first
    : inHost(host, find.byKey(const ValueKey('home-playlists-row'))).first;

/// The widget type of one playlist in [host]: a list row on the Videos tab, a card on Home.
Type playlistItemType(PlaylistsHost host) => host == PlaylistsHost.videosTab ? DovoListTile : HomePlaylistCard;

/// The playlists shown in [host], in order, as (title, subtitle) ("See more" is not a playlist).
List<(String, String?)> playlistItems(WidgetTester tester, PlaylistsHost host) => [
      for (final w in tester.widgetList(find.descendant(of: playlistsGroup(host), matching: find.byType(playlistItemType(host)))))
        switch (w) {
          HomePlaylistCard(:final name, :final subtitle) => (name, subtitle),
          DovoListTile(:final title) when title == VideosPlaylistsList.seeMore => null,
          DovoListTile(:final title, :final subtitle) => (title, subtitle),
          _ => throw StateError('unexpected $w'),
        },
    ].nonNulls.toList();

/// The `More` menu of the playlist row titled [name].
Finder playlistMenu(PlaylistsHost host, String name) => inHost(
      host,
      find.descendant(
        of: find.ancestor(of: find.text(name), matching: find.byType(playlistItemType(host))).first,
        matching: find.tooltip('More'),
      ),
    );

/// Scrolls [finder] into view inside [host].
Future<void> scrollToInHost(WidgetTester tester, PlaylistsHost host, Finder finder) async {
  await tester.scrollUntilVisible(finder, 300, scrollable: playlistsScrollable(host));
  await tester.pump();
}

/// Opens the row menu of playlist [name] and taps [item].
Future<void> playlistMenuAction(WidgetTester tester, PlaylistsHost host, String name, String item) async {
  final menu = playlistMenu(host, name);
  await scrollToInHost(tester, host, menu);
  await tester.tap(menu);
  await pumpFrames(tester);
  await tester.tap(find.text(item).last);
  await pumpFrames(tester);
}

/// Lets toasts time out so the next one is the only one on screen.
Future<void> waitOutToasts(WidgetTester tester) => tester.pump(const Duration(seconds: 4));
