// OWNER: AIS-18
//
// The cue section (`SubtitlesPanelSection.cue`, AI_STUDIO_PLAN §4.3 U13) of the captions panel:
// one cue's own settings below the panel header, in a scroll view clipped to the panel.
//
// * Back (to the transcript with rich subtitles on, else to the caption list), the cue's time and
//   text (two lines, user text in the chrome font as the transcript shows it).
// * Placement and alignment ([CuePlacementRows]).
// * "Style for this line" ([CueOverrideRows]: the style toolbar in whole-cue mode, size, the
//   override rows with Reset, "Reset to track style").
// * Speaker ([SpeakerRow]: picker and "Edit speakers…") and emotion ([EmotionChip]).
// * Word timings: "Timed", "Estimated" or "None", with Estimate timings (`SetCueWords` with
//   `estimateWordTimings`; one history entry).
// * Timing tools (AIS-19's [TimingTools]: nudges, Set to playhead, Snap to speech, split, merge).
// * This track: speaker display (`SetSpeakerDisplay`) and Emotion styles (`SetEmotionStyles`).
// No focused cue, or a cue that no longer exists, shows a notice. A locked lane or a read-only
// project shows everything disabled.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show estimateWordTimings;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetCueWords, SetEmotionStyles, SetSpeakerDisplay;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/rich_text_strings.dart';
import '../../editor_scope.dart';
import '../../inspector/inspector_rows.dart' show InspectorChoiceRow, InspectorToggleRow;
import '../transcript/timing_tools.dart' show TimingTools;
import '../transcript/transcript_row.dart' show transcriptTimestamp;
import '../transform_panel.dart' show PanelNotice;
import 'cue_override_rows.dart';
import 'cue_placement_row.dart';
import 'emotion_chip.dart';
import 'speaker_editor.dart';

/// The word-timing state of a cue.
enum CueWordTiming {
  /// Every word has a measured time.
  timed,

  /// At least one word time is estimated.
  estimated,

  /// No word timings.
  none;

  /// The state of [cue].
  static CueWordTiming of(SubtitleCue cue) {
    if (cue.words.isEmpty) return none;
    return cue.words.any((w) => w.estimated) ? estimated : timed;
  }
}

/// The cue section of [track] focused on [cue] below [header].
class CueSection extends ConsumerWidget {
  /// Creates the section.
  const CueSection({
    super.key,
    required this.header,
    required this.track,
    required this.cue,
    required this.rate,
    required this.ready,
    required this.onBack,
  });

  /// The panel header (scrolls with the section).
  final Widget header;

  /// The lane.
  final Track track;

  /// The focused cue's id, or null.
  final ItemId? cue;

  /// The project's frame rate.
  final FrameRate rate;

  /// Whether the section edits (project editable, lane unlocked).
  final bool ready;

  /// Back to the transcript or the caption list.
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = cue;
    SubtitleCue? focused;
    if (id != null) {
      for (final i in track.items) {
        if (i is SubtitleCue && i.id == id) focused = i;
      }
    }
    return ClipRect(
      child: CustomScrollView(
        key: CueSectionKeys.scroll,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(DanaviewSpacing.lg, DanaviewSpacing.sm, DanaviewSpacing.lg, DanaviewSpacing.sm),
            sliver: SliverToBoxAdapter(child: header),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(DanaviewSpacing.lg, 0, DanaviewSpacing.lg, DanaviewSpacing.lg),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _title(),
                  if (focused == null)
                    PanelNotice(id == null ? RichTextStrings.noCue : RichTextStrings.cueGone,
                        key: CueSectionKeys.notice, color: DanaviewColors.textSecondary)
                  else
                    _body(context, ref, focused),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _title() => Row(
        children: [
          DanaviewIconButton(
            key: CueSectionKeys.back,
            icon: DanaviewIcons.back,
            size: 44,
            tooltip: RichTextStrings.back,
            semanticLabel: RichTextStrings.back,
            onPressed: onBack,
          ),
          const SizedBox(width: DanaviewSpacing.xs),
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                RichTextStrings.section,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DanaviewTextStyles.headline.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary),
              ),
            ),
          ),
        ],
      );

  Widget _body(BuildContext context, WidgetRef ref, SubtitleCue c) {
    final data = track.subtitle ?? const SubtitleTrackData();
    final timing = CueWordTiming.of(c);
    final editor = ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
          child: Text(
            '${transcriptTimestamp(c.start, rate)} – ${transcriptTimestamp(c.end, rate)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: cueValueStyle.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
        Text(c.text, key: CueSectionKeys.row('text'), maxLines: 2, overflow: TextOverflow.ellipsis, style: cueLabelStyle),
        cueGroupTitle(RichTextStrings.placement),
        CuePlacementRows(track: track, cue: c, ready: ready),
        CueOverrideRows(track: track, cue: c, ready: ready),
        cueGroupTitle(RichTextStrings.speaker),
        SpeakerRow(track: track, cue: c, ready: ready),
        EmotionChip(track: track, cue: c, ready: ready),
        cueGroupTitle(RichTextStrings.wordTimings),
        Wrap(
          key: CueSectionKeys.row('words'),
          spacing: DanaviewSpacing.sm,
          runSpacing: DanaviewSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 96),
              child: Text(
                switch (timing) {
                  CueWordTiming.timed => RichTextStrings.timed,
                  CueWordTiming.estimated => RichTextStrings.estimated,
                  CueWordTiming.none => RichTextStrings.none,
                },
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: cueLabelStyle,
              ),
            ),
            if (timing != CueWordTiming.timed)
              DanaviewButton.secondary(
                key: CueSectionKeys.row('estimate'),
                label: RichTextStrings.estimate,
                icon: DanaviewIcons.timing,
                size: DanaviewButtonSize.sm,
                onPressed: ready ? () => editor.apply(SetCueWords(c.id, estimateWordTimings(c.text, c.duration))) : null,
              ),
          ],
        ),
        cueGroupTitle(RichTextStrings.timing),
        TimingTools(key: CueSectionKeys.row('timing'), track: track.id, cue: c.id),
        cueGroupTitle(RichTextStrings.track),
        InspectorChoiceRow<SpeakerDisplay>(
          key: CueSectionKeys.row('speakerDisplay'),
          label: RichTextStrings.speakerDisplay,
          value: data.speakerDisplay,
          enabled: ready,
          options: [for (final d in SpeakerDisplay.values) DanaviewOption<SpeakerDisplay>(value: d, label: RichTextStrings.display(d))],
          onChanged: (d) {
            if (d != data.speakerDisplay) editor.apply(SetSpeakerDisplay(track.id, d));
          },
        ),
        InspectorToggleRow(
          key: CueSectionKeys.row('emotionStyles'),
          label: RichTextStrings.emotionStyles,
          subtitle: RichTextStrings.emotionStylesHint,
          value: data.emotionStyles,
          onChanged: ready ? (v) => editor.apply(SetEmotionStyles(track.id, v)) : null,
        ),
      ],
    );
  }
}
