// OWNER: AIS-01
// EXTENDED: INT-101 (the photo and beauty actions, EditorActionId.vedAdditions)
// EXTENDED: AIS-17 (T attached to transcriptView while `DOVO_AUTO_CAPTIONS` is on)
// EXTENDED: AIS-19 (⌘/Ctrl+Enter attached to splitCueAtCursor while `DOVO_AUTO_CAPTIONS` is on)
//
// Registry metadata (label, icon, shortcuts) of the 1.2.0 actions (AI_STUDIO_PLAN §4.4; the VED
// plan's photo and beauty actions, INT-101, have no shortcut and are bound by VED-01, VED-12,
// VED-14, VED-26 and VED-27). The
// registry's exhaustive `editorActionMeta` (UX-15) delegates every 1.2.0 id here, so the feature
// tickets that bind them (AIS-17…AIS-35) change copy through their bindings' `label`/`icon`
// overrides and never edit the registry.
//
// Shortcuts (AI_STUDIO_PLAN §4.4): T opens the transcript view (outside text fields, the UX-15
// focus guard), ⌘/Ctrl+Enter splits the cue at the cursor, ⌘⇧A asks AI about the selection only
// while `DOVO_AI_STUDIO` is on. ⌘B/⌘I/⌘U belong to the rich cue editor itself (AIS-18), not to
// the registry, because they apply only inside that editor.
//
// The skeleton attaches no shortcut: an unbound action with a shortcut would show in the shortcuts
// sheet as "Not available yet", and slice S1 must look exactly like 1.1. The combos are declared
// below; the ticket that binds the action attaches its combo here (AIS-17 [transcriptViewCombo],
// AIS-19 [splitCueAtCursorCombo], AIS-34 [askAiCombo], the latter only when
// `EditorFlags.aiStudioEnabled`) and adds it to UX-15's shortcut table test.

import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoIcons;
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../../app/editor_availability.dart' show EditorFlags;
import '../contracts/contracts.dart';
import 'editor_action_registry.dart' show EditorActionMeta, EditorKeyCombo;

/// ⌘⇧A: Ask AI on the selection (only with AI Studio on).
const EditorKeyCombo askAiCombo = EditorKeyCombo(LogicalKeyboardKey.keyA, command: true, shift: true);

/// ⌘/Ctrl+Enter: split the cue at the text cursor.
const EditorKeyCombo splitCueAtCursorCombo = EditorKeyCombo(LogicalKeyboardKey.enter, command: true);

/// T: the transcript view.
const EditorKeyCombo transcriptViewCombo = EditorKeyCombo(LogicalKeyboardKey.keyT);

/// The registry metadata of a 1.2.0 action ([EditorActionId.v12Additions], [EditorActionId.vedAdditions]).
///
/// Throws an [ArgumentError] for a 1.1 action (those are in `editorActionMeta`).
EditorActionMeta aisActionMeta(EditorActionId id) {
  return switch (id) {
    // Editing.
    EditorActionId.cueStyleBold => const EditorActionMeta('Bold', DovoIcons.bold),
    EditorActionId.cueStyleItalic => const EditorActionMeta('Italic', DovoIcons.italic),
    EditorActionId.cueStyleUnderline => const EditorActionMeta('Underline', DovoIcons.underline),
    EditorActionId.cueStyleClear => const EditorActionMeta('Clear styles', DovoIcons.formatClear),
    EditorActionId.cuePlacement => const EditorActionMeta('Caption position', DovoIcons.captionPosition),
    // AIS-19: ⌘/Ctrl+Enter only while rich subtitles are on.
    EditorActionId.splitCueAtCursor => EditorActionMeta('Split at cursor', DovoIcons.detach,
        combos: EditorFlags.autoCaptionsEnabled ? const [splitCueAtCursorCombo] : const <EditorKeyCombo>[]),
    EditorActionId.mergeCueWithPrevious => const EditorActionMeta('Merge with previous', DovoIcons.merge),
    EditorActionId.snapCueToSpeech => const EditorActionMeta('Snap to speech', DovoIcons.waveform),
    EditorActionId.estimateWordTimings => const EditorActionMeta('Estimate word timings', DovoIcons.timing),
    EditorActionId.removeEmojis => const EditorActionMeta('Remove emojis', DovoIcons.backspace),
    // Tools.
    EditorActionId.aiStudio => const EditorActionMeta('AI Studio', DovoIcons.ai),
    EditorActionId.askAi => const EditorActionMeta('Ask AI', DovoIcons.askAi),
    EditorActionId.translateTrack => const EditorActionMeta('Translate', DovoIcons.translate),
    EditorActionId.reviewAiChanges => const EditorActionMeta('Review suggestions', DovoIcons.review),
    // AIS-17: T only while rich subtitles are on (with them off the shortcuts sheet stays 1.1's).
    EditorActionId.transcriptView => EditorActionMeta('Transcript', DovoIcons.transcript,
        combos: EditorFlags.autoCaptionsEnabled ? const [transcriptViewCombo] : const <EditorKeyCombo>[]),
    EditorActionId.karaokeSettings => const EditorActionMeta('Karaoke', DovoIcons.karaoke),
    EditorActionId.speakers => const EditorActionMeta('Speakers', DovoIcons.speakers),
    EditorActionId.reviewEmojis => const EditorActionMeta('Review emojis', DovoIcons.emoji),
    EditorActionId.subtitlePresets => const EditorActionMeta('Caption presets', DovoIcons.captionStyle),
    EditorActionId.importFont => const EditorActionMeta('Import font', DovoIcons.font),
    // Photo and beauty (VED plan §6; INT-101).
    EditorActionId.editPhoto => const EditorActionMeta('Edit photo', DovoIcons.editPhoto),
    EditorActionId.beauty => const EditorActionMeta('Beauty', DovoIcons.beauty),
    EditorActionId.compareBeforeAfter => const EditorActionMeta('Compare', DovoIcons.compare),
    EditorActionId.photoToVideo => const EditorActionMeta('To video', DovoIcons.video),
    EditorActionId.batchEditPhotos => const EditorActionMeta('Batch edit photos', DovoIcons.photos),
    _ => throw ArgumentError.value(id, 'id', 'not a 1.2.0 action; see editorActionMeta'),
  };
}
