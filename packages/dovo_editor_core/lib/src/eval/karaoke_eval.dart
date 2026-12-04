// OWNER: AIS-12
//
// Karaoke evaluation (AI_STUDIO_PLAN D-68, D-69): how many grapheme clusters of a cue's laid-out
// text the karaoke highlight sprite (`<cueId>#k`) reveals at a cue-local time. The export
// compiler's `reveal` keys (AIS-14) and the preview overlay (AIS-16) both come from
// [karaokeRevealKeys], so they agree by construction.
//
// * Progressive: at each word's start the count steps to the word's end cluster, through the two
//   keys `[tw − 1 µs, n_prev]` and `[tw, n_w]`.
// * Fill: the count rises linearly from `n_prev` at the word's start to `n_w` at its end.
// * Counts include the speaker prefix's clusters (D-68), so the prefix is highlighted from the
//   cue's start and the first word ends at `prefix + word end`.
// * A cue without words uses [estimatedWordsFor] (proportional to graphemes, D-69).
//
// Keys are cue-local µs, strictly increasing in time and non-decreasing in count, with linear
// interpolation between them (the RenderPlan channel rule); the sprite draws the glyphs with
// order `< floor(n)`.

/// Karaoke evaluation: reveal progress from word timings (AI_STUDIO_PLAN D-68, D-69).
library;

import 'dart:math' as math;

import 'package:dovo_render/plan.dart';

import '../model/cue_rich.dart';
import '../model/items.dart';
import '../model/subtitle.dart';
import 'cue_text_ops.dart' show estimateWordTimings;
import 'text_layout_spec.dart';

/// One key of the karaoke reveal channel: at cue-local time [t] (µs), [n] clusters revealed.
typedef KaraokeRevealKey = ({TimeUs t, double n});

/// Estimated word timings of [cue] when it has none (D-69): words split on whitespace (each
/// grapheme in scripts without spaces), times proportional to grapheme counts over the cue.
List<CueWord> estimatedWordsFor(SubtitleCue cue) => estimateWordTimings(cue.text, cue.duration);

/// The words karaoke follows: the cue's own, or [estimatedWordsFor] when it has none.
List<CueWord> karaokeWordsOf(SubtitleCue cue) => cue.words.isNotEmpty ? cue.words : estimatedWordsFor(cue);

/// The `reveal` keys of [cue]'s karaoke highlight on a track with [track] data (D-68), in
/// cue-local µs; empty when the track's karaoke is off. Counts are offset by the speaker
/// prefix's clusters ([cuePrefixClusters], speakers from [speakers] or the track's roster).
List<KaraokeRevealKey> karaokeRevealKeys(SubtitleCue cue, SubtitleTrackData track, {List<Speaker>? speakers}) {
  final mode = track.karaoke.mode;
  if (mode == KaraokeMode.off) return const [];
  final prefix = cuePrefixClusters(cue, track, speakers: speakers);
  final count = textGraphemeCount(cue.text);
  final dur = math.max<TimeUs>(cue.duration, 0);
  final keys = <KaraokeRevealKey>[];

  void key(TimeUs t, double n) {
    if (keys.isNotEmpty) {
      final last = keys.last;
      if (t < last.t) t = last.t;
      if (n < last.n) n = last.n;
      if (t == last.t) {
        keys[keys.length - 1] = (t: t, n: n);
        _dropRedundant(keys);
        return;
      }
    }
    keys.add((t: t, n: n));
    _dropRedundant(keys);
  }

  var prev = prefix.toDouble();
  key(0, prev);
  for (final w in karaokeWordsOf(cue)) {
    final nw = (prefix + w.range.end.clamp(0, count)).toDouble();
    if (nw <= prev) continue;
    final start = w.start.clamp(0, dur);
    final end = w.end.clamp(0, dur);
    if (mode == KaraokeMode.progressive || end <= start) {
      if (start > 0) key(start - 1, prev);
      key(start, nw);
    } else {
      key(start, prev);
      key(end, nw);
    }
    prev = nw;
  }
  return List.unmodifiable(keys);
}

/// Removes the middle of the last three keys when all three have the same count (it adds
/// nothing under linear interpolation).
void _dropRedundant(List<KaraokeRevealKey> keys) {
  final k = keys.length;
  if (k >= 3 && keys[k - 1].n == keys[k - 2].n && keys[k - 2].n == keys[k - 3].n) keys.removeAt(k - 2);
}

/// The value of [keys] at [t]: the first count before the first key, the last after the last,
/// linear in between. 0 for no keys.
double evaluateRevealKeys(List<KaraokeRevealKey> keys, TimeUs t) {
  if (keys.isEmpty) return 0;
  if (t <= keys.first.t) return keys.first.n;
  if (t >= keys.last.t) return keys.last.n;
  var lo = 0, hi = keys.length - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    if (keys[mid].t <= t) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  final a = keys[lo], b = keys[hi];
  return a.n + (b.n - a.n) * (t - a.t) / (b.t - a.t);
}

/// The number of clusters of [cue]'s laid-out text (speaker prefix included) that the karaoke
/// highlight reveals at cue-local time [tLocal] (µs), or null when the track's karaoke is off.
/// The preview clips the highlight layout with `revealClip` at this value (D-68).
double? karaokeRevealAt(SubtitleCue cue, SubtitleTrackData track, TimeUs tLocal, {List<Speaker>? speakers}) {
  if (!track.karaoke.isOn) return null;
  return evaluateRevealKeys(karaokeRevealKeys(cue, track, speakers: speakers), tLocal);
}
