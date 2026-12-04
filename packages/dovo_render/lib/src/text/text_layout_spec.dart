// OWNER: CORE-07
// EXTENDED: AIS-12 (layout spec v2: rich runs, direction and script hints, karaoke variant)
//
// Renderer-neutral text layout input (domain.md §8, §12.5, ARCH §6.6, D-05): everything the
// Flutter `TextLayoutEngine` (API-04) needs to lay out a text block, resolved to canvas px. Layout
// itself is Flutter's; this file only says *what* to lay out. The canonical JSON
// ([TextLayoutSpec.toJson]) is part of the export sprite cache key (`SpriteRequest.layoutSpec`).
// The video editor builds specs from its text items and cues (`textLayoutSpecOf`, `cueLayoutSpecOf`).
//
// Units: text sizes are points at a 1,080 px canvas short side, so
// `px = pt · min(W, H) / 1080` ([TextLayoutSpec.scale]); letter spacing is em/100.

import 'package:characters/characters.dart';
import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../geometry/geometry.dart';

/// Horizontal alignment of text lines.
enum TextAlignH {
  /// Left-aligned (start in LTR).
  left,

  /// Centred.
  center,

  /// Right-aligned.
  right,
}


/// A tri-state style field: inherit the lower layer's value, switch the feature off, or use a
/// value (D-52: highlight, outline and shadow of a [CueStyleOverride]).
@immutable
final class Opt<T extends Object> {
  /// Inherit the value of the layer below (the default).
  const Opt.inherit()
      : _state = 0,
        _value = null;

  /// Switch the feature off at this layer.
  const Opt.off()
      : _state = 1,
        _value = null;

  /// Use [value] at this layer.
  const Opt.value(T value)
      : _state = 2,
        _value = value;

  final int _state;
  final T? _value;

  /// Whether this layer inherits.
  bool get isInherit => _state == 0;

  /// Whether this layer switches the feature off.
  bool get isOff => _state == 1;

  /// Whether this layer sets a value.
  bool get hasValue => _state == 2;

  /// The value, or null when inheriting or off.
  T? get valueOrNull => _value;

  /// The value; throws when there is none.
  T get value {
    final v = _value;
    if (v == null) throw StateError('Opt has no value');
    return v;
  }

  /// [other] when it does not inherit, else this (the later layer wins).
  Opt<T> overriddenBy(Opt<T> other) => other.isInherit ? this : other;

  @override
  bool operator ==(Object other) => other is Opt<T> && other._state == _state && other._value == _value;

  @override
  int get hashCode => Object.hash(_state, _value);

  @override
  String toString() => switch (_state) { 0 => 'inherit', 1 => 'off', _ => 'value($_value)' };
}

// ---------------------------------------------------------------------------------------------
// Ranges, spans and overrides.
// ---------------------------------------------------------------------------------------------


/// v1's line height multiplier of subtitle cues (the default of `SubtitleStyle.lineHeight`).
const double cueLineHeight = 1.2;

/// Writing direction of a laid-out block. Specs carry [auto]: the paragraph direction is that of
/// the first strong character (ai.md §10.4), see [resolveTextDirection].
enum TextDirectionHint {
  /// Decided by the first strong character.
  auto,

  /// Left to right.
  ltr,

  /// Right to left.
  rtl,
}

/// Script hint of a [TextRun] (D-56): what the layout engine must know about the run's script.
/// Only set when it matters (letter spacing is non-zero), so plain cues keep v1's JSON.
enum TextScriptHint {
  /// No special rule.
  none,

  /// A cursive or joining script (Arabic, Syriac, N'Ko, Mongolian, …): letter spacing is forced
  /// to 0 because spacing breaks joining.
  joining,
}

/// A run of text with uniform inline style. Text items have one plain run; subtitle cues have one
/// run per style span (D-52), with style fields relative to the block ([TextLayoutSpec]).
///
/// Field semantics: [bold] and [italic] are added to the block's base weight and style; a null
/// [fontFamily], [fontSizePx] or [color] uses the block's; [underline], [strike] and [highlight]
/// (glyph background) are absolute (the block has none); [stroke] and [shadow] inherit the
/// block's ([Opt.inherit]), switch it off for this run ([Opt.off], JSON `"none"`) or replace it.
@immutable
final class TextRun {
  /// Creates a run.
  const TextRun(
    this.text, {
    this.bold = false,
    this.italic = false,
    this.fontFamily,
    this.fontSizePx,
    this.color,
    this.underline = false,
    this.strike = false,
    this.highlight,
    this.stroke = const Opt.inherit(),
    this.shadow = const Opt.inherit(),
    this.script = TextScriptHint.none,
  });

  /// Decodes [toJson]'s output. Throws [FormatException] on a missing or mistyped field.
  factory TextRun.fromJson(Map<String, Object?> j) {
    Opt<T> opt<T extends Object>(String k, T Function(Map<String, Object?>) f) {
      final v = j[k];
      // Not const: a const Opt cannot carry T, and Opt equality compares the type argument.
      if (v == null) return Opt<T>.inherit();
      if (v == 'none') return Opt<T>.off();
      if (v is Map<String, Object?>) return Opt<T>.value(f(v));
      throw FormatException('TextRun: "$k" must be "none" or an object');
    }

    final script = j['script'];
    return TextRun(
      _req<String>(j, 'text', 'TextRun'),
      bold: _req<bool>(j, 'bold', 'TextRun'),
      italic: _req<bool>(j, 'italic', 'TextRun'),
      fontFamily: _opt<String>(j, 'fontFamily', 'TextRun'),
      fontSizePx: _opt<num>(j, 'fontSizePx', 'TextRun')?.toDouble(),
      color: _opt<int>(j, 'color', 'TextRun'),
      underline: _opt<bool>(j, 'underline', 'TextRun') ?? false,
      strike: _opt<bool>(j, 'strike', 'TextRun') ?? false,
      highlight: _opt<int>(j, 'highlight', 'TextRun'),
      stroke: opt('stroke', TextStrokeSpec.fromJson),
      shadow: opt('shadow', TextShadowSpec.fromJson),
      script: script == null ? TextScriptHint.none : _byName(TextScriptHint.values, script, 'TextRun script'),
    );
  }

  /// The characters of the run (may contain `\n`).
  final String text;

  /// Bold (in addition to the block's base weight).
  final bool bold;

  /// Italic (in addition to the block's base style).
  final bool italic;

  /// Content-font id of the run, or null for the block's.
  final String? fontFamily;

  /// Font size of the run in canvas px, or null for the block's.
  final double? fontSizePx;

  /// ARGB colour of the run, or null for the block's.
  final int? color;

  /// Underlined.
  final bool underline;

  /// Struck through.
  final bool strike;

  /// ARGB glyph background (highlighter pen), or null for none.
  final int? highlight;

  /// Outline of the run: the block's, none, or its own.
  final Opt<TextStrokeSpec> stroke;

  /// Drop shadow of the run: the block's, none, or its own.
  final Opt<TextShadowSpec> shadow;

  /// Script hint (D-56).
  final TextScriptHint script;

  /// Whether the run sets any field beyond v1's `text`, `bold` and `italic`.
  bool get hasRichStyle =>
      fontFamily != null ||
      fontSizePx != null ||
      color != null ||
      underline ||
      strike ||
      highlight != null ||
      !stroke.isInherit ||
      !shadow.isInherit ||
      script != TextScriptHint.none;

  /// Whether [other] has the same style (every field but [text]).
  bool sameStyleAs(TextRun other) =>
      other.bold == bold &&
      other.italic == italic &&
      other.fontFamily == fontFamily &&
      other.fontSizePx == fontSizePx &&
      other.color == color &&
      other.underline == underline &&
      other.strike == strike &&
      other.highlight == highlight &&
      other.stroke == stroke &&
      other.shadow == shadow &&
      other.script == script;

  /// This run with [text] instead of its own.
  TextRun withText(String text) => TextRun(text,
      bold: bold,
      italic: italic,
      fontFamily: fontFamily,
      fontSizePx: fontSizePx,
      color: color,
      underline: underline,
      strike: strike,
      highlight: highlight,
      stroke: stroke,
      shadow: shadow,
      script: script);

  /// Canonical JSON: v1's `text`, `bold`, `italic`, then each 1.2.0 field only when it is not the
  /// default, so plain runs keep v1's JSON (AI_STUDIO_PLAN §3.4).
  Map<String, Object?> toJson() => {
        'text': text,
        'bold': bold,
        'italic': italic,
        if (fontFamily != null) 'fontFamily': fontFamily,
        if (fontSizePx != null) 'fontSizePx': fontSizePx,
        if (color != null) 'color': color,
        if (underline) 'underline': true,
        if (strike) 'strike': true,
        if (highlight != null) 'highlight': highlight,
        if (!stroke.isInherit) 'stroke': stroke.isOff ? 'none' : stroke.value.toJson(),
        if (!shadow.isInherit) 'shadow': shadow.isOff ? 'none' : shadow.value.toJson(),
        if (script != TextScriptHint.none) 'script': script.name,
      };

  @override
  bool operator ==(Object other) => other is TextRun && other.text == text && sameStyleAs(other);

  @override
  int get hashCode =>
      Object.hash(text, bold, italic, fontFamily, fontSizePx, color, underline, strike, highlight, stroke, shadow, script);

  @override
  String toString() => 'TextRun(${text.length} chars, bold: $bold, italic: $italic${hasRichStyle ? ', rich' : ''})';
}

T _req<T>(Map<String, Object?> m, String k, String what) {
  final v = m[k];
  if (v is T) return v;
  throw FormatException('$what: "$k" must be a $T');
}

T? _opt<T extends Object>(Map<String, Object?> m, String k, String what) {
  final v = m[k];
  if (v == null) return null;
  if (v is T) return v;
  throw FormatException('$what: "$k" must be a $T');
}

double _dbl(Map<String, Object?> m, String k, String what) => _req<num>(m, k, what).toDouble();

T _byName<T extends Enum>(List<T> values, Object? name, String what) {
  for (final v in values) {
    if (v.name == name) return v;
  }
  throw FormatException('$what: unknown value "$name"');
}

/// A background box behind the text block, in canvas px.
@immutable
final class TextBoxSpec {
  /// Creates a box.
  const TextBoxSpec({required this.color, required this.opacity, required this.paddingPx, required this.cornerRadiusPx});

  /// ARGB colour.
  final int color;

  /// Box opacity in [0, 1] (multiplies the colour's alpha).
  final double opacity;

  /// Padding around the text block.
  final double paddingPx;

  /// Corner radius.
  final double cornerRadiusPx;

  /// Canonical JSON.
  Map<String, Object?> toJson() =>
      {'color': color, 'opacity': opacity, 'paddingPx': paddingPx, 'cornerRadiusPx': cornerRadiusPx};

  @override
  bool operator ==(Object other) =>
      other is TextBoxSpec &&
      other.color == color &&
      other.opacity == opacity &&
      other.paddingPx == paddingPx &&
      other.cornerRadiusPx == cornerRadiusPx;

  @override
  int get hashCode => Object.hash(color, opacity, paddingPx, cornerRadiusPx);
}

/// A text outline, in canvas px.
@immutable
final class TextStrokeSpec {
  /// Creates an outline.
  const TextStrokeSpec({required this.color, required this.widthPx});

  /// Decodes [toJson]'s output. Throws [FormatException] on a missing or mistyped field.
  factory TextStrokeSpec.fromJson(Map<String, Object?> j) =>
      TextStrokeSpec(color: _req<int>(j, 'color', 'TextStrokeSpec'), widthPx: _dbl(j, 'widthPx', 'TextStrokeSpec'));

  /// ARGB colour.
  final int color;

  /// Outline width.
  final double widthPx;

  /// Canonical JSON.
  Map<String, Object?> toJson() => {'color': color, 'widthPx': widthPx};

  @override
  bool operator ==(Object other) => other is TextStrokeSpec && other.color == color && other.widthPx == widthPx;

  @override
  int get hashCode => Object.hash(color, widthPx);
}

/// A drop shadow, in canvas px; the offset is resolved from the model's distance and angle
/// (90° = straight down).
@immutable
final class TextShadowSpec {
  /// Creates a shadow.
  const TextShadowSpec({required this.color, required this.opacity, required this.blurPx, required this.offset});

  /// Decodes [toJson]'s output. Throws [FormatException] on a missing or mistyped field.
  factory TextShadowSpec.fromJson(Map<String, Object?> j) => TextShadowSpec(
        color: _req<int>(j, 'color', 'TextShadowSpec'),
        opacity: _dbl(j, 'opacity', 'TextShadowSpec'),
        blurPx: _dbl(j, 'blurPx', 'TextShadowSpec'),
        offset: Offset2(_dbl(j, 'dx', 'TextShadowSpec'), _dbl(j, 'dy', 'TextShadowSpec')),
      );

  /// ARGB colour.
  final int color;

  /// Shadow opacity in [0, 1].
  final double opacity;

  /// Blur radius.
  final double blurPx;

  /// Offset of the shadow from the text (y down).
  final Offset2 offset;

  /// Canonical JSON.
  Map<String, Object?> toJson() =>
      {'color': color, 'opacity': opacity, 'blurPx': blurPx, 'dx': offset.dx, 'dy': offset.dy};

  @override
  bool operator ==(Object other) =>
      other is TextShadowSpec &&
      other.color == color &&
      other.opacity == opacity &&
      other.blurPx == blurPx &&
      other.offset == offset;

  @override
  int get hashCode => Object.hash(color, opacity, blurPx, offset);
}

/// What to lay out for one text item or subtitle cue, resolved to canvas px of a canvas of
/// [canvasWidth] × [canvasHeight] (domain.md §12.5).
///
/// Layout is computed on the full text (typewriter reveals never reflow lines). The block is
/// wrapped at [maxWidthPx]; [maxLines] (cues only) limits the line count.
@immutable
final class TextLayoutSpec {
  /// Creates a spec.
  TextLayoutSpec({
    required List<TextRun> runs,
    required this.fontFamily,
    required this.fontSizePx,
    this.bold = false,
    this.italic = false,
    required this.color,
    this.letterSpacingPx = 0,
    this.lineHeight = 1.2,
    this.align = TextAlignH.center,
    required this.maxWidthPx,
    this.maxLines,
    this.box,
    this.stroke,
    this.shadow,
    this.direction = TextDirectionHint.auto,
    required this.scale,
    required this.canvasWidth,
    required this.canvasHeight,
  }) : runs = List.unmodifiable(runs);

  /// Styled runs in order (the plain text is their concatenation).
  final List<TextRun> runs;

  /// Content-font id (D-30); the layout engine falls back to Figtree for unknown ids.
  final String fontFamily;

  /// Font size in canvas px.
  final double fontSizePx;

  /// Base weight is bold.
  final bool bold;

  /// Base style is italic.
  final bool italic;

  /// ARGB text colour.
  final int color;

  /// Extra space between letters in canvas px (`em/100 × fontSizePx`).
  final double letterSpacingPx;

  /// Line height multiplier.
  final double lineHeight;

  /// Line alignment.
  final TextAlignH align;

  /// Wrap width in canvas px.
  final double maxWidthPx;

  /// Maximum number of lines (subtitle cues), or null.
  final int? maxLines;

  /// Optional background box.
  final TextBoxSpec? box;

  /// Optional outline.
  final TextStrokeSpec? stroke;

  /// Optional drop shadow.
  final TextShadowSpec? shadow;

  /// Paragraph direction: the track's override, else [TextDirectionHint.auto], except that a
  /// cue whose speaker prefix would decide `auto` differently from the cue text gets the cue
  /// text's direction ([cueLayoutSpecOf], D-56).
  final TextDirectionHint direction;

  /// Canvas px per point (`min(W, H) / 1080`).
  final double scale;

  /// Canvas width in px.
  final int canvasWidth;

  /// Canvas height in px.
  final int canvasHeight;

  /// The plain text (runs concatenated, markup removed).
  String get text => runs.length == 1 ? runs.first.text : runs.map((r) => r.text).join();

  /// Number of grapheme clusters of [text] (the typewriter's `n`; whitespace and line breaks
  /// count as clusters, `\r\n` as one).
  int get graphemeCount => textGraphemeCount(text);

  /// The direction of the first strong character of [text] (ltr when there is none).
  TextDirectionHint get resolvedDirection => resolveTextDirection(text);

  /// Canonical JSON (fixed key order, colours as ARGB ints): the sprite cache key input.
  Map<String, Object?> toJson() => {
        'runs': [for (final r in runs) r.toJson()],
        'fontFamily': fontFamily,
        'fontSizePx': fontSizePx,
        'bold': bold,
        'italic': italic,
        'color': color,
        'letterSpacingPx': letterSpacingPx,
        'lineHeight': lineHeight,
        'align': align.name,
        'maxWidthPx': maxWidthPx,
        'maxLines': maxLines,
        'box': box?.toJson(),
        'stroke': stroke?.toJson(),
        'shadow': shadow?.toJson(),
        'direction': direction.name,
        'scale': scale,
        'canvasWidth': canvasWidth,
        'canvasHeight': canvasHeight,
      };

  @override
  bool operator ==(Object other) =>
      other is TextLayoutSpec &&
      const ListEquality<TextRun>().equals(other.runs, runs) &&
      other.fontFamily == fontFamily &&
      other.fontSizePx == fontSizePx &&
      other.bold == bold &&
      other.italic == italic &&
      other.color == color &&
      other.letterSpacingPx == letterSpacingPx &&
      other.lineHeight == lineHeight &&
      other.align == align &&
      other.maxWidthPx == maxWidthPx &&
      other.maxLines == maxLines &&
      other.box == box &&
      other.stroke == stroke &&
      other.shadow == shadow &&
      other.direction == direction &&
      other.scale == scale &&
      other.canvasWidth == canvasWidth &&
      other.canvasHeight == canvasHeight;

  @override
  int get hashCode => Object.hash(Object.hashAll(runs), fontFamily, fontSizePx, bold, italic, color, letterSpacingPx,
      lineHeight, align, maxWidthPx, maxLines, box, stroke, shadow, direction, scale, canvasWidth, canvasHeight);
}

/// Number of grapheme clusters (user-perceived characters, `package:characters`) of [text]: what
/// the typewriter animation reveals one at a time (emoji ZWJ sequences, flags and combining marks
/// count once).
int textGraphemeCount(String text) => text.characters.length;

/// The first [count] grapheme clusters of [text] (the typewriter's visible prefix).
String graphemePrefix(String text, int count) => count <= 0 ? '' : text.characters.take(count).toString();

/// The direction of the first strong character of [text] (ai.md §10.4): rtl for Hebrew, Arabic,
/// Syriac, Thaana, N'Ko and the other right-to-left blocks, ltr for any other letter, ltr when no
/// strong character exists.
TextDirectionHint resolveTextDirection(String text) => firstStrongDirection(text) ?? TextDirectionHint.ltr;

/// The direction of the first strong character of [text], or null when it has none.
TextDirectionHint? firstStrongDirection(String text) {
  for (final r in text.runes) {
    if (_isRtl(r)) return TextDirectionHint.rtl;
    if (_isLetter(r)) return TextDirectionHint.ltr;
  }
  return null;
}

final RegExp _letter = RegExp(r'\p{L}', unicode: true);

bool _isLetter(int rune) => _letter.hasMatch(String.fromCharCode(rune));

bool _isRtl(int r) =>
    (r >= 0x0590 && r <= 0x08FF) || // Hebrew, Arabic, Syriac, Thaana, N'Ko, Samaritan, Mandaic, Arabic ext.
    (r >= 0xFB1D && r <= 0xFDFF) || // Hebrew and Arabic presentation forms A
    (r >= 0xFE70 && r <= 0xFEFF) || // Arabic presentation forms B
    (r >= 0x10800 && r <= 0x10FFF) || // historic RTL scripts
    (r >= 0x1E800 && r <= 0x1EFFF); // Adlam, Mende Kikakui, Arabic mathematical

/// Parses the inline markup of a subtitle cue (ARCH §10.1: `<b>…</b>` and `<i>…</i>` only, case
/// insensitive, nesting allowed) into styled runs. Unknown tags are kept as literal text, unmatched
/// closing tags are dropped and unclosed tags run to the end. Adjacent runs of equal style merge.
List<TextRun> parseCueMarkup(String source) {
  final runs = <TextRun>[];
  var bold = 0;
  var italic = 0;
  final buf = StringBuffer();
  void flush() {
    if (buf.isEmpty) return;
    final text = buf.toString();
    buf.clear();
    final b = bold > 0;
    final i = italic > 0;
    if (runs.isNotEmpty && runs.last.bold == b && runs.last.italic == i) {
      runs[runs.length - 1] = TextRun(runs.last.text + text, bold: b, italic: i);
    } else {
      runs.add(TextRun(text, bold: b, italic: i));
    }
  }

  var i = 0;
  while (i < source.length) {
    final ch = source.codeUnitAt(i);
    if (ch == 0x3C /* < */) {
      final m = _tag.matchAsPrefix(source, i);
      if (m != null) {
        final closing = m[1] == '/';
        final isBold = m[2]!.toLowerCase() == 'b';
        flush();
        if (isBold) {
          bold = closing ? (bold > 0 ? bold - 1 : 0) : bold + 1;
        } else {
          italic = closing ? (italic > 0 ? italic - 1 : 0) : italic + 1;
        }
        i = m.end;
        continue;
      }
    }
    buf.writeCharCode(ch);
    i++;
  }
  flush();
  return runs;
}

final RegExp _tag = RegExp(r'<(/?)([bBiI])>');

/// Which layout of a cue to build: the normal sprite or the karaoke highlight sprite (D-68).
enum CueLayoutVariant {
  /// The cue as styled (sprite `<cueId>#c`).
  base,

  /// The same layout painted with the track's karaoke highlight (sprite `<cueId>#k`). Only paint
  /// fields differ from [base], so both have identical metrics.
  karaokeHighlight,
}

/// Whether [rune] belongs to a cursive or joining script whose letters must not be spaced apart
/// (D-56): Arabic (with its supplements, extensions and presentation forms), Syriac, N'Ko,
/// Mandaic, Mongolian, Hanifi Rohingya and Adlam.
bool isJoiningScriptRune(int rune) =>
    (rune >= 0x0600 && rune <= 0x06FF) || // Arabic
    (rune >= 0x0700 && rune <= 0x074F) || // Syriac
    (rune >= 0x0750 && rune <= 0x077F) || // Arabic Supplement
    (rune >= 0x07C0 && rune <= 0x07FF) || // N'Ko
    (rune >= 0x0840 && rune <= 0x085F) || // Mandaic
    (rune >= 0x0860 && rune <= 0x086F) || // Syriac Supplement
    (rune >= 0x0870 && rune <= 0x08FF) || // Arabic Extended-B and -A
    (rune >= 0x1800 && rune <= 0x18AF) || // Mongolian
    (rune >= 0xFB50 && rune <= 0xFDFF) || // Arabic Presentation Forms-A
    (rune >= 0xFE70 && rune <= 0xFEFF) || // Arabic Presentation Forms-B
    (rune >= 0x10D00 && rune <= 0x10D3F) || // Hanifi Rohingya
    (rune >= 0x1E900 && rune <= 0x1E95F); // Adlam

/// [text] split into maximal parts of joining-script and other graphemes (D-56): a grapheme is
/// joining when it has a joining-script rune ([isJoiningScriptRune]); graphemes without a letter
/// (spaces, digits, punctuation) join the part before them (the part after them at the start),
/// so spaces between Arabic words stay in the Arabic part.
List<(String, bool)> splitJoiningScript(String text) {
  final gs = text.characters.toList(growable: false);
  if (gs.isEmpty) return const [];
  final kind = List<bool?>.filled(gs.length, null);
  for (var i = 0; i < gs.length; i++) {
    final runes = gs[i].runes;
    if (runes.any(isJoiningScriptRune)) {
      kind[i] = true;
    } else if (runes.any(_isLetter)) {
      kind[i] = false;
    }
  }
  final first = kind.firstWhere((k) => k != null, orElse: () => false)!;
  final out = <(String, bool)>[];
  final buf = StringBuffer();
  var current = first;
  for (var i = 0; i < gs.length; i++) {
    final k = kind[i] ?? current;
    if (k != current && buf.isNotEmpty) {
      out.add((buf.toString(), current));
      buf.clear();
    }
    current = k;
    buf.write(gs[i]);
  }
  out.add((buf.toString(), current));
  return out;
}


/// Measures laid-out text (implemented in the app with `ui.Paragraph` through API-04's
/// `TextLayoutEngine`, so handles match the rendered pixels).
abstract interface class TextMetricsProvider {
  /// The size in canvas px of [spec] laid out, background box padding included.
  Size2 measure(TextLayoutSpec spec);
}

