// OWNER: AIS-02
//
// The validator's grapheme count (fast scan plus `package:characters` fallback) equals
// `package:characters` on a corpus and on random strings mixing fast-set characters with every
// kind of cluster extender; the emoji test used for I10 marks.

import 'dart:math';

import 'package:characters/characters.dart';
import 'package:test/test.dart';
import 'package:danaview_editor_core/src/validate/rich_cue_rules.dart';

const List<String> corpus = [
  '',
  'Hello',
  'Two\nlines',
  'CR\r\nLF',
  'I love this 😍',
  '🎉🔥',
  'Ça va ?',
  'Crème brûlée ❤️',
  'été', // combining acute
  '你好，世界',
  '東京タワー',
  'ｶﾞ', // halfwidth katakana with a voiced mark (Extend)
  'مرحبا بالعالم',
  'مَرْحَبًا', // harakat (Extend)
  'שלום',
  'Привет мир',
  'Γειά σου',
  'नमस्ते दुनिया',
  '한국어 텍스트',
  '각', // conjoining jamo
  '👨‍👩‍👧‍👦 family',
  '🇯🇵🇫🇷',
  '1️⃣ #️⃣',
  '👍🏽 ok',
  '‼ ⁉',
  'a‍b',
  '“quoted” – dash … €5',
];

void main() {
  test('the count equals package:characters on the corpus', () {
    for (final s in corpus) {
      expect(cueGraphemeCount(s), s.characters.length, reason: s.runes.map((r) => r.toRadixString(16)).join(' '));
    }
  });

  test('the count equals package:characters on 20,000 random strings', () {
    const alphabet = [
      'a', 'Z', ' ', '\n', '\r', 'é', 'ß', '́', '̀', '你', '，', '、', 'カ', 'ｶ', 'ﾞ', 'ا', 'ب', 'َ',
      'ש', 'Ж', 'Ω', 'न', '्', 'ा', '한', 'ᄀ', 'ᅡ', 'ᆨ', '😍', '🎉', '👨', '‍', '️',
      '\u{1F3FD}', '\u{1F1EF}', '\u{1F1F5}', '⃣', '1', '#', '‼', '–', '€', '؀', 'ำ', 'ก', '\u{1F600}',
    ];
    final rnd = Random(5);
    for (var k = 0; k < 20000; k++) {
      final b = StringBuffer();
      for (var i = rnd.nextInt(12); i > 0; i--) {
        b.write(alphabet[rnd.nextInt(alphabet.length)]);
      }
      final s = b.toString();
      expect(cueGraphemeCount(s), s.characters.length, reason: s.runes.map((r) => r.toRadixString(16)).join(' '));
    }
  });

  test('emoji clusters: pictographs, sequences, flags, keycaps; not letters or CJK punctuation', () {
    for (final e in ['😍', '❤️', '👨‍👩‍👧‍👦', '🇯🇵', '1️⃣', '👍🏽', '☺', '🫠']) {
      expect(isEmojiCluster(e), isTrue, reason: e);
    }
    for (final t in ['a', '1', '#', ' ', '、', '，', '。', '你', 'é', 'ا', '']) {
      expect(isEmojiCluster(t), isFalse, reason: t);
    }
  });
}
