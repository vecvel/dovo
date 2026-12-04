// OWNER: AIS-12
//
// AIS-12 acceptance: layer-order tests for every field of the D-52 table (1 track style,
// 2 emotion style, 3 speaker colour, 4 cue override, 5 span override, 6 karaoke highlight):
// each later layer wins per field, an absent field inherits, `Opt.off` switches a field off.

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

const _anna = Speaker(id: SpeakerId('sp_anna00000001'), name: 'Anna', colorIndex: 2);
const _canvas = CanvasSpec();

const _trackStyle = SubtitleStyle(
  fontFamily: 'figtree',
  fontSizePt: 40,
  color: 0xFFFFFFFF,
  outline: StrokeStyle(color: 0xFF000000, widthPt: 2),
  shadow: ShadowStyle(distancePt: 2, blurPt: 4),
);

SubtitleTrackData _track({bool emotion = true, SpeakerDisplay display = SpeakerDisplay.color}) => SubtitleTrackData(
      style: _trackStyle,
      speakers: const [_anna],
      emotionStyles: emotion,
      speakerDisplay: display,
      karaoke: const KaraokeSettings(mode: KaraokeMode.progressive, highlight: CueStyleOverride(color: 0xFF00FF00)),
    );

/// The cue's style with an emotion that sets [emotionStyle] (an injected table), the speaker and
/// a cue override, so all four cue-level layers are present.
EffectiveCueStyle _layers(CueStyleOverride emotionStyle, CueStyleOverride? cueOverride, {SubtitleTrackData? track}) =>
    effectiveCueStyle(
      cueOf('Hi', emotion: const CueEmotion(label: EmotionLabel.joy, confidence: 0.9), speaker: _anna.id, styleOverride: cueOverride),
      track ?? _track(),
      {EmotionLabel.joy: emotionStyle},
    );

void main() {
  group('cue-level layers (1–4)', () {
    test('track style only', () {
      final s = effectiveCueStyle(cueOf('Hi'), const SubtitleTrackData(style: _trackStyle));
      expect(s.fontFamily, 'figtree');
      expect(s.fontSizePt, 40);
      expect((s.bold, s.italic, s.underline, s.strike), (false, false, false, false));
      expect(s.color, 0xFFFFFFFF);
      expect(s.highlight, isNull);
      expect(s.outline, _trackStyle.outline);
      expect(s.shadow, _trackStyle.shadow);
      expect(s.track, _trackStyle);
    });

    test('track underline is layer 1', () {
      expect(effectiveCueStyle(cueOf('Hi'), const SubtitleTrackData(style: SubtitleStyle(underline: true))).underline, isTrue);
    });

    test('fontFamily: emotion over track, cue over emotion', () {
      expect(_layers(const CueStyleOverride(fontFamily: 'emo'), null).fontFamily, 'emo');
      expect(_layers(const CueStyleOverride(fontFamily: 'emo'), const CueStyleOverride(fontFamily: 'cue')).fontFamily, 'cue');
    });

    test('sizeScale: × track size, later layer replaces (not multiplies)', () {
      expect(_layers(const CueStyleOverride(sizeScale: 1.1), null).fontSizePt, closeTo(44, 1e-9));
      expect(_layers(const CueStyleOverride(sizeScale: 1.1), const CueStyleOverride(sizeScale: 2)).fontSizePt, 80);
    });

    test('bold and italic: emotion sets, cue clears', () {
      final e = _layers(const CueStyleOverride(bold: true, italic: true), null);
      expect((e.bold, e.italic), (true, true));
      final c = _layers(const CueStyleOverride(bold: true, italic: true), const CueStyleOverride(bold: false, italic: false));
      expect((c.bold, c.italic), (false, false));
    });

    test('underline and strike: emotion sets, cue clears', () {
      final e = _layers(const CueStyleOverride(underline: true, strike: true), null);
      expect((e.underline, e.strike), (true, true));
      final c = _layers(const CueStyleOverride(underline: true, strike: true), const CueStyleOverride(underline: false, strike: false));
      expect((c.underline, c.strike), (false, false));
    });

    test('color: track < emotion < speaker < cue', () {
      final noSpeakerColour = _track(display: SpeakerDisplay.prefix);
      expect(_layers(const CueStyleOverride(color: 0xFF111111), null, track: noSpeakerColour).color, 0xFF111111);
      expect(_layers(const CueStyleOverride(color: 0xFF111111), null).color, speakerPalette[2]);
      expect(_layers(const CueStyleOverride(color: 0xFF111111), const CueStyleOverride(color: 0xFF222222)).color, 0xFF222222);
      expect(speakerColorOf(const Speaker(id: SpeakerId('sp_x'), name: 'X', colorIndex: 10)), speakerPalette[2]);
    });

    test('speaker colour needs a known speaker and a colour display', () {
      final s = effectiveCueStyle(cueOf('Hi', speaker: const SpeakerId('sp_gone')), _track());
      expect(s.color, 0xFFFFFFFF);
      final viaRoster = effectiveCueStyle(cueOf('Hi', speaker: const SpeakerId('sp_lane')), _track(), defaultEmotionStyles,
          const [Speaker(id: SpeakerId('sp_lane'), name: 'L', colorIndex: 4)]);
      expect(viaRoster.color, speakerPalette[4], reason: 'explicit roster (speaker lanes)');
    });

    test('highlight: emotion value, cue off, cue value', () {
      expect(_layers(const CueStyleOverride(highlight: Opt.value(0xFF0000FF)), null).highlight, 0xFF0000FF);
      expect(_layers(const CueStyleOverride(highlight: Opt.value(0xFF0000FF)), const CueStyleOverride(highlight: Opt.off())).highlight,
          isNull);
      expect(_layers(CueStyleOverride.none, const CueStyleOverride(highlight: Opt.value(0xFF00FFFF))).highlight, 0xFF00FFFF);
    });

    test('outline: inherit keeps the track, off removes, value replaces', () {
      const red = StrokeStyle(color: 0xFFFF0000, widthPt: 4);
      expect(_layers(CueStyleOverride.none, null).outline, _trackStyle.outline);
      expect(_layers(const CueStyleOverride(outline: Opt.value(red)), null).outline, red);
      expect(_layers(const CueStyleOverride(outline: Opt.value(red)), const CueStyleOverride(outline: Opt.off())).outline, isNull);
    });

    test('shadow: inherit keeps the track, off removes, value replaces', () {
      const soft = ShadowStyle(blurPt: 12);
      expect(_layers(const CueStyleOverride(shadow: Opt.off()), null).shadow, isNull);
      expect(_layers(const CueStyleOverride(shadow: Opt.off()), const CueStyleOverride(shadow: Opt.value(soft))).shadow, soft);
    });

    test('emotion style needs the track switch and confidence >= 0.6', () {
      SubtitleCue cue(double c) => cueOf('Hi', emotion: CueEmotion(label: EmotionLabel.anger, confidence: c));
      expect(effectiveCueStyle(cue(0.6), _track()).color, 0xFFEF5350);
      expect(effectiveCueStyle(cue(0.6), _track()).bold, isTrue);
      expect(effectiveCueStyle(cue(0.59), _track()).color, 0xFFFFFFFF);
      expect(effectiveCueStyle(cue(0.9), _track(emotion: false)).color, 0xFFFFFFFF);
      expect(effectiveCueStyle(cueOf('Hi', emotion: const CueEmotion(label: EmotionLabel.neutral)), _track()).color, 0xFFFFFFFF);
    });

    test('the D-58 table', () {
      expect(defaultEmotionStyles[EmotionLabel.surprise], const CueStyleOverride(bold: true, sizeScale: 1.1));
      expect(defaultEmotionStyles[EmotionLabel.sarcasm], const CueStyleOverride(italic: true));
      expect(defaultEmotionStyles[EmotionLabel.sadness], const CueStyleOverride(italic: true, color: 0xFF90CAF9));
      expect(defaultEmotionStyles.containsKey(EmotionLabel.neutral), isFalse);
      expect(defaultEmotionStyles.length, EmotionLabel.values.length - 1);
    });
  });

  group('span layer (5) and karaoke layer (6) in the spec', () {
    // Cue override colour (layer 4), span colour (layer 5), karaoke colour (layer 6).
    final cue = cueOf('Hello world',
        styleOverride: const CueStyleOverride(color: 0xFF222222, bold: true),
        spans: [span(6, 11, const CueStyleOverride(color: 0xFF333333, bold: false))]);

    test('span wins over the cue override per field', () {
      final s = cueLayoutSpecOf(cue, _track(display: SpeakerDisplay.none), _canvas);
      expect(s.color, 0xFF222222);
      expect(s.bold, isFalse, reason: 'a span switches bold off, so the block is not bold');
      expect(s.runs, const [TextRun('Hello ', bold: true), TextRun('world', color: 0xFF333333)]);
    });

    test('karaoke highlight wins over span and cue colour', () {
      final s = cueLayoutSpecOf(cue, _track(display: SpeakerDisplay.none), _canvas, variant: CueLayoutVariant.karaokeHighlight);
      expect(s.color, 0xFF00FF00);
      expect(s.runs, const [TextRun('Hello ', bold: true), TextRun('world')]);
    });

    test('every span field resolves relative to the block', () {
      const red = StrokeStyle(color: 0xFFFF0000, widthPt: 5);
      final c = cueOf('abcdefghij', spans: [
        span(0, 1, const CueStyleOverride(fontFamily: 'inter')),
        span(1, 2, const CueStyleOverride(sizeScale: 1.5)),
        span(2, 3, const CueStyleOverride(underline: true)),
        span(3, 4, const CueStyleOverride(strike: true)),
        span(4, 5, const CueStyleOverride(highlight: Opt.value(0x80FFFF00))),
        span(5, 6, const CueStyleOverride(outline: Opt.value(red))),
        span(6, 7, const CueStyleOverride(outline: Opt.off())),
        span(7, 8, const CueStyleOverride(shadow: Opt.off())),
        span(8, 9, const CueStyleOverride(italic: true)),
        span(9, 10, const CueStyleOverride(fontFamily: 'figtree', sizeScale: 1)), // equals the block: plain
      ]);
      final s = cueLayoutSpecOf(c, const SubtitleTrackData(style: _trackStyle), _canvas);
      expect(s.runs, [
        const TextRun('a', fontFamily: 'inter'),
        const TextRun('b', fontSizePx: 60),
        const TextRun('c', underline: true),
        const TextRun('d', strike: true),
        const TextRun('e', highlight: 0x80FFFF00),
        const TextRun('f', stroke: Opt.value(TextStrokeSpec(color: 0xFFFF0000, widthPx: 5))),
        const TextRun('g', stroke: Opt.off()),
        const TextRun('h', shadow: Opt.off()),
        const TextRun('i', italic: true),
        const TextRun('j'),
      ]);
    });
  });
}
