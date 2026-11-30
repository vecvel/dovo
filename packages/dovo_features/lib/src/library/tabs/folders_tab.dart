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

import 'dart:async';

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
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
import '../selection/selection_bar.dart' show homeSelectionProvider, selectionCountLabel;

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
  /// Dovo file in its viewer, [onOpenPlayer] the player after a linked folder's Play all,
  /// [mediaOf] turns a Dovo entry into a multi-select item for the Home selection bar.
  const FoldersTab({
    super.key,
    required this.onOpenFolder,
    this.onOpenEntry,
    this.onOpenPlayer,
    this.onMoreEntry,
    this.mediaOf,
  });

  /// Opens the 1.1 folder browser (linked folders).
  final ValueChanged<String> onOpenFolder;

  /// Opens a Dovo file.
  final LibraryEntryOpen? onOpenEntry;

  /// Shows the player.
  final VoidCallback? onOpenPlayer;

  /// A Dovo file row's "More actions…" (the host's file menu, FIX-S3Q-1); null hides it.
  final ValueChanged<FileEntry>? onMoreEntry;

  /// Turns a Dovo entry into a selection item (enables file multi-select inside folders).
  final MediaItem? Function(FileEntry entry)? mediaOf;

  @override
  ConsumerState<FoldersTab> createState() => _FoldersTabState();
}

class _FoldersTabState extends ConsumerState<FoldersTab> {
  FoldersTabLocation _at = const FoldersRoot();
  FoldersTabLocation? _directEntry;
  String? _lastTopBarSignature;
  String? _lastBottomBarSignature;
  ValueNotifier<WidgetBuilder?>? _bottomBarScope;
  bool _selecting = false;
  final List<FolderId> _selectedFolders = [];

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

  @override
  void dispose() {
    final scope = _bottomBarScope;
    if (scope != null && scope.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => scope.value = null);
    }
    super.dispose();
  }

  void _go(FoldersTabLocation to) => setState(() {
        if (to is FoldersRoot) _directEntry = null;
        _at = to;
        _selecting = false;
        _selectedFolders.clear();
      });

  void _openFolder(FolderId? id) => _go(id == null ? const FoldersRoot() : FoldersInFolder(id));

  void _enterSelection() {
    if (_selecting) return;
    setState(() => _selecting = true);
  }

  void _startFolderSelection(FolderId id) {
    setState(() {
      _selecting = true;
      if (!_selectedFolders.contains(id)) _selectedFolders.add(id);
    });
  }

  void _toggleFolder(FolderId id) {
    setState(() {
      if (!_selectedFolders.remove(id)) _selectedFolders.add(id);
    });
  }

  void _exitSelection() {
    ref.read(homeSelectionProvider.notifier).clear();
    if (!_selecting && _selectedFolders.isEmpty) return;
    setState(() {
      _selecting = false;
      _selectedFolders.clear();
    });
  }

  List<MediaItem> _entryItemsOf(LibraryEntryPages entries) {
    final mediaOf = widget.mediaOf;
    if (mediaOf == null || entries.isEmpty) return const [];
    final out = <MediaItem>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries.at(i);
      if (e == null) continue;
      final item = mediaOf(e);
      if (item != null) out.add(item);
    }
    return out;
  }

  bool _allSelected(List<LibraryFolder> selectableFolders, LibraryEntryPages entries) {
    final homeSelection = ref.read(homeSelectionProvider);
    final items = _entryItemsOf(entries);
    if (selectableFolders.isEmpty && items.isEmpty) return false;
    final allFolders = selectableFolders.every((f) => _selectedFolders.contains(f.id));
    final allFiles = items.isEmpty || homeSelection.containsAll(items);
    return allFolders && allFiles;
  }

  void _toggleSelectAll(List<LibraryFolder> selectableFolders, LibraryEntryPages entries) {
    final items = _entryItemsOf(entries);
    if (selectableFolders.isEmpty && items.isEmpty) return;
    final controller = ref.read(homeSelectionProvider.notifier);
    if (_allSelected(selectableFolders, entries)) {
      if (items.isNotEmpty) controller.removeIds({for (final i in items) i.id});
      setState(() {
        _selecting = true;
        _selectedFolders.clear();
      });
    } else {
      if (items.isNotEmpty) {
        final next = ref.read(homeSelectionProvider).addingAll(items);
        controller.replace(next);
      }
      setState(() {
        _selecting = true;
        _selectedFolders
          ..clear()
          ..addAll(selectableFolders.map((f) => f.id));
      });
    }
  }

  Future<void> _moveSelected(List<LibraryFolder> liveFolders) async {
    final byId = {for (final f in liveFolders) f.id: f};
    final folders = [for (final id in _selectedFolders) if (byId[id] case final f?) f];
    final entries = [for (final item in ref.read(homeSelectionProvider).items) if (item.id.asEntry case final eid?) eid];
    final moved = await _actions.moveMultiple(folders: folders, entries: entries);
    if (mounted && moved) _exitSelection();
  }

  Future<void> _deleteSelected(List<LibraryFolder> liveFolders) async {
    final byId = {for (final f in liveFolders) f.id: f};
    final folders = [for (final id in _selectedFolders) if (byId[id] case final f?) f];
    final entries = [for (final item in ref.read(homeSelectionProvider).items) if (item.id.asEntry case final eid?) eid];
    final deleted = await _actions.deleteMultiple(folders: folders, entries: entries);
    if (mounted && deleted) _exitSelection();
  }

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

  void _syncBottomBar(ValueNotifier<WidgetBuilder?>? scope, String signature, WidgetBuilder? builder) {
    _bottomBarScope = scope;
    if (scope == null || _lastBottomBarSignature == signature) return;
    _lastBottomBarSignature = signature;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _lastBottomBarSignature != signature) return;
      scope.value = builder;
    });
  }

  DovoFolderActions get _actions => DovoFolderActions(context, ref);

  @override
  Widget build(BuildContext context) {
    final store = ref.watch(libraryStoreProvider);
    final hasRoots = ref.watch(libraryControllerProvider.select((s) => s.roots.isNotEmpty));
    final homeSelection = ref.watch(homeSelectionProvider);
    final topBarScope = HomeDestinationTopBarScope.maybeOf(context);
    final bottomBarScope = HomeDestinationBottomBarScope.maybeOf(context);
    final hostedInScreen = topBarScope != null;
    var at = _at;
    // A folder that went to Recently deleted (here or elsewhere) drops back to the root.
    if (at is FoldersInFolder && (store == null || ref.watch(libraryFolderPathProvider(at.id)).isEmpty)) {
      at = const FoldersRoot();
    }
    if (at is FoldersRecentlyDeleted && store == null) at = const FoldersRoot();

    final liveFolders = switch (at) {
      FoldersRoot() when store != null => ref.watch(libraryChildFoldersProvider(null)),
      FoldersInFolder(:final id) when store != null => ref.watch(libraryChildFoldersProvider(id)),
      _ => const <LibraryFolder>[],
    };
    final selectableFolders = [for (final f in liveFolders) if (!f.isSystem) f];
    final selectableFolderIds = {for (final f in selectableFolders) f.id};
    _selectedFolders.removeWhere((id) => !selectableFolderIds.contains(id));

    final activeEntries = switch (at) {
      FoldersRoot() when store != null => ref.watch(libraryRootEntriesProvider),
      FoldersInFolder(:final id) when store != null => ref.watch(libraryFolderEntriesProvider(id)),
      _ => LibraryEntryPages.empty(),
    };
    if (at is FoldersRecentlyDeleted) {
      _selecting = false;
      _selectedFolders.clear();
    }

    final writable = store != null && !store.readOnly;
    final selectionActive = at is! FoldersRecentlyDeleted &&
        (_selecting || _selectedFolders.isNotEmpty || (widget.mediaOf != null && homeSelection.isActive));
    final totalSelected = _selectedFolders.length + homeSelection.length;
    final useFolderBar = selectionActive && (_selectedFolders.isNotEmpty || homeSelection.isEmpty);
    final folderBar = useFolderBar
        ? _FoldersSelectionBar(
            selectedCount: totalSelected,
            writable: writable,
            onClear: _exitSelection,
            onMove: () => unawaited(_moveSelected(selectableFolders)),
            onDelete: () => unawaited(_deleteSelected(selectableFolders)),
          )
        : null;
    _syncBottomBar(
      bottomBarScope,
      useFolderBar ? 'folder-bar|$totalSelected|$writable' : 'default',
      folderBar == null ? null : (_) => folderBar,
    );

    final showStandaloneBar = bottomBarScope == null && folderBar != null;
    return PopScope(
      canPop: !selectionActive && (!hostedInScreen || at is FoldersRoot || _isSameLocation(at, _directEntry)),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (selectionActive) {
          _exitSelection();
          return;
        }
        if (at is FoldersInFolder) {
          final path = ref.read(libraryFolderPathProvider(at.id));
          _openFolder(path.isEmpty ? null : path.last.parentId);
        } else {
          _go(const FoldersRoot());
        }
      },
      child: CallbackShortcuts(
        bindings: {
          if (selectionActive) const SingleActivator(LogicalKeyboardKey.escape): _exitSelection,
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final insets = dovoLibraryInsets(constraints.maxWidth);
                  final extraBottom = showStandaloneBar ? 120.0 : 0.0;
                  final padding = insets.copyWith(
                    top: homeTabTopInset,
                    bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl + extraBottom,
                  );
                  final contentWidth = constraints.maxWidth - padding.horizontal;
                  // Build inside LayoutBuilder so grid cells get the actual laid-out width on frame 1.
                  final slivers = switch (at) {
                    FoldersRoot() => _root(
                        store,
                        folders: liveFolders,
                        selectableFolders: selectableFolders,
                        rootEntries: activeEntries,
                        contentWidth: contentWidth,
                        hostedInScreen: hostedInScreen,
                        hasRoots: hasRoots,
                        selectionActive: selectionActive,
                        totalSelected: totalSelected,
                        fileSelectionCount: homeSelection.length,
                        topBarScope: topBarScope,
                      ),
                    FoldersInFolder(:final id) => _folder(
                        store!,
                        id,
                        subfolders: liveFolders,
                        selectableFolders: selectableFolders,
                        entries: activeEntries,
                        contentWidth: contentWidth,
                        hostedInScreen: hostedInScreen,
                        selectionActive: selectionActive,
                        totalSelected: totalSelected,
                        fileSelectionCount: homeSelection.length,
                        topBarScope: topBarScope,
                      ),
                    FoldersRecentlyDeleted() => _trash(store!, hostedInScreen: hostedInScreen, topBarScope: topBarScope),
                  };
                  final scroll = CustomScrollView(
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
                  return LibraryEntrySelectionRegion(
                    entries: activeEntries,
                    mediaOf: widget.mediaOf,
                    child: scroll,
                  );
                },
              ),
            ),
            if (showStandaloneBar)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: folderBar,
              ),
          ],
        ),
      ),
    );
  }

  // ---- Root: both groups ----

  List<Widget> _root(
    LibraryStore? store, {
    required List<LibraryFolder> folders,
    required List<LibraryFolder> selectableFolders,
    required LibraryEntryPages rootEntries,
    required double contentWidth,
    required bool hostedInScreen,
    required bool hasRoots,
    required bool selectionActive,
    required int totalSelected,
    required int fileSelectionCount,
    ValueNotifier<HomeDestinationTopBarData?>? topBarScope,
  }) {
    final linkedVisible = canPickFolders || hasRoots;
    final writable = store != null && !store.readOnly;
    final canCreateInTopBar = writable && !linkedVisible;
    final hasSelectable = selectableFolders.isNotEmpty || (widget.mediaOf != null && rootEntries.length > 0);
    final allSelected = selectionActive && _allSelected(selectableFolders, rootEntries);
    final entryActions = LibraryEntryActions(
      onOpen: widget.onOpenEntry,
      onRename: writable ? _actions.renameEntry : null,
      onMove: writable ? _actions.moveEntry : null,
      onDelete: writable ? _actions.deleteEntry : null,
      onMore: widget.onMoreEntry,
      mediaOf: widget.mediaOf,
    );
    _syncTopBar(
      topBarScope,
      'root|$linkedVisible|$canCreateInTopBar|$hasSelectable|$selectionActive|$totalSelected|$allSelected',
      HomeDestinationTopBarData(
        title: 'Folders',
        subtitle: selectionActive
            ? (totalSelected == 0 ? 'Select items' : selectionCountLabel(totalSelected))
            : (linkedVisible ? 'Your folders and linked folders' : 'Your folders'),
        onBack: selectionActive ? _exitSelection : null,
        actions: selectionActive
            ? [
                if (hasSelectable)
                  DovoButton.text(
                    key: const ValueKey('folders-select-all'),
                    label: allSelected ? 'Deselect all' : 'Select all',
                    size: DovoButtonSize.sm,
                    onPressed: () => _toggleSelectAll(selectableFolders, rootEntries),
                  ),
                DovoButton.text(
                  key: const ValueKey('folders-select-done'),
                  label: 'Done',
                  size: DovoButtonSize.sm,
                  onPressed: _exitSelection,
                ),
              ]
            : [
                if (writable && hasSelectable)
                  DovoIconButton(
                    key: const ValueKey('folders-select'),
                    icon: DovoIcons.selectAll,
                    variant: DovoIconButtonVariant.tonal,
                    size: 44,
                    tooltip: 'Select',
                    onPressed: _enterSelection,
                  ),
                if (canCreateInTopBar)
                  DovoIconButton(
                    key: const ValueKey('folders-new-root'),
                    icon: DovoIcons.folderAdd,
                    variant: DovoIconButtonVariant.tonal,
                    size: 44,
                    tooltip: 'New folder',
                    onPressed: () => _actions.createFolder(null),
                  ),
              ],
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
              action: store.readOnly || selectionActive
                  ? null
                  : DovoButton.text(
                      key: const ValueKey('folders-new-root'),
                      label: 'New folder',
                      size: DovoButtonSize.sm,
                      onPressed: () => _actions.createFolder(null),
                    ),
            ),
          ),
        SliverToBoxAdapter(
          child: _dovoRootGroup(
            folders: folders,
            writable: writable,
            selectionActive: selectionActive,
            fileSelectionCount: fileSelectionCount,
          ),
        ),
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
              return libraryEntrySlot(
                i,
                LibraryEntryCard(entry: entry, actions: entryActions, selecting: selectionActive),
              );
            },
          ),
        ],
      ],
      if (linkedVisible) SliverToBoxAdapter(child: LinkedFoldersGroup(onOpenFolder: widget.onOpenFolder, onOpenPlayer: widget.onOpenPlayer)),
    ];
  }

  Widget _dovoRootGroup({
    required List<LibraryFolder> folders,
    required bool writable,
    required bool selectionActive,
    required int fileSelectionCount,
  }) {
    final trash = ref.watch(recentlyDeletedProvider);
    final usage = ref.watch(libraryStorageUsageProvider) ?? LibraryStorageUsage.empty;
    return DovoLibraryCardGrid(
      children: [
        for (final folder in folders)
          _folderRow(
            folder,
            writable: writable,
            selectionActive: selectionActive,
            fileSelectionCount: fileSelectionCount,
          ),
        RecentlyDeletedEntryRow(itemCount: trash.length, usage: usage, onOpen: () => _go(const FoldersRecentlyDeleted())),
      ],
    );
  }

  Widget _folderRow(
    LibraryFolder folder, {
    required bool writable,
    required bool selectionActive,
    required int fileSelectionCount,
  }) {
    final folderIdx = _selectedFolders.indexOf(folder.id);
    final order = folderIdx >= 0 ? fileSelectionCount + folderIdx + 1 : null;
    return DovoFolderRow(
      folder: folder,
      onOpen: () => _openFolder(folder.id),
      onRename: writable ? () => _actions.renameFolder(folder) : null,
      onMove: writable ? () => _actions.moveFolder(folder) : null,
      onDelete: writable ? () => _actions.deleteFolder(folder) : null,
      selecting: selectionActive,
      selectionOrder: order,
      onToggleSelect: writable && !folder.isSystem ? () => _toggleFolder(folder.id) : null,
      onLongPressSelect: writable && !folder.isSystem ? () => _startFolderSelection(folder.id) : null,
    );
  }

  // ---- Inside a Dovo folder ----

  List<Widget> _folder(
    LibraryStore store,
    FolderId id, {
    required List<LibraryFolder> subfolders,
    required List<LibraryFolder> selectableFolders,
    required LibraryEntryPages entries,
    required double contentWidth,
    required bool hostedInScreen,
    required bool selectionActive,
    required int totalSelected,
    required int fileSelectionCount,
    ValueNotifier<HomeDestinationTopBarData?>? topBarScope,
  }) {
    final path = ref.watch(libraryFolderPathProvider(id));
    final folder = path.last;
    final writable = !store.readOnly;
    final hasSelectable = selectableFolders.isNotEmpty || (widget.mediaOf != null && entries.length > 0);
    final allSelected = selectionActive && _allSelected(selectableFolders, entries);
    final entryActions = LibraryEntryActions(
      onOpen: widget.onOpenEntry,
      onRename: writable ? _actions.renameEntry : null,
      onMove: writable ? _actions.moveEntry : null,
      onDelete: writable ? _actions.deleteEntry : null,
      onMore: widget.onMoreEntry,
      mediaOf: widget.mediaOf,
    );
    final summary = [
      if (subfolders.isNotEmpty) formatCount(subfolders.length, 'folder'),
      formatCount(entries.length, 'file'),
    ].join(' · ');
    final location = FoldersInFolder(id);
    final isDirect = _isSameLocation(location, _directEntry);
    _syncTopBar(
      topBarScope,
      'folder|${id.value}|${folder.name}|$summary|$writable|$isDirect|${folder.parentId?.value}|$hasSelectable|$selectionActive|$totalSelected|$allSelected',
      HomeDestinationTopBarData(
        title: folder.name,
        subtitle: selectionActive
            ? (totalSelected == 0 ? 'Select items' : selectionCountLabel(totalSelected))
            : summary,
        backKey: const ValueKey('folders-up'),
        onBack: selectionActive ? _exitSelection : () => _backFrom(location, parentId: folder.parentId),
        actions: selectionActive
            ? [
                if (hasSelectable)
                  DovoButton.text(
                    key: const ValueKey('folders-select-all'),
                    label: allSelected ? 'Deselect all' : 'Select all',
                    size: DovoButtonSize.sm,
                    onPressed: () => _toggleSelectAll(selectableFolders, entries),
                  ),
                DovoButton.text(
                  key: const ValueKey('folders-select-done'),
                  label: 'Done',
                  size: DovoButtonSize.sm,
                  onPressed: _exitSelection,
                ),
              ]
            : [
                if (writable && hasSelectable)
                  DovoIconButton(
                    key: const ValueKey('folders-select'),
                    icon: DovoIcons.selectAll,
                    variant: DovoIconButtonVariant.tonal,
                    size: 44,
                    tooltip: 'Select',
                    onPressed: _enterSelection,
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
                onPressed: selectionActive ? _exitSelection : () => _openFolder(folder.parentId),
              ),
              const SizedBox(width: DovoSpacing.xs),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(folder.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.title),
                ),
              ),
              if (writable && !selectionActive)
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
            child: Text(
              selectionActive ? (totalSelected == 0 ? 'Select items' : selectionCountLabel(totalSelected)) : summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: DovoTextStyles.caption,
            ),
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
                _folderRow(
                  sub,
                  writable: writable,
                  selectionActive: selectionActive,
                  fileSelectionCount: fileSelectionCount,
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
            return libraryEntrySlot(
              i,
              LibraryEntryCard(entry: entry, actions: entryActions, selecting: selectionActive),
            );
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

class _FoldersSelectionBar extends StatelessWidget {
  const _FoldersSelectionBar({
    required this.selectedCount,
    required this.writable,
    required this.onClear,
    required this.onMove,
    required this.onDelete,
  });

  final int selectedCount;
  final bool writable;
  final VoidCallback onClear;
  final VoidCallback onMove;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final hasSelection = selectedCount > 0 && writable;
    return DovoBottomChrome(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: 'Folders selection',
        child: DovoKeyboardSkirt(
          color: DovoColors.surface,
          child: DecoratedBox(
            key: const ValueKey('folders-selection-bar'),
            decoration: const BoxDecoration(
              color: DovoColors.surface,
              border: Border(top: BorderSide(color: DovoColors.hairline, width: DovoBorders.width)),
            ),
            child: SafeArea(
              top: false,
              left: false,
              right: false,
              child: Padding(
                padding: EdgeInsets.only(
                  top: DovoSpacing.xs,
                  bottom: hasSelection ? DovoSpacing.md : DovoSpacing.sm,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                      child: Row(
                        children: [
                          DovoIconButton(
                            key: const ValueKey('folders-selection-clear'),
                            icon: DovoIcons.close,
                            semanticLabel: 'Cancel selection',
                            tooltip: 'Cancel selection',
                            onPressed: onClear,
                          ),
                          const SizedBox(width: DovoSpacing.xs),
                          Expanded(
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                selectedCount == 0 ? 'Tap items to select' : selectionCountLabel(selectedCount),
                                key: const ValueKey('folders-selection-count'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: DovoTextStyles.label.copyWith(
                                  color: DovoColors.foregroundOn(DovoColors.surface),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (hasSelection) ...[
                      const SizedBox(height: DovoSpacing.xs),
                      SingleChildScrollView(
                        key: const ValueKey('folders-selection-actions'),
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md),
                        child: Row(
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                              child: DovoButton.secondary(
                                key: const ValueKey('folders-selection-move'),
                                label: 'Move to…',
                                icon: DovoIcons.move,
                                onPressed: onMove,
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                              child: DovoButton.destructive(
                                key: const ValueKey('folders-selection-delete'),
                                label: 'Delete',
                                icon: DovoIcons.delete,
                                onPressed: onDelete,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
