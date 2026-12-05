// OWNER: HOM-04
//
// The thumbnail service of the Files & Media Home (ARCH v1.2 V2-28, V2-104; BUILD_PLAN HOM-04):
// one cache for the library, documents and the Home grid with three tiers — the 64 MB memory LRU
// of decoded images, the disk cache keyed by item id + modification time + size class, and the
// native thumbnailers (PhotoKit / Quick Look on Apple, MediaStore / ThumbnailUtils on Android).
//
// * Coalescing: every request for one key shares one job; the job runs once.
// * Cancellation: a [ThumbHandle] is cancelled when its cell leaves the viewport; a job whose
//   handles are all cancelled leaves the queue, or has its native request cancelled when running.
// * Scheduling: at most [maxConcurrent] jobs run; the queue is newest-first, so after a fling the
//   cells now on screen are served before the ones flung past.
// * Failures (corrupt file, unsupported source, iCloud-only asset) are remembered for the session,
//   so a cell scrolling back does not ask again; the cell shows its type icon. A video frame the
//   fallback could not grab is often transient (the native engine was busy with an import or
//   playback and timed out), so that failure expires: it is retried after a backoff
//   ([fallbackRetryDelays]), then remembered for the rest of the session. Nothing is remembered
//   across app starts.
// * Format fallback: a freshly generated non-JPEG thumbnail (HEIC) that the engine cannot decode
//   is regenerated as JPEG, and the session asks JPEG from then on (V2-28).
// * Prefetch: [updatePrefetch] moves the native window (`PHCachingImageManager`) for `ph:` items.
//
// Nothing here logs ids, names or paths (rule 30).

import 'dart:async';
import 'dart:collection';
import 'dart:io' show File;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'package:dovo_library/native.dart';

import 'thumb_disk_cache.dart';
import 'thumb_key.dart';
import 'thumb_memory_cache.dart';

/// Decodes an encoded thumbnail file.
abstract interface class ThumbDecoder {
  /// The decoded image of the file at [path]; throws when it does not decode.
  Future<ThumbBitmap> decode(String path);
}

/// The `dart:ui` decoder (the engine sniffs JPEG, PNG, WebP, and HEIC where the platform codec
/// has it).
final class UiThumbDecoder implements ThumbDecoder {
  /// The decoder.
  const UiThumbDecoder();

  @override
  Future<ThumbBitmap> decode(String path) async {
    final bytes = await File(path).readAsBytes();
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final codec = await ui.instantiateImageCodecFromBuffer(buffer);
    try {
      final frame = await codec.getNextFrame();
      return UiThumbBitmap(frame.image);
    } finally {
      codec.dispose();
    }
  }
}

/// The format the disk cache stores on [platform] (V2-28): WebP on Android, HEIC on iOS (the
/// platform writes JPEG before iOS 17), JPEG elsewhere.
///
/// V2-28's [VERIFY: HOM-04] for iOS: `test/v12/thumbs/heic_decode_ios_check.dart` asks the real
/// Apple thumbnailer for a HEIC and decodes it through [UiThumbDecoder] on a hosted iOS Simulator;
/// it passed on iOS 26.5 (iPhone 16, Flutter 3.44, 2026-10-22: HEIC written, decoded 384 x 384).
/// Should an engine still fail to read a HEIC, [ThumbnailService] regenerates it as JPEG and asks
/// JPEG for the rest of the session instead of failing the thumbnail.
NativeThumbnailFormat thumbnailFormatFor(TargetPlatform platform) => switch (platform) {
      TargetPlatform.android => NativeThumbnailFormat.webp,
      TargetPlatform.iOS => NativeThumbnailFormat.heic,
      _ => NativeThumbnailFormat.jpeg,
    };

/// A caller's interest in one thumbnail. Cancel it when the cell goes away.
final class ThumbHandle {
  ThumbHandle._(this._job);

  /// A handle that is already complete with [bitmap] (a memory hit or a known failure).
  ThumbHandle._done(ThumbBitmap? bitmap) : _job = null {
    _completer.complete(bitmap?.clone());
  }

  final _ThumbJob? _job;
  final Completer<ThumbBitmap?> _completer = Completer<ThumbBitmap?>();
  bool _cancelled = false;

  /// A clone of the decoded thumbnail the caller owns (dispose it), or null on failure or cancel.
  Future<ThumbBitmap?> get result => _completer.future;

  /// True after [cancel].
  bool get isCancelled => _cancelled;

  /// Drops the interest; [result] completes with null if it has not completed.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _job?.detach(this);
    if (!_completer.isCompleted) _completer.complete(null);
  }

  void _deliver(ThumbBitmap? b) {
    if (_completer.isCompleted) return;
    _completer.complete(_cancelled ? null : b?.clone());
  }
}

enum _JobState { queued, running, done }

final class _ThumbJob {
  _ThumbJob(this.service, this.request);

  final ThumbnailService service;
  final ThumbRequest request;
  final List<ThumbHandle> handles = [];
  _JobState state = _JobState.queued;
  String? nativeRequestId;
  bool cancelled = false;

  ThumbKey get key => request.key;

  void attach(ThumbHandle h) => handles.add(h);

  void detach(ThumbHandle h) {
    handles.remove(h);
    if (handles.isEmpty && state != _JobState.done) service._abandon(this);
  }
}

/// Counters for tests and the performance report (HOM-14).
final class ThumbnailStats {
  /// Memory hits.
  int memoryHits = 0;

  /// Disk hits (decoded without the platform).
  int diskHits = 0;

  /// Thumbnails generated by the platform.
  int generated = 0;

  /// Jobs dropped from the queue before they ran.
  int dequeued = 0;

  /// Native requests cancelled while running.
  int nativeCancels = 0;

  /// Requests that joined a running or queued job.
  int coalesced = 0;

  /// Failures remembered (for the session, or until a backoff ends).
  int failures = 0;

  /// Freshly generated thumbnails that did not decode in the requested format and were
  /// regenerated as JPEG.
  int jpegFallbacks = 0;
}

/// A second way to get a video frame when the platform thumbnailers can't read the file (MKV,
/// WebM, AVI and other containers AVFoundation doesn't open): the app wires the player engine here.
abstract interface class VideoFrameFallback {
  /// Writes a frame of the video file at [path], at most [maxPixels] on its longest side, to
  /// [outputPath] as an encoded image. False when no frame could be read.
  Future<bool> grab({required String path, required int maxPixels, required String outputPath});
}

/// The thumbnail cache of the Home.
final class ThumbnailService {
  /// A service over [disk] and [generator]. [format] defaults to the platform's (V2-28).
  ThumbnailService({
    required this.disk,
    required this.generator,
    ThumbDecoder decoder = const UiThumbDecoder(),
    ThumbMemoryCache? memory,
    this.maxConcurrent = 4,
    NativeThumbnailFormat? format,
    this.quality = 0.8,
    this.videoFallback,
    DateTime Function()? clock,
  })  : _decoder = decoder,
        _now = clock ?? DateTime.now,
        memory = memory ?? ThumbMemoryCache(),
        format = format ?? thumbnailFormatFor(defaultTargetPlatform),
        assert(maxConcurrent > 0);

  /// The disk tier.
  final ThumbDiskCache disk;

  /// The platform thumbnailers.
  final ThumbnailGenerator generator;

  /// The memory tier (64 MB).
  final ThumbMemoryCache memory;

  /// Jobs running at once.
  final int maxConcurrent;

  /// Format requested from the platform (until a fallback, see [effectiveFormat]).
  final NativeThumbnailFormat format;

  /// The format requested now: [format], or JPEG for the rest of the session once a freshly
  /// generated thumbnail in [format] did not decode here (V2-28: HEIC the engine can't read).
  NativeThumbnailFormat get effectiveFormat => _jpegOnly ? NativeThumbnailFormat.jpeg : format;

  /// Encoder quality.
  final double quality;

  /// Reads a frame of a video file the platform thumbnailers could not open; null for none.
  final VideoFrameFallback? videoFallback;

  /// How long a video whose fallback frame grab failed waits before it is asked again, after its
  /// first, second and third miss; after one more it stays failed for the session.
  static const List<Duration> fallbackRetryDelays = [
    Duration(seconds: 20),
    Duration(minutes: 1),
    Duration(minutes: 5),
  ];

  final ThumbDecoder _decoder;
  final DateTime Function() _now;
  final Map<ThumbKey, _ThumbJob> _jobs = {};
  final ListQueue<_ThumbJob> _queue = ListQueue<_ThumbJob>();
  final Map<ThumbKey, _Failure> _failed = {};
  int _running = 0;
  int _ids = 0;
  bool _disposed = false;
  bool _jpegOnly = false;

  /// Counters.
  final ThumbnailStats stats = ThumbnailStats();

  /// Jobs waiting.
  int get queued => _queue.length;

  /// Jobs running.
  int get running => _running;

  /// The cached thumbnail of [request] without loading anything (a clone the caller disposes), or
  /// null. Lets a cell paint in its first frame.
  ThumbBitmap? peek(ThumbRequest request) => memory.get(request.key)?.clone();

  /// The cached thumbnail of [request]'s item at another size class, the largest first (a clone
  /// the caller disposes), or null: a stand-in while [request] loads.
  ThumbBitmap? peekOtherSize(ThumbRequest request) {
    for (final c in ThumbSizeClass.values.reversed) {
      if (c == request.sizeClass) continue;
      final hit = memory.get(request.at(c).key);
      if (hit != null) return hit.clone();
    }
    return null;
  }

  /// True when [request] failed earlier in this session and is not due for a retry (show the type
  /// icon).
  bool hasFailed(ThumbRequest request) => _isFailed(request.key);

  /// How long until [request]'s failure expires and a load asks again; null when it has not failed
  /// or stays failed for the session.
  Duration? retryIn(ThumbRequest request) {
    final until = _failed[request.key]?.retryAt;
    if (until == null) return null;
    final left = until.difference(_now());
    return left.isNegative ? Duration.zero : left;
  }

  bool _isFailed(ThumbKey key) {
    final failure = _failed[key];
    if (failure == null) return false;
    final until = failure.retryAt;
    return until == null || _now().isBefore(until);
  }

  /// Loads [request] through the tiers.
  ThumbHandle load(ThumbRequest request) {
    final key = request.key;
    final hit = memory.get(key);
    if (hit != null) {
      stats.memoryHits++;
      return ThumbHandle._done(hit);
    }
    if (_disposed || _isFailed(key)) return ThumbHandle._done(null);
    var job = _jobs[key];
    // A running job whose callers all left is finishing as cancelled; start a fresh one.
    if (job != null && job.cancelled) job = null;
    if (job != null) {
      stats.coalesced++;
      if (job.state == _JobState.queued) {
        // Most recent interest first: move it to the front of the line.
        _queue.remove(job);
        _queue.addLast(job);
      }
    } else {
      job = _ThumbJob(this, request);
      _jobs[key] = job;
      _queue.addLast(job);
    }
    final handle = ThumbHandle._(job);
    job.attach(handle);
    _pump();
    return handle;
  }

  /// Moves the native prefetch window: [entering] items came near the viewport, [leaving] went
  /// away. Only system assets (`ph:`) are prefetched; errors are ignored.
  Future<void> updatePrefetch({
    required Iterable<ThumbRequest> entering,
    required Iterable<ThumbRequest> leaving,
    required ThumbSizeClass sizeClass,
  }) async {
    final start = [for (final r in entering) if (r.source.startsWith('ph:')) r.source];
    final stop = [for (final r in leaving) if (r.source.startsWith('ph:')) r.source];
    if (start.isEmpty && stop.isEmpty) return;
    try {
      await generator.updateCaching(start: start, stop: stop, width: sizeClass.pixels, height: sizeClass.pixels, mode: sizeClass.mode);
    } on LibraryNativeException {
      // Prefetch is an optimisation; desktop and Android have none.
    }
  }

  /// Forgets everything held for [itemId] in memory and on disk (it was deleted or replaced).
  Future<void> forgetItem(String itemId) {
    memory.removeItem(itemId);
    _failed.removeWhere((k, _) => k.itemId == itemId);
    return disk.evictItem(itemId);
  }

  /// Drops the memory tier (memory pressure).
  void trimMemory() => memory.clear();

  /// Cancels everything and releases the memory tier.
  void dispose() {
    _disposed = true;
    for (final job in _jobs.values.toList()) {
      for (final h in job.handles.toList()) {
        h.cancel();
      }
    }
    _queue.clear();
    memory.clear();
  }

  void _abandon(_ThumbJob job) {
    if (job.state == _JobState.queued) {
      _queue.remove(job);
      if (identical(_jobs[job.key], job)) _jobs.remove(job.key);
      job.state = _JobState.done;
      stats.dequeued++;
      return;
    }
    if (job.state == _JobState.running && !job.cancelled) {
      job.cancelled = true;
      final id = job.nativeRequestId;
      if (id != null) {
        stats.nativeCancels++;
        unawaited(generator.cancel(id).catchError((Object _) {}));
      }
    }
  }

  void _pump() {
    while (_running < maxConcurrent && _queue.isNotEmpty && !_disposed) {
      final job = _queue.removeLast();
      job.state = _JobState.running;
      _running++;
      unawaited(_run(job));
    }
  }

  Future<void> _run(_ThumbJob job) async {
    ThumbBitmap? bitmap;
    try {
      bitmap = await _produce(job);
    } on Object {
      bitmap = null;
    } finally {
      _running--;
      job.state = _JobState.done;
      if (identical(_jobs[job.key], job)) _jobs.remove(job.key);
    }
    if (bitmap != null && _disposed) {
      bitmap.dispose();
      bitmap = null;
    }
    // Callers get their clones first; then the cache owns the decoded image (it may dispose it
    // at once when it alone exceeds the budget).
    for (final h in job.handles.toList()) {
      h._deliver(bitmap);
    }
    job.handles.clear();
    if (bitmap != null) {
      // A retry that worked starts the backoff over.
      _failed.remove(job.key);
      memory.put(job.key, bitmap);
    }
    _pump();
  }

  /// Disk hit or platform generation, then decode. Null when cancelled or failed.
  Future<ThumbBitmap?> _produce(_ThumbJob job) async {
    final key = job.key;
    final cached = await disk.lookup(key);
    if (job.cancelled) return null;
    if (cached != null) {
      try {
        final b = await _decoder.decode(cached);
        stats.diskHits++;
        return b;
      } on Object {
        // A damaged cache file: drop it and generate again.
        await disk.evict(key);
      }
    }
    if (job.cancelled) return null;
    final out = await _generate(job, effectiveFormat);
    if (out == null || job.cancelled) return null;
    try {
      return await _decoder.decode(out.path);
    } on Object {
      await disk.evict(key);
      // The engine could not read what the platform wrote (V2-28: HEIC on an engine without a
      // HEIC codec). Ask JPEG from now on and regenerate this one instead of failing it.
      if (out.format == NativeThumbnailFormat.jpeg) {
        _fail(key);
        return null;
      }
      _jpegOnly = true;
      stats.jpegFallbacks++;
      if (job.cancelled) return null;
      final again = await _generate(job, NativeThumbnailFormat.jpeg);
      if (again == null || job.cancelled) return null;
      try {
        return await _decoder.decode(again.path);
      } on Object {
        await disk.evict(key);
        _fail(key);
        return null;
      }
    }
  }

  /// Asks the platform for [job]'s thumbnail in [fmt] and commits it to the disk tier. Null when
  /// cancelled or failed (failures other than cancel / busy are remembered).
  Future<({String path, NativeThumbnailFormat format})?> _generate(_ThumbJob job, NativeThumbnailFormat fmt) async {
    final key = job.key;
    final part = await disk.partPathFor(key);
    final id = 'th-${++_ids}';
    job.nativeRequestId = id;
    final r = job.request;
    try {
      final NativeThumbnail? out;
      if (r.kind == ThumbSourceKind.document) {
        out = await generator.documentThumbnail(
          requestId: id,
          path: r.source,
          width: r.sizeClass.pixels,
          height: r.sizeClass.pixels,
          outputPath: part,
          // Screen pixels per PDF point (the DPR the cell asked at), bounded by the class's box.
          scale: key.scale,
          format: fmt,
          quality: quality,
        );
      } else {
        out = await generator.mediaThumbnail(
          requestId: id,
          source: r.source,
          width: r.sizeClass.pixels,
          height: r.sizeClass.pixels,
          outputPath: part,
          mode: r.sizeClass.mode,
          format: fmt,
          quality: quality,
          trimBorders: mayBeVideo(r.source),
        );
      }
      if (job.cancelled) {
        await disk.discard(part);
        return null;
      }
      if (out == null) return await _fallbackOrFail(job, part, fmt);
      final path = await disk.commit(key, part);
      stats.generated++;
      return (path: path, format: out.format);
    } on LibraryNativeException catch (e) {
      if (e.code == LibraryNativeErrorCode.cancelled || e.code == LibraryNativeErrorCode.busy) {
        await disk.discard(part);
        return null;
      }
      return _fallbackOrFail(job, part, fmt);
    } on Object {
      await disk.evict(key);
      return _fallbackOrFail(job, part, fmt);
    }
  }

  /// Tries [videoFallback] for a video file the platform could not read; otherwise remembers the
  /// failure (a missed frame grab only until its backoff ends). The fallback's frame goes through
  /// the platform thumbnailer like any video frame (sized for the class, black borders trimmed) and
  /// is committed in [fmt].
  Future<({String path, NativeThumbnailFormat format})?> _fallbackOrFail(_ThumbJob job, String part, NativeThumbnailFormat fmt) async {
    final key = job.key;
    final r = job.request;
    final fallback = videoFallback;
    final grabs = fallback != null && r.kind == ThumbSourceKind.media && isFallbackVideo(r.source);
    if (grabs && !job.cancelled) {
      final grabbed = await disk.partPathFor(key);
      try {
        final ok = await fallback.grab(path: r.source, maxPixels: r.sizeClass.pixels, outputPath: grabbed);
        if (ok && !job.cancelled) {
          final out = await generator.mediaThumbnail(
            requestId: 'th-${++_ids}',
            source: grabbed,
            width: r.sizeClass.pixels,
            height: r.sizeClass.pixels,
            outputPath: part,
            mode: r.sizeClass.mode,
            format: fmt,
            quality: quality,
            trimBorders: true,
          );
          await disk.discard(grabbed);
          if (job.cancelled) {
            await disk.discard(part);
            return null;
          }
          final path = await disk.commit(key, part);
          stats.generated++;
          return (path: path, format: out.format);
        }
      } on Object {
        // Falls through to the remembered failure.
      }
      await disk.discard(grabbed);
      if (job.cancelled) {
        await disk.discard(part);
        return null;
      }
    }
    await disk.discard(part);
    if (!job.cancelled) _fail(key, retries: grabs);
    return null;
  }

  /// True when [source] may be a video, whose frames can carry baked-in black borders: a system
  /// asset (the platform checks its type) or a file with a video extension.
  @visibleForTesting
  static bool mayBeVideo(String source) => source.startsWith('ph:') || isFallbackVideo(source);

  /// True for a local video file the fallback can read (not a system asset or a photo).
  @visibleForTesting
  static bool isFallbackVideo(String source) {
    if (source.startsWith('ph:') || source.contains('://')) return false;
    final dot = source.lastIndexOf('.');
    if (dot < 0) return false;
    return _fallbackVideoExtensions.contains(source.substring(dot + 1).toLowerCase());
  }

  static const _fallbackVideoExtensions = {
    'mkv', 'webm', 'avi', 'flv', 'wmv', 'ogv', 'ts', 'm2ts', 'mts', 'mpg', 'mpeg', 'vob', 'rmvb', 'rm', //
    'mp4', 'm4v', 'mov', '3gp', '3g2', 'divx', 'asf', 'm2t', 'mxf', 'wtv', 'dvr-ms', 'dv', 'bik', 'bk2', 'smk', //
    'h264', '264', 'avc', 'h265', 'hevc', '265', 'vvc', '266', 'ivf', 'obu', 'y4m', 'm2v', 'mpv', 'vc1', 'rcv', 'h263', '263',
  };

  /// Remembers [key] as failed: for the session, or with [retries] (a missed fallback frame grab)
  /// until the backoff of its miss count ends.
  void _fail(ThumbKey key, {bool retries = false}) {
    final misses = (_failed[key]?.misses ?? 0) + 1;
    final delay = retries && misses <= fallbackRetryDelays.length ? fallbackRetryDelays[misses - 1] : null;
    _failed[key] = _Failure(misses, delay == null ? null : _now().add(delay));
    stats.failures++;
  }
}

/// A remembered failure: [misses] so far, retried at [retryAt] (null: not this session).
final class _Failure {
  const _Failure(this.misses, this.retryAt);

  final int misses;
  final DateTime? retryAt;
}
