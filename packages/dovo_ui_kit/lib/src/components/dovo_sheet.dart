import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_bar_edge.dart';
import 'dovo_bottom_chrome.dart';
import 'dovo_icon_button.dart';
import 'dovo_keyboard_skirt.dart';
import 'dovo_row_layout.dart';
import 'dovo_toast.dart';
import '../icons/dovo_icons.dart';

/// The sheet is its own route: read providers inside [builder] with Consumer/ref.watch so it stays live.
///
/// With [isScrollControlled] the sheet scrolls [builder]'s content itself; without it the content
/// gets the bounded height left under the handle and brings its own single scroll view (a pinned
/// [DovoSheetHeader] over a list, for example). A [builder] that returns a [DovoSheetBody] gets its
/// action buttons pinned under the scrolling content either way. [barrierColor] defaults to
/// [DovoColors.scrim].
///
/// The sheet goes on the root navigator, so it covers the phone tab bar like every modal sheet on
/// iOS: on a tab's own navigator the bar stayed on top of the sheet's lower part. Close it from
/// inside (the builder's context, or the content's own); [useRootNavigator] false keeps it on the
/// nearest navigator, for a host that is itself a nested navigator's whole screen.
Future<T?> showDovoSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  String? title,
  bool isScrollControlled = true,
  bool isDismissible = true,
  bool showDragHandle = true,
  bool useRootNavigator = true,
  double maxHeightFactor = 0.85,
  EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(16, 4, 16, 16),
  Color? barrierColor,
}) {
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  return navigator.push<T>(
    createDovoSheetRoute<T>(
      context,
      builder: builder,
      title: title,
      isScrollControlled: isScrollControlled,
      isDismissible: isDismissible,
      showDragHandle: showDragHandle,
      useRootNavigator: useRootNavigator,
      maxHeightFactor: maxHeightFactor,
      padding: padding,
      barrierColor: barrierColor,
    ),
  );
}

/// The route [showDovoSheet] pushes, for callers that keep a handle on the open sheet (to close
/// exactly that sheet later, or to know whether it is still up). Push it on the root navigator
/// (the navigator of [context] with [useRootNavigator] false), and close it through the route's
/// own `navigator`.
ModalRoute<T> createDovoSheetRoute<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  String? title,
  bool isScrollControlled = true,
  bool isDismissible = true,
  bool showDragHandle = true,
  bool useRootNavigator = true,
  double maxHeightFactor = 0.85,
  EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(16, 4, 16, 16),
  Color? barrierColor,
}) {
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  // Toasts live in the root overlay and would otherwise float over the sheet's content.
  DovoToast.dismiss();
  return _DovoSheetRoute<T>(
    builder: builder,
    title: title,
    isScrollControlled: isScrollControlled,
    dismissible: isDismissible,
    showDragHandle: showDragHandle,
    maxHeightFactor: maxHeightFactor,
    padding: padding,
    sheetBarrierColor: barrierColor ?? DovoColors.scrim,
    capturedThemes: InheritedTheme.capture(from: context, to: navigator.context),
  );
}

/// The title row of a sheet: title (and an optional subtitle), an optional [leading] control
/// (a back button), optional [actions] and the close button. [showDovoSheet] draws it for its
/// `title`; content that needs a changing title or extra controls draws it itself at its top.
/// [onClose] defaults to closing the sheet.
class DovoSheetHeader extends StatelessWidget {
  const DovoSheetHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.actions = const <Widget>[],
    this.onClose,
    this.closeSemanticLabel,
    this.showClose = true,
    this.closeKey,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final List<Widget> actions;
  final VoidCallback? onClose;

  /// Read out for the close button instead of "Close".
  final String? closeSemanticLabel;

  /// False hides close while the sheet must stay open (an export that runs).
  final bool showClose;

  /// Key of the close button.
  final Key? closeKey;

  @override
  Widget build(BuildContext context) {
    // Every sheet's header carries the shared bar line from edge to edge, always (owner
    // 2026-11-26), the same line as under every page's title bar; a header the content draws
    // reaches over the content's side padding.
    final row = Padding(
      padding: EdgeInsets.fromLTRB(leading == null ? 16 : 8, 2, 8, 6),
      child: Row(
        children: [
          if (leading case final leading?) ...[leading, const SizedBox(width: 4)],
          Expanded(
            child: Semantics(
              header: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.sheetTitle,
                  ),
                  if (subtitle case final subtitle?)
                    Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          ...actions,
          if (showClose)
            DovoIconButton(
              key: closeKey,
              icon: DovoIcons.close,
              size: DovoControlSizes.sheetClose,
              iconSize: DovoIconSizes.toolbar,
              variant: DovoIconButtonVariant.toolbar,
              tooltip: 'Close',
              semanticLabel: closeSemanticLabel,
              onPressed: onClose ?? () => Navigator.of(context).maybePop(),
            ),
        ],
      ),
    );
    return DovoRowBleed.edgeToEdge(context, DovoBarEdge(color: DovoColors.surface, child: row));
  }
}

/// The space a sheet's content keeps under its last row: inside the scrolling content, never as a
/// fixed band under it (owner 2026-11-23). It is the larger of the home indicator's space and the
/// sheet's bottom `padding`, never both, so the last row clears the indicator exactly once. A
/// sheet's own scroll view (`isScrollControlled: false`) uses it as its bottom padding.
double dovoSheetBottomInset(BuildContext context) => MediaQuery.paddingOf(context).bottom;

class _DovoSheetRoute<T> extends PopupRoute<T> {
  _DovoSheetRoute({
    required this.builder,
    required this.title,
    required this.isScrollControlled,
    required this.dismissible,
    required this.showDragHandle,
    required this.maxHeightFactor,
    required this.padding,
    required this.sheetBarrierColor,
    required this.capturedThemes,
  });

  final WidgetBuilder builder;
  final String? title;
  final bool isScrollControlled;
  final bool dismissible;
  final bool showDragHandle;
  final double maxHeightFactor;
  final EdgeInsetsGeometry padding;
  final Color sheetBarrierColor;
  final CapturedThemes capturedThemes;

  CurvedAnimation? _curved;

  @override
  Color? get barrierColor => sheetBarrierColor;

  @override
  bool get barrierDismissible => dismissible;

  @override
  String? get barrierLabel => 'Dismiss';

  @override
  Duration get transitionDuration => DovoMotion.slow;

  @override
  Duration get reverseTransitionDuration => DovoMotion.normal;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    final curved = _curved ??= CurvedAnimation(
      parent: animation,
      curve: DovoMotion.curve,
      reverseCurve: Curves.easeInCubic,
    );
    return capturedThemes.wrap(
      _DovoSheet(
        animation: curved,
        title: title,
        builder: builder,
        isScrollControlled: isScrollControlled,
        dismissible: dismissible,
        showDragHandle: showDragHandle,
        maxHeightFactor: maxHeightFactor,
        padding: padding,
      ),
    );
  }

  @override
  void dispose() {
    _curved?.dispose();
    super.dispose();
  }
}

/// The widest a bottom sheet gets on a phone in landscape (centred, iOS-like).
const double landscapePhoneMaxWidth = 560;

class _DovoSheet extends StatefulWidget {
  const _DovoSheet({
    required this.animation,
    required this.title,
    required this.builder,
    required this.isScrollControlled,
    required this.dismissible,
    required this.showDragHandle,
    required this.maxHeightFactor,
    required this.padding,
  });

  final Animation<double> animation;
  final String? title;
  final WidgetBuilder builder;
  final bool isScrollControlled;
  final bool dismissible;
  final bool showDragHandle;
  final double maxHeightFactor;
  final EdgeInsetsGeometry padding;

  @override
  State<_DovoSheet> createState() => _DovoSheetState();
}

class _DovoSheetState extends State<_DovoSheet> with SingleTickerProviderStateMixin {
  final GlobalKey _sheetKey = GlobalKey();

  /// How far the sheet is dragged down. A notifier, so a drag moves the sheet without building the
  /// content again (no rebuilds of live content while a finger is on the sheet).
  final ValueNotifier<double> _drag = ValueNotifier<double>(0);

  double _settleFrom = 0;
  late final AnimationController _settle;
  late final Animation<Offset> _slide;
  late final CurvedAnimation _fade;

  @override
  void initState() {
    super.initState();
    _settle = AnimationController(vsync: this, duration: DovoMotion.normal)
      ..addListener(() {
        _drag.value = _settleFrom * (1 - DovoMotion.curve.transform(_settle.value));
      });
    _slide = Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero).animate(widget.animation);
    _fade = CurvedAnimation(parent: widget.animation, curve: const Interval(0, 0.5));
  }

  @override
  void dispose() {
    _settle.dispose();
    _fade.dispose();
    _drag.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (!widget.dismissible) return;
    _settle.stop();
    _drag.value = math.max(0, _drag.value + (details.primaryDelta ?? 0));
  }

  void _onDragEnd(DragEndDetails details) {
    if (!widget.dismissible) return;
    final height = _sheetKey.currentContext?.size?.height ?? 1;
    final velocity = details.primaryVelocity ?? 0;
    if (velocity > 700 || _drag.value > height * 0.3) {
      Navigator.of(context).maybePop();
      return;
    }
    _settleFrom = _drag.value;
    _settle.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    // The home indicator's space sits inside the content (it scrolls with it) instead of as a
    // fixed band under it; none while the keyboard lifts the sheet.
    final bottomInset = keyboard > 0 ? 0.0 : math.max(media.padding.bottom, media.viewPadding.bottom);
    final view = View.maybeOf(context);
    final viewTop = view == null ? 0.0 : view.viewPadding.top / view.devicePixelRatio;
    final topPadding = math.max(viewTop, math.max(media.padding.top, media.viewPadding.top));
    final overlayTop =
        (Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?)?.localToGlobal(Offset.zero).dy ?? 0.0;
    final topInset = math.max(0.0, topPadding - overlayTop);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableHeight = constraints.maxHeight.isFinite ? constraints.maxHeight : media.size.height;
        final availableWidth = constraints.maxWidth.isFinite ? constraints.maxWidth : media.size.width;
        final maxHeight = math.max(
          0.0,
          math.min(
            availableHeight * widget.maxHeightFactor,
            availableHeight - keyboard - topInset - DovoSpacing.sm,
          ),
        );
        // A portrait phone sheet spans the screen; from 600 px it spans the screen minus the page
        // gutters. A phone in landscape gets a centred sheet at most [landscapePhoneMaxWidth] wide, as on
        // iOS, so it never runs under the Dynamic Island or the notch even where a full-screen page (the
        // player) has removed the safe-area padding (owner 2026-11-23). The content only takes the part
        // of a side inset the sheet still reaches.
        final screenWidth = availableWidth;
        final landscapePhone = media.size.shortestSide < 600 && media.size.width > media.size.height;
        final insetLeft = math.max(media.padding.left, media.viewPadding.left);
        final insetRight = math.max(media.padding.right, media.viewPadding.right);
        final double sheetWidth;
        if (landscapePhone) {
          final clear = math.max(DovoSpacing.pageGutter(screenWidth), math.max(insetLeft, insetRight));
          sheetWidth = math.max(0.0, math.min(landscapePhoneMaxWidth, screenWidth - 2 * clear));
        } else {
          sheetWidth = math.max(0.0, screenWidth - 2 * (screenWidth < 600 ? 0.0 : DovoSpacing.pageGutter(screenWidth)));
        }
        final sideGap = (screenWidth - sheetWidth) / 2;
        final sideInsets = EdgeInsets.only(
          left: math.max(0.0, insetLeft - sideGap),
          right: math.max(0.0, insetRight - sideGap),
        );

        // The keyboard's rounded corners show this surface, not what lies under it.
        final sheet = DovoKeyboardSkirt(
          color: DovoColors.surface,
          child: DecoratedBox(
            key: _sheetKey,
            // §8 bottom sheet: surface, continuous top radius 24, hairline depth.
            decoration: ShapeDecoration(
              color: DovoColors.surface,
              shape: DovoDepth.shape(DovoRadius.sheetTop),
              shadows: DovoShadows.card,
            ),
            position: DecorationPosition.background,
            // The hairline runs over the top and down the sides only: the sheet's bottom always
            // meets the screen edge or the keyboard, where a line would show across it.
            child: DecoratedBox(
              key: const ValueKey('dovo-sheet-edge'),
              position: DecorationPosition.foreground,
              decoration: DovoOpenBottomDecoration(ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.sheetTop))),
              child: ClipRSuperellipse(
                borderRadius: DovoRadius.sheetTop,
                child: MediaQuery(
                  // The content reads the bottom inset (dovoSheetBottomInset) and puts it in its own
                  // scroll padding; the sides are the sheet's.
                  data: media.copyWith(
                    padding: media.padding.copyWith(top: 0, left: 0, right: 0, bottom: bottomInset),
                    viewPadding: media.viewPadding.copyWith(top: 0, left: 0, right: 0, bottom: bottomInset),
                  ),
                  child: SafeArea(
                    top: false,
                    bottom: false,
                    minimum: sideInsets,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.showDragHandle)
                          Padding(
                            padding: const EdgeInsets.only(top: 8, bottom: 4),
                            child: Center(
                              child: Container(
                                width: 36,
                                height: 5,
                                // Grabber: 36 x 5, white 30 %.
                                decoration: BoxDecoration(
                                  color: const Color(0x4DFFFFFF),
                                  borderRadius: BorderRadius.circular(2.5),
                                ),
                              ),
                            ),
                          )
                        else
                          const SizedBox(height: 8),
                        if (widget.title case final title?) DovoSheetHeader(title: title),
                        Flexible(
                          child: _DovoSheetContent(
                            builder: widget.builder,
                            isScrollControlled: widget.isScrollControlled,
                            titled: widget.title != null,
                            padding: widget.padding,
                            bottomInset: bottomInset,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        return dovoOverlayScope(
          context,
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: EdgeInsets.only(bottom: keyboard),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: sheetWidth, maxHeight: maxHeight),
                child: FadeTransition(
                  opacity: _fade,
                  child: SlideTransition(
                    position: _slide,
                    child: ValueListenableBuilder<double>(
                      valueListenable: _drag,
                      builder: (context, drag, child) => Transform.translate(offset: Offset(0, drag), child: child),
                      child: GestureDetector(
                        onVerticalDragUpdate: _onDragUpdate,
                        onVerticalDragEnd: _onDragEnd,
                        child: sheet,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The part of the sheet under the handle and the title: [builder]'s content, scrolled by the sheet
/// ([isScrollControlled]) or bringing its own scroll view, or a [DovoSheetBody] with its actions
/// pinned under its scrolling content.
class _DovoSheetContent extends StatelessWidget {
  const _DovoSheetContent({
    required this.builder,
    required this.isScrollControlled,
    required this.titled,
    required this.padding,
    required this.bottomInset,
  });

  final WidgetBuilder builder;
  final bool isScrollControlled;
  final bool titled;
  final EdgeInsetsGeometry padding;
  final double bottomInset;

  @override
  Widget build(BuildContext context) {
    final padding = this.padding.resolve(Directionality.of(context));
    // The gap under the last row: the padding's bottom or the home indicator's space, whichever is
    // larger (not their sum).
    final bottom = math.max(padding.bottom, bottomInset);
    // Under a header line the content starts 12 pt down, measured to what it draws first
    // (DovoSheetTopGap); without a header the padding's top stays.
    Widget content(Widget child) => DovoRowBleed(
          padding: math.min(padding.left, padding.right),
          child: titled ? DovoSheetTopGap(child: child) : child,
        );
    // The content gets the bounded height left under the header and keeps `bottom` in its own
    // scroll padding (dovoSheetBottomInset), or under its pinned actions, so nothing is fixed under it.
    Widget bounded(Widget child) {
      final inner = MediaQuery.of(context);
      return Padding(
        padding: padding.copyWith(bottom: 0, top: titled ? 0 : padding.top),
        child: MediaQuery(
          data: inner.copyWith(padding: inner.padding.copyWith(bottom: bottom)),
          child: content(child),
        ),
      );
    }

    if (!isScrollControlled) return bounded(Builder(builder: builder));
    // The builder only closes the sheet with its context, so it is built here, above the scroll view,
    // to see whether it pins actions.
    final child = builder(context);
    if (child is DovoSheetBody) return bounded(child);
    return SingleChildScrollView(
      padding: padding.copyWith(bottom: bottom, top: titled ? 0 : padding.top),
      // Rows outside a card line up with the sheet's other content.
      child: content(child),
    );
  }
}

/// A sheet's content with its [actions] pinned under it: the content scrolls between the optional
/// pinned [top] (a search field) and the buttons, which always stay in view, with the home
/// indicator's space under them once (with no actions it scrolls with the content, as on every
/// sheet). Short content hugs: the sheet is as tall as what it shows and doesn't scroll.
///
/// Where the sheet is too short to keep the buttons out of the content's way (a phone on its side,
/// large text; under [dovoSheetPinMinHeight] scaled by the text size), everything scrolls together,
/// the buttons last. Inside another scroll view it lays out whole and lets that one scroll.
///
/// Return it from [showDovoSheet]'s builder itself (either `isScrollControlled`). [actions] stack
/// full width, the primary first; buttons side by side go in one [DovoButtonBar].
class DovoSheetBody extends StatelessWidget {
  /// [child] scrolls in the body's own scroll view.
  const DovoSheetBody({super.key, this.top, required Widget this.child, this.actions = const <Widget>[], this.controller})
      : builder = null;

  /// The content is a scroll view of its own (a list, possibly in a card) from [builder], which
  /// shrink-wraps it when asked: a short list hugs, a long one fills the sheet and builds lazily.
  /// Without [actions] the list keeps [dovoSheetBottomInset] under its last row itself (its scroll
  /// padding, or under the card).
  const DovoSheetBody.list({super.key, this.top, required DovoSheetListBuilder this.builder, this.actions = const <Widget>[]})
      : child = null,
        controller = null;

  /// Pinned over the scrolling content.
  final Widget? top;

  /// The scrolling content.
  final Widget? child;

  /// Builds the content when it scrolls itself.
  final DovoSheetListBuilder? builder;

  /// Pinned under the content: full-width buttons, the primary first.
  final List<Widget> actions;

  /// The scroll view's controller (the default constructor).
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final inset = dovoSheetBottomInset(context);
    final pinned = actions.isNotEmpty;
    final builder = this.builder;
    final buttons = pinned
        ? Padding(
            key: const ValueKey('dovo-sheet-actions'),
            padding: const EdgeInsets.only(top: DovoSpacing.md),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, action) in actions.indexed) ...[
                  if (i > 0) const SizedBox(height: DovoSpacing.sm),
                  action,
                ],
              ],
            ),
          )
        : null;
    return LayoutBuilder(builder: (context, constraints) {
      final scale = math.max(1.0, MediaQuery.textScalerOf(context).scale(1));
      final room = constraints.hasBoundedHeight && constraints.maxHeight >= dovoSheetPinMinHeight * scale;
      if (!room) {
        // Too short to pin, or in another scroll view: one column, the buttons last.
        final whole = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (top case final top?) top,
            if (builder != null) builder(context, true) else child!,
            if (buttons != null) buttons,
          ],
        );
        if (!constraints.hasBoundedHeight) return whole;
        return SingleChildScrollView(
          controller: controller,
          primary: controller == null ? false : null,
          // A list without buttons keeps the indicator's space under its own last row.
          padding: EdgeInsets.only(bottom: builder != null && !pinned ? 0 : inset),
          child: whole,
        );
      }
      final body = builder != null
          ? _DovoSheetList(builder: builder)
          : SingleChildScrollView(
              controller: controller,
              primary: controller == null ? false : null,
              // Without actions the indicator's space scrolls with the content (dovoSheetBottomInset).
              padding: EdgeInsets.only(bottom: pinned ? 0 : inset),
              child: child,
            );
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (top case final top?) top,
          Flexible(child: body),
          // Pinned to the sheet's bottom edge, so toasts show above the buttons.
          if (buttons != null) DovoBottomChrome(child: Padding(padding: EdgeInsets.only(bottom: inset), child: buttons)),
        ],
      );
    });
  }
}

/// Builds a [DovoSheetBody.list]'s scroll view, shrink-wrapped when [shrinkWrap] is true.
typedef DovoSheetListBuilder = Widget Function(BuildContext context, bool shrinkWrap);

/// The height under which a [DovoSheetBody] (at text scale 1) stops pinning its buttons and
/// scrolls them with the content, so the content keeps room on a short screen.
const double dovoSheetPinMinHeight = 320;

/// A list that hugs while it fits and fills the sheet once it doesn't: shrink-wrapped until its
/// content outgrows the space (the same size either way), then laid out as a plain scroll view, so
/// scrolling a long list relays out only the list, never the sheet around it.
class _DovoSheetList extends StatefulWidget {
  const _DovoSheetList({required this.builder});

  final DovoSheetListBuilder builder;

  @override
  State<_DovoSheetList> createState() => _DovoSheetListState();
}

class _DovoSheetListState extends State<_DovoSheetList> {
  bool _fills = false;

  bool _onMetrics(ScrollMetricsNotification n) {
    if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
    final overflows = n.metrics.maxScrollExtent > n.metrics.minScrollExtent;
    if (overflows != _fills) setState(() => _fills = overflows);
    return false;
  }

  @override
  Widget build(BuildContext context) => NotificationListener<ScrollMetricsNotification>(
        onNotification: _onMetrics,
        child: widget.builder(context, !_fills),
      );
}
