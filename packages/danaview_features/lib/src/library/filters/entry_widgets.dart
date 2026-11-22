// OWNER: HOM-18
//
// Rows and tiles of the filter tabs and the Folders tab (HOM plan §5.2, §8.1; ARCH v1.2 §1.4):
// a file row (type icon or thumbnail, name, size, date, page count where known) for Danaview
// entries and for linked-folder documents, and the video grid tile of the Videos tab (HOM-13's
// MediaBadgeOverlay: duration pill, resolution, frame rate and HDR badges, V2-110). A Danaview entry's menu
// offers Open, Rename, Move, More actions… (the host's file menu) and Delete; a linked-folder
// file offers Open only: actions that change a file exist only inside Danaview folders (§8.1).
// Kit components only, ≥ 44 px targets, semantics labels, ellipsised text so nothing overflows at 280 px and text scale 1.35.

import 'package:danaview_library/danaview_library.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../badges/media_badge_overlay.dart';
import '../badges/media_badges.dart';
import '../files/library_store_providers.dart';
import '../home/home_media_card.dart';
import '../library_format.dart';
import '../library_widgets.dart';
import '../organise/organise_widgets.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart';
import 'filter_providers.dart';

/// Opens a Danaview entry in its viewer (the router, HOM-23; wired by the app root).
typedef LibraryEntryOpen = void Function(FileEntry entry);

/// Opens a linked-folder document in its viewer.
typedef LinkedDocumentOpen = void Function(DocumentItem document);

/// The Danaview-entry actions a row's menu can call (null hides the item).
@immutable
class LibraryEntryActions {
  /// Actions; every one optional.
  const LibraryEntryActions({this.onOpen, this.onRename, this.onMove, this.onDelete, this.onMore});

  /// None: the row only shows.
  static const LibraryEntryActions none = LibraryEntryActions();

  /// Open in a viewer.
  final LibraryEntryOpen? onOpen;

  /// Rename (Danaview folders only).
  final ValueChanged<FileEntry>? onRename;

  /// Move to another Danaview folder.
  final ValueChanged<FileEntry>? onMove;

  /// Move to Recently deleted.
  final ValueChanged<FileEntry>? onDelete;

  /// "More actions…": the host's full single-file menu (HOM-22: Share, Save out, Copy to,
  /// Favourite, File info, …). From S3 a document row tap opens the viewer, so this is how a
  /// document row reaches the file actions (FIX-S3Q-1).
  final ValueChanged<FileEntry>? onMore;
}

const List<String> _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// A short date: `22 Oct 2026`.
String formatLibraryDate(DateTime date) {
  final local = date.toLocal();
  return '${local.day} ${_months[local.month - 1]} ${local.year}';
}

/// A file size: `512 B`, `1.4 KB`, `12 MB`, `2.1 GB`.
String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text = value >= 10 ? value.round().toString() : value.toStringAsFixed(1);
  return '$text ${units[unit]}';
}

/// The meta line of a file row: size · date · pages.
String libraryFileSubtitle({required int? sizeBytes, required DateTime date, int? pageCount}) => [
      if (sizeBytes != null) formatFileSize(sizeBytes),
      formatLibraryDate(date),
      if (pageCount != null) formatCount(pageCount, 'page'),
    ].join(' · ');

/// The accent of a kind's icon.
Color libraryKindColor(FileKind kind) => switch (kind) {
      FileKind.video => DanaviewColors.primaryLight,
      FileKind.photo => DanaviewColors.cyan,
      FileKind.document => DanaviewColors.purple,
      FileKind.audio => DanaviewColors.primaryLight,
      FileKind.other => DanaviewColors.textSecondary,
    };

/// The icon of a document sub-kind.
IconData documentKindIcon(DocumentKind kind) => switch (kind) {
      DocumentKind.pdf => Icons.picture_as_pdf_outlined,
      DocumentKind.word => Icons.article_outlined,
      DocumentKind.excel => Icons.table_chart_outlined,
      DocumentKind.powerpoint => Icons.slideshow_outlined,
      DocumentKind.text => Icons.notes_rounded,
      DocumentKind.other => Icons.insert_drive_file_outlined,
    };

/// The leading tile of an entry: a thumbnail for photos, videos and PDFs (first page), else the
/// type icon. The thumbnail falls back to the icon until (or unless) one exists.
class LibraryEntryLeading extends ConsumerWidget {
  /// The tile of [entry].
  const LibraryEntryLeading({super.key, required this.entry, this.size = 40});

  /// The entry.
  final FileEntry entry;

  /// Side length.
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final doc = entry.docKind;
    final icon = doc != null ? documentKindIcon(doc) : organiseKindIcon(entry.kind);
    final tile = DanaviewIconTile(icon, size: size);
    final store = ref.watch(libraryStoreProvider);
    final thumbable = entry.kind == FileKind.photo || entry.kind == FileKind.video || entry.docKind == DocumentKind.pdf;
    if (store == null || !thumbable) return tile;
    return SizedBox.square(
      dimension: size,
      child: ClipRRect(
        borderRadius: DanaviewRadius.smAll,
        child: LibraryThumbnail(
          itemId: entry.id.value,
          source: store.paths.entryFile(entry.id, entry.displayName),
          modifiedAt: entry.modifiedAt,
          kind: entry.kind == FileKind.document ? ThumbSourceKind.document : ThumbSourceKind.media,
          placeholder: tile,
        ),
      ),
    );
  }
}

/// The menu of a Danaview entry's row or card: Open, Rename…, Move to…, More actions… and Delete,
/// as [actions] allow.
List<DanaviewMenuEntry> libraryEntryMenu(FileEntry entry, LibraryEntryActions actions) => [
      if (actions.onOpen case final open?) DanaviewMenuItem(label: 'Open', icon: Icons.open_in_new_rounded, onTap: () => open(entry)),
      if (actions.onRename case final rename?) DanaviewMenuItem(label: 'Rename…', icon: Icons.edit_rounded, onTap: () => rename(entry)),
      if (actions.onMove case final move?)
        DanaviewMenuItem(label: 'Move to…', glyph: DanaviewGlyphKind.folderOpen, onTap: () => move(entry)),
      if (actions.onMore case final more?)
        DanaviewMenuItem(label: 'More actions…', icon: Icons.more_horiz_rounded, onTap: () => more(entry)),
      if (actions.onDelete case final delete?) ...[
        const DanaviewMenuDivider(),
        DanaviewMenuItem(label: 'Delete', icon: Icons.delete_outline_rounded, destructive: true, onTap: () => delete(entry)),
      ],
    ];

/// The type glyph of an entry (the document sub-kind's, else the kind's).
IconData libraryEntryIcon(FileEntry entry) {
  final doc = entry.docKind;
  return doc != null ? documentKindIcon(doc) : organiseKindIcon(entry.kind);
}

/// An entry's thumbnail filling its box (photos, videos and PDFs' first page), or the neutral
/// placeholder with the type glyph (§2.5) until, or unless, one exists.
class LibraryEntryThumb extends ConsumerWidget {
  /// The thumbnail of [entry].
  const LibraryEntryThumb({super.key, required this.entry});

  /// The entry.
  final FileEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final placeholder = HomeMediaPlaceholder(icon: libraryEntryIcon(entry));
    final store = ref.watch(libraryStoreProvider);
    final thumbable = entry.kind == FileKind.photo || entry.kind == FileKind.video || entry.docKind == DocumentKind.pdf;
    if (store == null || !thumbable) return placeholder;
    return LibraryThumbnail(
      itemId: entry.id.value,
      source: store.paths.entryFile(entry.id, entry.displayName),
      modifiedAt: entry.modifiedAt,
      kind: entry.kind == FileKind.document ? ThumbSourceKind.document : ThumbSourceKind.media,
      placeholder: placeholder,
    );
  }
}

/// One Danaview entry as a card of the All tab's mixed grid (DESIGN_SYSTEM §10.4): a 16:9
/// thumbnail (a media card for photos and videos, a document tile for the rest), the name, the
/// size · date line and the same menu, key and spoken label as [LibraryEntryRow].
class LibraryEntryCard extends ConsumerWidget {
  /// The card of [entry]; [actions] decide the menu.
  const LibraryEntryCard({super.key, required this.entry, this.actions = LibraryEntryActions.none});

  /// The entry.
  final FileEntry entry;

  /// The menu's actions.
  final LibraryEntryActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = entry.kind == FileKind.document ? ref.watch(libraryEntryMetaProvider(entry.id)) : null;
    final subtitle = libraryFileSubtitle(sizeBytes: entry.sizeBytes, date: entry.addedAt, pageCount: meta?.pageCount);
    final menu = libraryEntryMenu(entry, actions);
    return KeyedSubtree(
      key: ValueKey('library-entry-${entry.id.value}'),
      child: HomeMediaCard(
        title: entry.displayName,
        subtitle: subtitle,
        icon: libraryEntryIcon(entry),
        showPlay: entry.kind == FileKind.video,
        thumbnail: LibraryEntryThumb(entry: entry),
        semanticLabel: '${organiseKindLabel(entry.kind)} ${entry.displayName}, $subtitle',
        onTap: actions.onOpen == null ? null : () => actions.onOpen!(entry),
        trailing: menu.isEmpty ? null : DanaviewMenuIconTrigger(icon: Icons.more_horiz_rounded, tooltip: 'More', entries: menu),
      ),
    );
  }
}

/// One Danaview entry: leading tile, name, size, date, page count, and its menu.
class LibraryEntryRow extends ConsumerWidget {
  /// The row of [entry]; [actions] decide the menu.
  const LibraryEntryRow({super.key, required this.entry, this.actions = LibraryEntryActions.none});

  /// The entry.
  final FileEntry entry;

  /// The menu's actions.
  final LibraryEntryActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = entry.kind == FileKind.document ? ref.watch(libraryEntryMetaProvider(entry.id)) : null;
    final subtitle = libraryFileSubtitle(sizeBytes: entry.sizeBytes, date: entry.addedAt, pageCount: meta?.pageCount);
    final menu = libraryEntryMenu(entry, actions);
    return KeyedSubtree(
      key: ValueKey('library-entry-${entry.id.value}'),
      child: DanaviewLibraryRow(
        leading: LibraryEntryLeading(entry: entry),
        title: entry.displayName,
        subtitle: subtitle,
        semanticLabel: '${organiseKindLabel(entry.kind)} ${entry.displayName}, $subtitle',
        onTap: actions.onOpen == null ? null : () => actions.onOpen!(entry),
        trailing: menu.isEmpty ? null : DanaviewMenuIconTrigger(icon: Icons.more_horiz_rounded, tooltip: 'More', entries: menu),
      ),
    );
  }
}

/// One document in a linked folder: read-only (Open only, HOM plan §8.1).
class LinkedDocumentRow extends StatelessWidget {
  /// The row of [document].
  const LinkedDocumentRow({super.key, required this.document, this.onOpen});

  /// The document.
  final DocumentItem document;

  /// Opens it.
  final LinkedDocumentOpen? onOpen;

  @override
  Widget build(BuildContext context) {
    final subtitle = libraryFileSubtitle(sizeBytes: document.sizeBytes, date: document.modifiedAt, pageCount: document.pageCount);
    return KeyedSubtree(
      key: ValueKey('linked-document-${document.id.value}'),
      child: DanaviewLibraryRow(
        leading: DanaviewIconTile(documentKindIcon(document.docKind), size: 40),
        title: document.name,
        subtitle: subtitle,
        semanticLabel: 'Document ${document.name} in a linked folder, $subtitle',
        onTap: onOpen == null ? null : () => onOpen!(document),
        trailing: onOpen == null
            ? null
            : DanaviewMenuIconTrigger(
                icon: Icons.more_horiz_rounded,
                tooltip: 'More',
                entries: [DanaviewMenuItem(label: 'Open', icon: Icons.open_in_new_rounded, onTap: () => onOpen!(document))],
              ),
      ),
    );
  }
}

/// One video of the Videos tab's grid (DESIGN_SYSTEM §10.4): a 16:9 media card with the
/// thumbnail, HOM-13's badge overlay (duration pill, resolution, frame rate >= 50 and HDR, V2-110)
/// and the name. The tile speaks the badges in its own label, so the overlay's semantics are
/// excluded.
class LibraryVideoTile extends ConsumerWidget {
  /// The tile of [entry].
  const LibraryVideoTile({super.key, required this.entry, this.onOpen});

  /// The video entry.
  final FileEntry entry;

  /// Opens it.
  final LibraryEntryOpen? onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = ref.watch(libraryEntryMetaProvider(entry.id));
    final badges = MediaBadges.ofMeta(FileKind.video, meta);
    final spoken = badges.semanticsLabel;
    return KeyedSubtree(
      key: ValueKey('library-video-${entry.id.value}'),
      child: HomeMediaCard(
        title: entry.displayName,
        subtitle: libraryFileSubtitle(sizeBytes: entry.sizeBytes, date: entry.addedAt),
        icon: Icons.movie_rounded,
        showPlay: false,
        thumbnail: Stack(
          fit: StackFit.expand,
          children: [
            LibraryEntryThumb(entry: entry),
            MediaBadgeOverlay(badges: badges, excludeSemantics: true),
          ],
        ),
        semanticLabel: spoken.isEmpty ? 'Video ${entry.displayName}' : 'Video ${entry.displayName}, $spoken',
        onTap: onOpen == null ? null : () => onOpen!(entry),
      ),
    );
  }
}
