// OWNER: AIS-04
//
// Projects for the schema-2 codec tests (AI_STUDIO_PLAN D-52, D-53):
// - `richKitchenSinkProject` is a small hand-built project with a non-default value in every field
//   schema 2 adds (every style-override key in its inherit/off/value states, every placement form,
//   estimated and exact words, emotion, speakers, karaoke, direction, speaker display, emotion
//   styles, preset refs, the 1.2.0 subtitle style values, translation and AI-edit provenance) and
//   the literal-tag case; it is the source of `test/core/fixtures/projects/s2/rich_cues.body.json`;
// - `randomRichProject` is a CORE-08 random project with rich subtitle tracks (AIS-02 generator),
//   decorated by the CORE-22 decorator and widened to the codec edge cases the generator never
//   draws (empty override and placement, literal tags, unnormalized spans, non-default emotion
//   defaults), so the round-trip property covers every schema-2 key;
// - `withReservedKeys` adds the keys reserved for VED-15 (`ph`, `bt`, item `e`) and AIS-47
//   (`lane`) to an encoded body.

import 'dart:math';

import 'package:characters/characters.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../../support/random_project.dart';
import '../../support/codec_projects.dart';

final DateTime _t0 = DateTime.utc(2026, 10, 16, 12);

const SpeakerId _ana = SpeakerId('sp_ana000000001');
const SpeakerId _ben = SpeakerId('sp_ben000000001');

/// A small hand-built project with a non-default value in every schema-2 field.
EditProject richKitchenSinkProject() {
  const image = MediaId('md_image000001');
  final asset = MediaAsset(
    id: image,
    kind: MediaKind.image,
    displayName: 'Poster.png',
    locator: const AppRelativeLocator(AppRoot.support, 'dovo/editor/media/22/2222/Poster.png'),
    ownership: MediaOwnership.managedCopy,
    fingerprint: const MediaFingerprint(sizeBytes: 4096, quickHash: '2222222222222222222222222222222222222222'),
    probe: MediaProbe(kind: MediaKind.image, hasVideo: true, width: 1080, height: 1920),
    origin: MediaOrigin.library,
    addedAt: _t0,
  );

  final full = CueStyleOverride(
    fontFamily: 'lora',
    sizeScale: 1.5,
    bold: false,
    italic: true,
    underline: true,
    strike: true,
    color: 0xCC112233,
    highlight: const Opt<int>.off(),
    outline: const Opt<StrokeStyle>.value(StrokeStyle(color: 0xFF0000FF, widthPt: 3.5)),
    shadow: const Opt<ShadowStyle>.value(ShadowStyle()),
  );
  final cues = <SubtitleCue>[
    SubtitleCue(
      id: const ItemId('it_cue000000001'),
      start: 0,
      duration: 2000000,
      text: 'I love this 😍',
      origin: CueOrigin.translated,
      editedAfterGeneration: true,
      spans: [
        const CueSpan(GraphemeRange(0, 1), CueStyleOverride(bold: true, color: 0xFFFFD400)),
        CueSpan(const GraphemeRange(2, 6), full),
        const CueSpan(
          GraphemeRange(7, 11),
          CueStyleOverride(
              highlight: Opt<int>.value(0x80000000), outline: Opt<StrokeStyle>.off(), shadow: Opt<ShadowStyle>.off()),
        ),
      ],
      emojiMarks: const [GraphemeRange(12, 13)],
      styleOverride: const CueStyleOverride(sizeScale: 1.2, bold: false),
      placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5), x: 0.3, align: TextAlignH.center),
      words: const [
        CueWord(GraphemeRange(0, 1), 0, 180000),
        CueWord(GraphemeRange(2, 6), 200000, 600000, estimated: true)
      ],
      emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2, confidence: 0.82, source: EmotionSource.voice),
      speaker: _ana,
      label: 'Opening line',
    ),
    const SubtitleCue(
      id: ItemId('it_cue000000002'),
      start: 2000000,
      duration: 1500000,
      text: 'Literal <b>tags</b> stay text',
      origin: CueOrigin.imported,
      styleOverride: CueStyleOverride.none,
      placement: CuePlacement(vertical: SubtitlePosition.top),
      emotion: CueEmotion(label: EmotionLabel.neutral),
    ),
    const SubtitleCue(
      id: ItemId('it_cue000000003'),
      start: 3500000,
      duration: 1500000,
      text: 'Two\nlines 👨‍👩‍👧‍👦',
      origin: CueOrigin.generated,
      spans: [CueSpan(GraphemeRange(4, 9), CueStyleOverride(fontFamily: 'montserrat', underline: false))],
      placement: CuePlacement(vertical: SubtitlePosition.bottom, align: TextAlignH.right),
      emotion: CueEmotion(label: EmotionLabel.sarcasm, intensity: 3, confidence: 0.4, source: EmotionSource.text),
      speaker: _ben,
    ),
    const SubtitleCue(
      id: ItemId('it_cue000000004'),
      start: 5000000,
      duration: 1000000,
      text: 'Empty placement, <u>literal</u> and styled',
      spans: [CueSpan(GraphemeRange(0, 5), CueStyleOverride(color: 0xFF00FF00))],
      placement: CuePlacement(),
      words: [CueWord(GraphemeRange(0, 5), 0, 1000000)],
    ),
  ];

  final provenance = CaptionProvenance(
    generator: 'translation',
    engineVersion: '1.9.4',
    modelId: 'whisper-base-q5_1',
    modelSha256: 'ab' * 32,
    language: 'fr',
    languageDetected: false,
    segmentation: const SegmentationSettings(),
    scope: CaptionScopeData(),
    generatedAt: _t0,
    translation: const TranslationProvenance(
      sourceTrack: TrackId('tr_subs00000002'),
      sourceLanguage: 'en',
      targetLanguage: 'fr',
      provider: 'gemini',
      model: 'gemini-2.5-flash',
      contract: 'dv.translate.v1',
    ),
    aiEdits: [
      AiEditRecord(
          action: 'cleanup',
          provider: 'gemini',
          model: 'gemini-2.5-flash',
          contract: 'dv.cleanup.v1',
          at: _t0,
          accepted: 12,
          rejected: 2),
      AiEditRecord(
          action: 'emoji',
          provider: 'openai',
          model: 'gpt-x',
          contract: 'dv.emoji.v1',
          at: _t0.add(const Duration(minutes: 5))),
    ],
  );

  final rich = Track(
    id: const TrackId('tr_subs00000001'),
    kind: TrackKind.subtitle,
    name: 'Sous-titres',
    subtitle: SubtitleTrackData(
      language: 'fr',
      style: const SubtitleStyle(fontFamily: 'montserrat', underline: true, letterSpacing: 4.5, lineHeight: 1.35),
      provenance: provenance,
      speakers: const [Speaker(id: _ana, name: 'Ana', colorIndex: 2), Speaker(id: _ben, name: 'Ben')],
      karaoke: const KaraokeSettings(
        mode: KaraokeMode.fill,
        highlight: CueStyleOverride(bold: true, color: 0xFF00FFAA, highlight: Opt<int>.value(0x80000000)),
      ),
      direction: SubtitleDirection.ltr,
      speakerDisplay: SpeakerDisplay.prefixAndColor,
      emotionStyles: true,
      presetRef: const SubtitlePresetRef(id: 'ps_user01', revision: 3),
    ),
    items: cues,
  );
  final second = Track(
    id: const TrackId('tr_subs00000002'),
    kind: TrackKind.subtitle,
    subtitle: const SubtitleTrackData(
      language: 'he',
      karaoke: KaraokeSettings(mode: KaraokeMode.progressive),
      direction: SubtitleDirection.rtl,
      speakerDisplay: SpeakerDisplay.color,
      presetRef: SubtitlePresetRef(id: 'karaoke', builtIn: true),
    ),
    items: const [SubtitleCue(id: ItemId('it_cue000000005'), start: 0, duration: 1000000, text: 'שלום עולם')],
  );
  final third = Track(
    id: const TrackId('tr_subs00000003'),
    kind: TrackKind.subtitle,
    subtitle: const SubtitleTrackData(karaoke: KaraokeSettings(highlight: CueStyleOverride())),
  );

  return EditProject(
    id: const ProjectId('pr_richcues0001'),
    meta: ProjectMeta(name: 'Rich cues', createdAt: _t0, updatedAt: _t0),
    timeline: Timeline(
      tracks: [
        Track(
          id: const TrackId('tr_main00000001'),
          kind: TrackKind.video,
          isMain: true,
          items: [
            MediaClip(
              id: const ItemId('it_clip00000001'),
              start: 0,
              duration: 6000000,
              media: image,
              visual: VisualProps.neutral,
              keyframes: KeyframeSet({
                'transform.scale': KeyframeTrack(const [Keyframe(0, 1), Keyframe(1000000, 1.4)])
              }),
            ),
          ],
        ),
        Track(
          id: const TrackId('tr_text00000001'),
          kind: TrackKind.text,
          items: [
            TextItem(
              id: const ItemId('it_text00000001'),
              start: 0,
              duration: 2000000,
              text: 'Title',
              keyframes: KeyframeSet({
                'transform.position.x': KeyframeTrack(const [Keyframe(0, -0.5), Keyframe(500000, 0)])
              }),
            ),
          ],
        ),
        rich,
        second,
        third,
      ],
    ),
    pool: MediaPool({image: asset}),
  );
}

/// The keys reserved for VED-15 and AIS-47, added to an encoded [body] (a JSON tree): `e`, `ph`
/// and `bt` on the first clip of the first video track, `e` on the first text item and `lane` on
/// the first subtitle track (each only when that node exists). Neither this build nor a 1.1.x
/// build decodes them.
Map<String, Object?> withReservedKeys(Map<String, Object?> body) {
  final tracks = (body['tracks']! as List<Object?>).cast<Map<String, Object?>>();
  Map<String, Object?>? firstItem(String kind) {
    for (final t in tracks.where((t) => t['kind'] == kind)) {
      final items = t['items'] as List<Object?>?;
      if (items != null && items.isNotEmpty) return items.first! as Map<String, Object?>;
    }
    return null;
  }

  Map<String, Object?> insertBefore(Map<String, Object?> m, String key, Map<String, Object?> add) {
    final out = <String, Object?>{};
    for (final e in m.entries) {
      if (e.key == key) out.addAll(add);
      out[e.key] = e.value;
    }
    if (!out.keys.any(add.containsKey)) out.addAll(add);
    return out;
  }

  void replace(Map<String, Object?> old, Map<String, Object?> fresh) {
    old
      ..clear()
      ..addAll(fresh);
  }

  final clip = firstItem('video');
  if (clip != null) {
    replace(
      clip,
      insertBefore(clip, 'link', {
        'e': {
          'transform.scale': [
            [0, 0.25, 0.1, 0.25, 1],
          ],
        },
        'ph': {
          'v': 1,
          'adjust': {'exposure': 0.2},
          'crop': {'aspect': 'free'},
        },
        'bt': {
          'master': 0.7,
          'smoothing': 'medium',
          'subjects': [
            {
              'id': 0,
              'params': {'skin.smooth': 0.4},
            },
          ],
        },
      }),
    );
  }
  final text = firstItem('text');
  if (text != null) {
    replace(
      text,
      insertBefore(text, 'link', {
        'e': {
          'transform.position.x': [
            [0, 0.42, 0, 0.58, 1],
          ],
        },
      }),
    );
  }
  for (final t in tracks.where((t) => t['kind'] == 'subtitle').take(1)) {
    (t['sub']! as Map<String, Object?>)['lane'] = {'g': 'lg_conversation01', 'spk': _ana, 'i': 0};
  }
  return body;
}

/// Plain cue texts holding literal tags (the literal-tag rule).
const List<String> literalTagTexts = [
  'a <b>b</b> c',
  '<I>shout</I>',
  'x <u>y</u>',
  '</b> stray close',
  'nested <b><i>both</i></b>',
];

/// A CORE-08 random project with rich subtitle tracks for [seed] (see the file header).
EditProject randomRichProject(int seed, {int items = 60}) {
  final base = randomProject(seed, RandomProjectSpec(items: items, richCues: true));
  final decorated = decorate(base, seed);
  return _RichEdges(Random(seed * 31 + 7)).run(decorated);
}

final class _RichEdges {
  _RichEdges(this.r);
  final Random r;

  bool chance(double p) => r.nextDouble() < p;
  T pick<T>(List<T> xs) => xs[r.nextInt(xs.length)];

  EditProject run(EditProject p) => p.copyWith(
        timeline: p.timeline.copyWith(tracks: [
          for (final t in p.tracks)
            t.kind == TrackKind.subtitle
                ? t.copyWith(items: [for (final i in t.items) i is SubtitleCue ? cue(i) : i])
                : t,
        ]),
      );

  SubtitleCue cue(SubtitleCue c) {
    switch (r.nextInt(10)) {
      case 0:
        // A literal tag in plain text, no spans: written with "sp":[].
        return c.copyWith(text: pick(literalTagTexts), spans: const [], emojiMarks: const [], words: const []);
      case 1:
        // A literal tag next to real spans.
        final text = pick(literalTagTexts);
        final n = text.characters.length;
        return c.copyWith(
          text: text,
          spans: [CueSpan(GraphemeRange(0, n), const CueStyleOverride(italic: false))],
          emojiMarks: const [],
          words: const [],
        );
      case 2:
        return c.copyWith(styleOverride: CueStyleOverride.none, placement: const CuePlacement());
      case 3:
        return c.copyWith(emotion: const CueEmotion(label: EmotionLabel.anger));
      case 4:
        // Unnormalized and overlapping spans (the codec does not validate; repair() would).
        return c.copyWith(spans: const [
          CueSpan(GraphemeRange(3, 5), CueStyleOverride(strike: true)),
          CueSpan(GraphemeRange(0, 4), CueStyleOverride(strike: true)),
          CueSpan(GraphemeRange(4, 4), CueStyleOverride()),
        ]);
      default:
        return c;
    }
  }
}
