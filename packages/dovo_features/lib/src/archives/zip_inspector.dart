import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_library/dovo_library.dart';
import 'package:flutter/foundation.dart' show immutable;
import 'package:path/path.dart' as p;

/// Reason a ZIP archive could not be inspected before extraction.
@immutable
final class ZipInspectException implements Exception {
  const ZipInspectException(this.message, {this.rangeUnsupported = false});

  final String message;

  /// True when a remote HTTP server does not support `Accept-Ranges: bytes`
  /// or `Content-Length`, meaning the file must be downloaded first.
  final bool rangeUnsupported;

  @override
  String toString() => 'ZipInspectException($message)';
}

/// Abstract random-access byte reader over either a local file, memory buffer,
/// or remote HTTP `Range` endpoint.
abstract class ZipByteSource {
  Future<int> get length;

  /// Reads up to [byteCount] bytes starting at [offset].
  Future<Uint8List> readRange(int offset, int byteCount);

  /// Streams bytes `[offset, offset + byteCount)` in bounded chunks.
  Stream<Uint8List> streamRange(
    int offset,
    int byteCount, {
    int chunkSize = 256 * 1024,
  }) async* {
    var cursor = offset;
    var remaining = byteCount;
    while (remaining > 0) {
      final take = math.min(chunkSize, remaining);
      final chunk = await readRange(cursor, take);
      if (chunk.isEmpty) break;
      yield chunk;
      cursor += chunk.length;
      remaining -= chunk.length;
    }
  }

  Future<void> close();
}

/// In-memory [ZipByteSource] for small blobs and unit tests.
final class MemoryZipByteSource extends ZipByteSource {
  MemoryZipByteSource(this.bytes);

  final Uint8List bytes;

  @override
  Future<int> get length async => bytes.length;

  @override
  Future<Uint8List> readRange(int offset, int byteCount) async {
    if (offset < 0 || offset >= bytes.length || byteCount <= 0) {
      return Uint8List(0);
    }
    final end = math.min(bytes.length, offset + byteCount);
    return Uint8List.sublistView(bytes, offset, end);
  }

  @override
  Future<void> close() async {}
}

/// Local file [ZipByteSource] backed by a serialized [RandomAccessFile].
final class LocalFileZipByteSource extends ZipByteSource {
  LocalFileZipByteSource(this.file);

  final File file;
  RandomAccessFile? _raf;
  int? _length;
  Future<void> _serial = Future<void>.value();
  bool _closed = false;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _serial.then((_) => action());
    _serial = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<RandomAccessFile> _open() async {
    if (_closed) {
      throw const ZipInspectException('Archive source closed');
    }
    if (_raf != null) return _raf!;
    if (!await file.exists()) {
      throw ZipInspectException('Archive not found: ${file.path}');
    }
    final opened = await file.open(mode: FileMode.read);
    _raf = opened;
    _length ??= await opened.length();
    return opened;
  }

  @override
  Future<int> get length async {
    if (_length != null) return _length!;
    return _serialized(() async {
      await _open();
      return _length ?? 0;
    });
  }

  @override
  Future<Uint8List> readRange(int offset, int byteCount) {
    return _serialized(() async {
      final raf = await _open();
      final total = _length ?? await raf.length();
      if (offset < 0 || offset >= total || byteCount <= 0) {
        return Uint8List(0);
      }
      final clamped = math.min(byteCount, total - offset);
      await raf.setPosition(offset);
      return raf.read(clamped);
    });
  }

  @override
  Future<void> close() {
    return _serialized(() async {
      _closed = true;
      final raf = _raf;
      _raf = null;
      await raf?.close();
    });
  }
}

/// Remote HTTP/HTTPS [ZipByteSource] using explicit `Range: bytes=start-end`
/// with manual redirect tracking and `autoUncompress = false` so binary byte
/// offsets match the remote container verbatim.
final class HttpRangeZipByteSource extends ZipByteSource {
  HttpRangeZipByteSource(
    this.uri, {
    HttpClient? client,
    Map<String, String> headers = const {},
  })  : _client = (client ?? HttpClient())..autoUncompress = false,
        _ownsClient = client == null,
        _headers = headers;

  final Uri uri;
  final HttpClient _client;
  final bool _ownsClient;
  final Map<String, String> _headers;

  Uri? _resolvedUri;
  int? _length;
  bool _probed = false;
  bool _closed = false;

  static const int _maxRedirects = 8;
  static const Duration _requestTimeout = Duration(seconds: 12);

  Future<HttpClientResponse> _getWithRange(String rangeHeader) async {
    var current = _resolvedUri ?? uri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final req = await _client.getUrl(current).timeout(_requestTimeout);
      req.followRedirects = false;
      _headers.forEach(req.headers.set);
      req.headers.set(HttpHeaders.userAgentHeader, 'Dovo/1.2');
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      req.headers.set(HttpHeaders.rangeHeader, rangeHeader);
      final res = await req.close().timeout(_requestTimeout);
      if (_isRedirect(res.statusCode)) {
        final location = res.headers.value(HttpHeaders.locationHeader);
        await res.drain<void>();
        if (location == null || location.isEmpty) {
          throw const ZipInspectException(
            'Redirect without Location header',
            rangeUnsupported: true,
          );
        }
        current = current.resolve(location);
        _resolvedUri = current;
        continue;
      }
      _resolvedUri = current;
      return res;
    }
    throw const ZipInspectException('Too many redirects', rangeUnsupported: true);
  }

  static bool _isRedirect(int status) =>
      status == HttpStatus.movedPermanently ||
      status == HttpStatus.found ||
      status == HttpStatus.seeOther ||
      status == HttpStatus.temporaryRedirect ||
      status == 308;

  Future<void> _abortResponse(HttpClientResponse res) async {
    final sub = res.listen((_) {}, onError: (_) {});
    await sub.cancel().catchError((_) {});
  }

  Future<void> _probe() async {
    if (_probed) return;
    if (_closed) throw const ZipInspectException('Remote source closed');

    // Probe a 1-byte Range request following redirects so we see whether the
    // final endpoint supports byte ranges and reports exact total size.
    final res = await _getWithRange('bytes=0-0');
    if (res.statusCode == HttpStatus.partialContent) {
      await _abortResponse(res);
      final total = _parseTotalFromContentRange(
        res.headers.value(HttpHeaders.contentRangeHeader),
      );
      if (total != null && total > 0) {
        _length = total;
        _probed = true;
        return;
      }
    } else {
      // Cancel immediately without draining full 200 OK archive payloads.
      await _abortResponse(res);
    }

    if (res.statusCode >= 400) {
      throw ZipInspectException(
        'Remote server returned HTTP ${res.statusCode}',
        rangeUnsupported: true,
      );
    }

    throw const ZipInspectException(
      'Remote server does not support byte-range reads',
      rangeUnsupported: true,
    );
  }

  static int? _parseTotalFromContentRange(String? header) {
    if (header == null) return null;
    final slash = header.lastIndexOf('/');
    if (slash == -1) return null;
    final totalStr = header.substring(slash + 1).trim();
    if (totalStr == '*') return null;
    return int.tryParse(totalStr);
  }

  @override
  Future<int> get length async {
    await _probe();
    return _length ?? 0;
  }

  @override
  Future<Uint8List> readRange(int offset, int byteCount) async {
    await _probe();
    final total = _length ?? 0;
    if (offset < 0 || offset >= total || byteCount <= 0) {
      return Uint8List(0);
    }
    final end = math.min(total - 1, offset + byteCount - 1);
    final expectedLength = end - offset + 1;
    final res = await _getWithRange('bytes=$offset-$end');
    if (res.statusCode != HttpStatus.partialContent) {
      await _abortResponse(res);
      throw ZipInspectException(
        'HTTP range request returned status ${res.statusCode}',
        rangeUnsupported: true,
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(_requestTimeout)) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    if (bytes.length < expectedLength) {
      throw const ZipInspectException(
        'Incomplete byte-range response from server',
        rangeUnsupported: true,
      );
    }
    return bytes.length == expectedLength
        ? bytes
        : Uint8List.sublistView(bytes, 0, expectedLength);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_ownsClient) {
      _client.close(force: true);
    }
  }
}

/// One classified entry discovered inside a ZIP archive without extracting it.
@immutable
final class ZipEntryInfo {
  const ZipEntryInfo({
    required this.entryPath,
    required this.fileName,
    required this.compressionMethod,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.crc32,
    required this.localHeaderOffset,
    required this.isEncrypted,
    required this.fileClass,
    this.dataOffset,
  });

  /// Safe normalized POSIX-style archive path (never starts with `/` or `..`).
  final String entryPath;

  /// Base filename of the entry.
  final String fileName;

  /// ZIP compression method (`0` = stored/uncompressed, `8` = deflate, `99` = AE-x).
  final int compressionMethod;

  final int compressedSize;
  final int uncompressedSize;
  final int crc32;
  final int localHeaderOffset;
  final bool isEncrypted;
  final FileClass fileClass;

  /// Exact byte offset of compressed/stored payload once Local File Header is read.
  final int? dataOffset;

  FileKind get kind => fileClass.kind;

  /// Stored (`0`) and unencrypted entries can be streamed directly via HTTP Range.
  bool get isStored => compressionMethod == 0 && !isEncrypted;

  /// Supported by built-in pure-Dart extractor (Stored + Deflate, unencrypted).
  bool get canExtractNatively =>
      !isEncrypted && (compressionMethod == 0 || compressionMethod == 8);

  ZipEntryInfo copyWith({int? dataOffset}) => ZipEntryInfo(
        entryPath: entryPath,
        fileName: fileName,
        compressionMethod: compressionMethod,
        compressedSize: compressedSize,
        uncompressedSize: uncompressedSize,
        crc32: crc32,
        localHeaderOffset: localHeaderOffset,
        isEncrypted: isEncrypted,
        fileClass: fileClass,
        dataOffset: dataOffset ?? this.dataOffset,
      );
}

/// Summary of an inspected `.zip` archive.
@immutable
final class ZipInspection {
  const ZipInspection({
    required this.archiveName,
    required this.archiveSizeBytes,
    required this.entries,
  });

  final String archiveName;
  final int archiveSizeBytes;
  final List<ZipEntryInfo> entries;

  List<ZipEntryInfo> get videos =>
      entries.where((e) => e.kind == FileKind.video).toList(growable: false);

  List<ZipEntryInfo> get photos =>
      entries.where((e) => e.kind == FileKind.photo).toList(growable: false);

  List<ZipEntryInfo> get audio =>
      entries.where((e) => e.kind == FileKind.audio).toList(growable: false);

  List<ZipEntryInfo> get documents => entries
      .where((e) => e.kind == FileKind.document || e.kind == FileKind.other)
      .toList(growable: false);

  bool get isEmpty => entries.isEmpty;
  bool get hasVideos => videos.isNotEmpty;
  bool get hasPhotos => photos.isNotEmpty;
  bool get hasAudio => audio.isNotEmpty;
  bool get hasDocuments => documents.isNotEmpty;

  bool get onlyVideos =>
      entries.isNotEmpty && videos.length == entries.length;

  bool get onlyPhotos =>
      entries.isNotEmpty && photos.length == entries.length;

  bool get onlyAudio =>
      entries.isNotEmpty && audio.length == entries.length;

  bool get allVideosStored =>
      videos.isNotEmpty && videos.every((v) => v.isStored);

  bool get hasEncrypted => entries.any((e) => e.isEncrypted);

  bool get hasUnsupportedCompression =>
      entries.any((e) => !e.canExtractNatively);

  int get totalUncompressedBytes =>
      entries.fold<int>(0, (sum, e) => sum + e.uncompressedSize);

  int get totalCompressedBytes =>
      entries.fold<int>(0, (sum, e) => sum + e.compressedSize);

  /// Natural filename order (so `part2` precedes `part10`) for playlist/merge.
  List<ZipEntryInfo> get orderedVideos {
    final list = [...videos];
    list.sort((a, b) => compareNaturalNames(a.entryPath, b.entryPath));
    return list;
  }

  /// Natural compare helper (`part 2` < `part 10`).
  static int compareNaturalNames(String a, String b) {
    final la = a.toLowerCase();
    final lb = b.toLowerCase();
    var ia = 0;
    var ib = 0;
    while (ia < la.length && ib < lb.length) {
      final ca = la.codeUnitAt(ia);
      final cb = lb.codeUnitAt(ib);
      final aDigit = ca >= 48 && ca <= 57;
      final bDigit = cb >= 48 && cb <= 57;
      if (aDigit && bDigit) {
        var endA = ia;
        while (endA < la.length &&
            la.codeUnitAt(endA) >= 48 &&
            la.codeUnitAt(endA) <= 57) {
          endA++;
        }
        var endB = ib;
        while (endB < lb.length &&
            lb.codeUnitAt(endB) >= 48 &&
            lb.codeUnitAt(endB) <= 57) {
          endB++;
        }
        final numA = int.tryParse(la.substring(ia, endA)) ?? 0;
        final numB = int.tryParse(lb.substring(ib, endB)) ?? 0;
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
        final lenCmp = (endA - ia).compareTo(endB - ib);
        if (lenCmp != 0) return lenCmp;
        ia = endA;
        ib = endB;
      } else {
        final cmp = ca.compareTo(cb);
        if (cmp != 0) return cmp;
        ia++;
        ib++;
      }
    }
    return la.length.compareTo(lb.length);
  }
}

/// Pure-Dart ZIP Central Directory inspector supporting Standard ZIP & ZIP64.
final class ZipInspector {
  const ZipInspector._();

  static const int _eocdSignature = 0x06054b50;
  static const int _zip64LocatorSignature = 0x07064b50;
  static const int _zip64EocdSignature = 0x06064b50;
  static const int _cdHeaderSignature = 0x02014b50;
  static const int _localHeaderSignature = 0x04034b50;

  /// Maximum comment length in EOCD (65535) + fixed EOCD size (22).
  static const int _maxTailBytes = 65557;

  /// Small tail probe handles almost all ZIPs (no comment / short comment)
  /// without transferring up to 64 KB over slow connections.
  static const int _quickTailBytes = 4096;

  /// Inspects [source] by reading only the tail EOCD and Central Directory.
  static Future<ZipInspection> inspect(
    ZipByteSource source, {
    required String archiveName,
  }) async {
    final totalLength = await source.length;
    if (totalLength < 22) {
      throw const ZipInspectException('File is too small to be a ZIP archive');
    }

    var tailSize = math.min(totalLength, _quickTailBytes);
    var tailOffset = totalLength - tailSize;
    var tail = await source.readRange(tailOffset, tailSize);
    var eocdRel = _findEocdOffset(tail, tailOffset: tailOffset);

    if (eocdRel < 0 && tailSize < math.min(totalLength, _maxTailBytes)) {
      tailSize = math.min(totalLength, _maxTailBytes);
      tailOffset = totalLength - tailSize;
      tail = await source.readRange(tailOffset, tailSize);
      eocdRel = _findEocdOffset(tail, tailOffset: tailOffset);
    }
    if (eocdRel < 0) {
      throw const ZipInspectException('End of Central Directory not found');
    }

    final tailView = ByteData.sublistView(tail);
    var entryCount = tailView.getUint16(eocdRel + 10, Endian.little);
    var cdSize = tailView.getUint32(eocdRel + 12, Endian.little);
    var cdOffset = tailView.getUint32(eocdRel + 16, Endian.little);

    // Handle ZIP64 when any 32-bit/16-bit sentinel is maxed out.
    final needsZip64 = entryCount == 0xffff ||
        cdSize == 0xffffffff ||
        cdOffset == 0xffffffff;
    if (needsZip64) {
      final locatorRel = eocdRel - 20;
      if (locatorRel >= 0 &&
          tailView.getUint32(locatorRel, Endian.little) ==
              _zip64LocatorSignature) {
        final zip64EocdOffset =
            tailView.getUint64(locatorRel + 8, Endian.little);
        final z64Bytes = await source.readRange(zip64EocdOffset, 56);
        if (z64Bytes.length >= 56) {
          final z64View = ByteData.sublistView(z64Bytes);
          if (z64View.getUint32(0, Endian.little) == _zip64EocdSignature) {
            entryCount = z64View.getUint64(32, Endian.little);
            cdSize = z64View.getUint64(40, Endian.little);
            cdOffset = z64View.getUint64(48, Endian.little);
          }
        }
      }
    }

    if (cdOffset < 0 || cdSize < 0 || cdOffset + cdSize > totalLength) {
      throw const ZipInspectException('Invalid ZIP Central Directory bounds');
    }

    final Uint8List cdBytes;
    if (cdSize == 0) {
      cdBytes = Uint8List(0);
    } else if (cdOffset >= tailOffset && cdOffset + cdSize <= totalLength) {
      final relStart = cdOffset - tailOffset;
      cdBytes = Uint8List.sublistView(tail, relStart, relStart + cdSize);
    } else {
      cdBytes = await _readExactRange(source, cdOffset, cdSize);
    }
    final entries = _parseCentralDirectory(cdBytes, expectedCount: entryCount);

    return ZipInspection(
      archiveName: archiveName,
      archiveSizeBytes: totalLength,
      entries: entries,
    );
  }

  /// Resolves the exact byte offset where [entry]'s payload starts.
  static Future<int> resolveDataOffset(
    ZipByteSource source,
    ZipEntryInfo entry,
  ) async {
    if (entry.dataOffset != null) return entry.dataOffset!;
    final header = await source.readRange(entry.localHeaderOffset, 30);
    if (header.length < 30) {
      throw ZipInspectException(
        'Truncated local header for ${entry.fileName}',
      );
    }
    final view = ByteData.sublistView(header);
    final sig = view.getUint32(0, Endian.little);
    if (sig != _localHeaderSignature) {
      throw ZipInspectException(
        'Invalid local header signature for ${entry.fileName}',
      );
    }
    final nameLen = view.getUint16(26, Endian.little);
    final extraLen = view.getUint16(28, Endian.little);
    return entry.localHeaderOffset + 30 + nameLen + extraLen;
  }

  static Future<Uint8List> _readExactRange(
    ZipByteSource source,
    int offset,
    int length,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in source.streamRange(offset, length)) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static int _findEocdOffset(Uint8List tail, {required int tailOffset}) {
    final view = ByteData.sublistView(tail);
    // Pass 1: exact standard EOCD ending flush with EOF.
    for (var i = tail.length - 22; i >= 0; i--) {
      if (view.getUint32(i, Endian.little) == _eocdSignature) {
        final commentLen = view.getUint16(i + 20, Endian.little);
        if (i + 22 + commentLen == tail.length) {
          return i;
        }
      }
    }
    // Pass 2: tolerate trailing zero-padding bytes after EOCD (seen in some
    // multipart/CDN uploads) if Central Directory bounds or ZIP64 locator align.
    for (var i = tail.length - 22; i >= 0; i--) {
      if (view.getUint32(i, Endian.little) != _eocdSignature) continue;
      final commentLen = view.getUint16(i + 20, Endian.little);
      final eocdEnd = i + 22 + commentLen;
      if (eocdEnd >= tail.length) continue;
      var trailingAllZero = true;
      for (var k = eocdEnd; k < tail.length; k++) {
        if (tail[k] != 0) {
          trailingAllZero = false;
          break;
        }
      }
      if (!trailingAllZero) continue;
      final eocdAbsOffset = tailOffset + i;
      final cdSize = view.getUint32(i + 12, Endian.little);
      final cdOffset = view.getUint32(i + 16, Endian.little);
      final hasZip64Locator = i >= 20 &&
          view.getUint32(i - 20, Endian.little) == _zip64LocatorSignature;
      final validStandardCd = cdOffset + cdSize <= eocdAbsOffset;
      if (hasZip64Locator || validStandardCd) {
        return i;
      }
    }
    return -1;
  }

  static List<ZipEntryInfo> _parseCentralDirectory(
    Uint8List cdBytes, {
    required int expectedCount,
  }) {
    final view = ByteData.sublistView(cdBytes);
    final entries = <ZipEntryInfo>[];
    var pos = 0;

    while (pos + 46 <= cdBytes.length && entries.length <= expectedCount + 1024) {
      final sig = view.getUint32(pos, Endian.little);
      if (sig != _cdHeaderSignature) break;

      final flags = view.getUint16(pos + 8, Endian.little);
      final method = view.getUint16(pos + 10, Endian.little);
      final crc32 = view.getUint32(pos + 16, Endian.little);
      var compressedSize = view.getUint32(pos + 20, Endian.little);
      var uncompressedSize = view.getUint32(pos + 24, Endian.little);
      final nameLen = view.getUint16(pos + 28, Endian.little);
      final extraLen = view.getUint16(pos + 30, Endian.little);
      final commentLen = view.getUint16(pos + 32, Endian.little);
      var localHeaderOffset = view.getUint32(pos + 42, Endian.little);

      final recordEnd = pos + 46 + nameLen + extraLen + commentLen;
      if (recordEnd > cdBytes.length) break;

      final nameBytes = Uint8List.sublistView(cdBytes, pos + 46, pos + 46 + nameLen);
      final isUtf8 = (flags & 0x0800) != 0;
      final rawName = isUtf8
          ? utf8.decode(nameBytes, allowMalformed: true)
          : _decodeLegacyZipName(nameBytes);

      // Read ZIP64 extra field (tag 0x0001) if any 32-bit field is sentinel.
      final extraStart = pos + 46 + nameLen;
      final extraEnd = extraStart + extraLen;
      if (compressedSize == 0xffffffff ||
          uncompressedSize == 0xffffffff ||
          localHeaderOffset == 0xffffffff) {
        final z64 = _readZip64Extra(
          cdBytes,
          extraStart,
          extraEnd,
          needUncompressed: uncompressedSize == 0xffffffff,
          needCompressed: compressedSize == 0xffffffff,
          needOffset: localHeaderOffset == 0xffffffff,
        );
        uncompressedSize = z64.$1 ?? uncompressedSize;
        compressedSize = z64.$2 ?? compressedSize;
        localHeaderOffset = z64.$3 ?? localHeaderOffset;
      }

      pos = recordEnd;

      final normalized = _sanitizeEntryPath(rawName);
      if (normalized == null) continue;

      final baseName = p.posix.basename(normalized);
      if (_isJunkEntry(normalized, baseName)) continue;

      final isEncrypted = (flags & 0x0001) != 0 || method == 99;
      entries.add(
        ZipEntryInfo(
          entryPath: normalized,
          fileName: baseName,
          compressionMethod: method,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          crc32: crc32,
          localHeaderOffset: localHeaderOffset,
          isEncrypted: isEncrypted,
          fileClass: classify(fileName: baseName),
        ),
      );
    }

    return entries;
  }

  static (int?, int?, int?) _readZip64Extra(
    Uint8List bytes,
    int start,
    int end, {
    required bool needUncompressed,
    required bool needCompressed,
    required bool needOffset,
  }) {
    final view = ByteData.sublistView(bytes);
    var pCursor = start;
    while (pCursor + 4 <= end) {
      final headerId = view.getUint16(pCursor, Endian.little);
      final dataSize = view.getUint16(pCursor + 2, Endian.little);
      final fieldStart = pCursor + 4;
      final fieldEnd = fieldStart + dataSize;
      if (fieldEnd > end) break;
      if (headerId == 0x0001) {
        var cursor = fieldStart;
        int? uSize;
        int? cSize;
        int? offset;
        if (needUncompressed && cursor + 8 <= fieldEnd) {
          uSize = view.getUint64(cursor, Endian.little);
          cursor += 8;
        }
        if (needCompressed && cursor + 8 <= fieldEnd) {
          cSize = view.getUint64(cursor, Endian.little);
          cursor += 8;
        }
        if (needOffset && cursor + 8 <= fieldEnd) {
          offset = view.getUint64(cursor, Endian.little);
        }
        return (uSize, cSize, offset);
      }
      pCursor = fieldEnd;
    }
    return (null, null, null);
  }

  static String _decodeLegacyZipName(Uint8List bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  static String? _sanitizeEntryPath(String raw) {
    if (raw.isEmpty || raw.endsWith('/')) return null;
    final slashFixed = raw.replaceAll('\\', '/');
    final segments = slashFixed
        .split('/')
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    if (segments.isEmpty) return null;
    return segments.join('/');
  }

  static bool _isJunkEntry(String path, String baseName) {
    if (path == '__MACOSX' || path.startsWith('__MACOSX/')) return true;
    if (baseName.startsWith('._')) return true;
    if (baseName == '.DS_Store' || baseName == 'Thumbs.db') return true;
    return false;
  }
}
