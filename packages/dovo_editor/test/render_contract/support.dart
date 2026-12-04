// OWNER: API-04
//
// Shared helpers of the render-contract tests that start from a video project: Figtree loading,
// spec and request builders, the fixture description of a sprite, and the location of dovo_render's
// fixtures (test_fixtures/vectors), all from this package's working directory.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart';

bool _figtree = false;

/// Loads Figtree (regular, bold) from the UI kit's bundled files under [figtreeFamily] once.
Future<void> loadFigtree() async {
  if (_figtree) return;
  for (final f in ['Figtree-Regular.ttf', 'Figtree-Bold.ttf']) {
    final file = File('../dovo_ui_kit/fonts/$f');
    expect(file.existsSync(), isTrue, reason: 'Figtree is bundled in dovo_ui_kit');
    await ui.loadFontFromList(file.readAsBytesSync(), fontFamily: 'Figtree');
  }
  _figtree = true;
}

/// A text layout spec on a 1920×1080 canvas.
TextLayoutSpec spec(
  String text, {
  double fontSizePx = 64,
  double maxWidthPx = 1400,
  TextAlignH align = TextAlignH.center,
  bool bold = false,
  bool italic = false,
  TextBoxSpec? box,
  TextStrokeSpec? stroke,
  TextShadowSpec? shadow,
  List<TextRun>? runs,
  int? maxLines,
  String fontFamily = 'figtree',
  double lineHeight = 1.2,
  double letterSpacingPx = 0,
  int color = 0xFFFFFFFF,
}) =>
    TextLayoutSpec(
      runs: runs ?? [TextRun(text)],
      fontFamily: fontFamily,
      fontSizePx: fontSizePx,
      bold: bold,
      italic: italic,
      color: color,
      letterSpacingPx: letterSpacingPx,
      lineHeight: lineHeight,
      align: align,
      maxWidthPx: maxWidthPx,
      maxLines: maxLines,
      box: box,
      stroke: stroke,
      shadow: shadow,
      scale: 1,
      canvasWidth: 1920,
      canvasHeight: 1080,
    );

/// A sprite request for [s] at [scale] onto an output canvas of [outW]×[outH].
SpriteRequest request(TextLayoutSpec s, {double scale = 1, bool reveal = false, int outW = 1920, int outH = 1080, String id = 'it_t'}) =>
    SpriteRequest(
      key: spriteKeyOf(s, scale, outW, outH, contentFontsVersion, reveal),
      itemId: id,
      source: SpriteSource.text,
      layoutSpec: s.toJson(),
      scale: scale,
      canvasWidth: outW,
      canvasHeight: outH,
      fontsVersion: contentFontsVersion,
      reveal: reveal,
    );

Map<String, Object?> describe(String file, VspriteImage img, String note) {
  final samples = <Map<String, Object?>>[];
  void sample(int x, int y) {
    final i = (y * img.width + x) * 4;
    samples.add({
      'x': x,
      'y': y,
      'rgba': img.rgba.sublist(i, i + 4),
      if (img.glyphs != null) 'glyph': img.glyphs![y * img.width + x],
    });
  }

  sample(0, 0);
  sample(img.width ~/ 2, img.height ~/ 2);
  sample(img.width - 1, img.height - 1);
  // The first opaque-ish pixel in reading order.
  for (var i = 0; i < img.width * img.height; i++) {
    if (img.rgba[i * 4 + 3] > 200) {
      sample(i % img.width, i ~/ img.width);
      break;
    }
  }
  int? glyphAdler;
  final g = img.glyphs;
  if (g != null) {
    final le = ByteData(g.length * 2);
    for (var i = 0; i < g.length; i++) {
      le.setUint16(i * 2, g[i], Endian.little);
    }
    glyphAdler = adler32(le.buffer.asUint8List());
  }
  return {
    'file': file,
    'note': note,
    'width': img.width,
    'height': img.height,
    'scale': img.scale,
    'reveal': img.hasReveal,
    'rgbaAdler32': adler32(img.rgba),
    if (glyphAdler != null) 'glyphsAdler32': glyphAdler,
    'samples': samples,
  };
}

/// The `dovo_render` package root (its fixtures live there).
Directory renderRoot() {
  final d = Directory('${Directory.current.path}/../dovo_render');
  if (File('${d.path}/pubspec.yaml').existsSync()) return d;
  final nested = Directory('${Directory.current.path}/packages/dovo_render');
  if (nested.existsSync()) return nested;
  throw StateError('dovo_render not found from ${Directory.current.path}');
}

/// dovo_render's `test_fixtures/vectors/<name>` decoded as JSON.
Map<String, Object?> vectorFile(String name) =>
    jsonDecode(File('${renderRoot().path}/test_fixtures/vectors/$name').readAsStringSync()) as Map<String, Object?>;

/// Casts a decoded JSON list to doubles.
List<double> doubles(Object? json) => [for (final v in json! as List<Object?>) (v! as num).toDouble()];

/// Casts a decoded JSON object.
Map<String, Object?> obj(Object? json) => json! as Map<String, Object?>;

/// Casts a decoded JSON list.
List<Object?> list(Object? json) => json! as List<Object?>;

/// A JSON number as a double.
double asDouble(Object? json) => (json! as num).toDouble();
