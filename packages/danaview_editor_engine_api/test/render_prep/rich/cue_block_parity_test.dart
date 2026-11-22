// OWNER: AIS-14
//
// Parity of core's sprite raster margin with API-04's (AI_STUDIO_PLAN AIS-14, G-S5): the export
// lowering (`lowerCue`) recovers a cue's block from its sprite as `sprite − 2 ×
// cueSpriteRasterMarginOf`, so core's pure `spriteRasterMarginOf` must equal
// `TextLayoutEngine.rasterMarginOf`, and a cue sprite prepared like the pre-pass (karaoke pairs
// with their union extent) minus that margin must give the laid-out block the preview places,
// within the one sprite px the rasterizer rounds up.

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import 'support.dart';

void main() {
  setUpAll(loadRichFonts);

  test('core spriteRasterMarginOf equals TextLayoutEngine.rasterMarginOf', () {
    const stroke = TextStrokeSpec(color: 0xFF000000, widthPx: 4);
    const shadow = TextShadowSpec(color: 0xFF000000, opacity: 0.5, blurPx: 9, offset: Offset2(3, -7));
    final specs = <TextLayoutSpec>[
      richSpec(const [TextRun('plain')]),
      richSpec(const [TextRun('plain')], stroke: stroke, shadow: shadow),
      richSpec(const [TextRun('a'), TextRun('b', fontSizePx: 90)], fontSizePx: 40),
      richSpec(const [TextRun('a', stroke: Opt.off()), TextRun('b')], stroke: stroke),
      richSpec(const [TextRun('a', stroke: Opt.value(TextStrokeSpec(color: 0, widthPx: 11)))], shadow: shadow),
      richSpec(const [TextRun('a', shadow: Opt.value(TextShadowSpec(color: 0, opacity: 1, blurPx: 0, offset: Offset2(-12, 2))))]),
      richSpec(const [TextRun('a', shadow: Opt.off())], shadow: shadow, stroke: stroke),
      // Joining script with letter spacing: built run by run without any rich field.
      richSpec(const [TextRun('مرحبا')], letterSpacingPx: 2, stroke: stroke, shadow: shadow),
      richSpec(const [TextRun('latin')], letterSpacingPx: 2, stroke: stroke),
    ];
    for (final s in specs) {
      expect(spriteRasterMarginOf(s), TextLayoutEngine.rasterMarginOf(s), reason: '${s.runs}');
    }
  });

  test('a prepared cue sprite minus the core margin is the laid-out block', () {
    final engine = richEngine();
    final rasterizer = TextSpriteRasterizer(engine: engine);
    const canvas = CanvasSpec();
    final heavy = SubtitleTrackData(
      style: const SubtitleStyle(outline: StrokeStyle(widthPt: 8), shadow: ShadowStyle(blurPt: 20, distancePt: 12)),
    );
    final cues = <(String, SubtitleCue, SubtitleTrackData)>[
      ('plain', cueOf('Plain cue'), const SubtitleTrackData()),
      ('heavy outline and shadow', cueOf('Heavy cue'), heavy),
      ('karaoke pair', cueOf('Sing along', words: const [CueWord(GraphemeRange(0, 4), 0, 400000), CueWord(GraphemeRange(5, 10), 500000, 900000)]),
          karaokeTrack()),
    ];
    for (final (name, cue, data) in cues) {
      for (final scale in [1.0, 2 / 3, 1.5]) {
        final base = cueRequest(cueLayoutSpecOf(cue, data, canvas), scale: scale);
        final hlKeys = cueKaraokeKeys(cue, data);
        final hl = hlKeys == null
            ? null
            : cueRequest(
                cueLayoutSpecOf(cue, metricsNeutralKaraoke(data), canvas, variant: CueLayoutVariant.karaokeHighlight),
                scale: scale,
                variant: CueLayoutVariant.karaokeHighlight);
        final union = hl == null ? null : TextSpriteRasterizer.unionExtent([rasterizer.rasterExtentOf(base), rasterizer.rasterExtentOf(hl)]);
        final p = rasterizer.prepare(base, minExtent: union);
        final m = cueSpriteRasterMarginOf(cue, data, canvas);
        final block = p.layout.blockSize;
        final tol = 1 / p.scale + 1e-6;
        expect(p.width / p.scale - 2 * m, inInclusiveRange(block.width - 1e-6, block.width + tol), reason: '$name at $scale: width');
        expect(p.height / p.scale - 2 * m, inInclusiveRange(block.height - 1e-6, block.height + tol), reason: '$name at $scale: height');
      }
    }
  });
}
