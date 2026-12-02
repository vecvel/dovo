// OWNER: HOM-18
//
// The pieces of the Folders tab (HOM plan §5.2, §8.1, D-98b; ARCH v1.2 §5.4): a Dovo folder
// row with its menu, the breadcrumb trail of a nested folder, the Recently deleted entry row and
// its rows ("N days left", Restore), and the **Linked folders** group, which is the 1.1 Folders
// section unchanged (P-5): the device-storage root and user-added folders open the 1.1 folder
// browser; their only action that changes anything is "Remove from library", which never touches
// the files. Linked-folder files offer no rename, move or delete anywhere. Kit components only,
// ≥ 44 px targets, semantics labels, ellipsised text (ARCH §1.4).

import 'package:dovo_data/dovo_data.dart' as data show LibraryRepository;
import 'package:dovo_domain/dovo_domain.dart' as domain show LibraryFolder, MediaRef;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart';
import '../library_actions.dart';
import '../library_format.dart';
import '../library_providers.dart';
import '../library_widgets.dart';
import '../media_picker.dart';
import '../selection/selection_gestures.dart' show SelectionCheckMark;

/// One Dovo folder: tap opens it; the menu renames, moves and deletes (not for system-managed
/// folders such as `Recovered`). When [selecting] is true, tapping toggles selection instead of
/// opening and the trailing menu becomes a selection check mark.
class DovoFolderRow extends StatelessWidget {
  /// The row of [folder].
  const DovoFolderRow({
    super.key,
    required this.folder,
    required this.onOpen,
    this.onRename,
    this.onMove,
    this.onDelete,
    this.subtitle,
    this.selecting = false,
    this.selectionOrder,
    this.onToggleSelect,
    this.onLongPressSelect,
  });

  /// The folder.
  final LibraryFolder folder;

  /// Opens it.
  final VoidCallback onOpen;

  /// Rename, move and delete (hidden for system folders or when null).
  final VoidCallback? onRename;
  final VoidCallback? onMove;
  final VoidCallback? onDelete;

  /// The line under the name.
  final String? subtitle;

  /// Whether multi-select mode is active in the enclosing folder view.
  final bool selecting;

  /// 1-based pick order when selected, or null.
  final int? selectionOrder;

  /// Toggles this folder while [selecting] is true.
  final VoidCallback? onToggleSelect;

  /// Starts selection mode on this folder on long press.
  final VoidCallback? onLongPressSelect;

  @override
  Widget build(BuildContext context) {
    final editable = !folder.isSystem;
    final selectable = editable && onToggleSelect != null;
    final selected = selectionOrder != null;
    final label = selected ? 'Folder ${folder.name}, selected $selectionOrder' : 'Folder ${folder.name}';
    return KeyedSubtree(
      key: ValueKey('dovo-folder-${folder.id.value}'),
      child: DovoLibraryRow(
        leading: const DovoIconTile(DovoIcons.folder),
        title: folder.name,
        subtitle: subtitle ?? (folder.isSystem ? 'Dovo folder · kept by Dovo' : 'Dovo folder'),
        semanticLabel: label,
        highlighted: selected,
        onTap: selecting ? (selectable ? onToggleSelect : null) : onOpen,
        onLongPress: !selecting && editable ? onLongPressSelect : null,
        trailing: selecting
            ? (selectable
                ? SizedBox(
                    width: 40,
                    height: 40,
                    child: Center(child: SelectionCheckMark(order: selectionOrder)),
                  )
                : null)
            : DovoMenuIconTrigger(
                icon: DovoIcons.more,
                tooltip: 'More',
                entries: [
                  DovoMenuItem(label: 'Open', icon: DovoIcons.folderOpen, onTap: onOpen),
                  if (editable && onRename != null) DovoMenuItem(label: 'Rename…', icon: DovoIcons.edit, onTap: onRename),
                  if (editable && onMove != null) DovoMenuItem(label: 'Move to…', icon: DovoIcons.move, onTap: onMove),
                  if (editable && onDelete != null) ...[
                    const DovoMenuDivider(),
                    DovoMenuItem(label: 'Delete', icon: DovoIcons.delete, destructive: true, onTap: onDelete),
                  ],
                ],
              ),
      ),
    );
  }
}

/// The breadcrumb trail of a nested folder: `Folders › A › B`, each crumb a ≥ 44 px target.
class FolderBreadcrumbs extends StatelessWidget {
  /// A trail through [path]; [onSelect] gets the crumb's folder (null for the Folders root).
  const FolderBreadcrumbs({super.key, required this.path, required this.onSelect});

  /// The folders from the top level down to the open one.
  final List<LibraryFolder> path;

  /// Opens a crumb.
  final ValueChanged<FolderId?> onSelect;

  @override
  Widget build(BuildContext context) {
    final crumbs = <Widget>[
      _Crumb(label: 'Folders', current: path.isEmpty, onTap: () => onSelect(null)),
      for (var i = 0; i < path.length; i++) ...[
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 2),
          child: DovoIcon(DovoIcons.chevronRight, size: 18, color: DovoColors.textMuted),
        ),
        _Crumb(label: path[i].name, current: i == path.length - 1, onTap: () => onSelect(path[i].id)),
      ],
    ];
    return Semantics(
      container: true,
      label: 'Folder path',
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: SingleChildScrollView(
          key: const ValueKey('folder-breadcrumbs'),
          scrollDirection: Axis.horizontal,
          reverse: true,
          child: Row(mainAxisSize: MainAxisSize.min, children: crumbs),
        ),
      ),
    );
  }
}

class _Crumb extends StatelessWidget {
  const _Crumb({required this.label, required this.current, required this.onTap});

  final String label;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return DovoPressable(
      onTap: current ? null : onTap,
      borderRadius: DovoRadius.smAll,
      semanticLabel: current ? '$label, current folder' : 'Go to $label',
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44, minWidth: 44, maxWidth: 220),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Align(
            widthFactor: 1,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: DovoTextStyles.label.copyWith(color: current ? DovoColors.textPrimary : DovoColors.primaryLight),
            ),
          ),
        ),
      ),
    );
  }
}

/// The days-left text of a Recently deleted row.
String daysLeftLabel(int days) => switch (days) {
      0 => 'Removed today',
      1 => '1 day left',
      _ => '$days days left',
    };

/// The row that opens Recently deleted: how many items and how much space they still use.
class RecentlyDeletedEntryRow extends StatelessWidget {
  /// The row; [usage] gives the count and size.
  const RecentlyDeletedEntryRow({super.key, required this.itemCount, required this.usage, required this.onOpen});

  /// Top-level rows in Recently deleted.
  final int itemCount;

  /// Sizes (trashed files still count towards storage, V2-08).
  final LibraryStorageUsage usage;

  /// Opens the view.
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final subtitle = itemCount == 0 ? 'Empty' : '${formatCount(itemCount, 'item')} · ${formatFileSize(usage.trashedBytes)}';
    return DovoLibraryRow(
      key: const ValueKey('recently-deleted-row'),
      leading: const DovoIconTile(DovoIcons.delete, color: DovoColors.textSecondary),
      title: 'Recently deleted',
      subtitle: subtitle,
      semanticLabel: 'Recently deleted, $subtitle',
      onTap: onOpen,
      trailing: const DovoRowChevron(),
    );
  }
}

/// One row of Recently deleted: name, what it holds, days left at [now], and Restore.
class TrashedItemRow extends StatelessWidget {
  /// The row of [item].
  const TrashedItemRow({super.key, required this.item, required this.now, required this.onRestore});

  /// The trashed entry or folder.
  final TrashedItem item;

  /// The store clock's now.
  final DateTime now;

  /// Restores it.
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    final days = daysLeftLabel(item.daysLeft(now));
    final what = item.isFolder ? 'Folder · ${formatCount(item.itemCount, 'file')}' : formatFileSize(item.sizeBytes);
    final subtitle = '$days · $what';
    return KeyedSubtree(
      key: ValueKey('trashed-${item.id.value}'),
      child: DovoLibraryRow(
        leading: item.isFolder
            ? const DovoIconTile(DovoIcons.folder, color: DovoColors.textSecondary)
            : const DovoIconTile(DovoIcons.file, color: DovoColors.textSecondary),
        title: item.name,
        subtitle: subtitle,
        semanticLabel: '${item.isFolder ? 'Folder' : 'File'} ${item.name}, $subtitle',
        trailing: DovoButton.ghost(label: 'Restore', size: DovoButtonSize.sm, onPressed: onRestore),
      ),
    );
  }
}

/// The **Linked folders** group: the 1.1 Folders section's rows unchanged (P-5).
class LinkedFoldersGroup extends ConsumerStatefulWidget {
  /// The group; [onOpenFolder] opens the 1.1 folder browser, [onOpenPlayer] the player.
  const LinkedFoldersGroup({super.key, required this.onOpenFolder, this.onOpenPlayer});

  /// Opens the 1.1 folder browser at a path.
  final ValueChanged<String> onOpenFolder;

  /// Shows the player after Play all.
  final VoidCallback? onOpenPlayer;

  @override
  ConsumerState<LinkedFoldersGroup> createState() => _LinkedFoldersGroupState();
}

class _LinkedFoldersGroupState extends ConsumerState<LinkedFoldersGroup> {
  bool _busy = false;

  void _play(List<domain.MediaRef> items) {
    if (items.isEmpty) return;
    dovoPlayItems(ref, items);
    widget.onOpenPlayer?.call();
  }

  Future<void> _addFolder() async {
    if (_busy) return;
    _busy = true;
    try {
      final path = await pickFolderPath();
      if (path == null || !mounted) return;
      // The folder shows up in the list: no toast.
      await ref.read(libraryControllerProvider.notifier).addFolder(path);
    } catch (e) {
      if (mounted) showDovoError(context, e);
    } finally {
      _busy = false;
    }
  }

  Future<void> _playFolder(domain.LibraryFolder folder) async {
    final listing = await data.LibraryRepository.browseDirectory(folder.path);
    if (!mounted) return;
    if (listing.hasError) {
      DovoToast.show(context, listing.error!, kind: DovoToastKind.error, icon: DovoIcons.error);
    } else if (listing.media.isEmpty) {
      DovoToast.show(context, 'No videos directly in "${folder.label}". Open it to browse its folders.', icon: DovoIcons.info);
    } else {
      _play(listing.media);
    }
  }

  Future<void> _removeFolder(domain.LibraryFolder folder) async {
    final confirmed = await showDovoConfirm(
      context,
      title: 'Remove from library',
      message: '"${folder.label}" will be removed from Dovo. Your files stay on disk.',
      confirmLabel: 'Remove',
      destructive: true,
      icon: DovoIcons.removeCircle,
    );
    if (confirmed) await ref.read(libraryControllerProvider.notifier).removeFolder(folder.path);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(libraryControllerProvider);
    final roots = state.roots;
    // Linked folders are a desktop feature: hide the section on mobile unless roots already exist.
    if (!canPickFolders && roots.isEmpty) return const SizedBox.shrink();
    return Column(
      key: const ValueKey('linked-folders-group'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoLibrarySectionHeader(
          'Linked folders',
          prominent: true,
          action: canPickFolders && roots.isNotEmpty
              ? DovoButton.text(label: 'Add', size: DovoButtonSize.sm, onPressed: _addFolder)
              : null,
        ),
        if (!state.hasLoaded)
          const SizedBox.shrink()
        else if (roots.isEmpty)
          DovoInlineEmpty(
            icon: DovoIcons.folderVideo,
            title: 'No folders yet',
            message: canPickFolders
                ? 'Add a folder to browse its videos here. Nothing is copied or moved.'
                : 'Use Import to Dovo to add files from your device.',
            action: canPickFolders
                ? DovoButton.secondary(label: 'Add folder', icon: DovoIcons.folderAdd, size: DovoButtonSize.sm, onPressed: _addFolder)
                : null,
          )
        else
          // Its own layer, so the rows rasterize the same wherever the group sits (HOM-08
          // goldens).
          RepaintBoundary(child: DovoLibraryCardGrid(children: [for (final folder in roots) _row(folder)])),
      ],
    );
  }

  Widget _row(domain.LibraryFolder folder) {
    return DovoLibraryRow(
      leading: const DovoIconTile(DovoIcons.folderVideo),
      title: folder.label,
      subtitle: folder.path,
      onTap: () => widget.onOpenFolder(folder.path),
      trailing: DovoMenuIconTrigger(
        icon: DovoIcons.more,
        tooltip: 'More',
        entries: [
          DovoMenuItem(label: 'Open', icon: DovoIcons.folderOpen, onTap: () => widget.onOpenFolder(folder.path)),
          DovoMenuItem(label: 'Play all', icon: DovoIcons.play, onTap: () => _playFolder(folder)),
          const DovoMenuDivider(),
          DovoMenuItem(
            label: 'Remove from library',
            icon: DovoIcons.removeCircle,
            destructive: true,
            onTap: () => _removeFolder(folder),
          ),
        ],
      ),
    );
  }
}
