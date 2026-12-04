// OWNER: AIS-21
//
// Projects for the subtitle file v2 tests: a rich track that holds AIS-07's export sample (styles,
// speakers from the track's speaker table, karaoke words, RTL, emoji, escapes) and a translated
// Spanish track, plus readers for AIS-07's fixtures in dovo_editor_core.

import 'dart:io' show File;
import 'dart:typed_data';

import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/formats.dart';
import 'package:dovo_editor_core/model.dart';

/// Microseconds per second.
const int sec = 1000000;

/// AIS-07's v2 fixtures (`dovo_editor_core/test/fixtures/subtitles_v2/<name>`).
Uint8List coreFixture(String name) => File('../dovo_editor_core/test/fixtures/subtitles_v2/$name').readAsBytesSync();

/// AIS-07's option sets, by fixture stem (as `test/formats/subtitles_v2/export_sample.dart`).
const Map<String, SubtitleFileOptions> exportOptionSets = {
  'v1': SubtitleFileOptions.v1,
  'styling': SubtitleFileOptions(speakerNames: false, rtlMarks: false),
  'speakers': SubtitleFileOptions(keepStyling: false, speakerNames: true, rtlMarks: false),
  'karaoke': SubtitleFileOptions(keepStyling: false, speakerNames: false, karaokeTimings: true, rtlMarks: false),
  'rtl': SubtitleFileOptions(keepStyling: false, speakerNames: false, rtlMarks: true),
  'all': SubtitleFileOptions.all,
};

/// Track ids.
abstract final class V2 {
  static const TrackId main = TrackId('tr_main');
  static const TrackId rich = TrackId('tr_rich');
  static const TrackId spanish = TrackId('tr_es');
  static const TrackId plain = TrackId('tr_plain');
}

CueSpan _s(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);
CueWord _w(int s, int e, int t0Ms, int t1Ms) => CueWord(GraphemeRange(s, e), t0Ms * 1000, t1Ms * 1000);

const SpeakerId _anna = SpeakerId('sp_anna');
const SpeakerId _bob = SpeakerId('sp_bob');
const SpeakerId _dana = SpeakerId('sp_dana');

/// The speaker table of the rich track.
const List<Speaker> richSpeakers = [
  Speaker(id: _anna, name: 'Anna'),
  Speaker(id: _bob, name: 'Bob Smith', colorIndex: 1),
  Speaker(id: _dana, name: 'דנה', colorIndex: 2),
];

SubtitleCue _cue(String id, int startUs, int endUs, String text,
        {List<CueSpan> spans = const [], List<CueWord> words = const [], SpeakerId? speaker, CueOrigin origin = CueOrigin.manual}) =>
    SubtitleCue(
        id: ItemId(id), start: startUs, duration: endUs - startUs, text: text, spans: spans, words: words, speaker: speaker, origin: origin);

/// AIS-07's export sample as timeline cues (speaker ids resolved through [richSpeakers]).
final List<SubtitleCue> richCues = [
  _cue('cu_r1', 1 * sec, 3 * sec, 'Bold italic under red',
      spans: [
        _s(0, 4, const CueStyleOverride(bold: true)),
        _s(5, 11, const CueStyleOverride(italic: true, strike: true)),
        _s(12, 17, const CueStyleOverride(underline: true)),
        _s(18, 21, const CueStyleOverride(color: 0xFFFF0000, highlight: Opt.value(0x80000000))),
      ],
      words: [_w(0, 4, 0, 400), _w(5, 11, 400, 900), _w(12, 17, 1000, 1500), _w(18, 21, 1500, 2000)],
      speaker: _anna),
  _cue('cu_r2', 3500000, 5 * sec, 'Two <lines> & "more"\nsecond --> line',
      spans: [_s(0, 25, const CueStyleOverride(bold: true)), _s(25, 31, const CueStyleOverride(color: 0xFF00FF00))], speaker: _bob),
  _cue('cu_r3', 5 * sec, 6500000, 'שלום עולם\nhello', spans: [_s(5, 9, const CueStyleOverride(italic: true))], speaker: _dana),
  _cue('cu_r4', 7 * sec, 9 * sec, 'I love this 😍 👨‍👩‍👧‍👦',
      spans: [_s(12, 13, const CueStyleOverride(highlight: Opt.value(0xFFFFFF00)))],
      words: [_w(0, 1, 0, 300), _w(2, 6, 300, 800), _w(7, 11, 800, 1200), _w(12, 13, 1200, 1600), _w(14, 15, 1700, 1900)]),
  _cue('cu_r5', 10 * sec, 11 * sec, r'plain AT&T &amp; {\an8}'),
];

/// The rich track: the sample with its speaker table; [display] and [direction] drive the D-54
/// automatic defaults.
Track richTrack({SpeakerDisplay display = SpeakerDisplay.none, SubtitleDirection direction = SubtitleDirection.auto}) => Track(
      id: V2.rich,
      kind: TrackKind.subtitle,
      name: 'Rich',
      subtitle: SubtitleTrackData(language: 'en', speakers: richSpeakers, speakerDisplay: display, direction: direction),
      items: richCues,
    );

/// A provenance of a track translated from English into [target].
CaptionProvenance translatedFrom(String target) => CaptionProvenance(
      generator: 'translation',
      engineVersion: '1.9.4',
      modelId: 'whisper-base-q5_1',
      modelSha256: 'ab' * 32,
      language: 'en',
      languageDetected: false,
      segmentation: const SegmentationSettings(),
      scope: CaptionScopeData(),
      generatedAt: DateTime.utc(2026, 11, 1),
      translation: TranslationProvenance(
        sourceTrack: V2.rich,
        sourceLanguage: 'en',
        targetLanguage: target,
        provider: 'gemini',
        model: 'gemini-2.5-flash',
        contract: 'dv.translate.v1',
      ),
    );

/// A translated Spanish track ([language] null leaves only the provenance's target).
Track spanishTrack({String? language = 'es'}) => Track(
      id: V2.spanish,
      kind: TrackKind.subtitle,
      name: 'Rich ES',
      subtitle: SubtitleTrackData(language: language, burnIn: false, provenance: translatedFrom('es')),
      items: [
        _cue('cu_s1', 1 * sec, 3 * sec, 'Negrita y cursiva', spans: [_s(0, 7, const CueStyleOverride(bold: true))], origin: CueOrigin.translated),
        _cue('cu_s2', 4 * sec, 6 * sec, 'Hola', origin: CueOrigin.translated),
      ],
    );

/// A v1 track: `<i>`/`<b>` markup in the text, no spans.
Track plainTrack() => Track(
      id: V2.plain,
      kind: TrackKind.subtitle,
      name: 'Plain',
      subtitle: const SubtitleTrackData(language: 'fr'),
      items: [
        _cue('cu_p1', 0, 2 * sec, 'Une <i>phrase</i> en <b>gras</b>'),
        _cue('cu_p2', 3 * sec, 5 * sec, 'Deux\nlignes & <tag>'),
      ],
    );

MediaAsset _asset(String id) => MediaAsset(
      id: MediaId(id),
      kind: MediaKind.video,
      displayName: '$id.file',
      locator: AppRelativeLocator(AppRoot.support, 'dovo/editor/media/$id/file'),
      ownership: MediaOwnership.managedCopy,
      fingerprint: MediaFingerprint(sizeBytes: 1000, quickHash: id.padRight(40, '0')),
      probe: MediaProbe(kind: MediaKind.video, duration: 600 * sec, hasVideo: true, hasAudio: true, width: 1920, height: 1080),
      origin: MediaOrigin.files,
      addedAt: DateTime.utc(2026, 10, 1),
    );

/// "My Film": the main lane, then [tracks] (bottom to top; default rich, then Spanish on top).
EditProject v2Project({ProjectId id = const ProjectId('pr_v2'), List<Track>? tracks}) => EditProject(
      id: id,
      meta: ProjectMeta(name: 'My Film', createdAt: DateTime.utc(2026, 10, 1), updatedAt: DateTime.utc(2026, 10, 1)),
      timeline: Timeline(
        tracks: [
          Track(id: V2.main, kind: TrackKind.video, isMain: true, items: [
            MediaClip(id: const ItemId('it_main'), start: 0, duration: 60 * sec, media: const MediaId('m_a'), visual: const VisualProps()),
          ]),
          ...(tracks ?? [richTrack(), spanishTrack()]),
        ],
      ),
      pool: MediaPool({const MediaId('m_a'): _asset('m_a')}),
    );
