// OWNER: AIS-19
//
// Snap cue edges to speech (AI_STUDIO_PLAN AIS-19). Pure Dart.
//
// * [EnergyEnvelope]: a loudness curve over timeline time (RMS per hop, 10 ms by default). The
//   editor adapts it from UX-21's waveform peaks of the audible clips; tests build it from
//   numbers. Its speech threshold is adaptive: the noise floor (10th percentile) plus a quarter of
//   the way to the loudest value (so sparse speech in a long envelope still counts). A flat
//   envelope (no dynamics, or quieter than [EnergyEnvelope.minLevel]) has no speech and snaps
//   nothing. Onsets are rising crossings that
//   stay loud for 80% of the next 50 ms; offsets are falling crossings followed by as much quiet.
// * [SpeechSnapIndex]: the word boundaries of a lane's cues on the timeline (recognised words
//   first, estimated ones only when no recognised boundary is in reach) plus an optional energy
//   envelope. The timeline uses [SpeechSnapIndex.nearestBoundary] while a cue edge is dragged.
// * [SpeechSnapIndex.snapCueEdges] (tolerance 400 ms):
//   - start: the first word's start when that word is recognised and within the tolerance, else
//     the speech onset nearest the start within the tolerance, else unchanged;
//   - end: the last word's end when that word is recognised, else the speech offset nearest the
//     end within the tolerance; plus 120 ms of linger, capped by the next cue's start minus 2
//     frames;
//   - on the grid: the start is floored and the end ceiled to frames, so a word is never cut; the
//     start never goes before the previous cue's end (or 0); a result shorter than a frame keeps
//     the old end, and if that is still too short the cue is left alone.
//   Estimated words are not speech evidence (they are proportional guesses), so a cue with only
//   estimated words snaps to the energy or not at all. In a cue that mixes them (a word the user
//   corrected is re-estimated), an estimated first or last word is never cut: that edge never
//   jumps to an inner recognised word, and the energy may move it only so far that the word stays
//   inside the cue, else the edge is left alone.
// * [planSpeechSnap]: one cue, several cues or a whole lane, in lane order (each cue sees its
//   neighbours' new times, so the result never overlaps), as one `CompositeCommand` of
//   `SetCueRange`s: one history entry. Words keep their timeline times (a same-length change is
//   applied edge by edge so `SetCueRange` does not treat it as a move). Its [SpeechSnapStatus] tells the UI what to say when there
//   was nothing to snap to.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../ids/ids.dart';
import '../model/items.dart';
import '../model/track.dart';
import '../time/time.dart';
import 'edit_command.dart';

/// A loudness curve over timeline time (see the file header).
@immutable
final class EnergyEnvelope {
  EnergyEnvelope._(this.start, this.hop, this.values, this.threshold);

  /// An envelope of [values] (linear levels, 0…1) starting at [start], one every [hop] µs.
  factory EnergyEnvelope({required TimeUs start, required TimeUs hop, required List<double> values}) {
    if (hop <= 0) throw ArgumentError.value(hop, 'hop', 'must be positive');
    final v = Float32List.fromList(values);
    return EnergyEnvelope._(start, hop, v.asUnmodifiableView(), _thresholdOf(v));
  }

  /// The RMS envelope of [amplitudes] (one peak level per hop): each value is the root mean
  /// square of the [window] amplitudes centred on it.
  factory EnergyEnvelope.rms({required TimeUs start, required TimeUs hop, required List<double> amplitudes, int window = 3}) {
    final n = amplitudes.length;
    final half = math.max(0, window) ~/ 2;
    final out = List<double>.filled(n, 0);
    for (var i = 0; i < n; i++) {
      var sum = 0.0;
      var count = 0;
      for (var j = math.max(0, i - half); j <= math.min(n - 1, i + half); j++) {
        final a = amplitudes[j];
        sum += a * a;
        count++;
      }
      out[i] = count == 0 ? 0 : math.sqrt(sum / count);
    }
    return EnergyEnvelope(start: start, hop: hop, values: out);
  }

  /// The default hop: 10 ms.
  static const TimeUs defaultHop = 10000;

  /// Below this speech level the envelope is treated as silence.
  static const double minLevel = 0.01;

  /// Where the threshold sits between the noise floor and the speech level.
  static const double thresholdFraction = 0.25;

  /// How long (hops) speech must last after an onset, and quiet after an offset: 50 ms at 10 ms.
  static const int sustainHops = 5;

  /// Timeline time of the first value.
  final TimeUs start;

  /// Time between values (µs).
  final TimeUs hop;

  /// Linear levels (unmodifiable).
  final Float32List values;

  /// The speech threshold (infinite when the envelope has no speech).
  final double threshold;

  /// The end of the covered time.
  TimeUs get end => start + hop * values.length;

  /// Whether the envelope holds anything louder than its noise floor.
  bool get hasSpeech => threshold.isFinite;

  static double _thresholdOf(Float32List v) {
    if (v.isEmpty) return double.infinity;
    final sorted = Float32List.fromList(v)..sort();
    final floor = sorted[(sorted.length * 0.10).floor()];
    final peak = sorted.last;
    if (peak < minLevel || peak < floor * 2) return double.infinity;
    return floor + thresholdFraction * (peak - floor);
  }

  /// Whether at least 80% of the [n] values from [i] are at or above the threshold.
  bool _loud(int i, int n) {
    final to = math.min(values.length, i + n);
    if (to <= i) return false;
    var count = 0;
    for (var j = i; j < to; j++) {
      if (values[j] >= threshold) count++;
    }
    return count * 5 >= (to - i) * 4;
  }

  /// Whether at least 80% of the [n] values from [i] are below the threshold (true at the end).
  bool _quiet(int i, int n) {
    final to = math.min(values.length, i + n);
    if (to <= i) return true;
    var count = 0;
    for (var j = i; j < to; j++) {
      if (values[j] < threshold) count++;
    }
    return count * 5 >= (to - i) * 4;
  }

  (int, int) _window(TimeUs t, TimeUs tolerance) {
    final lo = ((t - tolerance - start) / hop).ceil();
    final hi = ((t + tolerance - start) / hop).floor();
    return (lo, hi);
  }

  /// The speech onset nearest [t] within [tolerance] (the earlier one on a tie), or null.
  TimeUs? nearestOnset(TimeUs t, TimeUs tolerance) {
    if (!hasSpeech) return null;
    final (lo, hi) = _window(t, tolerance);
    TimeUs? best;
    for (var i = math.max(1, lo); i <= math.min(values.length - 1, hi); i++) {
      if (values[i] < threshold || values[i - 1] >= threshold || !_loud(i, sustainHops)) continue;
      final at = start + i * hop;
      if (best == null || (at - t).abs() < (best - t).abs()) best = at;
    }
    return best;
  }

  /// The speech offset (the end of the last loud hop) nearest [t] within [tolerance] (the earlier
  /// one on a tie), or null.
  TimeUs? nearestOffset(TimeUs t, TimeUs tolerance) {
    if (!hasSpeech) return null;
    final (lo, hi) = _window(t, tolerance);
    TimeUs? best;
    for (var i = math.max(0, lo - 1); i <= math.min(values.length - 2, hi - 1); i++) {
      if (values[i] < threshold || values[i + 1] >= threshold || !_quiet(i + 1, sustainHops)) continue;
      final at = start + (i + 1) * hop;
      if ((at - t).abs() > tolerance) continue;
      if (best == null || (at - t).abs() < (best - t).abs()) best = at;
    }
    return best;
  }

  @override
  String toString() => 'EnergyEnvelope(${values.length} values from $start every $hop µs${hasSpeech ? '' : ', silent'})';
}

/// What a cue edge was snapped to.
enum SpeechSnapSource {
  /// A recognised word.
  words,

  /// A speech onset or offset of the energy envelope.
  energy,

  /// Nothing (the edge kept its time).
  none,
}

/// A word boundary near a probed time.
@immutable
final class WordBoundaryHit {
  /// Creates a hit.
  const WordBoundaryHit(this.time, {required this.estimated, required this.distance});

  /// The boundary (timeline µs).
  final TimeUs time;

  /// Whether the word's time was estimated.
  final bool estimated;

  /// Absolute distance to the probed time.
  final TimeUs distance;

  @override
  bool operator ==(Object other) =>
      other is WordBoundaryHit && other.time == time && other.estimated == estimated && other.distance == distance;

  @override
  int get hashCode => Object.hash(time, estimated, distance);

  @override
  String toString() => 'WordBoundaryHit($time${estimated ? ' est' : ''}, distance $distance)';
}

/// The snap of one cue: its range before and after.
@immutable
final class CueSnap {
  /// Creates a snap.
  const CueSnap(this.cue, this.from, this.to, {required this.startSource, required this.endSource});

  /// The cue.
  final ItemId cue;

  /// The range before.
  final TimeRange from;

  /// The range after (on the grid).
  final TimeRange to;

  /// What the start snapped to.
  final SpeechSnapSource startSource;

  /// What the end snapped to.
  final SpeechSnapSource endSource;

  /// Whether anything was found to snap to.
  bool get hasSource => startSource != SpeechSnapSource.none || endSource != SpeechSnapSource.none;

  /// Whether the range changes.
  bool get changed => from.start != to.start || from.end != to.end;

  @override
  bool operator ==(Object other) =>
      other is CueSnap &&
      other.cue == cue &&
      other.from == from &&
      other.to == to &&
      other.startSource == startSource &&
      other.endSource == endSource;

  @override
  int get hashCode => Object.hash(cue, from, to, startSource, endSource);

  @override
  String toString() => 'CueSnap($cue ${from.start}..${from.end} -> ${to.start}..${to.end}, ${startSource.name}/${endSource.name})';
}

/// Word boundaries and speech energy of a subtitle lane (see the file header).
final class SpeechSnapIndex {
  SpeechSnapIndex._(this._recognized, this._estimated, this.energy);

  /// The index of [cues] (any order) and [energy].
  factory SpeechSnapIndex.of(Iterable<SubtitleCue> cues, {EnergyEnvelope? energy}) {
    final recognized = <int>[];
    final estimated = <int>[];
    for (final c in cues) {
      for (final w in c.words) {
        (w.estimated ? estimated : recognized)
          ..add(c.start + w.start)
          ..add(c.start + w.end);
      }
    }
    return SpeechSnapIndex._(_sortedUnique(recognized), _sortedUnique(estimated), energy);
  }

  /// The index of the cues of [lane] and [energy].
  factory SpeechSnapIndex.ofTrack(Track lane, {EnergyEnvelope? energy}) =>
      SpeechSnapIndex.of(lane.items.whereType<SubtitleCue>(), energy: energy);

  /// Default snap tolerance: 400 ms.
  static const TimeUs defaultTolerance = 400000;

  /// Time a cue stays up after its last word: 120 ms.
  static const TimeUs defaultLinger = 120000;

  /// Frames kept free before the next cue when an end is snapped.
  static const int nextCueGapFrames = 2;

  final Int64List _recognized;
  final Int64List _estimated;

  /// The speech energy, or null.
  final EnergyEnvelope? energy;

  /// Recognised word boundaries (start and end of each word, deduplicated).
  int get recognizedCount => _recognized.length;

  /// Estimated word boundaries.
  int get estimatedCount => _estimated.length;

  /// Whether any word boundary is known.
  bool get hasWords => _recognized.isNotEmpty || _estimated.isNotEmpty;

  /// Whether nothing can be snapped to (no words and no speech energy).
  bool get isEmpty => !hasWords && !(energy?.hasSpeech ?? false);

  static Int64List _sortedUnique(List<int> times) {
    if (times.isEmpty) return Int64List(0);
    times.sort();
    final out = <int>[times.first];
    for (final t in times.skip(1)) {
      if (t != out.last) out.add(t);
    }
    return Int64List.fromList(out);
  }

  static int? _nearestIn(Int64List list, TimeUs t, TimeUs tolerance) {
    if (list.isEmpty) return null;
    var lo = 0, hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid] < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    int? best;
    for (final i in [lo - 1, lo]) {
      if (i < 0 || i >= list.length) continue;
      final d = (list[i] - t).abs();
      if (d > tolerance) continue;
      if (best == null || d < (best - t).abs()) best = list[i];
    }
    return best;
  }

  /// The word boundary nearest [t] within [tolerance]: a recognised one when any is in reach,
  /// else an estimated one; null when none is.
  WordBoundaryHit? nearestBoundary(TimeUs t, TimeUs tolerance) {
    final r = _nearestIn(_recognized, t, tolerance);
    if (r != null) return WordBoundaryHit(r, estimated: false, distance: (r - t).abs());
    final e = _nearestIn(_estimated, t, tolerance);
    if (e != null) return WordBoundaryHit(e, estimated: true, distance: (e - t).abs());
    return null;
  }

  /// The snapped range of [cue] (see the file header). [previousEnd] and [nextStart] are the
  /// neighbours on its lane (null at the ends).
  CueSnap snapCueEdges(
    SubtitleCue cue, {
    required FrameRate rate,
    TimeUs? previousEnd,
    TimeUs? nextStart,
    TimeUs tolerance = defaultTolerance,
    TimeUs linger = defaultLinger,
  }) {
    // The edge words decide: a recognised first (last) word is the start (end); an estimated one
    // (re-estimated after a text edit) is never snapped past, so the energy may only move that
    // edge outward of it, else the edge stays. A cue with only estimated words has no word
    // evidence at all and snaps to the energy freely.
    final words = cue.words;
    final first = words.isEmpty ? null : words.first;
    final last = words.isEmpty ? null : words.last;
    final mixed = words.any((w) => !w.estimated);
    final env = energy;

    TimeUs? s;
    var startSource = SpeechSnapSource.none;
    if (first != null && !first.estimated && first.start <= tolerance) {
      s = cue.start + first.start;
      startSource = SpeechSnapSource.words;
    }
    if (startSource == SpeechSnapSource.none && env != null) {
      final on = env.nearestOnset(cue.start, tolerance);
      if (on != null && !(mixed && first!.estimated && on > cue.start + first.start)) {
        s = on;
        startSource = SpeechSnapSource.energy;
      }
    }

    TimeUs? e;
    var endSource = SpeechSnapSource.none;
    if (last != null && !last.estimated) {
      e = cue.start + last.end + linger;
      endSource = SpeechSnapSource.words;
    } else if (env != null) {
      final off = env.nearestOffset(cue.end, tolerance);
      if (off != null && !(mixed && off + linger < cue.start + last!.end)) {
        e = off + linger;
        endSource = SpeechSnapSource.energy;
      }
    }

    final oldK0 = rate.frameIndexNearest(cue.start);
    final oldK1 = rate.frameIndexNearest(cue.end);
    var k0 = s == null ? oldK0 : rate.frameIndexOf(s);
    var k1 = e == null ? oldK1 : _ceilFrame(rate, e);
    final lo = previousEnd == null ? 0 : math.max(0, rate.frameIndexNearest(previousEnd));
    if (k0 < lo) k0 = lo;
    if (e != null && nextStart != null) k1 = math.min(k1, rate.frameIndexNearest(nextStart) - nextCueGapFrames);
    if (k1 - k0 < 1) {
      k1 = oldK1;
      endSource = SpeechSnapSource.none;
      if (k1 - k0 < 1) {
        k0 = oldK0;
        startSource = SpeechSnapSource.none;
      }
    }
    return CueSnap(
      cue.id,
      cue.range,
      TimeRange(rate.timeOfFrame(k0), rate.timeOfFrame(k1)),
      startSource: startSource,
      endSource: endSource,
    );
  }

  static int _ceilFrame(FrameRate rate, TimeUs t) {
    final k = rate.frameIndexOf(t);
    return rate.timeOfFrame(k) < t ? k + 1 : k;
  }

  @override
  String toString() => 'SpeechSnapIndex($recognizedCount recognised, $estimatedCount estimated boundaries, energy: $energy)';
}

/// What a speech snap found.
enum SpeechSnapStatus {
  /// At least one cue moves.
  snapped,

  /// Words or speech were found, but every cue already sits on them.
  unchanged,

  /// No cue had words or speech energy near its edges (the UI says so).
  nothingToSnapTo,

  /// No cue was targeted.
  noCues,
}

/// The planned speech snap of some cues of one lane.
@immutable
final class SpeechSnapPlan {
  /// Creates a plan.
  SpeechSnapPlan(List<CueSnap> snaps, this.status, this.command) : snaps = List.unmodifiable(snaps);

  /// History label of the snap.
  static const String label = 'Snap to speech';

  /// Every targeted cue, in lane order.
  final List<CueSnap> snaps;

  /// The outcome.
  final SpeechSnapStatus status;

  /// One `CompositeCommand` of `SetCueRange`s ([status] `snapped`), else null.
  final EditCommand? command;

  /// The cues that move.
  Iterable<CueSnap> get changed => snaps.where((s) => s.changed);

  @override
  String toString() => 'SpeechSnapPlan(${status.name}, ${changed.length} of ${snaps.length} cues)';
}

/// Plans snapping [cues] of [lane] (all of its cues when null) to [index] (see the file header).
SpeechSnapPlan planSpeechSnap(
  Track lane,
  SpeechSnapIndex index, {
  required FrameRate rate,
  Set<ItemId>? cues,
  TimeUs tolerance = SpeechSnapIndex.defaultTolerance,
  TimeUs linger = SpeechSnapIndex.defaultLinger,
}) {
  final items = [for (final i in lane.items) if (i is SubtitleCue) i];
  final snaps = <CueSnap>[];
  TimeUs? previousEnd;
  for (var i = 0; i < items.length; i++) {
    final c = items[i];
    if (cues != null && !cues.contains(c.id)) {
      previousEnd = c.end;
      continue;
    }
    final snap = index.snapCueEdges(
      c,
      rate: rate,
      previousEnd: previousEnd,
      nextStart: i + 1 < items.length ? items[i + 1].start : null,
      tolerance: tolerance,
      linger: linger,
    );
    snaps.add(snap);
    previousEnd = snap.to.end;
  }
  if (snaps.isEmpty) return SpeechSnapPlan(const [], SpeechSnapStatus.noCues, null);
  final withWords = {for (final c in items) if (c.words.isNotEmpty) c.id};
  final moves = <EditCommand>[for (final s in snaps) if (s.changed) ..._retime(s, words: withWords.contains(s.cue))];
  if (moves.isNotEmpty) return SpeechSnapPlan(snaps, SpeechSnapStatus.snapped, CompositeCommand(SpeechSnapPlan.label, moves));
  final found = snaps.any((s) => s.hasSource);
  return SpeechSnapPlan(snaps, found ? SpeechSnapStatus.unchanged : SpeechSnapStatus.nothingToSnapTo, null);
}

/// The `SetCueRange`s that retime [snap]. A same-length change of a cue with words would be a
/// move (its words would travel with it, D-69); the snap trims instead, so it is done edge by edge
/// (the edge moving outward first, so the cue never becomes empty).
List<EditCommand> _retime(CueSnap snap, {required bool words}) {
  final from = snap.from, to = snap.to;
  if (!words || to.duration != from.duration || to.start == from.start) return [SetCueRange(snap.cue, to.start, to.end)];
  return to.start > from.start
      ? [SetCueRange(snap.cue, from.start, to.end), SetCueRange(snap.cue, to.start, to.end)]
      : [SetCueRange(snap.cue, to.start, from.end), SetCueRange(snap.cue, to.start, to.end)];
}
