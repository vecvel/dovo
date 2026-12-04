// OWNER: AIS-18
//
// The rich text and cue actions (merged by wiring/action_bindings.dart, AI_STUDIO_PLAN §4.4):
//
// * `cueStyleBold`, `cueStyleItalic`, `cueStyleUnderline`: flip the style of the selected
//   captions (whole cues; the same command the toolbar sends, one history entry). ⌘B / ⌘I / ⌘U
//   belong to the rich cue editor itself (style_toolbar.dart), so the registry has no combo.
// * `cueStyleClear`: clears every style of the selected captions (override and word spans).
// * `cuePlacement`: opens the captions panel's cue section for the selected caption.
// * `speakers`: opens the speaker table editor of the caption target lane (UX-31's rule).
// Rich subtitles ride `DOVO_AUTO_CAPTIONS` until slice S5 ships (BUILD_PLAN §1A): with it off
// every action is hidden and the editor looks exactly like 1.1.

import 'package:dovo_editor_core/eval.dart' show CueStyleField;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show EditCommand;
import 'package:dovo_render/plan.dart';

import '../../../app/editor_availability.dart' show EditorFlags;
import '../../../app/editor_providers.dart';
import '../../../app/strings/rich_text_strings.dart';
import '../../contracts/contracts.dart';
import '../../panels/cue/speaker_editor.dart' show showSpeakerEditor;
import '../../panels/transcript/style_toolbar.dart' show CueStyleEdits, CueStyleSummary;
import 'caption_bindings.dart' show captionTargetIn;

bool _visible(EditorActionContext ctx) => EditorFlags.autoCaptionsEnabled;

bool _canEdit(EditorActionContext ctx) =>
    ctx.read(editorControllerProvider(ctx.projectId).notifier).canEdit && ctx.read(editorControllerProvider(ctx.projectId)).project != null;

/// The selected captions (primary first) and the lane of the first, all on unlocked lanes; empty
/// when a selected caption's lane is locked.
({List<SubtitleCue> cues, Track? lane}) selectedCaptions(EditorActionContext ctx) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final project = state.project;
  if (project == null) return (cues: const [], lane: null);
  final selection = state.selection;
  final seen = <ItemId>{};
  final cues = <SubtitleCue>[];
  Track? lane;
  for (final id in [selection.primary, ...selection.items]) {
    if (id == null || !seen.add(id)) continue;
    final loc = project.index.locate(id);
    final item = loc?.item;
    if (loc == null || item is! SubtitleCue) continue;
    if (loc.track.locked) return (cues: const [], lane: null);
    lane ??= loc.track;
    cues.add(item);
  }
  return (cues: cues, lane: lane);
}

bool _hasCaptions(EditorActionContext ctx) => _canEdit(ctx) && selectedCaptions(ctx).cues.isNotEmpty;

String? _whyCaptions(EditorActionContext ctx) => _canEdit(ctx) ? RichTextStrings.selectCaption : RichTextStrings.notEditable;

void _apply(EditorActionContext ctx, EditCommand? command) {
  if (command == null) return;
  ctx.read(editorControllerProvider(ctx.projectId).notifier).apply(command);
}

EditorActionHandler _toggle(CueStyleField field) => (ctx) {
      final (:cues, :lane) = selectedCaptions(ctx);
      if (cues.isEmpty || lane == null) return;
      final style = (lane.subtitle ?? const SubtitleTrackData()).style;
      _apply(ctx, CueStyleEdits(cues, null).toggle(field, CueStyleSummary.of(style, cues, null)));
    };

void _clear(EditorActionContext ctx) {
  final cues = selectedCaptions(ctx).cues;
  if (cues.isNotEmpty) _apply(ctx, CueStyleEdits(cues, null).clear());
}

void _placement(EditorActionContext ctx) {
  final (:cues, :lane) = selectedCaptions(ctx);
  if (cues.isEmpty || lane == null) return;
  ctx.read(editorControllerProvider(ctx.projectId).notifier).openInspector(
        SubtitlesInspector(track: lane.id, cue: cues.first.id, section: SubtitlesPanelSection.cue),
      );
}

TrackId? _speakerLane(EditorActionContext ctx) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final project = state.project;
  return project == null ? null : captionTargetIn(project, state.selection);
}

bool _hasLane(EditorActionContext ctx) => _canEdit(ctx) && _speakerLane(ctx) != null;

String? _whyLane(EditorActionContext ctx) => _canEdit(ctx) ? RichTextStrings.noTrack : RichTextStrings.notEditable;

void _speakers(EditorActionContext ctx) {
  final track = _speakerLane(ctx);
  if (track == null) return;
  showSpeakerEditor(ctx.context, projectId: ctx.projectId, track: track);
}

/// The actions bound by AIS-18 (AI_STUDIO_PLAN §4.4). The same instances on every read.
List<EditorActionBinding> get richTextBindings => _richTextBindings;

final List<EditorActionBinding> _richTextBindings = List.unmodifiable(<EditorActionBinding>[
  EditorActionBinding(
      id: EditorActionId.cueStyleBold, handler: _toggle(CueStyleField.bold), isVisible: _visible, isEnabled: _hasCaptions, disabledReason: _whyCaptions),
  EditorActionBinding(
      id: EditorActionId.cueStyleItalic, handler: _toggle(CueStyleField.italic), isVisible: _visible, isEnabled: _hasCaptions, disabledReason: _whyCaptions),
  EditorActionBinding(
      id: EditorActionId.cueStyleUnderline,
      handler: _toggle(CueStyleField.underline),
      isVisible: _visible,
      isEnabled: _hasCaptions,
      disabledReason: _whyCaptions),
  const EditorActionBinding(
      id: EditorActionId.cueStyleClear, handler: _clear, isVisible: _visible, isEnabled: _hasCaptions, disabledReason: _whyCaptions),
  const EditorActionBinding(
      id: EditorActionId.cuePlacement, handler: _placement, isVisible: _visible, isEnabled: _hasCaptions, disabledReason: _whyCaptions),
  const EditorActionBinding(id: EditorActionId.speakers, handler: _speakers, isVisible: _visible, isEnabled: _hasLane, disabledReason: _whyLane),
]);
