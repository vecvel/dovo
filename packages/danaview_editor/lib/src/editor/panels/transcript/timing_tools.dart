// OWNER: AIS-19
//
// Timing tools of a cue (AI_STUDIO_PLAN §4.3 U13, AIS-19): start/end ±1 frame and ±100 ms, Set to
// playhead, the whole cue ±1 frame and ±100 ms, Snap to speech, Split at the playhead, Merge with
// the previous or next cue. The cue section (AIS-18) places [TimingTools] for its cue; the timing
// actions (timing_bindings.dart) reuse [CueTiming] and [runSpeechSnap].
//
// * Every tool is one command and so one history entry: `SetCueRange` (clamped, so an edge stops
//   at a neighbour, at 0 and one frame short of the other edge: never an overlap, always on the
//   grid), a whole-cue move clamped to the free space beside it (a same-length `SetCueRange`, so
//   its words travel with it), `SplitCue`, `MergeCues`, `SetCueWords` (a composite for several
//   cues) and the speech snap's composite of `SetCueRange`s.
// * ±100 ms lands on the nearest frame (at least one frame away). Set to playhead uses the frame
//   under the playhead; Split needs it strictly inside the cue.
// * Snap to speech (`planSpeechSnap`, editor_core speech_snap.dart) uses the cues' words plus a
//   speech energy envelope: [speechEnergyOf] adapts UX-21's waveform peaks of the audible clips
//   (video and audio lanes, not muted, volume above 0, audio not detached) to an RMS envelope at
//   10 ms. Only pyramids the waveform cache already holds are used (the timeline paints the
//   visible ones); without them the snap uses words alone. Nothing to snap to is a no-op with a
//   notice; an already snapped cue says so too.
// * Read-only projects and locked lanes disable the tools. Copy is in [TimingStrings]; nothing
//   logs cue text (rule 30).

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show ClipTimeMap, estimateWordTimings;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart'
    show
        CompositeCommand,
        EditCommand,
        EnergyEnvelope,
        MergeCues,
        SetCueRange,
        SetCueWords,
        SpeechSnapIndex,
        SpeechSnapPlan,
        SpeechSnapStatus,
        SplitCue,
        planSpeechSnap;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../caches/waveform_cache.dart' show WaveformCache, WaveformKey, WaveformPyramid, sessionWaveformResolver;
import '../../editor_scope.dart';
import '../../state/editor_controller.dart';
import '../../timeline/timeline_semantics.dart' show editorAnnounce;
import '../../timeline/timeline_view.dart' show timelineContentHooksProvider;
import 'transcript_row.dart' show transcriptTimestamp;

// -------------------------------------------------------------------------------------------------
// Copy
// -------------------------------------------------------------------------------------------------

/// Copy of the timing tools (U13) and the timing actions.
abstract final class TimingStrings {
  /// Section title.
  static const String title = 'Timing';

  /// Start row.
  static const String start = 'Start';

  /// End row.
  static const String end = 'End';

  /// Whole-cue row.
  static const String move = 'Move';

  /// Set to playhead.
  static const String toPlayhead = 'Set to playhead';

  /// Snap to speech.
  static const String snap = 'Snap to speech';

  /// Split at the playhead.
  static const String split = 'Split at playhead';

  /// Merge with the previous cue.
  static const String mergePrevious = 'Merge with previous';

  /// Merge with the next cue.
  static const String mergeNext = 'Merge with next';

  /// History label of the word estimate.
  static const String estimateLabel = 'Estimate word timings';

  /// The step labels.
  static String step(TimingStep s) => switch (s) {
        TimingStep.frameBack => '−1 frame',
        TimingStep.frameForward => '+1 frame',
        TimingStep.msBack => '−100 ms',
        TimingStep.msForward => '+100 ms',
      };

  /// Semantics of a nudge button ("Start 1 frame earlier").
  static String nudge(CueEdge edge, TimingStep s) {
    final what = switch (edge) {
      CueEdge.start => 'Start',
      CueEdge.end => 'End',
      CueEdge.whole => 'Caption',
    };
    final amount = s.frames != 0 ? '1 frame' : '100 ms';
    return '$what $amount ${s.forward ? 'later' : 'earlier'}';
  }

  /// Semantics of Set to playhead for [edge].
  static String toPlayheadOf(CueEdge edge) => edge == CueEdge.start ? 'Set start to playhead' : 'Set end to playhead';

  /// Semantics of an edge row's time ("Start 00:00:01.00").
  static String timeOf(String label, String time) => '$label $time';

  /// Nothing to snap to (no words, no speech energy).
  static const String nothingToSnapTo = 'No word timings or speech found to snap to.';

  /// Already on the speech.
  static const String alreadySnapped = 'Captions already match the speech.';

  /// Snapped [n] cues.
  static String snapped(int n) => n == 1 ? 'Snapped 1 caption to speech.' : 'Snapped $n captions to speech.';

  /// The playhead is not inside the cue.
  static const String playheadOutside = 'Move the playhead inside the caption first.';

  /// The playhead is not on the right side of the other edge.
  static const String playheadWrongSide = 'The playhead is on the other side of the caption.';

  /// No room to move the cue that way.
  static const String noRoom = 'There is no room to move the caption that way.';

  /// No cue to merge with.
  static const String nothingToMerge = 'There is no caption to merge with.';

  /// Every cue already has word timings.
  static const String allTimed = 'Every caption already has word timings.';

  /// Not available (read-only project, locked lane).
  static const String notEditable = 'This caption cannot be edited.';

  /// Select a caption first.
  static const String selectCaption = 'Select a caption first.';
}

// -------------------------------------------------------------------------------------------------
// Pure edits
// -------------------------------------------------------------------------------------------------

/// Which part of a cue a timing tool moves.
enum CueEdge {
  /// The start.
  start,

  /// The end.
  end,

  /// Both (a move).
  whole,
}

/// A nudge step.
enum TimingStep {
  /// One frame earlier.
  frameBack(-1, 0),

  /// One frame later.
  frameForward(1, 0),

  /// 100 ms earlier.
  msBack(0, -100000),

  /// 100 ms later.
  msForward(0, 100000);

  const TimingStep(this.frames, this.micros);

  /// Frames (±1, or 0 for a time step).
  final int frames;

  /// Microseconds (±100 ms, or 0 for a frame step).
  final TimeUs micros;

  /// Whether the step moves later.
  bool get forward => frames > 0 || micros > 0;
}

/// A cue and its neighbours on its lane.
@immutable
final class CueContext {
  const CueContext._(this.lane, this.index, this.cue, this.previous, this.next, this.rate);

  /// The context of [cue] in [project], or null when it is not a cue.
  static CueContext? of(EditProject project, ItemId cue) {
    final loc = project.index.locate(cue);
    final item = loc?.item;
    if (loc == null || item is! SubtitleCue) return null;
    final items = loc.track.items;
    final i = loc.itemIndex;
    return CueContext._(
      loc.track,
      i,
      item,
      i > 0 && items[i - 1] is SubtitleCue ? items[i - 1] as SubtitleCue : null,
      i + 1 < items.length && items[i + 1] is SubtitleCue ? items[i + 1] as SubtitleCue : null,
      project.settings.frameRate,
    );
  }

  /// The lane.
  final Track lane;

  /// The cue's index on the lane.
  final int index;

  /// The cue.
  final SubtitleCue cue;

  /// The cue before it, or null.
  final SubtitleCue? previous;

  /// The cue after it, or null.
  final SubtitleCue? next;

  /// The project's frame grid.
  final FrameRate rate;

  /// Start frame.
  int get k0 => rate.frameIndexNearest(cue.start);

  /// End frame.
  int get k1 => rate.frameIndexNearest(cue.end);
}

/// The timing edits of one cue as commands (null: nothing to do).
abstract final class CueTiming {
  /// The frame [step] moves [k] (frame [k] at time [t]) to: ±1 frame, or the frame nearest
  /// `t ± 100 ms` (at least one frame away).
  static int steppedFrame(int k, TimeUs t, TimingStep step, FrameRate rate) {
    if (step.frames != 0) return k + step.frames;
    final target = rate.frameIndexNearest(t + step.micros);
    if (target == k) return k + (step.forward ? 1 : -1);
    return target;
  }

  /// Nudges [edge] of [cue] by [step]: an edge with a clamped `SetCueRange`, the whole cue with a
  /// move clamped to the free space beside it.
  static EditCommand? nudge(EditProject project, ItemId cue, CueEdge edge, TimingStep step) {
    final c = CueContext.of(project, cue);
    if (c == null) return null;
    final rate = c.rate;
    final k0 = c.k0, k1 = c.k1;
    switch (edge) {
      case CueEdge.start:
        final k = steppedFrame(k0, c.cue.start, step, rate);
        return SetCueRange(cue, rate.timeOfFrame(math.max(0, k)), c.cue.end, clamp: true);
      case CueEdge.end:
        final k = steppedFrame(k1, c.cue.end, step, rate);
        return SetCueRange(cue, c.cue.start, rate.timeOfFrame(math.max(0, k)), clamp: true);
      case CueEdge.whole:
        var d = steppedFrame(k0, c.cue.start, step, rate) - k0;
        final lo = c.previous == null ? 0 : rate.frameIndexNearest(c.previous!.end);
        final hi = c.next == null ? null : rate.frameIndexNearest(c.next!.start);
        if (k0 + d < lo) d = lo - k0;
        if (hi != null && k1 + d > hi) d = hi - k1;
        if (d == 0) return null;
        return SetCueRange(cue, rate.timeOfFrame(k0 + d), rate.timeOfFrame(k1 + d));
    }
  }

  /// Sets [edge] (start or end) of [cue] to the frame under [playhead]; null when the playhead is
  /// not on that edge's side of the other one.
  static EditCommand? toPlayhead(EditProject project, ItemId cue, CueEdge edge, TimeUs playhead) {
    final c = CueContext.of(project, cue);
    if (c == null || edge == CueEdge.whole) return null;
    final k = c.rate.frameIndexOf(math.max(0, playhead));
    final t = c.rate.timeOfFrame(k);
    if (edge == CueEdge.start) return k < c.k1 ? SetCueRange(cue, t, c.cue.end, clamp: true) : null;
    return k > c.k0 ? SetCueRange(cue, c.cue.start, t, clamp: true) : null;
  }

  /// Splits [cue] at the frame under [playhead]; null unless it is strictly inside the cue.
  static EditCommand? splitAt(EditProject project, ItemId cue, TimeUs playhead) {
    final c = CueContext.of(project, cue);
    if (c == null) return null;
    final k = c.rate.frameIndexOf(math.max(0, playhead));
    if (k <= c.k0 || k >= c.k1) return null;
    return SplitCue(cue, c.rate.timeOfFrame(k));
  }

  /// Merges [cue] with the previous (or next) cue of its lane; null when there is none.
  static EditCommand? merge(EditProject project, ItemId cue, {required bool previous}) {
    final c = CueContext.of(project, cue);
    final other = previous ? c?.previous : c?.next;
    if (c == null || other == null) return null;
    return MergeCues({other.id, cue});
  }

  /// Estimated word timings for those of [cues] without any (one composite, one history entry);
  /// null when every cue already has words.
  static EditCommand? estimateWords(EditProject project, Iterable<ItemId> cues) {
    final commands = <EditCommand>[];
    for (final id in cues) {
      final item = project.index.item(id);
      if (item is! SubtitleCue || item.words.isNotEmpty) continue;
      final words = estimateWordTimings(item.text, item.duration);
      if (words.isNotEmpty) commands.add(SetCueWords(id, words));
    }
    return commands.isEmpty ? null : CompositeCommand(TimingStrings.estimateLabel, commands);
  }

  /// The speech snap of [cues] of [lane] (all of its cues when null) with [energy].
  static SpeechSnapPlan speechSnap(EditProject project, TrackId lane, {Set<ItemId>? cues, EnergyEnvelope? energy}) {
    final at = project.index.trackIndexOf(lane);
    final track = at == null ? null : project.tracks[at];
    if (track == null || track.kind != TrackKind.subtitle) return SpeechSnapPlan(const [], SpeechSnapStatus.noCues, null);
    return planSpeechSnap(track, SpeechSnapIndex.ofTrack(track, energy: energy), rate: project.settings.frameRate, cues: cues);
  }

  /// The time window a speech snap of [cues] of [lane] needs energy for (null: no cue).
  static TimeRange? snapWindow(EditProject project, TrackId lane, {Set<ItemId>? cues}) {
    final at = project.index.trackIndexOf(lane);
    if (at == null) return null;
    TimeUs? s, e;
    for (final i in project.tracks[at].items) {
      if (cues != null && !cues.contains(i.id)) continue;
      if (s == null || i.start < s) s = i.start;
      if (e == null || i.end > e) e = i.end;
    }
    if (s == null || e == null) return null;
    const pad = SpeechSnapIndex.defaultTolerance + 500000;
    return TimeRange(math.max(0, s - pad), e + pad);
  }
}

// -------------------------------------------------------------------------------------------------
// Speech energy
// -------------------------------------------------------------------------------------------------

/// The peaks of a clip's audio (null: not loaded).
typedef ClipPeaksLookup = WaveformPyramid? Function(MediaClip clip);

/// The speech energy of [project] over [window] (null: none).
typedef SpeechEnergySource = EnergyEnvelope? Function(EditProject project, TimeRange window);

/// The RMS energy envelope of the audible clips of [project] over [window] from their waveform
/// peaks ([peaksOf]); null when no audible clip there has peaks.
EnergyEnvelope? speechEnergyOf(EditProject project, TimeRange window, ClipPeaksLookup peaksOf, {TimeUs hop = EnergyEnvelope.defaultHop}) {
  if (window.duration <= 0 || hop <= 0) return null;
  final n = (window.duration + hop - 1) ~/ hop;
  final amplitudes = List<double>.filled(n, 0);
  final rate = project.settings.frameRate;
  var any = false;
  for (final track in project.tracks) {
    if (track.muted || (track.kind != TrackKind.video && track.kind != TrackKind.audio)) continue;
    for (final item in track.items) {
      if (item is! MediaClip || item.detachedAudio || item.audio.muted || item.audio.volume <= 0) continue;
      if (item.end <= window.start || item.start >= window.end) continue;
      final pyramid = peaksOf(item);
      if (pyramid == null) continue;
      any = true;
      ClipTimeMap? map;
      try {
        map = ClipTimeMap.forClip(item, rate);
      } on ArgumentError {
        map = null;
      }
      double sourceSec(TimeUs t) => (map != null ? map.sourceAt(t) : (item.sourceIn + (t - item.start)).toDouble()) / microsPerSecond;
      final from = math.max(0, (item.start - window.start) ~/ hop);
      final to = math.min(n, (item.end - window.start + hop - 1) ~/ hop);
      for (var i = from; i < to; i++) {
        final t0 = window.start + i * hop;
        if (t0 < item.start) continue;
        final t1 = math.min(t0 + hop, item.end);
        final r = pyramid.range(0, sourceSec(t0), sourceSec(t1));
        if (r == null) continue;
        final a = (math.max(-r.$1 / 128, r.$2 / 127) * item.audio.volume).clamp(0.0, 1.0);
        if (a > amplitudes[i]) amplitudes[i] = a;
      }
    }
  }
  return any ? EnergyEnvelope.rms(start: window.start, hop: hop, amplitudes: amplitudes) : null;
}

/// The speech energy of a project: waveform pyramids the timeline's waveform cache holds (UX-21),
/// none when the timeline has no waveform cache. Tests override it.
final speechEnergyProvider = Provider.autoDispose.family<SpeechEnergySource, ProjectId>(
  (ref, id) {
    final hooks = ref.watch(timelineContentHooksProvider(id));
    final cache = hooks.waveforms;
    if (cache is! WaveformCache) return (project, window) => null;
    final resolve = sessionWaveformResolver(ref.watch(editorSessionProvider(id)));
    return (project, window) => speechEnergyOf(project, window, (clip) {
          final media = resolve(clip.media);
          return media == null ? null : cache.pyramidOf(WaveformKey(media.fingerprint, clip.audioStream ?? 0));
        });
  },
  name: 'speechEnergyProvider',
);

/// Snaps [cues] of [lane] (all of its cues when null) to speech through [editor] as one history
/// entry, with [energy]; [context] (when mounted) gets the notice and the announcement.
EditResult runSpeechSnap(
  EditorController editor,
  EditProject project,
  TrackId lane, {
  Set<ItemId>? cues,
  SpeechEnergySource? energy,
  BuildContext? context,
}) {
  final window = CueTiming.snapWindow(project, lane, cues: cues);
  final envelope = window == null || energy == null ? null : energy(project, window);
  final plan = CueTiming.speechSnap(project, lane, cues: cues, energy: envelope);
  final command = plan.command;
  final result = command == null ? const EditUnchanged() : editor.apply(command);
  final message = switch (plan.status) {
    SpeechSnapStatus.snapped => result is EditApplied ? TimingStrings.snapped(plan.changed.length) : null,
    SpeechSnapStatus.unchanged => TimingStrings.alreadySnapped,
    SpeechSnapStatus.nothingToSnapTo => TimingStrings.nothingToSnapTo,
    SpeechSnapStatus.noCues => null,
  };
  if (message != null && context != null && context.mounted) {
    if (plan.status == SpeechSnapStatus.snapped) {
      editorAnnounce(context, message);
    } else {
      DanaviewToast.show(context, message);
    }
  }
  return result;
}

// -------------------------------------------------------------------------------------------------
// Widget
// -------------------------------------------------------------------------------------------------

/// Keys of the timing tools (tests).
abstract final class TimingToolsKeys {
  /// The tools.
  static const ValueKey<String> root = ValueKey<String>('timing.root');

  /// A nudge button.
  static ValueKey<String> nudge(CueEdge edge, TimingStep step) => ValueKey<String>('timing.nudge.${edge.name}.${step.name}');

  /// Set [edge] to the playhead.
  static ValueKey<String> toPlayhead(CueEdge edge) => ValueKey<String>('timing.playhead.${edge.name}');

  /// Snap to speech.
  static const ValueKey<String> snap = ValueKey<String>('timing.snap');

  /// Split at the playhead.
  static const ValueKey<String> split = ValueKey<String>('timing.split');

  /// Merge with the previous cue.
  static const ValueKey<String> mergePrevious = ValueKey<String>('timing.mergePrevious');

  /// Merge with the next cue.
  static const ValueKey<String> mergeNext = ValueKey<String>('timing.mergeNext');
}

/// The timing tools of [cue] on [track] (U13). Renders nothing when the cue is gone.
class TimingTools extends ConsumerWidget {
  /// Creates the tools.
  const TimingTools({super.key, required this.track, required this.cue});

  /// The cue's lane.
  final TrackId track;

  /// The cue.
  final ItemId cue;

  static TextStyle get _label =>
      DanaviewTextStyles.bodySecondary.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

  static TextStyle get _time => DanaviewTextStyles.caption.copyWith(
        fontFamily: DanaviewFonts.family,
        color: DanaviewColors.textPrimary,
        fontFeatures: const [FontFeature.tabularFigures()],
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = EditorScope.idOf(context);
    final state = ref.watch(editorControllerProvider(id));
    final editor = ref.read(editorControllerProvider(id).notifier);
    final project = state.project;
    final c = project == null ? null : CueContext.of(project, cue);
    if (project == null || c == null || c.lane.id != track) return const SizedBox.shrink(key: TimingToolsKeys.root);
    final editable = editor.canEdit && !c.lane.locked;
    final rate = c.rate;

    void apply(EditCommand? command, String notice) {
      if (command == null) {
        DanaviewToast.show(context, notice);
        return;
      }
      editor.apply(command);
    }

    TimeUs playhead() => ref.read(playheadProvider(id)).value;

    VoidCallback? when(VoidCallback f) => editable ? f : null;

    Widget nudge(CueEdge edge, TimingStep step) => DanaviewIconButton(
          key: TimingToolsKeys.nudge(edge, step),
          icon: switch (step) {
            TimingStep.frameBack => DanaviewIcons.frameBack,
            TimingStep.frameForward => DanaviewIcons.frameForward,
            TimingStep.msBack => DanaviewIcons.seekBack,
            TimingStep.msForward => DanaviewIcons.seekForward,
          },
          size: DanaviewSpacing.minTapTarget,
          tooltip: TimingStrings.step(step),
          semanticLabel: TimingStrings.nudge(edge, step),
          onPressed: when(() => apply(CueTiming.nudge(project, cue, edge, step), TimingStrings.noRoom)),
        );

    Widget row(CueEdge edge, String label, String? time) {
      final steps = [
        for (final s in [TimingStep.msBack, TimingStep.frameBack, TimingStep.frameForward, TimingStep.msForward]) nudge(edge, s),
        if (edge != CueEdge.whole)
          DanaviewIconButton(
            key: TimingToolsKeys.toPlayhead(edge),
            icon: DanaviewIcons.jumpTo,
            size: DanaviewSpacing.minTapTarget,
            tooltip: TimingStrings.toPlayhead,
            semanticLabel: TimingStrings.toPlayheadOf(edge),
            onPressed: when(() => apply(CueTiming.toPlayhead(project, cue, edge, playhead()), TimingStrings.playheadWrongSide)),
          ),
      ];
      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: DanaviewSpacing.xs,
        runSpacing: DanaviewSpacing.xxs,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 96, minHeight: DanaviewSpacing.minTapTarget),
            child: Semantics(
              label: time == null ? label : TimingStrings.timeOf(label, time),
              excludeSemantics: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: _label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    if (time != null) Text(time, style: _time, maxLines: 1),
                  ],
                ),
              ),
            ),
          ),
          Wrap(spacing: DanaviewSpacing.xxs, runSpacing: DanaviewSpacing.xxs, children: steps),
        ],
      );
    }

    Widget action(Key key, String label, IconData icon, VoidCallback? onPressed) => DanaviewButton(
          key: key,
          label: label,
          icon: icon,
          size: DanaviewButtonSize.field,
          semanticLabel: label,
          onPressed: onPressed,
        );

    // Figtree chrome wherever the tools are placed (the kit buttons inherit the default style).
    return DefaultTextStyle.merge(
      style: const TextStyle(fontFamily: DanaviewFonts.family),
      child: Column(
        key: TimingToolsKeys.root,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row(CueEdge.start, TimingStrings.start, transcriptTimestamp(c.cue.start, rate)),
          row(CueEdge.end, TimingStrings.end, transcriptTimestamp(c.cue.end, rate)),
          row(CueEdge.whole, TimingStrings.move, null),
          const SizedBox(height: DanaviewSpacing.sm),
          Wrap(
            spacing: DanaviewSpacing.sm,
            runSpacing: DanaviewSpacing.sm,
            children: [
              action(
                TimingToolsKeys.snap,
                TimingStrings.snap,
                DanaviewIcons.waveform,
                when(
                    () => runSpeechSnap(editor, project, track, cues: {cue}, energy: ref.read(speechEnergyProvider(id)), context: context)),
              ),
              action(
                TimingToolsKeys.split,
                TimingStrings.split,
                DanaviewIcons.split,
                when(() => apply(CueTiming.splitAt(project, cue, playhead()), TimingStrings.playheadOutside)),
              ),
              action(
                TimingToolsKeys.mergePrevious,
                TimingStrings.mergePrevious,
                DanaviewIcons.merge,
                c.previous == null ? null : when(() => apply(CueTiming.merge(project, cue, previous: true), TimingStrings.nothingToMerge)),
              ),
              action(
                TimingToolsKeys.mergeNext,
                TimingStrings.mergeNext,
                DanaviewIcons.merge,
                c.next == null ? null : when(() => apply(CueTiming.merge(project, cue, previous: false), TimingStrings.nothingToMerge)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
