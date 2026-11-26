// OWNER: HOM-19
//
// Organise UI (HOM plan §8.1, D-98f / V2-119; ARCH §1.4): the favourite star, the Favourites filter
// toggle, the Favourites row of the Overview (HOM-05 hosts it in its slot), the Recents section
// with its one Clear button, and the sort button (mode and direction, remembered per folder or
// list). Kit components only, Figtree through the kit theme, dark surfaces, ≥ 44 px targets,
// semantics labels on every control, no overflow at 280–1280 px and text scale 0.85–1.35
// (test/v12/organise/). Without a store (DOVO_FILES_HOME off) the row and the section render
// nothing.

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart' show LibraryEntryLeading;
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

/// The Recents section: the last files opened in any viewer and one Clear button. Renders nothing
/// when empty (or no store).
class RecentFilesSection extends ConsumerWidget {
  /// A section showing at most [maxRows] rows; [onOpen] opens a file.
  const RecentFilesSection({super.key, required this.onOpen, this.maxRows = recentsCap, this.exclude});

  /// The header.
  static const String title = 'Recents';

  /// Opens the tapped file.
  final ValueChanged<FileEntry> onOpen;

  /// The most rows shown.
  final int maxRows;

  /// Leaves files out (the Home drops videos already in Continue watching, owner 2026-11-23).
  final bool Function(FileEntry entry)? exclude;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final exclude = this.exclude;
    final all = ref.watch(recentFilesProvider);
    final recents = exclude == null ? all : [for (final e in all) if (!exclude(e)) e];
    if (recents.isEmpty) return const SizedBox.shrink();
    final organiser = ref.watch(libraryOrganiserProvider);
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
        // One grouped card with separators, like the Home's other lists (owner 2026-11-23): the rows'
        // padding sits inside a background instead of floating on the page.
        DovoGroupedList(
          key: const ValueKey('recents-list'),
          children: [
            for (final e in recents.take(maxRows))
              DovoListTile(
                key: ValueKey('recent-${e.id.value}'),
                title: e.displayName,
                subtitle: organiseKindLabel(e.kind),
                // Its thumbnail for photos, videos and PDFs, like every other library row.
                leading: LibraryEntryLeading(entry: e),
                borderRadius: BorderRadius.zero,
                semanticLabel: '${organiseKindLabel(e.kind)} ${e.displayName}, opened recently',
                onTap: () => onOpen(e),
              ),
          ],
        ),
      ],
    );
  }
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
