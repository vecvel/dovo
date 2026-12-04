// OWNER: AIS-06
//
// AI batch commands (AI_STUDIO_PLAN AIS-06): ApplyCueEdits (stale items skipped with notices, the
// rest atomic, the AiEditRecord appended), AddDerivedSubtitleTrack (position directly above the
// source, language, burn-in off, provenance, source untouched), SetTrackSpeakers / AssignSpeaker,
// RemoveEmojis (counts, empty-cue deletion), the generated-caption commands carrying words and
// spans, locked lanes rejected as data, one history entry each with exact undo, and the dry run
// agreeing with the apply.

import 'package:test/test.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../framework/ops_support.dart';
import '../subtitles_rich/rich_fixtures.dart' show richCue, richLane, word, bold, italic, red;

const TrackId gen = TrackId('tr_gen');
const TrackId man = TrackId('tr_man');
const TrackId lck = TrackId('tr_lock');

const Speaker anna = Speaker(id: SpeakerId('sp_anna'), name: 'Anna', colorIndex: 1);
const Speaker ben = Speaker(id: SpeakerId('sp_ben'), name: 'Ben', colorIndex: 2);

final CaptionProvenance whisper = CaptionProvenance(
  generator: 'whisper.cpp',
  engineVersion: '1.9.4',
  modelId: 'whisper-base-q5_1',
  modelSha256: 'abc123',
  language: 'en',
  languageDetected: true,
  languageConfidence: 0.92,
  segmentation: const SegmentationSettings(),
  scope: CaptionScopeData(),
  transcriptKeys: const ['tk1'],
  generatedAt: DateTime.utc(2026, 11, 1),
);

final AiEditRecord cleanupRecord = AiEditRecord(
  action: 'cleanup',
  provider: 'openai',
  model: 'gpt-x',
  contract: 'dv.cleanup.v1',
  at: DateTime.utc(2026, 11, 22),
  accepted: 2,
  rejected: 1,
);

const TranslationProvenance toSpanish = TranslationProvenance(
  sourceTrack: gen,
  sourceLanguage: 'en',
  targetLanguage: 'es',
  provider: 'openai',
  model: 'gpt-x',
  contract: 'dv.translate.v1',
);

ItemId id(String s) => ItemId(s);

/// Main lane; `tr_gen` (generated, whisper provenance, speakers Anna and Ben):
/// * g1 [0,60) "Hello brave world", "brave" bold, three words;
/// * g2 [70,100) "I love this 😍", the emoji AI-marked, speaker Anna, joyful;
/// * g3 [130,160) "🎉", AI-marked (empty once removed);
/// * g4 [200,230) "Party 🎉 time 👍", typed emoji (no marks);
/// `tr_man` (manual, no provenance): m1 [0,30) "Plain". `tr_lock` (locked): l1 [0,30) "Locked 🎉".
EditProject fixture() => project([
      lane('tr_main', TrackKind.video, [vclip('v', 0, 400)], main: true),
      richLane('tr_gen', [
        richCue('g1', 0, 60, 'Hello brave world',
            origin: CueOrigin.generated,
            spans: const [CueSpan(GraphemeRange(6, 11), bold)],
            words: [word(0, 5, 0, 600000), word(6, 11, 700000, 1200000), word(12, 17, 1300000, 1900000)]),
        richCue('g2', 70, 30, 'I love this 😍',
            origin: CueOrigin.generated,
            marks: const [GraphemeRange(12, 13)],
            speaker: anna.id,
            emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2, confidence: 0.8, source: EmotionSource.text)),
        richCue('g3', 130, 30, '🎉', origin: CueOrigin.generated, marks: const [GraphemeRange(0, 1)]),
        richCue('g4', 200, 30, 'Party 🎉 time 👍', origin: CueOrigin.generated),
      ], data: SubtitleTrackData(language: 'en', provenance: whisper, speakers: const [anna, ben], burnIn: true)),
      richLane('tr_man', [richCue('m1', 0, 30, 'Plain')]),
      richLane('tr_lock', [richCue('l1', 0, 30, 'Locked 🎉')], locked: true),
    ]);

SubtitleCue cueIn(EditProject p, String cueId) => p.index.item(ItemId(cueId)) as SubtitleCue;

Track laneOf(EditProject p, TrackId t) => p.tracks.firstWhere((l) => l.id == t);

List<SubtitleCue> cuesOf(EditProject p, TrackId t) => laneOf(p, t).items.whereType<SubtitleCue>().toList();

String hashOf(EditProject p, String cueId) => cueContentHash(cueIn(p, cueId));

/// Applies [c] to [p], checks the dry run agrees and the result validates; returns the outcome.
EditOutcome run(EditProject p, EditCommand c) {
  final out = applyCommand(p, c, ctx());
  final dry = dryRun(p, c, ctx());
  expect(dry.rejection, out.rejection, reason: '$c dry run');
  if (out.rejection == null && !out.noop) expectValid(out.project, '$c');
  return out;
}

ApplyCueEdits cleanupOf(EditProject p) => ApplyCueEdits(
      gen,
      [
        CueEdit(id('g1'), baseHash: hashOf(p, 'g1'), text: 'Hello, brave world'),
        CueEdit(id('g2'), baseHash: hashOf(p, 'g2'), text: 'I really love this 😍'),
      ],
      record: cleanupRecord,
    );

AddDerivedSubtitleTrack translationOf(EditProject p) => AddDerivedSubtitleTrack(
      sourceTrack: gen,
      name: 'Captions (Spanish)',
      cues: [
        DerivedCueDraft(TimeRange(f(0), f(60)), 'Hola mundo valiente', words: [word(0, 4, 0, 900000, estimated: true)]),
        DerivedCueDraft(TimeRange(f(70), f(100)), 'Me encanta esto 😍',
            speaker: anna.id,
            styleOverride: red,
            placement: const CuePlacement(x: 0.4),
            emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2, confidence: 0.8)),
      ],
      data: laneOf(p, gen).subtitle!.copyWith(speakers: const []),
      translation: toSpanish,
      at: DateTime.utc(2026, 11, 22, 10),
    );

void main() {
  group('cueContentHash', () {
    test('is stable, 16 hex digits, and changes with each content field only', () {
      final p = fixture();
      final g2 = cueIn(p, 'g2');
      final h = cueContentHash(g2);
      expect(h, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(cueContentHash(g2), h);
      // A pinned value (FNV-1a 64 checked independently): the hash is persisted in suggestion
      // sidecars, so it must never drift.
      expect(cueContentHash(const SubtitleCue(id: ItemId('x'), start: 0, duration: 1000, text: 'Hi')), '11f4ffbe6a9e3b0f');
      // Timing, id and placement are not content.
      expect(cueContentHash(g2.copyWith(start: g2.start + 1000)), h);
      expect(cueContentHash(g2.copyWith(placement: const CuePlacement(x: 0.3))), h);
      expect(cueContentHash(g2.withId(id('other'))), h);
      for (final changed in [
        g2.copyWith(text: 'I love this 😍!'),
        g2.copyWith(spans: const [CueSpan(GraphemeRange(0, 1), bold)]),
        g2.copyWith(emojiMarks: const []),
        g2.copyWith(styleOverride: red),
        g2.copyWith(words: [word(0, 1, 0, 1000)]),
        g2.copyWith(emotion: null),
        g2.copyWith(emotion: g2.emotion!.copyWith(intensity: 3)),
        g2.copyWith(speaker: ben.id),
        g2.copyWith(speaker: null),
      ]) {
        expect(cueContentHash(changed), isNot(h));
      }
    });
  });

  group('ApplyCueEdits', () {
    test('a group applies as one edit, remaps runs, marks generated cues edited and records the group', () {
      final p = fixture();
      final out = run(p, cleanupOf(p));
      expect(out.rejection, isNull);
      expect(out.notices, isEmpty);
      final g1 = cueIn(out.project, 'g1');
      expect(g1.text, 'Hello, brave world');
      expect(g1.spans, const [CueSpan(GraphemeRange(7, 12), bold)]);
      expect(g1.words.map((w) => w.range), containsAll(const [GraphemeRange(7, 12), GraphemeRange(13, 18)]));
      expect(g1.words.where((w) => w.range == const GraphemeRange(7, 12)).single.start, 700000);
      expect(g1.editedAfterGeneration, isTrue);
      final g2 = cueIn(out.project, 'g2');
      expect(g2.text, 'I really love this 😍');
      expect(g2.emojiMarks, const [GraphemeRange(19, 20)]);
      expect(g2.speaker, anna.id);
      final prov = laneOf(out.project, gen).subtitle!.provenance!;
      expect(prov.aiEdits, [cleanupRecord]);
      expect(prov.copyWith(aiEdits: const []), whisper);
      expect(cueIn(out.project, 'g3'), cueIn(p, 'g3'));
    });

    test('stale and deleted cues are skipped with a notice; the rest apply', () {
      final p0 = fixture();
      final edits = cleanupOf(p0);
      // The user edits g2 after the suggestion was made, and deletes g4.
      final p1 = applyCommand(p0, SetCueText(id('g2'), 'I love that 😍'), ctx()).project;
      final p = applyCommand(p1, DeleteCues({id('g4')}), ctx()).project;
      final withDeleted = ApplyCueEdits(gen, [
        ...edits.edits,
        CueEdit(id('g4'), baseHash: hashOf(p0, 'g4'), text: 'Party time'),
      ], record: cleanupRecord);
      final out = run(p, withDeleted);
      expect(out.rejection, isNull);
      expect(out.notices, [
        EditNotice(AiCueNoticeCodes.staleSkipped, items: {id('g2'), id('g4')}, count: 2),
      ]);
      expect(cueIn(out.project, 'g1').text, 'Hello, brave world');
      expect(cueIn(out.project, 'g2').text, 'I love that 😍');
      expect(laneOf(out.project, gen).subtitle!.provenance!.aiEdits, [cleanupRecord]);
    });

    test('every edit stale: a no-op with the notice, nothing recorded', () {
      final p = fixture();
      final out = run(p, ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: 'deadbeefdeadbeef', text: 'x')], record: cleanupRecord));
      expect(out.noop, isTrue);
      expect(out.notices.single.code, AiCueNoticeCodes.staleSkipped);
      expect(identical(out.project, p), isTrue);
    });

    test('emotion, speaker, override, spans and marks: set, clear and keep', () {
      final p = fixture();
      final out = run(
        p,
        ApplyCueEdits(gen, [
          CueEdit(id('g1'),
              baseHash: hashOf(p, 'g1'),
              emotion: const Opt.value(CueEmotion(label: EmotionLabel.surprise, intensity: 3, confidence: 0.7, source: EmotionSource.voice)),
              speaker: Opt.value(ben.id),
              styleOverride: const Opt.value(italic),
              spans: const [CueSpan(GraphemeRange(0, 5), red)]),
          CueEdit(id('g2'), baseHash: hashOf(p, 'g2'), emotion: const Opt.off(), speaker: const Opt.off(), marks: const []),
          CueEdit(id('g4'), baseHash: hashOf(p, 'g4'), marks: const [GraphemeRange(6, 7)]),
        ]),
      );
      expect(out.rejection, isNull);
      final g1 = cueIn(out.project, 'g1');
      expect(g1.emotion!.label, EmotionLabel.surprise);
      expect(g1.speaker, ben.id);
      expect(g1.styleOverride, italic);
      expect(g1.spans, const [CueSpan(GraphemeRange(0, 5), red)]);
      expect(g1.words, cueIn(p, 'g1').words);
      final g2 = cueIn(out.project, 'g2');
      expect(g2.emotion, isNull);
      expect(g2.speaker, isNull);
      expect(g2.emojiMarks, isEmpty);
      expect(cueIn(out.project, 'g4').emojiMarks, const [GraphemeRange(6, 7)]);
      // A lane without provenance records nothing but still applies.
      final manual = run(p, ApplyCueEdits(man, [CueEdit(id('m1'), baseHash: hashOf(p, 'm1'), text: 'Plain text')], record: cleanupRecord));
      expect(cueIn(manual.project, 'm1').text, 'Plain text');
      expect(laneOf(manual.project, man).subtitle!.provenance, isNull);
    });

    test('rejections are data and leave the project unchanged', () {
      final p = fixture();
      String h(String c) => hashOf(p, c);
      final cases = <EditCommand, Type>{
        ApplyCueEdits(lck, [CueEdit(id('l1'), baseHash: h('l1'), text: 'x')]): TrackLocked,
        ApplyCueEdits(const TrackId('tr_main'), [CueEdit(id('v'), baseHash: '', text: 'x')]): IncompatibleTrack,
        ApplyCueEdits(const TrackId('tr_nope'), const []): ItemNotFound,
        ApplyCueEdits(gen, const []): InvalidValue,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1')), CueEdit(id('g1'), baseHash: h('g1'))]): InvalidValue,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1'), text: 'ok'), CueEdit(id('g2'), baseHash: h('g2'), text: '  ')]):
            EmptyText,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1'), speaker: const Opt.value(SpeakerId('sp_ghost')))]): InvalidValue,
        ApplyCueEdits(gen, [
          CueEdit(id('g1'), baseHash: h('g1'), emotion: const Opt.value(CueEmotion(label: EmotionLabel.joy, intensity: 4))),
        ]): InvalidValue,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1'), marks: const [GraphemeRange(0, 1)])]): InvalidValue,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1'), spans: const [CueSpan(GraphemeRange(0, 40), bold)])]): InvalidValue,
        ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: h('g1'), styleOverride: const Opt.value(CueStyleOverride(sizeScale: 9)))]):
            InvalidValue,
      };
      for (final e in cases.entries) {
        final out = run(p, e.key);
        expect(out.rejection.runtimeType, e.value, reason: '${e.key}');
        expect(identical(out.project, p), isTrue);
      }
    });

    test('the AI edit records are capped at 50', () {
      var p = fixture();
      for (var i = 0; i < 52; i++) {
        final out = applyCommand(
            p,
            ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: hashOf(p, 'g1'), text: 'Hello world $i')],
                record: cleanupRecord.copyWith(accepted: i)),
            ctx());
        expect(out.rejection, isNull);
        p = out.project;
      }
      final edits = laneOf(p, gen).subtitle!.provenance!.aiEdits;
      expect(edits.length, maxAiEditRecords);
      expect(edits.first.accepted, 2);
      expect(edits.last.accepted, 51);
      expectValid(p);
    });
  });

  group('AddDerivedSubtitleTrack', () {
    test('a translated lane directly above the source; language, burn-in, provenance; source untouched', () {
      final p = fixture();
      final out = run(p, translationOf(p));
      expect(out.rejection, isNull);
      final created = out.createdTracks.single;
      final order = [for (final t in TrackOrder.displayOrder(out.project.tracks)) t.id];
      expect(order.indexOf(created), order.indexOf(gen) - 1, reason: 'directly above the source');
      expect(order.take(4), [lck, man, created, gen]);
      final lane = laneOf(out.project, created);
      expect(lane.name, 'Captions (Spanish)');
      final data = lane.subtitle!;
      expect(data.language, 'es');
      expect(data.burnIn, isFalse);
      expect(data.speakers, const [anna, ben], reason: 'speakers default to the source');
      final prov = data.provenance!;
      expect(prov.translation, toSpanish);
      expect(prov.language, 'es');
      expect(prov.languageDetected, isFalse);
      expect(prov.languageConfidence, isNull);
      expect(prov.generator, 'whisper.cpp');
      expect(prov.aiEdits, isEmpty);
      expect(prov.generatedAt, DateTime.utc(2026, 11, 22, 10));
      final cues = cuesOf(out.project, created);
      expect(cues.map((c) => c.text), ['Hola mundo valiente', 'Me encanta esto 😍']);
      expect(cues.every((c) => c.origin == CueOrigin.translated), isTrue);
      expect(cues.first.words, [word(0, 4, 0, 900000, estimated: true)]);
      expect(cues.last.speaker, anna.id);
      expect(cues.last.styleOverride, red);
      expect(cues.last.placement, const CuePlacement(x: 0.4));
      expect(cues.last.emotion!.label, EmotionLabel.joy);
      expect(out.selection!.lane, created);
      // The source lane is the identical object.
      expect(identical(laneOf(out.project, gen), laneOf(p, gen)), isTrue);
    });

    test('a source without provenance gets neutral values; a locked source is fine', () {
      final p = fixture();
      final out = run(
        p,
        AddDerivedSubtitleTrack(
          sourceTrack: lck,
          name: 'Locked (French)',
          cues: [DerivedCueDraft(TimeRange(f(0), f(30)), 'Verrouillé', speaker: anna.id)],
          translation: const TranslationProvenance(
              sourceTrack: lck, targetLanguage: 'fr', provider: 'gemini', model: 'g-2', contract: 'dv.translate.v1'),
          at: DateTime.utc(2026, 11, 22),
        ),
      );
      expect(out.rejection, isNull);
      final created = out.createdTracks.single;
      final order = [for (final t in TrackOrder.displayOrder(out.project.tracks)) t.id];
      expect(order.first, created);
      expect(order[1], lck);
      final prov = laneOf(out.project, created).subtitle!.provenance!;
      expect(prov.generator, 'translation');
      expect(prov.modelId, 'g-2');
      expect(prov.language, 'fr');
      expect(prov.scope.tracks, [lck]);
      // The speaker is not on the new lane (the source has none), so it is dropped.
      expect(cuesOf(out.project, created).single.speaker, isNull);
    });

    test('overlapping and blank drafts are fitted and skipped with a notice', () {
      final p = fixture();
      final out = run(
        p,
        AddDerivedSubtitleTrack(
          sourceTrack: gen,
          name: 'es',
          cues: [
            DerivedCueDraft(TimeRange(f(10), f(40)), 'Dos'),
            DerivedCueDraft(TimeRange(f(0), f(20)), 'Uno'),
            DerivedCueDraft(TimeRange(f(40), f(50)), '   '),
            DerivedCueDraft(TimeRange(f(15), f(20)), 'Squeezed'),
          ],
          translation: toSpanish,
          at: DateTime.utc(2026, 11, 22),
        ),
      );
      final cues = cuesOf(out.project, out.createdTracks.single);
      expect(cues.map((c) => c.text), ['Uno', 'Dos']);
      expect(rate.frameIndexOf(cues.last.start), 20);
      expect(out.notices, [EditNotice(SubtitleNoticeCodes.cuesSkipped, count: 2)]);
    });

    test('rejections', () {
      final p = fixture();
      AddDerivedSubtitleTrack make({TrackId source = gen, List<DerivedCueDraft>? cues, TranslationProvenance t = toSpanish}) =>
          AddDerivedSubtitleTrack(
            sourceTrack: source,
            name: 'x',
            cues: cues ?? [DerivedCueDraft(TimeRange(f(0), f(10)), 'Hola')],
            translation: t,
            at: DateTime.utc(2026, 11, 22),
          );
      expect(run(p, make(source: const TrackId('tr_main'), t: toSpanish.copyWith(sourceTrack: const TrackId('tr_main')))).rejection,
          isA<IncompatibleTrack>());
      expect(run(p, make(source: const TrackId('tr_nope'))).rejection, isA<ItemNotFound>());
      expect(run(p, make(t: toSpanish.copyWith(sourceTrack: man))).rejection, const InvalidValue('translation'));
      expect(run(p, make(cues: const [])).rejection, const InvalidValue('cues'));
      expect(run(p, make(cues: [DerivedCueDraft(TimeRange(f(0), f(10)), ' ')])).rejection, const InvalidValue('cues'));
      expect(
          run(p, make(cues: [DerivedCueDraft(TimeRange(f(0), f(10)), 'Hola', placement: const CuePlacement(x: 2))])).rejection,
          const InvalidValue('x'));
    });
  });

  group('speakers', () {
    test('rename, recolour, add, merge and delete in one entry', () {
      final p = applyCommand(fixture(), AssignSpeaker({id('g1')}, ben.id), ctx()).project;
      const cara = Speaker(id: SpeakerId('sp_cara'), name: 'Cara', colorIndex: 4);
      // Ben merges into Anna; Cara is deleted (none of her cues exist); a new speaker is added.
      final withCara = applyCommand(p, SetTrackSpeakers(gen, const [anna, ben, cara]), ctx()).project;
      final out = run(
        withCara,
        SetTrackSpeakers(gen, [anna.copyWith(name: 'Anna K.', colorIndex: 5), const Speaker(id: newSpeakerId, name: 'Speaker 3')],
            merge: {ben.id: anna.id}),
      );
      expect(out.rejection, isNull);
      final speakers = laneOf(out.project, gen).subtitle!.speakers;
      expect(speakers.first, const Speaker(id: SpeakerId('sp_anna'), name: 'Anna K.', colorIndex: 5));
      expect(speakers.last.id, startsWith('sp_'));
      expect(speakers.last.id.length, greaterThan(3));
      expect(speakers.last.name, 'Speaker 3');
      expect(cueIn(out.project, 'g1').speaker, anna.id, reason: 'merged');
      expect(cueIn(out.project, 'g2').speaker, anna.id);
      // Deleting Anna clears her cues.
      final del = run(out.project, SetTrackSpeakers(gen, [speakers.last]));
      expect(cueIn(del.project, 'g1').speaker, isNull);
      expect(cueIn(del.project, 'g2').speaker, isNull);
      expect(cueIn(del.project, 'g2').editedAfterGeneration, isTrue);
    });

    test('speaker table rejections', () {
      final p = fixture();
      for (final c in [
        SetTrackSpeakers(gen, const [Speaker(id: SpeakerId('bad'), name: 'X')]),
        SetTrackSpeakers(gen, const [anna, anna]),
        SetTrackSpeakers(gen, const [Speaker(id: SpeakerId('sp_x'), name: '  ')]),
        SetTrackSpeakers(gen, const [Speaker(id: SpeakerId('sp_x'), name: 'X', colorIndex: -1)]),
        SetTrackSpeakers(gen, [for (var i = 0; i < 33; i++) Speaker(id: SpeakerId('sp_$i'), name: 'S$i')]),
      ]) {
        expect(run(p, c).rejection, const InvalidValue('speakers'), reason: '$c');
      }
      expect(run(p, SetTrackSpeakers(gen, const [anna], merge: {ben.id: const SpeakerId('sp_ghost')})).rejection,
          const InvalidValue('merge'));
      expect(run(p, SetTrackSpeakers(lck, const [anna])).rejection, isA<TrackLocked>());
      expect(run(p, SetTrackSpeakers(const TrackId('tr_main'), const [anna])).rejection, isA<IncompatibleTrack>());
      expect(run(p, SetTrackSpeakers(gen, const [anna, ben])).noop, isTrue);
    });

    test('AssignSpeaker sets and clears; the speaker must be on the lane', () {
      final p = fixture();
      final out = run(p, AssignSpeaker({id('g1'), id('g4')}, ben.id));
      expect(cueIn(out.project, 'g1').speaker, ben.id);
      expect(cueIn(out.project, 'g4').speaker, ben.id);
      expect(cueIn(out.project, 'g1').editedAfterGeneration, isTrue);
      expect(cueIn(run(p, AssignSpeaker({id('g2')}, null)).project, 'g2').speaker, isNull);
      expect(run(p, AssignSpeaker({id('g2')}, anna.id)).noop, isTrue);
      expect(run(p, AssignSpeaker({id('m1')}, anna.id)).rejection, const InvalidValue('speaker'));
      expect(run(p, AssignSpeaker({id('l1')}, null)).rejection, isA<TrackLocked>());
      expect(run(p, AssignSpeaker(const {}, anna.id)).rejection, const InvalidValue('cues'));
      expect(run(p, AssignSpeaker({id('v')}, anna.id)).rejection, isA<UnsupportedForKind>());
    });
  });

  group('RemoveEmojis', () {
    test('only AI-added: counts, collapses spacing and deletes the cue left empty', () {
      final p = fixture();
      final out = run(p, RemoveEmojis(gen, onlyAiAdded: true));
      expect(out.rejection, isNull);
      expect(cueIn(out.project, 'g2').text, 'I love this');
      expect(cueIn(out.project, 'g2').emojiMarks, isEmpty);
      expect(cueIn(out.project, 'g2').editedAfterGeneration, isTrue);
      expect(out.project.index.item(id('g3')), isNull);
      expect(cueIn(out.project, 'g4').text, 'Party 🎉 time 👍', reason: 'typed emoji stay');
      expect(out.notices, [
        EditNotice(AiCueNoticeCodes.emojisRemoved, count: 2),
        EditNotice(AiCueNoticeCodes.emptyCuesDeleted, items: {id('g3')}, count: 1),
      ]);
    });

    test('every emoji, keeping spans and words in place', () {
      final p = fixture();
      final out = run(p, RemoveEmojis(gen));
      expect(cueIn(out.project, 'g4').text, 'Party time');
      expect(out.notices.first, EditNotice(AiCueNoticeCodes.emojisRemoved, count: 4));
      expect(cueIn(out.project, 'g1'), cueIn(p, 'g1'));
    });

    test('a selection of cues; nothing to remove is a no-op; rejections', () {
      final p = fixture();
      final out = run(p, RemoveEmojis(gen, cues: {id('g4')}));
      expect(cueIn(out.project, 'g4').text, 'Party time');
      expect(cueIn(out.project, 'g2').text, 'I love this 😍');
      expect(out.notices, [EditNotice(AiCueNoticeCodes.emojisRemoved, count: 2)]);
      expect(run(p, RemoveEmojis(gen, cues: {id('g1')})).noop, isTrue);
      expect(run(p, RemoveEmojis(man)).noop, isTrue);
      expect(run(p, RemoveEmojis(lck)).rejection, isA<TrackLocked>());
      expect(run(p, RemoveEmojis(gen, cues: {id('m1')})).rejection, const InvalidValue('cues'));
      expect(run(p, RemoveEmojis(const TrackId('tr_main'))).rejection, isA<IncompatibleTrack>());
    });
  });

  group('generated captions keep their words and spans', () {
    test('AddGeneratedCaptionTrack', () {
      final p = fixture();
      final out = run(
        p,
        AddGeneratedCaptionTrack(trackName: 'Captions (English)', language: 'en', provenance: whisper, cues: [
          SubtitleCueDraft(TimeRange(f(0), f(60)), ' Hello there ',
              words: [word(1, 6, 0, 900000), word(7, 12, 1000000, 1900000)], spans: const [CueSpan(GraphemeRange(7, 12), bold)]),
          SubtitleCueDraft(TimeRange(f(60), f(90)), 'Plain'),
        ]),
      );
      final cues = cuesOf(out.project, out.createdTracks.single);
      expect(cues.first.text, 'Hello there');
      expect(cues.first.words, [word(0, 5, 0, 900000), word(6, 11, 1000000, 1900000)]);
      expect(cues.first.spans, const [CueSpan(GraphemeRange(6, 11), bold)]);
      expect(cues.first.origin, CueOrigin.generated);
      expect(cues.last.words, isEmpty);
    });

    test('ReplaceGeneratedCaptions, words cut by the fitting are clamped', () {
      final p = fixture();
      final out = run(
        p,
        ReplaceGeneratedCaptions(track: gen, range: TimeRange(f(0), f(65)), provenance: whisper, cues: [
          SubtitleCueDraft(TimeRange(f(0), f(80)), 'New words here',
              words: [word(0, 3, 0, 1000000), word(4, 9, 1100000, 2000000), word(10, 14, 2100000, 2600000)]),
        ]),
      );
      expect(out.rejection, isNull);
      final c = cuesOf(out.project, gen).first;
      expect(c.text, 'New words here');
      expect(rate.frameIndexOf(c.end), 70, reason: 'stops where g2 begins');
      expect(c.words.length, 3);
      expect(c.words.last.end, c.duration);
      expect(c.words.last.estimated, isTrue);
    });
  });

  group('history', () {
    test('every command is one entry and undo restores the exact snapshot', () {
      final p = fixture();
      final commands = <EditCommand>[
        cleanupOf(p),
        translationOf(p),
        SetTrackSpeakers(gen, [anna.copyWith(name: 'Ann')], merge: {ben.id: anna.id}),
        AssignSpeaker({id('g1'), id('g3')}, anna.id),
        RemoveEmojis(gen),
        RemoveEmojis(gen, onlyAiAdded: true),
      ];
      for (final c in commands) {
        final s = EditSession(p, ids: SeededIdGenerator(41), clock: () => DateTime.utc(2026, 11, 22));
        final before = s.committedProject;
        final out = s.apply(c);
        expect(out.rejection, isNull, reason: '$c');
        expect(s.history.length, 1, reason: '$c');
        s.undo();
        expect(s.committedProject.timeline.tracks, before.timeline.tracks, reason: '$c');
        for (var i = 0; i < before.tracks.length; i++) {
          expect(identical(s.committedProject.tracks[i], before.tracks[i]), isTrue, reason: '$c lane $i');
        }
        s.redo();
        expect(s.committedProject.tracks, out.project.tracks, reason: '$c');
      }
    });

    test('rejections and stale-only groups add no history entry', () {
      final s = EditSession(fixture(), ids: SeededIdGenerator(41), clock: () => DateTime.utc(2026, 11, 22));
      s.apply(RemoveEmojis(lck));
      s.apply(ApplyCueEdits(gen, [CueEdit(id('g1'), baseHash: '0000000000000000', text: 'x')]));
      expect(s.history.length, 0);
    });
  });

  test('toString never shows cue text or speaker names (rule 30)', () {
    final p = fixture();
    for (final c in [
      cleanupOf(p),
      ...cleanupOf(p).edits,
      translationOf(p),
      ...translationOf(p).cues,
      SetTrackSpeakers(gen, const [anna, ben]),
      AssignSpeaker({id('g1')}, anna.id),
      RemoveEmojis(gen, onlyAiAdded: true),
    ]) {
      final s = c.toString();
      for (final secret in ['Hello', 'brave', 'love', 'Hola', 'encanta', 'Anna', 'Ben', '😍']) {
        expect(s.contains(secret), isFalse, reason: s);
      }
    }
  });
}
