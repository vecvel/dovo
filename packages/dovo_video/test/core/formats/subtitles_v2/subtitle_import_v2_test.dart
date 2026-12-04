// AIS-07: the v2 import mapping (D-54) on the hand-written fixtures.

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_video/core/formats.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

Uint8List fx(String name) => File('test/core/fixtures/subtitles_v2/$name').readAsBytesSync();
SubtitleParseResult parseFx(String name) => SubtitleCodec.parse(fx(name), hint: SubtitleFormat.srt);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);
CueWord word(int s, int e, int t0Ms, int t1Ms) => CueWord(GraphemeRange(s, e), t0Ms * 1000, t1Ms * 1000);

const bold = CueStyleOverride(bold: true);
const italic = CueStyleOverride(italic: true);
const underline = CueStyleOverride(underline: true);

void main() {
  group('styles', () {
    test('SRT: <b> <i> <u> and <font color> map to spans', () {
      final r = parseFx('styles.srt');
      expect(r.issues, isEmpty);
      final c = r.richCues;
      expect(c, hasLength(4));
      expect(c[0].text, 'Bold italic under');
      expect(c[0].spans, [span(0, 4, bold), span(5, 11, italic), span(12, 17, underline)]);
      expect(c[1].text, 'orange bold orange plain');
      expect(c[1].spans, [
        span(0, 7, const CueStyleOverride(color: 0xFFFF8800)),
        span(7, 18, const CueStyleOverride(bold: true, color: 0xFFFF8800)),
      ]);
      expect(c[2].text, 'red & green\nboth lines');
      expect(c[2].spans, [
        span(0, 3, const CueStyleOverride(color: 0xFFFF0000)),
        span(6, 11, const CueStyleOverride(color: 0xFF00FF00)),
        span(12, 22, const CueStyleOverride(italic: true, underline: true)),
      ]);
      expect(c[3].text, 'no colour unclosed bold');
      expect(c[3].spans, [span(10, 23, bold)]);
      expect(r.styledCueCount, 4);
      // v1 view is unchanged: <u> and <font> stripped, <b>/<i> kept.
      expect(r.cues[0].text, '<b>Bold</b> <i>italic</i> under');
    });

    test('VTT: <c> classes resolve from STYLE (colour and background only) and default classes', () {
      final r = parseFx('styles.vtt');
      expect(r.format, SubtitleFormat.vtt);
      final c = r.richCues;
      expect(c, hasLength(3));
      expect(c[0].text, 'hot and calm');
      expect(c[0].spans, [
        span(0, 3, const CueStyleOverride(color: 0xFFFF0000, highlight: Opt.value(0x80000000))),
        span(8, 12, const CueStyleOverride(color: 0xFF0080FF)),
      ]);
      expect(c[1].text, 'default classes size ignored none');
      expect(c[1].spans, [span(0, 15, const CueStyleOverride(color: 0xFFFFFF00, highlight: Opt.value(0xFF0000FF)))]);
      expect(c[2].text, 'under sky <3');
      expect(c[2].spans, [
        span(0, 6, underline),
        span(6, 9, const CueStyleOverride(underline: true, color: 0xFF0080FF)),
      ]);
    });

    test('CSS colour forms', () {
      expect(parseCssColor('#abc'), 0xFFAABBCC);
      expect(parseCssColor('#11223344'), 0x44112233);
      expect(parseCssColor('rgb(255, 0, 10)'), 0xFFFF000A);
      expect(parseCssColor('rgba(0,0,0,0.25)'), 0x40000000);
      expect(parseCssColor('rgb(100% 0% 0% / 50%)'), 0x80FF0000);
      expect(parseCssColor('transparent'), 0);
      expect(parseCssColor('Yellow'), 0xFFFFFF00);
      expect(parseCssColor('add'), isNull, reason: 'bare hex is not CSS');
      expect(parseCssColor('nonsense'), isNull);
    });
  });

  group('speakers', () {
    test('VTT <v Name> voices', () {
      final r = parseFx('voices.vtt');
      expect(r.richCues.map((c) => c.speaker), ['Anna', 'Bob Smith', null]);
      expect(r.richCues[1].text, 'Hi & welcome');
      expect(r.richCues[1].spans, [span(5, 12, italic)]);
      expect(r.speakerNames, ['Anna', 'Bob Smith']);
    });

    test('SRT NAME: prefix becomes the speaker when >= 80% of cues carry one', () {
      final r = parseFx('speakers.srt');
      final c = r.richCues;
      expect(c.map((e) => e.speaker), ['ANNA', 'BOB', 'Anna Lee', 'Dr. Who', null]);
      expect(c.map((e) => e.text), ['Hello', 'Hi, Anna', 'Two\nlines here', 'yes', 'No prefix here']);
      expect(c[1].spans, [span(4, 8, italic)]);
      // v1 keeps the prefix in the text.
      expect(r.cues[0].text, 'ANNA: Hello');
    });

    test('SRT below 80% (and URLs, clock times) keeps the text', () {
      final r = parseFx('speakers_below.srt');
      expect(r.richCues.map((e) => e.speaker), everyElement(isNull));
      expect(r.richCues.first.text, 'Note: this is a note');
    });
  });

  group('karaoke', () {
    test('VTT timestamp tags become words', () {
      final r = parseFx('karaoke.vtt');
      final c = r.richCues;
      expect(c, hasLength(4));
      expect(c[0].text, 'Never gonna give');
      expect(c[0].words, [word(0, 5, 0, 500), word(6, 11, 500, 1000), word(12, 16, 1000, 2000)]);
      expect(c[1].text, 'one two');
      expect(c[1].words, [word(0, 3, 200, 600), word(4, 7, 1000, 1500)], reason: 'whitespace-only segments end a word');
      expect(c[2].text, '你好。');
      expect(c[2].spans, [span(0, 2, bold)]);
      expect(c[2].words, [word(0, 1, 0, 300), word(1, 2, 300, 600), word(2, 3, 600, 1000)]);
      expect(c[3].words, [word(0, 4, 0, 500), word(5, 27, 500, 1000)], reason: 'backwards and outside tags dropped');
      expect(r.timedCueCount, 4);
      for (final cue in c) {
        expect(cue.words.every((w) => !w.estimated), isTrue);
      }
    });
  });

  group('RTL and emoji', () {
    test('U+200E/U+200F (raw and as entities) are stripped', () {
      final r = parseFx('rtl.srt');
      final c = r.richCues;
      expect(c[0].text, 'שלום עולם');
      expect(c[0].spans, [span(5, 9, bold)]);
      expect(c[1].text, 'مرحبا بالعالم\nLatin line');
      for (final cue in c) {
        expect(cue.text.contains('‎') || cue.text.contains('‏'), isFalse);
      }
    });

    test('emoji are text; spans count graphemes', () {
      final s = parseFx('emoji.srt').richCues.single;
      expect(s.text, 'I love this 😍 👨‍👩‍👧‍👦 🇺🇸 1️⃣');
      expect(s.spans, [span(12, 13, bold)]);
      final v = parseFx('emoji.vtt').richCues.single;
      expect(v.text, 'Party 🎉🎉 👍🏽');
      expect(v.speaker, 'Mia');
      expect(v.spans, [span(6, 8, const CueStyleOverride(color: 0xFFFFFF00))]);
      expect(v.words, [word(0, 5, 0, 800), word(6, 8, 800, 1400), word(9, 10, 1400, 2000)]);
    });

    test('a cue of only direction marks is dropped from richCues', () {
      final r = SubtitleCodec.parse(Uint8List.fromList('1\n00:00:01,000 --> 00:00:02,000\n&rlm;\n'.codeUnits));
      expect(r.cues, hasLength(1));
      expect(r.richCues, isEmpty);
    });
  });

  test('the v1 fixture corpus still parses to the same v1 cues and to rich cues', () {
    for (final name in ['basic.srt', 'tolerant.srt', 'cjk.srt', 'rtl.srt', 'vtt_full.vtt']) {
      final r = SubtitleCodec.parse(File('test/core/fixtures/subtitles/$name').readAsBytesSync());
      expect(r.richCues, hasLength(r.cues.length), reason: name);
    }
    final full = SubtitleCodec.parse(File('test/core/fixtures/subtitles/vtt_full.vtt').readAsBytesSync());
    expect(full.speakerNames, ['Bob']);
  });

  test('toString of rich cues never prints the text (rule 30)', () {
    const c = RichSubtitleCue(0, 1000, 'secret words', speaker: 'Anna');
    expect(c.toString(), isNot(contains('secret')));
    expect(c.toString(), isNot(contains('Anna')));
  });
}
