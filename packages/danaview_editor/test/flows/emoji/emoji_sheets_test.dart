// OWNER: AIS-20
//
// The emoji tools (AI_STUDIO_PLAN AIS-20, U15) opened from the captions panel's track menu and
// the action registry: "Remove all emojis…" (counts, AI-only preselected, the empty-caption note,
// one `RemoveEmojis` entry with a toast and Undo, a selection-scoped run, empty and locked lanes)
// and "Review emojis" (stepper navigation that seeks the preview, Remove this emoji as one
// `SetCueText`, a caption deleted when it held only the emoji, Keep to the end, Start over).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/strings/karaoke_strings.dart';
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/flows/emoji/emoji_review_sheet.dart';
import 'package:danaview_editor/src/editor/flows/emoji/remove_emojis_sheet.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../panels/karaoke/karaoke_rig.dart';

Future<void> _tap(KaraokeRig rig, Key k) async {
  await rig.tapKey(k);
  await rig.settle();
}

String _position(WidgetTester tester) => tester.widget<Text>(key(EmojiReviewKeys.position)).data!;

void main() {
  group('Remove all emojis…', () {
    testKaraoke('counts, AI-only preselected, the empty-caption note; Remove is one entry with Undo', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.removeMenuItem);
      expect(find.byType(RemoveEmojisSheet), findsOneWidget);
      expect(find.text(EmojiStrings.onlyAi(2)), findsOneWidget);
      expect(find.text(EmojiStrings.all(4)), findsOneWidget);
      expect(find.text(EmojiStrings.emptiedNote(1)), findsOneWidget);
      expect(find.text(EmojiStrings.removeCount(2)), findsOneWidget, reason: 'AI-only is preselected');
      await _tap(rig, RemoveEmojisKeys.all);
      expect(find.text(EmojiStrings.removeCount(4)), findsOneWidget);
      final before = rig.entries;
      final lane = rig.lane(Kr.k);
      await _tap(rig, RemoveEmojisKeys.remove);
      expect(find.byType(RemoveEmojisSheet), findsNothing, reason: 'the sheet closes');
      expect(rig.entries, before + 1);
      expect(rig.cueOf(Kr.k3), isNull);
      expect(rig.cueOf(Kr.k2)!.text, 'Hello world');
      expect(rig.cueOf(Kr.k4)!.text, 'Great job');
      expect(EmojiCounts.of(rig.lane(Kr.k)).isEmpty, isTrue);
      expect(find.text(EmojiStrings.removed(4, 1)), findsOneWidget);
      // The toast's Undo restores the exact lane.
      await tester.tap(find.text(EmojiStrings.undo));
      await tester.pump();
      expect(rig.lane(Kr.k), lane);
    });

    testKaraoke('AI-only removes just the marked emojis', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.removeMenuItem);
      await _tap(rig, RemoveEmojisKeys.remove);
      expect(rig.cueOf(Kr.k3), isNull);
      expect(rig.cueOf(Kr.k4)!.text, 'Great job 🔥');
      expect(rig.cueOf(Kr.k2)!.text, 'Hello 😀 world');
      expect(find.text(EmojiStrings.removed(2, 1)), findsOneWidget);
    });

    testKaraoke('the action with captions selected works on those captions only', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      rig.editor.select(Kr.k2);
      await tester.pump();
      final registry = rig.container.read(editorActionRegistryProvider);
      final ctx = WidgetActionContext.container(projectId: rig.id, context: tester.element(find.byType(SubtitlesPanel)), container: rig.container);
      registry.invoke(EditorActionId.removeEmojis, ctx);
      await rig.settle();
      expect(tester.widget<RemoveEmojisSheet>(find.byType(RemoveEmojisSheet)).cues, {Kr.k2});
      expect(find.text(EmojiStrings.all(1)), findsOneWidget);
      expect(find.text(EmojiStrings.onlyAi(0)), findsOneWidget);
      expect(find.text(EmojiStrings.noAiEmojis), findsOneWidget);
      expect(key(RemoveEmojisKeys.emptied), findsNothing);
      await _tap(rig, RemoveEmojisKeys.remove);
      expect(rig.cueOf(Kr.k2)!.text, 'Hello world');
      expect(rig.cueOf(Kr.k4)!.text, 'Great job 👍 🔥', reason: 'other captions untouched');
    });

    testKaraoke('a lane without emojis shows the empty state', (tester) async {
      final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.empty));
      await rig.menuRow(EmojiStrings.removeMenuItem);
      expect(key(RemoveEmojisKeys.empty), findsOneWidget);
      expect(find.text(EmojiStrings.none), findsOneWidget);
      expect(key(RemoveEmojisKeys.remove), findsNothing);
    });

    testKaraoke('a locked lane shows the counts and disables Remove', (tester) async {
      final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.locked));
      await rig.menuRow(EmojiStrings.removeMenuItem);
      expect(key(RemoveEmojisKeys.locked), findsOneWidget);
      expect(find.text(EmojiStrings.all(1)), findsOneWidget);
      expect(tester.widget<DanaviewButton>(key(RemoveEmojisKeys.remove)).onPressed, isNull);
    });
  });

  group('Review emojis', () {
    testKaraoke('steps through every emoji and seeks the preview to its caption', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      await rig.real(() async {});
      expect(_position(tester), EmojiStrings.position(1, 4));
      expect(rig.playhead.value, 4 * s, reason: 'seeked to k2');
      expect(key(EmojiReviewKeys.ai), findsNothing, reason: 'typed emoji');
      expect(tester.widget<DanaviewIconButton>(key(EmojiReviewKeys.previous)).onPressed, isNull);
      await _tap(rig, EmojiReviewKeys.next);
      await rig.real(() async {});
      expect(_position(tester), EmojiStrings.position(2, 4));
      expect(rig.playhead.value, 7 * s);
      expect(key(EmojiReviewKeys.ai), findsOneWidget);
      await _tap(rig, EmojiReviewKeys.keep);
      await rig.real(() async {});
      expect(_position(tester), EmojiStrings.position(3, 4));
      expect(rig.playhead.value, 9 * s);
      await _tap(rig, EmojiReviewKeys.previous);
      expect(_position(tester), EmojiStrings.position(2, 4));
      final review = tester.state<EmojiReviewSheetState>(find.byType(EmojiReviewSheet));
      expect(review.index, 1);
    });

    testKaraoke('Remove this emoji is one SetCueText; the step then shows the next emoji; undo restores', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      await _tap(rig, EmojiReviewKeys.next);
      await _tap(rig, EmojiReviewKeys.next);
      expect(_position(tester), EmojiStrings.position(3, 4));
      final k4 = rig.cueOf(Kr.k4)!;
      final before = rig.entries;
      await _tap(rig, EmojiReviewKeys.remove);
      expect(rig.entries, before + 1);
      expect(rig.cueOf(Kr.k4)!.text, 'Great job 🔥');
      expect(_position(tester), EmojiStrings.position(3, 3), reason: 'the next emoji (🔥) takes the step');
      rig.editor.undo();
      await tester.pump();
      expect(rig.cueOf(Kr.k4), k4);
      expect(_position(tester), EmojiStrings.position(3, 4));
    });

    testKaraoke('removing a caption’s only emoji deletes the caption and says so', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      await _tap(rig, EmojiReviewKeys.next);
      await _tap(rig, EmojiReviewKeys.remove);
      expect(rig.cueOf(Kr.k3), isNull);
      expect(find.text(EmojiStrings.captionDeleted), findsOneWidget);
      expect(key(EmojiReviewKeys.status), findsOneWidget);
      await _tap(rig, EmojiReviewKeys.keep);
      expect(key(EmojiReviewKeys.status), findsNothing, reason: 'the status clears on the next step');
      await _tap(rig, EmojiReviewKeys.previous);
      expect(_position(tester), EmojiStrings.position(2, 3));
    });

    testKaraoke('Keep to the end shows the finished state; Start over returns to the first emoji', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      for (var i = 0; i < 4; i++) {
        await _tap(rig, EmojiReviewKeys.keep);
      }
      expect(key(EmojiReviewKeys.reviewed), findsOneWidget);
      expect(find.text(EmojiStrings.reviewed), findsOneWidget);
      await _tap(rig, EmojiReviewKeys.startOver);
      expect(_position(tester), EmojiStrings.position(1, 4));
      await rig.real(() async {});
      expect(rig.playhead.value, 4 * s);
    });

    testKaraoke('removing the last emoji ends the review', (tester) async {
      final rig = await KaraokeRig.pump(tester);
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      for (var i = 0; i < 4; i++) {
        await _tap(rig, EmojiReviewKeys.remove);
      }
      expect(EmojiCounts.of(rig.lane(Kr.k)).isEmpty, isTrue);
      expect(key(EmojiReviewKeys.reviewed), findsOneWidget);
      expect(find.text(EmojiStrings.none), findsOneWidget);
      expect(key(EmojiReviewKeys.startOver), findsNothing);
    });

    testKaraoke('a lane without emojis shows the empty state', (tester) async {
      final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.empty));
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      expect(key(EmojiReviewKeys.empty), findsOneWidget);
      expect(find.text(EmojiStrings.none), findsOneWidget);
    });

    testKaraoke('a locked lane can be reviewed but not edited', (tester) async {
      final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.locked));
      await rig.menuRow(EmojiStrings.reviewMenuItem);
      expect(_position(tester), EmojiStrings.position(1, 1));
      expect(tester.widget<DanaviewButton>(key(EmojiReviewKeys.remove)).onPressed, isNull);
    });
  });
}
