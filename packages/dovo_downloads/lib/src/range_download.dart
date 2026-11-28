// OWNER: SHR-09
//
// Resumable HTTP downloads with byte ranges (docs/v1.2/player/ENGINE_TODO.md §3B, "Download
// while sharing"): saving a file another Dovo shares on the same Wi-Fi. The bytes grow in
// `<destination>.part`; a dropped connection is retried from where it stopped with a `Range`
// request (and `If-Range` on the validator the server gave, kept beside the part as
// `<destination>.part.tag`, so a changed file starts over instead of mixing two versions). The
// part becomes the destination when it is complete. Foreground dart:io only: a share lives as long
// as its host keeps Dovo open, so a background session gains nothing here.
//
// Nothing here logs; links and paths stay in the calls (rule 30).

import 'dart:async';
import 'dart:io';

/// Why a download stopped.
enum RangeDownloadFailure {
  /// No connection, or it kept dropping.
  network,

  /// The server answered with an error status.
  server,

  /// The file could not be written.
  disk,

  /// [RangeDownloader.download]'s `cancelled` said so.
  cancelled,
}

/// A download that stopped; the part file stays for the next try unless it was [cancelled].
final class RangeDownloadException implements Exception {
  /// A failure of [reason] ([statusCode] for [RangeDownloadFailure.server]).
  const RangeDownloadException(this.reason, {this.statusCode});

  /// Why.
  final RangeDownloadFailure reason;

  /// The HTTP status of a server failure.
  final int? statusCode;

  @override
  String toString() => 'RangeDownloadException(${reason.name}${statusCode == null ? '' : ' $statusCode'})';
}

/// Downloads with resume.
final class RangeDownloader {
  /// A downloader; [client] makes the HTTP client (a test seam), [retries] is how many tries in a
  /// row may fail without a new byte before it gives up, [retryDelay] the wait before the first
  /// retry (doubling after each).
  RangeDownloader({HttpClient Function()? client, this.retries = 6, this.retryDelay = const Duration(milliseconds: 500)})
      : _client = client ?? HttpClient.new;

  final HttpClient Function() _client;

  /// Consecutive failed tries allowed.
  final int retries;

  /// The first wait between tries.
  final Duration retryDelay;

  /// The part file of [destination].
  static String partOf(String destination) => '$destination.part';

  /// Downloads [url] to [destination], continuing a part left by an earlier try. [onProgress]
  /// gets the bytes on disk and the total (null when the server doesn't say); [cancelled] is asked
  /// between pieces. Throws [RangeDownloadException].
  Future<void> download(
    String url,
    String destination, {
    void Function(int received, int? total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final part = File(partOf(destination));
    final tagFile = File('${part.path}.tag');
    var failures = 0;
    while (true) {
      if (cancelled?.call() ?? false) {
        await _discard(part, tagFile);
        throw const RangeDownloadException(RangeDownloadFailure.cancelled);
      }
      final before = await _length(part);
      try {
        final complete = await _try(url, part, tagFile, onProgress: onProgress, cancelled: cancelled);
        if (complete) break;
      } on RangeDownloadException catch (e) {
        if (e.reason == RangeDownloadFailure.cancelled) await _discard(part, tagFile);
        rethrow;
      } on IOException {
        // A dropped or refused connection, or one closed in the middle of the body: try again
        // from what arrived.
      }
      failures = await _length(part) > before ? 1 : failures + 1;
      if (failures > retries) throw const RangeDownloadException(RangeDownloadFailure.network);
      await Future<void>.delayed(retryDelay * (1 << (failures - 1).clamp(0, 5)));
    }
    try {
      final target = File(destination);
      if (await target.exists()) await target.delete();
      await part.rename(destination);
      if (await tagFile.exists()) await tagFile.delete();
    } on FileSystemException {
      throw const RangeDownloadException(RangeDownloadFailure.disk);
    }
  }

  /// One request from the end of [part]; true when the file is complete.
  Future<bool> _try(
    String url,
    File part,
    File tagFile, {
    void Function(int received, int? total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final have = await _length(part);
    final tag = have > 0 && await tagFile.exists() ? (await tagFile.readAsString()).trim() : '';
    final client = _client()..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (have > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
        if (tag.isNotEmpty) request.headers.set(HttpHeaders.ifRangeHeader, tag);
      }
      final response = await request.close().timeout(const Duration(seconds: 30));
      final status = response.statusCode;
      if (status == HttpStatus.requestedRangeNotSatisfiable) {
        // Asked from the end: complete when the server's size is what we have.
        await response.drain<void>();
        final total = _totalOf(response.headers.value(HttpHeaders.contentRangeHeader));
        if (total != null && total == have) return true;
        await _discard(part, tagFile);
        return false;
      }
      if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
        await response.drain<void>();
        throw RangeDownloadException(RangeDownloadFailure.server, statusCode: status);
      }
      final resumed = status == HttpStatus.partialContent && have > 0;
      int? total;
      if (resumed) {
        total = _totalOf(response.headers.value(HttpHeaders.contentRangeHeader));
      } else {
        total = response.contentLength >= 0 ? response.contentLength : null;
      }
      final validator = response.headers.value(HttpHeaders.etagHeader) ?? response.headers.value(HttpHeaders.lastModifiedHeader);
      final IOSink sink;
      var received = resumed ? have : 0;
      try {
        if (!resumed && validator != null) await tagFile.writeAsString(validator, flush: true);
        sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
      } on FileSystemException {
        await response.drain<void>().catchError((Object _) {});
        throw const RangeDownloadException(RangeDownloadFailure.disk);
      }
      onProgress?.call(received, total);
      var stopped = false, written = true;
      try {
        await for (final chunk in response.timeout(const Duration(seconds: 30))) {
          if (cancelled?.call() ?? false) {
            stopped = true;
            break;
          }
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
      } on TimeoutException {
        throw const SocketException('stalled');
      } finally {
        try {
          await sink.close();
        } on FileSystemException {
          written = false;
        }
      }
      if (!written) throw const RangeDownloadException(RangeDownloadFailure.disk);
      if (stopped) throw const RangeDownloadException(RangeDownloadFailure.cancelled);
      if (total != null && received < total) throw const SocketException('short body');
      return true;
    } on TimeoutException {
      throw const SocketException('timed out');
    } finally {
      client.close(force: true);
    }
  }

  static int? _totalOf(String? contentRange) {
    if (contentRange == null) return null;
    final slash = contentRange.lastIndexOf('/');
    return slash < 0 ? null : int.tryParse(contentRange.substring(slash + 1).trim());
  }

  static Future<int> _length(File file) async {
    try {
      return await file.exists() ? await file.length() : 0;
    } on FileSystemException {
      return 0;
    }
  }

  static Future<void> _discard(File part, File tag) async {
    for (final f in [part, tag]) {
      try {
        if (await f.exists()) await f.delete();
      } on FileSystemException {
        // Gone already.
      }
    }
  }
}
