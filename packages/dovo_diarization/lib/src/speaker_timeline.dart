// OWNER: AIS-45
//
// The diarization result (AIS plan §7.3): who speaks when, on the speech WAV's own clock, with
// overlapping regions of different speakers kept as they come (V-S18; AIS-44 §5). AIS-46 maps the
// times to source µs and assigns whisper's words.

import 'package:meta/meta.dart';

/// One region where one speaker is active. Regions of different speakers may overlap.
@immutable
final class SpeakerSegment {
  /// Creates a segment.
  const SpeakerSegment({required this.speaker, required this.startUs, required this.endUs})
      : assert(speaker >= 0),
        assert(endUs >= startUs);

  /// Speaker index, 0-based, numbered in order of first appearance.
  final int speaker;

  /// Start, in microseconds from the start of the WAV.
  final int startUs;

  /// End (exclusive), in microseconds from the start of the WAV.
  final int endUs;

  /// Length in microseconds.
  int get durationUs => endUs - startUs;

  /// Whether this segment and [other] share any time.
  bool overlaps(SpeakerSegment other) => startUs < other.endUs && other.startUs < endUs;

  /// JSON form (`{"s": speaker, "a": startUs, "b": endUs}`).
  Map<String, Object> toJson() => {'s': speaker, 'a': startUs, 'b': endUs};

  /// Parses [toJson]'s form; null when malformed.
  static SpeakerSegment? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final s = raw['s'];
    final a = raw['a'];
    final b = raw['b'];
    if (s is! int || a is! int || b is! int || s < 0 || b < a || a < 0) return null;
    return SpeakerSegment(speaker: s, startUs: a, endUs: b);
  }

  @override
  bool operator ==(Object other) => other is SpeakerSegment && other.speaker == speaker && other.startUs == startUs && other.endUs == endUs;

  @override
  int get hashCode => Object.hash(speaker, startUs, endUs);

  @override
  String toString() => 'SpeakerSegment($speaker, $startUs-$endUs)';
}

/// The speaker timeline of one WAV.
@immutable
final class SpeakerTimeline {
  /// Creates a timeline; [segments] are sorted by start, then speaker.
  SpeakerTimeline({required List<SpeakerSegment> segments, required this.speakerCount, required this.audioDurationUs})
      : segments = List.unmodifiable(<SpeakerSegment>[...segments]..sort(_order));

  /// No speech found.
  static final SpeakerTimeline empty = SpeakerTimeline(segments: const [], speakerCount: 0, audioDurationUs: 0);

  /// Format version of [toJson].
  static const int schema = 1;

  /// Segments sorted by start, then speaker. Same-speaker segments never overlap.
  final List<SpeakerSegment> segments;

  /// Number of distinct speakers (speaker indexes are `0 ..< speakerCount`).
  final int speakerCount;

  /// Length of the WAV in microseconds.
  final int audioDurationUs;

  /// Segments of [speaker], in time order.
  Iterable<SpeakerSegment> segmentsOf(int speaker) => segments.where((s) => s.speaker == speaker);

  /// Total speech time of [speaker] in microseconds.
  int speechUsOf(int speaker) => segmentsOf(speaker).fold(0, (sum, s) => sum + s.durationUs);

  /// Pairs of segments of different speakers that overlap in time, as `(a, b)` with `a` first.
  Iterable<(SpeakerSegment, SpeakerSegment)> overlaps() sync* {
    for (var i = 0; i < segments.length; i++) {
      for (var j = i + 1; j < segments.length && segments[j].startUs < segments[i].endUs; j++) {
        if (segments[j].speaker != segments[i].speaker) yield (segments[i], segments[j]);
      }
    }
  }

  /// JSON form.
  Map<String, Object> toJson() => {
        'schema': schema,
        'speakers': speakerCount,
        'durationUs': audioDurationUs,
        'segments': [for (final s in segments) s.toJson()],
      };

  /// Parses [toJson]'s form; null when malformed or of another schema.
  static SpeakerTimeline? tryParse(Object? raw) {
    if (raw is! Map || raw['schema'] != schema) return null;
    final speakers = raw['speakers'];
    final duration = raw['durationUs'];
    final list = raw['segments'];
    if (speakers is! int || duration is! int || list is! List || speakers < 0) return null;
    final segments = <SpeakerSegment>[];
    for (final item in list) {
      final s = SpeakerSegment.tryParse(item);
      if (s == null || s.speaker >= speakers) return null;
      segments.add(s);
    }
    return SpeakerTimeline(segments: segments, speakerCount: speakers, audioDurationUs: duration);
  }

  static int _order(SpeakerSegment a, SpeakerSegment b) {
    final byStart = a.startUs.compareTo(b.startUs);
    if (byStart != 0) return byStart;
    final bySpeaker = a.speaker.compareTo(b.speaker);
    return bySpeaker != 0 ? bySpeaker : a.endUs.compareTo(b.endUs);
  }

  @override
  bool operator ==(Object other) {
    if (other is! SpeakerTimeline || other.speakerCount != speakerCount || other.audioDurationUs != audioDurationUs) return false;
    if (other.segments.length != segments.length) return false;
    for (var i = 0; i < segments.length; i++) {
      if (other.segments[i] != segments[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(speakerCount, audioDurationUs, Object.hashAll(segments));

  @override
  String toString() => 'SpeakerTimeline($speakerCount speakers, ${segments.length} segments)';
}
