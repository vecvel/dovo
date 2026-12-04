// OWNER: AIS-19
//
// The pure parts of the timing tools (AI_STUDIO_PLAN AIS-19): nudges, Set to playhead, split and
// merge as commands (never an overlap, always on the grid, one command each), the word estimate,
// the speech energy adapted from waveform peaks of the audible clips, and the timeline snapping's
// word boundaries while a cue edge is dragged.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/caches/waveform_cache.dart' show WaveformPyramid;
import 'package:dovo_editor/src/editor/panels/transcript/timing_tools.dart';
import 'package:dovo_editor/src/editor/timeline/snapping.dart';
import 'package:dovo_editor_core/eval.dart' show validate;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import 'timing_rig.dart';

final EditProject p0 = timingProject(const ProjectId('pr_timing'));

EditContext ctx() => EditContext(ids: SeededIdGenerator(5), now: DateTime.utc(2026, 11, 22));

EditProject run(EditProject p, EditCommand? c) {
  expect(c, isNotNull);
  final out = applyCommand(p, c!, ctx());
  expect(out.rejection, isNull, reason: '$c');
  return out.project;
}

SubtitleCue cueIn(EditProject p, ItemId id) => p.index.item(id)! as SubtitleCue;

void expectLaneValid(EditProject p) {
  final items = p.tracks.firstWhere((t) => t.id == Tm.t).items;
  for (var i = 0; i < items.length; i++) {
    expect(rate.isOnGrid(items[i].start) && rate.isOnGrid(items[i].end), isTrue, reason: '${items[i].id} on grid');
    if (i > 0) expect(items[i].start, greaterThanOrEqualTo(items[i - 1].end), reason: '${items[i].id} overlaps');
  }
  expect(validate(p), isEmpty);
}

/// Peaks at 200 pairs per second over [seconds]: loud (±100) inside [loud] (source seconds),
/// near silent (±1) elsewhere.
WaveformPyramid peaks(double seconds, List<(double, double)> loud) {
  final n = (seconds * 200).round();
  final data = Int8List(n * 2);
  for (var i = 0; i < n; i++) {
    final t = i / 200;
    final v = loud.any((r) => t >= r.$1 && t < r.$2) ? 100 : 1;
    data[2 * i] = -v;
    data[2 * i + 1] = v;
  }
  return WaveformPyramid(WaveformPyramid.buildLevels(data), basePairsPerSecond: 200, duration: (seconds * microsPerSecond).round());
}

void main() {
  group('nudges', () {
    test('start and end by ±1 frame and ±100 ms land on frames', () {
      expect(cueIn(run(p0, CueTiming.nudge(p0, Tm.a, CueEdge.start, TimingStep.frameForward)), Tm.a).start, frames(31));
      expect(cueIn(run(p0, CueTiming.nudge(p0, Tm.a, CueEdge.start, TimingStep.msBack)), Tm.a).start, frames(27));
      expect(cueIn(run(p0, CueTiming.nudge(p0, Tm.a, CueEdge.end, TimingStep.msForward)), Tm.a).end, frames(93));
      expect(cueIn(run(p0, CueTiming.nudge(p0, Tm.a, CueEdge.end, TimingStep.frameBack)), Tm.a).end, frames(89));
    });

    test('100 ms at a coarse grid still moves at least one frame', () {
      expect(CueTiming.steppedFrame(10, FrameRate.fps24.timeOfFrame(10), TimingStep.msForward, FrameRate.fps24), 12);
      expect(CueTiming.steppedFrame(10, const FrameRate(5, 1).timeOfFrame(10), TimingStep.msForward, const FrameRate(5, 1)), 11);
    });

    test('the whole cue moves with its words; it stops at the neighbours', () {
      final moved = cueIn(run(p0, CueTiming.nudge(p0, Tm.a, CueEdge.whole, TimingStep.frameForward)), Tm.a);
      expect(moved.range, TimeRange(frames(31), frames(91)));
      expect(moved.words, cueIn(p0, Tm.a).words, reason: 'a move keeps the relative word times');
      expect(CueTiming.nudge(p0, Tm.b, CueEdge.whole, TimingStep.frameForward), isNull, reason: 'c touches b');
      final back = run(p0, CueTiming.nudge(p0, Tm.b, CueEdge.whole, TimingStep.msBack));
      expect(cueIn(back, Tm.b).range, TimeRange(frames(117), frames(177)));
      expectLaneValid(back);
    });

    test('an edge never crosses a neighbour, zero or the other edge', () {
      final c = applyCommand(p0, CueTiming.nudge(p0, Tm.c, CueEdge.start, TimingStep.frameBack)!, ctx());
      expect(c.rejection, isNull);
      expect(c.noop, isTrue, reason: 'b ends where c starts');
      var p = p0;
      for (var i = 0; i < 80; i++) {
        p = applyCommand(p, CueTiming.nudge(p, Tm.a, CueEdge.end, TimingStep.msBack)!, ctx()).project;
      }
      expect(cueIn(p, Tm.a).range, TimeRange(frames(30), frames(31)));
      final l = applyCommand(p0, CueTiming.nudge(p0, Tm.l1, CueEdge.start, TimingStep.frameForward)!, ctx());
      expect(l.rejection, isA<TrackLocked>());
    });

    test('random nudges keep the lane valid', () {
      var p = p0;
      final ids = [Tm.a, Tm.b, Tm.c, Tm.d];
      for (var i = 0; i < 300; i++) {
        final cue = ids[i % 4];
        final edge = CueEdge.values[(i * 7) % 3];
        final step = TimingStep.values[(i * 5) % 4];
        final c = CueTiming.nudge(p, cue, edge, step);
        if (c == null) continue;
        final out = applyCommand(p, c, ctx());
        expect(out.rejection, isNull, reason: '$i $cue $edge $step');
        p = out.project;
      }
      expectLaneValid(p);
    });
  });

  group('playhead, split, merge, estimate', () {
    test('Set to playhead uses the frame under the playhead; the wrong side is null', () {
      expect(cueIn(run(p0, CueTiming.toPlayhead(p0, Tm.a, CueEdge.start, frames(45) + 10)), Tm.a).start, frames(45));
      expect(cueIn(run(p0, CueTiming.toPlayhead(p0, Tm.a, CueEdge.end, frames(100))), Tm.a).end, frames(100));
      expect(CueTiming.toPlayhead(p0, Tm.a, CueEdge.start, frames(90)), isNull);
      expect(CueTiming.toPlayhead(p0, Tm.a, CueEdge.end, frames(30)), isNull);
      final clamped = run(p0, CueTiming.toPlayhead(p0, Tm.b, CueEdge.end, frames(200)));
      expect(cueIn(clamped, Tm.b).end, frames(180), reason: 'clamped at c');
    });

    test('split needs the playhead strictly inside; merge needs a neighbour', () {
      final split = run(p0, CueTiming.splitAt(p0, Tm.b, 5 * s));
      expect(cueIn(split, Tm.b).range, TimeRange(4 * s, 5 * s));
      expect(CueTiming.splitAt(p0, Tm.b, 4 * s), isNull);
      expect(CueTiming.splitAt(p0, Tm.b, 6 * s), isNull);
      expect(CueTiming.merge(p0, Tm.a, previous: true), isNull);
      final merged = run(p0, CueTiming.merge(p0, Tm.b, previous: false));
      expect(cueIn(merged, Tm.b).range, TimeRange(4 * s, 8 * s));
      expect(merged.index.item(Tm.c), isNull);
      expect(cueIn(run(p0, CueTiming.merge(p0, Tm.c, previous: true)), Tm.b).text, 'Second line Third line');
    });

    test('estimate fills cues without words, one composite', () {
      final c = CueTiming.estimateWords(p0, [Tm.a, Tm.b, Tm.c, Tm.d]);
      expect(c, isA<CompositeCommand>());
      expect((c! as CompositeCommand).commands, hasLength(2));
      final p = run(p0, c);
      expect(cueIn(p, Tm.b).words.map((w) => w.estimated), [true, true]);
      expect(cueIn(p, Tm.a).words, cueIn(p0, Tm.a).words);
      expect(CueTiming.estimateWords(p0, [Tm.a, Tm.d]), isNull);
    });
  });

  group('speech snap', () {
    test('words: one composite, on grid, no overlap; nothing to snap to is a status', () {
      final plan = CueTiming.speechSnap(p0, Tm.t);
      expect(plan.status, SpeechSnapStatus.snapped);
      final p = run(p0, plan.command);
      expect(cueIn(p, Tm.a).range, TimeRange(frames(36), frames(82)));
      expectLaneValid(p);
      expect(CueTiming.speechSnap(p0, Tm.t, cues: {Tm.b, Tm.d}).status, SpeechSnapStatus.nothingToSnapTo);
      expect(CueTiming.speechSnap(p0, Tm.main).status, SpeechSnapStatus.noCues);
    });

    test('energy only', () {
      final plan = CueTiming.speechSnap(p0, Tm.t, cues: {Tm.b}, energy: speechOver([(4300, 5600)]));
      final p = run(p0, plan.command);
      expect(cueIn(p, Tm.b).range, TimeRange(frames(129), frames(172)));
    });

    test('the snap window pads the cues by the tolerance and half a second', () {
      expect(CueTiming.snapWindow(p0, Tm.t, cues: {Tm.b}), TimeRange(4 * s - 900000, 6 * s + 900000));
      expect(CueTiming.snapWindow(p0, Tm.t, cues: {Tm.a})!.start, 100000);
      expect(CueTiming.snapWindow(p0, Tm.t, cues: const {}), isNull);
    });
  });

  group('speech energy from waveform peaks', () {
    test('the audible clip gives an RMS envelope whose onset is the loud part', () {
      // The main clip plays its source from 0 at 1×: loud from 4.3 s to 5.6 s.
      final pyramid = peaks(20, [(4.3, 5.6)]);
      final window = TimeRange(3 * s, 7 * s);
      final env = speechEnergyOf(p0, window, (clip) => pyramid)!;
      expect(env.start, 3 * s);
      expect(env.values, hasLength(400));
      expect(env.hasSpeech, isTrue);
      expect(env.nearestOnset(4 * s, 400 * ms), closeTo(4.3 * s, 20 * ms));
      expect(env.nearestOffset(6 * s, 500 * ms), closeTo(5.6 * s, 20 * ms));
    });

    test('muted, silent, detached and peak-less clips give nothing', () {
      final pyramid = peaks(20, [(4.3, 5.6)]);
      final window = TimeRange(3 * s, 7 * s);
      expect(speechEnergyOf(p0, window, (clip) => null), isNull);
      EditProject withMain(MediaClip Function(MediaClip) f, {bool laneMuted = false}) {
        final tracks = [
          for (final t in p0.tracks) t.id == Tm.main ? t.copyWith(muted: laneMuted, items: [f(t.items.single as MediaClip)]) : t,
        ];
        return p0.copyWith(timeline: p0.timeline.copyWith(tracks: tracks));
      }

      expect(speechEnergyOf(withMain((c) => c.copyWith(audio: const AudioProps(muted: true))), window, (clip) => pyramid), isNull);
      expect(speechEnergyOf(withMain((c) => c.copyWith(audio: const AudioProps(volume: 0))), window, (clip) => pyramid), isNull);
      expect(speechEnergyOf(withMain((c) => c, laneMuted: true), window, (clip) => pyramid), isNull);
      expect(speechEnergyOf(withMain((c) => c.copyWith(detachedAudio: true)), window, (clip) => pyramid), isNull);
    });
  });

  group('timeline snapping: word boundaries of the dragged cue lane', () {
    test('a cue edge snaps to the nearest recognised word boundary; the guide says word', () {
      final snap = TimelineSnapping.forDrag(p0, dragged: {Tm.a}, wordsOf: Tm.t, thresholdPx: 8);
      expect(snap.words, isNotNull);
      // 2.6 s is the end of "world"; 8 px at 60 px/s reach 133 ms.
      expect(snap.snapTime(2 * s + 650 * ms, pxPerSecond: 60), 2 * s + 600 * ms);
      expect(snap.guide, const SnapGuide(2 * s + 600 * ms, SnapKind.itemEdge, word: true));
      expect(snap.engagements, 1);
    });

    test('a nearer item edge wins over a word; without wordsOf there are no word targets', () {
      final snap = TimelineSnapping.forDrag(p0, dragged: {Tm.b}, wordsOf: Tm.t, thresholdPx: 8);
      // From 2.9 s: a's end (3 s, an item edge) is in reach; the word end 2.6 s is not.
      expect(snap.snapTime(2 * s + 900 * ms, pxPerSecond: 60), 3 * s);
      expect(snap.guide?.word, isFalse);
      final plain = TimelineSnapping.forDrag(p0, dragged: {Tm.a}, thresholdPx: 8);
      expect(plain.words, isNull);
      expect(plain.snapTime(2 * s + 650 * ms, pxPerSecond: 60), 2 * s + 650 * ms);
      expect(TimelineSnapping.forDrag(p0, dragged: {Tm.a}, wordsOf: Tm.main, thresholdPx: 8).words, isNull);
    });

    test('disabled snapping ignores words too', () {
      final snap = TimelineSnapping.forDrag(p0, dragged: {Tm.a}, wordsOf: Tm.t, thresholdPx: 8);
      expect(snap.snapTime(2 * s + 650 * ms, pxPerSecond: 60, enabled: false), 2 * s + 650 * ms);
      expect(snap.guide, isNull);
    });
  });
}
