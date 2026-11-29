import 'package:dovo_data/dovo_data.dart' show LibraryRepository;
import 'package:dovo_domain/dovo_domain.dart' show MediaRef;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'files/library_store_providers.dart';
import 'filters/entry_widgets.dart' show LibraryEntryThumb, formatFileSize;
import 'filters/filter_providers.dart' show libraryEntryMetaProvider;
import 'import/import_providers.dart';
import 'import/import_sheet.dart';
import 'library_format.dart' show formatClock;
import 'library_widgets.dart';

/// Lets the user multi-select videos already in their Dovo library (without copying files).
/// Returns selected [MediaRef]s, or empty if cancelled.
Future<List<MediaRef>> showDovoLibraryVideoPicker(
  BuildContext context, {
  Set<String> alreadyAddedPaths = const {},
}) async {
  final picked = await showDovoSheet<List<MediaRef>>(
    context,
    title: 'Add videos from Dovo',
    builder: (sheetContext) => _VideoLibraryPickerBody(alreadyAddedPaths: alreadyAddedPaths),
  );
  return picked ?? const [];
}

class _VideoLibraryPickerBody extends ConsumerStatefulWidget {
  const _VideoLibraryPickerBody({required this.alreadyAddedPaths});

  final Set<String> alreadyAddedPaths;

  @override
  ConsumerState<_VideoLibraryPickerBody> createState() => _VideoLibraryPickerBodyState();
}

class _VideoLibraryPickerBodyState extends ConsumerState<_VideoLibraryPickerBody> {
  final Set<String> _selectedPaths = {};
  String _query = '';

  void _toggle(String path) {
    setState(() {
      if (!_selectedPaths.remove(path)) _selectedPaths.add(path);
    });
  }

  Future<void> _importNew() async {
    await showImportSheet(context);
  }

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    final canImport = ref.watch(importServiceProvider) != null;
    if (store == null) return const SizedBox.shrink();
    ref.watch(libraryRevisionProvider);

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
                  shrinkWrap: true,
                  itemCount: visible.length,
                  separatorBuilder: (_, __) => const SizedBox(height: DovoSpacing.xs),
                  itemBuilder: (context, index) {
                    final entry = visible[index];
                    final path = store.paths.entryFile(entry.id, entry.displayName);
                    final already = widget.alreadyAddedPaths.contains(path);
                    final selected = _selectedPaths.contains(path);
                    final meta = ref.watch(libraryEntryMetaProvider(entry.id));
                    final duration = meta?.duration;
                    final subtitle = [
                      formatFileSize(entry.sizeBytes),
                      if (duration != null && duration > Duration.zero) formatClock(duration),
                      if (already) 'Already in playlist',
                    ].join(' · ');
                    return DovoLibraryRow(
                      leading: SizedBox(
                        width: 56,
                        height: 36,
                        child: ClipRRect(
                          borderRadius: DovoRadius.xsAll,
                          child: LibraryEntryThumb(entry: entry),
                        ),
                      ),
                      title: entry.displayName,
                      subtitle: subtitle,
                      dimmed: already,
                      onTap: already ? null : () => _toggle(path),
                      trailing: already
                          ? const Padding(
                              padding: EdgeInsets.all(8),
                              child: DovoIcon(DovoIcons.checkCircle, size: 20, color: DovoColors.textMuted),
                            )
                          : Padding(
                              padding: const EdgeInsets.all(8),
                              child: DovoIcon(
                                selected ? DovoIcons.checkCircle : DovoIcons.add,
                                size: 22,
                                color: selected ? DovoColors.primaryLight : DovoColors.textSecondary,
                              ),
                            ),
                    );
                  },
                ),
        ),
        const SizedBox(height: DovoSpacing.md),
        Row(
          children: [
            if (canImport && entries.isNotEmpty)
              DovoButton.ghost(
                label: 'Import…',
                icon: DovoIcons.import,
                size: DovoButtonSize.sm,
                onPressed: _importNew,
              ),
            const Spacer(),
            DovoButton.secondary(
              label: 'Cancel',
              onPressed: () => Navigator.of(context).pop(const <MediaRef>[]),
            ),
            const SizedBox(width: DovoSpacing.sm),
            DovoButton.primary(
              label: _selectedPaths.isEmpty ? 'Add' : 'Add ${_selectedPaths.length}',
              onPressed: _selectedPaths.isEmpty
                  ? null
                  : () {
                      final refs = [
                        for (final e in entries)
                          if (_selectedPaths.contains(store.paths.entryFile(e.id, e.displayName)))
                            LibraryRepository.mediaRefForFile(store.paths.entryFile(e.id, e.displayName)),
                      ];
                      Navigator.of(context).pop(refs);
                    },
            ),
          ],
        ),
      ],
    );
  }
}
