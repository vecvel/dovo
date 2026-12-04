// OWNER: AIS-19
//
// Snap to speech (AI_STUDIO_PLAN AIS-19): the energy envelope (threshold, onsets, offsets), the
// word-boundary index the timeline drag uses, and `snapCueEdges` / `planSpeechSnap` on fixtures
// with words, energy only and neither (a no-op with a status for the notice); the result never
// overlaps, is always on the grid and is one history entry; a property sweep over random lanes.

import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../framework/ops_support.dart';

const int ms = 1000;

/// A cue [k0, k0 + n) frames with [words] (relative µs; recognised unless `est`).
SubtitleCue wcue(String id, int k0, int n, String text, [List<CueWord> words = const []]) => SubtitleCue(
      id: ItemId(id),
      start: f(k0),
      duration: f(k0 + n) - f(k0),
      text: text,
      words: words,
    );

CueWord w(int g0, int g1, int startMs, int endMs, {bool est = false}) =>
    CueWord(GraphemeRange(g0, g1), startMs * ms, endMs * ms, estimated: est);

Track subLane(List<SubtitleCue> cues, {bool locked = false}) => lane('tr_sub', TrackKind.subtitle, cues, locked: locked);

EditProject withLane(Track sub) => project([
      lane('tr_main', TrackKind.video, [vclip('v', 0, 900)], main: true),
      sub,
    ]);

/// Silence (0.002) with speech (0.5) over [spans] (ms), 10 ms hops from 0 to [lengthMs].
EnergyEnvelope speech(List<(int, int)> spans, {int lengthMs = 30000, double noise = 0.002, double level = 0.5}) {
  final n = lengthMs ~/ 10;
  return EnergyEnvelope(start: 0, hop: 10 * ms, values: [
    for (var i = 0; i < n; i++) spans.any((s) => i * 10 >= s.$1 && i * 10 < s.$2) ? level : noise,
  ]);
}

void expectOnGridAndSorted(EditProject p) {
  final cues = p.tracks.firstWhere((t) => t.id == const TrackId('tr_sub')).items;
  for (var i = 0; i < cues.length; i++) {
    expect(rate.isOnGrid(cues[i].start), isTrue, reason: '${cues[i].id} start');
    expect(rate.isOnGrid(cues[i].end), isTrue, reason: '${cues[i].id} end');
    expect(cues[i].duration, greaterThan(0));
    if (i > 0) expect(cues[i].start, greaterThanOrEqualTo(cues[i - 1].end), reason: '${cues[i].id} overlaps');
  }
  expectValid(p);
}

void main() {
  group('EnergyEnvelope', () {
    test('threshold sits between the noise floor and the speech level', () {
      final e = speech([(1000, 2000)], lengthMs: 4000);
      expect(e.hasSpeech, isTrue);
      expect(e.threshold, closeTo(0.002 + 0.25 * (0.5 - 0.002), 1e-6));
      expect(e.end, 4000 * ms);
    });

    test('flat or near-silent envelopes have no speech', () {
      expect(EnergyEnvelope(start: 0, hop: 10 * ms, values: List.filled(100, 0.3)).hasSpeech, isFalse);
      expect(speech([(100, 500)], lengthMs: 1000, level: 0.005, noise: 0).hasSpeech, isFalse);
      expect(EnergyEnvelope(start: 0, hop: 10 * ms, values: const []).hasSpeech, isFalse);
      expect(() => EnergyEnvelope(start: 0, hop: 0, values: const [1]), throwsArgumentError);
    });

    test('onsets and offsets are the crossings nearest the probe within the tolerance', () {
      final e = speech([(1200, 2500), (3000, 3600)], lengthMs: 5000);
      expect(e.nearestOnset(1000 * ms, 400 * ms), 1200 * ms);
      expect(e.nearestOnset(2900 * ms, 400 * ms), 3000 * ms);
      expect(e.nearestOnset(500 * ms, 400 * ms), isNull, reason: 'out of reach');
      expect(e.nearestOffset(2300 * ms, 400 * ms), 2500 * ms);
      expect(e.nearestOffset(3700 * ms, 400 * ms), 3600 * ms);
      expect(e.nearestOffset(4500 * ms, 400 * ms), isNull);
    });

    test('a click shorter than 50 ms is not an onset; a 20 ms dip is not an offset', () {
      final click = speech([(1000, 1020), (1500, 2500)], lengthMs: 4000);
      expect(click.nearestOnset(1100 * ms, 400 * ms), 1500 * ms);
      final dip = speech([(1000, 1500), (1520, 2500)], lengthMs: 4000);
      expect(dip.nearestOffset(1500 * ms, 300 * ms), isNull);
      expect(dip.nearestOffset(2400 * ms, 300 * ms), 2500 * ms);
    });

    test('rms smooths peak levels over the window', () {
      final e = EnergyEnvelope.rms(start: 50 * ms, hop: 10 * ms, amplitudes: const [0, 0.3, 0, 0], window: 3);
      expect(e.start, 50 * ms);
      expect(e.values[0], closeTo(math.sqrt(0.09 / 2), 1e-6));
      expect(e.values[1], closeTo(math.sqrt(0.09 / 3), 1e-6));
      expect(e.values[3], 0);
    });
  });

  group('SpeechSnapIndex word boundaries', () {
    final index = SpeechSnapIndex.of([
      wcue('a', 30, 60, 'one two', [w(0, 3, 100, 400), w(4, 7, 500, 900)]),
      wcue('b', 120, 30, 'three four', [w(0, 5, 0, 300, est: true), w(6, 10, 300, 900, est: true)]),
    ]);

    test('recognised boundaries first, estimated ones only when none is in reach', () {
      expect(index.recognizedCount, 4);
      expect(index.estimatedCount, 3);
      expect(index.nearestBoundary(f(30) + 120 * ms, 50 * ms), WordBoundaryHit(f(30) + 100 * ms, estimated: false, distance: 20 * ms));
      expect(index.nearestBoundary(f(120) + 290 * ms, 50 * ms), WordBoundaryHit(f(120) + 300 * ms, estimated: true, distance: 10 * ms));
      expect(index.nearestBoundary(f(300), 50 * ms), isNull);
      expect(SpeechSnapIndex.of(const []).isEmpty, isTrue);
      expect(SpeechSnapIndex.of(const [], energy: speech([(0, 500)])).isEmpty, isFalse);
    });
  });

  group('snapCueEdges', () {
    test('words: start to the first word, end to the last word + 120 ms, floored and ceiled to frames', () {
      // Cue [1 s, 3 s); words at 1.213–1.6 s and 1.7–2.41 s.
      final c = wcue('a', 30, 60, 'one two', [w(0, 3, 213, 600), w(4, 7, 700, 1410)]);
      final snap = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate);
      expect(snap.startSource, SpeechSnapSource.words);
      expect(snap.endSource, SpeechSnapSource.words);
      expect(snap.to.start, f(36), reason: '1.213 s floors to frame 36 (1.2 s)');
      expect(snap.to.end, f(76), reason: '2.41 + 0.12 = 2.53 s ceils to frame 76 (2.5333 s)');
      expect(snap.to.start, lessThanOrEqualTo(c.start + 213 * ms));
      expect(snap.to.end, greaterThanOrEqualTo(c.start + 1410 * ms + 120 * ms));
    });

    test('a first word beyond the tolerance leaves the start (or falls back to the energy)', () {
      final c = wcue('a', 30, 60, 'one two', [w(0, 3, 600, 900), w(4, 7, 1000, 1500)]);
      final plain = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate);
      expect(plain.startSource, SpeechSnapSource.none);
      expect(plain.to.start, c.start);
      final withEnergy = SpeechSnapIndex.of([c], energy: speech([(1300, 2600)])).snapCueEdges(c, rate: rate);
      expect(withEnergy.startSource, SpeechSnapSource.energy);
      expect(withEnergy.to.start, f(39), reason: 'onset 1.3 s');
      expect(withEnergy.endSource, SpeechSnapSource.words, reason: 'words win for the end');
    });

    test('energy only: onset and offset within 400 ms, offset + linger', () {
      final c = wcue('a', 30, 60, 'no words');
      final snap = SpeechSnapIndex.of([c], energy: speech([(1250, 2800)])).snapCueEdges(c, rate: rate);
      expect(snap.startSource, SpeechSnapSource.energy);
      expect(snap.endSource, SpeechSnapSource.energy);
      expect(snap.to.start, f(37), reason: '1.25 s floors to frame 37');
      expect(snap.to.end, f(88), reason: '2.8 + 0.12 = 2.92 s ceils to frame 88');
    });

    test('energy can move the start earlier, never before the previous cue', () {
      final c = wcue('a', 30, 60, 'late cue');
      final env = speech([(800, 2950)]);
      final free = SpeechSnapIndex.of([c], energy: env).snapCueEdges(c, rate: rate);
      expect(free.to.start, f(24));
      final bounded = SpeechSnapIndex.of([c], energy: env).snapCueEdges(c, rate: rate, previousEnd: f(27));
      expect(bounded.to.start, f(27));
    });

    test('the end is capped by the next cue minus 2 frames', () {
      final c = wcue('a', 30, 60, 'one two', [w(0, 3, 0, 500), w(4, 7, 600, 1990)]);
      final snap = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate, nextStart: f(90));
      expect(snap.to.end, f(88));
    });

    test('neither words nor energy: unchanged, no source', () {
      final c = wcue('a', 30, 60, 'nothing');
      final snap = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate);
      expect(snap.hasSource, isFalse);
      expect(snap.changed, isFalse);
      final estimatedOnly = wcue('b', 30, 60, 'one two', [w(0, 3, 0, 1000, est: true), w(4, 7, 1000, 2000, est: true)]);
      expect(SpeechSnapIndex.of([estimatedOnly]).snapCueEdges(estimatedOnly, rate: rate).hasSource, isFalse,
          reason: 'estimated words are not speech');
      final silent = SpeechSnapIndex.of([c], energy: EnergyEnvelope(start: 0, hop: 10 * ms, values: List.filled(500, 0.2)));
      expect(silent.snapCueEdges(c, rate: rate).hasSource, isFalse);
    });

    test('an estimated last word (a corrected word) is never cut: the end uses the energy or stays', () {
      // Cue [1 s, 3 s); "one" recognised at 1.1–1.6 s, the edited "two" re-estimated at 1.7–2.8 s.
      final c = wcue('a', 30, 60, 'one two', [w(0, 3, 100, 600), w(4, 7, 700, 1800, est: true)]);
      final plain = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate);
      expect(plain.startSource, SpeechSnapSource.words);
      expect(plain.to.start, f(33));
      expect(plain.endSource, SpeechSnapSource.none, reason: 'not the previous word end + linger');
      expect(plain.to.end, c.end);
      final energy = SpeechSnapIndex.of([c], energy: speech([(1100, 2900)])).snapCueEdges(c, rate: rate);
      expect(energy.endSource, SpeechSnapSource.energy);
      expect(energy.to.end, f(91), reason: '2.9 + 0.12 = 3.02 s ceils to frame 91');
      final early = SpeechSnapIndex.of([c], energy: speech([(1100, 2650)])).snapCueEdges(c, rate: rate);
      expect(early.endSource, SpeechSnapSource.none, reason: '2.65 + 0.12 s would cut the word ending at 2.8 s');
      expect(early.to.end, c.end);
      for (final s in [plain, energy, early]) {
        expect(s.to.end, greaterThanOrEqualTo(c.start + 1800 * ms));
      }
    });

    test('an estimated first word is never cut: the start uses an earlier onset or stays', () {
      // Cue [1 s, 3 s); the edited "one" re-estimated at 1.0–1.25 s, "two" recognised at 1.3–2.4 s.
      final c = wcue('a', 30, 60, 'one two', [w(0, 3, 0, 250, est: true), w(4, 7, 300, 1400)]);
      final plain = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate);
      expect(plain.startSource, SpeechSnapSource.none, reason: 'not the second word at 1.3 s');
      expect(plain.to.start, c.start);
      expect(plain.endSource, SpeechSnapSource.words);
      expect(plain.to.end, f(76), reason: '2.4 + 0.12 = 2.52 s ceils to frame 76');
      final earlier = SpeechSnapIndex.of([c], energy: speech([(900, 2500)])).snapCueEdges(c, rate: rate);
      expect(earlier.startSource, SpeechSnapSource.energy);
      expect(earlier.to.start, f(27), reason: 'onset 0.9 s, before the word');
      final later = SpeechSnapIndex.of([c], energy: speech([(1150, 2500)])).snapCueEdges(c, rate: rate);
      expect(later.startSource, SpeechSnapSource.none, reason: 'onset 1.15 s would cut the word starting at 1.0 s');
      expect(later.to.start, c.start);
      // Only estimated words: no word evidence, the energy snaps both edges freely.
      final guesses = wcue('b', 30, 60, 'one two', [w(0, 3, 0, 1000, est: true), w(4, 7, 1000, 2000, est: true)]);
      final free = SpeechSnapIndex.of([guesses], energy: speech([(1200, 2700)])).snapCueEdges(guesses, rate: rate);
      expect(free.startSource, SpeechSnapSource.energy);
      expect(free.to.start, f(36));
      expect(free.endSource, SpeechSnapSource.energy);
      expect(free.to.end, f(85), reason: '2.7 + 0.12 = 2.82 s ceils to frame 85');
    });

    test('the cap can leave one frame; a result shorter than a frame keeps the old end', () {
      final c = wcue('a', 30, 3, 'hi', [w(0, 2, 0, 50)]);
      final capped = SpeechSnapIndex.of([c]).snapCueEdges(c, rate: rate, nextStart: f(33));
      expect(capped.to, TimeRange(f(30), f(31)), reason: 'the cap is frame 31');
      final one = wcue('b', 30, 1, 'hi', [w(0, 2, 0, 20)]);
      final kept = SpeechSnapIndex.of([one]).snapCueEdges(one, rate: rate, nextStart: f(31));
      expect(kept.to, one.range, reason: 'the cap (frame 29) is before the start: the old end stays');
      expect(kept.endSource, SpeechSnapSource.none);
    });
  });

  group('planSpeechSnap', () {
    final words = subLane([
      wcue('a', 30, 60, 'one two', [w(0, 3, 213, 600), w(4, 7, 700, 1410)]),
      wcue('b', 90, 60, 'three four', [w(0, 5, 100, 500), w(6, 10, 600, 1950)]),
      wcue('c', 200, 30, 'plain'),
    ]);

    test('whole lane: one composite of SetCueRange, one history entry, never overlapping, on grid', () {
      final p = withLane(words);
      final plan = planSpeechSnap(words, SpeechSnapIndex.ofTrack(words), rate: rate);
      expect(plan.status, SpeechSnapStatus.snapped);
      expect(plan.snaps.map((s) => s.cue.value), ['a', 'b', 'c']);
      expect(plan.changed.map((s) => s.cue.value), ['a', 'b']);
      final command = plan.command! as CompositeCommand;
      expect(command.label, 'Snap to speech');
      expect(command.commands, everyElement(isA<SetCueRange>()));
      final session = EditSession(p, ids: SeededIdGenerator(3), clock: () => when);
      final out = session.apply(command);
      expect(out.rejection, isNull);
      expect(session.history.length, 1);
      expectOnGridAndSorted(session.committedProject);
      final b = session.committedProject.index.item(const ItemId('b'))! as SubtitleCue;
      expect(b.start, f(93));
      expect(b.end, f(153), reason: '3 + 1.95 + 0.12 = 5.07 s ceils to frame 153 (c starts at 200)');
      expect(b.words.where((x) => !x.estimated), hasLength(2), reason: 'no word is cut');
      session.undo();
      expect(session.committedProject.timeline.tracks, p.timeline.tracks);
    });

    test('selected cues only; the rest keep their times', () {
      final plan = planSpeechSnap(words, SpeechSnapIndex.ofTrack(words), rate: rate, cues: {const ItemId('b')});
      expect(plan.snaps.map((s) => s.cue.value), ['b']);
      final out = applyCommand(withLane(words), plan.command!, ctx());
      expect(out.project.index.item(const ItemId('a'))!.range, words.items[0].range);
    });

    test('snapping twice changes nothing the second time', () {
      final p = applyCommand(withLane(words), planSpeechSnap(words, SpeechSnapIndex.ofTrack(words), rate: rate).command!, ctx()).project;
      final lane2 = p.tracks.firstWhere((t) => t.id == const TrackId('tr_sub'));
      final again = planSpeechSnap(lane2, SpeechSnapIndex.ofTrack(lane2), rate: rate);
      expect(again.status, SpeechSnapStatus.unchanged, reason: '${again.snaps}');
      expect(again.command, isNull);
    });

    test('energy only; neither is a no-op with nothingToSnapTo; an empty selection is noCues', () {
      final plainLane = subLane([wcue('a', 30, 60, 'one'), wcue('b', 120, 30, 'two')]);
      final energy = planSpeechSnap(plainLane, SpeechSnapIndex.ofTrack(plainLane, energy: speech([(1250, 2800), (4100, 4900)])), rate: rate);
      expect(energy.status, SpeechSnapStatus.snapped);
      final out = applyCommand(withLane(plainLane), energy.command!, ctx());
      expect(out.rejection, isNull);
      expectOnGridAndSorted(out.project);

      final none = planSpeechSnap(plainLane, SpeechSnapIndex.ofTrack(plainLane), rate: rate);
      expect(none.status, SpeechSnapStatus.nothingToSnapTo);
      expect(none.command, isNull);
      expect(none.snaps, hasLength(2));
      expect(planSpeechSnap(plainLane, SpeechSnapIndex.ofTrack(plainLane), rate: rate, cues: const {}).status, SpeechSnapStatus.noCues);
    });

    test('a locked lane is refused as a whole', () {
      final locked = subLane([wcue('a', 30, 60, 'one two', [w(0, 3, 213, 600)])], locked: true);
      final plan = planSpeechSnap(locked, SpeechSnapIndex.ofTrack(locked), rate: rate);
      final out = applyCommand(withLane(locked), plan.command!, ctx());
      expect(out.rejection, isA<TrackLocked>());
    });

    test('touching cues whose speech runs into each other never overlap', () {
      final lane1 = subLane([
        wcue('a', 0, 30, 'a', [w(0, 1, 0, 990)]),
        wcue('b', 30, 30, 'b'),
        wcue('c', 60, 30, 'c', [w(0, 1, 0, 990)]),
      ]);
      final plan = planSpeechSnap(lane1, SpeechSnapIndex.ofTrack(lane1, energy: speech([(0, 3000)], lengthMs: 4000)), rate: rate);
      final out = applyCommand(withLane(lane1), plan.command!, ctx());
      expect(out.rejection, isNull);
      expectOnGridAndSorted(out.project);
    });

    test('property: random lanes and envelopes always apply, stay on grid and never overlap', () {
      for (var seed = 0; seed < 150; seed++) {
        final r = math.Random(seed);
        final cues = <SubtitleCue>[];
        var k = r.nextInt(10);
        for (var i = 0; i < 2 + r.nextInt(8); i++) {
          final n = 1 + r.nextInt(60);
          final durMs = (f(k + n) - f(k)) ~/ ms;
          final ws = <CueWord>[];
          if (r.nextBool() && durMs > 20) {
            final a = r.nextInt(durMs ~/ 2);
            final b = a + 1 + r.nextInt(durMs - a - 1);
            ws.add(w(0, 1, a, b, est: r.nextInt(4) == 0));
          }
          cues.add(wcue('c$i', k, n, 'x', ws));
          k += n + (r.nextBool() ? 0 : r.nextInt(20));
        }
        final spans = [for (var i = 0; i < 6; i++) (r.nextInt(k * 34), r.nextInt(k * 34))].map((s) => (math.min(s.$1, s.$2), math.max(s.$1, s.$2))).toList();
        final sub = subLane(cues);
        final plan = planSpeechSnap(sub, SpeechSnapIndex.ofTrack(sub, energy: r.nextBool() ? speech(spans, lengthMs: k * 34 + 1000) : null), rate: rate);
        if (plan.command == null) continue;
        final out = applyCommand(withLane(sub), plan.command!, ctx());
        expect(out.rejection, isNull, reason: 'seed $seed: ${plan.snaps}');
        expectOnGridAndSorted(out.project);
      }
    });
  });
}
