// OWNER: AIS-03
//
// Emoji scanner and the Emoji 12.0 allow-list (AI_STUDIO_PLAN D-55).
//
// Emoji are ordinary grapheme clusters (`package:characters`): a ZWJ family, a flag, a keycap or a
// skin-tone sequence counts once. [isEmojiGrapheme] is the strict test, following UTS #51:
//  * a keycap: `[0-9#*]`, optional U+FE0F, U+20E3;
//  * a flag: exactly two regional indicators, or a tag sequence (U+1F3F4, tags, U+E007F);
//  * otherwise one or more elements joined by U+200D, each an `Emoji` code point with emoji
//    presentation: `Emoji_Presentation`, or U+FE0F (VS16), or an `Emoji_Modifier_Base` followed by a
//    skin-tone modifier. Inside a ZWJ sequence any `Extended_Pictographic` element after the first
//    is accepted (some keyboards drop the VS16 there).
// U+FE0E (text presentation) makes a cluster text, and default-text symbols without VS16 (©, ™,
// ❤, ☺, 〰, 〽, ㊗) and non-emoji lookalikes (★, ✓, ※, CJK punctuation) are not emoji.
//
// The allow-list holds the emoji AI features may insert (D-55): about 400 RGI emoji from Emoji
// 12.0 or older, which Android 10 (API 29, the editor's floor) and every supported iOS render.
// User-typed emoji are never restricted. Versions of the pre-2016 entries (E0.6, E0.7, E1.0) come
// from the Unicode age of the code point and may differ by one of those three; every entry is
// ≤ E12.0, which is what the list guarantees.

import 'package:characters/characters.dart';

import '../model/cue_rich.dart';

/// The newest Emoji version an AI-inserted emoji may come from (D-55).
const double maxAiEmojiVersion = 12.0;

// The analyzer's regexp check doesn't know these Unicode properties; the Dart VM does.
// ignore_for_file: valid_regexps
final RegExp _emojiProp = RegExp(r'^\p{Emoji}$', unicode: true);
final RegExp _presentationProp = RegExp(r'^\p{Emoji_Presentation}$', unicode: true);
final RegExp _modifierBaseProp = RegExp(r'^\p{Emoji_Modifier_Base}$', unicode: true);
final RegExp _pictographicProp = RegExp(r'^\p{Extended_Pictographic}$', unicode: true);

const int _zwj = 0x200D, _vs15 = 0xFE0E, _vs16 = 0xFE0F, _keycap = 0x20E3, _blackFlag = 0x1F3F4, _cancelTag = 0xE007F;

bool _isRegionalIndicator(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;

bool _isModifier(int cp) => cp >= 0x1F3FB && cp <= 0x1F3FF;

bool _isTag(int cp) => cp >= 0xE0020 && cp <= 0xE007E;

bool _isKeycapBase(int cp) => (cp >= 0x30 && cp <= 0x39) || cp == 0x23 || cp == 0x2A;

bool _has(RegExp re, int cp) => re.hasMatch(String.fromCharCode(cp));

/// Whether the grapheme cluster [g] is an emoji (strict, see the file header).
bool isEmojiGrapheme(String g) {
  if (g.isEmpty) return false;
  final c0 = g.codeUnitAt(0);
  // Below U+00A9 a lone code unit is ASCII or Latin-1 text; keycaps carry U+20E3 after the base.
  if (g.length == 1 && c0 < 0xA9) return false;
  final cps = g.runes.toList(growable: false);
  final n = cps.length;
  final last = cps[n - 1];
  if (last == _keycap) {
    return _isKeycapBase(cps[0]) && (n == 2 || (n == 3 && cps[1] == _vs16));
  }
  if (_isKeycapBase(cps[0]) || cps[0] < 0x80) return false;
  if (_isRegionalIndicator(cps[0])) return n == 2 && _isRegionalIndicator(cps[1]);
  if (cps[0] == _blackFlag && n > 2 && last == _cancelTag) {
    for (var i = 1; i < n - 1; i++) {
      if (!_isTag(cps[i])) return false;
    }
    return true;
  }
  var i = 0;
  var first = true;
  while (i < n) {
    final base = cps[i++];
    if (base == _zwj || base == _vs16 || base == _vs15 || _isRegionalIndicator(base) || base < 0x80) return false;
    var vs16 = false;
    var modified = false;
    if (i < n && cps[i] == _vs15) return false;
    if (i < n && cps[i] == _vs16) {
      vs16 = true;
      i++;
    }
    if (i < n && _isModifier(cps[i])) {
      if (!_has(_modifierBaseProp, base)) return false;
      modified = true;
      i++;
    }
    if (!_has(_emojiProp, base) && !(!first && _has(_pictographicProp, base))) return false;
    final ok = vs16 || modified || _has(_presentationProp, base) || (!first && _has(_pictographicProp, base));
    if (!ok) return false;
    if (i < n) {
      if (cps[i] != _zwj || i + 1 >= n) return false;
      i++;
    }
    first = false;
  }
  return true;
}

/// Whether [text] may hold an emoji: some code unit is at or above U+00A9.
bool _mayHoldEmoji(String text) {
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) >= 0xA9) return true;
  }
  return false;
}

/// The emoji graphemes of [text] ([isEmojiGrapheme]), one single-grapheme range each, in order.
List<GraphemeRange> emojiRangesOf(String text) {
  if (!_mayHoldEmoji(text)) return const [];
  final out = <GraphemeRange>[];
  final it = text.characters.iterator;
  var g = 0;
  while (it.moveNext()) {
    if (isEmojiGrapheme(it.current)) out.add(GraphemeRange(g, g + 1));
    g++;
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
// Allow-list (D-55).
// ---------------------------------------------------------------------------------------------

// Emoji version → space-separated entries, each code points in hex joined by '+'.
const List<(double, String)> _allowListByVersion = [
  (
    0.6,
    '1F601 1F602 1F603 1F604 1F605 1F606 1F607 1F608 1F609 1F60A 1F60B 1F60C 1F60D 1F60E 1F60F 1F610 '
        '1F612 1F613 1F614 1F616 1F618 1F61A 1F61C 1F61D 1F61E 1F620 1F621 1F622 1F623 1F624 1F625 1F628 '
        '1F629 1F62A 1F62B 1F62D 1F630 1F631 1F632 1F633 1F635 1F636 1F637 1F645 1F646 1F647 1F648 1F649 '
        '1F64A 1F64B 1F64C 1F64D 1F64E 1F64F 1F493 1F494 1F495 1F496 1F497 1F498 1F499 1F49A 1F49B 1F49C '
        '1F49D 1F49E 1F49F 2764+FE0F 1F48B 1F48C 1F446 1F447 1F448 1F449 1F44A 1F44B 1F44C 1F44D 1F44E '
        '1F44F 1F450 270A 270B 270C+FE0F 261D+FE0F 1F4AA 1F4A2 1F4A3 1F4A4 1F4A5 1F4A6 1F4A7 1F4A8 1F4A9 '
        '1F4AB 1F4AC 1F4AD 1F4AE 1F4AF 1F525 2728 2B50 1F31F 2757 2753 2049+FE0F 203C+FE0F 2705 274C '
        '2714+FE0F 26A0+FE0F 1F6AB 1F381 1F382 1F384 1F385 1F388 1F389 1F38A 1F393 1F3C6 1F3B5 1F3B6 '
        '1F3A4 1F3A7 1F3AC 1F4F7 1F4F1 1F4BB 1F4A1 1F4B0 1F4B8 1F48E 1F451 1F680 1F308 2600+FE0F '
        '2601+FE0F 1F31E 1F319 26C5 26A1 2744+FE0F 2614 2615 1F30A 1F331 1F332 1F333 1F334 1F335 1F337 '
        '1F338 1F339 1F33A 1F33B 1F33C 1F33D 1F33E 1F33F 1F340 1F341 1F342 1F343 1F42D 1F42E 1F42F 1F430 '
        '1F431 1F432 1F433 1F434 1F435 1F436 1F437 1F438 1F439 1F43A 1F43B 1F43C 1F43D 1F43E 1F41D 1F41E '
        '1F422 1F427 1F34E 1F34F 1F350 1F351 1F352 1F353 1F354 1F355 1F35F 1F366 1F367 1F368 1F369 1F36B '
        '1F37A 1F37B 26BD 26BE 1F3C0 1F3C8 1F3BE 1F6B2 1F697 2708+FE0F 1F3E0 1F30D 1F3B8 1F3AE 1F4DA '
        '1F4DD 1F4E3 1F514 23F0 231B 1F440 1F442 1F443 1F444 1F445 1F3C1 1F4C8 1F197 1F195 2665+FE0F 2B55 '
        '1F534 1F535 1F511 1F512 1F513 1F4E2 1F6A8 27A1+FE0F 1F51D 2611+FE0F 1F3AF 1F3B2 1F3A8 1F4FA '
        '1F483 1F6B6 1F3C3 263A+FE0F 1F480 1F47B 1F47C 1F47D 1F47E 1F479 1F47A 2702+FE0F 270F+FE0F 1F4CC '
        '1F4C5 1F4E6 1F4E9 1F4DE 1F50B 1F50D 1F4B3 1F3A2 30+FE0F+20E3 31+FE0F+20E3 32+FE0F+20E3 '
        '33+FE0F+20E3 34+FE0F+20E3 35+FE0F+20E3 36+FE0F+20E3 37+FE0F+20E3 38+FE0F+20E3 39+FE0F+20E3 '
        '23+FE0F+20E3 1F1FA+1F1F8 1F1EC+1F1E7 1F1EF+1F1F5 1F1EB+1F1F7 1F1E9+1F1EA 1F1EE+1F1F9 1F1EA+1F1F8 '
        '1F1E8+1F1F3 1F1F0+1F1F7 1F1F7+1F1FA',
  ),
  (
    0.7,
    '1F336+FE0F 1F441+FE0F 1F6CD+FE0F 1F3D6+FE0F 1F3D4+FE0F',
  ),
  (
    1.0,
    '1F600 1F611 1F615 1F617 1F619 1F61B 1F61F 1F626 1F627 1F62C 1F62E 1F62F 1F634 1F641 1F642 1F643 '
        '1F644 1F910 1F911 1F912 1F913 1F914 1F915 1F916 1F917 1F918 1F4F8 1F981 1F982 1F983 1F984 1F3D0 '
        '1F6CC 2620+FE0F 2618+FE0F 2763+FE0F',
  ),
  (
    2.0,
    '2A+FE0F+20E3',
  ),
  (
    3.0,
    '1F919 1F91A 1F91B 1F91C 1F91D 1F91E 1F920 1F921 1F922 1F923 1F924 1F925 1F926 1F927 1F5A4 1F947 '
        '1F948 1F949 1F985 1F986 1F987 1F988 1F989 1F98A 1F98B 1F942 1F951 1F952 1F953 1F954 1F955 1F95E '
        '1F94A 1F57A 1F938',
  ),
  (
    4.0,
    '1F3F3+FE0F+200D+1F308',
  ),
  (
    5.0,
    '1F91F 1F928 1F929 1F92A 1F92B 1F92C 1F92D 1F92E 1F92F 1F9D0 1F9E1 1F932 1F95F 1F964 1F9E0 1F6F8 '
        '1F9E6 1F9E2',
  ),
  (
    11.0,
    '1F970 1F973 1F974 1F975 1F976 1F97A 1F99A 1F99B 1F99C 1F96D 1F9C1 1F9F8 1F9E8 1F9E9 1F9FF 1F9ED '
        '1F9F3 1F9FB 1F9FC 1F9FD 1F9F9 1F3F4+200D+2620+FE0F',
  ),
  (
    12.0,
    '1F971 1F90D 1F90E 1F90F 1F9A5 1F9A6 1F9A7 1F9A8 1F9A9 1F9C3 1F7E0 1F7E1 1F7E2 1F7E3 1F7E4 1F7E5 '
        '1F7E6 1F7E7 1F7E8',
  ),
];

/// The emoji AI features may insert (D-55), fully qualified, mapped to their Emoji version
/// (all ≤ [maxAiEmojiVersion]). Unmodifiable.
final Map<String, double> emojiAllowList = _buildAllowList();

/// [emojiAllowList] keyed by the entry without U+FE0F, for [isAllowedAiEmoji].
final Map<String, String> _allowListUnqualified = {
  for (final e in emojiAllowList.keys) _withoutVs16(e): e,
};

Map<String, double> _buildAllowList() {
  final out = <String, double>{};
  for (final (version, entries) in _allowListByVersion) {
    for (final entry in entries.split(' ')) {
      if (entry.isEmpty) continue;
      out[String.fromCharCodes([for (final h in entry.split('+')) int.parse(h, radix: 16)])] = version;
    }
  }
  return Map.unmodifiable(out);
}

String _withoutVs16(String s) => s.contains('️') ? s.replaceAll('️', '') : s;

/// The allow-listed form of the emoji grapheme [g] (VS16 added or dropped as the list has it),
/// or null when [g] is not on [emojiAllowList].
String? allowListedAiEmoji(String g) {
  if (emojiAllowList.containsKey(g)) return g;
  return _allowListUnqualified[_withoutVs16(g)];
}

/// Whether AI may insert the emoji grapheme [g] (D-55): it is on [emojiAllowList], with or
/// without its VS16.
bool isAllowedAiEmoji(String g) => allowListedAiEmoji(g) != null;
