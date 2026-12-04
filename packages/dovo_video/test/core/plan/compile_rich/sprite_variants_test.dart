// OWNER: AIS-14
//
// Sprite variants of rich cues (AI_STUDIO_PLAN AIS-14, D-68, §3.4): a karaoke cue requests its
// base sprite and, right after it, the highlight variant (`reveal: true`, same raster scale,
// `variant` in the key); `contentFontsVersion` is 2; per-cue placement reaches the spec; the
// export blocks while any variant is missing; `#k` sits at the lane's z + 1.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:dovo_video/core/eval.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/plan.dart';
import 'package:dovo_render/plan.dart';

import 'support.dart';

const Size2 hd = Size2(1920, 1080);

List<SpriteRequest> requestsOf(EditProject p, {TextMetricsProvider? metrics, int maxTextureSize = defaultMaxTextureSize}) =>
    collectSpriteRequests(p, hd, 1, metrics: metrics, maxTextureSize: maxTextureSize);

EditProject karaokeProject({KaraokeMode mode = KaraokeMode.progressive, String text = singText, List<CueWord> words = singWords}) =>
    subtitleProject([
      lane('tr_sub_bottom', TrackKind.subtitle, [richCue('it_cue00000001', 0, 60, text, words: words)], subtitle: karaokeTrack(mode)),
    ]);

/// [json] without the paint-only fields the karaoke highlight may change.
Map<String, Object?> withoutPaint(Map<String, Object?> json) => {
      for (final e in json.entries)
        if (e.key != 'color' && e.key != 'runs') e.key: e.value,
      'runs': [
        for (final r in (json['runs']! as List<Object?>).cast<Map<String, Object?>>())
          {for (final e in r.entries) if (e.key != 'color' && e.key != 'highlight') e.key: e.value},
      ],
    };

void main() {
  test('contentFontsVersion is 3 (fonts downloaded on demand, system fallback) and every request carries it', () {
    expect(contentFontsVersion, 3);
    expect(requestsOf(karaokeProject()).map((r) => r.fontsVersion).toSet(), {3});
  });

  group('karaoke variants', () {
    for (final mode in [KaraokeMode.progressive, KaraokeMode.fill]) {
      test('${mode.name}: base then highlight, reveal only on the highlight, same scale, distinct keys', () {
        final rs = requestsOf(karaokeProject(mode: mode));
        expect(rs, hasLength(2));
        final (base, hl) = (rs[0], rs[1]);
        expect((base.itemId, hl.itemId), ('it_cue00000001', 'it_cue00000001'));
        expect((base.source, hl.source), (SpriteSource.cue, SpriteSource.cue));
        expect((base.variant, hl.variant), (CueLayoutVariant.base, CueLayoutVariant.karaokeHighlight));
        expect((base.reveal, hl.reveal), (false, true));
        expect(hl.scale, base.scale);
        expect(hl.key, isNot(base.key));
        expect(base, isNot(hl));
      });
    }

    test('the highlight spec is the base spec with the highlight paint (metrics fields identical)', () {
      final p = karaokeProject();
      final [base, hl] = requestsOf(p);
      final data = p.tracks.last.subtitle!;
      final cue = p.tracks.last.items.single as SubtitleCue;
      expect(base.layoutSpec, cueLayoutSpecOf(cue, data, p.settings.canvas).toJson());
      expect(hl.layoutSpec, cueLayoutSpecOf(cue, data, p.settings.canvas, variant: CueLayoutVariant.karaokeHighlight).toJson());
      expect(hl.layoutSpec['color'], KaraokeSettings.defaultHighlight.color);
      expect(withoutPaint(hl.layoutSpec), withoutPaint(base.layoutSpec));
    });

    test('a highlight with metrics fields (valid in the model) keeps only its paint fields', () {
      final p = subtitleProject([
        lane('tr_sub_bottom', TrackKind.subtitle, [richCue('it_cue00000001', 0, 60, singText, words: singWords)],
            subtitle: karaokeTrack(KaraokeMode.fill,
                highlight: const CueStyleOverride(color: 0xFF00FFFF, bold: true, sizeScale: 1.5, underline: true, outline: Opt.off()))),
      ]);
      final [base, hl] = requestsOf(p);
      expect(hl.layoutSpec['color'], 0xFF00FFFF);
      expect(withoutPaint(hl.layoutSpec), withoutPaint(base.layoutSpec));
      expect(metricsNeutralKaraoke(p.tracks.last.subtitle!).karaoke.highlight, const CueStyleOverride(color: 0xFF00FFFF));
    });

    test('the highlight takes the base raster scale even when the clamp reduces it', () {
      final [base, hl] = requestsOf(karaokeProject(), metrics: const FixedMetrics(Size2(3000, 200)), maxTextureSize: 2048);
      expect(base.scale, lessThan(1));
      expect(hl.scale, base.scale);
    });

    test('variant is part of the key; base keys keep the v1 formula', () {
      final p = karaokeProject();
      final spec = cueLayoutSpecOf(p.tracks.last.items.single as SubtitleCue, p.tracks.last.subtitle!, p.settings.canvas);
      final v1 = sha1
          .convert(utf8.encode(jsonEncode({
            'spec': spec.toJson(),
            'scale': 1.0,
            'canvas': [1920, 1080],
            'fontsVersion': 2,
            'reveal': true,
          })))
          .toString();
      expect(spriteKeyOf(spec, 1, 1920, 1080, 2, true), v1);
      expect(spriteKeyOf(spec, 1, 1920, 1080, 2, true, variant: CueLayoutVariant.karaokeHighlight), isNot(v1));
    });

    test('no highlight request when karaoke is off or nothing would ever be revealed', () {
      expect(requestsOf(karaokeProject(mode: KaraokeMode.off)).map((r) => r.variant), [CueLayoutVariant.base]);
      expect(requestsOf(karaokeProject(text: '', words: const [])).map((r) => r.variant), [CueLayoutVariant.base]);
      final data = karaokeTrack(KaraokeMode.fill);
      expect(cueKaraokeKeys(richCue('it_cue00000001', 0, 30, ''), data), isNull);
      expect(cueKaraokeKeys(richCue('it_cue00000001', 0, 30, 'Hi'), karaokeTrack(KaraokeMode.off)), isNull);
      expect(cueKaraokeKeys(richCue('it_cue00000001', 0, 30, 'Hi'), data)!.last.n, 2, reason: 'estimated words (D-69)');
    });

    test('text items never get variants', () {
      final p = project([
        mainLane([clip('it_main0000001', 0, 60, 'md_videoA00001')]),
        lane('tr_text', TrackKind.text, [textItem('it_title000001', 0, 30)]),
      ], assets: [videoA]);
      expect(requestsOf(p).single.variant, CueLayoutVariant.base);
    });
  });

  test('per-cue placement alignment reaches the sprite spec', () {
    final p = subtitleProject([
      lane('tr_sub_bottom', TrackKind.subtitle, [
        richCue('it_cue00000001', 0, 30, 'Left', placement: const CuePlacement(align: TextAlignH.left)),
        richCue('it_cue00000002', 30, 60, 'Track'),
      ], subtitle: const SubtitleTrackData()),
    ]);
    final rs = requestsOf(p);
    expect(rs.map((r) => r.layoutSpec['align']), ['left', 'center']);
    expect(rs[0].key, isNot(rs[1].key));
  });

  group('export', () {
    (ExportCompileResult, List<SpriteRequest>) exportWith(EditProject p, SpriteManifest Function(List<SpriteRequest> rs) manifest) {
      final s = ExportSettings();
      final rs = exportSpriteRequests(p, s);
      return (compileExport(p, s, manifest(rs), resolver: resolverFor(p), spriteRequests: rs), rs);
    }

    test('ready with every variant: #c at the lane z, #k at z + 1, validator clean', () {
      final (r, rs) = exportWith(karaokeProject(), fakeManifest);
      final plan = (r as ExportReady).plan;
      expect(rs, hasLength(2));
      expect(plan.layers.map((l) => (l.id, l.z)), [('it_main0000001#v', 10), ('it_cue00000001#c', 30010), ('it_cue00000001#k', 30011)]);
      expect(PlanValidator.validate(plan), isEmpty);
    });

    test('blocked when the highlight variant is missing', () {
      final (r, rs) = exportWith(karaokeProject(), (rs) => fakeManifest([rs.first]));
      expect(r, isA<ExportBlocked>());
      expect((r as ExportBlocked).missingSprites, [rs.last.key]);
    });

    test('blocked when the highlight file has no glyph map', () {
      final (r, rs) = exportWith(karaokeProject(), (rs) {
        final m = fakeManifest(rs);
        final hl = m[rs.last.key]!;
        return SpriteManifest({
          ...m.files,
          rs.last.key: SpriteFile(uri: hl.uri, sw: hl.sw, sh: hl.sh, sscale: hl.sscale, reveal: false),
        });
      });
      expect((r as ExportBlocked).missingSprites, [rs.last.key]);
    });

    test('blocked when the base variant is missing', () {
      final (r, rs) = exportWith(karaokeProject(), (rs) => fakeManifest([rs.last]));
      expect((r as ExportBlocked).missingSprites, [rs.first.key]);
    });
  });

  test('the lowering stage alone skips #k without a highlight file and never lowers #k without #c', () {
    final p = karaokeProject();
    final rs = requestsOf(p);
    CompiledPlan run(SpriteManifest m) => compilePlan(p, PlanTarget.export, resolverFor(p),
        options: CompileOptions(stages: [TextLoweringStage(sprites: m, requests: rs)]));
    expect(run(fakeManifest([rs.first])).plan.layers.map((l) => l.id), ['it_main0000001#v', 'it_cue00000001#c']);
    expect(run(fakeManifest([rs.last])).plan.layers.map((l) => l.id), ['it_main0000001#v']);
  });

  test('z: karaokeSub is +1 inside the subtitle band, distinct from the next lane', () {
    expect(PlanZ.karaokeSub, 1);
    expect(PlanZ.karaoke(30010), 30011);
    expect(PlanZ.of(band: PlanZ.subtitleBand, laneIndexInBand: 0, sub: PlanZ.karaokeSub), 30011);
    final lanes = planLanesOf(karaokeFixtureProject().tracks).where((l) => l.band == PlanZ.subtitleBand).toList();
    expect(lanes.map((l) => (l.z, l.karaokeZ)), [(30010, 30011), (30020, 30021)]);
    expect(PlanIds.karaoke('it_c'), 'it_c#k');
    expect(PlanIds.itemOf(PlanIds.karaoke('it_c')), 'it_c');
  });
}
