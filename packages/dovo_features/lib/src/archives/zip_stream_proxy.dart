import 'dart:async';
import 'dart:convert' show jsonEncode, utf8;
import 'dart:io';
import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:path/path.dart' as p;

import 'zip_inspector.dart';

final class _RegisteredZipEntry {
  _RegisteredZipEntry({
    required this.source,
    required this.entry,
    required this.groupKey,
  }) : dataOffset = entry.dataOffset;

  final ZipByteSource source;
  final ZipEntryInfo entry;
  final String? groupKey;
  int? dataOffset;
  Future<int>? _resolvingOffset;

  Future<int> resolveDataOffset() {
    final existing = dataOffset;
    if (existing != null) return Future<int>.value(existing);
    final pending = _resolvingOffset;
    if (pending != null) return pending;
    final work = ZipInspector.resolveDataOffset(source, entry).then((offset) {
      dataOffset = offset;
      return offset;
    }).whenComplete(() => _resolvingOffset = null);
    _resolvingOffset = work;
    return work;
  }
}

/// Loopback HTTP range server allowing AVPlayer and libmpv to stream & seek
/// Stored (`Method 0`) entries inside a local or remote `.zip` archive
/// without extracting or downloading the archive payload.
final class ZipStreamProxy {
  ZipStreamProxy._();

  static final ZipStreamProxy instance = ZipStreamProxy._();

  HttpServer? _server;
  Future<HttpServer>? _starting;
  int _nextId = 1;
  final Map<String, _RegisteredZipEntry> _entries = {};
  final Map<String, ({String groupKey, List<int> bytes})> _manifests = {};
  final Map<String, Set<ZipByteSource>> _ownedSourcesByGroup = {};
  final Map<String, List<void Function()>> _releaseCallbacksByGroup = {};

  Future<HttpServer> _ensureStarted() async {
    final running = _server;
    if (running != null) return running;
    final pending = _starting;
    if (pending != null) return pending;

    final startFuture = HttpServer.bind(InternetAddress.loopbackIPv4, 0).then((s) {
      _server = s;
      s.listen(
        _handleRequest,
        onError: (_) {},
        cancelOnError: false,
      );
      return s;
    });
    _starting = startFuture;
    try {
      return await startFuture;
    } finally {
      _starting = null;
    }
  }

  /// Registers [entry] from [source] and returns a seekable loopback HTTP URI.
  ///
  /// When [ownSource] is true, releasing [groupKey] closes [source]. Local header
  /// offsets are resolved lazily on first GET so multi-episode queues and
  /// `.dovomerge` manifests start instantaneously.
  Future<Uri> registerEntry(
    ZipByteSource source,
    ZipEntryInfo entry, {
    String? groupKey,
    bool ownSource = false,
  }) async {
    if (!entry.isStored) {
      throw ZipInspectException(
        'Cannot stream compressed entry "${entry.fileName}" directly',
      );
    }
    final server = await _ensureStarted();
    final id = 'z${_nextId++}';
    _entries[id] = _RegisteredZipEntry(
      source: source,
      entry: entry,
      groupKey: groupKey,
    );
    if (ownSource && groupKey != null) {
      (_ownedSourcesByGroup[groupKey] ??= <ZipByteSource>{}).add(source);
    }
    final safeName = Uri.encodeComponent(entry.fileName);
    return Uri.parse('http://127.0.0.1:${server.port}/entry/$id/$safeName');
  }

  /// Registers all Stored entries matching [entries] in order and builds
  /// playable [MediaRef] items for gapless queue/playlist playback.
  Future<List<MediaRef>> registerMediaSequence(
    ZipByteSource source,
    List<ZipEntryInfo> entries, {
    required String archiveTitle,
    String? groupKey,
    bool ownSource = true,
    void Function()? onRelease,
  }) async {
    final key = groupKey ?? 'group_${_nextId}';
    if (onRelease != null) {
      (_releaseCallbacksByGroup[key] ??= []).add(onRelease);
    }
    final refs = <MediaRef>[];
    final total = entries.length;
    for (var i = 0; i < total; i++) {
      final entry = entries[i];
      final uri = await registerEntry(
        source,
        entry,
        groupKey: key,
        ownSource: ownSource,
      );
      final title = total == 1
          ? _stripExt(entry.fileName)
          : '${_stripExt(archiveTitle)} • ${i + 1}/$total • ${_stripExt(entry.fileName)}';
      refs.add(
        MediaRef(
          id: 'zip:${key}_$i',
          title: title,
          pathOrUri: uri.toString(),
          isRemote: true,
          recordHistory: false,
        ),
      );
    }
    return refs;
  }

  /// Registers [entries] and builds one `.dovomerge` virtual-sequence manifest
  /// URL for seamless continuous playback without extracting the archive.
  Future<MediaRef> registerMergedStream(
    ZipByteSource source,
    List<ZipEntryInfo> entries, {
    required String archiveTitle,
    String? groupKey,
    bool ownSource = true,
    void Function()? onRelease,
  }) async {
    final key = groupKey ?? 'group_${_nextId}';
    if (entries.length == 1) {
      final refs = await registerMediaSequence(
        source,
        entries,
        archiveTitle: archiveTitle,
        groupKey: key,
        ownSource: ownSource,
        onRelease: onRelease,
      );
      return refs.single;
    }
    if (onRelease != null) {
      (_releaseCallbacksByGroup[key] ??= []).add(onRelease);
    }
    final items = <Map<String, String>>[];
    for (final entry in entries) {
      final uri = await registerEntry(
        source,
        entry,
        groupKey: key,
        ownSource: ownSource,
      );
      items.add({
        'url': uri.toString(),
        'title': _stripExt(entry.fileName),
      });
    }
    final server = await _ensureStarted();
    final manifestId = 'm${_nextId++}';
    final cleanTitle = _stripExt(archiveTitle);
    _manifests[manifestId] = (
      groupKey: key,
      bytes: utf8.encode(jsonEncode({'title': cleanTitle, 'items': items})),
    );
    final safeFile = Uri.encodeComponent('$cleanTitle.dovomerge');
    return MediaRef(
      id: 'zip_merged:$key',
      title: cleanTitle,
      pathOrUri: 'http://127.0.0.1:${server.port}/merged/$manifestId/$safeFile',
      isRemote: true,
      recordHistory: false,
    );
  }

  /// Releases all registered entries and owned [ZipByteSource]s for [groupKey].
  Future<void> releaseGroup(String groupKey) async {
    _entries.removeWhere((_, v) => v.groupKey == groupKey);
    _manifests.removeWhere((_, v) => v.groupKey == groupKey);
    final sources = _ownedSourcesByGroup.remove(groupKey);
    if (sources != null) {
      for (final s in sources) {
        await s.close();
      }
    }
    final callbacks = _releaseCallbacksByGroup.remove(groupKey);
    if (callbacks != null) {
      for (final cb in callbacks) {
        cb();
      }
    }
  }

  /// Stops the loopback server (useful in tests or shutdown).
  Future<void> dispose() async {
    final server = _server;
    _server = null;
    _entries.clear();
    final allSources = _ownedSourcesByGroup.values.expand((s) => s).toList();
    _ownedSourcesByGroup.clear();
    for (final s in allSources) {
      await s.close();
    }
    await server?.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }

      final segments = request.uri.pathSegments;
      if (segments.length >= 2 && segments[0] == 'merged') {
        final manifest = _manifests[segments[1]];
        if (manifest == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/json')
          ..headers.set('Cache-Control', 'no-store')
          ..headers.contentLength = manifest.bytes.length;
        if (request.method != 'HEAD') {
          request.response.add(manifest.bytes);
        }
        await request.response.close();
        return;
      }
      if (segments.length < 2 || segments[0] != 'entry') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final record = _entries[segments[1]];
      if (record == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final totalSize = record.entry.compressedSize;
      final res = request.response;
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.set(HttpHeaders.contentTypeHeader, _mimeFor(record.entry.fileName));
      res.headers.set('Cache-Control', 'no-store');

      if (totalSize == 0) {
        res.statusCode = HttpStatus.ok;
        res.headers.contentLength = 0;
        await res.close();
        return;
      }

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      var start = 0;
      var end = totalSize - 1;
      var partial = false;

      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        partial = true;
        final spec = rangeHeader.substring(6).split(',').first.trim();
        final dash = spec.indexOf('-');
        if (dash == -1) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
          await res.close();
          return;
        }
        final left = spec.substring(0, dash).trim();
        final right = spec.substring(dash + 1).trim();
        if (left.isEmpty) {
          final suffix = int.tryParse(right);
          if (suffix == null || suffix <= 0) {
            res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
            await res.close();
            return;
          }
          start = math.max(0, totalSize - suffix);
          end = totalSize - 1;
        } else {
          final parsedStart = int.tryParse(left);
          final parsedEnd = right.isEmpty ? totalSize - 1 : int.tryParse(right);
          if (parsedStart == null ||
              parsedEnd == null ||
              parsedStart < 0 ||
              parsedStart >= totalSize ||
              parsedEnd < parsedStart) {
            res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
            await res.close();
            return;
          }
          start = parsedStart;
          end = math.min(totalSize - 1, parsedEnd);
        }
      }

      final length = end - start + 1;
      res.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
      res.headers.contentLength = length;
      if (partial) {
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$totalSize',
        );
      }

      if (request.method == 'HEAD') {
        await res.close();
        return;
      }

      final dataOffset = await record.resolveDataOffset();
      await for (final chunk in record.source.streamRange(
        dataOffset + start,
        length,
        chunkSize: math.min(length, 2 * 1024 * 1024),
      )) {
        res.add(chunk);
      }
      await res.close();
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  static String _stripExt(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  static String _mimeFor(String name) {
    switch (p.extension(name).toLowerCase()) {
      case '.mp4':
      case '.m4v':
        return 'video/mp4';
      case '.mov':
        return 'video/quicktime';
      case '.mkv':
        return 'video/x-matroska';
      case '.webm':
        return 'video/webm';
      case '.ts':
        return 'video/mp2t';
      case '.avi':
        return 'video/x-msvideo';
      case '.mp3':
        return 'audio/mpeg';
      case '.m4a':
        return 'audio/mp4';
      case '.wav':
        return 'audio/wav';
      default:
        return 'application/octet-stream';
    }
  }
}
