// OWNER: §3B Open any link (docs/v1.2/player/ENGINE_TODO.md)
//
// Fetches a photo or document link into a cache file for its viewer: streamed to disk with
// progress, cancellable at any moment (the partial file is deleted), and kept only while the
// viewer shows it (Save to Dovo copies it into the library). Every open gets its own folder under
// the link cache, so the served name is kept; folders older than a day (an app killed mid-view) are
// swept on the next open.
//
// Nothing here logs a link, a name or a path (rule 30).

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'link_resolver.dart' show linkUserAgent;

/// Why a fetch failed.
final class LinkFetchException implements Exception {
  /// A failure; [statusCode] for a server answer, null for a network failure.
  const LinkFetchException({this.statusCode});

  /// The HTTP status of a 4xx or 5xx answer.
  final int? statusCode;

  @override
  String toString() => 'LinkFetchException(${statusCode ?? 'network'})';
}

/// The fetch was cancelled.
final class LinkFetchCancelled implements Exception {
  /// Cancelled.
  const LinkFetchCancelled();
}

/// Bytes arrived: [received] of [total] (null while unknown).
typedef LinkFetchProgress = void Function(int received, int? total);

/// One running fetch.
abstract interface class LinkFetchTask {
  /// Completes with the file, or with [LinkFetchException] / [LinkFetchCancelled].
  Future<File> get done;

  /// Stops the fetch and deletes the partial file; [done] completes with [LinkFetchCancelled].
  void cancel();
}

/// Fetches links into files.
abstract interface class LinkFetcher {
  /// Starts fetching [uri] into [destination].
  LinkFetchTask start(Uri uri, File destination, {LinkFetchProgress? onProgress});
}

/// [LinkFetcher] over `dart:io`.
final class HttpLinkFetcher implements LinkFetcher {
  /// A fetcher whose connection and every gap between bytes may last [timeout].
  const HttpLinkFetcher({this.timeout = const Duration(seconds: 30)});

  /// The connect and idle timeout.
  final Duration timeout;

  @override
  LinkFetchTask start(Uri uri, File destination, {LinkFetchProgress? onProgress}) =>
      _HttpLinkFetchTask(uri, destination, timeout, onProgress)..run();
}

final class _HttpLinkFetchTask implements LinkFetchTask {
  _HttpLinkFetchTask(this.uri, this.destination, this.timeout, this.onProgress);

  final Uri uri;
  final File destination;
  final Duration timeout;
  final LinkFetchProgress? onProgress;
  final Completer<File> _done = Completer<File>();
  final HttpClient _client = HttpClient();
  StreamSubscription<List<int>>? _body;
  IOSink? _sink;
  bool _cancelled = false;

  @override
  Future<File> get done => _done.future;

  Future<void> run() async {
    _client
      ..connectionTimeout = timeout
      ..userAgent = linkUserAgent;
    try {
      final request = await _client.getUrl(uri).timeout(timeout);
      request
        ..followRedirects = true
        ..maxRedirects = 8;
      final response = await request.close().timeout(timeout);
      if (_cancelled) return;
      if (response.statusCode >= 400) throw LinkFetchException(statusCode: response.statusCode);
      final total = response.contentLength >= 0 ? response.contentLength : null;
      await destination.parent.create(recursive: true);
      final sink = _sink = destination.openWrite();
      var received = 0;
      onProgress?.call(0, total);
      final finished = Completer<void>();
      _body = response.timeout(timeout).listen(
        (chunk) {
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        },
        onError: (Object e) {
          if (!finished.isCompleted) finished.completeError(e);
        },
        onDone: () {
          if (!finished.isCompleted) finished.complete();
        },
        cancelOnError: true,
      );
      await finished.future;
      await sink.flush();
      await sink.close();
      if (_cancelled) return;
      _done.complete(destination);
    } on Object catch (e) {
      if (_cancelled) return;
      await _discard();
      _done.completeError(e is LinkFetchException ? e : const LinkFetchException());
    } finally {
      _client.close(force: true);
    }
  }

  Future<void> _discard() async {
    await _body?.cancel();
    try {
      await _sink?.close();
    } on Object {
      // Already closed or never opened.
    }
    try {
      if (destination.existsSync()) await destination.delete();
    } on Object {
      // The cache folder is swept later.
    }
  }

  @override
  void cancel() {
    if (_cancelled || _done.isCompleted) return;
    _cancelled = true;
    _client.close(force: true);
    _done.completeError(const LinkFetchCancelled());
    unawaited(_discard());
  }
}

/// The fetcher links use; tests override it.
final linkFetcherProvider = Provider<LinkFetcher>((ref) => const HttpLinkFetcher());

/// The folder link files are fetched into; tests override it.
final linkCacheDirectoryProvider = Provider<String>((ref) => '${Directory.systemTemp.path}/dovo-links');

/// A new, empty folder for one open under [root]; folders older than [staleAfter] are deleted.
/// A few directory calls, so they run inline.
Directory newLinkCacheFolder(String root, {Duration staleAfter = const Duration(days: 1)}) {
  final dir = Directory(root)..createSync(recursive: true);
  final now = DateTime.now();
  try {
    for (final e in dir.listSync(followLinks: false)) {
      if (e is Directory && now.difference(e.statSync().modified) > staleAfter) e.deleteSync(recursive: true);
    }
  } on FileSystemException {
    // A folder in use or already gone: the next open sweeps it.
  }
  return dir.createTempSync('open-');
}

/// Deletes [folder] (a [newLinkCacheFolder]) and everything in it.
void deleteLinkCacheFolder(Directory folder) {
  try {
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  } on FileSystemException {
    // Swept on a later open.
  }
}
