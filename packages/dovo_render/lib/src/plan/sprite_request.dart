// OWNER: CORE-29
// EXTENDED: AIS-14 (the cue layout `variant` of a request, part of its key; AI_STUDIO_PLAN D-68)
//
// Export sprite pre-pass contract (ARCH §10.3, §14.1 step 4). CORE-31 `collectSpriteRequests`
// produces requests; API-04 `SpritePrepass` rasterizes missing `.vsprite` files and returns the
// manifest that `compileExport` (CORE-33) turns into sprite assets.
//
// A karaoke cue has two requests with the same [SpriteRequest.itemId]: the base layout
// ([CueLayoutVariant.base], sprite `<cueId>#c`) and the karaoke highlight
// ([CueLayoutVariant.karaokeHighlight], sprite `<cueId>#k`, `reveal: true`). The highlight has the
// base's metrics and raster scale; the pre-pass rasterizes the pair with their union raster extent
// so the two align pixel for pixel (AIS-13).

import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import '../geometry/canvas.dart';
import '../geometry/geometry.dart';
import '../text/text_layout_spec.dart';

export '../text/text_layout_spec.dart' show CueLayoutVariant;

/// What a sprite renders.
enum SpriteSource {
  /// A text item.
  text,

  /// A burned subtitle cue.
  cue,
}

/// One sprite to rasterize.
@immutable
final class SpriteRequest {
  /// Creates a request.
  SpriteRequest({
    required this.key,
    required this.itemId,
    required this.source,
    required Map<String, Object?> layoutSpec,
    required this.scale,
    required this.canvasWidth,
    required this.canvasHeight,
    required this.fontsVersion,
    this.reveal = false,
    this.variant = CueLayoutVariant.base,
  }) : layoutSpec = Map.unmodifiable(layoutSpec);

  /// Content key: `sha1(TextLayoutSpec JSON, scale, canvas, fontsVersion, reveal, variant)` (file
  /// name of the cached `.vsprite`).
  final String key;

  /// Item or cue id.
  final String itemId;

  /// Text item or cue.
  final SpriteSource source;

  /// `TextLayoutSpec` (CORE-07) as JSON.
  final Map<String, Object?> layoutSpec;

  /// Raster scale in sprite px per canvas px: `exportScale × maxAnimatedScale(item)`, clamped so
  /// neither side exceeds `min(maxTextureSize, 2 × output long side)`.
  final double scale;

  /// Output canvas width in px.
  final int canvasWidth;

  /// Output canvas height in px.
  final int canvasHeight;

  /// Version of the bundled content fonts (part of the key).
  final int fontsVersion;

  /// Whether a glyph-order map is needed (typewriter, karaoke highlight).
  final bool reveal;

  /// Which layout of the cue this is: the base sprite or the karaoke highlight (D-68). Text items
  /// are always [CueLayoutVariant.base].
  final CueLayoutVariant variant;

  @override
  bool operator ==(Object other) =>
      other is SpriteRequest &&
      other.key == key &&
      other.itemId == itemId &&
      other.source == source &&
      const DeepCollectionEquality().equals(other.layoutSpec, layoutSpec) &&
      other.scale == scale &&
      other.canvasWidth == canvasWidth &&
      other.canvasHeight == canvasHeight &&
      other.fontsVersion == fontsVersion &&
      other.reveal == reveal &&
      other.variant == variant;

  @override
  int get hashCode => Object.hash(key, itemId, source, scale, canvasWidth, canvasHeight, fontsVersion, reveal, variant);
}

/// A rasterized sprite file.
@immutable
final class SpriteFile {
  /// Creates a sprite file entry.
  const SpriteFile({required this.uri, required this.sw, required this.sh, required this.sscale, required this.reveal});

  /// `file://` URI of the `.vsprite`.
  final String uri;

  /// Pixel width.
  final int sw;

  /// Pixel height.
  final int sh;

  /// Sprite px per canvas px.
  final double sscale;

  /// Whether the file carries a glyph-order map.
  final bool reveal;

  @override
  bool operator ==(Object other) =>
      other is SpriteFile && other.uri == uri && other.sw == sw && other.sh == sh && other.sscale == sscale && other.reveal == reveal;

  @override
  int get hashCode => Object.hash(uri, sw, sh, sscale, reveal);
}

/// Sprite files by request key.
@immutable
final class SpriteManifest {
  /// Creates a manifest.
  SpriteManifest(Map<String, SpriteFile> files) : files = Map.unmodifiable(files);

  /// No sprites.
  static final SpriteManifest empty = SpriteManifest(const {});

  /// Files by [SpriteRequest.key].
  final Map<String, SpriteFile> files;

  /// The file for [key], if rasterized.
  SpriteFile? operator [](String key) => files[key];
}

/// Version of the bundled content fonts; part of every sprite key (bump when fonts change).
/// 2 since 1.2.0: the bundled fallback chain (AIS-22) changes how cues render (AI_STUDIO_PLAN §3.4).
const int contentFontsVersion = 2;

/// Default `capabilities.maxTextureSize` when the caller has none (a common low-end GLES limit).
const int defaultMaxTextureSize = 4096;

/// Average advance of one grapheme as a fraction of the font size, used by
/// [estimateTextBlockSize] (generous for Latin text in Figtree; CJK is about 1.0).
const double estimatedAdvanceEm = 0.62;

/// A conservative size of [spec] laid out, in layout px, for the raster-scale clamp when no
/// [TextMetricsProvider] is available: each explicit line wraps at `maxWidthPx` with
/// [estimatedAdvanceEm] per grapheme; lines × `lineHeight × fontSizePx` tall (at most
/// `maxLines`); plus the box padding, the outline and the shadow extent on every side.
Size2 estimateTextBlockSize(TextLayoutSpec spec) {
  final font = spec.fontSizePx;
  final advance = font * estimatedAdvanceEm + spec.letterSpacingPx;
  final wrap = spec.maxWidthPx > 0 ? spec.maxWidthPx : double.infinity;
  var width = 0.0;
  var lines = 0;
  for (final line in spec.text.split('\n')) {
    final w = textGraphemeCount(line) * advance;
    if (w <= wrap) {
      lines += 1;
      if (w > width) width = w;
    } else {
      lines += (w / wrap).ceil();
      width = wrap;
    }
  }
  final maxLines = spec.maxLines;
  if (maxLines != null && lines > maxLines) lines = maxLines;
  if (lines < 1) lines = 1;
  var pad = 0.0;
  final box = spec.box;
  if (box != null) pad += box.paddingPx;
  final stroke = spec.stroke;
  if (stroke != null) pad += stroke.widthPx;
  final shadow = spec.shadow;
  if (shadow != null) {
    final dx = shadow.offset.dx.abs();
    final dy = shadow.offset.dy.abs();
    pad += (dx > dy ? dx : dy) + shadow.blurPx;
  }
  final height = lines * spec.lineHeight * font;
  return Size2(width + 2 * pad, height + 2 * pad);
}

/// The raster scale of a sprite of [block] layout px wanted at [wanted] sprite px per layout px:
/// reduced so the longer sprite side stays within `min(maxTextureSize, 2 × outputLongSide)`.
double clampRasterScale(double wanted, Size2 block, {required int maxTextureSize, required double outputLongSide}) {
  final limit = maxTextureSize < 2 * outputLongSide ? maxTextureSize.toDouble() : 2 * outputLongSide;
  final side = block.longSide;
  if (!(side > 0) || side * wanted <= limit) return wanted;
  return limit / side;
}

/// The content key of a sprite (file header). [variant] is written only for a karaoke highlight,
/// so base keys keep the v1 formula.
String spriteKeyOf(
  TextLayoutSpec spec,
  double scale,
  int canvasWidth,
  int canvasHeight,
  int fontsVersion,
  bool reveal, {
  CueLayoutVariant variant = CueLayoutVariant.base,
}) {
  final json = jsonEncode({
    'spec': spec.toJson(),
    'scale': scale,
    'canvas': [canvasWidth, canvasHeight],
    'fontsVersion': fontsVersion,
    'reveal': reveal,
    if (variant != CueLayoutVariant.base) 'variant': variant.name,
  });
  return sha1.convert(utf8.encode(json)).toString();
}

/// `exportScale` of a project canvas [project] shown on an output canvas [output] (letterbox fit:
/// `min(W/w, H/h)`).
double exportScaleOf(CanvasSpec project, Size2 output) {
  final p = project.sizePx;
  final sx = output.width / p.width;
  final sy = output.height / p.height;
  return sx < sy ? sx : sy;
}
