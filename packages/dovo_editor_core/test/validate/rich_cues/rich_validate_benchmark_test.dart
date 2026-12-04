// OWNER: AIS-02
//
// I10/I11 budget (AIS-02 acceptance): validating 3,000 rich cues on one track ≤ 2 ms, asserted
// with a 3× CI factor on the median of warm runs (the number is printed). As in CORE-08's
// validator benchmark, DV_PERF_STRICT=1 (a quiet dev Mac) asserts budget × 3; otherwise (a loaded
// runner) the limit is 4× looser.

import 'dart:io' show Platform;

import 'package:test/test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../support/random_project.dart';

const int ciFactor = 3;
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;
num _limit(num budget) => _perfStrict ? budget : budget * _looseFactor;
String get _perfMode => _perfStrict ? 'DV_PERF_STRICT=1' : 'loose ×$_looseFactor, no DV_PERF_STRICT';

int medianUs(int runs, void Function() body) {
  final sw = Stopwatch();
  final times = <int>[];
  for (var i = 0; i < runs; i++) {
    sw
      ..reset()
      ..start();
    body();
    sw.stop();
    times.add(sw.elapsedMicroseconds);
  }
  times.sort();
  return times[times.length ~/ 2];
}

/// A project whose one subtitle track holds [n] rich cues of 30 frames (every cue rich: spans,
/// marks, words, overrides, placement, emotion, speakers as `RandomRichCues` draws them).
EditProject richTrackProject(int n) {
  const rate = FrameRate.fps30;
  final when = DateTime.utc(2026, 10, 16);
  final gen = RandomRichCues(77);
  final ids = SeededIdGenerator(77);
  final data = gen.track(const SubtitleTrackData()).copyWith(speakers: [
    for (var k = 0; k < 6; k++) Speaker(id: ids.speakerId(), name: 'Speaker ${k + 1}', colorIndex: k),
  ]);
  final cues = <TimelineItem>[];
  for (var k = 0; k < n; k++) {
    final start = rate.timeOfFrame(k * 31);
    final base = SubtitleCue(id: ids.itemId(), start: start, duration: rate.timeOfFrame(k * 31 + 30) - start, text: 'x');
    var c = gen.cue(base, data.speakers);
    // Make every cue rich in the fields that cost the most (spans and words need the grapheme count).
    if (c.spans.isEmpty) c = c.copyWith(spans: [CueSpan(const GraphemeRange(0, 1), gen.style())]);
    cues.add(c);
  }
  final end = (cues.last as SubtitleCue).end;
  final video = MediaAsset(
    id: const MediaId('md_v'),
    kind: MediaKind.video,
    displayName: 'v',
    locator: AppRelativeLocator(AppRoot.documents, 'media/md_v'),
    ownership: MediaOwnership.managedCopy,
    fingerprint: MediaFingerprint(sizeBytes: 1, quickHash: 'q', duration: end),
    probe: MediaProbe(kind: MediaKind.video, duration: end, hasVideo: true, hasAudio: false, width: 1920, height: 1080),
    origin: MediaOrigin.files,
    addedAt: when,
  );
  return EditProject(
    id: const ProjectId('pr_bench'),
    meta: ProjectMeta(name: 'Bench', createdAt: when, updatedAt: when),
    timeline: Timeline(
      settings: const ProjectSettings(),
      tracks: [
        Track(id: const TrackId('tr_main'), kind: TrackKind.video, isMain: true, items: [
          MediaClip(id: const ItemId('it_v'), start: 0, duration: end, media: const MediaId('md_v'), visual: VisualProps.neutral),
        ]),
        Track(id: const TrackId('tr_sub'), kind: TrackKind.subtitle, subtitle: data, items: cues),
      ],
    ),
    pool: MediaPool({video.id: video}),
  );
}

void main() {
  final project = richTrackProject(3000);
  final cues = project.tracks.last.items.cast<SubtitleCue>();

  test('the benchmark track has 3,000 valid rich cues', () {
    expect(cues, hasLength(3000));
    expect(cues.every((c) => c.isRich && c.spans.isNotEmpty), isTrue);
    expect(cues.where((c) => c.words.isNotEmpty).length, greaterThan(1000));
    expect(cues.where((c) => c.emojiMarks.isNotEmpty).length, greaterThan(300));
    expect(cues.where((c) => c.speaker != null).length, greaterThan(1000));
    expect(validate(project), isEmpty);
  });

  test('validating 3,000 rich cues on one track ≤ 2 ms (×$ciFactor CI factor)', () {
    const only = {TrackId('tr_sub')};
    for (var i = 0; i < 30; i++) {
      validate(project, only: only);
    }
    final us = medianUs(41, () {
      if (validate(project, only: only).isNotEmpty) throw StateError('invalid');
    });
    // ignore: avoid_print
    print('validate 3,000 rich cues: median ${(us / 1000).toStringAsFixed(2)} ms');
    expect(us, lessThanOrEqualTo(_limit(2000 * ciFactor)), reason: 'median $us µs ($_perfMode)');
  });
}
