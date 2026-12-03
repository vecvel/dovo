// OWNER: SHR-09
//
// Download while sharing, on the receiving Dovo (docs/v1.2/player/ENGINE_TODO.md §3B): saving a
// shared video, photo or document (or a whole set: Download all) into the library. Saves run one at
// a time through the port's resumable download (a dropped connection continues where it stopped,
// and while the sharing phone is away a save waits and tries again by itself for a few minutes),
// keep the file's own name, and land in the library like any import (Library root, duplicates kept,
// source "Nearby on Wi-Fi"). The same downloads fetch items to open them in Dovo's viewers
// ([WifiShareFetcher]).
//
// Nothing here logs names, links or paths (rule 30).

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/import/import_providers.dart';
import 'wifi_share.dart';
import 'wifi_share_items.dart';

/// Where saves download before the import takes them; the app sets a folder under its support
/// directory, so a part resumes after a relaunch; null (tests) uses the system's temporary folder.
final wifiShareSavesDirectoryProvider = Provider<String?>((ref) => null);

/// How long a save waits before each new try when the sharing phone can't be reached (it left
/// Dovo or the Wi-Fi for a while): about five minutes in all, then the save fails and can be
/// tried again by hand.
final shareSaveRetryDelaysProvider = Provider<List<Duration>>((ref) => const [
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(seconds: 30),
      Duration(seconds: 30),
      Duration(seconds: 60),
      Duration(seconds: 60),
      Duration(seconds: 60),
    ]);

/// Where a save stands.
/// [waiting]: the sharing phone can't be reached; the save tries again by itself.
enum ShareSaveStatus { queued, saving, waiting, importing, saved, failed }

/// One item being saved.
@immutable
final class ShareSave {
  const ShareSave({
    required this.key,
    required this.name,
    this.status = ShareSaveStatus.queued,
    this.received = 0,
    this.total,
    this.failure,
  });

  /// The item's URL (unique per joined share).
  final String key;
  final String name;
  final ShareSaveStatus status;
  final int received;
  final int? total;

  /// Why it failed.
  final WifiShareDownloadFailure? failure;

  /// How far the download is, 0…1, or null when the size is unknown.
  double? get fraction => total == null || total! <= 0 ? null : (received / total!).clamp(0.0, 1.0);

  /// Still to finish (queued, downloading or importing).
  bool get running =>
      status == ShareSaveStatus.queued ||
      status == ShareSaveStatus.saving ||
      status == ShareSaveStatus.waiting ||
      status == ShareSaveStatus.importing;

  ShareSave copyWith({ShareSaveStatus? status, int? received, int? total, WifiShareDownloadFailure? failure}) => ShareSave(
        key: key,
        name: name,
        status: status ?? this.status,
        received: received ?? this.received,
        total: total ?? this.total,
        failure: failure,
      );

  // Never prints the name or link (rule 30).
  @override
  String toString() => 'ShareSave(${status.name})';
}

/// Where a set of saves stands: how many are done of how many, and the bytes.
@immutable
final class ShareSavesSummary {
  const ShareSavesSummary({this.saved = 0, this.failed = 0, this.total = 0, this.received = 0, this.bytes = 0});

  /// Of the saves asked for.
  final int saved, failed, total;

  /// Bytes downloaded of the bytes to download.
  final int received, bytes;

  bool get running => saved + failed < total;

  /// The bytes done, 0…1 (null before any size is known).
  double? get fraction => bytes <= 0 ? null : (received / bytes).clamp(0.0, 1.0);
}

/// The saves of this device (one at a time, in the order asked).
class ShareSavesController extends Notifier<Map<String, ShareSave>> {
  ShareSavesController([this._overridePort, this._hasOverridePort = false]);

  final WifiSharePort? _overridePort;
  final bool _hasOverridePort;
  late final WifiSharePort? _port =
      _hasOverridePort ? _overridePort : ref.watch(wifiSharePortProvider);
  final _queue = <({String url, SharedItem item})>[];
  final _cancelled = <String>{};
  final _done = StreamController<ShareSave>.broadcast();
  bool _running = false;
  bool _disposed = false;

  @override
  Map<String, ShareSave> build() {
    ref.onDispose(_disposeController);
    return const {};
  }

  /// Each save as it finishes (saved or failed).
  Stream<ShareSave> get finished => _done.stream;

  /// The save key of [item] in [join].
  static String keyOf(WifiShareJoin join, SharedItem item) => item.url(join.base);

  /// Saves [items] of [join] into the library (items already saved or saving are left alone; a
  /// failed one starts again, resuming its download).
  void save(WifiShareJoin join, Iterable<SharedItem> items) {
    final next = {...state};
    for (final item in items) {
      final key = keyOf(join, item);
      final current = next[key];
      if (current != null && current.status != ShareSaveStatus.failed) continue;
      _cancelled.remove(key);
      next[key] = ShareSave(key: key, name: item.name, total: item.sizeBytes > 0 ? item.sizeBytes : null);
      _queue.add((url: key, item: item));
    }
    state = next;
    unawaited(_pump());
  }

  /// Stops save [key] (its partial download is dropped).
  void cancel(String key) {
    final save = state[key];
    if (save == null || !save.running) return;
    _cancelled.add(key);
    _queue.removeWhere((j) => j.url == key);
    if (save.status == ShareSaveStatus.queued) state = {...state}..remove(key);
  }

  /// How the saves of [items] in [join] stand.
  ShareSavesSummary summaryOf(WifiShareJoin join, Iterable<SharedItem> items) {
    var saved = 0, failed = 0, total = 0, received = 0, bytes = 0;
    for (final item in items) {
      final save = state[keyOf(join, item)];
      if (save == null) continue;
      total++;
      if (save.status == ShareSaveStatus.saved) saved++;
      if (save.status == ShareSaveStatus.failed) failed++;
      final size = save.total ?? item.sizeBytes;
      bytes += size;
      received += save.status == ShareSaveStatus.saved ? size : save.received;
    }
    return ShareSavesSummary(saved: saved, failed: failed, total: total, received: received, bytes: bytes);
  }

  Future<void> _pump() async {
    if (_running) return;
    _running = true;
    try {
      while (_queue.isNotEmpty && !_disposed && ref.mounted) {
        final job = _queue.removeAt(0);
        await _run(job.url, job.item);
      }
    } finally {
      _running = false;
    }
  }

  void _update(String key, ShareSave Function(ShareSave) change) {
    if (!ref.mounted) return;
    final save = state[key];
    if (save != null) state = {...state, key: change(save)};
  }

  Future<void> _run(String url, SharedItem item) async {
    final port = _port;
    final imports = ref.read(importServiceProvider);
    if (port == null || imports == null) return _fail(url, WifiShareDownloadFailure.disk);
    _update(url, (s) => s.copyWith(status: ShareSaveStatus.saving));
    final root = ref.read(wifiShareSavesDirectoryProvider) ?? '${Directory.systemTemp.path}/dovo_wifi_share_saves';
    final folder = Directory('$root/${_folderOf(url)}');
    final name = _safeName(item.name);
    final path = '${folder.path}/$name';
    var lastTick = DateTime.fromMillisecondsSinceEpoch(0);
    bool stopped() => _disposed || _cancelled.contains(url) || !ref.mounted;
    final retries = ref.read(shareSaveRetryDelaysProvider);
    try {
      await folder.create(recursive: true);
      for (var attempt = 0;; attempt++) {
        try {
          await port.download(url, path, cancelled: stopped, onProgress: (received, total) {
            final now = DateTime.now();
            if (now.difference(lastTick) < const Duration(milliseconds: 200) && received != total) return;
            lastTick = now;
            _update(url, (s) => s.copyWith(received: received, total: total));
          });
          break;
        } on WifiShareDownloadException catch (e) {
          if (e.reason != WifiShareDownloadFailure.network || stopped() || attempt >= retries.length) rethrow;
          // The sharing phone is away: wait, then go on from where the download stopped.
          _update(url, (s) => s.copyWith(status: ShareSaveStatus.waiting));
          if (!await _wait(retries[attempt], stopped)) {
            throw const WifiShareDownloadException(WifiShareDownloadFailure.cancelled);
          }
          _update(url, (s) => s.copyWith(status: ShareSaveStatus.saving));
        }
      }
    } on WifiShareDownloadException catch (e) {
      if (e.reason == WifiShareDownloadFailure.cancelled) {
        if (ref.mounted) state = {...state}..remove(url);
        await _deleteQuietly(folder);
        return;
      }
      return _fail(url, e.reason);
    } on FileSystemException {
      return _fail(url, WifiShareDownloadFailure.disk);
    }
    _update(url, (s) => s.copyWith(status: ShareSaveStatus.importing));
    try {
      final result = await imports.result(imports.enqueue(
        ImportSource.file(path, displayName: item.name, mime: item.mime.split(';').first, sourceHint: SourceHint.wifiShare, stagedCopy: true),
        duplicates: DuplicatePolicy.skip,
      ));
      final ok = result.state == ImportItemState.done || result.state == ImportItemState.skipped;
      if (!ok) return _fail(url, WifiShareDownloadFailure.disk);
      if (!ref.mounted) return;
      _update(url, (s) => s.copyWith(status: ShareSaveStatus.saved, received: s.total ?? s.received));
      if (state[url] case final save?) _done.add(save);
    } on Object {
      _fail(url, WifiShareDownloadFailure.disk);
    } finally {
      await _deleteQuietly(folder);
    }
  }

  /// Waits [delay] in short steps; false when the save was stopped meanwhile.
  static Future<bool> _wait(Duration delay, bool Function() stopped) async {
    const step = Duration(milliseconds: 250);
    var left = delay;
    while (left > Duration.zero) {
      if (stopped()) return false;
      final next = left < step ? left : step;
      await Future<void>.delayed(next);
      left -= next;
    }
    return !stopped();
  }

  void _fail(String url, WifiShareDownloadFailure reason) {
    if (!ref.mounted) return;
    _update(url, (s) => s.copyWith(status: ShareSaveStatus.failed, failure: reason));
    if (state[url] case final save?) _done.add(save);
  }

  void _disposeController() {
    _disposed = true;
    _queue.clear();
    unawaited(_done.close());
  }
}

/// A folder name for [url]: the same link resumes in the same folder.
String _folderOf(String url) => sha256.convert(utf8.encode(url)).toString().substring(0, 24);

/// [name] without path separators or control characters ("file" when nothing is left).
String _safeName(String name) {
  final clean = name.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
  final trimmed = clean.replaceFirst(RegExp(r'^\.+'), '');
  return trimmed.isEmpty ? 'file' : trimmed;
}

Future<void> _deleteQuietly(Directory dir) async {
  try {
    if (await dir.exists()) await dir.delete(recursive: true);
  } on FileSystemException {
    // Swept with the temporary folder.
  }
}

/// This device's saves from Nearby on Wi-Fi (one queue for every joined share).
final shareSavesProvider = NotifierProvider<ShareSavesController, Map<String, ShareSave>>(
  ShareSavesController.new,
);

/// Fetches items of a joined share into a temporary folder to open them in Dovo's viewers; the
/// folder goes when [dispose] runs (the share's screen closes).
class WifiShareFetcher {
  WifiShareFetcher(this._port, this.join, {Directory? root})
      : _dir = Directory('${(root ?? Directory.systemTemp).path}/dovo_nearby_${_folderOf(join.base)}');

  final WifiSharePort _port;
  final WifiShareJoin join;
  final Directory _dir;
  final _ready = <int, String>{};
  bool _disposed = false;

  /// The local copy of [item] (fetched on first use, resumed after a drop); null when it can't be
  /// fetched.
  Future<String?> fetch(SharedItem item, {void Function(int received, int? total)? onProgress}) async {
    final known = _ready[item.index];
    if (known != null && File(known).existsSync()) return known;
    final folder = Directory('${_dir.path}/${item.index}');
    final path = '${folder.path}/${_safeName(item.name)}';
    try {
      await folder.create(recursive: true);
      await _port.download(item.url(join.base), path, onProgress: onProgress, cancelled: () => _disposed);
    } on WifiShareDownloadException {
      return null;
    } on FileSystemException {
      return null;
    }
    if (_disposed) return null;
    _ready[item.index] = path;
    return path;
  }

  /// Deletes what was fetched.
  Future<void> dispose() async {
    _disposed = true;
    await _deleteQuietly(_dir);
  }
}
