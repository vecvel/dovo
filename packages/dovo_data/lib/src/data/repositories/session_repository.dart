import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/domain.dart';

class SessionRepository {
  final SharedPreferences _prefs;

  SessionRepository(this._prefs);

  static const _kResumePrefix = 'dovo_resume_';
  static const _kResumeDurationPrefix = 'dovo_duration_';
  static const _kSubtitleDelayPrefix = 'dovo_sub_delay_';
  static const _kSubtitleChoicePrefix = 'dovo_sub_choice_';
  static const _kAudioDelayPrefix = 'dovo_audio_delay_';
  static const _kVideoAdjustPrefix = 'dovo_video_adjust_';
  static const _kVideoTransformPrefix = 'dovo_video_transform_';
  static const _kSubtitleStyle = 'dovo_subtitle_style';
  static const _kAudioFilter = 'dovo_audio_filter';
  static const _kGlobalVolume = 'dovo_global_volume';
  static const _kGlobalSpeed = 'dovo_global_speed';
  static const _kDoubleTapSeek = 'dovo_double_tap_seek_seconds';

  /// Every per-file key prefix (keyed by media id). [migrateMediaIds] and [moveMediaValues] both
  /// use this one list, so a new per-file value can't be left behind by either.
  static const _perFilePrefixes = [
    _kResumePrefix,
    _kResumeDurationPrefix,
    _kSubtitleDelayPrefix,
    _kSubtitleChoicePrefix,
    _kAudioDelayPrefix,
    _kVideoAdjustPrefix,
    _kVideoTransformPrefix,
  ];

  /// Choices for how far a double tap on either side of the video seeks.
  static const List<int> doubleTapSeekOptions = [5, 10, 15, 30];
  static const int defaultDoubleTapSeekSeconds = 10;

  /// Re-keys per-file values whose media id (a local path) [resolve] maps elsewhere, e.g.
  /// after iOS moved the app container. Returns how many values moved.
  Future<int> migrateMediaIds(String Function(String id) resolve) async {
    var moved = 0;
    for (final key in _prefs.getKeys().toList()) {
      final prefix = _perFilePrefixes.where(key.startsWith).firstOrNull;
      if (prefix == null) continue;
      final id = key.substring(prefix.length);
      final target = resolve(id);
      if (target == id) continue;
      final value = _prefs.get(key);
      if (!_prefs.containsKey('$prefix$target')) {
        if (value is int) await _prefs.setInt('$prefix$target', value);
        if (value is String) await _prefs.setString('$prefix$target', value);
        if (value is double) await _prefs.setDouble('$prefix$target', value);
      }
      await _prefs.remove(key);
      moved++;
    }
    return moved;
  }

  /// Moves every per-file value (resume point, its duration, delays, subtitle, colours, aspect ratio and zoom) of
  /// [fromId] to [toId], replacing what [toId] had (LNK-02: a saved link's resume point follows it
  /// to the Dovo copy). Returns how many values moved.
  Future<int> moveMediaValues(String fromId, String toId) async {
    if (fromId == toId) return 0;
    var moved = 0;
    for (final prefix in _perFilePrefixes) {
      final from = '$prefix$fromId';
      final value = _prefs.get(from);
      if (value == null) continue;
      final to = '$prefix$toId';
      if (value is int) await _prefs.setInt(to, value);
      if (value is String) await _prefs.setString(to, value);
      if (value is double) await _prefs.setDouble(to, value);
      await _prefs.remove(from);
      moved++;
    }
    return moved;
  }

  /// Removes every per-file value (resume point, delays, subtitle, colours, aspect ratio and zoom) of the
  /// media ids [forget] matches (their files were deleted). Returns how many values went.
  Future<int> forgetMediaWhere(bool Function(String mediaId) forget) async {
    var removed = 0;
    for (final key in _prefs.getKeys().toList()) {
      final prefix = _perFilePrefixes.where(key.startsWith).firstOrNull;
      if (prefix == null || !forget(key.substring(prefix.length))) continue;
      await _prefs.remove(key);
      removed++;
    }
    return removed;
  }

  /// Minimum watched time before recording a resume point.
  static const Duration minResumePosition = Duration(seconds: 1);

  /// Saves playback progress (or completion when [completed] or at EOF) for media ID.
  ///
  /// Finished items store `position == duration` so [getResumeInfo] reports `1.0` completed for
  /// playlists/folders while [getResumePosition] returns `null` so replaying starts from `0:00`.
  Future<void> saveResumePosition(
    String mediaId,
    Duration position,
    Duration duration, {
    bool completed = false,
  }) async {
    if ((completed || _isAtTrueEnd(position, duration)) && duration > Duration.zero) {
      await _prefs.setInt('$_kResumePrefix$mediaId', duration.inMilliseconds);
      await _prefs.setInt('$_kResumeDurationPrefix$mediaId', duration.inMilliseconds);
      return;
    }

    if (position >= minResumePosition) {
      await _prefs.setInt('$_kResumePrefix$mediaId', position.inMilliseconds);
      if (duration > Duration.zero) {
        await _prefs.setInt('$_kResumeDurationPrefix$mediaId', duration.inMilliseconds);
      }
    }
  }

  static bool _isAtTrueEnd(Duration position, Duration duration) {
    if (duration <= Duration.zero) return false;
    if (position >= duration) return true;
    final remaining = duration - position;
    return remaining <= const Duration(seconds: 1) &&
        position.inMilliseconds / duration.inMilliseconds >= 0.995;
  }

  /// Retrieve saved resume position (null if never saved or already completed).
  Duration? getResumePosition(String mediaId, Duration duration) {
    final ms = _prefs.getInt('$_kResumePrefix$mediaId');
    if (ms == null) return null;
    final pos = Duration(milliseconds: ms);
    final storedDurationMs = _prefs.getInt('$_kResumeDurationPrefix$mediaId') ?? 0;
    final total = duration > Duration.zero ? duration : Duration(milliseconds: storedDurationMs);
    if (total > Duration.zero && pos >= total) return null;
    return pos;
  }

  /// Saved position plus the duration known at save time (zero if never known), for
  /// "Continue watching" progress. Null when there is nothing to resume.
  ResumeInfo? getResumeInfo(String mediaId) {
    final ms = _prefs.getInt('$_kResumePrefix$mediaId');
    if (ms == null) return null;
    final durationMs = _prefs.getInt('$_kResumeDurationPrefix$mediaId') ?? 0;
    return ResumeInfo(position: Duration(milliseconds: ms), duration: Duration(milliseconds: durationMs));
  }

  Future<void> clearResumePosition(String mediaId) async {
    await _prefs.remove('$_kResumePrefix$mediaId');
    await _prefs.remove('$_kResumeDurationPrefix$mediaId');
  }

  /// Subtitle delay sync per media
  Future<void> saveSubtitleDelay(String mediaId, Duration delay) async {
    await _prefs.setInt('$_kSubtitleDelayPrefix$mediaId', delay.inMilliseconds);
  }

  Duration getSubtitleDelay(String mediaId) {
    final ms = _prefs.getInt('$_kSubtitleDelayPrefix$mediaId');
    return ms != null ? Duration(milliseconds: ms) : Duration.zero;
  }

  /// The subtitle chosen for a media (Off or a track), restored when it opens again.
  Future<void> saveSubtitleChoice(String mediaId, SubtitleChoice choice) async {
    await _prefs.setString(
      '$_kSubtitleChoicePrefix$mediaId',
      jsonEncode(choice.isOff ? const {'off': true} : {'id': choice.id, if (choice.language != null) 'lang': choice.language}),
    );
  }

  /// The subtitle chosen for [mediaId], or null when none was (the file's and the device's
  /// defaults apply).
  SubtitleChoice? getSubtitleChoice(String mediaId) {
    final raw = _prefs.getString('$_kSubtitleChoicePrefix$mediaId');
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      if (json['off'] == true) return const SubtitleChoice.off();
      final id = json['id'];
      final lang = json['lang'];
      return id is String ? SubtitleChoice.track(id, language: lang is String ? lang : null) : null;
    } on FormatException {
      return null;
    }
  }

  /// Audio delay sync per media
  Future<void> saveAudioDelay(String mediaId, Duration delay) async {
    await _prefs.setInt('$_kAudioDelayPrefix$mediaId', delay.inMilliseconds);
  }

  Duration getAudioDelay(String mediaId) {
    final ms = _prefs.getInt('$_kAudioDelayPrefix$mediaId');
    return ms != null ? Duration(milliseconds: ms) : Duration.zero;
  }

  /// Video color adjustments per media
  Future<void> saveVideoAdjust(String mediaId, VideoAdjust adjust) async {
    await _prefs.setString('$_kVideoAdjustPrefix$mediaId', jsonEncode(adjust.toJson()));
  }

  VideoAdjust getVideoAdjust(String mediaId) {
    final raw = _prefs.getString('$_kVideoAdjustPrefix$mediaId');
    if (raw == null) return VideoAdjust.normal;
    try {
      return VideoAdjust.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return VideoAdjust.normal;
    }
  }

  /// Aspect ratio and zoom (the view transform) per media; the normal one is not stored.
  Future<void> saveVideoTransform(String mediaId, VideoTransform transform) async {
    if (transform.isNormal) {
      await _prefs.remove('$_kVideoTransformPrefix$mediaId');
      return;
    }
    await _prefs.setString('$_kVideoTransformPrefix$mediaId', jsonEncode(transform.toJson()));
  }

  VideoTransform getVideoTransform(String mediaId) {
    final raw = _prefs.getString('$_kVideoTransformPrefix$mediaId');
    if (raw == null) return VideoTransform.normal;
    try {
      return VideoTransform.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return VideoTransform.normal;
    }
  }

  /// Global subtitle style (font, size, colours, outline, box, position).
  Future<void> saveSubtitleStyle(SubtitleStyle style) async {
    await _prefs.setString(_kSubtitleStyle, jsonEncode(style.toJson()));
  }

  SubtitleStyle getSubtitleStyle() {
    final raw = _prefs.getString(_kSubtitleStyle);
    if (raw == null) return SubtitleStyle.normal;
    try {
      return SubtitleStyle.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return SubtitleStyle.normal;
    }
  }

  /// Global audio filter: the 10-band equalizer (and so its preset), night mode, loudness.
  Future<void> saveAudioFilter(AudioFilter filter) async {
    await _prefs.setString(_kAudioFilter, jsonEncode(filter.toJson()));
  }

  AudioFilter getAudioFilter() {
    final raw = _prefs.getString(_kAudioFilter);
    if (raw == null) return const AudioFilter();
    try {
      return AudioFilter.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const AudioFilter();
    }
  }

  /// Global volume setting
  Future<void> saveGlobalVolume(double volume) async {
    await _prefs.setDouble(_kGlobalVolume, volume);
  }

  double getGlobalVolume() {
    return _prefs.getDouble(_kGlobalVolume) ?? 100.0;
  }

  /// Global playback speed
  Future<void> saveGlobalSpeed(double speed) async {
    await _prefs.setDouble(_kGlobalSpeed, speed);
  }

  double getGlobalSpeed() {
    return _prefs.getDouble(_kGlobalSpeed) ?? 1.0;
  }

  /// Seconds a double tap on the left or right of the video seeks back or forward.
  int getDoubleTapSeekSeconds() {
    final seconds = _prefs.getInt(_kDoubleTapSeek);
    return seconds != null && seconds > 0 ? seconds : defaultDoubleTapSeekSeconds;
  }

  Future<void> saveDoubleTapSeekSeconds(int seconds) async {
    await _prefs.setInt(_kDoubleTapSeek, seconds);
  }
}
