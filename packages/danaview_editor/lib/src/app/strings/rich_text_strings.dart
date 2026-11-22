// OWNER: AIS-18
//
// The copy of the style toolbar, the cue section, the speaker editor and the emotion chip
// (AI_STUDIO_PLAN §4.3 U12, U13).

import 'package:danaview_editor_core/model.dart' show EmotionSource, SpeakerDisplay;

/// Copy of the style toolbar (U12), the cue section (U13), speakers and emotion.
abstract final class RichTextStrings {
  // ---- Style toolbar (U12) ---------------------------------------------------------------------

  /// Semantics of the toolbar.
  static const String toolbar = 'Caption text style';

  /// Bold.
  static const String bold = 'Bold';

  /// Italic.
  static const String italic = 'Italic';

  /// Underline.
  static const String underline = 'Underline';

  /// Strikethrough.
  static const String strike = 'Strikethrough';

  /// Font button and the font sheet's title.
  static const String font = 'Font';

  /// Smaller text.
  static const String smaller = 'Smaller text';

  /// Larger text.
  static const String larger = 'Larger text';

  /// The size value ("120%").
  static String sizePercent(double scale) => '${(scale * 100).round()}%';

  /// Semantics of the size value.
  static String sizeSemantics(double scale) => 'Text size ${sizePercent(scale)}';

  /// Text colour.
  static const String colour = 'Text colour';

  /// Highlight (glyph background).
  static const String highlight = 'Highlight';

  /// Highlight colour.
  static const String highlightColour = 'Highlight colour';

  /// Outline.
  static const String outline = 'Outline';

  /// Outline colour.
  static const String outlineColour = 'Outline colour';

  /// Shadow.
  static const String shadow = 'Shadow';

  /// Clear styling.
  static const String clear = 'Clear styling';

  /// Ask AI.
  static const String askAi = 'Ask AI';

  /// Opens the cue section of the edited line.
  static const String lineSettings = 'Line settings';

  /// Hint of the toolbar: where the style goes.
  static const String appliesToSelection = 'Styles the selected text';

  /// Hint of the toolbar: where the style goes.
  static const String appliesToCues = 'Styles the whole caption';

  /// The style sheet of several lines.
  static String styleLines(int n) => n == 1 ? 'Style 1 line' : 'Style $n lines';

  // ---- Cue section (U13) -----------------------------------------------------------------------

  /// Section title.
  static const String section = 'This line';

  /// Back to the transcript or the caption list.
  static const String back = 'Back';

  /// No focused cue.
  static const String noCue = 'Pick a caption in the transcript or the caption list to set its style.';

  /// The cue is gone.
  static const String cueGone = 'This caption no longer exists.';

  /// Placement row.
  static const String placement = 'Placement';

  /// Placement: the track's.
  static const String trackDefault = 'Track default';

  /// Placement: top.
  static const String top = 'Top';

  /// Placement: middle.
  static const String middle = 'Middle';

  /// Placement: bottom.
  static const String bottom = 'Bottom';

  /// Placement: custom.
  static const String custom = 'Custom';

  /// The custom vertical position.
  static const String verticalPosition = 'Vertical position';

  /// The custom horizontal position.
  static const String horizontalPosition = 'Horizontal position';

  /// Custom placement hint.
  static const String dragHint = 'Drag the caption on the preview';

  /// Alignment row.
  static const String alignment = 'Alignment';

  /// Alignment: the track's.
  static const String trackAlignment = 'Track';

  /// Alignment: left.
  static const String left = 'Left';

  /// Alignment: centre.
  static const String centre = 'Centre';

  /// Alignment: right.
  static const String right = 'Right';

  /// The override rows' title.
  static const String styleForLine = 'Style for this line';

  /// Resets the cue-level override.
  static const String resetToTrack = 'Reset to track style';

  /// Reset one field.
  static String resetField(String field) => 'Reset $field';

  /// A set flag.
  static const String on = 'On';

  /// A cleared flag.
  static const String off = 'Off';

  /// A field that follows the track.
  static const String inherited = 'Track';

  /// Text size row.
  static const String size = 'Text size';

  /// The percent unit.
  static const String percent = '%';

  /// History label of the override sliders and colours.
  static const String historyStyle = 'Caption style';

  /// History label of the placement slider.
  static const String historyPlacement = 'Caption placement';

  /// Change font.
  static const String changeFont = 'Change font';

  /// Close the font list.
  static const String closeFonts = 'Close fonts';

  // ---- Speakers --------------------------------------------------------------------------------

  /// Speaker row.
  static const String speaker = 'Speaker';

  /// No speaker.
  static const String noSpeaker = 'No speaker';

  /// Opens the speaker table editor.
  static const String editSpeakers = 'Edit speakers…';

  /// The speaker sheet's title.
  static const String speakers = 'Speakers';

  /// The picker sheet's title for several lines.
  static String speakerFor(int n) => n == 1 ? 'Speaker of 1 line' : 'Speaker of $n lines';

  /// A new speaker's default name.
  static String speakerN(int n) => 'Speaker $n';

  /// Add a speaker.
  static const String addSpeaker = 'Add speaker';

  /// The name field.
  static const String speakerName = 'Speaker name';

  /// The colour button of a speaker.
  static String speakerColour(String colour) => 'Colour: $colour. Changes to the next colour';

  /// The speaker colours, by palette index (`speakerPalette`).
  static const List<String> speakerColours = ['Light blue', 'Orange', 'Green', 'Pink', 'Purple', 'Yellow', 'Cyan', 'Red'];

  /// The row menu.
  static String speakerMenu(String name) => 'More for $name';

  /// Merge into another speaker.
  static String mergeInto(String name) => 'Merge into $name';

  /// Delete a speaker.
  static const String deleteSpeaker = 'Delete speaker';

  /// No speakers yet.
  static const String noSpeakers = 'No speakers on this track yet.';

  /// A name is blank.
  static const String blankName = 'Every speaker needs a name.';

  /// Too many speakers.
  static String tooMany(int max) => 'A track can have up to $max speakers.';

  /// Save the table.
  static const String save = 'Save';

  /// Cancel.
  static const String cancel = 'Cancel';

  /// Cue count of a speaker.
  static String lineCount(int n) => n == 1 ? '1 line' : '$n lines';

  // ---- Emotion ---------------------------------------------------------------------------------

  /// Emotion row.
  static const String emotion = 'Emotion';

  /// No emotion.
  static const String noEmotion = 'None';

  /// Edit the emotion.
  static const String editEmotion = 'Edit emotion';

  /// Clear the emotion.
  static const String clearEmotion = 'Clear emotion';

  /// Intensity row.
  static const String intensity = 'Intensity';

  /// Intensity labels 1–3.
  static String intensityLabel(int i) => switch (i) { 1 => 'Light', 2 => 'Medium', _ => 'Strong' };

  /// The emotion's source.
  static String source(EmotionSource s) => switch (s) {
        EmotionSource.text => 'From the text',
        EmotionSource.voice => 'From the voice',
        EmotionSource.manual => 'Set by you',
      };

  // ---- Word timings ----------------------------------------------------------------------------

  /// Word timings row.
  static const String wordTimings = 'Word timings';

  /// All words timed.
  static const String timed = 'Timed';

  /// Some or all estimated.
  static const String estimated = 'Estimated';

  /// No word timings.
  static const String none = 'None';

  /// Estimate the timings.
  static const String estimate = 'Estimate timings';

  /// The timing tools' group.
  static const String timing = 'Timing';

  // ---- Track switches --------------------------------------------------------------------------

  /// The track group.
  static const String track = 'This track';

  /// Speaker display row.
  static const String speakerDisplay = 'Show speakers';

  /// Speaker display options.
  static String display(SpeakerDisplay d) => switch (d) {
        SpeakerDisplay.none => 'Off',
        SpeakerDisplay.prefix => 'Name',
        SpeakerDisplay.color => 'Colour',
        SpeakerDisplay.prefixAndColor => 'Both',
      };

  /// Emotion styles switch.
  static const String emotionStyles = 'Emotion styles';

  /// Emotion styles subtitle.
  static const String emotionStylesHint = 'Colour and weight follow each line\'s emotion';

  // ---- Bindings --------------------------------------------------------------------------------

  /// Disabled reason: no caption selected.
  static const String selectCaption = 'Select a caption first.';

  /// Disabled reason: no subtitle track.
  static const String noTrack = 'Add a subtitle track first.';

  /// Disabled reason: the project can't be edited.
  static const String notEditable = 'This project can\'t be edited right now.';
}
