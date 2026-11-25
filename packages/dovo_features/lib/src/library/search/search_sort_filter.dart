// The open search's Sort and filter (owner 2026-11-25): the filter button after the search field
// opens a compact grouped sheet of the every-file view's choices, Sort by (Newest, Oldest, Name,
// Size) and Type (All types, Videos, Photos, Documents, Other: audio and other files), one row per
// choice with a check on the current one. A tap applies at once and the sheet stays open for the
// other group; the type also narrows the name search's hits. While a choice other than Newest and
// All types is on, the button carries the search row's neutral dot. Closing the search resets both.

import 'dart:async';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../home/home_chrome.dart' show HomeSearchRowButton;
import '../tabs/all_tab.dart';
import 'name_search_controller.dart';

/// The labels and keys of the open search's Sort and filter (tests read them).
abstract final class SearchSortFilterLabels {
  /// The button's tooltip and the sheet's title.
  static const String title = 'Sort and filter';

  /// The button.
  static const Key button = ValueKey('search-filter');

  /// The button's dot while a choice is on.
  static const Key dot = ValueKey('search-filter-dot');

  /// The sheet.
  static const Key sheet = ValueKey('search-filter-sheet');

  /// The row of [sort].
  static Key sort(LibraryAllSort sort) => ValueKey('search-filter-sort-${sort.name}');

  /// The row of [type].
  static Key type(LibraryAllType type) => ValueKey('search-filter-type-${type.name}');
}

/// Whether [options] differ from the every-file view's default (newest first, every type).
bool librarySearchOptionsChanged(LibraryAllKey options) => options != libraryAllDefaultOptions;

/// Applies [options] to the every-file view and, for its type, to the name search's hits.
void setLibrarySearchOptions(WidgetRef ref, LibraryAllKey options) {
  final previous = ref.read(libraryAllOptionsProvider);
  if (previous == options) return;
  ref.read(libraryAllOptionsProvider.notifier).state = options;
  if (previous.type != options.type) {
    unawaited(ref.read(nameSearchControllerProvider.notifier).setKinds(options.type.kinds));
  }
}

/// Opens the open search's Sort and filter sheet.
Future<void> showLibrarySearchFilterSheet(BuildContext context) => showDovoSheet<void>(
      context,
      title: SearchSortFilterLabels.title,
      builder: (context) => const LibrarySearchFilterSheet(),
    );

/// The open search's Sort and filter button ([HomeSearchRowButton]), with the dot while a choice
/// other than the default is on.
class LibrarySearchFilterButton extends ConsumerWidget {
  /// The button.
  const LibrarySearchFilterButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(libraryAllOptionsProvider);
    final changed = librarySearchOptionsChanged(options);
    return HomeSearchRowButton(
      key: SearchSortFilterLabels.button,
      icon: DovoIcons.filter,
      tooltip: SearchSortFilterLabels.title,
      semanticLabel: changed
          ? '${SearchSortFilterLabels.title}: ${options.sort.label}, ${options.type.label}'
          : SearchSortFilterLabels.title,
      dot: changed,
      dotKey: SearchSortFilterLabels.dot,
      onPressed: () => showLibrarySearchFilterSheet(context),
    );
  }
}

/// The sheet's content: a Sort by group and a Type group, each a grouped list with a check on the
/// current choice.
class LibrarySearchFilterSheet extends ConsumerWidget {
  /// The sheet.
  const LibrarySearchFilterSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(libraryAllOptionsProvider);
    return Column(
      key: SearchSortFilterLabels.sheet,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Group(
          title: 'Sort by',
          first: true,
          rows: [
            for (final sort in LibraryAllSort.values)
              _ChoiceRow(
                key: SearchSortFilterLabels.sort(sort),
                label: sort.label,
                chosen: sort == options.sort,
                onTap: () => setLibrarySearchOptions(ref, (sort: sort, type: options.type)),
              ),
          ],
        ),
        _Group(
          title: 'Type',
          rows: [
            for (final type in LibraryAllType.values)
              _ChoiceRow(
                key: SearchSortFilterLabels.type(type),
                label: type.label,
                chosen: type == options.type,
                onTap: () => setLibrarySearchOptions(ref, (sort: options.sort, type: type)),
              ),
          ],
        ),
      ],
    );
  }
}

/// A titled grouped list of the sheet.
class _Group extends StatelessWidget {
  const _Group({required this.title, required this.rows, this.first = false});

  final String title;
  final List<Widget> rows;

  /// The sheet's first group: no gap above its title (the sheet's header already has one).
  final bool first;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoSectionHeader(
          title,
          padding: EdgeInsets.fromLTRB(
            DovoSpacing.xs,
            first ? 0 : DovoSpacing.lg,
            DovoSpacing.xs,
            DovoSpacing.sm,
          ),
        ),
        // Rows without a leading tile: the dividers start at the row's own inset.
        DovoGroupedList(dividerIndent: DovoSpacing.md, children: rows),
      ],
    );
  }
}

/// One choice: its label, and a check while it is the current one.
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({super.key, required this.label, required this.chosen, required this.onTap});

  final String label;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return DovoListTile(
      title: label,
      dense: true,
      borderRadius: BorderRadius.zero,
      trailing: chosen ? const DovoIcon(DovoIcons.check, size: 20, color: DovoColors.primaryLight) : null,
      semanticLabel: chosen ? '$label, selected' : label,
      onTap: onTap,
    );
  }
}
