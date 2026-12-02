// OWNER: HOM-18
//
// The Dovo folder operations of the Folders tab (ARCH v1.2 V2-06, V2-08, §5.3–§5.4; HOM plan
// §8.1, D-98b): create, rename, move (any depth; the store refuses cycles), delete to Recently
// deleted after asking, Restore and Empty now. Every operation is one HOM-17 store write; the store
// emits a change after it, so the tab re-reads in the next frame. Refusals become a toast whose
// text never holds a file or folder name (ARCH rule 30 applies to logs; the toast is for the user
// and still names nothing it doesn't need to).

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';

/// The user-facing text of a refused write.
String libraryWriteErrorMessage(LibraryWriteError error) => switch (error) {
      LibraryWriteError.notFound => "That item isn't in your library anymore.",
      LibraryWriteError.trashed => 'That item is in Recently deleted. Restore it first.',
      LibraryWriteError.notTrashed => "That item isn't in Recently deleted.",
      LibraryWriteError.systemFolder => "This folder can't be renamed, moved or deleted.",
      LibraryWriteError.cycle => "A folder can't be moved inside itself.",
      LibraryWriteError.invalidName => "That name can't be used. Try a shorter name without / or :.",
      LibraryWriteError.missingPart => "The file couldn't be found. Try again.",
      LibraryWriteError.readOnly => 'This library was made by a newer Dovo, so it opens read-only.',
    };

/// A quick check of a name before the store's own (empty, path separators, too long).
String? validateLibraryName(String value) {
  final name = value.trim();
  if (name.isEmpty) return 'Enter a name';
  if (name.contains('/') || name.contains(r'\') || name.contains(':')) return "Names can't contain / \\ or :";
  if (name == '.' || name == '..') return "That name can't be used";
  if (name.length > 255) return 'That name is too long';
  return null;
}

/// Where a moved item goes: a folder, or the top level ([id] null; folders only).
@immutable
final class FolderPick {
  /// A choice.
  const FolderPick(this.id);

  /// The folder, or null for the top level.
  final FolderId? id;
}

/// Prompts for a folder name and creates a folder in [store] under [parent] (top level when null).
/// Returns the created [FolderId], or null when cancelled or refused.
Future<FolderId?> promptAndCreateDovoFolder(
  BuildContext context,
  LibraryStore store, {
  FolderId? parent,
}) async {
  if (store.readOnly) return null;
  final name = await showDovoPrompt(
    context,
    title: 'New folder',
    hint: 'Folder name',
    confirmLabel: 'Create',
    prefixIcon: DovoIcons.folderAdd,
    validator: validateLibraryName,
  );
  if (name == null) return null;
  final trimmed = name.trim();
  try {
    return await store.write((w, now) => w.createFolder(trimmed, parent: parent, now: now));
  } on LibraryWriteException catch (e) {
    if (context.mounted) {
      DovoToast.show(context, libraryWriteErrorMessage(e.error), kind: DovoToastKind.error, icon: DovoIcons.error);
    }
    return null;
  }
}

/// Runs the Dovo folder operations against the store in [ref].
final class DovoFolderActions {
  /// Actions for the widget at [context] reading the store through [ref].
  DovoFolderActions(this.context, this.ref);

  /// Where dialogs, sheets and toasts show.
  final BuildContext context;

  /// The provider container.
  final WidgetRef ref;

  LibraryStore? get _store => ref.read(libraryStoreProvider);

  Future<R?> _write<R>(LibraryWrite<R> op) async {
    final store = _store;
    if (store == null) return null;
    try {
      return await store.write(op);
    } on LibraryWriteException catch (e) {
      _error(libraryWriteErrorMessage(e.error));
      return null;
    }
  }

  /// A write that failed (success shows in the list itself).
  void _error(String message) {
    if (!context.mounted) return;
    DovoToast.show(context, message, kind: DovoToastKind.error, icon: DovoIcons.error);
  }

  /// Asks for a name and creates a folder in [parent] (the top level when null).
  Future<FolderId?> createFolder(FolderId? parent) async {
    final store = _store;
    if (store == null) return null;
    return promptAndCreateDovoFolder(context, store, parent: parent);
  }

  /// Asks for a new name for [folder].
  Future<void> renameFolder(LibraryFolder folder) async {
    final name = await showDovoPrompt(
      context,
      title: 'Rename folder',
      initialValue: folder.name,
      hint: 'Folder name',
      confirmLabel: 'Rename',
      prefixIcon: DovoIcons.edit,
      validator: validateLibraryName,
    );
    if (name == null || name.trim() == folder.name) return;
    final id = folder.id;
    final trimmed = name.trim();
    await _write((w, now) => w.renameFolder(id, trimmed, now: now));
  }

  /// Asks for a new name for [entry].
  Future<void> renameEntry(FileEntry entry) async {
    final name = await showDovoPrompt(
      context,
      title: 'Rename file',
      initialValue: entry.displayName,
      hint: 'File name',
      confirmLabel: 'Rename',
      prefixIcon: DovoIcons.edit,
      validator: validateLibraryName,
    );
    if (name == null || name.trim() == entry.displayName) return;
    final id = entry.id;
    final trimmed = name.trim();
    await _write((w, now) => w.renameEntry(id, trimmed, now: now));
  }

  /// Asks where [folder] goes and moves it there (a subfolder of itself is not offered).
  Future<void> moveFolder(LibraryFolder folder) async {
    final store = _store;
    if (store == null) return;
    final excluded = store.reader.subtreeFolderIds(folder.id).toSet();
    final pick = await showFolderPicker(context, store, title: 'Move folder to', allowTopLevel: true, excluded: excluded);
    if (pick == null || pick.id == folder.parentId) return;
    final id = folder.id;
    final target = pick.id;
    await _write((w, now) => w.moveFolder(id, target, now: now));
  }

  /// Asks where [entry] goes and moves it there (including the Library root).
  Future<void> moveEntry(FileEntry entry) async {
    final store = _store;
    if (store == null) return;
    final pick = await showFolderPicker(context, store, title: 'Move to', allowTopLevel: true, excluded: const {});
    if (pick == null || pick.id == entry.folderId) return;
    final id = entry.id;
    final target = pick.id;
    await _write((w, now) => w.moveEntries([id], target, now: now));
  }

  /// Asks, then moves [folder] and everything in it to Recently deleted.
  Future<bool> deleteFolder(LibraryFolder folder) async {
    final ok = await showDovoConfirm(
      context,
      title: 'Delete folder',
      message: '"${folder.name}" and everything in it move to Recently deleted for 30 days.',
      confirmLabel: 'Delete',
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok) return false;
    final id = folder.id;
    return await _write((w, now) {
          w.trashFolder(id, now: now);
          return true;
        }) ??
        false;
  }

  /// Asks, then moves [entry] to Recently deleted.
  Future<void> deleteEntry(FileEntry entry) async {
    final ok = await showDovoConfirm(
      context,
      title: 'Delete file',
      message: '"${entry.displayName}" moves to Recently deleted for 30 days.',
      confirmLabel: 'Delete',
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok) return;
    final id = entry.id;
    await _write((w, now) => w.trashEntries([id], now: now));
  }

  /// Restores [item] to its folder (or the Library root when that folder is gone).
  Future<void> restore(TrashedItem item) async {
    final id = item.id;
    final store = _store;
    if (store == null) return;
    try {
      // The item leaves Recently deleted: no toast.
      await store.write((w, now) => w.restore(id, now: now));
    } on LibraryWriteException catch (e) {
      _error(libraryWriteErrorMessage(e.error));
    }
  }

  /// Asks where [folders] and [entries] go and moves them together (subtrees of any moved folder
  /// are excluded so cycles cannot be picked). Returns true when a move ran.
  Future<bool> moveMultiple({
    required List<LibraryFolder> folders,
    required List<EntryId> entries,
  }) async {
    final store = _store;
    if (store == null || (folders.isEmpty && entries.isEmpty)) return false;
    final excluded = <FolderId>{
      for (final f in folders) ...store.reader.subtreeFolderIds(f.id),
    };
    final pick = await showFolderPicker(
      context,
      store,
      title: 'Move to',
      allowTopLevel: true,
      excluded: excluded,
    );
    if (pick == null) return false;
    final target = pick.id;
    final folderIds = [for (final f in folders) if (f.parentId != target) f.id];
    final entryIds = List<EntryId>.of(entries);
    if (folderIds.isEmpty && entryIds.isEmpty) return true;
    final ok = await _write((w, now) {
      for (final id in folderIds) {
        w.moveFolder(id, target, now: now);
      }
      if (entryIds.isNotEmpty) {
        w.moveEntries(entryIds, target, now: now);
      }
      return true;
    });
    return ok ?? false;
  }

  /// Asks once, then moves [folders] (with their contents) and [entries] to Recently deleted.
  /// Returns true when confirmed and trashed.
  Future<bool> deleteMultiple({
    required List<LibraryFolder> folders,
    required List<EntryId> entries,
  }) async {
    final total = folders.length + entries.length;
    if (total == 0) return false;
    final String title;
    final String message;
    if (folders.length == 1 && entries.isEmpty) {
      title = 'Delete folder';
      message = '"${folders.single.name}" and everything in it move to Recently deleted for 30 days.';
    } else if (entries.isEmpty) {
      title = 'Delete ${folders.length} folders';
      message = 'These ${folders.length} folders and everything in them move to Recently deleted for 30 days.';
    } else if (folders.isEmpty) {
      title = total == 1 ? 'Delete file' : 'Delete $total files';
      message = total == 1
          ? 'This file moves to Recently deleted for 30 days.'
          : 'These $total files move to Recently deleted for 30 days.';
    } else {
      title = 'Delete $total items';
      message = 'These $total items (and everything inside selected folders) move to Recently deleted for 30 days.';
    }
    final ok = await showDovoConfirm(
      context,
      title: title,
      message: message,
      confirmLabel: 'Delete',
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok) return false;
    final folderIds = [for (final f in folders) f.id];
    final entryIds = List<EntryId>.of(entries);
    return await _write((w, now) {
          for (final id in folderIds) {
            w.trashFolder(id, now: now);
          }
          if (entryIds.isNotEmpty) {
            w.trashEntries(entryIds, now: now);
          }
          return true;
        }) ??
        false;
  }

  /// Asks, then removes everything in Recently deleted for good.
  Future<void> emptyNow() async {
    final ok = await showDovoConfirm(
      context,
      title: 'Empty Recently deleted',
      message: 'Everything in Recently deleted is removed for good. This cannot be undone.',
      confirmLabel: 'Empty now',
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok) return;
    await _write((w, _) => w.emptyTrash());
  }
}

/// Shows the live Dovo folders as a tree and returns the one picked (null when cancelled).
///
/// [allowTopLevel] offers "Library" (top level); [excluded] folders (the moved folder's subtree)
/// are not offered.
Future<FolderPick?> showFolderPicker(
  BuildContext context,
  LibraryStore store, {
  required String title,
  required bool allowTopLevel,
  required Set<FolderId> excluded,
}) {
  List<(LibraryFolder, int)> buildRows() {
    final rows = <(LibraryFolder, int)>[];
    void walk(FolderId? parent, int depth) {
      for (final f in store.reader.childFolders(parent)) {
        if (excluded.contains(f.id)) continue;
        rows.add((f, depth));
        walk(f.id, depth + 1);
      }
    }

    walk(null, 0);
    return rows;
  }

  return showDovoSheet<FolderPick>(
    context,
    title: title,
    builder: (context) => StatefulBuilder(
      builder: (sheetContext, setSheetState) {
        final rows = buildRows();
        return ListView(
          padding: EdgeInsets.zero,
          shrinkWrap: true,
          children: [
            if (!store.readOnly)
              _PickRow(
                key: const ValueKey('folder-pick-new'),
                label: 'New folder',
                depth: 0,
                icon: DovoIcons.folderAdd,
                onTap: () async {
                  final created = await promptAndCreateDovoFolder(sheetContext, store);
                  if (created != null && sheetContext.mounted) setSheetState(() {});
                },
              ),
            if (allowTopLevel)
              _PickRow(
                key: const ValueKey('folder-pick-top'),
                label: 'Library',
                depth: 0,
                onTap: () => Navigator.of(sheetContext).pop(const FolderPick(null)),
              ),
            for (final (folder, depth) in rows)
              _PickRow(
                key: ValueKey('folder-pick-${folder.id.value}'),
                label: folder.name,
                depth: depth,
                onTap: () => Navigator.of(sheetContext).pop(FolderPick(folder.id)),
              ),
            if (rows.isEmpty && !allowTopLevel && store.readOnly)
              const Padding(
                padding: EdgeInsets.all(DovoSpacing.lg),
                child: Text('No folders available.', style: DovoTextStyles.caption),
              ),
          ],
        );
      },
    ),
  );
}

class _PickRow extends StatelessWidget {
  const _PickRow({super.key, required this.label, required this.depth, required this.onTap, this.icon});

  final String label;
  final int depth;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final indent = (depth * 16.0).clamp(0.0, 96.0);
    return DovoPressable(
      onTap: onTap,
      borderRadius: DovoRadius.mdAll,
      semanticLabel: depth == 0 ? label : '$label, level ${depth + 1}',
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: EdgeInsetsDirectional.fromSTEB(8 + indent, 8, 8, 8),
          child: Row(
            children: [
              DovoIcon(icon ?? DovoIcons.folderOpen, size: 22, color: DovoColors.primaryLight),
              const SizedBox(width: DovoSpacing.md),
              Expanded(
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.body),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
