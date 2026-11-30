// OWNER: HOM-18
//
// The Folders tab (ARCH v1.2 V2-115, §5.4; HOM plan §5.2, §8.1, D-98b; BUILD_PLAN HOM-18). Two
// groups:
//
// * **Dovo folders**: the app-private library (HOM-17). Browse any depth with a breadcrumb
//   trail, create, rename, move and nest folders, rename, move and delete files, and the
//   **Recently deleted** view (each row with its days left, Restore, Empty now). Every operation
//   is one store write; the store's change event re-reads the lists in the next frame.
//   A folder's files sit in the All tab's mixed card grid (DESIGN_SYSTEM §10.4).
// * **Linked folders**: the 1.1 Folders section unchanged (P-5): the same rows open the same 1.1
//   folder browser, and nothing in it renames, moves or deletes a file.
//
// Without a store (before the app opened it, or when it could not) only the linked group
// shows. Where it is in the tree stays across tab switches (HOM-05's host keeps the page alive).

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';
import '../filters/entry_widgets.dart';
import '../filters/filter_providers.dart';
import '../folders/folder_actions.dart';
import '../folders/folder_widgets.dart';
import '../home/home_destination_screen.dart';
import '../home/home_grid.dart';
import '../home/home_media_card.dart';
import '../home/home_tab_host.dart' show homeTabTopInset;
import '../library_format.dart';
import '../library_providers.dart' show libraryControllerProvider;
import '../library_widgets.dart';
import '../media_picker.dart' show canPickFolders;

/// Where the Folders tab is: the root, a Dovo folder, or Recently deleted.
sealed class FoldersTabLocation {
  const FoldersTabLocation();
}

/// Both groups.
final class FoldersRoot extends FoldersTabLocation {
  /// The root.
  const FoldersRoot();
}

/// Inside Dovo folder [id].
final class FoldersInFolder extends FoldersTabLocation {
  /// Inside [id].
  const FoldersInFolder(this.id);

  /// The open folder.
  final FolderId id;
}

/// The Recently deleted view.
final class FoldersRecentlyDeleted extends FoldersTabLocation {
  /// Recently deleted.
  const FoldersRecentlyDeleted();
}

/// Optional deep-link location requested when opening `HomeDestination.folders`.
/// Consumed and cleared by [FoldersTab] in `initState`.
final foldersTabInitialLocationProvider = NotifierProvider<_FoldersLocationNotifier, FoldersTabLocation?>(
  _FoldersLocationNotifier.new,
);

class _FoldersLocationNotifier extends Notifier<FoldersTabLocation?> {
  @override
  FoldersTabLocation? build() => null;

  void set(FoldersTabLocation? value) => state = value;
}

/// The Folders tab.
class FoldersTab extends ConsumerStatefulWidget {
  /// The tab; [onOpenFolder] opens the 1.1 browser at a linked folder's path, [onOpenEntry] a
  /// Dovo file in its viewer, [onOpenPlayer] the player after a linked folder's Play all.
  const FoldersTab({super.key, required this.onOpenFolder, this.onOpenEntry, this.onOpenPlayer, this.onMoreEntry});

  /// Opens the 1.1 folder browser (linked folders).
  final ValueChanged<String> onOpenFolder;

  /// Opens a Dovo file.
  final LibraryEntryOpen? onOpenEntry;

  /// Shows the player.
  final VoidCallback? onOpenPlayer;

  /// A Dovo file row's "More actions…" (the host's file menu, FIX-S3Q-1); null hides it.
  final ValueChanged<FileEntry>? onMoreEntry;

  @override
  ConsumerState<FoldersTab> createState() => _FoldersTabState();
}

class _FoldersTabState extends ConsumerState<FoldersTab> {
  FoldersTabLocation _at = const FoldersRoot();
  FoldersTabLocation? _directEntry;
  String? _lastTopBarSignature;

  @override
  void initState() {
    super.initState();
    final initial = ref.read(foldersTabInitialLocationProvider);
    if (initial != null) {
      _at = initial;
      _directEntry = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(foldersTabInitialLocationProvider.notifier).set(null);
      });
    }
  }

  void _go(FoldersTabLocation to) => setState(() {
        if (to is FoldersRoot) _directEntry = null;
        _at = to;
      });

  void _openFolder(FolderId? id) => _go(id == null ? const FoldersRoot() : FoldersInFolder(id));

  bool _isSameLocation(FoldersTabLocation a, FoldersTabLocation? b) => switch ((a, b)) {
        (FoldersRoot(), FoldersRoot()) => true,
        (FoldersInFolder(id: final aId), FoldersInFolder(id: final bId)) => aId == bId,
        (FoldersRecentlyDeleted(), FoldersRecentlyDeleted()) => true,
        _ => false,
      };

  void _backFrom(FoldersTabLocation current, {FolderId? parentId}) {
    if (_isSameLocation(current, _directEntry)) {
      Navigator.of(context).maybePop();
    } else if (parentId != null) {
      _openFolder(parentId);
    } else {
      _go(const FoldersRoot());
    }
  }

  void _syncTopBar(ValueNotifier<HomeDestinationTopBarData?>? scope, String signature, HomeDestinationTopBarData data) {
    if (scope == null || _lastTopBarSignature == signature) return;
    _lastTopBarSignature = signature;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _lastTopBarSignature != signature) return;
      scope.value = data;
    });
  }

  DovoFolderActions get _actions => DovoFolderActions(context, ref);

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    final hasRoots = ref.watch(libraryControllerProvider.select((s) => s.roots.isNotEmpty));
    final topBarScope = HomeDestinationTopBarScope.maybeOf(context);
    final hostedInScreen = topBarScope != null;
    var at = _at;
    // A folder that went to Recently deleted (here or elsewhere) drops back to the root.
    if (at is FoldersInFolder && (store == null || ref.watch(libraryFolderPathProvider(at.id)).isEmpty)) {
      at = const FoldersRoot();
    }
    if (at is FoldersRecentlyDeleted && store == null) at = const FoldersRoot();
    return PopScope(
      canPop: !hostedInScreen || at is FoldersRoot || _isSameLocation(at, _directEntry),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (at is FoldersInFolder) {
          final path = ref.read(libraryFolderPathProvider(at.id));
          _openFolder(path.isEmpty ? null : path.last.parentId);
        } else {
          _go(const FoldersRoot());
        }
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final insets = dovoLibraryInsets(constraints.maxWidth);
          final padding = insets.copyWith(top: homeTabTopInset, bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl);
          final contentWidth = constraints.maxWidth - padding.horizontal;
          // Build inside LayoutBuilder so grid cells get the actual laid-out width on frame 1.
          final slivers = switch (at) {
            FoldersRoot() => _root(store, contentWidth: contentWidth, hostedInScreen: hostedInScreen, hasRoots: hasRoots, topBarScope: topBarScope),
            FoldersInFolder(:final id) => _folder(
                store!,
                id,
                contentWidth: contentWidth,
                hostedInScreen: hostedInScreen,
                topBarScope: topBarScope,
              ),
            FoldersRecentlyDeleted() => _trash(store!, hostedInScreen: hostedInScreen, topBarScope: topBarScope),
          };
          return CustomScrollView(
            key: PageStorageKey('folders-tab-${switch (at) {
              FoldersRoot() => 'root',
              FoldersInFolder(:final id) => id.value,
              FoldersRecentlyDeleted() => 'trash',
            }}'),
            slivers: [for (final s in slivers) SliverPadding(padding: padding.copyWith(top: 0, bottom: 0), sliver: s)]
              // The frame's header overlays the page's top.
              ..insert(0, DovoFrameTopInsetSliver(extra: padding.top))
              ..add(SliverToBoxAdapter(child: SizedBox(height: padding.bottom))),
          );
        },
      ),
    );
  }

  // ---- Root: both groups ----

  List<Widget> _root(
    LibraryStore? store, {
    required double contentWidth,
    required bool hostedInScreen,
    required bool hasRoots,
    ValueNotifier<HomeDestinationTopBarData?>? topBarScope,
  }) {
    final linkedVisible = canPickFolders || hasRoots;
    final canCreateInTopBar = store != null && !store.readOnly && !linkedVisible;
    final rootEntries = store == null ? LibraryEntryPages.empty() : ref.watch(libraryRootEntriesProvider);
    final writable = store != null && !store.readOnly;
    final entryActions = LibraryEntryActions(
      onOpen: widget.onOpenEntry,
      onRename: writable ? _actions.renameEntry : null,
      onMove: writable ? _actions.moveEntry : null,
      onDelete: writable ? _actions.deleteEntry : null,
      onMore: widget.onMoreEntry,
    );
    _syncTopBar(
      topBarScope,
      'root|$linkedVisible|$canCreateInTopBar',
      HomeDestinationTopBarData(
        title: 'Folders',
        subtitle: linkedVisible ? 'Your folders and linked folders' : 'Your folders',
        actions: canCreateInTopBar
            ? [
                DovoIconButton(
                  key: const ValueKey('folders-new-root'),
                  icon: DovoIcons.folderAdd,
                  variant: DovoIconButtonVariant.tonal,
                  size: 44,
                  tooltip: 'New folder',
                  onPressed: () => _actions.createFolder(null),
                ),
              ]
            : const [],
      ),
    );
    return [
      if (store != null) ...[
        if (!hostedInScreen || linkedVisible)
          SliverToBoxAdapter(
            child: DovoLibrarySectionHeader(
              'Dovo folders',
              prominent: true,
              topSpacing: 0,
              action: store.readOnly
                  ? null
                  : DovoButton.text(
                      key: const ValueKey('folders-new-root'),
                      label: 'New folder',
                      size: DovoButtonSize.sm,
                      onPressed: () => _actions.createFolder(null),
                    ),
            ),
          ),
        SliverToBoxAdapter(child: _dovoRootGroup()),
        if (rootEntries.length > 0) ...[
          const SliverToBoxAdapter(child: DovoLibrarySectionHeader('Unfiled')),
          homeSliverCardGrid(
            key: const ValueKey('folders-root-entries-grid'),
            columns: homeAdaptiveColumns(contentWidth),
            width: contentWidth,
            extent: homeMediaCardExtent,
            itemCount: rootEntries.length,
            itemBuilder: (context, i) {
              final entry = rootEntries.at(i);
              if (entry == null) return const SizedBox.shrink();
              return LibraryEntryCard(entry: entry, actions: entryActions);
            },
          ),
        ],
      ],
      if (linkedVisible) SliverToBoxAdapter(child: LinkedFoldersGroup(onOpenFolder: widget.onOpenFolder, onOpenPlayer: widget.onOpenPlayer)),
    ];
  }

  Widget _dovoRootGroup() {
    final folders = ref.watch(libraryChildFoldersProvider(null));
    final trash = ref.watch(recentlyDeletedProvider);
    final usage = ref.watch(libraryStorageUsageProvider) ?? LibraryStorageUsage.empty;
    return DovoLibraryCardGrid(
      children: [
        for (final folder in folders) _folderRow(folder),
        RecentlyDeletedEntryRow(itemCount: trash.length, usage: usage, onOpen: () => _go(const FoldersRecentlyDeleted())),
      ],
    );
  }

  Widget _folderRow(LibraryFolder folder) => DovoFolderRow(
        folder: folder,
        onOpen: () => _openFolder(folder.id),
        onRename: () => _actions.renameFolder(folder),
        onMove: () => _actions.moveFolder(folder),
        onDelete: () => _actions.deleteFolder(folder),
      );

  // ---- Inside a Dovo folder ----

  List<Widget> _folder(
    LibraryStore store,
    FolderId id, {
    required double contentWidth,
    required bool hostedInScreen,
    ValueNotifier<HomeDestinationTopBarData?>? topBarScope,
  }) {
    final path = ref.watch(libraryFolderPathProvider(id));
    final folder = path.last;
    final subfolders = ref.watch(libraryChildFoldersProvider(id));
    final entries = ref.watch(libraryFolderEntriesProvider(id));
    final writable = !store.readOnly;
    final entryActions = LibraryEntryActions(
      onOpen: widget.onOpenEntry,
      onRename: writable ? _actions.renameEntry : null,
      onMove: writable ? _actions.moveEntry : null,
      onDelete: writable ? _actions.deleteEntry : null,
      onMore: widget.onMoreEntry,
    );
    final summary = [
      if (subfolders.isNotEmpty) formatCount(subfolders.length, 'folder'),
      formatCount(entries.length, 'file'),
    ].join(' · ');
    final location = FoldersInFolder(id);
    final isDirect = _isSameLocation(location, _directEntry);
    _syncTopBar(
      topBarScope,
      'folder|${id.value}|${folder.name}|$summary|$writable|$isDirect|${folder.parentId?.value}',
      HomeDestinationTopBarData(
        title: folder.name,
        subtitle: summary,
        backKey: const ValueKey('folders-up'),
        onBack: () => _backFrom(location, parentId: folder.parentId),
        actions: writable
            ? [
                DovoIconButton(
                  key: const ValueKey('folders-new-here'),
                  icon: DovoIcons.folderAdd,
                  variant: DovoIconButtonVariant.tonal,
                  size: 44,
                  tooltip: 'New folder',
                  onPressed: () => _actions.createFolder(id),
                ),
              ]
            : const [],
      ),
    );
    return [
      if (!hostedInScreen || path.length > 1)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(bottom: hostedInScreen ? DovoSpacing.md : 0),
            child: FolderBreadcrumbs(path: path, onSelect: _openFolder),
          ),
        ),
      if (!hostedInScreen) ...[
        SliverToBoxAdapter(
          child: Row(
            children: [
              DovoIconButton(
                key: const ValueKey('folders-up'),
                icon: DovoIcons.back,
                variant: DovoIconButtonVariant.plain,
                size: 44,
                tooltip: 'Back',
                onPressed: () => _openFolder(folder.parentId),
              ),
              const SizedBox(width: DovoSpacing.xs),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(folder.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.title),
                ),
              ),
              if (writable)
                DovoIconButton(
                  key: const ValueKey('folders-new-here'),
                  icon: DovoIcons.folderAdd,
                  variant: DovoIconButtonVariant.tonal,
                  size: 44,
                  tooltip: 'New folder',
                  onPressed: () => _actions.createFolder(id),
                ),
            ],
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, DovoSpacing.xs, 0, DovoSpacing.md),
            child: Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
          ),
        ),
      ],
      if (subfolders.isEmpty && entries.isEmpty)
        const SliverToBoxAdapter(
          child: DovoInlineEmpty(
            icon: DovoIcons.folder,
            title: 'This folder is empty',
            message: 'Import files or move them here. Folders can hold photos, videos and documents.',
          ),
        ),
      if (subfolders.isNotEmpty)
        SliverToBoxAdapter(
          child: DovoLibraryCardGrid(
            children: [
              for (final sub in subfolders)
                DovoFolderRow(
                  folder: sub,
                  onOpen: () => _openFolder(sub.id),
                  onRename: writable ? () => _actions.renameFolder(sub) : null,
                  onMove: writable ? () => _actions.moveFolder(sub) : null,
                  onDelete: writable ? () => _actions.deleteFolder(sub) : null,
                ),
            ],
          ),
        ),
      if (subfolders.isNotEmpty && entries.length > 0) const SliverToBoxAdapter(child: SizedBox(height: DovoSpacing.md)),
      // A folder's files in the same mixed grid as the All tab (DESIGN_SYSTEM §10.4).
      if (entries.length > 0)
        homeSliverCardGrid(
          key: const ValueKey('folders-entries-grid'),
          columns: homeAdaptiveColumns(contentWidth),
          width: contentWidth,
          extent: homeMediaCardExtent,
          itemCount: entries.length,
          itemBuilder: (context, i) {
            final entry = entries.at(i);
            if (entry == null) return const SizedBox.shrink();
            return LibraryEntryCard(entry: entry, actions: entryActions);
          },
        ),
    ];
  }

  // ---- Recently deleted ----

  List<Widget> _trash(
    LibraryStore store, {
    required bool hostedInScreen,
    ValueNotifier<HomeDestinationTopBarData?>? topBarScope,
  }) {
    final items = ref.watch(recentlyDeletedProvider);
    final usage = ref.watch(libraryStorageUsageProvider) ?? LibraryStorageUsage.empty;
    final now = store.now();
    final writable = !store.readOnly;
    final summary = items.isEmpty
        ? 'Nothing here'
        : '${formatCount(items.length, 'item')} · ${formatFileSize(usage.trashedBytes)} · kept for 30 days';
    const location = FoldersRecentlyDeleted();
    final isDirect = _isSameLocation(location, _directEntry);
    _syncTopBar(
      topBarScope,
      'trash|${items.length}|$summary|$writable|$isDirect',
      HomeDestinationTopBarData(
        title: 'Recently deleted',
        subtitle: summary,
        backKey: const ValueKey('folders-up'),
        onBack: () => _backFrom(location),
        actions: writable && items.isNotEmpty
            ? [
                DovoButton.ghost(
                  key: const ValueKey('recently-deleted-empty-now'),
                  label: 'Empty now',
                  size: DovoButtonSize.sm,
                  onPressed: _actions.emptyNow,
                ),
              ]
            : const [],
      ),
    );
    return [
      if (!hostedInScreen) ...[
        SliverToBoxAdapter(
          child: Row(
            children: [
              DovoIconButton(
                key: const ValueKey('folders-up'),
                icon: DovoIcons.back,
                variant: DovoIconButtonVariant.plain,
                size: 44,
                tooltip: 'Back',
                onPressed: () => _go(const FoldersRoot()),
              ),
              const SizedBox(width: DovoSpacing.xs),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text('Recently deleted', maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.title),
                ),
              ),
              if (writable && items.isNotEmpty)
                DovoButton.ghost(
                  key: const ValueKey('recently-deleted-empty-now'),
                  label: 'Empty now',
                  size: DovoButtonSize.sm,
                  onPressed: _actions.emptyNow,
                ),
            ],
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, DovoSpacing.xs, 0, DovoSpacing.md),
            child: Text(summary, maxLines: 2, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
          ),
        ),
      ],
      if (items.isEmpty)
        const SliverToBoxAdapter(
          child: DovoInlineEmpty(
            icon: DovoIcons.delete,
            title: 'Recently deleted is empty',
            message: 'Deleted files and folders stay here for 30 days, then are removed for good.',
          ),
        )
      else
        SliverToBoxAdapter(
          child: DovoLibraryCardGrid(
            children: [
              for (final item in items)
                TrashedItemRow(item: item, now: now, onRestore: writable ? () => _actions.restore(item) : () {}),
            ],
          ),
        ),
    ];
  }
}
