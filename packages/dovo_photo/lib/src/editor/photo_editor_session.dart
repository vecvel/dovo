// OWNER: VED-01
//
// What Still Photo Mode opens: one photo or a batch navigated one photo at a time (ARCH v1.2
// §6.1). The app shell maps the intent's items to [PhotoEditorItem]; the photo editor never sees
// the video editor's types.

import 'package:flutter/foundation.dart';

/// One photo handed to Still Photo Mode.
///
/// See ARCH v1.2 §6.1.
@immutable
final class PhotoEditorItem {
  /// Creates an item.
  const PhotoEditorItem({required this.pathOrUri, required this.displayName, this.libraryId, this.width, this.height});

  /// Local path, `file://` or `content://` URI.
  final String pathOrUri;

  /// The name shown to the user (the file name).
  final String displayName;

  /// The Dovo library entry id, when it is one (VED-02's `library` source ref).
  final String? libraryId;

  /// Pixel width when known (the top bar's size; decoded otherwise).
  final int? width;

  /// Pixel height when known.
  final int? height;

  @override
  bool operator ==(Object other) =>
      other is PhotoEditorItem &&
      other.pathOrUri == pathOrUri &&
      other.displayName == displayName &&
      other.libraryId == libraryId &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(pathOrUri, displayName, libraryId, width, height);

  /// Never includes the name or path (rule 30).
  @override
  String toString() => 'PhotoEditorItem(${width == null || height == null ? '' : '${width}x$height'})';
}

/// The photo (or photos) open in Still Photo Mode: a batch is navigated one photo at a time.
///
/// See ARCH v1.2 §6.1.
@immutable
final class PhotoEditorSession {
  /// Creates a session on [photos] (not empty) showing [index].
  PhotoEditorSession({required List<PhotoEditorItem> photos, this.index = 0})
      : assert(photos.isNotEmpty, 'a photo session needs a photo'),
        assert(index >= 0 && index < photos.length, 'index out of range'),
        photos = List.unmodifiable(photos);

  /// Every photo of the session, in the order given.
  final List<PhotoEditorItem> photos;

  /// The index of the photo shown.
  final int index;

  /// The photo shown.
  PhotoEditorItem get photo => photos[index];

  /// Whether this is a batch (more than one photo).
  bool get isBatch => photos.length > 1;

  /// This session showing [index].
  PhotoEditorSession at(int index) => PhotoEditorSession(photos: photos, index: index);

  @override
  bool operator ==(Object other) => other is PhotoEditorSession && other.index == index && listEquals(other.photos, photos);

  @override
  int get hashCode => Object.hash(index, Object.hashAll(photos));

  /// Never includes names or paths (rule 30).
  @override
  String toString() => 'PhotoEditorSession(${index + 1} of ${photos.length})';
}
