// OWNER: AIS-21
// EXTENDED: S5-W (the AIS-21 surfaces follow the rich-subtitles flag: these tests run with it on)
//
// The video export's caption side files (U18, D-54): the Captions section labels a translated track
// "Spanish (translated)"; once SRT or VTT is chosen it shows the file options; every track's file is
// written per `ExportSettings.subtitleFileOptions` (bytes equal AIS-07's fixtures for the rich
// track) and named `<project>.<bcp47>.srt|vtt` with its own language code; the options are
// remembered with the draft and survive switching to Custom. Surface matrix with the options open.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/editor_providers.dart' show exportControllerProvider;
import 'package:danaview_editor/src/editor/flows/export/export_controller.dart';
import 'package:danaview_editor/src/editor/panels/subtitle_io.dart' show SubtitleIo;
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart' show DanaviewSwitchRow;

import '../../flows/export/export_rig.dart';
import '../../support/support.dart';
import 'v2_fixtures.dart';

Finder _key(String key) => find.byKey(ValueKey<String>(key));

/// "My Film": the export rig's image clip with the rich track and the translated Spanish track.
EditProject _project(FakeProjectRepository repo) {
  final base = exportProject(repo, cues: 0, text: false, name: 'My Film');
  final p = base.copyWith(timeline: base.timeline.copyWith(tracks: [...base.timeline.tracks, richTrack(), spanishTrack()]));
  repo.seed(p);
  return p;
}

Future<T> _until<T extends ExportUiState>(ExportRig rig, ExportController c, {int turns = 40}) async {
  for (var i = 0; i < turns; i++) {
    if (c.state is T) return c.state as T;
    await rig.settle(1);
  }
  fail('expected $T, state is ${c.state.runtimeType}');
}

Future<ExportController> _ready(ExportRig rig) async {
  final container = rig.container();
  await rig.openEditor(container);
  final c = rig.controllerIn(container);
  expect(await c.prepare(), ExportPrepare.ready, reason: 'state ${c.state.runtimeType}');
  return c;
}

Future<ExportUiCompleted> _export(ExportRig rig, ExportController c) async {
  await rig.harness.prefs.markExportBackgroundNoticeShown();
  await c.start();
  await _until<ExportUiRunning>(rig, c);
  await rig.finish(rig.started.last);
  return _until<ExportUiCompleted>(rig, c);
}

void main() {
  setUp(() => EditorFlags.debugAutoCaptionsOverride = true);
  tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

  group('controller', () {
    test('the Captions tracks: translated label, resolved file options per track', () async {
      final rig = ExportRig(project: _project);
      final c = await _ready(rig);
      final setup = c.state as ExportUiSetup;
      expect([for (final t in setup.subtitleTracks) t.name], ['Rich', 'Spanish (translated)']);
      expect([for (final t in setup.subtitleTracks) t.language], ['en', 'es']);
      for (final t in setup.subtitleTracks) {
        expect(t.fileOptions!.isResolved, isTrue);
        expect(t.fileOptions!.keepStyling, isTrue);
      }
      rig.disposeContainers();
    });

    for (final e in exportOptionSets.entries) {
      test('side files per "${e.key}": the rich track equals the AIS-07 fixtures; names carry each track\'s language', () async {
        final rig = ExportRig(project: _project);
        final c = await _ready(rig);
        c.setSideFile(SideFileFormat.srt, true);
        c.setSideFile(SideFileFormat.vtt, true);
        c.updateSettings((s) => s.copyWith(subtitleFileOptions: e.value));
        final done = await _export(rig, c);
        expect(done.sideFiles.map((f) => f.name), ['My Film.en.srt', 'My Film.en.vtt', 'My Film.es.srt', 'My Film.es.vtt']);
        final srt = rig.mem.peek(done.sideFiles[0].path)!;
        final vtt = rig.mem.peek(done.sideFiles[1].path)!;
        expect(srt, coreFixture(e.key == 'karaoke' ? 'export_v1.srt' : 'export_${e.key}.srt'));
        expect(vtt, coreFixture('export_${e.key}.vtt'));
        final es = spanishTrack();
        expect(rig.mem.peek(done.sideFiles[2].path), SubtitleIo.fileBytesOf(es, SubtitleFormat.srt, e.value));
        expect(rig.mem.peek(done.sideFiles[3].path), SubtitleIo.fileBytesOf(es, SubtitleFormat.vtt, e.value));
        await c.done();
        rig.disposeContainers();
      });
    }

    test('"Keep basic styling" off writes the v1 files of the v1 SubtitleCodec', () async {
      final rig = ExportRig(project: _project);
      final c = await _ready(rig);
      c.setSideFile(SideFileFormat.srt, true);
      c.updateSettings((s) => s.copyWith(subtitleFileOptions: const SubtitleFileOptions(keepStyling: false)));
      final done = await _export(rig, c);
      final es = spanishTrack();
      final v1 = SubtitleCodec.serialize([for (final cue in SubtitleIo.richCuesOf(es)) cue.toV1()], SubtitleFormat.srt);
      expect(rig.mem.peek(done.sideFiles[1].path), v1, reason: 'the Spanish track has no speakers or RTL text: automatic options stay off');
      expect(String.fromCharCodes(v1), contains('<b>Negrita</b>'), reason: 'v1 keeps bold and italic');
      expect(rig.mem.peek(done.sideFiles[0].path), coreFixture('export_v1.srt'));
      await c.done();
      rig.disposeContainers();
    });

    test('the options are remembered with the draft and kept by Custom', () async {
      const o = SubtitleFileOptions(keepStyling: false, speakerNames: true, karaokeTimings: true);
      final draft = ExportDraft(settings: ExportSettings(sideFiles: const {SideFileFormat.vtt}, subtitleFileOptions: o));
      expect(ExportDraft.tryParse(draft.toJsonString())!.settings.subtitleFileOptions, o);
      final old = draft.toJsonString().replaceFirst(RegExp(r'"sideFileOptions":\{[^}]*\},'), '');
      expect(old, isNot(contains('sideFileOptions')));
      expect(ExportDraft.tryParse(old)!.settings.subtitleFileOptions, const SubtitleFileOptions(), reason: 'D-54 defaults for a draft of before');

      final rig = ExportRig(project: _project);
      final c = await _ready(rig);
      c.updateSettings((s) => s.copyWith(subtitleFileOptions: o));
      c.selectPreset(ExportPresetId.custom);
      expect((c.state as ExportUiSetup).draft.settings.subtitleFileOptions, o);
      rig.disposeContainers();
    });
  });

  group('sheet', () {
    testWidgets('the Captions section: translated label; the options appear with a side file and edit the settings', (tester) async {
      final rig = ExportRig(project: _project);
      await rig.pump(tester);
      await rig.openSheet(tester);
      expect(find.text('Burn "Spanish (translated)" into the video'), findsOneWidget);
      expect(_key('export-side-options'), findsNothing);
      await rig.tapKey(tester, 'export-side-srt');
      expect(_key('export-side-options'), findsOneWidget);
      expect(tester.widget<DanaviewSwitchRow>(_key('subtitleIo.opt.karaoke')).onChanged, isNull, reason: 'SRT only: no word timings');
      await rig.tapKey(tester, 'export-side-vtt');
      expect(tester.widget<DanaviewSwitchRow>(_key('subtitleIo.opt.karaoke')).onChanged, isNotNull);
      await rig.tapKey(tester, 'subtitleIo.opt.karaoke');
      await rig.tapKey(tester, 'subtitleIo.opt.styling');
      await rig.tapKey(tester, 'subtitleIo.opt.speakers');
      final c = rig.harness.containerOf(tester);
      final setup = c.read(exportControllerProvider(rig.id)) as ExportUiSetup;
      expect(setup.draft.settings.subtitleFileOptions,
          const SubtitleFileOptions(keepStyling: false, speakerNames: true, karaokeTimings: true));
      expectNoOverflow(tester);
    });

    testSurfaces('the Captions section with the options fits', (tester, surface) async {
      final rig = ExportRig(project: _project);
      await rig.pump(tester, surface: surface);
      await rig.openSheet(tester);
      await rig.tapKey(tester, 'export-side-srt');
      await rig.tapKey(tester, 'export-side-vtt');
      expectNoOverflow(tester);
      expectOwnerUiRules(tester);
      final start = _key('export-start');
      await tester.ensureVisible(start);
      await tester.pump();
      expectInside(tester, start);
    });
  });
}
