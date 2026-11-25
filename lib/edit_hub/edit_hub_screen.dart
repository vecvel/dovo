// The Edit hub: the phone's Edit tab root (large title "Edit", no back button, the tab bar below),
// one place to start any edit. iOS grouped sections, each under a large section header:
//
// * Video (DOVO_EDITOR): the "New project" primary card.
// * Photo and Document (DOVO_FILES_HOME): wrapping grids of quick action tiles (a neutral icon
//   tile and the label; two per row on phones, more on wider screens, never width-capped), only the
//   tools this build and platform offer (lib/wiring/edit_hub_wiring.dart).
// * Recent: the newest video projects and PDF tool outputs, mixed, as one grouped list; its
//   "See all" opens the Projects screen.
//
// Under the title sits Library's search field ("Search projects and tools"): typing swaps the
// sections for the matches (Projects, Tools, Recent edits) or "No matches"; clearing or the Close
// button after the field brings the sections back. The row has no Sort and filter button: the
// matches are a short list of projects, tools and recent edits grouped by kind, with no common
// date, name or size order to sort by, and the kind tabs under the row already filter it.
//
// Sections whose flag is off, or that would be empty, are left out. Kit components only, 16 pt
// gutters on phones, 44 pt targets, no hover or press effects and no accent outlines (only the
// keyboard focus ring).

// The Home's project cards live under dovo_features' lib/src/.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/home/home_chrome.dart' show HomeSearchCloseButton, HomeSearchRow;
import 'package:dovo_features/src/library/home/home_tab_strip.dart' show HomeTabStrip;
import 'package:dovo_features/src/library/library_widgets.dart' show DovoFrameScrollView, DovoLibraryFrame;
import 'package:dovo_documents/dovo_documents.dart' show SignatureStore;
import 'package:dovo_library/dovo_library.dart' show FileEntry;
import 'package:dovo_features/src/library/home/leading_space_trim.dart' show LeadingSpaceTrim;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../wiring/edit_hub_wiring.dart';

/// The hub's keys (tests).
abstract final class EditHubKeys {
  /// The top bar.
  static const titleBar = ValueKey('edit-hub-title-bar');

  /// The sections.
  static const video = ValueKey('edit-hub-video');
  static const photo = ValueKey('edit-hub-photo');
  static const document = ValueKey('edit-hub-document');
  static const recent = ValueKey('edit-hub-recent');

  /// The Document tab's Signatures section and its Saved signatures row.
  static const signatures = ValueKey('edit-hub-signatures');
  static const savedSignatures = ValueKey('edit-hub-saved-signatures');

  /// The New project card.
  static const newProject = ValueKey('edit-hub-new-project');

  /// The Recent header's See all.
  static const seeAll = ValueKey('edit-hub-see-all');

  /// The filter tabs under the search row (All, Video, Photo, Document).
  static const tabs = ValueKey('edit-hub-tabs');

  /// The search row under the title, its field and its Close button.
  static const search = ValueKey('edit-hub-search');
  static const searchField = ValueKey('edit-hub-search-field');
  static const searchClose = ValueKey('edit-hub-search-close');

  /// The search's results list, its sections and its "No matches" line.
  static const results = PageStorageKey('edit-hub-results');
  static const resultsProjects = ValueKey('edit-hub-results-projects');
  static const resultsTools = ValueKey('edit-hub-results-tools');
  static const resultsRecent = ValueKey('edit-hub-results-recent');
  static const resultsSignatures = ValueKey('edit-hub-results-signatures');
  static const noMatches = ValueKey('edit-hub-no-matches');
}

/// The Edit hub screen.
class EditHubScreen extends ConsumerStatefulWidget {
  /// The hub with the sections whose flags are on; [onBack] adds a back button (a root shown where
  /// there is no tab bar).
  const EditHubScreen({
    super.key,
    required this.showVideo,
    required this.showFiles,
    this.onBack,
    this.onNewProject,
    this.onOpenProject,
    this.onSeeAllProjects,
  });

  /// The large title.
  static const String title = 'Editor';

  /// The search field's placeholder.
  static const String searchHint = 'Search projects and tools';

  /// Shown when a search finds nothing.
  static const String noMatches = 'No matches';

  /// The Video section (the editor is reachable).
  final bool showVideo;

  /// The Photo and Document sections and the Recent PDF outputs (DOVO_FILES_HOME).
  final bool showFiles;

  /// Back (wide windows only).
  final VoidCallback? onBack;

  /// Opens the New project sheet.
  final VoidCallback? onNewProject;

  /// Opens a project in the editor.
  final ValueChanged<String>? onOpenProject;

  /// Opens the Projects screen.
  final VoidCallback? onSeeAllProjects;

  @override
  ConsumerState<EditHubScreen> createState() => _EditHubScreenState();
}

class _EditHubScreenState extends ConsumerState<EditHubScreen> {
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'Editor hub search');
  String _query = '';

  /// The selected filter tab (owner 2026-11-23): All ([HomeTab.home]), Video, Photo or Document.
  HomeTab _tab = HomeTab.home;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocus);
  }

  @override
  void dispose() {
    _searchFocus.removeListener(_onSearchFocus);
    _searchFocus.dispose();
    _search.dispose();
    super.dispose();
  }

  // Close shows while the field has focus or a query.
  void _onSearchFocus() => setState(() {});

  void _onQuery(String text) {
    if (text != _query) setState(() => _query = text);
  }

  /// Close: clears the query, drops the keyboard and brings the hub back.
  void _closeSearch() {
    _search.clear();
    _searchFocus.unfocus();
    setState(() => _query = '');
  }

  void _openProject(String id) => widget.onOpenProject?.call(id);

  @override
  Widget build(BuildContext context) {
    final showVideo = widget.showVideo;
    final showFiles = widget.showFiles;
    final projects = showVideo ? ref.watch(homeProjectsProvider) : const <HomeProject>[];
    final photoTools = showFiles ? ref.watch(editHubPhotoToolsProvider) : const <EditHubPhotoTool>[];
    final documentTools = showFiles ? ref.watch(editHubDocumentToolsProvider) : const <EditHubDocumentTool>[];
    final signatures = showFiles ? ref.watch(editHubSignatureStoreProvider) : null;
    final outputs = showFiles ? ref.watch(editHubPdfOutputsProvider) : const <FileEntry>[];
    final recent = editHubRecentEdits(projects: projects, files: outputs);
    final now = ref.watch(homeProjectsClockProvider)();
    final empty = !showVideo && photoTools.isEmpty && documentTools.isEmpty && signatures == null && recent.isEmpty;
    final results = searchEditHub(
      _query,
      projects: projects,
      photoTools: photoTools,
      documentTools: documentTools,
      files: outputs,
      signatures: signatures != null,
    );
    final searching = editHubQueryTerms(_query).isNotEmpty;
    // The filter tabs, like Library's strip: All plus each kind the hub has.
    final tabs = editHubTabs(
      showVideo: showVideo,
      photoTools: photoTools.isNotEmpty,
      documentTools: documentTools.isNotEmpty || signatures != null,
    );
    final tab = tabs.contains(_tab) ? _tab : HomeTab.home;
    final showTabs = tabs.length > 2;

    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        separatorAtRest: false,
        // The same line as Library's under its tabs, once the page scrolls under the bar.
        scrolledSeparatorColor: DovoColors.barSeparator,
        separatorWidth: DovoBorders.width,
        // A tab or the search shows its own list, with its own scroll position.
        contentKey: (tab, searching),
        topBar: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DovoRootTitleBar(key: EditHubKeys.titleBar, title: EditHubScreen.title, onBack: widget.onBack),
            if (!empty) _searchRow(tabsBelow: showTabs),
            if (!empty && showTabs)
              LayoutBuilder(
                builder: (context, constraints) => HomeTabStrip(
                  key: EditHubKeys.tabs,
                  tabs: tabs,
                  // No tab is selected while the search shows every match.
                  selected: searching ? null : tab,
                  labelOf: editHubTabLabel,
                  onSelected: (t) {
                    if (searching) _closeSearch();
                    setState(() => _tab = t);
                  },
                  padding: DovoSpacing.pageInsets(constraints.maxWidth),
                ),
              ),
          ],
        ),
        body: empty
            // Below the frame's header (the body runs up under it).
            ? const SafeArea(
                bottom: false,
                child: Center(
                  child: DovoEmptyState(
                    key: ValueKey('edit-hub-empty'),
                    icon: DovoIcons.edit,
                    iconColor: DovoColors.textSecondary,
                    title: 'Nothing to edit yet',
                    message: 'Import photos or PDFs into Dovo to edit them here.',
                  ),
                ),
              )
            : LayoutBuilder(
                builder: (context, constraints) {
                  final insets = DovoSpacing.pageInsets(constraints.maxWidth);
                  // The first section, or the results, starts 16 pt under the search field (the
                  // top bar's bottom padding plus this), as Library's pages start under its strip.
                  final padding = insets.copyWith(
                    // With the tabs, 16 pt under the strip like Library's pages.
                    top: showTabs ? DovoSpacing.page : editHubContentGap - editHubSearchBottomPadding,
                    bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
                  );
                  return DovoFrameScrollView(
                    key: searching ? EditHubKeys.results : PageStorageKey('edit-hub-list-${tab.name}'),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: padding,
                    children: _leadingTrimmed(
                      searching
                          ? _resultSections(context, results, now, signatures: signatures)
                          : _hubSections(
                              context,
                              projects: projects,
                              photoTools: photoTools,
                              documentTools: documentTools,
                              signatures: signatures,
                              recent: editHubRecentFor(tab, recent),
                              now: now,
                              tab: tab,
                            ),
                    ),
                  );
                },
              ),
      ),
    );
  }

  /// The search row under the title, placed and styled like Library's: the kit's search field at
  /// the page inset, its top where Library's sits (the title bar's bottom padding plus this one's
  /// top add up to Library's 12 pt), and Close after the field while searching (no Sort and
  /// filter: see the file comment).
  Widget _searchRow({bool tabsBelow = false}) {
    final open = _searchFocus.hasFocus || _search.text.isNotEmpty;
    return LayoutBuilder(
      builder: (context, constraints) => Padding(
        padding: DovoSpacing.pageInsets(constraints.maxWidth).copyWith(
          top: DovoSpacing.md - DovoSpacing.xs,
          // Library's gap between its search row and its tabs.
          bottom: tabsBelow ? DovoSpacing.xs : editHubSearchBottomPadding,
        ),
        child: HomeSearchRow(
          key: EditHubKeys.search,
          search: DovoSearchField(
            key: EditHubKeys.searchField,
            controller: _search,
            focusNode: _searchFocus,
            hint: EditHubScreen.searchHint,
            debounce: Duration.zero,
            semanticLabel: 'Search projects, tools and recent edits',
            onChanged: _onQuery,
            onSubmitted: _onQuery,
          ),
          actions: [
            if (open) HomeSearchCloseButton(key: EditHubKeys.searchClose, onPressed: _closeSearch),
          ],
        ),
      ),
    );
  }

  /// The hub's sections (an empty query).
  List<Widget> _hubSections(
    BuildContext context, {
    required List<HomeProject> projects,
    required List<EditHubPhotoTool> photoTools,
    required List<EditHubDocumentTool> documentTools,
    required SignatureStore? signatures,
    required List<EditHubRecent> recent,
    required DateTime now,
    HomeTab tab = HomeTab.home,
  }) {
    bool shows(HomeTab kind) => tab == HomeTab.home || tab == kind;
    // The kind tabs (Video, Photo, Document) already say what the page holds, so their own section
    // shows no title; only All labels its sections, like Library's tabs (owner 2026-11-23).
    final titled = tab == HomeTab.home;
    var first = true;
    bool takeFirst() {
      final f = first;
      first = false;
      return f;
    }

    return [
      if (widget.showVideo && shows(HomeTab.videos))
        _Section(
          key: EditHubKeys.video,
          header: titled ? DovoSectionHeader.large('Video', padding: _headerPadding(takeFirst())) : _untitled(takeFirst()),
          children: [
            if (widget.onNewProject case final create?) _NewProjectCard(onTap: create),
          ],
        ),
      if (photoTools.isNotEmpty && shows(HomeTab.photos))
        _Section(
          key: EditHubKeys.photo,
          header: titled ? DovoSectionHeader.large('Photo', padding: _headerPadding(takeFirst())) : _untitled(takeFirst()),
          children: [_toolGrid(context, photoTools: photoTools)],
        ),
      if (documentTools.isNotEmpty && shows(HomeTab.documents))
        _Section(
          key: EditHubKeys.document,
          header: titled ? DovoSectionHeader.large('Document', padding: _headerPadding(takeFirst())) : _untitled(takeFirst()),
          children: [_toolGrid(context, documentTools: documentTools)],
        ),
      // Saved signatures are stored data, not a tool (owner 2026-11-25): their own small list under
      // the Document tab's tools, never on All.
      if (signatures != null && tab == HomeTab.documents)
        _Section(
          key: EditHubKeys.signatures,
          header: DovoSectionHeader.large('Signatures', padding: _headerPadding(takeFirst())),
          children: [
            DovoGroupedList(children: [_SavedSignaturesRow(key: EditHubKeys.savedSignatures, store: signatures)]),
          ],
        ),
      if (recent.isNotEmpty)
        _Section(
          key: EditHubKeys.recent,
          // Recent replaces the old project card row; its See all opens the Projects screen
          // whenever it lists a project (owner 2026-11-25).
          header: DovoSectionHeader.large(
            'Recent',
            padding: _headerPadding(takeFirst()),
            action: widget.onSeeAllProjects == null || !recent.any((r) => r is EditHubRecentProject)
                ? null
                : DovoButton.text(
                    key: EditHubKeys.seeAll,
                    label: 'See all',
                    size: DovoButtonSize.sm,
                    onPressed: widget.onSeeAllProjects,
                  ),
          ),
          children: [
            DovoGroupedList(children: [for (final item in recent) _recentRow(context, item, now)]),
          ],
        ),
    ];
  }

  /// The search's matches: Projects, Tools and Recent edits, or "No matches".
  List<Widget> _resultSections(
    BuildContext context,
    EditHubSearchResults results,
    DateTime now, {
    required SignatureStore? signatures,
  }) {
    if (results.isEmpty) {
      return [
        Semantics(
          liveRegion: true,
          child: const Padding(
            key: EditHubKeys.noMatches,
            padding: EdgeInsets.symmetric(horizontal: 4),
            child: Text(EditHubScreen.noMatches, style: DovoTextStyles.bodySecondary),
          ),
        ),
      ];
    }
    var first = true;
    bool takeFirst() {
      final f = first;
      first = false;
      return f;
    }

    return [
      if (results.projects.isNotEmpty)
        _Section(
          key: EditHubKeys.resultsProjects,
          header: DovoSectionHeader.large('Projects', padding: _headerPadding(takeFirst())),
          children: [
            DovoGroupedList(
              children: [
                for (final p in results.projects)
                  _recentRow(context, EditHubRecentProject(p), now, key: ValueKey('edit-hub-search-project-${p.id}')),
              ],
            ),
          ],
        ),
      if (results.photoTools.isNotEmpty || results.documentTools.isNotEmpty)
        _Section(
          key: EditHubKeys.resultsTools,
          header: DovoSectionHeader.large('Tools', padding: _headerPadding(takeFirst())),
          children: [_toolGrid(context, photoTools: results.photoTools, documentTools: results.documentTools)],
        ),
      if (results.savedSignatures && signatures != null)
        _Section(
          key: EditHubKeys.resultsSignatures,
          header: DovoSectionHeader.large('Signatures', padding: _headerPadding(takeFirst())),
          children: [
            DovoGroupedList(children: [_SavedSignaturesRow(key: EditHubKeys.savedSignatures, store: signatures)]),
          ],
        ),
      if (results.recentFiles.isNotEmpty)
        _Section(
          key: EditHubKeys.resultsRecent,
          header: DovoSectionHeader.large('Recent edits', padding: _headerPadding(takeFirst())),
          children: [
            DovoGroupedList(children: [for (final item in results.recentFiles) _recentRow(context, item, now)]),
          ],
        ),
    ];
  }

  /// A grid of quick action tiles: [photoTools], then [documentTools].
  Widget _toolGrid(
    BuildContext context, {
    List<EditHubPhotoTool> photoTools = const [],
    List<EditHubDocumentTool> documentTools = const [],
  }) =>
      EditHubActionGrid(
        children: [
          for (final tool in photoTools)
            EditHubActionTile(
              key: tool.key,
              icon: tool.icon,
              label: tool.label,
              onTap: () => unawaited(runEditHubPhotoTool(context, ref.read, tool)),
            ),
          for (final tool in documentTools)
            EditHubActionTile(
              key: tool.key,
              icon: tool.icon,
              label: tool.label,
              onTap: () => unawaited(runEditHubDocumentTool(context, ref.read, tool)),
            ),
        ],
      );

  /// One row of Recent (or of the search's Projects and Recent edits).
  Widget _recentRow(BuildContext context, EditHubRecent item, DateTime now, {Key? key}) => switch (item) {
        EditHubRecentProject(:final project) => DovoListTile(
            key: key ?? item.key,
            leading: const DovoIconTile(DovoIcons.project),
            title: project.name,
            subtitle: 'Video project · ${homeProjectEditedLabel(project.updatedAt, now)}',
            showChevron: true,
            borderRadius: BorderRadius.zero,
            semanticLabel: 'Video project ${project.name}',
            onTap: widget.onOpenProject == null ? null : () => _openProject(project.id),
          ),
        EditHubRecentFile(:final entry, :final kind) => DovoListTile(
            key: key ?? item.key,
            leading: const DovoIconTile(DovoIcons.pdf),
            title: entry.displayName,
            subtitle: '$kind · ${homeProjectEditedLabel(entry.addedAt, now).replaceFirst('Edited', 'Saved')}',
            showChevron: true,
            borderRadius: BorderRadius.zero,
            semanticLabel: '$kind ${entry.displayName}',
            onTap: () => unawaited(openEditHubRecentFile(context, ref.read, entry)),
          ),
      };
}

/// The Signatures section's one row: "Saved signatures" with how many are saved, opening the page
/// that adds, renames and deletes them.
class _SavedSignaturesRow extends StatefulWidget {
  const _SavedSignaturesRow({super.key, required this.store});

  final SignatureStore store;

  @override
  State<_SavedSignaturesRow> createState() => _SavedSignaturesRowState();
}

class _SavedSignaturesRowState extends State<_SavedSignaturesRow> {
  int? _count;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(_SavedSignaturesRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store == widget.store) return;
    oldWidget.store.removeListener(_load);
    widget.store.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    widget.store.removeListener(_load);
    super.dispose();
  }

  /// Reads the count again (the store notifies on every add and delete).
  Future<void> _load() async {
    final store = widget.store;
    int? count;
    try {
      count = await store.count();
    } on Object {
      count = null;
    }
    if (mounted && store == widget.store && count != _count) setState(() => _count = count);
  }

  @override
  Widget build(BuildContext context) {
    final count = _count;
    return DovoListTile(
      leading: const DovoIconTile(DovoIcons.pen),
      title: 'Saved signatures',
      value: count?.toString(),
      showChevron: true,
      borderRadius: BorderRadius.zero,
      semanticLabel: count == null ? 'Saved signatures' : 'Saved signatures, $count',
      onTap: () => unawaited(openEditHubSavedSignatures(context, widget.store)),
    );
  }
}

/// The gap from the search field's bottom to the first section or the results (Library's pages
/// start 16 pt under its tab strip).
const double editHubContentGap = DovoSpacing.lg;

/// The hub's filter tabs, Library's strip reused (owner 2026-11-23): All, then Video, Photo and
/// Document for the kinds the hub has.
List<HomeTab> editHubTabs({required bool showVideo, required bool photoTools, required bool documentTools}) => [
      HomeTab.home,
      if (showVideo) HomeTab.videos,
      if (photoTools) HomeTab.photos,
      if (documentTools) HomeTab.documents,
    ];

/// A filter tab's label in the hub.
String editHubTabLabel(HomeTab tab) => switch (tab) {
      HomeTab.home => 'All',
      HomeTab.videos => 'Video',
      HomeTab.photos => 'Photo',
      HomeTab.documents => 'Document',
    };

/// The Recent rows a tab shows: projects under Video, files (PDFs made with the tools) under
/// Document, none under Photo, everything under All.
List<EditHubRecent> editHubRecentFor(HomeTab tab, List<EditHubRecent> recent) => switch (tab) {
      HomeTab.home => recent,
      HomeTab.videos => [for (final r in recent) if (r is EditHubRecentProject) r],
      HomeTab.photos => const [],
      HomeTab.documents => [for (final r in recent) if (r is EditHubRecentFile) r],
    };

/// The top bar's padding under the search field: content scrolls under the bar this far below
/// the field, never flush against it.
const double editHubSearchBottomPadding = DovoSpacing.sm;

/// The space an untitled section keeps where its title would sit (none when it comes first).
Widget? _untitled(bool first) => first ? null : const SizedBox(height: DovoSpacing.section);

EdgeInsets _headerPadding(bool first) => EdgeInsets.fromLTRB(0, first ? 0 : DovoSpacing.section, 0, DovoSpacing.sm);

class _Section extends StatelessWidget {
  const _Section({super.key, required this.header, required this.children});

  /// The section's title; null for a kind tab's own section.
  final Widget? header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [if (header case final h?) h, ...children],
      );
}

/// [children] with the first one trimmed to its first line's capitals, so the page's first
/// content starts the same distance under the title as the Library's search field (owner
/// 2026-11-22).
List<Widget> _leadingTrimmed(List<Widget> children) =>
    [if (children.isNotEmpty) LeadingSpaceTrim.toFirstText(child: children.first), ...children.skip(1)];

/// The Video section's primary card: the one red surface of the hub.
class _NewProjectCard extends StatelessWidget {
  const _NewProjectCard({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => DovoPrimaryActionCard(
        key: EditHubKeys.newProject,
        title: 'New project',
        subtitle: newProjectCardSubtitle,
        onTap: onTap,
      );
}

/// The New project card's subtitle (the Editor hub and the Projects screen share the card).
const String newProjectCardSubtitle = 'Start from videos, photos and music';

/// The gap between quick action tiles, both ways.
const double editHubTileGap = DovoSpacing.md;

/// The narrowest quick action tile on wide screens.
const double editHubTileMinWidth = 168;

/// Columns of quick action tiles in a [width]-wide column: two on phones, more as it widens.
int editHubActionColumns(double width) {
  if (DovoBreakpoints.isCompactWidth(width)) return 2;
  return math.max(3, ((width + editHubTileGap) / (editHubTileMinWidth + editHubTileGap)).floor());
}

/// A wrapping grid of quick action tiles; a row is as tall as its tallest tile (large text).
class EditHubActionGrid extends StatelessWidget {
  /// A grid of [children].
  const EditHubActionGrid({super.key, required this.children});

  /// The tiles.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = editHubActionColumns(constraints.maxWidth);
        final width = (constraints.maxWidth - editHubTileGap * (columns - 1)) / columns;
        final rows = <Widget>[];
        for (var start = 0; start < children.length; start += columns) {
          final row = children.sublist(start, math.min(start + columns, children.length));
          if (rows.isNotEmpty) rows.add(const SizedBox(height: editHubTileGap));
          rows.add(IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < columns; i++) ...[
                  if (i > 0) const SizedBox(width: editHubTileGap),
                  SizedBox(
                    width: width,
                    // Tiles take their natural height: the icon, the standard 12 pt gap and one line
                    // of label (owner 2026-11-22: no tall empty space between them).
                    child: i < row.length ? row[i] : null,
                  ),
                ],
              ],
            ),
          ));
        }
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: rows);
      },
    );
  }
}

/// One quick action: a card with a neutral icon tile and the label.
class EditHubActionTile extends StatelessWidget {
  /// The tile of [label].
  const EditHubActionTile({super.key, required this.icon, required this.label, required this.onTap});

  /// The glyph.
  final IconData icon;

  /// The label (up to two lines).
  final String label;

  /// Runs the action.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return DovoPressable.builder(
      semanticLabel: label,
      onTap: onTap,
      builder: (context, state) => Container(
        padding: const EdgeInsets.all(DovoSpacing.md),
        decoration: DovoDepth.card(shadows: const []),
        foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.cardAll),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            DovoIconTile(icon, size: 36),
            const SizedBox(height: DovoSpacing.md),
            // One line on every tile, so the cards keep one height (owner 2026-11-22).
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: DovoTextStyles.body
                  .copyWith(fontSize: 15, fontWeight: FontWeight.w600, height: 1.25, color: DovoColors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}
