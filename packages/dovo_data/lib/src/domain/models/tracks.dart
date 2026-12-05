import 'package:meta/meta.dart';

enum TrackType {
  video,
  audio,
  subtitle,
}

@immutable
class MediaTrack {
  static const Set<String> _noLanguageCodes = {'und', 'mul', 'zxx', 'mis'};

  final String id;
  final TrackType type;
  final String? title;
  final String? language;
  final String? languageName;
  final String? channelLayout;
  final List<String> characteristics;
  final String? codec;
  final bool isDefault;
  final bool isForced;
  final int? channels;
  final int? width;
  final int? height;
  final double? fps;
  final int? bitrate;

  const MediaTrack({
    required this.id,
    required this.type,
    this.title,
    this.language,
    this.languageName,
    this.channelLayout,
    this.characteristics = const [],
    this.codec,
    this.isDefault = false,
    this.isForced = false,
    this.channels,
    this.width,
    this.height,
    this.fps,
    this.bitrate,
  });

  /// Valid ISO-639 / BCP-47 language tag (null when empty or `und`/`mul`/`zxx`/`mis`).
  String? get validLanguage {
    final raw = language?.trim();
    if (raw == null || raw.isEmpty) return null;
    final primary = raw.split(RegExp(r'[-_]')).first.toLowerCase();
    if (_noLanguageCodes.contains(primary)) return null;
    return raw;
  }

  /// Dynamic OS-localized language name when supplied, else uppercased [validLanguage].
  String? get resolvedLanguageLabel {
    final localized = languageName?.trim();
    if (localized != null && localized.isNotEmpty) return localized;
    final code = validLanguage;
    return code?.toUpperCase();
  }

  List<String> get nonTitleQualifiers {
    final out = <String>[];
    if (type == TrackType.audio) {
      final layout = channelLayout?.trim();
      if (layout != null && layout.isNotEmpty) {
        out.add(layout);
      } else if (channels case final ch? when ch > 0) {
        out.add(switch (ch) {
          1 => 'Mono',
          2 => 'Stereo',
          6 => '5.1',
          7 => '6.1',
          8 => '7.1',
          _ => '$ch channels',
        });
      }
    } else if (type == TrackType.subtitle && isForced) {
      out.add('Forced');
    }
    for (final c in characteristics) {
      final trimmed = c.trim();
      if (trimmed.isNotEmpty && !out.contains(trimmed)) out.add(trimmed);
    }
    return out;
  }

  String get displayName {
    if (id == 'auto') return 'Auto';
    if (id == 'no') return 'Off';
    if (type != TrackType.video) {
      final lang = resolvedLanguageLabel;
      if (lang != null) return lang;
    }
    final cleanTitle = title?.trim();
    if (cleanTitle != null && cleanTitle.isNotEmpty) return cleanTitle;
    final lang = resolvedLanguageLabel;
    if (lang != null) return lang;
    final kind = switch (type) {
      TrackType.video => 'Video',
      TrackType.audio => 'Audio',
      TrackType.subtitle => 'Subtitle',
    };
    return int.tryParse(id) != null ? '$kind $id' : kind;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MediaTrack &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          type == other.type;

  @override
  int get hashCode => id.hashCode ^ type.hashCode;
}

/// The subtitle a person chose for one video (kept per video): Off, or a track by its id and
/// language, so the choice is found again when the file reopens on another engine whose ids differ.
@immutable
class SubtitleChoice {
  /// Track [id] in [language].
  const SubtitleChoice.track(String this.id, {this.language});

  /// Subtitles off.
  const SubtitleChoice.off()
      : id = null,
        language = null;

  /// The track id; null for Off.
  final String? id;

  /// The track's language code, if it had one.
  final String? language;

  /// Whether this is Off.
  bool get isOff => id == null;

  @override
  bool operator ==(Object other) => other is SubtitleChoice && other.id == id && other.language == language;

  @override
  int get hashCode => Object.hash(id, language);
}

@immutable
class TrackSelection {
  final List<MediaTrack> videoTracks;
  final List<MediaTrack> audioTracks;
  final List<MediaTrack> subtitleTracks;
  final String? selectedVideoTrackId;
  final String? selectedAudioTrackId;
  final String? selectedSubtitleTrackId;
  final String? selectedSecondarySubtitleTrackId;

  const TrackSelection({
    this.videoTracks = const [],
    this.audioTracks = const [],
    this.subtitleTracks = const [],
    this.selectedVideoTrackId,
    this.selectedAudioTrackId,
    this.selectedSubtitleTrackId,
    this.selectedSecondarySubtitleTrackId,
  });

  const TrackSelection.empty()
      : videoTracks = const [],
        audioTracks = const [],
        subtitleTracks = const [],
        selectedVideoTrackId = null,
        selectedAudioTrackId = null,
        selectedSubtitleTrackId = null,
        selectedSecondarySubtitleTrackId = null;

  TrackSelection copyWith({
    List<MediaTrack>? videoTracks,
    List<MediaTrack>? audioTracks,
    List<MediaTrack>? subtitleTracks,
    Object? selectedVideoTrackId = _sentinel,
    Object? selectedAudioTrackId = _sentinel,
    Object? selectedSubtitleTrackId = _sentinel,
    Object? selectedSecondarySubtitleTrackId = _sentinel,
  }) {
    return TrackSelection(
      videoTracks: videoTracks ?? this.videoTracks,
      audioTracks: audioTracks ?? this.audioTracks,
      subtitleTracks: subtitleTracks ?? this.subtitleTracks,
      selectedVideoTrackId: selectedVideoTrackId == _sentinel
          ? this.selectedVideoTrackId
          : selectedVideoTrackId as String?,
      selectedAudioTrackId: selectedAudioTrackId == _sentinel
          ? this.selectedAudioTrackId
          : selectedAudioTrackId as String?,
      selectedSubtitleTrackId: selectedSubtitleTrackId == _sentinel
          ? this.selectedSubtitleTrackId
          : selectedSubtitleTrackId as String?,
      selectedSecondarySubtitleTrackId: selectedSecondarySubtitleTrackId == _sentinel
          ? this.selectedSecondarySubtitleTrackId
          : selectedSecondarySubtitleTrackId as String?,
    );
  }

  /// Display label for [track], disambiguating sibling tracks of the same language using
  /// non-title signals (channel layout, forced flag, accessibility traits) and numbering (`Hindi 2`)
  /// when tracks are still identical.
  String trackLabel(MediaTrack track) {
    final siblings = switch (track.type) {
      TrackType.audio => audioTracks,
      TrackType.subtitle => subtitleTracks,
      TrackType.video => videoTracks,
    };
    if (siblings.isEmpty) return track.displayName;
    final labels = _groupLabels(siblings);
    final idx = siblings.indexWhere((t) => t.id == track.id);
    return idx >= 0 ? labels[idx] : track.displayName;
  }

  static List<String> _groupLabels(List<MediaTrack> tracks) {
    final bases = [for (final t in tracks) t.displayName];
    final counts = <String, int>{};
    for (final base in bases) {
      counts[base] = (counts[base] ?? 0) + 1;
    }

    final qualified = <String>[];
    for (var i = 0; i < tracks.length; i++) {
      final base = bases[i];
      final track = tracks[i];
      if ((counts[base] ?? 0) > 1 && track.resolvedLanguageLabel != null) {
        final qualifiers = track.nonTitleQualifiers;
        qualified.add(qualifiers.isEmpty ? base : '$base · ${qualifiers.join(' · ')}');
      } else {
        qualified.add(base);
      }
    }

    final used = <String>{};
    final out = <String>[];
    for (final raw in qualified) {
      var candidate = raw;
      if (used.contains(candidate)) {
        var n = 2;
        while (used.contains('$raw $n')) {
          n++;
        }
        candidate = '$raw $n';
      }
      used.add(candidate);
      out.add(candidate);
    }
    return out;
  }
}

const Object _sentinel = Object();
