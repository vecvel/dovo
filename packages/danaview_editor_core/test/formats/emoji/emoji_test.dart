// OWNER: AIS-03
//
// Emoji scanner corpus (AIS-03 acceptance: ZWJ families, flags, keycaps, skin tones, text
// presentation selectors and lookalikes, no false positives on CJK punctuation) and the D-55
// allow-list (about 400 entries, all Emoji ≤ 12.0).

import 'package:characters/characters.dart';
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/src/validate/rich_cue_rules.dart' show isEmojiCluster;
import 'package:test/test.dart';

const positives = <String, String>{
  'grinning face': '😀',
  'yawning face (12.0)': '🥱',
  'melting face (14.0, user-typed)': '\u{1FAE0}',
  'thumbs up, medium skin': '👍🏽',
  'skin tone swatch alone': '\u{1F3FB}',
  'family ZWJ': '👨‍👩‍👧‍👦',
  'couple with heart (VS16 inside)': '👩‍❤️‍👨',
  'couple with heart (no VS16 inside)': '👩‍❤‍👨',
  'technologist, skin tone ZWJ': '🧑🏽‍💻',
  'rainbow flag': '🏳️‍🌈',
  'pirate flag': '🏴‍☠️',
  'flag Japan': '🇯🇵',
  'flag USA': '🇺🇸',
  'flag England (tag sequence)': '\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}',
  'keycap one': '1️⃣',
  'keycap hash': '#️⃣',
  'keycap star': '*️⃣',
  'keycap without VS16': '1⃣',
  'red heart (VS16)': '❤️',
  'smiling face (VS16)': '☺️',
  'copyright (VS16)': '©️',
  'hot beverage (default emoji)': '☕',
  'sparkles': '✨',
};

const negatives = <String, String>{
  'latin letter': 'a',
  'digit': '1',
  'hash': '#',
  'digit with VS16 but no keycap': '1️',
  'copyright (text default)': '©',
  'trade mark': '™',
  'red heart without VS16 (text default)': '❤',
  'red heart with VS15': '❤︎',
  'hot beverage with VS15': '☕︎',
  'smiling face without VS16': '☺',
  'black star (lookalike)': '★',
  'check mark (lookalike)': '✓',
  'reference mark': '※',
  'combining accent': 'é',
  'lone regional indicator': '\u{1F1EF}',
  'three regional indicators are not one flag': '\u{1F1EF}\u{1F1F5}\u{1F1EF}',
  'arabic letter': 'ع',
  'devanagari om': 'ॐ',
  'hangul syllable': '한',
  'wavy dash (text default)': '〰',
  'part alternation mark (text default)': '〽',
  'circled ideograph secret (text default)': '㊙',
  'empty': '',
};

/// CJK and fullwidth punctuation that must never count as emoji.
const cjkPunctuation = '、。〃〄々〆〇〈〉《》「」『』【】〒〓〔〕〖〗〘〙〚〛〜〝〞〟〠〰〽・ー！＂＃＄％＆＇（）＊＋，－．／：；＜＝＞？＠［＼］＾＿｀｛｜｝～｟｠｡｢｣､･';

void main() {
  group('isEmojiGrapheme', () {
    positives.forEach((name, g) {
      test('emoji: $name', () {
        expect(g.characters.length, 1, reason: 'one grapheme');
        expect(isEmojiGrapheme(g), isTrue);
        // The validator's permissive test accepts every strict emoji, so AI marks validate.
        expect(isEmojiCluster(g), isTrue);
      });
    });
    negatives.forEach((name, g) {
      test('not emoji: $name', () => expect(isEmojiGrapheme(g), isFalse));
    });
    test('no false positives on CJK punctuation', () {
      for (final g in cjkPunctuation.characters) {
        expect(isEmojiGrapheme(g), isFalse, reason: 'U+${g.runes.first.toRadixString(16)}');
      }
      expect(emojiRangesOf(cjkPunctuation), isEmpty);
      expect(emojiRangesOf('你好，世界。「テスト」〜 한국어 ありがとう！'), isEmpty);
    });
  });

  group('emojiRangesOf', () {
    test('one single-grapheme range per emoji', () {
      expect(emojiRangesOf('I love 😍 you 👨‍👩‍👧!'), const [GraphemeRange(7, 8), GraphemeRange(13, 14)]);
      expect(emojiRangesOf('🇯🇵🇺🇸1️⃣'), const [GraphemeRange(0, 1), GraphemeRange(1, 2), GraphemeRange(2, 3)]);
      expect(emojiRangesOf('plain ascii text'), isEmpty);
      expect(emojiRangesOf(''), isEmpty);
    });
  });

  group('emojiAllowList (D-55)', () {
    test('about 400 entries, all from Emoji 12.0 or older', () {
      expect(emojiAllowList.length, inInclusiveRange(380, 450));
      for (final MapEntry(key: e, value: v) in emojiAllowList.entries) {
        expect(v, lessThanOrEqualTo(maxAiEmojiVersion), reason: e);
        expect(v, greaterThan(0), reason: e);
      }
      expect(emojiAllowList.values.toSet(), containsAll(<double>[0.6, 1.0, 3.0, 5.0, 11.0, 12.0]));
    });

    test('every entry is one strict emoji grapheme', () {
      for (final e in emojiAllowList.keys) {
        expect(e.characters.length, 1, reason: e);
        expect(isEmojiGrapheme(e), isTrue, reason: e);
      }
    });

    test('version table samples', () {
      expect(emojiAllowList['😂'], 0.6);
      expect(emojiAllowList['🤣'], 3.0);
      expect(emojiAllowList['🤩'], 5.0);
      expect(emojiAllowList['🥰'], 11.0);
      expect(emojiAllowList['🥱'], 12.0);
      expect(emojiAllowList['🏳️‍🌈'], 4.0);
    });

    test('newer emoji are not allowed', () {
      for (final e in [
        '\u{1F972}',
        '\u{1FAE0}',
        '\u{1F979}',
        '\u{1FAF6}',
        '\u{1FA77}',
        '\u{1F9CB}',
        '\u{1F978}',
        '\u{1F90C}',
        '❤️‍🔥'
      ]) {
        expect(isAllowedAiEmoji(e), isFalse, reason: e);
      }
    });

    test('lookup accepts the entry with or without VS16', () {
      expect(isAllowedAiEmoji('❤️'), isTrue);
      expect(isAllowedAiEmoji('❤'), isTrue);
      expect(allowListedAiEmoji('❤'), '❤️');
      expect(allowListedAiEmoji('😀'), '😀');
      expect(isAllowedAiEmoji('a'), isFalse);
      expect(() => emojiAllowList['x'] = 1, throwsUnsupportedError);
    });
  });
}
