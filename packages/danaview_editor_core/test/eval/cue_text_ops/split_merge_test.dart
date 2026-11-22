// OWNER: AIS-03
//
// splitRich / mergeRich goldens and the property merge(split(c, k)) == c for spans, marks and
// words on 1,000 seeded cues (AIS-03 acceptance).

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:test/test.dart';

import 'support.dart';

const bold = CueStyleOverride(bold: true);
const italic = CueStyleOverride(italic: true);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);

const int s1 = 1000000;

void main() {
  group('splitRich', () {
    final cue = cueOf(
      'hello big world',
      start: 10 * s1,
      duration: 3 * s1,
      spans: [span(3, 12, bold)],
      words: const [
        CueWord(GraphemeRange(0, 5), 0, s1),
        CueWord(GraphemeRange(6, 9), s1, 2 * s1),
        CueWord(GraphemeRange(10, 15), 2 * s1, 3 * s1),
      ],
    );

    test('partitions and re-bases spans and words', () {
      final (l, r) = splitRich(cue, 6, 11 * s1);
      expect(l.text, 'hello ');
      expect(r.text, 'big world');
      expect(l.spans, [span(3, 6, bold)]);
      expect(r.spans, [span(0, 6, bold)]);
      expect(l.words, [const CueWord(GraphemeRange(0, 5), 0, s1)]);
      expect(r.words, const [CueWord(GraphemeRange(0, 3), 0, s1), CueWord(GraphemeRange(4, 9), s1, 2 * s1)]);
    });

    test('trim drops the whitespace at the cut', () {
      final (l, r) = splitRich(cue, 5, 11 * s1, trim: true);
      expect(l.text, 'hello');
      expect(r.text, 'big world');
      expect(l.spans, [span(3, 5, bold)]);
      expect(r.spans, [span(0, 6, bold)]);
    });

    test('a word crossing the cut is cut in proportion, both halves estimated', () {
      final c = cueOf('abcd', start: 0, duration: s1, words: const [CueWord(GraphemeRange(0, 4), 0, s1)]);
      final (l, r) = splitRich(c, 1, s1 ~/ 4);
      expect(l.words, const [CueWord(GraphemeRange(0, 1), 0, s1 ~/ 4, estimated: true)]);
      expect(r.words, const [CueWord(GraphemeRange(0, 3), 0, 3 * s1 ~/ 4, estimated: true)]);
    });

    test('word times are clamped to their half', () {
      // The split time falls inside the second word: it is clamped on the left, the right word
      // starts at 0 (estimated).
      final (l, r) = splitRich(cue, 9, 11 * s1 + s1 ~/ 2);
      expect(l.words.last, const CueWord(GraphemeRange(6, 9), s1, s1 + s1 ~/ 2, estimated: true));
      expect(r.words, const [CueWord(GraphemeRange(1, 6), s1 ~/ 2, 3 * s1 ~/ 2)]);
    });

    test('marks are partitioned', () {
      final c = cueOf('a 😀 b 🎉', marks: const [GraphemeRange(2, 3), GraphemeRange(6, 7)]);
      final (l, r) = splitRich(c, 4, c.start + s1);
      expect(l.emojiMarks, const [GraphemeRange(2, 3)]);
      expect(r.emojiMarks, const [GraphemeRange(2, 3)]);
    });
  });

  group('mergeRich', () {
    test('offsets the second cue by the joined length and its start', () {
      final a = cueOf('hi',
          start: 0, duration: s1, spans: [span(0, 2, bold)], words: const [CueWord(GraphemeRange(0, 2), 0, s1)]);
      final b = cueOf('there 😀',
          start: 2 * s1,
          duration: s1,
          spans: [span(0, 5, italic)],
          marks: const [GraphemeRange(6, 7)],
          words: const [CueWord(GraphemeRange(0, 5), 0, s1 ~/ 2)]);
      final m = mergeRich(a, ' ', b);
      expect(m.text, 'hi there 😀');
      expect(m.spans, [span(0, 2, bold), span(3, 8, italic)]);
      expect(m.emojiMarks, const [GraphemeRange(9, 10)]);
      expect(
          m.words, const [CueWord(GraphemeRange(0, 2), 0, s1), CueWord(GraphemeRange(3, 8), 2 * s1, 2 * s1 + s1 ~/ 2)]);
    });

    test('equal styles meeting at the seam merge', () {
      final a = cueOf('ab', spans: [span(0, 2, bold)]);
      final b = cueOf('cd', spans: [span(0, 2, bold)]);
      expect(mergeRich(a, '', b).spans, [span(0, 4, bold)]);
    });

    test('applies to a cue', () {
      final a = cueOf('ab', spans: [span(0, 2, bold)]);
      final merged = a.withRichPart(mergeRich(a, ' ', cueOf('c')));
      expect(merged.text, 'ab c');
      expect(merged.spans, [span(0, 2, bold)]);
      expect(RichCuePart.of(merged), mergeRich(a, ' ', cueOf('c')));
    });
  });

  test('property: merge(split(c, k)) == c (1,000 seeds)', () {
    const duration = 4000000;
    for (var seed = 0; seed < 1000; seed++) {
      final gen = RandomCueText(seed);
      final n = 1 + gen.rnd.nextInt(40);
      final text = gen.text(n);
      final c = cueOf(text,
          start: 5 * s1,
          duration: duration,
          spans: gen.spans(n),
          marks: gen.marks(text),
          words: gen.words(text, duration));
      expect(richViolations(c), isEmpty, reason: 'seed $seed input');
      var k = gen.rnd.nextInt(n + 1);
      // Move k off any word it would cut.
      for (final w in c.words) {
        if (w.range.start < k && k < w.range.end) k = w.range.start;
      }
      var at = 0;
      for (final w in c.words) {
        if (w.range.end <= k && w.end > at) at = w.end;
      }
      final (l, r) = splitRich(c, k, c.start + at);
      final left = c.withRichPart(l).copyWith(duration: at);
      final right = cueOf(r.text,
          start: c.start + at, duration: duration - at, spans: r.spans, marks: r.emojiMarks, words: r.words);
      expect(l.text + r.text, text);
      expect(mergeRich(left, '', right), RichCuePart.of(c), reason: 'seed $seed k $k');
      if (r.text.trim().isNotEmpty && duration - at > 0) {
        expect(richViolations(right), isEmpty, reason: 'seed $seed right');
      }
      if (l.text.trim().isNotEmpty && at > 0) {
        expect(richViolations(left), isEmpty, reason: 'seed $seed left');
      }
    }
  });
}
