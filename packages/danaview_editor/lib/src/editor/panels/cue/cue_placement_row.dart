// OWNER: AIS-18
//
// Placement and alignment of one cue (AI_STUDIO_PLAN §4.3 U13, D-52 `CuePlacement`):
//
// * Placement: Track default / Top / Middle / Bottom / Custom. "Middle" is a custom position at
//   0.5 (D-52). Custom shows the vertical position slider (a drag is one history entry) and the
//   hint "Drag the caption on the preview" (the on-preview cue drag belongs to the preview).
// * Alignment: Track / Left / Centre / Right.
// Every choice is one `SetCuePlacement`; the other placement fields are kept, and an empty
// placement returns the cue to its track's.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetCuePlacement;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/rich_text_strings.dart';
import '../../inspector/inspector_rows.dart' show InspectorChoiceRow;
import '../transform_panel.dart' show PanelNotice;
import 'cue_override_rows.dart';

/// The placement choices of a cue.
enum CueVerticalChoice {
  /// The track's position.
  track,

  /// Top.
  top,

  /// Custom 0.5.
  middle,

  /// Bottom.
  bottom,

  /// Custom (any other y).
  custom;

  /// The choice that shows [vertical] (null: the track's).
  static CueVerticalChoice of(SubtitlePosition? vertical) => switch (vertical) {
        null => track,
        TopSubtitlePosition() => top,
        BottomSubtitlePosition() => bottom,
        CustomSubtitlePosition(:final yFraction) => (yFraction - 0.5).abs() < 1e-9 ? middle : custom,
      };
}

/// The alignment choices of a cue (null: the track's).
const List<TextAlignH?> cueAlignChoices = [null, TextAlignH.left, TextAlignH.center, TextAlignH.right];

/// The custom y used when Custom is picked without one (the track's custom y, else near the bottom).
double customYFor(SubtitlePosition track) => track is CustomSubtitlePosition ? track.yFraction : 0.8;

/// The placement after picking [choice] over [current] (other fields kept; null: the track's).
CuePlacement? placementWith(CuePlacement? current, CueVerticalChoice choice, SubtitlePosition trackPosition) {
  final p = current ?? const CuePlacement();
  final vertical = switch (choice) {
    CueVerticalChoice.track => null,
    CueVerticalChoice.top => SubtitlePosition.top,
    CueVerticalChoice.bottom => SubtitlePosition.bottom,
    CueVerticalChoice.middle => const CustomSubtitlePosition(0.5),
    CueVerticalChoice.custom => switch (p.vertical) {
        final CustomSubtitlePosition c when (c.yFraction - 0.5).abs() >= 1e-9 => c,
        _ => CustomSubtitlePosition(customYFor(trackPosition)),
      },
  };
  final next = p.copyWith(vertical: vertical);
  return next.isEmpty ? null : next;
}

/// The placement and alignment rows of [cue] on [track].
class CuePlacementRows extends ConsumerStatefulWidget {
  /// Creates the rows.
  const CuePlacementRows({super.key, required this.track, required this.cue, required this.ready});

  /// The lane.
  final Track track;

  /// The cue.
  final SubtitleCue cue;

  /// Whether the rows edit.
  final bool ready;

  @override
  ConsumerState<CuePlacementRows> createState() => _CuePlacementRowsState();
}

class _CuePlacementRowsState extends ConsumerState<CuePlacementRows> with CueSectionEdits<CuePlacementRows> {
  @override
  ItemId get cueId => widget.cue.id;

  static String _label(CueVerticalChoice c) => switch (c) {
        CueVerticalChoice.track => RichTextStrings.trackDefault,
        CueVerticalChoice.top => RichTextStrings.top,
        CueVerticalChoice.middle => RichTextStrings.middle,
        CueVerticalChoice.bottom => RichTextStrings.bottom,
        CueVerticalChoice.custom => RichTextStrings.custom,
      };

  static String _alignLabel(TextAlignH? a) => switch (a) {
        null => RichTextStrings.trackAlignment,
        TextAlignH.left => RichTextStrings.left,
        TextAlignH.center => RichTextStrings.centre,
        TextAlignH.right => RichTextStrings.right,
      };

  @override
  Widget build(BuildContext context) {
    final cue = widget.cue;
    final ready = widget.ready;
    final placement = cue.placement;
    final trackPosition = (widget.track.subtitle ?? const SubtitleTrackData()).position;
    final choice = CueVerticalChoice.of(placement?.vertical);
    final ids = {cue.id};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Choices<CueVerticalChoice>(
          key: CueSectionKeys.row('placement'),
          label: RichTextStrings.placement,
          value: choice,
          values: CueVerticalChoice.values,
          labelOf: _label,
          enabled: ready,
          onChanged: (c) {
            if (c != choice) run(SetCuePlacement(ids, placementWith(placement, c, trackPosition)));
          },
        ),
        if (choice == CueVerticalChoice.custom) ...[
          slider('y',
              label: RichTextStrings.verticalPosition,
              history: RichTextStrings.historyPlacement,
              value: (placement?.vertical as CustomSubtitlePosition?)?.yFraction ?? 0.8,
              min: 0,
              max: 1,
              step: 0.01,
              displayScale: 100,
              unit: RichTextStrings.percent,
              ready: ready,
              command: (v) => SetCuePlacement(ids, (placement ?? const CuePlacement()).copyWith(vertical: CustomSubtitlePosition(v))),
          ),
          const PanelNotice(RichTextStrings.dragHint, color: DanaviewColors.textSecondary),
        ],
        InspectorChoiceRow<int>(
          key: CueSectionKeys.row('align'),
          label: RichTextStrings.alignment,
          value: cueAlignChoices.indexOf(placement?.align),
          enabled: ready,
          options: [
            for (var i = 0; i < cueAlignChoices.length; i++) DanaviewOption<int>(value: i, label: _alignLabel(cueAlignChoices[i])),
          ],
          onChanged: (i) {
            final align = cueAlignChoices[i];
            if (align == placement?.align) return;
            final next = (placement ?? const CuePlacement()).copyWith(align: align);
            run(SetCuePlacement(ids, next.isEmpty ? null : next));
          },
        ),
      ],
    );
  }
}

/// A labelled row of choice chips that wraps (five placement choices do not fit a narrow
/// segmented control).
class _Choices<T> extends StatelessWidget {
  const _Choices({
    super.key,
    required this.label,
    required this.value,
    required this.values,
    required this.labelOf,
    required this.onChanged,
    this.enabled = true,
  });

  final String label;
  final T value;
  final List<T> values;
  final String Function(T) labelOf;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
      child: Semantics(
        container: true,
        label: label,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: cueLabelStyle),
            const SizedBox(height: DanaviewSpacing.xs),
            Wrap(
              spacing: DanaviewSpacing.xs,
              runSpacing: DanaviewSpacing.xs,
              children: [
                for (final v in values)
                  DanaviewChoiceChip(
                    key: ValueKey<String>('cue.choice.$v'),
                    label: labelOf(v),
                    selected: v == value,
                    enabled: enabled,
                    onTap: () => onChanged(v),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
