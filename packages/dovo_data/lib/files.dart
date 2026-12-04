/// Generic file helpers for every media package: the file system port with its local and
/// fault-injecting implementations, crash-safe atomic writes, the deletion guard, the app roots,
/// file locators, the schema and migration framework of stored documents and the MP4 rewrap port.
/// Pure Dart (dart:io), no Flutter. Entry point: `package:dovo_data/files.dart`.
library;

export 'src/files/atomic_file.dart';
export 'src/files/document_schema.dart';
export 'src/files/media_locator.dart';
export 'src/files/media_rewrap_port.dart';
export 'src/files/owned_file_deleter.dart';
export 'src/files/store_fs.dart';
export 'src/files/store_roots.dart';
