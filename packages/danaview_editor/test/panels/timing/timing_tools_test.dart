// OWNER: AIS-19
//
// The timing tools in the editor (AI_STUDIO_PLAN §4.3 U13, AIS-19): every button is one history
// entry (or a notice and no entry), Snap to speech with words, with energy only and with neither
// (a no-op with a notice), locked lanes, the timing actions (visibility with rich subtitles off,
// ⌘/Ctrl+Enter, split at the playhead, merge with previous, snap a whole lane or the selected
// cues, estimate word timings) and a cue edge drag on the timeline snapping to a word boundary.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/actions/ais_action_meta.dart' show splitCueAtCursorCombo;
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/transcript/timing_tools.dart';
import 'package:danaview_editor/src/editor/timeline/timeline_hit.dart' show TrimEdge;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../timeline/interaction/interaction_support.dart' as ix;
import 'timing_rig.dart';

void main() {
  group('tools', () {
    testTiming('nudges: one entry per tap, on the grid', (tester) async {
      final rig = await TimingRig.pump(tester);
      final before = rig.entries;
      await rig.tap(TimingToolsKeys.nudge(CueEdge.start, TimingStep.frameForward));
      expect(rig.cueOf(Tm.a)!.start, frames(31));
      await rig.tap(TimingToolsKeys.nudge(CueEdge.end, TimingStep.msForward));
      expect(rig.cueOf(Tm.a)!.end, frames(93));
      await rig.tap(TimingToolsKeys.nudge(CueEdge.whole, TimingStep.msBack));
      expect(rig.cueOf(Tm.a)!.range, TimeRange(frames(28), frames(90)));
      expect(rig.entries, before + 3);
      expect(find.text('00:00:00.28'), findsOneWidget, reason: 'the start row shows the new time');
    });

    testTiming('an edge stopped by a neighbour adds no entry; no room for a move is a notice', (tester) async {
      final rig = await TimingRig.pump(tester, cue: Tm.c);
      final before = rig.entries;
      await rig.tap(TimingToolsKeys.nudge(CueEdge.start, TimingStep.frameBack));
      expect(rig.cueOf(Tm.c)!.start, 6 * s);
      await rig.tap(TimingToolsKeys.nudge(CueEdge.whole, TimingStep.frameBack));
      expect(find.text(TimingStrings.noRoom), findsOneWidget);
      expect(rig.entries, before);
    });

    testTiming('Set to playhead: start and end; the wrong side is a notice', (tester) async {
      final rig = await TimingRig.pump(tester);
      await rig.seek(frames(45));
      await rig.tap(TimingToolsKeys.toPlayhead(CueEdge.start));
      expect(rig.cueOf(Tm.a)!.start, frames(45));
      await rig.seek(frames(100));
      await rig.tap(TimingToolsKeys.toPlayhead(CueEdge.end));
      expect(rig.cueOf(Tm.a)!.end, frames(100));
      final before = rig.entries;
      await rig.seek(frames(10));
      await rig.tap(TimingToolsKeys.toPlayhead(CueEdge.end));
      expect(find.text(TimingStrings.playheadWrongSide), findsOneWidget);
      expect(rig.entries, before);
    });

    testTiming('split at the playhead and merge with the neighbours', (tester) async {
      final rig = await TimingRig.pump(tester, cue: Tm.b);
      await rig.tap(TimingToolsKeys.split);
      expect(find.text(TimingStrings.playheadOutside), findsOneWidget, reason: 'the playhead is at 0');
      await rig.seek(5 * s);
      final before = rig.entries;
      await rig.tap(TimingToolsKeys.split);
      expect(rig.cues(), hasLength(5));
      expect(rig.cueOf(Tm.b)!.range, TimeRange(4 * s, 5 * s));
      expect(rig.entries, before + 1);
      await rig.tap(TimingToolsKeys.mergeNext);
      expect(rig.cueOf(Tm.b)!.range, TimeRange(4 * s, 6 * s));
      await rig.tap(TimingToolsKeys.mergePrevious);
      expect(rig.cueOf(Tm.a)!.range, TimeRange(1 * s, 6 * s));
      expect(rig.cueOf(Tm.b), isNull);
      expect(rig.entries, before + 3);
    });

    testTiming('merge with previous is disabled on the first cue', (tester) async {
      await TimingRig.pump(tester);
      expect(tester.widget<DanaviewButton>(key(TimingToolsKeys.mergePrevious)).onPressed, isNull);
      expect(tester.widget<DanaviewButton>(key(TimingToolsKeys.mergeNext)).onPressed, isNotNull);
    });

    testTiming('snap to speech with words: one entry, start to the first word, end to the last + 120 ms', (tester) async {
      final rig = await TimingRig.pump(tester);
      final before = rig.entries;
      await rig.tap(TimingToolsKeys.snap);
      expect(rig.cueOf(Tm.a)!.range, TimeRange(frames(36), frames(82)));
      expect(rig.entries, before + 1);
      expect(rig.state.history.undoLabel, 'Snap to speech');
    });

    testTiming('snap to speech with neither words nor energy is a no-op with a notice', (tester) async {
      final rig = await TimingRig.pump(tester, cue: Tm.b);
      final before = rig.entries;
      await rig.tap(TimingToolsKeys.snap);
      expect(find.text(TimingStrings.nothingToSnapTo), findsOneWidget);
      expect(rig.entries, before);
      expect(rig.cueOf(Tm.b)!.range, TimeRange(4 * s, 6 * s));
    });

    testTiming('snap to speech with energy only', (tester) async {
      final rig = await TimingRig.pump(tester, cue: Tm.b, energy: speechOver([(4300, 5600)]));
      await rig.tap(TimingToolsKeys.snap);
      expect(rig.cueOf(Tm.b)!.range, TimeRange(frames(129), frames(172)));
      await rig.tap(TimingToolsKeys.snap);
      expect(find.text(TimingStrings.alreadySnapped), findsOneWidget);
    });

    testTiming('a cue on a locked lane shows the tools disabled', (tester) async {
      await TimingRig.pump(tester, cue: Tm.l1, track: Tm.locked);
      expect(tester.widget<DanaviewButton>(key(TimingToolsKeys.snap)).onPressed, isNull);
      expect(tester.widget<DanaviewIconButton>(key(TimingToolsKeys.nudge(CueEdge.start, TimingStep.frameBack))).onPressed, isNull);
    });

    testTiming('controls carry semantics labels', (tester) async {
      await TimingRig.pump(tester);
      expect(find.bySemanticsLabel('Start 1 frame earlier'), findsOneWidget);
      expect(find.bySemanticsLabel('Caption 100 ms later'), findsOneWidget);
      expect(find.bySemanticsLabel('Set end to playhead'), findsOneWidget);
      expect(find.bySemanticsLabel('Start 00:00:01.00'), findsOneWidget);
    });
  });

  group('actions', () {
    testTiming('hidden with rich subtitles off, no shortcut', (tester) async {
      final rig = await TimingRig.pump(tester, flag: false);
      final registry = rig.container.read(editorActionRegistryProvider);
      for (final id in [
        EditorActionId.splitCueAtCursor,
        EditorActionId.mergeCueWithPrevious,
        EditorActionId.snapCueToSpeech,
        EditorActionId.estimateWordTimings,
      ]) {
        expect(registry.spec(id).isBound, isTrue, reason: id.name);
        expect(registry.spec(id).isVisible(rig.actionContext), isFalse, reason: id.name);
      }
      expect(registry.spec(EditorActionId.splitCueAtCursor).combos, isEmpty);
    });

    testTiming('⌘/Ctrl+Enter splits the selected cue at the playhead', (tester) async {
      final rig = await TimingRig.pump(tester);
      final registry = rig.container.read(editorActionRegistryProvider);
      expect(registry.spec(EditorActionId.splitCueAtCursor).combos, [splitCueAtCursorCombo]);
      expect(registry.invoke(EditorActionId.splitCueAtCursor, rig.actionContext), EditorActionResult.disabled, reason: 'nothing selected');
      rig.editor.select(Tm.b);
      await rig.seek(5 * s);
      final before = rig.entries;
      expect(registry.invoke(EditorActionId.splitCueAtCursor, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(rig.cueOf(Tm.b)!.range, TimeRange(4 * s, 5 * s));
      expect(rig.entries, before + 1);
    });

    testTiming('merge with previous', (tester) async {
      final rig = await TimingRig.pump(tester);
      final registry = rig.container.read(editorActionRegistryProvider);
      rig.editor.select(Tm.a);
      expect(registry.invoke(EditorActionId.mergeCueWithPrevious, rig.actionContext), EditorActionResult.disabled);
      rig.editor.select(Tm.c);
      expect(registry.invoke(EditorActionId.mergeCueWithPrevious, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(rig.cueOf(Tm.b)!.range, TimeRange(4 * s, 8 * s));
    });

    testTiming('snap the whole lane (lane selected) or only the selected cues, one entry each', (tester) async {
      final rig = await TimingRig.pump(tester, energy: speechOver([(4300, 5600)]));
      final registry = rig.container.read(editorActionRegistryProvider);
      rig.editor.select(Tm.b);
      final before = rig.entries;
      expect(registry.invoke(EditorActionId.snapCueToSpeech, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(rig.cueOf(Tm.b)!.range, TimeRange(frames(129), frames(172)));
      expect(rig.cueOf(Tm.a)!.range, TimeRange(1 * s, 3 * s), reason: 'only the selection');
      rig.editor.selectAt(Tm.t, 9 * s);
      expect(rig.state.selection.items, isEmpty);
      expect(registry.invoke(EditorActionId.snapCueToSpeech, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(rig.cueOf(Tm.a)!.range, TimeRange(frames(36), frames(82)));
      expect(rig.entries, before + 2);
      final cues = rig.cues();
      for (var i = 1; i < cues.length; i++) {
        expect(cues[i].start, greaterThanOrEqualTo(cues[i - 1].end));
      }
    });

    testTiming('estimate word timings: the cues without words, one entry; then a notice', (tester) async {
      final rig = await TimingRig.pump(tester);
      final registry = rig.container.read(editorActionRegistryProvider);
      rig.editor.selectAt(Tm.t, 9 * s);
      final before = rig.entries;
      expect(registry.invoke(EditorActionId.estimateWordTimings, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(rig.entries, before + 1);
      expect(rig.cueOf(Tm.b)!.words, isNotEmpty);
      expect(rig.cueOf(Tm.c)!.words.every((w) => w.estimated), isTrue);
      expect(registry.invoke(EditorActionId.estimateWordTimings, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      expect(find.text(TimingStrings.allTimed), findsOneWidget);
      expect(rig.entries, before + 1);
    });

    testTiming('a locked lane disables the lane actions', (tester) async {
      final rig = await TimingRig.pump(tester);
      final registry = rig.container.read(editorActionRegistryProvider);
      rig.editor.selectAt(Tm.locked, 5 * s);
      expect(registry.spec(EditorActionId.snapCueToSpeech).isEnabled(rig.actionContext), isFalse);
      expect(registry.spec(EditorActionId.snapCueToSpeech).disabledReason?.call(rig.actionContext), TimingStrings.notEditable);
    });
  });

  group('timeline', () {
    testWidgets('a cue edge drag snaps to a word boundary of its lane', (tester) async {
      final p = ix.interactionProject();
      final tracks = [
        for (final t in p.timeline.tracks)
          if (t.id == const TrackId('tr_subs'))
            t.copyWith(items: [
              for (final c in t.items.cast<SubtitleCue>()) c.id == const ItemId('cue_1') ? c.copyWith(words: [word(0, 5, 100, 700)]) : c,
            ])
          else
            t,
      ];
      final t = await ix.pumpTimeline(tester, project: p.copyWith(timeline: p.timeline.copyWith(tracks: tracks)));
      final i = ix.interactionOf(t);
      await tester.tapAt(t.at(tester, 1500000, 'tr_subs'));
      await tester.pump();
      expect(t.state.selection.items, {const ItemId('cue_1')});
      final from = ix.trimHandleAt(tester, t, 'cue_1', TrimEdge.end);
      final g = await tester.startGesture(from);
      // The end (2 s) dragged to 1.76 s: the word "Hello" ends at 1.7 s (60 ms, 3.6 px away).
      final dx = t.at(tester, 1760000, 'tr_subs').dx - t.at(tester, 2 * s, 'tr_subs').dx;
      await g.moveBy(Offset(dx / 2, 0));
      await g.moveBy(Offset(dx / 2, 0));
      await tester.pump();
      expect(i.snapGuide?.word, isTrue);
      expect(i.snapGuide?.time, 1700000);
      await g.up();
      await tester.pump();
      expect(t.item('cue_1').range, TimeRange(1 * s, 1700000));
      expect(t.historyDepth, 1);
    });
  });
}
