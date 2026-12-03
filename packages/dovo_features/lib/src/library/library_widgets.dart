import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, clampDouble;
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';


import '../shell/dovo_tab_shell.dart';

/// Side padding of library content: [DovoSpacing.pageGutter] each side (no cap).
EdgeInsets dovoLibraryInsets(double width) => DovoSpacing.pageInsets(width);

/// The gap from a pushed screen's top bar (its separator line) to the visible top of its first
/// content: a card's edge, or the capitals of a leading title or paragraph (trimmed with
/// `LeadingSpaceTrim.toFirstText`). The same as the Home tabs' `homeTabTopInset`.
const double dovoInnerTopInset = DovoSpacing.page;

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
          // Each row's fill follows the card (rounded only on the card's own corners), and each
          // row but the first draws the divider above it, starting under its text.
          for (var i = 0; i < children.length; i++)
            DovoGroupScope(
              corners: DovoGroupScope.cornersAt(i, children.length),
              divided: dividers && i > 0,
              child: children[i],
            ),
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
      child: DovoIconHeading(
        leading: DovoIconTile(icon, color: iconColor),
        title: Padding(
          padding: EdgeInsets.only(top: message == null && action == null ? 0 : 2),
          child: Text(title, style: DovoTextStyles.rowTitle),
        ),
        message: message == null ? null : Text(message!, style: DovoTextStyles.subhead),
        messageGap: 4,
        footer: action,
      ),
    );
  }
}

/// What a [DovoLibraryFrame] tells its body about the header that overlays it.
class DovoLibraryFrameScope extends InheritedWidget {
  const DovoLibraryFrameScope._({required this.topInset, required this.pinnedTop, required super.child});

  /// Content placed below other content rather than under the frame's header: no inset, nothing
  /// pinned (pair it with `MediaQuery.removePadding(removeTop: true)`).
  const DovoLibraryFrameScope.none({super.key, required super.child})
      : topInset = 0,
        pinnedTop = const AlwaysStoppedAnimation<double>(0);

  /// The body's constant top content inset: the header's measured height, status bar included
  /// (0 under a frame whose header doesn't overlay its body). Also the body's
  /// `MediaQuery.paddingOf(context).top`.
  final double topInset;

  /// Where content pinned to the top of the body's scroll view sits right now: just under the
  /// visible part of the header, and never above the status bar. It follows the header frame by
  /// frame while it slides.
  final ValueListenable<double> pinnedTop;

  /// The nearest frame's scope, if any.
  static DovoLibraryFrameScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoLibraryFrameScope>();

  @override
  bool updateShouldNotify(DovoLibraryFrameScope oldWidget) =>
      oldWidget.topInset != topInset || oldWidget.pinnedTop != pinnedTop;
}

/// The first sliver of a [DovoLibraryFrame] body's [CustomScrollView]: the frame's top inset plus
/// [extra], scrolling away like padding. It keeps [DovoLibraryFrameScope.pinnedTop] of the top
/// covered, so pinned headers after it (the Photos tab's month) stay under the frame's header
/// while it shows and under the status bar once it slides away.
class DovoFrameTopInsetSliver extends StatelessWidget {
  /// The inset plus [extra] (the page's own gap above its first content).
  const DovoFrameTopInsetSliver({super.key, this.extra = 0});

  /// Space under the frame's inset, scrolling with it.
  final double extra;

  @override
  Widget build(BuildContext context) {
    final scope = DovoLibraryFrameScope.maybeOf(context);
    return _PinnedInsetSliver(
      extent: (scope?.topInset ?? MediaQuery.paddingOf(context).top) + extra,
      pinned: scope?.pinnedTop ?? const AlwaysStoppedAnimation<double>(0),
    );
  }
}

/// The scroll view of a [DovoLibraryFrame] body: [children] (or [itemCount] rows from
/// [itemBuilder]) under the frame's top inset, [padding] around them. It starts with a
/// [DovoFrameTopInsetSliver], so whatever scrolls into view (a focused field, `ensureVisible`)
/// stops under the header rather than behind it.
class DovoFrameScrollView extends StatelessWidget {
  /// A scroll view of [children].
  const DovoFrameScrollView({
    super.key,
    this.padding = EdgeInsets.zero,
    this.controller,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
    this.physics,
    required List<Widget> this.children,
  })  : itemCount = null,
        itemBuilder = null,
        child = null;

  /// A scroll view of one [child], laid out whole like a [SingleChildScrollView]'s.
  const DovoFrameScrollView.single({
    super.key,
    this.padding = EdgeInsets.zero,
    this.controller,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
    this.physics,
    required Widget this.child,
  })  : itemCount = null,
        itemBuilder = null,
        children = null;

  /// A lazy scroll view of [itemCount] rows.
  const DovoFrameScrollView.builder({
    super.key,
    this.padding = EdgeInsets.zero,
    this.controller,
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
    this.physics,
    required int this.itemCount,
    required IndexedWidgetBuilder this.itemBuilder,
  })  : children = null,
        child = null;

  /// Space around the content; its top is the gap under the frame's inset.
  final EdgeInsets padding;
  final ScrollController? controller;
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;
  final ScrollPhysics? physics;
  final List<Widget>? children;
  final int? itemCount;
  final IndexedWidgetBuilder? itemBuilder;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final children = this.children;
    final child = this.child;
    return CustomScrollView(
      controller: controller,
      physics: physics,
      keyboardDismissBehavior: keyboardDismissBehavior,
      slivers: [
        DovoFrameTopInsetSliver(extra: padding.top),
        SliverPadding(
          padding: padding.copyWith(top: 0),
          sliver: child != null
              ? SliverToBoxAdapter(child: child)
              : children != null
                  ? SliverList.list(children: children)
                  : SliverList.builder(itemCount: itemCount!, itemBuilder: itemBuilder!),
        ),
      ],
    );
  }
}

class _PinnedInsetSliver extends LeafRenderObjectWidget {
  const _PinnedInsetSliver({required this.extent, required this.pinned});

  final double extent;
  final ValueListenable<double> pinned;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderPinnedInsetSliver(extent: extent, pinned: pinned);

  @override
  void updateRenderObject(BuildContext context, _RenderPinnedInsetSliver renderObject) {
    renderObject
      ..extent = extent
      ..pinned = pinned;
  }
}

/// Lays out [extent] of scrollable space and paints nothing, but keeps reporting [pinned] of
/// paint extent once scrolled, which later slivers see as `overlap`: pinned headers sit below it.
class _RenderPinnedInsetSliver extends RenderSliver {
  _RenderPinnedInsetSliver({required double extent, required ValueListenable<double> pinned})
      : _extent = extent,
        _pinned = pinned;

  double get extent => _extent;
  double _extent;
  set extent(double value) {
    if (value == _extent) return;
    _extent = value;
    markNeedsLayout();
  }

  ValueListenable<double> get pinned => _pinned;
  ValueListenable<double> _pinned;
  set pinned(ValueListenable<double> value) {
    if (identical(value, _pinned)) return;
    if (attached) _pinned.removeListener(markNeedsLayout);
    _pinned = value;
    if (attached) _pinned.addListener(markNeedsLayout);
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _pinned.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _pinned.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void performLayout() {
    final c = constraints;
    final pin = math.max(0.0, _pinned.value);
    final layoutExtent = clampDouble(_extent - c.scrollOffset, 0, c.remainingPaintExtent);
    final paintExtent = math.min(math.max(layoutExtent, pin), c.remainingPaintExtent);
    geometry = SliverGeometry(
      scrollExtent: _extent,
      paintExtent: paintExtent,
      layoutExtent: layoutExtent,
      maxPaintExtent: math.max(_extent, pin),
      maxScrollObstructionExtent: pin,
      cacheExtent: calculateCacheOffset(c, from: 0, to: _extent),
    );
  }
}

/// Library page chrome: the header (the status-bar strip and [topBar]) overlays [body], which
/// runs up to the top edge under it with a constant top inset (the header's measured height, given
/// to the body as `MediaQuery.paddingOf(context).top` and [DovoLibraryFrameScope]), so the scroll
/// view's layout never changes while it scrolls.
///
/// The header follows the scroll 1:1 (owner 2026-11-25, iOS style): it slides up with the content
/// once the body has scrolled past the header's own height, comes back as the body scrolls down,
/// and settles fully shown or hidden when the drag or fling ends. It stays put while the body is
/// within a header's height of its top, on a page too short to scroll it away, and through
/// overscroll. A fade from the background ([DovoStatusBarFade]) keeps the status bar legible over
/// whatever has scrolled under it: none at the top, full once content fills it, in proportion
/// between.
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
    this.contentKey,
  });

  /// The bar under the status bar; without one the frame is just the status-bar strip, laid out
  /// above [body] and never hidden.
  final Widget? topBar;
  final Widget body;

  /// The colour of the full-width 0.5 pt line under [topBar], kept the same at rest and on scroll;
  /// null uses the default (a subtle hairline that brightens once the body scrolls).
  final Color? separatorColor;

  /// The separator's width; [DovoBorders.width] when null.
  final double? separatorWidth;

  /// The line's colour once the body scrolls (when [separatorColor] is null); [DovoColors.barSeparator] when null.
  final Color? scrolledSeparatorColor;

  /// How deep the scroll view that moves the header sits in [body] (0: [body] itself); deeper
  /// scroll views (a carousel, a nested list) never move it.
  final int scrollDepth;

  /// Whether the line under the top bar shows before the body scrolls (tab roots like More and
  /// Editor show it only once content scrolls under the bar, like Library's title).
  final bool separatorAtRest;

  /// What [body] shows (a tab, a search). When it changes the header comes back at once: the new
  /// content has its own scroll position, often at its top, where the header always shows.
  final Object? contentKey;

  @override
  State<DovoLibraryFrame> createState() => _DovoLibraryFrameState();
}

enum _FrameSlot { body, header, statusFade }

class _DovoLibraryFrameState extends State<DovoLibraryFrame> with SingleTickerProviderStateMixin {
  /// How far the header has slid up, as a fraction of its height (0 shown, 1 hidden).
  late final AnimationController _hidden = AnimationController(vsync: this, duration: DovoMotion.normal);

  /// The header's measured height, status bar included; null until it is first laid out.
  double? _extent;

  /// The status bar's height (the safe-area top).
  double _safeTop = 0;

  /// [DovoLibraryFrameScope.pinnedTop].
  final ValueNotifier<double> _pinnedTop = ValueNotifier<double>(0);

  /// How much of the status-bar fade shows (0 to 1): how far the page (the sliding header, then the
  /// body) has scrolled under it ([DovoStatusBarFade.opacityFor]).
  final ValueNotifier<double> _fadeOpacity = ValueNotifier<double>(0);

  /// How far the tracked scroll view has scrolled from its top (overscroll counts as the edge).
  double _scrolled = 0;

  /// Whether the body scrolls because the user moves it (a drag and its fling, a wheel or a
  /// trackpad). Only that slides the header away; a jump in code (a list reset, an anchor kept)
  /// can only bring it back.
  bool _userScrolling = false;

  /// The direction of the body's last movement (negative: toward its top).
  double _lastMove = 0;

  /// How far the content has moved toward the top since it last moved on (the quick return).
  double _towardTop = 0;

  /// A deliberate move toward the top this long brings the whole header back at once (the finger's
  /// slop, so a wobble while reading doesn't).
  static const double _quickReturnDistance = kTouchSlop;

  bool get _overlays => widget.topBar != null;

  @override
  void initState() {
    super.initState();
    _hidden
      ..addListener(_updatePinnedTop)
      ..addListener(_updateFade);
  }

  @override
  void didUpdateWidget(DovoLibraryFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.contentKey != oldWidget.contentKey) _hidden.value = 0;
    if (!_overlays) _hidden.value = 0;
  }

  @override
  void dispose() {
    _hidden.dispose();
    _pinnedTop.dispose();
    _fadeOpacity.dispose();
    super.dispose();
  }

  void _updatePinnedTop() {
    final extent = _extent ?? 0;
    _pinnedTop.value = _overlays ? math.max(_safeTop, extent * (1 - _hidden.value)) : 0;
  }

  /// Called from layout with the header's height; a new height becomes the body's inset on the
  /// next frame (the layout keeps the body clear of the header until then).
  void _onHeaderExtent(double extent) {
    if (extent == _extent) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || extent == _extent) return;
      setState(() => _extent = extent);
      _updatePinnedTop();
    });
  }

  /// How far the header may be hidden for [metrics]: as far as the content has scrolled, up to the
  /// header's height, so from the first pixel the header leaves with the content and never uncovers
  /// the content's top inset. Every page that scrolls behaves the same, short ones included (the
  /// header overlays the content, so hiding it never changes the scroll range). Overscroll counts
  /// as the nearest edge.
  double _hideLimit(ScrollMetrics metrics, double extent) {
    final range = metrics.maxScrollExtent - metrics.minScrollExtent;
    if (range <= 0) return 0;
    final pixels = clampDouble(metrics.pixels, metrics.minScrollExtent, metrics.maxScrollExtent);
    return clampDouble(pixels - metrics.minScrollExtent, 0, extent);
  }

  bool _tracks(ViewportNotificationMixin notification, ScrollMetrics metrics) =>
      _overlays && notification.depth <= widget.scrollDepth && metrics.axis == Axis.vertical;

  bool _onScroll(ScrollNotification notification) {
    final metrics = notification.metrics;
    final extent = _extent;
    if (!_tracks(notification, metrics) || extent == null || extent <= 0) return false;
    _onScrolled(metrics);
    final limit = _hideLimit(metrics, extent);
    final hidden = _hidden.value * extent;
    switch (notification) {
      case UserScrollNotification(:final direction):
        _userScrolling = direction != ScrollDirection.idle;
      case ScrollUpdateNotification(:final scrollDelta):
        // The content's own movement, bounce excluded: both ends clamped to the scroll range.
        final now = clampDouble(metrics.pixels, metrics.minScrollExtent, metrics.maxScrollExtent);
        final before =
            clampDouble(metrics.pixels - (scrollDelta ?? 0), metrics.minScrollExtent, metrics.maxScrollExtent);
        final moved = _userScrolling || notification.dragDetails != null ? now - before : math.min(0.0, now - before);
        if (moved != 0) _lastMove = moved;
        if (moved > 0) {
          // Moving on: the header leaves 1:1 with the content (a quick return still running stops
          // where it is and follows the finger from there).
          _towardTop = 0;
          if (_hidden.isAnimating) _hidden.stop();
          _setHidden(clampDouble(_hidden.value * extent + moved, 0, limit) / extent);
        } else if (moved < 0) {
          _towardTop -= moved;
          if (!(_userScrolling || notification.dragDetails != null)) {
            // A jump in code (back to the top, a tab reset): it follows at once, no animation.
            if (_hidden.isAnimating) _hidden.stop();
            _setHidden(clampDouble(hidden + moved, 0, limit) / extent);
          } else if (_towardTop >= _quickReturnDistance && _hidden.value > 0 && !_returning) {
            // The finger moves toward the top: the content scrolls back at its own pace while the
            // header comes back whole, at once (quick return, as video apps do), once deliberate.
            _quickReturn();
          }
        }
        // Never hidden further than the content has scrolled (it would uncover the top inset).
        if (_hidden.value * extent > limit + 0.5 && !_returning) _setHidden(limit / extent);
      case ScrollEndNotification():
        // Near the top the header is attached to the content (hidden as far as it scrolled) and
        // stays exactly there. Further down, a scroll that stopped with it part way settles it in
        // the direction the content last moved, so it never springs against the finger.
        if (_returning) {
          // A quick return finishes on its own.
        } else if (hidden > limit) {
          _animateHidden(limit / extent);
        } else if (limit >= extent && hidden > 0 && hidden < extent) {
          _animateHidden(_lastMove > 0 ? 1 : 0);
        }
      default:
        break;
    }
    return false;
  }

  /// The content or the viewport changed size: a page that got too short, or an offset now
  /// within the header's height of the top, brings the header back.
  bool _onMetrics(ScrollMetricsNotification notification) {
    final metrics = notification.metrics;
    final extent = _extent;
    if (!_tracks(notification, metrics) || extent == null || extent <= 0) return false;
    _onScrolled(metrics);
    final limit = _hideLimit(metrics, extent);
    if (_hidden.value * extent > limit && !_hidden.isAnimating) _animateHidden(limit / extent);
    return false;
  }

  void _onScrolled(ScrollMetrics metrics) {
    _scrolled = clampDouble(metrics.pixels, metrics.minScrollExtent, metrics.maxScrollExtent) - metrics.minScrollExtent;
    _updateFade();
  }

  /// The fade follows whatever has moved under the status bar: the header's own content as it
  /// slides away, then the body's. Both move continuously (the header's quick return animates), so
  /// the fade never switches; once the body's content fills it, it stays full while a returning
  /// header slides in under it.
  void _updateFade() {
    final extent = _extent;
    if (extent == null || !_overlays) return;
    _fadeOpacity.value = DovoStatusBarFade.opacityFor(
      scrolled: _scrolled,
      hidden: _hidden.value * extent,
      contentTop: extent,
      statusBar: _safeTop,
    );
  }

  void _setHidden(double fraction) {
    if (fraction == _hidden.value && !_hidden.isAnimating) return;
    // A jump made while the frame builds or lays out (a list reset to its top) applies after it.
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _hidden.value = fraction;
      });
      return;
    }
    _hidden.value = fraction;
  }

  /// Whether the running animation is a quick return to fully shown.
  bool _returning = false;

  void _quickReturn() {
    _returning = true;
    _hidden
        .animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic)
        .whenCompleteOrCancel(() => _returning = false);
  }

  void _animateHidden(double fraction) {
    if (fraction == _hidden.value) return;
    // A short settle proportional to the distance left, eased out without overshoot.
    final distance = (fraction - _hidden.value).abs();
    _hidden.animateTo(fraction,
        duration: Duration(milliseconds: (80 + 140 * distance).round()), curve: Curves.easeOutCubic);
  }

  @override
  Widget build(BuildContext context) {
    final topBar = widget.topBar;
    final media = MediaQuery.of(context);
    final statusBar = media.padding.top;
    if (statusBar != _safeTop) {
      _safeTop = statusBar;
      _updatePinnedTop();
      _updateFade();
    }
    final desktopTitleBar = PlatformBridge.isDesktop && !context.isTouchPlatform;
    final overlays = _overlays;
    final inset = overlays ? _extent ?? 0 : 0.0;
    final header = DovoBarEdge(
      // Screen title bars carry no separator line (owner 2026-11-25); the edge keeps its space.
      showLine: false,
      child: Padding(
        padding: EdgeInsets.only(top: statusBar),
        child: topBar == null
            ? const SizedBox(width: double.infinity)
            : MediaQuery.removePadding(context: context, removeTop: true, child: topBar),
      ),
    );
    final body = MediaQuery(
      data: media.copyWith(
        padding: media.padding.copyWith(top: inset),
        viewPadding: media.viewPadding.copyWith(top: inset),
      ),
      child: SafeArea(
        top: false,
        bottom: false,
        child: DovoLibraryFrameScope._(
          topInset: inset,
          pinnedTop: _pinnedTop,
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: _onMetrics,
            child: NotificationListener<ScrollNotification>(onNotification: _onScroll, child: widget.body),
          ),
        ),
      ),
    );
    final frame = CustomMultiChildLayout(
      delegate: _FrameLayout(inset: inset, overlays: overlays, onHeaderExtent: _onHeaderExtent),
      children: [
        LayoutId(id: _FrameSlot.body, child: body),
        LayoutId(
          id: _FrameSlot.header,
          child: AnimatedBuilder(
            animation: _hidden,
            builder: (context, child) => Transform.translate(
              offset: Offset(0, -_hidden.value * (_extent ?? 0)),
              child: child,
            ),
            child: RepaintBoundary(child: header),
          ),
        ),
        // Over the header too: its title passes under the status bar as it slides away. At rest
        // nothing has scrolled and the fade is off, so the bar is never dimmed.
        if (overlays && !desktopTitleBar && statusBar > 0)
          LayoutId(
            id: _FrameSlot.statusFade,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: DovoStatusBarFade(statusBar: statusBar, opacity: _fadeOpacity),
              ),
            ),
          ),
      ],
    );
    if (!desktopTitleBar) return frame;
    // The window has no native title bar on desktop; this one drags it and holds its buttons.
    return Column(children: [const DovoTitleBar(), Expanded(child: frame)]);
  }
}

/// The fade under the status bar of a [DovoLibraryFrame] (owner 2026-11-25/26): the content
/// dissolves toward the top of the screen. The background is at [maxOpacity] at the very top and
/// thins out along a quadratic tail over [lengthFactor] status-bar heights, sampled at [steps] stops,
/// so there is no flat band, no slope change and no visible end line.
/// [opacity] (0 to 1) scales it as content scrolls under it; it repaints without rebuilding.
class DovoStatusBarFade extends StatelessWidget {
  /// The fade over a status bar [statusBar] tall, at [opacity].
  const DovoStatusBarFade({super.key, required this.statusBar, required this.opacity});

  /// The status bar's height (the safe-area top).
  final double statusBar;

  /// How much of the fade shows, 0 to 1.
  final ValueListenable<double> opacity;

  /// The fade's length in status-bar heights: long enough that its tail is too gentle to read as
  /// an edge.
  static const double lengthFactor = 2.2;

  /// The background's opacity at the top: as dense as the bars' material.
  static const double maxOpacity = 0.92;

  /// The curve's samples (enough that no step between two stops shows).
  static const int steps = 16;

  /// The fade's height for a [statusBar] that tall.
  static double heightFor(double statusBar) => statusBar * lengthFactor;

  /// The fade's opacity: how much of its height the page has scrolled under it, pixel for pixel.
  /// That is the header's content once the header has slid up by [hidden], or the body's content
  /// once its top, starting at [contentTop] (the header's height), has [scrolled] into it, whichever
  /// is further. None at the very top, full once content fills it, linear in between.
  static double opacityFor({
    required double scrolled,
    required double hidden,
    required double contentTop,
    required double statusBar,
  }) {
    final height = heightFor(statusBar);
    if (height <= 0) return 0;
    final body = scrolled - (contentTop - height);
    return clampDouble(math.max(hidden, body) / height, 0, 1);
  }

  /// The gradient's stops and colours: densest at the top, a quadratic tail to nothing (its slope
  /// also reaches zero at the end, which is what keeps the end from showing as a line).
  static (List<double>, List<Color>) gradient(double statusBar) {
    final stops = <double>[];
    final colors = <Color>[];
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final remaining = 1 - t;
      stops.add(t);
      colors.add(DovoColors.background.withValues(alpha: maxOpacity * remaining * remaining));
    }
    return (stops, colors);
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: heightFor(statusBar),
      width: double.infinity,
      child: CustomPaint(painter: _StatusBarFadePainter(statusBar: statusBar, opacity: opacity)),
    );
  }
}

class _StatusBarFadePainter extends CustomPainter {
  _StatusBarFadePainter({required this.statusBar, required this.opacity}) : super(repaint: opacity);

  final double statusBar;
  final ValueListenable<double> opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final amount = opacity.value;
    if (amount <= 0 || size.isEmpty) return;
    final (stops, colors) = DovoStatusBarFade.gradient(statusBar);
    final rect = Offset.zero & size;
    final shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: stops,
      colors: [for (final c in colors) c.withValues(alpha: c.a * amount)],
    ).createShader(rect);
    canvas.drawRect(rect, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_StatusBarFadePainter oldDelegate) =>
      oldDelegate.statusBar != statusBar || oldDelegate.opacity != opacity;
}

/// Lays the header out first, at the top, and the body under it: full height under an overlaying
/// header whose height is already the body's inset, else starting where the header ends (always
/// for a frame without a top bar; for one frame when an overlaying header is new or changed size).
class _FrameLayout extends MultiChildLayoutDelegate {
  _FrameLayout({required this.inset, required this.overlays, required this.onHeaderExtent});

  final double inset;
  final bool overlays;
  final ValueChanged<double> onHeaderExtent;

  @override
  void performLayout(Size size) {
    final header = layoutChild(
      _FrameSlot.header,
      BoxConstraints(minWidth: size.width, maxWidth: size.width, maxHeight: size.height),
    );
    positionChild(_FrameSlot.header, Offset.zero);
    onHeaderExtent(header.height);
    final top = overlays ? math.max(0.0, header.height - inset) : header.height;
    layoutChild(_FrameSlot.body, BoxConstraints.tight(Size(size.width, math.max(0.0, size.height - top))));
    positionChild(_FrameSlot.body, Offset(0, top));
    if (hasChild(_FrameSlot.statusFade)) {
      layoutChild(_FrameSlot.statusFade, BoxConstraints(minWidth: size.width, maxWidth: size.width));
      positionChild(_FrameSlot.statusFade, Offset.zero);
    }
  }

  @override
  bool shouldRelayout(_FrameLayout oldDelegate) => oldDelegate.inset != inset || oldDelegate.overlays != overlays;
}

/// The top bar of every pushed (inner) screen: Back, the title and a one-line subtitle saying what
/// the screen is for, then the screen's actions. Tab roots use `DovoRootTitleBar` instead.
class DovoLibraryTopBar extends StatelessWidget {
  const DovoLibraryTopBar({
    super.key,
    required this.title,
    this.subtitle,
    this.onBack,
    this.backKey,
    this.actions = const [],
  });

  final String title;
  final String? subtitle;
  final VoidCallback? onBack;
  final Key? backKey;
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
                  key: backKey,
                  icon: DovoIcons.back,
                  iconSize: DovoIconSizes.md,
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

  /// The caller's space above the title; null uses the app's section rhythm ([DovoSpacing.section]).
  double? get topSpacing => _topSpacing;
  final bool prominent;

  @override
  Widget build(BuildContext context) {
    // The caller's spacing, else the app's section rhythm (DovoSpacing.section, 20 pt).
    final topSpacing = _topSpacing ?? DovoSpacing.section;
    // The title starts where the card's content does (12 pt in) on a quiet header and at the
    // card's edge on a large one; the action's label ends the same distance from the other edge,
    // its padding reaching past it. Over rows that sit on the page rather than in a card (they
    // reach over the gutter, DovoRowBleed), it starts where their text does.
    final inset = prominent ? 0.0 : DovoRowMetrics.inset - DovoRowBleed.of(context);
    final bleed = switch (action) {
      final DovoEdgeBleed control => control.edgeBleed(context),
      _ => 0.0,
    };
    final end = inset - bleed;
    final shifted = action == null || end >= 0
        ? action
        : Transform.translate(
            offset: Offset(Directionality.of(context) == TextDirection.rtl ? end : -end, 0),
            child: action,
          );
    final padding = EdgeInsetsDirectional.fromSTEB(inset, topSpacing, end < 0 ? 0 : end, DovoSpacing.sm);
    return prominent
        ? DovoSectionHeader.large(title, action: shifted, padding: padding)
        : DovoSectionHeader(title, action: shifted, padding: padding);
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
