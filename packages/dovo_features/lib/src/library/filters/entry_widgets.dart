// OWNER: HOM-18
//
// Rows and tiles of the filter tabs and the Folders tab (HOM plan §5.2, §8.1; ARCH v1.2 §1.4):
// a file row (type icon or thumbnail, name, size, date, page count where known) for Dovo
// entries and for linked-folder documents, and the video grid tile of the Videos tab (HOM-13's
// MediaBadgeOverlay: duration pill, resolution, frame rate and HDR badges, V2-110). A Dovo entry's menu
// offers Open, Rename, Move, More actions… (the host's file menu) and Delete; a linked-folder
// file offers Open only: actions that change a file exist only inside Dovo folders (§8.1).
// Kit components only, ≥ 44 px targets, semantics labels, ellipsised text so nothing overflows at 280 px and text scale 1.35.
// EXTENDED: S4-FIX (FIX-S4Q-2: with [LibraryEntryActions.mediaOf] the rows and cards take part in
// the Home selection, HOM-12: [LibraryEntrySelectionRegion] around a tab's list starts selection
// mode with a long press on a row and extends it by dragging; a tap toggles while selecting; a
// selected row shows its pick number. So PDFs and other documents can be selected and "Merge into
// PDF" works across types.)

import 'dart:collection';

import 'package:dovo_data/dovo_data.dart' show LibraryRepository;
import 'package:dovo_domain/dovo_domain.dart' show MediaRef;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../badges/media_badge_overlay.dart';
import '../badges/media_badges.dart';
import '../file_actions/media_item_menu.dart';
import '../files/library_store_providers.dart';
import '../home/home_media_card.dart';
import '../library_format.dart';
import '../library_providers.dart' show libraryControllerProvider, watchMediaResume;
import '../library_widgets.dart';
import '../organise/organise_widgets.dart';
import '../selection/selection_gestures.dart';
import '../selection/selection_model.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart';
import 'filter_providers.dart';

/// Opens a Dovo entry in its viewer (the router, HOM-23; wired by the app root).
typedef LibraryEntryOpen = void Function(FileEntry entry);

/// Opens a linked-folder document in its viewer.
typedef LinkedDocumentOpen = void Function(DocumentItem document);

/// The Dovo-entry actions a row's menu can call (null hides the item).
@immutable
class LibraryEntryActions {
  /// Actions; every one optional.
  const LibraryEntryActions({
    this.onOpen,
    this.onDelete,
    this.onMore,
    this.mediaOf,
    this.onOpenPlayer,
  });

  /// None: the row only shows.
  static const LibraryEntryActions none = LibraryEntryActions();

  /// Open in a viewer.
  final LibraryEntryOpen? onOpen;

  /// Move to Recently deleted.
  final ValueChanged<FileEntry>? onDelete;

  /// "More actions…": the host's full single-file menu (HOM-22: Share, Save out, Copy to,
  /// Favourite, File info, …). From S3 a document row tap opens the viewer, so this is how a
  /// document row reaches the file actions (FIX-S3Q-1).
  final ValueChanged<FileEntry>? onMore;

  /// The entry as the Home selection's item (the app passes its `mediaItemOfEntry`); null keeps
  /// the rows out of the selection (FIX-S4Q-2).
  final MediaItem? Function(FileEntry entry)? mediaOf;

  /// Shows the player, after Play next or Add to queue started playback because nothing played.
  final VoidCallback? onOpenPlayer;
}

/// Marks a row or card of a [LibraryEntrySelectionRegion] with its index in the region's entries.
@immutable
final class LibraryEntrySlot {
  /// The slot of the entry at [index].
  const LibraryEntrySlot(this.index);

  /// The index in the region's entries.
  final int index;

  @override
  bool operator ==(Object other) => other is LibraryEntrySlot && other.index == index;

  @override
  int get hashCode => index.hashCode;
}

/// Tags [child] as the entry at [index] of the enclosing [LibraryEntrySelectionRegion].
Widget libraryEntrySlot(int index, Widget child) =>
    MetaData(metaData: LibraryEntrySlot(index), behavior: HitTestBehavior.opaque, child: child);

/// A tab's list of [entries] taking part in the Home selection (HOM-12, FIX-S4Q-2): a long press on
/// a row (tagged with [libraryEntrySlot]) starts selection mode on it, and dragging without lifting
/// extends the range. Without [mediaOf] it is [child] alone.
class LibraryEntrySelectionRegion extends StatelessWidget {
  /// The region over [entries] in display order.
  const LibraryEntrySelectionRegion({super.key, required this.entries, required this.mediaOf, required this.child});

  /// The tab's entries, in the order the slots index them.
  final LibraryEntryPages entries;

  /// The entry as a selection item.
  final MediaItem? Function(FileEntry entry)? mediaOf;

  /// The tab's scroll view.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mediaOf = this.mediaOf;
    if (mediaOf == null || entries.isEmpty) return child;
    BuildContext? body;
    return SelectionDragRegion(
      items: _EntryItems(entries, mediaOf),
      indexAt: (position) => body == null ? null : _slotAt(body!, position),
      child: Builder(builder: (context) {
        body = context;
        return child;
      }),
    );
  }

  /// The slot under [position] in [context]'s box.
  static int? _slotAt(BuildContext context, Offset position) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    final result = BoxHitTestResult();
    if (!box.hitTest(result, position: position)) return null;
    for (final hit in result.path) {
      final target = hit.target;
      if (target is RenderMetaData && target.metaData is LibraryEntrySlot) return (target.metaData as LibraryEntrySlot).index;
    }
    return null;
  }
}

/// The region's entries as selection items, read when a long press starts. A row that vanished
/// between the count and the page read (the next revision rebuilds the list) stands in as its
/// nearest neighbour, which the selection already holds or adds once.
final class _EntryItems extends ListBase<MediaItem> {
  _EntryItems(this._entries, this._mediaOf);

  final LibraryEntryPages _entries;
  final MediaItem? Function(FileEntry) _mediaOf;
  final Map<int, MediaItem?> _cache = {};

  MediaItem? _at(int i) => _cache.putIfAbsent(i, () {
        final e = _entries.at(i);
        return e == null ? null : _mediaOf(e);
      });

  @override
  int get length => _entries.length;

  @override
  set length(int value) => throw UnsupportedError('read-only');

  @override
  MediaItem operator [](int index) {
    RangeError.checkValidIndex(index, this);
    for (var d = 0; d < length; d++) {
      for (final i in [index - d, index + d]) {
        if (i < 0 || i >= length) continue;
        final item = _at(i);
        if (item != null) return item;
      }
    }
    throw StateError('no entries');
  }

  @override
  void operator []=(int index, MediaItem value) => throw UnsupportedError('read-only');
}

/// The selection state of one entry: (selection mode on, its pick number or null).
typedef _EntrySelection = ({bool active, int? order});

_EntrySelection _selectionOf(WidgetRef ref, MediaItem? item) => item == null
    ? (active: false, order: null)
    : ref.watch(homeSelectionProvider.select((s) => (active: s.isActive, order: s.orderOf(item))));

/// The tap of an entry: toggles it while selecting, otherwise opens it.
VoidCallback? _entryTap(WidgetRef ref, FileEntry entry, LibraryEntryActions actions, MediaItem? item) {
  final open = actions.onOpen == null ? null : () => actions.onOpen!(entry);
  if (item == null) return open;
  return selectionAwareTap(ref, item, open);
}

/// The spoken label with the selection state.
String _selectedLabel(String label, _EntrySelection selection) => selection.order == null
    ? label
    : '$label, selected ${selection.order}';

/// The pick mark shown instead of the menu while selecting (no larger than the menu button, so
/// the row and the card keep their size).
Widget _selectionMark(_EntrySelection selection) => SizedBox(
      width: 40,
      height: 40,
      child: Center(child: SelectionCheckMark(order: selection.order)),
    );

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


/// The icon of a document sub-kind.
IconData documentKindIcon(DocumentKind kind) => switch (kind) {
      DocumentKind.pdf => DovoIcons.pdf,
      DocumentKind.word => DovoIcons.word,
      DocumentKind.excel => DovoIcons.excel,
      DocumentKind.powerpoint => DovoIcons.powerpoint,
      DocumentKind.text => DovoIcons.text,
      DocumentKind.other => DovoIcons.file,
    };

/// The leading tile of an entry: a thumbnail for photos, videos and PDFs (first page), else the
/// type icon. The thumbnail falls back to the icon until (or unless) one exists.
class LibraryEntryLeading extends ConsumerWidget {
  /// The tile of [entry].
  const LibraryEntryLeading({super.key, required this.entry, this.size});

  /// The entry.
  final FileEntry entry;

  /// Side length; by default the row's leading size, or 40 pt outside a row.
  final double? size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final size = this.size ?? DovoRowLeadingScope.sizeOf(context) ?? 40;
    final doc = entry.docKind;
    final icon = doc != null ? documentKindIcon(doc) : organiseKindIcon(entry.kind);
    final tile = DovoIconTile(icon, size: size);
    final store = ref.watch(libraryStoreProvider);
    final thumbable = entry.kind == FileKind.photo || entry.kind == FileKind.video || entry.docKind == DocumentKind.pdf;
    if (store == null || !thumbable) return tile;
    return SizedBox.square(
      dimension: size,
      child: ClipRRect(
        borderRadius: DovoRadius.smAll,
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

/// The ⋯ menu of a Dovo entry's row or card: the one item menu of the app ([mediaItemMenu]:
/// playback or Open, the file's actions, More actions… with Rename and Move) with Delete last;
/// empty when [actions] offers nothing.
List<DovoMenuEntry> libraryEntryMenu(
  BuildContext context,
  WidgetRef ref,
  FileEntry entry,
  LibraryEntryActions actions, {
  List<DovoMenuEntry> extras = const [],
}) {
  final open = actions.onOpen;
  final delete = actions.onDelete;
  if (open == null && actions.onMore == null && delete == null) return const [];
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return const [];
  final path = store.paths.entryFile(entry.id, entry.displayName);
  return mediaItemMenu(
    context,
    ref,
    media: LibraryRepository.mediaRefForFile(path),
    anchorContext: context,
    entry: entry,
    entryPath: path,
    playable: entry.kind == FileKind.video || entry.kind == FileKind.audio,
    enabled: open != null,
    onPlay: () => open?.call(entry),
    onOpenPlayer: actions.onOpenPlayer ?? () {},
    extras: extras,
    remove: delete == null
        ? null
        : DovoMenuItem(label: 'Delete', icon: DovoIcons.delete, destructive: true, onTap: () => delete(entry)),
  );
}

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

/// One Dovo entry as a card of the All tab's mixed grid (DESIGN_SYSTEM §10.4): a 16:9
/// thumbnail (a media card for photos and videos, a document tile for the rest), the name, the
/// size · date line and the same menu, key and spoken label as [LibraryEntryRow].
class LibraryEntryCard extends ConsumerWidget {
  /// The card of [entry]; [actions] decide the menu. Set [selecting] to keep cards in selection
  /// mode even when the enclosing view has only folders selected (or 0 items selected yet).
  const LibraryEntryCard({super.key, required this.entry, this.actions = LibraryEntryActions.none, this.selecting = false});

  /// The entry.
  final FileEntry entry;

  /// The menu's actions.
  final LibraryEntryActions actions;

  /// Whether the enclosing view is in selection mode.
  final bool selecting;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = entry.kind == FileKind.document ? ref.watch(libraryEntryMetaProvider(entry.id)) : null;
    final subtitle = libraryFileSubtitle(sizeBytes: entry.sizeBytes, date: entry.addedAt, pageCount: meta?.pageCount);
    final menu = libraryEntryMenu(context, ref, entry, actions);
    final item = actions.mediaOf?.call(entry);
    final selection = _selectionOf(ref, item);
    final active = selection.active || (selecting && item != null);
    final VoidCallback? tap = selecting && item != null
        ? () => ref.read(homeSelectionProvider.notifier).toggle(item)
        : _entryTap(ref, entry, actions, item);
    return KeyedSubtree(
      key: ValueKey('library-entry-${entry.id.value}'),
      child: HomeMediaCard(
        title: entry.displayName,
        subtitle: subtitle,
        icon: libraryEntryIcon(entry),
        showPlay: entry.kind == FileKind.video,
        thumbnail: selection.order == null
            ? LibraryEntryThumb(entry: entry)
            : Stack(fit: StackFit.expand, children: [LibraryEntryThumb(entry: entry), const LibrarySelectedFrame()]),
        semanticLabel: _selectedLabel('${organiseKindLabel(entry.kind)} ${entry.displayName}, $subtitle', selection),
        onTap: tap,
        trailing: active
            ? _selectionMark((active: true, order: selection.order))
            : (menu.isEmpty ? null : DovoMenuIconTrigger(icon: DovoIcons.more, tooltip: 'More', entries: menu)),
      ),
    );
  }
}

/// One Dovo entry: leading tile, name, size, date, page count, and its menu.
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
    final menu = libraryEntryMenu(context, ref, entry, actions);
    final item = actions.mediaOf?.call(entry);
    final selection = _selectionOf(ref, item);
    return KeyedSubtree(
      key: ValueKey('library-entry-${entry.id.value}'),
      child: DovoLibraryRow(
        leading: LibraryEntryLeading(entry: entry),
        title: entry.displayName,
        subtitle: subtitle,
        semanticLabel: _selectedLabel('${organiseKindLabel(entry.kind)} ${entry.displayName}, $subtitle', selection),
        onTap: _entryTap(ref, entry, actions, item),
        trailing: selection.active
            ? _selectionMark(selection)
            : (menu.isEmpty ? null : DovoMenuIconTrigger(icon: DovoIcons.more, tooltip: 'More', entries: menu)),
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
      child: DovoLibraryRow(
        leading: DovoIconTile(documentKindIcon(document.docKind)),
        title: document.name,
        subtitle: subtitle,
        semanticLabel: 'Document ${document.name} in a linked folder, $subtitle',
        onTap: onOpen == null ? null : () => onOpen!(document),
        trailing: onOpen == null
            ? null
            : DovoMenuIconTrigger(
                icon: DovoIcons.more,
                tooltip: 'More',
                entries: [DovoMenuItem(label: 'Open', icon: DovoIcons.openExternal, onTap: () => onOpen!(document))],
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
  /// The tile of [entry]; [actions] decide its menu and whether it takes part in the selection.
  const LibraryVideoTile({super.key, required this.entry, this.onOpen, this.actions = LibraryEntryActions.none});

  /// The video entry.
  final FileEntry entry;

  /// Opens it (used when [actions] has no `onOpen`).
  final LibraryEntryOpen? onOpen;

  /// The menu (Delete, Move, More…) and the selection item (owner 2026-11-23).
  final LibraryEntryActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = ref.watch(libraryEntryMetaProvider(entry.id));
    final badges = MediaBadges.ofMeta(FileKind.video, meta);
    final spoken = badges.semanticsLabel;
    final open = actions.onOpen ?? onOpen;
    final withOpen = LibraryEntryActions(
      onOpen: open,
      onDelete: actions.onDelete,
      onMore: actions.onMore,
      mediaOf: actions.mediaOf,
      onOpenPlayer: actions.onOpenPlayer,
    );
    final item = actions.mediaOf?.call(entry);
    final selection = _selectionOf(ref, item);
    final store = ref.watch(libraryStoreProvider);
    final MediaRef? videoRef =
        store == null ? null : LibraryRepository.mediaRefForFile(store.paths.entryFile(entry.id, entry.displayName));
    double? progress;
    if (videoRef != null && ref.read(libraryControllerProvider.exists)) {
      ref.watch(libraryControllerProvider.select((s) => (s.videoPlaylistRevision, s.recent)));
      final stored = ref.read(libraryControllerProvider.notifier).resumeInfoFor(videoRef);
      final resume = watchMediaResume(ref, videoRef, stored: stored);
      final durationFallback = meta?.duration ?? Duration.zero;
      final value = resume?.progressWithFallback(durationFallback);
      if (value != null && value > 0) progress = value;
    }
    final menu = libraryEntryMenu(context, ref, entry, withOpen, extras: [
      if (videoRef != null && progress != null && progress > 0)
        DovoMenuItem(
          label: 'Clear watch progress',
          icon: DovoIcons.replay,
          onTap: () => ref.read(libraryControllerProvider.notifier).clearWatchProgress(videoRef),
        ),
    ]);
    final label = spoken.isEmpty ? 'Video ${entry.displayName}' : 'Video ${entry.displayName}, $spoken';
    return KeyedSubtree(
      key: ValueKey('library-video-${entry.id.value}'),
      child: HomeMediaCard(
        title: entry.displayName,
        subtitle: libraryFileSubtitle(sizeBytes: entry.sizeBytes, date: entry.addedAt),
        icon: DovoIcons.video,
        showPlay: false,
        thumbnail: Stack(
          fit: StackFit.expand,
          children: [
            LibraryEntryThumb(entry: entry),
            MediaBadgeOverlay(badges: badges, excludeSemantics: true),
            if (selection.order != null) const LibrarySelectedFrame(),
          ],
        ),
        semanticLabel: _selectedLabel(label, selection),
        onTap: _entryTap(ref, entry, withOpen, item),
        trailing: selection.active
            ? _selectionMark(selection)
            : (menu.isEmpty
                ? null
                : (progress != null
                    ? DovoMediaMoreButton(progress: progress, entries: menu)
                    : DovoMenuIconTrigger(icon: DovoIcons.more, tooltip: 'More', entries: menu))),
      ),
    );
  }
}

/// The light dim over a picked card's thumbnail; the numbered check says it is picked, so there is
/// no border (owner 2026-11-23).
class LibrarySelectedFrame extends StatelessWidget {
  /// The dim.
  const LibrarySelectedFrame({super.key});

  @override
  Widget build(BuildContext context) => const IgnorePointer(child: ColoredBox(color: Color(0x40000000)));
}
