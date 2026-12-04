// OWNER: AIS-12
//
// AIS-12 acceptance: a plain v1 cue gives byte-identical spec JSON to v1 (AI_STUDIO_PLAN §3.4),
// so 1.1 sprite cache keys stay valid. Also: a v1 cue with `<b>`/`<i>` markup, migrated to spans
// by the production s1 → s2 step, gives v1's JSON for the markup cue.

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  const canvases = [
    CanvasSpec(),
    CanvasSpec(aspect: AspectRatio.portrait9x16, baseShortSide: 720),
    CanvasSpec(baseShortSide: 2160),
  ];
  const tracks = <String, SubtitleTrackData>{
    'default': SubtitleTrackData(),
    'styled': SubtitleTrackData(
      style: SubtitleStyle(
        fontFamily: 'playfair',
        fontSizePt: 56,
        bold: true,
        italic: true,
        color: 0xFFFFD400,
        background: null,
        outline: StrokeStyle(color: 0xFF101010, widthPt: 3),
        shadow: ShadowStyle(distancePt: 4, angleDeg: 45, blurPt: 5),
        maxLines: 3,
        maxWidth: 0.7,
        align: TextAlignH.left,
      ),
      position: SubtitlePosition.top,
    ),
    'box': SubtitleTrackData(style: SubtitleStyle(background: BoxStyle(color: 0xFF202020, opacity: 0.8, paddingPt: 10, cornerRadiusPt: 4))),
  };
  const texts = ['Hello world', 'Two\nlines', 'مرحبا بالعالم', 'Emoji 👨‍👩‍👧 🇯🇵 é', 'שלום', ' ', '1 < 2 > 0'];

  group('plain v1 cues keep v1 JSON', () {
    for (final t in tracks.entries) {
      for (final canvas in canvases) {
        test('${t.key} at ${canvas.widthPx}x${canvas.heightPx}', () {
          for (final text in texts) {
            final cue = cueOf(text);
            expect(specJson(cueLayoutSpecOf(cue, t.value, canvas)), specJson(v1CueLayoutSpecOf(cue, t.value, canvas)),
                reason: 'text #${texts.indexOf(text)}');
            expect(cueLayoutSpecOf(cue, t.value, canvas), v1CueLayoutSpecOf(cue, t.value, canvas));
          }
        });
      }
    }

    test('the 1.2.0 track defaults (no speakers, karaoke off, auto direction) change nothing', () {
      final cue = cueOf('Hello');
      final rich = const SubtitleTrackData().copyWith(
        speakerDisplay: SpeakerDisplay.prefixAndColor, // no speaker on the cue
        emotionStyles: true, // no emotion on the cue
        karaoke: const KaraokeSettings(mode: KaraokeMode.progressive), // base variant
      );
      expect(specJson(cueLayoutSpecOf(cue, rich, const CanvasSpec())),
          specJson(v1CueLayoutSpecOf(cue, const SubtitleTrackData(), const CanvasSpec())));
    });

    test('runs of a plain cue carry only text, bold and italic', () {
      final j = cueLayoutSpecOf(cueOf('Hello'), const SubtitleTrackData(), const CanvasSpec()).toJson();
      expect(j['runs'], [
        {'text': 'Hello', 'bold': false, 'italic': false},
      ]);
      expect(j.keys.toList(), [
        'runs', 'fontFamily', 'fontSizePx', 'bold', 'italic', 'color', 'letterSpacingPx', 'lineHeight', 'align', //
        'maxWidthPx', 'maxLines', 'box', 'stroke', 'shadow', 'direction', 'scale', 'canvasWidth', 'canvasHeight',
      ]);
    });
  });

  group('v1 markup cues migrated to spans keep v1 JSON', () {
    const markup = [
      'Say <i>hello</i> <b>now</b>!',
      '<B>bold <I>both</i></b> plain',
      '<i>open',
      '😀<b>🇯🇵</b>',
      '<b>Line one</b>\n<i>line two</i>',
      'a<i></i>b',
    ];
    for (final t in tracks.entries) {
      test(t.key, () {
        for (final m in markup) {
          final v1 = cueOf(m);
          final v2 = migrated(v1);
          expect(v2.text, isNot(contains('<b>')));
          expect(specJson(cueLayoutSpecOf(v2, t.value, const CanvasSpec())), specJson(v1CueLayoutSpecOf(v1, t.value, const CanvasSpec())),
              reason: m);
        }
      });
    }
  });

  test('schema-2 text is not parsed as markup', () {
    final s = cueLayoutSpecOf(cueOf('a <b>literal</b> tag'), const SubtitleTrackData(), const CanvasSpec());
    expect(s.runs, const [TextRun('a <b>literal</b> tag')]);
  });
}
