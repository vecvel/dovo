// OWNER: AIS-18
//
// The emotion of one cue (AI_STUDIO_PLAN §4.3 U13, D-58): a chip with the label, the intensity and
// where it came from ("From the text", "From the voice", "Set by you"), Edit and Clear.
//
// Editing opens a sheet with the ten labels as a wrapping grid of chips and the intensity (Light,
// Medium, Strong). Each pick is one `ApplyCueEdits` with a manual emotion (confidence 1, source
// manual); Clear is one `ApplyCueEdits` that clears it. The edit carries the cue's current
// `cueContentHash`, so it always applies to what the user sees.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show ApplyCueEdits, CueEdit, cueContentHash;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/rich_text_strings.dart';
import '../../../app/strings/transcript_strings.dart';
import '../../editor_scope.dart';
import '../../inspector/inspector_rows.dart' show InspectorChoiceRow;
import 'cue_override_rows.dart' show CueSectionKeys, cueLabelStyle, cueValueStyle;

/// The keys of the emotion surfaces (tests).
abstract final class EmotionChipKeys {
  /// The chip.
  static const ValueKey<String> chip = ValueKey<String>('emotion.chip');

  /// Clear.
  static const ValueKey<String> clear = ValueKey<String>('emotion.clear');

  /// The editor sheet.
  static const ValueKey<String> sheet = ValueKey<String>('emotion.sheet');

  /// The chip of [label] in the sheet.
  static ValueKey<String> label(EmotionLabel label) => ValueKey<String>('emotion.label.${label.name}');

  /// The intensity row.
  static const ValueKey<String> intensity = ValueKey<String>('emotion.intensity');
}

/// The command that sets [emotion] on [cue] of [track] (null clears it), or null when nothing
/// changes.
ApplyCueEdits? emotionEdit(TrackId track, SubtitleCue cue, CueEmotion? emotion) {
  if (emotion == cue.emotion) return null;
  return ApplyCueEdits(track, [
    CueEdit(cue.id, baseHash: cueContentHash(cue), emotion: emotion == null ? const Opt.off() : Opt.value(emotion)),
  ]);
}

/// A manual emotion of [label] with [intensity].
CueEmotion manualEmotion(EmotionLabel label, int intensity) =>
    CueEmotion(label: label, intensity: intensity.clamp(minEmotionIntensity, maxEmotionIntensity), confidence: 1, source: EmotionSource.manual);

/// The emotion row of [cue] on [track].
class EmotionChip extends ConsumerWidget {
  /// Creates the row.
  const EmotionChip({super.key, required this.track, required this.cue, required this.ready});

  /// The lane.
  final Track track;

  /// The cue.
  final SubtitleCue cue;

  /// Whether the row edits.
  final bool ready;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = EditorScope.idOf(context);
    final e = cue.emotion;
    final label = e == null ? RichTextStrings.noEmotion : TranscriptStrings.emotion(e.label, e.intensity);
    return Padding(
      key: CueSectionKeys.row('emotion'),
      padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(RichTextStrings.emotion, maxLines: 1, overflow: TextOverflow.ellipsis, style: cueLabelStyle),
          const SizedBox(height: DanaviewSpacing.xs),
          Row(
            children: [
              Flexible(
                child: DanaviewChoiceChip(
                  key: EmotionChipKeys.chip,
                  label: label,
                  icon: DanaviewIcons.emoji,
                  selected: false,
                  enabled: ready,
                  onTap: () => showEmotionEditor(context, projectId: id, track: track.id, cue: cue.id),
                ),
              ),
              if (e != null) ...[
                const SizedBox(width: DanaviewSpacing.xs),
                DanaviewIconButton(
                  key: EmotionChipKeys.clear,
                  icon: DanaviewIcons.close,
                  size: 40,
                  iconSize: 18,
                  tooltip: RichTextStrings.clearEmotion,
                  semanticLabel: RichTextStrings.clearEmotion,
                  onPressed: ready
                      ? () {
                          final command = emotionEdit(track.id, cue, null);
                          if (command != null) ref.read(editorControllerProvider(id).notifier).apply(command);
                        }
                      : null,
                ),
              ],
            ],
          ),
          if (e != null)
            Padding(
              padding: const EdgeInsets.only(top: DanaviewSpacing.xxs),
              child: Text(RichTextStrings.source(e.source), maxLines: 1, overflow: TextOverflow.ellipsis, style: cueValueStyle),
            ),
        ],
      ),
    );
  }
}

/// Opens the emotion editor of [cue].
Future<void> showEmotionEditor(BuildContext context, {required ProjectId projectId, required TrackId track, required ItemId cue}) =>
    showDanaviewSheet<void>(
      context,
      title: RichTextStrings.editEmotion,
      builder: (_) => EditorScope(projectId: projectId, child: EmotionEditorSheet(track: track, cue: cue)),
    );

/// The content of [showEmotionEditor]: labels as a wrapping grid and the intensity.
class EmotionEditorSheet extends ConsumerWidget {
  /// Creates the content.
  const EmotionEditorSheet({super.key, required this.track, required this.cue});

  /// The lane.
  final TrackId track;

  /// The cue.
  final ItemId cue;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = EditorScope.idOf(context);
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final current = project?.index.locate(cue)?.item;
    if (current is! SubtitleCue) return const SizedBox.shrink();
    final e = current.emotion;
    final intensity = e?.intensity ?? 1;
    void set(CueEmotion? emotion) {
      final command = emotionEdit(track, current, emotion);
      if (command != null) ref.read(editorControllerProvider(id).notifier).apply(command);
    }

    return SingleChildScrollView(
      key: EmotionChipKeys.sheet,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: DanaviewSpacing.xs,
            runSpacing: DanaviewSpacing.xs,
            children: [
              for (final label in EmotionLabel.values)
                DanaviewChoiceChip(
                  key: EmotionChipKeys.label(label),
                  label: TranscriptStrings.emotion(label, 1),
                  selected: e?.label == label,
                  onTap: () => set(manualEmotion(label, intensity)),
                ),
            ],
          ),
          InspectorChoiceRow<int>(
            key: EmotionChipKeys.intensity,
            label: RichTextStrings.intensity,
            value: intensity,
            enabled: e != null,
            options: [
              for (var i = minEmotionIntensity; i <= maxEmotionIntensity; i++) DanaviewOption<int>(value: i, label: RichTextStrings.intensityLabel(i)),
            ],
            onChanged: (i) {
              if (e != null && i != e.intensity) set(manualEmotion(e.label, i));
            },
          ),
          if (e != null) ...[
            Text(RichTextStrings.source(e.source), maxLines: 1, overflow: TextOverflow.ellipsis, style: cueValueStyle),
            const SizedBox(height: DanaviewSpacing.sm),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: DanaviewButton.secondary(
                label: RichTextStrings.clearEmotion,
                icon: DanaviewIcons.close,
                size: DanaviewButtonSize.sm,
                onPressed: () => set(null),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
