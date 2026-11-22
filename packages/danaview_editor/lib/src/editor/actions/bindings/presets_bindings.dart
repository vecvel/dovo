// OWNER: AIS-26
//
// The subtitle style presets action (merged by wiring/action_bindings.dart, AI_STUDIO_PLAN §4.4):
//
// * `subtitlePresets`: opens the presets sheet (U17) of the caption target lane (UX-31's rule:
//   the selected subtitle lane, else the lane of a selected cue, else the topmost subtitle lane).
// Rich subtitles ride `DANAVIEW_AUTO_CAPTIONS` until slice S5 ships (BUILD_PLAN §1A): with it off
// the action is hidden and the editor looks exactly like 1.1.

import 'package:danaview_editor_core/model.dart' show TrackId;

import '../../../app/editor_availability.dart' show EditorFlags;
import '../../../app/editor_providers.dart';
import '../../../app/strings/presets_strings.dart';
import '../../contracts/action_binding.dart';
import '../../contracts/action_ids.dart';
import '../../panels/presets/presets_sheet.dart' show showPresetsSheet;
import 'caption_bindings.dart' show captionTargetIn;

bool _visible(EditorActionContext ctx) => EditorFlags.autoCaptionsEnabled;

bool _canEdit(EditorActionContext ctx) =>
    ctx.read(editorControllerProvider(ctx.projectId).notifier).canEdit && ctx.read(editorControllerProvider(ctx.projectId)).project != null;

TrackId? _lane(EditorActionContext ctx) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final project = state.project;
  return project == null ? null : captionTargetIn(project, state.selection);
}

bool _enabled(EditorActionContext ctx) => _canEdit(ctx) && _lane(ctx) != null;

String? _why(EditorActionContext ctx) => _canEdit(ctx) ? PresetsStrings.noTrack : PresetsStrings.notEditable;

Future<void> _open(EditorActionContext ctx) async {
  final track = _lane(ctx);
  if (track == null) return;
  await showPresetsSheet(ctx.context, projectId: ctx.projectId, track: track);
}

/// The actions bound by AIS-26 (AI_STUDIO_PLAN §4.4). The same instances on every read.
List<EditorActionBinding> get presetsBindings => _presetsBindings;

final List<EditorActionBinding> _presetsBindings = List.unmodifiable(const <EditorActionBinding>[
  EditorActionBinding(id: EditorActionId.subtitlePresets, handler: _open, isVisible: _visible, isEnabled: _enabled, disabledReason: _why),
]);
