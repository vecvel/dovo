// OWNER: HOM-18
//
// The `Documents` filter tab (ARCH v1.2 V2-114; HOM plan §5.2, §8.1, D-98a): the Dovo
// folder documents (type icon or first-page thumbnail, name, size, date, page count where known)
// and the documents of the user's linked folders, which are read-only: they open, and nothing
// renames, moves or deletes them (§8.1). The type (`All documents`, `PDF`, `Word`, `Excel`,
// `PowerPoint`, `Text/CSV`, `Other`) and the order are set in the Home's Sort and filter sheet
// (owner request 2026-11-22). DESIGN_SYSTEM §10.4: a grouped list on phones (one card, inset
// dividers), a 2-up grid of row cards on tablets and wider.
//
// Slice S2 hides this tab: [documentsFilterShown] (filters/library_filters.dart) is false, so
// [libraryFilterTabSlots] never hands this body to the Home. It is built and tested now so S3
// only flips the switch.
// EXTENDED: S4-FIX (FIX-S4Q-2: the Dovo rows take part in the Home selection through
// LibraryEntrySelectionRegion when the app passes `actions.mediaOf`; linked-folder rows stay
// read-only and out of it.)

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/entry_widgets.dart';
import '../filters/filter_providers.dart';
import '../filters/home_tab_options.dart';
import '../filters/library_filters.dart';
import '../home/home_empty.dart';
import '../home/home_tab_host.dart' show homeTabTopInset;
import '../home/home_tabs.dart';
import '../library_widgets.dart';
import 'all_tab.dart' show LibraryFilterEmpty;

/// The Documents tab's columns for a content [width] (§10.4): 1 (a grouped list) on phones, 2 from
/// the library grid's tablet width; never more.
int documentsTabColumns(double width) => dovoLibraryGridColumns(width) > 1 ? 2 : 1;

/// The `Documents` tab.
class DocumentsTab extends ConsumerStatefulWidget {
  /// The tab; [onOpenEntry] opens a Dovo document, [onOpenLinked] a linked-folder document,
  /// [actions] add the Dovo rows' menus.
  const DocumentsTab({super.key, this.onOpenEntry, this.onOpenLinked, this.actions});

  /// Opens a Dovo document.
  final LibraryEntryOpen? onOpenEntry;

  /// Opens a linked-folder document.
  final LinkedDocumentOpen? onOpenLinked;

  /// The Dovo rows' menu actions (Open is always [onOpenEntry]).
  final LibraryEntryActions? actions;

  @override
  ConsumerState<DocumentsTab> createState() => _DocumentsTabState();
}

class _DocumentsTabState extends ConsumerState<DocumentsTab> {
  @override
  Widget build(BuildContext context) {
    // The Home's Sort and filter sheet sets the order and the type.
    final options = ref.watch(homeTabOptionsProvider(HomeTab.documents));
    final sub = options.documentKind;
    final entries = ref.watch(libraryDocumentsProvider((sort: options.sort, kind: sub)));
    final linked = sortLinkedDocuments([
      for (final d in ref.watch(linkedDocumentsProvider))
        if (sub == null || d.docKind == sub) d,
    ], options.sort);
    final rowActions = LibraryEntryActions(
      onOpen: widget.onOpenEntry,
      onRename: widget.actions?.onRename,
      onMove: widget.actions?.onMove,
      onDelete: widget.actions?.onDelete,
      onMore: widget.actions?.onMore,
      mediaOf: widget.actions?.mediaOf,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final padding = insets.copyWith(top: homeTabTopInset, bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl);
        final side = padding.copyWith(top: 0, bottom: 0);
        final columns = documentsTabColumns(constraints.maxWidth - side.horizontal);
        return LibraryEntrySelectionRegion(
          entries: entries,
          mediaOf: rowActions.mediaOf,
          child: CustomScrollView(
            key: const PageStorageKey('library-documents-tab'),
            slivers: [
            // The frame's header overlays the page's top.
              const DovoFrameTopInsetSliver(),
              if (entries.isEmpty && linked.isEmpty && sub != null)
                SliverPadding(
                  padding: padding.copyWith(bottom: 0),
                  sliver: SliverToBoxAdapter(
                    child: DovoInlineEmpty(
                            key: const ValueKey('documents-filtered-empty'),
                            icon: DovoIcons.filterOff,
                            title: 'No ${documentSubFilterLabel(sub)} documents',
                            message: 'Change or clear the filter to see more documents.',
                          ),
                  ),
                ),
              if (entries.length > 0)
                SliverPadding(
                  padding: padding.copyWith(bottom: 0),
                  sliver: _list(
                    columns,
                    entries.length,
                    (context, i) {
                      final entry = entries.at(i);
                      if (entry == null) return const SizedBox(height: 56);
                      return libraryEntrySlot(i, LibraryEntryRow(entry: entry, actions: rowActions));
                    },
                  ),
                ),
              if (linked.isNotEmpty) ...[
                SliverPadding(
                  padding: entries.length > 0 ? side : padding.copyWith(bottom: 0),
                  sliver: SliverToBoxAdapter(
                    child: DovoLibrarySectionHeader('In linked folders', topSpacing: entries.length > 0 ? DovoSpacing.xl : 0),
                  ),
                ),
                SliverPadding(
                  padding: side,
                  sliver: _list(
                    columns,
                    linked.length,
                    (context, i) => LinkedDocumentRow(document: linked[i], onOpen: widget.onOpenLinked),
                  ),
                ),
              ],
              // No documents and no filter: the empty state is centred in the space left.
              if (entries.isEmpty && linked.isEmpty && sub == null)
                SliverEmptyFill(gutter: side, child: const LibraryFilterEmpty(filter: LibraryFilter.documents))
              else
                SliverToBoxAdapter(child: SizedBox(height: padding.bottom)),
            ],
          ),
        );
      },
    );
  }

  /// A grouped list on phones, a 2-up grid where two columns fit.
  static Widget _list(int columns, int count, IndexedWidgetBuilder builder) => columns > 1
      ? dovoLibrarySliverGrid(columns: columns, itemCount: count, itemBuilder: builder)
      : dovoLibrarySliverGroup(itemCount: count, itemBuilder: builder);
}

/// [documents] in [sort]: as listed for Newest (the scan's order), else by added date, name or size.
List<DocumentItem> sortLinkedDocuments(List<DocumentItem> documents, LibraryAllSort sort) {
  if (sort == LibraryAllSort.newest || documents.length < 2) return documents;
  final sorted = [...documents];
  switch (sort) {
    case LibraryAllSort.newest:
      break;
    case LibraryAllSort.oldest:
      sorted.sort((a, b) => a.modifiedAt.compareTo(b.modifiedAt));
    case LibraryAllSort.name:
      sorted.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    case LibraryAllSort.size:
      sorted.sort((a, b) => (b.sizeBytes ?? 0).compareTo(a.sizeBytes ?? 0));
  }
  return sorted;
}
