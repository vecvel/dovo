import 'dart:io';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_library_native/dovo_library_native.dart';

import '../../library/photo_viewer/photo_exif_reader.dart';
import 'media_tool_format.dart' show fileNameOf;

/// What kind of file Media info is looking at, which decides its layout.
enum MediaInfoKind { media, photo, document }

/// What Media info read from one file: a video or audio file, a photo or a document.
sealed class MediaInfoResult {
  const MediaInfoResult();

  String get path;
  String get fileName;
}

/// A video or audio file.
final class MediaInfoMedia extends MediaInfoResult {
  const MediaInfoMedia(this.info);

  final MediaFileInfo info;

  @override
  String get path => info.path;

  @override
  String get fileName => info.fileName;
}

/// A photo.
final class MediaInfoPhoto extends MediaInfoResult {
  const MediaInfoPhoto(this.info);

  final PhotoFileInfo info;

  @override
  String get path => info.path;

  @override
  String get fileName => info.fileName;
}

/// A document.
final class MediaInfoDocument extends MediaInfoResult {
  const MediaInfoDocument(this.info);

  final DocumentFileInfo info;

  @override
  String get path => info.path;

  @override
  String get fileName => info.fileName;
}

/// Video and audio extensions read by [MediaInspector].
const Set<String> mediaInfoAvExtensions = {
  'mkv', 'mp4', 'm4v', 'mov', 'avi', 'webm', 'ts', 'm2ts', 'mts', 'flv', 'wmv', 'ogv', '3gp', 'mpg', 'mpeg',
  'm4a', 'm4b', 'mp3', 'aac', 'wav', 'flac', 'ogg', 'opus', 'aif', 'aiff', 'wma', 'caf', 'mka',
  '3g2', 'm2t', 'vob', 'asf', 'mxf', 'wtv', 'dvr-ms', 'dv', 'rm', 'rmvb', 'bik', 'bk2', 'smk', 'h264', '264', 'avc',
  'h265', 'hevc', '265', 'vvc', '266', 'ivf', 'obu', 'y4m', 'm2v', 'mpv', 'vc1', 'rcv', 'h263', '263',
  'oga', 'aifc', 'w64', 'rf64', 'ac3', 'eac3', 'ec3', 'dts', 'mlp', 'thd', 'ra', 'amr', 'awb', 'ape', 'wv', 'tta',
  'mpc', 'dsf', 'dff', 'at3', 'oma', 'aa3',
};

/// Photo extensions read by the photo reader.
const Set<String> mediaInfoPhotoExtensions = {
  'jpg', 'jpeg', 'png', 'heic', 'heif', 'hif', 'avif', 'gif', 'tif', 'tiff', 'webp', 'bmp',
  'dng', 'cr2', 'cr3', 'nef', 'arw', 'raf', 'orf', 'rw2',
};

/// The kind of [path] from its extension alone; null when the extension doesn't say.
MediaInfoKind? mediaInfoKindByExtension(String path) {
  final ext = documentFileExtensionOf(fileNameOf(path));
  if (mediaInfoAvExtensions.contains(ext)) return MediaInfoKind.media;
  if (mediaInfoPhotoExtensions.contains(ext)) return MediaInfoKind.photo;
  if (documentFileExtensions.containsKey(ext)) return MediaInfoKind.document;
  return null;
}

/// The kind of [path] from its extension, else from its leading bytes [head]; video or audio when
/// neither says otherwise (the media reader then explains what it couldn't recognise).
MediaInfoKind mediaInfoKindOf(String path, List<int> head) {
  if (mediaInfoKindByExtension(path) case final kind?) return kind;

  bool bytes(int at, List<int> sig) {
    if (head.length < at + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (head[at + i] != sig[i]) return false;
    }
    return true;
  }

  bool text(int at, String s) => bytes(at, s.codeUnits);
  if (text(0, '%PDF-')) return MediaInfoKind.document;
  if (bytes(0, const [0xFF, 0xD8, 0xFF]) ||
      bytes(0, const [0x89, 0x50, 0x4E, 0x47]) ||
      text(0, 'GIF8') ||
      bytes(0, const [0x49, 0x49, 0x2A, 0x00]) ||
      bytes(0, const [0x4D, 0x4D, 0x00, 0x2A]) ||
      (text(0, 'RIFF') && text(8, 'WEBP')) ||
      text(0, 'FUJIFILMCCD-RAW')) {
    return MediaInfoKind.photo;
  }
  if (text(4, 'ftyp') && head.length >= 12) {
    final brand = String.fromCharCodes(head.sublist(8, 12));
    const imageBrands = {'heic', 'heix', 'hevc', 'hevx', 'heim', 'heis', 'mif1', 'msf1', 'avif', 'avis', 'crx '};
    if (imageBrands.contains(brand)) return MediaInfoKind.photo;
  }
  return MediaInfoKind.media;
}

/// Reads any file Media info supports: video and audio through [MediaInspector], photos through
/// ImageIO (the Dart EXIF reader where there is no native one), documents through
/// [DocumentInspector] plus PDFKit for PDFs.
class MediaInfoReader {
  const MediaInfoReader({
    this.media = const MediaInspector(),
    this.documents = const DocumentInspector(),
    this.native = const NativeMediaInfo(),
  });

  final MediaInspector media;
  final DocumentInspector documents;
  final NativeMediaInfo native;

  /// Reads [path]. Throws [MediaInspectorException] (safe to show) when the file can't be opened.
  Future<MediaInfoResult> read(String path) async {
    final kind = mediaInfoKindOf(path, mediaInfoKindByExtension(path) == null ? _head(path) : const []);
    switch (kind) {
      case MediaInfoKind.media:
        return MediaInfoMedia(await media.inspect(path));
      case MediaInfoKind.photo:
        return MediaInfoPhoto(await _photo(path));
      case MediaInfoKind.document:
        var info = await documents.inspect(path);
        if (info.type == DocumentFileType.pdf) {
          final details = await native.readPdf(path);
          if (details != null) info = info.withPdfDetails(details);
        }
        return MediaInfoDocument(info);
    }
  }

  /// The first bytes of [path] (32 at most; a tiny synchronous read); empty when unreadable.
  List<int> _head(String path) {
    RandomAccessFile? raf;
    try {
      raf = File(path).openSync();
      return raf.readSync(32);
    } catch (_) {
      return const [];
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  Future<PhotoFileInfo> _photo(String path) async {
    final file = File(path);
    final int size;
    final DateTime? modified;
    try {
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.notFound) {
        throw const MediaInspectorException("This file isn't available. It may have been moved or deleted.");
      }
      if (stat.type == FileSystemEntityType.directory) {
        throw const MediaInspectorException('This is a folder, not a file.');
      }
      size = stat.size;
      modified = stat.modified;
    } on FileSystemException {
      throw const MediaInspectorException("Couldn't open this file.");
    }
    final name = fileNameOf(path);
    final details = await native.readImage(path);
    if (details != null) {
      return PhotoFileInfo.fromNative(details, path: path, fileName: name, sizeBytes: size, modified: modified);
    }
    // No ImageIO here (or it couldn't open the file): the basic EXIF fields from Dart.
    final exif = readPhotoExif(path);
    final base = PhotoFileInfo(
      path: path,
      fileName: name,
      sizeBytes: size,
      modified: modified,
      format: PhotoFileInfo.photoFormatName(fileName: name, make: exif?.cameraMake),
      warnings: [
        if (exif == null) "This photo's details couldn't be read. It may be in a format Dovo doesn't know.",
      ],
    );
    if (exif == null) return base;
    return base.filledFrom(
      cameraMake: exif.cameraMake,
      cameraModel: exif.cameraModel,
      lens: exif.lensModel,
      focalLength: exif.focalLengthMm,
      aperture: exif.aperture,
      exposureSeconds: exif.exposureSeconds,
      iso: exif.iso,
      takenAt: exif.takenAt,
      width: exif.width,
      height: exif.height,
    );
  }
}
