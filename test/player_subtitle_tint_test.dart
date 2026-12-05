// While the viewport tints libmpv's picture (iOS software output), the subtitles are drawn by the
// player above the color filter, in the user's style, and libmpv stops burning them into the
// picture; at neutral colors libmpv draws them again. The video surface is never remounted. While
// the player's controls cover the frame's bottom, the line moves above them and drops back as they
// hide, as the native engine's subtitles do on iOS.

import 'dart:async';

import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoMotion;
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/player/player_controls_inset.dart';
import 'package:dovo_features/src/player/player_subtitle_layer.dart';
import 'package:flutter/rendering.dart' show ColorFilterLayer;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _tracks = TrackSelection(
  subtitleTracks: [
    MediaTrack(id: '1', type: TrackType.subtitle, codec: 'subrip'),
    MediaTrack(id: '2', type: TrackType.subtitle, codec: 'hdmv_pgs_subtitle'),
  ],
  selectedSubtitleTrackId: '1',
);

const _style = SubtitleStyle(fontColor: 0xFFFFE14D, fontSize: 72, borderColor: 0xFF101010);

/// The frame: 720 × 360 logical pixels, the box exactly a 2:1 video (so 1 scaled pixel is 0.5).
const _box = Size(720, 360);

bool _drawsOver(VideoAdjust adjust, {TrackSelection tracks = _tracks}) => playerDrawsSubtitlesOverColors(
      viewportDrawsColors: true,
      engineDrawsSubtitles: true,
      adjust: adjust,
      tracks: tracks,
    );

void main() {
  late FakePlaybackEngine engine;
  late StreamController<List<String>> subtitles;
  late ValueNotifier<Rect?> videoRect;

  setUp(() {
    engine = FakePlaybackEngine();
    // Synchronous, so a line added in a test reaches the layer before the next pump.
    subtitles = StreamController<List<String>>.broadcast(sync: true);
    videoRect = ValueNotifier<Rect?>(const Rect.fromLTWH(0, 0, 1920, 960));
  });

  tearDown(() async {
    await subtitles.close();
    videoRect.dispose();
  });

  /// The picture in a [box]; under a player screen's controls [inset] when given.
  Widget picture(VideoAdjust adjust, {Key? key, ValueNotifier<double>? inset, Size box = _box}) {
    Widget child = PlayerMpvPicture(
      key: key,
      adjust: adjust,
      drawsSubtitles: _drawsOver(adjust),
      subtitleStyle: _style,
      fit: BoxFit.contain,
      subtitles: subtitles.stream,
      initialSubtitles: const ['Hello there', ''],
      videoRect: videoRect,
      child: const _Picture(),
    );
    if (inset != null) child = PlayerControlsInset(notifier: inset, child: child);
    return ProviderScope(
      overrides: [playbackEngineProvider.overrideWithValue(engine)],
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: SizedBox.fromSize(size: box, child: child)),
      ),
    );
  }

  /// The subtitle's text fill (the copy screen readers get; outline and shadow are paint only).
  Finder fill(String text) => find.byWidgetPredicate(
        (w) => w is Text && w.data == text && w.key == const ValueKey('player-subtitle-text'),
        description: 'the fill of "$text"',
      );

  testWidgets('tinted colors: the player draws the subtitle above the filter in the user style, libmpv stops',
      (tester) async {
    await tester.pumpWidget(picture(VideoAdjust.normal));
    final video = tester.state(find.byType(_Picture));
    expect(tester.layers.whereType<ColorFilterLayer>(), isEmpty);
    expect(find.text('Hello there'), findsNothing, reason: 'libmpv draws them at neutral colors');
    expect(engine.engineDrawsSubtitlesCalls, isEmpty);

    await tester.pumpWidget(picture(const VideoAdjust(brightness: 30, contrast: 20)));
    expect(tester.layers.whereType<ColorFilterLayer>(), hasLength(1));
    expect(engine.engineDrawsSubtitlesCalls, [false], reason: 'libmpv no longer burns them into the picture');
    expect(fill('Hello there'), findsOneWidget);
    // Outside the color filter, inside the always-present subtitle layer.
    expect(
      find.ancestor(of: fill('Hello there'), matching: find.byKey(const ValueKey('player-color-adjust'))),
      findsNothing,
    );
    expect(
      find.ancestor(of: fill('Hello there'), matching: find.byKey(const ValueKey('player-subtitle-layer'))),
      findsOneWidget,
    );
    final text = tester.widget<Text>(fill('Hello there'));
    expect(text.style!.color!.toARGB32(), 0xFFFFE14D);
    // 72 scaled pixels of a 720-high frame on a 360-high picture, in Flutter's em.
    expect(text.style!.fontSize, closeTo(72 * 0.5 * PlayerSubtitleLayer.emPerFontSize, 1e-9));
    final outline = tester.widgetList<Text>(find.text('Hello there')).where((t) => t.style?.foreground != null);
    expect(outline.map((t) => t.style!.foreground!.color.toARGB32()), contains(0xFF101010));
    // At the bottom of the frame, above libmpv's bottom margin.
    final bottom = tester.getBottomLeft(fill('Hello there')).dy;
    final frameBottom = tester.getBottomLeft(find.byType(PlayerMpvPicture)).dy;
    expect(bottom, lessThanOrEqualTo(frameBottom - PlayerSubtitleLayer.marginY * 0.5 + 0.01));
    expect(bottom, greaterThan(frameBottom - 40));
    expect(tester.state(find.byType(_Picture)), same(video));

    // New lines arrive while it draws them; another tint keeps it drawing without telling libmpv again.
    subtitles.add(['Second line', '']);
    await tester.pump();
    expect(fill('Second line'), findsOneWidget);
    await tester.pumpWidget(picture(const VideoAdjust(hue: 40)));
    expect(engine.engineDrawsSubtitlesCalls, [false]);
    expect(fill('Second line'), findsOneWidget);

    // Reset: libmpv draws them again, the layer is empty, the same video surface stays.
    await tester.pumpWidget(picture(VideoAdjust.normal));
    expect(tester.layers.whereType<ColorFilterLayer>(), isEmpty);
    expect(engine.engineDrawsSubtitlesCalls, [false, true]);
    expect(find.text('Second line'), findsNothing);
    expect(find.byKey(const ValueKey('player-subtitle-layer')), findsOneWidget);
    expect(tester.state(find.byType(_Picture)), same(video), reason: 'the toggles never remount the video');
  });

  testWidgets('lines that arrive while libmpv draws them show the moment the player takes over', (tester) async {
    await tester.pumpWidget(picture(VideoAdjust.normal));
    subtitles.add(['Latest line', '']);
    await tester.pump();
    expect(find.text('Latest line'), findsNothing);
    await tester.pumpWidget(picture(const VideoAdjust(saturation: -50)));
    expect(fill('Latest line'), findsOneWidget);
  });

  testWidgets('the secondary subtitle shows at the top of the frame', (tester) async {
    await tester.pumpWidget(picture(const VideoAdjust(gamma: 20)));
    subtitles.add(['Bottom', 'Top']);
    await tester.pump();
    expect(tester.getTopLeft(fill('Top')).dy, lessThan(tester.getTopLeft(fill('Bottom')).dy));
  });

  group('above the controls', () {
    const tint = VideoAdjust(contrast: 25);
    late ValueNotifier<double> inset;
    setUp(() => inset = ValueNotifier<double>(0));
    tearDown(() => inset.dispose());

    double bottomOf(WidgetTester tester, String text) => tester.getBottomLeft(fill(text)).dy;

    testWidgets('the line moves above the controls while they cover the frame, then drops back', (tester) async {
      await tester.pumpWidget(picture(tint, inset: inset));
      subtitles.add(['Bottom', 'Top']);
      await tester.pump();
      final resting = bottomOf(tester, 'Bottom');
      final top = tester.getTopLeft(fill('Top')).dy;
      final size = tester.widget<Text>(fill('Bottom')).style!.fontSize;

      // The frame fills the box (a landscape screen): the controls cover its bottom 100 points.
      inset.value = 100;
      await tester.pump();
      await tester.pump(DovoMotion.slow ~/ 2);
      final midway = bottomOf(tester, 'Bottom');
      expect(midway, inExclusiveRange(resting - 100, resting), reason: 'it moves with the controls');
      await tester.pump(DovoMotion.slow);
      expect(bottomOf(tester, 'Bottom'), closeTo(resting - 100, 0.01));
      expect(tester.getTopLeft(fill('Top')).dy, top, reason: 'the secondary line at the top stays');
      expect(tester.widget<Text>(fill('Bottom')).style!.fontSize, size, reason: 'only the place changes');

      // A new line while they show starts above them.
      subtitles.add(['Next', 'Top']);
      await tester.pump();
      expect(bottomOf(tester, 'Next'), closeTo(resting - 100, 0.01));

      inset.value = 0;
      await tester.pump();
      await tester.pump(DovoMotion.slow);
      expect(bottomOf(tester, 'Next'), closeTo(resting, 0.01));
    });

    testWidgets('a frame that ends above the controls (portrait) keeps its line in place', (tester) async {
      // A 2:1 video in a 360 × 720 box: the frame ends at 450, the controls start at 560.
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(picture(tint, inset: inset, box: const Size(360, 720)));
      final resting = bottomOf(tester, 'Hello there');
      inset.value = 160;
      await tester.pump();
      await tester.pump(DovoMotion.slow);
      expect(bottomOf(tester, 'Hello there'), resting);
      // Controls tall enough to reach the frame lift it by only what they cover of it.
      inset.value = 300;
      await tester.pump();
      await tester.pump(DovoMotion.slow);
      expect(bottomOf(tester, 'Hello there'), closeTo(resting - 30, 0.01));
    });
  });

  testWidgets('leaving the player while it draws the subtitles gives them back to libmpv', (tester) async {
    await tester.pumpWidget(picture(const VideoAdjust(brightness: -20)));
    expect(engine.engineDrawsSubtitlesCalls, [false]);
    await tester.pumpWidget(const SizedBox());
    expect(engine.engineDrawsSubtitlesCalls, [false, true]);
  });

  group('two pictures mounted at once (a player pushed over another)', () {
    const tinted = VideoAdjust(brightness: 30);

    Widget pictures({required bool lower, required bool upper, Key upperKey = const ValueKey('upper')}) {
      Widget one(Key key) => SizedBox(
            width: 320,
            height: 160,
            child: PlayerMpvPicture(
              key: key,
              adjust: tinted,
              drawsSubtitles: _drawsOver(tinted),
              subtitleStyle: _style,
              fit: BoxFit.contain,
              subtitles: subtitles.stream,
              initialSubtitles: const ['Hello there', ''],
              videoRect: videoRect,
              child: const _Picture(),
            ),
          );
      return ProviderScope(
        overrides: [playbackEngineProvider.overrideWithValue(engine)],
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              if (lower) one(const ValueKey('lower')),
              if (upper) one(upperKey),
            ],
          ),
        ),
      );
    }

    testWidgets('the upper one leaving keeps libmpv off while the lower one still draws them', (tester) async {
      await tester.pumpWidget(pictures(lower: true, upper: false));
      expect(engine.engineDrawsSubtitlesCalls, [false]);
      await tester.pumpWidget(pictures(lower: true, upper: true));
      expect(engine.engineDrawsSubtitlesCalls, [false], reason: 'already off; nothing to tell libmpv');

      // Popping the upper player disposes its picture: the lower one still draws them.
      await tester.pumpWidget(pictures(lower: true, upper: false));
      expect(engine.engineDrawsSubtitlesCalls.last, isFalse, reason: 'libmpv would draw every line twice');
      expect(engine.engineDrawsSubtitlesCalls, [false]);
      expect(fill('Hello there'), findsOneWidget);

      // The last one leaving gives them back.
      await tester.pumpWidget(const SizedBox());
      expect(engine.engineDrawsSubtitlesCalls, [false, true]);
    });

    testWidgets('a remount while tinted (the new picture mounts before the old one is disposed) keeps libmpv off',
        (tester) async {
      await tester.pumpWidget(pictures(lower: false, upper: true, upperKey: const ValueKey('a')));
      expect(engine.engineDrawsSubtitlesCalls, [false]);
      await tester.pumpWidget(pictures(lower: false, upper: true, upperKey: const ValueKey('b')));
      expect(engine.engineDrawsSubtitlesCalls.last, isFalse);
      expect(engine.engineDrawsSubtitlesCalls, [false]);
    });
  });

  test('only tinted text subtitles over libmpv\'s software picture are drawn by the player', () {
    const tinted = VideoAdjust(contrast: 10);
    expect(_drawsOver(tinted), isTrue);
    expect(_drawsOver(VideoAdjust.normal), isFalse, reason: 'neutral: libmpv keeps the file styling');
    // Picture subtitles have no text: libmpv keeps drawing them.
    expect(_drawsOver(tinted, tracks: _tracks.copyWith(selectedSubtitleTrackId: '2')), isFalse);
    expect(_drawsOver(tinted, tracks: _tracks.copyWith(selectedSecondarySubtitleTrackId: '2')), isFalse);
    // libmpv's GPU output applies the colors itself; Android's Flutter subtitle view is never tinted.
    expect(
      playerDrawsSubtitlesOverColors(
          viewportDrawsColors: false, engineDrawsSubtitles: true, adjust: tinted, tracks: _tracks),
      isFalse,
    );
    expect(
      playerDrawsSubtitlesOverColors(
          viewportDrawsColors: true, engineDrawsSubtitles: false, adjust: tinted, tracks: _tracks),
      isFalse,
    );
  });
}

class _Picture extends StatefulWidget {
  const _Picture();

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
