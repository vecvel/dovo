// OWNER: AIS-18
//
// The cue section (U13) in the real captions panel: placement, alignment, the override rows with
// Reset and "Reset to track style", the speaker picker, the emotion chip (manual set, intensity,
// clear), Estimate timings, the track's speaker display and emotion styles, Back. Each control
// dispatches its command with one history entry. With rich subtitles off the route shows the
// 1.1 caption list.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/contracts/contracts.dart';
import 'package:dovo_editor/src/editor/panels/cue/cue_override_rows.dart';
import 'package:dovo_editor/src/editor/panels/cue/cue_placement_row.dart';
import 'package:dovo_editor/src/editor/panels/cue/cue_section.dart';
import 'package:dovo_editor/src/editor/panels/cue/emotion_chip.dart';
import 'package:dovo_editor/src/editor/panels/subtitles_panel.dart';
import 'package:dovo_editor/src/editor/panels/transcript/style_toolbar.dart';
import 'package:dovo_editor_core/eval.dart' show CueStyleField;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import 'rich_text_rig.dart';

Key _choice(CueVerticalChoice c) => ValueKey<String>('cue.choice.$c');

Future<void> _tapTextIn(WidgetTester tester, Key row, String text) async {
  await tester.ensureVisible(find.byKey(row, skipOffstage: false));
  await tester.pump();
  await tester.tap(find.descendant(of: find.byKey(row), matching: find.text(text)));
  await tester.pump();
  await tester.pump();
}

void main() {
  test('placement choices', () {
    expect(CueVerticalChoice.of(null), CueVerticalChoice.track);
    expect(CueVerticalChoice.of(const CustomSubtitlePosition(0.5)), CueVerticalChoice.middle);
    expect(CueVerticalChoice.of(const CustomSubtitlePosition(0.3)), CueVerticalChoice.custom);
    const align = CuePlacement(align: TextAlignH.left);
    expect(placementWith(align, CueVerticalChoice.top, SubtitlePosition.bottom), const CuePlacement(vertical: SubtitlePosition.top, align: TextAlignH.left));
    expect(placementWith(const CuePlacement(vertical: SubtitlePosition.top), CueVerticalChoice.track, SubtitlePosition.bottom), isNull);
    expect(placementWith(null, CueVerticalChoice.custom, const CustomSubtitlePosition(0.2))!.vertical, const CustomSubtitlePosition(0.2));
  });

  testTranscript('placement and alignment: one entry each', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    expect(find.byType(CueSection), findsOneWidget);
    CuePlacement? p() => rig.cueOf(Tr.t2)!.placement;
    await expectOneEntry(rig, () => tapKey(tester, _choice(CueVerticalChoice.top)));
    expect(p()!.vertical, SubtitlePosition.top);
    await expectOneEntry(rig, () => tapKey(tester, _choice(CueVerticalChoice.middle)));
    expect(p()!.vertical, const CustomSubtitlePosition(0.5));
    await expectOneEntry(rig, () => tapKey(tester, _choice(CueVerticalChoice.custom)));
    expect(p()!.vertical, const CustomSubtitlePosition(0.8));
    expect(find.byKey(CueSectionKeys.row('y'), skipOffstage: false), findsOneWidget);
    await expectOneEntry(rig, () => _tapTextIn(tester, CueSectionKeys.row('align'), 'Right'));
    expect(p()!.align, TextAlignH.right);
    await expectOneEntry(rig, () => tapKey(tester, _choice(CueVerticalChoice.track)));
    expect(p(), const CuePlacement(align: TextAlignH.right));
    await expectOneEntry(rig, () => _tapTextIn(tester, CueSectionKeys.row('align'), 'Track'));
    expect(p(), isNull, reason: 'an empty placement returns the cue to its track');
  });

  testTranscript('override rows: a field Reset and Reset to track style', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t4));
    expect(find.byKey(CueSectionKeys.row('field.fontFamily'), skipOffstage: false), findsOneWidget);
    expect(find.byKey(CueSectionKeys.row('field.sizeScale'), skipOffstage: false), findsOneWidget);
    await expectOneEntry(rig, () => tapKey(tester, StyleToolbarKeys.control('bold')));
    expect(rig.cueOf(Tr.t4)!.styleOverride!.bold, isTrue);
    await expectOneEntry(rig, () => tapKey(tester, CueSectionKeys.reset(CueStyleField.bold)));
    expect(rig.cueOf(Tr.t4)!.styleOverride, const CueStyleOverride(fontFamily: 'Bebas', sizeScale: 1.2));
    await expectOneEntry(rig, () => tapKey(tester, CueSectionKeys.reset(CueStyleField.sizeScale)));
    expect(rig.cueOf(Tr.t4)!.styleOverride, const CueStyleOverride(fontFamily: 'Bebas'));
    await expectOneEntry(rig, () => tapKey(tester, CueSectionKeys.row('resetAll')));
    expect(rig.cueOf(Tr.t4)!.styleOverride, isNull);
    expect(find.byKey(CueSectionKeys.row('field.fontFamily'), skipOffstage: false), findsNothing);
  });

  testTranscript('speaker picker assigns and clears', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await tapKey(tester, CueSectionKeys.row('speaker'));
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () async {
      await tester.tap(find.text('Ana').last);
      await tester.pumpAndSettle();
    });
    expect(rig.cueOf(Tr.t2)!.speaker, Tr.ana);
    await tapKey(tester, CueSectionKeys.row('speaker'));
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () async {
      await tester.tap(find.text('No speaker').last);
      await tester.pumpAndSettle();
    });
    expect(rig.cueOf(Tr.t2)!.speaker, isNull);
  });

  testTranscript('emotion: manual set, intensity and clear', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await tapKey(tester, EmotionChipKeys.chip);
    await tester.pumpAndSettle();
    expect(find.byKey(EmotionChipKeys.sheet), findsOneWidget);
    await expectOneEntry(rig, () => tapKey(tester, EmotionChipKeys.label(EmotionLabel.sadness)));
    expect(rig.cueOf(Tr.t2)!.emotion,
        const CueEmotion(label: EmotionLabel.sadness, intensity: 1, confidence: 1, source: EmotionSource.manual));
    await expectOneEntry(rig, () => _tapTextIn(tester, EmotionChipKeys.intensity, 'Strong'));
    expect(rig.cueOf(Tr.t2)!.emotion!.intensity, 3);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () => tapKey(tester, EmotionChipKeys.clear));
    expect(rig.cueOf(Tr.t2)!.emotion, isNull);
  });

  testTranscript('the AI emotion of a cue shows its source and can be replaced by hand', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t1));
    expect(find.text('Set by you'), findsOneWidget, reason: 'the rig emotion is manual by default');
    await tapKey(tester, EmotionChipKeys.chip);
    await tester.pumpAndSettle();
    await expectOneEntry(rig, () => tapKey(tester, EmotionChipKeys.label(EmotionLabel.anger)));
    expect(rig.cueOf(Tr.t1)!.emotion!.label, EmotionLabel.anger);
    expect(rig.cueOf(Tr.t1)!.text, 'Hello brave world', reason: 'only the emotion changes');
  });

  testTranscript('word timings: Estimate timings is one entry', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    expect(find.descendant(of: find.byKey(CueSectionKeys.row('words'), skipOffstage: false), matching: find.text('None', skipOffstage: false)), findsOneWidget);
    await expectOneEntry(rig, () => tapKey(tester, CueSectionKeys.row('estimate')));
    final words = rig.cueOf(Tr.t2)!.words;
    expect(words, hasLength(2));
    expect(words.every((w) => w.estimated), isTrue);
    expect(find.descendant(of: find.byKey(CueSectionKeys.row('words'), skipOffstage: false), matching: find.text('Estimated', skipOffstage: false)), findsOneWidget);
  });

  testTranscript('track switches: speaker display and emotion styles', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: cueRoute(Tr.t2));
    await expectOneEntry(rig, () => _tapTextIn(tester, CueSectionKeys.row('speakerDisplay'), 'Both'));
    expect(laneT(rig).subtitle!.speakerDisplay, SpeakerDisplay.prefixAndColor);
    await expectOneEntry(rig, () async {
      await tester.ensureVisible(find.byKey(CueSectionKeys.row('emotionStyles'), skipOffstage: false));
      await tester.pump();
      await tester.tap(find.byKey(CueSectionKeys.row('emotionStyles')));
      await tester.pump();
    });
    expect(laneT(rig).subtitle!.emotionStyles, isTrue);
  });

  testTranscript('Back returns to the transcript; no cue shows a notice', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.t, section: SubtitlesPanelSection.cue));
    expect(find.byKey(CueSectionKeys.notice), findsOneWidget);
    await rig.openPanel(cueRoute(Tr.t3));
    expect(find.byKey(CueSectionKeys.notice), findsNothing);
    await tapKey(tester, CueSectionKeys.back);
    final route = rig.state.inspector! as SubtitlesInspector;
    expect(route.section, SubtitlesPanelSection.transcript);
    expect(route.cue, Tr.t3);
  });

  testTranscript('the line settings button of the rich editor opens the cue section', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    await rig.edit(Tr.t2);
    await tapKey(tester, StyleToolbarKeys.control('line'));
    expect(rig.state.inspector, cueRoute(Tr.t2));
    expect(find.byType(CueSection), findsOneWidget);
  });

  testTranscript('locked lane: everything disabled', (tester) async {
    final rig = await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.locked, cue: Tr.l1, section: SubtitlesPanelSection.cue));
    final before = rig.entries;
    await tapKey(tester, _choice(CueVerticalChoice.top));
    await tapKey(tester, StyleToolbarKeys.control('bold'));
    expect(rig.entries, before);
  });

  testTranscript('with rich subtitles off the cue route shows the 1.1 caption list', (tester) async {
    await TranscriptRig.pump(tester, open: cueRoute(Tr.t2), flag: false);
    expect(find.byType(CueSection), findsNothing);
    expect(find.byKey(SubtitlesPanelKeys.sections), findsOneWidget);
  });
}
