// OWNER: AIS-03
//
// Seeded generators and checks shared by the cue text algebra tests.

import 'dart:math';

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/formats.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/src/validate/rich_cue_rules.dart' show checkRichCue;
import 'package:dovo_render/plan.dart';

/// Graphemes drawn for random text: Latin, accents (precomposed and combining), CJK, emoji with
/// modifiers and ZWJ, a flag, a keycap and spaces.
const List<String> textAlphabet = [
  'a', 'b', 'c', 'd', 'e', 'o', 'x', 'é', 'é', 'ß', '你', '好', 'ア', '😀', '👍🏽', '👨‍👩‍👧', '🇯🇵', '1️⃣', ' ', ' ',
  ' ', //
  ',', '.', '\n',
];

/// Random cue text, rich spans, marks and words.
final class RandomCueText {
  RandomCueText(int seed) : rnd = Random(seed);

  final Random rnd;

  /// [n] random graphemes (never starting or ending with whitespace, no doubled newline).
  List<String> graphemeList(int n, {List<String> alphabet = textAlphabet}) {
    final out = <String>[];
    for (var i = 0; i < n; i++) {
      var g = alphabet[rnd.nextInt(alphabet.length)];
      if ((i == 0 || i == n - 1) && g.trim().isEmpty) g = 'a';
      out.add(g);
    }
    return out;
  }

  String text(int n, {List<String> alphabet = textAlphabet}) => graphemeList(n, alphabet: alphabet).join();

  CueStyleOverride style() {
    switch (rnd.nextInt(6)) {
      case 0:
        return const CueStyleOverride(bold: true);
      case 1:
        return const CueStyleOverride(italic: true);
      case 2:
        return CueStyleOverride(color: 0xFF000000 | rnd.nextInt(0xFFFFFF));
      case 3:
        return const CueStyleOverride(bold: true, underline: true);
      case 4:
        return CueStyleOverride(sizeScale: 0.5 + rnd.nextInt(5) / 2, highlight: const Opt.value(0x80FFFF00));
      default:
        return const CueStyleOverride(strike: true, outline: Opt.off());
    }
  }

  /// Normalized random spans over [n] graphemes.
  List<CueSpan> spans(int n) {
    final out = <CueSpan>[];
    var at = 0;
    while (at < n) {
      final len = 1 + rnd.nextInt(max(1, n ~/ 3));
      final end = min(n, at + len);
      if (rnd.nextBool()) out.add(CueSpan(GraphemeRange(at, end), style()));
      at = end;
    }
    return normalizeCueSpans(out);
  }

  /// The emoji of [text] that are marked (about half).
  List<GraphemeRange> marks(String text) => [
        for (final r in emojiRangesOf(text))
          if (rnd.nextBool()) r,
      ];

  /// Random words over [text]: a random subset of its whitespace tokens, increasing times.
  List<CueWord> words(String text, int duration) {
    final est = estimateWordTimings(text, duration);
    return [
      for (final w in est)
        if (rnd.nextInt(4) != 0) CueWord(w.range, w.start, w.end, estimated: rnd.nextBool()),
    ];
  }
}

/// A cue at [start] holding [text] and the given rich fields.
SubtitleCue cueOf(
  String text, {
  int start = 1000000,
  int duration = 4000000,
  List<CueSpan> spans = const [],
  List<GraphemeRange> marks = const [],
  List<CueWord> words = const [],
}) =>
    SubtitleCue(
      id: const ItemId('it_cue'),
      start: start,
      duration: duration,
      text: text,
      spans: spans,
      emojiMarks: marks,
      words: words,
    );

/// The I10 violations of [cue] (empty when valid).
List<String> richViolations(SubtitleCue cue) {
  final out = <String>[];
  checkRichCue(cue, null, (code, message) => out.add('$code: $message'));
  return out;
}

/// The style index of every grapheme (-1 for unstyled) for comparing styles per grapheme.
List<CueStyleOverride?> perGrapheme(List<CueSpan> spans, int n) {
  final out = List<CueStyleOverride?>.filled(n, null);
  for (final s in spans) {
    for (var g = s.range.start; g < s.range.end && g < n; g++) {
      out[g] = s.style;
    }
  }
  return out;
}
