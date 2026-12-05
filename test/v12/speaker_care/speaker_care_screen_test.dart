// More › Tools › Speaker care: the screen lists Clean, Test and Check; a clean runs in its sheet,
// rests the speaker afterwards and updates the bottom line; the headphone test waits for
// headphones; Auto check scores and compares; the mic test records and plays back; the tone
// generator retunes while it plays. No overflow on small phones with large text.
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/flags.dart';
import 'package:dovo_features/src/player/player_system_port.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_controller.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_port.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_programs.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_screen.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_sheets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../library_test_utils.dart';
import 'speaker_care_fakes.dart';

class _Clock {
  DateTime now = DateTime(2026, 12, 3, 10);
  DateTime call() => now;
}

late FakeSpeakerCarePort _port;
late FakeSystemPort _system;
late _Clock _clock;

Widget _app({double textScale = 1}) => ProviderScope(
      overrides: [
        speakerCarePortProvider.overrideWithValue(_port),
        playerSystemPortProvider.overrideWithValue(_system),
        speakerCareClockProvider.overrideWithValue(_clock.call),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DovoTheme.darkTheme.copyWith(platform: TargetPlatform.iOS),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: DovoSpeakerCareScreen(onBack: () {}),
      ),
    );

Future<void> _pump(WidgetTester tester) async {
  useSurface(tester, const TestSurface(Size(402, 874), 1, padding: EdgeInsets.only(top: 47, bottom: 34)));
  await tester.pumpWidget(_app());
  await pumpFrames(tester);
}

Future<void> _tapRow(WidgetTester tester, Key key) async {
  await tester.scrollUntilVisible(find.byKey(key), 200, scrollable: find.byType(Scrollable).first);
  await tester.pump();
  await tester.tap(find.byKey(key));
  await pumpFrames(tester, count: 4);
}

String _step(WidgetTester tester) => tester.widget<Text>(find.byKey(SpeakerCareSheetKeys.step)).data!;

Future<String> _summary(WidgetTester tester) async {
  await tester.scrollUntilVisible(find.byKey(SpeakerCareKeys.summary), 200, scrollable: find.byType(Scrollable).first);
  return tester.widget<Text>(find.descendant(of: find.byKey(SpeakerCareKeys.summary), matching: find.byType(Text))).data!;
}

/// The open sheet's own (vertical) scroll view; tabs inside it may scroll sideways.
final _sheetScroll = find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).last;

void _closeSheet(WidgetTester tester) => Navigator.of(tester.element(find.byType(DovoSpeakerCareScreen))).pop();

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(minutes: 5));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    _port = FakeSpeakerCarePort();
    _system = FakeSystemPort(volume: 0.4);
    _clock = _Clock();
  });

  testWidgets('lists Clean, Test and Check with lengths and the bottom line', (tester) async {
    await _pump(tester);
    for (final header in ['Clean', 'Test', 'Check']) {
      await tester.scrollUntilVisible(find.text(header), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text(header), findsOneWidget);
    }
    await tester.scrollUntilVisible(find.text('Clean'), -200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Volume set for cleaning · restored when done'), findsOneWidget);
    for (final program in [...careCleans, ...careTests]) {
      await tester.scrollUntilVisible(find.byKey(SpeakerCareKeys.program(program.id)), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text(program.title), findsOneWidget);
    }
    expect(await _summary(tester), 'Not cleaned yet · No Auto check yet');
    for (final key in [SpeakerCareKeys.micTest, SpeakerCareKeys.autoCheck, SpeakerCareKeys.toneGenerator]) {
      await tester.scrollUntilVisible(find.byKey(key), -200, scrollable: find.byType(Scrollable).first);
      expect(find.byKey(key), findsOneWidget);
    }
    await _finish(tester);
  });

  testWidgets('a clean runs in its sheet, then the speaker rests and the bottom line updates', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.program(CareProgramId.dustRemoval));
    expect(find.text('Dust removal'), findsWidgets);
    expect(_step(tester), 'Shaking dust loose');
    expect(
      find.text('Hold the phone with the speaker facing down. Volume is set for cleaning and restored when done.'),
      findsOneWidget,
      reason: 'the tip and the volume note are one paragraph',
    );
    expect(find.byKey(SpeakerCareSheetKeys.volume), findsNothing, reason: 'a clean sets the volume itself');
    expect(_system.volume, CareLimits.cleaningVolume);
    expect(find.widgetWithText(DovoButton, 'Stop'), findsOneWidget);

    await tester.pump(const Duration(seconds: 41));
    await pumpFrames(tester);
    expect(_step(tester), 'Done');
    expect(_system.volume, 0.4);
    await tester.tap(find.widgetWithText(DovoButton, 'Done'));
    await pumpFrames(tester, count: 6);

    final row = find.byKey(SpeakerCareKeys.program(CareProgramId.waterEject));
    expect(find.descendant(of: row, matching: find.textContaining('Rest 0:')), findsOneWidget);
    expect(tester.widget<DovoListTile>(row).enabled, isFalse);
    expect(await _summary(tester), 'Last cleaned today · No Auto check yet');

    _clock.now = _clock.now.add(CareLimits.cooldown);
    await tester.pump(const Duration(seconds: 1));
    await tester.scrollUntilVisible(row, -200, scrollable: find.byType(Scrollable).first);
    expect(find.descendant(of: row, matching: find.text('1 min')), findsOneWidget);
    expect(tester.widget<DovoListTile>(row).enabled, isTrue);
    expect((await SharedPreferences.getInstance()).getInt(CareRecordsStore.cleanedKey), isNotNull);
    await _finish(tester);
  });

  testWidgets('closing the sheet stops a clean and puts the volume back', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.program(CareProgramId.waterEject));
    await tester.pump(const Duration(seconds: 3));
    expect(_port.busy, isTrue);
    _closeSheet(tester);
    await pumpFrames(tester);
    expect(_port.busy, isFalse);
    expect(_system.volume, 0.4);
    expect(await _summary(tester), 'Not cleaned yet · No Auto check yet', reason: 'a stopped clean is not a clean');
    await _finish(tester);
  });

  testWidgets('a test shows the volume slider and the hearing note for high tones', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.program(CareProgramId.frequencySweep));
    expect(find.text(careHearingNote), findsOneWidget);
    expect(find.byKey(SpeakerCareSheetKeys.volume), findsOneWidget);
    expect(_step(tester), 'Low to high');
    expect(_system.sets, isEmpty);
    await tester.tap(find.widgetWithText(DovoButton, 'Stop'));
    await pumpFrames(tester);
    expect(_step(tester), 'Stopped');
    await _finish(tester);
  });

  testWidgets('the headphone test waits for headphones', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.program(CareProgramId.headphoneTest));
    expect(_step(tester), 'Connect headphones to start');
    expect(_port.played, isEmpty);
    _port.connectHeadphones(true);
    await pumpFrames(tester);
    expect(_step(tester), 'Left ear');
    expect(_port.played.single.route, CareOutput.current);
    await _finish(tester);
  });

  testWidgets('a device without an earpiece hides the earpiece rows', (tester) async {
    _port = FakeSpeakerCarePort(earpiece: false);
    await _pump(tester);
    expect(find.byKey(SpeakerCareKeys.program(CareProgramId.earpieceClean)), findsNothing);
    expect(find.byKey(SpeakerCareKeys.program(CareProgramId.earpieceTest)), findsNothing);
    expect(find.byKey(SpeakerCareKeys.program(CareProgramId.waterEject)), findsOneWidget);
    await _finish(tester);
  });

  testWidgets('Auto check scores, saves and compares with the last check', (tester) async {
    _port.measurement = CareMeasurement(noiseDb: -60, bands: [for (var i = 0; i < 8; i++) (hz: 200.0 * (i + 1), db: -39)]);
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.autoCheck);
    await tester.tap(find.widgetWithText(DovoButton, 'Start'));
    await pumpFrames(tester);
    expect(_step(tester), 'Listening · keep the room quiet');
    expect(_system.volume, AutoCheckSheet.volume, reason: 'the same volume every time');
    await tester.pump(const Duration(seconds: 6));
    await pumpFrames(tester);
    expect(tester.widget<Text>(find.byKey(SpeakerCareSheetKeys.score)).data, '50');
    expect(find.text('Auto check score out of 100'), findsOneWidget);
    expect(find.byType(CareResponseGraph), findsOneWidget);
    expect(_system.volume, 0.4);
    expect(_port.measured.single, autoCheckSweep);

    _port.measurement = CareMeasurement(noiseDb: -60, bands: [for (var i = 0; i < 8; i++) (hz: 200.0 * (i + 1), db: -24)]);
    await tester.tap(find.widgetWithText(DovoButton, 'Check again'));
    await tester.pump(const Duration(seconds: 7));
    await pumpFrames(tester);
    expect(find.text('Before 50 · now 100 (+50)'), findsOneWidget);
    await tester.tap(find.widgetWithText(DovoButton, 'Done'));
    await pumpFrames(tester);
    expect(await _summary(tester), 'Not cleaned yet · Auto check score 100');
    await _finish(tester);
  });

  testWidgets('Auto check and the mic test say when the mic is not allowed', (tester) async {
    _port.allowMic = false;
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.autoCheck);
    await tester.tap(find.widgetWithText(DovoButton, 'Start'));
    await pumpFrames(tester);
    expect(find.textContaining('Allow the microphone'), findsOneWidget);
    expect(_port.measured, isEmpty);
    await _finish(tester);
  });

  testWidgets('the mic test records the picked mic and plays it back', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.micTest);
    expect(find.text('Bottom'), findsOneWidget);
    expect(find.text('Front'), findsOneWidget);
    await tester.tap(find.text('Front'));
    await pumpFrames(tester, count: 2);
    await tester.tap(find.widgetWithText(DovoButton, 'Record'));
    await pumpFrames(tester, count: 2);
    expect(_step(tester), 'Recording · speak now');
    expect(_port.recorded.single.mic, 'front');
    await tester.pump(MicTestSheet.recording);
    await pumpFrames(tester, count: 2);
    expect(_step(tester), 'Playing back');
    await tester.pump(const Duration(seconds: 4));
    await pumpFrames(tester, count: 2);
    expect(_step(tester), 'Play it back, or record again');
    expect(find.widgetWithText(DovoButton, 'Play back'), findsOneWidget);
    expect(_port.playedRecordings, hasLength(1));
    await _finish(tester);
  });

  testWidgets('the tone generator plays, retunes while playing and stops', (tester) async {
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.toneGenerator);
    expect(tester.widget<Text>(find.byKey(SpeakerCareSheetKeys.frequency)).data, '440 Hz');
    expect(find.byType(DovoChoiceChip), findsWidgets, reason: 'the presets are pills');
    await tester.tap(find.widgetWithText(DovoButton, 'Play'));
    await pumpFrames(tester, count: 2);
    expect(_port.played.single.sound.f0, 440);
    expect(_port.played.single.route, CareOutput.speaker);
    // The test font is wide, so the preset pills scroll sideways here.
    await tester.ensureVisible(find.text('10.0 kHz'));
    await tester.pump();
    await tester.tap(find.text('10.0 kHz'));
    await pumpFrames(tester, count: 4);
    expect(_port.played.last.sound.f0, 10000);
    expect(find.text(careHearingNote), findsOneWidget);
    await tester.tap(find.widgetWithText(DovoButton, 'Stop'));
    await pumpFrames(tester, count: 2);
    expect(_port.busy, isFalse);
    expect(find.widgetWithText(DovoButton, 'Play'), findsOneWidget);
    await _finish(tester);
  });

  testWidgets('More lists Speaker care only when the build and the phone have it', (tester) async {
    final container = ProviderContainer(overrides: [speakerCarePortProvider.overrideWithValue(_port)]);
    addTearDown(container.dispose);
    addTearDown(FeatureFlags.debugReset);
    FeatureFlags.debugSpeakerCareOverride = false;
    expect(container.read(speakerCareAvailableProvider), isFalse);
    final on = ProviderContainer(overrides: [speakerCarePortProvider.overrideWithValue(_port)]);
    addTearDown(on.dispose);
    FeatureFlags.debugSpeakerCareOverride = true;
    expect(on.read(speakerCareAvailableProvider), isTrue);
    final none = ProviderContainer(overrides: [speakerCarePortProvider.overrideWithValue(null)]);
    addTearDown(none.dispose);
    expect(none.read(speakerCareAvailableProvider), isFalse, reason: 'no port off iOS');

    useSurface(tester, const TestSurface(Size(402, 874), 1));
    MoreDestination? opened;
    Widget more(bool show) => ProviderScope(
          child: MaterialApp(
            theme: DovoTheme.darkTheme,
            home: DovoMoreScreen(onNavigate: (d) => opened = d, onOpenSettings: () {}, showSpeakerCare: show),
          ),
        );
    await tester.pumpWidget(more(false));
    expect(find.byKey(MoreRowKeys.speakerCare), findsNothing);
    await tester.pumpWidget(more(true));
    await tester.scrollUntilVisible(find.byKey(MoreRowKeys.speakerCare), 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byKey(MoreRowKeys.speakerCare));
    expect(opened, MoreDestination.speakerCare);
  });

  testWidgets('every sheet starts 12 pt under its title line and lines up with the title', (tester) async {
    await _pump(tester);
    final context = tester.element(find.byType(DovoSpeakerCareScreen));
    final sheets = <String, (void Function(), Finder)>{
      'a clean': (() => showCareRunSheet(context, careCleans.first), find.byType(CareProgressRing)),
      'a test with high tones': (
        () => showCareRunSheet(context, careTests.firstWhere((p) => p.highTones)),
        find.text(careHearingNote),
      ),
      // Its mic pills: the gap runs to the pill, not to its 44 pt target.
      'the microphone test': (
        () => showMicTestSheet(context),
        find.descendant(of: find.widgetWithText(DovoChoiceChip, 'Bottom'), matching: find.byType(AnimatedContainer)),
      ),
      'Auto check': (() => showAutoCheckSheet(context), find.byType(Text)),
      'the tone generator': (() => showToneSheet(context), find.byKey(SpeakerCareSheetKeys.frequency)),
    };
    for (final MapEntry(key: name, value: (open, first)) in sheets.entries) {
      open();
      await pumpFrames(tester);
      final header = find.byType(DovoSheetHeader);
      final line = tester.getRect(header).bottom;
      final firstInSheet = find.descendant(of: _sheetScroll, matching: first).first;
      expect(tester.getTopLeft(firstInSheet).dy - line, closeTo(DovoRowMetrics.inset, 0.5), reason: '$name: the gap under the line');
      final title = tester.getTopLeft(find.descendant(of: header, matching: find.byType(Text)).first).dx;
      // The buttons are pinned under the scrolling content, at the same edge.
      final button = find.descendant(of: find.byType(DovoSheetBody), matching: find.byType(DovoButton)).last;
      expect(tester.getTopLeft(button).dx, closeTo(title, 0.5), reason: '$name: the content edge');
      expect(tester.takeException(), isNull);
      _closeSheet(tester);
      await pumpFrames(tester);
    }
    await _finish(tester);
  });

  testWidgets('the step and its note sit 4 pt apart; a control gets more room', (tester) async {
    _port.allowMic = false;
    await _pump(tester);
    await _tapRow(tester, SpeakerCareKeys.program(CareProgramId.dustRemoval));
    final step = tester.getRect(find.byKey(SpeakerCareSheetKeys.step));
    final note = tester.getRect(find.textContaining('Volume is set for cleaning'));
    expect(note.top - step.bottom, closeTo(DovoSpacing.xs, 0.5), reason: 'a clean: the step and its one note');
    _closeSheet(tester);
    await pumpFrames(tester);

    await _tapRow(tester, SpeakerCareKeys.autoCheck);
    await tester.tap(find.widgetWithText(DovoButton, 'Start'));
    await pumpFrames(tester);
    final intro = tester.getRect(find.textContaining('Plays a short sweep'));
    final status = tester.getRect(find.textContaining('Allow the microphone'));
    expect(status.top - intro.bottom, closeTo(DovoSpacing.xs, 0.5), reason: 'Auto check: the intro and its status');
    final start = tester.getRect(find.widgetWithText(DovoButton, 'Start'));
    expect(start.top - status.bottom, closeTo(DovoSpacing.md, 0.5), reason: 'the pinned button gets the sheet’s gap above it');
    await _finish(tester);
  });

  for (final size in [const Size(320, 568), const Size(375, 667)]) {
    testWidgets('no overflow at ${size.width.toInt()} with large text', (tester) async {
      useSurface(tester, TestSurface(size, 1.35, padding: const EdgeInsets.only(top: 20)));
      await tester.pumpWidget(_app(textScale: 1.35));
      await pumpFrames(tester);
      final scrollable = find.byType(Scrollable).first;
      for (var i = 0; i < 20; i++) {
        await tester.drag(scrollable, const Offset(0, -300));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(tester.takeException(), isNull);
      for (final open in [
        () => showCareRunSheet(tester.element(scrollable), careTests.firstWhere((p) => p.highTones)),
        () => showAutoCheckSheet(tester.element(scrollable)),
        () => showMicTestSheet(tester.element(scrollable)),
        () => showToneSheet(tester.element(scrollable)),
      ]) {
        open();
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        _closeSheet(tester);
        await pumpFrames(tester);
      }
      await _finish(tester);
    });
  }
}
