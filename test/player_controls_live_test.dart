// PLS-02: every control in the player's Settings sheet and ⋯ sheet reaches the engine the moment it
// is used (playing or paused) and the sheet shows the new value; the viewport draws the colors where
// libmpv can't.

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/player/player_options.dart' show playerSleepTimerProvider, SleepTimerKind;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/rendering.dart' show ColorFilterLayer;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_test_utils.dart' show localRef;
import 'tooltip_finder.dart';

/// The fake engine, recording every setting call.
class _Recording extends FakePlaybackEngine {
  final List<String> calls = [];

  void _log(String c) => calls.add(c);

  @override
  Future<void> setVolume(double percent) async {
    _log('volume:${percent.round()}');
    await super.setVolume(percent);
  }

  @override
  Future<void> setMuted(bool muted) async {
    _log('muted:$muted');
    await super.setMuted(muted);
  }

  @override
  Future<void> setSpeed(double speed) async {
    _log('speed:$speed');
    await super.setSpeed(speed);
  }

  @override
  Future<void> setVideoTransform(VideoTransform t) async {
    _log('transform:${t.aspectOverride}:${t.zoom}');
    await super.setVideoTransform(t);
  }

  @override
  Future<void> setHwdec(HwdecMode mode) async => _log('hwdec:${mode.mpvValue}');

  @override
  Future<void> setVideoAdjust(VideoAdjust adjust) async {
    _log('adjust:${adjust.brightness.round()}/${adjust.contrast.round()}/${adjust.saturation.round()}/'
        '${adjust.gamma.round()}/${adjust.hue.round()}');
    await super.setVideoAdjust(adjust);
  }

  @override
  Future<void> setAudioFilters(AudioFilter filter) async {
    _log('filter:${filter.equalizerBands.first.gain}:${filter.nightModeDrc}:${filter.loudnessNormalization}');
    await super.setAudioFilters(filter);
  }

  @override
  Future<void> setAudioDelay(Duration delay) async {
    _log('audioDelay:${delay.inMilliseconds}');
    await super.setAudioDelay(delay);
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    _log('subDelay:${delay.inMilliseconds}');
    await super.setSubtitleDelay(delay);
  }

  @override
  Future<void> setSubtitleStyle(SubtitleStyle style) async {
    _log('style:${style.fontSize.round()}:${style.borderSize}:${style.fontColor.toRadixString(16)}:'
        '${style.backgroundColor.toRadixString(16)}:${style.verticalPosition}');
    await super.setSubtitleStyle(style);
  }

  @override
  Future<void> setSubtitleTrack(String? id) async {
    _log('subtitle:$id');
    await super.setSubtitleTrack(id);
  }

  @override
  Future<void> setAbLoop(Duration? a, Duration? b) async {
    _log('ab:${a?.inSeconds}-${b?.inSeconds}');
    await super.setAbLoop(a, b);
  }
}

Future<_Recording> _pumpPlaying(WidgetTester tester, {bool dynamics = true, bool paused = false}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final engine = _Recording();
  await engine.initialize();
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(SessionRepository(prefs)),
        libraryRepositoryProvider.overrideWithValue(LibraryRepository(prefs)),
        playerAudioDynamicsProvider.overrideWithValue(dynamics),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DovoTheme.darkTheme,
        home: const DovoPlayerScreen(),
      ),
    ),
  );
  final container = ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));
  await container.read(queueControllerProvider.notifier).playFrom([localRef('/videos/a.mkv')]);
  await _settle(tester);
  if (paused) {
    await container.read(playerControllerProvider.notifier).pause();
    await _settle(tester);
  }
  engine.calls.clear();
  return engine;
}

/// Small steps only: the player's spinners animate forever.
Future<void> _settle(WidgetTester tester, {int frames = 5}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(tester.takeException(), isNull);
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(DovoPlayerScreen)));

Finder _inSettings(Finder f) => find.descendant(of: find.byType(DovoPlayerOptionsPanel), matching: f);

Finder _slider(String label) => find.byWidgetPredicate((w) => w is DovoSlider && w.semanticLabel == label);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _settle(tester, frames: 3);
  await tester.tap(finder);
  await _settle(tester, frames: 3);
}

/// Moves a slider the way a drag does: through its onChanged.
Future<void> _slide(WidgetTester tester, String label, double value) async {
  final finder = _slider(label);
  await tester.ensureVisible(finder.first);
  tester.widget<DovoSlider>(finder.first).onChanged!(value);
  await _settle(tester, frames: 2);
}

Future<void> _openSettings(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.comma);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await _settle(tester);
  expect(find.byType(DovoPlayerOptionsPanel), findsOneWidget);
}

Future<void> _category(WidgetTester tester, String name) async {
  final back = _inSettings(find.bySemanticsLabel('Back to settings'));
  if (back.evaluate().isNotEmpty) await _tap(tester, _inSettings(find.tooltip('Back')));
  await _tap(tester, _inSettings(find.text(name)));
}

void main() {
  group('Settings sheet', () {
    for (final paused in [false, true]) {
      final when = paused ? 'paused' : 'playing';

      testWidgets('Video and Color controls reach the engine at once ($when)', (tester) async {
        final engine = await _pumpPlaying(tester, paused: paused);
        await _openSettings(tester);

        await _category(tester, 'Video');
        await _tap(tester, _inSettings(find.text('4:3')));
        await _tap(tester, _inSettings(find.text('Software')));
        await _slide(tester, 'Zoom', 1.5);
        expect(engine.calls, ['transform:4:3:1.0', 'hwdec:no', 'transform:4:3:1.5']);
        expect(_inSettings(find.text('150%')), findsOneWidget);

        engine.calls.clear();
        await _category(tester, 'Color');
        await _slide(tester, 'Brightness', 20);
        await _slide(tester, 'Contrast', -10);
        await _slide(tester, 'Saturation', 30);
        await _slide(tester, 'Gamma', 15);
        await _slide(tester, 'Hue', -40);
        expect(engine.calls, [
          'adjust:20/0/0/0/0',
          'adjust:20/-10/0/0/0',
          'adjust:20/-10/30/0/0',
          'adjust:20/-10/30/15/0',
          'adjust:20/-10/30/15/-40',
        ]);
        expect(_inSettings(find.text('+20')), findsOneWidget);
        await _tap(tester, _inSettings(find.text('Reset colors')));
        expect(engine.calls.last, 'adjust:0/0/0/0/0');
        expect(_container(tester).read(playerControllerProvider).adjust.brightness, 0);
        // Paused stays paused.
        expect(_container(tester).read(playerControllerProvider).isPlaying, !paused);
        await engine.dispose();
      });

      testWidgets('Audio and Subtitles controls reach the engine at once ($when)', (tester) async {
        final engine = await _pumpPlaying(tester, paused: paused);
        await _openSettings(tester);

        await _category(tester, 'Audio & Equalizer');
        await _slide(tester, 'Audio delay', 250);
        await _tap(tester, _inSettings(find.text('Rock')));
        await _slide(tester, '31 hertz', -3);
        await _tap(tester, _inSettings(find.text('Night mode')));
        await _tap(tester, _inSettings(find.text('Loudness normalization')));
        expect(engine.calls, [
          'audioDelay:250',
          'filter:4.5:false:false',
          'filter:-3.0:false:false',
          'filter:-3.0:true:false',
          'filter:-3.0:true:true',
        ]);
        expect(_inSettings(find.text('+250 ms')), findsOneWidget);

        engine.calls.clear();
        await _category(tester, 'Subtitles');
        await _slide(tester, 'Subtitle delay', -500);
        await _slide(tester, 'Subtitle font size', 70);
        await _slide(tester, 'Subtitle outline', 1);
        await _tap(tester, _inSettings(find.text('Yellow')));
        await _tap(tester, _inSettings(find.text('Dark box')));
        await _slide(tester, 'Subtitle position', 80);
        expect(engine.calls, [
          'subDelay:-500',
          'style:70:3.0:ffffffff:0:100',
          'style:70:1.0:ffffffff:0:100',
          'style:70:1.0:ffffe14d:0:100',
          'style:70:1.0:ffffe14d:a0000000:100',
          'style:70:1.0:ffffe14d:a0000000:80',
        ]);
        expect(_inSettings(find.text('20% up')), findsOneWidget);
        await _tap(tester, _inSettings(find.text('Reset subtitle style')));
        expect(engine.calls.last, 'style:55:3.0:ffffffff:0:100');
        await engine.dispose();
      });
    }

    testWidgets('Settings is for tuning: no subtitle track, speed or A-B loop (they are on the bar and in ⋯)',
        (tester) async {
      final engine = await _pumpPlaying(tester);
      await _openSettings(tester);
      expect(_inSettings(find.text('Playback')), findsNothing);
      for (final category in ['Video', 'Color', 'Audio & Equalizer', 'Subtitles', 'Keyboard Shortcuts']) {
        expect(_inSettings(find.text(category)), findsOneWidget, reason: category);
      }
      // Touch screens keep the double-tap step on the main page.
      expect(_inSettings(find.text('Double-tap to seek')), findsOneWidget);
      expect(_slider('Playback speed'), findsNothing);
      expect(_inSettings(find.textContaining('A-B')), findsNothing);
      expect(_inSettings(find.text('Set A')), findsNothing);

      await _category(tester, 'Subtitles');
      expect(_inSettings(find.text('Track')), findsNothing);
      expect(_inSettings(find.byType(DovoDropdown<String>)), findsNothing);
      for (final section in ['Delay', 'Font size', 'Outline', 'Text color', 'Background', 'Position']) {
        expect(_inSettings(find.text(section)), findsOneWidget, reason: section);
      }
      expect(_inSettings(find.text('Reset subtitle style')), findsOneWidget);
      await engine.dispose();
    });

    testWidgets('on a desktop the Settings page lists only the categories', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final engine = await _pumpPlaying(tester);
        await _openSettings(tester);
        expect(_inSettings(find.text('Double-tap to seek')), findsNothing);
        expect(_inSettings(find.byType(DovoListTile)), findsNWidgets(5));
        await engine.dispose();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('night mode and loudness are offered only where the engine can do them', (tester) async {
      final engine = await _pumpPlaying(tester, dynamics: false);
      await _openSettings(tester);
      await _category(tester, 'Audio & Equalizer');
      expect(_inSettings(find.text('10-band equalizer')), findsOneWidget);
      expect(_inSettings(find.text('Night mode')), findsNothing);
      expect(_inSettings(find.text('Loudness normalization')), findsNothing);
      await engine.dispose();
    });
  });

  group('⋯ sheet', () {
    testWidgets('volume, speed, loop and the sleep timer apply at once', (tester) async {
      final engine = await _pumpPlaying(tester);
      await tester.tap(find.tooltip('More options'));
      await _settle(tester);

      final volume = find.byWidgetPredicate((w) => w is DovoSlider && (w.semanticLabel ?? '').contains('olume'));
      tester.widget<DovoSlider>(volume.first).onChanged!(140);
      await _settle(tester, frames: 2);
      await _tap(tester, find.text('1.25x'));
      await _tap(tester, find.text('A–B'));
      await _tap(tester, find.byKey(const ValueKey('player-sheet-set-b')));
      await _tap(tester, find.text('30 min'));
      expect(engine.calls.first, 'volume:140');
      expect(engine.calls, contains('speed:1.25'));
      expect(engine.calls.where((c) => c.startsWith('ab:')), hasLength(2));
      final state = _container(tester).read(playerControllerProvider);
      expect(state.volume, 140);
      expect(state.speed, 1.25);
      expect(state.abLoop, isNotNull);
      final sleep = _container(tester).read(playerSleepTimerProvider);
      expect(sleep.kind, SleepTimerKind.minutes);
      expect(sleep.minutes, 30);
      expect(find.byKey(const ValueKey('player-sheet-sleep-status')), findsOneWidget);
      await _tap(tester, find.text('Off').last);
      await engine.dispose();
    });

    testWidgets('rotate view turns the picture on screen', (tester) async {
      final engine = await _pumpPlaying(tester);
      await tester.tap(find.tooltip('More options'));
      await _settle(tester);
      await _tap(tester, find.byKey(const ValueKey('player-sheet-rotate')));
      expect(tester.widget<RotatedBox>(find.byKey(const ValueKey('player-view-rotation'))).quarterTurns, 1);
      await engine.dispose();
    });
  });

  group('PlayerController', () {
    testWidgets('speed set while paused is kept and played at', (tester) async {
      final engine = await _pumpPlaying(tester, paused: true);
      final ctrl = _container(tester).read(playerControllerProvider.notifier);
      await ctrl.setSpeed(1.5);
      await ctrl.setSpeedDelta(0.1);
      await _settle(tester, frames: 2);
      expect(engine.calls, ['speed:1.5', 'speed:1.6']);
      expect(_container(tester).read(playerControllerProvider).speed, 1.6);
      expect(_container(tester).read(playerControllerProvider).isPlaying, isFalse);
      await engine.dispose();
    });
  });

  group('colors drawn by the viewport', () {
    List<double> apply(List<double> m, List<double> rgb) => [
          for (var r = 0; r < 3; r++) m[r * 5] * rgb[0] + m[r * 5 + 1] * rgb[1] + m[r * 5 + 2] * rgb[2] + m[r * 5 + 4] / 255,
        ];

    test('neutral is the identity', () {
      final m = playerColorMatrix(VideoAdjust.normal);
      expect(m, [1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0]);
    });

    test('brightness lifts, contrast spreads, saturation greys, gamma bends mid tones, hue turns', () {
      expect(apply(playerColorMatrix(const VideoAdjust(brightness: 20)), [0.5, 0.5, 0.5]), everyElement(closeTo(0.7, 1e-9)));
      expect(apply(playerColorMatrix(const VideoAdjust(contrast: 100)), [0.75, 0.75, 0.75]), everyElement(closeTo(1.0, 1e-9)));
      expect(apply(playerColorMatrix(const VideoAdjust(contrast: 100)), [0.5, 0.5, 0.5]), everyElement(closeTo(0.5, 1e-9)));
      final grey = apply(playerColorMatrix(const VideoAdjust(saturation: -100)), [1, 0, 0]);
      expect(grey, everyElement(closeTo(0.2126, 1e-9)));
      expect(apply(playerColorMatrix(const VideoAdjust(gamma: 50)), [0.5, 0.5, 0.5]).first, greaterThan(0.5));
      expect(apply(playerColorMatrix(const VideoAdjust(gamma: -50)), [0.5, 0.5, 0.5]).first, lessThan(0.5));
      // A hue turn keeps grey grey and moves red away from red.
      expect(apply(playerColorMatrix(const VideoAdjust(hue: 50)), [0.4, 0.4, 0.4]), everyElement(closeTo(0.4, 1e-6)));
      final red = apply(playerColorMatrix(const VideoAdjust(hue: 100)), [1, 0, 0]);
      expect(red[0], lessThan(0.5));
    });

    testWidgets('PlayerColorAdjust filters only while the colors are adjusted, without remounting the picture',
        (tester) async {
      Widget at(VideoAdjust adjust) => Directionality(
            textDirection: TextDirection.ltr,
            child: PlayerColorAdjust(adjust: adjust, child: const _Picture()),
          );
      await tester.pumpWidget(at(VideoAdjust.normal));
      expect(tester.layers.whereType<ColorFilterLayer>(), isEmpty);
      final picture = tester.state(find.byType(_Picture));

      await tester.pumpWidget(at(const VideoAdjust(gamma: 10)));
      expect(tester.layers.whereType<ColorFilterLayer>(), hasLength(1));
      expect(tester.state(find.byType(_Picture)), same(picture));

      await tester.pumpWidget(at(const VideoAdjust(brightness: 50)));
      expect(tester.layers.whereType<ColorFilterLayer>(), hasLength(1));

      await tester.pumpWidget(at(VideoAdjust.normal));
      expect(tester.layers.whereType<ColorFilterLayer>(), isEmpty);
      expect(tester.state(find.byType(_Picture)), same(picture), reason: 'Reset keeps the same video surface');
    });

    test('where the viewport draws the colors, libmpv leaves the bars transparent so they stay black', () {
      expect(playerMpvFill(drawsColors: true), const Color(0x00000000));
      expect(playerMpvFill(drawsColors: false), const Color(0xFF000000));
      // The matrix's alpha row is the identity: transparent bars stay transparent whatever the colors.
      final m = playerColorMatrix(const VideoAdjust(brightness: 50, contrast: -100, hue: 30, saturation: 40, gamma: 20));
      expect(m.sublist(15, 20), [0, 0, 0, 1, 0]);
    });

    test('libmpv draws the subtitles in the chosen style; the Flutter subtitle view shows only without it', () {
      // The engine renders with libass wherever it has fonts (not Android), so the subtitle color,
      // size, outline, box and position reach the screen; media_kit's plain view would show each
      // line a second time in white.
      expect(MpvPlaybackEngine.drawsSubtitles, isTrue);
      expect(playerSubtitleView(engineDrawsSubtitles: true).visible, isFalse);
      expect(playerSubtitleView(engineDrawsSubtitles: false).visible, isTrue);
    });
  });
}

class _Picture extends StatefulWidget {
  const _Picture();

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  @override
  Widget build(BuildContext context) => const SizedBox(width: 10, height: 10);
}
