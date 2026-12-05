// The subtitle a video opens with: the one chosen for it last time, else what the file's flags and
// the device's language call for. The engines apply the file's flags themselves; this decides on
// top of them, the same way for every engine.

import 'package:dovo_data/domain.dart';

import '../more/tools/media_tool_format.dart' show sameLanguage;

/// The subtitle track [tracks] should show as the video opens ('no' for Off), or null to keep the
/// engine's pick:
///
/// 1. The choice saved for this video ([saved]): Off, or its track by id and language, else another
///    track in that language (a file reopened on another engine has other ids). A saved track no
///    longer there falls through to the defaults.
/// 2. A track the engine selected from the file's flags (forced, default) stays; the one the file
///    flags forced, else default, is selected when the engine didn't.
/// 3. When the audio is in another language than the device ([deviceLanguage]), the first subtitle
///    in the device's language (none is flagged, or step 2 would have picked it).
/// 4. Otherwise Off, the engine's pick without flags.
String? initialSubtitleTrack(TrackSelection tracks, {SubtitleChoice? saved, String? deviceLanguage}) {
  final subtitles = tracks.subtitleTracks;
  final current = tracks.selectedSubtitleTrackId;
  final on = current != null && current != 'no';
  String? change(String target) => target == (on ? current : 'no') ? null : target;

  if (saved != null) {
    if (saved.isOff) return change('no');
    final language = saved.language;
    final byId = subtitles.where((t) => t.id == saved.id && (language == null || _sameLanguage(t.validLanguage, language)));
    final byLanguage = language == null ? const <MediaTrack>[] : subtitles.where((t) => _sameLanguage(t.validLanguage, language));
    final match = byId.firstOrNull ?? byLanguage.where((t) => !t.isForced).firstOrNull ?? byLanguage.firstOrNull;
    if (match != null) return change(match.id);
  }

  if (on) return null;
  final flagged = subtitles.where((t) => t.isForced).firstOrNull ?? subtitles.where((t) => t.isDefault).firstOrNull;
  if (flagged != null) return change(flagged.id);

  final device = deviceLanguage;
  final audio = _audioLanguage(tracks);
  if (device == null || audio == null || sameLanguage(audio, device)) return null;
  final pick = subtitles.where((t) => _sameLanguage(t.validLanguage, device)).firstOrNull;
  return pick == null ? null : change(pick.id);
}

/// The language of the audio that plays: the selected track's, else the only track's.
String? _audioLanguage(TrackSelection tracks) {
  final audio = tracks.audioTracks;
  final selected = audio.where((t) => t.id == tracks.selectedAudioTrackId).firstOrNull ?? (audio.length == 1 ? audio.single : null);
  return selected?.validLanguage;
}

bool _sameLanguage(String? a, String b) => a != null && sameLanguage(a, b);
