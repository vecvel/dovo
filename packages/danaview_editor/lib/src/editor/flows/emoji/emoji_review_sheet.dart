// OWNER: AIS-20
//
// "Review emojis" (AI_STUDIO_PLAN §4.3 U15, D-55): a stepper sheet over every emoji of a subtitle
// lane, caption by caption, in time order.
//
// * Each step shows "Emoji 3 of 31", the caption's timestamp and its text with the emoji marked
//   (a tinted chip; never colour alone: the emoji is also announced), plus an "Added by AI" badge
//   for marked ones. The preview seeks exactly to the caption's start (the player stays paused).
// * Remove this emoji applies one `SetCueText` with the emoji gone and the spacing collapsed
//   (core `stripEmojis` on that one grapheme; spans, marks and words follow the edit). When the
//   emoji was the caption's only content the caption is deleted instead, by `RemoveEmojis` on that
//   caption (invariant I8: no empty captions), said in a status line under the step (a toast
//   would cover the sheet's buttons) and announced. Either is one undoable entry. The step stays,
//   now showing the next emoji.
// * Keep and Next move on; Previous goes back. After the last emoji: "You've reviewed every
//   emoji on this track." with Start over and Done.
// * The steps are recomputed from the live project, so undo, redo and edits elsewhere are seen.
// * Empty: "No emojis on this track." A locked track or a read-only project disables Remove.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show graphemes, stripEmojis;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show EditCommand, RemoveEmojis, SetCueText;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/karaoke_strings.dart';
import '../../contracts/content_text.dart';
import '../../panels/transcript/transcript_row.dart' show transcriptTimestamp;
import '../../state/edit_transaction.dart' show EditApplied;
import '../../timeline/timeline_semantics.dart' show editorAnnounce;
import 'remove_emojis_sheet.dart' show emojiGraphemesOf;

/// One emoji of a lane: grapheme [grapheme] of [cue].
@immutable
final class EmojiOccurrence {
  /// Creates an occurrence.
  const EmojiOccurrence(this.cue, this.grapheme, {required this.aiAdded});

  /// The caption.
  final SubtitleCue cue;

  /// The emoji's grapheme index in the caption text.
  final int grapheme;

  /// Whether AI added it (`emojiMarks`).
  final bool aiAdded;

  @override
  bool operator ==(Object other) => other is EmojiOccurrence && other.cue.id == cue.id && other.grapheme == grapheme && other.aiAdded == aiAdded;

  @override
  int get hashCode => Object.hash(cue.id, grapheme, aiAdded);

  @override
  String toString() => 'EmojiOccurrence(${cue.id} @$grapheme${aiAdded ? ' ai' : ''})';
}

/// The emojis of [lane] in time order, then text order (the graphemes `RemoveEmojis` removes).
List<EmojiOccurrence> emojiOccurrencesOf(Track lane) {
  final cues = lane.items.whereType<SubtitleCue>().toList()..sort((a, b) => a.start.compareTo(b.start));
  return [
    for (final c in cues)
      if (emojiGraphemesOf(c, onlyAi: false) case final all when all.isNotEmpty)
        for (final g in all) EmojiOccurrence(c, g, aiAdded: c.emojiMarks.any((r) => r.contains(g))),
  ];
}

/// The command removing grapheme [grapheme] of [cue] on lane [lane]: `SetCueText` with the
/// spacing collapsed, or `RemoveEmojis` on the caption when nothing else is left (I8).
EditCommand removeEmojiCommand(TrackId lane, SubtitleCue cue, int grapheme) {
  final part = stripEmojis(
    cue.text,
    cue.spans,
    [GraphemeRange(grapheme, grapheme + 1)],
    onlyAiMarked: true,
    words: cue.words,
    duration: cue.duration,
  );
  if (part.text.trim().isEmpty) return RemoveEmojis(lane, cues: {cue.id});
  return SetCueText(cue.id, part.text);
}

/// Keys of the review sheet.
abstract final class EmojiReviewKeys {
  /// The sheet body.
  static const ValueKey<String> sheet = ValueKey<String>('emojiReview.sheet');

  /// "Emoji 3 of 31".
  static const ValueKey<String> position = ValueKey<String>('emojiReview.position');

  /// The caption card.
  static const ValueKey<String> caption = ValueKey<String>('emojiReview.caption');

  /// The status line (a caption was deleted).
  static const ValueKey<String> status = ValueKey<String>('emojiReview.status');

  /// The AI badge.
  static const ValueKey<String> ai = ValueKey<String>('emojiReview.ai');

  /// Previous.
  static const ValueKey<String> previous = ValueKey<String>('emojiReview.previous');

  /// Next.
  static const ValueKey<String> next = ValueKey<String>('emojiReview.next');

  /// Keep.
  static const ValueKey<String> keep = ValueKey<String>('emojiReview.keep');

  /// Remove this emoji.
  static const ValueKey<String> remove = ValueKey<String>('emojiReview.remove');

  /// The finished state.
  static const ValueKey<String> reviewed = ValueKey<String>('emojiReview.reviewed');

  /// Start over.
  static const ValueKey<String> startOver = ValueKey<String>('emojiReview.startOver');

  /// The empty state.
  static const ValueKey<String> empty = ValueKey<String>('emojiReview.empty');

  /// Done.
  static const ValueKey<String> done = ValueKey<String>('emojiReview.done');
}

/// Shows the review sheet for lane [track] of [projectId].
Future<void> showEmojiReviewSheet(BuildContext context, {required ProjectId projectId, required TrackId track}) =>
    showDanaviewSheet<void>(
      context,
      title: EmojiStrings.reviewTitle,
      // Leaves the preview above the sheet in view while it seeks.
      maxHeightFactor: 0.6,
      builder: (_) => EmojiReviewSheet(projectId: projectId, track: track),
    );

TextStyle get _captionStyle => DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

TextStyle get _positionStyle => DanaviewTextStyles.body.copyWith(
      fontFamily: DanaviewFonts.family,
      color: DanaviewColors.textPrimary,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

TextStyle get _cueStyle => DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary, height: 1.4);

/// The review stepper's body (see the file comment).
class EmojiReviewSheet extends ConsumerStatefulWidget {
  /// Creates the body.
  const EmojiReviewSheet({super.key = EmojiReviewKeys.sheet, required this.projectId, required this.track});

  /// The project.
  final ProjectId projectId;

  /// The subtitle lane.
  final TrackId track;

  @override
  ConsumerState<EmojiReviewSheet> createState() => EmojiReviewSheetState();
}

/// State of [EmojiReviewSheet] (public for tests: the step).
class EmojiReviewSheetState extends ConsumerState<EmojiReviewSheet> {
  int _index = 0;
  bool _seen = false;
  String? _status;
  ItemId? _seekedCue;

  /// The current step (0-based; the step count when every emoji was reviewed).
  int get index => _index;

  Track? _lane() {
    final project = ref.read(editorControllerProvider(widget.projectId)).project;
    final at = project?.index.trackIndexOf(widget.track);
    return at == null ? null : project!.tracks[at];
  }

  /// Seeks the preview to the caption of the current step (once per caption).
  void _seekToCurrent() {
    final lane = _lane();
    if (lane == null) return;
    final occ = emojiOccurrencesOf(lane);
    if (_index >= occ.length) return;
    final cue = occ[_index].cue;
    if (cue.id == _seekedCue) return;
    _seekedCue = cue.id;
    final playhead = ref.read(playheadProvider(widget.projectId));
    unawaited(playhead.seekExact(cue.start));
  }

  void _go(int index) {
    setState(() {
      _index = math.max(0, index);
      _status = null;
    });
    _seekToCurrent();
  }

  void _remove(EmojiOccurrence o) {
    final command = removeEmojiCommand(widget.track, o.cue, o.grapheme);
    final result = ref.read(editorControllerProvider(widget.projectId).notifier).apply(command);
    if (result is! EditApplied || !mounted) return;
    final deleted = command is RemoveEmojis;
    if (deleted) {
      editorAnnounce(context, EmojiStrings.captionDeleted);
      _seekedCue = null;
    }
    // The step now shows the next emoji (the list lost the removed one).
    setState(() => _status = deleted ? EmojiStrings.captionDeleted : null);
    _seekToCurrent();
  }

  void _close() {
    if (mounted) Navigator.of(context).maybePop();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _seekToCurrent();
    });
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.projectId;
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final isReady = ref.watch(editorControllerProvider(id).select((s) => s.isReady));
    final controller = ref.read(editorControllerProvider(id).notifier);
    final at = project?.index.trackIndexOf(widget.track);
    final lane = at == null ? null : project!.tracks[at];
    final occ = lane == null ? const <EmojiOccurrence>[] : emojiOccurrencesOf(lane);
    if (occ.isNotEmpty) _seen = true;
    if (occ.isEmpty && !_seen) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const DanaviewEmptyState(key: EmojiReviewKeys.empty, icon: DanaviewIcons.emoji, title: EmojiStrings.none),
          DanaviewButtonBar(fill: false, children: [DanaviewButton.secondary(key: EmojiReviewKeys.done, label: EmojiStrings.done, onPressed: _close)]),
        ],
      );
    }
    if (_index >= occ.length) {
      return Semantics(
        container: true,
        liveRegion: true,
        child: Column(
          key: EmojiReviewKeys.reviewed,
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DanaviewEmptyState(icon: DanaviewIcons.checkCircle, title: occ.isEmpty ? EmojiStrings.none : EmojiStrings.reviewed),
            DanaviewButtonBar(
              children: [
                if (occ.isNotEmpty)
                  DanaviewButton.secondary(key: EmojiReviewKeys.startOver, label: EmojiStrings.startOver, onPressed: () {
                    _seekedCue = null;
                    _go(0);
                  }),
                DanaviewButton.primary(key: EmojiReviewKeys.done, label: EmojiStrings.done, onPressed: _close),
              ],
            ),
          ],
        ),
      );
    }
    final o = occ[_index];
    final ready = isReady && controller.canEdit && !controller.readOnly && !(lane?.locked ?? true);
    final timestamp = transcriptTimestamp(o.cue.start, project!.settings.frameRate);
    final chars = graphemes(o.cue.text);
    final g = math.min(math.max(0, o.grapheme), math.max(0, chars.length - 1));
    final before = chars.take(g).join();
    final emoji = chars.isEmpty ? '' : chars[g];
    final after = chars.skip(g + 1).join();
    return Semantics(
      container: true,
      label: EmojiStrings.reviewTitle,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              DanaviewIconButton(
                key: EmojiReviewKeys.previous,
                icon: DanaviewIcons.chevronLeft,
                size: 44,
                tooltip: EmojiStrings.previous,
                semanticLabel: EmojiStrings.previous,
                onPressed: _index > 0 ? () => _go(_index - 1) : null,
              ),
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    EmojiStrings.position(_index + 1, occ.length),
                    key: EmojiReviewKeys.position,
                    textAlign: TextAlign.center,
                    style: _positionStyle,
                  ),
                ),
              ),
              DanaviewIconButton(
                key: EmojiReviewKeys.next,
                icon: DanaviewIcons.chevronRight,
                size: 44,
                tooltip: EmojiStrings.next,
                semanticLabel: EmojiStrings.next,
                onPressed: () => _go(_index + 1),
              ),
            ],
          ),
          const SizedBox(height: DanaviewSpacing.sm),
          Semantics(
            key: EmojiReviewKeys.caption,
            container: true,
            label: EmojiStrings.reviewLabel(timestamp, _index + 1, occ.length),
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: DanaviewColors.surfaceElevated,
                shape: DanaviewDepth.shape(DanaviewRadius.controlAll),
              ),
              child: Padding(
                padding: const EdgeInsets.all(DanaviewSpacing.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: DanaviewSpacing.sm,
                      runSpacing: DanaviewSpacing.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(timestamp, style: _captionStyle.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
                        if (o.aiAdded)
                          const DanaviewBadge(EmojiStrings.addedByAi, key: EmojiReviewKeys.ai, icon: DanaviewIcons.ai, color: DanaviewColors.textSecondary),
                      ],
                    ),
                    const SizedBox(height: DanaviewSpacing.xs),
                    EditorContentTextRegion(
                      child: Text.rich(
                        TextSpan(
                          style: _cueStyle,
                          children: [
                            TextSpan(text: before),
                            TextSpan(
                              text: emoji,
                              style: _cueStyle.copyWith(
                                fontSize: (_cueStyle.fontSize ?? 15) * 1.3,
                                backgroundColor: DanaviewColors.primary.withValues(alpha: 0.35),
                              ),
                            ),
                            TextSpan(text: after),
                          ],
                        ),
                        maxLines: 6,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_status case final status?) ...[
            const SizedBox(height: DanaviewSpacing.xs),
            Text(status, key: EmojiReviewKeys.status, style: _captionStyle),
          ],
          const SizedBox(height: DanaviewSpacing.md),
          DanaviewButtonBar(
            children: [
              DanaviewButton.secondary(key: EmojiReviewKeys.keep, label: EmojiStrings.keep, onPressed: () => _go(_index + 1)),
              DanaviewButton.destructive(
                key: EmojiReviewKeys.remove,
                label: EmojiStrings.removeThis,
                icon: DanaviewIcons.backspace,
                onPressed: ready ? () => _remove(o) : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
