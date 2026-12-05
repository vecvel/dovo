// A photo a photo tool works on: a readable file, and where it came from in the library (so a
// result can be saved next to it). Pure Dart; never printed with its name or path (rule 30).

import 'package:dovo_library/core.dart' show EntryId, FileEntry, FolderId;
import 'package:meta/meta.dart';

/// One photo handed to a photo tool.
@immutable
final class QuickToolInput {
  /// The readable file at [path], shown as [name].
  const QuickToolInput({required this.path, required this.name, this.entryId, this.folderId, this.bytes, this.modifiedAt});

  /// The library file [entry], whose file is at [path].
  factory QuickToolInput.ofEntry(FileEntry entry, String path) => QuickToolInput(
        path: path,
        name: entry.displayName,
        entryId: entry.id,
        folderId: entry.folderId,
        bytes: entry.sizeBytes,
        modifiedAt: entry.modifiedAt,
      );

  /// Absolute path of a file the app may read.
  final String path;

  /// The name people see ("beach.heic").
  final String name;

  /// The library entry, when the photo is a Dovo file.
  final EntryId? entryId;

  /// The Dovo folder it is in (null: the library root, or not a Dovo file).
  final FolderId? folderId;

  /// Its size, when known before it is opened.
  final int? bytes;

  /// When it last changed (thumbnails key on it).
  final DateTime? modifiedAt;

  @override
  bool operator ==(Object other) => other is QuickToolInput && other.path == path && other.entryId == entryId;

  @override
  int get hashCode => Object.hash(path, entryId);

  // Never prints the name or the path (rule 30).
  @override
  String toString() => 'QuickToolInput(${entryId == null ? 'file' : 'entry'})';
}
