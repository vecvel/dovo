// OWNER: AIS-21
// EXTENDED: S5-W (the AIS-21 surfaces follow the rich-subtitles flag: these tests run with it on)
//
// SRT/VTT file options (D-54, U18) through the editor's subtitle IO: a track's exported bytes per
// option set equal AIS-07's fixtures; "Keep basic styling" off equals v1's output; D-54's automatic
// defaults per track; the full option × format matrix equals the codec on the same cues; a
// translated track is labelled "<Language> (translated)" and exports under its own language code;
// the exporter writes the chosen options; the import mapping summary (styles, speakers, karaoke).

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:dovo_editor/src/app/strings/subtitle_file_strings.dart';
import 'package:dovo_editor/src/editor/panels/subtitle_io.dart';
import 'package:dovo_editor_core/formats.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/testing.dart' show MemoryStoreFs;
import 'package:dovo_render/plan.dart';

import '../subtitle_io/subtitle_io_rig.dart' show RecordingHandoff, memEnvironment;
import 'v2_fixtures.dart';

String _show(List<int> b) => utf8.decode(b).replaceAll('\r', r'\r').replaceAll('‏', '<RLM>');

SubtitleParseResult _parse(String name) => SubtitleCodec.parse(coreFixture(name), hint: SubtitleIo.formatOf(name));

void main() {
  setUp(() => EditorFlags.debugAutoCaptionsOverride = true);
  tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

  group('exported bytes per option match the AIS-07 fixtures', () {
    final track = richTrack();
    for (final e in exportOptionSets.entries) {
      for (final f in SubtitleFormat.values) {
        if (f == SubtitleFormat.srt && e.key == 'karaoke') continue;
        test('${e.key}.${f.extension}', () {
          final want = coreFixture('export_${e.key}.${f.extension}');
          final got = SubtitleExporter.bytesOf(track, f, e.value);
          expect(_show(got), _show(want));
          expect(got, want);
        });
      }
    }

    test('SRT has no karaoke: the karaoke option alone writes the v1 SRT bytes', () {
      expect(SubtitleIo.fileBytesOf(track, SubtitleFormat.srt, exportOptionSets['karaoke']!), coreFixture('export_v1.srt'));
    });

    test('the track cues carry speaker names from the speaker table', () {
      final cues = SubtitleIo.richCuesOf(track);
      expect([for (final c in cues) c.speaker], ['Anna', 'Bob Smith', 'דנה', null, null]);
      expect(cues.first.words, hasLength(4));
      expect(cues.first.spans, hasLength(4));
    });
  });

  group('"Keep basic styling" off equals v1 output', () {
    for (final f in SubtitleFormat.values) {
      test('v1 track, ${f.extension}: styling off and every automatic option off writes SubtitleCodec.serialize bytes', () {
        final track = plainTrack();
        final v1 = SubtitleCodec.serialize(SubtitleIo.cuesOf(track), f);
        expect(SubtitleIo.fileBytesOf(track, f, const SubtitleFileOptions(keepStyling: false)), v1,
            reason: 'automatic speaker names and RTL marks stay off for a track without speakers or RTL text');
        expect(SubtitleIo.fileBytesOf(track, f, SubtitleFileOptions.v1), v1);
        expect(_show(SubtitleIo.fileBytesOf(track, f, SubtitleFileOptions.v1)), contains('<i>phrase</i>'));
      });

      test('rich track, ${f.extension}: v1 options write the v1 fixture (bold/italic only)', () {
        expect(SubtitleIo.fileBytesOf(richTrack(), f, SubtitleFileOptions.v1), coreFixture('export_v1.${f.extension}'));
      });
    }

    test('a v1 track keeps its <b>/<i> with styling on too (D-54 default)', () {
      final track = plainTrack();
      expect(SubtitleIo.fileBytesOf(track, SubtitleFormat.srt), SubtitleCodec.serialize(SubtitleIo.cuesOf(track), SubtitleFormat.srt));
    });
  });

  group('D-54 defaults per track', () {
    test('styling on, karaoke off; speaker names follow the name prefix; RTL marks follow the direction', () {
      const auto = SubtitleFileOptions();
      expect(auto.keepStyling, isTrue);
      expect(auto.karaokeTimings, isFalse);
      expect(SubtitleIo.optionsFor(richTrack(), auto).speakerNames, isFalse, reason: 'names hidden on the track');
      expect(SubtitleIo.optionsFor(richTrack(display: SpeakerDisplay.prefix), auto).speakerNames, isTrue);
      expect(SubtitleIo.optionsFor(richTrack(display: SpeakerDisplay.prefixAndColor), auto).speakerNames, isTrue);
      expect(SubtitleIo.optionsFor(richTrack(display: SpeakerDisplay.color), auto).speakerNames, isFalse);
      expect(SubtitleIo.optionsFor(richTrack(), auto).rtlMarks, isFalse, reason: 'auto: most cues are left-to-right');
      expect(SubtitleIo.optionsFor(richTrack(direction: SubtitleDirection.rtl), auto).rtlMarks, isTrue);
      expect(SubtitleIo.optionsFor(plainTrack(), auto).speakerNames, isFalse, reason: 'no speakers');
    });

    test('explicit values win over the defaults', () {
      final o = SubtitleIo.optionsFor(richTrack(display: SpeakerDisplay.prefix, direction: SubtitleDirection.rtl),
          const SubtitleFileOptions(speakerNames: false, rtlMarks: false));
      expect(o, const SubtitleFileOptions(speakerNames: false, rtlMarks: false));
    });

    test('a prefix-showing RTL track exports with names and marks by default', () {
      final track = richTrack(display: SpeakerDisplay.prefix, direction: SubtitleDirection.rtl);
      expect(SubtitleIo.fileBytesOf(track, SubtitleFormat.vtt),
          SubtitleCodec.serializeRich(SubtitleIo.richCuesOf(track), SubtitleFormat.vtt,
              options: const SubtitleFileOptions(speakerNames: true, rtlMarks: true)));
    });
  });

  group('matrix: every option combination × format equals the codec on the same cues', () {
    final track = richTrack();
    final cues = SubtitleIo.richCuesOf(track);
    for (final styling in [false, true]) {
      for (final speakers in [false, true]) {
        for (final karaoke in [false, true]) {
          for (final rtl in [false, true]) {
            final o = SubtitleFileOptions(keepStyling: styling, speakerNames: speakers, karaokeTimings: karaoke, rtlMarks: rtl);
            for (final f in SubtitleFormat.values) {
              test('$o ${f.extension}', () {
                final got = SubtitleIo.fileBytesOf(track, f, o);
                expect(got, SubtitleCodec.serializeRich(cues, f, options: o));
                final text = utf8.decode(got);
                expect(text.contains('<u>'), styling, reason: 'underline only with basic styling');
                expect(text.contains('Anna'), speakers);
                expect(text.contains('‏'), rtl);
                expect(text.contains('<00:00:01.400>'), karaoke && f == SubtitleFormat.vtt);
                if (!styling && !speakers && !rtl && !(karaoke && f == SubtitleFormat.vtt)) {
                  expect(got, coreFixture('export_v1.${f.extension}'));
                }
              });
            }
          }
        }
      }
    }
  });

  group('translated tracks', () {
    test('labelled "<Language> (translated)", other tracks keep their lane names', () {
      final project = v2Project();
      Track t(TrackId id) => project.tracks.firstWhere((x) => x.id == id);
      expect(SubtitleIo.isTranslated(t(V2.spanish)), isTrue);
      expect(SubtitleIo.exportLabelOf(project, t(V2.spanish)), 'Spanish (translated)');
      expect(SubtitleIo.translatedLabelOf(t(V2.spanish)), SubtitleFileStrings.translated('Spanish'));
      expect(SubtitleIo.exportLabelOf(project, t(V2.rich)), 'Rich');
      expect(SubtitleIo.translatedLabelOf(t(V2.rich)), isNull);
      expect(SubtitleIo.isGenerated(t(V2.spanish)), isFalse, reason: 'a translated track is not generated');
    });

    test('exports with its own language code: <project>.<bcp47>.srt|vtt', () {
      final project = v2Project();
      final es = project.tracks.firstWhere((x) => x.id == V2.spanish);
      expect(SubtitleIo.exportFileName(project, es, SubtitleFormat.srt), 'My Film.es.srt');
      expect(SubtitleIo.exportFileName(project, es, SubtitleFormat.vtt), 'My Film.es.vtt');
      final rich = project.tracks.firstWhere((x) => x.id == V2.rich);
      expect(SubtitleIo.exportFileName(project, rich, SubtitleFormat.srt), 'My Film.en.srt');
    });

    test('without a track language the translation target names the file and the label', () {
      final project = v2Project(tracks: [spanishTrack(language: null)]);
      final es = project.tracks.firstWhere((x) => x.id == V2.spanish);
      expect(SubtitleIo.languageOf(es), 'es', reason: 'not the source language of the provenance');
      expect(SubtitleIo.exportFileName(project, es, SubtitleFormat.srt), 'My Film.es.srt');
      expect(SubtitleIo.exportLabelOf(project, es), 'Spanish (translated)');
    });

    test('cues marked translated without provenance count as translated; an unknown language is named so', () {
      final t = Track(
        id: const TrackId('tr_x'),
        kind: TrackKind.subtitle,
        subtitle: const SubtitleTrackData(),
        items: [SubtitleCue(id: const ItemId('cu_x'), start: 0, duration: sec, text: 'x', origin: CueOrigin.translated)],
      );
      expect(SubtitleIo.translatedLabelOf(t), 'Unknown language (translated)');
    });
  });

  group('the exporter writes the chosen options', () {
    for (final e in exportOptionSets.entries) {
      for (final f in SubtitleFormat.values) {
        if (f == SubtitleFormat.srt && e.key == 'karaoke') continue;
        test('${e.key}.${f.extension} handed over as the fixture bytes', () async {
          final fs = MemoryStoreFs();
          final handoff = RecordingHandoff(fs);
          final env = memEnvironment(fs, files: handoff);
          final project = v2Project();
          final rich = project.tracks.firstWhere((x) => x.id == V2.rich);
          final out = await SubtitleExporter(env).export(project, rich, f, SubtitleHandoff.files, options: e.value);
          expect(out.status, SubtitleExportStatus.done);
          expect(out.fileName, 'My Film.en.${f.extension}');
          expect(handoff.calls.single.bytes, coreFixture('export_${e.key}.${f.extension}'));
        });
      }
    }

    test('the translated track is handed over as <project>.es.vtt', () async {
      final fs = MemoryStoreFs();
      final handoff = RecordingHandoff(fs);
      final project = v2Project();
      final es = project.tracks.firstWhere((x) => x.id == V2.spanish);
      final out = await SubtitleExporter(memEnvironment(fs, files: handoff)).export(project, es, SubtitleFormat.vtt, SubtitleHandoff.share);
      expect(out.fileName, 'My Film.es.vtt');
      expect(utf8.decode(handoff.calls.single.bytes), 'WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n<b>Negrita</b> y cursiva\n\n'
          '00:00:04.000 --> 00:00:06.000\nHola\n\n');
    });
  });

  group('import mapping summary', () {
    test('styles: which basic styles and on how many captions', () {
      final srt = SubtitleImportMapping.of(_parse('styles.srt'));
      expect(srt.styledCues, 4);
      expect(srt.styles, [SubtitleFileStyle.bold, SubtitleFileStyle.italic, SubtitleFileStyle.underline, SubtitleFileStyle.colour]);
      expect(srt.lines.first, 'Styles kept on 4 captions: bold, italic, underline, colour.');
      final vtt = SubtitleImportMapping.of(_parse('styles.vtt'));
      expect(vtt.styles, containsAll([SubtitleFileStyle.underline, SubtitleFileStyle.colour, SubtitleFileStyle.highlight]),
          reason: 'VTT classes give colour and background (highlight)');
    });

    test('speakers: VTT voices and the SRT NAME: prefix, in order of appearance', () {
      final vtt = SubtitleImportMapping.of(_parse('voices.vtt'));
      expect(vtt.speakers, isNotEmpty);
      expect(vtt.lines, contains(SubtitleFileStrings.speakersMapped(vtt.speakers)));
      final srt = SubtitleImportMapping.of(_parse('speakers.srt'));
      expect(srt.speakers, isNotEmpty);
      final below = SubtitleImportMapping.of(_parse('speakers_below.srt'));
      expect(below.speakers, isEmpty, reason: 'below 80% of cues the prefix stays text');
    });

    test('karaoke: word timings from VTT timestamp tags', () {
      final m = SubtitleImportMapping.of(_parse('karaoke.vtt'));
      expect(m.timedCues, greaterThan(0));
      expect(m.words, greaterThanOrEqualTo(m.timedCues));
      expect(m.lines.last, SubtitleFileStrings.wordTimingsMapped(m.timedCues, m.words));
    });

    test('the round trip of the export sample maps every feature', () {
      final m = SubtitleImportMapping.of(SubtitleCodec.parse(coreFixture('export_all.vtt'), hint: SubtitleFormat.vtt));
      expect(m.styles, SubtitleFileStyle.values);
      expect(m.speakers, ['Anna', 'Bob Smith', 'דנה']);
      expect(m.timedCues, 2);
      expect(m.words, 9);
      expect(m.toString(), isNot(contains('Anna')), reason: 'rule 30: no names in toString');
    });

    test('a v1 file maps nothing beyond bold/italic and the preview drafts carry the spans and words', () {
      final plain = SubtitleImportMapping.of(SubtitleCodec.parse(coreFixture('export_v1.srt'), hint: SubtitleFormat.srt));
      expect(plain.speakers, isEmpty);
      expect(plain.timedCues, 0);
      expect(plain.styles, everyElement(isIn([SubtitleFileStyle.bold, SubtitleFileStyle.italic])));
      final preview = SubtitleImportPreview(fileName: 'film.en.vtt', result: SubtitleCodec.parse(coreFixture('export_all.vtt')));
      expect(preview.mapping, SubtitleImportMapping.of(preview.result));
      expect(preview.drafts.first.words, hasLength(4));
      expect(preview.drafts.first.spans, isNotEmpty);
      expect(preview.drafts.first.text, 'Bold italic under red');
    });

    test('summary copy', () {
      expect(SubtitleFileStrings.speakersMapped(['A']), '1 speaker: A.');
      expect(SubtitleFileStrings.speakersMapped(['A', 'B', 'C', 'D', 'E']), '5 speakers: A, B, C and 2 more.');
      expect(SubtitleFileStrings.stylesMapped(1, [SubtitleFileStyle.bold]), 'Styles kept on 1 caption: bold.');
      expect(SubtitleFileStrings.wordTimingsMapped(40, 312), 'Word timings on 40 captions (312 words), for karaoke.');
      expect(const SubtitleImportMapping().isEmpty, isTrue);
    });
  });
}
