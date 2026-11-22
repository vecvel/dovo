// OWNER: CORE-07
// EXTENDED: AIS-12 (layout spec v2: rich runs, effective cue style, placement, karaoke variant)
//
// Renderer-neutral text layout input (domain.md §8, §12.5, ARCH §6.6, D-05): everything the
// Flutter `TextLayoutEngine` (API-04) needs to lay out a text item or a subtitle cue, resolved to
// canvas px. Layout itself is Flutter's (preview overlay, handles and export sprites share it);
// this file only says *what* to lay out. The canonical JSON ([TextLayoutSpec.toJson]) is part of
// the export sprite cache key (`SpriteRequest.layoutSpec`, CORE-29/31).
//
// Units: text sizes in the model are points at a 1,080 px canvas short side, so
// `px = pt · min(W, H) / 1080` ([TextLayoutSpec.scale]); letter spacing is em/100.
//
// Rich cues (AI_STUDIO_PLAN D-52, D-56, D-59, D-68; AIS-12):
//  * [effectiveCueStyle] resolves layers 1–4 of the D-52 table (track style, emotion style,
//    speaker colour, cue override); span overrides (layer 5) and the karaoke highlight (layer 6)
//    are applied per run by [cueLayoutSpecOf].
//  * [cueLayoutSpecOf] builds runs from the cue's spans (schema 2 text is plain: no markup is
//    parsed), adds the speaker prefix run, applies the track's direction override and, for
//    [CueLayoutVariant.karaokeHighlight], the metrics-neutral karaoke patch. The block fields hold
//    the cue-level style; run fields are relative to the block, so a plain cue's JSON is v1's.
//  * [cueAnchorOf] places a cue block (track position or per-cue placement, x, align) inside the
//    0.06 safe margin.

import 'package:characters/characters.dart';
import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../model/cue_rich.dart';
import '../model/items.dart';
import '../model/settings.dart';
import '../model/subtitle.dart';
import '../model/text_style.dart';
import 'geometry.dart';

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
TextDirectionHint resolveTextDirection(String text) => _firstStrongDirection(text) ?? TextDirectionHint.ltr;

/// The direction of the first strong character of [text], or null when it has none.
TextDirectionHint? _firstStrongDirection(String text) {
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

/// The layout spec of [item] on [canvas] (domain.md §8): one run of the item's text, the style
/// resolved to canvas px (`pt · min(W, H)/1080`), the wrap width `style.maxWidth · W`.
TextLayoutSpec textLayoutSpecOf(TextItem item, CanvasSpec canvas) {
  final size = canvas.sizePx;
  final ppp = pxPerPointOf(size);
  final s = item.style;
  final fontPx = s.fontSizePt * ppp;
  return TextLayoutSpec(
    runs: [TextRun(item.text)],
    fontFamily: s.fontFamily,
    fontSizePx: fontPx,
    bold: s.bold,
    italic: s.italic,
    color: s.color,
    letterSpacingPx: s.letterSpacing / 100 * fontPx,
    lineHeight: s.lineHeight,
    align: s.align,
    maxWidthPx: s.maxWidth * size.width,
    box: _box(s.background, ppp),
    stroke: _stroke(s.stroke, ppp),
    shadow: _shadow(s.shadow, ppp),
    scale: ppp,
    canvasWidth: canvas.widthPx,
    canvasHeight: canvas.heightPx,
  );
}

// ---------------------------------------------------------------------------------------------
// Rich cues: effective style (D-52), runs, speaker prefix, karaoke variant (D-68), placement.
// ---------------------------------------------------------------------------------------------

/// Emotion style per label (D-58): layer 2 of the D-52 table. A label without an entry (or with
/// an empty override) adds no style.
typedef EmotionStyleTable = Map<EmotionLabel, CueStyleOverride>;

/// The D-58 emotion styles, applied only when a track has "Emotion styles" on.
const EmotionStyleTable defaultEmotionStyles = {
  EmotionLabel.joy: CueStyleOverride(color: 0xFFFFD54F),
  EmotionLabel.excitement: CueStyleOverride(bold: true, color: 0xFFFFB300),
  EmotionLabel.affection: CueStyleOverride(color: 0xFFF48FB1),
  EmotionLabel.sadness: CueStyleOverride(italic: true, color: 0xFF90CAF9),
  EmotionLabel.anger: CueStyleOverride(bold: true, color: 0xFFEF5350),
  EmotionLabel.fear: CueStyleOverride(italic: true, color: 0xFFB39DDB),
  EmotionLabel.surprise: CueStyleOverride(bold: true, sizeScale: 1.1),
  EmotionLabel.disgust: CueStyleOverride(color: 0xFFAED581),
  EmotionLabel.sarcasm: CueStyleOverride(italic: true),
};

/// Minimum emotion confidence for the emotion style (layer 2 of D-52).
const double emotionStyleMinConfidence = 0.6;

/// Speaker text colours (ARGB), indexed by `Speaker.colorIndex` modulo the length: layer 3 of
/// D-52 when the track's `speakerDisplay` shows colour. Light tints that read on video.
const List<int> speakerPalette = [
  0xFF4FC3F7, // light blue
  0xFFFFB74D, // orange
  0xFF81C784, // green
  0xFFF06292, // pink
  0xFFBA68C8, // purple
  0xFFFFF176, // yellow
  0xFF4DD0E1, // cyan
  0xFFE57373, // red
];

/// The colour of [speaker] from [speakerPalette].
int speakerColorOf(Speaker speaker) => speakerPalette[speaker.colorIndex % speakerPalette.length];

/// Cue-level style of a subtitle cue: layers 1–4 of the D-52 table (track style, emotion style,
/// speaker colour, cue override) resolved per field. Sizes are in points at a 1,080 px short side.
@immutable
final class EffectiveCueStyle {
  /// Creates a resolved style.
  const EffectiveCueStyle({
    required this.track,
    required this.fontFamily,
    required this.sizeScale,
    required this.bold,
    required this.italic,
    required this.underline,
    required this.strike,
    required this.color,
    this.highlight,
    this.outline,
    this.shadow,
  });

  /// The track style (layer 1): block fields (box, wrap width, lines, spacing) come from it.
  final SubtitleStyle track;

  /// Content-font id.
  final String fontFamily;

  /// Size scale (× the track's size).
  final double sizeScale;

  /// Bold.
  final bool bold;

  /// Italic.
  final bool italic;

  /// Underlined.
  final bool underline;

  /// Struck through.
  final bool strike;

  /// ARGB text colour.
  final int color;

  /// ARGB glyph background, or null.
  final int? highlight;

  /// Outline, or null.
  final StrokeStyle? outline;

  /// Drop shadow, or null.
  final ShadowStyle? shadow;

  /// Font size in points (`track.fontSizePt × sizeScale`).
  double get fontSizePt => track.fontSizePt * sizeScale;

  /// This style with [o]'s set fields applied (a later D-52 layer).
  EffectiveCueStyle apply(CueStyleOverride o) {
    if (o.isEmpty) return this;
    return EffectiveCueStyle(
      track: track,
      fontFamily: o.fontFamily ?? fontFamily,
      sizeScale: o.sizeScale ?? sizeScale,
      bold: o.bold ?? bold,
      italic: o.italic ?? italic,
      underline: o.underline ?? underline,
      strike: o.strike ?? strike,
      color: o.color ?? color,
      highlight: _optApply(o.highlight, highlight),
      outline: _optApply(o.outline, outline),
      shadow: _optApply(o.shadow, shadow),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is EffectiveCueStyle &&
      other.track == track &&
      other.fontFamily == fontFamily &&
      other.sizeScale == sizeScale &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.strike == strike &&
      other.color == color &&
      other.highlight == highlight &&
      other.outline == outline &&
      other.shadow == shadow;

  @override
  int get hashCode =>
      Object.hash(track, fontFamily, sizeScale, bold, italic, underline, strike, color, highlight, outline, shadow);
}

T? _optApply<T extends Object>(Opt<T> o, T? current) => o.isInherit ? current : o.valueOrNull;

/// The cue-level style of [cue] on a track with [track] data (D-52 layers 1–4, later layers win
/// per field): the track style; the [emotionTable] entry of the cue's emotion when the track has
/// emotion styles on and the confidence is at least [emotionStyleMinConfidence]; the speaker's
/// colour when `speakerDisplay` shows colour (the speaker looked up in [speakers], default the
/// track's roster); the cue's own override. Span overrides (layer 5) and the karaoke highlight
/// (layer 6) apply per run in [cueLayoutSpecOf].
EffectiveCueStyle effectiveCueStyle(
  SubtitleCue cue,
  SubtitleTrackData track, [
  EmotionStyleTable emotionTable = defaultEmotionStyles,
  List<Speaker>? speakers,
]) {
  final s = track.style;
  var out = EffectiveCueStyle(
    track: s,
    fontFamily: s.fontFamily,
    sizeScale: 1,
    bold: s.bold,
    italic: s.italic,
    underline: s.underline,
    strike: false,
    color: s.color,
    outline: s.outline,
    shadow: s.shadow,
  );
  final emotion = cue.emotion;
  if (track.emotionStyles && emotion != null && emotion.confidence >= emotionStyleMinConfidence) {
    final e = emotionTable[emotion.label];
    if (e != null) out = out.apply(e);
  }
  if (track.speakerDisplay.showsColor) {
    final sp = _speakerOf(cue, track, speakers);
    if (sp != null) out = out.apply(CueStyleOverride(color: speakerColorOf(sp)));
  }
  final o = cue.styleOverride;
  if (o != null) out = out.apply(o);
  return out;
}

Speaker? _speakerOf(SubtitleCue cue, SubtitleTrackData track, List<Speaker>? speakers) {
  final id = cue.speaker;
  if (id == null) return null;
  if (speakers == null) return track.speakerById(id);
  for (final s in speakers) {
    if (s.id == id) return s;
  }
  return null;
}

/// The speaker prefix of [cue] (`"NAME: "`, D-59) when the track's `speakerDisplay` shows
/// prefixes and the cue's speaker has a non-blank name in [speakers] (default the track's
/// roster), else null.
String? cueSpeakerPrefix(SubtitleCue cue, SubtitleTrackData track, {List<Speaker>? speakers}) {
  if (!track.speakerDisplay.showsPrefix) return null;
  final name = _speakerOf(cue, track, speakers)?.name.trim();
  if (name == null || name.isEmpty) return null;
  return '$name: ';
}

/// Number of grapheme clusters of [cue]'s speaker prefix (0 without one): the offset of the
/// cue text's clusters in the laid-out text (karaoke reveal counts, D-68).
int cuePrefixClusters(SubtitleCue cue, SubtitleTrackData track, {List<Speaker>? speakers}) {
  final p = cueSpeakerPrefix(cue, track, speakers: speakers);
  return p == null ? 0 : textGraphemeCount(p);
}

/// Which layout of a cue to build: the normal sprite or the karaoke highlight sprite (D-68).
enum CueLayoutVariant {
  /// The cue as styled (sprite `<cueId>#c`).
  base,

  /// The same layout painted with the track's karaoke highlight (sprite `<cueId>#k`). Only paint
  /// fields differ from [base], so both have identical metrics.
  karaokeHighlight,
}

/// Whether [patch] sets only metrics-neutral fields (D-68): colour, glyph highlight and outline
/// colour. Fonts, size, weight, slant, decorations, shadows and removing the outline change
/// what is painted outside the base sprite's metrics and are not allowed in a karaoke highlight.
bool isMetricsNeutralHighlight(CueStyleOverride patch) =>
    patch.fontFamily == null &&
    patch.sizeScale == null &&
    patch.bold == null &&
    patch.italic == null &&
    patch.underline == null &&
    patch.strike == null &&
    patch.shadow.isInherit &&
    !patch.outline.isOff;

/// [patch] restricted to its metrics-neutral fields ([isMetricsNeutralHighlight]).
CueStyleOverride metricsNeutralHighlightOf(CueStyleOverride patch) =>
    CueStyleOverride(color: patch.color, highlight: patch.highlight, outline: patch.outline.isOff ? const Opt.inherit() : patch.outline);

/// The layout spec of [cue] on a track with [data] on [canvas] (domain.md §8, AI_STUDIO_PLAN
/// §3.4, D-52, D-56, D-68):
///
/// * the block holds the cue-level style ([effectiveCueStyle]) resolved to canvas px, the track's
///   letter spacing, line height, box, wrap width and `maxLines`, the cue placement's alignment
///   (else the track's) and the track's direction override (`auto` keeps the first strong
///   character of the cue text: when a speaker prefix would resolve `auto` to another direction,
///   e.g. a Latin name before an Arabic cue, the block carries the cue text's direction
///   explicitly, so the prefix never sets the paragraph direction and the burned cue agrees with
///   the SRT/VTT side file);
/// * runs come from the cue's spans over the plain text (schema 2 text has no markup), each run
///   relative to the block; adjacent runs of equal style merge, so a plain cue has v1's single
///   run and v1's JSON. Bold and italic are additive in [TextRun]: the block is bold only when
///   every run is, so a span can switch the cue's bold off; a span that sets bold (italic) keeps
///   the flag on its run even on a bold block, as v1's markup runs did, so a migrated v1 markup
///   cue keeps v1's JSON too;
/// * the speaker prefix ([cueSpeakerPrefix]) is a leading run in the cue-level style;
/// * with a non-zero letter spacing, runs are split at joining-script boundaries and joining runs
///   carry [TextScriptHint.joining] (D-56);
/// * [variant] [CueLayoutVariant.karaokeHighlight] applies the track's karaoke highlight on top
///   (layer 6): colour, glyph highlight and outline colour only. Other fields are rejected by an
///   assert and ignored.
TextLayoutSpec cueLayoutSpecOf(
  SubtitleCue cue,
  SubtitleTrackData data,
  CanvasSpec canvas, {
  CueLayoutVariant variant = CueLayoutVariant.base,
  List<Speaker>? speakers,
  EmotionStyleTable emotionTable = defaultEmotionStyles,
}) {
  final size = canvas.sizePx;
  final ppp = pxPerPointOf(size);
  final track = data.style;
  final cueStyle = effectiveCueStyle(cue, data, emotionTable, speakers);
  CueStyleOverride? patch;
  if (variant == CueLayoutVariant.karaokeHighlight) {
    final h = data.karaoke.highlight;
    assert(isMetricsNeutralHighlight(h), 'karaoke highlight may only set colour, highlight and outline colour');
    patch = metricsNeutralHighlightOf(h);
  }

  // Grapheme segments of the text at span boundaries, each with its span override.
  final graphemes = cue.text.characters.toList(growable: false);
  final n = graphemes.length;
  final cuts = <int>{0, n};
  for (final s in cue.spans) {
    cuts
      ..add(s.range.start.clamp(0, n))
      ..add(s.range.end.clamp(0, n));
  }
  final points = cuts.toList()..sort();
  final segments = <(String, EffectiveCueStyle, CueStyleOverride)>[];
  final prefix = cueSpeakerPrefix(cue, data, speakers: speakers);
  if (prefix != null) segments.add((prefix, cueStyle, CueStyleOverride.none));
  for (var k = 0; k + 1 < points.length; k++) {
    final a = points[k], b = points[k + 1];
    if (a >= b) continue;
    var spanStyle = CueStyleOverride.none;
    for (final s in cue.spans) {
      if (s.range.start <= a && s.range.end >= b) spanStyle = spanStyle.merge(s.style);
    }
    segments.add((graphemes.sublist(a, b).join(), cueStyle.apply(spanStyle), spanStyle));
  }

  // Layer 6: the karaoke highlight, applied to every run and to the block.
  EffectiveCueStyle paint(EffectiveCueStyle s) {
    final p = patch;
    if (p == null) return s;
    final out = s.apply(CueStyleOverride(color: p.color, highlight: p.highlight));
    final o = p.outline.valueOrNull;
    if (o == null || out.outline == null) return out;
    return out.apply(CueStyleOverride(outline: Opt.value(out.outline!.copyWith(color: o.color))));
  }

  final block = paint(cueStyle);
  final runStyles = [for (final s in segments) paint(s.$2)];
  final blockBold = block.bold && runStyles.every((s) => s.bold);
  final blockItalic = block.italic && runStyles.every((s) => s.italic);
  final blockFontPx = block.fontSizePt * ppp;
  final blockStroke = _stroke(block.outline, ppp);
  final blockShadow = _shadow(block.shadow, ppp);
  final letterSpacingPx = track.letterSpacing / 100 * blockFontPx;

  TextRun runOf(String text, EffectiveCueStyle s, CueStyleOverride span, TextScriptHint script) {
    final fontPx = s.fontSizePt * ppp;
    final stroke = _stroke(s.outline, ppp);
    final shadow = _shadow(s.shadow, ppp);
    return TextRun(
      text,
      bold: s.bold && (!blockBold || span.bold == true),
      italic: s.italic && (!blockItalic || span.italic == true),
      fontFamily: s.fontFamily == block.fontFamily ? null : s.fontFamily,
      fontSizePx: fontPx == blockFontPx ? null : fontPx,
      color: s.color == block.color ? null : s.color,
      underline: s.underline,
      strike: s.strike,
      highlight: s.highlight,
      stroke: stroke == blockStroke ? const Opt.inherit() : (stroke == null ? const Opt.off() : Opt.value(stroke)),
      shadow: shadow == blockShadow ? const Opt.inherit() : (shadow == null ? const Opt.off() : Opt.value(shadow)),
      script: script,
    );
  }

  final runs = <TextRun>[];
  void add(TextRun r) {
    if (r.text.isEmpty) return;
    if (runs.isNotEmpty && runs.last.sameStyleAs(r)) {
      runs[runs.length - 1] = runs.last.withText(runs.last.text + r.text);
    } else {
      runs.add(r);
    }
  }

  for (var k = 0; k < segments.length; k++) {
    final text = segments[k].$1;
    final s = runStyles[k];
    final span = segments[k].$3;
    if (letterSpacingPx == 0) {
      add(runOf(text, s, span, TextScriptHint.none));
    } else {
      for (final (part, joining) in splitJoiningScript(text)) {
        add(runOf(part, s, span, joining ? TextScriptHint.joining : TextScriptHint.none));
      }
    }
  }

  return TextLayoutSpec(
    runs: runs,
    fontFamily: block.fontFamily,
    fontSizePx: blockFontPx,
    bold: blockBold,
    italic: blockItalic,
    color: block.color,
    letterSpacingPx: letterSpacingPx,
    lineHeight: track.lineHeight,
    align: cue.placement?.align ?? track.align,
    maxWidthPx: track.maxWidth * size.width,
    maxLines: track.maxLines,
    box: _box(track.background, ppp),
    stroke: blockStroke,
    shadow: blockShadow,
    direction: switch (data.direction) {
      SubtitleDirection.auto => _autoCueDirection(cue.text, prefix),
      SubtitleDirection.ltr => TextDirectionHint.ltr,
      SubtitleDirection.rtl => TextDirectionHint.rtl,
    },
    scale: ppp,
    canvasWidth: canvas.widthPx,
    canvasHeight: canvas.heightPx,
  );
}

/// The block direction of a cue on an `auto` track (D-56): the first strong character of the
/// cue [text] decides, not the speaker [prefix]. [TextDirectionHint.auto] when the laid-out text
/// (prefix plus cue text) resolves the same way, or the cue text has no strong character (so a
/// plain cue keeps v1's JSON); else the cue text's direction, explicitly.
TextDirectionHint _autoCueDirection(String text, String? prefix) {
  if (prefix == null) return TextDirectionHint.auto;
  final own = _firstStrongDirection(text);
  if (own == null || own == resolveTextDirection(prefix + text)) return TextDirectionHint.auto;
  return own;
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

/// Where a cue block goes on the canvas: its centre in canvas px and its line alignment.
@immutable
final class CueAnchor {
  /// Creates an anchor.
  const CueAnchor(this.center, this.align);

  /// Centre of the block (or sprite) in canvas px.
  final Offset2 center;

  /// Line alignment inside the block.
  final TextAlignH align;

  @override
  bool operator ==(Object other) => other is CueAnchor && other.center == center && other.align == align;

  @override
  int get hashCode => Object.hash(center, align);

  @override
  String toString() => 'CueAnchor($center, ${align.name})';
}

/// The placement of [cue] (block of [spriteSize] canvas px) on a [canvas] (AIS-12, D-52):
///
/// * vertically by the cue placement's position, else the track's: `bottom` and `top` keep the
///   block [subtitleSafeMargin]·H from the edge, `custom(y)` ("Middle" is `custom(0.5)`) centres
///   it at `y·H` (v1's [cueCenter]);
/// * horizontally at the cue placement's `x·W`, else the centre, moved so the block keeps
///   [subtitleSafeMargin]·W from the left and right edges (centred when it is wider than the
///   safe area);
/// * aligned by the cue placement's alignment, else the track's.
///
/// A cue without placement is placed exactly as v1 placed it.
CueAnchor cueAnchorOf(SubtitleCue cue, SubtitleTrackData track, Size2 spriteSize, Size2 canvas) {
  final p = cue.placement;
  final base = cueCenter(spriteSize, p?.vertical ?? track.position, canvas);
  var cx = base.dx;
  final x = p?.x;
  if (x != null) {
    final margin = subtitleSafeMargin * canvas.width;
    final lo = margin + spriteSize.width / 2;
    final hi = canvas.width - margin - spriteSize.width / 2;
    cx = lo <= hi ? (x * canvas.width).clamp(lo, hi).toDouble() : canvas.width / 2;
  }
  return CueAnchor(cx == base.dx ? base : Offset2(cx, base.dy), p?.align ?? track.style.align);
}

TextBoxSpec? _box(BoxStyle? b, double ppp) => b == null
    ? null
    : TextBoxSpec(color: b.color, opacity: b.opacity, paddingPx: b.paddingPt * ppp, cornerRadiusPx: b.cornerRadiusPt * ppp);

TextStrokeSpec? _stroke(StrokeStyle? s, double ppp) =>
    s == null ? null : TextStrokeSpec(color: s.color, widthPx: s.widthPt * ppp);

TextShadowSpec? _shadow(ShadowStyle? s, double ppp) {
  if (s == null) return null;
  final (cos, sin) = cosSinDeg(s.angleDeg);
  final d = s.distancePt * ppp;
  return TextShadowSpec(color: s.color, opacity: s.opacity, blurPx: s.blurPt * ppp, offset: Offset2(d * cos, d * sin));
}
