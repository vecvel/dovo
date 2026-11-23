import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../shell/dovo_tab_shell.dart';

/// Side padding of library content: [DovoSpacing.pageGutter] each side (no cap).
EdgeInsets dovoLibraryInsets(double width) => DovoSpacing.pageInsets(width);

/// The gap from a pushed screen's top bar (its separator line) to the visible top of its first
/// content: a card's edge, or the capitals of a leading title or paragraph (trimmed with
/// `LeadingSpaceTrim.toFirstText`). The same as the Home tabs' `homeTabTopInset`.
const double dovoInnerTopInset = DovoSpacing.lg;

/// The narrowest card of a library grid (~280 pt; 264 so a 600 pt window gets two columns).
const double dovoLibraryGridMinTileWidth = 264;

/// The gap between library grid cards, both ways.
const double dovoLibraryGridGap = DovoSpacing.md;

/// The content width from which library lists become card grids: a 600 pt window minus its
/// 24 pt gutters. Phones keep list rows.
const double dovoLibraryGridMinContentWidth = 600 - 2 * DovoSpacing.xl;

/// How many grid columns fit [contentWidth] (1 = keep the list rows).
int dovoLibraryGridColumns(double contentWidth) {
  if (contentWidth < dovoLibraryGridMinContentWidth) return 1;
  return math.max(
    1,
    ((contentWidth + dovoLibraryGridGap) / (dovoLibraryGridMinTileWidth + dovoLibraryGridGap)).floor(),
  );
}

/// One card of a library grid (the grid form of a [DovoLibraryGroup] row): a §8 `surface`
/// card, radius 12, with the hairline-depth recipe.
class DovoLibraryCard extends StatelessWidget {
  const DovoLibraryCard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Unclipped so a row's keyboard focus ring is never cut off.
    return DecoratedBox(
      decoration: DovoDepth.card(borderRadius: DovoRadius.controlAll, shadows: DovoShadows.none),
      child: child,
    );
  }
}

/// One row of a library grid: [columns] equal-width cells of equal height (the tallest card), the
/// last row padded with empty cells so cards keep their width.
class DovoLibraryGridRow extends StatelessWidget {
  const DovoLibraryGridRow({super.key, required this.columns, required this.children});

  final int columns;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < columns; i++) ...[
            if (i > 0) const SizedBox(width: dovoLibraryGridGap),
            Expanded(child: i < children.length ? DovoLibraryCard(child: children[i]) : const SizedBox.shrink()),
          ],
        ],
      ),
    );
  }
}

/// Library rows that wrap into a card grid where [dovoLibraryGridColumns] fits more than one
/// column, and stay one [DovoLibraryGroup] card (rows split by hairlines) on phones.
class DovoLibraryCardGrid extends StatelessWidget {
  const DovoLibraryCardGrid({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // Its own layer wherever it sits (a Home column, a tab's sliver), so the rows rasterize the same
    // in every host (HOM-07/HOM-08 pixel-equality).
    return RepaintBoundary(child: _grid());
  }

  Widget _grid() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = dovoLibraryGridColumns(constraints.maxWidth);
        if (columns == 1) return DovoLibraryGroup(children: children);
        return Column(
          key: const ValueKey('library-card-grid'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var start = 0; start < children.length; start += columns) ...[
              if (start > 0) const SizedBox(height: dovoLibraryGridGap),
              DovoLibraryGridRow(
                columns: columns,
                children: children.sublist(start, math.min(start + columns, children.length)),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// A lazy sliver grid of [itemCount] library rows in [columns] columns (see
/// [dovoLibraryGridColumns]); callers keep their sliver list when [columns] is 1.
Widget dovoLibrarySliverGrid({
  required int columns,
  required int itemCount,
  required IndexedWidgetBuilder itemBuilder,
}) {
  final rows = (itemCount + columns - 1) ~/ columns;
  return SliverList.separated(
    itemCount: rows,
    separatorBuilder: (_, __) => const SizedBox(height: dovoLibraryGridGap),
    itemBuilder: (context, row) {
      final start = row * columns;
      final end = math.min(start + columns, itemCount);
      return DovoLibraryGridRow(
        columns: columns,
        children: [for (var i = start; i < end; i++) itemBuilder(context, i)],
      );
    },
  );
}

/// A lazy §8 grouped list of [itemCount] library rows: one `surface` card, radius 12, the rows
/// split by inset dividers, built a row at a time so a long list costs only what is on screen.
/// Each row draws its slice of the card (the first rounds the top, the last the bottom).
Widget dovoLibrarySliverGroup({
  Key? key,
  required int itemCount,
  required IndexedWidgetBuilder itemBuilder,
}) {
  const r = Radius.circular(DovoRadius.control);
  return SliverList.builder(
    key: key,
    itemCount: itemCount,
    itemBuilder: (context, i) {
      final first = i == 0;
      final last = i == itemCount - 1;
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: DovoColors.surface,
          shape: DovoDepth.shape(BorderRadius.vertical(top: first ? r : Radius.zero, bottom: last ? r : Radius.zero)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!first) const DovoRowDivider(),
            itemBuilder(context, i),
          ],
        ),
      );
    },
  );
}

/// Thin rounded watched-progress bar.
class DovoProgressLine extends StatelessWidget {
  const DovoProgressLine({
    super.key,
    required this.progress,
    this.height = 3,
    this.color = DovoColors.primary,
  });

  final double progress;
  final double height;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final value = progress.clamp(0.0, 1.0);
    final radius = BorderRadius.circular(height);
    return Semantics(
      label: '${(value * 100).round()}% watched',
      child: Container(
        height: height,
        decoration: BoxDecoration(color: DovoColors.trackBackground, borderRadius: radius),
        alignment: AlignmentDirectional.centerStart,
        child: FractionallySizedBox(
          widthFactor: value,
          heightFactor: 1,
          child: DecoratedBox(decoration: BoxDecoration(color: color, borderRadius: radius)),
        ),
      ),
    );
  }
}

/// A grouped-list row for media, folders and playlists (§8): a neutral icon tile, a 17 pt title,
/// a footnote line with an optional episode badge, an optional progress bar and a compact trailing
/// control.
class DovoLibraryRow extends StatelessWidget {
  const DovoLibraryRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.badge,
    this.progress,
    this.onTap,
    this.dimmed = false,
    this.highlighted = false,
    this.titleMaxLines = 1,
    this.subtitleMaxLines = 1,
    this.semanticLabel,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final String? badge;
  final double? progress;
  final VoidCallback? onTap;

  /// Fades the leading tile and mutes the title (e.g. a missing file); the subtitle switches to the
  /// error color so the explanation stays readable, and [trailing] stays usable.
  final bool dimmed;
  final bool highlighted;
  final int titleMaxLines;

  /// Raise for subtitles that carry instructions rather than metadata.
  final int subtitleMaxLines;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final showProgress = (progress ?? 0) > 0;
    final content = Row(
      children: [
        if (leading != null) ...[
          dimmed ? Opacity(opacity: 0.45, child: leading) : leading!,
          const SizedBox(width: DovoSpacing.md),
        ],
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: titleMaxLines,
                overflow: TextOverflow.ellipsis,
                // Whole-pixel line boxes (22 + 2 + 16), so rows land on the same pixel grid in
                // every host and the HOM-08 crops compare equal.
                style: DovoTextStyles.bodyLarge.copyWith(
                  height: 22 / 17,
                  color: dimmed ? DovoColors.textSecondary : DovoColors.textPrimary,
                ),
              ),
              if (subtitle != null || badge != null) ...[
                const SizedBox(height: 2),
                Row(
                  children: [
                    if (badge != null) ...[
                      DovoBadge(badge!),
                      const SizedBox(width: 6),
                    ],
                    if (subtitle != null)
                      Flexible(
                        child: Text(
                          subtitle!,
                          maxLines: subtitleMaxLines,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.footnote.copyWith(
                            height: 16 / 13,
                            color: dimmed ? DovoColors.errorLight : DovoColors.textSecondary,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
              if (showProgress) ...[
                const SizedBox(height: DovoSpacing.sm),
                DovoProgressLine(progress: progress!),
              ],
            ],
          ),
        ),
      ],
    );

    return DovoPressable.builder(
      onTap: onTap,
      semanticLabel: semanticLabel,
      isButton: onTap != null,
      builder: (context, state) {
        // Owner rule: no hover or press fill; only hardware-keyboard focus tints.
        final background = state.focused
            ? DovoColors.hairlineSubtle
            : highlighted
                ? DovoColors.primarySoft
                : const Color(0x00FFFFFF);
        return AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 4, 8),
          decoration: ShapeDecoration(color: background, shape: DovoDepth.shape(DovoRadius.controlAll)),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
          child: Row(
            children: [
              Expanded(child: content),
              if (trailing != null) ...[
                const SizedBox(width: DovoSpacing.xs),
                trailing!,
              ] else
                const SizedBox(width: 8),
            ],
          ),
        );
      },
    );
  }
}

/// Inset hairline between grouped-list rows: it starts after the 28 pt icon tile (12 + 28 + 12).
class DovoRowDivider extends StatelessWidget {
  const DovoRowDivider({super.key, this.indent = 52});

  final double indent;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsetsDirectional.only(start: indent),
      child: const SizedBox(
        height: DovoBorders.width,
        child: ColoredBox(color: DovoColors.divider),
      ),
    );
  }
}

/// A §8 grouped list of library rows: one `surface` card, radius 12, rows split by inset dividers.
class DovoLibraryGroup extends StatelessWidget {
  const DovoLibraryGroup({super.key, required this.children, this.dividers = true});

  final List<Widget> children;
  final bool dividers;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: DovoDepth.card(borderRadius: DovoRadius.controlAll, shadows: DovoShadows.none),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (dividers && i > 0) const DovoRowDivider(),
            children[i],
          ],
        ],
      ),
    );
  }
}

/// A compact explanatory state that sits inside a section instead of a list (§8 empty state:
/// a neutral icon tile, a 17/600 title, a 15/400 body and one secondary action).
class DovoInlineEmpty extends StatelessWidget {
  const DovoInlineEmpty({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.action,
    this.iconColor = DovoColors.textPrimary,
  });

  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;

  /// The icon colour: white by default; status icons (an error) pass their status colour.
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    return DovoSurface(
      color: DovoColors.surface,
      borderRadius: DovoRadius.controlAll,
      padding: const EdgeInsets.all(DovoSpacing.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DovoIconTile(icon, color: iconColor, size: 40),
          const SizedBox(width: DovoSpacing.md),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 2),
                Text(title, style: DovoTextStyles.rowTitle),
                if (message != null) ...[
                  const SizedBox(height: 4),
                  Text(message!, style: DovoTextStyles.subhead),
                ],
                if (action != null) ...[
                  const SizedBox(height: DovoSpacing.md),
                  action!,
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Library page chrome: an opaque area behind the status bar (and the pinned [topBar]) that [body]
/// scrolls under, so content never looks cut off at the clock; a hairline marks the edge once scrolled.
class DovoLibraryFrame extends StatefulWidget {
  const DovoLibraryFrame({
    super.key,
    this.topBar,
    required this.body,
    this.separatorColor,
    this.separatorWidth,
    this.separatorAtRest = true,
    this.scrolledSeparatorColor,
    this.scrollDepth = 0,
  });

  final Widget? topBar;
  final Widget body;

  /// The colour of the full-width 0.5 pt line under [topBar], kept the same at rest and on scroll;
  /// null uses the default (a subtle hairline that brightens once the body scrolls).
  final Color? separatorColor;

  /// The separator's width; [DovoBorders.width] when null.
  final double? separatorWidth;

  /// The line's colour once the body scrolls (when [separatorColor] is null); the hairline when null.
  final Color? scrolledSeparatorColor;

  /// How deep the scroll view that moves the line sits in [body] (0: [body] itself; a pager of
  /// scrolling tabs is 1).
  final int scrollDepth;

  /// Whether the line under the top bar shows before the body scrolls (tab roots like More and
  /// Editor show it only once content scrolls under the bar, like Library's title).
  final bool separatorAtRest;

  @override
  State<DovoLibraryFrame> createState() => _DovoLibraryFrameState();
}

class _DovoLibraryFrameState extends State<DovoLibraryFrame> {
  bool _scrolled = false;

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth <= widget.scrollDepth && notification.metrics.axis == Axis.vertical) {
      final scrolled = notification.metrics.pixels > notification.metrics.minScrollExtent;
      if (scrolled != _scrolled) setState(() => _scrolled = scrolled);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final edge = widget.separatorColor ??
        (_scrolled
            ? (widget.scrolledSeparatorColor ?? DovoColors.hairline)
        : widget.topBar != null && widget.separatorAtRest
            ? DovoColors.hairlineSubtle
            : DovoColors.hairline.withValues(alpha: 0));
    return Column(
      children: [
        // The window has no native title bar on desktop; this one drags it and holds its buttons.
        if (PlatformBridge.isDesktop && !context.isTouchPlatform) const DovoTitleBar(),
        DecoratedBox(
          decoration: BoxDecoration(
            color: DovoColors.background,
            border: Border(bottom: BorderSide(color: edge, width: widget.separatorWidth ?? DovoBorders.width)),
          ),
          child: SafeArea(bottom: false, child: widget.topBar ?? const SizedBox(width: double.infinity)),
        ),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: SafeArea(
              top: false,
              bottom: false,
              child: NotificationListener<ScrollNotification>(onNotification: _onScroll, child: widget.body),
            ),
          ),
        ),
      ],
    );
  }
}

/// The top bar of every pushed (inner) screen: Back, the title and a one-line subtitle saying what
/// the screen is for, then the screen's actions. Tab roots use `DovoRootTitleBar` instead.
class DovoLibraryTopBar extends StatelessWidget {
  const DovoLibraryTopBar({
    super.key,
    required this.title,
    this.subtitle,
    this.onBack,
    this.actions = const [],
  });

  final String title;
  final String? subtitle;
  final VoidCallback? onBack;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            math.max(4.0, insets.left - 12),
            6,
            math.max(4.0, insets.right - 8),
            6,
          ),
          child: Row(
            children: [
              if (onBack != null)
                DovoIconButton(
                  icon: DovoIcons.back,
                  iconSize: 18,
                  tooltip: 'Back',
                  onPressed: onBack,
                )
              else
                const SizedBox(width: 12),
              const SizedBox(width: DovoSpacing.xs),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DovoTextStyles.title,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DovoTextStyles.caption,
                      ),
                  ],
                ),
              ),
              if (actions.isNotEmpty) ...[
                const SizedBox(width: DovoSpacing.xs),
                ...actions,
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Section title with an optional compact action (capped at half the width). [prominent]
/// gives the §6 `sectionHeader` style of Home and the tabs (20/700 white, 24 above, 8 below);
/// otherwise it is the quiet list-header style.
class DovoLibrarySectionHeader extends StatelessWidget {
  const DovoLibrarySectionHeader(
    this.title, {
    super.key,
    this.action,
    double? topSpacing,
    this.prominent = false,
  }) : _topSpacing = topSpacing;

  final String title;
  final Widget? action;
  final double? _topSpacing;
  final bool prominent;

  /// The gap between the Files Home's Home sections (owner 2026-11-23); see [DovoSectionRhythm].
  static const double filesHomeSectionSpacing = 20;

  @override
  Widget build(BuildContext context) {
    // The caller's spacing, else the page's rhythm (the Home tab's 20 pt), else 24 pt.
    final topSpacing = _topSpacing ?? DovoSectionRhythm.maybeOf(context) ?? DovoSpacing.xl;
    if (!prominent) {
      return DovoSectionHeader(
        title,
        action: action,
        padding: EdgeInsets.fromLTRB(4, topSpacing, 0, DovoSpacing.sm),
      );
    }
    return DovoSectionHeader.large(
      title,
      action: action,
      padding: EdgeInsets.fromLTRB(0, topSpacing, 0, DovoSpacing.sm),
    );
  }
}

/// The space above every [DovoLibrarySectionHeader] below it that sets none: the Files Home's Home
/// tab uses 20 pt (owner 2026-11-23); everywhere else stays at 24 pt.
class DovoSectionRhythm extends InheritedWidget {
  /// Headers below [child] open with [topSpacing].
  const DovoSectionRhythm({super.key, required this.topSpacing, required super.child});

  /// The space above a header.
  final double topSpacing;

  /// The rhythm above [context], or null.
  static double? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<DovoSectionRhythm>()?.topSpacing;

  @override
  bool updateShouldNotify(DovoSectionRhythm oldWidget) => oldWidget.topSpacing != topSpacing;
}

/// Calls [onReturn] when the route becomes visible again after a page on top of it was
/// popped, and when the app comes back to the foreground.
class DovoRefreshOnReturn extends StatefulWidget {
  const DovoRefreshOnReturn({super.key, required this.onReturn, required this.child});

  final VoidCallback onReturn;
  final Widget child;

  @override
  State<DovoRefreshOnReturn> createState() => _DovoRefreshOnReturnState();
}

class _DovoRefreshOnReturnState extends State<DovoRefreshOnReturn> with WidgetsBindingObserver {
  /// The secondary animations watched: this page's route and, under the phone tab shell, the
  /// route holding the shell (screens pushed from a tab cover the shell, not the tab's route).
  List<Animation<double>> _secondaries = const [];
  bool _covered = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = [
      ModalRoute.of(context)?.secondaryAnimation,
      DovoTabShellScope.maybeOf(context)?.routeSecondaryAnimation,
    ].whereType<Animation<double>>().toList();
    if (next.length == _secondaries.length && [for (var i = 0; i < next.length; i++) next[i] == _secondaries[i]].every((same) => same)) {
      return;
    }
    for (final animation in _secondaries) {
      animation.removeStatusListener(_onSecondaryStatus);
    }
    _secondaries = next;
    for (final animation in next) {
      animation.addStatusListener(_onSecondaryStatus);
    }
  }

  void _onSecondaryStatus(AnimationStatus status) {
    if (status == AnimationStatus.forward || status == AnimationStatus.completed) {
      _covered = true;
    } else if (status == AnimationStatus.dismissed && _covered) {
      _covered = false;
      widget.onReturn();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) widget.onReturn();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final animation in _secondaries) {
      animation.removeStatusListener(_onSecondaryStatus);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
