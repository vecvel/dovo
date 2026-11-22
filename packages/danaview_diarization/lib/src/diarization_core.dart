// OWNER: AIS-45
//
// The engine-independent part of a diarization job (runs inside the worker isolate): split long
// media into ~10-minute blocks (AIS-44 §6.2, §10.4), diarize each block with the engine, cap the
// speaker count, link speakers across blocks by centroid cosine of their block embeddings, merge
// what a cap or a block edge split, and number speakers by first appearance. Overlapping segments
// of different speakers are kept as the engine returns them (V-S18). Pure Dart over the
// [DiarizationEngine] port, so it is tested with a scripted engine.

import 'dart:math' as math;
import 'dart:typed_data';

import 'diarization_api.dart';
import 'speaker_timeline.dart';
import 'wav_reader.dart' show diarizationSampleRate;

/// One segment as the engine returns it (seconds from the block start, block-local speaker).
final class EngineSegment {
  /// Creates a segment.
  const EngineSegment(this.start, this.end, this.speaker);

  /// Start, seconds.
  final double start;

  /// End, seconds.
  final double end;

  /// Block-local speaker index.
  final int speaker;
}

/// What the native runtime does (sherpa-onnx in production).
abstract interface class DiarizationEngine {
  /// Diarizes one block. [numClusters] > 0 forces the speaker count; otherwise the threshold
  /// decides. [onProgress] receives 0..1 and returns false to ask the engine to stop.
  List<EngineSegment> diarize(Float32List samples, {required int numClusters, required bool Function(double fraction) onProgress});

  /// The speaker embedding of [samples], or null when the engine cannot make one.
  Float32List? embed(Float32List samples);

  /// Frees the native objects.
  void dispose();
}

/// One diarization job over a sample source.
final class DiarizationRun {
  /// Creates the run. [read] returns `count` samples from sample `start`; [isCancelled] is polled
  /// between steps and from the engine's progress; [onProgress] receives monotonic samples.
  DiarizationRun({
    required this.engine,
    required this.frameCount,
    required this.read,
    required this.settings,
    required this.isCancelled,
    required this.onProgress,
    this.numSpeakers,
    int maxSpeakers = 8,
  }) : maxSpeakers = maxSpeakers.clamp(1, 8);

  /// The engine.
  final DiarizationEngine engine;

  /// Samples in the source.
  final int frameCount;

  /// Sample reader.
  final Float32List Function(int start, int count) read;

  /// Settings.
  final DiarizationSettings settings;

  /// Cancellation flag.
  final bool Function() isCancelled;

  /// Progress sink.
  final void Function(DiarizationProgress progress) onProgress;

  /// Forced speaker count, if any.
  final int? numSpeakers;

  /// Speaker cap (1..8).
  final int maxSpeakers;

  double _reported = 0;

  /// Block starts and lengths in samples.
  List<(int, int)> blocks() {
    final block = settings.blockSeconds * diarizationSampleRate;
    final tail = settings.minTailBlockSeconds * diarizationSampleRate;
    final out = <(int, int)>[];
    for (var start = 0; start < frameCount; start += block) {
      out.add((start, math.min(block, frameCount - start)));
    }
    if (out.length > 1 && out.last.$2 < tail) {
      final last = out.removeLast();
      final prev = out.removeLast();
      out.add((prev.$1, prev.$2 + last.$2));
    }
    return out;
  }

  /// Runs the job; throws [DiarizationFailure] (`cancelled`) when stopped.
  SpeakerTimeline run() {
    final cap = math.min(numSpeakers ?? maxSpeakers, maxSpeakers);
    final forced = numSpeakers == null ? null : numSpeakers!.clamp(1, cap);
    final parts = blocks();
    _emit(DiarizationPhase.loading, 0.01, 0, parts.length);
    if (frameCount == 0 || parts.isEmpty) return SpeakerTimeline.empty;

    final clusters = <_Cluster>[];
    final placed = <_Placed>[];
    for (var b = 0; b < parts.length; b++) {
      _checkCancelled();
      final (start, count) = parts[b];
      final samples = read(start, count);
      _checkCancelled();
      final single = parts.length == 1;
      bool progress(double f) {
        _emit(DiarizationPhase.diarizing, (b + f.clamp(0.0, 1.0) * (single ? 1.0 : 0.9)) / parts.length, b, parts.length);
        return !isCancelled();
      }

      var segs = engine.diarize(samples, numClusters: single && forced != null ? forced : -1, onProgress: progress);
      _checkCancelled();
      if (_speakersOf(segs).length > cap) {
        segs = engine.diarize(samples, numClusters: cap, onProgress: progress);
        _checkCancelled();
      }
      final offsetUs = start * 1000000 ~/ diarizationSampleRate;
      final local = _speakersOf(segs);
      final Map<int, int> toGlobal;
      if (single) {
        toGlobal = {for (final s in local) s: _newCluster(clusters, null)};
      } else {
        _emit(DiarizationPhase.linking, (b + 0.9) / parts.length, b, parts.length);
        toGlobal = _link(clusters, segs, local, samples);
      }
      for (final s in segs) {
        final g = toGlobal[s.speaker]!;
        final a = offsetUs + (s.start * 1e6).round();
        final e = offsetUs + (s.end * 1e6).round();
        if (e <= a) continue;
        clusters[g].speechUs += e - a;
        placed.add(_Placed(g, a, e));
      }
    }
    _checkCancelled();
    final target = forced != null && parts.length > 1 ? forced : cap;
    final merged = _capClusters(clusters, target);
    final boundaries = [for (final (start, _) in parts.skip(1)) start * 1000000 ~/ diarizationSampleRate];
    final timeline = _finish(placed, merged, boundaries);
    _emit(DiarizationPhase.linking, 1, parts.length - 1, parts.length);
    return timeline;
  }

  void _checkCancelled() {
    if (isCancelled()) throw const DiarizationFailure(DiarizationFailureKind.cancelled);
  }

  void _emit(DiarizationPhase phase, double fraction, int block, int blocks) {
    final f = math.max(_reported, fraction.clamp(0.0, 1.0));
    _reported = f;
    onProgress(DiarizationProgress(phase: phase, fraction: f, block: block, blocks: blocks));
  }

  static List<int> _speakersOf(List<EngineSegment> segs) {
    final seen = <int>[];
    for (final s in segs) {
      if (!seen.contains(s.speaker)) seen.add(s.speaker);
    }
    return seen;
  }

  static int _newCluster(List<_Cluster> clusters, Float32List? embedding) {
    clusters.add(_Cluster(embedding == null ? null : Float32List.fromList(embedding)));
    return clusters.length - 1;
  }

  /// Links this block's speakers to the clusters so far (greedy by similarity, one block speaker
  /// per cluster), opening new clusters for the rest.
  Map<int, int> _link(List<_Cluster> clusters, List<EngineSegment> segs, List<int> local, Float32List samples) {
    final embeddings = <int, Float32List?>{};
    for (final s in local) {
      _checkCancelled();
      embeddings[s] = _normalized(_embeddingOf(s, segs, samples));
    }
    final pairs = <(double, int, int)>[];
    for (final s in local) {
      final e = embeddings[s];
      if (e == null) continue;
      for (var g = 0; g < clusters.length; g++) {
        final c = clusters[g].centroid;
        if (c != null) pairs.add((_dot(e, c), s, g));
      }
    }
    pairs.sort((a, b) => b.$1.compareTo(a.$1));
    final out = <int, int>{};
    final taken = <int>{};
    for (final (sim, s, g) in pairs) {
      if (sim < settings.linkSimilarity) break;
      if (out.containsKey(s) || taken.contains(g)) continue;
      out[s] = g;
      taken.add(g);
      clusters[g].add(embeddings[s]!);
    }
    for (final s in local) {
      out[s] ??= _newCluster(clusters, embeddings[s]);
    }
    return out;
  }

  /// The block embedding of [speaker]: its longest clean (not overlapped) regions, up to
  /// `linkSampleSeconds`; its overlapped regions only when it has under a second of clean speech.
  Float32List? _embeddingOf(int speaker, List<EngineSegment> segs, Float32List samples) {
    final own = [for (final s in segs) if (s.speaker == speaker) (s.start, s.end)];
    final others = [for (final s in segs) if (s.speaker != speaker) (s.start, s.end)];
    var regions = _subtract(own, others);
    double total(List<(double, double)> r) => r.fold(0.0, (sum, x) => sum + (x.$2 - x.$1));
    if (total(regions) < 1.0) regions = own;
    if (total(regions) < 0.3) return null;
    regions.sort((a, b) => (b.$2 - b.$1).compareTo(a.$2 - a.$1));
    final budget = settings.linkSampleSeconds * diarizationSampleRate;
    final chunks = <Float32List>[];
    var used = 0;
    for (final (a, e) in regions) {
      if (used >= budget) break;
      final from = (a * diarizationSampleRate).round().clamp(0, samples.length);
      final to = math.min((e * diarizationSampleRate).round().clamp(0, samples.length), from + budget - used);
      if (to <= from) continue;
      chunks.add(Float32List.sublistView(samples, from, to));
      used += to - from;
    }
    final joined = Float32List(used);
    var at = 0;
    for (final c in chunks) {
      joined.setAll(at, c);
      at += c.length;
    }
    return engine.embed(joined);
  }

  /// Merges the closest clusters until at most [target] remain; returns old index → kept index.
  static Map<int, int> _capClusters(List<_Cluster> clusters, int target) {
    final parent = List<int>.generate(clusters.length, (i) => i);
    int find(int i) => parent[i] == i ? i : (parent[i] = find(parent[i]));
    var alive = [for (var i = 0; i < clusters.length; i++) i];
    while (alive.length > target) {
      // A cluster with no embedding joins the cluster with the most speech; otherwise the most
      // similar pair merges.
      final blind = alive.where((i) => clusters[i].centroid == null).toList();
      int keep;
      int drop;
      if (blind.isNotEmpty) {
        drop = blind.reduce((a, b) => clusters[a].speechUs <= clusters[b].speechUs ? a : b);
        keep = alive.where((i) => i != drop).reduce((a, b) => clusters[a].speechUs >= clusters[b].speechUs ? a : b);
      } else {
        var best = -2.0;
        keep = alive[0];
        drop = alive[1];
        for (var x = 0; x < alive.length; x++) {
          for (var y = x + 1; y < alive.length; y++) {
            final sim = _dot(clusters[alive[x]].centroid!, clusters[alive[y]].centroid!);
            if (sim > best) {
              best = sim;
              keep = clusters[alive[x]].speechUs >= clusters[alive[y]].speechUs ? alive[x] : alive[y];
              drop = keep == alive[x] ? alive[y] : alive[x];
            }
          }
        }
      }
      clusters[keep].absorb(clusters[drop]);
      parent[drop] = keep;
      alive = alive.where((i) => i != drop).toList();
    }
    return {for (var i = 0; i < clusters.length; i++) i: find(i)};
  }

  SpeakerTimeline _finish(List<_Placed> placed, Map<int, int> merged, List<int> boundaries) {
    final byCluster = <int, List<_Placed>>{};
    for (final s in placed) {
      byCluster.putIfAbsent(merged[s.cluster]!, () => []).add(s);
    }
    // Same-speaker regions never overlap: union those a merge made overlap, and join the two
    // halves of a turn a block edge cut.
    final joinGapUs = (settings.minDurationOff * 1e6).round();
    final unions = <_Placed>[];
    byCluster.forEach((cluster, list) {
      list.sort((a, b) => a.start.compareTo(b.start));
      _Placed? cur;
      for (final s in list) {
        if (cur != null && (s.start <= cur.end || _straddles(cur.end, s.start, boundaries, joinGapUs))) {
          cur = _Placed(cluster, cur.start, math.max(cur.end, s.end));
        } else {
          if (cur != null) unions.add(cur);
          cur = s;
        }
      }
      if (cur != null) unions.add(cur);
    });
    unions.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.cluster.compareTo(b.cluster));
    final label = <int, int>{};
    final segments = <SpeakerSegment>[];
    for (final s in unions) {
      final speaker = label.putIfAbsent(s.cluster, () => label.length);
      segments.add(SpeakerSegment(speaker: speaker, startUs: s.start, endUs: s.end));
    }
    return SpeakerTimeline(
      segments: segments,
      speakerCount: label.length,
      audioDurationUs: frameCount * 1000000 ~/ diarizationSampleRate,
    );
  }

  static bool _straddles(int end, int start, List<int> boundaries, int gapUs) {
    if (start - end > gapUs) return false;
    for (final b in boundaries) {
      if (end <= b + gapUs && start >= b - gapUs) return true;
    }
    return false;
  }

  static List<(double, double)> _subtract(List<(double, double)> own, List<(double, double)> others) {
    final sorted = [...others]..sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(double, double)>[];
    for (final (a0, b0) in own) {
      var a = a0;
      for (final (oa, ob) in sorted) {
        if (ob <= a || oa >= b0) continue;
        if (oa > a) out.add((a, oa));
        a = math.max(a, ob);
        if (a >= b0) break;
      }
      if (a < b0) out.add((a, b0));
    }
    return out;
  }

  static Float32List? _normalized(Float32List? v) {
    if (v == null || v.isEmpty) return null;
    var n = 0.0;
    for (final x in v) {
      n += x * x;
    }
    if (n <= 0 || n.isNaN) return null;
    final inv = 1 / math.sqrt(n);
    return Float32List.fromList([for (final x in v) x * inv]);
  }

  static double _dot(Float32List a, Float32List b) {
    if (a.length != b.length) return -1;
    var s = 0.0;
    for (var i = 0; i < a.length; i++) {
      s += a[i] * b[i];
    }
    return s;
  }
}

/// A global speaker: the running sum of its unit embeddings and its speech time.
final class _Cluster {
  _Cluster(Float32List? first) : _sum = first;

  Float32List? _sum;
  int speechUs = 0;

  /// Unit centroid, or null without any embedding.
  Float32List? get centroid => DiarizationRun._normalized(_sum);

  void add(Float32List unit) {
    final sum = _sum;
    if (sum == null) {
      _sum = Float32List.fromList(unit);
      return;
    }
    if (sum.length != unit.length) return;
    for (var i = 0; i < sum.length; i++) {
      sum[i] += unit[i];
    }
  }

  void absorb(_Cluster other) {
    final o = other._sum;
    if (o != null) add(o);
    speechUs += other.speechUs;
  }
}

final class _Placed {
  const _Placed(this.cluster, this.start, this.end);

  final int cluster;
  final int start;
  final int end;
}
