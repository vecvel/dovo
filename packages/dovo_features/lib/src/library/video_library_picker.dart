import 'dart:async';

import 'package:dovo_data/dovo_data.dart' show LibraryRepository;
import 'package:dovo_domain/dovo_domain.dart' show MediaRef;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/providers.dart' show libraryRepositoryProvider;
import 'file_actions/library_entry_media_item.dart' show resolveFileEntryForMedia;
import 'files/library_store_providers.dart';
import 'filters/entry_widgets.dart' show LibraryEntryThumb, formatFileSize;
import 'filters/filter_providers.dart' show libraryEntryMetaProvider;
import 'import/import_providers.dart';
import 'import/import_sheet.dart';
import 'library_actions.dart' show showDovoError;
import 'library_format.dart' show formatClock;
import 'library_providers.dart';
import 'library_widgets.dart';
import 'selection/selection_gestures.dart' show SelectionCheckMark;

/// Lets the user multi-select videos already in their Dovo library (without copying files), or
/// tap a row's right `+` button to add that video immediately while keeping the sheet open.
/// Returns any multi-selected [MediaRef]s confirmed via the `Add N` button (empty if cancelled/done).
Future<List<MediaRef>> showDovoLibraryVideoPicker(
  BuildContext context, {
  String? playlistName,
  Set<String> alreadyAddedPaths = const {},
  Future<void> Function(MediaRef media)? onQuickAdd,
}) async {
  final picked = await showDovoSheet<List<MediaRef>>(
    context,
    title: 'Add videos from Dovo',
    // Bounded height so the search bar and footer stay pinned while the video list scrolls.
    isScrollControlled: false,
    builder: (sheetContext) => _VideoLibraryPickerBody(
      playlistName: playlistName,
      alreadyAddedPaths: alreadyAddedPaths,
      onQuickAdd: onQuickAdd,
    ),
  );
  return picked ?? const [];
}

class _VideoLibraryPickerBody extends ConsumerStatefulWidget {
  const _VideoLibraryPickerBody({
    required this.playlistName,
    required this.alreadyAddedPaths,
    required this.onQuickAdd,
  });

  final String? playlistName;
  final Set<String> alreadyAddedPaths;
  final Future<void> Function(MediaRef media)? onQuickAdd;

  @override
  ConsumerState<_VideoLibraryPickerBody> createState() => _VideoLibraryPickerBodyState();
}

class _VideoLibraryPickerBodyState extends ConsumerState<_VideoLibraryPickerBody> {
  final List<String> _selectedPaths = [];
  final Set<String> _quickAddedPaths = {};
  final Set<String> _addingPaths = {};
  String _query = '';

  void _toggle(String path) {
    setState(() {
      if (!_selectedPaths.remove(path)) _selectedPaths.add(path);
    });
  }

  Future<void> _quickAdd(FileEntry entry, String path) async {
    if (_addingPaths.contains(path) || _quickAddedPaths.contains(path)) return;
    setState(() => _addingPaths.add(path));
    try {
      final media = LibraryRepository.mediaRefForFile(path);
      if (widget.onQuickAdd != null) {
        await widget.onQuickAdd!(media);
      } else if (widget.playlistName != null) {
        await ref.read(libraryControllerProvider.notifier).addToVideoPlaylist(widget.playlistName!, [media]);
      } else {
        // Fallback when opened without a playlist target: toggle selection.
        _toggle(path);
        return;
      }
      if (!mounted) return;
      setState(() {
        _quickAddedPaths.add(path);
        _selectedPaths.remove(path);
      });
    } catch (e) {
      if (mounted) showDovoError(context, e);
    } finally {
      if (mounted) {
        setState(() => _addingPaths.remove(path));
      }
    }
  }

  Future<void> _importNew() async {
    await showImportSheet(context);
  }

  Set<String> _liveAddedPaths(LibraryStore store, LibraryRepository repo) {
    final added = <String>{...widget.alreadyAddedPaths, ..._quickAddedPaths};
    final playlistName = widget.playlistName;
    if (playlistName != null) {
      final items = ref.watch(videoPlaylistItemsProvider(playlistName)) ?? const [];
      for (final item in items) {
        added.add(item.pathOrUri);
        final resolved = resolveFileEntryForMedia(store, repo, item);
        if (resolved != null && !resolved.isTrashed) {
          added.add(store.paths.entryFile(resolved.id, resolved.displayName));
        }
      }
    }
    return added;
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    final repo = ref.watch(libraryRepositoryProvider);
    final canImport = ref.watch(importServiceProvider) != null;
    if (store == null) return const SizedBox.shrink();
    ref.watch(libraryRevisionProvider);

    final addedPaths = _liveAddedPaths(store, repo);
    // Drop any selected paths that became added dynamically.
    _selectedPaths.removeWhere(addedPaths.contains);

    const querySpec = EntryQuery(
      kinds: {FileKind.video},
      sort: EntrySortKey.addedAt,
      descending: true,
    );
    final total = store.reader.countEntries(querySpec);
    final entries = store.reader.entriesPage(querySpec, offset: 0, limit: total.clamp(0, 1000));
    final q = _query.trim().toLowerCase();
    final visible = q.isEmpty
        ? entries
        : [
            for (final e in entries)
              if (e.displayName.toLowerCase().contains(q)) e,
          ];
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (entries.isNotEmpty) ...[
          DovoSearchField(
            hint: 'Search Dovo videos',
            debounce: Duration.zero,
            onChanged: (v) => setState(() => _query = v),
          ),
          const SizedBox(height: DovoSpacing.sm),
        ],
        Flexible(
          child: visible.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: DovoSpacing.lg),
                  child: DovoInlineEmpty(
                    icon: DovoIcons.videos,
                    title: entries.isEmpty ? 'No videos in Dovo yet' : 'No matching videos',
                    message: entries.isEmpty
                        ? 'Import videos to Dovo first, then add them to any Video Playlist without duplicating files.'
                        : 'Try a different search term.',
                    action: canImport && entries.isEmpty
                        ? DovoButton.secondary(
                            label: 'Import to Dovo',
                            icon: DovoIcons.import,
                            size: DovoButtonSize.sm,
                            onPressed: _importNew,
                          )
                        : null,
                  ),
                )
              : ListView.separated(
                  key: const ValueKey('video-library-picker-list'),
                  padding: EdgeInsets.zero,
                  itemCount: visible.length,
                  separatorBuilder: (_, __) => const SizedBox(height: DovoSpacing.xs),
                  itemBuilder: (context, index) {
                    final entry = visible[index];
                    final path = store.paths.entryFile(entry.id, entry.displayName);
                    final already = addedPaths.contains(path);
                    final adding = _addingPaths.contains(path);
                    final selectedIndex = _selectedPaths.indexOf(path);
                    final order = selectedIndex >= 0 ? selectedIndex + 1 : null;
                    final meta = ref.watch(libraryEntryMetaProvider(entry.id));
                    final duration = meta?.duration;
                    final subtitle = [
                      formatFileSize(entry.sizeBytes),
                      if (duration != null && duration > Duration.zero) formatClock(duration),
                      if (already) 'Already in playlist',
                    ].join(' · ');
                    return DovoLibraryRow(
                      key: ValueKey('video-picker-row-${entry.id.value}'),
                      leading: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!already) ...[
                            SelectionCheckMark(order: order),
                            const SizedBox(width: DovoSpacing.sm),
                          ],
                          SizedBox(
                            width: 56,
                            height: 36,
                            child: ClipRRect(
                              borderRadius: DovoRadius.xsAll,
                              child: LibraryEntryThumb(entry: entry),
                            ),
                          ),
                        ],
                      ),
                      title: entry.displayName,
                      subtitle: subtitle,
                      dimmed: already,
                      highlighted: order != null,
                      onTap: already ? null : () => _toggle(path),
                      trailing: already
                          ? Padding(
                              key: ValueKey('video-picker-added-${entry.id.value}'),
                              padding: const EdgeInsets.all(10),
                              child: const DovoIcon(
                                DovoIcons.checkCircle,
                                size: 22,
                                color: DovoColors.primaryLight,
                              ),
                            )
                          : DovoIconButton(
                              key: ValueKey('video-picker-quick-add-${entry.id.value}'),
                              icon: DovoIcons.add,
                              size: 22,
                              color: DovoColors.primaryLight,
                              tooltip: 'Add to playlist',
                              semanticLabel: 'Add ${entry.displayName} to playlist',
                              onPressed: adding ? null : () => unawaited(_quickAdd(entry, path)),
                            ),
                    );
                  },
                ),
        ),
        Padding(
          padding: EdgeInsets.only(top: DovoSpacing.md, bottom: bottomInset),
          child: Row(
            children: [
              if (canImport && entries.isNotEmpty)
                Flexible(
                  child: DovoButton.ghost(
                    label: 'Import…',
                    icon: DovoIcons.import,
                    size: DovoButtonSize.sm,
                    onPressed: _importNew,
                  ),
                ),
              const Spacer(),
              DovoButton.secondary(
                label: _quickAddedPaths.isNotEmpty ? 'Done' : 'Cancel',
                size: DovoButtonSize.sm,
                onPressed: () => Navigator.of(context).pop(const <MediaRef>[]),
              ),
              const SizedBox(width: DovoSpacing.xs),
              DovoButton.primary(
                key: const ValueKey('video-picker-confirm-add'),
                label: _selectedPaths.isEmpty ? 'Add' : 'Add ${_selectedPaths.length}',
                size: DovoButtonSize.sm,
                onPressed: _selectedPaths.isEmpty
                    ? null
                    : () {
                        final selectedSet = _selectedPaths.toSet();
                        final refs = [
                          for (final e in entries)
                            if (selectedSet.contains(store.paths.entryFile(e.id, e.displayName)))
                              LibraryRepository.mediaRefForFile(store.paths.entryFile(e.id, e.displayName)),
                        ];
                        Navigator.of(context).pop(refs);
                      },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
