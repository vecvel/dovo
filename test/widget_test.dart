import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo/app.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_test_utils.dart';
import 'tooltip_finder.dart';

Future<FakePlaybackEngine> _pumpApp(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final engine = FakePlaybackEngine();
  await engine.initialize();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
        libraryRepositoryProvider.overrideWithValue(LibraryRepository(prefs, storage: LibraryStorage(isMobile: false))),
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
  testWidgets('Home is the start screen with open actions and library sections', (tester) async {
    final engine = await _pumpApp(tester);

    expect(find.byType(DovoHomeScreen), findsOneWidget);
    expect(find.text('Open file'), findsOneWidget);
    expect(find.text('Open folder'), findsOneWidget);
    expect(find.text('Open link'), findsOneWidget);
    // An empty library shows one empty state (DESIGN_SYSTEM §10.3): the empty Video playlists and Folders
    // sections are hidden, and Add folder sits in the top bar's Import (+) menu (New video playlist sits
    // there on the Videos tab).
    expect(find.byKey(const ValueKey('home-empty-state')), findsOneWidget);
    expect(find.text('Video Playlists'), findsNothing);
    expect(find.text('Folders'), findsNothing);
    expect(find.text('Continue watching'), findsNothing);
    await tester.tap(find.tooltip(HomeChromeLabels.import));
    await pumpFrames(tester);
    expect(find.text('New Video Playlist'), findsNothing);
    expect(find.text('Add folder'), findsOneWidget);
    await tester.tapAt(Offset.zero);
    await pumpFrames(tester);
    expect(tester.takeException(), isNull);

    await _tearDown(tester, engine);
  });

  testWidgets('Open link validates, plays through the engine and opens the player', (tester) async {
    const url = 'https://example.com/videos/big_buck_bunny.mp4';
    final engine = await _pumpApp(tester);

    await tester.tap(find.text('Open link'));
    await pumpFrames(tester);
    // The link dialog's field (the Home's search field sits below the dialog).
    final field = find.descendant(
      of: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_DovoOpenLinkDialog'),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, 'not a url');
    await tester.tap(find.widgetWithText(DovoButton, 'Open'));
    await pumpFrames(tester);
    final error = MediaUrl.linkValidationError('not a url')!;
    expect(find.text(error), findsOneWidget);
    expect(find.byType(DovoPlayerScreen), findsNothing);

    await tester.enterText(field, url);
    await pumpFrames(tester);
    expect(find.text(error), findsNothing, reason: 'the error re-checks live after the first submit');
    await tester.tap(find.widgetWithText(DovoButton, 'Open'));
    await pumpFrames(tester);

    expect(find.byType(DovoPlayerScreen), findsOneWidget);
    expect(engine.currentSnapshot.status, PlaybackStatus.playing);
    final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
    expect(container.read(playerControllerProvider).currentMediaRef?.pathOrUri, url);
    expect(container.read(queueControllerProvider).items.single.isRemote, isTrue);

    GoRouter.of(tester.element(find.byType(DovoPlayerScreen))).pop();
    await pumpFrames(tester, count: 30);

    expect(find.byType(DovoPlayerScreen), findsNothing);
    expect(find.text('Now playing'), findsOneWidget);
    expect(find.text('Continue watching'), findsOneWidget);
    expect(find.text('big_buck_bunny.mp4'), findsNWidgets(2));
    expect(find.text('example.com'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Tapping Clear dismisses the Now Playing banner
    final clearBtn = find.tooltip('Clear');
    expect(clearBtn, findsOneWidget);
    await tester.tap(clearBtn);
    await pumpFrames(tester, count: 5);
    expect(find.text('Now playing'), findsNothing);
    expect(tester.takeException(), isNull);

    await _tearDown(tester, engine);
  });
}
