// OWNER: HOM-07
//
// BUILD_PLAN HOM-07 acceptance ("goldens as HOM-06"): the Playlists screen (its top bar with New,
// the card grid and the empty state; DESIGN_SYSTEM §10.4), the add-to-playlist sheet (from the
// `Home` tab's Continue watching) and the playlist screen match their goldens at three widths; the
// Home tab shows the playlists as one row of cards after Continue watching (owner 2026-11-22),
// whose See all opens the Playlists screen.
//
// The goldens in goldens/ are written with:
//   flutter test test/v12/preservation/playlists/playlists_golden_test.dart --update-goldens
// and then the whole file must pass without --update-goldens.

import 'dart:io';

import 'package:dovo_features/dovo_features.dart' show HomeMediaCard;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';
import 'playlists_support.dart';
import '../../../tooltip_finder.dart';

const _widths = [320.0, 402.0, 1280.0];

TestSurface _surface(double width) => TestSurface(Size(width, 2400), 1.0, padding: const EdgeInsets.only(top: 20));

Future<void> _check(WidgetTester tester, Finder finder, String golden) async {
  expect(finder, findsOneWidget, reason: golden);
  await expectLater(finder, matchesGoldenFile('goldens/$golden.png'));
}

Finder get _sheet => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_DovoAddToPlaylistSheet');

/// The Playlists screen: its top bar and cards over the seeded library; then, over an empty one,
/// the top bar and the empty state.
Future<void> _captureScreenSection(WidgetTester tester, Directory tree, double width) async {
  final w = width.toInt();
  const host = PlaylistsHost.playlistsScreen;
  var env = await pumpPlaylistsHome(tester, host: host, tree: tree, surface: _surface(width));
  await _check(tester, playlistsHeader(host), 'playlists_screen_header_$w');
  await _check(tester, playlistsGroup(host), 'playlists_screen_rows_$w');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);

  env = await pumpPlaylistsHome(tester, host: host, tree: tree, surface: _surface(width), seed: false);
  await _check(tester, playlistsHeader(host), 'playlists_screen_empty_header_$w');
  await _check(tester, playlistsEmpty(host), 'playlists_screen_empty_$w');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

/// The add-to-playlist sheet opened from the first Continue watching row in the Home tab.
Future<void> _captureSheet(WidgetTester tester, Directory tree, double width) async {
  const host = PlaylistsHost.homeTab;
  final env = await pumpPlaylistsHome(tester, host: host, tree: tree, surface: _surface(width));
  await tester.tap(inHost(
    host,
    find.descendant(
      of: find.ancestor(of: find.text('Day 1 - Leaving Town.mp4'), matching: find.byType(HomeMediaCard)).first,
      matching: find.tooltip('More'),
    ),
  ));
  await pumpFrames(tester);
  await tester.tap(find.text('Add to playlist…'));
  await pumpFrames(tester, count: 10);
  await _check(tester, _sheet, 'add_to_playlist_sheet_${width.toInt()}');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

/// The playlist screen of `Road Trip`.
Future<void> _captureScreen(WidgetTester tester, Directory tree, double width) async {
  final env = await pumpPlaylistScreen(tester, tree: tree, surface: _surface(width));
  await _check(tester, find.byType(Scaffold), 'playlist_screen_${width.toInt()}');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

void main() {
  late Directory tree;

  setUpAll(() => tree = createPlaylistTree());
  tearDownAll(() => tree.deleteSync(recursive: true));

  for (final width in _widths) {
    final w = width.toInt();

    testWidgets('the Home tab shows the Playlists row at $w px', (tester) async {
      final env = await pumpPlaylistsHome(tester, host: PlaylistsHost.homeTab, tree: tree, surface: _surface(width));
      expect(inHost(PlaylistsHost.homeTab, find.byKey(const ValueKey('home-playlists-row'))), findsOneWidget);
      expect(inHost(PlaylistsHost.homeTab, find.byKey(const ValueKey('home-playlists-see-all'))), findsOneWidget);
      expect(inHost(PlaylistsHost.homeTab, find.byKey(const ValueKey('home-playlists'))), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('the Playlists screen matches its goldens at $w px', (tester) async {
      await _captureScreenSection(tester, tree, width);
    });

    testWidgets('the add-to-playlist sheet matches its golden at $w px', (tester) async {
      await _captureSheet(tester, tree, width);
    });

    testWidgets('the playlist screen matches its golden at $w px', (tester) async {
      await _captureScreen(tester, tree, width);
    });
  }
}
