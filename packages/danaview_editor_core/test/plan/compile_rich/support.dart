// OWNER: AIS-14
//
// Helpers of the AIS-14 lowering tests (rich cues, per-cue placement, karaoke highlight sprites):
// rich cue and subtitle track builders on top of CORE-31's lowering support, the projects of the
// compile goldens and of the `karaoke_cue.json` contract fixture, and the asset renaming that turns
// a compiled plan into the fixture's readable ids.

import 'dart:convert';
import 'dart:typed_data';

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';

import '../compile_lowering/lowering_support.dart';

export '../compile_lowering/lowering_support.dart';

/// The main video of every project here.
final MediaAsset videoA = asset('md_videoA00001', MediaKind.video);

/// A cue from frame [k0] to [k1] (30 fps) with rich fields.
SubtitleCue richCue(
  String id,
  int k0,
  int k1,
  String text, {
  List<CueWord> words = const [],
  List<CueSpan> spans = const [],
  CuePlacement? placement,
  SpeakerId? speaker,
}) =>
    SubtitleCue(
      id: ItemId(id),
      start: fr(k0),
      duration: fr(k1) - fr(k0),
      text: text,
      words: words,
      spans: spans,
      placement: placement,
      speaker: speaker,
    );

/// `Sing along now` (14 clusters): words "Sing" 0–0.5 s, "along" 0.6–1.2 s, "now" 1.3–1.9 s.
const String singText = 'Sing along now';

/// The words of [singText].
const List<CueWord> singWords = [
  CueWord(GraphemeRange(0, 4), 0, 500000),
  CueWord(GraphemeRange(5, 10), 600000, 1200000),
  CueWord(GraphemeRange(11, 14), 1300000, 1900000),
];

/// `مرحبا بالعالم` (13 clusters, Arabic, right to left): words 0–0.8 s and 0.9–1.8 s.
const String arabicText = 'مرحبا بالعالم';

/// The words of [arabicText].
const List<CueWord> arabicWords = [
  CueWord(GraphemeRange(0, 5), 0, 800000),
  CueWord(GraphemeRange(6, 13), 900000, 1800000),
];

/// The speaker of the prefix cases.
const Speaker anna = Speaker(id: SpeakerId('sp_anna'), name: 'ANNA', colorIndex: 2);

/// Subtitle track data with karaoke [mode].
SubtitleTrackData karaokeTrack(
  KaraokeMode mode, {
  SubtitlePosition position = SubtitlePosition.bottom,
  List<Speaker> speakers = const [],
  SpeakerDisplay speakerDisplay = SpeakerDisplay.none,
  SubtitleDirection direction = SubtitleDirection.auto,
  String? language,
  CueStyleOverride highlight = KaraokeSettings.defaultHighlight,
}) =>
    SubtitleTrackData(
      language: language,
      position: position,
      speakers: speakers,
      speakerDisplay: speakerDisplay,
      direction: direction,
      karaoke: KaraokeSettings(mode: mode, highlight: highlight),
    );

/// The block (plan px) of the burned layer [l] of [cue] on a track with [data], in a plan with
/// [k] plan px per project px: the sprite `base` minus API-04's raster margin on every side, as
/// `lowerCue` measures it (`cueBlockSizeOf`). Cues are placed by this block, like the preview.
Size2 cueLayerBlock(PlanLayer l, SubtitleCue cue, SubtitleTrackData data, {double k = 1, CanvasSpec canvas = const CanvasSpec()}) {
  final m2 = 2 * cueSpriteRasterMarginOf(cue, data, canvas) * k;
  return Size2(l.base!.w - m2, l.base!.h - m2);
}

/// A 4 s project: one main clip and the subtitle [tracks].
EditProject subtitleProject(List<Track> tracks, {ProjectSettings settings = const ProjectSettings()}) => project(
      [mainLane([clip('it_main0000001', 0, 120, 'md_videoA00001')]), ...tracks],
      assets: [videoA],
      settings: settings,
    );

/// The project of the `karaoke_cue.json` contract fixture on a 1280×720 canvas: a progressive
/// karaoke cue with a speaker prefix on the first subtitle track and a fill karaoke cue on the
/// second (so the fixture has `#c`/`#k` pairs at 30010/30011 and 30020/30021).
EditProject karaokeFixtureProject() => subtitleProject(
      [
        lane('tr_sub_karaoke', TrackKind.subtitle, [richCue('it_kcue0000001', 0, 60, singText, words: singWords, speaker: anna.id)],
            subtitle: karaokeTrack(KaraokeMode.progressive, speakers: const [anna], speakerDisplay: SpeakerDisplay.prefix)),
        lane('tr_sub_fill', TrackKind.subtitle, [
          richCue('it_kcue0000002', 60, 120, singText, words: singWords, placement: const CuePlacement(vertical: SubtitlePosition.top)),
        ], subtitle: karaokeTrack(KaraokeMode.fill)),
      ],
      settings: const ProjectSettings(canvas: CanvasSpec(baseShortSide: 720)),
    );

/// The readable asset ids and URIs of the contract fixture, by layer id.
const Map<String, (String, String)> fixtureSpriteNames = {
  'it_kcue0000001#c': ('sp_kcue0000001c', 'file:///cache/danaview/editor/sprites/kc01.vsprite'),
  'it_kcue0000001#k': ('sp_kcue0000001k', 'file:///cache/danaview/editor/sprites/kk01.vsprite'),
  'it_kcue0000002#c': ('sp_kcue0000002c', 'file:///cache/danaview/editor/sprites/kc02.vsprite'),
  'it_kcue0000002#k': ('sp_kcue0000002k', 'file:///cache/danaview/editor/sprites/kk02.vsprite'),
};

/// [plan] with its sprite assets renamed by [fixtureSpriteNames] (content-hash ids are not
/// readable in a hand-checked corpus), decoded and re-encoded so the result is canonical.
RenderPlan withFixtureSpriteNames(RenderPlan plan) {
  final json = jsonDecode(jsonEncode(PlanJson.encodePlan(plan))) as Map<String, Object?>;
  final assets = (json['assets']! as Map<String, Object?>).cast<String, Map<String, Object?>>();
  final renamed = <String, Object?>{};
  final byOld = <String, String>{};
  for (final l in (json['layers']! as List<Object?>).cast<Map<String, Object?>>()) {
    final names = fixtureSpriteNames[l['id']];
    if (names == null) continue;
    byOld[l['asset']! as String] = names.$1;
    l['asset'] = names.$1;
  }
  for (final e in assets.entries) {
    final id = byOld[e.key];
    if (id == null) {
      renamed[e.key] = e.value;
      continue;
    }
    final uri = fixtureSpriteNames.values.firstWhere((n) => n.$1 == id).$2;
    renamed[id] = {...e.value, 'uri': uri};
  }
  json['assets'] = renamed;
  return PlanJson.decodePlanBytes(Uint8List.fromList(utf8.encode(jsonEncode(json))));
}
