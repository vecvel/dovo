// OWNER: AIS-02
//
// Invariants I10 (rich cue fields) and I11 (rich subtitle track fields) of AI_STUDIO_PLAN §3.3,
// and the repairs `repair()` applies for them. The validator (validator.dart) and `repair()`
// (repair.dart) call these; they are not part of the public API.
//
// I10, per cue:
//  * spans sorted, non-overlapping, non-empty, within [0, graphemeCount], normalized (adjacent
//    equal styles merged, empty styles absent);
//  * emoji marks within range, sorted, non-overlapping, each covering emoji graphemes only;
//  * words sorted by range and time, non-overlapping in both, ranges non-empty and within the
//    text, `0 ≤ start < end ≤ duration`;
//  * styles: `sizeScale ∈ [0.5, 3]`, colours 32-bit ARGB, font ids non-empty; the cue override
//    and placement null rather than empty;
//  * placement `x ∈ [0.05, 0.95]`, custom `y ∈ [0, 1]`;
//  * emotion intensity 1..3, confidence in [0, 1].
// I11, per track:
//  * speaker ids unique with the `sp_` prefix, colour indexes ≥ 0, at most 32 speakers; every
//    cue's speaker is on the track;
//  * `presetRef` well-formed;
//  * letter spacing and line height within the text-item ranges, karaoke highlight a valid style,
//    at most 50 AI edit records;
//  * `translation.sourceTrack` may name a deleted track (history, never dereferenced).
//
// Cost: a cue without rich fields costs a few null checks. Grapheme counts are computed only for
// cues with spans, marks or words. A fast scan counts text made only of characters that always
// form a cluster of their own (Latin below U+0300 except CR, Greek, Cyrillic, Hebrew and Arabic
// letters, CJK, kana, fullwidth forms, common punctuation, and lone pictographs U+1F000–U+1FAFF
// other than regional indicators and skin-tone modifiers: none of them is Extend, SpacingMark,
// Prepend, ZWJ, Hangul or CR, so a boundary falls between every two of them); anything else
// (combining marks, Indic, ZWJ sequences, flags, keycaps, VS16) goes through `package:characters`.

import 'package:characters/characters.dart';
import 'package:collection/collection.dart' show mergeSort;

import 'package:dovo_render/plan.dart';

import '../model/cue_rich.dart';
import '../model/items.dart';
import '../model/subtitle.dart';
import 'violation.dart';

/// Reports one violation of the cue or track being checked.
typedef RichViolationSink = void Function(ViolationCode code, String message);

/// Number of extended grapheme clusters of [text].
int cueGraphemeCount(String text) {
  final n = _fastScan(text, const [], const []);
  return n >= 0 ? n : text.characters.length;
}

/// Whether the BMP code unit [c] (≥ U+0300, not a surrogate) always forms a cluster of its own.
bool _simpleBmp(int c) =>
    (c >= 0x4E00 && c <= 0x9FFF) || // CJK unified ideographs
    (c >= 0x3400 && c <= 0x4DBF) || // CJK extension A
    (c >= 0x3001 && c <= 0x3029) || // CJK punctuation (U+302A… are Extend)
    (c >= 0x3041 && c <= 0x3096) || // hiragana
    (c >= 0x30A1 && c <= 0x30FF) || // katakana
    (c >= 0xFF01 && c <= 0xFF9D) || // fullwidth forms (U+FF9E/F are Extend)
    (c >= 0x0370 && c <= 0x0482) || // Greek, Cyrillic
    (c >= 0x048A && c <= 0x052F) || // Cyrillic
    (c >= 0x05D0 && c <= 0x05EA) || // Hebrew letters
    (c >= 0x0621 && c <= 0x064A) || // Arabic letters
    (c >= 0x0660 && c <= 0x0669) || // Arabic-Indic digits
    (c >= 0x2010 && c <= 0x2027) || // dashes, quotes, bullets
    (c >= 0x2030 && c <= 0x205E) || // per mille … (no U+2060 joiners)
    (c >= 0x20A0 && c <= 0x20C0); // currency

/// The grapheme count of [text] when every character is in the fast set (see the file header),
/// else -1. For each index of [probe] (ascending, distinct) below the count, [flags] receives
/// whether that grapheme is an emoji.
int _fastScan(String text, List<int> probe, List<bool> flags) {
  final len = text.length;
  var g = 0;
  var p = 0;
  for (var i = 0; i < len; i++) {
    final c = text.codeUnitAt(i);
    final from = i;
    if (c < 0x300) {
      if (c == 0x0D) return -1;
    } else if (c >= 0xD800 && c <= 0xDBFF) {
      if (i + 1 >= len) return -1;
      final d = text.codeUnitAt(i + 1);
      if (d < 0xDC00 || d > 0xDFFF) return -1;
      final cp = 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00);
      if (cp < 0x1F000 || cp > 0x1FAFF || (cp >= 0x1F1E6 && cp <= 0x1F1FF) || (cp >= 0x1F3FB && cp <= 0x1F3FF)) return -1;
      i++;
    } else if (!_simpleBmp(c)) {
      return -1;
    }
    if (p < probe.length && probe[p] == g) {
      flags[p] = isEmojiCluster(text.substring(from, i + 1));
      p++;
    }
    g++;
  }
  return g;
}

// The analyzer's regexp check doesn't know these Unicode properties; the Dart VM does.
// ignore: valid_regexps
final RegExp _emojiCodePoint = RegExp(r'\p{Extended_Pictographic}|\p{Regional_Indicator}|⃣', unicode: true);

/// Whether the grapheme cluster [g] is an emoji: it holds an `Extended_Pictographic` code point, a
/// regional indicator (flags) or the keycap mark. Deliberately permissive (the validator only
/// guards marks against pointing at ordinary text); AIS-03's `isEmojiGrapheme` is the strict test.
bool isEmojiCluster(String g) {
  if (g.isEmpty) return false;
  final c = g.codeUnitAt(0);
  // A lone ASCII character is never an emoji (keycaps carry U+20E3 after the base).
  if (c < 0x80 && g.length == 1) return false;
  // High surrogates of U+1F000–U+1FBFF: pictographs, emoticons, flags (regional indicators).
  if (c >= 0xD83C && c <= 0xD83E) return true;
  return _emojiCodePoint.hasMatch(g);
}

/// The grapheme count of [text] and, for each index of [probe] (ascending, distinct), whether
/// that grapheme is an emoji ([isEmojiCluster]); indices at or beyond the count stay false.
(int, List<bool>) _scanGraphemes(String text, List<int> probe) {
  final flags = List<bool>.filled(probe.length, false);
  final fast = _fastScan(text, probe, flags);
  if (fast >= 0) return (fast, flags);
  flags.fillRange(0, flags.length, false);
  final it = text.characters.iterator;
  var g = 0;
  var p = 0;
  while (it.moveNext()) {
    if (p < probe.length && probe[p] == g) {
      flags[p] = isEmojiCluster(it.current);
      p++;
    }
    g++;
  }
  return (g, flags);
}

bool _argb(int c) => c >= 0 && c <= 0xFFFFFFFF;

/// Why [s] is not a valid style override, or null.
String? styleProblem(CueStyleOverride s) {
  final sz = s.sizeScale;
  if (sz != null && !(sz >= minCueSizeScale && sz <= maxCueSizeScale)) return 'sizeScale';
  final ff = s.fontFamily;
  if (ff != null && ff.trim().isEmpty) return 'fontFamily';
  final c = s.color;
  if (c != null && !_argb(c)) return 'color';
  final h = s.highlight.valueOrNull;
  if (h != null && !_argb(h)) return 'highlight';
  return null;
}

/// [s] with invalid fields reset to inherit (or clamped).
CueStyleOverride sanitizeStyle(CueStyleOverride s) {
  if (styleProblem(s) == null) return s;
  var out = s;
  final sz = s.sizeScale;
  if (sz != null && !(sz >= minCueSizeScale && sz <= maxCueSizeScale)) {
    out = out.copyWith(sizeScale: sz.isNaN ? null : sz.clamp(minCueSizeScale, maxCueSizeScale).toDouble());
  }
  final ff = s.fontFamily;
  if (ff != null && ff.trim().isEmpty) out = out.copyWith(fontFamily: null);
  final c = s.color;
  if (c != null && !_argb(c)) out = out.copyWith(color: null);
  final h = s.highlight.valueOrNull;
  if (h != null && !_argb(h)) out = out.copyWith(highlight: const Opt<int>.inherit());
  return out;
}

String? _placementProblem(CuePlacement p) {
  if (p.isEmpty) return 'empty';
  final x = p.x;
  if (x != null && !(x >= minCuePlacementX && x <= maxCuePlacementX)) return 'x';
  final v = p.vertical;
  if (v is CustomSubtitlePosition && !(v.yFraction >= 0 && v.yFraction <= 1)) return 'y';
  return null;
}

String? _emotionProblem(CueEmotion e) {
  if (e.intensity < minEmotionIntensity || e.intensity > maxEmotionIntensity) return 'intensity';
  if (!(e.confidence >= 0 && e.confidence <= 1)) return 'confidence';
  return null;
}

// -------------------------------------------------------------------------------------------
// I10 / I11 checks.
// -------------------------------------------------------------------------------------------

/// Checks [cue]'s rich fields (I10) and its speaker against [data] (I11).
void checkRichCue(SubtitleCue cue, SubtitleTrackData? data, RichViolationSink add) {
  if (!cue.isRich) return;
  final spans = cue.spans;
  final marks = cue.emojiMarks;
  final words = cue.words;
  if (spans.isNotEmpty || marks.isNotEmpty || words.isNotEmpty) {
    final int n;
    if (marks.isEmpty) {
      n = cueGraphemeCount(cue.text);
    } else {
      // One pass counts the graphemes and classifies the marked ones.
      final text = cue.text;
      final probe = <int>{
        for (final r in marks)
          if (r.start >= 0 && r.end <= text.length)
            for (var g = r.start; g < r.end; g++) g,
      }.toList()
        ..sort();
      final (count, flags) = _scanGraphemes(text, probe);
      n = count;
      _checkMarks(marks, n, probe, flags, add);
    }
    if (spans.isNotEmpty) _checkSpans(spans, n, add);
    if (words.isNotEmpty) _checkWords(words, n, cue.duration, add);
  }
  final ov = cue.styleOverride;
  if (ov != null) {
    if (ov.isEmpty) {
      add(ViolationCode.cueStyleInvalid, 'override empty');
    } else {
      final p = styleProblem(ov);
      if (p != null) add(ViolationCode.cueStyleInvalid, 'override $p');
    }
  }
  final pl = cue.placement;
  if (pl != null) {
    final p = _placementProblem(pl);
    if (p != null) add(ViolationCode.cuePlacementInvalid, p);
  }
  final emo = cue.emotion;
  if (emo != null) {
    final p = _emotionProblem(emo);
    if (p != null) add(ViolationCode.cueEmotionInvalid, p);
  }
  final sp = cue.speaker;
  if (sp != null && data?.speakerById(sp) == null) add(ViolationCode.cueSpeakerMissing, 'speaker');
}

void _checkSpans(List<CueSpan> spans, int n, RichViolationSink add) {
  for (var k = 0; k < spans.length; k++) {
    final s = spans[k];
    final r = s.range;
    if (r.isEmpty) {
      add(ViolationCode.cueSpansInvalid, 'span $k empty');
    } else if (r.start < 0 || r.end > n) {
      add(ViolationCode.cueSpansInvalid, 'span $k beyond $n');
    }
    if (k > 0) {
      final prev = spans[k - 1];
      if (r.start < prev.range.end) {
        add(ViolationCode.cueSpansInvalid, 'span $k overlaps or unsorted');
      } else if (r.start == prev.range.end && s.style == prev.style) {
        add(ViolationCode.cueSpansInvalid, 'span $k not merged');
      }
    }
    if (s.style.isEmpty) {
      add(ViolationCode.cueSpansInvalid, 'span $k style empty');
    } else {
      final p = styleProblem(s.style);
      if (p != null) add(ViolationCode.cueStyleInvalid, 'span $k $p');
    }
  }
}

void _checkMarks(List<GraphemeRange> marks, int n, List<int> probe, List<bool> emoji, RichViolationSink add) {
  for (var k = 0; k < marks.length; k++) {
    final r = marks[k];
    if (r.isEmpty || r.start < 0 || r.end > n) {
      add(ViolationCode.cueEmojiMarksInvalid, 'mark $k out of range');
      continue;
    }
    if (k > 0 && r.start < marks[k - 1].end) {
      add(ViolationCode.cueEmojiMarksInvalid, 'mark $k overlaps or unsorted');
    }
    for (var g = r.start; g < r.end; g++) {
      if (!emoji[_indexOf(probe, g)]) {
        add(ViolationCode.cueEmojiMarksInvalid, 'mark $k not on an emoji');
        break;
      }
    }
  }
}

/// Index of [g] in the ascending [probe] (present by construction).
int _indexOf(List<int> probe, int g) {
  var lo = 0;
  var hi = probe.length - 1;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (probe[mid] < g) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

void _checkWords(List<CueWord> words, int n, int duration, RichViolationSink add) {
  for (var k = 0; k < words.length; k++) {
    final w = words[k];
    final r = w.range;
    if (r.isEmpty || r.start < 0 || r.end > n) add(ViolationCode.cueWordsInvalid, 'word $k range');
    if (!(w.start >= 0 && w.start < w.end && w.end <= duration)) add(ViolationCode.cueWordsInvalid, 'word $k time');
    if (k > 0) {
      final prev = words[k - 1];
      if (r.start < prev.range.end) add(ViolationCode.cueWordsInvalid, 'word $k range order');
      if (w.start < prev.end) add(ViolationCode.cueWordsInvalid, 'word $k time order');
    }
  }
}

/// Whether [id] has the speaker id form (`sp_` plus at least one character).
bool isSpeakerIdWellFormed(String id) => id.length > speakerIdPrefix.length && id.startsWith(speakerIdPrefix);

/// Checks [data]'s rich track fields (I11).
void checkRichTrack(SubtitleTrackData data, RichViolationSink add) {
  final speakers = data.speakers;
  if (speakers.isNotEmpty) {
    if (speakers.length > maxSpeakersPerTrack) add(ViolationCode.speakersInvalid, '${speakers.length} speakers');
    final seen = <String>{};
    for (var k = 0; k < speakers.length; k++) {
      final s = speakers[k];
      if (!isSpeakerIdWellFormed(s.id)) add(ViolationCode.speakersInvalid, 'speaker $k id');
      if (!seen.add(s.id)) add(ViolationCode.speakersInvalid, 'speaker $k duplicate');
      if (s.colorIndex < 0) add(ViolationCode.speakersInvalid, 'speaker $k colour');
    }
  }
  final ref = data.presetRef;
  if (ref != null && !ref.isWellFormed) add(ViolationCode.presetRefInvalid, 'presetRef');
  final st = data.style;
  if (!(st.letterSpacing >= SubtitleStyle.minLetterSpacing && st.letterSpacing <= SubtitleStyle.maxLetterSpacing)) {
    add(ViolationCode.subtitleTrackRichInvalid, 'letterSpacing');
  }
  if (!(st.lineHeight >= SubtitleStyle.minLineHeight && st.lineHeight <= SubtitleStyle.maxLineHeight)) {
    add(ViolationCode.subtitleTrackRichInvalid, 'lineHeight');
  }
  final hp = styleProblem(data.karaoke.highlight);
  if (hp != null) add(ViolationCode.subtitleTrackRichInvalid, 'karaoke highlight $hp');
  final edits = data.provenance?.aiEdits.length ?? 0;
  if (edits > maxAiEditRecords) add(ViolationCode.subtitleTrackRichInvalid, '$edits AI edit records');
}

// -------------------------------------------------------------------------------------------
// Repairs.
// -------------------------------------------------------------------------------------------

/// What [repairRichTrack] or [repairRichCue] changed.
final class RichRepairLog {
  /// Whether a cue's I10 fields were clamped or dropped.
  bool cue = false;

  /// Whether speakers were fixed or a dangling cue speaker cleared.
  bool speakers = false;

  /// Whether other track fields (preset ref, style values, highlight, AI records) were fixed.
  bool track = false;
}

GraphemeRange _clampRange(GraphemeRange r, int n) {
  final s = r.start < 0 ? 0 : (r.start > n ? n : r.start);
  final e = r.end > n ? n : (r.end < s ? s : r.end);
  return s == r.start && e == r.end ? r : GraphemeRange(s, e);
}

/// [spans] clamped to [n] graphemes, with invalid styles sanitized, empty ranges and styles
/// dropped, sorted, overlaps cut (the earlier span wins) and equal neighbours merged.
List<CueSpan> normalizeSpans(List<CueSpan> spans, int n) {
  final xs = <CueSpan>[];
  for (final s in spans) {
    final r = _clampRange(s.range, n);
    final st = sanitizeStyle(s.style);
    if (r.isEmpty || st.isEmpty) continue;
    xs.add(identical(r, s.range) && identical(st, s.style) ? s : CueSpan(r, st));
  }
  mergeSort(xs, compare: (a, b) => a.range.start.compareTo(b.range.start));
  final out = <CueSpan>[];
  for (var s in xs) {
    if (out.isNotEmpty) {
      final last = out.last;
      if (s.range.start < last.range.end) {
        if (s.range.end <= last.range.end) continue;
        s = CueSpan(GraphemeRange(last.range.end, s.range.end), s.style);
      }
      if (s.range.start == last.range.end && s.style == last.style) {
        out[out.length - 1] = CueSpan(GraphemeRange(last.range.start, s.range.end), last.style);
        continue;
      }
    }
    out.add(s);
  }
  return out;
}

List<GraphemeRange> _repairMarks(String text, List<GraphemeRange> marks, int n) {
  final clusters = text.characters.toList(growable: false);
  final xs = <GraphemeRange>[];
  for (final m in marks) {
    final r = _clampRange(m, n);
    if (r.isEmpty) continue;
    var ok = true;
    for (var g = r.start; g < r.end && ok; g++) {
      ok = isEmojiCluster(clusters[g]);
    }
    if (ok) xs.add(r);
  }
  mergeSort(xs, compare: (a, b) => a.compareTo(b));
  final out = <GraphemeRange>[];
  for (final r in xs) {
    if (out.isNotEmpty && r.start < out.last.end) continue;
    out.add(r);
  }
  return out;
}

List<CueWord> _repairWords(List<CueWord> words, int n, int duration) {
  final xs = <CueWord>[];
  for (final w in words) {
    final r = _clampRange(w.range, n);
    final s = w.start < 0 ? 0 : (w.start > duration ? duration : w.start);
    final e = w.end > duration ? duration : (w.end < 0 ? 0 : w.end);
    if (r.isEmpty || e <= s) continue;
    xs.add(identical(r, w.range) && s == w.start && e == w.end ? w : CueWord(r, s, e, estimated: w.estimated));
  }
  mergeSort(xs, compare: (a, b) => a.range.start.compareTo(b.range.start));
  final out = <CueWord>[];
  for (final w in xs) {
    if (out.isNotEmpty && (w.range.start < out.last.range.end || w.start < out.last.end)) continue;
    out.add(w);
  }
  return out;
}

bool _sameList<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// [cue] with its I10 fields clamped or dropped and a speaker missing from [data] cleared; the
/// same instance when nothing was wrong.
SubtitleCue repairRichCue(SubtitleCue cue, SubtitleTrackData? data, RichRepairLog log) {
  final problems = <ViolationCode>[];
  checkRichCue(cue, data, (code, _) => problems.add(code));
  if (problems.isEmpty) return cue;
  final n = cueGraphemeCount(cue.text);
  var spans = cue.spans;
  var marks = cue.emojiMarks;
  var words = cue.words;
  if (spans.isNotEmpty) {
    final fixed = normalizeSpans(spans, n);
    if (!_sameList(fixed, spans)) spans = fixed;
  }
  if (marks.isNotEmpty) {
    final fixed = _repairMarks(cue.text, marks, n);
    if (!_sameList(fixed, marks)) marks = fixed;
  }
  if (words.isNotEmpty) {
    final fixed = _repairWords(words, n, cue.duration);
    if (!_sameList(fixed, words)) words = fixed;
  }
  CueStyleOverride? ov = cue.styleOverride;
  if (ov != null) {
    ov = sanitizeStyle(ov);
    if (ov.isEmpty) ov = null;
  }
  var pl = cue.placement;
  if (pl != null && _placementProblem(pl) != null) {
    final x = pl.x;
    final v = pl.vertical;
    pl = CuePlacement(
      vertical: v is CustomSubtitlePosition && !(v.yFraction >= 0 && v.yFraction <= 1)
          ? (v.yFraction.isNaN ? null : CustomSubtitlePosition(v.yFraction.clamp(0, 1).toDouble()))
          : v,
      x: x == null || x.isNaN ? null : x.clamp(minCuePlacementX, maxCuePlacementX).toDouble(),
      align: pl.align,
    );
    if (pl.isEmpty) pl = null;
  }
  var emo = cue.emotion;
  if (emo != null && _emotionProblem(emo) != null) {
    emo = emo.confidence.isNaN
        ? null
        : emo.copyWith(
            intensity: emo.intensity.clamp(minEmotionIntensity, maxEmotionIntensity),
            confidence: emo.confidence.clamp(0, 1).toDouble(),
          );
  }
  var sp = cue.speaker;
  if (sp != null && data?.speakerById(sp) == null) {
    sp = null;
    log.speakers = true;
  }
  if (problems.any((c) => c != ViolationCode.cueSpeakerMissing)) log.cue = true;
  return cue.copyWith(
    spans: identical(spans, cue.spans) ? null : spans,
    emojiMarks: identical(marks, cue.emojiMarks) ? null : marks,
    words: identical(words, cue.words) ? null : words,
    styleOverride: ov,
    placement: pl,
    emotion: emo,
    speaker: sp,
  );
}

/// [data] with its I11 track fields fixed: invalid, duplicate (later) and excess speakers dropped,
/// negative colour indexes reset, a malformed preset ref cleared, style values clamped, the
/// karaoke highlight sanitized and the oldest AI edit records beyond 50 dropped. The same instance
/// when nothing was wrong.
SubtitleTrackData repairRichTrack(SubtitleTrackData data, RichRepairLog log) {
  final problems = <ViolationCode>[];
  checkRichTrack(data, (code, _) => problems.add(code));
  if (problems.isEmpty) return data;
  var out = data;
  if (problems.contains(ViolationCode.speakersInvalid)) {
    final seen = <String>{};
    final kept = <Speaker>[];
    for (final s in data.speakers) {
      if (kept.length == maxSpeakersPerTrack) break;
      if (!isSpeakerIdWellFormed(s.id) || !seen.add(s.id)) continue;
      kept.add(s.colorIndex < 0 ? s.copyWith(colorIndex: 0) : s);
    }
    out = out.copyWith(speakers: kept);
    log.speakers = true;
  }
  if (problems.contains(ViolationCode.presetRefInvalid)) {
    out = out.copyWith(presetRef: null);
    log.track = true;
  }
  if (problems.contains(ViolationCode.subtitleTrackRichInvalid)) {
    final st = out.style;
    final ls = st.letterSpacing;
    final lh = st.lineHeight;
    final lsOk = ls >= SubtitleStyle.minLetterSpacing && ls <= SubtitleStyle.maxLetterSpacing;
    final lhOk = lh >= SubtitleStyle.minLineHeight && lh <= SubtitleStyle.maxLineHeight;
    if (!lsOk || !lhOk) {
      out = out.copyWith(
        style: st.copyWith(
          letterSpacing: lsOk ? ls : (ls.isNaN ? 0 : ls.clamp(SubtitleStyle.minLetterSpacing, SubtitleStyle.maxLetterSpacing).toDouble()),
          lineHeight: lhOk
              ? lh
              : (lh.isNaN ? SubtitleStyle.cueLineHeight : lh.clamp(SubtitleStyle.minLineHeight, SubtitleStyle.maxLineHeight).toDouble()),
        ),
      );
    }
    final hl = out.karaoke.highlight;
    if (styleProblem(hl) != null) out = out.copyWith(karaoke: out.karaoke.copyWith(highlight: sanitizeStyle(hl)));
    final prov = out.provenance;
    if (prov != null && prov.aiEdits.length > maxAiEditRecords) {
      out = out.copyWith(provenance: prov.copyWith(aiEdits: prov.aiEdits.sublist(prov.aiEdits.length - maxAiEditRecords)));
    }
    log.track = true;
  }
  return out;
}
