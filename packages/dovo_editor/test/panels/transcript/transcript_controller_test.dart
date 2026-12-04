// OWNER: AIS-17
//
// TranscriptController (AI_STUDIO_PLAN §4.3 U11): the current line and follow/unfollow, find with
// wrap-around, line selection (toggle, Shift-extend, neighbours for merge) and the single editor.

import 'package:flutter/widgets.dart' show TextRange;
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/panels/transcript/transcript_controller.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

const int _s = microsPerSecond;

SubtitleCue _cue(int i, String text) => SubtitleCue(id: ItemId('cu_$i'), start: i * 2 * _s, duration: _s, text: text);

void main() {
  final cues = [_cue(0, 'Hello there'), _cue(1, 'General Kenobi'), _cue(2, 'hello again'), _cue(3, 'Bye')];

  test('the current line follows the playhead; the view scrolls only while playing and following', () {
    final c = TranscriptController()..setCues(cues, playhead: 0);
    expect(c.current.value, 0);
    expect(c.onPlayhead(2 * _s + 10, playing: false), isNull, reason: 'paused: the line moves, the view stays');
    expect(c.current.value, 1);
    expect(c.onPlayhead(4 * _s, playing: true), 2);
    expect(c.onPlayhead(4 * _s + 5, playing: true), isNull, reason: 'same line');
    expect(c.onPlayhead(5 * _s + 500000, playing: true), isNull, reason: 'between lines: no current line');
    expect(c.current.value, isNull);
    c.pauseFollow();
    expect(c.following.value, isFalse);
    expect(c.onPlayhead(6 * _s, playing: true), isNull, reason: 'unfollowed');
    expect(c.current.value, 3);
    expect(c.resumeFollow(), 3);
    expect(c.following.value, isTrue);
    c.dispose();
  });

  test('find is case-insensitive, starts at the current line and wraps', () {
    final c = TranscriptController()..setCues(cues, playhead: 2 * _s);
    expect(c.setQuery('HELLO'), 2, reason: 'the first match at or after the current line');
    expect(c.matches, [0, 2]);
    expect(c.nextMatch(), 0);
    expect(c.previousMatch(), 2);
    expect(c.matchRangesIn('hello and Hello'), const [TextRange(start: 0, end: 5), TextRange(start: 10, end: 15)]);
    expect(c.setQuery('zzz'), isNull);
    expect(c.matches, isEmpty);
    expect(c.nextMatch(), isNull);
    c.setQuery('');
    expect(c.matchRangesIn('Hello'), isEmpty);
    c.dispose();
  });

  test('line selection: start, toggle, Shift-extend, neighbours, clear', () {
    final c = TranscriptController()..setCues(cues);
    c.edit(cues[1].id);
    c.startSelection(cues[1].id);
    expect(c.editing, isNull, reason: 'selection closes the editor');
    expect(c.selecting, isTrue);
    c.toggle(cues[2].id);
    expect(c.selectedCues.map((x) => x.id), [cues[1].id, cues[2].id]);
    expect(c.selectionIsContiguous, isTrue);
    c.toggle(cues[2].id);
    expect(c.selectionIsContiguous, isFalse, reason: 'one line');
    c.extendTo(cues[3].id);
    expect(c.selected, {cues[1].id, cues[2].id, cues[3].id});
    c.toggle(cues[2].id);
    expect(c.selectionIsContiguous, isFalse, reason: 'a gap');
    c.clearSelection();
    expect(c.selecting, isFalse);
    expect(c.selected, isEmpty);
    c.toggle(cues[0].id);
    c.toggle(cues[0].id);
    expect(c.selecting, isFalse, reason: 'deselecting the last line ends selection');
    c.dispose();
  });

  test('one editor at a time; cues that disappear leave the selection and the editor', () {
    final c = TranscriptController()..setCues(cues);
    c.edit(cues[0].id, cursor: 3);
    expect(c.editing, cues[0].id);
    expect(c.takeEditCursor(), 3);
    expect(c.takeEditCursor(), isNull);
    c.edit(cues[2].id);
    expect(c.editing, cues[2].id);
    c.setCues([cues[0], cues[1], cues[3]]);
    expect(c.editing, isNull);
    c.startSelection(cues[1].id);
    c.setCues([cues[0], cues[3]]);
    expect(c.selecting, isFalse);
    c.dispose();
  });
}
