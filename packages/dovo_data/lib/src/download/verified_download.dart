// Resumable, verified download of one file over a plain dart:io HttpClient. The speech and speaker
// model stores (dovo_ai) and the content-font store (dovo_render) use it:
//
//  1. an optional resolver turns the pinned URL into the URL the body comes from (the model stores
//     check a redirect's size and hash headers there); without one the pinned URL is fetched;
//  2. ranged GET without following redirects: 206 appends, 200 restarts, 416 verifies or restarts;
//     the sidecar records the partial every few MiB so a later run resumes it; connect and idle
//     timeouts;
//  3. transient errors (reset, timeout, 5xx, 429) retry with the configured backoff plus jitter; a
//     stretch that made progress resets the retry count;
//  4. the finished part is hashed (SHA-256, in an isolate) and checked against the target, plus an
//     optional header check; a mismatch deletes the part.
//
// The caller moves the verified part into place. Requests carry only `User-Agent: Dovo/<version>`.

library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'file_hash.dart';
import 'partial_sidecar.dart';

const int _mib = 1024 * 1024;

/// Why a download failed.
enum DownloadFailureKind {
  /// No connection.
  offline,

  /// Connect or idle timeout.
  timeout,

  /// HTTP 5xx or an unexpected status.
  server,

  /// TLS handshake failed.
  secureConnection,

  /// The connection broke, or the app stopped the download (the partial is kept).
  interrupted,

  /// Not enough free space.
  diskFull,

  /// The SHA-256 (or the header check) does not match the target.
  checksumMismatch,

  /// The size does not match the target.
  sizeMismatch,

  /// Cancelled.
  cancelled,
}

/// A download failure.
@immutable
final class DownloadFailure implements Exception {
  /// Creates a failure of [kind].
  const DownloadFailure(this.kind);

  /// What went wrong.
  final DownloadFailureKind kind;

  @override
  bool operator ==(Object other) => other is DownloadFailure && other.kind == kind;

  @override
  int get hashCode => kind.hashCode;

  @override
  String toString() => 'DownloadFailure(${kind.name})';
}

/// A failure worth retrying, thrown by a [DownloadResolver] (for example a 5xx before the body).
final class RetryableDownloadError implements Exception {
  /// Creates the error; the download fails with [kind] once the retries are used up.
  const RetryableDownloadError(this.kind);

  /// The kind reported when no retry is left.
  final DownloadFailureKind kind;
}

/// Thrown by [VerifiedDownload.fetch] after [VerifiedDownload.cancel].
final class DownloadCancelled implements Exception {
  /// Creates the exception.
  const DownloadCancelled();
}

/// One file to download and where its partial lives.
@immutable
final class DownloadTarget {
  /// Creates a target.
  const DownloadTarget({
    required this.url,
    required this.bytes,
    required this.sha256,
    required this.partPath,
    required this.sidecarPath,
    this.revision = 0,
  });

  /// The pinned URL (recorded in the sidecar; a partial of another URL is never resumed).
  final String url;

  /// Exact size in bytes.
  final int bytes;

  /// Lowercase hex SHA-256.
  final String sha256;

  /// The partial file.
  final String partPath;

  /// The partial's sidecar (JSON, [PartialSidecar]).
  final String sidecarPath;

  /// Catalog revision the partial belongs to (a partial of another revision is never resumed).
  final int revision;
}

/// Returns the URL to fetch [target]'s body from, using [client] for any request it makes. It may
/// throw [DownloadFailure] (final) or [RetryableDownloadError].
typedef DownloadResolver = Future<Uri> Function(HttpClient client, DownloadTarget target);

/// Reports the bytes in the partial; [force] marks a sample that must not be throttled (a new
/// attempt starting).
typedef DownloadProgress = void Function(int written, {required bool force});

/// Tunables and test seams. Production uses the defaults.
@immutable
final class DownloadTransferConfig {
  /// Creates a config.
  const DownloadTransferConfig({
    this.appVersion = '0',
    this.connectTimeout = const Duration(seconds: 15),
    this.idleTimeout = const Duration(seconds: 30),
    this.retryBackoff = const [Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8)],
    this.sidecarEveryBytes = 4 * _mib,
    this.httpClientFactory,
    this.delay,
    this.random,
  });

  /// App version for `User-Agent: Dovo/<version>`. Nothing else identifies the user or device.
  final String appVersion;

  /// HttpClient connection timeout.
  final Duration connectTimeout;

  /// Longest wait for response headers or for the next body chunk.
  final Duration idleTimeout;

  /// Wait before retry 1, 2, 3, … (jitter is added); its length is the retry count.
  final List<Duration> retryBackoff;

  /// Sidecar rewrite interval in bytes.
  final int sidecarEveryBytes;

  /// Test seam: the HttpClient to use (default: a plain [HttpClient]).
  final HttpClient Function()? httpClientFactory;

  /// Test seam: how backoff waits (default: [Future.delayed], cut short by a cancel).
  final Future<void> Function(Duration duration)? delay;

  /// Test seam: jitter source.
  final math.Random? random;
}

enum _AttemptOutcome { fetched, restart }

/// Downloads files one at a time with resume, retries and verification (file header). One instance
/// serves one job: [cancel] stops whatever it runs and every later [fetch].
final class VerifiedDownload {
  /// Creates a downloader with [config].
  VerifiedDownload({this.config = const DownloadTransferConfig()});

  /// Tunables.
  final DownloadTransferConfig config;

  final Set<HttpClient> _clients = {};
  final Completer<void> _cancelled = Completer<void>();

  static final math.Random _random = math.Random();

  /// Whether [cancel] was called.
  bool get isCancelled => _cancelled.isCompleted;

  /// Completes when [cancel] is called.
  Future<void> get whenCancelled => _cancelled.future;

  /// Stops the running [fetch] (it throws [DownloadCancelled]); the partial is kept.
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    close();
  }

  /// Closes every open connection.
  void close() {
    for (final c in _clients.toList()) {
      c.close(force: true);
    }
    _clients.clear();
  }

  /// Throws [DownloadCancelled] after [cancel].
  void throwIfCancelled() {
    if (isCancelled) throw const DownloadCancelled();
  }

  /// Downloads [target] into its partial (resuming a valid one) and verifies it: on return the
  /// partial holds exactly the target's bytes. [url] overrides the URL requested (tests); [resolve]
  /// turns it into the body URL. [onVerifying] runs before the hash; [hasHeader] checks the
  /// finished part too. On a mismatch the partial is deleted, [onCorrupt] runs, and
  /// [DownloadFailure] (`checksumMismatch`) is thrown.
  Future<void> fetch(
    DownloadTarget target, {
    Uri? url,
    DownloadResolver? resolve,
    DownloadProgress? onProgress,
    void Function()? onVerifying,
    Future<bool> Function(String part)? hasHeader,
    void Function()? onCorrupt,
  }) async {
    final requested = url ?? Uri.parse(target.url);
    var retries = 0;
    var restarts = 0;
    while (true) {
      throwIfCancelled();
      final have = await resumableLength(target);
      if (have >= target.bytes) break;
      onProgress?.call(have, force: true);
      var progressed = false;
      try {
        final outcome = await _attempt(target, requested, resolve, have, onProgress, () => progressed = true);
        if (outcome == _AttemptOutcome.restart) {
          if (++restarts > 2) throw const DownloadFailure(DownloadFailureKind.server);
          await discardPartial(target);
          continue;
        }
        if (await _partLength(target) >= target.bytes) break;
        // The server ended the body early without an error.
        throw const RetryableDownloadError(DownloadFailureKind.interrupted);
      } on Object catch (e) {
        throwIfCancelled();
        final retryable = retryableOf(e);
        if (retryable == null) rethrow;
        if (progressed) retries = 0;
        if (retries >= config.retryBackoff.length) throw DownloadFailure(retryable.kind);
        final base = config.retryBackoff[retries];
        retries++;
        final jitter = Duration(milliseconds: ((config.random ?? _random).nextDouble() * base.inMilliseconds * 0.25).round());
        await _wait(base + jitter);
      }
    }
    await _verify(target, onVerifying: onVerifying, hasHeader: hasHeader, onCorrupt: onCorrupt);
  }

  Future<void> _wait(Duration d) async {
    final delay = config.delay;
    if (delay != null) {
      await delay(d);
    } else {
      await Future.any<void>([Future<void>.delayed(d), whenCancelled]);
    }
    throwIfCancelled();
  }

  Future<_AttemptOutcome> _attempt(
    DownloadTarget target,
    Uri requested,
    DownloadResolver? resolve,
    int have,
    DownloadProgress? onProgress,
    void Function() onBytes,
  ) async {
    final client = newClient();
    try {
      final location = resolve == null ? requested : await resolve(client, target);
      throwIfCancelled();

      final request = await client.getUrl(location).timeout(config.connectTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (have > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
      final response = await request.close().timeout(config.idleTimeout);

      final status = response.statusCode;
      if (status == HttpStatus.requestedRangeNotSatisfiable) {
        await response.drain<void>().timeout(config.idleTimeout);
        return have == target.bytes ? _AttemptOutcome.fetched : _AttemptOutcome.restart;
      }
      if (status == HttpStatus.tooManyRequests || status >= 500) {
        await response.drain<void>().timeout(config.idleTimeout);
        throw const RetryableDownloadError(DownloadFailureKind.server);
      }

      final bool append;
      if (status == HttpStatus.partialContent) {
        final range = _ContentRange.tryParse(response.headers.value(HttpHeaders.contentRangeHeader));
        if (range == null || range.start != have || (range.total != null && range.total != target.bytes)) {
          await response.drain<void>().timeout(config.idleTimeout);
          return _AttemptOutcome.restart;
        }
        append = true;
      } else if (status == HttpStatus.ok) {
        // Range ignored (or none sent): the body is the whole file.
        final length = response.contentLength;
        if (length >= 0 && length != target.bytes) {
          await response.drain<void>().timeout(config.idleTimeout);
          throw const DownloadFailure(DownloadFailureKind.sizeMismatch);
        }
        append = false;
      } else {
        await response.drain<void>().timeout(config.idleTimeout);
        throw const DownloadFailure(DownloadFailureKind.server);
      }

      await _writeBody(target, response, append: append, startAt: append ? have : 0, onProgress: onProgress, onBytes: onBytes);
      return _AttemptOutcome.fetched;
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  Future<void> _writeBody(
    DownloadTarget target,
    HttpClientResponse response, {
    required bool append,
    required int startAt,
    required DownloadProgress? onProgress,
    required void Function() onBytes,
  }) async {
    final part = File(target.partPath);
    final raf = await part.open(mode: append ? FileMode.append : FileMode.write);
    var written = startAt;
    var sinceSidecar = 0;
    try {
      await _writeSidecar(target, written);
      await for (final chunk in response.timeout(config.idleTimeout)) {
        throwIfCancelled();
        if (written + chunk.length > target.bytes) {
          await raf.close();
          await discardPartial(target);
          throw const DownloadFailure(DownloadFailureKind.sizeMismatch);
        }
        await raf.writeFrom(chunk);
        written += chunk.length;
        sinceSidecar += chunk.length;
        onBytes();
        if (sinceSidecar >= config.sidecarEveryBytes) {
          sinceSidecar = 0;
          await raf.flush();
          await _writeSidecar(target, written);
        }
        onProgress?.call(written, force: false);
      }
    } finally {
      try {
        await raf.flush();
        await raf.close();
      } on FileSystemException {
        // Closed above after an overflow.
      }
      if (await part.exists()) await _writeSidecar(target, await part.length());
    }
  }

  Future<void> _verify(
    DownloadTarget target, {
    void Function()? onVerifying,
    Future<bool> Function(String part)? hasHeader,
    void Function()? onCorrupt,
  }) async {
    throwIfCancelled();
    onVerifying?.call();
    final String sum;
    try {
      sum = await sha256OfFile(target.partPath);
    } on FileSystemException {
      throw const RetryableDownloadError(DownloadFailureKind.interrupted);
    }
    throwIfCancelled();
    if (sum != target.sha256.toLowerCase() || (hasHeader != null && !await hasHeader(target.partPath))) {
      await discardPartial(target);
      onCorrupt?.call();
      throw const DownloadFailure(DownloadFailureKind.checksumMismatch);
    }
  }

  // ------------------------------------------------------------------------------------------
  // Partial files
  // ------------------------------------------------------------------------------------------

  Future<int> _partLength(DownloadTarget target) async {
    final f = File(target.partPath);
    return await f.exists() ? await f.length() : 0;
  }

  /// Length of [target]'s partial when its sidecar says it belongs to this target; otherwise the
  /// partial is deleted and 0 is returned.
  Future<int> resumableLength(DownloadTarget target) async {
    final length = await _partLength(target);
    if (length == 0) {
      await deleteQuietly(target.sidecarPath);
      return 0;
    }
    final side = await PartialSidecar.read(target.sidecarPath);
    final valid = side != null &&
        side.sha256 == target.sha256.toLowerCase() &&
        side.bytes == target.bytes &&
        side.url == target.url &&
        side.catalogRevision == target.revision &&
        length <= target.bytes &&
        length >= side.written;
    if (!valid) {
      await discardPartial(target);
      return 0;
    }
    return length;
  }

  Future<void> _writeSidecar(DownloadTarget target, int written) => writeStringAtomic(
        target.sidecarPath,
        PartialSidecar(
          url: target.url,
          bytes: target.bytes,
          sha256: target.sha256.toLowerCase(),
          written: written,
          updatedAt: DateTime.now().toUtc(),
          catalogRevision: target.revision,
        ).encode(),
      );

  /// Deletes [target]'s partial and sidecar.
  Future<void> discardPartial(DownloadTarget target) async {
    await deleteQuietly(target.partPath);
    await deleteQuietly(target.sidecarPath);
  }

  /// Deletes [path] when it exists; never throws.
  static Future<void> deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Nothing more to do.
    }
  }

  // ------------------------------------------------------------------------------------------
  // Connections and errors
  // ------------------------------------------------------------------------------------------

  /// A client with the timeouts, no decompression and `User-Agent: Dovo/<version>`; [cancel]
  /// closes it.
  HttpClient newClient() {
    final client = (config.httpClientFactory ?? HttpClient.new)();
    client
      ..connectionTimeout = config.connectTimeout
      ..idleTimeout = config.idleTimeout
      ..autoUncompress = false
      ..userAgent = 'Dovo/${config.appVersion}';
    _clients.add(client);
    if (isCancelled) client.close(force: true);
    return client;
  }

  /// The retryable form of [e], or null when it must not be retried.
  static RetryableDownloadError? retryableOf(Object e) {
    if (e is RetryableDownloadError) return e;
    if (e is TimeoutException) return const RetryableDownloadError(DownloadFailureKind.timeout);
    if (e is SocketException) {
      return _isDrop(e) ? const RetryableDownloadError(DownloadFailureKind.interrupted) : null;
    }
    if (e is HandshakeException || e is TlsException) return null;
    if (e is HttpException) return const RetryableDownloadError(DownloadFailureKind.interrupted);
    return null;
  }

  /// The failure kind of an error that ended a download ([DownloadCancelled] is `cancelled`).
  static DownloadFailureKind kindOf(Object e) {
    if (e is DownloadFailure) return e.kind;
    if (e is DownloadCancelled) return DownloadFailureKind.cancelled;
    final retryable = retryableOf(e);
    if (retryable != null) return retryable.kind;
    if (e is HandshakeException || e is TlsException) return DownloadFailureKind.secureConnection;
    if (e is SocketException) return _isDrop(e) ? DownloadFailureKind.interrupted : DownloadFailureKind.offline;
    if (e is TimeoutException) return DownloadFailureKind.timeout;
    if (e is FileSystemException) {
      final code = e.osError?.errorCode;
      if (code == 28 || code == 112 || (e.message + (e.osError?.message ?? '')).toLowerCase().contains('no space')) {
        return DownloadFailureKind.diskFull;
      }
      return DownloadFailureKind.interrupted;
    }
    return DownloadFailureKind.interrupted;
  }

  /// A connection that was up and then broke, as opposed to one that never opened (the same
  /// classification as the speed test).
  static bool _isDrop(SocketException error) {
    final text = '${error.message} ${error.osError?.message ?? ''}'.toLowerCase();
    return const ['reset', 'broken pipe', 'write failed', 'read failed', 'closed'].any(text.contains);
  }
}

/// `Content-Range: bytes <start>-<end>/<total>`.
final class _ContentRange {
  const _ContentRange(this.start, this.end, this.total);

  final int start;
  final int end;
  final int? total;

  static _ContentRange? tryParse(String? header) {
    if (header == null) return null;
    final m = RegExp(r'^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$').firstMatch(header);
    if (m == null) return null;
    return _ContentRange(int.parse(m.group(1)!), int.parse(m.group(2)!), m.group(3) == '*' ? null : int.parse(m.group(3)!));
  }
}
