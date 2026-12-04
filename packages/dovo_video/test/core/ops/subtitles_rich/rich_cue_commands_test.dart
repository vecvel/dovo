// OWNER: AIS-05
//
// Span-aware subtitle commands and the rich cue / track commands (AI_STUDIO_PLAN AIS-05): a
// before/after golden for every command (applied results validate fully, the dry run agrees with
// the apply), including multi-cue edits, range splitting and merging of spans, word partitioning,
// the trim policy and locked rejection; plus checks of one history entry per command, undo
// identity, coalescing and literal tag-like text in cues without runs (D-53). Regenerate with
// `UPDATE_GOLDENS=1 flutter test test/core/ops/subtitles_rich` and review the diff.

import 'package:characters/characters.dart';
import 'package:test/test.dart';
import 'package:dovo_video/core/eval.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../framework/ops_support.dart';
import 'rich_fixtures.dart';

SubtitleCueDraft draft(int k0, int k1, String text, {List<CueSpan> spans = const [], List<CueWord> words = const []}) =>
    SubtitleCueDraft(TimeRange(f(k0), f(k1)), text, spans: spans, words: words);

final List<RichCase> textCases = [
  ('insert keeps unchanged styles and words', rich, SetCueText(id('a'), 'Hello brave new world')),
  ('replace a styled word', rich, SetCueText(id('a'), 'Hello bold world')),
  ('generated cue is marked edited', rich, SetCueText(id('g1'), 'Generated words there')),
  ('emoji mark survives an edit', rich, SetCueText(id('e'), 'Wave 👋 now!')),
  ('removing the emoji drops its mark', rich, SetCueText(id('e'), 'Wave now')),
  ('a cue without runs stays plain', rich, SetCueText(id('p'), 'Plain text')),
  ('locked lane', rich, SetCueText(id('l1'), 'Edited')),
];

final List<RichCase> splitCases = [
  ('rich: whitespace nearest the middle, words partitioned', rich, SplitCue(id('a'), f(30))),
  ('rich: text cut from the cursor', rich, SplitCue(id('a'), f(20), textSplit: 6)),
  ('rich: cursor inside a word cuts the word', rich, SplitCue(id('a'), f(25), textSplit: 8)),
  ('rich: override, speaker and spans on both halves', rich, SplitCue(id('b'), f(85))),
  ('rich: emoji marks partitioned, placement and emotion kept', rich, SplitCue(id('e'), f(145))),
  ('locked lane', rich, SplitCue(id('l1'), f(15))),
];

final List<RichCase> graphemeSplitCases = [
  ('time from the next word', rich, const SplitCueAtGrapheme(ItemId('a'), 6)),
  ('inside a word: the word is cut, time from the next one', rich, const SplitCueAtGrapheme(ItemId('a'), 8)),
  ('no word after k: proportional time', rich, const SplitCueAtGrapheme(ItemId('a'), 14)),
  ('no words: proportional time snapped to the grid', rich, const SplitCueAtGrapheme(ItemId('p'), 2)),
  ('emoji cue at the emoji', rich, const SplitCueAtGrapheme(ItemId('e'), 5)),
  ('generated halves are marked edited', rich, const SplitCueAtGrapheme(ItemId('g1'), 10)),
  ('k = 0 is refused', rich, const SplitCueAtGrapheme(ItemId('a'), 0)),
  ('k = length is refused', rich, const SplitCueAtGrapheme(ItemId('a'), 17)),
  ('a one-frame cue is refused', rich, const SplitCueAtGrapheme(ItemId('o'), 3)),
  ('a blank half is refused', rich, const SplitCueAtGrapheme(ItemId('s'), 4)),
  ('locked lane', rich, const SplitCueAtGrapheme(ItemId('l1'), 3)),
  ('not a cue', rich, const SplitCueAtGrapheme(ItemId('v'), 3)),
];

final List<RichCase> mergeCases = [
  ('spans and words offset', rich, MergeCues(ids(['a', 'b']))),
  ('rich and plain cues', rich, MergeCues(ids(['e', 'p']))),
  ('three cues, the trailing space trimmed', rich, MergeCues(ids(['p', 's', 'o']))),
  ('locked lane', rich, MergeCues(ids(['l1', 'a']))),
];

/// Cues without runs whose plain text holds literal tags (D-53 literal-tag rule, `"sp":[]`):
/// t [0,60) "type <b> to make bold text", u [60,90) "</b>".
EditProject literalTags() => project([
      lane('tr_main', TrackKind.video, [vclip('v', 0, 120)], main: true),
      richLane('tr_r1', [richCue('t', 0, 60, 'type <b> to make bold text'), richCue('u', 60, 30, '</b>')]),
    ]);

final List<RichCase> literalTagCases = [
  ('split at the middle keeps the literal tag', literalTags, SplitCue(id('t'), f(30))),
  ('split at the cursor keeps the literal tag', literalTags, SplitCue(id('t'), f(30), textSplit: 16)),
  ('merge counts and keeps the literal tags', literalTags, MergeCues(ids(['t', 'u']))),
  ('tag-only text is literal, not empty', literalTags, SetCueText(id('t'), '<b></b>')),
];

final List<RichCase> rangeCases = [
  ('move keeps relative word times', rich, SetCueRange(id('b'), f(65), f(95))),
  ('trim start drops and clamps words', rich, SetCueRange(id('a'), f(20), f(60))),
  ('trim end drops and clamps words', rich, SetCueRange(id('a'), f(0), f(40))),
  ('trim to inside one word', rich, SetCueRange(id('a'), f(22), f(30))),
  ('extend keeps the timeline positions', rich, SetCueRange(id('b'), f(65), f(110))),
  ('generated cue is marked edited', rich, SetCueRange(id('g1'), f(0), f(50))),
  ('locked lane', rich, SetCueRange(id('l1'), f(0), f(20))),
];

final List<RichCase> shiftCases = [
  ('words stay relative', rich, ShiftCues(r1, f(5))),
];

final List<RichCase> importCases = [
  (
    'rich drafts keep spans and words',
    rich,
    ImportSubtitles([
      draft(400, 460, 'Hello there', spans: const [CueSpan(GraphemeRange(6, 11), bold)], words: [
        word(0, 5, 0, 900000),
        word(6, 11, 1000000, 1900000),
      ]),
      draft(470, 500, 'Plain draft'),
    ], name: 'Rich'),
  ),
  (
    'cleaned text remaps the runs',
    rich,
    ImportSubtitles([
      draft(400, 460, '  Hi  \r\n\r\n there ', spans: const [CueSpan(GraphemeRange(2, 4), italic)], words: [
        word(2, 4, 0, 500000),
        word(9, 14, 600000, 1500000),
      ]),
    ], name: 'Clean'),
  ),
  (
    'invalid runs are dropped and clamped',
    rich,
    ImportSubtitles([
      draft(400, 430, 'Bad runs', spans: const [
        CueSpan(GraphemeRange(0, 3), CueStyleOverride(sizeScale: 9)),
        CueSpan(GraphemeRange(4, 40), bold),
      ], words: [
        word(0, 3, 0, 400000),
        word(2, 3, 500000, 600000),
        word(4, 8, 600000, 5000000),
      ]),
    ], name: 'Bad'),
  ),
  (
    'replace keeps the lane data',
    rich,
    ImportSubtitles([
      draft(0, 30, 'Replaced', words: [word(0, 8, 0, 900000)]),
    ], mode: SubtitleImportMode.replace, track: r2),
  ),
];

final List<RichCase> styleCases = [
  ('range inside a span splits it', rich, ApplyCueStyle(ids(['a']), red, range: const GraphemeRange(7, 9))),
  ('the same style next to a span merges', rich, ApplyCueStyle(ids(['a']), bold, range: const GraphemeRange(11, 17))),
  ('range across a span edge', rich, ApplyCueStyle(ids(['a']), italic, range: const GraphemeRange(3, 8))),
  ('cue-level override on several cues is one entry', rich, ApplyCueStyle(ids(['a', 'b', 'p']), const CueStyleOverride(sizeScale: 1.5))),
  ('override merges over the existing one', rich, ApplyCueStyle(ids(['b']), const CueStyleOverride(color: 0xFF00FF00, bold: true))),
  ('range clamped to each cue', rich, ApplyCueStyle(ids(['a', 'p']), const CueStyleOverride(underline: true), range: const GraphemeRange(0, 1000))),
  ('range past a short cue leaves it alone', rich, ApplyCueStyle(ids(['a', 'p']), red, range: const GraphemeRange(10, 12))),
  (
    'tri-state fields',
    rich,
    ApplyCueStyle(ids(['p']), const CueStyleOverride(highlight: Opt.off(), outline: Opt.value(StrokeStyle(widthPt: 4))),
        range: const GraphemeRange(0, 2)),
  ),
  ('generated cue is marked edited', rich, ApplyCueStyle(ids(['g1']), bold, range: const GraphemeRange(0, 9))),
  ('empty patch is a no-op', rich, ApplyCueStyle(ids(['a']), CueStyleOverride.none)),
  ('the same style again is a no-op', rich, ApplyCueStyle(ids(['a']), bold, range: const GraphemeRange(6, 11))),
  ('locked lane refuses the whole edit', rich, ApplyCueStyle(ids(['a', 'l1']), red)),
  ('sizeScale out of range', rich, ApplyCueStyle(ids(['a']), const CueStyleOverride(sizeScale: 4))),
  ('blank font', rich, ApplyCueStyle(ids(['a']), const CueStyleOverride(fontFamily: ' '))),
  ('empty range', rich, ApplyCueStyle(ids(['a']), red, range: const GraphemeRange(3, 3))),
  ('negative range', rich, ApplyCueStyle(ids(['a']), red, range: const GraphemeRange(-1, 3))),
  ('no cues', rich, ApplyCueStyle(const {}, red)),
  ('not a cue', rich, ApplyCueStyle(ids(['v']), red)),
];

final List<RichCase> clearCases = [
  ('range inside a span splits it', rich, ClearCueStyle(ids(['a']), range: const GraphemeRange(8, 10))),
  ('one field over a range', rich, ClearCueStyle(ids(['a', 'b']), range: const GraphemeRange(0, 100), fields: {CueStyleField.italic})),
  ('a field that is not set is a no-op', rich, ClearCueStyle(ids(['a']), range: const GraphemeRange(0, 17), fields: {CueStyleField.color})),
  ('cue-level override removed', rich, ClearCueStyle(ids(['a', 'b']))),
  ('override field cleared, the override left empty is removed', rich, ClearCueStyle(ids(['b']), fields: {CueStyleField.color})),
  ('generated cue is marked edited', rich,
      CompositeCommand('Style', [ApplyCueStyle(ids(['g1']), red), ClearCueStyle(ids(['g1']))])),
  ('locked lane', rich, ClearCueStyle(ids(['l1']), range: const GraphemeRange(0, 6))),
];

final List<RichCase> placementCases = [
  (
    'placement on several cues',
    rich,
    SetCuePlacement(ids(['a', 'b']), const CuePlacement(vertical: SubtitlePosition.top, x: 0.3, align: TextAlignH.left)),
  ),
  ('null returns to the track placement', rich, SetCuePlacement(ids(['e']), null)),
  ('an empty placement clears too', rich, SetCuePlacement(ids(['e']), const CuePlacement())),
  ('generated cue is marked edited', rich, SetCuePlacement(ids(['g1']), const CuePlacement(x: 0.5))),
  ('x out of range', rich, SetCuePlacement(ids(['a']), const CuePlacement(x: 0.99))),
  ('y out of range', rich, SetCuePlacement(ids(['a']), const CuePlacement(vertical: CustomSubtitlePosition(1.2)))),
  ('locked lane', rich, SetCuePlacement(ids(['l1']), const CuePlacement(x: 0.5))),
];

final List<RichCase> wordCases = [
  ('words on a plain cue', rich, SetCueWords(id('p'), [word(0, 5, 0, 900000)])),
  ('empty list clears', rich, SetCueWords(id('a'), const [])),
  ('generated cue is marked edited', rich, SetCueWords(id('g1'), [word(0, 9, 0, 1000000)])),
  ('the same words are a no-op', rich, SetCueWords(id('b'), [word(0, 6, 0, 400000), word(7, 11, 450000, 900000)])),
  ('overlapping ranges', rich, SetCueWords(id('a'), [word(0, 6, 0, 100), word(5, 8, 200, 300)])),
  ('overlapping times', rich, SetCueWords(id('a'), [word(0, 5, 0, 300), word(6, 8, 200, 400)])),
  ('beyond the duration', rich, SetCueWords(id('p'), [word(0, 5, 0, 1000001)])),
  ('beyond the text', rich, SetCueWords(id('p'), [word(0, 6, 0, 1000)])),
  ('empty time', rich, SetCueWords(id('p'), [word(0, 5, 500, 500)])),
  ('locked lane', rich, SetCueWords(id('l1'), [word(0, 6, 0, 1000)])),
];

const SubtitlePresetRef tiktok = SubtitlePresetRef(id: 'builtin.tiktokBold', builtIn: true, revision: 2);

final List<RichCase> trackCases = [
  ('karaoke progressive', rich, const SetSubtitleKaraoke(r1, KaraokeSettings(mode: KaraokeMode.progressive))),
  (
    'karaoke fill with a highlight',
    rich,
    const SetSubtitleKaraoke(r1, KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(color: 0xFF00FFFF, highlight: Opt.value(0x80000000)))),
  ),
  ('karaoke highlight out of range', rich, const SetSubtitleKaraoke(r1, KaraokeSettings(highlight: CueStyleOverride(sizeScale: 0.1)))),
  ('karaoke unchanged is a no-op', rich, const SetSubtitleKaraoke(r1, KaraokeSettings.off)),
  ('direction rtl', rich, const SetSubtitleDirection(r1, SubtitleDirection.rtl)),
  ('speaker display prefix and colour', rich, const SetSpeakerDisplay(r1, SpeakerDisplay.prefixAndColor)),
  ('emotion styles on', rich, const SetEmotionStyles(r1, true)),
  ('emotion styles already off is a no-op', rich, const SetEmotionStyles(r1, false)),
  ('locked lane', rich, const SetSubtitleDirection(rl, SubtitleDirection.ltr)),
  ('not a subtitle lane', rich, const SetEmotionStyles(TrackId('tr_main'), true)),
  (
    'preset applies every value as one entry',
    rich,
    const ApplySubtitlePreset(
      r1,
      style: SubtitleStyle(fontFamily: 'montserrat', fontSizePt: 56, bold: true, maxLines: 1, maxWidth: 0.8, letterSpacing: 2, lineHeight: 1.1),
      karaoke: KaraokeSettings(mode: KaraokeMode.progressive),
      position: CustomSubtitlePosition(0.62),
      speakerDisplay: SpeakerDisplay.color,
      emotionStyles: true,
      presetRef: tiktok,
    ),
  ),
  (
    'malformed preset ref',
    rich,
    const ApplySubtitlePreset(
      r1,
      style: SubtitleStyle(),
      karaoke: KaraokeSettings.off,
      position: SubtitlePosition.bottom,
      speakerDisplay: SpeakerDisplay.none,
      emotionStyles: false,
      presetRef: SubtitlePresetRef(id: 'bad id!'),
    ),
  ),
  (
    'preset style out of range',
    rich,
    const ApplySubtitlePreset(
      r1,
      style: SubtitleStyle(letterSpacing: 500),
      karaoke: KaraokeSettings.off,
      position: SubtitlePosition.bottom,
      speakerDisplay: SpeakerDisplay.none,
      emotionStyles: false,
      presetRef: tiktok,
    ),
  ),
  (
    'preset on a locked lane',
    rich,
    const ApplySubtitlePreset(
      rl,
      style: SubtitleStyle(),
      karaoke: KaraokeSettings.off,
      position: SubtitlePosition.top,
      speakerDisplay: SpeakerDisplay.none,
      emotionStyles: false,
      presetRef: tiktok,
    ),
  ),
  ('track style line height out of range', rich, const SetSubtitleStyle(r1, SubtitleStyle(lineHeight: 9))),
];

void main() {
  final golden = GoldenFile('test/core/ops/subtitles_rich/goldens/rich_cues.golden');
  tearDownAll(golden.save);

  group('SetCueText', () => richGoldenCases(golden, 'text', textCases));
  group('SplitCue', () => richGoldenCases(golden, 'split', splitCases));
  group('SplitCueAtGrapheme', () => richGoldenCases(golden, 'grapheme split', graphemeSplitCases));
  group('MergeCues', () => richGoldenCases(golden, 'merge', mergeCases));
  group('literal tags', () => richGoldenCases(golden, 'literal', literalTagCases));
  group('SetCueRange', () => richGoldenCases(golden, 'range', rangeCases));
  group('ShiftCues', () => richGoldenCases(golden, 'shift', shiftCases));
  group('ImportSubtitles', () => richGoldenCases(golden, 'import', importCases));
  group('ApplyCueStyle', () => richGoldenCases(golden, 'style', styleCases));
  group('ClearCueStyle', () => richGoldenCases(golden, 'clear', clearCases));
  group('SetCuePlacement', () => richGoldenCases(golden, 'placement', placementCases));
  group('SetCueWords', () => richGoldenCases(golden, 'words', wordCases));
  group('track settings', () => richGoldenCases(golden, 'track', trackCases));

  group('history', () {
    EditSession session() => EditSession(rich(), ids: SeededIdGenerator(41), clock: () => DateTime.utc(2026, 11, 22));

    test('every command is one entry and undo restores the exact snapshot', () {
      final commands = <EditCommand>[
        for (final (_, _, c) in [
          ...textCases, ...splitCases, ...graphemeSplitCases, ...mergeCases, ...rangeCases, ...importCases, //
          ...styleCases, ...clearCases, ...placementCases, ...wordCases, ...trackCases,
        ])
          c,
      ];
      var applied = 0;
      for (final c in commands) {
        final s = session();
        final before = s.committedProject;
        final out = s.apply(c);
        if (out.rejection != null || out.noop) {
          expect(s.history.length, 0, reason: '$c');
          continue;
        }
        applied++;
        expect(s.history.length, 1, reason: '$c');
        s.undo();
        expect(s.committedProject.timeline.tracks, before.timeline.tracks, reason: '$c');
        for (var i = 0; i < before.tracks.length; i++) {
          expect(identical(s.committedProject.tracks[i], before.tracks[i]), isTrue, reason: '$c lane $i');
        }
        s.redo();
        expect(s.committedProject.tracks, out.project.tracks, reason: '$c');
      }
      expect(applied, greaterThan(50));
    });

    test('live style edits with the coalesce key are one entry', () {
      final s = session();
      for (final c in [0xFF110000, 0xFF220000, 0xFF330000]) {
        s.apply(ApplyCueStyle(ids(['a']), CueStyleOverride(color: c), range: const GraphemeRange(0, 5)),
            coalesceKey: ApplyCueStyle.coalesceKey(id('a')));
      }
      expect(s.history.length, 1);
      expect(cueIn(s.project, 'a').spans.first.style.color, 0xFF330000);
      expect(ApplyCueStyle.coalesceKey(id('a')), 'cuestyle:a');
    });
  });

  group('span-aware rules', () {
    test('merge(split(c)) restores the spans, marks and words of a rich cue', () {
      for (final (cueId, k) in [('a', 6), ('a', 12), ('b', 7), ('e', 7)]) {
        final p = rich();
        final c0 = cueIn(p, cueId);
        final split = applyCommand(p, SplitCueAtGrapheme(id(cueId), k), ctx());
        expect(split.rejection, isNull, reason: '$cueId@$k');
        final right = split.selection!.primary!;
        final merged = applyCommand(split.project, MergeCues({id(cueId), right}), ctx());
        expect(merged.rejection, isNull);
        final c1 = cueIn(merged.project, cueId);
        expect(c1.text, c0.text, reason: '$cueId@$k');
        expect(c1.spans, c0.spans, reason: '$cueId@$k');
        expect(c1.emojiMarks, c0.emojiMarks, reason: '$cueId@$k');
        expect([for (final w in c1.words) w.range], [for (final w in c0.words) w.range], reason: '$cueId@$k');
        expect(c1.range, c0.range);
      }
    });

    test('word partitioning: every word lies inside its half in text and time', () {
      final p = rich();
      for (var k = 1; k < 17; k++) {
        final out = applyCommand(p, SplitCueAtGrapheme(id('a'), k), ctx());
        if (out.rejection != null) continue;
        expectValid(out.project, 'k=$k');
        final halves = cuesOf(out.project, r1).take(2).toList();
        for (final h in halves) {
          final n = h.text.characters.length;
          for (final w in h.words) {
            expect(w.range.end <= n && w.end <= h.duration, isTrue, reason: 'k=$k $w');
          }
        }
      }
    });

    test('split time: next word start, else proportional; snapped; both halves ≥ 1 frame', () {
      final p = rich();
      int splitFrame(String cue, int k) {
        final out = applyCommand(p, SplitCueAtGrapheme(id(cue), k), ctx());
        return rate.frameIndexOf(cueIn(out.project, cue).end);
      }

      expect(splitFrame('a', 6), rate.frameIndexNearest(700000));
      expect(splitFrame('a', 12), rate.frameIndexNearest(1300000));
      expect(splitFrame('a', 14), (60 * 14 / 17).round());
      expect(splitFrame('p', 1), 200 + 6);
      // Two-frame cue: always the middle frame.
      final two = project([
        lane('tr_main', TrackKind.video, [vclip('v', 0, 30)], main: true),
        richLane('tr_r1', [richCue('t', 0, 2, 'ab cd', words: [word(0, 2, 0, 1), word(3, 5, 2, 3)])]),
      ]);
      final out = applyCommand(two, const SplitCueAtGrapheme(ItemId('t'), 3), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      expect(rate.frameIndexOf(cueIn(out.project, 't').end), 1);
    });

    test('cues without runs keep tag-like text literal (D-53)', () {
      final p = literalTags();
      final split = applyCommand(p, SplitCue(id('t'), f(30)), ctx());
      expect(split.rejection, isNull);
      final cues = cuesOf(split.project, r1);
      expect(cues.map((c) => c.text).take(2), ['type <b> to', 'make bold text']);
      expect(cues.every((c) => c.spans.isEmpty), isTrue);
      final cursor = applyCommand(p, SplitCue(id('t'), f(30), textSplit: 16), ctx());
      expect(cuesOf(cursor.project, r1).map((c) => c.text).take(2), ['type <b> to make', 'bold text']);
      final merged = applyCommand(p, MergeCues(ids(['t', 'u'])), ctx());
      expect(cueIn(merged.project, 't').text, 'type <b> to make bold text </b>');
      expect(cueIn(merged.project, 't').spans, isEmpty);
      final tags = applyCommand(p, SetCueText(id('t'), '<b></b>'), ctx());
      expect(tags.rejection, isNull);
      expect(cueIn(tags.project, 't').text, '<b></b>');
      expect(applyCommand(p, SetCueText(id('t'), ' \n '), ctx()).rejection, const EmptyText());
    });

    test('a rich edit keeps the cue-level override, placement, emotion and speaker', () {
      final p = rich();
      final out = applyCommand(p, SetCueText(id('b'), 'Second line, edited'), ctx());
      final c = cueIn(out.project, 'b');
      expect(c.styleOverride, red);
      expect(c.speaker, anna.id);
      expect(c.spans, const [CueSpan(GraphemeRange(0, 6), italic)]);
      expect(c.words.first, word(0, 6, 0, 400000));
    });

    test('toString never shows cue text (rule 30)', () {
      for (final (_, _, c) in [...textCases, ...styleCases, ...wordCases, ...importCases]) {
        final s = c.toString();
        for (final secret in ['Hello', 'brave', 'Second', 'Wave', 'Plain', 'Generated', 'Replaced', 'there']) {
          expect(s.contains(secret), isFalse, reason: s);
        }
      }
    });
  });

  group('generic edits of rich cues', () {
    test('trimming the end drops the words left outside and clamps the rest', () {
      final out = applyCommand(rich(), TrimItem(id('a'), TrimEdge.end, f(40)), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      final c = cueIn(out.project, 'a');
      expect(c.duration, f(40));
      expect(c.words, [word(0, 5, 0, 600000), word(6, 11, 700000, 1200000), word(12, 17, 1300000, f(40), estimated: true)]);
      expect(c.spans, const [CueSpan(GraphemeRange(6, 11), bold)]);
      final shorter = applyCommand(rich(), TrimItem(id('a'), TrimEdge.end, f(20)), ctx());
      expect(cueIn(shorter.project, 'a').words, [word(0, 5, 0, 600000)]);
    });

    test('trimming the start keeps the words where they are on the timeline', () {
      final out = applyCommand(rich(), TrimItem(id('a'), TrimEdge.start, f(30)), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      final c = cueIn(out.project, 'a');
      expect(c.start, f(30));
      final cut = f(30);
      expect(c.words, [word(6, 11, 0, 1200000 - cut, estimated: true), word(12, 17, 1300000 - cut, 1900000 - cut)]);
    });

    test('a move keeps every rich field and the relative word times', () {
      final p = rich();
      final out = applyCommand(p, MoveItems(ids(['b']), f(10)), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      final before = cueIn(p, 'b');
      final c = cueIn(out.project, 'b');
      expect(c.start, f(80));
      expect(c.copyWith(start: before.start, duration: before.duration), before);
    });

    test('a cue moved to a lane without its speaker loses the speaker only', () {
      final p = rich();
      final out = applyCommand(p, MoveItems(ids(['b']), 0, toTrack: r2), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      final before = cueIn(p, 'b');
      final c = cueIn(out.project, 'b');
      expect(cuesOf(out.project, r2).map((x) => x.id), contains(id('b')));
      expect(c.speaker, isNull);
      expect(c, before.copyWith(speaker: null));
    });

    test('a new frame rate fits the words into the re-snapped cue', () {
      final p = project([
        lane('tr_main', TrackKind.video, [vclip('v', 0, 30)], main: true),
        richLane('tr_r1', [richCue('w', 0, 3, 'hi there', words: [word(0, 2, 0, 40000), word(3, 8, 50000, f(3))])]),
      ]);
      final out = applyCommand(p, const SetFrameRate(FrameRate.fps24), ctx());
      expect(out.rejection, isNull);
      expectValid(out.project);
      final c = cueIn(out.project, 'w');
      expect(c.duration, FrameRate.fps24.timeOfFrame(2));
      expect(c.words, [word(0, 2, 0, 40000), word(3, 8, 50000, c.duration, estimated: true)]);
    });

    test('duplicate and paste keep the rich fields; the speaker only where the lane has it', () {
      final p = rich();
      final before = cueIn(p, 'b');
      final dup = applyCommand(p, DuplicateItems(ids(['b'])), ctx());
      expect(dup.rejection, isNull);
      expectValid(dup.project);
      final copy = dup.project.index.item(dup.selection!.primary!)! as SubtitleCue;
      expect(copy.id, isNot(before.id));
      expect(copy.withId(before.id).copyWith(start: before.start, duration: before.duration), before);

      final payload = copyItems(p, ids(['b']));
      final same = applyCommand(p, PasteItems(payload, f(320), preferTrack: r1), ctx());
      expect(same.rejection, isNull);
      expectValid(same.project);
      final onR1 = cuesOf(same.project, r1).last;
      expect(onR1.speaker, anna.id);
      expect(onR1.spans, before.spans);
      expect(onR1.words, before.words);
      expect(onR1.styleOverride, red);

      final other = applyCommand(p, PasteItems(payload, f(320), preferTrack: r2), ctx());
      expect(other.rejection, isNull);
      expectValid(other.project);
      final onR2 = cuesOf(other.project, r2).last;
      expect(onR2.speaker, isNull);
      expect(onR2.spans, before.spans);
      expect(onR2.words, before.words);
      expect(onR2.styleOverride, red);
    });
  });
}
