// OWNER: AIS-20
//
// The emoji tools' pure parts (AI_STUDIO_PLAN AIS-20, U15, D-55): the counts the remove sheet
// shows agree with what `RemoveEmojis` removes (its notices) for AI-only and all, the empty-caption
// prediction agrees with the captions it deletes, the review steps list every emoji in time and
// text order, and a single removal is one `SetCueText` (or `RemoveEmojis` on a caption that holds
// only that emoji) that undo restores exactly.

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/flows/emoji/emoji_review_sheet.dart';
import 'package:dovo_editor/src/editor/flows/emoji/remove_emojis_sheet.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../../panels/karaoke/karaoke_rig.dart' show Kr, karaokeLane, karaokeProject;

const ProjectId _pid = ProjectId('pr_emoji');

EditSession _session() => EditSession(karaokeProject(_pid), ids: SeededIdGenerator(7));

Track _laneOf(EditProject p) => p.tracks.firstWhere((t) => t.id == Kr.k);

SubtitleCue? _cue(EditProject p, ItemId id) => p.index.locate(id)?.item as SubtitleCue?;

int _notice(EditOutcome out, String code) => out.notices.where((n) => n.code == code).fold(0, (a, n) => a + n.count);

void main() {
  group('counts agree with RemoveEmojis', () {
    test('the rig lane: 4 emojis, 2 by AI, 1 caption left empty either way', () {
      expect(EmojiCounts.of(karaokeLane()), const EmojiCounts(all: 4, aiAdded: 2, emptiedByAll: 1, emptiedByAi: 1));
      expect(EmojiCounts.of(karaokeLane()).removing(onlyAi: true), 2);
      expect(EmojiCounts.of(karaokeLane()).removing(onlyAi: false), 4);
    });

    for (final onlyAi in [true, false]) {
      test('onlyAi=$onlyAi: removed and deleted counts equal the prediction; one entry; undo restores', () {
        final edit = _session();
        final before = edit.project;
        final predicted = EmojiCounts.of(_laneOf(before));
        final out = edit.apply(RemoveEmojis(Kr.k, onlyAiAdded: onlyAi));
        expect(out.changed, isTrue);
        expect(_notice(out, AiCueNoticeCodes.emojisRemoved), predicted.removing(onlyAi: onlyAi));
        expect(_notice(out, AiCueNoticeCodes.emptyCuesDeleted), predicted.emptied(onlyAi: onlyAi));
        expect(edit.history.position, 1);
        final after = _laneOf(edit.project);
        expect(EmojiCounts.of(after).aiAdded, 0);
        if (!onlyAi) expect(EmojiCounts.of(after).isEmpty, isTrue);
        if (onlyAi) expect(_cue(edit.project, Kr.k4)!.text, 'Great job 🔥');
        if (!onlyAi) expect(_cue(edit.project, Kr.k4)!.text, 'Great job');
        expect(_cue(edit.project, Kr.k3), isNull, reason: 'the emoji-only caption is deleted (I8)');
        edit.undo();
        expect(_laneOf(edit.project), _laneOf(before));
      });
    }

    test('a subset of captions', () {
      expect(EmojiCounts.of(karaokeLane(), cues: {Kr.k2}), const EmojiCounts(all: 1, aiAdded: 0, emptiedByAll: 0, emptiedByAi: 0));
      expect(EmojiCounts.of(karaokeLane(), cues: {Kr.k1, Kr.k5}).isEmpty, isTrue);
    });

    test('ZWJ sequences, flags, keycaps and skin tones count once; text symbols do not count', () {
      final lane = karaokeLane(cues: [
        SubtitleCue(id: const ItemId('cu_z'), start: 0, duration: 1000000, text: 'Family 👨‍👩‍👧 🇫🇷 1️⃣ 👍🏽 © ★'),
      ]);
      expect(EmojiCounts.of(lane).all, 4);
      expect(emojiOccurrencesOf(lane).map((o) => o.grapheme), [7, 9, 11, 13]);
    });
  });

  group('review steps', () {
    test('every emoji in time, then text order, with its AI flag', () {
      final occ = emojiOccurrencesOf(karaokeLane());
      expect([for (final o in occ) (o.cue.id, o.grapheme, o.aiAdded)], [
        (Kr.k2, 6, false),
        (Kr.k3, 0, true),
        (Kr.k4, 10, true),
        (Kr.k4, 12, false),
      ]);
    });

    test('removing one emoji is one SetCueText with the spacing collapsed; undo restores', () {
      final edit = _session();
      final k4 = _cue(edit.project, Kr.k4)!;
      final command = removeEmojiCommand(Kr.k, k4, 10);
      expect(command, isA<SetCueText>());
      final out = edit.apply(command);
      expect(out.changed, isTrue);
      final after = _cue(edit.project, Kr.k4)!;
      expect(after.text, 'Great job 🔥');
      expect(after.emojiMarks, isEmpty, reason: 'the AI mark went with its emoji');
      expect(emojiOccurrencesOf(_laneOf(edit.project)).where((o) => o.cue.id == Kr.k4).map((o) => o.grapheme), [10]);
      edit.undo();
      expect(_cue(edit.project, Kr.k4), k4);
    });

    test('a typed emoji in the middle of a caption keeps one space', () {
      final edit = _session();
      edit.apply(removeEmojiCommand(Kr.k, _cue(edit.project, Kr.k2)!, 6));
      final k2 = _cue(edit.project, Kr.k2)!;
      expect(k2.text, 'Hello world');
      expect(k2.words.map((w) => w.range), const [GraphemeRange(0, 5), GraphemeRange(6, 11)], reason: 'words follow the edit');
    });

    test('a caption holding only that emoji is deleted by RemoveEmojis (I8); undo restores it', () {
      final edit = _session();
      final k3 = _cue(edit.project, Kr.k3)!;
      final command = removeEmojiCommand(Kr.k, k3, 0);
      expect(command, isA<RemoveEmojis>());
      final out = edit.apply(command);
      expect(_notice(out, AiCueNoticeCodes.emptyCuesDeleted), 1);
      expect(_cue(edit.project, Kr.k3), isNull);
      edit.undo();
      expect(_cue(edit.project, Kr.k3), k3);
    });

    test('an empty lane has no steps', () {
      expect(emojiOccurrencesOf(karaokeLane(cues: const [])), isEmpty);
      expect(EmojiCounts.of(karaokeLane(cues: const [])), EmojiCounts.zero);
    });
  });
}
