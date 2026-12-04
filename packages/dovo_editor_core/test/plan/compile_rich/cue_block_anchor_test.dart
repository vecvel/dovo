// OWNER: AIS-14
//
// Burned cues are placed by their block, like the preview (G-S5; AI_STUDIO_PLAN AIS-14, D-52):
// the preview overlay and the hit boxes call `cueAnchorOf` with the laid-out block, while the
// export sprite is the block plus API-04's raster margin (outline, shadow, glyph overhang; the
// karaoke pair's union). Sprites here are sized like the real rasterizer (block + 2 × margin,
// times the raster scale, rounded up), and every export centre must equal
// `cueAnchorOf(blockSize)` within the half sprite px that rounding allows, for x near 0 and 1,
// for top and bottom, with a heavy outline and shadow, for a karaoke pair and on a smaller output.

import 'package:test/test.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/plan.dart';
import 'package:dovo_render/plan.dart';

import 'support.dart';

/// The laid-out block of every cue here (layout px; a stand-in for API-04's measured block).
const Size2 block = Size2(420.3, 61.7);

/// Sprite files sized like API-04's rasterizer: (block + 2 × the cue's raster margin) × scale,
/// rounded up, for every request of [p] on [canvas].
SpriteManifest rasterLikeManifest(EditProject p, Size2 canvas) {
  final cues = <String, (SubtitleCue, SubtitleTrackData)>{
    for (final t in p.tracks)
      if (t.subtitle != null)
        for (final i in t.items.whereType<SubtitleCue>()) i.id.value: (i, t.subtitle!),
  };
  final files = <String, SpriteFile>{};
  for (final r in collectSpriteRequests(p, canvas, exportScaleOf(p.settings.canvas, canvas))) {
    final (cue, data) = cues[r.itemId]!;
    final m = cueSpriteRasterMarginOf(cue, data, p.settings.canvas);
    files[r.key] = SpriteFile(
      uri: 'file:///cache/dovo/editor/sprites/${r.key}.vsprite',
      sw: ((block.width + 2 * m) * r.scale).ceil(),
      sh: ((block.height + 2 * m) * r.scale).ceil(),
      sscale: r.scale,
      reveal: r.reveal,
    );
  }
  return SpriteManifest(files);
}

void main() {
  const heavy = SubtitleTrackData(
    style: SubtitleStyle(outline: StrokeStyle(widthPt: 8), shadow: ShadowStyle(blurPt: 20, distancePt: 12)),
  );
  final cases = <(String, SubtitleCue, SubtitleTrackData)>[
    ('bottom, x = 0', richCue('it_cue00000001', 0, 10, 'Left edge', placement: const CuePlacement(x: 0)), const SubtitleTrackData()),
    ('top, x = 1', richCue('it_cue00000002', 10, 20, 'Right edge', placement: const CuePlacement(vertical: SubtitlePosition.top, x: 1)),
        const SubtitleTrackData()),
    ('bottom, x = 0.02', richCue('it_cue00000003', 20, 30, 'Near left', placement: const CuePlacement(x: 0.02)), heavy),
    ('top, x = 0.98', richCue('it_cue00000004', 30, 40, 'Near right', placement: const CuePlacement(vertical: SubtitlePosition.top, x: 0.98)),
        heavy),
    ('track top, centred', richCue('it_cue00000005', 40, 50, 'Track position'), heavy.copyWith(position: SubtitlePosition.top)),
    ('track bottom, centred', richCue('it_cue00000006', 50, 60, 'Track position'), heavy),
    ('karaoke, x = 0', richCue('it_cue00000007', 60, 120, singText, words: singWords, placement: const CuePlacement(x: 0)),
        karaokeTrack(KaraokeMode.progressive)),
  ];

  EditProject projectOf() => subtitleProject([
        for (var i = 0; i < cases.length; i++)
          lane('tr_sub_${i.toString().padLeft(4, '0')}', TrackKind.subtitle, [cases[i].$2], subtitle: cases[i].$3),
      ]);

  for (final output in [null, const PlanOutputSpec(width: 1280, height: 720, fps: 30)]) {
    final label = output == null ? '1920×1080' : '1280×720';
    test('export centres equal cueAnchorOf(block) on $label', () {
      final p = projectOf();
      final canvas = output == null ? p.settings.canvas.sizePx : Size2(output.width.toDouble(), output.height.toDouble());
      final k = exportScaleOf(p.settings.canvas, canvas);
      final plan = compileStd(p, PlanTarget.export, output: output, sprites: rasterLikeManifest(p, canvas)).plan;
      for (final (name, cue, data) in cases) {
        final l = plan.layers.firstWhere((l) => l.id == PlanIds.cue(cue.id), orElse: () => fail('no layer for $name'));
        final want = cueAnchorOf(cue, data, block, p.settings.canvas.sizePx).center;
        final cx = l.xf.cx ?? canvas.width / 2;
        final cy = l.xf.cy ?? canvas.height / 2;
        // The rasterizer rounds the sprite up to whole px: at most half a sprite px (plan sscale
        // sprite px per plan px) off the centre.
        final tol = 0.5 / plan.assets[l.asset]!.sscale! + 1e-9;
        expect(cx, closeTo(want.dx * k, tol), reason: '$name: x as the preview places it');
        expect(cy, closeTo(want.dy * k, tol), reason: '$name: y as the preview places it');
        if (cue.karaoke(data)) {
          final hl = plan.layers.firstWhere((h) => h.id == PlanIds.karaoke(cue.id));
          expect(hl.xf, l.xf, reason: '$name: the highlight sits on the base');
        }
      }
    });
  }

  test('the sprite-size anchor (the old rule) misses the preview at the edges', () {
    final p = projectOf();
    final canvas = p.settings.canvas.sizePx;
    final plan = compileStd(p, PlanTarget.export, sprites: rasterLikeManifest(p, canvas)).plan;
    for (final (name, cue, data) in [cases[0], cases[1], cases[2], cases[3]]) {
      final l = plan.layers.firstWhere((l) => l.id == PlanIds.cue(cue.id));
      final old = cueAnchorOf(cue, data, Size2(l.base!.w, l.base!.h), canvas).center;
      final want = cueAnchorOf(cue, data, block, canvas).center;
      expect((old.dx - want.dx).abs(), greaterThan(4), reason: '$name: a raster margin apart');
      expect((old.dy - want.dy).abs(), greaterThan(4), reason: '$name: a raster margin apart');
    }
  });

  test('the karaoke pair uses the larger margin of its two layouts', () {
    final (_, cue, data) = cases.last;
    const canvas = CanvasSpec();
    final base = spriteRasterMarginOf(cueLayoutSpecOf(cue, data, canvas));
    final hl = spriteRasterMarginOf(
        cueLayoutSpecOf(cue, metricsNeutralKaraoke(data), canvas, variant: CueLayoutVariant.karaokeHighlight));
    expect(cueSpriteRasterMarginOf(cue, data, canvas), base > hl ? base : hl);
  });
}

extension on SubtitleCue {
  bool karaoke(SubtitleTrackData data) => cueKaraokeKeys(this, data) != null;
}
