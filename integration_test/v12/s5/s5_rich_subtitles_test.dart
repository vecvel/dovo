// OWNER: S5-Q
//
// Slice S5 E2E (BUILD_PLAN v1.2 §1A, S5-Q; the slice's share of AIS-38 scenarios 7–9 and of
// AIS-39's karaoke frame check) on the iOS Simulator, with the real app: the QA-00 suite's boot
// (`integration_test/editor/support`: lib/main.dart's wiring, `editorAppOverrides` →
// `EditorBootstrap.richSubtitleOverrides` with the real font library and preset store over the app's
// own roots, the production `MobileEditorEngine`, the real Whisper pipeline with the tiny model
// installed from a local file). Only the system pickers and the export handoff go through the
// suite's seams (`E2ePicker`, `E2eHandoff`).
//
// With DANAVIEW_EDITOR=true and DANAVIEW_AUTO_CAPTIONS=true (DANAVIEW_AI_STUDIO off):
//
//   1. Settings › Video editor › Fonts › Import font… (a local OFL fixture through the Files picker
//      seam, the rights reminder, the library);
//   2. project A (frame counter + 10 s speech): Auto captions on the speech clip → cues with word
//      timings (AIS-15);
//   3. the transcript view (T action): rows, tap a row to seek;
//   4. rich styles: italic over the first word (the toolbar's command), Bold / Clear from the
//      registry, cue placement opens the cue section; speakers: add "Anna" in the speaker editor,
//      assign, show as prefix;
//   5. timing tools: split at the playhead, merge with previous, snap to speech, estimate word
//      timings after clearing a cue's words;
//   6. presets: apply a built-in from the presets sheet; the imported font and karaoke Fill (Karaoke
//      sheet) on the track; "Save current style as preset" through the sheet's prompt;
//   7. SRT/VTT v2: import styles.vtt (mapping shown, spans kept); export the generated track as VTT
//      with speaker names and karaoke timings, and as SRT, and parse both back;
//   8. export the video (720p H.264) with the karaoke track burned in: conformant file, and the
//      yellow highlight grows across the probe cue's words (freeze frames of the export);
//   9. close and reopen project A: spans, words, speakers, karaoke and the font survive (schema 2);
//  10. project B: a caption, the user preset applied (font and karaoke come with it); emojis
//      reviewed (keep one, remove one) and removed; the imported font deleted → the missing-font
//      banner → Import font… re-links it;
//  11. the font index and the preset file are on disk in the editor's support tree, and no
//      HttpClient is created by any S5 flow (QA-103 scope).
//
// Run (keeps the owner's app and data on the simulator; see the script's header):
//      integration_test/v12/s5/tool/run_s5_e2e_ios.sh
// Copies of the exported files and a manifest land in DV_S5_OUT (the host's build/e2e/s5_out/<udid>).
// Rule 30: the report lines carry counts, ids and timings only, never cue text, names or paths.

// ignore_for_file: implementation_imports, avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:danaview/router/app_router.dart' show editorSettingsLocation;
import 'package:danaview_editor/danaview_editor.dart' show ProjectsScreen;
import 'package:danaview_editor/src/app/strings/captions_strings.dart';
import 'package:danaview_editor/src/app/strings/karaoke_strings.dart';
import 'package:danaview_editor/src/app/strings/presets_strings.dart';
import 'package:danaview_editor/src/app/strings/subtitle_io_strings.dart';
import 'package:danaview_editor/src/editor/contracts/action_binding.dart';
import 'package:danaview_editor/src/editor/contracts/action_ids.dart';
import 'package:danaview_editor/src/editor/contracts/inspector_routes.dart';
import 'package:danaview_editor/src/editor/state/presets_controller.dart' show presetsControllerProvider;
import 'package:danaview_editor/src/editor/text/font_library_controller.dart' show fontLibraryControllerProvider;
import 'package:danaview_editor/src/settings/fonts_settings_section.dart' show FontsSettingsSection;
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:danaview_editor_core/plan.dart' show ExportSettings;
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show MediaPickKind;
import 'package:danaview_features/danaview_features.dart' show DanaviewHomeScreen;
import 'package:danaview_ui_kit/danaview_ui_kit.dart' show DanaviewSwitchRow;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';

import '../../editor/support/e2e.dart';

const String _subsDir = String.fromEnvironment('DV_S5_SUBS');
const String _fontFile = String.fromEnvironment('DV_S5_FONT');
const String _outDir = String.fromEnvironment('DV_S5_OUT');

void _say(String line) => print('DV_E2E_REPORT s5: $line');

/// Records every HttpClient the app creates (QA-103 scope: S5 adds no host).
final class _HttpSpy extends HttpOverrides {
  final List<String> created = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created.add(StackTrace.current.toString().split('\n').skip(1).take(4).join(' | '));
    return super.createHttpClient(context);
  }
}

/// Samples (every 2nd px) in the lower [fromY]..1 of [f] that read as the karaoke highlight
/// (KaraokeSettings.defaultHighlight, #FFD400) after a software H.264 encode. The default band is
/// the caption area below the frame counter's own yellow marker (it moves at about 0.62–0.69).
int _yellow(E2eFrame f, {double fromY = 0.75}) {
  var n = 0;
  for (var y = (f.height * fromY).floor(); y < f.height; y += 2) {
    for (var x = 0; x < f.width; x += 2) {
      final (r, g, b, _) = f.pixel(x, y);
      if (r > 190 && g > 150 && b < 110 && r - b > 100) n++;
    }
  }
  return n;
}

/// Copies [path] into DV_S5_OUT as [name] (evidence for the host); no-op without the define.
String? _keep(String path, String name, Map<String, Object?> manifest) {
  if (_outDir.isEmpty) return null;
  final out = Directory(_outDir)..createSync(recursive: true);
  final copy = '${out.path}/$name';
  File(path).copySync(copy);
  manifest[name] = File(copy).lengthSync();
  return copy;
}

/// Pops the route of the sheet holding [key] (sheets without a close control of their own).
Future<void> _popSheet(WidgetTester tester, String key) async {
  final at = find.byKey(ValueKey<String>(key));
  if (at.evaluate().isEmpty) return;
  await Navigator.of(tester.element(at.first)).maybePop();
  await E2eApp.pumpUntil(tester, () => !E2eApp.hasKey(key), what: 'the sheet $key to close');
}

GoRouter _router(WidgetTester tester) => GoRouter.of(tester.element(find.byType(Navigator).first));

/// A copy of [name] from DV_S5_SUBS in the suite's media folder (an app-sandbox file, as a Files pick).
String _subtitleFixture(String name) {
  final target = File('${E2eMedia.dir}/$name');
  target.parent.createSync(recursive: true);
  File('$_subsDir/$name').copySync(target.path);
  return target.path;
}

/// Brings up the Projects screen from wherever the app is. With DANAVIEW_FILES_HOME on the Home's
/// Editor tab is the Edit hub (owner 2026-11-22), which the QA-00 driver's `openProjectsFromHome`
/// does not know (FIX-S5Q-2): the hub's Video "See all" leads to Projects.
Future<void> _toProjects(WidgetTester tester) async {
  if (find.byType(ProjectsScreen).evaluate().isNotEmpty) return;
  if (!E2eApp.hasKey('edit-hub-see-all')) {
    await E2eApp.tap(tester, E2eApp.homeEditButton, what: 'Home edit button');
    await E2eApp.pumpUntil(tester, () => find.byType(ProjectsScreen).evaluate().isNotEmpty || E2eApp.hasKey('edit-hub-see-all'),
        what: 'Projects or the Edit hub');
  }
  if (find.byType(ProjectsScreen).evaluate().isEmpty) await E2eApp.tapKey(tester, 'edit-hub-see-all');
  await E2eApp.pumpUntil(tester, () => find.byType(ProjectsScreen).evaluate().isNotEmpty, what: 'the Projects screen');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('S5: rich subtitles on the device (fonts, captions, styles, timing, karaoke, presets, SRT/VTT, export)', (tester) async {
    expect(E2eConfig.editorFlag && E2eConfig.autoCaptionsFlag, isTrue,
        reason: 'build with --dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true');
    expect(_subsDir.isNotEmpty && _fontFile.isNotEmpty, isTrue, reason: 'pass DV_S5_SUBS and DV_S5_FONT (run_s5_e2e_ios.sh does)');
    final spy = _HttpSpy();
    HttpOverrides.global = spy;
    addTearDown(() => HttpOverrides.global = null);
    final manifest = <String, Object?>{};
    final clock = Stopwatch()..start();
    void step(String what) => _say('${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s: $what');

    final world = await E2eApp.launch(tester);
    final container = E2eApp.container(tester);
    expect(container.read(fontLibraryControllerProvider).available, isTrue, reason: 'the font library is wired (S5-W)');
    expect(container.read(presetsControllerProvider).available, isTrue, reason: 'the preset store is wired (S5-W)');
    final staged = await E2eApp.stageSpeechModel();
    expect(staged, isTrue, reason: 'stage the tiny model and the VAD in ${E2eConfig.modelsDir}');
    final httpAtBoot = spy.created.length;
    step('booted; models staged; HttpClients at boot: $httpAtBoot');

    // ---------------------------------------------------------------------------------------------
    // 1. Settings › Video editor › Fonts › Import font…
    // ---------------------------------------------------------------------------------------------
    _router(tester).go(editorSettingsLocation);
    final importFont = find.byKey(FontsSettingsSection.importKey);
    await E2eApp.pumpUntil(tester, () => find.byKey(FontsSettingsSection.sectionKey).evaluate().isNotEmpty || find.byType(Scrollable).evaluate().isNotEmpty,
        what: 'Settings › Video editor');
    await tester.scrollUntilVisible(importFont, 300, scrollable: find.byType(Scrollable).last);
    world.engine.picker.queue([_fontFile]);
    final fontsBefore = container.read(fontLibraryControllerProvider).fonts.length;
    await E2eApp.tap(tester, importFont, what: 'Import font…');
    // A fresh library asks for the rights reminder; a font the owner already imported is reported as such.
    await E2eApp.pumpUntil(tester, () => E2eApp.hasKey('fonts.reminder') || container.read(fontLibraryControllerProvider).fonts.isNotEmpty,
        what: 'the rights reminder');
    if (E2eApp.hasKey('fonts.reminder')) await E2eApp.tapKey(tester, 'fonts.reminder.import');
    final inspected = await E2eApp.pumpWhile(tester, container.read(fontLibraryControllerProvider.notifier).inspect(_fontFile),
        what: 'the font inspection');
    expect(inspected, isA<FontInspected>(), reason: 'the OFL fixture is a valid font');
    final fontSha = (inspected as FontInspected).candidate.sha256;
    await E2eApp.pumpUntil(tester, () => container.read(fontLibraryControllerProvider).fonts.any((f) => f.sha256 == fontSha),
        what: 'the imported font in the library');
    final font = container.read(fontLibraryControllerProvider).fonts.firstWhere((f) => f.sha256 == fontSha);
    await E2eApp.pumpUntil(tester, () => find.byKey(FontsSettingsSection.rowKey(font.id)).evaluate().isNotEmpty, what: 'the font row in Settings');
    expect(world.engine.picker.requests.last.kinds, contains(MediaPickKind.font));
    step('font imported through Settings (${font.id}; library $fontsBefore → ${container.read(fontLibraryControllerProvider).fonts.length})');
    _router(tester).go('/');
    await E2eApp.pumpUntil(tester, () => find.byType(DanaviewHomeScreen).evaluate().isNotEmpty, what: 'Home');

    // ---------------------------------------------------------------------------------------------
    // 2. Project A: Auto captions with word timings.
    // ---------------------------------------------------------------------------------------------
    await _toProjects(tester);
    final ed = await E2eEditor.createProject(
      tester,
      name: 'E2E S5 ${DateTime.now().millisecondsSinceEpoch % 100000}',
      media: [E2eMedia.fixture(Fx.frameCounter), E2eMedia.fixture(Fx.speech)],
    );
    final projectA = ed.id;
    final speech = ed.items<MediaClip>().where((c) => ed.assetOf(c).displayName == Fx.speech).single;
    await ed.select(speech.id);
    await ed.invoke(EditorActionId.autoCaptions, source: EditorActionSource.contextMenu);
    await E2eApp.waitKey(tester, 'captions-configure', timeout: const Duration(seconds: 30));
    await E2eApp.tap(
      tester,
      find.descendant(of: find.byKey(const ValueKey('captions-scope')), matching: find.text(CaptionsStrings.selectionScope(1))),
      what: 'the "This clip" scope',
    );
    if (E2eApp.hasKey('captions-tier-fast')) await E2eApp.tapKey(tester, 'captions-tier-fast');
    final captionsAt = clock.elapsedMilliseconds;
    await E2eApp.tapKey(tester, 'captions-create');
    bool generated() => ed.tracksOf(TrackKind.subtitle).isNotEmpty && ed.items<SubtitleCue>().isNotEmpty;
    while (!generated()) {
      await E2eApp.pumpUntil(
        tester,
        () {
          if (E2eApp.hasKey('captions-consent')) throw TestFailure('the consent view showed: the staged model was not used');
          if (E2eApp.hasKey('captions-failed')) throw TestFailure('Auto captions failed');
          return generated() || (E2eApp.hasKey('captions-needs-language') && E2eApp.hasKey('captions-candidate-en'));
        },
        what: 'generated captions',
        timeout: const Duration(minutes: 5),
        step: const Duration(milliseconds: 250),
      );
      if (!generated()) {
        await E2eApp.tapKey(tester, 'captions-candidate-en');
        await E2eApp.tapKey(tester, 'captions-continue');
      }
    }
    final lane = ed.tracksOf(TrackKind.subtitle).last.id;
    Track laneNow() => ed.project.tracks.firstWhere((t) => t.id == lane);
    List<SubtitleCue> cuesNow() => [for (final i in laneNow().items) i as SubtitleCue]..sort((a, b) => a.start.compareTo(b.start));
    final generatedCues = cuesNow();
    final withWords = generatedCues.where((c) => c.words.isNotEmpty).length;
    final wordCount = generatedCues.fold<int>(0, (n, c) => n + c.words.length);
    step('auto captions: ${generatedCues.length} cues, $wordCount words, $withWords cues with word timings, '
        '${clock.elapsedMilliseconds - captionsAt} ms');
    manifest['captions'] = {'cues': generatedCues.length, 'words': wordCount, 'cuesWithWords': withWords};
    expect(generatedCues, isNotEmpty);
    expect(withWords, generatedCues.length, reason: 'AIS-15: every generated cue carries word timings');
    for (final c in generatedCues) {
      for (final w in c.words) {
        expect(w.start >= 0 && w.start < w.end && w.end <= c.duration, isTrue, reason: 'word times inside cue ${c.id}');
      }
    }
    if (E2eApp.hasKey('captions-sheet')) await _popSheet(tester, 'captions-sheet');

    // ---------------------------------------------------------------------------------------------
    // 3. Transcript view.
    // ---------------------------------------------------------------------------------------------
    await ed.select(generatedCues.first.id);
    await ed.invoke(EditorActionId.transcriptView);
    await E2eApp.waitKey(tester, 'transcript.scroll');
    expect(ed.state.inspector, isA<SubtitlesInspector>());
    expect((ed.state.inspector! as SubtitlesInspector).section, SubtitlesPanelSection.transcript);
    // The list is lazy: rows past the pane are built as they scroll in.
    Finder rowOf(SubtitleCue c) => find.byKey(ValueKey<String>('transcript.row.${c.id}'), skipOffstage: false);
    var rows = 0;
    for (final c in generatedCues) {
      if (rowOf(c).evaluate().isEmpty) {
        await tester.scrollUntilVisible(rowOf(c), 120, scrollable: find.descendant(of: find.byKey(const ValueKey('transcript.scroll')), matching: find.byType(Scrollable)).first);
      }
      expect(rowOf(c), findsOneWidget, reason: 'transcript row of ${c.id}');
      rows++;
    }
    final seekTarget = generatedCues.last;
    final seekButton = find.byKey(ValueKey<String>('transcript.seek.${seekTarget.id}'), skipOffstage: false);
    if (seekButton.evaluate().isNotEmpty) {
      await E2eApp.tap(tester, seekButton, what: 'the last row\'s time');
      await E2eApp.pumpUntil(tester, () => (ed.playhead.value - seekTarget.start).abs() <= ed.rate.timeOfFrame(1),
          what: 'the playhead at the tapped row');
    }
    step('transcript: $rows rows; row tap seeks to ${ed.playhead.value} us (cue at ${seekTarget.start} us)');
    ed.controller.closeInspector();
    await tester.pump();

    // ---------------------------------------------------------------------------------------------
    // 4. Rich styles, placement, speakers.
    // ---------------------------------------------------------------------------------------------
    final first = cuesNow().first;
    final firstWord = first.words.first.range;
    ed.apply(ApplyCueStyle({first.id}, const CueStyleOverride(italic: true), range: firstWord));
    expect(cuesNow().first.spans.single.range, firstWord);
    expect(cuesNow().first.spans.single.style.italic, isTrue);
    final other = cuesNow().length > 1 ? cuesNow()[1] : cuesNow().first;
    await ed.select(other.id);
    await ed.invoke(EditorActionId.cueStyleBold);
    expect(cuesNow().firstWhere((c) => c.id == other.id).styleOverride?.bold, isTrue, reason: 'Bold from the registry');
    await ed.invoke(EditorActionId.cueStyleUnderline);
    expect(cuesNow().firstWhere((c) => c.id == other.id).styleOverride?.underline, isTrue);
    await ed.invoke(EditorActionId.cueStyleClear);
    final cleared = cuesNow().firstWhere((c) => c.id == other.id);
    expect(cleared.styleOverride == null || cleared.styleOverride!.isEmpty, isTrue, reason: 'Clear removes the cue styles');
    if (other.id != first.id) expect(cuesNow().first.spans, isNotEmpty, reason: 'Clear acts on the selected caption only');
    await ed.invoke(EditorActionId.cuePlacement);
    expect((ed.state.inspector! as SubtitlesInspector).section, SubtitlesPanelSection.cue);
    ed.controller.closeInspector();
    await tester.pump();

    await ed.invoke(EditorActionId.speakers);
    await E2eApp.waitKey(tester, 'speakers.editor');
    await E2eApp.tapKey(tester, 'speakers.add');
    await E2eApp.enterText(tester, 'speakers.name.0', 'Anna');
    await E2eApp.tapKey(tester, 'speakers.save');
    await ed.waitProject((p) => laneNow().subtitle!.speakers.any((s) => s.name == 'Anna'), what: 'the speaker table with Anna');
    final anna = laneNow().subtitle!.speakers.firstWhere((s) => s.name == 'Anna').id;
    ed.apply(AssignSpeaker({first.id}, anna));
    ed.apply(SetSpeakerDisplay(lane, SpeakerDisplay.prefix));
    await E2eApp.pumpUntil(tester, () => !E2eApp.hasKey('speakers.editor'), what: 'the speaker editor to close');
    step('styles: italic span over word 1, bold/underline/clear from the registry, placement section, speaker added and shown as prefix');

    // ---------------------------------------------------------------------------------------------
    // 5. Timing tools.
    // ---------------------------------------------------------------------------------------------
    final before = cuesNow();
    final target = before.first;
    final mid = ed.rate.quantize(target.start + target.duration ~/ 2);
    await ed.seekTo(mid);
    await ed.select(target.id);
    await ed.invoke(EditorActionId.splitCueAtCursor);
    await ed.waitProject((p) => cuesNow().length == before.length + 1, what: 'the split');
    final second = cuesNow().firstWhere((c) => c.start == mid);
    expect(cuesNow().firstWhere((c) => c.id == target.id).end, mid);
    await ed.select(second.id);
    await ed.invoke(EditorActionId.mergeCueWithPrevious);
    await ed.waitProject((p) => cuesNow().length == before.length, what: 'the merge');
    final merged = cuesNow().first;
    expect((merged.start, merged.end), (target.start, target.end));
    String words(String t) => t.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');
    expect(words(merged.text), words(target.text), reason: 'split + merge gives the words back');

    final snapCue = before.length > 1 ? cuesNow()[1] : cuesNow().first;
    await ed.select(snapCue.id);
    await ed.invoke(EditorActionId.snapCueToSpeech);
    await tester.pump(const Duration(milliseconds: 300));
    final snapped = cuesNow().firstWhere((c) => c.id == snapCue.id);
    step('timing: split at $mid us and merged back; snap to speech moved ${snapCue.id} '
        '${snapped.start - snapCue.start} / ${snapped.end - snapCue.end} us');

    final estCue = cuesNow().first;
    ed.apply(SetCueWords(estCue.id, const []));
    expect(cuesNow().first.words, isEmpty);
    await ed.select(estCue.id);
    await ed.invoke(EditorActionId.estimateWordTimings);
    await ed.waitProject((p) => cuesNow().first.words.isNotEmpty, what: 'estimated word timings');
    expect(cuesNow().first.words.every((w) => w.estimated), isTrue);
    step('estimate: ${cuesNow().first.words.length} estimated words on the cleared cue');

    // ---------------------------------------------------------------------------------------------
    // 6. Presets, the imported font, karaoke Fill, save as preset.
    // ---------------------------------------------------------------------------------------------
    await ed.select(estCue.id);
    await ed.invoke(EditorActionId.subtitlePresets);
    await E2eApp.waitKey(tester, 'presets.sheet');
    await E2eApp.tapKey(tester, 'presets.tile.${BuiltInSubtitlePresets.youtubeClassic.id}');
    await ed.waitProject((p) => laneNow().subtitle?.presetRef?.id == BuiltInSubtitlePresets.youtubeClassic.id, what: 'the built-in preset applied');
    await _popSheet(tester, 'presets.sheet');

    final style = laneNow().subtitle!.style;
    ed.apply(SetSubtitleStyle(lane, style.copyWith(fontFamily: font.id)));
    expect(laneNow().subtitle!.style.fontFamily, font.id);

    await ed.invoke(EditorActionId.karaokeSettings);
    await E2eApp.waitKey(tester, 'karaoke.section');
    await E2eApp.tap(
      tester,
      find.descendant(of: find.byKey(const ValueKey('karaoke.mode')), matching: find.text(KaraokeStrings.modeName(KaraokeMode.fill))),
      what: 'karaoke Fill',
    );
    await ed.waitProject((p) => laneNow().subtitle!.karaoke.mode == KaraokeMode.fill, what: 'karaoke Fill on the track');
    if (E2eApp.hasKey('karaoke.done')) {
      await E2eApp.tapKey(tester, 'karaoke.done', ifStillThere: true);
    }
    await _popSheet(tester, 'karaoke.section');

    final presetName = 'S5 E2E ${DateTime.now().millisecondsSinceEpoch % 100000}';
    final presetsBefore = container.read(presetsControllerProvider).presets.length;
    await ed.invoke(EditorActionId.subtitlePresets);
    await E2eApp.waitKey(tester, 'presets.sheet');
    await E2eApp.tapKey(tester, 'presets.save');
    await E2eApp.pumpUntil(tester, () => find.byType(EditableText).evaluate().isNotEmpty, what: 'the preset name prompt');
    await tester.enterText(find.byType(EditableText).last, presetName);
    await tester.pump();
    await E2eApp.tap(tester, find.text(PresetsStrings.save).last, what: 'Save (preset prompt)');
    await E2eApp.pumpUntil(tester, () => container.read(presetsControllerProvider).presets.any((p) => p.name == presetName),
        what: 'the saved preset');
    final userPreset = container.read(presetsControllerProvider).presets.firstWhere((p) => p.name == presetName);
    expect(userPreset.builtIn, isFalse);
    expect(userPreset.values.style.fontFamily, font.id);
    expect(userPreset.values.karaoke.mode, KaraokeMode.fill);
    await _popSheet(tester, 'presets.sheet');
    step('presets: built-in applied, font + karaoke Fill set, user preset saved (${userPreset.id}; $presetsBefore → '
        '${container.read(presetsControllerProvider).presets.length} presets)');

    // ---------------------------------------------------------------------------------------------
    // 7. SRT/VTT v2.
    // ---------------------------------------------------------------------------------------------
    final stylesVtt = _subtitleFixture('styles.vtt');
    final expected = SubtitleCodec.parse(File(stylesVtt).readAsBytesSync(), hint: SubtitleFormat.vtt);
    world.engine.picker.queue([stylesVtt]);
    final laneCount = ed.tracksOf(TrackKind.subtitle).length;
    await ed.invoke(EditorActionId.importSubtitles);
    await E2eApp.waitKey(tester, 'subtitleIo.import');
    await E2eApp.pumpUntil(tester, () => E2eApp.hasKey('subtitleIo.importButton'), what: 'the import summary');
    final mappedStyles = find.byKey(const ValueKey('subtitleIo.mapped.styles'), skipOffstage: false).evaluate().isNotEmpty;
    await E2eApp.tapKey(tester, 'subtitleIo.importButton');
    await ed.waitProject((p) => ed.tracksOf(TrackKind.subtitle).length == laneCount + 1, what: 'the imported VTT track');
    final importedTrack = ed.tracksOf(TrackKind.subtitle).firstWhere((t) => t.id != lane && t.items.length == expected.cues.length,
        orElse: () => ed.tracksOf(TrackKind.subtitle).last);
    final importedCues = [for (final i in importedTrack.items) i as SubtitleCue];
    final importedSpans = importedCues.fold<int>(0, (n, c) => n + c.spans.length);
    if (E2eApp.hasKey('subtitleIo.closeButton')) await E2eApp.tapKey(tester, 'subtitleIo.closeButton', ifStillThere: true);
    step('VTT import: ${importedCues.length} cues, $importedSpans spans, mapping shown: $mappedStyles');
    expect(importedCues, hasLength(expected.cues.length));
    expect(mappedStyles, isTrue, reason: 'the summary lists the mapped styles');
    expect(importedSpans, greaterThan(0), reason: 'styles become spans');

    Future<File> exportSubtitles(SubtitleFormat format, {bool karaoke = false}) async {
      await ed.select(cuesNow().first.id);
      final handoffs = world.engine.files.records.length;
      await ed.invoke(EditorActionId.exportSubtitles);
      await E2eApp.waitKey(tester, 'subtitleIo.export');
      final pick = 'subtitleIo.exportTrack.${lane.value}';
      if (E2eApp.hasKey(pick)) await E2eApp.tapKey(tester, pick);
      await E2eApp.tap(
        tester,
        find.descendant(
            of: find.byKey(const ValueKey('subtitleIo.format')),
            matching: find.text(format == SubtitleFormat.vtt ? SubtitleIoStrings.vtt : SubtitleIoStrings.srt)),
        what: 'format ${format.name}',
      );
      if (karaoke) {
        final row = find.byKey(const ValueKey('subtitleIo.opt.karaoke'), skipOffstage: false);
        await E2eApp.pumpUntil(tester, () => row.evaluate().isNotEmpty, what: 'the karaoke timings option');
        if (!tester.widget<DanaviewSwitchRow>(row).value) await E2eApp.tap(tester, row, what: 'karaoke timings on');
        await E2eApp.pumpUntil(tester, () => tester.widget<DanaviewSwitchRow>(row).value, what: 'karaoke timings on');
      }
      await E2eApp.tapKey(tester, 'subtitleIo.saveToFiles');
      await E2eApp.pumpUntil(tester, () => world.engine.files.records.length > handoffs, what: 'the ${format.name} handoff');
      if (E2eApp.hasKey('subtitleIo.closeButton')) await E2eApp.tapKey(tester, 'subtitleIo.closeButton', ifStillThere: true);
      await E2eApp.pumpUntil(tester, () => !E2eApp.hasKey('subtitleIo.export'), what: 'the export panel to close');
      return File(world.engine.files.records.last.copyPath);
    }

    // A preset carries the speaker display (D-62), so the built-in one reset the prefix: show it again.
    final displayAfterPresets = laneNow().subtitle!.speakerDisplay;
    final speakerKept = cuesNow().first.speaker == anna;
    if (displayAfterPresets != SpeakerDisplay.prefix) ed.apply(SetSpeakerDisplay(lane, SpeakerDisplay.prefix));
    step('speaker: display after the presets ${displayAfterPresets.name}; first cue keeps its speaker after split/merge/estimate: $speakerKept');
    expect(speakerKept, isTrue, reason: 'split + merge and the estimate keep the cue\'s speaker');
    final vtt = await exportSubtitles(SubtitleFormat.vtt, karaoke: true);
    final vttText = vtt.readAsStringSync();
    final vttBack = SubtitleCodec.parse(vtt.readAsBytesSync(), hint: SubtitleFormat.vtt);
    _keep(vtt.path, 's5_track.vtt', manifest);
    final srt = await exportSubtitles(SubtitleFormat.srt);
    final srtBack = SubtitleCodec.parse(srt.readAsBytesSync(), hint: SubtitleFormat.srt);
    _keep(srt.path, 's5_track.srt', manifest);
    final vttWords = vttBack.richCues.fold<int>(0, (n, c) => n + c.words.length);
    step('VTT export: ${vttBack.cues.length} cues, $vttWords word timings, speaker span: ${vttText.contains('<v ')}, '
        'italic: ${vttText.contains('<i>')}; SRT export: ${srtBack.cues.length} cues, issues ${srtBack.issues.length}');
    expect(vttBack.cues, hasLength(cuesNow().length));
    expect(vttWords, greaterThan(0), reason: 'karaoke timings as VTT timestamp tags');
    expect(vttText, contains('<v Anna>'), reason: 'speaker names (shown as prefix) as a VTT voice span');
    expect(vttBack.richCues.first.spans, isNotEmpty, reason: 'styling kept (the italic first word)');
    expect(srtBack.cues, hasLength(cuesNow().length));
    expect(srtBack.issues, isEmpty);

    // ---------------------------------------------------------------------------------------------
    // 8. Export the video with the karaoke track burned in.
    // ---------------------------------------------------------------------------------------------
    // The probe: the cue with the most real (not estimated) words, off the first cue.
    final candidates = cuesNow().skip(cuesNow().length > 1 ? 1 : 0).where((c) => c.words.length >= 2 && c.words.every((w) => !w.estimated)).toList()
      ..sort((a, b) => b.words.length.compareTo(a.words.length));
    final probe = candidates.isNotEmpty ? candidates.first : cuesNow().first;
    final duration = ed.project.duration;
    final exportAt = clock.elapsedMilliseconds;
    final exported = await E2eExport.run(
      ed,
      configure: (ExportSettings x) => x.copyWith(burnInSubtitles: {lane: true, importedTrack.id: false}, sideFiles: const {}),
    );
    final exportMs = clock.elapsedMilliseconds - exportAt;
    await E2eExport.expectConformant(exported.video, width: 1280, height: 720, duration: duration, rate: ed.rate);
    _keep(exported.video, 's5_export.mp4', manifest);
    final w0 = probe.words.first, wN = probe.words.last;
    final early = probe.start + w0.start + (w0.end - w0.start) ~/ 10;
    final late = probe.start + wN.start + (wN.end - wN.start) * 9 ~/ 10;
    final frames = await E2eExport.frames(ed, exported.video, [early, late]);
    final yEarly = _yellow(frames[0]), yLate = _yellow(frames[1]);
    step('video export: ${exported.result.bytes} B in $exportMs ms; karaoke probe ${probe.words.length} words: '
        'highlight samples $yEarly at $early us → $yLate at $late us');
    manifest['karaoke'] = {'probeWords': probe.words.length, 'early': early, 'late': late, 'yellowEarly': yEarly, 'yellowLate': yLate};
    expect(yLate, greaterThan(yEarly + 40), reason: 'the karaoke highlight grows across the words of the burned cue');

    // ---------------------------------------------------------------------------------------------
    // 9. Close and reopen project A: schema 2 keeps everything.
    // ---------------------------------------------------------------------------------------------
    final keptCues = cuesNow();
    await ed.close();
    await _toProjects(tester);
    final again = await E2eEditor.openFromProjects(tester, projectA);
    final reopened = again.project.tracks.firstWhere((t) => t.id == lane);
    final reCues = [for (final i in reopened.items) i as SubtitleCue]..sort((a, b) => a.start.compareTo(b.start));
    // Lists compare by identity inside records: compare a signature (text by hash, rule 30).
    String sig(SubtitleCue c) => '${c.start}-${c.end} #${c.text.hashCode} ${c.spans} ${c.words} ${c.speaker} ${c.styleOverride}';
    expect(reCues.map(sig).toList(), keptCues.map(sig).toList());
    expect(reopened.subtitle!.karaoke.mode, KaraokeMode.fill);
    expect(reopened.subtitle!.style.fontFamily, font.id);
    expect(reopened.subtitle!.speakers.map((s) => s.name), contains('Anna'));
    step('reopened project A: ${reCues.length} cues with spans, words, speaker, karaoke and font kept; preset link '
        '${reopened.subtitle!.presetRef?.id ?? 'none'}');
    await again.close();

    // ---------------------------------------------------------------------------------------------
    // 10. Project B: the user preset, emojis, the missing-font banner.
    // ---------------------------------------------------------------------------------------------
    await _toProjects(tester);
    final b = await E2eEditor.createProject(tester, name: 'E2E S5 B ${DateTime.now().millisecondsSinceEpoch % 100000}', media: [E2eMedia.fixture(Fx.frameCounter)]);
    await b.seekFrame(30);
    await b.invoke(EditorActionId.addCaption);
    await b.waitProject((p) => b.items<SubtitleCue>().isNotEmpty, what: 'a caption in project B');
    final bCue = b.items<SubtitleCue>().single;
    final bLane = b.trackOf(bCue.id).id;
    b.apply(SetCueText(bCue.id, 'Party 🎉 time 👍 now'));
    await b.select(bCue.id);
    await b.invoke(EditorActionId.subtitlePresets);
    await E2eApp.waitKey(tester, 'presets.sheet');
    await E2eApp.tapKey(tester, 'presets.tile.${userPreset.id}');
    await b.waitProject((p) => p.tracks.firstWhere((t) => t.id == bLane).subtitle?.presetRef?.id == userPreset.id, what: 'the user preset in project B');
    await _popSheet(tester, 'presets.sheet');
    final bData = b.project.tracks.firstWhere((t) => t.id == bLane).subtitle!;
    expect(bData.style.fontFamily, font.id, reason: 'the preset brings the imported font');
    expect(bData.karaoke.mode, KaraokeMode.fill, reason: 'the preset brings karaoke Fill');

    String bText() => (b.item(bCue.id) as SubtitleCue).text;
    await b.invoke(EditorActionId.reviewEmojis);
    await E2eApp.waitKey(tester, 'emojiReview.sheet');
    await E2eApp.tapKey(tester, 'emojiReview.keep');
    await E2eApp.tapKey(tester, 'emojiReview.remove');
    await b.waitProject((p) => !bText().contains('👍'), what: 'the reviewed emoji removed');
    expect(bText(), contains('🎉'), reason: 'the kept emoji stays');
    if (E2eApp.hasKey('emojiReview.done')) await E2eApp.tapKey(tester, 'emojiReview.done', ifStillThere: true);
    await _popSheet(tester, 'emojiReview.sheet');
    await b.invoke(EditorActionId.removeEmojis);
    await E2eApp.waitKey(tester, 'removeEmojis.sheet');
    if (E2eApp.hasKey('removeEmojis.all')) await E2eApp.tapKey(tester, 'removeEmojis.all');
    await E2eApp.tapKey(tester, 'removeEmojis.remove');
    await b.waitProject((p) => !bText().contains('🎉'), what: 'every emoji removed');
    await _popSheet(tester, 'removeEmojis.sheet');
    step('project B: user preset applied (font + karaoke), emoji review kept 1 / removed 1, Remove emojis cleared the rest');

    // The font deleted (as Settings › Fonts › Delete does): the banner, then Import font… re-links it.
    final projectB = b.id;
    await b.close();
    await container.read(fontLibraryControllerProvider.notifier).delete(font.id);
    expect(container.read(fontLibraryControllerProvider).fonts.any((f) => f.id == font.id), isFalse);
    await _toProjects(tester);
    final b2 = await E2eEditor.openFromProjects(tester, projectB);
    await E2eApp.waitKey(tester, 'missing-fonts-banner');
    world.engine.picker.queue([_fontFile]);
    await E2eApp.tapKey(tester, 'missing-fonts-import');
    await E2eApp.pumpUntil(tester, () => E2eApp.hasKey('fonts.reminder') || container.read(fontLibraryControllerProvider).fonts.any((f) => f.id == font.id),
        what: 'the re-link reminder');
    if (E2eApp.hasKey('fonts.reminder')) await E2eApp.tapKey(tester, 'fonts.reminder.import');
    await E2eApp.pumpUntil(tester, () => container.read(fontLibraryControllerProvider).fonts.any((f) => f.id == font.id), what: 'the font re-linked');
    await E2eApp.pumpUntil(tester, () => !E2eApp.hasKey('missing-fonts-banner'), what: 'the banner to go');
    step('missing font: banner shown after the delete; Import font… re-linked ${font.id}; banner gone');
    await b2.close();

    // ---------------------------------------------------------------------------------------------
    // 11. On disk, and the network.
    // ---------------------------------------------------------------------------------------------
    final roots = world.runtime.roots;
    final fontDir = FileFontLibraryStore.directoryOf(roots);
    expect(File('$fontDir/${font.sha256}.ttf').existsSync(), isTrue, reason: 'the font copy in the editor support tree');
    expect(File('$fontDir/index.json').readAsStringSync(), contains(font.sha256), reason: 'the font index on disk');
    expect(File(FilePresetStore.pathOf(roots)).readAsStringSync(), contains(userPreset.id), reason: 'the preset file on disk');
    expect(fontDir, startsWith(roots.editorSupport));
    expect(File(_fontFile).existsSync(), isTrue, reason: 'the picked file is only read');
    final s5Http = spy.created.skip(httpAtBoot).toList();
    step('disk: font copy + index and the preset file under the editor support tree; HttpClients during S5 flows: ${s5Http.length}');
    expect(s5Http, isEmpty, reason: 'S5 is on-device only: ${s5Http.join('\n')}');

    manifest['httpClients'] = spy.created.length;
    manifest['seconds'] = clock.elapsedMilliseconds / 1000;
    if (_outDir.isNotEmpty) {
      File('$_outDir/manifest.json').writeAsStringSync(const JsonEncoder.withIndent('  ').convert(manifest));
    }
    step('done');
  });
}
