// OWNER: HOM-07
//
// BUILD_PLAN HOM-07 acceptance ("goldens as HOM-06"): the Videos tab's video playlists (rows with no
// header and the New video playlist row; owner 2026-11-27, no Video playlists screen), the add-to-video playlist sheet (from
// the `Home` tab's Continue watching) and the video playlist screen match their goldens at three widths;
// the Home tab shows the video playlists as one row of cards after Continue watching (owner 2026-11-22),
// whose See all opens the Videos tab.
//
// The goldens in goldens/ are written with:
//   flutter test test/v12/preservation/video_playlists/video_playlists_golden_test.dart --update-goldens
// and then the whole file must pass without --update-goldens.

import 'dart:io';

import 'package:dovo_features/dovo_features.dart' show HomeMediaCard;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';
import 'video_playlists_support.dart';
import '../../../tooltip_finder.dart';

const _widths = [320.0, 402.0, 1280.0];

TestSurface _surface(double width) => TestSurface(Size(width, 2400), 1.0, padding: const EdgeInsets.only(top: 20));

Future<void> _check(WidgetTester tester, Finder finder, String golden) async {
  expect(finder, findsOneWidget, reason: golden);
  await expectLater(finder, matchesGoldenFile('goldens/$golden.png'));
}

Finder get _sheet => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_DovoAddToVideoPlaylistSheet');

/// The Videos tab's video playlists: the rows and the New video playlist row over the seeded library.
Future<void> _captureVideosList(WidgetTester tester, Directory tree, double width) async {
  final w = width.toInt();
  const host = VideoPlaylistsHost.videosTab;
  final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, surface: _surface(width));
  await _check(tester, videoPlaylistsGroup(host), 'video_playlists_videos_rows_$w');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

/// The add-to-video playlist sheet opened from the first Continue watching row in the Home tab.
Future<void> _captureSheet(WidgetTester tester, Directory tree, double width) async {
  const host = VideoPlaylistsHost.homeTab;
  final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, surface: _surface(width));
  await tester.tap(inHost(
    host,
    find.descendant(
      of: find.ancestor(of: find.text('Day 1 - Leaving Town.mp4'), matching: find.byType(HomeMediaCard)).first,
      matching: find.tooltip('More'),
    ),
  ));
  await pumpFrames(tester);
  await tester.tap(find.text('Add to video playlist…'));
  await pumpFrames(tester, count: 10);
  await _check(tester, _sheet, 'add_to_video_playlist_sheet_${width.toInt()}');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

/// The video playlist screen of `Road Trip`.
Future<void> _captureScreen(WidgetTester tester, Directory tree, double width) async {
  final env = await pumpVideoPlaylistScreen(tester, tree: tree, surface: _surface(width));
  await _check(tester, find.byType(Scaffold), 'video_playlist_screen_${width.toInt()}');
  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
}

void main() {
  late Directory tree;

  setUpAll(() => tree = createVideoPlaylistTree());
  tearDownAll(() => tree.deleteSync(recursive: true));

  for (final width in _widths) {
    final w = width.toInt();

    testWidgets('the Home tab shows the Video playlists row at $w px', (tester) async {
      final env = await pumpVideoPlaylistsHome(tester, host: VideoPlaylistsHost.homeTab, tree: tree, surface: _surface(width));
      expect(inHost(VideoPlaylistsHost.homeTab, find.byKey(const ValueKey('home-video-playlists-row'))), findsOneWidget);
      expect(inHost(VideoPlaylistsHost.homeTab, find.byKey(const ValueKey('home-video-playlists-see-all'))), findsOneWidget);
      expect(inHost(VideoPlaylistsHost.homeTab, find.byKey(const ValueKey('home-video-playlists'))), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets("the Videos tab's Video playlists list matches its goldens at $w px", (tester) async {
      await _captureVideosList(tester, tree, width);
    });

    testWidgets('the add-to-video playlist sheet matches its golden at $w px', (tester) async {
      await _captureSheet(tester, tree, width);
    });

    testWidgets('the video playlist screen matches its golden at $w px', (tester) async {
      await _captureScreen(tester, tree, width);
    });
  }
}
