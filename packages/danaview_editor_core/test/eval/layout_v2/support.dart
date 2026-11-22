// OWNER: AIS-12
//
// Shared helpers of the layout spec v2 tests: v1's cue spec builder (kept verbatim as the parity
// reference), a schema-1 cue migrated to spans by the production s1 → s2 step, and JSON helpers.

import 'dart:convert';

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/src/codec/migrations/s1_to_s2.dart' show migrateCueMarkup;

/// v1's `cueLayoutSpecOf` (CORE-07, 1.1.x), verbatim: runs from the inline markup, the subtitle
/// style resolved to canvas px.
TextLayoutSpec v1CueLayoutSpecOf(SubtitleCue cue, SubtitleTrackData data, CanvasSpec canvas) {
  final size = canvas.sizePx;
  final ppp = pxPerPointOf(size);
  final s = data.style;
  final b = s.background;
  final o = s.outline;
  final sh = s.shadow;
  TextShadowSpec? shadow;
  if (sh != null) {
    final (cos, sin) = cosSinDeg(sh.angleDeg);
    final d = sh.distancePt * ppp;
    shadow = TextShadowSpec(color: sh.color, opacity: sh.opacity, blurPx: sh.blurPt * ppp, offset: Offset2(d * cos, d * sin));
  }
  return TextLayoutSpec(
    runs: parseCueMarkup(cue.text),
    fontFamily: s.fontFamily,
    fontSizePx: s.fontSizePt * ppp,
    bold: s.bold,
    italic: s.italic,
    color: s.color,
    lineHeight: cueLineHeight,
    align: s.align,
    maxWidthPx: s.maxWidth * size.width,
    maxLines: s.maxLines,
    box: b == null
        ? null
        : TextBoxSpec(color: b.color, opacity: b.opacity, paddingPx: b.paddingPt * ppp, cornerRadiusPx: b.cornerRadiusPt * ppp),
    stroke: o == null ? null : TextStrokeSpec(color: o.color, widthPx: o.widthPt * ppp),
    shadow: shadow,
    scale: ppp,
    canvasWidth: canvas.widthPx,
    canvasHeight: canvas.heightPx,
  );
}

/// The schema-2 cue of the schema-1 cue [v1] (inline markup), converted by the production
/// s1 → s2 migration step: plain text plus bold/italic spans.
SubtitleCue migrated(SubtitleCue v1) {
  final j = migrateCueMarkup({'t': 'cue', 'id': v1.id.value, 'text': v1.text});
  final sp = (j['sp'] as List<Object?>?) ?? const [];
  return v1.copyWith(
    text: j['text']! as String,
    spans: [
      for (final s in sp.cast<Map<String, Object?>>())
        CueSpan(GraphemeRange(s['s']! as int, s['e']! as int),
            CueStyleOverride(bold: s['b'] as bool?, italic: s['i'] as bool?)),
    ],
  );
}

/// Canonical JSON text of [spec].
String specJson(TextLayoutSpec spec) => jsonEncode(spec.toJson());

/// A cue with [text] over one second.
SubtitleCue cueOf(
  String text, {
  List<CueSpan> spans = const [],
  CueStyleOverride? styleOverride,
  CuePlacement? placement,
  List<CueWord> words = const [],
  CueEmotion? emotion,
  SpeakerId? speaker,
  TimeUs duration = 1000000,
}) =>
    SubtitleCue(
      id: const ItemId('it_cue'),
      start: 0,
      duration: duration,
      text: text,
      spans: spans,
      styleOverride: styleOverride,
      placement: placement,
      words: words,
      emotion: emotion,
      speaker: speaker,
    );

/// A span over graphemes `[s, e)`.
CueSpan span(int s, int e, CueStyleOverride style) => CueSpan(GraphemeRange(s, e), style);
