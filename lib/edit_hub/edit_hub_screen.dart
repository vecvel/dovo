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
// Sections whose flag is off, or that would be empty, are left out. Kit components only, 16 pt
// gutters on phones, 44 pt targets, no hover or press effects and no accent outlines (only the
// keyboard focus ring).

// The Home's project cards live under danaview_features' lib/src/.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:math' as math;

import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/library/library_widgets.dart' show DanaviewLibraryFrame;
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
}

/// The Edit hub screen.
class EditHubScreen extends ConsumerWidget {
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
  Widget build(BuildContext context, WidgetRef ref) {
    final projects = showVideo ? ref.watch(homeProjectsProvider) : const <HomeProject>[];
    final photoTools = showFiles ? ref.watch(editHubPhotoToolsProvider) : const <EditHubPhotoTool>[];
    final documentTools = showFiles ? ref.watch(editHubDocumentToolsProvider) : const <EditHubDocumentTool>[];
    final recent = editHubRecentEdits(
      projects: projects,
      files: showFiles ? ref.watch(editHubPdfOutputsProvider) : const [],
    );
    final now = ref.watch(homeProjectsClockProvider)();
    final empty = !showVideo && photoTools.isEmpty && documentTools.isEmpty && recent.isEmpty;

    return Scaffold(
      backgroundColor: DanaviewColors.background,
      body: DanaviewLibraryFrame(
        topBar: DanaviewRootTitleBar(key: EditHubKeys.titleBar, title: title, onBack: onBack),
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
                  // The first section starts 16 pt under the title bar, as every tab root's content does.
                  var first = true;
                  bool takeFirst() {
                    final f = first;
                    first = false;
                    return f;
                  }

                  return ListView(
                    key: const PageStorageKey('edit-hub-list'),
                    padding: insets.copyWith(top: DanaviewSpacing.lg, bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl),
                    children: [
                      if (showVideo)
                        _Section(
                          key: EditHubKeys.video,
                          header: DanaviewSectionHeader.large(
                            'Video',
                            padding: _headerPadding(takeFirst()),
                            action: onSeeAllProjects == null
                                ? null
                                : DanaviewButton.text(
                                    key: EditHubKeys.seeAll,
                                    label: 'See all',
                                    size: DanaviewButtonSize.sm,
                                    onPressed: onSeeAllProjects,
                                  ),
                          ),
                          children: [
                            if (onNewProject case final create?) _NewProjectCard(onTap: create),
                            if (projects.isNotEmpty) ...[
                              const SizedBox(height: DanaviewSpacing.md),
                              HomeMediaCardRow(
                                key: EditHubKeys.projectsRow,
                                children: [
                                  for (final p in projects.take(editHubRecentLimit))
                                    HomeProjectCard(
                                      project: p,
                                      now: now,
                                      onOpen: onOpenProject == null ? null : () => onOpenProject!(p.id),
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
                          children: [
                            EditHubActionGrid(
                              children: [
                                for (final tool in photoTools)
                                  EditHubActionTile(
                                    key: tool.key,
                                    icon: tool.icon,
                                    label: tool.label,
                                    onTap: () => unawaited(runEditHubPhotoTool(context, ref.read, tool)),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      if (documentTools.isNotEmpty)
                        _Section(
                          key: EditHubKeys.document,
                          header: DanaviewSectionHeader.large('Document', padding: _headerPadding(takeFirst())),
                          children: [
                            EditHubActionGrid(
                              children: [
                                for (final tool in documentTools)
                                  EditHubActionTile(
                                    key: tool.key,
                                    icon: tool.icon,
                                    label: tool.label,
                                    onTap: () => unawaited(runEditHubDocumentTool(context, ref.read, tool)),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      if (recent.isNotEmpty)
                        _Section(
                          key: EditHubKeys.recent,
                          header: DanaviewSectionHeader.large('Recent', padding: _headerPadding(takeFirst())),
                          children: [
                            DanaviewGroupedList(
                              children: [
                                for (final item in recent)
                                  switch (item) {
                                    EditHubRecentProject(:final project) => DanaviewListTile(
                                        key: item.key,
                                        leading: const DanaviewIconTile(Icons.movie_edit),
                                        title: project.name,
                                        subtitle: 'Video project · ${homeProjectEditedLabel(project.updatedAt, now)}',
                                        showChevron: true,
                                        borderRadius: BorderRadius.zero,
                                        semanticLabel: 'Video project ${project.name}',
                                        onTap: onOpenProject == null ? null : () => onOpenProject!(project.id),
                                      ),
                                    EditHubRecentFile(:final entry, :final kind) => DanaviewListTile(
                                        key: item.key,
                                        leading: const DanaviewIconTile(Icons.picture_as_pdf_outlined),
                                        title: entry.displayName,
                                        subtitle: '$kind · ${homeProjectEditedLabel(entry.addedAt, now).replaceFirst('Edited', 'Saved')}',
                                        showChevron: true,
                                        borderRadius: BorderRadius.zero,
                                        semanticLabel: '$kind ${entry.displayName}',
                                        onTap: () => unawaited(openEditHubRecentFile(context, ref.read, entry)),
                                      ),
                                  },
                              ],
                            ),
                          ],
                        ),
                    ],
                  );
                },
              ),
      ),
    );
  }
}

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

/// The Video section's primary card: the one red surface of the hub.
class _NewProjectCard extends StatelessWidget {
  const _NewProjectCard({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return DanaviewPressable.builder(
      key: EditHubKeys.newProject,
      semanticLabel: 'New project',
      onTap: onTap,
      builder: (context, state) => Container(
        constraints: const BoxConstraints(minHeight: 72),
        padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.lg, vertical: DanaviewSpacing.md),
        decoration: DanaviewDepth.primary(borderRadius: DanaviewRadius.cardAll),
        foregroundDecoration: DanaviewDepth.focusRing(focused: state.focused, borderRadius: DanaviewRadius.cardAll),
        child: Row(
          children: [
            const SizedBox.square(
              dimension: 40,
              child: DecoratedBox(
                decoration: ShapeDecoration(color: Color(0x33FFFFFF), shape: CircleBorder()),
                child: Icon(Icons.add_rounded, size: 24, color: DanaviewColors.textPrimary),
              ),
            ),
            const SizedBox(width: DanaviewSpacing.md),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'New project',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.body.copyWith(fontSize: 17, fontWeight: FontWeight.w600, color: DanaviewColors.textPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Start from videos, photos and music',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.caption.copyWith(color: const Color(0xD9FFFFFF)),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, size: 22, color: Color(0xD9FFFFFF)),
          ],
        ),
      ),
    );
  }
}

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
                    child: i < row.length
                        ? ConstrainedBox(constraints: BoxConstraints(minHeight: math.max(96, width * 0.66)), child: row[i])
                        : null,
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
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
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
