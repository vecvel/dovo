// OWNER: AIS-21
//
// The speakers of an imported file (D-54, D-59) and the rich-subtitles flag (S5-W).
//
// * With `DANAVIEW_AUTO_CAPTIONS` on, an SRT whose captions read `NAME: text` and a VTT with
//   `<v Name>` voices import with the plain text, the names in the track's speaker table and each
//   cue assigned its speaker, in the import's one history entry. An SRT lane starts showing the
//   prefix (the captions read as in the file); a VTT voice was never shown, so the display stays.
//   Overlapping cues that spill to another lane keep their speakers; a replaced track reuses a
//   speaker of the same name.
// * With it off every path is 1.1's: the import keeps the `NAME: ` text and maps nothing, the
//   result sheet lists no mapping, the export sheets show no option rows, and every file (caption
//   export and the video export's side files) is `SubtitleCodec.serialize` of the plain cues, so a
//   right-to-left track gets no U+200F marks.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/strings/subtitle_io_strings.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/flows/export/export_controller.dart';
import 'package:danaview_editor/src/editor/panels/subtitle_io.dart';
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetTrackSpeakers;
import 'package:danaview_editor_core/plan.dart';

import '../../flows/export/export_rig.dart';
import '../../support/support.dart' show FakeProjectRepository;
import '../subtitle_io/subtitle_io_rig.dart' show Io, SubtitleIoRig;
import 'v2_fixtures.dart';

Finder _key(String k) => find.byKey(ValueKey<String>(k));

final Finder _importButton = _key('subtitleIo.importButton');

const String _prefixedSrt = '1\n00:00:01,000 --> 00:00:02,000\nANNA: Hello there\n\n'
    '2\n00:00:03,000 --> 00:00:04,000\nBOB: Hi Anna\n\n'
    '3\n00:00:05,000 --> 00:00:06,000\nANNA: Bye now\n';

const String _voicesVtt = 'WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v Anna>Hello there\n\n'
    '00:00:03.000 --> 00:00:04.000\n<v Bob Smith>Hi Anna\n\n'
    '00:00:05.000 --> 00:00:06.000\nNo voice here\n';

/// (text, speaker name) of the cues of [track], in timeline order.
List<(String, String?)> _cuesWithSpeakers(Track track) {
  final data = track.subtitle!;
  final cues = [for (final i in track.items) if (i is SubtitleCue) i]..sort((a, b) => a.start.compareTo(b.start));
  return [for (final c in cues) (c.text, c.speaker == null ? null : data.speakerById(c.speaker!)?.name)];
}

Future<SubtitleIoRig> _import(WidgetTester tester, String name, String content, {TrackId? selectLane}) async {
  final rig = await SubtitleIoRig.pump(tester, selectLane: selectLane);
  rig.offer(name, Uint8List.fromList(utf8.encode(content)));
  await rig.invoke(EditorActionId.importSubtitles);
  expect(_key('subtitleIo.import'), findsOneWidget);
  return rig;
}

/// "My Film" for the video export with the rich track shown right to left.
EditProject _exportProject(FakeProjectRepository repo) {
  final base = exportProject(repo, cues: 0, text: false, name: 'My Film');
  final p = base.copyWith(
      timeline: base.timeline.copyWith(tracks: [...base.timeline.tracks, richTrack(direction: SubtitleDirection.rtl)]));
  repo.seed(p);
  return p;
}

void main() {
  group('rich subtitles on: the speakers reach the track', () {
    setUp(() => EditorFlags.debugAutoCaptionsOverride = true);
    tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

    testWidgets('a prefixed SRT: plain text, the speaker table, each cue assigned, the prefix shown, one entry', (tester) async {
      final rig = await _import(tester, 'film.en.srt', _prefixedSrt);
      expect(_key('subtitleIo.mapped.speakers'), findsOneWidget);
      final tracks = rig.subtitleTracks.length;
      final entries = rig.entries;
      await rig.tap(_importButton);
      expect(rig.subtitleTracks, hasLength(tracks + 1));
      final lane = rig.subtitleTracks.last;
      expect(_cuesWithSpeakers(lane), [('Hello there', 'ANNA'), ('Hi Anna', 'BOB'), ('Bye now', 'ANNA')]);
      expect([for (final s in lane.subtitle!.speakers) s.name], ['ANNA', 'BOB']);
      expect(lane.subtitle!.speakerDisplay, SpeakerDisplay.prefix, reason: 'the names were visible in the file');
      expect(rig.entries, entries + 1, reason: 'the speakers join the import entry');
      expect(rig.state.history.undoLabel, SubtitleIo.importLabel);
      expect(find.text(SubtitleIoStrings.imported(3, 'film.en.srt')), findsOneWidget);
      final exported = utf8.decode(SubtitleIo.fileBytesOf(lane, SubtitleFormat.srt));
      expect(exported, allOf(contains('ANNA: Hello there'), contains('BOB: Hi Anna'), contains('ANNA: Bye now')),
          reason: 'the names export again as the prefix');
      rig.editor.undo();
      await tester.pump();
      expect(rig.subtitleTracks, hasLength(tracks), reason: 'one undo removes the import and its speakers');
      await rig.drainToasts();
    });

    testWidgets('a VTT with <v> voices: the speakers are assigned; the display stays', (tester) async {
      final rig = await _import(tester, 'film.vtt', _voicesVtt);
      final entries = rig.entries;
      await rig.tap(_importButton);
      final lane = rig.subtitleTracks.last;
      expect(_cuesWithSpeakers(lane), [('Hello there', 'Anna'), ('Hi Anna', 'Bob Smith'), ('No voice here', null)]);
      expect([for (final s in lane.subtitle!.speakers) s.name], ['Anna', 'Bob Smith']);
      expect(lane.subtitle!.speakerDisplay, SpeakerDisplay.none, reason: 'a VTT voice is not shown text');
      expect(rig.entries, entries + 1);
      await rig.drainToasts();
    });

    testWidgets('overlapping cues spill with their speakers', (tester) async {
      const srt = '1\n00:00:01,000 --> 00:00:04,000\nANNA: One\n\n2\n00:00:02,000 --> 00:00:03,000\nBOB: Two\n';
      final rig = await _import(tester, 'overlap.srt', srt);
      final tracks = rig.subtitleTracks.length;
      await rig.tap(_importButton);
      expect(rig.subtitleTracks, hasLength(tracks + 2));
      final created = rig.subtitleTracks.sublist(tracks);
      final all = [for (final t in created) ..._cuesWithSpeakers(t)]..sort((a, b) => a.$1.compareTo(b.$1));
      expect(all, [('One', 'ANNA'), ('Two', 'BOB')]);
      await rig.drainToasts();
    });

    testWidgets('replace: a speaker of the same name is reused', (tester) async {
      final rig = await SubtitleIoRig.pump(tester, selectLane: Io.english);
      const anna = SpeakerId('sp_anna');
      rig.editor.apply(SetTrackSpeakers(Io.english, const [Speaker(id: anna, name: 'ANNA', colorIndex: 3)]));
      await tester.pump();
      rig.offer('film.srt', Uint8List.fromList(utf8.encode(_prefixedSrt)));
      await rig.invoke(EditorActionId.importSubtitles);
      await rig.tap(find.text(SubtitleIoStrings.replaceTrack));
      final entries = rig.entries;
      await rig.tap(_importButton);
      final lane = rig.track(Io.english);
      expect(_cuesWithSpeakers(lane), [('Hello there', 'ANNA'), ('Hi Anna', 'BOB'), ('Bye now', 'ANNA')]);
      expect(lane.subtitle!.speakers.first, const Speaker(id: anna, name: 'ANNA', colorIndex: 3));
      expect(lane.subtitle!.speakers, hasLength(2));
      expect(rig.cues(Io.english).first.speaker, anna);
      expect(rig.entries, entries + 1);
      await rig.drainToasts();
    });
  });

  group('rich subtitles off: 1.1 behaviour', () {
    setUp(() => EditorFlags.debugAutoCaptionsOverride = false);
    tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

    testWidgets('import: the v1 cues (prefix kept, no speakers, no spans), no mapping notes', (tester) async {
      final rig = await _import(tester, 'film.srt', '$_prefixedSrt\n4\n00:00:07,000 --> 00:00:08,000\nANNA: <u>under</u>\n');
      expect(_key('subtitleIo.mapped.speakers'), findsNothing);
      expect(_key('subtitleIo.mapped.styles'), findsNothing);
      expect(_key('subtitleIo.mapped.words'), findsNothing);
      await rig.tap(_importButton);
      final lane = rig.subtitleTracks.last;
      final v1 = SubtitleCodec.parse(Uint8List.fromList(utf8.encode('$_prefixedSrt\n4\n00:00:07,000 --> 00:00:08,000\nANNA: <u>under</u>\n')));
      expect([for (final c in rig.cues(lane.id)) c.text], [for (final c in v1.cues) c.text]);
      expect(rig.cues(lane.id).first.text, 'ANNA: Hello there');
      expect(rig.cues(lane.id).every((c) => c.speaker == null && c.spans.isEmpty && c.words.isEmpty), isTrue);
      expect(lane.subtitle!.speakers, isEmpty);
      expect(lane.subtitle!.speakerDisplay, SpeakerDisplay.none);
      await rig.drainToasts();
    });

    testWidgets('a VTT with voices and karaoke tags imports as v1 (no words for timeline snapping)', (tester) async {
      final vtt = utf8.decode(coreFixture('export_all.vtt'));
      final rig = await _import(tester, 'film.vtt', vtt);
      await rig.tap(_importButton);
      final lane = rig.subtitleTracks.last;
      final v1 = SubtitleCodec.parse(coreFixture('export_all.vtt'));
      expect([for (final c in rig.cues(lane.id)) c.text], [for (final c in v1.cues) c.text]);
      expect(rig.cues(lane.id).every((c) => c.speaker == null && c.spans.isEmpty && c.words.isEmpty), isTrue);
      await rig.drainToasts();
    });

    testWidgets('caption export: no option rows; the file is v1 serialize', (tester) async {
      final rig = await SubtitleIoRig.pump(tester, selectLane: Io.english);
      await rig.invoke(EditorActionId.exportSubtitles);
      expect(_key('subtitleIo.export'), findsOneWidget);
      expect(_key('subtitleIo.opt.styling'), findsNothing);
      expect(_key('subtitleIo.opt.speakers'), findsNothing);
      expect(_key('subtitleIo.opt.karaoke'), findsNothing);
      expect(_key('subtitleIo.opt.rtl'), findsNothing);
      await rig.tap(_key('subtitleIo.saveToFiles'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await rig.settle();
      expect(rig.handoff.calls.single.bytes, SubtitleCodec.serialize(SubtitleIo.cuesOf(rig.track(Io.english)), SubtitleFormat.srt));
      await rig.drainToasts();
    });

    test('fileBytesOf: v1 serialize whatever the options; an RTL track gets no U+200F', () {
      final rtl = richTrack(direction: SubtitleDirection.rtl, display: SpeakerDisplay.prefix);
      for (final format in SubtitleFormat.values) {
        final v1 = SubtitleCodec.serialize(SubtitleIo.cuesOf(rtl), format);
        expect(SubtitleIo.fileBytesOf(rtl, format), v1);
        expect(SubtitleIo.fileBytesOf(rtl, format, SubtitleFileOptions.all), v1);
        expect(utf8.decode(v1), isNot(contains('‏')));
      }
    });

    test('video export side files: v1 serialize of each track', () async {
      final rig = ExportRig(project: _exportProject);
      final container = rig.container();
      await rig.openEditor(container);
      final c = rig.controllerIn(container);
      expect(await c.prepare(), ExportPrepare.ready);
      c.setSideFile(SideFileFormat.srt, true);
      c.setSideFile(SideFileFormat.vtt, true);
      c.updateSettings((s) => s.copyWith(subtitleFileOptions: SubtitleFileOptions.all));
      await rig.harness.prefs.markExportBackgroundNoticeShown();
      await c.start();
      for (var i = 0; i < 40 && c.state is! ExportUiRunning; i++) {
        await rig.settle(1);
      }
      await rig.finish(rig.started.last);
      for (var i = 0; i < 40 && c.state is! ExportUiCompleted; i++) {
        await rig.settle(1);
      }
      final done = c.state as ExportUiCompleted;
      final track = richTrack(direction: SubtitleDirection.rtl);
      expect(rig.mem.peek(done.sideFiles[0].path), SubtitleCodec.serialize(SubtitleIo.cuesOf(track), SubtitleFormat.srt));
      expect(rig.mem.peek(done.sideFiles[1].path), SubtitleCodec.serialize(SubtitleIo.cuesOf(track), SubtitleFormat.vtt));
      await c.done();
      rig.disposeContainers();
    });

    testWidgets('video export sheet: no side-file option rows', (tester) async {
      final rig = ExportRig(project: _exportProject);
      await rig.pump(tester);
      await rig.openSheet(tester);
      await rig.tapKey(tester, 'export-side-srt');
      await rig.tapKey(tester, 'export-side-vtt');
      expect(_key('export-side-options'), findsNothing);
      expect(_key('subtitleIo.opt.styling'), findsNothing);
    });
  });
}
