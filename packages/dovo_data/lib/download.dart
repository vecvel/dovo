/// Resumable, verified downloads of pinned files (the speech and speaker models, the content fonts):
/// ranged requests with retries, a sidecar per partial, SHA-256 in an isolate. Pure Dart (dart:io),
/// no Flutter. Entry point: `package:dovo_data/download.dart`.
library;

export 'src/download/file_hash.dart';
export 'src/download/partial_sidecar.dart';
export 'src/download/verified_download.dart';
