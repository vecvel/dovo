// OWNER: AIS-17
//
// The text controller of the rich cue editor (AI_STUDIO_PLAN §4.3 U11, §4.1 display rules, D-52).
//
// * `RichCueController` is a `TextEditingController` over a cue's plain text that paints the cue's
//   span runs with `buildTextSpan`. The spans belong to the text last committed to the model
//   ([RichCueController.base]); while the user types they are carried onto the current text with the
//   same grapheme diff the model uses (`remapForEdit`, AIS-03), so styling shows correctly before
//   the model answers and survives edits.
// * The composing region (an IME's uncommitted text, e.g. pinyin before a CJK character is chosen)
//   is drawn unstyled with the platform's composing underline, and nothing is committed while it is
//   open: spans are remapped against the text without the composing region, so composing never
//   disturbs them.
// * [RichCueController.pendingCommit] is the text to send as one coalesced `SetCueText` (the
//   editor sends it; the session joins typing within its window into one history entry).
// * The selection and the cursor are exposed as grapheme indices ([graphemeSelection],
//   [graphemeCursor]), the unit of spans, splits and the AI's ranges.
//
// Display rules (§4.1): user colours never colour the text (contrast on the dark UI); a colour shows
// as a 3 px underline bar in that colour. A highlight shows as a tinted chip whose text colour is
// `DanaviewColors.foregroundOn(highlight)`. Bold, italic, underline and strike show as themselves.
// Fonts and sizes don't change the transcript's text; they show as small badges ("Bebas · 120%",
// [cueStyleBadges]). The preview shows the true look.

import 'package:flutter/widgets.dart';
import 'package:danaview_editor_core/eval.dart' show remapForEdit;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/transcript_strings.dart';

// -------------------------------------------------------------------------------------------------
// Graphemes
// -------------------------------------------------------------------------------------------------

/// The UTF-16 offsets of the grapheme boundaries of [text]: `[0, …, text.length]` (one more entry
/// than graphemes).
List<int> graphemeBounds(String text) {
  final out = <int>[0];
  var o = 0;
  for (final g in text.characters) {
    o += g.length;
    out.add(o);
  }
  return out;
}

/// The grapheme index of the UTF-16 [offset] in [bounds] (an offset inside a grapheme rounds down
/// to that grapheme's start).
int graphemeIndexOf(List<int> bounds, int offset) {
  if (offset <= 0) return 0;
  final last = bounds.length - 1;
  if (offset >= bounds[last]) return last;
  var lo = 0;
  var hi = last;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (bounds[mid] <= offset) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

// -------------------------------------------------------------------------------------------------
// Display rules
// -------------------------------------------------------------------------------------------------

/// The thickness of a colour's underline bar, relative to the font's underline (about 1 px): 3 px.
const double colourBarThickness = 3;

/// [argb] made opaque (user colours are ARGB; the transcript shows them at full strength).
Color _opaque(int argb) => Color(argb | 0xFF000000);

/// [base] with the transcript look of [style] (§4.1; fonts and sizes are badges, not styles).
TextStyle cueDisplayStyle(CueStyleOverride style, TextStyle base) {
  final decorations = <TextDecoration>[
    if (style.underline == true || style.color != null) TextDecoration.underline,
    if (style.strike == true) TextDecoration.lineThrough,
  ];
  final highlight = style.highlight.hasValue ? _opaque(style.highlight.value) : null;
  return base.copyWith(
    fontWeight: style.bold == null ? null : (style.bold! ? FontWeight.w700 : FontWeight.w400),
    fontStyle: style.italic == null ? null : (style.italic! ? FontStyle.italic : FontStyle.normal),
    decoration: decorations.isEmpty ? null : TextDecoration.combine(decorations),
    decorationColor: style.color != null ? _opaque(style.color!) : null,
    decorationThickness: style.color != null ? colourBarThickness : null,
    color: highlight == null ? null : DanaviewColors.foregroundOn(highlight),
    backgroundColor: highlight,
  );
}

/// The font and size badges of [cue] ("Bebas · 120%"): the cue override's first, then each distinct
/// one of its spans, in text order.
List<String> cueStyleBadges(SubtitleCue cue) {
  final out = <String>[];
  void add(CueStyleOverride? s) {
    if (s == null || (s.fontFamily == null && s.sizeScale == null)) return;
    final badge = TranscriptStrings.styleBadge(s.fontFamily, s.sizeScale);
    if (!out.contains(badge)) out.add(badge);
  }

  add(cue.styleOverride);
  for (final span in cue.spans) {
    add(span.style);
  }
  return out;
}

/// A styled UTF-16 range for [buildCueDisplaySpan].
typedef _Run = ({int start, int end, CueStyleOverride style});

/// The transcript rendering of [text] with [spans] (grapheme ranges over [text]) on [base]:
/// [marks] (UTF-16 ranges, e.g. find matches) get a neutral tint; [plain] (a UTF-16 range of
/// [text], the composing region) is drawn unstyled and underlined, and [spans] are then over [text]
/// without that region (see [RichCueController]).
TextSpan buildCueDisplaySpan({
  required String text,
  required List<CueSpan> spans,
  required TextStyle base,
  List<TextRange> marks = const [],
  TextRange? plain,
}) {
  if (text.isEmpty) return TextSpan(text: '', style: base);
  final runs = _runs(text, spans, plain);
  return _assemble(text, runs, base, marks, plain);
}

List<_Run> _runs(String text, List<CueSpan> spans, TextRange? plain) {
  if (spans.isEmpty) return const [];
  final hasPlain = plain != null && plain.isValid && !plain.isCollapsed;
  if (!hasPlain) {
    final b = graphemeBounds(text);
    final n = b.length - 1;
    return [
      for (final s in spans)
        if (s.range.start < n && s.range.end > s.range.start)
          (start: b[s.range.start], end: b[s.range.end.clamp(0, n)], style: s.style),
    ];
  }
  // Spans are over the text without the plain (composing) region; map them around it.
  final committed = text.substring(0, plain.start) + text.substring(plain.end);
  final b = graphemeBounds(committed);
  final n = b.length - 1;
  final shift = plain.end - plain.start;
  int place(int o, {required bool isEnd}) => (isEnd ? o <= plain.start : o < plain.start) ? o : o + shift;
  final out = <_Run>[];
  for (final s in spans) {
    if (s.range.start >= n || s.range.end <= s.range.start) continue;
    final a = b[s.range.start];
    final z = b[s.range.end.clamp(0, n)];
    if (a < plain.start && z > plain.start) {
      out
        ..add((start: a, end: plain.start, style: s.style))
        ..add((start: plain.end, end: z + shift, style: s.style));
    } else {
      out.add((start: place(a, isEnd: false), end: place(z, isEnd: true), style: s.style));
    }
  }
  return out;
}

TextSpan _assemble(String text, List<_Run> runs, TextStyle base, List<TextRange> marks, TextRange? plain) {
  final cuts = <int>{0, text.length};
  for (final r in runs) {
    cuts
      ..add(r.start)
      ..add(r.end);
  }
  for (final m in marks) {
    if (!m.isValid) continue;
    cuts
      ..add(m.start.clamp(0, text.length))
      ..add(m.end.clamp(0, text.length));
  }
  final hasPlain = plain != null && plain.isValid && !plain.isCollapsed;
  if (hasPlain) {
    cuts
      ..add(plain.start)
      ..add(plain.end);
  }
  if (cuts.length == 2 && runs.isEmpty) return TextSpan(text: text, style: base);
  final points = cuts.toList()..sort();
  final children = <TextSpan>[];
  for (var i = 0; i + 1 < points.length; i++) {
    final a = points[i];
    final z = points[i + 1];
    if (z <= a) continue;
    TextStyle style;
    if (hasPlain && a >= plain.start && z <= plain.end) {
      style = base.copyWith(decoration: TextDecoration.underline, decorationColor: DanaviewColors.textSecondary);
    } else {
      style = base;
      for (final r in runs) {
        if (r.start <= a && r.end >= z) {
          style = cueDisplayStyle(r.style, base);
          break;
        }
      }
      if (marks.any((m) => m.isValid && m.start <= a && m.end >= z) && style.backgroundColor == null) {
        style = style.copyWith(backgroundColor: DanaviewColors.highlightStrong);
      }
    }
    children.add(TextSpan(text: text.substring(a, z), style: style));
  }
  return TextSpan(style: base, children: children);
}

// -------------------------------------------------------------------------------------------------
// Controller
// -------------------------------------------------------------------------------------------------

/// The text controller of the rich cue editor (see the file header).
class RichCueController extends TextEditingController {
  /// A controller showing [cue] (or nothing).
  RichCueController({SubtitleCue? cue}) : super(text: cue?.text ?? '') {
    if (cue != null) _setBase(cue);
    _lastCommitted = text;
  }

  String _baseText = '';
  List<CueSpan> _baseSpans = const [];
  List<GraphemeRange> _baseMarks = const [];
  late String _lastCommitted;

  /// Find matches (UTF-16 ranges of [text]) drawn with a neutral tint.
  List<TextRange> _marks = const [];

  String? _remapText;
  List<CueSpan> _remapSpans = const [];

  /// The text the spans belong to (the text the model has).
  String get base => _baseText;

  /// The text last sent to the model (or loaded from it).
  String get lastCommitted => _lastCommitted;

  /// Whether an input method is composing (its region is open and not empty).
  bool get isComposing => value.composing.isValid && !value.composing.isCollapsed;

  /// The current text without the composing region (what a commit would send).
  String get committedText {
    if (!isComposing) return text;
    final c = value.composing;
    return text.substring(0, c.start) + text.substring(c.end);
  }

  /// The spans over [committedText] (the model's spans remapped across the typing since the last
  /// commit).
  List<CueSpan> get spans {
    final t = committedText;
    if (t == _baseText) return _baseSpans;
    if (_remapText != t) {
      _remapText = t;
      _remapSpans = remapForEdit(_baseText, t, _baseSpans, _baseMarks, const <CueWord>[]).spans;
    }
    return _remapSpans;
  }

  /// The text to commit with `SetCueText`, or null: nothing changed, an input method is composing,
  /// or the text is blank (a caption needs text).
  String? get pendingCommit {
    if (isComposing) return null;
    final t = text;
    if (t == _lastCommitted || t.trim().isEmpty) return null;
    return t;
  }

  /// Records that [committed] was sent to the model.
  void markCommitted(String committed) => _lastCommitted = committed;

  /// Shows [cue]: its text replaces the field's (the cursor goes to [cursor], a UTF-16 offset, or
  /// the end).
  void load(SubtitleCue cue, {int? cursor}) {
    _setBase(cue);
    _lastCommitted = cue.text;
    final at = (cursor ?? cue.text.length).clamp(0, cue.text.length);
    value = TextEditingValue(text: cue.text, selection: TextSelection.collapsed(offset: at));
  }

  /// Takes the model's version of [cue] after a commit of the same text: its spans become the base,
  /// and the field (text, selection, composing) is left alone.
  void adopt(SubtitleCue cue) {
    if (cue.text == _baseText && identical(cue.spans, _baseSpans) && identical(cue.emojiMarks, _baseMarks)) return;
    _setBase(cue);
    notifyListeners();
  }

  void _setBase(SubtitleCue cue) {
    _baseText = cue.text;
    _baseSpans = cue.spans;
    _baseMarks = cue.emojiMarks;
    _remapText = null;
  }

  /// Sets the tinted find matches.
  set marks(List<TextRange> value) {
    _marks = value;
    notifyListeners();
  }

  /// The grapheme range of the selection over [text] (collapsed at the cursor), or null when there
  /// is no valid selection.
  GraphemeRange? get graphemeSelection {
    final s = selection;
    if (!s.isValid) return null;
    final b = graphemeBounds(text);
    final a = graphemeIndexOf(b, s.start);
    final z = graphemeIndexOf(b, s.end);
    return GraphemeRange(a, z < a ? a : z);
  }

  /// The grapheme index of a collapsed cursor, or null (no selection, or a range).
  int? get graphemeCursor {
    final s = selection;
    if (!s.isValid || !s.isCollapsed) return null;
    return graphemeIndexOf(graphemeBounds(text), s.baseOffset);
  }

  /// The number of graphemes of [text].
  int get graphemeCount => text.characters.length;

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final base = style ?? const TextStyle();
    final composing = withComposing && isComposing ? value.composing : null;
    return buildCueDisplaySpan(text: text, spans: spans, base: base, marks: _marks, plain: composing);
  }
}
