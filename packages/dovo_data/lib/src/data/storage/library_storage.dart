import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persistent storage checks and iOS container path rebasing for Dovo's unified library.
class LibraryStorage {
  LibraryStorage({
    bool? isMobile,
    Future<Directory> Function()? supportDirectory,
    String? containerPath,
  })  : isMobile = isMobile ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid)),
        _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
        _containerOverride = containerPath;

  final bool isMobile;
  final Future<Directory> Function() _supportDirectory;
  final String? _containerOverride;

  static final _iosContainer = RegExp(r'^(.*/Containers/Data/Application/)([0-9A-Fa-f-]{36})(?=/)');

  late final RegExpMatch? _currentContainer =
      _iosContainer.firstMatch(_containerOverride ?? Directory.systemTemp.path);

  /// Whether [path] is persistent across restarts (always true on desktop; on mobile only when
  /// inside Dovo's managed application-support directory rather than transient picker caches).
  Future<bool> isPersistentPath(String path) async {
    if (!isMobile) return true;
    try {
      final support = await _supportDirectory();
      return p.isWithin(_canonical(support.path), _canonical(path));
    } catch (_) {
      return false;
    }
  }

  /// Rebases a stored absolute path from a previous iOS app container onto the current one.
  ///
  /// iOS may move the app container (new UUID) on app updates, which would otherwise break
  /// every persisted path to imported files. Other paths are returned unchanged.
  String resolveStoredPath(String path) {
    final current = _currentContainer;
    if (current == null) return path;
    final stored = _iosContainer.firstMatch(path);
    if (stored == null || stored.group(2) == current.group(2)) return path;
    return '${stored.group(1)}${current.group(2)}${path.substring(stored.end)}';
  }

  static String _canonical(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } catch (_) {
      return p.normalize(p.absolute(path));
    }
  }
}
