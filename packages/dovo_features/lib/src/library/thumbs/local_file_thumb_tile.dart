// A row's leading tile showing a local file's library thumbnail (a video's frame, a photo): for a
// Dovo library file the same thumbnail, and the same cache entry, as its Videos and Recents rows;
// for another local file one of its own. Until it is ready, and when there is none (not a local
// file, gone, no frame), the row's usual type icon tile shows. The file's modification time is
// read again only when the tile is shown again (its screen back on top, Dovo back in front) or the
// library changes, not on every rebuild, so a file saved again in place gets its new thumbnail.
// Decorative: the row labels itself.

import 'dart:io';

import 'package:dovo_library/core.dart' show incomingLocalPath;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart' show libraryRevisionProvider, libraryStoreProvider;
import '../media_links.dart' show libraryEntryIdOfPath;
import 'library_thumbnail.dart';

/// The thumbnail of the local file at [pathOrUri] in a square tile, over a [DovoIconTile] of
/// [icon] in [iconColor].
class LocalFileThumbTile extends ConsumerStatefulWidget {
  /// The tile of [pathOrUri] (an absolute path or a `file://` URI; anything else shows the icon).
  const LocalFileThumbTile({
    super.key,
    required this.pathOrUri,
    required this.icon,
    this.iconColor = DovoColors.textPrimary,
    this.size,
  });

  /// The file.
  final String pathOrUri;

  /// The type glyph shown until, or instead of, the thumbnail.
  final IconData icon;

  /// The glyph's colour.
  final Color iconColor;

  /// The side; by default the row's leading size, or 28 pt outside a row (as [DovoIconTile]).
  final double? size;

  @override
  ConsumerState<LocalFileThumbTile> createState() => _LocalFileThumbTileState();
}

class _LocalFileThumbTileState extends ConsumerState<LocalFileThumbTile> {
  String? _resolvedFor;
  Object? _resolvedAt;
  String? _path;
  DateTime? _modified;

  /// Bumped each time the tile is shown again: its screen back on top, or Dovo back in front.
  int _shown = 0;
  bool? _wasCurrent;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _shownAgain);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.isCurrentOf(context);
    if (current == true && _wasCurrent == false) _shown++;
    _wasCurrent = current;
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _shownAgain() {
    if (mounted) setState(() => _shown++);
  }

  /// Reads the file's modification time once per path and [at]: a file saved again in place gets a
  /// new thumbnail key once the tile is shown again or the library (Recents) changes, without
  /// asking the file system on every rebuild.
  void _resolve(Object at) {
    if (_resolvedFor == widget.pathOrUri && _resolvedAt == at) return;
    _resolvedFor = widget.pathOrUri;
    _resolvedAt = at;
    _path = incomingLocalPath(widget.pathOrUri);
    _modified = null;
    final path = _path;
    if (path == null) return;
    try {
      _modified = File(path).lastModifiedSync();
    } on Object {
      // Gone or unreadable: the icon tile stays.
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    // Opening or playing a file records it in Recents: a library change.
    final revision = store == null ? null : ref.watch(libraryRevisionProvider).value;
    _resolve((_shown, revision));
    final size = widget.size ?? DovoRowLeadingScope.sizeOf(context) ?? 28;
    final tile = DovoIconTile(widget.icon, size: size, color: widget.iconColor);
    final path = _path, modified = _modified;
    if (path == null || modified == null) return tile;
    final entryId = libraryEntryIdOfPath(path);
    final entry = store == null || entryId == null ? null : store.reader.entry(entryId);
    final library = entry != null && !entry.isTrashed;
    return SizedBox.square(
      dimension: size,
      child: ClipRRect(
        // The icon tile's corner, scaled with the side.
        borderRadius: BorderRadius.circular(DovoRadius.tile * size / 28),
        // A library file's own id; other files the 'recent:' ids Continue watching uses
        // (homeLocalMediaThumbnail), so no file is thumbnailed twice.
        child: LibraryThumbnail(
          itemId: library ? entry.id.value : 'recent:$path',
          source: path,
          modifiedAt: library ? entry.modifiedAt : modified,
          placeholder: tile,
        ),
      ),
    );
  }
}
