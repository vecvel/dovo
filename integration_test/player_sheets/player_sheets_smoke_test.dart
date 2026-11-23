// PLS-GATE simulator smoke (temporary; deleted after the run).
//
// Opens the player on the real app (hybrid engine), then works the ⋯, Settings, Queue and Stats
// sheets one at a time and checks that each live setting reaches the engine that plays.
//
// --dart-define=DV_MEDIA=<dir>  holds av/plain.mp4, sub/subbed.mp4 + subbed.srt, mkv/sample.mkv
// --dart-define=DV_SHOTS=<dir>  screenshot handshake folder served by the host loop

import 'dart:async';
import 'dart:io';

import 'package:dovo/main.dart' as app;
import 'package:dovo/app.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_engine/dovo_engine.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';

const String _media = String.fromEnvironment('DV_MEDIA');
const String _shots = String.fromEnvironment('DV_SHOTS');

void _log(String line) {
  // ignore: avoid_print
  print('DV_SMOKE $line');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('player sheets and live settings', (tester) async {
    expect(_media, isNotEmpty, reason: 'DV_MEDIA');
    var shotSeq = 0;

    Future<void> pumpUntil(bool Function() ok, {required String what, Duration timeout = const Duration(seconds: 20)}) async {
      final deadline = DateTime.now().add(timeout);
      while (true) {
        await tester.pump();
        if (ok()) return;
        if (DateTime.now().isAfter(deadline)) throw TestFailure('timed out waiting for $what');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    Future<void> idle(Duration d) async {
      final end = DateTime.now().add(d);
      while (DateTime.now().isBefore(end)) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    void noException(String step) {
      final e = tester.takeException();
      expect(e, isNull, reason: 'exception after $step: $e');
    }

    Future<void> shot(String name) async {
      await idle(const Duration(milliseconds: 400));
      noException('before screenshot $name');
      if (_shots.isEmpty) return;
      final seq = ++shotSeq;
      final tag = '${seq.toString().padLeft(2, '0')}_$name';
      final req = File('$_shots/req-$tag');
      final ack = File('$_shots/ack-$tag');
      File('${req.path}.tmp')
        ..writeAsStringSync(tag, flush: true)
        ..renameSync(req.path);
      await pumpUntil(ack.existsSync, what: 'screenshot $tag', timeout: const Duration(seconds: 30));
      noException('screenshot $name');
    }

    ProviderContainer container() => ProviderScope.containerOf(tester.element(find.byType(DovoApp)), listen: false);

    Future<void> tapFinder(Finder finder, {required String what}) async {
      await pumpUntil(() => finder.evaluate().isNotEmpty, what: what);
      await tester.ensureVisible(finder.first);
      await idle(const Duration(milliseconds: 250));
      try {
        // Scrolled into view again while waiting: a sheet whose content grows after the first
        // scroll (tracks arriving) leaves the target below the fold.
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (finder.hitTestable().evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) throw TestFailure('timed out waiting for hit-testable $what');
          await tester.ensureVisible(finder.first);
          await idle(const Duration(milliseconds: 200));
        }
      } on TestFailure {
        final scrollable = find.ancestor(of: finder.first, matching: find.byType(Scrollable));
        if (scrollable.evaluate().isNotEmpty) {
          final pos = tester.state<ScrollableState>(scrollable.first).position;
          _log('scroll ${pos.pixels.round()} of ${pos.maxScrollExtent.round()}, viewport ${pos.viewportDimension.round()}');
        }
        final centre = tester.getCenter(finder.first);
        final result = HitTestResult();
        tester.binding.hitTestInView(result, centre, tester.view.viewId);
        _log('not hit-testable: $what at ${centre.dx.round()},${centre.dy.round()} of ${tester.view.physicalSize / tester.view.devicePixelRatio}; '
            'hits ${result.path.take(8).map((e) => e.target.runtimeType).join(' > ')}');
        await shot('fail_${what.replaceAll(' ', '_')}');
        rethrow;
      }
      final g = await tester.startGesture(tester.getCenter(finder.hitTestable().first));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await g.up();
      await tester.pump();
      await idle(const Duration(milliseconds: 150));
      noException('tap $what');
    }

    Future<void> tapAtFraction(Finder slider, double f, {required String what}) async {
      await pumpUntil(() => slider.evaluate().isNotEmpty, what: what);
      await tester.ensureVisible(slider.first);
      await idle(const Duration(milliseconds: 250));
      final r = tester.getRect(slider.first);
      const inset = 10.0;
      final at = Offset(r.left + inset + (r.width - inset * 2) * f, r.center.dy);
      final g = await tester.startGesture(at);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await g.up();
      await tester.pump();
      await idle(const Duration(milliseconds: 150));
      noException('slider $what');
    }

    Finder iconButton(String tooltip) =>
        find.byWidgetPredicate((w) => w is DovoIconButton && w.tooltip == tooltip);
    Finder tile(String title) => find.byWidgetPredicate((w) => w is DovoListTile && w.title == title);
    Finder slider(String label) => find.byWidgetPredicate((w) => w is DovoSlider && w.semanticLabel == label);
    Finder chip(String label) => find.byWidgetPredicate((w) => w is DovoChoiceChip && w.label == label);

    /// The player sheets showing: active popup routes that carry a sheet header.
    Set<ModalRoute<Object?>> sheetRoutes() => {
          for (final e in find.byType(DovoSheetHeader).evaluate())
            if (ModalRoute.of(e) case final r? when r is PopupRoute && r.isActive && !r.animation!.isDismissed) r,
        };

    Future<void> oneSheet(String what) async {
      await pumpUntil(() {
        final routes = sheetRoutes();
        return routes.length == 1 && routes.first.animation!.status == AnimationStatus.completed;
      }, what: 'exactly one sheet ($what)');
      expect(sheetRoutes().length, 1, reason: 'one sheet at a time ($what)');
      noException('open $what');
    }

    Future<void> noSheet() async {
      await pumpUntil(() => sheetRoutes().isEmpty, what: 'sheets closed');
      await idle(const Duration(milliseconds: 200));
    }

    Future<void> closeSheet() async {
      final close = find.descendant(of: find.byType(DovoSheetHeader), matching: iconButton('Close'));
      await tapFinder(close.last, what: 'sheet close');
      await noSheet();
    }

    Future<void> showControls() async {
      final more = iconButton('More options');
      for (var i = 0; i < 4 && more.hitTestable().evaluate().isEmpty; i++) {
        final surface = find.byKey(const ValueKey('player-gesture-surface'));
        final c = tester.getCenter(surface);
        final g = await tester.startGesture(Offset(c.dx, c.dy));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await g.up();
        await idle(const Duration(milliseconds: 500));
      }
      await pumpUntil(() => more.hitTestable().evaluate().isNotEmpty, what: 'player controls');
    }

    Future<void> openMore() async {
      await showControls();
      await tapFinder(iconButton('More options'), what: 'More options');
      await oneSheet('⋯ Playback');
    }

    Future<void> openSettingsFromMore() async {
      await openMore();
      await tapFinder(tile('Settings'), what: 'Settings tile');
      await pumpUntil(() => find.byType(DovoSettingsPanel).evaluate().isNotEmpty, what: 'Settings panel');
      await oneSheet('Settings');
    }

    Future<void> settingsCategory(String title) async {
      final back = find.descendant(of: find.byType(DovoSettingsPanel), matching: iconButton('Back'));
      if (back.evaluate().isNotEmpty) await tapFinder(back, what: 'Settings back');
      await tapFinder(find.descendant(of: find.byType(DovoSettingsPanel), matching: tile(title)), what: '$title category');
      await idle(const Duration(milliseconds: 400));
    }

    PlayerState state() => container().read(playerControllerProvider);
    PlayerController ctrl() => container().read(playerControllerProvider.notifier);
    HybridPlaybackEngine engine() => container().read(playbackEngineProvider) as HybridPlaybackEngine;

    Future<String?> mpv(String name) async {
      final f = engine().getProperty<String>(name);
      String? v;
      var done = false;
      unawaited(f.then((x) {
        v = x;
        done = true;
      }, onError: (Object _) => done = true));
      await pumpUntil(() => done, what: 'mpv property $name');
      return v;
    }

    /// The colors reach the picture: drawn by the viewport (a color filter layer with the state's
    /// adjustments) where libmpv has no video equalizer, otherwise set on libmpv.
    Future<void> expectColors(bool drawsColors) async {
      final adjust = state().adjust;
      if (drawsColors) {
        final widget = tester.widget<PlayerColorAdjust>(find.byType(PlayerColorAdjust));
        expect(widget.adjust, adjust, reason: 'viewport colors follow the state');
        final layer = tester.renderObject(find.byKey(const ValueKey('player-color-adjust'))).debugLayer;
        expect(layer, isA<ColorFilterLayer>(), reason: 'the picture is filtered');
      } else {
        expect(double.parse((await mpv('brightness'))!).round(), adjust.brightness.round());
        expect(double.parse((await mpv('contrast'))!).round(), adjust.contrast.round());
      }
    }

    /// Drags the Settings content up; true when it had something to scroll and moved.
    Future<bool> scrollSettings(String where) async {
      final view = find.byKey(const ValueKey('player-settings-scroll'));
      final scroll = tester.state<ScrollableState>(find.descendant(of: view, matching: find.byType(Scrollable)).first);
      final before = scroll.position.pixels;
      final drag = await tester.startGesture(tester.getCenter(view));
      for (var i = 0; i < 10; i++) {
        await drag.moveBy(const Offset(0, -20));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      await drag.up();
      await idle(const Duration(milliseconds: 600));
      final max = scroll.position.maxScrollExtent;
      _log('$where Settings scroll ${before.round()} -> ${scroll.position.pixels.round()} of ${max.round()}');
      noException('scroll $where');
      expect(sheetRoutes().length, 1, reason: 'scrolling keeps the sheet open ($where)');
      if (max <= 0) return false;
      expect(scroll.position.pixels, greaterThan(before), reason: 'Settings scrolls ($where)');
      return true;
    }

    Future<void> openFile(String relative, String id) async {
      await container().read(queueControllerProvider.notifier).playFrom([
        MediaRef(id: 'pls-$id', title: 'Smoke $id', pathOrUri: '$_media/$relative'),
      ]);
      await pumpUntil(() => state().duration > Duration.zero && state().currentMediaRef?.id == 'pls-$id', what: 'open $id');
    }

    // ---- Launch and open the player on the MP4 without subtitles (AVPlayer).
    unawaited(app.main());
    await pumpUntil(() => find.byType(DovoHomeScreen).evaluate().isNotEmpty, what: 'Home', timeout: const Duration(seconds: 60));
    noException('launch');
    await container().read(queueControllerProvider.notifier).playFrom([
      const MediaRef(id: 'pls-plain', title: 'Smoke plain', pathOrUri: '$_media/av/plain.mp4'),
    ]);
    unawaited(GoRouter.of(tester.element(find.byType(DovoHomeScreen))).push('/player'));
    await pumpUntil(() => find.byType(DovoPlayerScreen).evaluate().isNotEmpty && state().duration > Duration.zero, what: 'player opened');
    await pumpUntil(() => engine().activeKind == PlaybackEngineKind.avPlayer, what: 'AVPlayer plays the MP4');
    _log('mp4 engine ${engine().activeKind}');
    await idle(const Duration(seconds: 1));
    noException('player open');
    await shot('player_portrait');

    // ---- ⋯ sheet: change speed while paused, then play.
    await ctrl().pause();
    await pumpUntil(() => !state().isPlaying, what: 'paused');
    await openMore();
    await shot('more_sheet_portrait');
    final pausedAt = state().position;
    await tapFinder(find.descendant(of: find.byType(DovoSegmentedControl<double>), matching: find.text('1.5x')), what: 'speed 1.5x');
    await pumpUntil(() => state().speed == 1.5, what: 'speed 1.5 in state');
    await idle(const Duration(milliseconds: 600));
    expect(state().isPlaying, isFalse, reason: 'speed change keeps it paused');
    expect((state().position - pausedAt).abs() < const Duration(milliseconds: 300), isTrue, reason: 'paused position held');
    await closeSheet();
    await ctrl().play();
    await pumpUntil(() => state().isPlaying, what: 'playing');
    await idle(const Duration(milliseconds: 600));
    final p0 = state().position;
    final sw = Stopwatch()..start();
    await idle(const Duration(seconds: 3));
    final rate = (state().position - p0).inMilliseconds / sw.elapsedMilliseconds;
    _log('speed 1.5 on ${engine().activeKind}: measured rate ${rate.toStringAsFixed(2)}');
    expect(rate, inInclusiveRange(1.25, 1.75), reason: 'plays at 1.5x after the paused change');

    // ---- Settings › Color: brightness and contrast hand the MP4 to libmpv at the same position.
    await openSettingsFromMore();
    await shot('settings_main_portrait');
    await settingsCategory('Color');
    await ctrl().pause();
    await pumpUntil(() => !state().isPlaying, what: 'paused before handoff');
    await idle(const Duration(milliseconds: 500));
    final beforeHandoff = state().position;
    await tapAtFraction(slider('Brightness'), 0.7, what: 'Brightness');
    await pumpUntil(() => state().adjust.brightness > 0, what: 'brightness in state');
    await pumpUntil(() => engine().activeKind == PlaybackEngineKind.mpv, what: 'handoff to libmpv', timeout: const Duration(seconds: 15));
    await idle(const Duration(seconds: 1));
    final afterHandoff = state().position;
    final drawsColors = container().read(playerViewportDrawsColorsProvider);
    _log('handoff: brightness state ${state().adjust.brightness.round()}, viewport draws colors $drawsColors; '
        'position ${beforeHandoff.inMilliseconds} -> ${afterHandoff.inMilliseconds} ms; playing ${state().isPlaying}');
    await expectColors(drawsColors);
    expect((afterHandoff - beforeHandoff).abs() < const Duration(milliseconds: 600), isTrue, reason: 'same position after handoff');
    expect(state().isPlaying, isFalse, reason: 'paused state carried');
    await tapAtFraction(slider('Contrast'), 0.3, what: 'Contrast');
    await pumpUntil(() => state().adjust.contrast < 0, what: 'contrast in state');
    await idle(const Duration(milliseconds: 500));
    _log('contrast state ${state().adjust.contrast.round()}');
    await expectColors(drawsColors);
    final mpvSpeed = await mpv('speed');
    _log('speed carried to libmpv: $mpvSpeed');
    expect(double.parse(mpvSpeed!), closeTo(1.5, 0.01));
    await shot('settings_color_portrait');

    // ---- Audio delay.
    await settingsCategory('Audio & Equalizer');
    await tapAtFraction(slider('Audio delay'), 0.6, what: 'Audio delay');
    await pumpUntil(() => state().audioDelay > Duration.zero, what: 'audio delay in state');
    await idle(const Duration(milliseconds: 400));
    final audioDelay = await mpv('audio-delay');
    _log('audio delay state ${state().audioDelay.inMilliseconds} ms mpv $audioDelay');
    expect((double.parse(audioDelay!) * 1000).round(), state().audioDelay.inMilliseconds);
    await shot('settings_audio_portrait');

    // ---- Playback: A-B loop.
    await settingsCategory('Playback');
    await ctrl().play();
    await pumpUntil(() => state().isPlaying, what: 'playing for A-B');
    await tapFinder(find.text('Set A'), what: 'Set A');
    await pumpUntil(() => state().abLoop != null, what: 'A set');
    await idle(const Duration(milliseconds: 2500));
    await tapFinder(find.text('Set B'), what: 'Set B');
    await pumpUntil(() => state().abLoop?.b != null, what: 'B set');
    final loop = state().abLoop!;
    final loopA = await mpv('ab-loop-a');
    final loopB = await mpv('ab-loop-b');
    _log('A-B loop state ${loop.a.inMilliseconds}-${loop.b!.inMilliseconds} ms mpv $loopA-$loopB');
    expect((double.parse(loopA!) * 1000).round(), closeTo(loop.a.inMilliseconds, 2));
    expect((double.parse(loopB!) * 1000).round(), closeTo(loop.b!.inMilliseconds, 2));
    var last = state().position;
    var wrapped = false;
    await pumpUntil(() {
      final now = state().position;
      if (now < last - const Duration(milliseconds: 500)) wrapped = true;
      last = now;
      return wrapped;
    }, what: 'A-B loop wraps', timeout: const Duration(seconds: 12));
    _log('A-B loop wrapped back to ${state().position.inMilliseconds} ms');
    await shot('settings_playback_portrait');
    await tapFinder(find.text('Clear'), what: 'Clear loop');
    await pumpUntil(() => state().abLoop == null, what: 'loop cleared');

    // ---- Video: aspect.
    await settingsCategory('Video');
    await tapFinder(find.descendant(of: find.byType(DovoSettingsPanel), matching: find.text('4:3')), what: 'aspect 4:3');
    await pumpUntil(() => state().transform.aspectOverride == '4:3', what: 'aspect in state');
    await idle(const Duration(milliseconds: 400));
    final box = tester.getSize(find.byKey(const ValueKey('player-aspect-box')));
    _log('aspect state ${state().transform.aspectOverride}, picture box ${box.width.round()}x${box.height.round()}');
    expect(box.width / box.height, closeTo(4 / 3, 0.01));
    await shot('settings_video_portrait');
    await closeSheet();

    // ---- Reopen Settings: the values are still there.
    await openSettingsFromMore();
    final panel = find.byType(DovoSettingsPanel);
    expect(find.descendant(of: panel, matching: find.textContaining('Aspect 4:3')), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.text('Adjusted')), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.textContaining('Delay +${state().audioDelay.inMilliseconds} ms')), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.textContaining('1.5x')), findsOneWidget);
    _log('reopened Settings: aspect, color, audio delay and speed persisted');
    await closeSheet();

    // ---- Queue and Stats as sheets, one at a time.
    await openMore();
    await tapFinder(tile('Queue'), what: 'Queue tile');
    await pumpUntil(() => find.byType(DovoQueueSheet).evaluate().isNotEmpty, what: 'Queue sheet');
    await oneSheet('Queue');
    await shot('queue_portrait');
    await closeSheet();
    await showControls();
    await tapFinder(iconButton('Stats for nerds (I)'), what: 'Stats');
    await pumpUntil(() => find.byType(DovoDiagnosticsOverlay).evaluate().isNotEmpty, what: 'Stats sheet');
    await oneSheet('Stats');
    await idle(const Duration(seconds: 1));
    await shot('stats_portrait');
    await closeSheet();

    // ---- The MP4 with an SRT next to it (libmpv): subtitle color and size, scrolling.
    await openFile('sub/subbed.mp4', 'subbed');
    await pumpUntil(() => engine().activeKind == PlaybackEngineKind.mpv, what: 'libmpv plays the subtitled MP4');
    await pumpUntil(() => state().tracks.subtitleTracks.isNotEmpty, what: 'sidecar subtitle track');
    if ((state().tracks.selectedSubtitleTrackId ?? 'no') == 'no') {
      await ctrl().setSubtitleTrack(state().tracks.subtitleTracks.first.id);
    }
    await ctrl().seek(const Duration(seconds: 3), mode: SeekMode.exact);
    await ctrl().play();
    await idle(const Duration(seconds: 1));
    _log('subbed mp4 engine ${engine().activeKind}, ${state().tracks.subtitleTracks.length} subtitle track(s)');
    await openSettingsFromMore();
    await settingsCategory('Subtitles');
    await tapFinder(chip('Yellow'), what: 'Yellow subtitles');
    await pumpUntil(() => state().subtitleStyle.fontColor == 0xFFFFE14D, what: 'subtitle color in state');
    await tapAtFraction(slider('Subtitle font size'), 0.75, what: 'Subtitle font size');
    await pumpUntil(() => state().subtitleStyle.fontSize > 60, what: 'subtitle size in state');
    await idle(const Duration(milliseconds: 500));
    final subColor = await mpv('sub-color');
    final subSize = await mpv('sub-font-size');
    _log('subtitle style state size ${state().subtitleStyle.fontSize.round()} mpv color $subColor size $subSize');
    expect(subColor!.toUpperCase(), contains('FFE14D'));
    expect(double.parse(subSize!).round(), state().subtitleStyle.fontSize.round());
    final subVisible = await mpv('sub-visibility');
    _log('libmpv draws the subtitles: sub-visibility $subVisible');
    expect(subVisible, anyOf('yes', 'true'), reason: 'libmpv renders the styled subtitles');
    await shot('settings_subtitles_portrait');
    _log('subtitle tracks ${[for (final t in state().tracks.subtitleTracks) t.id]}, selected ${state().tracks.selectedSubtitleTrackId}');
    // Scroll inside the Settings sheet: Subtitles fits a tall phone, then the longest category.
    if (!await scrollSettings('portrait Subtitles')) {
      await settingsCategory('Audio & Equalizer');
      if (await scrollSettings('portrait Audio & Equalizer')) await shot('settings_audio_scrolled_portrait');
      await settingsCategory('Subtitles');
    } else {
      await shot('settings_subtitles_scrolled_portrait');
    }
    await closeSheet();
    await openSettingsFromMore();
    await settingsCategory('Subtitles');
    final yellow = tester.widget<DovoChoiceChip>(chip('Yellow'));
    expect(yellow.selected, isTrue, reason: 'subtitle color persisted');
    expect(find.descendant(of: find.byType(DovoSettingsPanel), matching: find.text('${state().subtitleStyle.fontSize.round()} pt')),
        findsOneWidget);
    _log('reopened Subtitles: color and size persisted');
    await closeSheet();
    // The styled subtitle on the picture (colors reset so the yellow reads as chosen).
    await ctrl().setVideoAdjust(VideoAdjust.normal);
    await ctrl().pause();
    await ctrl().seek(const Duration(seconds: 5), mode: SeekMode.exact);
    await idle(const Duration(seconds: 1));
    await shot('subtitles_on_video_portrait');

    // ---- Landscape: every sheet again.
    await PlayerOrientation.rotateNext(Orientation.portrait);
    await pumpUntil(() => tester.view.physicalSize.width > tester.view.physicalSize.height, what: 'landscape', timeout: const Duration(seconds: 10));
    await idle(const Duration(seconds: 1));
    noException('rotate to landscape');
    await shot('player_landscape');
    await openMore();
    await shot('more_sheet_landscape');
    await closeSheet();
    await openSettingsFromMore();
    await shot('settings_main_landscape');
    await settingsCategory('Subtitles');
    await tapFinder(chip('Cyan'), what: 'Cyan subtitles');
    await pumpUntil(() => state().subtitleStyle.fontColor == 0xFF7FE6F2, what: 'cyan in state');
    final cyan = await mpv('sub-color');
    expect(cyan!.toUpperCase(), contains('7FE6F2'));
    await shot('settings_subtitles_landscape');
    expect(await scrollSettings('landscape Subtitles'), isTrue, reason: 'the Settings sheet scrolls in landscape');
    await closeSheet();
    await openMore();
    await tapFinder(tile('Queue'), what: 'Queue tile (landscape)');
    await pumpUntil(() => find.byType(DovoQueueSheet).evaluate().isNotEmpty, what: 'Queue sheet (landscape)');
    await oneSheet('Queue landscape');
    await shot('queue_landscape');
    await closeSheet();
    await showControls();
    await tapFinder(iconButton('Stats for nerds (I)'), what: 'Stats (landscape)');
    await oneSheet('Stats landscape');
    await idle(const Duration(seconds: 1));
    await shot('stats_landscape');
    await closeSheet();

    // ---- MKV (libmpv): speed from Settings while paused, then play.
    await openFile('mkv/sample.mkv', 'mkv');
    await pumpUntil(() => engine().activeKind == PlaybackEngineKind.mpv, what: 'libmpv plays the MKV');
    await ctrl().pause();
    await pumpUntil(() => !state().isPlaying, what: 'mkv paused');
    await openSettingsFromMore();
    await settingsCategory('Playback');
    await tapAtFraction(slider('Playback speed'), 0.0, what: 'Playback speed min');
    await pumpUntil(() => state().speed < 1.0, what: 'mkv slow speed in state');
    final mkvSpeed = await mpv('speed');
    _log('mkv speed state ${state().speed} mpv $mkvSpeed, playing ${state().isPlaying}');
    expect(double.parse(mkvSpeed!), closeTo(state().speed, 0.01));
    expect(state().isPlaying, isFalse);
    await shot('mkv_settings_playback_landscape');
    await closeSheet();
    await ctrl().play();
    await pumpUntil(() => state().isPlaying, what: 'mkv playing');
    await idle(const Duration(milliseconds: 600));
    final m0 = state().position;
    final msw = Stopwatch()..start();
    await idle(const Duration(seconds: 3));
    final mkvRate = (state().position - m0).inMilliseconds / msw.elapsedMilliseconds;
    _log('mkv measured rate ${mkvRate.toStringAsFixed(2)} at ${state().speed}');
    expect(mkvRate, closeTo(state().speed, 0.2));

    // ---- Back to portrait, reset what was changed, leave.
    await PlayerOrientation.toggle(Orientation.landscape);
    await pumpUntil(() => tester.view.physicalSize.width < tester.view.physicalSize.height, what: 'portrait', timeout: const Duration(seconds: 10));
    await idle(const Duration(seconds: 1));
    await shot('player_portrait_end');
    await ctrl().setSpeed(1.0);
    await ctrl().setVideoAdjust(VideoAdjust.normal);
    await ctrl().setAudioDelay(Duration.zero);
    await ctrl().setSubtitleStyle(SubtitleStyle.normal);
    await ctrl().setVideoTransform(state().transform.copyWith(aspectOverride: null));
    await ctrl().pause();
    await idle(const Duration(milliseconds: 500));
    noException('end');
    _log('PASS');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
