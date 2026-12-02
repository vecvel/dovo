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

/// Test override for [canPickFolders]; null uses the real platform capability.
@visibleForTesting
bool? canPickFoldersOverride;

/// Whether [pickFolderPath] can show a folder picker on this platform (desktop only).
bool get canPickFolders => canPickFoldersOverride ?? PlatformBridge.supportsDirectoryPicking;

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

/// Lets the user pick videos and returns playable refs directly without copying into Documents.
/// Transient mobile picker copies omit Continue Watching history unless already inside Dovo's
/// managed storage. Throws [MediaPickerException].
Future<List<MediaRef>> pickVideoRefs({LibraryStorage? storage}) async {
  final List<String> picked;
  try {
    picked = await PlatformBridge.pickVideoFiles();
  } catch (e) {
    debugPrint('[MediaPicker] pickVideoFiles failed: $e');
    throw MediaPickerException("Couldn't open the selected videos. Please try again.", cause: e);
  }
  if (picked.isEmpty) return const [];
  final store = storage ?? LibraryStorage();
  return [
    for (final p in picked)
      LibraryRepository.mediaRefForFile(p).copyWith(
        recordHistory: await store.isPersistentPath(p),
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
