// OWNER: HOM-19
//
// Organise UI (HOM plan §8.1, D-98f / V2-119; ARCH §1.4): the favourite star, the Favourites filter
// toggle, the Favourites row of the Overview (HOM-05 hosts it in its slot), the Recents section
// with its one Clear button, and the sort button (mode and direction, remembered per folder or
// list). Kit components only, Figtree through the kit theme, dark surfaces, ≥ 44 px targets,
// semantics labels on every control, no overflow at 280–1280 px and text scale 0.85–1.35
// (test/v12/organise/). Without a store the row and the section render
// nothing.

import 'dart:async';

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart' show LibraryEntryLeading;
import '../home/home_callbacks.dart' show HomeCallbacksScope;
import '../home/home_projects.dart' show homeProjectsProvider;
import '../library_providers.dart' show libraryControllerProvider;
import '../library_widgets.dart' show DovoLibrarySectionHeader;
import 'organise_providers.dart';

/// The icon of a file kind (folders draw the kit's folder glyph).
IconData organiseKindIcon(FileKind kind) => switch (kind) {
      FileKind.video => DovoIcons.video,
      FileKind.photo => DovoIcons.photo,
      FileKind.document => DovoIcons.document,
      FileKind.audio => DovoIcons.audio,
      FileKind.other => DovoIcons.file,
    };

/// The singular label of a file kind.
String organiseKindLabel(FileKind kind) => switch (kind) {
      FileKind.video => 'Video',
      FileKind.photo => 'Photo',
      FileKind.document => 'Document',
      FileKind.audio => 'Audio',
      FileKind.other => 'File',
    };

/// The star on a Dovo file or folder: toggles its favourite. Disabled without a store.
class FavouriteToggleButton extends ConsumerWidget {
  /// The star of [id]; [name] goes into the semantics label.
  const FavouriteToggleButton({super.key, required this.id, required this.name, this.size = 40});

  /// The item.
  final ItemId id;

  /// Its name.
  final String name;

  /// The visual circle diameter (the hit area is at least 44).
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final organiser = ref.watch(libraryOrganiserProvider);
    final starred = ref.watch(isFavouriteProvider(id));
    return DovoIconButton(
      key: ValueKey('favourite-toggle-${id.value}'),
      icon: starred ? DovoIcons.favouriteFilled : DovoIcons.favourite,
      color: starred ? DovoColors.warning : null,
      selected: starred,
      size: size,
      tooltip: starred ? 'Remove from favourites' : 'Add to favourites',
      semanticLabel: starred ? 'Remove $name from favourites' : 'Add $name to favourites',
      onPressed: organiser == null ? null : () => organiser.setFavourite(id, !starred),
    );
  }
}

/// The Favourites filter toggle of the Home tabs.
class FavouritesFilterToggle extends StatelessWidget {
  /// A toggle showing [selected]; [onChanged] gets the new state.
  const FavouritesFilterToggle({super.key, required this.selected, required this.onChanged});

  /// The label.
  static const String label = 'Favourites';

  /// On.
  final bool selected;

  /// Called with the new state.
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => Semantics(
        label: selected ? 'Favourites filter, on' : 'Favourites filter, off',
        excludeSemantics: true,
        button: true,
        toggled: selected,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
          child: Center(
            widthFactor: 1,
            child: DovoChoiceChip(
              key: const ValueKey('favourites-filter'),
              label: label,
              icon: DovoIcons.favouriteFilled,
              selected: selected,
              onTap: () => onChanged(!selected),
            ),
          ),
        ),
      );
}

/// The Favourites row of the Overview: starred folders then files, scrolling sideways. Renders
/// nothing when there are none (or no store).
class FavouritesRow extends ConsumerWidget {
  /// A row; [onOpen] opens a folder or a file.
  const FavouritesRow({super.key, required this.onOpen});

  /// The header.
  static const String title = 'Favourites';

  /// Opens the tapped item.
  final ValueChanged<FavouriteItem> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(favouritesProvider);
    if (items.isEmpty) return const SizedBox.shrink();
    final scale = MediaQuery.textScalerOf(context).scale(1);
    // Icon 48 + gaps 8 + two caption lines, grown with the text.
    final height = 48 + 8 + 2 * 16 * scale + 16;
    return Column(
      key: const ValueKey('favourites-row'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoSectionHeader(title, subtitle: '${items.length}'),
        SizedBox(
          height: height,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: DovoSpacing.sm),
            itemBuilder: (context, i) => _FavouriteTile(item: items[i], onTap: () => onOpen(items[i])),
          ),
        ),
      ],
    );
  }
}

class _FavouriteTile extends StatelessWidget {
  const _FavouriteTile({required this.item, required this.onTap});

  final FavouriteItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, kindLabel) = switch (item) {
      FavouriteFolder() => (null, 'Folder'),
      FavouriteEntry(:final entry) => (organiseKindIcon(entry.kind), organiseKindLabel(entry.kind)),
    };
    return DovoPressable(
      key: ValueKey('favourite-${item.id.value}'),
      onTap: onTap,
      semanticLabel: '$kindLabel ${item.name}, favourite',
      borderRadius: DovoRadius.mdAll,
      child: ExcludeSemantics(
        child: SizedBox(
          width: 104,
          child: Padding(
            padding: const EdgeInsets.all(DovoSpacing.xs),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon == null ? const DovoIconTile(DovoIcons.folder, size: 48) : DovoIconTile(icon, size: 48),
                const SizedBox(height: DovoSpacing.sm),
                Text(
                  item.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: DovoTextStyles.caption.copyWith(color: DovoColors.textPrimary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The Recents section (owner 2026-11-27): the files opened in any viewer (videos too), the editor
/// projects and the video playlists opened, newest first, each with a remove button, and one Clear
/// button. Projects and video playlists that no longer exist are left out. Renders nothing when empty
/// (or no store).
class RecentFilesSection extends ConsumerWidget {
  /// A section showing at most [maxRows] rows; [onOpen] opens a file, [onOpenVideoPlaylist] a video playlist
  /// (projects open through the Home's callbacks).
  const RecentFilesSection({super.key, required this.onOpen, this.onOpenVideoPlaylist, this.maxRows = recentsCap});

  /// The header.
  static const String title = 'Recents';

  /// Opens the tapped file.
  final ValueChanged<FileEntry> onOpen;

  /// Opens the tapped video playlist; video playlists are left out without it.
  final ValueChanged<String>? onOpenVideoPlaylist;

  /// The most rows shown.
  final int maxRows;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final organiser = ref.watch(libraryOrganiserProvider);
    final openProject = HomeCallbacksScope.of(context).onOpenProject;
    final openVideoPlaylist = onOpenVideoPlaylist;
    final projects = {for (final p in ref.watch(homeProjectsProvider)) p.id: p};
    final videoPlaylists = {for (final p in ref.watch(libraryControllerProvider.select((s) => s.videoPlaylists))) p.name: p};
    final rows = <(DateTime, Widget)>[
      for (final open in ref.watch(recentFileOpensProvider))
        (
          open.openedAt,
          DovoListTile(
            key: ValueKey('recent-${open.entry.id.value}'),
            title: open.entry.displayName,
            subtitle: organiseKindLabel(open.entry.kind),
            // Its thumbnail for photos, videos and PDFs, like every other library row.
            leading: LibraryEntryLeading(entry: open.entry),
            borderRadius: BorderRadius.zero,
            semanticLabel: '${organiseKindLabel(open.entry.kind)} ${open.entry.displayName}, opened recently',
            trailing: _RemoveButton(
              key: ValueKey('recent-remove-${open.entry.id.value}'),
              name: open.entry.displayName,
              onPressed: organiser == null ? null : () => unawaited(organiser.removeRecent(open.entry.id)),
            ),
            onTap: () => onOpen(open.entry),
          ),
        ),
      for (final item in ref.watch(recentItemsProvider))
        switch (item.kind) {
          RecentItemKind.project when openProject != null && projects.containsKey(item.ref) => (
              item.openedAt,
              DovoListTile(
                key: ValueKey('recent-project-${item.ref}'),
                title: projects[item.ref]!.name,
                subtitle: 'Project',
                leading: const DovoIconTile(DovoIcons.project),
                borderRadius: BorderRadius.zero,
                semanticLabel: 'Project ${projects[item.ref]!.name}, opened recently',
                trailing: _RemoveButton(
                  key: ValueKey('recent-remove-project-${item.ref}'),
                  name: projects[item.ref]!.name,
                  onPressed: organiser == null ? null : () => unawaited(organiser.removeRecentItem(item.kind, item.ref)),
                ),
                onTap: () => openProject(item.ref),
              ),
            ),
          RecentItemKind.videoPlaylist when openVideoPlaylist != null && videoPlaylists.containsKey(item.ref) => (
              item.openedAt,
              DovoListTile(
                key: ValueKey('recent-video-playlist-${item.ref}'),
                title: item.ref,
                subtitle: 'Video Playlist',
                leading: const DovoIconTile(DovoIcons.videoPlaylist),
                borderRadius: BorderRadius.zero,
                semanticLabel: 'Video Playlist ${item.ref}, opened recently',
                trailing: _RemoveButton(
                  key: ValueKey('recent-remove-video-playlist-${item.ref}'),
                  name: item.ref,
                  onPressed: organiser == null ? null : () => unawaited(organiser.removeRecentItem(item.kind, item.ref)),
                ),
                onTap: () => openVideoPlaylist(item.ref),
              ),
            ),
          _ => (DateTime.fromMillisecondsSinceEpoch(0), const SizedBox.shrink()),
        },
    ]
      ..removeWhere((r) => r.$2 is SizedBox)
      ..sort((a, b) => b.$1.compareTo(a.$1));
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(
      key: const ValueKey('recents-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          title,
          prominent: true,
          // The same text action as every other section header's (Continue watching's Clear, See all).
          action: DovoButton.text(
            key: const ValueKey('recents-clear'),
            label: 'Clear',
            size: DovoButtonSize.sm,
            semanticLabel: 'Clear recents',
            onPressed: organiser == null ? null : organiser.clearRecents,
          ),
        ),
        // One grouped card with separators, like the Home's other lists (owner 2026-11-23).
        DovoGroupedList(
          key: const ValueKey('recents-list'),
          children: [for (final r in rows.take(maxRows)) r.$2],
        ),
      ],
    );
  }
}

/// A Recents row's remove button: takes it off Recents (the file, project or video playlist stays).
class _RemoveButton extends StatelessWidget {
  const _RemoveButton({super.key, required this.name, required this.onPressed});

  final String name;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => DovoIconButton(
        icon: DovoIcons.close,
        iconSize: 18,
        variant: DovoIconButtonVariant.toolbar,
        tooltip: 'Remove from Recents',
        semanticLabel: 'Remove $name from Recents',
        onPressed: onPressed,
      );
}

/// The sort button of a list: a menu of modes and the direction, remembered for [scope].
class LibrarySortButton extends ConsumerWidget {
  /// The sort button of [scope]. [modes] limits the menu (folders and linked lists may drop
  /// [LibrarySortMode.size] when sizes are unknown).
  const LibrarySortButton({super.key, required this.scope, this.modes = LibrarySortMode.values});

  /// The list.
  final SortScope scope;

  /// The modes offered.
  final List<LibrarySortMode> modes;

  static String directionLabel(LibrarySortMode mode, {required bool descending}) => switch (mode) {
        LibrarySortMode.name || LibrarySortMode.type => descending ? 'Z to A' : 'A to Z',
        LibrarySortMode.dateAdded || LibrarySortMode.dateModified => descending ? 'Newest first' : 'Oldest first',
        LibrarySortMode.size => descending ? 'Largest first' : 'Smallest first',
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sort = ref.watch(librarySortProvider(scope));
    final memory = ref.read(librarySortMemoryProvider);
    return DovoMenuIconTrigger(
      key: const ValueKey('library-sort'),
      icon: DovoIcons.sort,
      tooltip: 'Sort',
      semanticLabel: 'Sort by ${sort.mode.label}, ${directionLabel(sort.mode, descending: sort.descending)}',
      menuWidth: 220,
      entries: [
        const DovoMenuHeader('Sort by'),
        for (final mode in modes)
          DovoMenuItem(
            label: mode.label,
            selected: mode == sort.mode,
            onTap: () => memory.remember(scope, sort.withMode(mode)),
          ),
        const DovoMenuDivider(),
        for (final descending in [false, true])
          DovoMenuItem(
            label: directionLabel(sort.mode, descending: descending),
            selected: descending == sort.descending,
            onTap: () => memory.remember(scope, LibrarySort(sort.mode, descending: descending)),
          ),
      ],
    );
  }
}
