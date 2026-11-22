// OWNER: AIS-18
//
// The AIS-18 actions through the real registry: hidden with rich subtitles off; with them on,
// Bold / Italic / Underline flip the selected captions and Clear styles clears them (one entry
// each), Caption position opens the cue section, Speakers opens the speaker editor; a selection
// without captions disables the style actions. No combo is attached (⌘B/⌘I/⌘U live in the editor).

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/cue/speaker_editor.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor_core/model.dart';

import 'rich_text_rig.dart';

const _ids = [
  EditorActionId.cueStyleBold,
  EditorActionId.cueStyleItalic,
  EditorActionId.cueStyleUnderline,
  EditorActionId.cueStyleClear,
  EditorActionId.cuePlacement,
  EditorActionId.speakers,
];

WidgetActionContext _ctx(TranscriptRig rig) =>
    WidgetActionContext.container(projectId: rig.id, context: rig.tester.element(find.byType(SubtitlesPanel)), container: rig.container);

void main() {
  testTranscript('hidden with rich subtitles off; bound with no combo', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    final registry = rig.container.read(editorActionRegistryProvider);
    final ctx = _ctx(rig);
    for (final id in _ids) {
      expect(registry.spec(id).isBound, isTrue, reason: id.name);
      expect(registry.spec(id).combos, isEmpty, reason: id.name);
      expect(registry.spec(id).isVisible(ctx), isTrue, reason: id.name);
    }
    EditorFlags.debugAutoCaptionsOverride = false;
    for (final id in _ids) {
      expect(registry.spec(id).isVisible(ctx), isFalse, reason: id.name);
      expect(registry.invoke(id, ctx), EditorActionResult.hidden, reason: id.name);
    }
  });

  testTranscript('style actions on the selected captions: one entry each', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    final registry = rig.container.read(editorActionRegistryProvider);
    expect(registry.spec(EditorActionId.cueStyleBold).isEnabled(_ctx(rig)), isFalse, reason: 'nothing selected');
    rig.editor.select(Tr.t2);
    await tester.pump();
    for (final (id, check) in <(EditorActionId, bool Function(CueStyleOverride?))>[
      (EditorActionId.cueStyleBold, (o) => o?.bold == true),
      (EditorActionId.cueStyleItalic, (o) => o?.italic == true),
      (EditorActionId.cueStyleUnderline, (o) => o?.underline == true),
      (EditorActionId.cueStyleClear, (o) => o == null),
    ]) {
      await expectOneEntry(rig, () async {
        expect(registry.invoke(id, _ctx(rig)), EditorActionResult.ran);
        await tester.pump();
      }, reason: id.name);
      expect(check(rig.cueOf(Tr.t2)!.styleOverride), isTrue, reason: id.name);
    }
  });

  testTranscript('a caption on a locked lane disables the style actions', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    rig.editor.select(Tr.l1);
    await tester.pump();
    final registry = rig.container.read(editorActionRegistryProvider);
    expect(registry.spec(EditorActionId.cueStyleBold).isEnabled(_ctx(rig)), isFalse);
  });

  testTranscript('Caption position opens the cue section; Speakers the editor', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    final registry = rig.container.read(editorActionRegistryProvider);
    rig.editor.select(Tr.t3);
    await tester.pump();
    registry.invoke(EditorActionId.cuePlacement, _ctx(rig));
    await tester.pump();
    expect(rig.state.inspector, cueRoute(Tr.t3));
    registry.invoke(EditorActionId.speakers, _ctx(rig));
    await tester.pumpAndSettle();
    expect(find.byKey(SpeakerEditorKeys.editor), findsOneWidget);
    expect(tester.state<SpeakerEditorSheetState>(find.byType(SpeakerEditorSheet)).draft.track, Tr.t);
  });
}
