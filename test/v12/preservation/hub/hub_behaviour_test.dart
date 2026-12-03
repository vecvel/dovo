// OWNER: HOM-06
//
// BUILD_PLAN HOM-06 (FILES_MEDIA_HOME_PLAN P-1, P-2, P-3, P-7; ARCH v1.2 V2-32): the Now Playing
// card, Continue watching and the quick actions in the `Home` tab behave as in 1.1. Since the
// Cinema B Home (DESIGN_SYSTEM §10) Continue watching is a row of media cards and the quick
// actions are the Import (+) menu's first rows (the buttons of the empty Home's one empty state).
// The callback test replays one script of hub actions and pins the transcript (every callback
// receives the same MediaRef as in 1.1).

import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/src/library/library_format.dart';
import 'package:dovo_features/dovo_features.dart'
    show DovoProgressRing, HomeDestination, HomeMediaCard, homeDestinationScreenKey;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../library_test_utils.dart';
import '../../../tooltip_finder.dart';
import 'hub_support.dart';

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 300, scrollable: hubScrollable);
  await tester.pump();
}

Future<void> _menu(WidgetTester tester, int row, String item) async {
  // Continue watching is a sideways row of cards: bring the card's menu into view first.
  await tester.ensureVisible(recentMenu(row));
  await tester.pump();
  await tester.tap(recentMenu(row));
  await pumpFrames(tester);
  await tester.tap(find.text(item));
  await pumpFrames(tester);
}

Future<void> _openLink(WidgetTester tester, String link) async {
  await tapQuickAction(tester, 'Open link');
  await tester.enterText(find.byType(EditableText), link);
  await tester.tap(find.widgetWithText(DovoButton, 'Open'));
  await pumpFrames(tester);
}

/// One script of hub actions; returns what reached the callbacks, the player and the library.
Future<List<Object?>> _runScript(WidgetTester tester, Directory tree) async {
  final calls = HubCalls();
  final env = await pumpHub(tester, tree: tree, calls: calls);
  final log = <Object?>[];
  void record(String step) => log.add([step, calls.playerOpens, List.of(hubQueue(tester)), List.of(calls.folders)]);

  // P-2: tap a card, then the card menu's Play.
  await tester.ensureVisible(find.textContaining('Show.S01E02'));
  await tester.pump();
  await tester.tap(find.textContaining('Show.S01E02'));
  await pumpFrames(tester);
  record('tap row');
  await _menu(tester, 2, 'Play');
  record('menu play');

  // P-1: the card returns to the player.
  await tester.tap(nowPlayingCard);
  await pumpFrames(tester);
  record('now playing');

  // P-2: Add to video playlist… and Remove from history.
  await _menu(tester, 3, 'Add to Video Playlist…');
  await tester.tap(find.text('Empty').last);
  await pumpFrames(tester);
  await tester.pump(const Duration(seconds: 3));
  log.add(['Video Playlist Empty', env.library.getVideoPlaylist('Empty')]);
  await _menu(tester, 4, 'Remove from history');
  log.add(['history', env.library.getRecentlyPlayed()]);

  // P-3 / P-7: every protocol of the link dialog.
  for (final link in hubProtocolLinks) {
    await _openLink(tester, link);
    record('link $link');
  }

  // P-3: Open file.
  final picked = joinPath([tree.path, 'Season 1', 'Show.S01E08.$longTitle.mkv']);
  fakeFileSelector(files: [picked]);
  await tapQuickAction(tester, 'Open file');
  record('open file');
  log.add(['folders', env.library.getFolders().map((f) => f.path).toList()]);

  // P-2: Clear history via Continue watching screen.
  await _scrollTo(tester, find.byKey(const ValueKey('home-continue-watching-see-all')));
  await tester.tap(find.byKey(const ValueKey('home-continue-watching-see-all')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Clear all').last);
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(DovoButton, 'Clear').last);
  await tester.pumpAndSettle();
  await tester.tap(find.tooltip('Back'));
  await tester.pumpAndSettle();
  log.add(['cleared', env.library.getRecentlyPlayed(), find.text('Continue watching').evaluate().length]);

  expect(tester.takeException(), isNull);
  await finishHome(tester, env);
  return log;
}

void main() {
  late Directory tree;
  late List<MediaRef> history;

  setUpAll(() {
    tree = createHubTree();
    history = hubHistory(tree);
  });
  tearDownAll(() => tree.deleteSync(recursive: true));

  testWidgets('every callback receives the same MediaRef as in 1.1', (tester) async {
    final off = await _runScript(tester, tree);
    List<Object?> step(String name) => off.cast<List<Object?>>().firstWhere((e) => e.first == name);
    expect(step('tap row'), ['tap row', 1, [history[1]], <String>[]]);
    expect(step('menu play'), ['menu play', 2, [history[2]], <String>[]]);
    expect(step('now playing'), ['now playing', 3, [history[2]], <String>[]]);
    for (final link in hubProtocolLinks) {
      expect(step('link $link')[2], [MediaUrl.tryParse(link)!], reason: link);
    }
    expect(step('open file')[2], [history[7]]);
    expect(step('Video Playlist Empty')[1], [history[3]]);
    expect(step('history')[1], isNot(contains(history[4])));
    expect(step('history')[1], hasLength(9));
    expect(step('folders')[1], <String>[]);
    expect(step('cleared'), ['cleared', <MediaRef>[], 0]);
  });

  group('the Home tab', () {
    testWidgets('P-1: Now Playing shows the current media and a tap returns to the player', (tester) async {
      final calls = HubCalls();
      final env = await pumpHub(tester, tree: tree, calls: calls, seed: false);
      expect(find.text('Now playing'), findsNothing);
      await startPlaying(tester, hubStream);
      expect(find.text('Now playing'), findsOneWidget);
      expect(find.descendant(of: nowPlayingCard, matching: find.text(hubStream.title)), findsOneWidget);
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel(RegExp('^${RegExp.escape('Now playing: ${hubStream.title}. Open player')}')), findsOneWidget);
      semantics.dispose();
      await tester.tap(nowPlayingCard);
      await pumpFrames(tester);
      expect(calls.playerOpens, 1);
      expect(hubQueue(tester), [hubStream]);
      await finishHome(tester, env);
    });

    testWidgets('P-2: progress rings on 3-dots, resume points and episode badges', (tester) async {
      final env = await pumpHub(tester, tree: tree);
      final cards = find.descendant(of: continueWatchingRows, matching: find.byType(HomeMediaCard));
      final rows = tester.widgetList<HomeMediaCard>(cards).toList();
      final rings = tester
          .widgetList<DovoProgressRing>(find.descendant(of: cards, matching: find.byType(DovoProgressRing)))
          .toList();
      expect(rows, hasLength(6));
      expect(rings, hasLength(6));
      expect([for (final r in rows) r.badge], ['S01E01', 'S01E02', 'S01E03', 'S01E04', 'S01E05', 'S01E06']);
      for (var i = 0; i < 4; i++) {
        final position = Duration(minutes: 5 + i * 7);
        expect(rings[i].progress, closeTo(position.inSeconds / (52 * 60), 1e-9), reason: 'row $i');
        expect(rows[i].subtitle, '${formatShortDuration(const Duration(minutes: 52) - position)} left');
        expect(rows[i].duration, '52:00', reason: 'row $i');
      }
      expect(rings[4].progress ?? 0, 0);
      await finishHome(tester, env);
    });

    testWidgets('P-2: See all opens Continue watching screen with all entries and Back returns to Home', (tester) async {
      final env = await pumpHub(tester, tree: tree);
      Iterable<Element> rows() =>
          find.descendant(of: continueWatchingRows, matching: find.byType(HomeMediaCard)).evaluate();
      expect(find.textContaining('Show all'), findsNothing);
      expect(rows(), hasLength(6));
      await tester.tap(find.byKey(const ValueKey('home-continue-watching-see-all')));
      await tester.pumpAndSettle();
      final screen = find.byKey(homeDestinationScreenKey(HomeDestination.continueWatching));
      expect(screen, findsOneWidget);
      final screenScroll = find.descendant(of: screen, matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.textContaining('Missing Movie'), 300, scrollable: screenScroll);
      expect(find.textContaining('Missing Movie'), findsOneWidget);
      await tester.drag(screenScroll, const Offset(0, 800));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: screen, matching: find.tooltip('Back')));
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      expect(rows(), hasLength(6));
      await finishHome(tester, env);
    });

    testWidgets('P-2: the item menu lists Play, Add to Video Playlist…, Remove from history', (tester) async {
      final env = await pumpHub(tester, tree: tree);
      await tester.ensureVisible(recentMenu(0));
      await tester.pump();
      await tester.tap(recentMenu(0));
      await pumpFrames(tester);
      for (final item in ['Play', 'Add to Video Playlist…', 'Remove from history']) {
        expect(find.text(item), findsOneWidget, reason: item);
      }
      await tester.tap(find.text('Remove from history'));
      await pumpFrames(tester);
      expect(env.library.getRecentlyPlayed(), isNot(contains(history[0])));
      expect(env.session.getResumeInfo(history[0].id), isNotNull);
      expect(find.byKey(const ValueKey('home-continue-watching-see-all')), findsOneWidget);
      await finishHome(tester, env);
    });

    testWidgets('P-2: Clear all asks first; Cancel keeps the history, Clear empties it', (tester) async {
      final env = await pumpHub(tester, tree: tree);
      await tester.tap(find.byKey(const ValueKey('home-continue-watching-see-all')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear all').last);
      await tester.pumpAndSettle();
      expect(find.text('Clear Continue watching'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(env.library.getRecentlyPlayed(), hasLength(10));
      await tester.tap(find.byKey(const ValueKey('continue-watching-top-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear all').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(DovoButton, 'Clear').last);
      await tester.pumpAndSettle();
      expect(env.library.getRecentlyPlayed(), isEmpty);
      expect(env.session.getResumeInfo(history[0].id), isNotNull);
      await tester.tap(find.tooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Continue watching'), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('P-2: a missing file shows a toast instead of playing', (tester) async {
      final calls = HubCalls();
      final env = await pumpHub(tester, tree: tree, calls: calls);
      await tester.tap(find.byKey(const ValueKey('home-continue-watching-see-all')));
      await pumpFrames(tester);
      final screen = find.byKey(homeDestinationScreenKey(HomeDestination.continueWatching));
      final screenScroll = find.descendant(of: screen, matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.textContaining('Missing Movie'), 300, scrollable: screenScroll);
      await tester.tap(find.textContaining('Missing Movie'));
      await pumpFrames(tester);
      expect(find.textContaining("isn't available anymore"), findsOneWidget);
      expect(calls.playerOpens, 0);
      expect(hubQueue(tester), isEmpty);
      await finishHome(tester, env);
    });

    testWidgets('P-3: the quick actions keep order: Import menu rows, empty-state buttons', (tester) async {
      var env = await pumpHub(tester, tree: tree);
      // With content the quick actions are the first rows of the top bar's Import (+) menu.
      expect(quickActions, findsNothing);
      await tester.tap(importButton);
      await pumpFrames(tester);
      final ys = [for (final label in ['Open file', 'Open link']) tester.getCenter(find.text(label)).dy];
      expect(ys[0], lessThan(ys[1]));
      expect(find.text('Open folder'), findsNothing);
      // Add folder follows; New video playlist is on the Videos tab's menu (owner 2026-11-27).
      expect(find.text('Add folder'), findsOneWidget);
      expect(find.text('New Video Playlist'), findsNothing);
      await tester.tapAt(Offset.zero);
      await pumpFrames(tester);
      await finishHome(tester, env);

      // An empty Home shows them as one empty state's buttons, in the same order.
      env = await pumpHub(tester, tree: tree, seed: false);
      expect(homeEmptyState, findsOneWidget);
      expect(find.text('Open folder'), findsNothing);
      // In reading order: side by side when they fit, else stacked.
      final at = [
        for (final label in ['Open file', 'Open link'])
          tester.getCenter(find.descendant(of: quickActions, matching: find.text(label))),
      ];
      for (var i = 1; i < at.length; i++) {
        final before = at[i - 1].dy < at[i].dy || (at[i - 1].dy == at[i].dy && at[i - 1].dx < at[i].dx);
        expect(before, isTrue, reason: 'quick action $i is out of order');
      }
      // Empty sections are hidden (the tab strip's Video playlists pill is not a section).
      expect(find.byKey(const ValueKey('home-continue-watching')), findsNothing);
      expect(find.byKey(const ValueKey('home-video-playlists')), findsNothing);
      await finishHome(tester, env);
    });

    testWidgets('P-3: a cancelled Open file does nothing', (tester) async {
      final calls = HubCalls();
      final env = await pumpHub(tester, tree: tree, calls: calls);
      fakeFileSelector();
      await tapQuickAction(tester, 'Open file');
      expect(calls.playerOpens, 0);
      expect(calls.folders, isEmpty);
      expect(hubQueue(tester), isEmpty);
      await finishHome(tester, env);
    });

    testWidgets('P-7: the link dialog opens every protocol and rejects unsupported ones', (tester) async {
      final calls = HubCalls();
      final env = await pumpHub(tester, tree: tree, calls: calls);
      for (final link in hubProtocolLinks) {
        await _openLink(tester, link);
        expect(hubQueue(tester), [MediaUrl.tryParse(link)!], reason: link);
      }
      expect(calls.playerOpens, hubProtocolLinks.length);

      await tapQuickAction(tester, 'Open link');
      await tester.enterText(find.byType(EditableText), 'ftp://files.example.com/movie.mp4');
      await tester.tap(find.widgetWithText(DovoButton, 'Open'));
      await pumpFrames(tester);
      expect(find.text(MediaUrl.linkValidationError('ftp://files.example.com/movie.mp4')!), findsOneWidget);
      expect(calls.playerOpens, hubProtocolLinks.length);
      await finishHome(tester, env);
    });
  });
}
