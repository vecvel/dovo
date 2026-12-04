// OWNER: AIS-02
//
// Invariants I10 and I11 (AI_STUDIO_PLAN §3.3): one failing fixture per rule, each reported with
// its code, and a repair test per fixture whose output validates clean and names the fix. Then
// repair semantics: what is clamped, dropped, merged or kept.

import 'package:test/test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

const FrameRate rate = FrameRate.fps30;
TimeUs f(int k) => rate.timeOfFrame(k);
TimeUs frames(int k0, int n) => f(k0 + n) - f(k0);

final DateTime when = DateTime.utc(2026, 10, 16);

const SpeakerId spA = SpeakerId('sp_A1b2C3d4E5f6');
const SpeakerId spB = SpeakerId('sp_Z9y8X7w6V5u4');
const CueStyleOverride bold = CueStyleOverride(bold: true);
const CueStyleOverride italic = CueStyleOverride(italic: true);

/// 'I love this 😍': 13 graphemes, the emoji at 12; 45 frames = 1.5 s.
const String loveText = 'I love this 😍';

final MediaPool pool = MediaPool({
  const MediaId('md_video'): MediaAsset(
    id: const MediaId('md_video'),
    kind: MediaKind.video,
    displayName: 'video',
    locator: AppRelativeLocator(AppRoot.documents, 'media/md_video'),
    ownership: MediaOwnership.managedCopy,
    fingerprint: MediaFingerprint(sizeBytes: 10, quickHash: 'qv', duration: 60 * microsPerSecond),
    probe: MediaProbe(kind: MediaKind.video, duration: 60 * microsPerSecond, hasVideo: true, hasAudio: true, width: 1920, height: 1080),
    origin: MediaOrigin.files,
    addedAt: when,
  ),
});

CaptionProvenance provenance({int edits = 2}) => CaptionProvenance(
      generator: 'translation',
      engineVersion: '1.9.4',
      modelId: 'whisper-base-q5_1',
      modelSha256: 'ab' * 32,
      language: 'fr',
      languageDetected: false,
      segmentation: const SegmentationSettings(),
      scope: CaptionScopeData(),
      generatedAt: when,
      translation: const TranslationProvenance(
        sourceTrack: TrackId('tr_deletedSource'), // dangling on purpose: kept as history
        sourceLanguage: 'en',
        targetLanguage: 'fr',
        provider: 'gemini',
        model: 'gemini-2.5-flash',
        contract: 'dv.translate.v1',
      ),
      aiEdits: [
        for (var k = 0; k < edits; k++)
          AiEditRecord(action: 'a$k', provider: 'gemini', model: 'm', contract: 'dv.cleanup.v1', at: when.add(Duration(minutes: k)), accepted: k),
      ],
    );

/// The rich cue of the fixture: spans, an AI emoji mark, words, override, placement, emotion and
/// a speaker.
SubtitleCue richCue() => SubtitleCue(
      id: const ItemId('it_c1'),
      start: f(0),
      duration: frames(0, 45),
      text: loveText,
      origin: CueOrigin.translated,
      spans: const [CueSpan(GraphemeRange(2, 6), bold), CueSpan(GraphemeRange(7, 11), CueStyleOverride(color: 0xFFFFD400))],
      emojiMarks: const [GraphemeRange(12, 13)],
      words: const [
        CueWord(GraphemeRange(0, 1), 0, 180000),
        CueWord(GraphemeRange(2, 6), 200000, 600000),
        CueWord(GraphemeRange(7, 11), 600000, 900000, estimated: true),
        CueWord(GraphemeRange(12, 13), 900000, 1500000),
      ],
      styleOverride: const CueStyleOverride(sizeScale: 1.2, highlight: Opt.value(0x80000000), outline: Opt.off()),
      placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5), x: 0.4, align: TextAlignH.center),
      emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2, confidence: 0.82, source: EmotionSource.voice),
      speaker: spA,
    );

SubtitleTrackData richData() => SubtitleTrackData(
      language: 'fr',
      style: const SubtitleStyle(underline: true, letterSpacing: 4, lineHeight: 1.4),
      burnIn: false,
      provenance: provenance(),
      speakers: const [Speaker(id: spA, name: 'Anna', colorIndex: 1), Speaker(id: spB, name: 'Speaker 2', colorIndex: 2)],
      karaoke: const KaraokeSettings(mode: KaraokeMode.progressive),
      direction: SubtitleDirection.ltr,
      speakerDisplay: SpeakerDisplay.prefixAndColor,
      emotionStyles: true,
      presetRef: const SubtitlePresetRef(id: 'karaoke', builtIn: true, revision: 2),
    );

/// A valid base: a main video lane, a rich subtitle track (tr_sub) and a plain one (tr_plain).
EditProject base() => EditProject(
      id: const ProjectId('pr_rich'),
      meta: ProjectMeta(name: 'Rich', createdAt: when, updatedAt: when),
      timeline: Timeline(
        settings: const ProjectSettings(),
        tracks: [
          Track(id: const TrackId('tr_main'), kind: TrackKind.video, isMain: true, items: [
            MediaClip(id: const ItemId('it_v'), start: 0, duration: frames(0, 150), media: const MediaId('md_video'), visual: VisualProps.neutral),
          ]),
          Track(id: const TrackId('tr_sub'), kind: TrackKind.subtitle, subtitle: richData(), items: [
            richCue(),
            SubtitleCue(id: const ItemId('it_c2'), start: f(60), duration: frames(60, 30), text: 'Hello', speaker: spB),
          ]),
          Track(id: const TrackId('tr_plain'), kind: TrackKind.subtitle, subtitle: const SubtitleTrackData(), items: [
            SubtitleCue(id: const ItemId('it_c3'), start: f(0), duration: frames(0, 30), text: 'Plain cue'),
          ]),
        ],
      ),
      pool: pool,
    );

EditProject withTrack(EditProject p, String id, Track Function(Track) update) => p.copyWith(
      timeline: p.timeline.copyWith(tracks: [for (final t in p.tracks) t.id == TrackId(id) ? update(t) : t]),
    );

EditProject withData(EditProject p, SubtitleTrackData Function(SubtitleTrackData) update, [String track = 'tr_sub']) =>
    withTrack(p, track, (t) => t.copyWith(subtitle: update(t.subtitle!)));

EditProject withCue(EditProject p, SubtitleCue Function(SubtitleCue) update, [String id = 'it_c1']) => p.copyWith(
      timeline: p.timeline.copyWith(tracks: [
        for (final t in p.tracks)
          t.copyWith(items: [for (final i in t.items) i.id == ItemId(id) ? update(i as SubtitleCue) : i]),
      ]),
    );

EditProject cue(SubtitleCue Function(SubtitleCue) update) => withCue(base(), update);
EditProject data(SubtitleTrackData Function(SubtitleTrackData) update) => withData(base(), update);

/// (rule, broken project, expected code, expected repair warning code)
typedef Case = (String, EditProject Function(), ViolationCode, String);

const String cueFix = RepairCodes.richCueRepaired;
const String spkFix = RepairCodes.speakersRepaired;
const String trackFix = RepairCodes.tracksRepaired;

final List<Case> cases = [
  // I10 spans.
  ('span empty', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(3, 3), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('span reversed', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(6, 2), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('span beyond the text', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(10, 20), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('span before the text', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(-2, 3), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('spans overlap', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), bold), CueSpan(GraphemeRange(4, 8), italic)])), ViolationCode.cueSpansInvalid, cueFix),
  ('spans unsorted', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(7, 9), italic), CueSpan(GraphemeRange(2, 6), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('adjacent equal spans not merged', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 4), bold), CueSpan(GraphemeRange(4, 6), bold)])), ViolationCode.cueSpansInvalid, cueFix),
  ('span with an empty style', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), CueStyleOverride.none)])), ViolationCode.cueSpansInvalid, cueFix),
  ('span sizeScale above 3', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), CueStyleOverride(sizeScale: 3.5))])), ViolationCode.cueStyleInvalid, cueFix),
  ('span sizeScale NaN', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), CueStyleOverride(sizeScale: double.nan, bold: true))])), ViolationCode.cueStyleInvalid, cueFix),
  ('span colour beyond 32 bits', () => cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), CueStyleOverride(color: 0x1FFFFFFFF, bold: true))])), ViolationCode.cueStyleInvalid, cueFix),
  // I10 emoji marks.
  ('emoji mark beyond the text', () => cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(13, 14)])), ViolationCode.cueEmojiMarksInvalid, cueFix),
  ('emoji mark empty', () => cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(12, 12)])), ViolationCode.cueEmojiMarksInvalid, cueFix),
  ('emoji mark on a letter', () => cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(0, 1)])), ViolationCode.cueEmojiMarksInvalid, cueFix),
  ('emoji mark over a space and the emoji', () => cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(11, 13)])), ViolationCode.cueEmojiMarksInvalid, cueFix),
  ('emoji marks overlap', () => cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(12, 13), GraphemeRange(12, 13)])), ViolationCode.cueEmojiMarksInvalid, cueFix),
  // I10 words.
  ('word range beyond the text', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(12, 15), 0, 1000)])), ViolationCode.cueWordsInvalid, cueFix),
  ('word range empty', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(2, 2), 0, 1000)])), ViolationCode.cueWordsInvalid, cueFix),
  ('word ends after the cue', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), 0, 1500001)])), ViolationCode.cueWordsInvalid, cueFix),
  ('word starts before the cue', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), -10, 1000)])), ViolationCode.cueWordsInvalid, cueFix),
  ('word with start = end', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), 500, 500)])), ViolationCode.cueWordsInvalid, cueFix),
  ('words overlap in time', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), 0, 500000), CueWord(GraphemeRange(2, 6), 400000, 600000)])), ViolationCode.cueWordsInvalid, cueFix),
  ('words overlap in graphemes', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 4), 0, 100), CueWord(GraphemeRange(2, 6), 200, 300)])), ViolationCode.cueWordsInvalid, cueFix),
  ('words unsorted', () => cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(2, 6), 200, 300), CueWord(GraphemeRange(0, 1), 0, 100)])), ViolationCode.cueWordsInvalid, cueFix),
  // I10 cue override.
  ('empty cue override', () => cue((c) => c.copyWith(styleOverride: CueStyleOverride.none)), ViolationCode.cueStyleInvalid, cueFix),
  ('cue sizeScale below 0.5', () => cue((c) => c.copyWith(styleOverride: const CueStyleOverride(sizeScale: 0.2))), ViolationCode.cueStyleInvalid, cueFix),
  ('cue font id blank', () => cue((c) => c.copyWith(styleOverride: const CueStyleOverride(fontFamily: ' '))), ViolationCode.cueStyleInvalid, cueFix),
  ('cue highlight negative', () => cue((c) => c.copyWith(styleOverride: const CueStyleOverride(highlight: Opt.value(-1), bold: true))), ViolationCode.cueStyleInvalid, cueFix),
  // I10 placement.
  ('placement x above 0.95', () => cue((c) => c.copyWith(placement: const CuePlacement(x: 0.99))), ViolationCode.cuePlacementInvalid, cueFix),
  ('placement x below 0.05', () => cue((c) => c.copyWith(placement: const CuePlacement(x: 0.01, align: TextAlignH.left))), ViolationCode.cuePlacementInvalid, cueFix),
  ('placement custom y above 1', () => cue((c) => c.copyWith(placement: const CuePlacement(vertical: CustomSubtitlePosition(1.5)))), ViolationCode.cuePlacementInvalid, cueFix),
  ('placement custom y NaN', () => cue((c) => c.copyWith(placement: const CuePlacement(vertical: CustomSubtitlePosition(double.nan)))), ViolationCode.cuePlacementInvalid, cueFix),
  ('empty placement', () => cue((c) => c.copyWith(placement: const CuePlacement())), ViolationCode.cuePlacementInvalid, cueFix),
  // I10 emotion.
  ('emotion intensity 0', () => cue((c) => c.copyWith(emotion: const CueEmotion(label: EmotionLabel.anger, intensity: 0))), ViolationCode.cueEmotionInvalid, cueFix),
  ('emotion intensity 4', () => cue((c) => c.copyWith(emotion: const CueEmotion(label: EmotionLabel.anger, intensity: 4))), ViolationCode.cueEmotionInvalid, cueFix),
  ('emotion confidence above 1', () => cue((c) => c.copyWith(emotion: const CueEmotion(label: EmotionLabel.fear, confidence: 1.2))), ViolationCode.cueEmotionInvalid, cueFix),
  ('emotion confidence NaN', () => cue((c) => c.copyWith(emotion: const CueEmotion(label: EmotionLabel.fear, confidence: double.nan))), ViolationCode.cueEmotionInvalid, cueFix),
  // I11 speakers.
  ('speaker id without the sp_ prefix', () => data((d) => d.copyWith(speakers: [...d.speakers, const Speaker(id: SpeakerId('it_A1b2C3d4E5f6'), name: 'X')])), ViolationCode.speakersInvalid, spkFix),
  ('speaker id only the prefix', () => data((d) => d.copyWith(speakers: [...d.speakers, const Speaker(id: SpeakerId('sp_'), name: 'X')])), ViolationCode.speakersInvalid, spkFix),
  ('duplicate speaker ids', () => data((d) => d.copyWith(speakers: [...d.speakers, const Speaker(id: spA, name: 'Anna again')])), ViolationCode.speakersInvalid, spkFix),
  ('33 speakers', () => data((d) => d.copyWith(speakers: [...d.speakers, for (var k = 0; k < 31; k++) Speaker(id: SpeakerId('sp_extra${k.toString().padLeft(6, '0')}'), name: 'S$k')])), ViolationCode.speakersInvalid, spkFix),
  ('negative speaker colour index', () => data((d) => d.copyWith(speakers: [d.speakers.first, d.speakers.last.copyWith(colorIndex: -1)])), ViolationCode.speakersInvalid, spkFix),
  ('cue speaker not on its track', () => cue((c) => c.copyWith(speaker: const SpeakerId('sp_gone00000000'))), ViolationCode.cueSpeakerMissing, spkFix),
  ('cue speaker on a track without speakers', () => withCue(base(), (c) => c.copyWith(speaker: spA), 'it_c3'), ViolationCode.cueSpeakerMissing, spkFix),
  // I11 preset ref.
  ('preset ref with an empty id', () => data((d) => d.copyWith(presetRef: const SubtitlePresetRef(id: ''))), ViolationCode.presetRefInvalid, trackFix),
  ('preset ref id with spaces', () => data((d) => d.copyWith(presetRef: const SubtitlePresetRef(id: 'my preset'))), ViolationCode.presetRefInvalid, trackFix),
  ('preset ref id too long', () => data((d) => d.copyWith(presetRef: SubtitlePresetRef(id: 'p' * 65))), ViolationCode.presetRefInvalid, trackFix),
  ('preset ref negative revision', () => data((d) => d.copyWith(presetRef: const SubtitlePresetRef(id: 'karaoke', revision: -1))), ViolationCode.presetRefInvalid, trackFix),
  // I11 other track values.
  ('letter spacing 200', () => data((d) => d.copyWith(style: d.style.copyWith(letterSpacing: 200))), ViolationCode.subtitleTrackRichInvalid, trackFix),
  ('letter spacing NaN', () => data((d) => d.copyWith(style: d.style.copyWith(letterSpacing: double.nan))), ViolationCode.subtitleTrackRichInvalid, trackFix),
  ('line height 0.1', () => data((d) => d.copyWith(style: d.style.copyWith(lineHeight: 0.1))), ViolationCode.subtitleTrackRichInvalid, trackFix),
  ('karaoke highlight sizeScale 9', () => data((d) => d.copyWith(karaoke: const KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(sizeScale: 9, color: 0xFFFFFF00)))), ViolationCode.subtitleTrackRichInvalid, trackFix),
  ('51 AI edit records', () => data((d) => d.copyWith(provenance: provenance(edits: 51))), ViolationCode.subtitleTrackRichInvalid, trackFix),
];

/// Every I10/I11 code.
final Set<ViolationCode> richCodes = {
  for (final c in ViolationCode.values)
    if (c.invariant == Invariant.i10RichCues || c.invariant == Invariant.i11SubtitleTracks) c,
};

SubtitleCue cueOf(EditProject p, String id) =>
    p.tracks.expand((t) => t.items).whereType<SubtitleCue>().firstWhere((c) => c.id == ItemId(id));

SubtitleTrackData dataOf(EditProject p, [String id = 'tr_sub']) => p.tracks.firstWhere((t) => t.id == TrackId(id)).subtitle!;

void main() {
  test('the base fixture is valid, including a dangling translation source track', () {
    expect(validate(base()), isEmpty);
    expect(base().tracks.any((t) => t.id == const TrackId('tr_deletedSource')), isFalse);
  });

  test('the invariants are labelled I10 and I11', () {
    expect(Invariant.i10RichCues.label, 'I10');
    expect(Invariant.i11SubtitleTracks.label, 'I11');
  });

  test('every I10/I11 code has a fixture', () {
    expect({for (final c in cases) c.$3}, richCodes);
  });

  for (final (name, build, code, warning) in cases) {
    group(name, () {
      test('is reported as ${code.invariant.label} ${code.name} on its track', () {
        final v = validate(build());
        final hit = v.where((x) => x.code == code).toList();
        expect(hit, isNotEmpty, reason: v.join('\n'));
        expect(hit.every((x) => x.track != null), isTrue);
        // Rule 30: messages hold ids and numbers only, never cue text.
        for (final x in v) {
          expect(x.message, isNot(contains('love')));
          expect(x.message, isNot(contains('Hello')));
        }
      });

      test('repair validates clean and reports $warning', () {
        final (fixed, warnings) = repair(build(), ids: SeededIdGenerator(9));
        expect(validate(fixed), isEmpty, reason: validate(fixed).join('\n'));
        expect(warnings.map((w) => w.code), contains(warning), reason: warnings.join('\n'));
        final (again, more) = repair(fixed);
        expect(identical(again, fixed), isTrue);
        expect(more, isEmpty);
      });
    });
  }

  group('repair semantics', () {
    EditProject fixed(EditProject p) => repair(p, ids: SeededIdGenerator(3)).$1;

    test('overlapping spans: the earlier span wins and the later one is cut', () {
      final p = fixed(cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(2, 6), bold), CueSpan(GraphemeRange(4, 8), italic)])));
      expect(cueOf(p, 'it_c1').spans, const [CueSpan(GraphemeRange(2, 6), bold), CueSpan(GraphemeRange(6, 8), italic)]);
    });

    test('unsorted spans are sorted, adjacent equal spans merged, empty ones dropped', () {
      final p = fixed(cue((c) => c.copyWith(spans: const [
            CueSpan(GraphemeRange(4, 6), bold),
            CueSpan(GraphemeRange(9, 9), italic),
            CueSpan(GraphemeRange(2, 4), bold),
            CueSpan(GraphemeRange(7, 8), CueStyleOverride.none),
          ])));
      expect(cueOf(p, 'it_c1').spans, const [CueSpan(GraphemeRange(2, 6), bold)]);
    });

    test('a span beyond the text is clamped to the grapheme count', () {
      final p = fixed(cue((c) => c.copyWith(spans: const [CueSpan(GraphemeRange(10, 20), bold)])));
      expect(cueOf(p, 'it_c1').spans, const [CueSpan(GraphemeRange(10, 13), bold)]);
    });

    test('an out-of-range span size is clamped, a NaN one cleared', () {
      final p = fixed(cue((c) => c.copyWith(spans: const [
            CueSpan(GraphemeRange(0, 1), CueStyleOverride(sizeScale: 7)),
            CueSpan(GraphemeRange(2, 6), CueStyleOverride(sizeScale: double.nan, bold: true)),
          ])));
      expect(cueOf(p, 'it_c1').spans, const [
        CueSpan(GraphemeRange(0, 1), CueStyleOverride(sizeScale: 3)),
        CueSpan(GraphemeRange(2, 6), bold),
      ]);
    });

    test('emoji marks off emoji or beyond the text are dropped, valid ones kept', () {
      final p = fixed(cue((c) => c.copyWith(emojiMarks: const [GraphemeRange(0, 1), GraphemeRange(12, 13), GraphemeRange(12, 13), GraphemeRange(13, 15)])));
      expect(cueOf(p, 'it_c1').emojiMarks, const [GraphemeRange(12, 13)]);
    });

    test('word times are clamped to the cue; overlapping and empty words dropped', () {
      final p = fixed(cue((c) => c.copyWith(words: const [
            CueWord(GraphemeRange(0, 1), -5, 100000),
            CueWord(GraphemeRange(2, 6), 50000, 300000), // overlaps the first in time
            CueWord(GraphemeRange(7, 11), 400000, 900000, estimated: true),
            CueWord(GraphemeRange(12, 20), 1000000, 9000000),
            CueWord(GraphemeRange(5, 5), 0, 10),
          ])));
      expect(cueOf(p, 'it_c1').words, const [
        CueWord(GraphemeRange(0, 1), 0, 100000),
        CueWord(GraphemeRange(7, 11), 400000, 900000, estimated: true),
        CueWord(GraphemeRange(12, 13), 1000000, 1500000),
      ]);
    });

    test('a word entirely after the cue end is dropped', () {
      final p = fixed(cue((c) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), 1600000, 1700000)])));
      expect(cueOf(p, 'it_c1').words, isEmpty);
    });

    test('placement, override and emotion are clamped; empty ones cleared; other fields kept', () {
      final p = fixed(cue((c) => c.copyWith(
            placement: const CuePlacement(vertical: CustomSubtitlePosition(1.5), x: 0.99, align: TextAlignH.right),
            styleOverride: const CueStyleOverride(sizeScale: 0.1, fontFamily: ''),
            emotion: const CueEmotion(label: EmotionLabel.sadness, intensity: 7, confidence: -1),
          )));
      final c = cueOf(p, 'it_c1');
      expect(c.placement, const CuePlacement(vertical: CustomSubtitlePosition(1), x: 0.95, align: TextAlignH.right));
      expect(c.styleOverride, const CueStyleOverride(sizeScale: 0.5));
      expect(c.emotion, const CueEmotion(label: EmotionLabel.sadness, intensity: 3, confidence: 0));
      expect(c.spans, richCue().spans);
      expect(c.words, richCue().words);
      expect(c.speaker, spA);

      final cleared = fixed(cue((c) => c.copyWith(
            placement: const CuePlacement(vertical: CustomSubtitlePosition(double.nan)),
            styleOverride: const CueStyleOverride(fontFamily: ''),
            emotion: const CueEmotion(label: EmotionLabel.joy, confidence: double.nan),
          )));
      final d = cueOf(cleared, 'it_c1');
      expect(d.placement, isNull);
      expect(d.styleOverride, isNull);
      expect(d.emotion, isNull);
    });

    test('invalid, duplicate and excess speakers are dropped; cues of dropped speakers cleared', () {
      final p = fixed(data((d) => d.copyWith(speakers: [
            const Speaker(id: SpeakerId('bad'), name: 'X'),
            const Speaker(id: spA, name: 'Anna', colorIndex: -3),
            const Speaker(id: spA, name: 'Duplicate'),
            for (var k = 0; k < 40; k++) Speaker(id: SpeakerId('sp_more${k.toString().padLeft(7, '0')}'), name: 'S$k'),
          ])));
      final speakers = dataOf(p).speakers;
      expect(speakers, hasLength(maxSpeakersPerTrack));
      expect(speakers.first, const Speaker(id: spA, name: 'Anna', colorIndex: 0));
      expect(speakers.map((s) => s.id).toSet(), hasLength(maxSpeakersPerTrack));
      expect(cueOf(p, 'it_c1').speaker, spA);
      expect(cueOf(p, 'it_c2').speaker, isNull, reason: 'spB was dropped');
    });

    test('the oldest AI edit records beyond 50 are dropped', () {
      final p = fixed(data((d) => d.copyWith(provenance: provenance(edits: 53))));
      final edits = dataOf(p).provenance!.aiEdits;
      expect(edits, hasLength(maxAiEditRecords));
      expect(edits.first.action, 'a3');
      expect(edits.last.action, 'a52');
      expect(dataOf(p).provenance!.translation, provenance().translation);
    });

    test('a malformed preset ref is cleared; style values and the karaoke highlight are clamped', () {
      final p = fixed(data((d) => d.copyWith(
            presetRef: const SubtitlePresetRef(id: 'a b'),
            style: d.style.copyWith(letterSpacing: -50, lineHeight: double.nan),
            karaoke: const KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(sizeScale: 9, color: 0xFFFFFF00)),
          )));
      final d = dataOf(p);
      expect(d.presetRef, isNull);
      expect(d.style.letterSpacing, SubtitleStyle.minLetterSpacing);
      expect(d.style.lineHeight, SubtitleStyle.cueLineHeight);
      expect(d.karaoke, const KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(sizeScale: 3, color: 0xFFFFFF00)));
      expect(d.speakers, richData().speakers);
    });

    test('an off-grid cue is snapped and its words then fit the new duration', () {
      final p = fixed(cue((c) => c.copyWith(duration: frames(0, 45) - 7)));
      final c = cueOf(p, 'it_c1');
      expect(validate(p), isEmpty);
      expect(c.words.every((w) => w.end <= c.duration), isTrue);
    });

    test('an overlapping rich cue relocated by repair keeps a valid speaker or loses it', () {
      final p = withTrack(base(), 'tr_sub', (t) => t.copyWith(items: [
            ...t.items,
            richCue().withId(const ItemId('it_c4')).copyWith(start: f(30), duration: frames(30, 20), words: const []),
          ]..sort((a, b) => a.start.compareTo(b.start))));
      expect(validate(p).map((v) => v.code), contains(ViolationCode.itemsOverlap));
      final out = fixed(p);
      expect(validate(out), isEmpty, reason: validate(out).join('\n'));
      final moved = out.tracks.firstWhere((t) => t.items.any((i) => i.id == const ItemId('it_c4')));
      final c4 = cueOf(out, 'it_c4');
      expect(c4.speaker == null || moved.subtitle!.speakerById(c4.speaker!) != null, isTrue);
      expect(c4.spans, richCue().spans);
      expect(c4.emojiMarks, richCue().emojiMarks);
    });

    test('a rich cue whose duplicate id is renamed keeps its rich fields', () {
      final p = withTrack(base(), 'tr_plain', (t) => t.copyWith(items: [
            ...t.items,
            richCue().copyWith(start: f(60), duration: frames(60, 45), speaker: null),
          ]));
      final out = fixed(p);
      expect(validate(out), isEmpty);
      final renamed = out.tracks.firstWhere((t) => t.id == const TrackId('tr_plain')).items.last as SubtitleCue;
      expect(renamed.id, isNot(const ItemId('it_c1')));
      expect(renamed.spans, richCue().spans);
      expect(renamed.emojiMarks, richCue().emojiMarks);
      expect(renamed.emotion, richCue().emotion);
    });

    test('a cue on a dissolved link group keeps its rich fields', () {
      final p = cue((c) => c.copyWith(link: const LinkId('ln_lonely')));
      expect(validate(p).map((v) => v.code), contains(ViolationCode.linkInvalid));
      final c = cueOf(fixed(p), 'it_c1');
      expect(c.link, isNull);
      expect(c, richCue());
    });

    test('a valid rich project is returned identical with no warnings', () {
      final p = base();
      final (out, warnings) = repair(p);
      expect(identical(out, p), isTrue);
      expect(warnings, isEmpty);
    });
  });
}
