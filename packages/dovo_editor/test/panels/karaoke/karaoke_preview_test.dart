// OWNER: AIS-20
//
// Karaoke settings reach the preview and the export (AI_STUDIO_PLAN AIS-20, D-68): projects built
// with the values the Karaoke sheet writes (`KaraokeEdits`, the same builders its controls use)
// render through the AIS-16 overlay harness (goldens, and the highlight colour present exactly
// when karaoke is on) and compile to export plans with a `#k` highlight layer per karaoke cue
// (none with karaoke off). Also pins the pure helpers: metrics neutrality, counts, the estimate
// composite and the loop target.

import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/panels/subtitles/karaoke_section.dart';
import 'package:dovo_editor/src/editor/preview/text_overlay_layer.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_core/plan.dart';
import 'package:dovo_render/plan.dart';

import '../../preview/rich_overlay/rich_overlay_support.dart';
import 'karaoke_rig.dart' show Kr, helloWords, karaokeLane, singWords;

const String _text = 'Sing along now';

/// The settings of a karaoke case, built as the sheet builds them.
KaraokeSettings _settings(KaraokeMode mode, {bool styled = false}) {
  var k = KaraokeEdits.mode(KaraokeSettings.off, mode);
  if (styled) {
    k = KaraokeEdits.highlightColor(k, 0xFF00E5FF);
    k = KaraokeEdits.glyphBackground(k, 0xCC1E3A8A);
    k = KaraokeEdits.outlineColor(k, 0xFFFF4081, _style);
  }
  return k;
}

const SubtitleStyle _style = SubtitleStyle(background: null, outline: StrokeStyle(widthPt: 3));

(EditProject, CueIds) _project(KaraokeSettings k) => cueProject(_text, extra: (ids) => [
      SetSubtitleStyle(ids.track, _style),
      SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.75)),
      if (k != KaraokeSettings.off) SetSubtitleKaraoke(ids.track, k),
      SetCueWords(ids.cue, singWords),
    ]);

bool _yellow(int r, int g, int b, int a) => a > 200 && r > 200 && g > 170 && b < 90;

bool _cyan(int r, int g, int b, int a) => a > 200 && r < 90 && g > 180 && b > 200;

int _count(List<int> rgba, bool Function(int r, int g, int b, int a) test) {
  var n = 0;
  for (var i = 0; i < rgba.length; i += 4) {
    if (test(rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3])) n++;
  }
  return n;
}

Future<List<int>> _pixels(EditProject p, TimeUs t) async {
  final image = await overlayImage(TextOverlayScene(richOverlayEngine()), p, t);
  final rgba = await rgbaOf(image);
  image.dispose();
  return rgba;
}

/// The export plan of [p] with a fake sprite manifest covering every request.
RenderPlan _exportPlan(EditProject p) {
  final canvas = p.settings.canvas.sizePx;
  final requests = collectSpriteRequests(p, canvas, 1);
  final manifest = SpriteManifest({
    for (final r in requests)
      r.key: SpriteFile(uri: 'file:///cache/dovo/editor/sprites/${r.key}.vsprite', sw: 400, sh: 80, sscale: r.scale, reveal: r.reveal),
  });
  return compilePlan(
    p,
    PlanTarget.export,
    MapPlanAssetResolver(originals: const {}),
    options: CompileOptions(stages: standardLoweringStages(sprites: manifest)),
  ).plan;
}

Set<String> _layerIds(RenderPlan plan) => {for (final l in plan.layers) l.id};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRichOverlayFonts);

  group('pure helpers', () {
    test('every edit is metrics-neutral, whatever the highlight held before', () {
      const preset = KaraokeSettings(
        mode: KaraokeMode.fill,
        highlight: CueStyleOverride(color: 0xFF00FF00, bold: true, sizeScale: 1.4, fontFamily: 'playfair', outline: Opt.off()),
      );
      for (final k in [
        KaraokeEdits.mode(preset, KaraokeMode.progressive),
        KaraokeEdits.highlightColor(preset, 0xFF112233),
        KaraokeEdits.glyphBackground(preset, 0x80000000),
        KaraokeEdits.outlineColor(preset, 0xFFFFFFFF, _style),
      ]) {
        expect(isMetricsNeutralHighlight(k.highlight), isTrue, reason: '$k');
      }
      expect(KaraokeEdits.mode(preset, KaraokeMode.progressive).highlight, const CueStyleOverride(color: 0xFF00FF00));
      expect(_settings(KaraokeMode.fill, styled: true).highlight, const CueStyleOverride(
        color: 0xFF00E5FF,
        highlight: Opt.value(0xCC1E3A8A),
        outline: Opt.value(StrokeStyle(color: 0xFFFF4081, widthPt: 3)),
      ));
    });

    test('the outline colour needs a track outline and keeps its width', () {
      final k = KaraokeEdits.outlineColor(KaraokeSettings.off, 0xFF123456, const SubtitleStyle());
      expect(k.highlight.outline.isInherit, isTrue);
      final k2 = KaraokeEdits.outlineColor(KaraokeSettings.off, 0xFF123456, const SubtitleStyle(outline: StrokeStyle(widthPt: 7)));
      expect(k2.highlight.outline.value, const StrokeStyle(color: 0xFF123456, widthPt: 7));
      expect(KaraokeEdits.outlineColor(k2, null, const SubtitleStyle(outline: StrokeStyle(widthPt: 7))).highlight.outline.isInherit, isTrue);
    });

    test('shown highlight colour falls back to the caption colour', () {
      expect(KaraokeEdits.shownHighlightColor(const SubtitleTrackData()), KaraokeSettings.defaultHighlight.color);
      expect(
        KaraokeEdits.shownHighlightColor(const SubtitleTrackData(style: SubtitleStyle(color: 0xFFABCDEF), karaoke: KaraokeSettings(highlight: CueStyleOverride.none))),
        0xFFABCDEF,
      );
    });

    test('counts per caption: timed, estimated, without timings', () {
      expect(KaraokeEdits.countsOf(karaokeLane()), const WordTimingCounts(timed: 1, estimated: 1, none: 3));
      expect(KaraokeEdits.countsOf(karaokeLane(cues: const [])).total, 0);
    });

    test('estimate missing timings: one composite of SetCueWords for the captions without words', () {
      final lane = karaokeLane();
      final c = KaraokeEdits.estimateMissing(lane)! as CompositeCommand;
      expect(c.label, 'Estimate word timings');
      expect([for (final x in c.commands) (x as SetCueWords).cue], [Kr.k3, Kr.k4, Kr.k5]);
      for (final x in c.commands.cast<SetCueWords>()) {
        final cue = lane.items.firstWhere((i) => i.id == x.cue) as SubtitleCue;
        expect(x.words, estimateWordTimings(cue.text, cue.duration));
      }
      final timed = karaokeLane(cues: [
        for (final cue in lane.items.cast<SubtitleCue>()) cue.words.isEmpty ? cue.copyWith(words: estimateWordTimings(cue.text, cue.duration)) : cue,
      ]);
      expect(KaraokeEdits.estimateMissing(timed), isNull);
    });

    test('loop target: the caption under the playhead, else the next, else the last', () {
      final lane = karaokeLane();
      expect(KaraokeEdits.loopCueOf(lane, 0)!.id, Kr.k1);
      expect(KaraokeEdits.loopCueOf(lane, 2 * us)!.id, Kr.k1);
      expect(KaraokeEdits.loopCueOf(lane, 3 * us)!.id, Kr.k2, reason: 'end is exclusive');
      expect(KaraokeEdits.loopCueOf(lane, 59 * us)!.id, Kr.k5);
      expect(KaraokeEdits.loopCueOf(karaokeLane(cues: const []), 0), isNull);
      expect(helloWords.last.estimated, isTrue);
    });
  });

  group('preview (AIS-16 harness)', () {
    test('karaoke off paints no highlight; progressive and fill light the words as they are spoken', () async {
      final (off, _) = _project(_settings(KaraokeMode.off));
      final (prog, _) = _project(_settings(KaraokeMode.progressive));
      final (fill, _) = _project(_settings(KaraokeMode.fill));
      expect(_count(await _pixels(off, 700000), _yellow), 0);
      final p1 = _count(await _pixels(prog, 300000), _yellow);
      final p2 = _count(await _pixels(prog, 700000), _yellow);
      expect(p1, greaterThan(0), reason: 'the first word is lit at its start');
      expect(p2, greaterThan(p1), reason: 'the second word lights at 0.6 s');
      final f1 = _count(await _pixels(fill, 200000), _yellow);
      final f2 = _count(await _pixels(fill, 400000), _yellow);
      expect(f2, greaterThan(f1), reason: 'fill sweeps across the word');
    });

    test('the highlight colour the sheet picks is the colour the preview paints', () async {
      final (styled, _) = _project(_settings(KaraokeMode.progressive, styled: true));
      final (plain, _) = _project(_settings(KaraokeMode.progressive));
      final a = await _pixels(styled, 1500000);
      final b = await _pixels(plain, 1500000);
      expect(_count(a, _cyan), greaterThan(0));
      expect(_count(a, _yellow), 0);
      expect(_count(b, _cyan), 0);
    });

    for (final (name, k, t) in [
      ('progressive', _settings(KaraokeMode.progressive), 700000),
      ('fill_styled', _settings(KaraokeMode.fill, styled: true), 900000),
    ]) {
      test('golden: $name', () async {
        final (p, _) = _project(k);
        final ui.Image image = await overlayImage(TextOverlayScene(richOverlayEngine()), p, t, scale: 0.5);
        await expectLater(image, matchesGoldenFile('goldens/karaoke_section_$name.png'));
        image.dispose();
      });
    }
  });

  group('export compile', () {
    test('a karaoke cue lowers a #k highlight layer; with karaoke off there is none', () {
      for (final mode in KaraokeMode.values) {
        final (p, ids) = _project(_settings(mode, styled: true));
        final layers = _layerIds(_exportPlan(p));
        expect(layers, contains(PlanIds.cue(ids.cue.value)), reason: mode.name);
        expect(layers.contains(PlanIds.karaoke(ids.cue.value)), mode != KaraokeMode.off, reason: mode.name);
      }
    });

    test('the highlight sprite request carries the sheet colour and the base metrics', () {
      final (p, ids) = _project(_settings(KaraokeMode.fill, styled: true));
      final rs = collectSpriteRequests(p, p.settings.canvas.sizePx, 1).where((r) => r.itemId == ids.cue.value).toList();
      expect(rs.map((r) => r.variant), [CueLayoutVariant.base, CueLayoutVariant.karaokeHighlight]);
      expect(rs.last.layoutSpec['color'], 0xFF00E5FF);
      expect(rs.last.reveal, isTrue);
    });
  });
}
