// OWNER: AIS-15
//
// Shared checks of the word timings the segmenter puts on drafts (D-69).

import 'package:characters/characters.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_transcription/danaview_transcription.dart';
import 'package:flutter_test/flutter_test.dart';

/// The graphemes of [text] in [range].
String slice(String text, GraphemeRange range) => text.characters.getRange(range.start, range.end).string;

/// Fails unless every draft's words are valid (I10): non-empty ranges inside the text, sorted and
/// non-overlapping; times `0 <= start < end <= duration`, monotonic and non-overlapping.
void expectWordsValid(List<SubtitleCueDraft> drafts, {String reason = ''}) {
  for (final d in drafts) {
    final n = d.text.characters.length;
    expect(d.words, isNotEmpty, reason: 'draft without words $reason');
    var rangeEnd = 0;
    var timeEnd = 0;
    for (final w in d.words) {
      expect(w.range.start, greaterThanOrEqualTo(rangeEnd), reason: 'ranges overlap $reason');
      expect(w.range.end, greaterThan(w.range.start), reason: 'empty range $reason');
      expect(w.range.end, lessThanOrEqualTo(n), reason: 'range outside the text $reason');
      expect(w.start, greaterThanOrEqualTo(timeEnd), reason: 'times not monotonic $reason');
      expect(w.end, greaterThan(w.start), reason: 'empty time $reason');
      expect(w.end, lessThanOrEqualTo(d.range.duration), reason: 'word outside the draft $reason');
      rangeEnd = w.range.end;
      timeEnd = w.end;
    }
  }
}

/// Fails unless the drafts hold exactly [input]'s words in time order: one draft word per input
/// word, its graphemes (line breaks removed) equal to the trimmed word, and the recognized time
/// kept unless the word is estimated.
void expectWordsMatchInput(List<SubtitleCueDraft> drafts, List<TimedWord> input, {String reason = ''}) {
  final sorted = [
    for (final w in input)
      if (w.text.trim().isNotEmpty) w,
  ];
  final indexed = [for (var i = 0; i < sorted.length; i++) (i, sorted[i])]..sort((a, b) {
      final c = a.$2.start.compareTo(b.$2.start);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
  var k = 0;
  for (final d in drafts) {
    for (final w in d.words) {
      expect(k, lessThan(indexed.length), reason: 'more words than the input $reason');
      final source = indexed[k].$2;
      expect(slice(d.text, w.range).replaceAll('\n', ''), source.text.trim(), reason: 'word $k $reason');
      if (!w.estimated) {
        expect(d.range.start + w.start, source.start, reason: 'word $k start $reason');
        expect(d.range.start + w.end, source.end, reason: 'word $k end $reason');
      }
      k++;
    }
  }
  expect(k, indexed.length, reason: 'lost words $reason');
}
