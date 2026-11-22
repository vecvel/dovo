// OWNER: AIS-17
//
// The copy of the transcript view and the rich cue editor (AI_STUDIO_PLAN §4.3 U4, U11).

import 'package:danaview_editor_core/model.dart' show EmotionLabel;

/// Copy of the transcript view (U11), its header button (U4) and the rich cue editor.
abstract final class TranscriptStrings {
  /// The header button and the action label.
  static const String transcript = 'Transcript';

  /// The header button's semantics while the transcript shows.
  static const String transcriptShown = 'Transcript, shown';

  /// Tooltip of the header button while the transcript shows (returns to the caption list).
  static const String backToCaptions = 'Back to the caption list';

  /// Empty state.
  static const String empty = 'No captions on this track yet.';

  /// The find field.
  static const String find = 'Find in transcript';

  /// Previous match.
  static const String previousMatch = 'Previous match';

  /// Next match.
  static const String nextMatch = 'Next match';

  /// "2 of 14" matches.
  static String matchCount(int current, int total) => '$current of $total';

  /// No match for the query.
  static const String noMatches = 'No matches';

  /// The Follow chip (resumes following the playhead).
  static const String follow = 'Follow';

  /// Semantics of the Follow chip.
  static const String followSemantics = 'Follow the playhead';

  /// Semantics of the current line.
  static const String current = 'Current line';

  /// Semantics value of a selected line.
  static const String selected = 'Selected';

  /// The timestamp button's semantics.
  static String seekTo(String timestamp) => 'Go to $timestamp';

  /// A row's semantics label.
  static String rowLabel(String timestamp, String? speaker, String? emotion, String text) {
    final parts = <String>[timestamp, if (speaker != null) speaker, if (emotion != null) emotion];
    return '${parts.join(', ')}: $text';
  }

  /// The row hint (what a tap does).
  static const String editHint = 'Edit the text';

  /// The row hint in line selection.
  static const String toggleHint = 'Select or deselect the line';

  /// The label of an emotion chip.
  static String emotion(EmotionLabel label, int intensity) {
    final name = switch (label) {
      EmotionLabel.neutral => 'Neutral',
      EmotionLabel.joy => 'Joy',
      EmotionLabel.excitement => 'Excitement',
      EmotionLabel.affection => 'Affection',
      EmotionLabel.sadness => 'Sadness',
      EmotionLabel.anger => 'Anger',
      EmotionLabel.fear => 'Fear',
      EmotionLabel.surprise => 'Surprise',
      EmotionLabel.disgust => 'Disgust',
      EmotionLabel.sarcasm => 'Sarcasm',
    };
    return intensity > 1 ? '$name ${'·' * intensity}' : name;
  }

  /// The "Bebas · 120%" badge of a font or size override.
  static String styleBadge(String? family, double? sizeScale) {
    final size = sizeScale == null ? null : '${(sizeScale * 100).round()}%';
    return [if (family != null) family, if (size != null) size].join(' · ');
  }

  // ---- Rich cue editor --------------------------------------------------------------------------

  /// The editor's semantics label.
  static const String editor = 'Caption text';

  /// The editor's hint.
  static const String editorHint = 'Caption text';

  /// The editor's semantics hint (its keys).
  static const String editorKeys = 'Return adds a line break. Command or Control Return splits the caption at the cursor. '
      'Backspace at the start joins it with the previous caption.';

  /// Done (leaves the editor).
  static const String done = 'Done';

  /// A caption needs text.
  static const String emptyText = 'A caption needs some text. Delete the caption instead.';

  /// Context menu: cut.
  static const String cut = 'Cut';

  /// Context menu: copy.
  static const String copy = 'Copy';

  /// Context menu: paste.
  static const String paste = 'Paste';

  /// Context menu: select all.
  static const String selectAll = 'Select all';

  /// Context menu: split here.
  static const String splitHere = 'Split here';

  /// Announced after a split.
  static const String splitDone = 'Caption split';

  /// Announced after a merge.
  static const String mergeDone = 'Captions joined';

  /// A split needs the cursor inside the text.
  static const String splitNeedsCursor = 'Place the cursor inside the text to split the caption.';

  /// A merge needs a previous caption.
  static const String mergeNeedsPrevious = 'There is no caption before this one.';

  // ---- Line selection ---------------------------------------------------------------------------

  /// "3 selected".
  static String selectedCount(int n) => n == 1 ? '1 line selected' : '$n lines selected';

  /// Ask AI.
  static const String askAi = 'Ask AI';

  /// Style.
  static const String style = 'Style';

  /// Speaker.
  static const String speaker = 'Speaker';

  /// Delete.
  static const String delete = 'Delete';

  /// Merge.
  static const String merge = 'Merge';

  /// Merge needs adjacent lines.
  static const String mergeNeedsAdjacent = 'Select two or more lines next to each other to merge them.';

  /// Ends line selection.
  static const String endSelection = 'Done selecting';

  /// The selection bar's semantics.
  static const String selectionBar = 'Selected lines';

  /// Announced after deleting lines.
  static String deleted(int n) => n == 1 ? '1 caption deleted' : '$n captions deleted';

  /// The transcript action is disabled before the project opens.
  static const String notReady = 'Open the project first.';
}
