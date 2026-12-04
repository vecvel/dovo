// Streaming SHA-256 of a file in a background isolate, so the UI thread never hashes a large
// download.

library;

import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// Lowercase hex SHA-256 of the file at [path], streamed in 1 MiB blocks inside [Isolate.run].
/// Throws [FileSystemException] when unreadable.
Future<String> sha256OfFile(String path) => Isolate.run(() => sha256OfFileSync(path));

/// Synchronous worker of [sha256OfFile] (also used by tests).
String sha256OfFileSync(String path) {
  final raf = File(path).openSync();
  try {
    final output = _DigestSink();
    final sink = sha256.startChunkedConversion(output);
    while (true) {
      final block = raf.readSync(1024 * 1024);
      if (block.isEmpty) break;
      sink.add(block);
    }
    sink.close();
    return output.value.toString();
  } finally {
    raf.closeSync();
  }
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
