// OWNER: AIS-15
//
// The pipeline and re-split hand drafts WITH word timings to the generated-caption commands
// (D-69): the job result's drafts carry every recognised word, `toCommand` passes them to
// `AddGeneratedCaptionTrack`/`ReplaceGeneratedCaptions`, the created cues keep them, and
// "Regenerate -> re-split" keeps them for any preset.

import 'package:dovo_editor_core/eval.dart' show validate;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_ai/transcription.dart';
import 'package:dovo_render/plan.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../segmentation/words/word_support.dart';
import '../support/pipeline_fakes.dart';

const _fixtureWords = ['Welcome', 'to', 'the', 'harbour', 'tour.', 'We', 'start', 'at', 'the', 'lighthouse.'];

EditContext _ctx() => EditContext(ids: SeededIdGenerator(7), now: DateTime.utc(2026, 11, 22));

List<String> _wordTexts(List<SubtitleCueDraft> drafts) => [
      for (final d in drafts)
        for (final w in d.words) slice(d.text, w.range).replaceAll('\n', ''),
    ];

List<SubtitleCue> _cues(EditProject p, TrackId t) => p.tracks.firstWhere((l) => l.id == t).items.whereType<SubtitleCue>().toList();

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  test('the job result drafts carry every recognised word with its time', () async {
    final r = await h.start().$1.result;
    expectWordsValid(r.drafts);
    expect(_wordTexts(r.drafts), _fixtureWords);
    final first = r.drafts.first;
    // 'Welcome' 1.0-1.4 s on a clip at 0: recognised, so exact and not estimated.
    expect(first.range.start + first.words.first.start, 1000000);
    expect(first.range.start + first.words.first.end, 1400000);
    expect(first.words.first.estimated, isFalse);
  });

  test('toCommand -> AddGeneratedCaptionTrack: the generated cues keep the words', () async {
    final r = await h.start().$1.result;
    final command = r.toCommand() as AddGeneratedCaptionTrack;
    expect(command.cues.every((d) => d.words.isNotEmpty), isTrue);
    final out = applyCommand(h.project, command, _ctx());
    expect(out.rejection, isNull);
    expect(validate(out.project, only: out.createdTracks), isEmpty);
    final cues = _cues(out.project, out.createdTracks.single);
    expect(cues, hasLength(r.drafts.length));
    for (var i = 0; i < cues.length; i++) {
      expect(cues[i].start, r.drafts[i].range.start);
      expect(cues[i].words, r.drafts[i].words, reason: 'cue $i');
    }
  });

  test('re-split keeps the words and ReplaceGeneratedCaptions carries them onto the lane', () async {
    final r = await h.start().$1.result;
    final added = applyCommand(h.project, r.toCommand(), _ctx());
    final lane = added.createdTracks.single;
    for (final settings in const [
      SegmentationSettings(preset: SegmentationPreset.singleLine),
      SegmentationSettings(preset: SegmentationPreset.shortPhrases),
      SegmentationSettings(),
    ]) {
      final resplit = await h.service.resegment(r.provenance, settings, h.view());
      expectWordsValid(resplit, reason: '$settings');
      expect(_wordTexts(resplit), _fixtureWords, reason: '$settings');
      final replaced = applyCommand(added.project, ReplaceGeneratedCaptions(track: lane, provenance: r.provenance, cues: resplit), _ctx());
      expect(replaced.rejection, isNull);
      expect(validate(replaced.project, only: {lane}), isEmpty);
      final cues = _cues(replaced.project, lane);
      expect([for (final c in cues) c.words.length], [for (final d in resplit) d.words.length], reason: '$settings');
      expect([for (final c in cues) c.words], [for (final d in resplit) d.words], reason: '$settings');
    }
    // The same settings reproduce the job's drafts exactly, words included.
    expect(await h.service.resegment(r.provenance, r.provenance.segmentation, h.view()), r.drafts);
  });

  test('ranges in a regenerated range: the replaced cues keep their words', () async {
    final r = await h.start().$1.result;
    final added = applyCommand(h.project, r.toCommand(), _ctx());
    final lane = added.createdTracks.single;
    final second = r.drafts.last;
    final out = applyCommand(
      added.project,
      ReplaceGeneratedCaptions(track: lane, range: second.range, provenance: r.provenance, cues: [second]),
      _ctx(),
    );
    expect(out.rejection, isNull);
    final cues = _cues(out.project, lane);
    expect(cues.last.words, second.words);
  });
}
