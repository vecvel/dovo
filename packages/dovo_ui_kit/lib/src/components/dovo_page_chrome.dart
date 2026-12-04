import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, clampDouble;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../icons/dovo_icons.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_icon_button.dart';
import 'dovo_icon_heading.dart';
import 'dovo_list_tile.dart';
import 'dovo_row_layout.dart';
import 'dovo_section_header.dart';
import 'dovo_surface.dart';

// The chrome of a page: its top bar, section headers, grouped rows, inline empty state, and the
// scroll view and fade under a DovoLibraryFrame's header. The frame itself is in dovo_platform,
// beside the desktop window's title bar it draws.

/// Side padding of library content: [DovoSpacing.pageGutter] each side (no cap).
EdgeInsets dovoLibraryInsets(double width) => DovoSpacing.pageInsets(width);

/// The gap from a pushed screen's top bar (its separator line) to the visible top of its first
/// content: a card's edge, or the capitals of a leading title or paragraph (trimmed with
/// `LeadingSpaceTrim.toFirstText`). The same as the Home tabs' `homeTabTopInset`.
const double dovoInnerTopInset = DovoSpacing.page;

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
  /// The frame's own scope (built by the frame).
  const DovoLibraryFrameScope({super.key, required this.topInset, required this.pinnedTop, required super.child});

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
