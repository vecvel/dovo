// OWNER: AIS-21
//
// Copy of the SRT/VTT file options, the import mapping summary and the translated-track labels
// (AI_STUDIO_PLAN U18, D-54). Plain and specific (ARCH §19). Speaker names come from the user's own
// file or track and are shown, never logged (rule 30).

/// Copy of the subtitle file options (U18).
abstract final class SubtitleFileStrings {
  // ---- Export options ------------------------------------------------------------------------

  /// Section header of the options.
  static const String optionsSection = 'File options';

  /// "Keep basic styling".
  static const String keepStyling = 'Keep basic styling';

  /// Hint of "Keep basic styling".
  static const String keepStylingHint = 'Underline and colours as well as bold and italic. Off writes bold and italic only.';

  /// "Speaker names".
  static const String speakerNames = 'Speaker names';

  /// Hint of "Speaker names" for SRT.
  static const String speakerNamesSrtHint = 'Written as “NAME: ” before the caption.';

  /// Hint of "Speaker names" for VTT.
  static const String speakerNamesVttHint = 'Written as WebVTT voice tags.';

  /// Hint of "Speaker names" when both formats are written.
  static const String speakerNamesBothHint = '“NAME: ” in SRT, voice tags in VTT.';

  /// "Karaoke timings (VTT)".
  static const String karaokeTimings = 'Karaoke timings (VTT)';

  /// Hint of "Karaoke timings" when VTT is written.
  static const String karaokeTimingsHint = 'Word timings for players that highlight each word.';

  /// Why "Karaoke timings" is off for SRT.
  static const String karaokeTimingsSrtOnly = "SRT files can't hold word timings. Choose VTT to keep them.";

  /// "RTL marks".
  static const String rtlMarks = 'RTL marks';

  /// Hint of "RTL marks".
  static const String rtlMarksHint = 'Keeps right-to-left lines in order in other players.';

  /// The automatic default of one track is on.
  static const String automaticOn = 'Automatic: on for this track.';

  /// The automatic default of one track is off.
  static const String automaticOff = 'Automatic: off for this track.';

  /// The automatic default of "Speaker names" over several tracks.
  static const String automaticSpeakers = 'Automatic: on for tracks that show speaker names.';

  /// The automatic default of "RTL marks" over several tracks.
  static const String automaticRtl = 'Automatic: on for right-to-left tracks.';

  // ---- Translated tracks ---------------------------------------------------------------------

  /// "Spanish (translated)".
  static String translated(String language) => '$language (translated)';

  /// A translated track without a language.
  static const String unknownLanguage = 'Unknown language';

  // ---- Import mapping summary ----------------------------------------------------------------

  /// A style kept by the import.
  static String styleName(SubtitleFileStyle style) => switch (style) {
        SubtitleFileStyle.bold => 'bold',
        SubtitleFileStyle.italic => 'italic',
        SubtitleFileStyle.underline => 'underline',
        SubtitleFileStyle.colour => 'colour',
        SubtitleFileStyle.highlight => 'highlight',
      };

  /// "Styles kept on 12 captions: bold, italic, colour."
  static String stylesMapped(int cues, List<SubtitleFileStyle> styles) {
    final list = styles.map(styleName).join(', ');
    return cues == 1 ? 'Styles kept on 1 caption: $list.' : 'Styles kept on $cues captions: $list.';
  }

  /// Most speaker names listed before "and N more".
  static const int listedSpeakers = 3;

  /// "2 speakers: Anna, Bob." / "5 speakers: Anna, Bob, Cleo and 2 more."
  static String speakersMapped(List<String> names) {
    final n = names.length;
    final shown = names.take(listedSpeakers).join(', ');
    final more = n - listedSpeakers;
    final list = more > 0 ? '$shown and $more more' : shown;
    return n == 1 ? '1 speaker: $list.' : '$n speakers: $list.';
  }

  /// "Word timings on 40 captions (312 words), for karaoke."
  static String wordTimingsMapped(int cues, int words) {
    final w = words == 1 ? '1 word' : '$words words';
    return cues == 1 ? 'Word timings on 1 caption ($w), for karaoke.' : 'Word timings on $cues captions ($w), for karaoke.';
  }
}

/// A basic style the SRT/VTT import can map (D-54).
enum SubtitleFileStyle {
  /// `<b>`.
  bold,

  /// `<i>`.
  italic,

  /// `<u>`.
  underline,

  /// SRT `<font color>` or a VTT class colour.
  colour,

  /// A VTT class background colour.
  highlight,
}
