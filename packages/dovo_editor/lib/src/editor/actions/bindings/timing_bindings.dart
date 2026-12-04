// OWNER: AIS-19
//
// The timing actions (merged by wiring/action_bindings.dart, AI_STUDIO_PLAN §4.4):
//
// * `splitCueAtCursor` (⌘/Ctrl+Enter outside text fields; inside the rich cue editor the editor
//   itself splits at the text cursor) splits the selected cue at the playhead (`SplitCue`).
// * `mergeCueWithPrevious` merges the selected cue into the one before it (`MergeCues`).
// * `snapCueToSpeech` snaps the selected cues of the caption target lane, or the whole lane when
//   no cue of it is selected, to speech (`planSpeechSnap`: one composite, one history entry; a
//   notice when there is nothing to snap to).
// * `estimateWordTimings` gives the same cues without word timings estimated ones (one composite).
//
// Rich subtitles ride `DOVO_AUTO_CAPTIONS` until slice S5 ships (BUILD_PLAN §1A), so the actions
// are hidden with it off and the editor looks exactly like 1.1. They need an editable project and
// an unlocked lane; the split and merge need a selected cue (and the playhead inside it, or a cue
// before it).

import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoIcons, DovoToast;

import '../../../app/editor_availability.dart' show EditorFlags;
import '../../../app/editor_providers.dart';
import '../../contracts/contracts.dart';
import '../../panels/transcript/timing_tools.dart';
import 'caption_bindings.dart' show captionTargetIn;

bool _visible(EditorActionContext ctx) => EditorFlags.autoCaptionsEnabled;

EditProject? _editableProject(EditorActionContext ctx) {
  final notifier = ctx.read(editorControllerProvider(ctx.projectId).notifier);
  final project = ctx.read(editorControllerProvider(ctx.projectId)).project;
  return notifier.canEdit ? project : null;
}

/// The selected cue the split and merge act on: the primary item, else the only selected item,
/// when it is a cue on an unlocked lane.
CueContext? _selectedCue(EditorActionContext ctx) {
  final project = _editableProject(ctx);
  if (project == null) return null;
  final selection = ctx.read(editorControllerProvider(ctx.projectId)).selection;
  final id = selection.primary ?? (selection.items.length == 1 ? selection.items.first : null);
  if (id == null) return null;
  final c = CueContext.of(project, id);
  return c == null || c.lane.locked ? null : c;
}

/// The lane and cues the snap and the estimate act on: the selected cues of the caption target
/// lane, or all of its cues (null) when none of them is selected.
(TrackId, Set<ItemId>?)? _cueTargets(EditorActionContext ctx) {
  final project = _editableProject(ctx);
  if (project == null) return null;
  final selection = ctx.read(editorControllerProvider(ctx.projectId)).selection;
  final lane = captionTargetIn(project, selection);
  if (lane == null) return null;
  final at = project.index.trackIndexOf(lane);
  if (at == null || project.tracks[at].locked || project.tracks[at].items.isEmpty) return null;
  final cues = {
    for (final id in selection.items)
      if (project.index.locate(id)?.track.id == lane) id,
  };
  return (lane, cues.isEmpty ? null : cues);
}

TimeUs _playhead(EditorActionContext ctx) => ctx.read(playheadProvider(ctx.projectId)).value;

bool _canSplit(EditorActionContext ctx) {
  final c = _selectedCue(ctx);
  return c != null && CueTiming.splitAt(ctx.read(editorControllerProvider(ctx.projectId)).project!, c.cue.id, _playhead(ctx)) != null;
}

String? _whySplit(EditorActionContext ctx) => _selectedCue(ctx) == null ? TimingStrings.selectCaption : TimingStrings.playheadOutside;

void _split(EditorActionContext ctx) {
  final c = _selectedCue(ctx);
  final project = _editableProject(ctx);
  if (c == null || project == null) return;
  final command = CueTiming.splitAt(project, c.cue.id, _playhead(ctx));
  if (command != null) ctx.read(editorControllerProvider(ctx.projectId).notifier).apply(command);
}

bool _canMerge(EditorActionContext ctx) => _selectedCue(ctx)?.previous != null;

String? _whyMerge(EditorActionContext ctx) => _selectedCue(ctx) == null ? TimingStrings.selectCaption : TimingStrings.nothingToMerge;

void _merge(EditorActionContext ctx) {
  final c = _selectedCue(ctx);
  final project = _editableProject(ctx);
  if (c == null || project == null) return;
  final command = CueTiming.merge(project, c.cue.id, previous: true);
  if (command != null) ctx.read(editorControllerProvider(ctx.projectId).notifier).apply(command);
}

bool _hasTargets(EditorActionContext ctx) => _cueTargets(ctx) != null;

String? _whyTargets(EditorActionContext ctx) => TimingStrings.notEditable;

void _snap(EditorActionContext ctx) {
  final targets = _cueTargets(ctx);
  final project = _editableProject(ctx);
  if (targets == null || project == null) return;
  runSpeechSnap(
    ctx.read(editorControllerProvider(ctx.projectId).notifier),
    project,
    targets.$1,
    cues: targets.$2,
    energy: ctx.read(speechEnergyProvider(ctx.projectId)),
    context: ctx.context,
  );
}

void _estimate(EditorActionContext ctx) {
  final targets = _cueTargets(ctx);
  final project = _editableProject(ctx);
  if (targets == null || project == null) return;
  final at = project.index.trackIndexOf(targets.$1)!;
  final ids = targets.$2 ?? {for (final i in project.tracks[at].items) i.id};
  final command = CueTiming.estimateWords(project, ids);
  if (command == null) {
    final context = ctx.context;
    if (context.mounted) DovoToast.show(context, TimingStrings.allTimed);
    return;
  }
  ctx.read(editorControllerProvider(ctx.projectId).notifier).apply(command);
}

/// The actions bound by AIS-19 (AI_STUDIO_PLAN §4.4). The same instances on every read.
List<EditorActionBinding> get timingBindings => _timingBindings;

const List<EditorActionBinding> _timingBindings = <EditorActionBinding>[
  EditorActionBinding(
      id: EditorActionId.splitCueAtCursor,
      handler: _split,
      isVisible: _visible,
      isEnabled: _canSplit,
      disabledReason: _whySplit,
      icon: DovoIcons.split),
  EditorActionBinding(
      id: EditorActionId.mergeCueWithPrevious, handler: _merge, isVisible: _visible, isEnabled: _canMerge, disabledReason: _whyMerge),
  EditorActionBinding(
      id: EditorActionId.snapCueToSpeech, handler: _snap, isVisible: _visible, isEnabled: _hasTargets, disabledReason: _whyTargets),
  EditorActionBinding(
      id: EditorActionId.estimateWordTimings, handler: _estimate, isVisible: _visible, isEnabled: _hasTargets, disabledReason: _whyTargets),
];
