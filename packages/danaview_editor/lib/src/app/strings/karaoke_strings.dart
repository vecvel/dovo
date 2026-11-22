// OWNER: AIS-20
//
// The copy of the karaoke settings (AI_STUDIO_PLAN §4.3 U14) and the emoji tools (U15): the
// "Karaoke" sheet, "Remove all emojis…" and "Review emojis". Counts are numbers only; no caption
// text is ever part of a string built here except the review row the user is looking at.

import 'package:danaview_editor_core/model.dart' show KaraokeMode;

/// Copy of the karaoke sheet (U14).
abstract final class KaraokeStrings {
  /// Sheet title and the action label.
  static const String title = 'Karaoke';

  /// The track menu row.
  static const String menuItem = 'Karaoke…';

  /// Label of the mode control.
  static const String mode = 'Mode';

  /// A mode's name.
  static String modeName(KaraokeMode mode) => switch (mode) {
        KaraokeMode.off => 'Off',
        KaraokeMode.progressive => 'Progressive',
        KaraokeMode.fill => 'Fill',
      };

  /// A one-line explanation of a mode.
  static String modeHint(KaraokeMode mode) => switch (mode) {
        KaraokeMode.off => 'Captions show as usual.',
        KaraokeMode.progressive => 'Each word lights up as it is spoken.',
        KaraokeMode.fill => 'The highlight sweeps across each word as it is spoken.',
      };

  /// Heading of the highlight rows.
  static const String highlight = 'Highlight';

  /// The highlight text colour row.
  static const String highlightColor = 'Highlight colour';

  /// The glyph background switch.
  static const String glyphBackground = 'Background behind words';

  /// The glyph background colour row.
  static const String glyphBackgroundColor = 'Background colour';

  /// The outline colour switch.
  static const String outlineColor = 'Outline colour';

  /// The outline colour row (with the switch on).
  static const String outlineColorValue = 'Highlight outline';

  /// Shown under the outline switch when the track style has no outline.
  static const String outlineNeedsStyle = 'Turn on the outline in Style first.';

  /// Note under the highlight rows: why size and font are not offered.
  static const String sameLayout = 'The highlight keeps the caption’s font and size, so words never move.';

  /// Heading of the word-timing info.
  static const String wordTimings = 'Word timings';

  /// "Word timings: 290 timed, 22 estimated" (+ captions without timings).
  static String timingCounts(int timed, int estimated, int none) {
    final parts = <String>['$timed timed', '$estimated estimated', if (none > 0) '$none without timings'];
    return '$wordTimings: ${parts.join(', ')}';
  }

  /// Explains the estimate for captions without timings.
  static const String timingsHint = 'Captions without timings are estimated from their length while karaoke plays.';

  /// The estimate button.
  static const String estimateMissing = 'Estimate missing timings';

  /// History label and toast after the estimate.
  static const String estimateHistory = 'Estimate word timings';

  /// Toast after the estimate.
  static String estimated(int cues) => cues == 1 ? 'Estimated timings for 1 caption' : 'Estimated timings for $cues captions';

  /// Heading of the loop preview.
  static const String preview = 'Preview';

  /// The loop button.
  static const String loopCurrent = 'Loop this caption';

  /// The loop button while looping.
  static const String stopLoop = 'Stop loop';

  /// Which caption loops: "Caption at 00:00:04.12".
  static String loopTarget(String timestamp) => 'Caption at $timestamp';

  /// No caption to loop.
  static const String noCues = 'No captions on this track yet.';

  /// Shown while the preview can't play (still loading).
  static const String previewNotReady = 'The preview is still loading.';

  /// Locked track notice.
  static const String locked = 'This track is locked. Unlock it to change karaoke.';

  /// Disabled reason of the actions without a subtitle track.
  static const String noTrack = 'Add a subtitle track first.';

  /// Disabled reason before the project is open.
  static const String notReady = 'Open a project first.';

  /// Close button.
  static const String close = 'Done';
}

/// Copy of the emoji tools (U15).
abstract final class EmojiStrings {
  /// The remove sheet title.
  static const String removeTitle = 'Remove emojis';

  /// The track menu row of the remove sheet.
  static const String removeMenuItem = 'Remove all emojis…';

  /// The review sheet title.
  static const String reviewTitle = 'Review emojis';

  /// The track menu row of the review sheet.
  static const String reviewMenuItem = 'Review emojis…';

  /// Empty state of both sheets.
  static const String none = 'No emojis on this track.';

  /// Heading of the remove choice.
  static const String whichEmojis = 'Which emojis';

  /// "Only emojis added by AI (24)".
  static String onlyAi(int n) => 'Only emojis added by AI ($n)';

  /// Second line of the AI-only choice without AI emojis.
  static const String noAiEmojis = 'None were added by AI on this track.';

  /// "All emojis (31)".
  static String all(int n) => 'All emojis ($n)';

  /// Second line of the all choice.
  static const String allHint = 'Includes emojis typed by hand.';

  /// The note when captions will become empty and be deleted.
  static String emptiedNote(int cues) => cues == 1
      ? '1 caption has only emojis and will be deleted.'
      : '$cues captions have only emojis and will be deleted.';

  /// Undo hint under the choices.
  static const String undoHint = 'You can undo this.';

  /// The remove button: "Remove 24 emojis".
  static String removeCount(int n) => n == 1 ? 'Remove 1 emoji' : 'Remove $n emojis';

  /// Toast after removing.
  static String removed(int n, int deleted) {
    final head = n == 1 ? 'Removed 1 emoji' : 'Removed $n emojis';
    if (deleted == 0) return head;
    return deleted == 1 ? '$head · 1 empty caption deleted' : '$head · $deleted empty captions deleted';
  }

  /// Toast action.
  static const String undo = 'Undo';

  /// Cancel.
  static const String cancel = 'Cancel';

  /// Locked track notice.
  static const String locked = 'This track is locked. Unlock it to remove emojis.';

  /// "Emoji 3 of 31".
  static String position(int current, int total) => 'Emoji $current of $total';

  /// Semantics of the reviewed caption: "Caption at 00:00:04.12, emoji 3 of 31".
  static String reviewLabel(String timestamp, int current, int total) => 'Caption at $timestamp, emoji $current of $total';

  /// Badge of an emoji added by AI.
  static const String addedByAi = 'Added by AI';

  /// Remove the reviewed emoji.
  static const String removeThis = 'Remove this emoji';

  /// Keep it and go on.
  static const String keep = 'Keep';

  /// Previous emoji.
  static const String previous = 'Previous emoji';

  /// Next emoji.
  static const String next = 'Next emoji';

  /// Shown after the last emoji.
  static const String reviewed = 'You’ve reviewed every emoji on this track.';

  /// Start again from the first emoji.
  static const String startOver = 'Start over';

  /// Close.
  static const String done = 'Done';

  /// The deleted-caption toast after removing the only emoji of a caption.
  static const String captionDeleted = 'The caption had only this emoji and was deleted';

  /// History label of a single removal.
  static const String removeOneHistory = 'Remove emoji';
}
