// OWNER: AIS-03
//
// stripEmojis (D-55) and estimateWordTimings goldens.

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:test/test.dart';

import 'support.dart';

const bold = CueStyleOverride(bold: true);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);

String strip(String t, {List<GraphemeRange> marks = const [], bool only = false}) =>
    stripEmojis(t, const [], marks, onlyAiMarked: only).text;

void main() {
  group('stripEmojis', () {
    test('collapses the spacing left behind and trims', () {
      expect(strip('I love 😍 you'), 'I love you');
      expect(strip('😍 Hello'), 'Hello');
      expect(strip('Hello 😍'), 'Hello');
      expect(strip('Hi 😍\nthere'), 'Hi\nthere');
      expect(strip('Hi\n😍 there'), 'Hi\nthere');
      expect(strip('a 😀😀 🎉 b'), 'a b');
      expect(strip('1️⃣ win 🇯🇵 👨‍👩‍👧 👍🏽!'), 'win !');
    });

    test('leaves spacing that no removal touched', () {
      expect(strip('a  b 😀'), 'a  b');
      expect(strip('no emoji  here '), 'no emoji  here ');
    });

    test('text-presentation and lookalike characters stay', () {
      expect(strip('I ❤ you ★ © ™ ❤︎ 〰 。'), 'I ❤ you ★ © ™ ❤︎ 〰 。');
    });

    test('only AI-marked emoji', () {
      // "Wow 😀 great 🎉": 🎉 is grapheme 12.
      expect(strip('Wow 😀 great 🎉', marks: const [GraphemeRange(12, 13)], only: true), 'Wow 😀 great');
      // Marked graphemes go even when they are not strict emoji (the mark wins).
      expect(strip('a ❤ b', marks: const [GraphemeRange(2, 3)], only: true), 'a b');
    });

    test('an emoji-only cue comes back empty', () {
      expect(strip('😀 🎉'), '');
    });

    test('spans, marks and words follow the text', () {
      final p = stripEmojis(
        'Hi 😀 there 🎉',
        [span(5, 10, bold)],
        const [GraphemeRange(11, 12)],
        words: const [CueWord(GraphemeRange(0, 2), 0, 500000), CueWord(GraphemeRange(5, 10), 1000000, 2000000)],
      );
      expect(p.text, 'Hi there');
      expect(p.spans, [span(3, 8, bold)]);
      expect(p.emojiMarks, isEmpty);
      expect(p.words, const [CueWord(GraphemeRange(0, 2), 0, 500000), CueWord(GraphemeRange(3, 8), 1000000, 2000000)]);
      expect(richViolations(cueOf(p.text, spans: p.spans, words: p.words)), isEmpty);
    });

    test('nothing to remove returns the input', () {
      final spans = [span(0, 2, bold)];
      final p = stripEmojis('ab', spans, const []);
      expect(identical(p.spans, spans), isTrue);
    });
  });

  group('estimateWordTimings', () {
    test('words split on whitespace, proportional to grapheme counts', () {
      expect(estimateWordTimings('ab cde', 1000), const [
        CueWord(GraphemeRange(0, 2), 0, 400, estimated: true),
        CueWord(GraphemeRange(3, 6), 400, 1000, estimated: true),
      ]);
    });

    test('scripts without spaces: one word per grapheme, punctuation joins', () {
      final w = estimateWordTimings('你好。世界', 4000);
      expect(w.map((x) => x.range),
          const [GraphemeRange(0, 1), GraphemeRange(1, 3), GraphemeRange(3, 4), GraphemeRange(4, 5)]);
      expect(w.first.start, 0);
      expect(w.last.end, 4000);
      expect(estimateWordTimings('สวัสดี', 1000).length, graphemes('สวัสดี').length);
    });

    test('emoji and clusters count once', () {
      final w = estimateWordTimings('👨‍👩‍👧 éx', 300);
      expect(w.map((x) => x.range), const [GraphemeRange(0, 1), GraphemeRange(2, 4)]);
    });

    test('degenerate inputs', () {
      expect(estimateWordTimings('', 1000), isEmpty);
      expect(estimateWordTimings('   ', 1000), isEmpty);
      expect(estimateWordTimings('a b', 0), isEmpty);
      expect(estimateWordTimings('a b c', 2), const [CueWord(GraphemeRange(0, 5), 0, 2, estimated: true)]);
    });

    test('every word is at least 1 µs and words tile the duration', () {
      final w = estimateWordTimings('a ${'b' * 500} c', 3);
      expect(w.map((x) => (x.start, x.end)), const [(0, 1), (1, 2), (2, 3)]);
      final v = estimateWordTimings('one two three four', 1000003);
      for (var k = 1; k < v.length; k++) {
        expect(v[k].start, v[k - 1].end);
      }
      expect(richViolations(cueOf('one two three four', duration: 1000003, words: v)), isEmpty);
    });
  });
}
