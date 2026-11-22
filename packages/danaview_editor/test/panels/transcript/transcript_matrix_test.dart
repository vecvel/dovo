// OWNER: AIS-17
// EXTENDED: AIS-18 (the selection bar scrolls to Merge past Style and Speaker)
//
// The transcript surfaces on the PR matrix (280×500 @1.35, 568×320 @1.35, the keyboard inset, iPad
// and desktop; the full ARCH §17.9 matrix with DANAVIEW_SURFACE_MATRIX=full): no overflow and the
// owner UI rules (kit components, Figtree chrome, no round text buttons) for the list, the open
// rich editor, line selection, find with the Follow chip, the empty track and the captions header
// with its Transcript button.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor/src/editor/panels/transcript/rich_cue_editor.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart';

import '../../support/support.dart';
import 'transcript_rig.dart';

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
  testTranscriptSurfaces('transcript with the rich editor open', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    await rig.edit(Tr.t1);
    expect(find.byType(RichCueEditor), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    await tester.ensureVisible(find.byKey(RichCueEditorKeys.done, skipOffstage: false));
    await tester.pump();
    _insideWidth(tester, key(RichCueEditorKeys.done), surface);
    _insideWidth(tester, key(RichCueEditorKeys.field), surface);
    expectNoOverflow(tester);
  });

  testTranscriptSurfaces('line selection bar', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    await rig.showRow(Tr.t2);
    await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
    await tester.pump();
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    _insideWidth(tester, key(TranscriptViewKeys.action('close')), surface);
    // EXTENDED: AIS-18 (Style and Speaker come first; the bar scrolls sideways to Merge).
    await tester.ensureVisible(find.byKey(TranscriptViewKeys.action('merge'), skipOffstage: false));
    await tester.pump();
    _insideWidth(tester, key(TranscriptViewKeys.action('merge')), surface);
  });

  testTranscriptSurfaces('find with matches and the Follow chip', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    await tester.ensureVisible(find.byKey(TranscriptViewKeys.find, skipOffstage: false));
    await tester.pump();
    await tester.enterText(find.descendant(of: key(TranscriptViewKeys.find), matching: find.byType(EditableText)), 'o');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    rig.view.controller.pauseFollow();
    await tester.pump();
    expect(key(TranscriptViewKeys.follow), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    _insideWidth(tester, key(TranscriptViewKeys.next), surface);
    _insideWidth(tester, key(TranscriptViewKeys.follow), surface);
  });

  testTranscriptSurfaces('empty track', (tester, surface) async {
    await TranscriptRig.pump(tester, surface: surface, open: const SubtitlesInspector(track: Tr.empty, section: SubtitlesPanelSection.transcript));
    expect(find.byKey(TranscriptViewKeys.empty, skipOffstage: false), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
  });

  testTranscriptSurfaces('captions header with the Transcript button', (tester, surface) async {
    await TranscriptRig.pump(tester, surface: surface, open: const SubtitlesInspector(track: Tr.t));
    expect(key(SubtitlesPanelKeys.transcript), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    _insideWidth(tester, key(SubtitlesPanelKeys.menu), surface);
  });
}
