// OWNER: AI-09
//
// Pieces the speech and the speaker model stores share: the lock that runs their file work one
// section at a time, and staging a local model file without the network.

import 'dart:async';
import 'dart:io';

import 'package:dovo_data/download.dart' show sha256OfFile;

import '../catalog/speech_model_catalog.dart';
import '../contracts/failures.dart';
import 'model_downloader.dart';

/// Runs async sections one after another.
final class SerialLock {
  Future<void> _tail = Future<void>.value();

  /// Runs [section] after every section started before it has finished.
  Future<T> run<T>(Future<T> Function() section) {
    final gate = Completer<void>();
    final previous = _tail;
    _tail = gate.future;
    return previous.then((_) => section()).whenComplete(gate.complete);
  }
}

/// Copies the file at [path] to the `.part` of [spec] in [layout] and checks its size, SHA-256 and
/// header ([hasHeader]). On a bad copy [onMismatch] runs and `ModelDownloadFailure` is thrown; the
/// caller then commits the part. [prepare] runs first. Throws [UnsupportedError] in release builds.
Future<void> stageModelFromFile(
  SpeechModelSpec spec,
  String path, {
  required ModelStoreLayout layout,
  required Future<void> Function() prepare,
  required Future<bool> Function(String part) hasHeader,
  required Future<void> Function(String part) onMismatch,
}) async {
  if (const bool.fromEnvironment('dart.vm.product')) {
    throw UnsupportedError('installFromFile is available in debug and profile builds only.');
  }
  await prepare();
  await Directory(layout.dir).create(recursive: true);
  final source = File(path);
  if (await source.length() != spec.bytes) throw const ModelDownloadFailure(ModelDownloadFailureKind.sizeMismatch);
  final part = layout.partOf(spec);
  await source.copy(part);
  if (await sha256OfFile(part) != spec.sha256.toLowerCase() || !await hasHeader(part)) {
    await onMismatch(part);
    throw const ModelDownloadFailure(ModelDownloadFailureKind.checksumMismatch);
  }
}
