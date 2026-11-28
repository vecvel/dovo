import 'package:flutter/foundation.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_platform/dovo_platform.dart';

/// A picker failure other than the user cancelling; [message] is safe to show to the user.
class MediaPickerException implements Exception {
  final String message;
  final Object? cause;

  const MediaPickerException(this.message, {this.cause});

  @override
  String toString() => message;
}

/// Whether [pickFolderPath] can show a folder picker on this platform (desktop only).
bool get canPickFolders => PlatformBridge.supportsDirectoryPicking;

/// Lets the user pick files of any supported kind and returns their paths; empty when cancelled.
/// Does not copy files into the app container. Throws [MediaPickerException].
Future<List<String>> pickOpenPaths() async {
  try {
    return await PlatformBridge.pickOpenFiles();
  } catch (e) {
    debugPrint('[MediaPicker] pickOpenFiles failed: $e');
    throw MediaPickerException("Couldn't open the selected files. Please try again.", cause: e);
  }
}

/// Lets the user pick videos and returns playable refs; empty when cancelled.
///
/// When [persist] is true on iOS/Android, picked temporary copies are moved into the app's
/// Documents/Imported folder first so saved video playlists keep working. When [persist] is false,
/// transient mobile copies omit Continue Watching history unless already inside Documents.
/// Throws [MediaPickerException].
Future<List<MediaRef>> pickVideoRefs({LibraryStorage? storage, bool persist = true}) async {
  final List<String> picked;
  try {
    picked = await PlatformBridge.pickVideoFiles();
  } catch (e) {
    debugPrint('[MediaPicker] pickVideoFiles failed: $e');
    throw MediaPickerException("Couldn't open the selected videos. Please try again.", cause: e);
  }
  if (picked.isEmpty) return const [];
  final store = storage ?? LibraryStorage();
  if (persist) {
    final paths = await store.importPickedFiles(picked);
    return paths.map(LibraryRepository.mediaRefForFile).toList();
  }
  return [
    for (final p in picked)
      LibraryRepository.mediaRefForFile(p).copyWith(
        recordHistory: !store.isMobile || await store.isInDeviceDirectory(p),
      ),
  ];
}

/// Lets the user pick a folder; null when cancelled or unsupported (see [canPickFolders]).
/// Throws [MediaPickerException].
Future<String?> pickFolderPath() async {
  if (!canPickFolders) return null;
  try {
    return await PlatformBridge.pickDirectory();
  } catch (e) {
    debugPrint('[MediaPicker] pickDirectory failed: $e');
    throw MediaPickerException("Couldn't open the folder picker. Please try again.", cause: e);
  }
}
