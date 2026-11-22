// OWNER: AIS-21
// EXTENDED: S5-W (the AIS-21 surfaces follow the rich-subtitles flag: these tests run with it on)
//
// The sheets of U18: the import result lists the mapped styles, speakers and karaoke timings; the
// caption file export sheet labels a translated track "Spanish (translated)", offers "Keep basic
// styling", "Speaker names", "Karaoke timings (VTT)" and "RTL marks" with D-54's defaults per
// track, and returns the resolved options; the exported bytes follow them. Surface matrix
// (280–1280 px, text scale 0.85–1.35): no overflow, owner UI rules.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/strings/subtitle_file_strings.dart';
import 'package:danaview_editor/src/app/strings/subtitle_io_strings.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/subtitle_io.dart';
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart' show DanaviewSwitchRow;

import '../../support/support.dart';
import '../subtitle_io/subtitle_io_rig.dart' show Io, SubtitleIoRig;
import 'v2_fixtures.dart';

Finder _key(String k) => find.byKey(ValueKey<String>(k));

/// Pumps a button that opens the caption file export sheet over [project].
Future<List<SubtitleExportChoice?>> _pumpExport(WidgetTester tester, EditProject project, {EditorSurface surface = SurfaceMatrix.phone, TrackId? initial}) async {
  final results = <SubtitleExportChoice?>[];
  late BuildContext host;
  await EditorTestHarness().pumpApp(
    tester,
    Builder(builder: (context) {
      host = context;
      return const SizedBox.expand();
    }),
    surface: surface,
  );
  unawaited(showSubtitleExportSheet(host, project: project, initialTrack: initial).then(results.add));
  await _settle(tester);
  return results;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  await _settle(tester);
}

bool _switchOn(WidgetTester tester, String key) => tester.widget<DanaviewSwitchRow>(_key(key)).value;

void main() {
  setUp(() => EditorFlags.debugAutoCaptionsOverride = true);
  tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

  group('import result lists the mapping', () {
    testWidgets('styles, speakers and karaoke timings of a v2 VTT file', (tester) async {
      final rig = await SubtitleIoRig.pump(tester, surface: SurfaceMatrix.phone);
      rig.offer('film.en.vtt', coreFixture('export_all.vtt'));
      await rig.invoke(EditorActionId.importSubtitles);
      expect(_key('subtitleIo.import'), findsOneWidget);
      expect(find.text('Styles kept on 4 captions: bold, italic, underline, colour, highlight.'), findsOneWidget);
      expect(find.text('3 speakers: Anna, Bob Smith, דנה.'), findsOneWidget);
      expect(find.text('Word timings on 2 captions (9 words), for karaoke.'), findsOneWidget);
      await rig.tap(_key('subtitleIo.importButton'));
      await rig.drainToasts();
      final lane = rig.subtitleTracks.last;
      final first = lane.items.whereType<SubtitleCue>().first;
      expect(first.text, 'Bold italic under red', reason: 'plain text, markup mapped to spans');
      expect(first.spans, isNotEmpty);
      expect(first.words, hasLength(4));
    });

    testWidgets('a v1 SRT shows no speaker or karaoke line', (tester) async {
      final rig = await SubtitleIoRig.pump(tester, surface: SurfaceMatrix.phone);
      rig.offer('film.srt', coreFixture('export_v1.srt'));
      await rig.invoke(EditorActionId.importSubtitles);
      expect(_key('subtitleIo.mapped.speakers'), findsNothing);
      expect(_key('subtitleIo.mapped.words'), findsNothing);
      expect(_key('subtitleIo.mapped.styles'), findsOneWidget, reason: 'bold and italic are still listed');
      Navigator.of(tester.element(_key('subtitleIo.import'))).pop();
      await rig.settle();
    });
  });

  group('export sheet', () {
    testWidgets('a translated track is labelled "Spanish (translated)" and suggests <project>.es.srt', (tester) async {
      final results = await _pumpExport(tester, v2Project(), initial: V2.spanish);
      expect(find.text('Spanish (translated)'), findsOneWidget);
      expect(find.text('Rich'), findsOneWidget);
      expect(find.text('My Film.es.srt'), findsOneWidget);
      await _tap(tester, find.text(SubtitleIoStrings.vtt));
      expect(find.text('My Film.es.vtt'), findsOneWidget);
      await _tap(tester, _key('subtitleIo.saveToFiles'));
      expect(results.single!.track, V2.spanish);
      expect(results.single!.format, SubtitleFormat.vtt);
      expect(results.single!.options.isResolved, isTrue);
    });

    testWidgets('D-54 defaults per track; karaoke needs VTT; the choice carries the resolved options', (tester) async {
      final project = v2Project(tracks: [richTrack(display: SpeakerDisplay.prefix, direction: SubtitleDirection.rtl), spanishTrack()]);
      final results = await _pumpExport(tester, project, initial: V2.rich);
      expect(_key('subtitleIo.options'), findsOneWidget);
      expect(_switchOn(tester, 'subtitleIo.opt.styling'), isTrue);
      expect(_switchOn(tester, 'subtitleIo.opt.speakers'), isTrue, reason: 'the track shows the name prefix');
      expect(_switchOn(tester, 'subtitleIo.opt.rtl'), isTrue, reason: 'the track is right-to-left');
      expect(_switchOn(tester, 'subtitleIo.opt.karaoke'), isFalse);
      expect(find.text(SubtitleFileStrings.karaokeTimingsSrtOnly), findsOneWidget);
      expect(find.textContaining(SubtitleFileStrings.automaticOn), findsNWidgets(2));

      // The Spanish track: no speakers, left-to-right: the automatic rows turn off.
      await _tap(tester, _key('subtitleIo.exportTrack.${V2.spanish.value}'));
      expect(_switchOn(tester, 'subtitleIo.opt.speakers'), isFalse);
      expect(_switchOn(tester, 'subtitleIo.opt.rtl'), isFalse);
      await _tap(tester, _key('subtitleIo.exportTrack.${V2.rich.value}'));

      await _tap(tester, find.text(SubtitleIoStrings.vtt));
      expect(find.text(SubtitleFileStrings.karaokeTimingsHint), findsOneWidget);
      await _tap(tester, _key('subtitleIo.opt.karaoke'));
      expect(_switchOn(tester, 'subtitleIo.opt.karaoke'), isTrue);
      await _tap(tester, _key('subtitleIo.opt.styling'));
      await _tap(tester, _key('subtitleIo.opt.rtl'));
      expect(_switchOn(tester, 'subtitleIo.opt.rtl'), isFalse);
      await _tap(tester, _key('subtitleIo.saveToFiles'));
      final choice = results.single!;
      expect(choice.options, const SubtitleFileOptions(keepStyling: false, speakerNames: true, karaokeTimings: true, rtlMarks: false));
      final track = project.tracks.firstWhere((t) => t.id == V2.rich);
      final bytes = SubtitleExporter.bytesOf(track, choice.format, choice.options);
      expect(bytes, SubtitleCodec.serializeRich(SubtitleIo.richCuesOf(track), SubtitleFormat.vtt, options: choice.options));
      final text = utf8.decode(bytes);
      expect(text, contains('<v Anna>'));
      expect(text, contains('<00:00:01.400>'));
      expect(text, isNot(contains('<u>')));
      expect(text, isNot(contains('\u200F')));
    });

    testWidgets('through the action: the file handed over follows the options', (tester) async {
      final rig = await SubtitleIoRig.pump(tester, surface: SurfaceMatrix.phone, selectLane: Io.english);
      await rig.invoke(EditorActionId.exportSubtitles);
      await rig.tap(_key('subtitleIo.exportTrack.${Io.english.value}'));
      await rig.tap(_key('subtitleIo.opt.speakers'));
      await rig.tap(_key('subtitleIo.saveToFiles'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await rig.settle();
      final call = rig.handoff.calls.single;
      expect(call.name, 'My Film.en.srt');
      final track = rig.track(Io.english);
      expect(call.bytes, SubtitleIo.fileBytesOf(track, SubtitleFormat.srt, const SubtitleFileOptions(speakerNames: true)));
      await rig.drainToasts();
    });
  });

  group('matrix', () {
    testSurfaces('the export sheet with options fits (both formats, translated label)', (tester, surface) async {
      await _pumpExport(tester, v2Project(), surface: surface, initial: V2.spanish);
      expectNoOverflow(tester);
      expectOwnerUiRules(tester);
      await _tap(tester, find.text(SubtitleIoStrings.vtt));
      expectNoOverflow(tester);
      expectOwnerUiRules(tester);
      final save = _key('subtitleIo.saveToFiles');
      await tester.ensureVisible(save);
      await tester.pump();
      expectInside(tester, save);
      await _tap(tester, save);
    });

    testSurfaces('the import sheet with the mapping summary fits', (tester, surface) async {
      final rig = await SubtitleIoRig.pump(tester, surface: surface);
      rig.offer('a.long.file.name.with.speakers.and.karaoke.en.vtt', coreFixture('export_all.vtt'));
      await rig.invoke(EditorActionId.importSubtitles);
      expectNoOverflow(tester);
      expectOwnerUiRules(tester);
      expect(_key('subtitleIo.mapped.speakers'), findsOneWidget);
      Navigator.of(tester.element(_key('subtitleIo.import'))).pop();
      await rig.settle();
    });
  });
}
