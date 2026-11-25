// The Home's editor projects (DESIGN_SYSTEM §10.3 and §10.4): the Overview's Recent projects
// section (the newest two project cards, "See all" in the header), the Videos tab's Projects row
// (a "New project" card, then the project cards, "See all" in the header) and the Projects screen
// that "See all" opens (every project in a card grid, with "New project" as the screen's one
// primary button and "Manage" opening the editor's own project list).
//
// This package never imports the editor (ARCH v1.2 rule 23): the app root maps the editor's
// project list onto [HomeProject]s by overriding [homeProjectsProvider] (lib/wiring), and opens a
// project or the New project sheet through [HomeCallbacks.onOpenProject] and
// [HomeCallbacks.onNewProject]. Without the editor the list stays empty and both are hidden.

import 'dart:io' show File;
import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library_widgets.dart';
import 'home_callbacks.dart';
import 'home_media_card.dart' show HomeMediaCard;
import 'home_tab_host.dart' show homeTabTopInset;
import 'home_tabs.dart';

/// One editor project as the Home shows it.
@immutable
class HomeProject {
  /// A project [id] named [name], last edited at [updatedAt].
  const HomeProject({
    required this.id,
    required this.name,
    required this.updatedAt,
    this.thumbnailPath,
    this.details,
    this.aspectRatio,
  });

  /// The editor's project id (the router opens `/editor/<id>`).
  final String id;

  /// The project name.
  final String name;

  /// The last change.
  final DateTime updatedAt;

  /// The absolute poster path, or null (a neutral placeholder is drawn).
  final String? thumbnailPath;

  /// The length and canvas aspect (`1:24 · 9:16`) the editor's Projects screen shows before
  /// "Edited …", or null.
  final String? details;

  /// The canvas aspect (width / height) the poster is letterboxed to, or null (16:9).
  final double? aspectRatio;

  @override
  bool operator ==(Object other) =>
      other is HomeProject &&
      other.id == id &&
      other.name == name &&
      other.updatedAt == updatedAt &&
      other.thumbnailPath == thumbnailPath &&
      other.details == details &&
      other.aspectRatio == aspectRatio;

  @override
  int get hashCode => Object.hash(id, name, updatedAt, thumbnailPath, details, aspectRatio);
}

/// The editor's projects, most recently edited first. Empty unless the app root overrides it
/// (only where the editor runs and was wired), so the Projects section stays hidden.
final homeProjectsProvider = Provider<List<HomeProject>>((ref) => const [], name: 'homeProjectsProvider');

/// The current time for the "Edited 2 h ago" lines (overridden in tests).
final homeProjectsClockProvider = Provider<DateTime Function()>((ref) => DateTime.now, name: 'homeProjectsClockProvider');

const List<String> _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "Edited just now", "Edited 5 min ago", "Edited 2 h ago", "Edited yesterday", "Edited 3 days
/// ago", "Edited 12 Oct", "Edited 12 Oct 2025" (the editor's Projects screen wording).
String homeProjectEditedLabel(DateTime updatedAt, DateTime now) {
  final diff = now.difference(updatedAt);
  if (diff.inMinutes < 1) return 'Edited just now';
  if (diff.inHours < 1) return 'Edited ${diff.inMinutes} min ago';
  final local = updatedAt.toLocal();
  final today = now.toLocal();
  final days = DateTime(today.year, today.month, today.day).difference(DateTime(local.year, local.month, local.day)).inDays;
  if (days <= 0) return 'Edited ${diff.inHours} h ago';
  if (days == 1) return 'Edited yesterday';
  if (days < 7) return 'Edited $days days ago';
  final date = '${local.day} ${_months[local.month - 1]}';
  return local.year == today.year ? 'Edited $date' : 'Edited $date ${local.year}';
}

/// How many project cards the Overview's Recent projects section shows at most.
const int homeProjectsOverviewLimit = 2;

/// Opens the one Projects screen (the editor's) from [context]; Home's own projects page only
/// stands in where the app wired no editor screen (owner 2026-11-25: one Projects screen).
void homeOpenProjectsScreen(BuildContext context) {
  final open = HomeCallbacksScope.of(context).onOpenProjects;
  if (open != null) {
    open();
    return;
  }
  const HomeDestinationRequestNotification(HomeDestination.projects).dispatch(context);
}

/// One project card, drawn exactly like the editor's Projects screen card on phones (its grid
/// layout): a surface card with the poster letterboxed in a 16:9 area, the name and the one-line
/// meta (`1:24 · 9:16 · Edited 2 h ago`, or just "Edited …").
class HomeProjectCard extends StatelessWidget {
  /// The card of [project]; [onOpen] opens it in the editor.
  const HomeProjectCard({super.key, required this.project, required this.now, this.onOpen});

  /// The project.
  final HomeProject project;

  /// The current time.
  final DateTime now;

  /// Opens the project.
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final edited = homeProjectEditedLabel(project.updatedAt, now);
    final details = project.details;
    final meta = details == null || details.isEmpty ? edited : '$details · $edited';
    return KeyedSubtree(
      key: ValueKey('home-project-${project.id}'),
      // The video card's own layout (owner 2026-11-26): the poster flush to the edges, then the
      // name and meta centred under it, so project and video cards read as one family.
      child: HomeMediaCard(
        title: project.name,
        subtitle: meta,
        icon: DovoIcons.project,
        showPlay: false,
        semanticLabel: 'Project ${project.name}, $meta',
        onTap: onOpen,
        thumbnail: _ProjectPoster(path: project.thumbnailPath, aspectRatio: project.aspectRatio ?? 16 / 9),
      ),
    );
  }
}

/// The height of a project card's name row in [context]: the Projects screen card's 36 pt More
/// button, whose target grows to 44 pt on touch platforms.
double homeProjectNameRowHeight(BuildContext context) => context.isTouchPlatform ? DovoSpacing.minTapTarget : 36;

/// The Projects screen card's frame (project_card.dart, grid layout): the poster area, then the
/// name (headline, semibold) and the meta (caption, secondary) under `sm`/`md` padding.
class _ProjectCardShell extends StatelessWidget {
  const _ProjectCardShell({required this.title, required this.meta, required this.semanticLabel, required this.poster, this.onTap});

  final String title;
  final String meta;
  final String semanticLabel;
  final Widget poster;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return DovoPressable(
      onTap: onTap,
      semanticLabel: semanticLabel,
      borderRadius: DovoRadius.mediaAll,
      child: DovoSurface(
        // The poster runs to the card's edge: no hairline drawn over it (owner 2026-11-25).
        border: false,
        color: DovoColors.surface,
        shadow: DovoShadow.subtle,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(aspectRatio: 16 / 9, child: ExcludeSemantics(child: poster)),
            Padding(
              padding: const EdgeInsets.fromLTRB(DovoSpacing.md, DovoSpacing.sm, DovoSpacing.md, DovoSpacing.md),
              child: ExcludeSemantics(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // As tall as the Projects card's name row with its More button, so both
                    // cards have one height.
                    ConstrainedBox(
                      constraints: BoxConstraints(minHeight: homeProjectNameRowHeight(context)),
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.headline.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A poster covering the 16:9 area (cropped), or the placeholder tile
/// (the Projects screen's `ProjectPoster`).
class _ProjectPoster extends StatelessWidget {
  const _ProjectPoster({required this.path, required this.aspectRatio, this.icon = DovoIcons.project});

  final String? path;
  final double aspectRatio;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final poster = path;
    final placeholder = _PosterPlaceholder(icon: icon);
    // The poster covers the whole 16:9 area, cropped like any thumbnail (owner 2026-11-25).
    return ColoredBox(
      color: DovoColors.surfaceElevatedHigher,
      child: SizedBox.expand(
          child: poster == null
              ? placeholder
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final dpr = MediaQuery.devicePixelRatioOf(context);
                    final width = constraints.hasBoundedWidth ? constraints.maxWidth : 320.0;
                    return Image.file(
                      File(poster),
                      fit: BoxFit.cover,
                      cacheWidth: math.max(1, (width * dpr).round()),
                      gaplessPlayback: true,
                      excludeFromSemantics: true,
                      errorBuilder: (context, error, stack) => placeholder,
                    );
                  },
                ),
      ),
    );
  }
}

class _PosterPlaceholder extends StatelessWidget {
  const _PosterPlaceholder({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: DovoColors.surfaceElevated,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final side = math.min(constraints.maxWidth, constraints.maxHeight);
          if (!side.isFinite || side < 20) return const SizedBox.expand();
          return Center(child: DovoIconTile(icon, size: math.min(40, side * 0.7)));
        },
      ),
    );
  }
}

/// The gap between project cards, both ways (the Projects screen's).
const double homeProjectCardGap = 12;

/// The narrowest project card (the Projects screen's grid minimum).
const double _homeProjectMinCardWidth = 160;

/// Columns of project cards in a content [width]: the Projects screen's grid,
/// `clamp(floor((width + 12) / (160 + 12)), 2, 8)`.
int homeProjectColumns(double width) =>
    ((width + homeProjectCardGap) / (_homeProjectMinCardWidth + homeProjectCardGap)).floor().clamp(2, 8);

/// The width of one project card in a content [width]: a Projects screen grid column (179 pt in a
/// 402 pt window's 370 pt column).
double homeProjectCardWidth(double width) {
  if (!width.isFinite || width <= 0) return _homeProjectMinCardWidth;
  final columns = homeProjectColumns(width);
  return math.max(0.0, (width - homeProjectCardGap * (columns - 1)) / columns);
}

/// An eager grid of project cards laid out like the Projects screen's: [homeProjectColumns]
/// columns, 12 pt gaps, each card as tall as its content.
class HomeProjectGrid extends StatelessWidget {
  /// A grid of [children] (project cards).
  const HomeProjectGrid({super.key, required this.children});

  /// The cards.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = homeProjectColumns(constraints.maxWidth);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var start = 0; start < children.length; start += columns) ...[
              if (start > 0) const SizedBox(height: homeProjectCardGap),
              _homeProjectGridRow(children, start, columns),
            ],
          ],
        );
      },
    );
  }
}

Widget _homeProjectGridRow(List<Widget> cards, int start, int columns) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < columns; i++) ...[
          if (i > 0) const SizedBox(width: homeProjectCardGap),
          Expanded(child: start + i < cards.length ? cards[start + i] : const SizedBox.shrink()),
        ],
      ],
    );

/// One horizontal, scrollable row of project cards, each a Projects screen grid column wide
/// ([homeProjectCardWidth]). Clipped to its column at the sides only, so a focus ring is never cut.
class HomeProjectCardRow extends StatelessWidget {
  /// A row of [children] (project cards).
  const HomeProjectCardRow({super.key, required this.children});

  /// The cards.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cardWidth = homeProjectCardWidth(constraints.maxWidth);
        return ClipRect(
          clipper: const _SidesClipper(),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0) const SizedBox(width: homeProjectCardGap),
                  SizedBox(width: cardWidth, child: children[i]),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Clips at the left and right edges only, with room above and below for focus rings.
class _SidesClipper extends CustomClipper<Rect> {
  const _SidesClipper();

  @override
  Rect getClip(Size size) => Rect.fromLTRB(0, -DovoSpacing.sm, size.width, size.height + DovoSpacing.sm);

  @override
  bool shouldReclip(_SidesClipper oldClipper) => false;
}

/// The Overview's Recent projects section (§10.3): the newest project cards ([limit]) with "See
/// all" in the header, which opens the Projects screen. It draws nothing without projects or
/// without an open callback.
class HomeProjectsSection extends ConsumerWidget {
  /// The section.
  const HomeProjectsSection({super.key, this.limit = homeProjectsOverviewLimit});

  /// How many cards at most.
  final int limit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final callbacks = HomeCallbacksScope.of(context);
    final projects = ref.watch(homeProjectsProvider);
    final open = callbacks.onOpenProject;
    if (projects.isEmpty || open == null) return const SizedBox.shrink(key: ValueKey('home-projects-hidden'));
    final now = ref.watch(homeProjectsClockProvider)();
    return Column(
      key: const ValueKey('home-projects'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Recent projects',
          prominent: true,
          action: DovoButton.text(
            key: const ValueKey('home-projects-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => homeOpenProjectsScreen(context),
          ),
        ),
        HomeProjectGrid(
          key: const ValueKey('home-projects-grid'),
          children: [
            for (final p in projects.take(limit)) HomeProjectCard(project: p, now: now, onOpen: () => open(p.id)),
          ],
        ),
      ],
    );
  }
}

/// The Projects screen's body (§10.4): every project as a card grid, with "New project" as the
/// screen's one primary button; an empty state with the same button when there are none.
/// "Manage" (the editor's own project list) sits in the screen's top bar
/// ([HomeProjectsManageButton]) or, with [showHeader], in a "Projects" header over the grid.
class HomeProjectsTab extends ConsumerWidget {
  /// The body.
  const HomeProjectsTab({super.key, this.showHeader = true});

  /// Draws the "Projects" header with Manage (off inside the Projects screen, whose top bar has
  /// both).
  final bool showHeader;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final callbacks = HomeCallbacksScope.of(context);
    final projects = ref.watch(homeProjectsProvider);
    final now = ref.watch(homeProjectsClockProvider)();
    final open = callbacks.onOpenProject;
    final create = callbacks.onNewProject;
    final newProject = create == null
        ? null
        : DovoButton.primary(
            key: const ValueKey('home-projects-new'),
            label: 'New project',
            icon: DovoIcons.add,
            onPressed: create,
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final padding = insets.copyWith(top: homeTabTopInset, bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl);
        final columns = homeProjectColumns(constraints.maxWidth - padding.horizontal);
        return CustomScrollView(
          key: const PageStorageKey('home-projects-tab'),
          slivers: [
            // The frame's header overlays the page's top.
            const DovoFrameTopInsetSliver(),
            if (showHeader)
              SliverPadding(
                padding: padding.copyWith(bottom: 0),
                sliver: const SliverToBoxAdapter(child: _ProjectsHeader()),
              )
            else
              SliverToBoxAdapter(child: SizedBox(height: padding.top)),
            if (projects.isEmpty)
              SliverPadding(
                padding: padding.copyWith(top: 0),
                sliver: SliverToBoxAdapter(
                  child: DovoInlineEmpty(
                    key: const ValueKey('home-projects-empty'),
                    icon: DovoIcons.project,
                    title: 'No projects yet',
                    message: 'Edit videos and photos, then export them back to your library.',
                    action: newProject,
                  ),
                ),
              )
            else ...[
              if (newProject != null)
                SliverPadding(
                  padding: padding.copyWith(top: 0, bottom: DovoSpacing.md),
                  sliver: SliverToBoxAdapter(child: Align(alignment: AlignmentDirectional.centerStart, child: newProject)),
                ),
              SliverPadding(
                padding: padding.copyWith(top: 0),
                sliver: SliverList.builder(
                  key: const ValueKey('home-projects-tab-grid'),
                  itemCount: (projects.length / columns).ceil(),
                  itemBuilder: (context, row) => Padding(
                    padding: EdgeInsets.only(top: row == 0 ? 0 : homeProjectCardGap),
                    child: _homeProjectGridRow(
                      [
                        for (final p in projects.skip(row * columns).take(columns))
                          HomeProjectCard(project: p, now: now, onOpen: open == null ? null : () => open(p.id)),
                      ],
                      0,
                      columns,
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// The "Projects" header over the project grid, with Manage.
class _ProjectsHeader extends StatelessWidget {
  const _ProjectsHeader();

  @override
  Widget build(BuildContext context) => const DovoLibrarySectionHeader(
        'Projects',
        prominent: true,
        topSpacing: 0,
      );
}

/// "Manage": opens the editor's own project list (the Projects screen's top bar, or the header of
/// [HomeProjectsTab]). Draws nothing when the app gave no `onOpenProjects`.
class HomeProjectsManageButton extends StatelessWidget {
  /// The button.
  const HomeProjectsManageButton({super.key});

  @override
  Widget build(BuildContext context) {
    final openAll = HomeCallbacksScope.of(context).onOpenProjects;
    if (openAll == null) return const SizedBox.shrink();
    return DovoButton.text(
      key: const ValueKey('home-projects-manage'),
      label: 'Manage',
      size: DovoButtonSize.sm,
      onPressed: openAll,
    );
  }
}

/// Whether the Videos tab shows its Projects row: the app opens or creates projects (only where
/// the editor runs and was wired) on an editor platform.
bool homeProjectsRowShown(BuildContext context) {
  final callbacks = HomeCallbacksScope.of(context);
  final available = callbacks.onOpenProject != null || callbacks.onNewProject != null;
  return homeProjectsShown(platform: Theme.of(context).platform, projectsAvailable: available);
}

/// The Videos tab's Projects section (editor only): one horizontal row whose first card is "New
/// project", then the project cards, most recently edited first; "See all" opens the Projects
/// screen. It draws nothing where the editor is not wired, or when it would hold no card.
class HomeProjectsRow extends ConsumerWidget {
  /// The row.
  const HomeProjectsRow({super.key, this.topSpacing});

  /// Space above the header (the header's default when null).
  final double? topSpacing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final callbacks = HomeCallbacksScope.of(context);
    final projects = ref.watch(homeProjectsProvider);
    final open = callbacks.onOpenProject;
    final create = callbacks.onNewProject;
    if (!homeProjectsRowShown(context) || (projects.isEmpty && create == null)) {
      return const SizedBox.shrink(key: ValueKey('home-projects-row-hidden'));
    }
    final now = ref.watch(homeProjectsClockProvider)();
    return Column(
      key: const ValueKey('home-projects-row'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoLibrarySectionHeader(
          'Projects',
          prominent: true,
          topSpacing: topSpacing ?? DovoSpacing.section,
          action: DovoButton.text(
            key: const ValueKey('home-projects-row-see-all'),
            label: 'See all',
            size: DovoButtonSize.sm,
            onPressed: () => homeOpenProjectsScreen(context),
          ),
        ),
        HomeProjectCardRow(
          children: [
            if (create != null)
              KeyedSubtree(
                key: const ValueKey('home-projects-new-card'),
                child: _ProjectCardShell(
                  title: 'New project',
                  meta: 'Edit videos and photos',
                  semanticLabel: 'New project',
                  poster: const _ProjectPoster(path: null, aspectRatio: 16 / 9, icon: DovoIcons.add),
                  onTap: create,
                ),
              ),
            for (final p in projects) HomeProjectCard(project: p, now: now, onOpen: open == null ? null : () => open(p.id)),
          ],
        ),
      ],
    );
  }
}
