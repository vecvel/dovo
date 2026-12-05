// OWNER: AIS-18
//
// The AIS-18 surfaces on the PR matrix (280×500 @1.35, 568×320 @1.35, the keyboard inset, iPad and
// desktop; the full ARCH §17.9 matrix with DOVO_SURFACE_MATRIX=full): no overflow, the owner UI
// rules and neutral borders for the cue section (custom placement, override rows, speaker,
// emotion, word timings, track switches), the speaker editor, the emotion editor, the speaker
// picker and the several-lines style sheet.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_video/src/editor/contracts/contracts.dart';
import 'package:dovo_video/src/editor/panels/cue/cue_override_rows.dart';
import 'package:dovo_video/src/editor/panels/cue/emotion_chip.dart';
import 'package:dovo_video/src/editor/panels/cue/speaker_editor.dart';
import 'package:dovo_video/src/editor/panels/transcript/style_toolbar.dart';
import 'package:dovo_video/src/editor/panels/transcript/transcript_view.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../../support/support.dart';
import 'rich_text_rig.dart';

void _check(WidgetTester tester) {
  expectNoOverflow(tester);
  expectOwnerUiRules(tester);
}

/// Every widget found by [finder] lies inside the screen horizontally.
void _insideWidth(WidgetTester tester, Finder finder, EditorSurface surface) {
  for (final e in finder.evaluate()) {
    final box = e.renderObject! as RenderBox;
    final r = box.localToGlobal(Offset.zero) & box.size;
    expect(r.left, greaterThanOrEqualTo(-0.5), reason: '$finder');
    expect(r.right, lessThanOrEqualTo(surface.size.width + 0.5), reason: '$finder');
  }
}

void main() {
  testTranscriptSurfaces('cue section, every row', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface, open: cueRoute(Tr.t4));
    rig.editor.apply(SetCuePlacement({Tr.t4}, const CuePlacement(vertical: CustomSubtitlePosition(0.3), align: TextAlignH.left)));
    rig.editor.apply(ApplyCueStyle({Tr.t4}, const CueStyleOverride(bold: true, color: 0xFF00FF00, highlight: Opt.value(0xFFFFD400), outline: Opt.off())));
    rig.editor.apply(AssignSpeaker({Tr.t4}, Tr.ana));
    await tester.pump();
    _check(tester);
    expectNeutralBorders(tester);
    for (final row in ['placement', 'y', 'align', 'toolbar', 'resetAll', 'speaker', 'editSpeakers', 'emotion', 'words', 'speakerDisplay', 'emotionStyles']) {
      final f = find.byKey(CueSectionKeys.row(row), skipOffstage: false);
      expect(f, findsOneWidget, reason: row);
      await tester.ensureVisible(f);
      await tester.pump();
      _check(tester);
      _insideWidth(tester, find.byKey(CueSectionKeys.row(row)), surface);
    }
  });

  testTranscriptSurfaces('speaker editor sheet', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface, open: cueRoute(Tr.t1));
    rig.editor.apply(SetTrackSpeakers(Tr.t, const [
      Speaker(id: Tr.ana, name: 'Ana'),
      Speaker(id: SpeakerId('sp_long'), name: 'A speaker with a really long name for narrow phones', colorIndex: 3),
    ]));
    await tester.pump();
    await tapKey(tester, CueSectionKeys.row('editSpeakers'));
    await tester.pumpAndSettle();
    _check(tester);
    _insideWidth(tester, find.byKey(SpeakerEditorKeys.menu(1)), surface);
    _insideWidth(tester, find.byKey(SpeakerEditorKeys.save), surface);
  });

  testTranscriptSurfaces('emotion editor sheet', (tester, surface) async {
    await TranscriptRig.pump(tester, surface: surface, open: cueRoute(Tr.t1));
    await tapKey(tester, EmotionChipKeys.chip);
    await tester.pumpAndSettle();
    _check(tester);
    // The labels scroll sideways in one row: the last one comes fully on screen when scrolled to.
    await tester.ensureVisible(find.byKey(EmotionChipKeys.label(EmotionLabel.excitement)));
    await tester.pumpAndSettle();
    _insideWidth(tester, find.byKey(EmotionChipKeys.label(EmotionLabel.excitement)), surface);
  });

  testTranscriptSurfaces('several lines: style sheet and speaker picker', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    await rig.showRow(Tr.t2);
    await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
    await tester.pump();
    await tapKey(tester, TranscriptViewKeys.action('style'));
    await tester.pumpAndSettle();
    expect(find.byKey(StyleToolbarKeys.sheet), findsNothing, reason: 'one line opens its cue section');
    expect(rig.state.inspector, cueRoute(Tr.t2));
    await rig.openPanel(const SubtitlesInspector(track: Tr.t, section: SubtitlesPanelSection.transcript));
    rig.view.controller
      ..startSelection(Tr.t2)
      ..toggle(Tr.t3);
    await tester.pump();
    await tapKey(tester, TranscriptViewKeys.action('style'));
    await tester.pumpAndSettle();
    expect(find.byKey(StyleToolbarKeys.sheet), findsOneWidget);
    _check(tester);
    _insideWidth(tester, find.byKey(StyleToolbarKeys.toolbar), surface);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await tapKey(tester, TranscriptViewKeys.action('speaker'));
    await tester.pumpAndSettle();
    expect(find.byKey(SpeakerEditorKeys.picker), findsOneWidget);
    _check(tester);
  });
}
