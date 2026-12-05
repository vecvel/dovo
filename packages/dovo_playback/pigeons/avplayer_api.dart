// The whole Pigeon surface of dovo_playback (hybrid player, owner 2026-11-23). Regenerate from the
// package root (Mac only) with
//
//   dart run pigeon --input pigeons/avplayer_api.dart
//
// and commit the generated Dart and Swift. Conventions:
//
// - One native player per `playerId` (from [AvPlayerHostApi.create]); the Dart engine owns it and
//   disposes it. Every call on an unknown id is a no-op that replies successfully.
// - Times are integer milliseconds. Volumes are 0.0–3.0 (the Dart engine's 0–300 % scale; AVPlayer stops at
//   1.0, the native engine boosts up to 3.0 with a limiter). Rates are AVPlayer rates (0.5–2.0 typical,
//   the native side clamps to what the item supports).
// - The native side pushes [AvStateMsg] through [AvPlayerFlutterApi.onState]: at once after every
//   change (status, tracks, size, PiP, AirPlay, rate, errors) and every 250 ms while playing. A state
//   always carries the whole picture, so Dart never merges partial updates.
// - Platform views: `dovo/avplayer_surface` (creation params {playerId: int, gravity: String})
//   hosts the player's AVPlayerLayer (PiP's source); `dovo/airplay_button` (creation params
//   {tint: int ARGB}) is an AVRoutePickerView.
// - Nothing is logged with a URL, a path, a title or a track name (rule 30).

import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(PigeonOptions(
  dartOut: 'lib/src/platform/pigeon/avplayer_api.g.dart',
  swiftOut: 'ios/Classes/Glue/AvPlayerApi.g.swift',
  dartPackageName: 'dovo_playback',
))

/// Whether AVFoundation can play a URL, decided natively (AVURLAsset `isPlayable`, no protected
/// content) before the hybrid engine routes to AVPlayer.
class AvCanPlayResult {
  AvCanPlayResult({required this.playable, required this.hasVideo, required this.hasAudio, this.reason});

  bool playable;
  bool hasVideo;
  bool hasAudio;

  /// Debug text when not playable (no URL in it).
  String? reason;
}

/// What to open.
class AvOpenRequest {
  AvOpenRequest({
    required this.url,
    required this.isLocalFile,
    required this.autoplay,
    required this.volume,
    required this.muted,
    required this.rate,
    this.startMs,
    this.title,
    this.artist,
    this.nativeFallback,
    this.forceNative,
    this.headers,
  });

  /// A `file://` URL or an http(s) URL (HLS included).
  String url;
  bool isLocalFile;
  bool autoplay;
  double volume;
  bool muted;
  double rate;
  int? startMs;

  /// For the Now Playing card while in PiP / AirPlay (never logged).
  String? title;
  String? artist;

  /// An MP4 / MOV that AVPlayer refuses opens in the native engine instead of failing as
  /// unsupported (the native engine is on).
  bool? nativeFallback;

  /// Plays in the native engine whatever the extension (the iOS player without libmpv: every file
  /// AVPlayer can't play, and every setting AVPlayer can't apply, goes here). The native readers
  /// detect the container from the bytes.
  bool? forceNative;

  /// HTTP request headers for a link (cookies, referer, user agent, authorization); the native
  /// engine sends them with every range request.
  Map<String, String>? headers;
}

/// The audio processing the native engine applies after decoding (the libmpv audio filters'
/// replacement): a 10-band equalizer, dynamic range compression and loudness normalization, and the
/// output downmix.
class AvAudioFilterMsg {
  AvAudioFilterMsg({
    required this.bandFrequencies,
    required this.bandGainsDb,
    required this.nightMode,
    required this.loudnessNormalization,
    required this.downmix,
  });
  List<int> bandFrequencies;
  List<double> bandGainsDb;
  bool nightMode;
  bool loudnessNormalization;

  /// `auto`, `stereo`, `mono` or `5.1`.
  String downmix;
}

/// Picture adjustments, each -100…100 with 0 neutral.
class AvVideoAdjustMsg {
  AvVideoAdjustMsg({
    required this.brightness,
    required this.contrast,
    required this.saturation,
    required this.gamma,
    required this.hue,
  });
  double brightness;
  double contrast;
  double saturation;
  double gamma;
  double hue;
}

/// How the native engine draws text subtitles (colors are ARGB).
class AvSubtitleStyleMsg {
  AvSubtitleStyleMsg({
    required this.fontFamily,
    required this.fontSize,
    required this.fontColor,
    required this.borderColor,
    required this.borderSize,
    required this.backgroundColor,
    required this.shadowOffset,
    required this.verticalPosition,
    required this.scale,
    required this.overrideAss,
  });
  String fontFamily;
  double fontSize;
  int fontColor;
  int borderColor;
  double borderSize;
  int backgroundColor;
  double shadowOffset;

  /// 0–100, 100 = bottom.
  int verticalPosition;
  double scale;

  /// Whether the style replaces an ASS subtitle's own styling too.
  bool overrideAss;
}

/// One audio, subtitle (legible) or video track.
class AvTrackMsg {
  AvTrackMsg({
    required this.id,
    required this.kind,
    required this.selected,
    this.title,
    this.language,
    this.languageName,
    this.channelLayout,
    this.isForced,
    this.characteristics,
  });

  /// Stable within the item: the media-selection option index as a string.
  String id;

  /// `audio`, `subtitle` or `video`.
  String kind;
  bool selected;
  String? title;
  String? language;

  /// Dynamic OS-localized display name for [language] (null when missing/und/mul/zxx/mis).
  String? languageName;

  /// Audio channel layout qualifier (`5.1`, `Stereo`, `Mono`).
  String? channelLayout;

  /// Forced subtitle track.
  bool? isForced;

  /// Non-title accessibility qualifiers (`Audio Description`, `SDH`).
  List<String>? characteristics;
}

/// The whole state of one native player.
class AvStateMsg {
  AvStateMsg({
    required this.playerId,
    required this.status,
    required this.positionMs,
    required this.durationMs,
    required this.bufferedMs,
    required this.rate,
    required this.volume,
    required this.muted,
    required this.width,
    required this.height,
    required this.isLive,
    required this.pipPossible,
    required this.pipActive,
    required this.externalPlaybackActive,
    required this.tracks,
    this.externalRouteName,
    this.errorCode,
    this.errorMessage,
    this.info,
    this.chapters,
  });

  int playerId;

  /// `idle`, `loading`, `ready`, `playing`, `paused`, `buffering`, `ended` or `failed`.
  String status;
  int positionMs;
  int durationMs;
  int bufferedMs;
  double rate;
  double volume;
  bool muted;

  /// Presentation size in pixels (0 until known or for audio).
  int width;
  int height;
  bool isLive;

  /// Picture in Picture can start now (supported, a surface is attached, the item is ready).
  bool pipPossible;
  bool pipActive;

  /// Playing on an AirPlay device; [externalRouteName] is its name.
  bool externalPlaybackActive;
  String? externalRouteName;
  List<AvTrackMsg> tracks;

  /// `unsupported` (hand over to libmpv), `network`, `decode`, `encrypted` (a disc whose streams
  /// are still encrypted: never handed over) or `other`, with debug text.
  String? errorCode;
  String? errorMessage;

  /// What the open file is and how it plays (the player's statistics); null before it loads.
  AvMediaInfoMsg? info;

  /// The file's chapters in time order (a Blu-ray playlist's marks); null when it has none.
  List<AvChapterMsg>? chapters;
}

/// One chapter: where it starts and its name, when the file gives one.
class AvChapterMsg {
  AvChapterMsg({required this.startMs, this.title});
  int startMs;
  String? title;
}

/// The open file's formats and how they are decoded, for the statistics view. Names are plain
/// ("HEVC Main 10", "E-AC-3", "5.1", "BT.2020", "PQ (HDR10)"); null when unknown.
class AvMediaInfoMsg {
  AvMediaInfoMsg({
    this.container,
    this.videoCodec,
    this.audioCodec,
    this.audioChannels,
    this.audioSampleRate,
    this.colorSpace,
    this.primaries,
    this.transfer,
    this.bitDepth,
    this.decoder,
    required this.fps,
    required this.videoBitrateKbps,
    required this.audioBitrateKbps,
    required this.droppedFrames,
  });
  String? container;
  String? videoCodec;
  String? audioCodec;
  String? audioChannels;
  int? audioSampleRate;
  String? colorSpace;
  String? primaries;
  String? transfer;
  String? bitDepth;
  String? decoder;
  double fps;
  double videoBitrateKbps;
  double audioBitrateKbps;
  int droppedFrames;
}

/// MKV / WebM → MP4 without re-encoding the picture (the native engine's rewrap writer:
/// editor import, Save as MP4, Save to Photos).
class RewrapRequest {
  RewrapRequest({required this.jobId, required this.inputPath, required this.outputPath});

  /// Chosen by Dart; progress arrives with it ([AvPlayerFlutterApi.onRewrapProgress]).
  String jobId;
  String inputPath;
  String outputPath;
}

class RewrapResult {
  RewrapResult({required this.ok, this.errorCode, required this.durationMs, required this.width, required this.height});

  bool ok;

  /// `unsupported`, `read`, `write` or `cancelled` when not [ok].
  String? errorCode;
  int durationMs;
  int width;
  int height;
}

@HostApi()
abstract class AvPlayerHostApi {
  /// With [nativeFallback], an MP4 / MOV that AVFoundation refuses is asked of the native engine
  /// (its own MP4 reader) before the answer is no.
  @async
  AvCanPlayResult canPlay(String url, bool nativeFallback);

  /// A new native player; returns its id.
  int create();

  @async
  void open(int playerId, AvOpenRequest request);

  void play(int playerId);
  void pause(int playerId);

  /// [exact] seeks with zero tolerance; otherwise to the nearest keyframe (fast).
  @async
  void seek(int playerId, int positionMs, bool exact);

  void setRate(int playerId, double rate);
  void setVolume(int playerId, double volume);
  void setMuted(int playerId, bool muted);

  /// `aspect` (fit), `fill` (stretch) or `cover` (crop).
  void setGravity(int playerId, String gravity);

  /// The player's controls cover the bottom [bottom] points of the screen (0: hidden). The native
  /// engine's subtitles move up out from under them over [animationMs], the controls' fade.
  void setControlsInset(int playerId, double bottom, int animationMs);

  /// [kind] `audio` or `subtitle`; a null [trackId] turns subtitles off (audio ignores null).
  void selectTrack(int playerId, String kind, String? trackId);

  /// Steps [count] frames (negative backwards) while paused.
  void stepFrames(int playerId, int count);

  /// The current frame as PNG, or null.
  @async
  Uint8List? snapshot(int playerId);

  bool isPipSupported();
  void startPip(int playerId);
  void stopPip(int playerId);

  /// Starts PiP automatically when the app goes to the background while playing.
  void setAutoPip(int playerId, bool enabled);

  void setAllowsExternalPlayback(int playerId, bool allowed);

  void stop(int playerId);
  void dispose(int playerId);

  /// Whether the native engine reads [path] and can rewrap it to MP4.
  @async
  bool canRewrap(String path);

  /// Rewraps [request.inputPath] to [request.outputPath] (a `.part` file renamed when complete).
  @async
  RewrapResult rewrap(RewrapRequest request);

  void cancelRewrap(String jobId);

  /// Writes a frame of the video at [path] (about a tenth of the way in, at most 30 s), scaled so its
  /// longer side is at most [maxPixels], as PNG to [outputPath]; false when none could be read. Any
  /// container the native readers know, for thumbnails AVFoundation can't make.
  @async
  bool grabFrame(String path, int maxPixels, String outputPath);

  /// Native engine only (AVPlayer files are reopened there first): audio played [delayMs] later
  /// (negative: earlier) than the picture.
  void setAudioDelay(int playerId, int delayMs);

  /// Native engine only: subtitles shown [delayMs] later (negative: earlier).
  void setSubtitleDelay(int playerId, int delayMs);

  /// Native engine only: the audio processing chain.
  void setAudioFilter(int playerId, AvAudioFilterMsg filter);

  /// Native engine only: picture adjustments.
  void setVideoAdjust(int playerId, AvVideoAdjustMsg adjust);

  /// Native engine only: deinterlacing forced on (otherwise automatic from the stream's flags).
  void setDeinterlace(int playerId, bool on);

  /// Native engine only: the text-subtitle style.
  void setSubtitleStyle(int playerId, AvSubtitleStyleMsg style);

  /// Native engine only: [trackId] as the secondary subtitle at the top of the picture (null:
  /// none).
  void setSecondarySubtitle(int playerId, String? trackId);

  /// Native engine only: loads a subtitle file and selects it; false when it can't be read.
  @async
  bool addSubtitleFile(int playerId, String path);
}

@FlutterApi()
abstract class AvPlayerFlutterApi {
  void onState(AvStateMsg state);

  /// Picture in Picture was asked to return to the player UI (the user tapped restore).
  void onRestorePip(int playerId);

  /// A rewrap job's progress, 0–1.
  void onRewrapProgress(String jobId, double fraction);
}
