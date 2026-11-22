// OWNER: AIS-26
//
// The presets sheet (AI_STUDIO_PLAN U17, D-62) in the real captions panel over a real
// EditorController (AIS-17's rig) with an app-level presets file in memory:
// * the Style section's preset row ("Presets…", the track's preset, "Modified");
// * tapping a tile applies the preset as one history entry and marks it "In use";
// * Save current style, Rename, Duplicate (a built-in), Update and Delete (confirmed) through the
//   UI, deleting never touching the track; a preset saved here applies in another project;
// * empty and unwired "My presets", the locked-track notice, the missing-font badge;
// * the `subtitlePresets` action: hidden with the flag off, enabled with a subtitle lane, opens the
//   sheet.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/strings/presets_strings.dart';
import 'package:danaview_editor/src/editor/actions/bindings/presets_bindings.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/presets/presets_sheet.dart';
import 'package:danaview_editor/src/editor/state/presets_controller.dart';
import 'package:danaview_editor/src/editor/wiring/action_bindings.dart' show mergeEditorActionBindings;
import 'package:danaview_ui_kit/danaview_ui_kit.dart' show DanaviewButton;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'presets_rig.dart';

Finder _k(Key k) => find.byKey(k);

Future<void> _menu(TranscriptRig rig, String presetId, String item) async {
  await tapKey(rig.tester, PresetsKeys.menu(presetId));
  await rig.tester.pumpAndSettle();
  await rig.tester.tap(find.text(item).last);
  await rig.tester.pumpAndSettle();
}

Future<void> _typeAndConfirm(TranscriptRig rig, String text, String confirm) async {
  await rig.tester.enterText(find.byType(EditableText).last, text);
  await rig.tester.pump();
  await rig.tester.tap(find.text(confirm).last);
  await settle(rig);
}

SubtitleTrackData _t(TranscriptRig rig) => laneT(rig).subtitle!;

class _Ctx implements EditorActionContext {
  _Ctx(this.rig);

  final TranscriptRig rig;

  @override
  BuildContext get context => rig.tester.element(_k(PresetsKeys.styleRow));

  @override
  ProjectId get projectId => rig.id;

  @override
  EditorActionSource get source => EditorActionSource.button;

  @override
  T read<T>(ProviderListenable<T> provider) => rig.container.read(provider);
}

void main() {
  testTranscript('the style row opens the sheet; a tile tap applies the preset as one entry', (tester) async {
    final rig = await pumpPresetsRig(tester, store: PresetsWorld().store());
    expect(_k(PresetsKeys.styleRow), findsOneWidget);
    expect(find.text('${PresetsStrings.presetLabel}: ${PresetsStrings.noPreset}'), findsOneWidget);
    await openSheet(rig);
    expect(_k(PresetsKeys.sheet), findsOneWidget);
    for (final p in BuiltInSubtitlePresets.all) {
      expect(_k(PresetsKeys.tile(p.id)), findsOneWidget, reason: p.id);
    }
    expect(_k(PresetsKeys.empty), findsOneWidget);
    expect(find.text(PresetsStrings.emptyMine), findsOneWidget);

    const p = BuiltInSubtitlePresets.tiktokBold;
    await expectOneEntry(rig, () async {
      await tapKey(tester, PresetsKeys.preview(p.id));
      await tester.pumpAndSettle();
    });
    expect(SubtitlePresetValues.of(_t(rig)), p.values);
    expect(_t(rig).presetRef, p.ref);
    expect(_k(PresetsKeys.inUse(p.id)), findsOneWidget);
    expect(_k(PresetsKeys.modified(p.id)), findsNothing);

    // Diverge: "Modified" on the tile and in the style row; undo clears it.
    rig.editor.apply(SetSubtitleStyle(Tr.t, p.values.style.copyWith(fontSizePt: 70)));
    await tester.pumpAndSettle();
    expect(_k(PresetsKeys.modified(p.id)), findsOneWidget);
    expect(_k(PresetsKeys.styleModified), findsOneWidget);
    rig.editor.undo();
    await tester.pumpAndSettle();
    expect(_k(PresetsKeys.modified(p.id)), findsNothing);

    // Apply from the menu too (another entry); undo restores the earlier values.
    await expectOneEntry(rig, () => _menu(rig, BuiltInSubtitlePresets.cinema.id, PresetsStrings.apply));
    expect(SubtitlePresetValues.of(_t(rig)), BuiltInSubtitlePresets.cinema.values);
    rig.editor.undo();
    await tester.pumpAndSettle();
    expect(_t(rig).presetRef, p.ref);
  });

  testTranscript('save, rename, duplicate, update and delete through the sheet; tracks keep their values', (tester) async {
    final world = PresetsWorld();
    final rig = await pumpPresetsRig(tester, store: world.store());
    rig.editor.apply(SetSubtitleStyle(Tr.t, const SubtitleStyle(fontSizePt: 55, italic: true, color: 0xFF00FFAA)));
    await tester.pump();
    final current = SubtitlePresetValues.of(_t(rig));
    await openSheet(rig);

    // Save current style.
    final entries = rig.entries;
    await tapKey(tester, PresetsKeys.save);
    await tester.pumpAndSettle();
    await _typeAndConfirm(rig, '  Teal   italic ', PresetsStrings.save);
    final state = rig.container.read(presetsControllerProvider);
    expect(state.presets, hasLength(1));
    final saved = state.presets.single;
    expect(saved.name, 'Teal italic');
    expect(saved.values, current);
    expect(rig.entries, entries, reason: 'saving a preset is not an edit');
    expect(_k(PresetsKeys.tile(saved.id)), findsOneWidget);
    expect(_k(PresetsKeys.empty), findsNothing);

    // An invalid name keeps the prompt open.
    await _menu(rig, saved.id, PresetsStrings.rename);
    await rig.tester.enterText(find.byType(EditableText).last, '   ');
    await tester.pump();
    await tester.tap(find.text(PresetsStrings.save).last);
    await tester.pump();
    expect(find.text(PresetsStrings.nameInvalid), findsOneWidget);
    await _typeAndConfirm(rig, 'Teal', PresetsStrings.save);
    expect(rig.container.read(presetsControllerProvider).presets.single.name, 'Teal');
    expect(find.text('Teal'), findsOneWidget);

    // Duplicate a built-in.
    await _menu(rig, BuiltInSubtitlePresets.karaoke.id, PresetsStrings.duplicate);
    final dup = rig.container.read(presetsControllerProvider).presets.last;
    expect(dup.name, 'Karaoke copy');
    expect(dup.values, BuiltInSubtitlePresets.karaoke.values);

    // Apply the user preset, change the track, update the preset from it.
    await tapKey(tester, PresetsKeys.preview(saved.id));
    await tester.pumpAndSettle();
    expect(_t(rig).presetRef, SubtitlePresetRef(id: saved.id, revision: 1));
    rig.editor.apply(SetSubtitleStyle(Tr.t, current.style.copyWith(fontSizePt: 60)));
    await tester.pumpAndSettle();
    expect(_k(PresetsKeys.modified(saved.id)), findsOneWidget);
    await _menu(rig, saved.id, PresetsStrings.updateFromTrack);
    final updated = rig.container.read(presetsControllerProvider).byId(saved.id)!;
    expect(updated.revision, 2);
    expect(updated.values.style.fontSizePt, 60);
    expect(_k(PresetsKeys.updated(saved.id)), findsOneWidget, reason: 'the track applied revision 1');

    // Delete (confirmed): the track keeps its values and reference; the row says "Custom".
    final before = _t(rig);
    await _menu(rig, saved.id, PresetsStrings.delete);
    expect(find.text(PresetsStrings.deleteTitle), findsOneWidget);
    await tester.tap(find.text(PresetsStrings.deleteConfirm).last);
    await settle(rig);
    expect(rig.container.read(presetsControllerProvider).byId(saved.id), isNull);
    expect(_k(PresetsKeys.tile(saved.id)), findsNothing);
    expect(_t(rig), before);
    expect(find.text('${PresetsStrings.presetLabel}: ${PresetsStrings.customPreset}', skipOffstage: false), findsOneWidget);

    // The duplicate saved here applies in another project (the file is app-level).
    final other = applied(transcriptProject(const ProjectId('pr_other')), [
      applyPresetCommand(Tr.t, (await world.store().byId(dup.id))!),
    ]);
    expect(SubtitlePresetValues.of(laneData(other)), BuiltInSubtitlePresets.karaoke.values);
  });

  testTranscript('deleting can be cancelled', (tester) async {
    final store = PresetsWorld().store();
    final rig = await pumpPresetsRig(tester, store: store);
    final p = await store.save('Keep me', const SubtitlePresetValues());
    await settle(rig, () => rig.container.read(presetsControllerProvider.notifier).refresh());
    await openSheet(rig);
    await _menu(rig, p.id, PresetsStrings.delete);
    await tester.tap(find.text(PresetsStrings.cancel).last);
    await settle(rig);
    expect(rig.container.read(presetsControllerProvider).byId(p.id), isNotNull);
  });

  testTranscript('without a presets store: built-ins only, no save', (tester) async {
    final rig = await pumpPresetsRig(tester);
    await openSheet(rig);
    expect(_k(PresetsKeys.unavailable), findsOneWidget);
    expect(_k(PresetsKeys.builtInGrid), findsOneWidget);
    final save = tester.widget<DanaviewButton>(_k(PresetsKeys.save));
    expect(save.onPressed, isNull);
    await expectOneEntry(rig, () async {
      await tapKey(tester, PresetsKeys.preview(BuiltInSubtitlePresets.minimal.id));
      await tester.pumpAndSettle();
    });
    expect(SubtitlePresetValues.of(_t(rig)), BuiltInSubtitlePresets.minimal.values);
  });

  testTranscript('a locked track shows the notice and applies nothing', (tester) async {
    final rig = await pumpPresetsRig(tester, store: PresetsWorld().store());
    await rig.openPanel(const SubtitlesInspector(track: Tr.locked, section: SubtitlesPanelSection.style));
    await tester.pumpAndSettle();
    // The locked panel's style row still opens the sheet.
    await openSheet(rig);
    expect(_k(PresetsKeys.locked), findsOneWidget);
    final entries = rig.entries;
    await tester.tap(_k(PresetsKeys.preview(BuiltInSubtitlePresets.cinema.id)), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(rig.entries, entries);
  });

  testTranscript('a preset with a missing imported font shows the warning badge', (tester) async {
    final store = PresetsWorld().store();
    final rig = await pumpPresetsRig(tester, store: store);
    final p = await store.save('Imported look', const SubtitlePresetValues(style: SubtitleStyle(fontFamily: missingFontId)));
    await settle(rig, () => rig.container.read(presetsControllerProvider.notifier).refresh());
    await openSheet(rig);
    expect(_k(PresetsKeys.missingFont(p.id)), findsOneWidget);
    for (final b in BuiltInSubtitlePresets.all) {
      expect(_k(PresetsKeys.missingFont(b.id)), findsNothing, reason: b.id);
    }
    expect(find.bySemanticsLabel(RegExp('Imported look.*${PresetsStrings.missingFont}')), findsOneWidget);
  });

  group('the subtitlePresets action', () {
    testTranscript('bound once; hidden with the flag off; opens the sheet of the caption lane', (tester) async {
      expect(presetsBindings, hasLength(1));
      expect(identical(presetsBindings, presetsBindings), isTrue);
      expect(identical(mergeEditorActionBindings()[EditorActionId.subtitlePresets], presetsBindings.single), isTrue);
      final rig = await pumpPresetsRig(tester, store: PresetsWorld().store());
      final b = presetsBindings.single;
      final ctx = _Ctx(rig);
      expect(b.isVisible!(ctx), isTrue);
      expect(b.isEnabled!(ctx), isTrue);
      EditorFlags.debugAutoCaptionsOverride = false;
      expect(b.isVisible!(ctx), isFalse);
      EditorFlags.debugAutoCaptionsOverride = true;
      final run = b.handler(ctx);
      await tester.pumpAndSettle();
      expect(_k(PresetsKeys.sheet), findsOneWidget);
      Navigator.of(tester.element(_k(PresetsKeys.sheet))).pop();
      await tester.pumpAndSettle();
      await run;
    });
  });
}
