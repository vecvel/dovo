// OWNER: AIS-20
//
// "Remove all emojis…" (AI_STUDIO_PLAN §4.3 U15, D-55): a sheet that confirms with counts.
//
// * Counts come from core `emojiRangesOf` and the cues' `emojiMarks`, exactly as `RemoveEmojis`
//   counts them: "Only emojis added by AI (24)" (marked graphemes) or "All emojis (31)" (every
//   emoji grapheme plus the marked ones). AI-only is preselected when the track has AI emojis.
// * A note says how many captions hold only emojis and will be deleted (invariant I8), predicted
//   with core `stripEmojis` for the chosen option.
// * Remove applies one `RemoveEmojis` (one history entry; undo restores the exact snapshot) and
//   shows "Removed 31 emojis · 2 empty captions deleted" with Undo.
// * With [RemoveEmojisSheet.cues] the sheet works on those captions only (the `removeEmojis`
//   action with captions of the lane selected); otherwise on the whole lane.
// * Empty: "No emojis on this track." A locked track or a read-only project disables Remove.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show stripEmojis;
import 'package:danaview_editor_core/formats.dart' show emojiRangesOf;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show AiCueNoticeCodes, RemoveEmojis;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/karaoke_strings.dart';
import '../../state/edit_transaction.dart' show EditApplied;

/// The emoji graphemes of [cue] that `RemoveEmojis` removes: the marked (AI-added) ones when
/// [onlyAi], else those plus every emoji grapheme (`emojiRangesOf`). Sorted.
List<int> emojiGraphemesOf(SubtitleCue cue, {required bool onlyAi}) {
  final at = <int>{
    for (final r in cue.emojiMarks)
      for (var g = r.start; g < r.end; g++) g,
  };
  if (!onlyAi) {
    for (final r in emojiRangesOf(cue.text)) {
      at.add(r.start);
    }
  }
  return at.toList()..sort();
}

/// Whether removing the emojis of [cue] ([onlyAi] as `RemoveEmojis`) leaves it without text.
bool emptiedByRemoval(SubtitleCue cue, {required bool onlyAi}) {
  if (emojiGraphemesOf(cue, onlyAi: onlyAi).isEmpty) return false;
  final part = stripEmojis(cue.text, cue.spans, cue.emojiMarks, onlyAiMarked: onlyAi, words: cue.words, duration: cue.duration);
  return part.text.trim().isEmpty;
}

/// Emoji counts of a lane (or some of its captions) for the remove sheet.
@immutable
final class EmojiCounts {
  /// Creates counts.
  const EmojiCounts({required this.all, required this.aiAdded, required this.emptiedByAll, required this.emptiedByAi});

  /// No emoji.
  static const EmojiCounts zero = EmojiCounts(all: 0, aiAdded: 0, emptiedByAll: 0, emptiedByAi: 0);

  /// The counts of [lane]'s captions, or of [cues] among them.
  factory EmojiCounts.of(Track lane, {Set<ItemId>? cues}) {
    var all = 0, ai = 0, emptiedAll = 0, emptiedAi = 0;
    for (final c in lane.items.whereType<SubtitleCue>()) {
      if (cues != null && !cues.contains(c.id)) continue;
      final a = emojiGraphemesOf(c, onlyAi: false).length;
      if (a == 0) continue;
      all += a;
      final m = emojiGraphemesOf(c, onlyAi: true).length;
      ai += m;
      if (emptiedByRemoval(c, onlyAi: false)) emptiedAll++;
      if (m > 0 && emptiedByRemoval(c, onlyAi: true)) emptiedAi++;
    }
    return EmojiCounts(all: all, aiAdded: ai, emptiedByAll: emptiedAll, emptiedByAi: emptiedAi);
  }

  /// Every emoji.
  final int all;

  /// Emojis added by AI (`emojiMarks`).
  final int aiAdded;

  /// Captions left empty (and deleted) by removing every emoji.
  final int emptiedByAll;

  /// Captions left empty (and deleted) by removing the AI emojis.
  final int emptiedByAi;

  /// Whether there is nothing to remove.
  bool get isEmpty => all == 0;

  /// The emojis removed with [onlyAi].
  int removing({required bool onlyAi}) => onlyAi ? aiAdded : all;

  /// The captions deleted with [onlyAi].
  int emptied({required bool onlyAi}) => onlyAi ? emptiedByAi : emptiedByAll;

  @override
  bool operator ==(Object other) =>
      other is EmojiCounts && other.all == all && other.aiAdded == aiAdded && other.emptiedByAll == emptiedByAll && other.emptiedByAi == emptiedByAi;

  @override
  int get hashCode => Object.hash(all, aiAdded, emptiedByAll, emptiedByAi);

  @override
  String toString() => 'EmojiCounts(all $all, ai $aiAdded, emptied $emptiedByAll/$emptiedByAi)';
}

/// Keys of the remove sheet.
abstract final class RemoveEmojisKeys {
  /// The sheet body.
  static const ValueKey<String> sheet = ValueKey<String>('removeEmojis.sheet');

  /// The AI-only choice.
  static const ValueKey<String> onlyAi = ValueKey<String>('removeEmojis.onlyAi');

  /// The all choice.
  static const ValueKey<String> all = ValueKey<String>('removeEmojis.all');

  /// The empty-caption note.
  static const ValueKey<String> emptied = ValueKey<String>('removeEmojis.emptied');

  /// The empty state.
  static const ValueKey<String> empty = ValueKey<String>('removeEmojis.empty');

  /// The locked notice.
  static const ValueKey<String> locked = ValueKey<String>('removeEmojis.locked');

  /// Cancel / Done.
  static const ValueKey<String> cancel = ValueKey<String>('removeEmojis.cancel');

  /// Remove.
  static const ValueKey<String> remove = ValueKey<String>('removeEmojis.remove');
}

/// Shows the remove sheet for lane [track] of [projectId] (only [cues] of it when given).
Future<void> showRemoveEmojisSheet(BuildContext context, {required ProjectId projectId, required TrackId track, Set<ItemId>? cues}) =>
    showDanaviewSheet<void>(
      context,
      title: EmojiStrings.removeTitle,
      builder: (_) => RemoveEmojisSheet(projectId: projectId, track: track, cues: cues),
    );

TextStyle get _bodyStyle => DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary);

TextStyle get _captionStyle => DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

/// The remove sheet's body (see the file comment).
class RemoveEmojisSheet extends ConsumerStatefulWidget {
  /// Creates the body.
  const RemoveEmojisSheet({super.key = RemoveEmojisKeys.sheet, required this.projectId, required this.track, this.cues});

  /// The project.
  final ProjectId projectId;

  /// The subtitle lane.
  final TrackId track;

  /// Only these captions of the lane, or null for all of them.
  final Set<ItemId>? cues;

  @override
  ConsumerState<RemoveEmojisSheet> createState() => _RemoveEmojisSheetState();
}

class _RemoveEmojisSheetState extends ConsumerState<RemoveEmojisSheet> {
  bool? _onlyAi;

  void _close() {
    if (mounted) Navigator.of(context).maybePop();
  }

  void _remove(bool onlyAi) {
    final editor = ref.read(editorControllerProvider(widget.projectId).notifier);
    final result = editor.apply(RemoveEmojis(widget.track, cues: widget.cues, onlyAiAdded: onlyAi));
    if (result is! EditApplied) return;
    var removed = 0, deleted = 0;
    for (final n in result.notices) {
      if (n.code == AiCueNoticeCodes.emojisRemoved) removed = n.count;
      if (n.code == AiCueNoticeCodes.emptyCuesDeleted) deleted = n.count;
    }
    DanaviewToast.show(
      context,
      EmojiStrings.removed(removed, deleted),
      kind: DanaviewToastKind.success,
      icon: DanaviewIcons.emoji,
      actionLabel: EmojiStrings.undo,
      onAction: () => unawaited(Future<void>.sync(editor.undo)),
    );
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.projectId;
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final isReady = ref.watch(editorControllerProvider(id).select((s) => s.isReady));
    final controller = ref.read(editorControllerProvider(id).notifier);
    final at = project?.index.trackIndexOf(widget.track);
    final lane = at == null ? null : project!.tracks[at];
    final counts = lane == null ? EmojiCounts.zero : EmojiCounts.of(lane, cues: widget.cues);
    if (counts.isEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const DanaviewEmptyState(key: RemoveEmojisKeys.empty, icon: DanaviewIcons.emoji, title: EmojiStrings.none),
          DanaviewButtonBar(
            fill: false,
            children: [DanaviewButton.secondary(key: RemoveEmojisKeys.cancel, label: EmojiStrings.done, onPressed: _close)],
          ),
        ],
      );
    }
    final ready = isReady && controller.canEdit && !controller.readOnly && !(lane?.locked ?? true);
    final onlyAi = (_onlyAi ?? counts.aiAdded > 0) && counts.aiAdded > 0;
    final n = counts.removing(onlyAi: onlyAi);
    final emptied = counts.emptied(onlyAi: onlyAi);
    return Semantics(
      container: true,
      label: EmojiStrings.removeTitle,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (lane?.locked ?? false) ...[
            Text(EmojiStrings.locked, key: RemoveEmojisKeys.locked, style: _captionStyle),
            const SizedBox(height: DanaviewSpacing.sm),
          ],
          Semantics(header: true, child: Text(EmojiStrings.whichEmojis, style: _captionStyle)),
          const SizedBox(height: DanaviewSpacing.xs),
          _ChoiceTile(
            key: RemoveEmojisKeys.onlyAi,
            icon: DanaviewIcons.ai,
            title: EmojiStrings.onlyAi(counts.aiAdded),
            subtitle: counts.aiAdded == 0 ? EmojiStrings.noAiEmojis : null,
            selected: onlyAi,
            onTap: counts.aiAdded > 0 ? () => setState(() => _onlyAi = true) : null,
          ),
          const SizedBox(height: DanaviewSpacing.xs),
          _ChoiceTile(
            key: RemoveEmojisKeys.all,
            icon: DanaviewIcons.emoji,
            title: EmojiStrings.all(counts.all),
            subtitle: EmojiStrings.allHint,
            selected: !onlyAi,
            onTap: () => setState(() => _onlyAi = false),
          ),
          const SizedBox(height: DanaviewSpacing.sm),
          if (emptied > 0) ...[
            Semantics(
              liveRegion: true,
              child: Row(
                key: RemoveEmojisKeys.emptied,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: DanaviewIcon(DanaviewIcons.info, size: 18, color: DanaviewColors.textSecondary),
                  ),
                  const SizedBox(width: DanaviewSpacing.xs),
                  Expanded(child: Text(EmojiStrings.emptiedNote(emptied), style: _bodyStyle)),
                ],
              ),
            ),
            const SizedBox(height: DanaviewSpacing.xs),
          ],
          Text(EmojiStrings.undoHint, style: _captionStyle),
          const SizedBox(height: DanaviewSpacing.md),
          DanaviewButtonBar(
            children: [
              DanaviewButton.secondary(key: RemoveEmojisKeys.cancel, label: EmojiStrings.cancel, onPressed: _close),
              DanaviewButton.destructive(
                key: RemoveEmojisKeys.remove,
                label: EmojiStrings.removeCount(n),
                onPressed: ready ? () => _remove(onlyAi) : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A selectable option row (the sheet's two choices).
class _ChoiceTile extends StatelessWidget {
  const _ChoiceTile({super.key, required this.icon, required this.title, required this.selected, required this.onTap, this.subtitle});

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        // Narrow sheets give the words the icon's room.
        builder: (context, box) => DanaviewSurface(
          color: DanaviewColors.surface,
          child: DanaviewListTile(
            leading: box.maxWidth < 320
                ? null
                : DanaviewIconTile(icon, size: 36, color: selected ? DanaviewColors.primaryLight : DanaviewColors.textSecondary),
            title: title,
            titleMaxLines: 4,
            subtitle: subtitle,
            subtitleMaxLines: 3,
            selected: selected,
            toggled: selected,
            enabled: onTap != null,
            onTap: onTap,
            trailing: selected ? const DanaviewIcon(DanaviewIcons.check, size: 20, color: DanaviewColors.primaryLight) : null,
          ),
        ),
      );
}
