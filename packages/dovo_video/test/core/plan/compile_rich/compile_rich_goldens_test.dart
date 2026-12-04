// OWNER: AIS-14
// EXTENDED: AIS-12 (rtl_speaker_prefix golden: the prefix does not set the direction, D-56)
//
// Compile goldens of rich cues (AI_STUDIO_PLAN AIS-14, D-68, §3.4): a placed cue, a burned
// translated track, karaoke progressive and fill, a speaker prefix and RTL karaoke. Each case pins
// `compile(project) == goldens/<name>.json` byte for byte (canonical JSON), checks the lowering
// explicitly (placement by `cueAnchorOf` from the cue's block, i.e. the sprite minus its raster
// margin as the preview places it, `#k` at the lane's z + 1 with `karaokeRevealKeys` shifted to
// absolute µs) and validates the plan with CORE-29's validator.
//
// Regenerate after an intended change with `DOVO_UPDATE_GOLDENS=1 flutter test <this file>` and
// review the diff.

import 'dart:io';

import 'package:test/test.dart';
import 'package:dovo_video/core/eval.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/plan.dart';
import 'package:dovo_render/plan.dart';

import 'support.dart';

const double w = 1920;
const double h = 1080;

PlanLayer layer(RenderPlan p, String id) => p.layers.firstWhere((l) => l.id == id, orElse: () => fail('no layer $id'));

/// The `reveal` keys [cue] should get on a track with [data]: AIS-12's keys at absolute time.
List<AnimKey> expectedReveal(SubtitleCue cue, SubtitleTrackData data) =>
    [for (final k in karaokeRevealKeys(cue, data)) AnimKey(cue.start + k.t, k.n)];

/// The `#c`/`#k` pair of [cue] on a lane at [laneZ]: same time and centre, `#k` one z above with
/// the reveal channel and a glyph-map sprite.
void checkKaraokePair(RenderPlan p, SubtitleCue cue, SubtitleTrackData data, int laneZ) {
  final c = layer(p, PlanIds.cue(cue.id));
  final k = layer(p, PlanIds.karaoke(cue.id));
  expect((c.z, k.z), (laneZ, laneZ + PlanZ.karaokeSub));
  expect((k.t0, k.t1), (c.t0, c.t1));
  expect(k.xf, c.xf, reason: 'the highlight sits exactly over the base sprite');
  expect(k.base, c.base, reason: 'same metrics, same extent');
  expect(c.anim, isEmpty);
  expect(p.assets[k.asset]!.reveal, isTrue);
  expect(p.assets[c.asset]!.reveal, isNot(isTrue));
  expect(k.asset, isNot(c.asset));
  expect(k.anim.keys, [PlanChannels.reveal]);
  expect(k.anim[PlanChannels.reveal], expectedReveal(cue, data));
}

final class RichCase {
  RichCase(this.name, this.compile, this.check);
  final String name;
  final CompiledPlan Function() compile;
  final void Function(CompiledPlan c) check;
}

List<RichCase> cases() {
  final out = <RichCase>[];

  // --- Per-cue placement ---------------------------------------------------------------------
  final placedTop = richCue('it_cue00000001', 0, 30, 'Top left',
      placement: const CuePlacement(vertical: SubtitlePosition.top, x: 0.25, align: TextAlignH.left));
  final placedMiddle = richCue('it_cue00000002', 30, 60, 'Middle', placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5)));
  final placedEdge = richCue('it_cue00000003', 60, 90, 'Pushed in from the edge', placement: const CuePlacement(x: 1));
  final inherits = richCue('it_cue00000004', 90, 120, 'Track default');
  out.add(RichCase(
      'placed_cue',
      () => compileStd(
          subtitleProject([
            lane('tr_sub_bottom', TrackKind.subtitle, [placedTop, placedMiddle, placedEdge, inherits], subtitle: const SubtitleTrackData()),
          ]),
          PlanTarget.export), (c) {
    const data = SubtitleTrackData();
    final top = layer(c.plan, 'it_cue00000001#c');
    expect(top.xf.cx, 0.25 * w);
    expect(top.xf.cy! - cueLayerBlock(top, placedTop, data).height / 2, closeTo(0.06 * h, 1e-9), reason: 'top, 6% safe margin');
    final middle = layer(c.plan, 'it_cue00000002#c');
    expect((middle.xf.cx, middle.xf.cy), (null, null), reason: 'centred: the defaults are omitted');
    final edge = layer(c.plan, 'it_cue00000003#c');
    expect(edge.xf.cx! + cueLayerBlock(edge, placedEdge, data).width / 2, closeTo(w - 0.06 * w, 1e-9),
        reason: 'x = 1 is clamped into the safe area by the block, as the preview clamps it');
    final plain = layer(c.plan, 'it_cue00000004#c');
    expect(plain.xf.cx, isNull);
    expect(plain.xf.cy! + cueLayerBlock(plain, inherits, data).height / 2, closeTo(h - 0.06 * h, 1e-9), reason: 'as v1 placed it');
    for (final l in c.plan.layers) {
      expect(l.id.endsWith('#k'), isFalse, reason: 'karaoke is off');
    }
  }));

  // --- Translated track burned ---------------------------------------------------------------
  final frCue = richCue('it_cue00000002', 0, 60, 'Bonjour à tous');
  SubtitleTrackData? frData;
  out.add(RichCase('translated_track_burned', () {
    final source = lane('tr_sub_source', TrackKind.subtitle, [richCue('it_cue00000001', 0, 60, 'Good morning')],
        subtitle: const SubtitleTrackData(language: 'en', burnIn: false));
    final translated = lane('tr_sub_french', TrackKind.subtitle, [frCue],
        subtitle: frData = SubtitleTrackData(
          language: 'fr',
          position: SubtitlePosition.top,
          provenance: CaptionProvenance(
            generator: 'translation',
            engineVersion: '1.2.0',
            modelId: 'none',
            modelSha256: '00' * 32,
            language: 'fr',
            languageDetected: false,
            segmentation: const SegmentationSettings(),
            scope: CaptionScopeData(),
            generatedAt: when,
            schema: 2,
            translation: const TranslationProvenance(
              sourceTrack: TrackId('tr_sub_source'),
              sourceLanguage: 'en',
              targetLanguage: 'fr',
              provider: 'gemini',
              model: 'gemini-2.5-flash',
              contract: 'dv.translate.v1',
            ),
          ),
        ));
    return compileStd(subtitleProject([source, translated]), PlanTarget.export,
        output: const PlanOutputSpec(width: 1280, height: 720, fps: 30));
  }, (c) {
    expect(c.plan.layers.map((l) => l.id), ['it_main0000001#v', 'it_cue00000002#c'], reason: 'only the translation burns');
    final l = layer(c.plan, 'it_cue00000002#c');
    expect(l.z, 30020, reason: 'second subtitle lane');
    expect(l.xf.cy! - cueLayerBlock(l, frCue, frData!, k: 720 / h).height / 2, closeTo(0.06 * 720, 1e-9),
        reason: 'top on the 1280×720 output');
  }));

  // --- Karaoke progressive and fill ----------------------------------------------------------
  for (final mode in [KaraokeMode.progressive, KaraokeMode.fill]) {
    final data = karaokeTrack(mode);
    final cue = richCue('it_cue00000001', 30, 90, singText, words: singWords);
    out.add(RichCase(
        'karaoke_${mode.name}',
        () => compileStd(subtitleProject([lane('tr_sub_bottom', TrackKind.subtitle, [cue], subtitle: data)]), PlanTarget.export),
        (c) {
      checkKaraokePair(c.plan, cue, data, 30010);
      final reveal = layer(c.plan, 'it_cue00000001#k').anim[PlanChannels.reveal]!;
      final s = cue.start;
      if (mode == KaraokeMode.progressive) {
        expect(reveal, [
          AnimKey(s, 4),
          AnimKey(s + 599999, 4),
          AnimKey(s + 600000, 10),
          AnimKey(s + 1299999, 10),
          AnimKey(s + 1300000, 14),
        ], reason: 'steps [tw − 1 µs, n_prev], [tw, n_w] (D-68)');
      } else {
        expect(reveal, [
          AnimKey(s, 0),
          AnimKey(s + 500000, 4),
          AnimKey(s + 600000, 4),
          AnimKey(s + 1200000, 10),
          AnimKey(s + 1300000, 10),
          AnimKey(s + 1900000, 14),
        ], reason: 'linear ramps across each word (D-68)');
        expect(evaluateAnimKeys(reveal, s + 900000), closeTo(7, 1e-9), reason: 'halfway through "along"');
      }
    }));
  }

  // --- Speaker prefix ------------------------------------------------------------------------
  {
    final data = karaokeTrack(KaraokeMode.progressive, speakers: const [anna], speakerDisplay: SpeakerDisplay.prefixAndColor);
    final cue = richCue('it_cue00000001', 0, 60, singText, words: singWords, speaker: anna.id);
    out.add(RichCase(
        'speaker_prefix',
        () => compileStd(subtitleProject([lane('tr_sub_bottom', TrackKind.subtitle, [cue], subtitle: data)]), PlanTarget.export),
        (c) {
      checkKaraokePair(c.plan, cue, data, 30010);
      final reveal = layer(c.plan, 'it_cue00000001#k').anim[PlanChannels.reveal]!;
      expect(reveal.first, const AnimKey(0, 10), reason: '"ANNA: " (6 clusters) plus "Sing"');
      expect(reveal.last.v, 6 + 14);
    }));
  }

  // --- RTL karaoke ---------------------------------------------------------------------------
  {
    final data = karaokeTrack(KaraokeMode.fill, direction: SubtitleDirection.rtl, language: 'ar');
    final cue = richCue('it_cue00000001', 15, 75, arabicText, words: arabicWords);
    out.add(RichCase(
        'rtl_karaoke',
        () => compileStd(subtitleProject([lane('tr_sub_bottom', TrackKind.subtitle, [cue], subtitle: data)]), PlanTarget.export),
        (c) {
      checkKaraokePair(c.plan, cue, data, 30010);
      final s = cue.start;
      expect(layer(c.plan, 'it_cue00000001#k').anim[PlanChannels.reveal], [
        AnimKey(s, 0),
        AnimKey(s + 800000, 5),
        AnimKey(s + 900000, 5),
        AnimKey(s + 1800000, 13),
      ], reason: 'clusters in logical order; the rasterizer maps them to RTL glyphs');
    }));
  }
  // --- RTL cue with a Latin speaker prefix (EXTENDED: AIS-12) ------------------------------------
  // A diarized speaker keeps its Latin default name ("Speaker 1") on an Arabic cue of an `auto`
  // track: the cue text, not the prefix, sets the paragraph direction (D-56).
  {
    const speaker1 = Speaker(id: SpeakerId('sp_speaker1'), name: 'Speaker 1');
    final data = karaokeTrack(KaraokeMode.off, speakers: const [speaker1], speakerDisplay: SpeakerDisplay.prefix, language: 'ar');
    final cue = richCue('it_cue00000001', 0, 60, arabicText, speaker: speaker1.id);
    final project = subtitleProject([lane('tr_sub_bottom', TrackKind.subtitle, [cue], subtitle: data)]);
    out.add(RichCase('rtl_speaker_prefix', () => compileStd(project, PlanTarget.export), (c) {
      expect(c.plan.layers.map((l) => l.id), ['it_main0000001#v', 'it_cue00000001#c'], reason: 'karaoke is off');
      final [request] = collectSpriteRequests(project, const Size2(w, h), 1);
      final spec = request.layoutSpec;
      expect((spec['runs']! as List).map((r) => (r as Map)['text']).join(), 'Speaker 1: $arabicText');
      expect(spec['direction'], 'rtl', reason: 'the Latin prefix does not make the Arabic cue LTR');
    }));
  }
  return out;
}

void main() {
  final dir = Directory('test/core/plan/compile_rich/goldens');
  for (final k in cases()) {
    test(k.name, () {
      final c = k.compile();
      expect(c.violations(), isEmpty, reason: '${c.violations()}');
      k.check(c);
      final file = File('${dir.path}/${k.name}.json');
      final text = canonical(c.plan);
      if (updateGoldens || !file.existsSync()) {
        dir.createSync(recursive: true);
        file.writeAsStringSync(text);
        if (!updateGoldens) fail('golden ${file.path} was missing and has been written; rerun');
      }
      expect(text, file.readAsStringSync(), reason: 'golden ${k.name} differs (DOVO_UPDATE_GOLDENS=1 to accept)');
    });
  }
}
