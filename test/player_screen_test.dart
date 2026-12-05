import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'tooltip_finder.dart';

const String _longTitle =
    'An Extraordinarily Long Episode Title That Keeps Going Well Past Any Reasonable Width '
    'S01E01 - The Beginning of Everything (Director\'s Cut, Remastered 4K HDR).mkv';

class _Surface {
  const _Surface(this.name, this.size, {this.padding = EdgeInsets.zero});

  final String name;
  final Size size;
  final EdgeInsets padding;
}

const List<_Surface> _touchSurfaces = [
  _Surface('280x560', Size(280, 560), padding: EdgeInsets.only(top: 20)),
  _Surface('320x568', Size(320, 568), padding: EdgeInsets.only(top: 20)),
  _Surface('375x667', Size(375, 667), padding: EdgeInsets.only(top: 20)),
  _Surface('402x874', Size(402, 874), padding: EdgeInsets.only(top: 62, bottom: 34)),
  _Surface('874x402 landscape', Size(874, 402), padding: EdgeInsets.fromLTRB(59, 0, 59, 21)),
  _Surface('1280x800', Size(1280, 800)),
];

const List<_Surface> _desktopSurfaces = [
  _Surface('desktop 1280x800', Size(1280, 800)),
  _Surface('desktop 600x400', Size(600, 400)),
  _Surface('desktop 480x320', Size(480, 320)),
];

class _Harness {
  _Harness(this.engine, this.libraryRepo, this.backCalls);

  final FakePlaybackEngine engine;
  final LibraryRepository libraryRepo;
  final List<int> backCalls;
}

Future<_Harness> _pumpPlayer(WidgetTester tester, _Surface surface, double textScale, {FakePlaybackEngine? engine}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final libraryRepo = LibraryRepository(prefs);
  engine ??= FakePlaybackEngine();
  await engine.initialize();
  final backCalls = <int>[];

  tester.view.physicalSize = surface.size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
        libraryRepositoryProvider.overrideWithValue(libraryRepo),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DovoTheme.darkTheme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            padding: surface.padding,
            viewPadding: surface.padding,
          ),
          child: child!,
        ),
        home: DovoPlayerScreen(onBack: () => backCalls.add(1)),
      ),
    ),
  );
  await _settle(tester);
  return _Harness(engine, libraryRepo, backCalls);
}

/// Advances time in small steps; never pumpAndSettle (the spinner animates forever).
Future<void> _settle(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(tester.takeException(), isNull);
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));

Rect _safeRect(_Surface surface) => Rect.fromLTRB(
      surface.padding.left,
      surface.padding.top,
      surface.size.width - surface.padding.right,
      surface.size.height - surface.padding.bottom,
    );

/// Where a bottom sheet may sit: inside the safe area at the top and sides, down to the screen's
/// bottom edge, because the home indicator's space scrolls inside the sheet (owner 2026-11-23).
Rect _sheetRect(_Surface surface) {
  final safe = _safeRect(surface);
  return Rect.fromLTRB(safe.left, safe.top, safe.right, surface.size.height);
}

void _expectWithin(WidgetTester tester, Finder finder, Rect bounds) {
  final rect = tester.getRect(finder);
  final inside = rect.left >= bounds.left - 0.5 &&
      rect.top >= bounds.top - 0.5 &&
      rect.right <= bounds.right + 0.5 &&
      rect.bottom <= bounds.bottom + 0.5;
  expect(inside, isTrue, reason: '$rect is not within $bounds');
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _settle(tester, frames: 3);
  await tester.tap(finder);
}

Finder _inPanel(Type panel, Finder matching) => find.descendant(of: find.byType(panel), matching: matching);

/// Product of every fade between [finder] and the root; 0 when an ancestor is offstage.
double _effectiveOpacity(WidgetTester tester, Finder finder) {
  var opacity = 1.0;
  tester.element(finder).visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is Opacity) opacity *= widget.opacity;
    if (widget is FadeTransition) opacity *= widget.opacity.value;
    if (widget is Offstage && widget.offstage) opacity = 0;
    if (widget is Visibility && !widget.visible) opacity = 0;
    return true;
  });
  return opacity;
}

/// What the controls sit on at global [y] when the video frame behind them is pure white.
Color _backdropOverWhite(WidgetTester tester, double y) {
  final scrim = find.descendant(
    of: find.byType(DovoControlsOverlay),
    matching: find.byWidgetPredicate(
      (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).gradient != null,
    ),
  );
  final rect = tester.getRect(scrim.first);
  final gradient = (tester.widget<DecoratedBox>(scrim.first).decoration as BoxDecoration).gradient! as LinearGradient;
  final t = ((y - rect.top) / rect.height).clamp(0.0, 1.0);
  final stops = gradient.stops!;
  var color = gradient.colors.last;
  for (var i = 0; i < stops.length - 1; i++) {
    if (t >= stops[i] && t <= stops[i + 1]) {
      final span = stops[i + 1] - stops[i];
      color = Color.lerp(gradient.colors[i], gradient.colors[i + 1], span == 0 ? 0 : (t - stops[i]) / span)!;
      break;
    }
  }
  return Color.alphaBlend(color, Colors.white);
}

double _worstContrast(WidgetTester tester, Color foreground, Rect rect) => [rect.top, rect.center.dy, rect.bottom]
    .map((y) => DovoColors.contrastRatio(foreground, _backdropOverWhite(tester, y)))
    .reduce((a, b) => a < b ? a : b);

PlayerSnapshot _endedSnapshot(Duration position) => PlayerSnapshot(
      status: PlaybackStatus.ended,
      position: position,
      duration: const Duration(minutes: 10),
    );

List<MediaRef> _queueItems(int count) => [
      for (var i = 0; i < count; i++)
        MediaRef(id: '/videos/$i.mkv', title: '${i + 1}. $_longTitle', pathOrUri: '/videos/$i.mkv'),
    ];

/// Many long tracks, hours-long duration, boosted volume and an off-list speed.
PlayerSnapshot _stressSnapshot() => const PlayerSnapshot(
      status: PlaybackStatus.paused,
      position: Duration(hours: 1, minutes: 2, seconds: 3),
      duration: Duration(hours: 2, minutes: 15),
      cacheEnd: Duration(hours: 1, minutes: 10),
      speed: 1.1,
      volume: 250,
      tracks: TrackSelection(
        audioTracks: [
          MediaTrack(id: '1', type: TrackType.audio, title: 'English 5.1 Dolby Digital Plus Atmos Commentary Track'),
          MediaTrack(id: '2', type: TrackType.audio, title: 'Japanese 2.0 Original Theatrical Mix'),
          MediaTrack(id: '3', type: TrackType.audio, language: 'fre'),
        ],
        subtitleTracks: [
          MediaTrack(id: '1', type: TrackType.subtitle, title: 'English SDH (Signs and Songs, Full Dialogue)'),
          MediaTrack(id: '2', type: TrackType.subtitle, title: 'Español Latinoamericano Forzados'),
        ],
        selectedAudioTrackId: '1',
        selectedSubtitleTrackId: '2',
      ),
      chapters: [
        Chapter(id: 1, title: 'Opening', start: Duration.zero, end: Duration(minutes: 30)),
        Chapter(id: 2, title: 'Middle', start: Duration(minutes: 30), end: Duration(hours: 2, minutes: 15)),
      ],
      abLoop: AbLoop(a: Duration(minutes: 10), b: Duration(minutes: 20)),
    );

/// Each optional bar control, and its stand-in in the ⋯ sheet: exactly one of the two shows.
final List<(String, Finder, Finder)> _barControls = [
  ('Next', find.tooltip('Next'), find.byKey(const ValueKey('player-sheet-next'))),
  ('Previous', find.tooltip('Previous'), find.byKey(const ValueKey('player-sheet-previous'))),
  ('Audio & Subtitles', find.tooltip('Audio & Subtitles'), find.byKey(const ValueKey('player-sheet-subtitles'))),
  ('Speed', find.tooltip('Playback speed ([ / ])'), find.byKey(const ValueKey('player-sheet-speed'))),
  ('Queue', find.tooltip('Queue (P)'), find.byKey(const ValueKey('player-sheet-queue'))),
  ('Settings', find.tooltip('Settings'), find.byKey(const ValueKey('player-sheet-settings'))),
  ('Volume', find.byType(DovoVolumeSlider), find.byKey(const ValueKey('player-sheet-volume'))),
];

Future<void> _openSettingsCategories(WidgetTester tester, _Surface surface) async {
  const categories = ['Video', 'Color', 'Audio & Equalizer', 'Subtitles', 'Keyboard Shortcuts'];
  for (final category in categories) {
    final tile = _inPanel(DovoPlayerOptionsPanel, find.text(category));
    await tester.ensureVisible(tile);
    await _settle(tester, frames: 2);
    await tester.tap(tile);
    await _settle(tester, frames: 4);
    _expectWithin(tester, find.byType(DovoPlayerOptionsPanel), _sheetRect(surface));
    await tester.tap(_inPanel(DovoPlayerOptionsPanel, find.byIcon(DovoIcons.back)));
    await _settle(tester, frames: 4);
  }
}

Future<void> _runFullFlow(WidgetTester tester, _Surface surface, double textScale, {required bool touch}) async {
  final harness = await _pumpPlayer(tester, surface, textScale);
  final engine = harness.engine;

  expect(find.text('No Media Loaded'), findsOneWidget);
  expect(find.text('Open file'), findsOneWidget);
  // The same icon as Home's Open file action; the open-folder glyph is kept for folders.
  expect(find.widgetWithIcon(DovoButton, DovoIcons.file), findsOneWidget);
  expect(find.byType(DovoSeekBar), findsNothing);

  final container = _container(tester);
  final playerCtrl = container.read(playerControllerProvider.notifier);
  if (touch) {
    // Phones have no desktop title bar; fullscreen hides it on the macOS test host as well.
    playerCtrl.toggleFullscreen();
  }
  container.read(queueControllerProvider.notifier).playFrom(_queueItems(30));
  await _settle(tester);
  expect(find.text('No Media Loaded'), findsNothing);
  expect(find.byType(DovoSeekBar), findsOneWidget);
  expect(find.byIcon(DovoIcons.pause), findsOneWidget);
  if (touch) expect(find.text('1. $_longTitle'), findsOneWidget);

  engine.emitMockSnapshot(_stressSnapshot());
  await _settle(tester);
  expect(find.byType(DovoControlsOverlay), findsOneWidget);
  expect(find.byIcon(DovoIcons.play), findsWidgets);

  // ⋯ is always on the bar, and every bar control is in exactly one place: on the bar, or in it.
  final more = find.byIcon(DovoIcons.more);
  expect(more, findsOneWidget);
  final onBar = {for (final (name, bar, _) in _barControls) name: bar.evaluate().isNotEmpty};
  await tester.tap(more);
  await _settle(tester);
  expect(find.text('Options'), findsOneWidget);
  for (final (name, bar, sheet) in _barControls) {
    expect(sheet, onBar[name]! ? findsNothing : findsOneWidget, reason: '$name: on the bar ${onBar[name]}');
    expect(bar, onBar[name]! ? findsOneWidget : findsNothing, reason: '$name stays where it was');
  }
  await tester.tap(find.tooltip('Close').last);
  await _settle(tester);
  expect(find.text('Options'), findsNothing);

  final settingsButton = find.byIcon(DovoIcons.settings);
  if (settingsButton.evaluate().isNotEmpty) {
    await tester.tap(settingsButton);
  } else {
    await tester.tap(more);
    await _settle(tester);
    await _tapVisible(tester, find.text('Settings'));
  }
  await _settle(tester);
  expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
  _expectWithin(tester, find.byType(DovoPlayerOptionsPanel), _sheetRect(surface));
  await _openSettingsCategories(tester, surface);
  await tester.tap(_inPanel(DovoPlayerOptionsPanel, find.tooltip('Close')));
  await _settle(tester);
  expect(find.byType(DovoPlayerOptionsPanel), findsNothing);

  final queueButton = find.byIcon(DovoIcons.queue);
  if (queueButton.evaluate().isNotEmpty) {
    await tester.tap(queueButton);
  } else {
    await tester.tap(more);
    await _settle(tester);
    await _tapVisible(tester, find.text('Queue'));
  }
  await _settle(tester);
  expect(find.byType(DovoQueueSheet), findsOneWidget);
  _expectWithin(tester, find.byType(DovoQueueSheet), _sheetRect(surface));
  await tester.drag(_inPanel(DovoQueueSheet, find.byType(Scrollable)).first, const Offset(0, -400));
  await _settle(tester);
  await tester.tap(_inPanel(DovoQueueSheet, find.tooltip('Close')));
  await _settle(tester);

  await tester.tap(find.byIcon(DovoIcons.info));
  await _settle(tester);
  expect(find.text('Stats for Nerds'), findsOneWidget);
  expect(find.byType(DovoSheetHeader), findsOneWidget, reason: 'one sheet at a time');
  // The sheet's scroll view (the stats scroll inside it on short screens) stays in the safe area
  // at the top and sides and runs to the bottom edge.
  _expectWithin(
    tester,
    find.ancestor(of: find.byType(DovoDiagnosticsOverlay), matching: find.byType(SingleChildScrollView)).first,
    _sheetRect(surface),
  );
  await tester.tap(find.tooltip('Close'));
  await _settle(tester);
  expect(find.text('Stats for Nerds'), findsNothing);
  expect(find.byType(DovoSheetHeader), findsNothing);

  await tester.tap(find.byIcon(DovoIcons.unlock));
  await _settle(tester);
  expect(find.byIcon(DovoIcons.lock), findsOneWidget);
  expect(find.byType(DovoSeekBar), findsNothing);
  expect(find.descendant(of: find.byType(DovoControlsOverlay), matching: find.byType(Text)), findsNothing);
  expect(find.bySemanticsLabel('Unlock controls'), findsOneWidget);
  _expectWithin(tester, find.byIcon(DovoIcons.lock), _safeRect(surface));
  await tester.tap(find.byIcon(DovoIcons.lock));
  await _settle(tester);
  expect(find.byType(DovoSeekBar), findsOneWidget);

  playerCtrl.play();
  await _settle(tester, frames: 2);
  expect(container.read(playerControllerProvider).isPlaying, isTrue);
  await tester.tap(find.byIcon(DovoIcons.back));
  await _settle(tester, frames: 2);
  expect(harness.backCalls, hasLength(1));
  expect(container.read(playerControllerProvider).status, PlaybackStatus.paused);

  await engine.dispose();
}

void main() {
  for (final textScale in const [1.0, 1.35]) {
    for (final surface in _touchSurfaces) {
      testWidgets('touch ${surface.name} @${textScale}x: every player surface fits', (tester) async {
        await _runFullFlow(tester, surface, textScale, touch: true);
      });
    }
    for (final surface in _desktopSurfaces) {
      testWidgets('${surface.name} @${textScale}x: every player surface fits', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        try {
          await _runFullFlow(tester, surface, textScale, touch: false);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }

  testWidgets('wide layout keeps the volume slider, fullscreen and every bar control inline; ⋯ has the rest', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final harness = await _pumpPlayer(tester, const _Surface('wide', Size(1280, 800)), 1.0);
      _container(tester).read(queueControllerProvider.notifier).playFrom(_queueItems(3));
      await _settle(tester);
      expect(find.byType(DovoVolumeSlider), findsOneWidget);
      expect(find.byIcon(DovoIcons.fullscreen), findsOneWidget);
      expect(find.byIcon(DovoIcons.skipNext), findsOneWidget);
      expect(find.byIcon(DovoIcons.orientation), findsNothing);
      for (final tooltip in ['Audio & Subtitles', 'Playback speed ([ / ])', 'Queue (P)', 'Settings']) {
        expect(find.tooltip(tooltip), findsOneWidget, reason: tooltip);
      }
      // The loop, the sleep timer and the frame tools have no bar button: ⋯ stays for them.
      await tester.tap(find.byIcon(DovoIcons.more));
      await _settle(tester);
      expect(find.byKey(const ValueKey('player-sheet-loop')), findsOneWidget);
      expect(find.byKey(const ValueKey('player-sheet-sleep')), findsOneWidget);
      for (final key in ['volume', 'speed', 'subtitles', 'load-subtitles', 'audio-track', 'queue', 'settings', 'next']) {
        expect(find.byKey(ValueKey('player-sheet-$key')), findsNothing, reason: '$key is on the bar');
      }
      await harness.engine.dispose();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a phone in portrait moves the bar controls into ⋯, the narrowest one Audio & Subtitles too', (tester) async {
    // 402 pt (the test font's wide digits): Audio & Subtitles fits beside the time; Speed, Queue,
    // Settings and the volume are in ⋯.
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final container = _container(tester);
    container.read(playerControllerProvider.notifier).toggleFullscreen();
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    harness.engine.emitMockSnapshot(const PlayerSnapshot(
      status: PlaybackStatus.paused,
      duration: Duration(minutes: 3),
      tracks: TrackSelection(
        audioTracks: [
          MediaTrack(id: '1', type: TrackType.audio, language: 'eng'),
          MediaTrack(id: '2', type: TrackType.audio, language: 'jpn'),
        ],
        subtitleTracks: [MediaTrack(id: '1', type: TrackType.subtitle, language: 'eng')],
        selectedAudioTrackId: '1',
      ),
    ));
    await _settle(tester);
    expect(find.tooltip('Audio & Subtitles'), findsOneWidget);
    for (final tooltip in ['Playback speed ([ / ])', 'Queue (P)', 'Settings']) {
      expect(find.tooltip(tooltip), findsNothing, reason: tooltip);
    }
    await tester.tap(find.byIcon(DovoIcons.more));
    await _settle(tester);
    for (final key in ['volume', 'speed', 'queue', 'settings']) {
      expect(find.byKey(ValueKey('player-sheet-$key')), findsOneWidget, reason: key);
    }
    for (final key in ['subtitles', 'load-subtitles', 'audio-track']) {
      expect(find.byKey(ValueKey('player-sheet-$key')), findsNothing, reason: '$key: Audio & Subtitles is on the bar');
    }
    await tester.tap(find.tooltip('Close').last);
    await _settle(tester);

    // At 320 pt Audio & Subtitles goes too, the last of them: ⋯ then has its choices.
    tester.view.physicalSize = const Size(320, 568);
    await _settle(tester);
    expect(find.tooltip('Audio & Subtitles'), findsNothing);
    await tester.tap(find.byIcon(DovoIcons.more));
    await _settle(tester);
    for (final key in ['subtitles', 'load-subtitles', 'audio-track', 'speed', 'queue', 'settings']) {
      expect(find.byKey(ValueKey('player-sheet-$key')), findsOneWidget, reason: key);
    }
    await harness.engine.dispose();
  });

  testWidgets('Audio & Subtitles is one menu, with Audio only for a second track; C and # switch without it',
      (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[4], 1.0);
    final container = _container(tester);
    container.read(playerControllerProvider.notifier).toggleFullscreen();
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    TrackSelection tracksOf(int audio) => TrackSelection(
          audioTracks: [
            for (var i = 1; i <= audio; i++) MediaTrack(id: '$i', type: TrackType.audio, title: 'Sound $i'),
          ],
          subtitleTracks: const [
            MediaTrack(id: '1', type: TrackType.subtitle, title: 'Dialogue'),
            MediaTrack(id: '2', type: TrackType.subtitle, title: 'Signs'),
          ],
          selectedAudioTrackId: '1',
          selectedSubtitleTrackId: 'no',
        );
    Future<void> openMenu() async {
      await tester.tap(find.tooltip('Audio & Subtitles'));
      await _settle(tester, frames: 3);
    }

    harness.engine.emitMockSnapshot(PlayerSnapshot(
      status: PlaybackStatus.paused,
      duration: const Duration(minutes: 3),
      tracks: tracksOf(1),
    ));
    await _settle(tester);
    expect(find.tooltip('Subtitles (C)'), findsNothing, reason: 'one button for both');
    expect(find.tooltip('Audio track (#)'), findsNothing);
    final button = tester.widget<DovoIconButton>(
      find.descendant(of: find.byKey(const ValueKey('player-audio-subtitles')), matching: find.byType(DovoIconButton)),
    );
    expect(button.icon, DovoIcons.audioSubtitles);
    expect(tester.getSize(find.byKey(const ValueKey('player-audio-subtitles'))).width, greaterThanOrEqualTo(44));

    await openMenu();
    expect(find.text('Audio'), findsNothing, reason: 'a single audio track: nothing to pick');
    expect(find.text('Sound 1'), findsNothing);
    expect(find.text('Subtitles'), findsOneWidget);
    expect(find.text('Off'), findsOneWidget);
    expect(find.text('Load subtitle file…'), findsOneWidget);
    await tester.tap(find.text('Signs'));
    await _settle(tester);
    expect(container.read(playerControllerProvider).tracks.selectedSubtitleTrackId, '2', reason: 'one tap picks');

    harness.engine.emitMockSnapshot(PlayerSnapshot(
      status: PlaybackStatus.paused,
      duration: const Duration(minutes: 3),
      tracks: tracksOf(2),
    ));
    await _settle(tester);
    await openMenu();
    final audioHeader = find.text('Audio');
    final subtitlesHeader = find.text('Subtitles');
    expect(audioHeader, findsOneWidget);
    expect(tester.getRect(audioHeader).top, lessThan(tester.getRect(subtitlesHeader).top), reason: 'Audio comes first');
    expect(find.text('Sound 1'), findsOneWidget);
    await tester.tap(find.text('Sound 2'));
    await _settle(tester);
    expect(container.read(playerControllerProvider).tracks.selectedAudioTrackId, '2');
    expect(find.text('Sound 1'), findsNothing, reason: 'the menu closed');

    // The keys switch directly, without opening the menu.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await _settle(tester, frames: 2);
    expect(container.read(playerControllerProvider).tracks.selectedSubtitleTrackId, '1', reason: 'C: Off → Dialogue');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await _settle(tester, frames: 2);
    expect(container.read(playerControllerProvider).tracks.selectedSubtitleTrackId, '2', reason: 'C: Dialogue → Signs');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3, character: '#');
    await _settle(tester, frames: 2);
    expect(container.read(playerControllerProvider).tracks.selectedAudioTrackId, '1', reason: '#: Sound 2 → Sound 1');
    expect(find.text('Load subtitle file…'), findsNothing, reason: 'no menu opened');
    await harness.engine.dispose();
  });

  testWidgets('the bar drops Settings first, then Queue, Speed and Audio & Subtitles', (tester) async {
    final harness = await _pumpPlayer(tester, const _Surface('wide', Size(874, 402)), 1.0);
    _container(tester).read(playerControllerProvider.notifier).toggleFullscreen();
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    const order = ['Audio & Subtitles', 'Playback speed ([ / ])', 'Queue (P)', 'Settings'];
    List<bool> shown() => [for (final t in order) find.tooltip(t).evaluate().isNotEmpty];
    final seen = <String>{};
    for (var width = 874.0; width >= 240; width -= 6) {
      tester.view.physicalSize = Size(width, 402);
      await tester.pump();
      await tester.pump();
      final now = shown();
      // Whatever is on the bar is a leading run of the order: a later one never stays when an
      // earlier one has gone.
      final firstGone = now.indexOf(false);
      if (firstGone >= 0) expect(now.sublist(firstGone), everyElement(isFalse), reason: '$width pt: $now');
      seen.add(now.toString());
    }
    expect(seen.length, greaterThanOrEqualTo(4), reason: 'the items leave one by one: $seen');
    expect(tester.takeException(), isNull);
    await harness.engine.dispose();
  });

  testWidgets('queue empty state offers Add videos', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.35);
    final container = _container(tester);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    await tester.tap(find.byIcon(DovoIcons.more));
    await _settle(tester);
    await _tapVisible(tester, find.text('Queue'));
    await _settle(tester);
    expect(container.read(queueControllerProvider).items, isEmpty);
    expect(find.text('Queue is empty'), findsOneWidget);
    expect(find.text('Add videos'), findsOneWidget);
    await harness.engine.dispose();
  });

  testWidgets('a playback error shows one toast with a readable message', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    const message = "Couldn't find this video. It may have been moved or deleted.";
    harness.engine.emitMockError(const FileNotFound('/videos/missing.mkv'));
    await _settle(tester);
    expect(find.text(message), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(find.text(message), findsNothing);

    _container(tester).read(playerControllerProvider.notifier).setVolume(40);
    await _settle(tester);
    expect(find.text(message), findsNothing);
    await harness.engine.dispose();
  });

  testWidgets('disposing the player screen pauses playback', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final container = _container(tester);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    expect(container.read(playerControllerProvider).isPlaying, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, frames: 2);
    expect(harness.engine.currentSnapshot.status, PlaybackStatus.paused);
    await harness.engine.dispose();
  });

  testWidgets('a missing audio device shows one calm notice per session, never a playback error', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final container = _container(tester);
    container.read(queueControllerProvider.notifier).playFrom(_queueItems(2));
    await _settle(tester);
    const notice = 'No audio output available';
    const failure = "Couldn't play this video.";
    final noAudio = classifyMpvError('Could not open/initialize audio device -> no sound.');

    harness.engine.emitMockError(noAudio);
    await _settle(tester);
    expect(find.text(notice), findsOneWidget);
    expect(find.text(failure), findsNothing);
    final toast = find.ancestor(of: find.text(notice), matching: find.byType(DovoSurface)).first;
    expect(find.descendant(of: toast, matching: find.byIcon(DovoIcons.info)), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);

    harness.engine.emitMockError(noAudio);
    harness.engine.emitMockError(classifyMpvError('Error while decoding frame!'));
    await _settle(tester);
    container.read(queueControllerProvider.notifier).next();
    await _settle(tester);
    harness.engine.emitMockError(noAudio);
    await _settle(tester);
    expect(find.text(notice), findsNothing);
    expect(find.text(failure), findsNothing);
    await harness.engine.dispose();
  });

  for (final surface in [_touchSurfaces[3], _touchSurfaces[4]]) {
    for (final textScale in const [1.0, 1.35]) {
      testWidgets('${surface.name} @${textScale}x: player toasts sit above the control bar', (tester) async {
        final harness = await _pumpPlayer(tester, surface, textScale);
        harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
        await _settle(tester);
        const message = "Couldn't find this video. It may have been moved or deleted.";
        harness.engine.emitMockError(const FileNotFound('/videos/missing.mkv'));
        await _settle(tester);
        final toast = find.ancestor(of: find.text(message), matching: find.byType(DovoSurface)).first;
        final controlsTop = tester.getRect(find.byType(DovoSeekBar)).top;
        expect(tester.getRect(toast).bottom, lessThanOrEqualTo(controlsTop));
        DovoToast.dismiss();
        await harness.engine.dispose();
      });
    }
  }

  testWidgets('landscape: the native subtitles sit above the controls while they show, then drop back', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform_views, null));
    const channel = 'dev.flutter.pigeon.dovo_playback.AvPlayerHostApi.setControlsInset';
    final insets = <(int, double, int)>[];
    messenger.setMockMessageHandler(channel, (message) async {
      final args = const StandardMessageCodec().decodeMessage(message) as List<Object?>;
      insets.add((args[0]! as int, args[1]! as double, args[2]! as int));
      return const StandardMessageCodec().encodeMessage(<Object?>[]);
    });
    addTearDown(() => messenger.setMockMessageHandler(channel, null));

    final surface = _touchSurfaces[4];
    final harness = await _pumpPlayer(tester, surface, 1.0, engine: _AvPlayerFake());
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    expect(find.byType(AvPlayerSurface), findsOneWidget);
    // Shown: the inset reaches past the top of the bar, so a line at the picture's bottom clears it.
    final barTop = tester.getRect(find.byType(DovoSeekBar)).top;
    expect(insets.last.$1, 5);
    expect(insets.last.$2, greaterThanOrEqualTo(surface.size.height - barTop));
    expect(insets.last.$2, lessThan(surface.size.height / 2));
    final shown = insets.last.$2;

    // A tap hides the controls: the subtitles drop back with the fade.
    await tester.tapAt(Offset(surface.size.width / 2, 120));
    await _settle(tester);
    expect(insets.last, (5, 0.0, DovoMotion.slow.inMilliseconds));
    await tester.tapAt(Offset(surface.size.width / 2, 120));
    await _settle(tester);
    expect(insets.last, (5, shown, DovoMotion.slow.inMilliseconds));

    // Locked: only the unlock button shows, so nothing covers the subtitles.
    await tester.tap(find.tooltip('Lock controls'));
    await _settle(tester);
    expect(insets.last.$2, 0.0);
    await harness.engine.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an unclassified error mid-playback is not shown as a playback failure', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    const failure = "Couldn't play this video.";
    harness.engine.emitMockError(const GenericPlayerError('Failed to open the file'));
    await _settle(tester);
    expect(find.text(failure), findsOneWidget);
    DovoToast.dismiss();
    await _settle(tester);

    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    harness.engine.emitMockError(const GenericPlayerError('Failed to initialize a decoder for codec eac3'));
    await _settle(tester);
    expect(find.text(failure), findsNothing);
    await harness.engine.dispose();
  });

  for (final textScale in const [1.0, 1.35]) {
    testWidgets('landscape @${textScale}x: a toast never covers the centre play button', (tester) async {
      final harness = await _pumpPlayer(tester, _touchSurfaces[4], textScale);
      harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
      await _settle(tester);
      await harness.engine.pause();
      await _settle(tester);
      const message = "Couldn't find this video. It may have been moved or deleted.";
      harness.engine.emitMockError(const FileNotFound('/videos/missing.mkv'));
      await _settle(tester);
      final toast = tester.getRect(find.ancestor(of: find.text(message), matching: find.byType(DovoSurface)).first);
      final centre = tester.getRect(find.byWidgetPredicate((w) => w is DovoIconButton && w.size == 64));
      expect(toast.overlaps(centre), isFalse, reason: 'toast $toast vs centre button $centre');
      DovoToast.dismiss();
      await harness.engine.dispose();
    });
  }

  testWidgets('rotate turns to the next side on every tap and leaving the player returns to portrait', (tester) async {
    final calls = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') {
        calls.add(List<String>.from(call.arguments as List));
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    const left = ['DeviceOrientation.landscapeLeft'];
    const right = ['DeviceOrientation.landscapeRight'];
    const portrait = ['DeviceOrientation.portraitUp'];

    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    expect(calls, [isEmpty]);
    // Every side in turn (owner 2026-11-23): landscape left, landscape right, portrait, and again.
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.tooltip('Rotate screen'));
      await _settle(tester, frames: 2);
    }
    expect(calls.skip(1), [left, right, portrait, left]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(calls.last, portrait);
    await harness.engine.dispose();
  });

  testWidgets('Back turns the phone upright at once instead of when the route is disposed', (tester) async {
    final calls = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') calls.add(List<String>.from(call.arguments as List));
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    const portrait = ['DeviceOrientation.portraitUp'];

    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    await tester.tap(find.tooltip('Rotate screen'));
    await _settle(tester, frames: 2);
    await tester.tap(find.tooltip('Back'));
    await tester.pump();
    expect(harness.backCalls, [1]);
    expect(calls.last, portrait);
    final count = calls.length;

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(calls, hasLength(count), reason: 'the disposed player was already released');
    await harness.engine.dispose();
  });

  testWidgets('the unlock button fades away after locking and any tap brings it back', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    final lockedIcon = find.byIcon(DovoIcons.lock);

    await tester.tap(find.tooltip('Lock controls'));
    await tester.pump();
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);
    await tester.pump(const Duration(seconds: 2));
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);
    await tester.pump(const Duration(seconds: 1));
    await _settle(tester);
    expect(_effectiveOpacity(tester, lockedIcon), 0.0);

    // A tap where the hidden button sits only reveals it; it never unlocks by accident.
    await tester.tapAt(tester.getCenter(lockedIcon));
    await _settle(tester);
    expect(lockedIcon, findsOneWidget);
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);
    // Taps elsewhere reveal it too, and it fades again on its own.
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(_effectiveOpacity(tester, lockedIcon), 0.0);
    await tester.tapAt(const Offset(60, 300));
    await _settle(tester);
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);

    await tester.tap(lockedIcon);
    await _settle(tester);
    expect(lockedIcon, findsNothing);

    // Let the auto-hide start, then lock while the controls are fading out.
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 100));
    final lockButton = find.widgetWithIcon(DovoIconButton, DovoIcons.unlock);
    expect(_effectiveOpacity(tester, lockButton), inExclusiveRange(0.0, 1.0));
    tester.widget<DovoIconButton>(lockButton).onPressed!();
    await tester.pump();
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_effectiveOpacity(tester, lockedIcon), 1.0);
    await harness.engine.dispose();
  });

  testWidgets('double-tapping the left or right of the video seeks by the chosen step', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final engine = harness.engine;
    engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    await engine.pause();
    await engine.seek(const Duration(minutes: 1));
    await _settle(tester);
    const left = Offset(402 * 0.15, 874 * 0.45);
    const right = Offset(402 * 0.85, 874 * 0.45);
    Duration position() => engine.currentSnapshot.position;

    Future<void> doubleTapAt(Offset at) async {
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(at);
      await tester.pump();
    }

    await doubleTapAt(right);
    expect(position(), const Duration(minutes: 1, seconds: 10));
    expect(find.text('10s'), findsOneWidget);

    // Further taps on the same side keep seeking while the bubble is up, and add up.
    await tester.tapAt(right);
    await tester.pump(const Duration(milliseconds: 400));
    expect(position(), const Duration(minutes: 1, seconds: 20));
    expect(find.text('20s'), findsOneWidget);
    await _settle(tester, frames: 12);
    expect(_effectiveOpacity(tester, find.text('20s')), 0.0);

    await doubleTapAt(left);
    expect(position(), const Duration(minutes: 1, seconds: 10));
    await _settle(tester, frames: 12);

    _container(tester).read(doubleTapSeekProvider.notifier).set(30);
    await doubleTapAt(right);
    expect(position(), const Duration(minutes: 1, seconds: 40));
    expect(find.text('30s'), findsOneWidget);
    await _settle(tester, frames: 12);

    // The middle still toggles playback.
    expect(engine.currentSnapshot.status, PlaybackStatus.paused);
    await doubleTapAt(const Offset(201, 874 * 0.3));
    await _settle(tester);
    expect(engine.currentSnapshot.status, PlaybackStatus.playing);
    await engine.dispose();
  });

  testWidgets('the controls stay while the Audio & Subtitles menu is open and fade after it closes', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[4], 1.0);
    final container = _container(tester);
    container.read(playerControllerProvider.notifier).toggleFullscreen();
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    harness.engine.emitMockSnapshot(const PlayerSnapshot(
      status: PlaybackStatus.playing,
      duration: Duration(minutes: 3),
      tracks: TrackSelection(
        subtitleTracks: [MediaTrack(id: '1', type: TrackType.subtitle, title: 'English')],
        selectedSubtitleTrackId: 'no',
      ),
    ));
    await _settle(tester);
    await tester.tap(find.tooltip('Audio & Subtitles'));
    await _settle(tester, frames: 3);
    expect(find.text('Load subtitle file…'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await _settle(tester);
    expect(find.text('Load subtitle file…'), findsOneWidget, reason: 'the menu is still open');
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), 1.0, reason: 'so the bar it hangs from stays');

    await tester.tap(find.text('English'));
    await _settle(tester);
    expect(find.text('Load subtitle file…'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), 0.0, reason: 'the usual delay after it closes');
    await harness.engine.dispose();
  });

  testWidgets('a tap on the seek bar while the controls fade out still seeks', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final engine = harness.engine;
    engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    engine.emitMockSnapshot(const PlayerSnapshot(status: PlaybackStatus.playing, duration: Duration(minutes: 10)));
    await _settle(tester);
    final bar = tester.getRect(find.byType(DovoSeekBar));

    // The hide timer fires; 100 ms into the 250 ms fade the bar is still on screen.
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), inExclusiveRange(0.0, 1.0));
    await tester.tapAt(Offset(bar.left + bar.width * 0.75, bar.center.dy));
    await tester.pump();
    expect(engine.currentSnapshot.position.inSeconds, closeTo(450, 10), reason: 'the tap seeks');
    await _settle(tester);
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), 1.0, reason: 'and brings the controls back');

    // Once they have faded out fully, a tap there only brings them back.
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), 0.0);
    await tester.tapAt(Offset(bar.left + bar.width * 0.25, bar.center.dy));
    await _settle(tester);
    expect(engine.currentSnapshot.position.inSeconds, closeTo(450, 10));
    expect(_effectiveOpacity(tester, find.byType(DovoSeekBar)), 1.0);
    await engine.dispose();
  });

  testWidgets('the double-tap seek step is chosen on the Settings page and remembered', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    harness.engine.open(MediaSource.file('/videos/a.mkv', title: 'a.mkv'));
    await _settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);
    expect(_inPanel(DovoPlayerOptionsPanel, find.text('Double-tap to seek')), findsOneWidget);
    await tester.ensureVisible(_inPanel(DovoPlayerOptionsPanel, find.text('15s')));
    await _settle(tester, frames: 2);
    await tester.tap(_inPanel(DovoPlayerOptionsPanel, find.text('15s')));
    await _settle(tester);
    final container = _container(tester);
    expect(container.read(doubleTapSeekProvider), 15);
    expect(container.read(sessionRepositoryProvider).getDoubleTapSeekSeconds(), 15);
    await harness.engine.dispose();
  });

  testWidgets('on iPhone the player follows how the phone is held, one orientation at a time', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final calls = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') calls.add(List<String>.from(call.arguments as List));
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    MockStreamHandlerEventSink? device;
    var listening = false;
    const channel = EventChannel('dovo/device_orientation');
    messenger.setMockStreamHandler(
      channel,
      MockStreamHandler.inline(
        onListen: (_, sink) {
          device = sink;
          listening = true;
        },
        onCancel: (_) => listening = false,
      ),
    );
    addTearDown(() => messenger.setMockStreamHandler(channel, null));
    Future<void> hold(String orientation) async {
      device!.success(orientation);
      await tester.pump();
    }

    final player = Object();
    await PlayerOrientation.enter(player);
    await tester.pump();
    // Opening never hands iOS several orientations at once, so nothing flashes.
    expect(calls, isEmpty);
    expect(listening, isTrue);

    await hold('portraitUp');
    await hold('landscapeRight');
    await hold('portraitDown');
    expect(calls, [
      ['DeviceOrientation.portraitUp'],
      ['DeviceOrientation.landscapeRight'],
    ]);

    // The rotate button pins its choice until the phone is turned to match.
    await hold('portraitUp');
    await PlayerOrientation.toggle(Orientation.portrait);
    expect(calls.last, ['DeviceOrientation.landscapeLeft']);
    final pinned = calls.length;
    await hold('portraitUp');
    expect(calls, hasLength(pinned));
    await hold('landscapeLeft');
    await hold('portraitUp');
    expect(calls.skip(pinned), [
      ['DeviceOrientation.landscapeLeft'],
      ['DeviceOrientation.portraitUp'],
    ]);

    await PlayerOrientation.release(player);
    await tester.pump();
    expect(calls.last, ['DeviceOrientation.portraitUp']);
    expect(listening, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a closing player never undoes the orientation of the next one', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final calls = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') calls.add(List<String>.from(call.arguments as List));
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    const landscape = ['DeviceOrientation.landscapeLeft', 'DeviceOrientation.landscapeRight'];
    const portrait = ['DeviceOrientation.portraitUp'];
    final first = Object();
    final second = Object();

    await PlayerOrientation.enter(first);
    await PlayerOrientation.toggle(Orientation.portrait);
    await PlayerOrientation.release(first);
    await PlayerOrientation.enter(second);
    // The first player's route is disposed late, after the second one opened.
    await PlayerOrientation.release(first);
    expect(calls, [<String>[], landscape, portrait, <String>[]]);
    await PlayerOrientation.release(second);
    expect(calls.last, portrait);
  });

  testWidgets('the end of the last item shows replay, which restarts from the beginning', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final container = _container(tester);
    container.read(queueControllerProvider.notifier).playFrom(_queueItems(1));
    await _settle(tester);
    harness.engine.emitMockSnapshot(_endedSnapshot(const Duration(minutes: 10)));
    await _settle(tester);
    expect(container.read(playerControllerProvider).status, PlaybackStatus.ended);

    await tester.tap(find.tooltip('Replay'));
    await _settle(tester, frames: 2);
    expect(container.read(playerControllerProvider).isPlaying, isTrue);
    expect(container.read(playerControllerProvider).position, lessThan(const Duration(seconds: 1)));
    await harness.engine.dispose();
  });

  testWidgets('position updates after EOF advance the queue only once', (tester) async {
    final harness = await _pumpPlayer(tester, _touchSurfaces[3], 1.0);
    final container = _container(tester);
    container.read(queueControllerProvider.notifier).playFrom(_queueItems(4));
    await _settle(tester);
    expect(container.read(queueControllerProvider).currentIndex, 0);
    for (var i = 0; i < 3; i++) {
      harness.engine.emitMockSnapshot(_endedSnapshot(Duration(minutes: 10, milliseconds: i)));
    }
    await _settle(tester);
    expect(container.read(queueControllerProvider).currentIndex, 1);
    await harness.engine.dispose();
  });

  for (final surface in [_touchSurfaces[3], _touchSurfaces[4]]) {
    testWidgets('${surface.name}: control text and icons stay legible over a white frame', (tester) async {
      final harness = await _pumpPlayer(tester, surface, 1.35);
      _container(tester).read(queueControllerProvider.notifier).playFrom(_queueItems(2));
      await _settle(tester);
      await _container(tester).read(playerControllerProvider.notifier).pause();
      await _settle(tester);
      final overlay = find.byType(DovoControlsOverlay);
      final height = surface.size.height;
      bool inBars(Rect r) => r.center.dy < height * 0.3 || r.center.dy > height * 0.7;

      final time = find.descendant(of: overlay, matching: find.textContaining(' / '));
      expect(tester.widget<Text>(time).style!.color, DovoColors.textPrimary);
      var checked = 0;
      for (final element in find.descendant(of: overlay, matching: find.byType(Text)).evaluate()) {
        final rect = tester.getRect(find.byWidget(element.widget));
        if (!inBars(rect)) continue;
        final color = (element.widget as Text).style?.color ?? DovoColors.textPrimary;
        expect(_worstContrast(tester, color, rect), greaterThanOrEqualTo(4.5), reason: '${element.widget}');
        checked++;
      }
      for (final element in find.descendant(of: overlay, matching: find.byWidgetPredicate((w) => w is Icon)).evaluate()) {
        final rect = tester.getRect(find.byWidget(element.widget));
        if (!inBars(rect)) continue;
        final color = (element.widget as Icon).color ?? DovoColors.textPrimary;
        expect(_worstContrast(tester, color, rect), greaterThanOrEqualTo(3), reason: '${element.widget}');
        checked++;
      }
      expect(checked, greaterThan(4));
      await harness.engine.dispose();
    });
  }

  testWidgets('desktop lock hides the window title and pin, leaving only the unlock icon', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final harness = await _pumpPlayer(tester, _desktopSurfaces.first, 1.0);
      final items = _queueItems(1);
      _container(tester).read(queueControllerProvider.notifier).playFrom(items);
      await _settle(tester);
      final titleBar = find.byType(DovoTitleBar);
      expect(find.descendant(of: titleBar, matching: find.text(items.single.title)), findsOneWidget);
      expect(find.descendant(of: titleBar, matching: find.tooltip('Pin window on top (T)')), findsOneWidget);

      await tester.tap(find.tooltip('Lock controls'));
      await _settle(tester);
      expect(find.descendant(of: titleBar, matching: find.byType(Text)), findsNothing);
      expect(find.descendant(of: titleBar, matching: find.byIcon(Icons.push_pin_outlined)), findsNothing);
      expect(find.byIcon(DovoIcons.lock), findsOneWidget);
      await harness.engine.dispose();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  group('player sheets (PLS-01)', () {
    Future<_Harness> pumpPlaying(WidgetTester tester, {_Surface? surface, double textScale = 1.0}) async {
      final harness = await _pumpPlayer(tester, surface ?? _touchSurfaces[3], textScale);
      final container = _container(tester);
      container.read(playerControllerProvider.notifier).toggleFullscreen();
      container.read(queueControllerProvider.notifier).playFrom(_queueItems(30));
      await _settle(tester);
      return harness;
    }

    Future<void> press(WidgetTester tester, LogicalKeyboardKey key, {bool control = false}) async {
      if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
    }

    final sheets = find.byType(DovoSheetHeader);
    final playerScreen = find.byType(DovoPlayerScreen);

    double scrollPixels(WidgetTester tester, Finder scrollView) => tester
        .state<ScrollableState>(find.descendant(of: scrollView, matching: find.byType(Scrollable)).first)
        .position
        .pixels;

    testWidgets('Settings, Queue and Stats are bottom sheets over the player, never cards on it', (tester) async {
      final harness = await pumpPlaying(tester);
      for (final (key, control, panel) in const [
        (LogicalKeyboardKey.comma, true, DovoPlayerOptionsPanel),
        (LogicalKeyboardKey.keyP, false, DovoQueueSheet),
        (LogicalKeyboardKey.keyI, false, DovoDiagnosticsOverlay),
      ]) {
        await press(tester, key, control: control);
        expect(find.byType(panel), findsOneWidget, reason: '$panel opens');
        expect(find.descendant(of: playerScreen, matching: find.byType(panel)), findsNothing,
            reason: '$panel lives in a sheet route, not in the player Stack');
        expect(find.descendant(of: find.byType(panel), matching: find.byType(DovoSurface)), findsNothing,
            reason: 'no card inside the sheet');
        expect(sheets, findsOneWidget);
        expect(find.tooltip('Close'), findsOneWidget, reason: 'one close button: the sheet header');
        await press(tester, key, control: control);
        expect(find.byType(panel), findsNothing, reason: 'the same toggle closes it');
        expect(sheets, findsNothing);
      }
      await harness.engine.dispose();
    });

    testWidgets('one sheet at a time: shortcuts inside a sheet swap it, repeated opens never stack', (tester) async {
      final harness = await pumpPlaying(tester);
      await press(tester, LogicalKeyboardKey.comma, control: true);
      expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
      // The keys reach the player from inside the open sheet.
      await press(tester, LogicalKeyboardKey.keyP);
      expect(find.byType(DovoPlayerOptionsPanel), findsNothing);
      expect(find.byType(DovoQueueSheet), findsOneWidget);
      expect(sheets, findsOneWidget);
      await press(tester, LogicalKeyboardKey.keyI);
      expect(find.byType(DovoQueueSheet), findsNothing);
      expect(find.byType(DovoDiagnosticsOverlay), findsOneWidget);
      expect(sheets, findsOneWidget);
      await press(tester, LogicalKeyboardKey.keyI);
      expect(sheets, findsNothing);

      // Opening from the controls several times in one frame leaves at most one sheet up.
      final overlay = tester.widget<DovoControlsOverlay>(find.byType(DovoControlsOverlay));
      overlay.onOpenQueue();
      overlay.onOpenSettings();
      overlay.onOpenSettings();
      overlay.onOpenSettings();
      await _settle(tester);
      expect(find.byType(DovoQueueSheet), findsNothing);
      expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
      expect(sheets, findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(sheets, findsNothing, reason: 'Escape closes the sheet');
      await harness.engine.dispose();
    });

    testWidgets('the ⋯ sheet closes before Settings or Queue opens from it', (tester) async {
      final harness = await pumpPlaying(tester);
      for (final (row, panel) in const [('Settings', DovoPlayerOptionsPanel), ('Queue', DovoQueueSheet)]) {
        await tester.tap(find.byIcon(DovoIcons.more));
        await _settle(tester);
        expect(find.text('Volume'), findsOneWidget);
        await _tapVisible(tester, find.text(row));
        await _settle(tester);
        expect(find.text('Volume'), findsNothing, reason: 'the ⋯ sheet is gone');
        expect(find.byType(panel), findsOneWidget);
        expect(sheets, findsOneWidget);
        await tester.tap(find.tooltip('Close'));
        await _settle(tester);
        expect(sheets, findsNothing);
      }
      // Toggling Settings again after a close opens a fresh one (the closed route is forgotten).
      await press(tester, LogicalKeyboardKey.comma, control: true);
      expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
      await harness.engine.dispose();
    });

    testWidgets('dragging a sheet down closes it and the next toggle opens it again', (tester) async {
      final harness = await pumpPlaying(tester);
      await press(tester, LogicalKeyboardKey.keyI);
      expect(find.byType(DovoDiagnosticsOverlay), findsOneWidget);
      await tester.drag(find.text('Stats for Nerds'), const Offset(0, 500));
      await _settle(tester);
      expect(sheets, findsNothing);
      await press(tester, LogicalKeyboardKey.keyI);
      expect(find.byType(DovoDiagnosticsOverlay), findsOneWidget, reason: 'not mistaken for still open');
      await harness.engine.dispose();
    });

    testWidgets('stats update live in the open sheet without moving its scroll', (tester) async {
      final harness = await pumpPlaying(tester, surface: _touchSurfaces[4], textScale: 1.35);
      await press(tester, LogicalKeyboardKey.keyI);
      // Paused, so the fake engine's own playback ticks don't replace these stats.
      PlayerSnapshot snapshot(String resolution, int dropped) => PlayerSnapshot(
            status: PlaybackStatus.paused,
            position: const Duration(minutes: 1),
            duration: const Duration(minutes: 10),
            stats: DiagnosticsStats(resolution: resolution, droppedFrames: dropped, videoCodec: 'h264'),
          );
      harness.engine.emitMockSnapshot(snapshot('1280x720', 1));
      await _settle(tester, frames: 2);
      expect(find.text('1280x720'), findsOneWidget);

      final body = find.byType(DovoDiagnosticsOverlay);
      final scrollView = find.ancestor(of: body, matching: find.byType(SingleChildScrollView)).first;
      final position = tester.state<ScrollableState>(find.descendant(of: scrollView, matching: find.byType(Scrollable)).first).position;
      expect(position.maxScrollExtent, greaterThan(0), reason: 'short landscape: the stats scroll');
      await tester.drag(find.text('1280x720'), const Offset(0, -60));
      await _settle(tester, frames: 2);
      final scrolled = position.pixels;
      expect(scrolled, greaterThan(0));

      for (var i = 2; i < 6; i++) {
        harness.engine.emitMockSnapshot(snapshot('3840x2160', i));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('$i'), findsWidgets);
        expect(position.pixels, scrolled, reason: 'a tick never resets the scroll');
      }
      expect(find.text('3840x2160'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await harness.engine.dispose();
    });

    testWidgets('settings values update live and a new category starts at the top', (tester) async {
      final harness = await pumpPlaying(tester, surface: _touchSurfaces[1], textScale: 1.35);
      await press(tester, LogicalKeyboardKey.comma, control: true);
      final panel = find.byType(DovoPlayerOptionsPanel);
      await harness.engine.setAudioDelay(const Duration(milliseconds: 250));
      await _settle(tester, frames: 2);
      expect(_inPanel(DovoPlayerOptionsPanel, find.textContaining('+250 ms')), findsWidgets);

      final scroll = find.byKey(const ValueKey('player-settings-scroll'));
      await tester.tap(_inPanel(DovoPlayerOptionsPanel, find.text('Color')));
      await _settle(tester);
      expect(_inPanel(DovoPlayerOptionsPanel, find.text('Color Adjustments')), findsOneWidget);
      await tester.drag(_inPanel(DovoPlayerOptionsPanel, find.text('Contrast')), const Offset(0, -300));
      await _settle(tester);
      expect(scrollPixels(tester, scroll), greaterThan(0));
      await tester.tap(find.bySemanticsLabel('Back to settings'));
      await tester.pump();
      expect(scrollPixels(tester, scroll), 0, reason: 'the main list starts at the top at once');
      await _settle(tester);
      await tester.tap(_inPanel(DovoPlayerOptionsPanel, find.text('Audio & Equalizer')));
      await tester.pump();
      expect(scrollPixels(tester, scroll), 0);
      await _settle(tester);
      expect(panel, findsOneWidget);
      expect(sheets, findsOneWidget);
      _expectWithin(tester, panel, _sheetRect(_touchSurfaces[1]));
      await harness.engine.dispose();
    });

    testWidgets('the queue sheet shows changes live and keeps remove and reorder working', (tester) async {
      final harness = await pumpPlaying(tester);
      final container = _container(tester);
      final queueCtrl = container.read(queueControllerProvider.notifier);
      await press(tester, LogicalKeyboardKey.keyP);
      expect(_inPanel(DovoQueueSheet, find.text('30 videos')), findsOneWidget);
      final sheetRect = tester.getRect(find.byType(DovoQueueSheet));
      expect(sheetRect.height, lessThanOrEqualTo(874 * 0.85), reason: 'bounded by the sheet');

      await queueCtrl.addToQueue(_queueItems(2));
      await _settle(tester, frames: 2);
      expect(_inPanel(DovoQueueSheet, find.text('32 videos')), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Remove ${_queueItems(30)[1].title} from queue'));
      await _settle(tester, frames: 2);
      expect(_inPanel(DovoQueueSheet, find.text('31 videos')), findsOneWidget);
      expect(container.read(queueControllerProvider).items[1].id, '/videos/2.mkv');

      // Drag the third row's handle below the fourth.
      final handles = _inPanel(DovoQueueSheet, find.byType(ReorderableDragStartListener));
      final third = tester.getCenter(handles.at(2));
      final rowHeight = tester.getCenter(handles.at(3)).dy - third.dy;
      final gesture = await tester.startGesture(third);
      await tester.pump(const Duration(milliseconds: 20));
      for (var i = 0; i < 10; i++) {
        await gesture.moveBy(Offset(0, rowHeight * 0.18));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await _settle(tester);
      final ids = [for (final item in container.read(queueControllerProvider).items) item.id];
      expect(ids.indexOf('/videos/3.mkv'), greaterThan(ids.indexOf('/videos/4.mkv')), reason: 'moved down');

      // The list scrolls inside the sheet; the sheet stays.
      final list = find.byKey(const ValueKey('player-queue-list'));
      await tester.drag(list, const Offset(0, -600));
      await _settle(tester);
      expect(scrollPixels(tester, list), greaterThan(0));
      expect(sheets, findsOneWidget);
      expect(tester.takeException(), isNull);
      await harness.engine.dispose();
    });

    testWidgets('no sheet opens while the controls are locked', (tester) async {
      final harness = await pumpPlaying(tester);
      await press(tester, LogicalKeyboardKey.keyI);
      expect(sheets, findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await tester.tap(find.byIcon(DovoIcons.unlock));
      await _settle(tester);
      await press(tester, LogicalKeyboardKey.keyI);
      await press(tester, LogicalKeyboardKey.comma, control: true);
      expect(sheets, findsNothing);
      await harness.engine.dispose();
    });
  });

  group('PlayerController', () {
    test('records the media duration in history once it is known', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final libraryRepo = LibraryRepository(prefs);
      final engine = FakePlaybackEngine();
      await engine.initialize();
      final container = ProviderContainer(overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
        libraryRepositoryProvider.overrideWithValue(libraryRepo),
      ]);
      addTearDown(container.dispose);

      const media = MediaRef(id: '/missing/movie.mkv', title: 'movie.mkv', pathOrUri: '/missing/movie.mkv');
      await container.read(playerControllerProvider.notifier).openMedia(media);
      await Future<void>.delayed(Duration.zero);

      expect(libraryRepo.getRecentlyPlayed().single.duration, const Duration(minutes: 10));
      await engine.dispose();
    });
  });
}

/// The fake engine as AVPlayer / the native engine on iOS: the viewport shows player 5's surface.
class _AvPlayerFake extends FakePlaybackEngine {
  @override
  dynamic get videoController => const AvVideoHandle(5);
}
