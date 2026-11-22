// OWNER: AIS-17
//
// The transcript view action (merged by wiring/action_bindings.dart, AI_STUDIO_PLAN §4.4):
//
// * `transcriptView` (T outside text fields; the registry, the shortcuts sheet) opens the captions
//   panel's Transcript section for the caption target lane (UX-31's rule: the selected subtitle
//   lane, else the lane of the selected cue, else the topmost subtitle lane); without a subtitle
//   lane the panel shows its start state.
// * Rich subtitles ride `DANAVIEW_AUTO_CAPTIONS` until slice S5 ships (BUILD_PLAN §1A), so the action
//   is hidden with it off and the editor looks exactly like 1.1. It is enabled once the project is
//   open (a read-only project shows the transcript without editing).
// * Everything inside the transcript (edits, split, merge, find, line selection) dispatches
//   commands from the view itself.

import '../../../app/editor_availability.dart' show EditorFlags;
import '../../../app/editor_providers.dart';
import '../../../app/strings/transcript_strings.dart';
import '../../contracts/contracts.dart';
import 'caption_bindings.dart' show captionTargetIn;

bool _visible(EditorActionContext ctx) => EditorFlags.autoCaptionsEnabled;

bool _ready(EditorActionContext ctx) => ctx.read(editorControllerProvider(ctx.projectId)).project != null;

String? _why(EditorActionContext ctx) => TranscriptStrings.notReady;

void _open(EditorActionContext ctx) {
  final state = ctx.read(editorControllerProvider(ctx.projectId));
  final project = state.project;
  if (project == null) return;
  final track = captionTargetIn(project, state.selection);
  ctx.read(editorControllerProvider(ctx.projectId).notifier).openInspector(
        track == null ? const SubtitlesInspector() : SubtitlesInspector(track: track, section: SubtitlesPanelSection.transcript),
      );
}

/// The actions bound by AIS-17 (AI_STUDIO_PLAN §4.4). The same instances on every read.
List<EditorActionBinding> get transcriptBindings => _transcriptBindings;

const List<EditorActionBinding> _transcriptBindings = <EditorActionBinding>[
  EditorActionBinding(id: EditorActionId.transcriptView, handler: _open, isVisible: _visible, isEnabled: _ready, disabledReason: _why),
];
