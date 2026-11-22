// The Edit hub: the phone's Edit tab root (large title "Edit", no back button, the tab bar below),
// one place to start any edit. iOS grouped sections, each under a large section header:
//
// * Video (DANAVIEW_EDITOR): the "New project" primary card, then the recent projects as the Home's
//   project cards in one horizontal row; the header's "See all" opens the Projects screen.
// * Photo and Document (DANAVIEW_FILES_HOME): wrapping grids of quick action tiles (a neutral icon
//   tile and the label; two per row on phones, more on wider screens, never width-capped), only the
//   tools this build and platform offer (lib/wiring/edit_hub_wiring.dart).
// * Recent: the newest video projects and PDF tool outputs, mixed, as one grouped list.
//
// Under the title sits Library's search field ("Search projects and tools", no filter button):
// typing swaps the sections for the matches (Projects, Tools, Recent edits) or "No matches";
// clearing or Cancel brings the sections back.
//
// Sections whose flag is off, or that would be empty, are left out. Kit components only, 16 pt
// gutters on phones, 44 pt targets, no hover or press effects and no accent outlines (only the
// keyboard focus ring).

// The Home's project cards live under danaview_features' lib/src/.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:math' as math;

import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/library/home/home_chrome.dart' show HomeSearchRow;
import 'package:danaview_features/src/library/library_widgets.dart' show DanaviewLibraryFrame;
import 'package:danaview_library/danaview_library.dart' show FileEntry;
import 'package:danaview_features/src/library/home/leading_space_trim.dart' show LeadingSpaceTrim;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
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

  /// The New project card.
  static const newProject = ValueKey('edit-hub-new-project');

  /// The Video header's See all.
  static const seeAll = ValueKey('edit-hub-see-all');

  /// The recent projects row.
  static const projectsRow = ValueKey('edit-hub-projects-row');

  /// The search row under the title, its field and its Cancel button.
  static const search = ValueKey('edit-hub-search');
  static const searchField = ValueKey('edit-hub-search-field');
  static const searchCancel = ValueKey('edit-hub-search-cancel');

  /// The search's results list, its sections and its "No matches" line.
  static const results = PageStorageKey('edit-hub-results');
  static const resultsProjects = ValueKey('edit-hub-results-projects');
  static const resultsTools = ValueKey('edit-hub-results-tools');
  static const resultsRecent = ValueKey('edit-hub-results-recent');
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

  /// The Photo and Document sections and the Recent PDF outputs (DANAVIEW_FILES_HOME).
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

  // Cancel shows while the field has focus or a query.
  void _onSearchFocus() => setState(() {});

  void _onQuery(String text) {
    if (text != _query) setState(() => _query = text);
  }

  /// Cancel: clears the query, drops the keyboard and brings the hub back.
  void _cancelSearch() {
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
    final outputs = showFiles ? ref.watch(editHubPdfOutputsProvider) : const <FileEntry>[];
    final recent = editHubRecentEdits(projects: projects, files: outputs);
    final now = ref.watch(homeProjectsClockProvider)();
    final empty = !showVideo && photoTools.isEmpty && documentTools.isEmpty && recent.isEmpty;
    final results = searchEditHub(
      _query,
      projects: projects,
      photoTools: photoTools,
      documentTools: documentTools,
      files: outputs,
    );
    final searching = editHubQueryTerms(_query).isNotEmpty;

    return Scaffold(
      backgroundColor: DanaviewColors.background,
      body: DanaviewLibraryFrame(
        separatorAtRest: false,
        topBar: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DanaviewRootTitleBar(key: EditHubKeys.titleBar, title: EditHubScreen.title, onBack: widget.onBack),
            if (!empty) _searchRow(),
          ],
        ),
        body: empty
            ? const Center(
                child: DanaviewEmptyState(
                  key: ValueKey('edit-hub-empty'),
                  icon: Icons.edit_rounded,
                  iconColor: DanaviewColors.textSecondary,
                  title: 'Nothing to edit yet',
                  message: 'Import photos or PDFs into Danaview to edit them here.',
                ),
              )
            : LayoutBuilder(
                builder: (context, constraints) {
                  final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
                  // The first section, or the results, starts 16 pt under the search field (the
                  // top bar's bottom padding plus this), as Library's pages start under its strip.
                  final padding = insets.copyWith(
                    top: editHubContentGap - editHubSearchBottomPadding,
                    bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl,
                  );
                  return ListView(
                    key: searching ? EditHubKeys.results : const PageStorageKey('edit-hub-list'),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: padding,
                    children: _leadingTrimmed(
                      searching
                          ? _resultSections(context, results, now)
                          : _hubSections(context, projects: projects, photoTools: photoTools, documentTools: documentTools, recent: recent, now: now),
                    ),
                  );
                },
              ),
      ),
    );
  }

  /// The search row under the title, placed and styled like Library's: the kit's search field at
  /// the page inset, its top where Library's sits (the title bar's bottom padding plus this one's
  /// top add up to Library's 12 pt), no filter button, and Cancel while searching.
  Widget _searchRow() {
    final open = _searchFocus.hasFocus || _search.text.isNotEmpty;
    return LayoutBuilder(
      builder: (context, constraints) => Padding(
        padding: DanaviewSpacing.pageInsets(constraints.maxWidth).copyWith(
          top: DanaviewSpacing.md - DanaviewSpacing.xs,
          bottom: editHubSearchBottomPadding,
        ),
        child: HomeSearchRow(
          key: EditHubKeys.search,
          search: Row(
            children: [
              Expanded(
                child: DanaviewSearchField(
                  key: EditHubKeys.searchField,
                  controller: _search,
                  focusNode: _searchFocus,
                  hint: EditHubScreen.searchHint,
                  debounce: Duration.zero,
                  semanticLabel: 'Search projects, tools and recent edits',
                  onChanged: _onQuery,
                  onSubmitted: _onQuery,
                ),
              ),
              if (open) ...[
                const SizedBox(width: DanaviewSpacing.xs),
                DanaviewButton.text(key: EditHubKeys.searchCancel, label: 'Cancel', onPressed: _cancelSearch),
              ],
            ],
          ),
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
    required List<EditHubRecent> recent,
    required DateTime now,
  }) {
    final onOpenProject = widget.onOpenProject;
    var first = true;
    bool takeFirst() {
      final f = first;
      first = false;
      return f;
    }

    return [
      if (widget.showVideo)
        _Section(
          key: EditHubKeys.video,
          header: DanaviewSectionHeader.large(
            'Video',
            padding: _headerPadding(takeFirst()),
            action: widget.onSeeAllProjects == null
                ? null
                : DanaviewButton.text(
                    key: EditHubKeys.seeAll,
                    label: 'See all',
                    size: DanaviewButtonSize.sm,
                    onPressed: widget.onSeeAllProjects,
                  ),
          ),
          children: [
            if (widget.onNewProject case final create?) _NewProjectCard(onTap: create),
            if (projects.isNotEmpty) ...[
              const SizedBox(height: DanaviewSpacing.md),
              HomeProjectCardRow(
                key: EditHubKeys.projectsRow,
                children: [
                  for (final p in projects.take(editHubRecentLimit))
                    HomeProjectCard(
                      project: p,
                      now: now,
                      onOpen: onOpenProject == null ? null : () => onOpenProject(p.id),
                    ),
                ],
              ),
            ],
          ],
        ),
      if (photoTools.isNotEmpty)
        _Section(
          key: EditHubKeys.photo,
          header: DanaviewSectionHeader.large('Photo', padding: _headerPadding(takeFirst())),
          children: [_toolGrid(context, photoTools: photoTools)],
        ),
      if (documentTools.isNotEmpty)
        _Section(
          key: EditHubKeys.document,
          header: DanaviewSectionHeader.large('Document', padding: _headerPadding(takeFirst())),
          children: [_toolGrid(context, documentTools: documentTools)],
        ),
      if (recent.isNotEmpty)
        _Section(
          key: EditHubKeys.recent,
          header: DanaviewSectionHeader.large('Recent', padding: _headerPadding(takeFirst())),
          children: [
            DanaviewGroupedList(children: [for (final item in recent) _recentRow(context, item, now)]),
          ],
        ),
    ];
  }

  /// The search's matches: Projects, Tools and Recent edits, or "No matches".
  List<Widget> _resultSections(BuildContext context, EditHubSearchResults results, DateTime now) {
    if (results.isEmpty) {
      return [
        Semantics(
          liveRegion: true,
          child: const Padding(
            key: EditHubKeys.noMatches,
            padding: EdgeInsets.symmetric(horizontal: 4),
            child: Text(EditHubScreen.noMatches, style: DanaviewTextStyles.bodySecondary),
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
          header: DanaviewSectionHeader.large('Projects', padding: _headerPadding(takeFirst())),
          children: [
            DanaviewGroupedList(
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
          header: DanaviewSectionHeader.large('Tools', padding: _headerPadding(takeFirst())),
          children: [_toolGrid(context, photoTools: results.photoTools, documentTools: results.documentTools)],
        ),
      if (results.recentFiles.isNotEmpty)
        _Section(
          key: EditHubKeys.resultsRecent,
          header: DanaviewSectionHeader.large('Recent edits', padding: _headerPadding(takeFirst())),
          children: [
            DanaviewGroupedList(children: [for (final item in results.recentFiles) _recentRow(context, item, now)]),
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
        EditHubRecentProject(:final project) => DanaviewListTile(
            key: key ?? item.key,
            leading: const DanaviewIconTile(Icons.movie_edit),
            title: project.name,
            subtitle: 'Video project · ${homeProjectEditedLabel(project.updatedAt, now)}',
            showChevron: true,
            borderRadius: BorderRadius.zero,
            semanticLabel: 'Video project ${project.name}',
            onTap: widget.onOpenProject == null ? null : () => _openProject(project.id),
          ),
        EditHubRecentFile(:final entry, :final kind) => DanaviewListTile(
            key: key ?? item.key,
            leading: const DanaviewIconTile(Icons.picture_as_pdf_outlined),
            title: entry.displayName,
            subtitle: '$kind · ${homeProjectEditedLabel(entry.addedAt, now).replaceFirst('Edited', 'Saved')}',
            showChevron: true,
            borderRadius: BorderRadius.zero,
            semanticLabel: '$kind ${entry.displayName}',
            onTap: () => unawaited(openEditHubRecentFile(context, ref.read, entry)),
          ),
      };
}

/// The gap from the search field's bottom to the first section or the results (Library's pages
/// start 16 pt under its tab strip).
const double editHubContentGap = DanaviewSpacing.lg;

/// The top bar's padding under the search field: content scrolls under the bar this far below
/// the field, never flush against it.
const double editHubSearchBottomPadding = DanaviewSpacing.sm;

EdgeInsets _headerPadding(bool first) => EdgeInsets.fromLTRB(0, first ? 0 : DanaviewSpacing.xl, 0, DanaviewSpacing.sm);

class _Section extends StatelessWidget {
  const _Section({super.key, required this.header, required this.children});

  final Widget header;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [header, ...children],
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
  Widget build(BuildContext context) => DanaviewPrimaryActionCard(
        key: EditHubKeys.newProject,
        title: 'New project',
        subtitle: newProjectCardSubtitle,
        onTap: onTap,
      );
}

/// The New project card's subtitle (the Editor hub and the Projects screen share the card).
const String newProjectCardSubtitle = 'Start from videos, photos and music';

/// The gap between quick action tiles, both ways.
const double editHubTileGap = DanaviewSpacing.md;

/// The narrowest quick action tile on wide screens.
const double editHubTileMinWidth = 168;

/// Columns of quick action tiles in a [width]-wide column: two on phones, more as it widens.
int editHubActionColumns(double width) {
  if (DanaviewBreakpoints.isCompactWidth(width)) return 2;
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
    return DanaviewPressable.builder(
      semanticLabel: label,
      onTap: onTap,
      builder: (context, state) => Container(
        padding: const EdgeInsets.all(DanaviewSpacing.md),
        decoration: DanaviewDepth.card(shadows: const []),
        foregroundDecoration: DanaviewDepth.focusRing(focused: state.focused, borderRadius: DanaviewRadius.cardAll),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            DanaviewIconTile(icon, size: 36),
            const SizedBox(height: DanaviewSpacing.md),
            // One line on every tile, so the cards keep one height (owner 2026-11-22).
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: DanaviewTextStyles.body
                  .copyWith(fontSize: 15, fontWeight: FontWeight.w600, height: 1.25, color: DanaviewColors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}
