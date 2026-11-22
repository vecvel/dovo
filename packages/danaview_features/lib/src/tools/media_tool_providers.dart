import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_data/danaview_data.dart';
import 'package:danaview_library_native/danaview_library_native.dart';
import 'package:danaview_platform/danaview_platform.dart';

import 'media_info_reader.dart';

/// Reads container and track details of a video or audio file; override with a fake in tests.
final mediaInspectorProvider = Provider<MediaInspector>((ref) => const MediaInspector());

/// Reads any file Media info supports (video, audio, photo, document); its video and audio reader
/// is [mediaInspectorProvider]'s.
final mediaInfoReaderProvider = Provider<MediaInfoReader>((ref) => MediaInfoReader(media: ref.watch(mediaInspectorProvider)));

/// Where Media info gets files from. Picked files are only read: they are temporary copies in a
/// staging folder of their own, emptied before each pick, and never imported into the library.
abstract class MediaInfoPicker {
  const MediaInfoPicker();

  /// Whether [pickFromPhotos] exists here (iPhone, iPad, Mac and Android).
  bool get canPickPhotos;

  /// The system photo picker (photos and videos); the picked item's path, or null when cancelled.
  Future<String?> pickFromPhotos();

  /// The system file picker for any supported type; the picked file's path, or null when cancelled.
  Future<String?> pickFromFiles();
}

/// Uniform type identifiers the Files picker offers (videos, audio, photos and documents).
const List<String> mediaInfoFileTypes = [
  'public.audiovisual-content',
  'public.movie',
  'public.audio',
  'public.image',
  'com.adobe.pdf',
  'public.text',
  'public.rtf',
  'org.openxmlformats.wordprocessingml.document',
  'org.openxmlformats.spreadsheetml.sheet',
  'org.openxmlformats.presentationml.presentation',
  'com.microsoft.word.doc',
  'com.microsoft.excel.xls',
  'com.microsoft.powerpoint.ppt',
  'org.oasis-open.opendocument.text',
  'org.oasis-open.opendocument.spreadsheet',
  'org.oasis-open.opendocument.presentation',
  'org.idpf.epub-container',
  'com.apple.iwork.pages.sffpages',
  'com.apple.iwork.numbers.sffnumbers',
  'com.apple.iwork.keynote.sffkey',
  'org.matroska.mkv',
  'org.webmproject.webm',
];

/// MIME types the Files picker offers on Android.
const List<String> mediaInfoFileMimeTypes = ['video/*', 'audio/*', 'image/*', 'application/*', 'text/*'];

/// The platform pickers: the system photo and document pickers where the native plugin has them,
/// the `file_selector` picker on Windows and Linux.
class PlatformMediaInfoPicker extends MediaInfoPicker {
  PlatformMediaInfoPicker({NativePickers? pickers, String? stagingDirectory})
      : _pickers = pickers ?? NativePickers(),
        stagingDirectory = stagingDirectory ??
            '${Directory.systemTemp.path}${Platform.pathSeparator}danaview_media_info';

  final NativePickers _pickers;

  /// The app-owned folder picked files are copied into.
  final String stagingDirectory;

  bool get _native => !kIsWeb && (Platform.isIOS || Platform.isAndroid || Platform.isMacOS);

  @override
  bool get canPickPhotos => _native;

  /// Empties the staging folder, so only the file being inspected is ever kept.
  Future<void> _resetStaging() async {
    final dir = Directory(stagingDirectory);
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
    } catch (_) {}
  }

  @override
  Future<String?> pickFromPhotos() async {
    if (!_native) return null;
    await _resetStaging();
    final items = await _pickers.pickPhotos(stagingDirectory: stagingDirectory, limit: 1);
    return items.isEmpty ? null : _pathOf(items.first);
  }

  @override
  Future<String?> pickFromFiles() async {
    if (!_native) return PlatformBridge.pickInspectableFile();
    await _resetStaging();
    final items = await _pickers.pickDocuments(
      allowMultiple: false,
      utis: mediaInfoFileTypes,
      mimeTypes: mediaInfoFileMimeTypes,
      stagingDirectory: Platform.isMacOS ? null : stagingDirectory,
    );
    return items.isEmpty ? null : _pathOf(items.first);
  }

  Future<String?> _pathOf(PickedItem item) async {
    final path = item.path;
    if (!item.needsCopy && path != null) return path;
    final name = item.displayName.replaceAll(RegExp(r'[/\\]'), '_');
    final destination = '$stagingDirectory${Platform.pathSeparator}${name.isEmpty ? 'picked' : name}';
    try {
      await _pickers.copyToFile(sourceUri: item.uri, destinationPath: destination);
    } finally {
      await _pickers.release(item.uri);
    }
    return destination;
  }
}

/// The pickers Media info offers; override with a fake in tests.
final mediaInfoPickerProvider = Provider<MediaInfoPicker>((ref) => PlatformMediaInfoPicker());
