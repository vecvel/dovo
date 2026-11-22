// OWNER: AIS-03
//
// remapForEdit: goldens for spans, marks and words, the whole-replacement fallback, and the
// properties on 1,000 seeded random edits (AIS-03 acceptance): graphemes outside the changed
// region keep their style, words there keep their times, the identity edit changes nothing and
// every result satisfies I10.

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:test/test.dart';

import 'support.dart';

const bold = CueStyleOverride(bold: true);
const italic = CueStyleOverride(italic: true);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);

const int s1 = 1000000;

void main() {
  group('spans', () {
    test('an insertion before a span shifts it; inserted text inherits the grapheme before', () {
      final r = remapForEdit('hello world', 'hello big world', [span(6, 11, bold)], const [], const []);
      expect(r.spans, [span(10, 15, bold)]);
    });

    test('an insertion at the end of a styled word takes its style', () {
      final r = remapForEdit('hello world', 'hellooo world', [span(0, 5, bold)], const [], const []);
      expect(r.spans, [span(0, 7, bold)]);
    });

    test('an insertion at the start takes the style of the grapheme after it', () {
      final r = remapForEdit('hello', 'Ahello', [span(0, 5, bold)], const [], const []);
      expect(r.spans, [span(0, 6, bold)]);
    });

    test('deleted graphemes take their style with them', () {
      expect(remapForEdit('abcdef', 'abef', [span(2, 4, italic)], const [], const []).spans, isEmpty);
      expect(remapForEdit('abcdef', 'abdef', [span(2, 4, italic)], const [], const []).spans, [span(2, 3, italic)]);
    });

    test('Myers keeps the styles of graphemes matched inside the middle', () {
      // No common prefix or suffix; a, y and b survive the diff.
      // q (inserted at the start) takes a's style, w (after b) takes b's.
      final r = remapForEdit('xaybz', 'qaybw', [span(1, 2, bold), span(3, 4, italic)], const [], const []);
      expect(r.spans, [span(0, 2, bold), span(3, 5, italic)]);
      final r2 = remapForEdit('xaybz', 'qaybw', [span(1, 2, bold), span(2, 3, italic)], const [], const []);
      expect(r2.spans, [span(0, 2, bold), span(2, 3, italic)]);
    });

    test('above maxDiffGraphemes the middle is one replacement', () {
      final mid = 'ab' * ((maxDiffGraphemes ~/ 2) + 10);
      final old = 'X${mid}Y';
      final neu = 'Z${mid.substring(1)}bW';
      final spans = [span(0, 1, bold), span(1, old.length, italic)];
      final r = remapForEdit(old, neu, spans, const [], const []);
      // Nothing survives: every new grapheme inherits the replaced text's first style.
      expect(r.spans, [span(0, neu.length, bold)]);
      // Within the limit the diff keeps the matched graphemes italic.
      final small = remapForEdit('XababY', 'ZbabbW', [span(0, 1, bold), span(1, 6, italic)], const [], const []);
      expect(small.spans.any((s) => s.style == italic), isTrue);
    });

    test('grapheme clusters are the unit (emoji, combining marks)', () {
      // "é" is one grapheme; replacing the ZWJ family keeps the bold on "x".
      final r = remapForEdit('👨‍👩‍👧 éx', '😀 éx', [span(2, 4, bold)], const [], const []);
      expect(r.spans, [span(2, 4, bold)]);
    });
  });

  group('emoji marks', () {
    test('kept while the emoji survives', () {
      final m = [const GraphemeRange(3, 4)];
      expect(remapForEdit('go 😀 now', 'go 😀 now!', const [], m, const []).emojiMarks, m);
      expect(
          remapForEdit('go 😀 now', 'well go 😀 now', const [], m, const []).emojiMarks, [const GraphemeRange(8, 9)]);
      expect(remapForEdit('go 😀 now', 'go now', const [], m, const []).emojiMarks, isEmpty);
    });

    test('a multi-grapheme mark keeps its surviving emoji', () {
      final r = remapForEdit('a 😀🎉 b', 'a 😀 🎉 b', const [], const [GraphemeRange(2, 4)], const []);
      expect(r.emojiMarks, [const GraphemeRange(2, 3), const GraphemeRange(4, 5)]);
    });
  });

  group('words', () {
    final words = [
      const CueWord(GraphemeRange(0, 3), 0, s1),
      const CueWord(GraphemeRange(4, 7), s1, 2 * s1),
      const CueWord(GraphemeRange(8, 13), 2 * s1, 3 * s1),
    ];

    test('an edited word is re-estimated between its kept neighbours', () {
      final r = remapForEdit('one two three', 'one too three', const [], const [], words);
      expect(r.words, [
        words[0],
        const CueWord(GraphemeRange(4, 7), s1, 2 * s1, estimated: true),
        words[2],
      ]);
    });

    test('kept words move with the text', () {
      // "so" has no time before the first word (it starts at 0), so it gets no word.
      final r = remapForEdit('one two three', 'so one two three', const [], const [], words);
      expect(r.words, [for (final w in words) w.copyWith(range: w.range.shift(3))]);
    });

    test('an inserted word gets the time between its neighbours', () {
      final r = remapForEdit(
        'one three',
        'one two three',
        const [],
        const [],
        const [CueWord(GraphemeRange(0, 3), 0, s1), CueWord(GraphemeRange(4, 9), 2 * s1, 3 * s1)],
      );
      expect(r.words[1], const CueWord(GraphemeRange(4, 7), s1, 2 * s1, estimated: true));
      expect(r.words, hasLength(3));
    });

    test('a word added at the end runs to the cue duration', () {
      final r = remapForEdit(
        'one two',
        'one two three',
        const [],
        const [],
        const [CueWord(GraphemeRange(0, 3), 0, s1), CueWord(GraphemeRange(4, 7), s1, 2 * s1)],
        duration: 4 * s1,
      );
      expect(r.words.last, const CueWord(GraphemeRange(8, 13), 2 * s1, 4 * s1, estimated: true));
    });

    test('several new words share the region in proportion to graphemes', () {
      final r = remapForEdit('one two three', 'one ab abcd three', const [], const [], words);
      expect(r.words, hasLength(4));
      expect(r.words[1].range, const GraphemeRange(4, 6));
      expect(r.words[2].range, const GraphemeRange(7, 11));
      expect(r.words[1].start, s1);
      expect(r.words[2].end, 2 * s1);
      expect(r.words[2].duration, greaterThan(r.words[1].duration));
    });

    test('whitespace-only edits keep every word', () {
      final r = remapForEdit('one two three', 'one  two three', const [], const [], words);
      expect(r.words, [words[0], for (final w in words.skip(1)) w.copyWith(range: w.range.shift(1))]);
    });
  });

  test('the identity edit returns the inputs unchanged', () {
    final spans = [span(0, 2, bold)];
    final marks = [const GraphemeRange(3, 4)];
    final w = [const CueWord(GraphemeRange(0, 2), 0, 10)];
    final r = remapForEdit('go 😀', 'go 😀', spans, marks, w);
    expect(identical(r.spans, spans) && identical(r.emojiMarks, marks) && identical(r.words, w), isTrue);
  });

  group('properties (1,000 seeded random edits)', () {
    test('outside the changed region styles and words are kept; results satisfy I10', () {
      for (var seed = 0; seed < 1000; seed++) {
        final gen = RandomCueText(seed);
        final n = 1 + gen.rnd.nextInt(40);
        final oldG = gen.graphemeList(n);
        final old = oldG.join();
        expect(graphemes(old), hasLength(n), reason: 'seed $seed alphabet');
        const duration = 4000000;
        final spans = gen.spans(n);
        final marks = gen.marks(old);
        final words = gen.words(old, duration);
        // Replace graphemes [a, b) with 0..5 random graphemes.
        final a = gen.rnd.nextInt(n + 1);
        final b = a + gen.rnd.nextInt(n - a + 1);
        final ins = gen.graphemeList(gen.rnd.nextInt(6));
        final neuG = [...oldG.sublist(0, a), ...ins, ...oldG.sublist(b)];
        final neu = neuG.join();
        final n1 = graphemes(neu).length;
        if (n1 != neuG.length) continue; // the seam joined clusters; covered by the cluster goldens

        final r = remapForEdit(old, neu, spans, marks, words, duration: duration);

        // Changed region: everything between the common prefix and suffix.
        var p = 0;
        while (p < n && p < n1 && oldG[p] == neuG[p]) {
          p++;
        }
        var s = 0;
        while (s < n - p && s < n1 - p && oldG[n - 1 - s] == neuG[n1 - 1 - s]) {
          s++;
        }
        if (p + s == n || p + s == n1) {
          // A pure insertion or deletion may slide left through equal graphemes (word boundary):
          // only the prefix before the leftmost reachable position is guaranteed.
          final seq = p + s == n ? neuG : oldG;
          final len = (n1 - n).abs();
          while (p > 0 && seq[p - 1] == seq[p - 1 + len]) {
            p--;
          }
        }
        final before = perGrapheme(spans, n), after = perGrapheme(r.spans, n1);
        for (var g = 0; g < p; g++) {
          expect(after[g], before[g], reason: 'seed $seed prefix grapheme $g');
        }
        for (var k = 0; k < s; k++) {
          expect(after[n1 - 1 - k], before[n - 1 - k], reason: 'seed $seed suffix grapheme ${n - 1 - k}');
        }
        for (final w in words) {
          if (w.range.end <= p) expect(r.words, contains(w), reason: 'seed $seed prefix word');
          if (w.range.start >= n - s) {
            expect(r.words, contains(w.copyWith(range: w.range.shift(n1 - n))), reason: 'seed $seed suffix word');
          }
        }
        if (neu.trim().isNotEmpty) {
          final cue = cueOf(neu, duration: duration, spans: r.spans, marks: r.emojiMarks, words: r.words);
          expect(richViolations(cue), isEmpty, reason: 'seed $seed');
        }

        // Identity.
        final id = remapForEdit(old, old, spans, marks, words, duration: duration);
        expect(id.spans, spans);
        expect(id.emojiMarks, marks);
        expect(id.words, words);
      }
    });
  });
}
