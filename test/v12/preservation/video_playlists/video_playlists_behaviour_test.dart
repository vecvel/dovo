// OWNER: HOM-07
//
// BUILD_PLAN HOM-07 (FILES_MEDIA_HOME_PLAN P-4, P-6; ARCH v1.2 V2-32): the video playlist actions, the
// video playlist screen, the add-to-video playlist sheet and the queue they feed behave as in 1.1 in the
// Videos tab's Video playlists list (owner 2026-11-27: the video playlists live there; no Video playlists screen) and
// in the `Home` tab (Continue watching's add-to-video playlist sheet). The transcript test replays one
// script of video playlist actions on the Videos tab and pins every value it leaves (callbacks, queue,
// library).

import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart' show HomeMediaCard;
import 'package:dovo_features/src/library/library_widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:material_ui/material_ui.dart' hide RepeatMode;
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';
import '../../home_shell/home_shell_support.dart' show homeShellSurfaces;
import 'video_playlists_support.dart';
import '../../../tooltip_finder.dart';

Future<void> _enterName(WidgetTester tester, String name, String confirm) async {
  await tester.enterText(find.byType(EditableText), name);
  await pumpFrames(tester);
  await tester.tap(find.widgetWithText(DovoButton, confirm));
  await pumpFrames(tester);
}

/// Everything a video playlist action can change: callbacks, the queue and the stored video playlists.
List<Object?> _snapshot(WidgetTester tester, LibraryTestEnv env, VideoPlaylistCalls calls) {
  final queue = queueOf(tester);
  return [
    calls.playerOpens,
    List.of(calls.opened),
    // Shuffle order is random: compare the original order, the set and the current item's slot.
    queue.isShuffled ? List.of(queue.unShuffledItems) : List.of(queue.items),
    queue.items.toSet(),
    queue.isShuffled,
    queue.currentIndex,
    {for (final name in env.library.getSavedVideoPlaylistNames()) name: env.library.getVideoPlaylist(name)},
  ];
}

/// One script of Video playlists-section actions; returns what each step left behind.
Future<List<Object?>> _runScript(WidgetTester tester, Directory tree, VideoPlaylistsHost host) async {
  final calls = VideoPlaylistCalls();
  final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls);
  final log = <Object?>[];
  void record(String step) => log.add([step, ..._snapshot(tester, env, calls)]);

  // Tap a row: opens the video playlist route.
  await scrollToInHost(tester, host, inHost(host, find.text('Road Trip')));
  await tester.tap(inHost(host, find.text('Road Trip')));
  await pumpFrames(tester);
  record('open row');

  // Row menu: Play and Shuffle.
  await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Play');
  record('play');
  await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Shuffle');
  record('shuffle');

  // New video playlist (its row): create and open.
  await scrollToInHost(tester, host, videoPlaylistsNew(host));
  await tester.tap(videoPlaylistsNew(host));
  await pumpFrames(tester);
  await _enterName(tester, 'Favourites', 'Create');
  record('new');

  // Rename and Delete through the row menu.
  await waitOutToasts(tester);
  await videoPlaylistMenuAction(tester, host, 'Single', 'Rename');
  await _enterName(tester, 'Solo', 'Rename');
  record('rename');
  await waitOutToasts(tester);
  await videoPlaylistMenuAction(tester, host, 'Empty', 'Delete');
  await tester.tap(find.widgetWithText(DovoButton, 'Delete'));
  await pumpFrames(tester);
  record('delete');

  // The rows left, in order, with their subtitles.
  log.add(['rows', for (final (title, subtitle) in videoPlaylistItems(tester, host)) '$title · $subtitle']);

  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
  return log;
}

void main() {
  late Directory tree;
  late List<MediaRef> trip;

  setUpAll(() {
    tree = createVideoPlaylistTree();
    trip = roadTripRefs(tree);
  });
  tearDownAll(() => tree.deleteSync(recursive: true));

  testWidgets('one script of Video Playlist actions on the Videos tab', (tester) async {
    final log = await _runScript(tester, tree, VideoPlaylistsHost.videosTab);
    List<Object?> step(String name) => log.cast<List<Object?>>().firstWhere((e) => e.first == name);
    expect(step('open row').sublist(1, 3), [0, ['Road Trip']]);
    expect(step('play').sublist(1, 7), [1, ['Road Trip'], trip, trip.toSet(), false, 0]);
    expect(step('shuffle').sublist(1, 7), [2, ['Road Trip'], trip, trip.toSet(), true, 0]);
    expect(step('new')[2], ['Road Trip', 'Favourites']);
    final library = step('delete')[7]! as Map<String, List<MediaRef>>;
    expect(library.keys, ['Road Trip', longVideoPlaylistName, 'Solo', 'Favourites']);
    expect(library['Solo'], [soloRef(tree)]);
    expect(library['Favourites'], isEmpty);
    expect(step('rows'), [
      'rows',
      'Road Trip · 4 videos',
      '$longVideoPlaylistName · 4 videos',
      'Solo · 1 video',
      'Favourites · No videos yet',
    ]);
  });

  group('overflow matrix 280-1280 px x 0.85-1.35', () {
    for (final surface in homeShellSurfaces) {
      testWidgets('Videos tab Video Playlists and Video Playlist screen at $surface', (tester) async {
        var env = await pumpVideoPlaylistsHome(tester, host: VideoPlaylistsHost.videosTab, tree: tree, surface: surface);
        await scrollToInHost(tester, VideoPlaylistsHost.videosTab, inHost(VideoPlaylistsHost.videosTab, find.text('Empty')));
        expect(tester.takeException(), isNull);
        await finishHome(tester, env);
        env = await pumpVideoPlaylistScreen(tester, tree: tree, surface: surface, name: longVideoPlaylistName);
        await tester.drag(find.byType(Scrollable).first, const Offset(0, -2000));
        await pumpFrames(tester, count: 2);
        expect(tester.takeException(), isNull);
        await finishHome(tester, env);
      });
    }
  });

  for (final host in VideoPlaylistsHost.withSection) {
    group(host.label, () {
      testWidgets('P-4: rows in creation order with counts; empty and single disable Play/Shuffle', (tester) async {
        final calls = VideoPlaylistCalls();
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls);
        final rows = videoPlaylistItems(tester, host);
        expect([for (final r in rows) r.$1], ['Road Trip', longVideoPlaylistName, 'Single', 'Empty']);
        expect([for (final r in rows) r.$2], ['4 videos', '4 videos', '1 video', 'No videos yet']);

        // Empty: Play and Shuffle are disabled; Single: Shuffle is disabled.
        await videoPlaylistMenuAction(tester, host, 'Empty', 'Play');
        await tester.tapAt(Offset.zero);
        await pumpFrames(tester);
        await videoPlaylistMenuAction(tester, host, 'Single', 'Shuffle');
        await tester.tapAt(Offset.zero);
        await pumpFrames(tester);
        expect(calls.playerOpens, 0);
        expect(queueOf(tester).items, isEmpty);
        expect(tester.takeException(), isNull);
        await finishHome(tester, env);
      });

      testWidgets('P-4: New validates live, creates and opens the Video Playlist', (tester) async {
        final calls = VideoPlaylistCalls();
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls);
        await scrollToInHost(tester, host, videoPlaylistsNew(host));
        await tester.tap(videoPlaylistsNew(host));
        await pumpFrames(tester);
        expect(find.text('New Video Playlist'), findsNWidgets(2), reason: 'the row and the prompt');
        await tester.enterText(find.byType(EditableText), 'road trip');
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(DovoButton, 'Create'));
        await pumpFrames(tester);
        expect(find.text('That name is already used by another Video Playlist.'), findsOneWidget);
        await _enterName(tester, 'Anime', 'Create');
        expect(calls.opened, ['Anime']);
        expect(env.library.getSavedVideoPlaylistNames().last, 'Anime');
        expect(inHost(host, find.text('Anime')), findsOneWidget);
        await finishHome(tester, env);
      });

      testWidgets('P-4: with no Video Playlists the New Video Playlist row creates the first one', (tester) async {
        final calls = VideoPlaylistCalls();
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls, seed: false);
        // Without video playlists the list is its New video playlist row alone.
        expect(videoPlaylistItems(tester, host), isEmpty);
        await tester.tap(videoPlaylistsNew(host));
        await pumpFrames(tester);
        await _enterName(tester, 'First', 'Create');
        expect(calls.opened, ['First']);
        expect(env.library.getSavedVideoPlaylistNames(), ['First']);
        expect(inHost(host, find.text('First')), findsOneWidget);
        await finishHome(tester, env);
      });

      testWidgets('P-4: Rename keeps the videos and reports the new name', (tester) async {
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree);
        await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Rename');
        expect(find.text('Rename Video Playlist'), findsOneWidget);
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'Road Trip');
        await _enterName(tester, 'Coast Trip', 'Rename');
        expect(env.library.getSavedVideoPlaylistNames().first, 'Coast Trip');
        expect(env.library.getVideoPlaylist('Coast Trip'), trip);
        expect(inHost(host, find.text('Road Trip')), findsNothing);
        await finishHome(tester, env);
      });

      testWidgets('P-4: Delete asks first, Cancel keeps it, and the videos stay on disk', (tester) async {
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree);
        await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Delete');
        expect(find.text('"Road Trip" will be deleted. The videos stay on disk.'), findsOneWidget);
        await tester.tap(find.widgetWithText(DovoButton, 'Cancel'));
        await pumpFrames(tester);
        expect(env.library.getSavedVideoPlaylistNames(), contains('Road Trip'));
        await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Delete');
        await tester.tap(find.widgetWithText(DovoButton, 'Delete'));
        await pumpFrames(tester);
        expect(env.library.getSavedVideoPlaylistNames(), isNot(contains('Road Trip')));
        for (final media in trip) {
          expect(File(media.pathOrUri).existsSync(), isTrue, reason: media.pathOrUri);
        }
        await finishHome(tester, env);
      });

      testWidgets('P-4/P-6: Play queues the Video Playlist in order; Shuffle keeps the order to restore', (tester) async {
        final calls = VideoPlaylistCalls();
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls);
        await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Play');
        expect(calls.playerOpens, 1);
        expect(queueOf(tester).items, trip);
        expect(queueOf(tester).currentItem, trip.first);

        await videoPlaylistMenuAction(tester, host, 'Road Trip', 'Shuffle');
        final shuffled = queueOf(tester);
        expect(calls.playerOpens, 2);
        expect(shuffled.isShuffled, isTrue);
        expect(shuffled.currentIndex, 0);
        expect(shuffled.items.toSet(), trip.toSet());
        expect(shuffled.unShuffledItems, trip);
        final current = shuffled.currentItem!;
        queueControllerOf(tester).setShuffle(false);
        await pumpFrames(tester);
        expect(queueOf(tester).items, trip);
        expect(queueOf(tester).currentItem, current);
        await finishHome(tester, env);
      });
    });
  }

  // The add-to-video playlist sheet is reached from the Continue watching card menu in the Home tab.
  for (final host in const [VideoPlaylistsHost.homeTab]) {
    group(host.label, () {
      Future<void> openSheet(WidgetTester tester) async {
        final menu = inHost(
          host,
          find.descendant(
            of: find.ancestor(of: find.text('Day 1 - Leaving Town.mp4'), matching: find.byType(HomeMediaCard)).first,
            matching: find.tooltip('More'),
          ),
        );
        await tester.ensureVisible(menu);
        await tester.pump();
        await tester.tap(menu);
        await pumpFrames(tester);
        await tester.tap(find.text('Add to Video Playlist…'));
        await pumpFrames(tester);
      }

      testWidgets('P-4: the add-to-Video Playlist sheet lists every Video Playlist, adds once, reports duplicates', (tester) async {
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree);
        await openSheet(tester);
        expect(find.text('Add to Video Playlist'), findsOneWidget);
        expect(find.text('New Video Playlist…'), findsOneWidget);
        for (final name in ['Road Trip', longVideoPlaylistName, 'Single', 'Empty']) {
          expect(find.text(name), findsWidgets, reason: name);
        }
        await tester.tap(find.text('Empty').last);
        await pumpFrames(tester);
        expect(env.library.getVideoPlaylist('Empty'), [trip.first]);
        expect(find.text('Added to Empty'), findsOneWidget);
        expect(find.text('New Video Playlist…'), findsNothing);
        await waitOutToasts(tester);

        await openSheet(tester);
        await tester.tap(find.text('Road Trip').last);
        await pumpFrames(tester);
        expect(env.library.getVideoPlaylist('Road Trip'), trip);
        expect(find.text('Already in Road Trip'), findsOneWidget);
        await finishHome(tester, env);
      });

      testWidgets('P-4: New Video Playlist… in the sheet creates the Video Playlist and adds the video', (tester) async {
        final calls = VideoPlaylistCalls();
        final env = await pumpVideoPlaylistsHome(tester, host: host, tree: tree, calls: calls);
        await openSheet(tester);
        await tester.tap(find.text('New Video Playlist…'));
        await pumpFrames(tester);
        await _enterName(tester, 'Later', 'Create');
        expect(env.library.getVideoPlaylist('Later'), [trip.first]);
        expect(find.text('Added to Later'), findsOneWidget);
        // The sheet adds and closes; it never navigates to the new video playlist.
        expect(calls.opened, isEmpty);
        expect(find.text('New Video Playlist…'), findsNothing);
        await finishHome(tester, env);
      });
    });
  }

  group('Video Playlist screen', () {
    List<String> titles(WidgetTester tester) => [
          for (final row in tester.widgetList<DovoLibraryRow>(find.byType(DovoLibraryRow))) row.title,
        ];

    testWidgets('P-4: Play and Shuffle queue the Video Playlist; Play from here starts at the row', (tester) async {
      final calls = VideoPlaylistCalls();
      final env = await pumpVideoPlaylistScreen(tester, tree: tree, calls: calls);
      expect(find.text('Video Playlist · 4 videos'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Play'));
      await pumpFrames(tester);
      expect(calls.playerOpens, 1);
      expect(queueOf(tester).items, trip);
      expect(queueOf(tester).currentIndex, 0);

      await tester.tap(find.widgetWithText(DovoButton, 'Shuffle'));
      await pumpFrames(tester);
      expect(calls.playerOpens, 2);
      expect(queueOf(tester).isShuffled, isTrue);
      expect(queueOf(tester).items.toSet(), trip.toSet());
      expect(queueOf(tester).unShuffledItems, trip);

      await tester.tap(find.tooltip('More').at(2));
      await pumpFrames(tester);
      await tester.tap(find.text('Play from here'));
      await pumpFrames(tester);
      expect(calls.playerOpens, 3);
      expect(queueOf(tester).items, trip);
      expect(queueOf(tester).currentItem, trip[2]);
      expect(queueOf(tester).isShuffled, isFalse);
      await finishHome(tester, env);
    });

    testWidgets('P-4: missing entries are skipped by Play and refused with a toast', (tester) async {
      final calls = VideoPlaylistCalls();
      final env = await pumpVideoPlaylistScreen(tester, tree: tree, calls: calls, name: longVideoPlaylistName);
      await tester.tap(find.widgetWithText(DovoButton, 'Play'));
      await pumpFrames(tester);
      expect(queueOf(tester).items, trip.take(3).toList());
      await tester.scrollUntilVisible(find.text('Missing Movie.mp4'), 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(find.text('Missing Movie.mp4'));
      await pumpFrames(tester);
      expect(find.textContaining("isn't available anymore"), findsOneWidget);
      expect(calls.playerOpens, 1);
      await finishHome(tester, env);
    });

    testWidgets('P-4: hold and drag a row to reorder; the order is stored', (tester) async {
      final env = await pumpVideoPlaylistScreen(tester, tree: tree);
      expect(titles(tester), [for (final m in trip) m.title]);
      expect(find.byIcon(DovoIcons.dragHandle), findsNothing);
      final firstRow = find.byType(DovoLibraryRow).first;
      final rowHeight = tester.getSize(firstRow).height;
      final gesture = await tester.startGesture(tester.getCenter(firstRow));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      // Two rows down: the first row takes the third place (equal rows put 2.5 on a boundary).
      for (var i = 0; i < 8; i++) {
        await gesture.moveBy(Offset(0, rowHeight * 0.25));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await pumpFrames(tester, count: 8);
      final moved = [trip[1], trip[2], trip[0], trip[3]];
      expect(env.library.getVideoPlaylist('Road Trip'), moved);
      expect(titles(tester), [for (final m in moved) m.title]);
      expect(tester.takeException(), isNull);
      await finishHome(tester, env);
    });

    testWidgets('P-4: Remove from Video Playlist, rename and delete from the options menu', (tester) async {
      final calls = VideoPlaylistCalls();
      final env = await pumpVideoPlaylistScreen(tester, tree: tree, calls: calls);
      await tester.tap(find.tooltip('More').at(1));
      await pumpFrames(tester);
      await tester.tap(find.text('Remove from Video Playlist'));
      await pumpFrames(tester);
      expect(env.library.getVideoPlaylist('Road Trip'), [trip[0], trip[2], trip[3]]);
      expect(find.text('Video Playlist · 3 videos'), findsOneWidget);

      await tester.tap(find.tooltip('Video Playlist options'));
      await pumpFrames(tester);
      await tester.tap(find.text('Rename'));
      await pumpFrames(tester);
      await _enterName(tester, 'Coast', 'Rename');
      expect(calls.renamed, ['Coast']);
      expect(find.text('Coast'), findsOneWidget);
      expect(env.library.getVideoPlaylist('Coast'), [trip[0], trip[2], trip[3]]);

      await tester.tap(find.tooltip('Video Playlist options'));
      await pumpFrames(tester);
      await tester.tap(find.text('Delete Video Playlist'));
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(DovoButton, 'Delete'));
      await pumpFrames(tester);
      expect(calls.backs, 1);
      expect(env.library.getSavedVideoPlaylistNames(), isNot(contains('Coast')));
      await finishHome(tester, env);
    });

    testWidgets('P-4: an empty Video Playlist offers Add videos and Add link; a link is added', (tester) async {
      final env = await pumpVideoPlaylistScreen(tester, tree: tree, name: 'Empty');
      expect(find.text('This Video Playlist is empty'), findsOneWidget);
      expect(find.widgetWithText(DovoButton, 'Add videos'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Add link'));
      await pumpFrames(tester);
      const link = 'https://streaming.example.com/live/channel/master.m3u8';
      await tester.enterText(find.byType(EditableText), link);
      await tester.tap(find.widgetWithText(DovoButton, 'Add'));
      await pumpFrames(tester);
      expect(env.library.getVideoPlaylist('Empty'), [MediaUrl.tryParse(link)!]);
      expect(find.text('Video Playlist · 1 video'), findsOneWidget);
      await finishHome(tester, env);
    });

    testWidgets('P-6: auto-advance and repeat Off / All / One over a played Video Playlist', (tester) async {
      final env = await pumpVideoPlaylistScreen(tester, tree: tree);
      final queue = queueControllerOf(tester);
      // The current file plays to its end (a playing snapshot, then ended, as mpv reports it).
      Future<void> end() async {
        env.engine.emitMockSnapshot(const PlayerSnapshot(
          status: PlaybackStatus.playing,
          position: Duration(minutes: 9),
          duration: Duration(minutes: 10),
        ));
        await pumpFrames(tester, count: 1);
        env.engine.emitMockSnapshot(const PlayerSnapshot(
          status: PlaybackStatus.ended,
          position: Duration(minutes: 10),
          duration: Duration(minutes: 10),
        ));
        await pumpFrames(tester, count: 2);
      }

      await tester.tap(find.tooltip('More').at(2));
      await pumpFrames(tester);
      await tester.tap(find.text('Play from here'));
      await pumpFrames(tester);
      expect(queueOf(tester).currentItem, trip[2]);
      expect(queueOf(tester).repeatMode, RepeatMode.off);

      // Off: next-up auto-advance, then stop at the end.
      await end();
      expect(queueOf(tester).currentItem, trip[3]);
      expect(queueOf(tester).hasNext, isFalse);
      await end();
      expect(queueOf(tester).currentItem, trip[3]);

      // The repeat button cycles Off → All → One → Off.
      queue.cycleRepeatMode();
      expect(queueOf(tester).repeatMode, RepeatMode.all);
      await end();
      expect(queueOf(tester).currentItem, trip[0]);

      queue.cycleRepeatMode();
      expect(queueOf(tester).repeatMode, RepeatMode.one);
      await end();
      expect(queueOf(tester).currentItem, trip[0]);
      expect(env.engine.currentSnapshot.status, PlaybackStatus.playing);
      expect(env.engine.currentSnapshot.position, Duration.zero);
      // A user Next still moves on under repeat one.
      await queue.next();
      await pumpFrames(tester, count: 2);
      expect(queueOf(tester).currentItem, trip[1]);

      queue.cycleRepeatMode();
      expect(queueOf(tester).repeatMode, RepeatMode.off);
      await finishHome(tester, env);
    });

    testWidgets('P-6: queue reorder and Play next keep the current item; shuffle off restores', (tester) async {
      final env = await pumpVideoPlaylistScreen(tester, tree: tree);
      final queue = queueControllerOf(tester);
      await tester.tap(find.widgetWithText(DovoButton, 'Play'));
      await pumpFrames(tester);
      await queue.move(3, 0);
      expect(queueOf(tester).items, [trip[3], trip[0], trip[1], trip[2]]);
      expect(queueOf(tester).currentItem, trip[0]);
      await queue.playNext(soloRef(tree));
      expect(queueOf(tester).nextItem, soloRef(tree));

      queue.setShuffle(true);
      expect(queueOf(tester).currentItem, trip[0]);
      expect(queueOf(tester).currentIndex, 0);
      await queue.addToQueue([missingRef]);
      queue.setShuffle(false);
      expect(queueOf(tester).items, [trip[3], trip[0], soloRef(tree), trip[1], trip[2], missingRef]);
      expect(queueOf(tester).currentItem, trip[0]);
      await finishHome(tester, env);
    });
  });
}
