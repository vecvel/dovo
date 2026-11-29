// OWNER: HOM-20
//
// The import sheet (ARCH v1.2 §5.6, HOM plan §8.2; ARCH §1.4): "From Photos" and "From Files"
// (the pickers need no library permission), the Dovo folder the copies go to (default
// `Imported`), and one progress row per item with its bytes, a cancel button, the "Already in
// Dovo: keep both or skip?" question and the outcome. Kit components only, Figtree through the
// kit theme, dark surfaces, ≥ 44 px targets, semantics labels on every control, no overflow at
// 280–1280 px and text scale 0.85–1.35 (test/v12/import/). Without a library store (it could not
// be opened) the sheet says import is unavailable and offers nothing.

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';
import '../folders/folder_actions.dart' show promptAndCreateDovoFolder;
import 'import_pickers.dart';
import 'import_providers.dart';

/// Opens the import sheet; copies go to [initialFolder] (`Imported` when null) unless the user
/// picks another folder.
Future<void> showImportSheet(BuildContext context, {FolderId? initialFolder}) => showDovoSheet<void>(
      context,
      title: 'Import',
      builder: (_) => ImportSheet(initialFolder: initialFolder),
    );

/// `1.2 MB`-style sizes (decimal units, as the Files app shows them).
String formatImportBytes(int bytes) {
  if (bytes < 1000) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var v = bytes / 1000;
  var u = 0;
  while (v >= 1000 && u < units.length - 1) {
    v /= 1000;
    u++;
  }
  return '${v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[u]}';
}

/// The status line of an import row.
String importItemStatus(ImportItem item) => switch (item.state) {
      ImportItemState.queued => item.resumed ? 'Waiting to continue' : 'Waiting',
      ImportItemState.copying => item.bytesTotal > 0
          ? '${formatImportBytes(item.bytesDone)} of ${formatImportBytes(item.bytesTotal)}'
          : (item.bytesDone > 0 ? formatImportBytes(item.bytesDone) : 'Starting'),
      ImportItemState.finishing => 'Finishing',
      ImportItemState.awaitingDuplicateDecision => 'Already in Dovo. Keep both or skip?',
      ImportItemState.done => 'Imported',
      ImportItemState.skipped => 'Skipped: already in Dovo',
      ImportItemState.cancelled => 'Cancelled',
      ImportItemState.failed => switch (item.failure) {
          ImportFailure.sourceUnreadable => "Couldn't read the file",
          ImportFailure.sourceChanged => 'The file changed while copying',
          ImportFailure.unsupportedSource => "This file can't be imported here",
          ImportFailure.refused => "The library can't take new files",
          _ => "Couldn't copy the file",
        },
    };

/// The body of the import sheet.
class ImportSheet extends ConsumerStatefulWidget {
  /// A sheet targeting [initialFolder] (`Imported` when null).
  const ImportSheet({super.key, this.initialFolder});

  /// The preselected Dovo folder.
  final FolderId? initialFolder;

  @override
  ConsumerState<ImportSheet> createState() => _ImportSheetState();
}

class _ImportSheetState extends ConsumerState<ImportSheet> {
  late FolderId? _target = widget.initialFolder;
  bool _picking = false;

  Future<void> _pick({required bool photos}) async {
    final picker = ref.read(importPickerProvider);
    final service = ref.read(importServiceProvider);
    if (picker == null || service == null || _picking) return;
    setState(() => _picking = true);
    try {
      final sources = photos ? await picker.pickPhotos() : await picker.pickFiles();
      if (!mounted || sources.isEmpty) return;
      service.enqueueAll(sources, target: _target);
    } on ImportPickException catch (e) {
      if (mounted) {
        DovoToast.show(
          context,
          e.unsupported ? "This device can't pick files here." : "Couldn't open the picker. Please try again.",
          kind: DovoToastKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _chooseFolder(LibraryStore store) async {
    final chosen = await showDovoSheet<_FolderChoice>(
      context,
      title: 'Library folder',
      builder: (_) => _FolderChooser(store: store, selected: _target),
    );
    if (chosen != null && mounted) setState(() => _target = chosen.id);
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    final service = ref.watch(importServiceProvider);
    final picker = ref.watch(importPickerProvider);
    ref.watch(libraryRevisionProvider);
    final items = ref.watch(importItemsProvider).value ?? const <ImportItem>[];

    if (store == null || service == null) {
      return const Padding(
        key: ValueKey('import-unavailable'),
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Text("Import into Dovo folders isn't available.", style: DovoTextStyles.bodySecondary),
      );
    }

    final target = _target == null ? null : store.reader.folder(_target!);
    final targetName = target == null || target.isTrashed ? (store.reader.systemFolder(FolderSystemRole.imported)?.name ?? 'Imported') : target.name;
    final canPick = picker != null && !_picking;
    final finished = items.where((i) => i.state.isFinal).length;

    return Column(
      key: const ValueKey('import-sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Imports are copies stored in your Dovo library (Videos, Photos & Documents). Your originals are never changed.',
          style: DovoTextStyles.bodySecondary,
        ),
        const SizedBox(height: 12),
        DovoSurface(
          child: DovoListTile(
            key: const ValueKey('import-target'),
            leading: const DovoIconTile(DovoIcons.folder),
            title: targetName,
            subtitle: 'Library folder',
            showChevron: true,
            semanticLabel: 'Library folder $targetName. Change folder',
            onTap: () => _chooseFolder(store),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (picker?.canPickPhotos ?? false)
              DovoButton.primary(
                key: const ValueKey('import-from-photos'),
                label: 'From Photos',
                icon: DovoIcons.photos,
                semanticLabel: 'Import from Photos',
                onPressed: canPick ? () => _pick(photos: true) : null,
              ),
            DovoButton(
              key: const ValueKey('import-from-files'),
              variant: picker?.canPickPhotos ?? false ? DovoButtonVariant.secondary : DovoButtonVariant.primary,
              label: 'From Files',
              icon: DovoIcons.folderOpen,
              semanticLabel: 'Import from Files',
              onPressed: canPick ? () => _pick(photos: false) : null,
            ),
          ],
        ),
        if (items.isNotEmpty) ...[
          DovoSectionHeader(
            'Imports',
            action: finished == 0
                ? null
                : DovoButton.ghost(
                    key: const ValueKey('import-clear-finished'),
                    label: 'Clear',
                    size: DovoButtonSize.sm,
                    semanticLabel: 'Clear finished imports',
                    onPressed: service.clearFinished,
                  ),
          ),
          for (final item in items) ImportProgressRow(key: ValueKey('import-row-${item.id}'), item: item, service: service),
        ],
      ],
    );
  }
}

/// One item of the import queue: name, status, progress, cancel and the duplicate question.
class ImportProgressRow extends StatelessWidget {
  /// The row of [item] in [service].
  const ImportProgressRow({super.key, required this.item, required this.service});

  /// The item.
  final ImportItem item;

  /// Its queue.
  final ImportService service;

  IconData get _icon => switch (item.state) {
        ImportItemState.done => DovoIcons.checkCircle,
        ImportItemState.failed => DovoIcons.error,
        ImportItemState.skipped || ImportItemState.cancelled => DovoIcons.removeCircle,
        ImportItemState.awaitingDuplicateDecision => DovoIcons.duplicate,
        _ => DovoIcons.import,
      };

  Color get _color => switch (item.state) {
        // The theme's red check (owner 2026-11-23), not the system green.
        ImportItemState.done => DovoColors.primaryLight,
        ImportItemState.failed => DovoColors.errorLight,
        ImportItemState.awaitingDuplicateDecision => DovoColors.warning,
        ImportItemState.skipped || ImportItemState.cancelled => DovoColors.textMuted,
        _ => DovoColors.primaryLight,
      };

  @override
  Widget build(BuildContext context) {
    final status = importItemStatus(item);
    final active = !item.state.isFinal && item.state != ImportItemState.awaitingDuplicateDecision;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              DovoIcon(_icon, size: 22, color: _color),
              const SizedBox(width: 12),
              Expanded(
                child: Semantics(
                  container: true,
                  label: '${item.displayName}. $status',
                  excludeSemantics: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(item.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.body),
                      Text(status, maxLines: 2, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary)),
                    ],
                  ),
                ),
              ),
              if (!item.state.isFinal)
                DovoIconButton(
                  key: ValueKey('import-cancel-${item.id}'),
                  icon: DovoIcons.close,
                  size: 44,
                  tooltip: 'Cancel',
                  semanticLabel: 'Cancel import of ${item.displayName}',
                  onPressed: () => service.cancel(item.id),
                ),
            ],
          ),
          if (active && item.state != ImportItemState.queued)
            Padding(
              padding: const EdgeInsets.only(left: 34, top: 6, right: 52),
              child: DovoProgressBar(
                // A new bar when it switches between determinate and indeterminate: the kit bar's
                // single ticker can't be recreated in one State (defect reported against the kit).
                key: ValueKey(item.state == ImportItemState.finishing || item.fraction == null),
                value: item.state == ImportItemState.finishing ? null : item.fraction,
                semanticLabel: 'Importing ${item.displayName}',
              ),
            ),
          if (item.state == ImportItemState.awaitingDuplicateDecision)
            Padding(
              padding: const EdgeInsets.only(left: 34, top: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  DovoButton.secondary(
                    key: ValueKey('import-keep-both-${item.id}'),
                    label: 'Keep both',
                    size: DovoButtonSize.sm,
                    semanticLabel: 'Keep both copies of ${item.displayName}',
                    onPressed: () => service.resolveDuplicate(item.id, DuplicateDecision.keepBoth),
                  ),
                  DovoButton.ghost(
                    key: ValueKey('import-skip-${item.id}'),
                    label: 'Skip',
                    size: DovoButtonSize.sm,
                    semanticLabel: 'Skip ${item.displayName}',
                    onPressed: () => service.resolveDuplicate(item.id, DuplicateDecision.skip),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

final class _FolderChoice {
  const _FolderChoice(this.id);

  final FolderId? id;
}

/// The live Dovo folders, `Imported` first, nested folders indented, with inline folder creation.
class _FolderChooser extends StatefulWidget {
  const _FolderChooser({required this.store, required this.selected});

  final LibraryStore store;
  final FolderId? selected;

  @override
  State<_FolderChooser> createState() => _FolderChooserState();
}

class _FolderChooserState extends State<_FolderChooser> {
  late FolderId? _selected = widget.selected;

  Future<void> _createFolder() async {
    final created = await promptAndCreateDovoFolder(context, widget.store);
    if (created != null && mounted) {
      setState(() => _selected = created);
    }
  }

  @override
  Widget build(BuildContext context) {
    final reader = widget.store.reader;
    final imported = reader.systemFolder(FolderSystemRole.imported);
    final rows = <(LibraryFolder, int)>[];
    void walk(FolderId? parent, int depth) {
      if (depth > 8) return;
      for (final f in reader.childFolders(parent)) {
        if (f.id == imported?.id) continue;
        rows.add((f, depth));
        walk(f.id, depth + 1);
      }
    }

    walk(null, 0);
    Widget tile(LibraryFolder? f, int depth) {
      final name = f?.name ?? imported?.name ?? 'Imported';
      final id = f?.id;
      final isSelected = f == null ? (_selected == null || _selected == imported?.id) : f.id == _selected;
      return DovoListTile(
        key: ValueKey('import-folder-${id?.value ?? 'imported'}'),
        padding: EdgeInsetsDirectional.only(start: 12 + 16.0 * (depth > 4 ? 4 : depth), end: 12),
        leading: DovoIconTile(f == null ? DovoIcons.import : DovoIcons.folder),
        title: name,
        borderRadius: BorderRadius.zero,
        trailing: isSelected ? const DovoIcon(DovoIcons.check, size: 20, color: DovoColors.primaryLight) : null,
        semanticLabel: isSelected ? 'Library folder $name, selected' : 'Library folder $name',
        onTap: () => Navigator.of(context).pop(_FolderChoice(id)),
      );
    }

    // One grouped card with separators and a check on the chosen folder (owner 2026-11-23).
    return Column(
      key: const ValueKey('import-folder-chooser'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.store.readOnly) ...[
          DovoGroupedList(
            children: [
              DovoListTile(
                key: const ValueKey('import-folder-new'),
                leading: const DovoIconTile(DovoIcons.folderAdd),
                title: 'New folder',
                borderRadius: BorderRadius.zero,
                semanticLabel: 'Create new folder',
                onTap: _createFolder,
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.md),
        ],
        DovoGroupedList(
          children: [
            tile(null, 0),
            for (final (f, depth) in rows) tile(f, depth),
          ],
        ),
      ],
    );
  }
}
