// OWNER: AIS-12
//
// AIS-12: runs from spans, the speaker prefix run and its cluster offset, the direction override,
// joining-script runs (D-56), TextRun JSON (new fields only when not default), and the karaoke
// highlight variant: metrics equal to the base (same JSON apart from paint fields, D-68).

import 'dart:convert';

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

const _canvas = CanvasSpec();
const _anna = Speaker(id: SpeakerId('sp_anna00000001'), name: '  Anna ', colorIndex: 1);

/// Paint fields of a spec's JSON (D-68): colours, glyph highlight and the outline colour.
Object? _withoutPaint(Object? j) {
  if (j is Map<String, Object?>) {
    return {
      for (final e in j.entries)
        if (e.key != 'color' && e.key != 'highlight') e.key: _withoutPaint(e.value),
    };
  }
  if (j is List) return [for (final v in j) _withoutPaint(v)];
  return j;
}

void main() {
  group('runs', () {
    test('span boundaries split runs over graphemes; equal neighbours merge', () {
      final c = cueOf('👨‍👩‍👧 hi 🇯🇵!', spans: [
        span(0, 1, const CueStyleOverride(bold: true)),
        span(1, 4, const CueStyleOverride(bold: true)),
        span(5, 6, const CueStyleOverride(color: 0xFFFF0000)),
      ]);
      final s = cueLayoutSpecOf(c, const SubtitleTrackData(), _canvas);
      expect(s.runs, const [TextRun('👨‍👩‍👧 hi', bold: true), TextRun(' '), TextRun('🇯🇵', color: 0xFFFF0000), TextRun('!')]);
      expect(s.text, c.text);
    });

    test('out-of-range spans are clamped to the text', () {
      final s = cueLayoutSpecOf(cueOf('abc', spans: [span(2, 9, const CueStyleOverride(italic: true))]), const SubtitleTrackData(), _canvas);
      expect(s.runs, const [TextRun('ab'), TextRun('c', italic: true)]);
    });

    test('an empty cue has no runs', () {
      expect(cueLayoutSpecOf(cueOf(''), const SubtitleTrackData(), _canvas).runs, isEmpty);
    });

    test('a bold track with a bold span keeps the flag (v1 markup runs), plain runs stay plain', () {
      final s = cueLayoutSpecOf(cueOf('ab', spans: [span(0, 1, const CueStyleOverride(bold: true))]),
          const SubtitleTrackData(style: SubtitleStyle(bold: true)), _canvas);
      expect(s.bold, isTrue);
      expect(s.runs, const [TextRun('a', bold: true), TextRun('b')]);
    });

    test('a span can switch the track italic off', () {
      final s = cueLayoutSpecOf(cueOf('ab', spans: [span(1, 2, const CueStyleOverride(italic: false))]),
          const SubtitleTrackData(style: SubtitleStyle(italic: true)), _canvas);
      expect(s.italic, isFalse);
      expect(s.runs, const [TextRun('a', italic: true), TextRun('b')]);
    });
  });

  group('speaker prefix', () {
    final track = const SubtitleTrackData(speakers: [_anna], speakerDisplay: SpeakerDisplay.prefix);
    final cue = cueOf('Hello', speaker: _anna.id, spans: [span(0, 5, const CueStyleOverride(italic: true))]);

    test('a leading run in the cue style, name trimmed', () {
      final s = cueLayoutSpecOf(cue, track, _canvas);
      expect(s.runs, const [TextRun('Anna: '), TextRun('Hello', italic: true)]);
      expect(cueSpeakerPrefix(cue, track), 'Anna: ');
      expect(cuePrefixClusters(cue, track), 6);
    });

    test('prefixAndColor colours prefix and text; colour alone has no prefix', () {
      final both = cueLayoutSpecOf(cue, track.copyWith(speakerDisplay: SpeakerDisplay.prefixAndColor), _canvas);
      expect(both.color, speakerPalette[1]);
      expect(both.runs.first, const TextRun('Anna: '));
      final colour = cueLayoutSpecOf(cue, track.copyWith(speakerDisplay: SpeakerDisplay.color), _canvas);
      expect(colour.text, 'Hello');
      expect(cuePrefixClusters(cue, track.copyWith(speakerDisplay: SpeakerDisplay.color)), 0);
    });

    test('no prefix without a speaker, an unknown speaker or a blank name', () {
      expect(cueSpeakerPrefix(cueOf('Hi'), track), isNull);
      expect(cueSpeakerPrefix(cueOf('Hi', speaker: const SpeakerId('sp_gone')), track), isNull);
      final blank = track.copyWith(speakers: const [Speaker(id: SpeakerId('sp_anna00000001'), name: ' ')]);
      expect(cueSpeakerPrefix(cue, blank), isNull);
    });

    test('an explicit roster (speaker lanes) wins over the track roster', () {
      const lane = [Speaker(id: SpeakerId('sp_anna00000001'), name: 'ANNA')];
      expect(cueLayoutSpecOf(cue, track, _canvas, speakers: lane).runs.first.text, 'ANNA: ');
      expect(cuePrefixClusters(cue, track, speakers: lane), 6);
    });

    test('the prefix merges with a plain first run', () {
      expect(cueLayoutSpecOf(cueOf('Hi', speaker: _anna.id), track, _canvas).runs, const [TextRun('Anna: Hi')]);
    });
  });

  group('direction and alignment', () {
    test('the track direction overrides auto', () {
      final cue = cueOf('Hello');
      expect(cueLayoutSpecOf(cue, const SubtitleTrackData(), _canvas).direction, TextDirectionHint.auto);
      expect(cueLayoutSpecOf(cue, const SubtitleTrackData(direction: SubtitleDirection.rtl), _canvas).direction, TextDirectionHint.rtl);
      expect(cueLayoutSpecOf(cue, const SubtitleTrackData(direction: SubtitleDirection.ltr), _canvas).direction, TextDirectionHint.ltr);
    });

    test('a speaker prefix never sets the auto direction: the cue text decides (D-56)', () {
      const speaker1 = Speaker(id: SpeakerId('sp_spk100000001'), name: 'Speaker 1');
      const track = SubtitleTrackData(speakers: [speaker1], speakerDisplay: SpeakerDisplay.prefix);
      final arabic = cueOf('مرحبا بالعالم 2024', speaker: speaker1.id);
      final s = cueLayoutSpecOf(arabic, track, _canvas);
      expect(s.text, 'Speaker 1: مرحبا بالعالم 2024');
      expect(s.direction, TextDirectionHint.rtl, reason: 'a Latin name before an Arabic cue is still an RTL paragraph');
      expect(s.direction, resolveTextDirection(arabic.text), reason: 'agrees with the SRT/VTT side, which reads the cue text');
      expect(cueLayoutSpecOf(arabic, track, _canvas, variant: CueLayoutVariant.karaokeHighlight).direction, TextDirectionHint.rtl,
          reason: 'the highlight sprite has the base metrics');
      // Without a prefix, or when the prefix resolves the same way, the spec keeps `auto` (v1 JSON).
      expect(cueLayoutSpecOf(cueOf('مرحبا'), track, _canvas).direction, TextDirectionHint.auto);
      expect(cueLayoutSpecOf(cueOf('Hello', speaker: speaker1.id), track, _canvas).direction, TextDirectionHint.auto);
      expect(cueLayoutSpecOf(cueOf('مرحبا', speaker: speaker1.id), const SubtitleTrackData(speakers: [speaker1]), _canvas).direction,
          TextDirectionHint.auto, reason: 'speakerDisplay none: no prefix');
      // A Hebrew name before a Latin cue: the cue text decides ltr.
      const hebrew = Speaker(id: SpeakerId('sp_dana00000001'), name: 'דנה');
      final latin = cueOf('Hello', speaker: hebrew.id);
      expect(cueLayoutSpecOf(latin, track.copyWith(speakers: const [hebrew]), _canvas).direction, TextDirectionHint.ltr);
      // A cue text without strong characters leaves the decision to the laid-out text.
      expect(cueLayoutSpecOf(cueOf('2024', speaker: speaker1.id), track, _canvas).direction, TextDirectionHint.auto);
      // The track override still wins.
      expect(cueLayoutSpecOf(arabic, track.copyWith(direction: SubtitleDirection.ltr), _canvas).direction, TextDirectionHint.ltr);
    });

    test('the cue placement alignment wins over the track', () {
      final s = cueLayoutSpecOf(cueOf('Hi', placement: const CuePlacement(align: TextAlignH.right)), const SubtitleTrackData(), _canvas);
      expect(s.align, TextAlignH.right);
    });

    test('track letter spacing and line height reach the block', () {
      final s = cueLayoutSpecOf(cueOf('Hi'), const SubtitleTrackData(style: SubtitleStyle(fontSizePt: 50, letterSpacing: 10, lineHeight: 1.5)), _canvas);
      expect(s.letterSpacingPx, 5);
      expect(s.lineHeight, 1.5);
    });
  });

  group('joining scripts (D-56)', () {
    const spaced = SubtitleTrackData(style: SubtitleStyle(letterSpacing: 8));

    test('with letter spacing, Arabic runs carry the joining hint; Latin keeps spacing', () {
      final s = cueLayoutSpecOf(cueOf('Hi مرحبا بكم ok'), spaced, _canvas);
      expect(s.runs, const [
        TextRun('Hi '),
        TextRun('مرحبا بكم ', script: TextScriptHint.joining),
        TextRun('ok'),
      ]);
      expect(s.text, 'Hi مرحبا بكم ok');
    });

    test('without letter spacing there is no hint (v1 JSON)', () {
      expect(cueLayoutSpecOf(cueOf('مرحبا'), const SubtitleTrackData(), _canvas).runs, const [TextRun('مرحبا')]);
    });

    test('script classes', () {
      expect(splitJoiningScript('  12 سلام!'), [('  12 سلام!', true)]);
      expect(splitJoiningScript('שלום abc'), [('שלום abc', false)], reason: 'Hebrew does not join');
      expect(splitJoiningScript(''), isEmpty);
      for (final r in [0x0627, 0x0710, 0x07CA, 0x0840, 0x1820, 0xFE8D, 0x10D00, 0x1E900]) {
        expect(isJoiningScriptRune(r), isTrue, reason: r.toRadixString(16));
      }
      for (final r in [0x41, 0x05D0, 0x0915, 0x0E01, 0x4E00]) {
        expect(isJoiningScriptRune(r), isFalse, reason: r.toRadixString(16));
      }
    });
  });

  group('TextRun JSON', () {
    test('new fields only when not default; round trip', () {
      expect(const TextRun('a').toJson(), {'text': 'a', 'bold': false, 'italic': false});
      const rich = TextRun(
        'a',
        bold: true,
        fontFamily: 'inter',
        fontSizePx: 30,
        color: 1,
        underline: true,
        strike: true,
        highlight: 2,
        stroke: Opt.value(TextStrokeSpec(color: 3, widthPx: 4)),
        shadow: Opt.off(),
        script: TextScriptHint.joining,
      );
      final j = jsonDecode(jsonEncode(rich.toJson())) as Map<String, Object?>;
      expect(j['shadow'], 'none');
      expect(TextRun.fromJson(j), rich);
      const shadowed = TextRun('b', shadow: Opt.value(TextShadowSpec(color: 5, opacity: 0.5, blurPx: 2, offset: Offset2(1, 2))));
      expect(TextRun.fromJson(jsonDecode(jsonEncode(shadowed.toJson())) as Map<String, Object?>), shadowed);
      expect(TextRun.fromJson(const {'text': 'a', 'bold': false, 'italic': false}), const TextRun('a'));
      expect(() => TextRun.fromJson(const {'text': 'a', 'bold': 1, 'italic': false}), throwsFormatException);
      expect(() => TextRun.fromJson(const {'text': 'a', 'bold': false, 'italic': false, 'stroke': 'x'}), throwsFormatException);
    });
  });

  group('karaoke highlight variant (D-68)', () {
    final track = SubtitleTrackData(
      style: const SubtitleStyle(outline: StrokeStyle(color: 0xFF000000, widthPt: 3), shadow: ShadowStyle()),
      speakers: const [_anna],
      speakerDisplay: SpeakerDisplay.prefixAndColor,
      karaoke: const KaraokeSettings(
        mode: KaraokeMode.fill,
        highlight: CueStyleOverride(color: 0xFFFFD400, highlight: Opt.value(0x66000000), outline: Opt.value(StrokeStyle(color: 0xFF0000FF, widthPt: 9))),
      ),
    );
    final cue = cueOf('Hello big world',
        speaker: _anna.id,
        spans: [
          span(0, 5, const CueStyleOverride(color: 0xFF00FF00, sizeScale: 1.4, bold: true)),
          span(6, 9, const CueStyleOverride(outline: Opt.value(StrokeStyle(color: 0xFFFF0000, widthPt: 5)), underline: true)),
        ]);

    test('same JSON as the base apart from paint fields', () {
      final base = cueLayoutSpecOf(cue, track, _canvas);
      final hl = cueLayoutSpecOf(cue, track, _canvas, variant: CueLayoutVariant.karaokeHighlight);
      expect(jsonEncode(_withoutPaint(hl.toJson())), jsonEncode(_withoutPaint(base.toJson())));
      expect(hl.text, base.text);
      expect(hl.color, 0xFFFFD400);
      expect(hl.stroke, const TextStrokeSpec(color: 0xFF0000FF, widthPx: 3), reason: 'outline colour only, width kept');
      expect(hl.runs.every((r) => r.color == null && r.highlight == 0x66000000), isTrue);
      final widened = hl.runs.firstWhere((r) => r.text == 'big');
      expect(widened.stroke, const Opt.value(TextStrokeSpec(color: 0xFF0000FF, widthPx: 5)));
      expect(base, isNot(hl));
    });

    test('a track without karaoke styles gives the base for the highlight variant', () {
      final plain = track.copyWith(karaoke: const KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride.none));
      expect(cueLayoutSpecOf(cue, plain, _canvas, variant: CueLayoutVariant.karaokeHighlight), cueLayoutSpecOf(cue, plain, _canvas));
    });

    test('metrics-changing highlight fields are rejected by assert', () {
      for (final bad in const [
        CueStyleOverride(bold: true),
        CueStyleOverride(italic: true),
        CueStyleOverride(sizeScale: 1.2),
        CueStyleOverride(fontFamily: 'inter'),
        CueStyleOverride(underline: true),
        CueStyleOverride(strike: true),
        CueStyleOverride(shadow: Opt.off()),
        CueStyleOverride(outline: Opt.off()),
      ]) {
        expect(isMetricsNeutralHighlight(bad), isFalse);
        final t = track.copyWith(karaoke: KaraokeSettings(mode: KaraokeMode.fill, highlight: bad.copyWith(color: 0xFF123456)));
        expect(() => cueLayoutSpecOf(cue, t, _canvas, variant: CueLayoutVariant.karaokeHighlight), throwsA(isA<AssertionError>()));
        expect(cueLayoutSpecOf(cue, t, _canvas), isNotNull, reason: 'the base variant ignores the highlight');
      }
      expect(isMetricsNeutralHighlight(KaraokeSettings.defaultHighlight), isTrue);
    });

    test('release builds ignore the non-neutral fields', () {
      const bad = CueStyleOverride(bold: true, sizeScale: 2, color: 0xFF123456, shadow: Opt.off(), outline: Opt.off());
      expect(metricsNeutralHighlightOf(bad), const CueStyleOverride(color: 0xFF123456));
    });
  });
}
