// OWNER: AIS-17
// EXTENDED: AIS-18 (the selection bar scrolls to Delete past Style and Speaker)
//
// The transcript view and the rich cue editor in the real captions panel (AI_STUDIO_PLAN §4.3 U4,
// U11): the header button (only with rich subtitles on), the `transcriptView` action and its T
// shortcut, rows (timestamp, speaker and emotion chips, rich text, badges), tap-to-seek (exact,
// stays paused), follow/unfollow, typing (one history entry per coalesce window, spans survive),
// CJK IME composing, the split/merge/line-break keys, line selection (merge, delete), find, the kit
// context menu, the playhead never rebuilding the view, and locked/empty tracks.

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/strings/transcript_strings.dart';
import 'package:danaview_editor/src/editor/actions/ais_action_meta.dart' show transcriptViewCombo;
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor/src/editor/panels/transcript/rich_cue_editor.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import 'transcript_rig.dart';

/// Types [text] at the end of the open editor as one platform edit.
Future<void> typeAtEnd(WidgetTester tester, String text) async {
  final current = tester.state<RichCueEditorState>(find.byType(RichCueEditor)).controller.text;
  final next = '$current$text';
  tester.testTextInput.updateEditingValue(TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length)));
  await tester.pump();
}

void main() {
  group('entry points', () {
    testTranscript('with rich subtitles off the panel is 1.1: no Transcript button, the section falls back to the list', (tester) async {
      final rig = await TranscriptRig.pump(tester, flag: false);
      expect(key(SubtitlesPanelKeys.transcript), findsNothing);
      expect(find.byType(TranscriptView), findsNothing);
      expect(key(SubtitlesPanelKeys.sections), findsOneWidget);
      final registry = rig.container.read(editorActionRegistryProvider);
      expect(registry.spec(EditorActionId.transcriptView).isVisible(rig.actionContext), isFalse);
      expect(registry.spec(EditorActionId.transcriptView).combos, isEmpty);
    });

    testTranscript('the header button toggles the transcript; the transcriptView action and T open it', (tester) async {
      final rig = await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.t));
      expect(find.byType(TranscriptView), findsNothing);
      await tester.tap(key(SubtitlesPanelKeys.transcript));
      await tester.pump();
      await tester.pump();
      expect(find.byType(TranscriptView), findsOneWidget);
      expect(key(SubtitlesPanelKeys.sections), findsNothing, reason: 'the button shows the state');
      expect(tester.widget<DanaviewIconButton>(key(SubtitlesPanelKeys.transcript)).selected, isTrue);
      await tester.tap(key(SubtitlesPanelKeys.transcript));
      await tester.pump();
      await tester.pump();
      expect(find.byType(TranscriptView), findsNothing);

      final registry = rig.container.read(editorActionRegistryProvider);
      expect(registry.spec(EditorActionId.transcriptView).combos, [transcriptViewCombo]);
      rig.editor.select(Tr.t2);
      expect(registry.invoke(EditorActionId.transcriptView, rig.actionContext), EditorActionResult.ran);
      await tester.pump();
      await tester.pump();
      final route = rig.state.inspector as SubtitlesInspector;
      expect(route.track, Tr.t);
      expect(route.section, SubtitlesPanelSection.transcript);
      expect(find.byType(TranscriptView), findsOneWidget);
      expect(EditorFlags.autoCaptionsEnabled, isTrue);
    });
  });

  group('rows', () {
    testTranscript('timestamp, speaker and emotion chips, rich text and style badges', (tester) async {
      await TranscriptRig.pump(tester);
      final row = key(TranscriptViewKeys.row(Tr.t1));
      expect(find.descendant(of: row, matching: find.text('00:00:01.00')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('Ana')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('Joy')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('Hello brave world', findRichText: true)), findsOneWidget);
      expect(find.descendant(of: key(TranscriptViewKeys.row(Tr.t4)), matching: find.text('Bebas · 120%')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^00:00:01.00, Ana, Joy: Hello brave world')), findsOneWidget);
    });

    testTranscript('tapping a timestamp seeks exactly and the player stays paused', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await tester.tap(key(TranscriptViewKeys.seek(Tr.t3)));
      await tester.pump();
      await rig.real(() async {});
      expect(rig.playhead.value, 8 * s);
      expect(rig.playhead.playing.value, isFalse);
      expect(rig.view.controller.current.value, 2, reason: 'the line under the playhead is current');

      await rig.real(() => rig.transport.play());
      expect(rig.playhead.playing.value, isTrue);
      await tester.tap(key(TranscriptViewKeys.seek(Tr.t2)));
      await tester.pump();
      await rig.real(() async {});
      expect(rig.playhead.playing.value, isFalse, reason: 'a timestamp tap pauses');
      expect(rig.playhead.value, 4 * s);
    });

    testTranscript('the playhead moves the current line without rebuilding the view', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.seek(2 * s);
      final builds = TranscriptView.debugBuilds;
      for (final t in [5 * s, 8 * s + 100, 10 * s, 1 * s]) {
        await rig.seek(t);
      }
      expect(TranscriptView.debugBuilds, builds, reason: 'only the rows listen to the playhead');
      expect(rig.view.controller.current.value, 0);
    });

    testTranscript('an empty track says so', (tester) async {
      await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.empty, section: SubtitlesPanelSection.transcript));
      expect(key(TranscriptViewKeys.empty), findsOneWidget);
      expect(find.text(TranscriptStrings.empty), findsOneWidget);
    });

    testTranscript('a locked track shows its lines without editing', (tester) async {
      final rig = await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.locked, section: SubtitlesPanelSection.transcript));
      await rig.edit(Tr.l1);
      expect(find.byType(RichCueEditor), findsNothing);
      expect(rig.state.selection.items, {Tr.l1});
    });
  });

  group('rich editor', () {
    testTranscript('typing is one history entry per coalesce window and spans survive', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t1);
      expect(find.byType(RichCueEditor), findsOneWidget);
      expect(rig.richEditor.focusNode.hasFocus, isTrue);
      final before = rig.entries;
      for (final ch in ['!', '!', '?']) {
        await typeAtEnd(tester, ch);
      }
      expect(rig.cueOf(Tr.t1)!.text, 'Hello brave world!!?');
      expect(rig.entries, before + 1, reason: 'one entry for the typing within the window');
      expect(rig.cueOf(Tr.t1)!.spans, const [
        braveBold,
        CueSpan(GraphemeRange(12, 20), CueStyleOverride(color: 0xFFFF0000)),
      ]);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1100)));
      await typeAtEnd(tester, '.');
      expect(rig.entries, before + 2, reason: 'a new window, a new entry');
      expect(rig.cueOf(Tr.t1)!.spans.first, braveBold);
      // Undo restores the text and the editor follows.
      await rig.real(() async => rig.editor.undo());
      await tester.pump();
      expect(rig.cueOf(Tr.t1)!.text, 'Hello brave world!!?');
      expect(rig.richEditor.controller.text, 'Hello brave world!!?');
    });

    testTranscript('CJK IME composing (simulated) commits nothing until chosen and leaves spans intact', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t1);
      final before = rig.entries;
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'Hello nibrave world',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 6, end: 8),
      ));
      await tester.pump();
      expect(rig.entries, before);
      expect(rig.cueOf(Tr.t1)!.text, 'Hello brave world');
      expect(rig.cueOf(Tr.t1)!.spans, const [braveBold, worldRed]);
      tester.testTextInput.updateEditingValue(const TextEditingValue(text: 'Hello 你brave world', selection: TextSelection.collapsed(offset: 7)));
      await tester.pump();
      expect(rig.entries, before + 1);
      expect(rig.cueOf(Tr.t1)!.text, 'Hello 你brave world');
      expect(rig.cueOf(Tr.t1)!.spans, const [
        CueSpan(GraphemeRange(7, 12), CueStyleOverride(bold: true)),
        CueSpan(GraphemeRange(13, 18), CueStyleOverride(color: 0xFFFF0000)),
      ]);
    });

    testTranscript('a blank text is not committed and the field says so', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      final before = rig.entries;
      tester.testTextInput.updateEditingValue(const TextEditingValue(text: ' ', selection: TextSelection.collapsed(offset: 1)));
      await tester.pump();
      expect(rig.entries, before);
      expect(rig.cueOf(Tr.t2)!.text, 'Second line');
      expect(key(RichCueEditorKeys.error), findsOneWidget);
    });

    testTranscript('Return is a line break; ⌘/Ctrl+Return splits at the cursor and the editor moves on', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t1);
      final before = rig.entries;
      // A plain Return never splits (the platform inserts the newline).
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(rig.cues(Tr.t), hasLength(4));
      tester.testTextInput.updateEditingValue(const TextEditingValue(text: 'Hello\nbrave world', selection: TextSelection.collapsed(offset: 6)));
      await tester.pump();
      expect(rig.cueOf(Tr.t1)!.text, 'Hello\nbrave world');
      expect(rig.entries, before + 1);

      // Back to the original, cursor before "brave".
      await rig.real(() async => rig.editor.undo());
      await tester.pump();
      rig.richEditor.controller.selection = const TextSelection.collapsed(offset: 6);
      await tester.pump();
      final mid = rig.entries;
      for (final command in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
        if (command == LogicalKeyboardKey.metaLeft) {
          await rig.real(() async => rig.editor.undo());
          await tester.pump();
          await rig.edit(Tr.t1);
          rig.richEditor.controller.selection = const TextSelection.collapsed(offset: 6);
          await tester.pump();
        }
        await tester.sendKeyDownEvent(command);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(command);
        await tester.pump();
        await tester.pump();
        final cues = rig.cues(Tr.t);
        expect(cues, hasLength(5), reason: '$command');
        expect(cues[0].text, 'Hello');
        expect(cues[1].text, 'brave world');
        expect(cues[1].spans.first, const CueSpan(GraphemeRange(0, 5), CueStyleOverride(bold: true)), reason: 'spans partitioned');
        expect(rig.entries, mid + 1, reason: 'one entry');
        expect(rig.view.controller.editing, cues[1].id, reason: 'the editor moves to the second half');
        expect(rig.richEditor.controller.selection, const TextSelection.collapsed(offset: 0));
      }
    });

    testTranscript('Backspace at the start joins with the previous line, undoably, and keeps the cursor at the join', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      rig.richEditor.controller.selection = const TextSelection.collapsed(offset: 3);
      await tester.pump();
      final before = rig.entries;
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(rig.cues(Tr.t), hasLength(4), reason: 'Backspace inside the text deletes a character');
      expect(rig.cueOf(Tr.t2)!.text, 'Seond line');
      rig.richEditor.controller.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      final mid = rig.entries;
      expect(mid, before + 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      await tester.pump();
      final cues = rig.cues(Tr.t);
      expect(cues, hasLength(3));
      expect(cues[0].id, Tr.t1);
      expect(cues[0].text, 'Hello brave world Seond line');
      expect(cues[0].spans.take(2), const [braveBold, worldRed]);
      expect(rig.entries, mid + 1);
      expect(rig.view.controller.editing, Tr.t1);
      expect(rig.richEditor.controller.selection, const TextSelection.collapsed(offset: 18));
      await rig.real(() async => rig.editor.undo());
      await tester.pump();
      expect(rig.cues(Tr.t), hasLength(4));
    });

    testTranscript('the context menu is the kit menu with Split here', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      final editable = find.descendant(of: find.byType(RichCueEditor), matching: find.byType(EditableText));
      // A long-press selects a word and shows the menu (touch).
      final box = tester.getRect(editable);
      await tester.longPressAt(Offset(box.left + 12, box.top + box.height / 2));
      await tester.pump();
      expect(rig.richEditor.controller.selection, const TextSelection(baseOffset: 0, extentOffset: 6), reason: 'the word "Second"');
      final menu = key(RichCueEditorKeys.menu);
      expect(menu, findsOneWidget);
      expect(find.descendant(of: menu, matching: find.text(TranscriptStrings.copy)), findsOneWidget);
      expect(find.descendant(of: menu, matching: find.byType(DanaviewButton)), findsWidgets);
      expect(find.descendant(of: menu, matching: find.text(TranscriptStrings.splitHere)), findsNothing, reason: 'a range, not a cursor');
      final state = tester.state<EditableTextState>(editable);
      state.hideToolbar();
      rig.richEditor.controller.selection = const TextSelection.collapsed(offset: 6);
      await tester.pump();
      state.showToolbar();
      await tester.pump();
      final split = find.descendant(of: menu, matching: find.text(TranscriptStrings.splitHere));
      expect(split, findsOneWidget);
      await tester.tap(split);
      await tester.pump();
      await tester.pump();
      expect(rig.cues(Tr.t).map((c) => c.text), ['Hello brave world', 'Second', 'line', 'Third 你好', 'Last one']);
    });

    testTranscript('Done closes the editor; one editor at a time', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t1);
      await rig.edit(Tr.t3);
      expect(find.byType(RichCueEditor), findsOneWidget);
      expect(rig.view.controller.editing, Tr.t3);
      await tester.tap(key(RichCueEditorKeys.done));
      await tester.pump();
      expect(find.byType(RichCueEditor), findsNothing);
    });
  });

  group('line selection', () {
    testTranscript('long-press starts it; Merge joins neighbours in one entry; Delete removes lines', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
      await tester.pump();
      expect(find.text(TranscriptStrings.selectedCount(1)), findsOneWidget);
      expect(key(TranscriptViewKeys.action('askAi')), findsNothing, reason: 'AI Studio is off');
      expect(tester.widget<DanaviewButton>(key(TranscriptViewKeys.action('merge'))).onPressed, isNull);
      await tester.tap(key(TranscriptViewKeys.row(Tr.t3)));
      await tester.pump();
      expect(find.text(TranscriptStrings.selectedCount(2)), findsOneWidget);
      expect(rig.state.selection.items, {Tr.t2, Tr.t3}, reason: 'mirrored to the editor selection');
      final before = rig.entries;
      await tester.tap(key(TranscriptViewKeys.action('merge')));
      await tester.pump();
      await tester.pump();
      expect(rig.entries, before + 1);
      expect(rig.cues(Tr.t).map((c) => c.text), ['Hello brave world', 'Second line Third 你好', 'Last one']);
      expect(find.text(TranscriptStrings.selectedCount(1)), findsNothing);

      await tester.longPress(key(TranscriptViewKeys.row(Tr.t1)));
      await tester.pump();
      await tester.tap(key(TranscriptViewKeys.row(Tr.t4)));
      await tester.pump();
      expect(tester.widget<DanaviewButton>(key(TranscriptViewKeys.action('merge'))).onPressed, isNull, reason: 'not neighbours');
      // EXTENDED: AIS-18 (Style and Speaker sit before Delete in the scrolling bar).
      await tester.ensureVisible(key(TranscriptViewKeys.action('delete')));
      await tester.pump();
      await tester.tap(key(TranscriptViewKeys.action('delete')));
      await tester.pump();
      await tester.pump();
      expect(rig.cues(Tr.t).map((c) => c.id), [Tr.t2]);
      expect(rig.entries, before + 2);
    });

    testTranscript('Shift-click starts and extends line selection', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tap(key(TranscriptViewKeys.row(Tr.t1)));
      await tester.pump();
      await tester.tap(key(TranscriptViewKeys.row(Tr.t3)));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(rig.view.controller.selected, {Tr.t1, Tr.t2, Tr.t3});
      expect(find.byType(RichCueEditor), findsNothing);
      expect(find.text(TranscriptStrings.selectedCount(3)), findsOneWidget);
      expect(tester.widget<DanaviewButton>(key(TranscriptViewKeys.action('merge'))).onPressed, isNotNull);
    });

    testTranscript('the close button ends selection', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
      await tester.pump();
      await tester.tap(key(TranscriptViewKeys.action('close')));
      await tester.pump();
      expect(rig.view.controller.selecting, isFalse);
      expect(key(TranscriptViewKeys.find), findsOneWidget);
    });
  });

  group('find', () {
    testTranscript('matches are counted and stepped through', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await tester.enterText(find.descendant(of: key(TranscriptViewKeys.find), matching: find.byType(EditableText)), 'LINE');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(rig.view.controller.matches, [1]);
      expect(find.text(TranscriptStrings.matchCount(1, 1)), findsOneWidget);
      await tester.enterText(find.descendant(of: key(TranscriptViewKeys.find), matching: find.byType(EditableText)), 'o');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(rig.view.controller.matches, [0, 1, 3]);
      await tester.tap(key(TranscriptViewKeys.next));
      await tester.pump();
      expect(find.text(TranscriptStrings.matchCount(2, 3)), findsOneWidget);
      await tester.enterText(find.descendant(of: key(TranscriptViewKeys.find), matching: find.byType(EditableText)), 'zzz');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.text(TranscriptStrings.noMatches), findsOneWidget);
    });
  });
}

extension on TranscriptRig {
  WidgetActionContext get actionContext => WidgetActionContext.container(
        projectId: id,
        context: tester.element(find.byType(SubtitlesPanel)),
        container: container,
      );
}
