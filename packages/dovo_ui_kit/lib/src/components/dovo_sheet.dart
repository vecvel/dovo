import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_bar_edge.dart';
import 'dovo_icon_button.dart';
import 'dovo_keyboard_skirt.dart';
import 'dovo_row_layout.dart';
import 'dovo_toast.dart';
import '../icons/dovo_icons.dart';

/// The sheet is its own route: read providers inside [builder] with Consumer/ref.watch so it stays live.
///
/// With [isScrollControlled] the sheet scrolls [builder]'s content itself; without it the content
/// gets the bounded height left under the handle and brings its own single scroll view (a pinned
/// [DovoSheetHeader] over a list, for example). [barrierColor] defaults to [DovoColors.scrim].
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
/// exactly that sheet later, or to know whether it is still up). Push it on the navigator of
/// [context] (the root one with [useRootNavigator]).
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
                    maxLines: subtitle == null ? 2 : 1,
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
    final view = View.maybeOf(context);
    final dpr = view?.devicePixelRatio ?? media.devicePixelRatio;
    final viewHeight = view == null ? media.size.height : view.physicalSize.height / dpr;
    final viewTop = view == null ? 0.0 : view.viewPadding.top / dpr;
    final keyboard = media.viewInsets.bottom;
    // The home indicator's space sits inside the content (it scrolls with it) instead of as a
    // fixed band under it; none while the keyboard lifts the sheet.
    final bottomInset = keyboard > 0 ? 0.0 : math.max(media.padding.bottom, media.viewPadding.bottom);
    final insetLeft = math.max(media.padding.left, media.viewPadding.left);
    final insetRight = math.max(media.padding.right, media.viewPadding.right);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableHeight = constraints.hasBoundedHeight ? constraints.maxHeight : media.size.height;
        final availableWidth = constraints.hasBoundedWidth ? constraints.maxWidth : media.size.width;
        // Measure from the host Navigator/Overlay's actual bounds rather than assuming it spans
        // the full screen (a nested Navigator above a bottom tab bar is shorter than size.height),
        // and still guard the status bar / Dynamic Island when a full-height wrapper stripped
        // padding.top via MediaQuery.removePadding.
        final topInset = media.padding.top > 0
            ? math.max(media.padding.top, viewTop)
            : (availableHeight >= viewHeight - 1.0 ? math.max(media.viewPadding.top, viewTop) : 0.0);
        final maxHeight = math.max(
          0.0,
          math.min(
            availableHeight * widget.maxHeightFactor,
            availableHeight - keyboard - topInset - DovoSpacing.xs,
          ),
        );
        // A portrait phone sheet spans the screen; from 600 px it spans the screen minus the page
        // gutters. A phone in landscape gets a centred sheet at most [landscapePhoneMaxWidth] wide,
        // as on iOS, so it never runs under the Dynamic Island or the notch even where a
        // full-screen page (the player) has removed the safe-area padding (owner 2026-11-23). The
        // content only takes the part of a side inset the sheet still reaches.
        final landscapePhone = media.size.shortestSide < 600 && media.size.width > media.size.height;
        final double sheetWidth;
        if (landscapePhone) {
          final clear = math.max(DovoSpacing.pageGutter(availableWidth), math.max(insetLeft, insetRight));
          sheetWidth = math.max(0.0, math.min(landscapePhoneMaxWidth, availableWidth - 2 * clear));
        } else {
          sheetWidth = math.max(0.0, availableWidth - 2 * (availableWidth < 600 ? 0.0 : DovoSpacing.pageGutter(availableWidth)));
        }
        final sideGap = (availableWidth - sheetWidth) / 2;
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
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.sheetTop)),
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
                          child: Builder(
                            builder: (context) {
                              // The gap under the last row: the padding's bottom or the home
                              // indicator's space, whichever is larger (not their sum).
                              final padding = widget.padding.resolve(Directionality.of(context));
                              final bottom = math.max(padding.bottom, bottomInset);
                              // Under a header line the content starts 12 pt down, measured to what it
                              // draws first (DovoSheetTopGap); without a header the padding's top stays.
                              final titled = widget.title != null;
                              Widget content(Widget child) => titled ? DovoSheetTopGap(child: child) : child;
                              if (widget.isScrollControlled) {
                                return SingleChildScrollView(
                                  padding: padding.copyWith(bottom: bottom, top: titled ? 0 : padding.top),
                                  // Rows outside a card line up with the sheet's other content.
                                  child: content(DovoRowBleed(
                                      padding: math.min(padding.left, padding.right),
                                      child: Builder(builder: widget.builder))),
                                );
                              }
                              // The content scrolls itself and keeps `bottom` in its own scroll
                              // padding (dovoSheetBottomInset), so nothing is fixed under it.
                              final inner = MediaQuery.of(context);
                              return Padding(
                                padding: padding.copyWith(bottom: 0, top: titled ? 0 : padding.top),
                                child: MediaQuery(
                                  data: inner.copyWith(padding: inner.padding.copyWith(bottom: bottom)),
                                  child: content(DovoRowBleed(
                                      padding: math.min(padding.left, padding.right),
                                      child: Builder(builder: widget.builder))),
                                ),
                              );
                            },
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
