import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';


import '../shell/dovo_tab_shell.dart';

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
        // The row's fill follows the card; each row but the first draws the divider above it.
        child: DovoGroupScope(
          corners: DovoGroupScope.cornersAt(i, itemCount),
          divided: !first,
          child: itemBuilder(context, i),
        ),
      );
    },
  );
}

/// Thin circular progress track around [child], filled clockwise from the top.
///
/// When [showTrackWhenZero] is false (the default for video ⋯ buttons), zero/null progress renders
/// [child] without a ring. `_NowPlayingCard` sets [showTrackWhenZero] true to keep the subtle ring.
class DovoProgressRing extends StatelessWidget implements DovoEdgeBleed {
  const DovoProgressRing({
    super.key,
    required this.progress,
    required this.child,
    this.diameter = DovoControlSizes.md,
    this.strokeWidth = DovoBorders.strokeWidth,
    this.showTrackWhenZero = false,
  });

  final double? progress;
  final Widget child;
  final double diameter;
  final double strokeWidth;
  final bool showTrackWhenZero;

  bool get _active => showTrackWhenZero || (progress ?? 0) > 0;

  @override
  double edgeBleed(BuildContext context) {
    if (_active) return DovoRowMetrics.targetBleed(context, diameter);
    return switch (child) {
      final DovoEdgeBleed control => control.edgeBleed(context),
      _ => 0,
    };
  }

  @override
  Widget build(BuildContext context) {
    final value = (progress ?? 0).clamp(0.0, 1.0);
    final active = _active;
    // Keep a fixed widget tree shape around [child] so transitioning between 0 and >0 progress
    // while playback ticks does not remount stateful descendants such as DovoMenuAnchor.
    return Semantics(
      label: !showTrackWhenZero && value > 0 ? '${(value * 100).round()}% watched' : null,
      child: CustomPaint(
        foregroundPainter: active
            ? _RingPainter(value, diameter: diameter, strokeWidth: strokeWidth)
            : null,
        child: child,
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.progress, {required this.diameter, required this.strokeWidth});

  final double progress;
  final double diameter;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: (diameter - strokeWidth) / 2,
    );
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..color = DovoColors.textPrimary.withValues(alpha: 0.14);
    canvas.drawOval(ring, track);
    if (progress <= 0) return;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = DovoColors.primaryLight;
    canvas.drawArc(ring, -math.pi / 2, 2 * math.pi * progress, false, arc);
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.progress != progress || old.diameter != diameter || old.strokeWidth != strokeWidth;
}

/// A compact 3-dots menu trigger (`32` pt) with an optional watched [progress] ring around it.
///
/// Keeping the button's visual circle equal to the ring's diameter (`DovoSpacing.xxl`) ensures the
/// open/active fill stays inside the progress ring across Home, playlists and folders.
class DovoMediaMoreButton extends StatelessWidget implements DovoEdgeBleed {
  const DovoMediaMoreButton({
    super.key,
    required this.entries,
    this.progress,
    this.tooltip = 'More',
  });

  static const double _size = DovoControlSizes.compact;
  static const double _iconSize = DovoIconSizes.md;

  final List<DovoMenuEntry> entries;
  final double? progress;
  final String tooltip;

  DovoProgressRing get _ring => DovoProgressRing(
        progress: progress,
        diameter: _size,
        child: DovoMenuIconTrigger(
          icon: DovoIcons.more,
          tooltip: tooltip,
          size: _size,
          iconSize: _iconSize,
          entries: entries,
        ),
      );

  @override
  double edgeBleed(BuildContext context) => _ring.edgeBleed(context);

  @override
  Widget build(BuildContext context) => _ring;
}

/// A grouped-list row for media, folders and video playlists (§8): a neutral icon tile, a 17 pt title,
/// a footnote line with an optional episode badge and a compact trailing control.
class DovoLibraryRow extends StatelessWidget {
  const DovoLibraryRow({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.badge,
    this.onTap,
    this.onLongPress,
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
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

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
    final content = Column(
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
      ],
    );

    return DovoPressable.builder(
      onTap: onTap,
      onLongPress: onLongPress,
      semanticLabel: semanticLabel,
      isButton: onTap != null,
      builder: (context, state) {
        // Owner rule: no hover or press fill; only hardware-keyboard focus tints.
        final background = state.focused
            ? DovoColors.hairlineSubtle
            : highlighted
                ? DovoColors.primarySoft
                : const Color(0x00FFFFFF);
        // Outside a card in a sheet, the row's drawing reaches over the sheet's padding.
        return DovoRowBleed.wrap(context, AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          // Inside a grouped card the fill follows the card's corners; on its own it is rounded.
          decoration: ShapeDecoration(
            color: background,
            shape: DovoDepth.shape(DovoGroupScope.cornersOf(context) ?? DovoRadius.controlAll),
          ),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
          // The shared row layout: 12 pt to what the row draws on every side, the leading sized to
          // the texts, the divider under the text.
          child: DovoRowFrame(
            twoLine: subtitle != null || badge != null,
            leading: leading == null ? null : (dimmed ? Opacity(opacity: 0.45, child: leading) : leading),
            trailing: trailing,
            content: content,
          ),
        ));
      },
    );
  }
}

/// A hairline between items that are not rows (rows draw their own, under their text).
class DovoRowDivider extends StatelessWidget {
  const DovoRowDivider({super.key, this.indent = DovoRowMetrics.inset});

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
