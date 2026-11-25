// The whole Pigeon surface of dovo_avplayer (hybrid player, owner 2026-11-23). Regenerate from the
// package root (Mac only) with
//
//   dart run pigeon --input pigeons/avplayer_api.dart
//
// and commit the generated Dart and Swift. Conventions:
//
// - One native player per `playerId` (from [AvPlayerHostApi.create]); the Dart engine owns it and
//   disposes it. Every call on an unknown id is a no-op that replies successfully.
// - Times are integer milliseconds. Volumes are 0.0–1.0 (the Dart engine maps its 0–300 % scale;
//   above 100 % stays at 1.0, AVPlayer has no boost). Rates are AVPlayer rates (0.5–2.0 typical,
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
  dartOut: 'lib/src/pigeon/avplayer_api.g.dart',
  swiftOut: 'ios/Classes/Glue/AvPlayerApi.g.swift',
  dartPackageName: 'dovo_avplayer',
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
}

/// One audio, subtitle (legible) or video track.
class AvTrackMsg {
  AvTrackMsg({required this.id, required this.kind, required this.selected, this.title, this.language});

  /// Stable within the item: the media-selection option index as a string.
  String id;

  /// `audio`, `subtitle` or `video`.
  String kind;
  bool selected;
  String? title;
  String? language;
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

  /// `unsupported` (hand over to libmpv), `network`, `decode` or `other`, with debug text.
  String? errorCode;
  String? errorMessage;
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
}

@FlutterApi()
abstract class AvPlayerFlutterApi {
  void onState(AvStateMsg state);

  /// A rewrap job's progress, 0–1.
  void onRewrapProgress(String jobId, double fraction);
}
