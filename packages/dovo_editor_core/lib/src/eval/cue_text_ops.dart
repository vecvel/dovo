// OWNER: AIS-03
//
// Cue text algebra and markup conversion over grapheme ranges (AI_STUDIO_PLAN D-52, D-54, D-55).
// Pure functions; the rich subtitle commands (AIS-05), the codec migration (AIS-04), SRT/VTT v2
// (AIS-07) and the emoji tools (AIS-20) call them.
//
// Ranges count extended grapheme clusters (`package:characters`), end exclusive (D-52).
//
//  * [applyStyle] / [clearStyle] patch the span runs over a range and normalize them (sorted,
//    non-overlapping, non-empty, no empty style, adjacent equal styles merged: invariant I10).
//  * [remapForEdit] carries spans, emoji marks and words across a text edit. The common prefix and
//    suffix are matched first, then a grapheme-level Myers diff aligns the middle; above
//    [maxDiffGraphemes] graphemes in the middle (or [_maxDiffEdits] edits) the middle is treated as
//    one replacement. Unchanged graphemes keep their style; an inserted grapheme inherits the style
//    of the grapheme before it (the one after it at the start, the replaced text's first grapheme
//    when nothing survives). A mark is kept while its emoji survives. A word is kept when all its
//    graphemes survive contiguously; the words of a changed region are re-estimated by linear
//    interpolation between the kept neighbours (`estimated = true`).
//  * [splitRich] / [mergeRich] partition and join (D-52 interaction table).
//  * [fromMarkup] / [toMarkup] convert between spans and `<b> <i> <u> <font color>` markup (D-54).
//  * [stripEmojis] removes emoji and collapses the spacing left behind (D-55).
//  * [estimateWordTimings] splits text into words proportional to grapheme counts.
//
// Privacy (rule 30): nothing here logs.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:meta/meta.dart';

import 'package:dovo_render/plan.dart';

import '../formats/emoji.dart';
import '../model/cue_rich.dart';
import '../model/items.dart';

// ---------------------------------------------------------------------------------------------
// Value types.
// ---------------------------------------------------------------------------------------------

/// A cue's plain text with its grapheme-range runs: what [splitRich], [mergeRich], [fromMarkup]
/// and [stripEmojis] produce. Apply it with [RichCuePartApply.withRichPart].
@immutable
final class RichCuePart {
  /// Creates a part.
  const RichCuePart(this.text, {this.spans = const [], this.emojiMarks = const [], this.words = const []});

  /// The rich fields of [cue].
  factory RichCuePart.of(SubtitleCue cue) =>
      RichCuePart(cue.text, spans: cue.spans, emojiMarks: cue.emojiMarks, words: cue.words);

  /// Plain text (`\n` breaks).
  final String text;

  /// Style runs, normalized.
  final List<CueSpan> spans;

  /// AI-added emoji.
  final List<GraphemeRange> emojiMarks;

  /// Word timings relative to the cue start.
  final List<CueWord> words;

  @override
  bool operator ==(Object other) =>
      other is RichCuePart &&
      other.text == text &&
      _listEq(other.spans, spans) &&
      _listEq(other.emojiMarks, emojiMarks) &&
      _listEq(other.words, words);

  @override
  int get hashCode => Object.hash(text, Object.hashAll(spans), Object.hashAll(emojiMarks), Object.hashAll(words));

  @override
  String toString() => 'RichCuePart(${text.length} chars, ${spans.length} spans, '
      '${emojiMarks.length} marks, ${words.length} words)';
}

/// Applies a [RichCuePart] to a cue.
extension RichCuePartApply on SubtitleCue {
  /// This cue with [part]'s text, spans, marks and words.
  SubtitleCue withRichPart(RichCuePart part) =>
      copyWith(text: part.text, spans: part.spans, emojiMarks: part.emojiMarks, words: part.words);
}

/// The spans, marks and words of a cue after [remapForEdit].
typedef RichRemap = ({List<CueSpan> spans, List<GraphemeRange> emojiMarks, List<CueWord> words});

/// A field of a [CueStyleOverride], for [clearStyle].
enum CueStyleField {
  /// [CueStyleOverride.fontFamily].
  fontFamily,

  /// [CueStyleOverride.sizeScale].
  sizeScale,

  /// [CueStyleOverride.bold].
  bold,

  /// [CueStyleOverride.italic].
  italic,

  /// [CueStyleOverride.underline].
  underline,

  /// [CueStyleOverride.strike].
  strike,

  /// [CueStyleOverride.color].
  color,

  /// [CueStyleOverride.highlight].
  highlight,

  /// [CueStyleOverride.outline].
  outline,

  /// [CueStyleOverride.shadow].
  shadow,
}

/// Markup flavour written by [toMarkup] (D-54).
enum MarkupDialect {
  /// `<b> <i> <u> <font color="#RRGGBB">`, literal `<` and `&` escaped.
  srt,

  /// `<b> <i> <u>` and `<c.dvN>` colour classes ([VttStyleClasses]), `< > &` escaped.
  vtt,

  /// v1 model markup: `<b> <i>` only, nothing escaped ("Keep basic styling" off).
  v1,
}

// ---------------------------------------------------------------------------------------------
// Graphemes.
// ---------------------------------------------------------------------------------------------

/// The extended grapheme clusters of [text].
List<String> graphemes(String text) => text.characters.toList(growable: false);

/// UTF-16 offsets of the grapheme boundaries of [s]: `n + 1` entries, first 0, last `s.length`.
Int32List graphemeBounds(String s) {
  final len = s.length;
  var simple = true;
  for (var i = 0; i < len; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0x300 || c == 0x0D) {
      simple = false;
      break;
    }
  }
  if (simple) {
    final out = Int32List(len + 1);
    for (var i = 0; i <= len; i++) {
      out[i] = i;
    }
    return out;
  }
  final offs = <int>[0];
  final it = s.characters.iterator;
  var off = 0;
  while (it.moveNext()) {
    off += it.current.length;
    offs.add(off);
  }
  return Int32List.fromList(offs);
}

/// Whether grapheme [i] of [a] equals grapheme [j] of [b].
bool _sameGrapheme(String a, Int32List ab, int i, String b, Int32List bb, int j) {
  final as = ab[i], al = ab[i + 1] - as;
  final bs = bb[j], bl = bb[j + 1] - bs;
  if (al != bl) return false;
  for (var k = 0; k < al; k++) {
    if (a.codeUnitAt(as + k) != b.codeUnitAt(bs + k)) return false;
  }
  return true;
}

String _graphemeAt(String s, Int32List b, int i) => s.substring(b[i], b[i + 1]);

bool _isHSpaceUnit(int c) =>
    c == 0x20 || c == 0x09 || c == 0xA0 || c == 0x3000 || (c >= 0x2000 && c <= 0x200A) || c == 0x202F || c == 0x205F;

bool _isNewlineUnit(int c) => c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029;

/// Whether grapheme [i] of [s] is horizontal whitespace.
bool _isHSpace(String s, Int32List b, int i) => b[i + 1] - b[i] == 1 && _isHSpaceUnit(s.codeUnitAt(b[i]));

/// Whether grapheme [i] of [s] is a line break (`\n`, `\r\n`, …).
bool _isNewline(String s, Int32List b, int i) => _isNewlineUnit(s.codeUnitAt(b[i]));

bool _isSpace(String s, Int32List b, int i) => _isHSpace(s, b, i) || _isNewline(s, b, i);

// ---------------------------------------------------------------------------------------------
// Spans.
// ---------------------------------------------------------------------------------------------

/// [spans] normalized (I10): sorted by start, empty ranges and empty styles dropped, overlaps
/// clipped (an earlier span wins), adjacent spans of equal style merged. Negative starts clip to 0.
List<CueSpan> normalizeCueSpans(Iterable<CueSpan> spans) {
  final sorted = [
    for (final s in spans)
      if (!s.range.isEmpty && s.range.end > 0 && s.style.isNotEmpty) s,
  ]..sort((a, b) => a.range.compareTo(b.range));
  final out = <CueSpan>[];
  for (final s in sorted) {
    var start = math.max(0, s.range.start);
    if (out.isNotEmpty) start = math.max(start, out.last.range.end);
    final end = s.range.end;
    if (end <= start) continue;
    if (out.isNotEmpty && out.last.range.end == start && out.last.style == s.style) {
      final prev = out.removeLast();
      out.add(CueSpan(GraphemeRange(prev.range.start, end), s.style));
    } else {
      out.add(start == s.range.start ? s : CueSpan(GraphemeRange(start, end), s.style));
    }
  }
  return List.unmodifiable(out);
}

/// [spans] with the style of every grapheme of [range] replaced by `f(style)` (unstyled graphemes
/// pass [CueStyleOverride.none]), normalized.
List<CueSpan> _mapRange(List<CueSpan> spans, GraphemeRange range, CueStyleOverride Function(CueStyleOverride) f) {
  final rs = math.max(0, range.start), re = range.end;
  if (re <= rs) return normalizeCueSpans(spans);
  final out = <CueSpan>[];
  var cursor = rs;
  for (final s in normalizeCueSpans(spans)) {
    final r = s.range;
    if (r.start < rs) out.add(CueSpan(GraphemeRange(r.start, math.min(r.end, rs)), s.style));
    final is_ = math.max(r.start, rs), ie = math.min(r.end, re);
    if (is_ < ie) {
      if (cursor < is_) out.add(CueSpan(GraphemeRange(cursor, is_), f(CueStyleOverride.none)));
      out.add(CueSpan(GraphemeRange(is_, ie), f(s.style)));
      cursor = ie;
    }
    if (r.end > re) out.add(CueSpan(GraphemeRange(math.max(r.start, re), r.end), s.style));
  }
  if (cursor < re) out.add(CueSpan(GraphemeRange(cursor, re), f(CueStyleOverride.none)));
  return normalizeCueSpans(out);
}

/// [spans] with [patch] merged over every grapheme of [range] (the patch's set fields win),
/// normalized. The caller clamps [range] to the cue's grapheme count.
List<CueSpan> applyStyle(List<CueSpan> spans, GraphemeRange range, CueStyleOverride patch) {
  if (patch.isEmpty) return normalizeCueSpans(spans);
  return _mapRange(spans, range, (s) => s.merge(patch));
}

/// [spans] with [fields] (every field when null) reset to inherit over [range], normalized.
List<CueSpan> clearStyle(List<CueSpan> spans, GraphemeRange range, {Set<CueStyleField>? fields}) {
  if (fields == null) return _mapRange(spans, range, (_) => CueStyleOverride.none);
  if (fields.isEmpty) return normalizeCueSpans(spans);
  return _mapRange(spans, range, (s) => clearStyleFields(s, fields));
}

/// [style] with [fields] reset to inherit.
CueStyleOverride clearStyleFields(CueStyleOverride style, Set<CueStyleField> fields) {
  var s = style;
  for (final f in fields) {
    s = switch (f) {
      CueStyleField.fontFamily => s.copyWith(fontFamily: null),
      CueStyleField.sizeScale => s.copyWith(sizeScale: null),
      CueStyleField.bold => s.copyWith(bold: null),
      CueStyleField.italic => s.copyWith(italic: null),
      CueStyleField.underline => s.copyWith(underline: null),
      CueStyleField.strike => s.copyWith(strike: null),
      CueStyleField.color => s.copyWith(color: null),
      CueStyleField.highlight => s.copyWith(highlight: const Opt<int>.inherit()),
      CueStyleField.outline => s.copyWith(outline: const Opt.inherit()),
      CueStyleField.shadow => s.copyWith(shadow: const Opt.inherit()),
    };
  }
  return s;
}

/// [spans] clipped to `[from, to)` and moved by `-from`.
List<CueSpan> _clipSpans(List<CueSpan> spans, int from, int to) {
  final out = <CueSpan>[];
  for (final s in spans) {
    final a = math.max(s.range.start, from), b = math.min(s.range.end, to);
    if (a < b) out.add(CueSpan(GraphemeRange(a - from, b - from), s.style));
  }
  return normalizeCueSpans(out);
}

List<GraphemeRange> _clipRanges(List<GraphemeRange> rs, int from, int to) => [
      for (final r in rs)
        if (math.max(r.start, from) < math.min(r.end, to))
          GraphemeRange(math.max(r.start, from) - from, math.min(r.end, to) - from),
    ];

// ---------------------------------------------------------------------------------------------
// Edit remapping.
// ---------------------------------------------------------------------------------------------

/// Above this many graphemes in the changed middle (old or new), [remapForEdit] treats the middle
/// as one replacement instead of diffing it.
const int maxDiffGraphemes = 2000;

/// Most edits the Myers diff explores before giving up (its trace grows with the square).
const int _maxDiffEdits = 1000;

/// Carries [spans], [marks] and [words] of a cue across the text edit [oldText] → [newText]
/// (D-52 interaction table; see the file header). [duration] (the cue length) bounds the
/// re-estimated words of a change at the end; without it the last old word's end is used.
RichRemap remapForEdit(
  String oldText,
  String newText,
  List<CueSpan> spans,
  List<GraphemeRange> marks,
  List<CueWord> words, {
  TimeUs? duration,
}) {
  if (oldText == newText) return (spans: spans, emojiMarks: marks, words: words);
  if (spans.isEmpty && marks.isEmpty && words.isEmpty) {
    return (spans: const <CueSpan>[], emojiMarks: const <GraphemeRange>[], words: const <CueWord>[]);
  }
  final ob = graphemeBounds(oldText), nb = graphemeBounds(newText);
  final n0 = ob.length - 1, n1 = nb.length - 1;
  final oldToNew = Int32List(n0)..fillRange(0, n0, -1);
  final newFromOld = Int32List(n1)..fillRange(0, n1, -1);
  var p = 0;
  while (p < n0 && p < n1 && _sameGrapheme(oldText, ob, p, newText, nb, p)) {
    p++;
  }
  var s = 0;
  while (s < n0 - p && s < n1 - p && _sameGrapheme(oldText, ob, n0 - 1 - s, newText, nb, n1 - 1 - s)) {
    s++;
  }
  if (p + s == n0 || p + s == n1) {
    // A pure insertion or deletion: slide it left through a run of equal graphemes to a word
    // boundary ("one three" → "one two three" inserts "two ", not "wo t").
    final (seq, sb) = p + s == n0 ? (newText, nb) : (oldText, ob);
    p = _slideToWordBoundary(seq, sb, p, (n1 - n0).abs());
    s = math.min(n0, n1) - p;
  }
  for (var i = 0; i < p; i++) {
    oldToNew[i] = i;
    newFromOld[i] = i;
  }
  for (var k = 0; k < s; k++) {
    oldToNew[n0 - 1 - k] = n1 - 1 - k;
    newFromOld[n1 - 1 - k] = n0 - 1 - k;
  }
  final ma = n0 - s - p, mb = n1 - s - p;
  if (ma > 0 && mb > 0 && math.max(ma, mb) <= maxDiffGraphemes) {
    final pairs = _myers(ma, mb, (i, j) => _sameGrapheme(oldText, ob, p + i, newText, nb, p + j));
    if (pairs != null) {
      for (var k = 0; k < pairs.length; k += 2) {
        oldToNew[p + pairs[k]] = p + pairs[k + 1];
        newFromOld[p + pairs[k + 1]] = p + pairs[k];
      }
    }
  }
  return _remapAligned(oldToNew, newFromOld, newText, nb, spans, marks, words, duration);
}

/// Where to start the block `[p, p + len)` of [seq] (graphemes [sb]) that was inserted or deleted
/// after the common prefix `[0, p)`: the block may move left while the grapheme before it equals
/// its last grapheme. The rightmost position right after whitespace wins, a position whose block
/// ends with whitespace next; otherwise [p] stays.
int _slideToWordBoundary(String seq, Int32List sb, int p, int len) {
  if (len == 0) return p;
  var best = p;
  var bestScore = _slideScore(seq, sb, p, len);
  var q = p;
  while (q > 0 && bestScore < 3 && _sameGrapheme(seq, sb, q - 1, seq, sb, q - 1 + len)) {
    q--;
    final sc = _slideScore(seq, sb, q, len);
    if (sc > bestScore) {
      best = q;
      bestScore = sc;
    }
  }
  return best;
}

int _slideScore(String seq, Int32List sb, int q, int len) =>
    (q > 0 && _isSpace(seq, sb, q - 1) ? 2 : 0) + (_isSpace(seq, sb, q + len - 1) ? 1 : 0);

/// The matched pairs `[i0, j0, i1, j1, …]` (ascending) of a shortest edit script between
/// sequences of lengths [n] and [m] (Myers 1986), or null past [_maxDiffEdits] edits.
List<int>? _myers(int n, int m, bool Function(int i, int j) eq) {
  final max = n + m;
  final offset = max + 1;
  final v = Int32List(2 * max + 3);
  final trace = <Int32List>[];
  final limit = math.min(max, _maxDiffEdits);
  for (var d = 0; d <= limit; d++) {
    // Snapshot of k ∈ [-d-1, d+1] before step d.
    trace.add(v.sublist(offset - d - 1, offset + d + 2));
    for (var k = -d; k <= d; k += 2) {
      int x;
      if (k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1])) {
        x = v[offset + k + 1];
      } else {
        x = v[offset + k - 1] + 1;
      }
      var y = x - k;
      while (x < n && y < m && eq(x, y)) {
        x++;
        y++;
      }
      v[offset + k] = x;
      if (x >= n && y >= m) return _backtrack(trace, d, n, m);
    }
  }
  return null;
}

List<int> _backtrack(List<Int32List> trace, int dEnd, int n, int m) {
  final rev = <int>[];
  var x = n, y = m;
  for (var d = dEnd; d > 0; d--) {
    final snap = trace[d];
    int at(int k) => snap[k + d + 1];
    final k = x - y;
    final prevK = (k == -d || (k != d && at(k - 1) < at(k + 1))) ? k + 1 : k - 1;
    final prevX = at(prevK);
    final prevY = prevX - prevK;
    while (x > prevX && y > prevY) {
      x--;
      y--;
      rev
        ..add(y)
        ..add(x);
    }
    x = prevX;
    y = prevY;
  }
  while (x > 0 && y > 0) {
    x--;
    y--;
    rev
      ..add(y)
      ..add(x);
  }
  final out = List<int>.filled(rev.length, 0);
  for (var i = 0; i < rev.length; i++) {
    out[i] = rev[rev.length - 1 - i];
  }
  return out;
}

/// Remaps through an alignment: `oldToNew[i]` is the new index of old grapheme i (-1: deleted),
/// `newFromOld[j]` the old index of new grapheme j (-1: inserted); matches are increasing.
RichRemap _remapAligned(
  Int32List oldToNew,
  Int32List newFromOld,
  String newText,
  Int32List nb,
  List<CueSpan> spans,
  List<GraphemeRange> marks,
  List<CueWord> words,
  TimeUs? duration,
) {
  return (
    spans: spans.isEmpty ? const <CueSpan>[] : _remapSpans(oldToNew, newFromOld, spans),
    emojiMarks: marks.isEmpty ? const <GraphemeRange>[] : _remapMarks(oldToNew, marks),
    words: words.isEmpty ? const <CueWord>[] : _remapWords(oldToNew, newFromOld, newText, nb, words, duration),
  );
}

List<CueSpan> _remapSpans(Int32List oldToNew, Int32List newFromOld, List<CueSpan> spans) {
  final n0 = oldToNew.length, n1 = newFromOld.length;
  if (n1 == 0) return const [];
  // Style index per old grapheme (-1: unstyled).
  final oldStyle = Int32List(n0)..fillRange(0, n0, -1);
  for (var k = 0; k < spans.length; k++) {
    final r = spans[k].range;
    final a = math.max(0, r.start), b = math.min(n0, r.end);
    for (var i = a; i < b; i++) {
      oldStyle[i] = k;
    }
  }
  final newStyle = Int32List(n1);
  var firstKept = -1;
  for (var j = 0; j < n1; j++) {
    if (newFromOld[j] >= 0) {
      firstKept = j;
      break;
    }
  }
  final startStyle = firstKept >= 0 ? oldStyle[newFromOld[firstKept]] : (n0 > 0 ? oldStyle[0] : -1);
  for (var j = 0; j < n1; j++) {
    final i = newFromOld[j];
    newStyle[j] = i >= 0 ? oldStyle[i] : (j > 0 ? newStyle[j - 1] : startStyle);
  }
  final out = <CueSpan>[];
  var j = 0;
  while (j < n1) {
    final st = newStyle[j];
    var e = j + 1;
    while (e < n1 && newStyle[e] == st) {
      e++;
    }
    if (st >= 0) out.add(CueSpan(GraphemeRange(j, e), spans[st].style));
    j = e;
  }
  return normalizeCueSpans(out);
}

/// The new range of old `[a, b)` when every grapheme survives contiguously, else null.
GraphemeRange? _survivor(Int32List oldToNew, int a, int b) {
  if (a < 0 || b > oldToNew.length || a >= b) return null;
  final first = oldToNew[a];
  if (first < 0) return null;
  for (var i = a + 1; i < b; i++) {
    if (oldToNew[i] != first + (i - a)) return null;
  }
  return GraphemeRange(first, first + (b - a));
}

List<GraphemeRange> _remapMarks(Int32List oldToNew, List<GraphemeRange> marks) {
  final out = <GraphemeRange>[];
  for (final r in marks) {
    final kept = _survivor(oldToNew, r.start, r.end);
    if (kept != null) {
      out.add(kept);
      continue;
    }
    for (var i = math.max(0, r.start); i < math.min(r.end, oldToNew.length); i++) {
      final j = oldToNew[i];
      if (j >= 0) out.add(GraphemeRange(j, j + 1));
    }
  }
  return out;
}

List<CueWord> _remapWords(
  Int32List oldToNew,
  Int32List newFromOld,
  String newText,
  Int32List nb,
  List<CueWord> words,
  TimeUs? duration,
) {
  final n0 = oldToNew.length, n1 = newFromOld.length;
  final keptOld = <CueWord>[]; // old words that survive
  final keptNew = <GraphemeRange>[];
  final dropped = <CueWord>[];
  for (final w in words) {
    final r = _survivor(oldToNew, w.range.start, w.range.end);
    if (r == null) {
      dropped.add(w);
    } else {
      keptOld.add(w);
      keptNew.add(r);
    }
  }
  final lastOldEnd = words.fold<int>(0, (m, w) => math.max(m, w.end));
  final out = <CueWord>[];
  var di = 0; // next dropped word
  var prevOld = 0, prevNew = 0;
  for (var g = 0; g <= keptOld.length; g++) {
    final oe = g < keptOld.length ? keptOld[g].range.start : n0;
    final ne = g < keptOld.length ? keptNew[g].start : n1;
    // Dropped words of this gap (words are sorted and non-overlapping).
    final gapDropped = <CueWord>[];
    while (di < dropped.length && (g == keptOld.length || dropped[di].range.start < oe)) {
      gapDropped.add(dropped[di++]);
    }
    if (gapDropped.isNotEmpty || _gapChanged(oldToNew, newFromOld, prevOld, oe, prevNew, ne)) {
      final t0 = g > 0 ? keptOld[g - 1].end : (gapDropped.isNotEmpty ? gapDropped.first.start : 0);
      var t1 = g < keptOld.length
          ? keptOld[g].start
          : (gapDropped.isNotEmpty ? gapDropped.map((w) => w.end).reduce(math.max) : (duration ?? lastOldEnd));
      if (duration != null) t1 = math.min(t1, duration);
      out.addAll(_distribute(_tokens(newText, nb, prevNew, ne), t0, t1));
    }
    if (g < keptOld.length) {
      out.add(keptOld[g].copyWith(range: keptNew[g]));
      prevOld = keptOld[g].range.end;
      prevNew = keptNew[g].end;
    }
  }
  return out;
}

/// Whether an old grapheme of `[oa, ob)` was deleted or a new grapheme of `[na, nb)` inserted.
bool _gapChanged(Int32List oldToNew, Int32List newFromOld, int oa, int ob, int na, int nb) {
  for (var i = oa; i < ob; i++) {
    if (oldToNew[i] < 0) return true;
  }
  for (var j = na; j < nb; j++) {
    if (newFromOld[j] < 0) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------------------------
// Word timing estimates.
// ---------------------------------------------------------------------------------------------

/// Whether [cp] belongs to a script written without spaces between words (Han, kana, Thai, Lao,
/// Khmer, Myanmar), where every grapheme is its own word.
bool _noSpaceScript(int cp) =>
    (cp >= 0x4E00 && cp <= 0x9FFF) ||
    (cp >= 0x3400 && cp <= 0x4DBF) ||
    (cp >= 0xF900 && cp <= 0xFAFF) ||
    (cp >= 0x20000 && cp <= 0x3FFFF) ||
    (cp >= 0x3040 && cp <= 0x30FF) ||
    (cp >= 0x31F0 && cp <= 0x31FF) ||
    (cp >= 0xFF66 && cp <= 0xFF9F) ||
    (cp >= 0x0E00 && cp <= 0x0EFF) ||
    (cp >= 0x1780 && cp <= 0x17FF) ||
    (cp >= 0x1000 && cp <= 0x109F);

final RegExp _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// Word ranges of graphemes `[from, to)` of [text]: runs of non-space graphemes, with every
/// grapheme of a no-space script its own word (punctuation right after one joins it).
List<GraphemeRange> _tokens(String text, Int32List b, int from, int to) {
  final out = <GraphemeRange>[];
  var start = -1;
  var prevNoSpace = false;
  for (var i = from; i < to; i++) {
    if (_isSpace(text, b, i)) {
      if (start >= 0) out.add(GraphemeRange(start, i));
      start = -1;
      prevNoSpace = false;
      continue;
    }
    final cp = _firstRune(text, b[i]);
    if (_noSpaceScript(cp)) {
      if (start >= 0) out.add(GraphemeRange(start, i));
      out.add(GraphemeRange(i, i + 1));
      start = -1;
      prevNoSpace = true;
      continue;
    }
    if (prevNoSpace && start < 0 && out.isNotEmpty && !_letterOrDigit.hasMatch(_graphemeAt(text, b, i))) {
      // Punctuation after a no-space word joins it ("好。").
      final last = out.removeLast();
      out.add(GraphemeRange(last.start, i + 1));
      continue;
    }
    if (start < 0) start = i;
    prevNoSpace = false;
  }
  if (start >= 0) out.add(GraphemeRange(start, to));
  return out;
}

int _firstRune(String s, int at) {
  final c = s.codeUnitAt(at);
  if (c >= 0xD800 && c <= 0xDBFF && at + 1 < s.length) {
    final d = s.codeUnitAt(at + 1);
    if (d >= 0xDC00 && d <= 0xDFFF) return 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00);
  }
  return c;
}

/// Estimated words for [tokens] over `[t0, t1)`, each at least 1 µs, the rest shared in proportion
/// to grapheme counts. With less than 1 µs per token, one word covers them all.
List<CueWord> _distribute(List<GraphemeRange> tokens, TimeUs t0, TimeUs t1) {
  final span = t1 - t0;
  if (tokens.isEmpty || span <= 0) return const [];
  final n = tokens.length;
  if (span < n) return [CueWord(GraphemeRange(tokens.first.start, tokens.last.end), t0, t1, estimated: true)];
  var total = 0;
  for (final t in tokens) {
    total += t.length;
  }
  final spare = span - n;
  final out = <CueWord>[];
  var cum = 0;
  var start = t0;
  for (var k = 0; k < n; k++) {
    cum += tokens[k].length;
    final end = k == n - 1 ? t1 : t0 + (k + 1) + (spare * cum) ~/ total;
    out.add(CueWord(tokens[k], start, end, estimated: true));
    start = end;
  }
  return out;
}

/// Estimated word timings for [text] over `[0, duration)`: words split on whitespace (every
/// grapheme its own word in scripts without spaces), times proportional to grapheme counts.
List<CueWord> estimateWordTimings(String text, TimeUs duration) {
  final b = graphemeBounds(text);
  return _distribute(_tokens(text, b, 0, b.length - 1), 0, duration);
}

// ---------------------------------------------------------------------------------------------
// Split and merge.
// ---------------------------------------------------------------------------------------------

/// Splits [cue] at grapheme [k] (clamped to the text) into a left and right part (D-52): spans
/// and marks partitioned and re-based, words partitioned at [k] and at the absolute time [at]
/// (the right part's words are relative to [at]). A word that crosses [k] is cut in two in
/// proportion to its graphemes (both halves estimated); word times are clamped to their half,
/// and words left with no time are dropped. With [trim], whitespace at the cut is dropped.
(RichCuePart, RichCuePart) splitRich(SubtitleCue cue, int k, TimeUs at, {bool trim = false}) {
  final text = cue.text;
  final b = graphemeBounds(text);
  final n = b.length - 1;
  final cut = k.clamp(0, n);
  var lEnd = cut, rStart = cut;
  if (trim) {
    while (lEnd > 0 && _isSpace(text, b, lEnd - 1)) {
      lEnd--;
    }
    while (rStart < n && _isSpace(text, b, rStart)) {
      rStart++;
    }
  }
  final rel = at - cue.start;
  final lw = <CueWord>[], rw = <CueWord>[];
  for (final w in cue.words) {
    final r = w.range;
    final inLeft = math.min(r.end, lEnd) - r.start; // graphemes in the left half
    final inRight = r.end - math.max(r.start, rStart);
    if (inLeft > 0 && inRight > 0) {
      final mid = w.start + (w.duration * inLeft) ~/ (inLeft + inRight);
      lw.add(CueWord(GraphemeRange(r.start, lEnd), w.start, mid, estimated: true));
      rw.add(CueWord(GraphemeRange(rStart, r.end), mid, w.end, estimated: true));
    } else if (inLeft > 0) {
      lw.add(inLeft == r.length ? w : w.copyWith(range: GraphemeRange(r.start, lEnd)));
    } else if (inRight > 0) {
      rw.add(inRight == r.length ? w : w.copyWith(range: GraphemeRange(math.max(r.start, rStart), r.end)));
    }
  }
  final leftWords = <CueWord>[
    for (final w in lw)
      if (w.start < math.min(w.end, rel)) w.end <= rel ? w : CueWord(w.range, w.start, rel, estimated: true),
  ];
  final rightWords = <CueWord>[
    for (final w in rw)
      if (math.max(w.start - rel, 0) < w.end - rel)
        CueWord(GraphemeRange(w.range.start - rStart, w.range.end - rStart), math.max(w.start - rel, 0), w.end - rel,
            estimated: w.estimated || w.start < rel),
  ];
  final left = RichCuePart(
    text.substring(0, b[lEnd]),
    spans: _clipSpans(cue.spans, 0, lEnd),
    emojiMarks: _clipRanges(cue.emojiMarks, 0, lEnd),
    words: leftWords,
  );
  final right = RichCuePart(
    text.substring(b[rStart]),
    spans: _clipSpans(cue.spans, rStart, n),
    emojiMarks: _clipRanges(cue.emojiMarks, rStart, n),
    words: rightWords,
  );
  return (left, right);
}

/// Joins [a], [sep] and [b] (D-52): [b]'s spans and marks move by the grapheme length of
/// `a.text + sep`, its word times by `b.start − a.start`; [sep] is unstyled. Ranges are clamped to
/// the joined text (segmentation can join clusters across the seam).
RichCuePart mergeRich(SubtitleCue a, String sep, SubtitleCue b) {
  final text = a.text + sep + b.text;
  final na = graphemeBounds(a.text).length - 1;
  final off = na + graphemeBounds(sep).length - 1;
  final total = graphemeBounds(text).length - 1;
  final dt = b.start - a.start;
  GraphemeRange shift(GraphemeRange r) => GraphemeRange(math.min(r.start + off, total), math.min(r.end + off, total));
  final spans = normalizeCueSpans([
    ..._clipSpans(a.spans, 0, math.min(na, total)),
    for (final s in b.spans) CueSpan(shift(s.range), s.style),
  ]);
  final marks = [
    ..._clipRanges(a.emojiMarks, 0, math.min(na, total)),
    for (final r in b.emojiMarks)
      if (!shift(r).isEmpty) shift(r),
  ];
  final words = [
    for (final w in a.words)
      if (w.range.end <= total) w,
    for (final w in b.words)
      if (!shift(w.range).isEmpty) CueWord(shift(w.range), w.start + dt, w.end + dt, estimated: w.estimated),
  ];
  return RichCuePart(text, spans: spans, emojiMarks: marks, words: words);
}

// ---------------------------------------------------------------------------------------------
// Markup.
// ---------------------------------------------------------------------------------------------

final RegExp _simpleTag = RegExp(r'<(/?)([biuBIU])\s*>');
final RegExp _fontOpen = RegExp(r'<font(\s[^<>]*)?>', caseSensitive: false);
final RegExp _fontClose = RegExp(r'</font\s*>', caseSensitive: false);
final RegExp _colorAttr = RegExp(r'''color\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''', caseSensitive: false);
final RegExp _entity = RegExp(r'&(?:#(\d{1,7})|#[xX]([0-9a-fA-F]{1,6})|([a-zA-Z]+));');

const Map<String, String> _namedEntities = {
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
  'lrm': '‎',
  'rlm': '‏',
};

const Map<String, int> _namedColors = {
  'white': 0xFFFFFFFF,
  'black': 0xFF000000,
  'red': 0xFFFF0000,
  'lime': 0xFF00FF00,
  'green': 0xFF008000,
  'blue': 0xFF0000FF,
  'yellow': 0xFFFFFF00,
  'cyan': 0xFF00FFFF,
  'aqua': 0xFF00FFFF,
  'magenta': 0xFFFF00FF,
  'fuchsia': 0xFFFF00FF,
  'gray': 0xFF808080,
  'grey': 0xFF808080,
  'silver': 0xFFC0C0C0,
  'orange': 0xFFFFA500,
  'purple': 0xFF800080,
  'maroon': 0xFF800000,
  'navy': 0xFF000080,
  'olive': 0xFF808000,
  'teal': 0xFF008080,
};

/// ARGB of a markup colour: `#RGB`, `#RRGGBB`, `#RRGGBBAA` (the `#` optional) or a CSS colour
/// name; null when unreadable.
int? parseMarkupColor(String raw) {
  final s = raw.trim().toLowerCase();
  final named = _namedColors[s];
  if (named != null) return named;
  final hex = s.startsWith('#') ? s.substring(1) : s;
  if (!RegExp(r'^[0-9a-f]+$').hasMatch(hex)) return null;
  switch (hex.length) {
    case 3:
      final r = int.parse(hex[0] * 2, radix: 16),
          g = int.parse(hex[1] * 2, radix: 16),
          b = int.parse(hex[2] * 2, radix: 16);
      return 0xFF000000 | (r << 16) | (g << 8) | b;
    case 6:
      return 0xFF000000 | int.parse(hex, radix: 16);
    case 8:
      final v = int.parse(hex, radix: 16);
      return ((v & 0xFF) << 24) | (v >> 8);
  }
  return null;
}

/// Plain text and spans from markup (D-54 import): `<b> <i> <u>` (any case, nesting allowed) and
/// `<font color=…>`; other tags stay literal text, unmatched closing tags are dropped and unclosed
/// tags run to the end. With [decodeEntities], `&lt; &gt; &amp; &quot; &apos; &nbsp; &lrm; &rlm;`
/// and numeric references are decoded in the text.
RichCuePart fromMarkup(String markup, {bool decodeEntities = true}) {
  final plain = StringBuffer();
  var bold = 0, italic = 0, underline = 0;
  final colors = <int?>[];
  final runs = <(int, int, CueStyleOverride)>[]; // UTF-16 [start, end) of plain, style
  var runStart = 0;
  CueStyleOverride current() {
    int? color;
    for (var k = colors.length - 1; k >= 0; k--) {
      if (colors[k] != null) {
        color = colors[k];
        break;
      }
    }
    return CueStyleOverride(
      bold: bold > 0 ? true : null,
      italic: italic > 0 ? true : null,
      underline: underline > 0 ? true : null,
      color: color,
    );
  }

  void flush() {
    final end = plain.length;
    if (end > runStart) {
      final st = current();
      if (st.isNotEmpty) runs.add((runStart, end, st));
    }
    runStart = end;
  }

  var i = 0;
  final n = markup.length;
  while (i < n) {
    final ch = markup.codeUnitAt(i);
    if (ch == 0x3C /* < */) {
      final m = _simpleTag.matchAsPrefix(markup, i);
      if (m != null) {
        flush();
        final closing = m[1] == '/';
        int step(int v) => closing ? (v > 0 ? v - 1 : 0) : v + 1;
        switch (m[2]!.toLowerCase()) {
          case 'b':
            bold = step(bold);
          case 'i':
            italic = step(italic);
          default:
            underline = step(underline);
        }
        i = m.end;
        continue;
      }
      final fo = _fontOpen.matchAsPrefix(markup, i);
      if (fo != null) {
        flush();
        final attrs = fo[1] ?? '';
        final cm = _colorAttr.firstMatch(attrs);
        colors.add(cm == null ? null : parseMarkupColor(cm[1] ?? cm[2] ?? cm[3] ?? ''));
        i = fo.end;
        continue;
      }
      final fc = _fontClose.matchAsPrefix(markup, i);
      if (fc != null) {
        flush();
        if (colors.isNotEmpty) colors.removeLast();
        i = fc.end;
        continue;
      }
    } else if (ch == 0x26 /* & */ && decodeEntities) {
      final m = _entity.matchAsPrefix(markup, i);
      if (m != null) {
        final dec = m[1] != null
            ? int.tryParse(m[1]!)
            : m[2] != null
                ? int.tryParse(m[2]!, radix: 16)
                : null;
        final named = m[3] != null ? _namedEntities[m[3]!.toLowerCase()] : null;
        if (named != null) {
          plain.write(named);
          i = m.end;
          continue;
        }
        if (dec != null && dec > 0 && dec <= 0x10FFFF && (dec < 0xD800 || dec > 0xDFFF)) {
          plain.writeCharCode(dec);
          i = m.end;
          continue;
        }
      }
    }
    plain.writeCharCode(ch);
    i++;
  }
  flush();
  final text = plain.toString();
  if (runs.isEmpty) return RichCuePart(text);
  final b = graphemeBounds(text);
  // UTF-16 offset → grapheme index: floor for starts, ceil for ends.
  int floorG(int off) {
    var lo = 0, hi = b.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (b[mid] <= off) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  int ceilG(int off) {
    final f = floorG(off);
    return b[f] == off ? f : f + 1;
  }

  return RichCuePart(text,
      spans: normalizeCueSpans([for (final (s, e, st) in runs) CueSpan(GraphemeRange(floorG(s), ceilG(e)), st)]));
}

/// The `<c.dvN>` colour classes of a WebVTT file (D-54) and their `STYLE` block. One instance is
/// shared by every cue of a file passed to [toMarkup].
final class VttStyleClasses {
  final Map<(int?, int?), String> _byStyle = {};

  /// The class for text [color] and [background] (ARGB), created on first use (`dv0`, `dv1`, …).
  String classFor({int? color, int? background}) =>
      _byStyle.putIfAbsent((color, background), () => 'dv${_byStyle.length}');

  /// Whether no class was created.
  bool get isEmpty => _byStyle.isEmpty;

  /// The `STYLE` block declaring every class, or '' when none was created.
  String get styleBlock {
    if (_byStyle.isEmpty) return '';
    final out = StringBuffer('STYLE\n');
    for (final MapEntry(key: (color, background), value: name) in _byStyle.entries) {
      out.write('::cue(.$name) {');
      if (color != null) out.write(' color: ${_cssColor(color)};');
      if (background != null) out.write(' background-color: ${_cssColor(background)};');
      out.write(' }\n');
    }
    return out.toString();
  }
}

String _hex2(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();

/// `#RRGGBB` of an ARGB colour (alpha dropped).
String _rgbHex(int argb) => '#${_hex2((argb >> 16) & 0xFF)}${_hex2((argb >> 8) & 0xFF)}${_hex2(argb & 0xFF)}';

String _cssColor(int argb) {
  final a = (argb >> 24) & 0xFF;
  if (a == 0xFF) return _rgbHex(argb);
  final alpha = (a / 255).toStringAsFixed(3).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  return 'rgba(${(argb >> 16) & 0xFF},${(argb >> 8) & 0xFF},${argb & 0xFF},$alpha)';
}

/// [plain] with [spans] written as markup of [dialect] (D-54): bold, italic and underline as
/// `<b> <i> <u>` (v1: `<b> <i>` only), the colour as `<font color="#RRGGBB">` (SRT) or a
/// `<c.dvN>` class of [vttClasses] carrying colour and highlight (VTT; dropped without
/// [vttClasses]). Other style fields are dropped. Tags nest properly; SRT escapes literal `<` and
/// `&`, VTT also `>`, v1 escapes nothing.
String toMarkup(String plain, List<CueSpan> spans, MarkupDialect dialect, {VttStyleClasses? vttClasses}) {
  final b = graphemeBounds(plain);
  final n = b.length - 1;
  final out = StringBuffer();
  final stack = <String>[]; // open tag keys
  void writeText(int from, int to) {
    final s = plain.substring(b[from], b[to]);
    if (dialect == MarkupDialect.v1) {
      out.write(s);
      return;
    }
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x3C) {
        out.write('&lt;');
      } else if (c == 0x26) {
        out.write('&amp;');
      } else if (c == 0x3E && dialect == MarkupDialect.vtt) {
        out.write('&gt;');
      } else {
        out.writeCharCode(c);
      }
    }
  }

  List<String> tagsOf(CueStyleOverride? st) {
    if (st == null) return const [];
    final t = <String>[
      if (st.bold == true) 'b',
      if (st.italic == true) 'i',
      if (st.underline == true && dialect != MarkupDialect.v1) 'u',
    ];
    if (dialect == MarkupDialect.srt && st.color != null) t.add('font:${_rgbHex(st.color!)}');
    if (dialect == MarkupDialect.vtt && vttClasses != null) {
      final hl = st.highlight.valueOrNull;
      if (st.color != null || hl != null) t.add('c:${vttClasses.classFor(color: st.color, background: hl)}');
    }
    return t;
  }

  String open(String key) => key.startsWith('font:')
      ? '<font color="${key.substring(5)}">'
      : key.startsWith('c:')
          ? '<c.${key.substring(2)}>'
          : '<$key>';
  String close(String key) => key.startsWith('font:') ? '</font>' : (key.startsWith('c:') ? '</c>' : '</$key>');

  void moveTo(List<String> want) {
    var common = 0;
    while (common < stack.length && common < want.length && stack[common] == want[common]) {
      common++;
    }
    while (stack.length > common) {
      out.write(close(stack.removeLast()));
    }
    for (var k = common; k < want.length; k++) {
      stack.add(want[k]);
      out.write(open(want[k]));
    }
  }

  var pos = 0;
  for (final s in normalizeCueSpans(spans)) {
    final a = math.min(s.range.start, n), e = math.min(s.range.end, n);
    if (a >= e) continue;
    if (pos < a) {
      moveTo(const []);
      writeText(pos, a);
    }
    moveTo(tagsOf(s.style));
    writeText(a, e);
    pos = e;
  }
  moveTo(const []);
  if (pos < n) writeText(pos, n);
  return out.toString();
}

// ---------------------------------------------------------------------------------------------
// Emoji removal.
// ---------------------------------------------------------------------------------------------

/// [text] without emoji (D-55): only the graphemes of [marks] (AI-added) when [onlyAiMarked],
/// else every emoji grapheme ([isEmojiGrapheme]) and every marked grapheme. Spaces left doubled,
/// at a line edge or at the text edge by a removal are dropped, and the result is trimmed. Spans,
/// remaining marks and [words] are remapped as by [remapForEdit] ([duration] as there). The text
/// may come back empty; the caller deletes such a cue (I8).
RichCuePart stripEmojis(
  String text,
  List<CueSpan> spans,
  List<GraphemeRange> marks, {
  bool onlyAiMarked = false,
  List<CueWord> words = const [],
  TimeUs? duration,
}) {
  final b = graphemeBounds(text);
  final n = b.length - 1;
  final remove = List<bool>.filled(n, false);
  var any = false;
  for (final r in marks) {
    for (var i = math.max(0, r.start); i < math.min(r.end, n); i++) {
      remove[i] = true;
      any = true;
    }
  }
  if (!onlyAiMarked) {
    for (final r in emojiRangesOf(text)) {
      if (r.start < n) {
        remove[r.start] = true;
        any = true;
      }
    }
  }
  if (!any) return RichCuePart(text, spans: spans, emojiMarks: marks, words: words);
  final keep = [for (final r in remove) !r];
  var lastKept = -1;
  var removedSince = false;
  for (var i = 0; i < n; i++) {
    if (remove[i]) {
      removedSince = true;
      continue;
    }
    if (_isHSpace(text, b, i)) {
      if (removedSince && (lastKept < 0 || _isNewline(text, b, lastKept) || _isHSpace(text, b, lastKept))) {
        keep[i] = false;
        continue;
      }
    } else if (_isNewline(text, b, i)) {
      if (removedSince && lastKept >= 0 && _isHSpace(text, b, lastKept)) keep[lastKept] = false;
    }
    removedSince = false;
    lastKept = i;
  }
  if (removedSince && lastKept >= 0 && _isHSpace(text, b, lastKept)) keep[lastKept] = false;
  // Trim the whole text.
  for (var i = 0; i < n && (!keep[i] || _isSpace(text, b, i)); i++) {
    keep[i] = false;
  }
  for (var i = n - 1; i >= 0 && (!keep[i] || _isSpace(text, b, i)); i--) {
    keep[i] = false;
  }
  final out = StringBuffer();
  final oldToNew = Int32List(n);
  final kept = <int>[];
  for (var i = 0; i < n; i++) {
    if (keep[i]) {
      oldToNew[i] = kept.length;
      kept.add(i);
      out.write(text.substring(b[i], b[i + 1]));
    } else {
      oldToNew[i] = -1;
    }
  }
  final newText = out.toString();
  final nb = graphemeBounds(newText);
  if (nb.length - 1 != kept.length) {
    // Removing a grapheme joined its neighbours into one cluster: fall back to a diff.
    final r = remapForEdit(text, newText, spans, const [], words, duration: duration);
    return RichCuePart(newText, spans: r.spans, words: r.words);
  }
  // Every marked grapheme was removed, so no mark remains.
  final r = _remapAligned(oldToNew, Int32List.fromList(kept), newText, nb, spans, const [], words, duration);
  return RichCuePart(newText, spans: r.spans, words: r.words);
}

bool _listEq<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
