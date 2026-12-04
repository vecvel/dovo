// OWNER: AIS-13
//
// TextLayoutEngine v2 (AIS-13): rich specs decode from JSON, plain specs keep API-04's paragraph,
// glyph boxes equal `ui.Paragraph` boxes, per-run family / size / weight / colour, decorations
// with thickness proportional to the run size, the rounded glyph highlight, per-run outline and
// shadow, the per-run raster margin, letter spacing 0 in joining scripts (D-56), the karaoke
// highlight variant's metrics, and the fallback chain.

import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart';

import 'support.dart';

bool _red(int r, int g, int b, int a) => a > 128 && r > 180 && g < 80 && b < 80;
bool _white(int r, int g, int b, int a) => a > 200 && r > 200 && g > 200 && b > 200;
bool _ink(int r, int g, int b, int a) => a > 0;

/// Rows of [rgba] (w wide) with at least [minInk] inked pixels in columns [x0, x1).
List<int> _inkRows(Uint8List rgba, int w, int x0, int x1, {int minInk = 1}) {
  final h = rgba.length ~/ (4 * w);
  return [
    for (var y = 0; y < h; y++)
      if (countPixels(rgba, w, ui.Rect.fromLTRB(x0.toDouble(), y.toDouble(), x1.toDouble(), y + 1.0), _ink) >= minInk) y,
  ];
}

void main() {
  setUpAll(loadRichFonts);

  group('spec', () {
    test('rich runs survive the sprite JSON (SpriteRequest.layoutSpec)', () {
      final s = richSpec(const [
        TextRun('Big ', fontSizePx: 72, color: 0xFFFF0000, fontFamily: 'playfair'),
        TextRun('under', underline: true, strike: true, highlight: 0x80FFFF00),
        TextRun(' off', stroke: Opt.off(), shadow: Opt.value(TextShadowSpec(color: 0xFF000000, opacity: 1, blurPx: 2, offset: Offset2(1, 2)))),
        TextRun('عربي', script: TextScriptHint.joining, stroke: Opt.value(TextStrokeSpec(color: 0xFF00FF00, widthPx: 4))),
      ], stroke: const TextStrokeSpec(color: 0xFF000000, widthPx: 2));
      final back = textLayoutSpecFromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, Object?>);
      expect(back, s);
      expect(TextLayoutEngine.isRich(back), isTrue);
    });

    test('plain specs are not rich and lay out exactly as API-04 (same paragraph)', () {
      final engine = richEngine();
      final s = spec('Plain <b>v1</b> cue', runs: const [TextRun('Plain '), TextRun('v1', bold: true), TextRun(' cue')]);
      expect(TextLayoutEngine.isRich(s), isFalse);
      final l = engine.layoutSpec(s);
      final ref = engine.buildParagraph(s, l.textSize.width);
      expect(l.paragraph.height, ref.height);
      expect(l.paragraph.longestLine, ref.longestLine);
      expect(l.margin, TextLayoutEngine.rasterMarginOf(s));
      expect(l.highlights, isEmpty);
    });

    test('a joining-script character under non-zero letter spacing makes a spec rich', () {
      expect(TextLayoutEngine.isRich(spec('abc', letterSpacingPx: 4)), isFalse);
      expect(TextLayoutEngine.isRich(spec('سلام', letterSpacingPx: 4)), isTrue);
      expect(TextLayoutEngine.isRich(spec('سلام')), isFalse);
    });
  });

  group('glyph boxes', () {
    final cases = <String, TextLayoutSpec>{
      'mixed runs': richSpec(const [
        TextRun('Mixed ', color: 0xFFFF0000),
        TextRun('SIZE ', fontSizePx: 80),
        TextRun('family ', fontFamily: 'playfair', italic: true),
        TextRun('and bold runs that wrap onto a second line', bold: true, underline: true),
      ], maxWidthPx: 700, box: const TextBoxSpec(color: 0xFF000000, opacity: 0.5, paddingPx: 14, cornerRadiusPx: 6)),
      'arabic spaced': richSpec(const [TextRun('مرحبا بالعالم', script: TextScriptHint.joining)], letterSpacingPx: 10),
      'mixed bidi': richSpec(const [TextRun('abc '), TextRun('مرحبا', color: 0xFF00FF00), TextRun(' def')]),
    };
    for (final e in cases.entries) {
      test('equal ui.Paragraph boxes: ${e.key}', () {
        final engine = richEngine();
        final l = engine.layoutSpec(e.value);
        final ref = engine.buildFillParagraph(e.value, l.textSize.width);
        for (final g in l.glyphs) {
          final raw = ref.getBoxesForRange(g.start, g.end).where((b) => b.right - b.left > 0 || b.bottom - b.top > 0).toList();
          expect(g.boxes.length, raw.length, reason: 'glyph ${g.index}');
          for (var i = 0; i < raw.length; i++) {
            expect(g.boxes[i].left, raw[i].left + l.padding);
            expect(g.boxes[i].top, raw[i].top + l.padding);
            expect(g.boxes[i].right, raw[i].right + l.padding);
            expect(g.boxes[i].bottom, raw[i].bottom + l.padding);
            expect(g.boxes[i].direction, raw[i].direction);
          }
        }
        expect(l.glyphCount, l.glyphs.length);
      });
    }

    test('the outline paragraph has the fill paragraph layout (per-run strokes keep metrics)', () {
      final engine = richEngine();
      final s = richSpec(const [
        TextRun('outlined ', stroke: Opt.value(TextStrokeSpec(color: 0xFFFF0000, widthPx: 6))),
        TextRun('plain ', stroke: Opt.off()),
        TextRun('big', fontSizePx: 90),
      ], stroke: const TextStrokeSpec(color: 0xFF000000, widthPx: 2));
      final l = engine.layoutSpec(s);
      final stroke = l.strokeParagraph!;
      expect(stroke.height, l.paragraph.height);
      expect(stroke.longestLine, l.paragraph.longestLine);
      for (final g in l.glyphs) {
        expect(stroke.getBoxesForRange(g.start, g.end), l.paragraph.getBoxesForRange(g.start, g.end));
      }
    });
  });

  group('per-run style', () {
    test('size, family, weight and joining spacing change the run geometry', () {
      final engine = richEngine();
      double width(List<TextRun> runs, {double ls = 0}) => engine.layoutSpec(richSpec(runs, letterSpacingPx: ls)).textSize.width;
      double height(List<TextRun> runs) => engine.layoutSpec(richSpec(runs)).textSize.height;
      expect(height(const [TextRun('a '), TextRun('b', fontSizePx: 96)]), greaterThan(height(const [TextRun('a '), TextRun('b', color: 1)])));
      expect(width(const [TextRun('Family', fontFamily: 'playfair')]), isNot(width(const [TextRun('Family', color: 0xFFFFFFFF)])));
      expect(width(const [TextRun('Weight', bold: true, color: 1)]), greaterThan(width(const [TextRun('Weight', color: 1)])));
      expect(width(const [TextRun('Latin', color: 1)], ls: 10), greaterThan(width(const [TextRun('Latin', color: 1)])));
    });

    test('colour per run', () async {
      final engine = richEngine();
      final l = engine.layoutSpec(richSpec(const [TextRun('RED', color: 0xFFFF0000), TextRun(' WHITE')], fontSizePx: 60));
      final w = l.rasterSize.width.ceil(), h = l.rasterSize.height.ceil();
      final px = await paintCentred(l, w, h, 1);
      final red = glyphRectInSprite(l, 1, w, h, 1);
      final white = glyphRectInSprite(l, 6, w, h, 1);
      expect(countPixels(px, w, red, _red), greaterThan(20));
      expect(countPixels(px, w, red, _white), 0);
      expect(countPixels(px, w, white, _white), greaterThan(20));
      expect(countPixels(px, w, white, _red), 0);
    });

    test('underline and strike: lines in the run colour, thickness proportional to the run size', () async {
      final engine = richEngine();
      Future<int> thickness(double size, {bool strike = false}) async {
        // Spaces between two marks: only the decoration inks the middle.
        final l = engine.layoutSpec(richSpec([
          const TextRun('|'),
          TextRun('      ', underline: !strike, strike: strike, fontSizePx: size),
          const TextRun('|'),
        ], fontSizePx: size));
        final w = l.rasterSize.width.ceil(), h = l.rasterSize.height.ceil();
        final px = await paintCentred(l, w, h, 1);
        final mid = glyphRectInSprite(l, 3, w, h, 1);
        return _inkRows(px, w, mid.left.ceil(), mid.right.floor(), minInk: (mid.width * 0.8).floor()).length;
      }

      final u40 = await thickness(40), u120 = await thickness(120);
      expect(u40, greaterThan(0), reason: 'underline drawn under spaces');
      expect(u120, greaterThanOrEqualTo(u40 * 2), reason: 'underline $u40 px at 40 px, $u120 px at 120 px');
      final s40 = await thickness(40, strike: true), s120 = await thickness(120, strike: true);
      expect(s40, greaterThan(0), reason: 'strike drawn');
      expect(s120, greaterThanOrEqualTo(s40 * 2), reason: 'strike $s40 px at 40 px, $s120 px at 120 px');
    });

    test('glyph highlight: behind the run, widened by 0.08 em, rounded corners, no double blend', () async {
      final engine = richEngine();
      const hl = 0x80FF0000;
      final l = engine.layoutSpec(richSpec(const [TextRun('pen '), TextRun('marked', highlight: hl), TextRun(' text')], fontSizePx: 50));
      expect(l.highlights, hasLength(1));
      final w = l.rasterSize.width.ceil(), h = l.rasterSize.height.ceil();
      final px = await paintCentred(l, w, h, 1);
      final first = glyphRectInSprite(l, 4, w, h, 1);
      final last = glyphRectInSprite(l, 9, w, h, 1);
      const pad = highlightPaddingEm * 50;
      // Inside the widened area left of the first highlighted glyph, mid-height: highlight colour.
      final x = (first.left - pad / 2).floor(), y = first.center.dy.floor();
      final i = (y * w + x) * 4;
      expect(px[i + 3], closeTo(0x80, 2));
      expect(px[i], closeTo(0x80, 2), reason: 'premultiplied red at alpha 0x80, single blend');
      // Outside the widened area: nothing.
      expect(px[(y * w + (first.left - pad - 2).floor()) * 4 + 3], 0);
      expect(px[(y * w + (last.right + pad + 2).ceil()) * 4 + 3], 0);
      // The very corner of the widened rect is cut by the radius.
      final cx = (first.left - pad + 0.5).floor(), cy = (first.top + 0.5).floor();
      expect(px[(cy * w + cx) * 4 + 3], lessThan(0x40));
      // The unhighlighted run has no highlight colour around it.
      final plain = glyphRectInSprite(l, 0, w, h, 1);
      expect(countPixels(px, w, plain, (r, g, b, a) => a > 0 && a < 200 && r > g + 40), 0);
    });

    test('per-run outline and shadow: only on the runs that have them', () async {
      final engine = richEngine();
      final l = engine.layoutSpec(richSpec(const [
        TextRun('OUT', stroke: Opt.value(TextStrokeSpec(color: 0xFFFF0000, widthPx: 5))),
        TextRun(' none '),
        TextRun('SHD', shadow: Opt.value(TextShadowSpec(color: 0xFFFF0000, opacity: 1, blurPx: 0, offset: Offset2(0, 10)))),
      ], fontSizePx: 60));
      final w = l.rasterSize.width.ceil(), h = l.rasterSize.height.ceil();
      final px = await paintCentred(l, w, h, 1);
      ui.Rect grow(ui.Rect r) => r.inflate(6);
      final out = grow(glyphRectInSprite(l, 1, w, h, 1));
      final none = glyphRectInSprite(l, 5, w, h, 1);
      final shd = glyphRectInSprite(l, 10, w, h, 1).translate(0, 10);
      expect(countPixels(px, w, out, _red), greaterThan(40), reason: 'outlined run');
      expect(countPixels(px, w, none, _red), 0, reason: 'run without outline or shadow');
      expect(countPixels(px, w, shd, _red), greaterThan(40), reason: 'shadowed run');
    });

    test('raster margin takes the largest per-run outline, shadow and size', () {
      final base = richSpec(const [TextRun('a', color: 1)], fontSizePx: 40);
      final m0 = TextLayoutEngine.rasterMarginOf(base);
      expect(m0, closeTo(glyphOverhangEm * 40 + 1, 1e-9));
      expect(
          TextLayoutEngine.rasterMarginOf(
              richSpec(const [TextRun('a'), TextRun('b', stroke: Opt.value(TextStrokeSpec(color: 0, widthPx: 7)))], fontSizePx: 40)),
          closeTo(m0 + 7, 1e-9));
      expect(
          TextLayoutEngine.rasterMarginOf(richSpec(
              const [TextRun('a', shadow: Opt.value(TextShadowSpec(color: 0, opacity: 1, blurPx: 0, offset: Offset2(3, -9))))],
              fontSizePx: 40)),
          closeTo(m0 + 9, 1e-9));
      expect(TextLayoutEngine.rasterMarginOf(richSpec(const [TextRun('a', fontSizePx: 100)], fontSizePx: 40)),
          closeTo(glyphOverhangEm * 100 + 1, 1e-9));
      // A run switching the block outline off does not shrink below the outlined runs.
      expect(
          TextLayoutEngine.rasterMarginOf(richSpec(const [TextRun('a', stroke: Opt.off()), TextRun('b')],
              fontSizePx: 40, stroke: const TextStrokeSpec(color: 0, widthPx: 4))),
          closeTo(m0 + 4, 1e-9));
    });
  });

  group('joining scripts (D-56)', () {
    test('Arabic keeps its width (joining intact) under letter spacing; Latin is spaced', () {
      final engine = richEngine();
      const arabic = 'مرحبا بالعالم';
      final plain = engine.layoutSpec(richSpec(const [TextRun(arabic, color: 1)])).textSize.width;
      final hinted = engine.layoutSpec(richSpec(const [TextRun(arabic, script: TextScriptHint.joining)], letterSpacingPx: 12)).textSize.width;
      final unhinted = engine.layoutSpec(spec(arabic, fontSizePx: 48, letterSpacingPx: 12)).textSize.width;
      expect(hinted, plain);
      expect(unhinted, plain, reason: 'text items (no hint) split joining parts too');
      // Mixed: only the Latin part grows.
      final mixedPlain = engine.layoutSpec(richSpec(const [TextRun('ab $arabic', color: 1)])).textSize.width;
      final mixedSpaced = engine.layoutSpec(spec('ab $arabic', fontSizePx: 48, letterSpacingPx: 12)).textSize.width;
      expect(mixedSpaced - mixedPlain, inInclusiveRange(2 * 12 - 1, 3 * 12 + 1), reason: '"ab " spaced, Arabic not');
    });

    test('cueLayoutSpecOf hints joining runs; the engine lays them out unspaced', () {
      final track = const SubtitleTrackData(style: SubtitleStyle(letterSpacing: 20, background: null));
      final s = cueLayoutSpecOf(cueOf('Hi سلام'), track, const CanvasSpec());
      expect(s.runs.map((r) => r.script), [TextScriptHint.none, TextScriptHint.joining]);
      final engine = richEngine();
      final runs = TextLayoutEngine.builtRunsOf(s);
      expect(runs.map((r) => r.$3), [false, true]);
      expect(engine.layoutSpec(s).textSize.width, greaterThan(0));
    });
  });

  group('karaoke highlight variant (D-68)', () {
    test('same block, raster extent, glyph boxes and reveal strips as the base', () {
      final engine = richEngine();
      final track = karaokeTrack();
      final cue = cueOf('Sing along with مرحبا and me', spans: const [CueSpan(GraphemeRange(0, 4), CueStyleOverride(bold: true))]);
      const canvas = CanvasSpec();
      final base = engine.layoutSpec(cueLayoutSpecOf(cue, track, canvas));
      final hl = engine.layoutSpec(cueLayoutSpecOf(cue, track, canvas, variant: CueLayoutVariant.karaokeHighlight));
      expect(hl.highlights, isNotEmpty);
      expect(base.highlights, isEmpty);
      expect(hl.blockSize, base.blockSize);
      expect(hl.rasterSize, base.rasterSize);
      expect(hl.glyphs.length, base.glyphs.length);
      for (var i = 0; i < base.glyphs.length; i++) {
        expect(hl.glyphs[i].boxes, base.glyphs[i].boxes);
      }
      expect([for (final s in hl.revealStrips) (s.glyph, s.rect)], [for (final s in base.revealStrips) (s.glyph, s.rect)]);
    });
  });

  group('fallback chain', () {
    test('fallbackFamilies draw characters the run family lacks, for rich runs too', () {
      final withChain = richEngine();
      final without = TextLayoutEngine(fontResolver: testFontResolver);
      final s = richSpec(const [TextRun('A ', fontFamily: 'playfair'), TextRun('مرحبا', color: 0xFFFF0000)]);
      // Without the chain the tester's default font draws tofu boxes of a different width.
      expect(withChain.layoutSpec(s).textSize.width, isNot(without.layoutSpec(s).textSize.width));
      final arabicOnly = TextLayoutEngine(fontResolver: (_) => arabicFamily).layoutSpec(richSpec(const [TextRun('مرحبا', color: 1)]));
      final viaChain = withChain.layoutSpec(richSpec(const [TextRun('مرحبا', color: 1)]));
      expect(viaChain.textSize.width, arabicOnly.textSize.width, reason: 'the Arabic fallback shapes the run');
    });
  });
}
