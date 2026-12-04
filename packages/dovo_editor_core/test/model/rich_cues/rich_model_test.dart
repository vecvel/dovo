// OWNER: AIS-02
//
// Rich cue model (AI_STUDIO_PLAN D-52): defaults reproduce v1 values exactly, equality and hash
// codes, copyWith (set, keep, clear), immutable lists and the small helpers.

import 'package:test/test.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

void main() {
  final when = DateTime.utc(2026, 10, 16);
  const spA = SpeakerId('sp_A1b2C3d4E5f6');

  group('defaults reproduce v1', () {
    test('a cue built the v1 way has no rich fields and equals its v1 copy', () {
      const v1 = SubtitleCue(id: ItemId('it_s'), start: 0, duration: 100, text: 'x', origin: CueOrigin.generated, editedAfterGeneration: true);
      expect(v1.spans, isEmpty);
      expect(v1.emojiMarks, isEmpty);
      expect(v1.words, isEmpty);
      expect(v1.styleOverride, isNull);
      expect(v1.placement, isNull);
      expect(v1.emotion, isNull);
      expect(v1.speaker, isNull);
      expect(v1.isRich, isFalse);
      expect(v1.copyWith(text: 'x'), v1);
      expect(v1.copyWith(spans: const [], words: const [], emojiMarks: const []), v1);
      expect(v1.copyWith(spans: const []).hashCode, v1.hashCode);
    });

    test('SubtitleStyle defaults equal v1 rendering: no underline, spacing 0, line height 1.2', () {
      const s = SubtitleStyle();
      expect(s.underline, isFalse);
      expect(s.letterSpacing, 0);
      expect(s.lineHeight, 1.2);
      expect(SubtitleStyle.cueLineHeight, 1.2);
      expect(s, const SubtitleStyle(fontFamily: 'figtree', fontSizePt: 42));
    });

    test('SubtitleTrackData defaults: no speakers, karaoke off, auto direction, no display, no preset', () {
      const d = SubtitleTrackData();
      expect(d.speakers, isEmpty);
      expect(d.karaoke, KaraokeSettings.off);
      expect(d.karaoke.isOn, isFalse);
      expect(d.karaoke.highlight, KaraokeSettings.defaultHighlight);
      expect(d.direction, SubtitleDirection.auto);
      expect(d.speakerDisplay, SpeakerDisplay.none);
      expect(d.emotionStyles, isFalse);
      expect(d.presetRef, isNull);
      expect(d, const SubtitleTrackData(burnIn: true));
    });

    test('CaptionProvenance defaults: no translation, no AI edits', () {
      final p = CaptionProvenance(
        generator: 'whisper.cpp',
        engineVersion: '1.9.4',
        modelId: 'm',
        modelSha256: 'h',
        language: 'en',
        languageDetected: true,
        segmentation: const SegmentationSettings(),
        scope: CaptionScopeData(),
        generatedAt: when,
      );
      expect(p.translation, isNull);
      expect(p.aiEdits, isEmpty);
      expect(p.schema, 1);
    });

    test('SubtitleCueDraft keeps its positional v1 form', () {
      const d = SubtitleCueDraft(TimeRange(0, 10), 'Hi');
      expect(d.words, isEmpty);
      expect(d.spans, isEmpty);
      expect(d, const SubtitleCueDraft(TimeRange(0, 10), 'Hi'));
    });

    test('CueOrigin gains translated after the v1 values', () {
      expect(CueOrigin.values.map((o) => o.name), ['manual', 'imported', 'generated', 'translated']);
    });
  });

  group('Opt', () {
    test('three states with equality', () {
      const a = Opt<int>.inherit();
      const b = Opt<int>.off();
      const c = Opt<int>.value(5);
      expect([a.isInherit, a.isOff, a.hasValue], [true, false, false]);
      expect([b.isInherit, b.isOff, b.hasValue], [false, true, false]);
      expect([c.isInherit, c.isOff, c.hasValue], [false, false, true]);
      expect(c.value, 5);
      expect(b.valueOrNull, isNull);
      expect(() => a.value, throwsStateError);
      expect(const Opt<int>.value(5), c);
      expect(const Opt<int>.value(5).hashCode, c.hashCode);
      expect(a == b, isFalse);
      expect(b == const Opt<int>.value(0), isFalse);
    });

    test('a later layer wins unless it inherits', () {
      const v = Opt<int>.value(1);
      expect(v.overriddenBy(const Opt.inherit()), v);
      expect(v.overriddenBy(const Opt.off()), const Opt<int>.off());
      expect(const Opt<int>.off().overriddenBy(const Opt.value(2)), const Opt<int>.value(2));
    });
  });

  group('GraphemeRange', () {
    test('length, emptiness, containment, overlap, shift and order', () {
      const r = GraphemeRange(2, 6);
      expect(r.length, 4);
      expect(r.isEmpty, isFalse);
      expect(const GraphemeRange(3, 3).isEmpty, isTrue);
      expect(const GraphemeRange(5, 3).isEmpty, isTrue);
      expect(r.contains(2), isTrue);
      expect(r.contains(6), isFalse);
      expect(r.overlaps(const GraphemeRange(5, 9)), isTrue);
      expect(r.overlaps(const GraphemeRange(6, 9)), isFalse);
      expect(r.shift(3), const GraphemeRange(5, 9));
      expect(identical(r.shift(0), r), isTrue);
      expect(r.copyWith(end: 8), const GraphemeRange(2, 8));
      expect(([const GraphemeRange(4, 5), const GraphemeRange(2, 9), const GraphemeRange(2, 3)]..sort()),
          [const GraphemeRange(2, 3), const GraphemeRange(2, 9), const GraphemeRange(4, 5)]);
      expect(r.toString(), '[2, 6)');
    });
  });

  group('CueStyleOverride', () {
    test('empty by default; any field makes it non-empty', () {
      expect(CueStyleOverride.none.isEmpty, isTrue);
      expect(const CueStyleOverride(strike: false).isEmpty, isFalse);
      expect(const CueStyleOverride(highlight: Opt.off()).isNotEmpty, isTrue);
      expect(const CueStyleOverride(shadow: Opt.value(ShadowStyle())).isEmpty, isFalse);
    });

    test('merge: the later layer wins per field', () {
      const a = CueStyleOverride(bold: true, color: 1, highlight: Opt.value(2), outline: Opt.value(StrokeStyle()));
      const b = CueStyleOverride(color: 3, italic: true, outline: Opt.off());
      expect(a.merge(b), const CueStyleOverride(bold: true, italic: true, color: 3, highlight: Opt.value(2), outline: Opt.off()));
      expect(identical(a.merge(CueStyleOverride.none), a), isTrue);
      expect(identical(CueStyleOverride.none.merge(b), b), isTrue);
    });

    test('copyWith sets, keeps and clears', () {
      const a = CueStyleOverride(fontFamily: 'lora', sizeScale: 1.5, underline: true);
      expect(a.copyWith(sizeScale: null), const CueStyleOverride(fontFamily: 'lora', underline: true));
      expect(a.copyWith(), a);
      expect(a.copyWith(strike: true, shadow: const Opt.off()),
          const CueStyleOverride(fontFamily: 'lora', sizeScale: 1.5, underline: true, strike: true, shadow: Opt.off()));
    });

    test('equality covers every field', () {
      const base = CueStyleOverride();
      final variants = [
        const CueStyleOverride(fontFamily: 'inter'),
        const CueStyleOverride(sizeScale: 2),
        const CueStyleOverride(bold: true),
        const CueStyleOverride(italic: true),
        const CueStyleOverride(underline: true),
        const CueStyleOverride(strike: true),
        const CueStyleOverride(color: 0xFF00FF00),
        const CueStyleOverride(highlight: Opt.value(0xFF000000)),
        const CueStyleOverride(outline: Opt.off()),
        const CueStyleOverride(shadow: Opt.off()),
      ];
      for (final v in variants) {
        expect(v == base, isFalse, reason: '$v');
        expect(v, v.copyWith());
      }
    });
  });

  group('SubtitleCue rich fields', () {
    final cue = SubtitleCue(
      id: const ItemId('it_c'),
      start: 0,
      duration: 1000000,
      text: 'I love this 😍',
      spans: const [CueSpan(GraphemeRange(2, 6), CueStyleOverride(bold: true))],
      emojiMarks: const [GraphemeRange(12, 13)],
      styleOverride: const CueStyleOverride(sizeScale: 1.2),
      placement: const CuePlacement(x: 0.3),
      words: const [CueWord(GraphemeRange(0, 1), 0, 100)],
      emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2, confidence: 0.8, source: EmotionSource.voice),
      speaker: spA,
    );

    test('isRich and equality over every rich field', () {
      expect(cue.isRich, isTrue);
      expect(cue.copyWith(), cue);
      expect(cue.copyWith().hashCode, cue.hashCode);
      final changed = [
        cue.copyWith(spans: const []),
        cue.copyWith(emojiMarks: const []),
        cue.copyWith(styleOverride: null),
        cue.copyWith(placement: null),
        cue.copyWith(words: const []),
        cue.copyWith(emotion: null),
        cue.copyWith(speaker: null),
        cue.copyWith(origin: CueOrigin.translated),
      ];
      for (final c in changed) {
        expect(c == cue, isFalse);
      }
      final bare = cue.copyWith(
            spans: const [],
            emojiMarks: const [],
            styleOverride: null,
            placement: null,
            words: const [],
            emotion: null,
            speaker: null,
          );
      expect(bare.isRich, isFalse);
    });

    test('copyWith stores unmodifiable lists', () {
      final mutable = [const CueWord(GraphemeRange(0, 1), 0, 10)];
      final c = cue.copyWith(words: mutable);
      mutable.add(const CueWord(GraphemeRange(2, 3), 20, 30));
      expect(c.words, hasLength(1));
      expect(() => c.words.add(const CueWord(GraphemeRange(4, 5), 40, 50)), throwsUnsupportedError);
      expect(() => cue.copyWith(spans: const []).spans.add(const CueSpan(GraphemeRange(0, 1), CueStyleOverride(bold: true))),
          throwsUnsupportedError);
    });

    test('copyWith clears link and label; withId keeps every rich field', () {
      final linked = cue.copyWith(link: const LinkId('ln_x'), label: 'L');
      expect(linked.link, const LinkId('ln_x'));
      expect(linked.label, 'L');
      expect(linked.copyWith(link: null).link, isNull);
      expect(linked.copyWith(label: null).label, isNull);
      expect(linked.copyWith(link: null).spans, cue.spans);
      final copy = linked.withId(const ItemId('it_new'));
      expect(copy.id, const ItemId('it_new'));
      expect(copy.copyWith(), linked.withId(const ItemId('it_new')));
      expect(copy == linked, isFalse);
      expect(SubtitleCue(
        id: linked.id,
        start: copy.start,
        duration: copy.duration,
        link: copy.link,
        label: copy.label,
        text: copy.text,
        spans: copy.spans,
        emojiMarks: copy.emojiMarks,
        styleOverride: copy.styleOverride,
        placement: copy.placement,
        words: copy.words,
        emotion: copy.emotion,
        speaker: copy.speaker,
      ), linked);
    });
  });

  group('value types', () {
    test('CueSpan, CueWord, CuePlacement equality and copyWith', () {
      const s = CueSpan(GraphemeRange(0, 2), CueStyleOverride(italic: true));
      expect(s.copyWith(range: const GraphemeRange(1, 2)), const CueSpan(GraphemeRange(1, 2), CueStyleOverride(italic: true)));
      expect(s == const CueSpan(GraphemeRange(0, 2), CueStyleOverride(bold: true)), isFalse);

      const w = CueWord(GraphemeRange(0, 2), 10, 30);
      expect(w.duration, 20);
      expect(w.estimated, isFalse);
      expect(w.copyWith(estimated: true), const CueWord(GraphemeRange(0, 2), 10, 30, estimated: true));
      expect(w == const CueWord(GraphemeRange(0, 2), 10, 31), isFalse);

      const p = CuePlacement(vertical: SubtitlePosition.top, x: 0.5, align: TextAlignH.left);
      expect(p.isEmpty, isFalse);
      expect(const CuePlacement().isEmpty, isTrue);
      expect(p.copyWith(vertical: null, x: null, align: null).isEmpty, isTrue);
      expect(p.copyWith(vertical: const CustomSubtitlePosition(0.5)),
          const CuePlacement(vertical: CustomSubtitlePosition(0.5), x: 0.5, align: TextAlignH.left));
    });

    test('CueEmotion: D-58 labels in order, neutral below confidence 0.5', () {
      expect(EmotionLabel.values.map((l) => l.name),
          ['neutral', 'joy', 'excitement', 'affection', 'sadness', 'anger', 'fear', 'surprise', 'disgust', 'sarcasm']);
      expect(EmotionSource.values.map((s) => s.name), ['text', 'voice', 'manual']);
      const e = CueEmotion(label: EmotionLabel.anger, intensity: 3, confidence: 0.49);
      expect(e.effectiveLabel, EmotionLabel.neutral);
      expect(e.copyWith(confidence: 0.5).effectiveLabel, EmotionLabel.anger);
      expect(e.source, EmotionSource.manual);
      expect(e == e.copyWith(intensity: 2), isFalse);
      expect(e.copyWith().hashCode, e.hashCode);
    });

    test('speaker ids: sp_ prefix and 12 base62 characters from the IdGenerator, deterministic', () {
      final a = SeededIdGenerator(4).speakerId();
      final b = SeededIdGenerator(4).speakerId();
      expect(a, b);
      expect(a, matches(RegExp(r'^sp_[0-9A-Za-z]{12}$')));
      expect(SecureIdGenerator().speakerId(), startsWith(speakerIdPrefix));
      const s = Speaker(id: spA, name: 'Anna');
      expect(s.colorIndex, 0);
      expect(s.copyWith(name: 'Ann'), const Speaker(id: spA, name: 'Ann'));
      expect(s == s.copyWith(colorIndex: 1), isFalse);
    });

    test('SubtitleTrackData rich fields: equality, copyWith, speakerById', () {
      const d = SubtitleTrackData(
        speakers: [Speaker(id: spA, name: 'Anna')],
        karaoke: KaraokeSettings(mode: KaraokeMode.fill),
        direction: SubtitleDirection.rtl,
        speakerDisplay: SpeakerDisplay.prefix,
        emotionStyles: true,
        presetRef: SubtitlePresetRef(id: 'tiktokBold', builtIn: true),
      );
      expect(d.speakerById(spA)?.name, 'Anna');
      expect(d.speakerById(const SpeakerId('sp_other')), isNull);
      expect(d.copyWith(), d);
      expect(d.copyWith().hashCode, d.hashCode);
      expect(d.copyWith(presetRef: null).presetRef, isNull);
      for (final other in [
        d.copyWith(speakers: const []),
        d.copyWith(karaoke: KaraokeSettings.off),
        d.copyWith(direction: SubtitleDirection.auto),
        d.copyWith(speakerDisplay: SpeakerDisplay.color),
        d.copyWith(emotionStyles: false),
        d.copyWith(presetRef: const SubtitlePresetRef(id: 'tiktokBold', builtIn: true, revision: 2)),
      ]) {
        expect(other == d, isFalse);
      }
      expect(() => d.copyWith(speakers: [const Speaker(id: spA, name: 'A')]).speakers.clear(), throwsUnsupportedError);
    });

    test('SpeakerDisplay helpers and KaraokeSettings', () {
      expect(SpeakerDisplay.values.where((d) => d.showsPrefix), [SpeakerDisplay.prefix, SpeakerDisplay.prefixAndColor]);
      expect(SpeakerDisplay.values.where((d) => d.showsColor), [SpeakerDisplay.color, SpeakerDisplay.prefixAndColor]);
      const k = KaraokeSettings(mode: KaraokeMode.progressive);
      expect(k.isOn, isTrue);
      expect(k.copyWith(highlight: const CueStyleOverride(color: 1)) == k, isFalse);
      expect(k.copyWith(mode: KaraokeMode.off), KaraokeSettings.off);
    });

    test('SubtitlePresetRef well-formedness', () {
      expect(const SubtitlePresetRef(id: 'youtubeClassic', builtIn: true).isWellFormed, isTrue);
      expect(const SubtitlePresetRef(id: 'ps_9fA.x:1-2').isWellFormed, isTrue);
      expect(const SubtitlePresetRef(id: '').isWellFormed, isFalse);
      expect(const SubtitlePresetRef(id: 'a b').isWellFormed, isFalse);
      expect(SubtitlePresetRef(id: 'x' * 65).isWellFormed, isFalse);
      expect(const SubtitlePresetRef(id: 'x', revision: -1).isWellFormed, isFalse);
      expect(const SubtitlePresetRef(id: 'x').copyWith(revision: 3), const SubtitlePresetRef(id: 'x', revision: 3));
    });

    test('SubtitleStyle 1.2.0 fields: equality and copyWith', () {
      const s = SubtitleStyle();
      expect(s.copyWith(underline: true) == s, isFalse);
      expect(s.copyWith(letterSpacing: 2) == s, isFalse);
      expect(s.copyWith(lineHeight: 1.5) == s, isFalse);
      expect(s.copyWith(underline: true, letterSpacing: 2, lineHeight: 1.5),
          const SubtitleStyle(underline: true, letterSpacing: 2, lineHeight: 1.5));
    });

    test('provenance: translation, AI edits capped at 50 by withAiEdit, equality', () {
      const t = TranslationProvenance(
        sourceTrack: TrackId('tr_src'),
        targetLanguage: 'de',
        provider: 'gemini',
        model: 'm',
        contract: 'dv.translate.v1',
      );
      expect(t.sourceLanguage, isNull);
      expect(t.copyWith(sourceLanguage: 'en').copyWith(sourceLanguage: null), t);
      AiEditRecord rec(int k) => AiEditRecord(action: 'a$k', provider: 'p', model: 'm', contract: 'c', at: when, accepted: k);
      var p = CaptionProvenance(
        generator: 'translation',
        engineVersion: '1',
        modelId: 'm',
        modelSha256: 'h',
        language: 'de',
        languageDetected: false,
        segmentation: const SegmentationSettings(),
        scope: CaptionScopeData(),
        generatedAt: when,
        translation: t,
      );
      for (var k = 0; k < 55; k++) {
        p = p.withAiEdit(rec(k));
      }
      expect(p.aiEdits, hasLength(maxAiEditRecords));
      expect(p.aiEdits.first, rec(5));
      expect(p.aiEdits.last, rec(54));
      expect(() => p.aiEdits.add(rec(99)), throwsUnsupportedError);
      expect(p.copyWith(), p);
      expect(p.copyWith().hashCode, p.hashCode);
      expect(p.copyWith(translation: null) == p, isFalse);
      expect(p.copyWith(aiEdits: const []) == p, isFalse);
      expect(rec(1).copyWith(rejected: 2) == rec(1), isFalse);
    });

    test('SubtitleCueDraft words and spans', () {
      final d = const SubtitleCueDraft(TimeRange(0, 100), 'Hi you').copyWith(
        words: [const CueWord(GraphemeRange(0, 2), 0, 40), const CueWord(GraphemeRange(3, 6), 50, 100)],
        spans: [const CueSpan(GraphemeRange(3, 6), CueStyleOverride(bold: true))],
      );
      expect(d.words, hasLength(2));
      expect(d == const SubtitleCueDraft(TimeRange(0, 100), 'Hi you'), isFalse);
      expect(d.copyWith(), d);
      expect(d.copyWith().hashCode, d.hashCode);
      expect(() => d.words.clear(), throwsUnsupportedError);
    });
  });
}
