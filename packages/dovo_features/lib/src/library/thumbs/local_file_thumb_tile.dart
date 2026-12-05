// A row's leading tile showing a local file's library thumbnail (a video's frame, a photo): the
// same thumbnail, and the same cache entry, as the file's Recents row. Until it is ready, and when
// there is none (not a local file, gone, no frame), the row's usual type icon tile shows. The
// file's modification time is read once per path, not on every rebuild. Decorative: the row
// labels itself.

import 'dart:io';

import 'package:dovo_library/core.dart' show incomingLocalPath;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import 'library_thumbnail.dart';

/// The thumbnail of the local file at [pathOrUri] in a square tile, over a [DovoIconTile] of
/// [icon] in [iconColor].
class LocalFileThumbTile extends StatefulWidget {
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
  State<LocalFileThumbTile> createState() => _LocalFileThumbTileState();
}

class _LocalFileThumbTileState extends State<LocalFileThumbTile> {
  String? _resolvedFor;
  String? _path;
  DateTime? _modified;

  void _resolve() {
    if (_resolvedFor == widget.pathOrUri) return;
    _resolvedFor = widget.pathOrUri;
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
    _resolve();
    final size = widget.size ?? DovoRowLeadingScope.sizeOf(context) ?? 28;
    final tile = DovoIconTile(widget.icon, size: size, color: widget.iconColor);
    final path = _path, modified = _modified;
    if (path == null || modified == null) return tile;
    return SizedBox.square(
      dimension: size,
      child: ClipRRect(
        // The icon tile's corner, scaled with the side.
        borderRadius: BorderRadius.circular(DovoRadius.tile * size / 28),
        // 'recent:' ids are the ones the Recents rows use (homeLocalMediaThumbnail), so a file
        // shown there is not thumbnailed twice.
        child: LibraryThumbnail(itemId: 'recent:$path', source: path, modifiedAt: modified, placeholder: tile),
      ),
    );
  }
}
