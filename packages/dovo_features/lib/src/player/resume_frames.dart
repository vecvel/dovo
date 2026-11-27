// OWNER: LNK-01 (docs/v1.2/player/LINK_VIDEOS.md: resume-frame thumbnails)
//
// The frame on screen when playback stopped, saved per media so Continue watching shows where the
// viewer left off: links (which have no library thumbnail) and local files alike.
//
// * Files: `<Application Support>/dovo/resume_frames/<sha256 of the media's pathOrUri>.jpg`, at
//   most 640 px on the longest side, JPEG at about 80 %. The app root marks the folder excluded
//   from backups and lists it with the Storage tool's caches.
// * One write in flight per media; a write goes through part files renamed into place, so a
//   crash never leaves half a frame under a name.
// * At most [ResumeFrameStore.maxFiles] frames; the oldest go first.
// * [ResumeFrameCapturer] decides when a capture is worth it (something decoded, the video track
//   on, at least 2 s in) and asks the engine for the picture without subtitles.
//
// No network. Nothing here logs names, paths or URLs (rule 30).

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_library_native/dovo_library_native.dart'
    show NativeThumbnailFormat, NativeThumbnailMode, ThumbnailGenerator;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The open resume-frame store, or null where the app root wires none (then nothing is captured
/// and the cards show their library thumbnails or placeholders).
final resumeFrameStoreProvider = Provider<ResumeFrameStore?>((ref) => null);

/// Turns a captured picture (PNG or JPEG bytes in a file) into the stored JPEG.
abstract interface class ResumeFrameEncoder {
  /// Writes [sourcePath] to [outputPath] as JPEG at most [maxSide] px on its longest side at
  /// [quality] (0–1). False when it could not.
  Future<bool> encode({
    required String sourcePath,
    required String outputPath,
    required int maxSide,
    required double quality,
  });
}

/// [ResumeFrameEncoder] over the platform thumbnailer (ImageIO on Apple): scaled to fit, JPEG.
final class NativeResumeFrameEncoder implements ResumeFrameEncoder {
  /// An encoder over [generator] (the plugin's `NativeThumbnails`).
  NativeResumeFrameEncoder(this._generator);

  final ThumbnailGenerator _generator;
  int _requests = 0;

  @override
  Future<bool> encode({
    required String sourcePath,
    required String outputPath,
    required int maxSide,
    required double quality,
  }) async {
    try {
      final out = await _generator.mediaThumbnail(
        requestId: 'resume-frame-${_requests++}',
        source: sourcePath,
        width: maxSide,
        height: maxSide,
        outputPath: outputPath,
        mode: NativeThumbnailMode.fit,
        format: NativeThumbnailFormat.jpeg,
        quality: quality,
        // A frame of the video: its baked-in black bars are trimmed, so the card's cover fills.
        trimBorders: true,
      );
      return out.format == NativeThumbnailFormat.jpeg;
    } on Object {
      return false;
    }
  }
}

/// A stored frame: its file and when it was written (the image key, so a new capture shows at
/// once instead of a cached older picture).
@immutable
final class ResumeFrame {
  /// The frame at [path], written at [modified].
  const ResumeFrame({required this.path, required this.modified});

  /// The JPEG file.
  final String path;

  /// The file's modification time.
  final DateTime modified;

  @override
  bool operator ==(Object other) => other is ResumeFrame && other.path == path && other.modified == modified;

  @override
  int get hashCode => Object.hash(path, modified);

  // Never prints the path (rule 30).
  @override
  String toString() => 'ResumeFrame(${modified.millisecondsSinceEpoch})';
}

/// The resume frames on disk, one per media (keyed by the SHA-256 of its `pathOrUri`).
final class ResumeFrameStore {
  /// A store at [root] (see [rootIn]); call [open] before use.
  ResumeFrameStore({
    required this.root,
    required ResumeFrameEncoder encoder,
    this.maxFiles = defaultMaxFiles,
    this.maxSide = defaultMaxSide,
    this.quality = defaultQuality,
  }) : _encoder = encoder;

  /// Default cap on stored frames.
  static const int defaultMaxFiles = 200;

  /// Default longest side in pixels.
  static const int defaultMaxSide = 640;

  /// Default JPEG quality.
  static const double defaultQuality = 0.8;

  /// The frames folder under the application-support directory [supportDir].
  static String rootIn(String supportDir) {
    final sep = Platform.pathSeparator;
    final base = supportDir.endsWith(sep) ? supportDir.substring(0, supportDir.length - 1) : supportDir;
    return [base, 'dovo', 'resume_frames'].join(sep);
  }

  /// The file name of [pathOrUri]'s frame: the hex SHA-256 of its UTF-8 bytes, `.jpg`.
  static String fileNameFor(String pathOrUri) => '${sha256.convert(utf8.encode(pathOrUri))}.jpg';

  static final RegExp _frameName = RegExp(r'^[0-9a-f]{64}\.jpg$');

  /// The folder.
  final String root;

  /// Frames kept at most; a write past it deletes the oldest.
  final int maxFiles;

  /// Longest side of a stored frame, in pixels.
  final int maxSide;

  /// JPEG quality (0–1).
  final double quality;

  final ResumeFrameEncoder _encoder;
  final Set<String> _writing = {};
  final ValueNotifier<int> _changes = ValueNotifier<int>(0);
  int _parts = 0;

  /// Bumped whenever a frame is written or removed; the Home rebuilds its cards on it.
  ValueListenable<int> get changes => _changes;

  /// Creates the folder, removes part files a previous run left behind and marks the folder
  /// excluded from backups through [excludeFromBackup] (failures there are ignored).
  Future<void> open({Future<void> Function(String path)? excludeFromBackup}) async {
    final dir = Directory(root);
    await dir.create(recursive: true);
    if (excludeFromBackup != null) {
      try {
        await excludeFromBackup(root);
      } on Object {
        // The frames are cheap to make again; a backup holding them does no harm.
      }
    }
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && _baseName(entity.path).startsWith('.')) await _deleteQuietly(entity.path);
      }
    } on FileSystemException {
      // Unreadable folder: writes will fail quietly too.
    }
  }

  /// Where [pathOrUri]'s frame lives (whether or not it exists).
  String pathFor(String pathOrUri) => _join(fileNameFor(pathOrUri));

  /// [pathOrUri]'s frame, or null when there is none.
  ResumeFrame? lookup(String pathOrUri) {
    final path = pathFor(pathOrUri);
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file || stat.size == 0) return null;
      return ResumeFrame(path: path, modified: stat.modified);
    } on Object {
      return null;
    }
  }

  /// Whether a write for [pathOrUri] is running.
  bool isWriting(String pathOrUri) => _writing.contains(fileNameFor(pathOrUri));

  /// Stores [bytes] (the engine's PNG or JPEG picture) as [pathOrUri]'s frame. False when skipped
  /// (a write for it is already running) or when it failed; the previous frame then stays.
  Future<bool> save(String pathOrUri, Uint8List bytes) async {
    if (bytes.isEmpty) return false;
    final name = fileNameFor(pathOrUri);
    if (!_writing.add(name)) return false;
    final id = _parts++;
    final source = _join('.$name.$id.${_isPng(bytes) ? 'png' : 'jpg'}');
    final part = _join('.$name.$id.part.jpg');
    try {
      await Directory(root).create(recursive: true);
      await File(source).writeAsBytes(bytes, flush: true);
      final ok = await _encoder.encode(sourcePath: source, outputPath: part, maxSide: maxSide, quality: quality);
      if (!ok || !await File(part).exists()) return false;
      await File(part).rename(_join(name));
      await _enforceCap();
      _changes.value++;
      return true;
    } on Object {
      return false;
    } finally {
      await _deleteQuietly(source);
      await _deleteQuietly(part);
      _writing.remove(name);
    }
  }

  /// Deletes [pathOrUri]'s frame. Never throws.
  Future<void> remove(String pathOrUri) => removeAll([pathOrUri]);

  /// Deletes the frames of [pathOrUris]. Never throws.
  Future<void> removeAll(Iterable<String> pathOrUris) async {
    var removed = false;
    for (final pathOrUri in pathOrUris) {
      removed = await _deleteQuietly(pathFor(pathOrUri)) || removed;
    }
    if (removed) _changes.value++;
  }

  /// Deletes every frame except those of [pathOrUris] and those being written (the items still in
  /// Continue watching). Never throws.
  Future<void> retainOnly(Iterable<String> pathOrUris) async {
    final keep = {for (final p in pathOrUris) fileNameFor(p), ..._writing};
    var removed = false;
    for (final file in await _frames()) {
      final name = _baseName(file.path);
      if (!keep.contains(name)) removed = await _deleteQuietly(file.path) || removed;
    }
    if (removed) _changes.value++;
  }

  /// Moves [from]'s frame to [to] (e.g. a saved link now playing from its library file). False
  /// when [from] has no frame.
  Future<bool> move(String from, String to) async {
    if (from == to) return lookup(from) != null;
    final source = File(pathFor(from));
    try {
      if (!await source.exists()) return false;
      await source.rename(pathFor(to));
      _changes.value++;
      return true;
    } on Object {
      return false;
    }
  }

  /// Tells listeners that frames may have gone behind the store's back (the Storage tool's clear).
  void notifyChanged() => _changes.value++;

  /// Stops notifying.
  void dispose() => _changes.dispose();

  Future<void> _enforceCap() async {
    final frames = await _frames();
    if (frames.length <= maxFiles) return;
    final dated = <(File, DateTime)>[];
    for (final file in frames) {
      try {
        dated.add((file, (await file.stat()).modified));
      } on Object {
        // Gone meanwhile.
      }
    }
    dated.sort((a, b) => a.$2.compareTo(b.$2));
    for (final (file, _) in dated.take(dated.length - maxFiles)) {
      await _deleteQuietly(file.path);
    }
  }

  Future<List<File>> _frames() async {
    final dir = Directory(root);
    final out = <File>[];
    try {
      if (!await dir.exists()) return out;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && _frameName.hasMatch(_baseName(entity.path))) out.add(entity);
      }
    } on FileSystemException {
      // Unreadable: nothing to trim.
    }
    return out;
  }

  String _join(String name) {
    final sep = Platform.pathSeparator;
    return root.endsWith(sep) ? '$root$name' : '$root$sep$name';
  }

  static String _baseName(String path) {
    final i = path.lastIndexOf(Platform.pathSeparator);
    return i < 0 ? path : path.substring(i + 1);
  }

  static bool _isPng(Uint8List bytes) =>
      bytes.length >= 4 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47;

  static Future<bool> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      await file.delete();
      return true;
    } on Object {
      return false;
    }
  }
}

/// Why [ResumeFrameCapturer] skips a capture.
enum ResumeFrameSkip {
  /// No store is wired, or nothing is open.
  nothingOpen,

  /// Nothing is decoded yet (loading, idle, failed, no length or no video track).
  notDecoded,

  /// The video track is off (audio-only background play): a black frame must not replace a good one.
  videoOff,

  /// Under [ResumeFrameCapturer.minPosition] in.
  tooEarly,
}

/// Whether a frame of [state] is worth saving at [position] (default: the state's position); null
/// when it is, else why not. [videoHidden] is the player's own "video track dropped for the
/// background" mark, set before the engine reports the track off.
ResumeFrameSkip? resumeFrameSkipReason(PlayerState state, {Duration? position, bool videoHidden = false}) {
  if (state.currentMediaRef == null) return ResumeFrameSkip.nothingOpen;
  final decoded = switch (state.status) {
    PlaybackStatus.playing || PlaybackStatus.paused || PlaybackStatus.buffering || PlaybackStatus.ended => true,
    PlaybackStatus.idle || PlaybackStatus.loading || PlaybackStatus.error => false,
  };
  if (!decoded || state.duration <= Duration.zero || state.tracks.videoTracks.isEmpty) return ResumeFrameSkip.notDecoded;
  if (videoHidden || state.tracks.selectedVideoTrackId == 'no') return ResumeFrameSkip.videoOff;
  if ((position ?? state.position) < ResumeFrameCapturer.minPosition) return ResumeFrameSkip.tooEarly;
  return null;
}

/// Saves the frame on screen into the [ResumeFrameStore] when the player pauses, is left, or the
/// app goes to the background.
final class ResumeFrameCapturer {
  /// A capturer reading pictures from [engine] into [store] (null: never captures). [keyOf] names
  /// the media a frame is stored under (default its `pathOrUri`); the player passes the saved copy
  /// of a link still playing after Save to Dovo finished (LNK-02).
  ResumeFrameCapturer({required PlaybackEngine engine, required ResumeFrameStore? store, String Function(MediaRef media)? keyOf})
      : _engine = engine,
        _store = store,
        _keyOf = keyOf;

  /// Frames from earlier than this are not saved (the opening seconds say little).
  static const Duration minPosition = Duration(seconds: 2);

  final PlaybackEngine _engine;
  final ResumeFrameStore? _store;
  final String Function(MediaRef media)? _keyOf;

  /// The media and position of the last saved frame; the same one again is skipped.
  (String, Duration)? _last;

  /// Captures [state]'s frame when [resumeFrameSkipReason] allows it. Never throws; true when a
  /// frame was saved. The engine is asked at once (before the caller turns the video off).
  Future<bool> capture(PlayerState state, {Duration? position, bool videoHidden = false}) async {
    final store = _store;
    final media = state.currentMediaRef;
    if (store == null || media == null) return false;
    final at = position ?? state.position;
    if (resumeFrameSkipReason(state, position: at, videoHidden: videoHidden) != null) return false;
    String key;
    try {
      key = _keyOf?.call(media) ?? media.pathOrUri;
    } on Object {
      key = media.pathOrUri;
    }
    final last = _last;
    if (last != null && last.$1 == key && (last.$2 - at).abs() < const Duration(milliseconds: 500) && store.lookup(key) != null) {
      return false;
    }
    if (store.isWriting(key)) return false;
    try {
      final bytes = await _engine.screenshot(includeSubtitles: false);
      if (bytes == null || bytes.isEmpty) return false;
      final saved = await store.save(key, bytes);
      if (saved) _last = (key, at);
      return saved;
    } on Object {
      return false;
    }
  }
}
