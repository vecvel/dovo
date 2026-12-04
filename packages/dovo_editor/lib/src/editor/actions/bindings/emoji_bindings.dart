// OWNER: AIS-20
//
// The karaoke and emoji actions (merged by wiring/action_bindings.dart, AI_STUDIO_PLAN §4.4):
//
// * `karaokeSettings` opens the Karaoke sheet (U14) for the caption target lane (UX-31's rule:
//   the selected subtitle lane, else the lane of the selected cue, else the topmost subtitle lane).
// * `removeEmojis` opens "Remove emojis" (U15) for that lane; with captions of the lane selected it
//   works on those captions only (the track menu selects the lane first, so it is track-wide).
// * `reviewEmojis` opens the review stepper (U15) for that lane.
// * Rich subtitles ride `DOVO_AUTO_CAPTIONS` until slice S5 ships (BUILD_PLAN §1A), so the
//   actions are hidden with it off and the editor looks exactly like 1.1. They are enabled once the
//   project is open and has a subtitle lane; a read-only project or a locked lane opens the sheets
//   with editing disabled. None of them sends anything anywhere (not AI-flagged, D-65).

import 'package:dovo_editor_core/model.dart' show SubtitleCue;
import 'package:dovo_render/plan.dart' show ItemId, TrackId;

import '../../../app/editor_availability.dart' show EditorFlags;
import '../../../app/editor_providers.dart';
import '../../../app/strings/karaoke_strings.dart';
import '../../contracts/contracts.dart';
import '../../flows/emoji/emoji_review_sheet.dart';
import '../../flows/emoji/remove_emojis_sheet.dart';
import '../../panels/subtitles/karaoke_section.dart';
import 'caption_bindings.dart' show captionTargetIn;

bool _visible(EditorActionContext ctx) => EditorFlags.autoCaptionsEnabled;

TrackId? _target(EditorActionContext ctx) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final project = state.project;
  return project == null ? null : captionTargetIn(project, state.selection);
}

bool _ready(EditorActionContext ctx) => _target(ctx) != null;

String? _why(EditorActionContext ctx) =>
    ctx.read(editorControllerProvider(ctx.projectId)).project == null ? KaraokeStrings.notReady : KaraokeStrings.noTrack;

Future<void> _karaoke(EditorActionContext ctx) async {
  final track = _target(ctx);
  if (track == null) return;
  await showKaraokeSheet(ctx.context, projectId: ctx.projectId, track: track);
}

/// The selected captions of lane [track], or null when none is selected (the whole lane).
Set<ItemId>? _selectedCues(EditorActionContext ctx, TrackId track) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final index = state.project?.index;
  if (index == null) return null;
  final cues = <ItemId>{
    for (final id in state.selection.items)
      if (index.locate(id) case final loc? when loc.track.id == track && loc.item is SubtitleCue) id,
  };
  return cues.isEmpty ? null : cues;
}

Future<void> _remove(EditorActionContext ctx) async {
  final track = _target(ctx);
  if (track == null) return;
  await showRemoveEmojisSheet(ctx.context, projectId: ctx.projectId, track: track, cues: _selectedCues(ctx, track));
}

Future<void> _review(EditorActionContext ctx) async {
  final track = _target(ctx);
  if (track == null) return;
  await showEmojiReviewSheet(ctx.context, projectId: ctx.projectId, track: track);
}

/// The actions bound by AIS-20 (AI_STUDIO_PLAN §4.4). The same instances on every read.
List<EditorActionBinding> get emojiBindings => _emojiBindings;

const List<EditorActionBinding> _emojiBindings = <EditorActionBinding>[
  EditorActionBinding(
    id: EditorActionId.karaokeSettings,
    handler: _karaoke,
    isVisible: _visible,
    isEnabled: _ready,
    disabledReason: _why,
  ),
  EditorActionBinding(
    id: EditorActionId.removeEmojis,
    handler: _remove,
    isVisible: _visible,
    isEnabled: _ready,
    disabledReason: _why,
  ),
  EditorActionBinding(
    id: EditorActionId.reviewEmojis,
    handler: _review,
    isVisible: _visible,
    isEnabled: _ready,
    disabledReason: _why,
  ),
];
