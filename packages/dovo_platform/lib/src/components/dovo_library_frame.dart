import 'dart:math' as math;

import 'package:flutter/foundation.dart' show clampDouble;
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../platform_bridge.dart';
import 'dovo_title_bar.dart';

// The page frame sits beside the title bar it draws on desktop windows; its visual parts (the
// frame scope, the status-bar fade, the top bar) are in dovo_ui_kit.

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
        child: DovoLibraryFrameScope(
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
