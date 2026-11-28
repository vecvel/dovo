// The Share Extension's "Open in Dovo" (ios/DovoShare): the shared files come as an open-only inbox
// batch (`dovo://open-shared?batch=<id>&mode=view`), which the inbox import never keeps. They move
// into a link cache folder, the batch goes, and they show in their viewers with Save to Dovo; the
// folder goes when the viewer closes (a played file stays until the cache sweep). Nothing here
// logs a name or a path.

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:material_ui/material_ui.dart';

import '../player/dovo_player_actions.dart' show inboxPortProvider;
import 'link_fetch.dart';
import 'link_open.dart';

/// Shows the files of open-only inbox batch [batch]; false when the batch could not be read (it
/// is gone, incomplete, or there is no inbox).
Future<bool> openSharedBatchForViewing(
  BuildContext context,
  LinkReader read,
  String batch, {
  required void Function(MediaRef media) play,
}) async {
  final port = read(inboxPortProvider);
  if (port == null) return false;
  InboxBatch? found;
  try {
    for (final b in await port.listBatches()) {
      if (b.batchId == batch && b.complete) found = b;
    }
  } on Object {
    return false;
  }
  if (found == null || found.files.isEmpty) return false;

  final folder = newLinkCacheFolder(read(linkCacheDirectoryProvider));
  final files = <LinkFile>[];
  for (final (i, f) in found.files.indexed) {
    // One sub-folder per file keeps two shared files of the same name apart.
    final dest = '${folder.path}/$i/${f.displayName}';
    try {
      await port.takeFile(batch, f.relativePath, dest);
      files.add(LinkFile(path: dest, name: f.displayName, url: dest, mimeType: f.mimeType, sizeBytes: f.sizeBytes));
    } on Object {
      // The others still open.
    }
  }
  try {
    await port.deleteBatch(batch);
  } on Object {
    // The inbox import deletes it once it is stale.
  }
  if (files.isEmpty || !context.mounted) {
    deleteLinkCacheFolder(folder);
    return false;
  }
  final viewed = await openSharedFiles(context, read, files, play: play);
  if (viewed) deleteLinkCacheFolder(folder);
  return true;
}
