// OWNER: AIS-13
//
// Karaoke highlight sprites and reveal maps (AI_STUDIO_PLAN D-68, D-56; AIS-13): the pre-pass
// pairs a cue's base and highlight requests and rasterizes both with their union raster extent
// (same size, scale and origin), reuses a pair only as a whole, writes the glyph map only for the
// highlight; reveal maps and `revealClip` follow logical order on RTL and mixed-direction lines;
// UI slices with rich and karaoke sprites stay within the 4 ms budget.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import 'support.dart';

final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;

const CanvasSpec _canvas = CanvasSpec();

/// Base and highlight requests of [cue] on [track] at [scale], like `collectSpriteRequests`.
(SpriteRequest, SpriteRequest) _pair(SubtitleCue cue, SubtitleTrackData track, {double scale = 1}) => (
      cueRequest(cueLayoutSpecOf(cue, track, _canvas), scale: scale, id: cue.id.value),
      cueRequest(cueLayoutSpecOf(cue, track, _canvas, variant: CueLayoutVariant.karaokeHighlight),
          scale: scale, variant: CueLayoutVariant.karaokeHighlight, id: cue.id.value),
    );

/// The mean x of each glyph's pixels in a glyph map (null for glyphs without pixels).
List<double?> _meanX(Uint16List map, int w, int glyphs) {
  final sum = List<double>.filled(glyphs, 0);
  final n = List<int>.filled(glyphs, 0);
  for (var i = 0; i < map.length; i++) {
    final g = map[i];
    if (g == VspriteCodec.backgroundGlyph || g >= glyphs) continue;
    sum[g] += i % w;
    n[g]++;
  }
  return [for (var g = 0; g < glyphs; g++) n[g] == 0 ? null : sum[g] / n[g]];
}

void main() {
  setUpAll(loadRichFonts);

  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('dv_ais13_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('pre-pass variant groups', () {
    test('base and highlight sprites are pixel-aligned: same size, scale and origin; same alpha', () async {
      final pass = SpritePrepass(rasterizer: TextSpriteRasterizer(engine: richEngine()));
      final track = karaokeTrack(highlight: const CueStyleOverride(color: 0xFFFFD400));
      final (base, hl) = _pair(cueOf('Every word lights up'), track, scale: 1.5);
      final m = await pass.run([base, hl], cacheDir: tmp.path);
      final fb = m[base.key]!, fh = m[hl.key]!;
      expect((fh.sw, fh.sh, fh.sscale), (fb.sw, fb.sh, fb.sscale));
      expect(fb.reveal, isFalse);
      expect(fh.reveal, isTrue);
      final ib = VspriteCodec.decodeSync(File(Uri.parse(fb.uri).toFilePath()).readAsBytesSync());
      final ih = VspriteCodec.decodeSync(File(Uri.parse(fh.uri).toFilePath()).readAsBytesSync());
      expect(ib.glyphs, isNull);
      expect(ih.glyphs, isNotNull);
      // The highlight only recolours: every pixel's coverage is the base's.
      var diff = 0;
      for (var i = 3; i < ib.rgba.length; i += 4) {
        if ((ib.rgba[i] - ih.rgba[i]).abs() > 1) diff++;
      }
      expect(diff, 0, reason: 'alpha differs at $diff pixels');
    });

    test('the union raster extent: a wider variant widens both sprites, centred on the block', () async {
      final engine = richEngine();
      final r = TextSpriteRasterizer(engine: engine);
      final base = cueRequest(richSpec(const [TextRun('Union')]), id: 'it_u');
      // A highlight with a larger raster (not producible by the core, which keeps metrics equal,
      // but the pre-pass must not depend on that).
      final wide = cueRequest(richSpec(const [TextRun('Union', stroke: Opt.value(TextStrokeSpec(color: 0xFF000000, widthPx: 20)))]),
          variant: CueLayoutVariant.karaokeHighlight, id: 'it_u');
      final alone = await r.rasterize(base);
      final pass = SpritePrepass(rasterizer: r);
      final m = await pass.run([base, wide], cacheDir: tmp.path);
      final fb = m[base.key]!, fh = m[wide.key]!;
      expect((fb.sw, fb.sh), (fh.sw, fh.sh));
      expect(fb.sw, greaterThan(alone.width));
      final union = TextSpriteRasterizer.unionExtent([r.rasterExtentOf(base), r.rasterExtentOf(wide)]);
      expect(fb.sw, (union.width * fb.sscale).ceil());
      expect(fb.sh, (union.height * fb.sscale).ceil());
      // Centred: the base ink is the standalone sprite's ink shifted by half the size change.
      final big = VspriteCodec.decodeSync(File(Uri.parse(fb.uri).toFilePath()).readAsBytesSync());
      final dx = (fb.sw - alone.width) / 2, dy = (fb.sh - alone.height) / 2;
      expect(dx, greaterThan(0));
      int inkSum(Uint8List rgba) => [for (var i = 3; i < rgba.length; i += 4) rgba[i]].fold(0, (a, b) => a + b);
      expect(inkSum(big.rgba), closeTo(inkSum(alone.rgba), inkSum(alone.rgba) * 0.02));
      (double, double) inkCentre(Uint8List rgba, int w) {
        var sx = 0.0, sy = 0.0, n = 0.0;
        for (var i = 0; i < rgba.length ~/ 4; i++) {
          final a = rgba[i * 4 + 3];
          sx += (i % w + 0.5) * a;
          sy += (i ~/ w + 0.5) * a;
          n += a;
        }
        return (sx / n, sy / n);
      }

      final (bx, by) = inkCentre(big.rgba, big.width);
      final (ax, ay) = inkCentre(alone.rgba, alone.width);
      expect(bx - ax, closeTo(dx, 0.75));
      expect(by - ay, closeTo(dy, 0.75));
    });

    test('groups merge over shared keys; text items and lone cues stay ungrouped', () {
      final a = cueRequest(richSpec(const [TextRun('A')]), id: 'it_1');
      final ah = cueRequest(richSpec(const [TextRun('A', color: 0xFFFFD400)]), variant: CueLayoutVariant.karaokeHighlight, id: 'it_1');
      final b = cueRequest(richSpec(const [TextRun('A', color: 0xFF00FF00)]), id: 'it_2');
      final bh = cueRequest(richSpec(const [TextRun('A', color: 0xFFFFD400)]), variant: CueLayoutVariant.karaokeHighlight, id: 'it_2');
      final lone = cueRequest(richSpec(const [TextRun('Lone')]), id: 'it_3');
      final text = request(spec('A'), id: 'it_1');
      final g = variantGroupsOf([a, ah, b, bh, lone, text]);
      expect(ah.key, bh.key, reason: 'equal highlight content shares one key');
      expect(g[a.key], unorderedEquals([a.key, ah.key, b.key]));
      expect(identical(g[a.key], g[b.key]), isTrue);
      expect(g.containsKey(lone.key), isFalse);
      expect(g.containsKey(text.key), isFalse);
    });

    test('reuse only as a whole: a cached base alone is redone with its highlight; a full pair is reused', () async {
      final engine = richEngine();
      final r = TextSpriteRasterizer(engine: engine);
      final base = cueRequest(richSpec(const [TextRun('Reuse')]), id: 'it_r');
      final wide = cueRequest(richSpec(const [TextRun('Reuse', stroke: Opt.value(TextStrokeSpec(color: 0xFF000000, widthPx: 16)))]),
          variant: CueLayoutVariant.karaokeHighlight, id: 'it_r');
      // A non-karaoke export cached the base with its own (smaller) extent.
      final first = SpritePrepass(rasterizer: r);
      final m1 = await first.run([base], cacheDir: tmp.path);
      final pass = SpritePrepass(rasterizer: r);
      final m2 = await pass.run([base, wide], cacheDir: tmp.path);
      expect(pass.stats.reused, 0);
      expect(pass.stats.rasterized, 2);
      expect(m2[base.key]!.sw, greaterThan(m1[base.key]!.sw));
      expect(m2[base.key]!.sw, m2[wide.key]!.sw);
      final again = SpritePrepass(rasterizer: r);
      final m3 = await again.run([base, wide], cacheDir: tmp.path);
      expect(again.stats.reused, 2);
      expect(again.stats.rasterized, 0);
      expect(m3[base.key], m2[base.key]);
      expect(m3[wide.key], m2[wide.key]);
    });

    test('collectSpriteRequests output for a karaoke project rasterizes into aligned pairs', () async {
      final track = karaokeTrack();
      final project = EditProject(
        id: const ProjectId('pr_k'),
        meta: ProjectMeta(name: 'k', createdAt: DateTime.utc(2026, 11, 22), updatedAt: DateTime.utc(2026, 11, 22)),
        timeline: Timeline(settings: const ProjectSettings(), revision: 1, tracks: [
          Track(id: const TrackId('tr_main'), kind: TrackKind.video, isMain: true, items: const []),
          Track(id: const TrackId('tr_sub'), kind: TrackKind.subtitle, subtitle: track, items: [
            SubtitleCue(id: const ItemId('it_c1'), start: 0, duration: 1000000, text: 'One two three'),
            SubtitleCue(id: const ItemId('it_c2'), start: 1000000, duration: 1000000, text: 'ארבע חמש'),
          ]),
        ]),
      );
      final engine = richEngine();
      final reqs = collectSpriteRequests(project, const Size2(1280, 720), 1280 / 1920, metrics: engine);
      expect(reqs.where((r) => r.variant == CueLayoutVariant.karaokeHighlight), hasLength(2));
      final m = await SpritePrepass(rasterizer: TextSpriteRasterizer(engine: engine)).run(reqs, cacheDir: tmp.path);
      for (final id in ['it_c1', 'it_c2']) {
        final pair = reqs.where((r) => r.itemId == id).toList();
        expect(pair, hasLength(2));
        final f0 = m[pair[0].key]!, f1 = m[pair[1].key]!;
        expect((f0.sw, f0.sh, f0.sscale), (f1.sw, f1.sh, f1.sscale), reason: id);
        expect(f1.reveal, isTrue);
      }
    });
  });

  group('reveal order (D-56)', () {
    test('RTL line: the glyph map reveals clusters in logical order, right to left on screen', () async {
      final engine = richEngine();
      const text = 'مرحبا بالعالم';
      final s = richSpec(const [TextRun(text, color: 0xFFFFD400)]);
      final r = TextSpriteRasterizer(engine: engine);
      final sprite = await r.rasterize(cueRequest(s, variant: CueLayoutVariant.karaokeHighlight));
      final layout = engine.layoutSpec(s);
      expect(layout.direction, ui.TextDirection.rtl);
      final means = _meanX(sprite.glyphs!, sprite.width, layout.glyphCount);
      final xs = [for (final m in means) if (m != null) m];
      expect(xs.length, greaterThan(8));
      for (var i = 1; i < xs.length; i++) {
        expect(xs[i], lessThan(xs[i - 1]), reason: 'cluster order runs right to left (cluster $i)');
      }
      // Revealing n clusters paints exactly the strips of glyphs < n: the rightmost part.
      final half = layout.glyphCount ~/ 2;
      final clip = layout.revealClip(half).getBounds();
      final block = layout.blockSize;
      expect(clip.right, greaterThanOrEqualTo(block.width));
      expect(clip.left, greaterThan(0));
    });

    test('revealClip(n) holds exactly the clusters < n on mixed-direction lines', () {
      final engine = richEngine();
      for (final s in [
        richSpec(const [TextRun('abc مرحبا بكم def')]),
        richSpec(const [TextRun('مرحبا abc def بكم')]),
        richSpec(const [TextRun('one two مرحبا three four بالعالم five six')], maxWidthPx: 260),
      ]) {
        final l = engine.layoutSpec(s);
        for (var n = 0; n <= l.glyphCount; n++) {
          final clip = l.revealClip(n);
          for (final g in l.glyphs) {
            for (final b in g.boxes) {
              final c = b.toRect().center;
              expect(clip.contains(c), g.index < n, reason: '"${s.text}" n=$n glyph ${g.index}');
            }
          }
        }
      }
    });

    test('Hebrew line reveals right to left', () async {
      final engine = richEngine();
      const text = 'שלום עולם';
      final s = richSpec(const [TextRun(text)]);
      final l = engine.layoutSpec(s);
      final centres = [for (final g in l.glyphs) if (g.bounds != null) g.bounds!.center.dx];
      for (var i = 1; i < centres.length; i++) {
        expect(centres[i], lessThan(centres[i - 1]));
      }
      final sprite = await TextSpriteRasterizer(engine: engine).rasterize(cueRequest(s, variant: CueLayoutVariant.karaokeHighlight));
      final xs = [for (final m in _meanX(sprite.glyphs!, sprite.width, l.glyphCount)) if (m != null) m];
      for (var i = 1; i < xs.length; i++) {
        expect(xs[i], lessThan(xs[i - 1]));
      }
    }, skip: hostSkip('DvHostHebrew'));
  });

  group('UI slices', () {
    test('rich and karaoke sprites: slices stop within 4 ms (deterministic clock)', () async {
      var now = 0;
      final engine = richEngine();
      final reqs = <SpriteRequest>[];
      final track = karaokeTrack();
      for (var i = 0; i < 24; i++) {
        final cue = SubtitleCue(id: ItemId('it_s$i'), start: 0, duration: 1000000, text: 'Cue $i مرحبا with words',
            spans: const [CueSpan(GraphemeRange(0, 3), CueStyleOverride(underline: true, highlight: Opt.value(0x80000000)))]);
        final (b, h) = _pair(cue, track);
        reqs
          ..add(b)
          ..add(h);
      }
      // Each prepare costs 900 µs of fake time; the clock also advances on every read.
      final pass = SpritePrepass(
        rasterizer: _FakeCostRasterizer(engine, () => now += 900),
        clockMicros: () => now += 1,
      );
      await pass.run(reqs, cacheDir: tmp.path);
      expect(pass.stats.rasterized, 48);
      expect(pass.stats.maxSliceMicros, lessThanOrEqualTo(4000), reason: '${pass.stats.sliceMicros}');
    });

    test('host wall clock: rich karaoke pre-pass slices stay around the 4 ms budget', () async {
      final engine = richEngine();
      final track = karaokeTrack();
      final reqs = <SpriteRequest>[];
      for (var i = 0; i < 40; i++) {
        final cue = SubtitleCue(id: ItemId('it_w$i'), start: 0, duration: 1000000, text: 'Line $i: sing along مرحبا ${'x' * (i % 7)}',
            spans: const [CueSpan(GraphemeRange(0, 4), CueStyleOverride(bold: true, color: 0xFF80FF80))]);
        final (b, h) = _pair(cue, track);
        reqs
          ..add(b)
          ..add(h);
      }
      // Warm-up (first-use font and pipeline costs are not per-slice work).
      await SpritePrepass(rasterizer: TextSpriteRasterizer(engine: richEngine())).run(reqs.take(4).toList(), cacheDir: '${tmp.path}/warm');
      final pass = SpritePrepass(rasterizer: TextSpriteRasterizer(engine: engine));
      await pass.run(reqs, cacheDir: tmp.path);
      final slices = List.of(pass.stats.sliceMicros)..sort();
      final median = slices[slices.length ~/ 2];
      // ignore: avoid_print
      print('AIS-13 rich pre-pass UI slices: n=${slices.length} median=$median µs max=${slices.last} µs');
      expect(median, lessThanOrEqualTo(_perfStrict ? 4000 : 4000 * _looseFactor));
      expect(math.max(1, slices.length), lessThan(reqs.length), reason: 'several sprites share a slice');
    });
  });
}

/// A rasterizer whose prepare advances a fake clock by a fixed cost.
final class _FakeCostRasterizer extends TextSpriteRasterizer {
  _FakeCostRasterizer(TextLayoutEngine engine, this.cost) : super(engine: engine);
  final void Function() cost;

  @override
  PreparedSprite prepare(SpriteRequest request, {int maxTextureSize = defaultMaxTextureSize, ui.Size? minExtent}) {
    final p = super.prepare(request, maxTextureSize: maxTextureSize, minExtent: minExtent);
    cost();
    return p;
  }
}
