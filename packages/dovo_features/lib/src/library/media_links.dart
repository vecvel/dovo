// Saved links to files (Continue watching, video playlists, the play queue) and what became of
// their files (owner rule 2026-12-03: once a file is deleted, nothing in the app shows it, plays it
// or points to it).
//
// * A Dovo file in Recently deleted hides its links; Restore brings them back as they were.
// * A Dovo file removed for good, or a file outside the library that is gone, loses every link.
//
// Dovo files are told apart by their library path (`files/<entry id>/<name>`), so the store
// answers for them without touching the disk; files outside the library need a stat, which
// [findMissingFiles] does in one batch off the UI isolate.

import 'dart:io';
import 'dart:isolate';

import 'package:dovo_domain/dovo_domain.dart' show MediaRef;
import 'package:dovo_library/dovo_library.dart' show EntryId, LibraryStore;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

/// What became of the file behind a saved link.
enum MediaLinkState {
  /// Playable as far as the store knows: a live Dovo file, a web link, or a file outside the
  /// library (see [findMissingFiles]).
  live,

  /// A Dovo file in Recently deleted: its links are hidden until it is restored.
  trashed,

  /// A Dovo file removed for good: its links go.
  purged,
}

/// The Dovo entry whose file [path] is (`files/<entry id>/<name>`), or null for any other path.
EntryId? libraryEntryIdOfPath(String path) => EntryId.tryParse(p.basename(p.dirname(path)));

/// What became of [media]'s file, as far as [store] knows (live without a store).
MediaLinkState mediaLinkState(LibraryStore? store, MediaRef media) {
  if (store == null || media.isRemote) return MediaLinkState.live;
  final id = libraryEntryIdOfPath(media.pathOrUri);
  if (id == null) return MediaLinkState.live;
  final entry = store.reader.entry(id);
  if (entry == null) return MediaLinkState.purged;
  return entry.isTrashed ? MediaLinkState.trashed : MediaLinkState.live;
}

/// Whether [media] is a file outside the Dovo library (only a stat tells whether it is still there).
bool isOutsideFile(MediaRef media) => !media.isRemote && libraryEntryIdOfPath(media.pathOrUri) == null;

/// Returns which of [paths] no longer exist.
typedef MissingFilesProbe = Future<Set<String>> Function(List<String> paths);

/// How the app finds missing outside files: [findMissingFiles] (tests in fake time override it).
final missingFilesProbeProvider = Provider<MissingFilesProbe>((ref) => findMissingFiles);

/// Stats [paths] in one batch on a background isolate and returns those that are gone.
Future<Set<String>> findMissingFiles(List<String> paths) async {
  if (paths.isEmpty) return const {};
  return Isolate.run(() => {
        for (final path in paths)
          if (!File(path).existsSync()) path,
      });
}
