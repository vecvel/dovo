// OWNER: AIS-20
//
// The karaoke section of a subtitle track (AI_STUDIO_PLAN §4.3 U14, D-68, D-69), shown in the
// "Karaoke" sheet (track menu ▸ Karaoke…, the `karaokeSettings` action):
//
// * Mode Off / Progressive / Fill (`SetSubtitleKaraoke`, one history entry per change).
// * Highlight: text colour, a background behind the words and the outline colour. Only these
//   metrics-neutral fields are offered and written (`isMetricsNeutralHighlight`), so the highlight
//   layout has the base layout's metrics and the `#k` sprite aligns pixel for pixel. The outline
//   colour reuses the track outline's width and needs the track to have an outline. Colour drags
//   are one entry each (InspectorEditSession).
// * Word timings: "290 timed, 22 estimated" (+ captions without timings) counted per caption, and
//   "Estimate missing timings": one `CompositeCommand` of `SetCueWords` (proportional estimates,
//   `estimated = true`) for every caption without words — one history entry; the counts update in
//   place and the result is announced.
// * Loop preview: plays the caption under the playhead (else the next one, else the last one) in a
//   loop through the transport's loop range; stopping (or closing the sheet) restores the loop
//   range that was set before.
// * A locked track or a read-only project shows the values with every control disabled.
//
// [KaraokeEdits] holds the pure value builders the controls use, so tests build the same
// projects the section writes (the AIS-16 preview goldens and the export compile).

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show estimateWordTimings, isMetricsNeutralHighlight, metricsNeutralHighlightOf;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show CompositeCommand, EditCommand, SetCueWords, SetSubtitleKaraoke;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/karaoke_strings.dart';
import '../../contracts/action_ids.dart';
import '../../editor_scope.dart';
import '../../inspector/inspector_rows.dart';
import '../../state/edit_transaction.dart' show EditApplied;
import '../../state/transport_controller.dart';
import '../../timeline/timeline_semantics.dart' show editorAnnounce;
import '../transcript/transcript_row.dart' show transcriptTimestamp;
import '../transform_panel.dart' show PanelNotice;

/// The AIS-20 rows of the captions panel's track menu (AI_STUDIO_PLAN §4.3 U4): action, label,
/// icon. The panel shows a row only while its action is bound, visible and enabled.
const List<(EditorActionId, String, IconData)> karaokeTrackMenuActions = [
  (EditorActionId.karaokeSettings, KaraokeStrings.menuItem, DanaviewIcons.karaoke),
  (EditorActionId.removeEmojis, EmojiStrings.removeMenuItem, DanaviewIcons.backspace),
  (EditorActionId.reviewEmojis, EmojiStrings.reviewMenuItem, DanaviewIcons.emoji),
];

/// Caption counts by word-timing state (U14's info line).
@immutable
final class WordTimingCounts {
  /// Creates counts.
  const WordTimingCounts({required this.timed, required this.estimated, required this.none});

  /// Captions whose every word was recognised.
  final int timed;

  /// Captions with at least one estimated word.
  final int estimated;

  /// Captions without word timings.
  final int none;

  /// Every caption.
  int get total => timed + estimated + none;

  @override
  bool operator ==(Object other) => other is WordTimingCounts && other.timed == timed && other.estimated == estimated && other.none == none;

  @override
  int get hashCode => Object.hash(timed, estimated, none);

  @override
  String toString() => 'WordTimingCounts($timed timed, $estimated estimated, $none none)';
}

/// The values the karaoke controls write (pure; see the file comment).
abstract final class KaraokeEdits {
  /// The glyph background a newly switched-on background starts with (black, 80 %).
  static const int defaultGlyphBackground = 0xCC000000;

  /// [k] restricted to metrics-neutral highlight fields (D-68).
  static KaraokeSettings neutral(KaraokeSettings k) =>
      isMetricsNeutralHighlight(k.highlight) ? k : k.copyWith(highlight: metricsNeutralHighlightOf(k.highlight));

  /// [k] with [mode].
  static KaraokeSettings mode(KaraokeSettings k, KaraokeMode mode) => neutral(k.copyWith(mode: mode));

  /// [k] with the highlight text colour [argb].
  static KaraokeSettings highlightColor(KaraokeSettings k, int argb) => neutral(k.copyWith(highlight: k.highlight.copyWith(color: argb)));

  /// [k] with a glyph background of [argb], or none (inherit the caption's) when null.
  static KaraokeSettings glyphBackground(KaraokeSettings k, int? argb) => neutral(
      k.copyWith(highlight: k.highlight.copyWith(highlight: argb == null ? const Opt<int>.inherit() : Opt<int>.value(argb))));

  /// [k] with the highlight outline coloured [argb] at the width of [style]'s outline, or the
  /// caption's own outline when [argb] is null or [style] has no outline.
  static KaraokeSettings outlineColor(KaraokeSettings k, int? argb, SubtitleStyle style) {
    final base = style.outline;
    final outline = argb == null || base == null ? const Opt<StrokeStyle>.inherit() : Opt<StrokeStyle>.value(base.copyWith(color: argb));
    return neutral(k.copyWith(highlight: k.highlight.copyWith(outline: outline)));
  }

  /// The highlight text colour shown for [data] (the highlight's, else the caption's).
  static int shownHighlightColor(SubtitleTrackData data) => data.karaoke.highlight.color ?? data.style.color;

  /// Caption counts of [lane] by word-timing state.
  static WordTimingCounts countsOf(Track lane) {
    var timed = 0, estimated = 0, none = 0;
    for (final c in lane.items.whereType<SubtitleCue>()) {
      if (c.words.isEmpty) {
        none++;
      } else if (c.words.any((w) => w.estimated)) {
        estimated++;
      } else {
        timed++;
      }
    }
    return WordTimingCounts(timed: timed, estimated: estimated, none: none);
  }

  /// One command estimating the words of every caption of [lane] without timings (one history
  /// entry), or null when every caption has them (or none can be estimated).
  static EditCommand? estimateMissing(Track lane) {
    final commands = <EditCommand>[
      for (final c in lane.items.whereType<SubtitleCue>())
        if (c.words.isEmpty)
          if (estimateWordTimings(c.text, c.duration) case final words when words.isNotEmpty) SetCueWords(c.id, words),
    ];
    if (commands.isEmpty) return null;
    return CompositeCommand(KaraokeStrings.estimateHistory, commands);
  }

  /// The caption the loop preview plays: the one under [t], else the next one, else the last one.
  static SubtitleCue? loopCueOf(Track lane, TimeUs t) {
    final cues = lane.items.whereType<SubtitleCue>().toList()..sort((a, b) => a.start.compareTo(b.start));
    if (cues.isEmpty) return null;
    for (final c in cues) {
      if (t < c.start + c.duration) return c;
    }
    return cues.last;
  }
}

/// Keys of the karaoke section.
abstract final class KaraokeSectionKeys {
  /// The section.
  static const ValueKey<String> section = ValueKey<String>('karaoke.section');

  /// The mode control.
  static const ValueKey<String> mode = ValueKey<String>('karaoke.mode');

  /// The highlight colour row.
  static const ValueKey<String> color = ValueKey<String>('karaoke.color');

  /// The glyph background switch.
  static const ValueKey<String> background = ValueKey<String>('karaoke.background');

  /// The glyph background colour row.
  static const ValueKey<String> backgroundColor = ValueKey<String>('karaoke.backgroundColor');

  /// The outline colour switch.
  static const ValueKey<String> outline = ValueKey<String>('karaoke.outline');

  /// The outline colour row.
  static const ValueKey<String> outlineColor = ValueKey<String>('karaoke.outlineColor');

  /// The word-timing counts.
  static const ValueKey<String> counts = ValueKey<String>('karaoke.counts');

  /// Estimate missing timings.
  static const ValueKey<String> estimate = ValueKey<String>('karaoke.estimate');

  /// The loop button.
  static const ValueKey<String> loop = ValueKey<String>('karaoke.loop');

  /// The loop target line.
  static const ValueKey<String> loopTarget = ValueKey<String>('karaoke.loopTarget');

  /// The locked notice.
  static const ValueKey<String> locked = ValueKey<String>('karaoke.locked');

  /// The sheet's Done button.
  static const ValueKey<String> done = ValueKey<String>('karaoke.done');
}

/// Shows the karaoke sheet for subtitle lane [track] of project [projectId].
Future<void> showKaraokeSheet(BuildContext context, {required ProjectId projectId, required TrackId track}) =>
    showDanaviewSheet<void>(
      context,
      title: KaraokeStrings.title,
      maxHeightFactor: 0.75,
      builder: (sheetContext) => EditorScope(
        projectId: projectId,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KaraokeSection(projectId: projectId, track: track),
            const SizedBox(height: DanaviewSpacing.md),
            DanaviewButtonBar(
              fill: false,
              children: [
                DanaviewButton.secondary(
                  key: KaraokeSectionKeys.done,
                  label: KaraokeStrings.close,
                  onPressed: () => Navigator.of(sheetContext).maybePop(),
                ),
              ],
            ),
          ],
        ),
      ),
    );

TextStyle get _headingStyle => DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

TextStyle get _bodyStyle => DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary);

TextStyle get _hintStyle => DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

/// The karaoke settings of one subtitle lane (see the file comment).
class KaraokeSection extends ConsumerStatefulWidget {
  /// Creates the section for lane [track] of [projectId].
  const KaraokeSection({super.key = KaraokeSectionKeys.section, required this.projectId, required this.track});

  /// The project.
  final ProjectId projectId;

  /// The subtitle lane.
  final TrackId track;

  @override
  ConsumerState<KaraokeSection> createState() => KaraokeSectionState();
}

/// State of [KaraokeSection] (public for tests: the loop state).
class KaraokeSectionState extends ConsumerState<KaraokeSection> {
  final Map<String, InspectorEditSession> _sessions = {};
  final Map<String, Color> _liveColors = {};

  TransportController? _transport;
  TimeRange? _loopRange;
  TimeRange? _loopBefore;

  /// Whether the loop preview runs.
  bool get looping => _loopRange != null;

  @override
  void dispose() {
    for (final s in _sessions.values) {
      s.dispose();
    }
    final transport = _transport;
    if (transport != null) {
      transport.loop.removeListener(_onLoopChanged);
      if (_loopRange != null) unawaited(_restore(transport, _loopBefore));
    }
    super.dispose();
  }

  // ---- Edits ----------------------------------------------------------------------------------

  InspectorEditSession _session(String key) {
    final editor = ref.read(editorControllerProvider(widget.projectId).notifier);
    final s = _sessions[key] ??= InspectorEditSession(editor: editor, label: KaraokeStrings.title, coalesceKey: 'karaoke:${widget.track}:$key');
    s
      ..editor = editor
      ..coalesceKey = 'karaoke:${widget.track}:$key';
    return s;
  }

  void _apply(EditCommand command) => ref.read(editorControllerProvider(widget.projectId).notifier).apply(command);

  SetSubtitleKaraoke _set(KaraokeSettings k) => SetSubtitleKaraoke(widget.track, k);

  Widget _color(String key, Key widgetKey, {required String label, required int argb, required bool ready, required bool opacity, required EditCommand Function(int c) command}) {
    final s = _session(key);
    int value(Color c) => opacity ? c.toARGB32() : (c.toARGB32() | 0xFF000000);
    return InspectorColorRow(
      key: widgetKey,
      label: label,
      color: _liveColors[key] ?? Color(opacity ? argb : (argb | 0xFF000000)),
      showOpacity: opacity,
      enabled: ready,
      onChangeStart: (_) => s.start(),
      onChanged: (c) {
        setState(() => _liveColors[key] = c);
        if (s.active) {
          s.change(command(value(c)));
        } else {
          s.apply(command(value(c)));
        }
      },
      onChangeEnd: (_) {
        s.end();
        setState(() => _liveColors.remove(key));
      },
    );
  }

  void _estimate(Track lane) {
    final command = KaraokeEdits.estimateMissing(lane);
    if (command == null) return;
    final result = ref.read(editorControllerProvider(widget.projectId).notifier).apply(command);
    // The counts line updates in place; a toast would cover the sheet's buttons.
    if (result is EditApplied && mounted) editorAnnounce(context, KaraokeStrings.estimated((command as CompositeCommand).commands.length));
  }

  // ---- Loop preview ---------------------------------------------------------------------------

  void _onLoopChanged() {
    final transport = _transport;
    if (transport == null || _loopRange == null) return;
    if (transport.loop.value != _loopRange && mounted) setState(() => _loopRange = null);
  }

  Future<void> _restore(TransportController transport, TimeRange? before) async {
    try {
      await transport.pause();
      await transport.setLoop(before);
    } catch (_) {
      // The transport went away with the editor; nothing to restore.
    }
  }

  TransportController _attachTransport() {
    final transport = ref.read(transportProvider(widget.projectId));
    _transport = transport;
    transport.loop.addListener(_onLoopChanged);
    return transport;
  }

  Future<void> _toggleLoop(SubtitleCue? cue) async {
    final transport = _transport ?? _attachTransport();
    if (_loopRange != null) {
      final before = _loopBefore;
      setState(() {
        _loopRange = null;
        _loopBefore = null;
      });
      await _restore(transport, before);
      return;
    }
    if (cue == null) return;
    final range = TimeRange(cue.start, cue.start + cue.duration);
    final before = transport.loop.value;
    setState(() {
      _loopRange = range;
      _loopBefore = before;
    });
    await transport.setLoop(range);
    await transport.seekTo(cue.start);
    await transport.play();
  }

  // ---- Build ----------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final id = widget.projectId;
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final isReady = ref.watch(editorControllerProvider(id).select((s) => s.isReady));
    final controller = ref.read(editorControllerProvider(id).notifier);
    final at = project?.index.trackIndexOf(widget.track);
    final lane = at == null ? null : project!.tracks[at];
    final data = lane?.subtitle;
    if (lane == null || data == null) {
      return Text(KaraokeStrings.noTrack, style: _bodyStyle);
    }
    final ready = isReady && controller.canEdit && !controller.readOnly && !lane.locked;
    final k = data.karaoke;
    final style = data.style;
    final counts = KaraokeEdits.countsOf(lane);
    final playhead = ref.watch(playheadProvider(id));
    final transport = ref.watch(transportProvider(id));
    final rate = project!.settings.frameRate;
    final bg = k.highlight.highlight;
    final outline = k.highlight.outline;
    final hasTrackOutline = style.outline != null;

    return Semantics(
      container: true,
      label: KaraokeStrings.title,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (lane.locked) const PanelNotice(KaraokeStrings.locked, key: KaraokeSectionKeys.locked, color: DanaviewColors.textSecondary),
          KeyedSubtree(
            key: KaraokeSectionKeys.mode,
            child: InspectorChoiceRow<KaraokeMode>(
              label: KaraokeStrings.mode,
              value: k.mode,
              enabled: ready,
              options: [for (final m in KaraokeMode.values) DanaviewOption(value: m, label: KaraokeStrings.modeName(m))],
              onChanged: (m) {
                if (m != k.mode) _apply(_set(KaraokeEdits.mode(k, m)));
              },
            ),
          ),
          Text(KaraokeStrings.modeHint(k.mode), style: _hintStyle),
          _Heading(KaraokeStrings.highlight),
          _color('color', KaraokeSectionKeys.color,
              label: KaraokeStrings.highlightColor,
              argb: KaraokeEdits.shownHighlightColor(data),
              ready: ready,
              opacity: false,
              command: (c) => _set(KaraokeEdits.highlightColor(k, c))),
          KeyedSubtree(
            key: KaraokeSectionKeys.background,
            child: InspectorToggleRow(
              label: KaraokeStrings.glyphBackground,
              value: bg.hasValue,
              onChanged: ready ? (v) => _apply(_set(KaraokeEdits.glyphBackground(k, v ? KaraokeEdits.defaultGlyphBackground : null))) : null,
            ),
          ),
          if (bg.hasValue)
            _color('background', KaraokeSectionKeys.backgroundColor,
                label: KaraokeStrings.glyphBackgroundColor,
                argb: bg.value,
                ready: ready,
                opacity: true,
                command: (c) => _set(KaraokeEdits.glyphBackground(k, c))),
          KeyedSubtree(
            key: KaraokeSectionKeys.outline,
            child: InspectorToggleRow(
              label: KaraokeStrings.outlineColor,
              subtitle: hasTrackOutline ? null : KaraokeStrings.outlineNeedsStyle,
              value: hasTrackOutline && outline.hasValue,
              onChanged: ready && hasTrackOutline
                  ? (v) => _apply(_set(KaraokeEdits.outlineColor(k, v ? (style.outline!.color == 0xFF000000 ? 0xFFFFFFFF : 0xFF000000) : null, style)))
                  : null,
            ),
          ),
          if (hasTrackOutline && outline.hasValue)
            _color('outline', KaraokeSectionKeys.outlineColor,
                label: KaraokeStrings.outlineColorValue,
                argb: outline.value.color,
                ready: ready,
                opacity: false,
                command: (c) => _set(KaraokeEdits.outlineColor(k, c, style))),
          const SizedBox(height: DanaviewSpacing.xxs),
          Text(KaraokeStrings.sameLayout, style: _hintStyle),
          _Heading(KaraokeStrings.wordTimings),
          if (counts.total == 0)
            Text(KaraokeStrings.noCues, key: KaraokeSectionKeys.counts, style: _bodyStyle)
          else ...[
            Semantics(
              liveRegion: true,
              child: Text(
                KaraokeStrings.timingCounts(counts.timed, counts.estimated, counts.none),
                key: KaraokeSectionKeys.counts,
                style: _bodyStyle,
              ),
            ),
            if (counts.none > 0) ...[
              const SizedBox(height: DanaviewSpacing.xxs),
              Text(KaraokeStrings.timingsHint, style: _hintStyle),
            ],
            const SizedBox(height: DanaviewSpacing.sm),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: DanaviewButton.secondary(
                key: KaraokeSectionKeys.estimate,
                label: KaraokeStrings.estimateMissing,
                icon: DanaviewIcons.timing,
                onPressed: ready && counts.none > 0 ? () => _estimate(lane) : null,
              ),
            ),
          ],
          _Heading(KaraokeStrings.preview),
          ListenableBuilder(
            listenable: playhead,
            builder: (context, _) {
              final cue = KaraokeEdits.loopCueOf(lane, playhead.value);
              final looping = _loopRange != null;
              final canPlay = transport.canPlay;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    cue == null
                        ? KaraokeStrings.noCues
                        : (canPlay || looping ? KaraokeStrings.loopTarget(transcriptTimestamp(cue.start, rate)) : KaraokeStrings.previewNotReady),
                    key: KaraokeSectionKeys.loopTarget,
                    style: _hintStyle,
                  ),
                  const SizedBox(height: DanaviewSpacing.sm),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: DanaviewButton.tonal(
                      key: KaraokeSectionKeys.loop,
                      label: looping ? KaraokeStrings.stopLoop : KaraokeStrings.loopCurrent,
                      icon: looping ? DanaviewIcons.stop : DanaviewIcons.repeat,
                      onPressed: looping || (cue != null && canPlay) ? () => unawaited(_toggleLoop(cue)) : null,
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: DanaviewSpacing.md, bottom: DanaviewSpacing.xs),
        child: Semantics(header: true, child: Text(text, style: _headingStyle)),
      );
}
