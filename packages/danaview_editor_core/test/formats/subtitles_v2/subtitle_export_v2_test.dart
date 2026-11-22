// AIS-07: v2 export per SubtitleFileOptions (D-54), v1 bytes with styling off, file options.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart' show ExportSettings;
import 'package:test/test.dart';

import 'export_sample.dart';

String _show(List<int> b) => utf8.decode(b).replaceAll('\r', r'\r').replaceAll('‏', '<RLM>');

void main() {
  group('export fixtures (bytes per option set)', () {
    for (final e in exportOptionSets.entries) {
      for (final f in SubtitleFormat.values) {
        if (f == SubtitleFormat.srt && e.key == 'karaoke') continue;
        test('${e.key}.${f.extension}', () {
          final want = File('test/fixtures/subtitles_v2/export_${e.key}.${f.extension}').readAsBytesSync();
          final got = SubtitleCodec.serializeRich(exportSample, f, options: e.value);
          expect(_show(got), _show(want));
          expect(got, want);
        });
      }
    }

    test('SRT has no karaoke: the karaoke option alone writes v1 bytes', () {
      expect(
        SubtitleCodec.serializeRich(exportSample, SubtitleFormat.srt, options: exportOptionSets['karaoke']!),
        File('test/fixtures/subtitles_v2/export_v1.srt').readAsBytesSync(),
      );
    });

    test('hand-checked: styling, voice, karaoke and RTL in one VTT cue', () {
      const cue = RichSubtitleCue(1000000, 2000000, 'hi there',
          spans: [CueSpan(GraphemeRange(0, 2), CueStyleOverride(bold: true, color: 0xFF112233))],
          words: [
            CueWord(GraphemeRange(0, 2), 0, 300000),
            CueWord(GraphemeRange(3, 8), 500000, 1000000),
          ],
          speaker: 'A&B');
      expect(
        utf8.decode(SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all)),
        'WEBVTT\n\nSTYLE\n::cue(.dv0) { color: #112233; }\n\n'
        '00:00:01.000 --> 00:00:02.000\n'
        '<v A&amp;B><b><c.dv0>hi</c></b><00:00:01.300> <00:00:01.500>there</v>\n\n',
      );
      expect(
        utf8.decode(SubtitleCodec.serializeRich([cue], SubtitleFormat.srt, options: SubtitleFileOptions.all)),
        '1\r\n00:00:01,000 --> 00:00:02,000\r\nA&amp;B: <b><font color="#112233">hi</font></b> there\r\n\r\n',
      );
    });
  });

  group('v1 bytes with styling off', () {
    final corpus = [
      'basic.srt',
      'bom_utf8.srt',
      'cjk.srt',
      'cp1252.srt',
      'cr_only.srt',
      'latin1_undefined.srt',
      'malformed.srt',
      'rtl.srt',
      'tolerant.srt',
      'utf16be_bom.srt',
      'utf16le_bom.srt',
      'vtt_bom_crlf.vtt',
      'vtt_full.vtt',
    ];
    for (final name in corpus) {
      test(name, () {
        final r = SubtitleCodec.parse(File('test/fixtures/subtitles/$name').readAsBytesSync());
        final rich = [for (final c in r.cues) RichSubtitleCue.fromV1(c)];
        for (final f in SubtitleFormat.values) {
          for (final offset in [0, 250000, -1500000]) {
            for (final bom in [false, true]) {
              expect(
                SubtitleCodec.serializeRich(rich, f, options: SubtitleFileOptions.v1, offset: offset, bom: bom),
                SubtitleCodec.serialize(r.cues, f, offset: offset, bom: bom),
                reason: '$name via $f offset $offset bom $bom',
              );
            }
          }
        }
      });
    }

    test('v1 random markup (the v1 round-trip generator) gives v1 bytes', () {
      const alphabet = [
        'a', 'b', 'Z', ' ', '1', '42', '.', ',', ':', '-', '>', '<', '&', ';', '"', "'", '#', '{', '}', //
        '你', '好', 'é', 'ש', 'م', '😀', '&amp;', '&lt;', '&#65;', '->', '\\', '<u>', '</i>',
      ];
      final r = math.Random(20261122);
      for (var round = 0; round < 200; round++) {
        final lines = <String>[];
        for (var i = 0, n = 1 + r.nextInt(3); i < n; i++) {
          final sb = StringBuffer();
          for (var j = 0, m = 1 + r.nextInt(8); j < m; j++) {
            sb.write(alphabet[r.nextInt(alphabet.length)]);
          }
          var line = sb.toString().trim();
          if (line.isEmpty) line = 'x';
          line = switch (r.nextInt(5)) {
            0 => '<i>$line</i>',
            1 => '<b>$line</b>',
            2 => '<i>$line<b>z</b></i>',
            _ => line,
          };
          lines.add(line);
        }
        // Balanced v1 model text, as the v1 parser produces. Spans cannot hold an empty element
        // (`<i></i>`, which shows nothing), so those are removed from the v1 side first.
        final parsed = SubtitleCodec.parse(SubtitleCodec.serialize(
                [SubtitleCueData(1000, 2000000, lines.join('\n'))], SubtitleFormat.srt))
            .cues;
        if (parsed.isEmpty) continue;
        var text = parsed.single.text;
        for (var prev = ''; prev != text;) {
          prev = text;
          text = text.replaceAll(RegExp(r'<([ib])></\1>'), '');
        }
        final v1 = [SubtitleCueData(parsed.single.startUs, parsed.single.endUs, text)];
        for (final f in SubtitleFormat.values) {
          expect(
            utf8.decode(SubtitleCodec.serializeRich([for (final c in v1) RichSubtitleCue.fromV1(c)], f,
                options: SubtitleFileOptions.v1)),
            utf8.decode(SubtitleCodec.serialize(v1, f)),
            reason: 'round $round $f ${jsonEncode(v1.single.text)}',
          );
        }
      }
    });

    test('fromV1 / toV1', () {
      const c = SubtitleCueData(0, 1000, '<i>a <b>b</b></i> <u>c');
      final rich = RichSubtitleCue.fromV1(c);
      expect(rich.text, 'a b <u>c');
      expect(rich.spans, [
        const CueSpan(GraphemeRange(0, 2), CueStyleOverride(italic: true)),
        const CueSpan(GraphemeRange(2, 3), CueStyleOverride(bold: true, italic: true)),
      ]);
      expect(rich.toV1(), c);
    });
  });

  group('writer rules', () {
    test('rich escaping is lossless: -->, {\\ overrides, entities, < > &', () {
      const text = 'a --> b {\\an8} &amp; <x> AT&T';
      const cue = RichSubtitleCue(0, 1000000, text, spans: [CueSpan(GraphemeRange(0, 1), CueStyleOverride(bold: true))]);
      for (final f in SubtitleFormat.values) {
        final back = SubtitleCodec.parse(SubtitleCodec.serializeRich([cue], f, options: SubtitleFileOptions.all));
        expect(back.issues, isEmpty);
        expect(back.richCues.single.text, text, reason: '$f');
      }
    });

    test('lines are trimmed and blank lines dropped; spans and words follow', () {
      const cue = RichSubtitleCue(0, 1000000, '  one  \n\n two ',
          spans: [CueSpan(GraphemeRange(10, 13), CueStyleOverride(underline: true))],
          words: [CueWord(GraphemeRange(2, 5), 0, 500000), CueWord(GraphemeRange(10, 13), 500000, 1000000)]);
      final b = SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all);
      expect(utf8.decode(b), 'WEBVTT\n\n00:00:00.000 --> 00:00:01.000\none\n<00:00:00.500><u>two</u>\n\n');
      final back = SubtitleCodec.parse(b).richCues.single;
      expect(back.text, 'one\ntwo');
      expect(back.spans, [const CueSpan(GraphemeRange(4, 7), CueStyleOverride(underline: true))]);
      expect(back.words, [
        const CueWord(GraphemeRange(0, 3), 0, 500000),
        const CueWord(GraphemeRange(4, 7), 500000, 1000000),
      ]);
    });

    test('a single word from the cue start keeps its tag', () {
      const cue = RichSubtitleCue(2000000, 3000000, 'solo', words: [CueWord(GraphemeRange(0, 4), 0, 1000000)]);
      final b = SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all);
      expect(utf8.decode(b), contains('<00:00:02.000>solo'));
      expect(SubtitleCodec.parse(b).richCues.single.words, cue.words);
    });

    test('invalid words are skipped on export', () {
      const cue = RichSubtitleCue(0, 1000000, 'a b c', words: [
        CueWord(GraphemeRange(0, 1), 0, 2000000), // past the cue end
        CueWord(GraphemeRange(2, 3), 300000, 200000), // end before start
        CueWord(GraphemeRange(4, 5), 600000, 1000000),
      ]);
      final b = SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all);
      expect(utf8.decode(b), contains('a b <00:00:00.600>c'));
    });

    test('automatic options resolve from the cues', () {
      const named = [RichSubtitleCue(0, 1000000, 'hi', speaker: 'Ann')];
      const rtl = [RichSubtitleCue(0, 1000000, 'שלום'), RichSubtitleCue(1000000, 2000000, 'עולם')];
      const auto = SubtitleFileOptions();
      expect(utf8.decode(SubtitleCodec.serializeRich(named, SubtitleFormat.srt, options: auto)), contains('Ann: hi'));
      expect(utf8.decode(SubtitleCodec.serializeRich(rtl, SubtitleFormat.srt, options: auto)), contains('‏שלום'));
      const ltr = [RichSubtitleCue(0, 1000000, 'hello'), RichSubtitleCue(1000000, 2000000, 'שלום')];
      expect(utf8.decode(SubtitleCodec.serializeRich(ltr, SubtitleFormat.srt, options: auto)), isNot(contains('‏')));
    });

    test('speaker names are sanitized', () {
      const cue = RichSubtitleCue(0, 1000000, 'x', speaker: ' Ann\n<Lee> ');
      expect(utf8.decode(SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all)),
          contains('<v Ann &lt;Lee&gt;>x</v>'));
      expect(SubtitleCodec.parse(SubtitleCodec.serializeRich([cue], SubtitleFormat.vtt, options: SubtitleFileOptions.all))
          .richCues
          .single
          .speaker, 'Ann <Lee>');
    });
  });

  group('SubtitleFileOptions', () {
    test('D-54 defaults and resolution', () {
      const d = SubtitleFileOptions();
      expect(d.keepStyling, isTrue);
      expect(d.karaokeTimings, isFalse);
      expect(d.speakerNames, isNull);
      expect(d.rtlMarks, isNull);
      expect(d.isResolved, isFalse);
      final r = d.resolvedFor(showsSpeakerNames: true, rtl: false);
      expect(r, const SubtitleFileOptions(speakerNames: true, rtlMarks: false));
      expect(r.isResolved, isTrue);
      expect(const SubtitleFileOptions(speakerNames: false).resolvedFor(showsSpeakerNames: true, rtl: true).speakerNames,
          isFalse);
    });

    test('resolvedForTrack', () {
      const d = SubtitleFileOptions();
      final rtlTrack =
          d.resolvedForTrack(direction: SubtitleDirection.rtl, showsPrefix: SpeakerDisplay.prefix.showsPrefix, hasSpeakers: true);
      expect(rtlTrack.rtlMarks, isTrue);
      expect(rtlTrack.speakerNames, isTrue);
      final noSpeakers = d.resolvedForTrack(direction: SubtitleDirection.ltr, showsPrefix: true, hasSpeakers: false);
      expect(noSpeakers.speakerNames, isFalse);
      expect(noSpeakers.rtlMarks, isFalse);
      final colourOnly = d.resolvedForTrack(
          direction: SubtitleDirection.auto,
          showsPrefix: SpeakerDisplay.color.showsPrefix,
          hasSpeakers: true,
          cueTexts: ['שלום', 'עולם', 'hello']);
      expect(colourOnly.speakerNames, isFalse);
      expect(colourOnly.rtlMarks, isTrue);
      expect(
          d.resolvedForTrack(direction: SubtitleDirection.auto, showsPrefix: false, hasSpeakers: false, cueTexts: ['a', 'ש'])
              .rtlMarks,
          isFalse);
    });

    test('value semantics and ExportSettings carries the options', () {
      expect(const SubtitleFileOptions(), const SubtitleFileOptions());
      expect(const SubtitleFileOptions().hashCode, const SubtitleFileOptions().hashCode);
      expect(SubtitleFileOptions.v1, isNot(SubtitleFileOptions.all));
      expect(SubtitleFileOptions.v1.copyWith(keepStyling: true),
          const SubtitleFileOptions(speakerNames: false, karaokeTimings: false, rtlMarks: false));
      final s = ExportSettings();
      expect(s.subtitleFileOptions, const SubtitleFileOptions());
      final t = s.copyWith(subtitleFileOptions: SubtitleFileOptions.v1);
      expect(t.subtitleFileOptions, SubtitleFileOptions.v1);
      expect(t, isNot(s));
      expect(t.copyWith(), t);
      expect(t.copyWith().hashCode, t.hashCode);
      expect(s.copyWith(preset: s.preset).subtitleFileOptions, const SubtitleFileOptions());
    });
  });
}
