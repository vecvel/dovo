// OWNER: AIS-18
//
// Speakers (U13, D-59): the table draft, then the editor sheet in the real panel (rename, merge
// reassigns cues, delete clears them, a blank name blocks Save), each Save one `SetTrackSpeakers`
// entry; and the transcript's Speaker action for several lines (`AssignSpeaker`, one entry).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/panels/cue/cue_override_rows.dart';
import 'package:danaview_editor/src/editor/panels/cue/speaker_editor.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';

import 'rich_text_rig.dart';

const SpeakerId _ben = SpeakerId('sp_ben');
const Speaker _anaS = Speaker(id: Tr.ana, name: 'Ana');
const Speaker _benS = Speaker(id: _ben, name: 'Ben', colorIndex: 1);

/// Adds Ben to lane T and gives him t2 and t3 (two entries, before the test's own).
Future<void> _withBen(TranscriptRig rig) async {
  rig.editor.apply(SetTrackSpeakers(Tr.t, const [_anaS, _benS]));
  rig.editor.apply(AssignSpeaker({Tr.t2, Tr.t3}, _ben));
  await rig.tester.pump();
}

Future<SpeakerEditorSheetState> _openEditor(WidgetTester tester) async {
  await tapKey(tester, CueSectionKeys.row('editSpeakers'));
  await tester.pumpAndSettle();
  expect(find.byKey(SpeakerEditorKeys.editor), findsOneWidget);
  return tester.state<SpeakerEditorSheetState>(find.byType(SpeakerEditorSheet));
}

void main() {
  group('SpeakerTableDraft', () {
    test('unchanged is no command; add, rename, recolour', () {
      final d = SpeakerTableDraft(Tr.t, const [_anaS, _benS]);
      expect(d.command(), isNull);
      d
        ..add()
        ..rename(0, 'Anna')
        ..nextColour(1);
      final c = d.command()!;
      expect(c.speakers.map((s) => s.name), ['Anna', 'Ben', 'Speaker 3']);
      expect(c.speakers[1].colorIndex, 2);
      expect(c.speakers[2].id, newSpeakerId);
      expect(c.merge, isEmpty);
    });

    test('merge maps the speaker and chains earlier merges; delete drops merges into it', () {
      final d = SpeakerTableDraft(Tr.t, const [_anaS, _benS, Speaker(id: SpeakerId('sp_cy'), name: 'Cy')])
        ..mergeInto(2, 1)
        ..mergeInto(1, 0);
      expect(d.entries.map((e) => e.name), ['Ana']);
      expect(d.command()!.merge, {const SpeakerId('sp_cy'): Tr.ana, _ben: Tr.ana});
      final e = SpeakerTableDraft(Tr.t, const [_anaS, _benS])
        ..mergeInto(1, 0)
        ..delete(0);
      expect(e.merges, isEmpty);
      expect(e.command()!.speakers, isEmpty);
    });

    test('a blank name blocks saving', () {
      final d = SpeakerTableDraft(Tr.t, const [_anaS])..rename(0, '  ');
      expect(d.problem, isNotNull);
      expect(d.command(), isNull);
    });
  });

  testTranscript('merge reassigns cues in one entry', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await _withBen(rig);
    await _openEditor(tester);
    await tester.tap(find.byKey(SpeakerEditorKeys.menu(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Merge into Ana'));
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () async {
      await tester.tap(find.byKey(SpeakerEditorKeys.save));
      await tester.pumpAndSettle();
    });
    expect(laneT(rig).subtitle!.speakers, [_anaS]);
    expect(rig.cueOf(Tr.t2)!.speaker, Tr.ana);
    expect(rig.cueOf(Tr.t3)!.speaker, Tr.ana);
    expect(rig.cueOf(Tr.t1)!.speaker, Tr.ana);
  });

  testTranscript('rename, add and delete: one entry on Save', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await _withBen(rig);
    await _openEditor(tester);
    await tester.enterText(find.descendant(of: find.byKey(SpeakerEditorKeys.name(0)), matching: find.byType(EditableText)), 'Anna');
    await tester.pump();
    await tester.tap(find.byKey(SpeakerEditorKeys.add));
    await tester.pump();
    await tester.tap(find.byKey(SpeakerEditorKeys.menu(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete speaker'));
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () async {
      await tester.ensureVisible(find.byKey(SpeakerEditorKeys.save));
      await tester.tap(find.byKey(SpeakerEditorKeys.save));
      await tester.pumpAndSettle();
    });
    final speakers = laneT(rig).subtitle!.speakers;
    expect(speakers.map((s) => s.name), ['Anna', 'Speaker 3']);
    expect(speakers.first.id, Tr.ana);
    expect(speakers.last.id.value, startsWith('sp_'));
    expect(speakers.last.id, isNot(newSpeakerId));
    expect(rig.cueOf(Tr.t2)!.speaker, isNull, reason: 'Ben was deleted');
    expect(rig.cueOf(Tr.t1)!.speaker, Tr.ana);
  });

  testTranscript('a blank name keeps the sheet open and changes nothing', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await _openEditor(tester);
    await tester.enterText(find.descendant(of: find.byKey(SpeakerEditorKeys.name(0)), matching: find.byType(EditableText)), ' ');
    await tester.pump();
    final before = rig.entries;
    await tester.tap(find.byKey(SpeakerEditorKeys.save));
    await tester.pumpAndSettle();
    expect(rig.entries, before);
    expect(find.byKey(SpeakerEditorKeys.problem), findsOneWidget);
    expect(find.byKey(SpeakerEditorKeys.editor), findsOneWidget);
  });

  testTranscript('the transcript Speaker action assigns several lines in one entry', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    await rig.showRow(Tr.t2);
    await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
    await tester.pump();
    await rig.showRow(Tr.t4);
    await tester.tap(key(TranscriptViewKeys.row(Tr.t4)));
    await tester.pump();
    await tapKey(tester, TranscriptViewKeys.action('speaker'));
    await tester.pumpAndSettle();
    expect(find.byKey(SpeakerEditorKeys.picker), findsOneWidget);
    await expectOneEntry(rig, () async {
      await tester.tap(find.byKey(SpeakerEditorKeys.option(Tr.ana.value)));
      await tester.pumpAndSettle();
    });
    expect(rig.cueOf(Tr.t2)!.speaker, Tr.ana);
    expect(rig.cueOf(Tr.t4)!.speaker, Tr.ana);
    expect(find.byKey(SpeakerEditorKeys.picker), findsNothing);
  });
}
