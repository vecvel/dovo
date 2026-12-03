import 'package:dovo_data/dovo_data.dart' show LibraryRepository;
import 'package:dovo_domain/dovo_domain.dart' show MediaRef;
import 'package:dovo_library/dovo_library.dart';
import 'package:path/path.dart' as p;

import '../../more/tools/media_tool_format.dart' show fileNameOf;
import '../media_links.dart' show libraryEntryIdOfPath;

// Note: photoMimeTypeOf is used by [mediaItemOfEntry] in sibling files; keep mediaItemOfEntry in
// library_entry_media_item.dart independent of photo_viewer_entry.dart where not needed.

/// Converts a library [FileEntry] at [path] into the [MediaItem] expected by file action sheets,
/// file info, selection, and Wi-Fi sharing.
MediaItem mediaItemOfLibraryEntry(
  FileEntry entry,
  String path, {
  String Function(String name) photoMime = _defaultPhotoMime,
}) =>
    switch (entry.kind) {
      FileKind.photo => PhotoMediaItem(
          id: entry.id,
          uri: path,
          name: entry.displayName,
          modifiedAt: entry.modifiedAt,
          mimeType: photoMime(entry.displayName),
          sizeBytes: entry.sizeBytes,
        ),
      FileKind.video => VideoMediaItem(
          id: entry.id,
          uri: path,
          name: entry.displayName,
          modifiedAt: entry.modifiedAt,
          mimeType: MediaRefBridge.videoMimeTypeFor(path),
          sizeBytes: entry.sizeBytes,
        ),
      _ => DocumentItem(
          id: entry.id,
          uri: path,
          name: entry.displayName,
          modifiedAt: entry.modifiedAt,
          mimeType: 'application/octet-stream',
          sizeBytes: entry.sizeBytes,
          docKind: entry.docKind ?? DocumentKind.other,
        ),
    };

String _defaultPhotoMime(String name) => switch (p.extension(name).toLowerCase()) {
      '.png' => 'image/png',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.heic' || '.heif' => 'image/heic',
      '.bmp' => 'image/bmp',
      '.tif' || '.tiff' => 'image/tiff',
      _ => 'image/jpeg',
    };

/// Resolves the live Dovo library [FileEntry] backing [media], either directly from its managed path
/// (`<files>/<fe_...>/<name>`) or via a saved remote-link record in [repo].
FileEntry? resolveFileEntryForMedia(LibraryStore? store, LibraryRepository? repo, MediaRef media) {
  if (store == null) return null;
  if (media.isRemote) {
    final recorded = repo?.savedEntryIdFor(media.pathOrUri);
    final id = recorded == null ? null : EntryId.tryParse(recorded);
    return id == null ? null : store.reader.entry(id);
  }
  final id = libraryEntryIdOfPath(media.pathOrUri);
  if (id == null) return null;
  return store.reader.entry(id);
}

/// Builds a generic local [MediaItem] (for non-store local paths like desktop linked folders) so
/// file info and sharing actions work uniformly.
VideoMediaItem localVideoItemOfMedia(MediaRef media) => VideoMediaItem(
      id: ItemId.opaque(media.pathOrUri),
      uri: media.pathOrUri,
      name: fileNameOf(media.pathOrUri),
      modifiedAt: DateTime.now(),
      mimeType: MediaRefBridge.videoMimeTypeFor(media.pathOrUri),
      duration: media.duration,
    );
