// OWNER: AIS-04
//
// FragmentCache with the schema-2 fields (AI_STUDIO_PLAN D-53): a one-cue style edit on a project
// of about 2,000 items plus a 3,000-cue rich subtitle track re-serializes only the edited cue, its
// track head and the small root objects, gives exactly the bytes of a cold encode, and takes ≤ 3 ms
// (median of warm runs, numbers printed). As in the CORE-22 budget test, the absolute 3 ms applies
// with DV_PERF_STRICT=1 (a quiet dev Mac); otherwise the incremental median must stay below a
// third of a same-run cache-miss encode of the same project.

import 'dart:io' show Platform;
import 'dart:math';

import 'package:test/test.dart';
import 'package:dovo_editor_core/codec.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../support/random_project.dart';
import '../support/codec_projects.dart';

const int _budgetUs = 3000;
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';

int _median(List<int> xs) => (List.of(xs)..sort())[xs.length ~/ 2];

/// About 2,000 decorated random items plus a rich subtitle track of [cues] cues.
EditProject _benchmarkProject({int cues = 3000}) {
  final base = decoratedRandomProject(11, const RandomProjectSpec(items: 2100));
  final gen = RandomRichCues(23);
  final data = gen.track(const SubtitleTrackData(language: 'en'));
  final items = [
    for (var i = 0; i < cues; i++)
      gen.cue(SubtitleCue(id: ItemId('it_rich${i.toString().padLeft(8, '0')}'), start: i * 1000000, duration: 900000, text: 'x'), data.speakers),
  ];
  final track = Track(id: const TrackId('tr_richbench01'), kind: TrackKind.subtitle, subtitle: data, items: items);
  return base.copyWith(timeline: base.timeline.copyWith(tracks: [...base.tracks, track]));
}

/// [base] after a committed one-cue style edit on the rich track (index [index]).
EditProject _styleEdit(EditProject base, int index, int n) {
  final t = base.tracks.length - 1;
  final track = base.tracks[t];
  final items = List.of(track.items);
  final cue = items[index] as SubtitleCue;
  items[index] = cue.copyWith(
    styleOverride: CueStyleOverride(bold: n.isEven, color: 0xFF000000 | (n * 7919 & 0xFFFFFF)),
    editedAfterGeneration: true,
  );
  final stamp = base.revision + 1 + n;
  final tracks = List.of(base.tracks)..[t] = track.copyWith(items: items, changedAt: stamp);
  return base.copyWith(
    timeline: base.timeline.copyWith(tracks: tracks, revision: stamp),
    meta: base.meta.copyWith(updatedAt: base.meta.updatedAt.add(Duration(seconds: n + 1)), editCount: base.meta.editCount + 1),
    docRevision: base.docRevision + 1,
  );
}

void main() {
  final base = _benchmarkProject();
  final richTrack = base.tracks.last;

  test('the benchmark project has about 2,000 items plus 3,000 rich cues', () {
    expect(richTrack.items, hasLength(3000));
    expect(richTrack.items.whereType<SubtitleCue>().where((c) => c.isRich).length, greaterThan(2500));
    expect(base.index.itemCount - 3000, inInclusiveRange(2000, 2600));
  });

  test('a warm re-encode after a one-cue style edit equals a cold encode and re-encodes only that cue', () {
    final codec = ProjectJsonCodec()..encode(base);
    final rnd = Random(3);
    for (var n = 0; n < 20; n++) {
      final edited = _styleEdit(base, rnd.nextInt(3000), n);
      codec.cache.resetStats();
      final warm = codec.encode(edited);
      expect(warm, ProjectJsonCodec().encode(edited), reason: 'edit $n');
      // Misses: the edited cue, its track, meta (the root's settings/view/pool/other tracks hit).
      expect(codec.cache.stats.misses, 3, reason: 'edit $n: ${codec.cache.stats}');
    }
  });

  test('incremental re-encode after a one-cue style edit ≤ 3 ms', () {
    final codec = ProjectJsonCodec();
    final rnd = Random(9);
    final cold = Stopwatch()..start();
    final full = codec.encode(base);
    cold.stop();
    for (var i = 0; i < 60; i++) {
      codec.encode(_styleEdit(base, rnd.nextInt(3000), i));
    }
    final sw = Stopwatch();
    final samples = <int>[];
    for (var i = 0; i < 101; i++) {
      final p = _styleEdit(base, rnd.nextInt(3000), 1000 + i);
      sw
        ..reset()
        ..start();
      codec.encode(p);
      sw.stop();
      samples.add(sw.elapsedMicroseconds);
    }
    final miss = <int>[];
    for (var i = 0; i < 11; i++) {
      final p = _styleEdit(base, rnd.nextInt(3000), 9000 + i);
      sw
        ..reset()
        ..start();
      ProjectJsonCodec().encode(p);
      sw.stop();
      miss.add(sw.elapsedMicroseconds);
    }
    final median = _median(samples);
    final medianMiss = _median(miss);
    // ignore: avoid_print
    print('rich project encode (${base.index.itemCount} items, ${(full.length / 1024).toStringAsFixed(0)} KiB): '
        'cold ${(cold.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms; '
        'one-cue style edit median ${(median / 1000).toStringAsFixed(3)} ms; '
        'cache-miss baseline median ${(medianMiss / 1000).toStringAsFixed(3)} ms');
    if (_perfStrict) {
      expect(median, lessThanOrEqualTo(_budgetUs), reason: 'median $median µs (DV_PERF_STRICT=1)');
    } else {
      expect(median, lessThanOrEqualTo(medianMiss / 3), reason: 'median $median µs vs cache-miss $medianMiss µs × 1/3 (loose)');
    }
  });
}
